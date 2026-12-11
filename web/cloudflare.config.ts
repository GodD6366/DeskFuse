import { bindings, defineConfig, triggers } from 'cf/config'
import distribution from './src/config/distribution.json' with { type: 'json' }
import * as entrypoint from './worker/index.ts' with { type: 'cf-worker' }

export default defineConfig({
  worker: {
    name: 'deskfuse-site',
    compatibilityDate: '2026-12-10',
    entrypoint,
    assets: {
      htmlHandling: 'auto-trailing-slash',
      notFoundHandling: 'none',
      runWorkerFirst: ['/dl/*', '/api/event'],
    },
    triggers: [
      triggers.fetch({
        pattern: 'deskfuse.godd.cc/*',
        zone: 'godd.cc',
      }),
    ],
    observability: {
      enabled: true,
      logs: {
        enabled: true,
        headSamplingRate: 1,
        invocationLogs: true,
        persist: true,
      },
      traces: {
        enabled: true,
        headSamplingRate: 0.1,
        persist: true,
      },
    },
    env: {
      ASSETS: bindings.assets(),
      RELEASE_BUCKET: bindings.r2({ name: 'deskfuse-releases' }),
      STATS_DB: bindings.d1({
        id: 'defcf50c-b652-4c66-9769-bd1cfb5ae773',
        name: 'deskfuse-stats',
      }),
      RELEASE_REPOSITORY: bindings.text(distribution.release_repository),
    },
  },
})
