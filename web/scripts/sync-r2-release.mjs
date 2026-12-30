/**
 * Ensure the Cloudflare R2 bucket `deskfuse-releases` exists (APAC location hint)
 * and mirror the newest release's installer assets from GitHub Releases into R2:
 *
 *   releases/<tag>/DeskFuse-<ver>-arm64.zip
 *   releases/<tag>/DeskFuse-<ver>-x86_64.zip
 *   releases/<tag>/DeskFuse-windows-x64-setup.exe
 *   releases/<tag>/DeskFuse-arm64.dmg
 *   releases/<tag>/DeskFuse-x86_64.dmg
 *
 * Verify the entire batch against SHA256SUMS before writing any R2 objects.
 * A matching byte count alone cannot verify the previous copy.
 * Old release prefixes beyond `KEEP_RELEASES` (default 10, ~1.2 GB << 10 GB R2 free
 * tier) are pruned automatically while Worker 302 fallback continues serving older tags.
 */
import { execFile } from 'node:child_process'
import { createHash } from 'node:crypto'
import { createReadStream, createWriteStream } from 'node:fs'
import { mkdtemp, readFile, rm, stat } from 'node:fs/promises'
import { tmpdir } from 'node:os'
import { dirname, join, resolve } from 'node:path'
import { Readable } from 'node:stream'
import { pipeline } from 'node:stream/promises'
import { fileURLToPath, pathToFileURL } from 'node:url'
import { promisify } from 'node:util'

const execFileAsync = promisify(execFile)
const scriptDir = dirname(fileURLToPath(import.meta.url))
const webRoot = resolve(scriptDir, '..')

const BUCKET_NAME = process.env.DESKFUSE_R2_BUCKET || 'deskfuse-releases'
const LOCATION_HINT = process.env.DESKFUSE_R2_LOCATION || 'apac'
const KEEP_RELEASES = Number.parseInt(process.env.DESKFUSE_R2_KEEP_RELEASES ?? '10', 10)
const MAX_OBJECT_BYTES = 290 * 1024 * 1024
const ASSET_PATTERN = /^DeskFuse-[0-9A-Za-z._-]+\.(?:zip|dmg|exe)$/
const TAG_PATTERN = /^v(\d+)\.(\d+)\.(\d+)$/

export function contentTypeForAsset(filename) {
  const lower = filename.toLowerCase()
  if (lower.endsWith('.zip')) return 'application/zip'
  if (lower.endsWith('.dmg')) return 'application/x-apple-diskimage'
  if (lower.endsWith('.exe')) return 'application/vnd.microsoft.portable-executable'
  return 'application/octet-stream'
}

export function parseSha256Sums(text) {
  const sums = new Map()
  for (const line of text.split('\n')) {
    const match = /^([a-f0-9]{64})\s+\*?(.+?)\s*$/.exec(line)
    if (!line.trim()) continue
    if (!match || sums.has(match[2])) throw new Error('Invalid or duplicate SHA256SUMS entry')
    sums.set(match[2], match[1])
  }
  return sums
}

export function requireInstallerChecksums(assets, sums) {
  for (const asset of assets) {
    if (!sums.has(asset.name)) throw new Error(`Missing SHA256SUMS entry for ${asset.name}`)
  }
}

function parseSemver(tag) {
  const match = TAG_PATTERN.exec(tag ?? '')
  return match ? [Number(match[1]), Number(match[2]), Number(match[3])] : null
}

function compareSemverDesc(leftTag, rightTag) {
  const a = parseSemver(leftTag)
  const b = parseSemver(rightTag)
  if (!a || !b) return (a ? 0 : 1) - (b ? 0 : 1)
  return b[0] - a[0] || b[1] - a[1] || b[2] - a[2]
}

export function selectKeysToPrune(keys, keepReleases = KEEP_RELEASES) {
  if (!Number.isFinite(keepReleases) || keepReleases < 1) return []
  const byTag = new Map()
  for (const key of keys) {
    const match = /^releases\/(v\d+\.\d+\.\d+)\//.exec(key)
    if (!match) continue
    const tag = match[1]
    const list = byTag.get(tag) ?? []
    list.push(key)
    byTag.set(tag, list)
  }
  const sortedTags = [...byTag.keys()].sort(compareSemverDesc)
  const expiredTags = sortedTags.slice(keepReleases)
  return expiredTags.flatMap((tag) => byTag.get(tag) ?? [])
}

async function sha256File(filePath) {
  const hash = createHash('sha256')
  for await (const chunk of createReadStream(filePath)) {
    hash.update(chunk)
  }
  return hash.digest('hex')
}

async function runCf(args) {
  const cfBin = resolve(webRoot, 'node_modules/.bin/cf')
  const { stdout } = await execFileAsync(cfBin, args, {
    cwd: webRoot,
    env: { ...process.env, CF_SEND_TELEMETRY: 'false' },
    maxBuffer: 16 * 1024 * 1024,
  })
  return stdout.trim() ? JSON.parse(stdout) : null
}

function unwrapItems(payload, nestedKey) {
  if (Array.isArray(payload)) return payload
  if (payload && Array.isArray(payload[nestedKey])) return payload[nestedKey]
  if (payload?.result && Array.isArray(payload.result)) return payload.result
  if (payload?.result && Array.isArray(payload.result[nestedKey])) return payload.result[nestedKey]
  return []
}

async function ensureBucketExists() {
  const payload = await runCf(['r2', 'buckets', 'list'])
  const buckets = unwrapItems(payload, 'buckets')
  if (buckets.some((bucket) => bucket?.name === BUCKET_NAME)) {
    return
  }
  console.log(`creating R2 bucket ${BUCKET_NAME} (locationHint=${LOCATION_HINT})`)
  await runCf(['r2', 'buckets', 'create', '--name', BUCKET_NAME, '--location-hint', LOCATION_HINT])
}

async function listObjects(prefix) {
  const objects = []
  let cursor = ''
  while (true) {
    const args = ['r2', 'objects', 'list', '--bucket-name', BUCKET_NAME, '--per-page', '1000']
    if (prefix) args.push('--prefix', prefix)
    if (cursor) args.push('--cursor', cursor)
    const payload = await runCf(args)
    objects.push(...unwrapItems(payload, 'objects'))
    const nextCursor = payload?.result_info?.cursor || payload?.cursor || ''
    const isTruncated = Boolean(payload?.result_info?.is_truncated ?? payload?.is_truncated)
    if (!isTruncated || !nextCursor || nextCursor === cursor) break
    cursor = nextCursor
  }
  return objects
}

function githubHeaders(extra = {}) {
  const headers = {
    Accept: 'application/vnd.github+json',
    'User-Agent': 'deskfuse-r2-sync',
    'X-GitHub-Api-Version': '2022-11-28',
    ...extra,
  }
  if (process.env.GITHUB_TOKEN) {
    headers.Authorization = `Bearer ${process.env.GITHUB_TOKEN}`
  }
  return headers
}

async function fetchNewestRelease(repository, requestedTag) {
  const url = requestedTag
    ? `https://api.github.com/repos/${repository}/releases/tags/${encodeURIComponent(requestedTag)}`
    : `https://api.github.com/repos/${repository}/releases?per_page=20`
  const response = await fetch(url, { headers: githubHeaders() })
  if (!response.ok) {
    throw new Error(`GitHub Releases API returned ${response.status} ${response.statusText}`)
  }
  const payload = await response.json()
  if (requestedTag) return payload
  const candidates = (Array.isArray(payload) ? payload : [])
    .filter(
      (release) =>
        !release?.draft &&
        parseSemver(release?.tag_name) &&
        release.assets?.some((asset) => asset.name === 'SHA256SUMS' && asset.state === 'uploaded'),
    )
    .sort((a, b) => compareSemverDesc(a.tag_name, b.tag_name))
  return candidates[0] ?? null
}

async function downloadToFile(url, destinationPath) {
  const response = await fetch(url, {
    headers: githubHeaders({ Accept: 'application/octet-stream' }),
    redirect: 'follow',
  })
  if (!response.ok || !response.body) {
    throw new Error(`failed to download ${url}: ${response.status} ${response.statusText}`)
  }
  await pipeline(Readable.fromWeb(response.body), createWriteStream(destinationPath))
}

async function main() {
  if (!process.env.CLOUDFLARE_API_TOKEN) {
    console.log('skipping R2 release sync: CLOUDFLARE_API_TOKEN is not set')
    return
  }

  const tagArgIndex = process.argv.indexOf('--tag')
  const requestedTag = tagArgIndex >= 0 ? process.argv[tagArgIndex + 1] : undefined
  const localDirIndex = process.argv.indexOf('--local-dir')
  const localDir = localDirIndex >= 0 && process.argv[localDirIndex + 1]
    ? resolve(process.cwd(), process.argv[localDirIndex + 1])
    : null

  const distribution = JSON.parse(
    await readFile(resolve(webRoot, 'src/config/distribution.json'), 'utf8'),
  )
  const release = await fetchNewestRelease(distribution.release_repository, requestedTag)
  if (!release?.tag_name || !parseSemver(release.tag_name)) {
    console.log('no installable release found to sync to R2')
    return
  }

  const tag = release.tag_name
  const assets = (release.assets ?? []).filter(
    (asset) =>
      asset?.state === 'uploaded' &&
      ASSET_PATTERN.test(asset.name ?? '') &&
      asset.size > 0 &&
      asset.size <= MAX_OBJECT_BYTES,
  )
  if (assets.length === 0) {
    console.log(`release ${tag} has no installer assets under ${MAX_OBJECT_BYTES} bytes`)
    return
  }

  const sumsAsset = (release.assets ?? []).find(
    (asset) => asset?.name === 'SHA256SUMS' && asset?.browser_download_url,
  )
  let expectedSums = new Map()
  if (localDir) {
    try {
      expectedSums = parseSha256Sums(await readFile(join(localDir, 'SHA256SUMS'), 'utf8'))
    } catch (error) {
      if (error.code !== 'ENOENT') throw error
    }
  }
  if (expectedSums.size === 0 && sumsAsset) {
    const sumsResp = await fetch(sumsAsset.browser_download_url, {
      headers: githubHeaders({ Accept: 'application/octet-stream' }),
      redirect: 'follow',
    })
    if (!sumsResp.ok) {
      throw new Error(`failed to fetch SHA256SUMS for ${tag}: ${sumsResp.status}`)
    }
    expectedSums = parseSha256Sums(await sumsResp.text())
  }

  requireInstallerChecksums(assets, expectedSums)
  const scratchDir = await mkdtemp(join(tmpdir(), 'deskfuse-r2-'))
  let uploaded = 0
  const verified = []
  try {
    for (const asset of assets) {
      let sourcePath = localDir ? join(localDir, asset.name) : ''
      let hasLocal = false
      if (sourcePath) {
        try {
          const info = await stat(sourcePath)
          hasLocal = info.isFile() && info.size === asset.size
        } catch {}
      }
      if (!hasLocal) {
        sourcePath = join(scratchDir, asset.name)
        await downloadToFile(asset.browser_download_url, sourcePath)
      }

      const expectedSha = expectedSums.get(asset.name)
      const actualSha = await sha256File(sourcePath)
      if (actualSha !== expectedSha) {
        throw new Error(`SHA-256 mismatch for ${asset.name}: expected ${expectedSha}, got ${actualSha}`)
      }

      verified.push({ name: asset.name, sourcePath })
    }

    await ensureBucketExists()
    for (const { name, sourcePath } of verified) {
      const key = `releases/${tag}/${name}`
      const info = await stat(sourcePath)
      await runCf([
        'r2',
        'objects',
        'put',
        key,
        '--bucket-name',
        BUCKET_NAME,
        '--file',
        sourcePath,
        '--content-type',
        contentTypeForAsset(name),
        '--content-length',
        String(info.size),
      ])
      uploaded += 1
      console.log(`uploaded R2 object ${key} (${Math.round(info.size / 1024 / 1024)} MiB)`)
    }
  } finally {
    await rm(scratchDir, { recursive: true, force: true })
  }

  const allObjects = await listObjects('releases/')
  const keysToPrune = selectKeysToPrune(
    allObjects.map((item) => item?.key).filter(Boolean),
    KEEP_RELEASES,
  )
  if (keysToPrune.length > 0) {
    for (let i = 0; i < keysToPrune.length; i += 500) {
      const batch = keysToPrune.slice(i, i + 500)
      await runCf([
        'r2',
        'objects',
        'bulk-delete',
        '--bucket-name',
        BUCKET_NAME,
        '--body',
        JSON.stringify(batch),
        '--force',
      ])
    }
    console.log(`pruned ${keysToPrune.length} expired R2 objects (keepReleases=${KEEP_RELEASES})`)
  }

  console.log(`R2 sync complete for ${tag}: ${uploaded} uploaded`)
}

const isMain =
  typeof process.argv[1] === 'string' &&
  import.meta.url === pathToFileURL(resolve(process.argv[1])).href

if (isMain) {
  await main()
}
