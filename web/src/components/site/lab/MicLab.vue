<script setup lang="ts">
import { computed, onBeforeUnmount, ref } from 'vue'
import Wire from '../Wire.vue'
import { useReducedMotion } from '../../../composables/useMotion'

/**
 * 麦克风共享演示：
 * - MacBook Pro 的麦克风成为 Mac mini 上的虚拟麦克风；
 * - 精密游标刻度条：31 根刻度逢 5 加长加亮、两端渐隐，声压采用指数阻尼，dB 读数等宽对齐不晃。
 */
const BARS = 28
const TICKS = 31
const levels = ref<number[]>(Array(BARS).fill(0.04))
const smoothLevel = ref(0)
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
let lastTime = performance.now()

const dbReadout = computed(() => {
  if (smoothLevel.value < 0.02) return '-∞ dB'
  const db = Math.round(20 * Math.log10(Math.max(0.01, smoothLevel.value)))
  return `${db > -1 ? '0' : db} dB`
})

const activeTickIndex = computed(() => Math.round(smoothLevel.value * (TICKS - 1)))

function loop(now: number) {
  const dt = Math.min(0.05, Math.max(0.001, (now - lastTime) / 1000))
  lastTime = now
  t += 1
  let source = 0
  if (analyser && data) {
    analyser.getByteTimeDomainData(data)
    let sum = 0
    for (const v of data) sum += ((v - 128) / 128) ** 2
    source = Math.min(1, Math.sqrt(sum / data.length) * 5)
  } else if (talking.value) {
    source = 0.34 + 0.48 * Math.abs(Math.sin(t / 7)) * (0.62 + Math.random() * 0.38)
  }

  // 快起慢落指数阻尼，像真实调音台音量表
  const rate = source > smoothLevel.value ? 18 : 7.5
  smoothLevel.value += (source - smoothLevel.value) * (1 - Math.exp(-rate * dt))

  const next = levels.value.slice(1)
  next.push(Math.max(0.04, source))
  levels.value = next
  if (source > 0.15 && t % 6 === 0) pulse.value++

  if (talking.value || real.value === 'on' || smoothLevel.value > 0.012) {
    frame = requestAnimationFrame(loop)
  } else {
    smoothLevel.value = 0
    frame = 0
  }
}

function ensureLoop() {
  if (!frame) {
    lastTime = performance.now()
    frame = requestAnimationFrame(loop)
  }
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

        <div class="snd__head">
          <p class="snd__label">输入音量</p>
          <span class="snd__db tnum" :class="{ 'is-live': live() }">{{ dbReadout }}</span>
        </div>

        <!-- 精密游标音量刻度：逢 5 加长加亮，两端渐隐 -->
        <div class="vernier" aria-hidden="true">
          <i
            v-for="idx in TICKS"
            :key="idx"
            :class="{
              'is-major': (idx - 1) % 5 === 0,
              'is-on': smoothLevel > 0.015 && idx - 1 <= activeTickIndex,
              'is-tip': smoothLevel > 0.015 && idx - 1 === activeTickIndex,
            }"
          ></i>
        </div>

        <p class="snd__app">
          <span :class="{ 'is-live': live() }"></span>
          {{ live() ? '会议软件正在收到声音' : '会议软件：等待声音输入' }}
        </p>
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
          <svg viewBox="0 0 24 24" width="20" height="20" fill="none" stroke="currentColor" stroke-width="1.7" aria-hidden="true">
            <rect x="9" y="3" width="6" height="11" rx="3" /><path d="M5.5 11a6.5 6.5 0 0 0 13 0M12 17.5V21" />
          </svg>
          {{ talking ? '正在说话…' : '按住说话' }}
        </button>
        <button type="button" class="real" :disabled="real === 'starting'" @click="toggleReal">
          {{ real === 'on' ? '关闭我的麦克风' : real === 'starting' ? '正在请求权限…' : '用我自己的麦克风试试' }}
        </button>
        <p class="mic__note" role="status">
          <template v-if="real === 'denied'">没拿到麦克风权限。点一下浏览器地址栏的权限图标允许后再试，或者直接用「按住说话」。</template>
          <template v-else-if="real === 'unsupported'">这个浏览器不支持调用麦克风，直接用「按住说话」试试就行。</template>
          <template v-else-if="real === 'on'">已经接上你的麦克风，试着说句话。声音只在本机浏览器里测音量，不录音也不上传。</template>
          <template v-else>在 DeskFuse 里，这边说的话会实时传到 Mac mini 的麦克风里。</template>
        </p>
      </div>
    </div>
  </div>
</template>

<style scoped>
.device__body {
  min-height: 344px;
}

.snd {
  display: grid;
  align-content: start;
  gap: 12px;
}

.snd__head {
  display: flex;
  align-items: baseline;
  justify-content: space-between;
}

.snd__label {
  color: var(--text-3);
  font-family: var(--font-mono);
  font-size: 0.7rem;
}

.snd__db {
  color: var(--text-3);
  font-size: 0.75rem;
  font-weight: 600;
  transition: color 0.18s var(--ease);
}

.snd__db.is-live {
  color: var(--accent);
}

.snd__list {
  display: grid;
  padding: 0;
  border: 1px solid var(--line);
  border-radius: 12px;
  background: var(--stage);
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
  background: var(--accent-wash);
  font-weight: 500;
}

.snd__list .is-selected span::before {
  margin-right: 7px;
  color: var(--accent);
  content: "✓";
}

.snd__list .is-selected small {
  color: var(--accent);
}

/* 精密游标刻度尺：逢 5 加长加亮，两端渐隐 */
.vernier {
  display: grid;
  grid-template-columns: repeat(31, 1fr);
  align-items: end;
  gap: 3px;
  height: 32px;
  padding: 6px 10px;
  border: 1px solid var(--line);
  border-radius: 10px;
  background: var(--stage);
  mask-image: linear-gradient(90deg, rgb(0 0 0 / 30%), #000 12%, #000 88%, rgb(0 0 0 / 30%));
  -webkit-mask-image: linear-gradient(90deg, rgb(0 0 0 / 30%), #000 12%, #000 88%, rgb(0 0 0 / 30%));
}

.vernier i {
  justify-self: center;
  width: 2px;
  height: 8px;
  border-radius: 999px;
  background: var(--line-strong);
  transition: background-color 0.08s linear, height 0.1s var(--ease);
}

.vernier i.is-major {
  height: 15px;
  background: var(--text-3);
}

.vernier i.is-on {
  background: var(--accent);
}

.vernier i.is-tip {
  height: 19px;
  background: var(--accent-ice);
  box-shadow: 0 0 8px var(--accent-glow);
}

.snd__app {
  display: flex;
  align-items: center;
  gap: 8px;
  margin-top: 4px;
  color: var(--text-2);
  font-size: 0.8125rem;
}

.snd__app span {
  width: 8px;
  height: 8px;
  border-radius: 50%;
  background: var(--line-strong);
}

.snd__app span.is-live {
  background: var(--success);
  box-shadow: 0 0 0 4px var(--success-soft);
}

.mic {
  display: grid;
  align-content: start;
  justify-items: center;
  gap: 15px;
}

.wave {
  display: flex;
  align-items: center;
  gap: 4px;
  width: 100%;
  height: 112px;
  padding: 8px 6px;
  border: 1px solid var(--line);
  border-radius: 12px;
  background: var(--stage);
  mask-image: linear-gradient(90deg, transparent, #000 10%, #000 90%, transparent);
  -webkit-mask-image: linear-gradient(90deg, transparent, #000 10%, #000 90%, transparent);
}

.wave i {
  flex: 1;
  height: 100%;
  border-radius: 999px;
  background: linear-gradient(180deg, var(--accent-ice), var(--accent));
  transform-origin: center;
}

.talk {
  display: inline-flex;
  align-items: center;
  justify-content: center;
  gap: 9px;
  width: min(100%, 260px);
  min-height: 54px;
  border: 1px solid var(--accent-border);
  border-radius: 999px;
  background: var(--stage);
  color: var(--accent);
  font-size: 0.95rem;
  font-weight: 600;
  cursor: pointer;
  touch-action: none;
  user-select: none;
  -webkit-user-select: none;
  box-shadow: var(--shadow-card);
  transition:
    background-color 0.14s var(--ease),
    color 0.14s var(--ease),
    transform 0.12s var(--ease-out),
    box-shadow 0.14s var(--ease);
}

.talk.is-on {
  background: var(--accent);
  color: #ffffff;
  box-shadow: 0 0 0 6px var(--accent-soft);
  transform: scale(0.97);
}

.real {
  min-height: 36px;
  padding: 0 15px;
  border: 1px solid var(--line-strong);
  border-radius: 999px;
  background: var(--porcelain);
  color: var(--text-2);
  font-size: 0.8rem;
  font-weight: 500;
  cursor: pointer;
  transition: border-color 0.16s var(--ease), color 0.16s var(--ease);
}

.real:hover:not(:disabled) {
  border-color: var(--accent-border);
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
