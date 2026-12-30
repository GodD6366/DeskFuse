import assert from 'node:assert/strict'
import test from 'node:test'
import { mkdtemp, readFile, rm } from 'node:fs/promises'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { stagePublicWithFeed } from '../scripts/update-feed.mjs'
import { parseSha256Sums, requireInstallerChecksums, selectKeysToPrune } from '../scripts/sync-r2-release.mjs'
import worker from '../worker/index.ts'

function createMockEnv({ objects = new Map(), releases = [] } = {}) {
  const records = []
  const pending = []
  const ctx = {
    waitUntil(promise) {
      pending.push(promise)
    },
  }
  return {
    records,
    ctx,
    async flush() {
      await Promise.all(pending.splice(0))
    },
    env: {
      RELEASE_REPOSITORY: 'GodD6366/DeskFuse',
      STATS_DB: {
        prepare() {
          return {
            bind(day, event, platform, tag, filename, delivery, country, bytes) {
              return {
                async run() {
                  records.push({ day, event, platform, tag, filename, delivery, country, bytes })
                },
              }
            },
          }
        },
      },
      ASSETS: {
        async fetch(input) {
          const url = new URL(typeof input === 'string' ? input : input.url)
          if (url.pathname === '/api/releases.json') {
            return new Response(JSON.stringify(releases), {
              status: 200,
              headers: { 'Content-Type': 'application/json' },
            })
          }
          return new Response('asset-ok', { status: 200 })
        },
      },
      RELEASE_BUCKET: {
        async head(key) {
          const entry = objects.get(key)
          if (!entry) return null
          return {
            size: entry.bytes.byteLength,
            httpEtag: entry.etag,
            writeHttpMetadata(headers) {
              if (entry.contentType) headers.set('Content-Type', entry.contentType)
            },
          }
        },
        async get(key, options) {
          const entry = objects.get(key)
          if (!entry) return null
          const ifNoneMatch = options?.onlyIf instanceof Headers
            ? options.onlyIf.get('if-none-match')
            : null
          if (ifNoneMatch && ifNoneMatch === entry.etag) {
            return {
              size: entry.bytes.byteLength,
              httpEtag: entry.etag,
              writeHttpMetadata(headers) {
                if (entry.contentType) headers.set('Content-Type', entry.contentType)
              },
            }
          }
          const slice = options?.range
            ? entry.bytes.subarray(
                options.range.offset,
                options.range.offset + options.range.length,
              )
            : entry.bytes
          return {
            size: entry.bytes.byteLength,
            httpEtag: entry.etag,
            body: new ReadableStream({
              start(controller) {
                controller.enqueue(slice)
                controller.close()
              },
            }),
            writeHttpMetadata(headers) {
              if (entry.contentType) headers.set('Content-Type', entry.contentType)
            },
          }
        },
      },
    },
  }
}

test('streams installer directly from R2 and records a single download row in D1', async () => {
  const bytes = new TextEncoder().encode('FAKE_ZIP_ARCHIVE_CONTENT_0123456789')
  const objects = new Map([
    [
      'releases/v0.13.5/DeskFuse-0.13.5-arm64.zip',
      { bytes, etag: '"sha-arm64"', contentType: 'application/zip' },
    ],
  ])
  const { env, ctx, records, flush } = createMockEnv({ objects })

  const resp = await worker.fetch(
    new Request('https://deskfuse.godd.cc/dl/v0.13.5/DeskFuse-0.13.5-arm64.zip'),
    env,
    ctx,
  )
  await flush()
  assert.equal(resp.status, 200)
  assert.equal(resp.headers.get('X-DeskFuse-Delivery'), 'r2')
  assert.equal(resp.headers.get('Content-Type'), 'application/zip')
  assert.equal(
    resp.headers.get('Content-Disposition'),
    'attachment; filename="DeskFuse-0.13.5-arm64.zip"',
  )
  assert.equal(await resp.text(), 'FAKE_ZIP_ARCHIVE_CONTENT_0123456789')
  assert.equal(records.length, 1)
  assert.equal(records[0].event, 'download')
  assert.equal(records[0].platform, 'macos-arm64')
  assert.equal(records[0].tag, 'v0.13.5')
  assert.equal(records[0].delivery, 'r2')
  assert.equal(records[0].bytes, bytes.byteLength)
})

test('supports HEAD, conditional 304, and partial Range 206 without double-counting mid-file resumes', async () => {
  const bytes = new TextEncoder().encode('0123456789ABCDEFGHIJ')
  const objects = new Map([
    [
      'releases/v0.13.5/DeskFuse-windows-x64-setup.exe',
      { bytes, etag: '"win-etag"' },
    ],
  ])
  const { env, ctx, records, flush } = createMockEnv({ objects })

  const headResp = await worker.fetch(
    new Request('https://deskfuse.godd.cc/dl/v0.13.5/DeskFuse-windows-x64-setup.exe', {
      method: 'HEAD',
    }),
    env,
    ctx,
  )
  await flush()
  assert.equal(headResp.status, 200)
  assert.equal(headResp.headers.get('Content-Length'), '20')
  assert.equal(records.length, 0)

  const notModified = await worker.fetch(
    new Request('https://deskfuse.godd.cc/dl/v0.13.5/DeskFuse-windows-x64-setup.exe', {
      headers: { 'If-None-Match': '"win-etag"' },
    }),
    env,
    ctx,
  )
  await flush()
  assert.equal(notModified.status, 304)
  assert.equal(records.length, 0)

  const firstChunk = await worker.fetch(
    new Request('https://deskfuse.godd.cc/dl/v0.13.5/DeskFuse-windows-x64-setup.exe', {
      headers: { Range: 'bytes=0-9' },
    }),
    env,
    ctx,
  )
  await flush()
  assert.equal(firstChunk.status, 206)
  assert.equal(firstChunk.headers.get('Content-Range'), 'bytes 0-9/20')
  assert.equal(await firstChunk.text(), '0123456789')
  assert.equal(records.length, 1)

  const secondChunk = await worker.fetch(
    new Request('https://deskfuse.godd.cc/dl/v0.13.5/DeskFuse-windows-x64-setup.exe', {
      headers: { Range: 'bytes=10-19' },
    }),
    env,
    ctx,
  )
  await flush()
  assert.equal(secondChunk.status, 206)
  assert.equal(secondChunk.headers.get('Content-Range'), 'bytes 10-19/20')
  assert.equal(await secondChunk.text(), 'ABCDEFGHIJ')
  assert.equal(records.length, 1)
})

test('falls back via 302 to GitHub Releases and counts when object is not yet in R2', async () => {
  const { env, ctx, records, flush } = createMockEnv()
  const resp = await worker.fetch(
    new Request('https://deskfuse.godd.cc/dl/v0.12.0/DeskFuse-0.12.0-x86_64.zip'),
    env,
    ctx,
  )
  await flush()
  assert.equal(resp.status, 302)
  assert.equal(
    resp.headers.get('Location'),
    'https://github.com/GodD6366/DeskFuse/releases/download/v0.12.0/DeskFuse-0.12.0-x86_64.zip',
  )
  assert.equal(resp.headers.get('Cache-Control'), 'no-store')
  assert.equal(records.length, 1)
  assert.equal(records[0].platform, 'macos-x86_64')
  assert.equal(records[0].delivery, 'github-fallback')
})

test('resolves /dl/latest/:platform from static /api/releases.json and rejects invalid paths', async () => {
  const bytes = new TextEncoder().encode('ZIP_BYTES')
  const objects = new Map([
    ['releases/v0.13.5/DeskFuse-0.13.5-arm64.zip', { bytes, etag: '"e1"' }],
  ])
  const releases = [
    {
      tag_name: 'v0.13.4',
      draft: false,
      assets: [{ name: 'DeskFuse-0.13.4-arm64.zip' }],
    },
    {
      tag_name: 'v0.13.5',
      draft: false,
      assets: [{ name: 'DeskFuse-0.13.5-arm64.zip' }],
    },
  ]
  const { env, ctx, flush } = createMockEnv({ objects, releases })

  const latestResp = await worker.fetch(
    new Request('https://deskfuse.godd.cc/dl/latest/macos-arm64'),
    env,
    ctx,
  )
  await flush()
  assert.equal(latestResp.status, 200)
  assert.equal(await latestResp.text(), 'ZIP_BYTES')

  const badTraversal = await worker.fetch(
    new Request('https://deskfuse.godd.cc/dl/v0.13.5/..%2Fsecret.txt'),
    env,
    ctx,
  )
  assert.equal(badTraversal.status, 404)
})

test('records brew_copy event via POST /api/event and rejects oversized or unknown events', async () => {
  const { env, ctx, records, flush } = createMockEnv()

  const okResp = await worker.fetch(
    new Request('https://deskfuse.godd.cc/api/event', {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ event: 'brew_copy', tag: 'v0.13.5' }),
    }),
    env,
    ctx,
  )
  await flush()
  assert.equal(okResp.status, 204)
  assert.equal(records.length, 1)
  assert.equal(records[0].event, 'brew_copy')
  assert.equal(records[0].platform, 'homebrew')

  const badEvent = await worker.fetch(
    new Request('https://deskfuse.godd.cc/api/event', {
      method: 'POST',
      body: JSON.stringify({ event: 'unknown' }),
    }),
    env,
    ctx,
  )
  assert.equal(badEvent.status, 400)

  const huge = await worker.fetch(
    new Request('https://deskfuse.godd.cc/api/event', {
      method: 'POST',
      body: 'x'.repeat(2000),
    }),
    env,
    ctx,
  )
  assert.equal(huge.status, 413)
})

test('installer mirrors require one checksum per selected asset', () => {
  const entry = 'a'.repeat(64) + '  DeskFuse-arm64.dmg'
  const assets = [{ name: 'DeskFuse-arm64.dmg' }]
  assert.throws(() => requireInstallerChecksums(assets, new Map()), /Missing/)
  assert.throws(() => parseSha256Sums(entry + '\n' + entry), /duplicate/)
  assert.throws(() => parseSha256Sums('bad  DeskFuse-arm64.dmg'), /Invalid/)
  requireInstallerChecksums(assets, parseSha256Sums(entry))
})

test('sync-r2-release helpers parse SHA256SUMS and prune only older release prefixes', () => {
  const sums = parseSha256Sums(
    'a'.repeat(64) + '  DeskFuse-0.13.5-arm64.zip\n' + 'b'.repeat(64) + ' *DeskFuse-windows-x64-setup.exe\n',
  )
  assert.equal(sums.get('DeskFuse-0.13.5-arm64.zip'), 'a'.repeat(64))
  assert.equal(sums.get('DeskFuse-windows-x64-setup.exe'), 'b'.repeat(64))

  const keys = [
    'releases/v0.13.3/DeskFuse-0.13.3-arm64.zip',
    'releases/v0.13.5/DeskFuse-0.13.5-arm64.zip',
    'releases/v0.13.4/DeskFuse-0.13.4-arm64.zip',
  ]
  assert.deepEqual(selectKeysToPrune(keys, 2), ['releases/v0.13.3/DeskFuse-0.13.3-arm64.zip'])
})

test('release site includes the complete project license even with an offline feed', async (t) => {
  const root = await mkdtemp(join(tmpdir(), 'deskfuse-site-'))
  t.after(() => rm(root, { recursive: true, force: true }))
  const staged = await stagePublicWithFeed({
    publicSourceDir: new URL('../public/api/', import.meta.url),
    stagedPublicDir: join(root, 'staged'),
    skipRemote: true,
  })
  assert.deepEqual(await readFile(join(staged, 'LICENSE.txt')), await readFile(new URL('../../LICENSE', import.meta.url)))
})
