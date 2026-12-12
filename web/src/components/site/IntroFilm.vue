<script setup lang="ts">
import { ref } from 'vue'
import GlyphIcon from '../GlyphIcon.vue'

const open = defineModel<boolean>('open', { required: true })
const dialog = ref<HTMLDialogElement>()
const video = ref<HTMLVideoElement>()
const failed = ref(false)
const film = '/assets/deskfuse-intro-v3.mp4'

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
  <button type="button" class="btn btn--glass" aria-haspopup="dialog" @click="show">
    <GlyphIcon name="play" :size="16" />
    观看介绍视频
  </button>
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
        poster="/assets/deskfuse-intro-v3.jpg"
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
