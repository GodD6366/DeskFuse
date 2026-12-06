<script setup lang="ts">
import GlyphIcon from '../GlyphIcon.vue'
import { useCopy } from '../../composables/useCopy'
import { useDownloads } from '../../composables/useDownloads'
import { HOMEBREW_SCRIPT } from '../../config/install'
import { REPOSITORY_URL } from '../../config/distribution'

const { tag, prerelease, releaseUrl, arm64, intel, arm64Size, intelSize, date } = useDownloads()
const { copied, copy } = useCopy()
const releasesUrl = `${REPOSITORY_URL}/releases`
const kindLabel = (kind: 'zip' | 'dmg') => (kind === 'dmg' ? 'DMG' : 'ZIP')
/** 每条命令在 cask 名前换行，手机上也不用横向滚动；仍是可直接粘贴执行的 shell。 */
const BREW = HOMEBREW_SCRIPT.replace(/ --cask (\S+)/g, ' --cask \\\n  $1')

const steps = [
  { title: '下载并打开', body: '按电脑选择安装包，打开后按安装窗口的提示操作。' },
  { title: '允许所需权限', body: '按实际使用的功能逐项允许，不需要的权限可以不开启。' },
  { title: '在两端确认配对', body: '在附近设备里点「添加」，并在两台电脑上分别确认。' },
]
</script>

<template>
  <section id="download" class="section dl">
    <div class="page">
      <div class="dl__head reveal">
        <p class="tag">下载</p>
        <h2>现在，把你的电脑<br /><span>连起来</span>。</h2>
        <p class="dl__ver">
          <a :href="releaseUrl" target="_blank" rel="noopener">{{ tag }}{{ prerelease ? ' 预发行' : '' }} ↗</a>
          <span v-if="date">{{ date }}</span>
          <span>macOS 14 及更新</span>
        </p>
      </div>

      <div class="dl__choices">
        <a class="dl__card reveal" :href="arm64.url">
          <span class="dl__chip">推荐</span>
          <strong>Apple 芯片</strong>
          <small>M 系列 · {{ kindLabel(arm64.kind) }}<template v-if="arm64Size"> · {{ arm64Size }}</template></small>
          <span class="dl__go"><GlyphIcon name="download" :size="20" />下载</span>
        </a>
        <a class="dl__card reveal" :href="intel.url">
          <strong>Intel 芯片</strong>
          <small>{{ kindLabel(intel.kind) }}<template v-if="intelSize"> · {{ intelSize }}</template></small>
          <span class="dl__go"><GlyphIcon name="download" :size="20" />下载</span>
        </a>
        <div class="dl__card dl__card--soon reveal" aria-disabled="true">
          <strong>Windows x64</strong>
          <small>客户端正在开发</small>
          <span class="dl__go">即将推出</span>
        </div>
      </div>

      <div class="dl__brew reveal">
        <div class="dl__term">
          <pre><code><template v-for="(line, i) in BREW.split('\n')" :key="i"><span v-if="!line.startsWith(' ')" class="dl__prompt" aria-hidden="true">$ </span>{{ line }}
</template></code></pre>
        </div>
        <button type="button" class="btn btn--ghost btn--small" @click="copy(BREW)">
          <GlyphIcon :name="copied ? 'check' : 'copy'" :size="16" />{{ copied ? '已复制' : '复制 Homebrew 命令' }}
        </button>
      </div>
      <p class="dl__fine">
        Homebrew 仅支持 Apple 芯片。旧 tap 用户先执行 <code>brew untap godd6366/deskfuse</code>。签名状态与安装指引以
        <a class="link" :href="releasesUrl" target="_blank" rel="noopener">Release 说明</a>为准。
      </p>

      <ol class="dl__steps">
        <li v-for="(s, i) in steps" :key="s.title" class="reveal">
          <span>0{{ i + 1 }}</span>
          <h3>{{ s.title }}</h3>
          <p>{{ s.body }}</p>
        </li>
      </ol>
    </div>
  </section>
</template>

<style scoped>
.dl {
  border-top: 1px solid var(--line);
  background: radial-gradient(80% 60% at 50% 0%, rgb(200 255 46 / 7%), transparent 70%);
}

.dl__head {
  display: grid;
  justify-items: center;
  gap: 18px;
  text-align: center;
}

.dl__head h2 {
  font-size: var(--t-h1);
  line-height: 1.04;
}

.dl__head h2 span {
  color: var(--signal);
}

.dl__ver {
  display: flex;
  flex-wrap: wrap;
  justify-content: center;
  gap: 6px 18px;
  color: var(--text-3);
  font-family: var(--font-mono);
  font-size: 0.8125rem;
}

.dl__ver a {
  color: var(--text);
  text-decoration: none;
}

.dl__ver a:hover {
  color: var(--signal);
}

.dl__choices {
  display: grid;
  grid-template-columns: repeat(3, minmax(0, 1fr));
  gap: 14px;
  margin-top: clamp(40px, 6vw, 72px);
}

.dl__card {
  position: relative;
  display: grid;
  gap: 6px;
  min-height: 168px;
  padding: 24px;
  border: 1px solid var(--line-2);
  border-radius: 18px;
  background: var(--panel);
  text-decoration: none;
  transition:
    border-color 0.2s var(--ease),
    transform 0.2s var(--ease),
    background-color 0.2s var(--ease);
}

.dl__card strong {
  font-size: 1.375rem;
  font-weight: 600;
}

.dl__card small {
  color: var(--text-3);
  font-family: var(--font-mono);
  font-size: 0.75rem;
}

.dl__chip {
  position: absolute;
  top: 20px;
  right: 20px;
  padding: 2px 10px;
  border-radius: 999px;
  background: var(--signal);
  color: var(--signal-ink);
  font-size: 0.6875rem;
  font-weight: 600;
}

.dl__go {
  display: inline-flex;
  align-items: center;
  gap: 8px;
  align-self: end;
  margin-top: 18px;
  color: var(--signal);
  font-size: 0.9375rem;
  font-weight: 500;
}

.dl__card:active {
  transform: scale(0.985);
}

.dl__card--soon {
  border-style: dashed;
  background: transparent;
  color: var(--text-2);
}

.dl__card--soon .dl__go {
  color: var(--text-3);
}

.dl__card--soon:active {
  transform: none;
}

@media (hover: hover) and (pointer: fine) {
  .dl__card:not(.dl__card--soon):hover {
    border-color: var(--signal);
    background: #12160f;
    transform: translateY(-3px);
  }
}

.dl__brew {
  display: flex;
  flex-wrap: wrap;
  align-items: flex-end;
  justify-content: space-between;
  gap: 12px;
  margin-top: 18px;
  padding: 16px 16px 16px 20px;
  border: 1px solid var(--line);
  border-radius: 14px;
  background: #050607;
}

.dl__term {
  min-width: 0;
  max-width: 100%;
  overflow-x: auto;
}

.dl__term pre {
  margin: 0;
  color: var(--text-2);
  font-family: var(--font-mono);
  font-size: 0.8125rem;
  line-height: 1.8;
  white-space: pre;
}

.dl__prompt {
  color: var(--signal);
  user-select: none;
}

.dl__fine {
  margin-top: 12px;
  color: var(--text-3);
  font-size: 0.75rem;
  line-height: 1.7;
}

.dl__fine code {
  font-family: var(--font-mono);
  overflow-wrap: anywhere;
}

.dl__steps {
  display: grid;
  grid-template-columns: repeat(3, minmax(0, 1fr));
  gap: clamp(20px, 3vw, 40px);
  margin-top: clamp(56px, 7vw, 88px);
  padding: 0;
  list-style: none;
}

.dl__steps li {
  display: grid;
  gap: 8px;
}

.dl__steps span {
  color: var(--signal);
  font-family: var(--font-mono);
  font-size: 0.875rem;
}

.dl__steps h3 {
  font-size: 1.125rem;
}

.dl__steps p {
  color: var(--text-2);
  font-size: 0.9375rem;
  line-height: 1.7;
}

@media (max-width: 760px) {
  .dl__term pre {
    font-size: 0.75rem;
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
