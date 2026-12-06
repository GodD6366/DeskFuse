<script setup lang="ts">
import { computed, onMounted, ref } from 'vue'
import GlyphIcon from '../GlyphIcon.vue'
import ClipboardLab from './lab/ClipboardLab.vue'
import FilesLab from './lab/FilesLab.vue'
import MicLab from './lab/MicLab.vue'
import RemoteLab from './lab/RemoteLab.vue'

interface Experiment {
  id: string
  name: string
  icon: string
  badge?: string
  title: string
  body: string
  try: string
  note: string
}

const experiments: Experiment[] = [
  {
    id: 'clipboard', name: '剪贴板', icon: 'clipboard',
    title: '这台复制，那台粘贴。',
    body: '文字、图片和原生剪贴板格式在电脑之间同步。历史按类型分组，图片里的文字也能搜。',
    try: '在 Mac mini 上点任意一条「复制」，再到 MacBook Pro 的历史里搜「发票」——截图里的字也能搜到。',
    note: '剪贴板内容不会写进诊断文件',
  },
  {
    id: 'files', name: '文件', icon: 'folder',
    title: '整个文件夹，拖过去就行。',
    body: '文件和整个文件夹直接发到另一台。暂时用不上的，先放进暂存抽屉，需要时再拖出来。',
    try: '把 Mac mini 里的文件拖到 MacBook Pro，或者拖进暂存抽屉；也可以直接点「发送」「暂存」。',
    note: '收到的文件默认放进「下载」，位置可改',
  },
  {
    id: 'mic', name: '麦克风', icon: 'mic',
    title: '借另一台的麦克风来用。',
    body: '开会、录音或语音输入时，另一台 Mac 的麦克风会变成这台电脑上的虚拟输入设备，不用把耳机搬来搬去。',
    try: '按住 MacBook Pro 上的「按住说话」，或者打开你自己的麦克风试试。',
    note: '默认关闭，每台设备可单独开关',
  },
  {
    id: 'remote', name: '远程应用', icon: 'window', badge: 'Beta',
    title: '重活交给另一台，窗口留在手边。',
    body: '把 Xcode、Final Cut 这类吃内存和显卡的应用放在另一台 Mac 运行，这台只负责窗口、输入和显示。每个应用一个独立窗口，不是整块屏幕投屏。',
    try: '点 MacBook Pro 上的应用，看它的窗口出现在 Mac mini 上。',
    note: '默认使用独立虚拟屏；虚拟屏仍属实验性功能',
  },
]

const components: Record<string, unknown> = {
  clipboard: ClipboardLab,
  files: FilesLab,
  mic: MicLab,
  remote: RemoteLab,
}

const active = ref('clipboard')
const current = computed(() => experiments.find((e) => e.id === active.value) ?? experiments[0])

function select(id: string) {
  active.value = id
  const url = new URL(window.location.href)
  if (id === 'clipboard') url.searchParams.delete('lab')
  else url.searchParams.set('lab', id)
  window.history.replaceState(null, '', `${url.pathname}${url.search}${url.hash}`)
}

function onKey(event: KeyboardEvent, index: number) {
  const map: Record<string, number> = {
    ArrowRight: index + 1,
    ArrowDown: index + 1,
    ArrowLeft: index - 1,
    ArrowUp: index - 1,
    Home: 0,
    End: experiments.length - 1,
  }
  if (!(event.key in map)) return
  event.preventDefault()
  const next = (map[event.key] + experiments.length) % experiments.length
  select(experiments[next].id)
  requestAnimationFrame(() => document.querySelectorAll<HTMLButtonElement>('.lab__tab')[next]?.focus())
}

onMounted(() => {
  const id = new URLSearchParams(window.location.search).get('lab')
  if (id && experiments.some((e) => e.id === id)) active.value = id
})
</script>

<template>
  <section id="lab" class="section lab">
    <div class="page">
      <header class="section-head reveal">
        <p class="tag">上手试 · 全部可交互</p>
        <h2>别只看介绍，<br />在这里直接试。</h2>
        <p>下面每一块都是能操作的演示。数据都是演示用的，交互方式和 DeskFuse 里一致。</p>
      </header>

      <div class="lab__tabs" role="tablist" aria-label="DeskFuse 功能演示">
        <button
          v-for="(item, i) in experiments"
          :key="item.id"
          class="lab__tab"
          :class="{ 'is-active': active === item.id }"
          type="button"
          role="tab"
          :aria-selected="active === item.id"
          :aria-controls="`lab-panel-${item.id}`"
          :tabindex="active === item.id ? 0 : -1"
          @click="select(item.id)"
          @keydown="onKey($event, i)"
        >
          <GlyphIcon :name="item.icon" :size="18" />
          <span>{{ item.name }}</span>
        </button>
      </div>

      <Transition name="lab-swap" mode="out-in">
        <article
          :id="`lab-panel-${current.id}`"
          :key="current.id"
          class="lab__panel"
          role="tabpanel"
          :aria-label="current.name"
        >
          <div class="lab__copy">
            <h3>{{ current.title }}<span v-if="current.badge" class="badge">{{ current.badge }}</span></h3>
            <p class="lab__body">{{ current.body }}</p>
            <p class="lab__try"><span>试试看</span>{{ current.try }}</p>
            <p class="lab__note">{{ current.note }}</p>
          </div>
          <div class="lab__demo">
            <component :is="components[current.id]" />
          </div>
        </article>
      </Transition>
    </div>
  </section>
</template>

<style scoped>
.lab__tabs {
  display: flex;
  gap: 6px;
  margin-bottom: 28px;
  padding: 6px;
  border: 1px solid var(--line);
  border-radius: 999px;
  background: rgb(255 255 255 / 2%);
  width: fit-content;
  max-width: 100%;
  overflow-x: auto;
  scrollbar-width: none;
}

.lab__tab {
  display: inline-flex;
  flex: none;
  align-items: center;
  gap: 8px;
  min-height: 42px;
  padding: 0 18px;
  border: 0;
  border-radius: 999px;
  background: transparent;
  color: var(--text-2);
  font-size: 0.9375rem;
  cursor: pointer;
  transition:
    background-color 0.2s var(--ease),
    color 0.2s var(--ease);
}

.lab__tab:hover {
  color: var(--text);
}

.lab__tab.is-active {
  background: var(--signal);
  color: var(--signal-ink);
  font-weight: 500;
}

.lab__panel {
  display: grid;
  grid-template-columns: minmax(240px, 0.36fr) minmax(0, 1fr);
  gap: clamp(28px, 4vw, 56px);
  align-items: start;
  padding: clamp(20px, 3vw, 36px);
  border: 1px solid var(--line);
  border-radius: 22px;
  background: rgb(12 14 17 / 88%);
}

.lab__copy {
  display: grid;
  gap: 16px;
  padding-top: 8px;
}

.lab__copy h3 {
  font-size: var(--t-h3);
}

.lab__body {
  color: var(--text-2);
  line-height: 1.75;
}

.lab__try {
  display: grid;
  gap: 6px;
  padding: 14px 16px;
  border-left: 2px solid var(--signal);
  background: var(--signal-dim);
  border-radius: 0 8px 8px 0;
  font-size: 0.9375rem;
  line-height: 1.6;
}

.lab__try span {
  color: var(--signal);
  font-family: var(--font-mono);
  font-size: 0.6875rem;
  letter-spacing: 0.08em;
}

.lab__note {
  color: var(--text-3);
  font-size: 0.8125rem;
}

.lab__demo {
  min-width: 0;
}

.lab-swap-enter-active,
.lab-swap-leave-active {
  transition: opacity 0.2s var(--ease), transform 0.2s var(--ease);
}

.lab-swap-enter-from {
  opacity: 0;
  transform: translateY(10px);
}

.lab-swap-leave-to {
  opacity: 0;
}

@media (prefers-reduced-motion: reduce) {
  .lab-swap-enter-from {
    transform: none;
  }
}

@media (max-width: 980px) {
  .lab__panel {
    grid-template-columns: 1fr;
  }
}

@media (max-width: 640px) {
  .lab__panel {
    padding: 16px;
    border-radius: 16px;
  }

  .lab__tab {
    padding: 0 14px;
  }
}
</style>
