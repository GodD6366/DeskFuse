import { cloudflare } from '@cloudflare/vite-plugin'
import vue from '@vitejs/plugin-vue'
import { defineConfig, type Plugin } from 'vite'
import { stagePublicWithFeed } from './scripts/update-feed.mjs'

const BEACON_TOKEN_PATTERN = /^[a-f0-9]{32}$/i

const globalStageCache = globalThis as typeof globalThis & {
  __deskfuseStagedPublicPromise?: Promise<string>
}

function deskfuseSiteBuildPlugin(): Plugin {
  return {
    name: 'deskfuse-site-build',
    async config(_, { command }) {
      if (command !== 'build') return undefined
      globalStageCache.__deskfuseStagedPublicPromise ??= stagePublicWithFeed()
      const stagedDir = await globalStageCache.__deskfuseStagedPublicPromise
      return {
        publicDir: stagedDir,
      }
    },
    transformIndexHtml(html) {
      const token = (
        process.env.CF_WEB_ANALYTICS_TOKEN ||
        process.env.VITE_CF_WEB_ANALYTICS_TOKEN ||
        ''
      ).trim()
      if (!token || !BEACON_TOKEN_PATTERN.test(token)) return html
      const beaconTag = `  <script type="module" src="https://static.cloudflareinsights.com/beacon.min.js" data-cf-beacon='{"token": "${token}"}'></script>\n</body>`
      return html.replace('</body>', beaconTag)
    },
  }
}

export default defineConfig({
  plugins: [deskfuseSiteBuildPlugin(), vue(), cloudflare()],
  base: './',
  // 只有本次构建会把 Worker 部署上去时，下载按钮才指向同源 `/dl/` 网关。
  define: {
    'import.meta.env.VITE_EDGE_DOWNLOADS': JSON.stringify(
      process.env.CF_EDGE_DOWNLOADS === '1' ? '1' : '0',
    ),
  },
})
