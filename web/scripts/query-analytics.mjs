/**
 * 后台私享下载统计查询脚本（不在前端页面公开任何统计数据）：
 * 1. 汇总 GitHub Releases 各平台安装包官方累计 `download_count`；
 * 2. 通过 Cloudflare D1 (`deskfuse-stats`) 查询官网边缘下载量与 Homebrew 命令复制次数。
 *
 * 用法：
 *   npm --prefix web run stats
 *   DAYS=7 npm --prefix web run stats
 */
import { execFile } from 'node:child_process'
import { readFile } from 'node:fs/promises'
import { dirname, resolve } from 'node:path'
import { fileURLToPath } from 'node:url'
import { promisify } from 'node:util'

const execFileAsync = promisify(execFile)
const scriptDir = dirname(fileURLToPath(import.meta.url))
const webRoot = resolve(scriptDir, '..')
const days = Math.max(1, Math.min(365, Number.parseInt(process.env.DAYS ?? '30', 10) || 30))
const D1_DB_ID = 'defcf50c-b652-4c66-9769-bd1cfb5ae773'
const DEFAULT_ACCOUNT_ID = 'e7d368a9737267bcd5d6a16bb6f74aa7'

const distribution = JSON.parse(
  await readFile(resolve(webRoot, 'src/config/distribution.json'), 'utf8'),
)

async function queryGitHubDownloadCounts() {
  const headers = {
    Accept: 'application/vnd.github+json',
    'User-Agent': 'deskfuse-stats-cli',
  }
  if (process.env.GITHUB_TOKEN) {
    headers.Authorization = `Bearer ${process.env.GITHUB_TOKEN}`
  }
  const resp = await fetch(
    `https://api.github.com/repos/${distribution.release_repository}/releases?per_page=15`,
    { headers },
  )
  if (!resp.ok) {
    console.warn(`GitHub Releases API: ${resp.status} ${resp.statusText}`)
    return
  }
  const releases = await resp.json()
  const rows = []
  let grandTotal = 0
  for (const rel of releases) {
    if (rel?.draft) continue
    let macArm = 0
    let macIntel = 0
    let win = 0
    for (const asset of rel.assets ?? []) {
      const name = (asset.name ?? '').toLowerCase()
      if (!/\.(zip|dmg|exe)$/.test(name)) continue
      const count = Number(asset.download_count ?? 0)
      if (name.includes('arm64')) macArm += count
      else if (name.includes('x86_64')) macIntel += count
      else if (name.endsWith('.exe')) win += count
    }
    const total = macArm + macIntel + win
    grandTotal += total
    rows.push({
      tag: rel.tag_name,
      published: (rel.published_at ?? '').slice(0, 10),
      'macOS arm64': macArm,
      'macOS Intel': macIntel,
      'Windows x64': win,
      total,
    })
  }
  console.log(`\n=== GitHub Releases 累计安装包下载（最近 ${rows.length} 个版本，合计 ${grandTotal}） ===`)
  console.table(rows)
}

async function queryD1Stats() {
  const cfBin = resolve(webRoot, 'node_modules/.bin/cf')
  const cutoff = new Date(Date.now() - days * 86_400_000).toISOString().slice(0, 10)
  const sql = `SELECT event, platform, tag, delivery, SUM(count) AS count, ROUND(SUM(bytes) / 1048576.0, 1) AS total_mib FROM download_counts WHERE day >= '${cutoff}' GROUP BY event, platform, tag, delivery ORDER BY count DESC LIMIT 50;`
  try {
    const { stdout } = await execFileAsync(cfBin, ['d1', 'query', D1_DB_ID, '--sql', sql], {
      cwd: webRoot,
      env: {
        ...process.env,
        CLOUDFLARE_ACCOUNT_ID: process.env.CLOUDFLARE_ACCOUNT_ID || DEFAULT_ACCOUNT_ID,
        CF_SEND_TELEMETRY: 'false',
      },
    })
    const parsed = JSON.parse(stdout)
    const list = Array.isArray(parsed) ? parsed : (parsed?.result ?? [])
    const rows = list[0]?.results ?? []
    console.log(`\n=== Cloudflare 官网边缘下载与 Homebrew 复制（自 ${cutoff} 起） ===`)
    if (!rows.length) {
      console.log('暂无官网下载记录。')
      return
    }
    console.table(rows)
  } catch (error) {
    console.log(
      `\n提示：本机未登录 cf 或未设置 CLOUDFLARE_API_TOKEN，无法直接读取 D1（${error.message.split('\n')[0]}）。可运行 cf auth login 或在 Cloudflare Dashboard -> Storage & Databases -> D1 -> deskfuse-stats 查看。`,
    )
  }
}

await queryGitHubDownloadCounts()
await queryD1Stats()
