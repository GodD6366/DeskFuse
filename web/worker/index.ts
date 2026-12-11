/**
 * DeskFuse 官网边缘 Worker：
 * 1. 静态页面与 /api/releases* 元数据直接由 Workers Static Assets 在边缘直出（不进此脚本）。
 * 2. /dl/:tag/:filename 与 /dl/latest/:platform 从 R2 流式返回安装包（支持 Range 断点续传与边缘缓存）；
 *    若指定版本尚未同步到 R2，自动 302 回退到 GitHub Releases，保证零 404。
 * 3. 在服务端通过 Cloudflare D1 (`deskfuse-stats`) + 结构化日志记录精确下载与 Homebrew 命令复制次数（仅后台可见）。
 */

const TAG_PATTERN = /^v\d+\.\d+\.\d+(?:-[0-9A-Za-z.-]+)?$/
const ASSET_NAME_PATTERN = /^DeskFuse-[0-9A-Za-z._-]+\.(?:zip|dmg|exe)$/
const REPOSITORY_PATTERN = /^[A-Za-z0-9_.-]+\/[A-Za-z0-9_.-]+$/

type Platform = 'macos-arm64' | 'macos-x86_64' | 'windows-x64' | 'homebrew' | 'other'
type Delivery = 'r2' | 'github-fallback' | 'web'

interface FeedReleaseAsset {
  name?: string
  url?: string
  browser_download_url?: string
}

interface FeedRelease {
  tag_name?: string
  draft?: boolean
  assets?: FeedReleaseAsset[]
}

function classifyPlatform(filename: string): Platform {
  const lower = filename.toLowerCase()
  if (lower.includes('arm64')) return 'macos-arm64'
  if (lower.includes('x86_64')) return 'macos-x86_64'
  if (lower.endsWith('.exe') || lower.includes('windows')) return 'windows-x64'
  return 'other'
}

function contentTypeForAsset(filename: string): string {
  const lower = filename.toLowerCase()
  if (lower.endsWith('.zip')) return 'application/zip'
  if (lower.endsWith('.dmg')) return 'application/x-apple-diskimage'
  if (lower.endsWith('.exe')) return 'application/vnd.microsoft.portable-executable'
  return 'application/octet-stream'
}

/** 仅统计真正的首次 GET 下载；忽略 HEAD 探测与非 0 起始的断点续传分片。 */
function shouldCountDownload(request: Request): boolean {
  if (request.method !== 'GET') return false
  const range = request.headers.get('range')
  if (!range) return true
  return /^bytes=0-\d*$/i.test(range.trim())
}

function recordAnalyticsEvent(
  env: Cloudflare.Env,
  ctx: ExecutionContext,
  request: Request,
  params: {
    event: 'download' | 'brew_copy'
    platform: Platform
    tag: string
    filename: string
    delivery: Delivery
    bytes: number
  },
): void {
  const cf = (request as Request & { cf?: { country?: string; colo?: string } }).cf
  const country = typeof cf?.country === 'string' && cf.country ? cf.country : 'XX'
  const colo = typeof cf?.colo === 'string' && cf.colo ? cf.colo : 'XX'
  const nowIso = new Date().toISOString()
  const day = nowIso.slice(0, 10)

  if (env.STATS_DB) {
    const writePromise = env.STATS_DB.prepare(
      `INSERT INTO download_counts (day, event, platform, tag, filename, delivery, country, count, bytes, updated_at)
       VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, 1, ?8, ?9)
       ON CONFLICT (day, event, platform, tag, filename, delivery, country)
       DO UPDATE SET count = count + 1, bytes = bytes + excluded.bytes, updated_at = excluded.updated_at`,
    )
      .bind(
        day,
        params.event,
        params.platform,
        params.tag,
        params.filename,
        params.delivery,
        country,
        params.bytes,
        nowIso,
      )
      .run()
      .catch((error: unknown) => {
        console.error(
          JSON.stringify({
            message: 'stats_db_write_failed',
            error: error instanceof Error ? error.message : String(error),
          }),
        )
      })
    ctx.waitUntil(writePromise)
  }

  console.log(
    JSON.stringify({
      message: 'site_event',
      event: params.event,
      platform: params.platform,
      tag: params.tag,
      filename: params.filename,
      delivery: params.delivery,
      bytes: params.bytes,
      country,
      colo,
    }),
  )
}

function parseSemver(tag: string | undefined): [number, number, number] | null {
  if (!tag) return null
  const match = /^v(\d+)\.(\d+)\.(\d+)$/.exec(tag)
  return match ? [Number(match[1]), Number(match[2]), Number(match[3])] : null
}

async function resolveLatestAsset(
  env: Cloudflare.Env,
  platformAlias: string,
): Promise<{ tag: string; filename: string } | null> {
  const normalizedAlias: Platform | null =
    platformAlias === 'macos-arm64' || platformAlias === 'arm64'
      ? 'macos-arm64'
      : platformAlias === 'macos-x86_64' || platformAlias === 'x86_64' || platformAlias === 'intel'
        ? 'macos-x86_64'
        : platformAlias === 'windows-x64' || platformAlias === 'windows'
          ? 'windows-x64'
          : null
  if (!normalizedAlias) return null

  const response = await env.ASSETS.fetch(new Request('https://assets.local/api/releases.json'))
  if (!response.ok) return null
  const releases = (await response.json()) as unknown
  if (!Array.isArray(releases)) return null

  const latest = (releases as FeedRelease[])
    .filter((item) => !item?.draft && parseSemver(item?.tag_name))
    .sort((left, right) => {
      const a = parseSemver(left.tag_name)!
      const b = parseSemver(right.tag_name)!
      return b[0] - a[0] || b[1] - a[1] || b[2] - a[2]
    })[0]
  const tag = latest?.tag_name
  if (!tag || !TAG_PATTERN.test(tag)) return null

  const version = tag.replace(/^v/, '')
  const candidates =
    normalizedAlias === 'macos-arm64'
      ? [`DeskFuse-${version}-arm64.zip`, 'DeskFuse-arm64-update.zip', 'DeskFuse-arm64.dmg']
      : normalizedAlias === 'macos-x86_64'
        ? [`DeskFuse-${version}-x86_64.zip`, 'DeskFuse-x86_64-update.zip', 'DeskFuse-x86_64.dmg']
        : ['DeskFuse-windows-x64-setup.exe']

  const names = new Set((latest.assets ?? []).map((asset) => asset.name).filter(Boolean))
  const filename = candidates.find((name) => names.has(name)) ?? candidates[0]
  return ASSET_NAME_PATTERN.test(filename) ? { tag, filename } : null
}

function parseSingleByteRange(
  rangeHeader: string | null,
  totalSize: number,
): { offset: number; length: number; end: number } | null {
  if (!rangeHeader || totalSize <= 0) return null
  const match = /^bytes=(\d*)-(\d*)$/i.exec(rangeHeader.trim())
  if (!match) return null
  const [, startText, endText] = match
  if (!startText && !endText) return null

  let start: number
  let end: number
  if (!startText) {
    const suffixLength = Number(endText)
    if (!Number.isFinite(suffixLength) || suffixLength <= 0) return null
    start = Math.max(0, totalSize - suffixLength)
    end = totalSize - 1
  } else {
    start = Number(startText)
    end = endText ? Math.min(Number(endText), totalSize - 1) : totalSize - 1
  }
  if (!Number.isFinite(start) || !Number.isFinite(end) || start < 0 || start >= totalSize || end < start) {
    return null
  }
  return { offset: start, length: end - start + 1, end }
}

async function handleDownload(
  request: Request,
  env: Cloudflare.Env,
  ctx: ExecutionContext,
  pathname: string,
): Promise<Response> {
  if (request.method !== 'GET' && request.method !== 'HEAD') {
    return new Response('Method Not Allowed', {
      status: 405,
      headers: { Allow: 'GET, HEAD' },
    })
  }

  const segments = pathname.split('/').filter(Boolean)
  if (segments.length !== 3 || segments[0] !== 'dl') {
    return new Response('Not Found', { status: 404 })
  }

  let tag = decodeURIComponent(segments[1])
  let filename = decodeURIComponent(segments[2])

  if (tag === 'latest') {
    const resolved = await resolveLatestAsset(env, filename)
    if (!resolved) {
      return new Response('Not Found', { status: 404 })
    }
    tag = resolved.tag
    filename = resolved.filename
  }

  if (!TAG_PATTERN.test(tag) || !ASSET_NAME_PATTERN.test(filename)) {
    return new Response('Not Found', { status: 404 })
  }

  const objectKey = `releases/${tag}/${filename}`
  const platform = classifyPlatform(filename)
  const countThisRequest = shouldCountDownload(request)

  if (env.RELEASE_BUCKET) {
    if (request.method === 'HEAD') {
      const head = await env.RELEASE_BUCKET.head(objectKey)
      if (head) {
        const headers = new Headers()
        head.writeHttpMetadata(headers)
        if (!headers.has('Content-Type')) {
          headers.set('Content-Type', contentTypeForAsset(filename))
        }
        headers.set('Content-Length', String(head.size))
        headers.set('Content-Disposition', `attachment; filename="${filename}"`)
        headers.set('ETag', head.httpEtag)
        headers.set('Accept-Ranges', 'bytes')
        headers.set('Cache-Control', 'public, max-age=31536000, immutable')
        headers.set('X-DeskFuse-Delivery', 'r2')
        return new Response(null, { status: 200, headers })
      }
    } else {
      const rawRange = request.headers.get('range')
      let parsedRange: { offset: number; length: number; end: number } | null = null

      if (rawRange) {
        const head = await env.RELEASE_BUCKET.head(objectKey)
        if (head) {
          parsedRange = parseSingleByteRange(rawRange, head.size)
          if (!parsedRange) {
            return new Response('Requested Range Not Satisfiable', {
              status: 416,
              headers: { 'Content-Range': `bytes */${head.size}` },
            })
          }
        }
      }

      const object = await env.RELEASE_BUCKET.get(
        objectKey,
        parsedRange
          ? { range: { offset: parsedRange.offset, length: parsedRange.length } }
          : { onlyIf: request.headers },
      )

      if (object) {
        const headers = new Headers()
        object.writeHttpMetadata(headers)
        if (!headers.has('Content-Type')) {
          headers.set('Content-Type', contentTypeForAsset(filename))
        }
        headers.set('Content-Disposition', `attachment; filename="${filename}"`)
        headers.set('ETag', object.httpEtag)
        headers.set('Accept-Ranges', 'bytes')
        headers.set('Cache-Control', 'public, max-age=31536000, immutable')
        headers.set('X-DeskFuse-Delivery', 'r2')

        if (!('body' in object) || !object.body) {
          return new Response(null, { status: 304, headers })
        }

        if (countThisRequest) {
          recordAnalyticsEvent(env, ctx, request, {
            event: 'download',
            platform,
            tag,
            filename,
            delivery: 'r2',
            bytes: object.size,
          })
        }

        if (parsedRange) {
          headers.set('Content-Length', String(parsedRange.length))
          headers.set('Content-Range', `bytes ${parsedRange.offset}-${parsedRange.end}/${object.size}`)
          return new Response(object.body, { status: 206, headers })
        }

        headers.set('Content-Length', String(object.size))
        return new Response(object.body, { status: 200, headers })
      }
    }
  }

  const repository = REPOSITORY_PATTERN.test(env.RELEASE_REPOSITORY)
    ? env.RELEASE_REPOSITORY
    : 'GodD6366/DeskFuse'
  const fallbackUrl = `https://github.com/${repository}/releases/download/${encodeURIComponent(tag)}/${encodeURIComponent(filename)}`

  if (countThisRequest) {
    recordAnalyticsEvent(env, ctx, request, {
      event: 'download',
      platform,
      tag,
      filename,
      delivery: 'github-fallback',
      bytes: 0,
    })
  }

  return new Response(null, {
    status: 302,
    headers: {
      Location: fallbackUrl,
      'Cache-Control': 'no-store',
      'X-DeskFuse-Delivery': 'github-fallback',
    },
  })
}

async function handleClientEvent(
  request: Request,
  env: Cloudflare.Env,
  ctx: ExecutionContext,
): Promise<Response> {
  if (request.method !== 'POST') {
    return new Response('Method Not Allowed', {
      status: 405,
      headers: { Allow: 'POST' },
    })
  }

  const declaredLength = Number(request.headers.get('content-length') ?? '0')
  if (declaredLength > 1024) {
    return new Response('Payload Too Large', { status: 413 })
  }

  let payload: { event?: unknown; tag?: unknown } | null = null
  try {
    const reader = request.body?.getReader()
    if (!reader) return new Response('Bad Request', { status: 400 })
    const chunks: Uint8Array[] = []
    let total = 0
    while (true) {
      const { done, value } = await reader.read()
      if (done) break
      total += value.byteLength
      if (total > 1024) {
        await reader.cancel()
        return new Response('Payload Too Large', { status: 413 })
      }
      chunks.push(value)
    }
    const merged = new Uint8Array(total)
    let offset = 0
    for (const chunk of chunks) {
      merged.set(chunk, offset)
      offset += chunk.byteLength
    }
    payload = JSON.parse(new TextDecoder().decode(merged)) as { event?: unknown; tag?: unknown }
  } catch {
    return new Response('Bad Request', { status: 400 })
  }

  if (payload?.event !== 'brew_copy') {
    return new Response('Bad Request', { status: 400 })
  }

  const tag = typeof payload.tag === 'string' && TAG_PATTERN.test(payload.tag) ? payload.tag : 'unknown'
  recordAnalyticsEvent(env, ctx, request, {
    event: 'brew_copy',
    platform: 'homebrew',
    tag,
    filename: 'brew-install-cask',
    delivery: 'web',
    bytes: 0,
  })

  return new Response(null, {
    status: 204,
    headers: { 'Cache-Control': 'no-store' },
  })
}

export default {
  async fetch(request, env, ctx): Promise<Response> {
    const url = new URL(request.url)
    if (url.pathname.startsWith('/dl/')) {
      return handleDownload(request, env, ctx, url.pathname)
    }
    if (url.pathname === '/api/event') {
      return handleClientEvent(request, env, ctx)
    }
    return env.ASSETS.fetch(request)
  },
} satisfies ExportedHandler<Cloudflare.Env>
