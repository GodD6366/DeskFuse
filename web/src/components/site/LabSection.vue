<script setup lang="ts">
import { computed, defineAsyncComponent, onMounted, ref } from 'vue'
import LiquidGlassDock from './LiquidGlassDock.vue'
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
    id: 'clipboard',
    name: '剪贴板',
    icon: 'clipboard',
    title: '这台复制，那台粘贴。',
    body: '文字、图片、代码、文件，在这台复制、那台就能直接粘，原来的格式也不会丢。历史自动分类，鼠标悬停就能看大预览，收藏和自定义列表也会跨设备同步，连截图里的字都能搜出来。',
    try: '在左边的 Mac mini 点一下「复制」，再到右边搜「发票」——截图里的字也能找到。',
    note: '历史只存在你自己的电脑里，不上传云端',
  },
  {
    id: 'cross',
    name: '键鼠',
    icon: 'keyboard',
    title: '鼠标到哪，键盘就跟到哪。',
    body: '按桌上的位置排好屏幕，光标滑过边缘就能操作另一台电脑。',
    try: '把鼠标移到右边的屏幕，点一下暂停视频，再移到左下角出牌。',
    note: '支持 Mac 和 Windows 之间切换',
  },
  {
    id: 'files',
    name: '文件',
    icon: 'folder',
    title: '整个文件夹，拖过去就行。',
    body: '单个文件或整个文件夹，拖过去就能发。一时用不上的先丢进暂存抽屉，回头再拖出来用。',
    try: '把左边的文件拖到右边，或丢进底下的暂存抽屉；直接点「发送」「暂存」也行。',
    note: '收到的文件默认放进「下载」文件夹，随时可以换目录',
  },
  {
    id: 'mic',
    name: '麦克风',
    icon: 'mic',
    title: '借另一台的麦克风来用。',
    body: '开会、录音、语音输入时，直接把另一台 Mac 的麦克风借过来用，不用把耳机摘来戴去，也不用反复切蓝牙。',
    try: '按住右边的「按住说话」，或者直接打开你自己的麦克风试一下。',
    note: '仅支持 Mac 之间 · 默认关闭，按需开启',
  },
  {
    id: 'remote',
    name: '远程应用',
    icon: 'window',
    badge: '测试中',
    title: '重活交给另一台，窗口留在手边。',
    body: '把 Xcode、Final Cut 这些吃配置的重软件留在主力 Mac 上跑，只把它的窗口拉到眼前来用——像本地软件一样独立成窗，不用把一整块屏幕投过来。',
    try: '点右边 MacBook Pro 上的应用图标，它的窗口就会直接出现在左边。',
    note: '仅支持 Mac 之间 · 后台独立运行，不挡对方桌面',
  },
]

const components: Record<string, unknown> = {
  clipboard: ClipboardLab,
  cross: defineAsyncComponent(() => import('./HeroCross.vue')),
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

onMounted(() => {
  const id = new URLSearchParams(window.location.search).get('lab')
  if (id && experiments.some((e) => e.id === id)) active.value = id
})
</script>

<template>
  <section id="lab" class="section lab">
    <div class="page">
      <header class="section-head reveal">
        <p class="tag">直接试试</p>
        <h2>别光看介绍，<br />动手点点看。</h2>
        <p>下面都是可以点的模拟演示，手感跟装到电脑上差不多。</p>
      </header>

      <div class="lab__dockwrap reveal">
        <LiquidGlassDock
          :items="experiments"
          :model-value="active"
          aria-label="DeskFuse 功能演示"
          @update:model-value="select"
        />
      </div>

      <Transition name="lab-swap" mode="out-in">
        <article
          :id="`lab-panel-${current.id}`"
          :key="current.id"
          class="lab__panel stage-sheet"
          role="tabpanel"
          :aria-labelledby="`lab-tab-${current.id}`"
        >
          <div class="lab__copy">
            <h3>
              {{ current.title }}<span v-if="current.badge" class="badge">{{ current.badge }}</span>
            </h3>
            <p class="lab__body">{{ current.body }}</p>
            <p class="lab__try"><span>试试看</span>{{ current.try }}</p>
            <p class="lab__note">{{ current.note }}</p>
          </div>
          <div class="lab__demo canvas-well">
            <component :is="components[current.id]" />
          </div>
        </article>
      </Transition>
    </div>
  </section>
</template>

<style scoped>
.lab__dockwrap {
  margin-bottom: 24px;
}

.lab__panel {
  display: grid;
  grid-template-columns: minmax(250px, 0.36fr) minmax(0, 1fr);
  gap: clamp(24px, 3.6vw, 44px);
  align-items: start;
  padding: clamp(20px, 2.8vw, 32px);
}

.lab__copy {
  display: grid;
  gap: 16px;
  padding-top: 6px;
}

.lab__copy h3 {
  font-size: clamp(1.28rem, 1.12rem + 0.55vw, 1.62rem);
  line-height: 1.25;
}

.lab__body {
  color: var(--text-2);
  line-height: 1.72;
}

.lab__try {
  display: grid;
  gap: 6px;
  padding: 13px 15px;
  border: 1px solid var(--line);
  border-inline-start: 2.5px solid var(--accent);
  border-radius: 12px;
  background: var(--accent-wash);
  font-size: 0.9rem;
  line-height: 1.6;
}

.lab__try span {
  color: var(--accent);
  font-family: var(--font-mono);
  font-size: 0.7rem;
  font-weight: 600;
  letter-spacing: 0.05em;
}

.lab__note {
  color: var(--text-3);
  font-size: 0.8125rem;
}

.lab__demo {
  min-width: 0;
  padding: 16px;
  border-radius: 18px;
}

.lab-swap-enter-active,
.lab-swap-leave-active {
  transition: opacity 0.2s var(--ease), transform 0.22s var(--ease-out);
}

.lab-swap-enter-from {
  opacity: 0;
  transform: translateY(8px);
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
  }

  .lab__demo {
    padding: 12px;
  }
}
</style>
