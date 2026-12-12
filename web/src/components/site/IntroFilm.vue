<script setup lang="ts">
import { onBeforeUnmount, onMounted, ref, watch } from 'vue'
import { useInView, useReducedMotion } from '../../composables/useMotion'
import GlyphIcon from '../GlyphIcon.vue'

const film = '/assets/deskfuse-intro-v3.mp4'
const poster = '/assets/deskfuse-hero-v3.webp'
const preview = ref<HTMLVideoElement | null>(null)
const dialog = ref<HTMLDialogElement>()
const video = ref<HTMLVideoElement>()
const open = ref(false)
const failed = ref(false)
const visible = ref(!document.hidden)
const inView = useInView(preview, '0px')
const reduced = useReducedMotion()
const paused = ref(false)
const started = ref(false)
const unavailable = ref(false)

const { connection } = navigator as Navigator & {
  connection?: { saveData?: boolean; effectiveType?: string }
}
const network = connection?.effectiveType
const conserve = connection?.saveData || network === 'slow-2g' || network === '2g'
const compact = conserve || network === '3g' || matchMedia('(max-width: 700px)').matches
const source = compact ? '/assets/deskfuse-hero-v3-640.mp4' : '/assets/deskfuse-hero-v3-960.mp4'

function visibilityChanged() {
  visible.value = !document.hidden
}

onMounted(() => {
  paused.value = Boolean(conserve || reduced.value)
  document.addEventListener('visibilitychange', visibilityChanged)
})
onBeforeUnmount(() => document.removeEventListener('visibilitychange', visibilityChanged))
watch(reduced, (reduce) => {
  if (reduce) paused.value = true
})

// Keep the poster visible until decoding succeeds. Never fetch the HD file here.
watch([visible, inView, open, paused], async () => {
  const el = preview.value
  if (!el || unavailable.value) return
  if (!visible.value || !inView.value || open.value || paused.value) {
    el.pause()
    return
  }
  if (!el.hasAttribute('src')) el.src = source
  el.muted = true
  try {
    await el.play()
  } catch (error) {
    if (error instanceof DOMException && error.name === 'AbortError') return
    paused.value = true
  }
})

function show() {
  failed.value = false
  open.value = true
  dialog.value?.showModal()
}

function onClose() {
  video.value?.pause()
  open.value = false
}
</script>

<template>
  <div class="preview">
    <video
      ref="preview"
      muted
      loop
      playsinline
      preload="none"
      aria-hidden="true"
      @playing="started = true"
      @error="unavailable = true"
    ></video>
    <img v-if="!started || unavailable" :src="poster" alt="" fetchpriority="high" />
    <button
      class="preview__expand"
      type="button"
      aria-label="放大观看高清介绍视频（有声）"
      aria-haspopup="dialog"
      @click="show"
    >
      <span>
        <svg width="16" height="16" viewBox="0 0 20 20" fill="none" stroke="currentColor" stroke-width="1.7" aria-hidden="true">
          <path d="M2 7V2h5m6 0h5v5m0 6v5h-5m-6 0H2v-5" />
        </svg>
        高清有声
      </span>
    </button>
    <button
      v-if="!unavailable"
      type="button"
      class="preview__toggle"
      :aria-label="paused ? '播放静音预览' : '暂停静音预览'"
      @click="paused = !paused"
    >
      <GlyphIcon :name="paused ? 'play' : 'pause'" :size="19" />
    </button>
  </div>
  <Teleport to="body">
    <dialog
      ref="dialog"
      class="film"
      aria-label="DeskFuse 功能介绍"
      @close="onClose"
      @click.self="dialog?.close()"
    >
      <div class="film__bar">
        <span>DeskFuse · 00:54</span>
        <button type="button" autofocus aria-label="关闭视频" @click="dialog?.close()">×</button>
      </div>
      <p v-if="failed" role="alert">视频加载失败，<a :href="film" download>下载 MP4</a> 后观看。</p>
      <video
        v-else-if="open"
        ref="video"
        :src="film"
        :poster="poster"
        aria-label="多台电脑，像一台一样使用。演示键鼠跨屏、剪贴板、暂存抽屉、远程打开微信和麦克风共享。"
        controls
        playsinline
        autoplay
        @error="failed = true"
      ></video>
    </dialog>
  </Teleport>
</template>

<style scoped>
.preview {
  position: relative;
  aspect-ratio: 16 / 9;
  overflow: hidden;
  isolation: isolate;
  border-radius: var(--r-stage);
  background: #050608;
  box-shadow: var(--shadow-card), 0 24px 48px -24px rgb(18 42 86 / 36%);
}

.preview video,
.preview img,
.preview__expand {
  position: absolute;
  inset: 0;
  width: 100%;
  height: 100%;
}

.preview button {
  border: 0;
  padding: 0;
  background: transparent;
  color: white;
  cursor: pointer;
}

.preview__expand span,
.preview .preview__toggle {
  position: absolute;
  bottom: 12px;
  display: flex;
  align-items: center;
  justify-content: center;
  gap: 7px;
  border-radius: 999px;
  height: 38px;
  background: rgb(9 16 28 / 76%);
  box-shadow: inset 0 0 0 1px rgb(255 255 255 / 24%);
  backdrop-filter: blur(12px);
}

.preview__expand span {
  right: 12px;
  padding: 0 14px;
  font-size: 13px;
  font-weight: 500;
}

.preview .preview__toggle {
  left: 12px;
  width: 38px;
}

.preview button:focus-visible {
  outline: 2px solid var(--accent-ice);
  outline-offset: -3px;
}

.preview__expand:hover span,
.preview .preview__toggle:hover {
  background: #1b3658;
}

@media (max-width: 600px) {
  .preview__expand span,
  .preview .preview__toggle {
    height: 32px;
    bottom: 7px;
  }

  .preview .preview__toggle {
    width: 32px;
    left: 7px;
  }

  .preview__expand span {
    right: 7px;
    padding: 0 10px;
    font-size: 12px;
  }
}

:global(html:has(.film[open])) {
  overflow: hidden;
}

.film {
  width: min(94vw, (100dvh - 84px) * 16 / 9, 1600px);
  margin: auto;
  padding: 0;
  border: 1px solid rgb(255 255 255 / 14%);
  border-radius: var(--r-block);
  color: white;
  background: #050608;
}

.film::backdrop {
  background: rgb(3 6 12 / 90%);
}

.film__bar {
  display: flex;
  align-items: center;
  justify-content: space-between;
  padding: 4px 8px 4px 20px;
  font-size: var(--t-small);
}

.film button {
  width: 44px;
  height: 44px;
  font-size: 26px;
  border-radius: 50%;
  color: white;
}

.film button:hover {
  background: rgb(255 255 255 / 14%);
}

.film video {
  display: block;
  width: 100%;
  aspect-ratio: 16 / 9;
}

.film p {
  padding: 2rem;
}

.film a {
  text-decoration: underline;
}
</style>
