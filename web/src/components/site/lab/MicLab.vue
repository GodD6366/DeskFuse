<script setup lang="ts">
import { onBeforeUnmount, ref } from 'vue'
import Wire from '../Wire.vue'
import { useReducedMotion } from '../../../composables/useMotion'

/**
 * 按住说话：MacBook Pro 的麦克风变成 Mac mini 上的虚拟输入设备。
 * 可选使用访客自己的麦克风，音量只在浏览器内本地分析，不上传、不录音。
 */
const BARS = 28
const levels = ref<number[]>(Array(BARS).fill(0.04))
const talking = ref(false)
const real = ref<'off' | 'starting' | 'on' | 'denied' | 'unsupported'>('off')
const pulse = ref(0)
const reduced = useReducedMotion()
let frame = 0
let stream: MediaStream | undefined
let audio: AudioContext | undefined
let analyser: AnalyserNode | undefined
let data: Uint8Array<ArrayBuffer> | undefined
let t = 0

function loop() {
  t += 1
  let source = 0
  if (analyser && data) {
    analyser.getByteTimeDomainData(data)
    let sum = 0
    for (const v of data) sum += ((v - 128) / 128) ** 2
    source = Math.min(1, Math.sqrt(sum / data.length) * 5)
  } else if (talking.value) {
    source = 0.35 + 0.45 * Math.abs(Math.sin(t / 7)) * (0.6 + Math.random() * 0.4)
  }
  const next = levels.value.slice(1)
  next.push(Math.max(0.04, source))
  levels.value = next
  if (source > 0.15 && t % 6 === 0) pulse.value++
  frame = requestAnimationFrame(loop)
}

function ensureLoop() {
  if (!frame) frame = requestAnimationFrame(loop)
}

function press() {
  talking.value = true
  ensureLoop()
}
function release() {
  talking.value = false
}

async function toggleReal() {
  if (real.value === 'on') {
    stopReal()
    return
  }
  if (!navigator.mediaDevices?.getUserMedia) {
    real.value = 'unsupported'
    return
  }
  real.value = 'starting'
  try {
    stream = await navigator.mediaDevices.getUserMedia({ audio: true })
    audio = new AudioContext()
    analyser = audio.createAnalyser()
    analyser.fftSize = 512
    data = new Uint8Array(new ArrayBuffer(analyser.fftSize))
    audio.createMediaStreamSource(stream).connect(analyser)
    real.value = 'on'
    ensureLoop()
  } catch {
    real.value = 'denied'
  }
}

function stopReal() {
  stream?.getTracks().forEach((track) => track.stop())
  void audio?.close()
  stream = undefined
  audio = undefined
  analyser = undefined
  data = undefined
  real.value = 'off'
}

onBeforeUnmount(() => {
  cancelAnimationFrame(frame)
  stopReal()
})

const live = () => talking.value || real.value === 'on'
</script>

<template>
  <div class="bench">
    <div class="device">
      <div class="device__bar"><span class="device__name">Mac mini</span><span>系统设置 › 声音</span></div>
      <div class="device__body snd">
        <p class="snd__label">输入设备</p>
        <ul class="snd__list">
          <li><span>内建麦克风</span><small>无</small></li>
          <li class="is-selected">
            <span>DeskFuse 虚拟麦克风</span><small>来自 MacBook Pro</small>
          </li>
          <li><span>AirPods Pro</span><small>未连接</small></li>
        </ul>
        <p class="snd__label">输入电平</p>
        <div class="meter" aria-hidden="true">
          <i v-for="n in 16" :key="n" :class="{ 'is-on': levels[BARS - 1] * 16 >= n }"></i>
        </div>
        <p class="snd__app"><span :class="{ 'is-live': live() }"></span>{{ live() ? '会议软件正在收到声音' : '会议软件：等待声音输入' }}</p>
      </div>
    </div>

    <Wire :pulse="pulse" direction="back" tone="remote" label="音频直连" :streaming="live()" />

    <div class="device device--remote">
      <div class="device__bar"><span class="device__name">MacBook Pro</span><span>内建麦克风</span></div>
      <div class="device__body mic">
        <div class="wave" :class="{ 'is-still': reduced }" aria-hidden="true">
          <i v-for="(v, i) in levels" :key="i" :style="{ transform: `scaleY(${v})` }"></i>
        </div>
        <button
          type="button"
          class="talk"
          :class="{ 'is-on': talking }"
          :aria-pressed="talking"
          @pointerdown.prevent="press"
          @pointerup="release"
          @pointerleave="release"
          @pointercancel="release"
          @keydown.space.prevent="press"
          @keyup.space="release"
          @keydown.enter.prevent="press"
          @keyup.enter="release"
        >
          <svg viewBox="0 0 24 24" width="22" height="22" fill="none" stroke="currentColor" stroke-width="1.7" aria-hidden="true"><rect x="9" y="3" width="6" height="11" rx="3" /><path d="M5.5 11a6.5 6.5 0 0 0 13 0M12 17.5V21" /></svg>
          {{ talking ? '正在说话…' : '按住说话' }}
        </button>
        <button type="button" class="real" :disabled="real === 'starting'" @click="toggleReal">
          {{ real === 'on' ? '关闭我的麦克风' : real === 'starting' ? '正在请求权限…' : '用我自己的麦克风试试' }}
        </button>
        <p class="mic__note" role="status">
          <template v-if="real === 'denied'">没有拿到麦克风权限。可以在浏览器地址栏的权限设置里允许后再试，或者直接用「按住说话」。</template>
          <template v-else-if="real === 'unsupported'">这个浏览器不支持麦克风访问，用「按住说话」体验即可。</template>
          <template v-else-if="real === 'on'">正在用你的麦克风驱动波形。声音只在本页面里计算音量，不录音、不上传。</template>
          <template v-else>在 DeskFuse 里，这一端的声音会实时出现在 Mac mini 的输入设备里。</template>
        </p>
      </div>
    </div>
  </div>
</template>

<style scoped>
.device__body {
  min-height: 340px;
}

.snd {
  display: grid;
  align-content: start;
  gap: 10px;
}

.snd__label {
  color: var(--text-3);
  font-family: var(--font-mono);
  font-size: 0.6875rem;
}

.snd__list {
  display: grid;
  padding: 0;
  border: 1px solid var(--line);
  border-radius: 10px;
  list-style: none;
  overflow: hidden;
}

.snd__list li {
  display: flex;
  flex-wrap: wrap;
  justify-content: space-between;
  gap: 12px;
  padding: 10px 12px;
  font-size: 0.8125rem;
}

.snd__list li + li {
  border-top: 1px solid var(--line);
}

.snd__list span,
.snd__list small {
  white-space: nowrap;
}

.snd__list small {
  color: var(--text-3);
}

.snd__list .is-selected {
  background: var(--signal-dim);
}

.snd__list .is-selected span::before {
  margin-right: 8px;
  color: var(--signal);
  content: "✓";
}

.snd__list .is-selected small {
  color: var(--remote);
}

.meter {
  display: grid;
  grid-template-columns: repeat(16, 1fr);
  gap: 3px;
}

.meter i {
  height: 10px;
  border-radius: 2px;
  background: rgb(255 255 255 / 8%);
  transition: background-color 0.08s linear;
}

.meter i.is-on {
  background: var(--signal);
}

.meter i.is-on:nth-child(n + 13) {
  background: var(--remote);
}

.snd__app {
  display: flex;
  align-items: center;
  gap: 8px;
  margin-top: 6px;
  color: var(--text-2);
  font-size: 0.8125rem;
}

.snd__app span {
  width: 8px;
  height: 8px;
  border-radius: 50%;
  background: var(--text-3);
}

.snd__app span.is-live {
  background: var(--signal);
  box-shadow: 0 0 0 4px var(--signal-dim);
}

.mic {
  display: grid;
  align-content: start;
  justify-items: center;
  gap: 16px;
}

.wave {
  display: flex;
  align-items: center;
  gap: 4px;
  width: 100%;
  height: 120px;
}

.wave i {
  flex: 1;
  height: 100%;
  border-radius: 3px;
  background: linear-gradient(180deg, var(--remote), rgb(255 174 61 / 30%));
  transform-origin: center;
}

.talk {
  display: inline-flex;
  align-items: center;
  justify-content: center;
  gap: 10px;
  width: min(100%, 280px);
  min-height: 64px;
  border: 1px solid var(--remote);
  border-radius: 999px;
  background: transparent;
  color: var(--remote);
  font-size: 1rem;
  font-weight: 500;
  cursor: pointer;
  touch-action: none;
  user-select: none;
  -webkit-user-select: none;
  transition:
    background-color 0.15s var(--ease),
    color 0.15s var(--ease),
    transform 0.15s var(--ease),
    box-shadow 0.15s var(--ease);
}

.talk.is-on {
  background: var(--remote);
  color: #1a1000;
  box-shadow: 0 0 0 8px var(--remote-dim);
  transform: scale(0.98);
}

.real {
  min-height: 38px;
  padding: 0 16px;
  border: 1px solid var(--line-2);
  border-radius: 999px;
  background: transparent;
  color: var(--text-2);
  font-size: 0.8125rem;
  cursor: pointer;
  transition: border-color 0.18s var(--ease), color 0.18s var(--ease);
}

.real:hover:not(:disabled) {
  border-color: var(--text-2);
  color: var(--text);
}

.real:disabled {
  cursor: progress;
  opacity: 0.6;
}

.mic__note {
  max-width: 360px;
  color: var(--text-3);
  font-size: 0.75rem;
  line-height: 1.6;
  text-align: center;
}
</style>
