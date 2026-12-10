<script setup lang="ts">
import GlyphIcon from '../GlyphIcon.vue'
import { useCopy } from '../../composables/useCopy'
import { useDownloads } from '../../composables/useDownloads'
import { HOMEBREW_SCRIPT } from '../../config/install'
import { REPOSITORY_URL } from '../../config/distribution'

const { tag, prerelease, releaseUrl, arm64, intel, windows, arm64Size, intelSize, windowsSize, date } =
  useDownloads()
const { copied, copy } = useCopy()
const releasesUrl = `${REPOSITORY_URL}/releases`
const kindLabel = (kind: 'zip' | 'dmg') => (kind === 'dmg' ? 'DMG' : 'ZIP')
const BREW = HOMEBREW_SCRIPT.replace(/ --cask (\S+)/g, ' --cask \\\n  $1')

function copyBrewCommand() {
  void copy(BREW)
  try {
    const endpoint = new URL('api/event', document.baseURI).toString()
    const body = JSON.stringify({ event: 'brew_copy', tag: tag.value })
    if (typeof navigator.sendBeacon === 'function') {
      navigator.sendBeacon(endpoint, new Blob([body], { type: 'application/json' }))
    } else {
      void fetch(endpoint, {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body,
        keepalive: true,
      })
    }
  } catch {
    // 后台遥测失败不影响用户复制命令
  }
}

const steps = [
  { title: '下载并打开', body: '按自己的电脑选好安装包，装完打开就行。' },
  { title: '按需给权限', body: '用到哪项功能再给哪项权限，用不上的先跳过就行。' },
  { title: '一键添加配对', body: '同一局域网打开就能看到对方，在这台点「添加」，另一台弹窗点「允许」就连通了。' },
]
</script>

<template>
  <section id="download" class="section dl">
    <div class="page">
      <div class="dl__head reveal">
        <p class="tag">下载</p>
        <h2>现在，把你的电脑<br /><span>连起来</span>。</h2>
        <p class="dl__ver tnum">
          <a :href="releaseUrl" target="_blank" rel="noopener">{{ tag }}{{ prerelease ? ' · 预览版' : '' }} ↗</a>
          <span v-if="date">{{ date }}</span>
          <span>支持 macOS 14+ 与 Windows 11</span>
        </p>
      </div>

      <div class="dl__panel stage-sheet reveal">
        <div class="dl__choices">
          <a class="dl__card porcelain is-selected" :href="arm64.url">
            <span class="dl__chip">推荐</span>
            <span class="dl__os"><GlyphIcon name="apple" :size="18" />macOS</span>
            <strong>Apple 芯片</strong>
            <small class="tnum">M1 / M2 / M3 / M4 系列 · {{ kindLabel(arm64.kind) }}<template v-if="arm64Size"> · {{ arm64Size }}</template></small>
            <span class="dl__go"><GlyphIcon name="download" :size="18" />下载</span>
          </a>
          <a class="dl__card porcelain" :href="intel.url">
            <span class="dl__os"><GlyphIcon name="apple" :size="18" />macOS</span>
            <strong>Intel 芯片</strong>
            <small class="tnum">旧款 Intel Mac · {{ kindLabel(intel.kind) }}<template v-if="intelSize"> · {{ intelSize }}</template></small>
            <span class="dl__go"><GlyphIcon name="download" :size="18" />下载</span>
          </a>
          <a class="dl__card porcelain" :href="windows.url">
            <span class="dl__os"><GlyphIcon name="windows" :size="17" />Windows</span>
            <strong>Windows x64</strong>
            <small class="tnum">Windows 11（64 位）· 安装包<template v-if="windowsSize"> · {{ windowsSize }}</template></small>
            <span class="dl__go"><GlyphIcon name="download" :size="18" />下载</span>
          </a>
        </div>

        <div class="dl__brew">
          <div class="dl__term">
            <pre><code><template v-for="(line, i) in BREW.split('\n')" :key="i"><span v-if="!line.startsWith(' ')" class="dl__prompt" aria-hidden="true">$ </span>{{ line }}
</template></code></pre>
          </div>
          <button type="button" class="btn btn--glass btn--small dl__copy" @click="copyBrewCommand">
            <GlyphIcon :name="copied ? 'check' : 'copy'" :size="15" />{{ copied ? '已复制' : '复制 Homebrew 命令' }}
          </button>
        </div>

        <ul class="dl__notes">
          <li>
            Windows 版目前还没买商业代码证书，第一次打开系统可能会拦一下，点「更多信息 → 仍要运行」即可。安装包校验码（SHA-256）见
            <a class="link" :href="releasesUrl" target="_blank" rel="noopener">Release 页面</a>。
          </li>
          <li>
            Homebrew 目前仅支持 Apple 芯片（早先装过旧版 tap 的用户，先跑一下 <code>brew untap godd6366/deskfuse</code>）。
          </li>
        </ul>
      </div>

      <ol class="dl__steps">
        <li v-for="(s, i) in steps" :key="s.title" class="porcelain reveal">
          <span class="tnum">0{{ i + 1 }}</span>
          <h3>{{ s.title }}</h3>
          <p>{{ s.body }}</p>
        </li>
      </ol>
    </div>
  </section>
</template>

<style scoped>
.dl__head {
  display: grid;
  justify-items: center;
  gap: 16px;
  text-align: center;
}

.dl__head h2 {
  font-size: var(--t-h1);
  line-height: 1.06;
}

.dl__head h2 span {
  color: var(--accent);
}

.dl__ver {
  display: flex;
  flex-wrap: wrap;
  justify-content: center;
  gap: 6px 18px;
  color: var(--text-3);
  font-size: 0.8125rem;
}

.dl__ver a {
  color: var(--text);
  font-weight: 500;
  text-decoration: none;
}

.dl__ver a:hover {
  color: var(--accent);
}

.dl__panel {
  margin-top: clamp(32px, 4.5vw, 52px);
  padding: clamp(18px, 2.6vw, 28px);
}

.dl__choices {
  display: grid;
  grid-template-columns: repeat(3, minmax(0, 1fr));
  gap: 14px;
}

.dl__card {
  position: relative;
  display: grid;
  align-content: start;
  gap: 6px;
  min-height: 178px;
  padding: 22px;
  text-decoration: none;
}

.dl__os {
  display: inline-flex;
  align-items: center;
  gap: 6px;
  color: var(--text-3);
  font-family: var(--font-mono);
  font-size: 0.72rem;
}

.dl__card strong {
  font-size: 1.3rem;
  font-weight: 600;
  letter-spacing: -0.015em;
}

.dl__card small {
  color: var(--text-2);
  font-size: 0.75rem;
  line-height: 1.5;
}

.dl__chip {
  position: absolute;
  top: 18px;
  right: 18px;
  padding: 2px 10px;
  border-radius: 999px;
  background: var(--accent);
  color: #ffffff;
  font-size: 0.7rem;
  font-weight: 600;
}

.dl__go {
  display: inline-flex;
  align-items: center;
  gap: 7px;
  align-self: end;
  margin-top: 22px;
  color: var(--accent);
  font-size: 0.9rem;
  font-weight: 600;
}

.dl__card:active {
  transform: scale(0.985);
}

@media (hover: hover) and (pointer: fine) {
  .dl__card:hover {
    border-color: var(--accent-border);
    box-shadow: var(--shadow-card-hover);
    transform: translateY(-2px);
  }
}

.dl__brew {
  display: flex;
  flex-wrap: wrap;
  align-items: center;
  justify-content: space-between;
  gap: 12px;
  margin-top: 16px;
  padding: 15px 16px 15px 20px;
  border: 1px solid var(--line);
  border-radius: 14px;
  background: var(--well);
}

.dl__term {
  min-width: 0;
  max-width: 100%;
  overflow-x: auto;
}

.dl__term pre {
  margin: 0;
  color: var(--text);
  font-family: var(--font-mono);
  font-size: 0.8rem;
  line-height: 1.75;
  white-space: pre;
}

.dl__prompt {
  color: var(--accent);
  user-select: none;
}

.dl__notes {
  display: grid;
  gap: 6px;
  margin-top: 14px;
  padding: 0 4px;
  list-style: none;
  color: var(--text-3);
  font-size: 0.78rem;
  line-height: 1.65;
}

.dl__notes code {
  padding: 1px 5px;
  border: 1px solid var(--line);
  border-radius: 5px;
  background: var(--stage-subtle);
  color: var(--text-2);
  font-family: var(--font-mono);
  overflow-wrap: anywhere;
}

.dl__steps {
  display: grid;
  grid-template-columns: repeat(3, minmax(0, 1fr));
  gap: 16px;
  margin-top: 24px;
  padding: 0;
  list-style: none;
}

.dl__steps li {
  display: grid;
  align-content: start;
  gap: 8px;
  padding: 22px;
}

.dl__steps span {
  color: var(--accent);
  font-size: 0.8125rem;
  font-weight: 600;
}

.dl__steps h3 {
  font-size: 1.0625rem;
}

.dl__steps p {
  color: var(--text-2);
  font-size: 0.9rem;
  line-height: 1.65;
}

@media (max-width: 760px) {
  .dl__term pre {
    font-size: 0.74rem;
  }

  .dl__choices,
  .dl__steps {
    grid-template-columns: 1fr;
  }

  .dl__card {
    min-height: 0;
  }
}
</style>
