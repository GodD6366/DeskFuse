/**
 * 后台私享下载统计查询脚本（不在前端页面公开任何统计数据）：
 * 1. 汇总 GitHub Releases 各平台安装包官方累计 `download_count`；
 * 2. 若设置了 `CLOUDFLARE_API_TOKEN` 与 `CLOUDFLARE_ACCOUNT_ID`，同时查询
 *    Workers Analytics Engine (`deskfuse_analytics`) 最近 N 天（默认 30 天）
 *    边缘下载量与 Homebrew 命令复制次数。
 *
 * 用法：
 *   npm --prefix web run stats
 *   DAYS=7 npm --prefix web run stats
 */
import { readFile } from 'node:fs/promises'
import { dirname, resolve } from 'node:path'
import { fileURLToPath } from 'node:url'

const scriptDir = dirname(fileURLToPath(import.meta.url))
const webRoot = resolve(scriptDir, '..')
const days = Math.max(1, Math.min(90, Number.parseInt(process.env.DAYS ?? '30', 10) || 30))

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

async function queryWorkersAnalyticsEngine() {
  const token = process.env.CLOUDFLARE_API_TOKEN
  const accountId = process.env.CLOUDFLARE_ACCOUNT_ID
  if (!token || !accountId) {
    console.log(
      '\n提示：设置 CLOUDFLARE_API_TOKEN 与 CLOUDFLARE_ACCOUNT_ID 后，可在此同时查询 Cloudflare R2 边缘下载与 Homebrew 复制统计；也可直接在 Cloudflare Dashboard -> Web Analytics / Workers Observability 查看。',
    )
    return
  }

  const sql = `
    SELECT
      blob1 AS event,
      blob2 AS platform,
      blob3 AS tag,
      blob5 AS delivery,
      SUM(_sample_interval * double1) AS count
    FROM deskfuse_analytics
    WHERE timestamp >= NOW() - INTERVAL '${days}' DAY
    GROUP BY event, platform, tag, delivery
    ORDER BY count DESC
    LIMIT 50
  `
  const resp = await fetch(
    `https://api.cloudflare.com/client/v4/accounts/${accountId}/analytics_engine/sql`,
    {
      method: 'POST',
      headers: { Authorization: `Bearer ${token}` },
      body: sql,
    },
  )
  if (!resp.ok) {
    const body = await resp.text()
    console.warn(`Workers Analytics Engine SQL 查询返回 ${resp.status}: ${body}`)
    return
  }
  const payload = await resp.json()
  console.log(`\n=== Cloudflare 官网边缘下载与 Homebrew 复制（最近 ${days} 天） ===`)
  if (!payload?.data?.length) {
    console.log('暂无事件记录（首次部署并产生下载后自动创建数据集）。')
    return
  }
  console.table(payload.data)
}

await queryGitHubDownloadCounts()
await queryWorkersAnalyticsEngine()
