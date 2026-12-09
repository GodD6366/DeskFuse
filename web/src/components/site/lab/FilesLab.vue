<script setup lang="ts">
import { computed, onBeforeUnmount, reactive, ref } from 'vue'
import Wire from '../Wire.vue'

interface Item {
  id: string
  name: string
  folder?: boolean
  count: number
  size: string
  bytes: number
}
type Place = 'source' | 'shelf' | 'sending' | 'remote'

const items: Item[] = [
  { id: 'design', name: '设计稿-2026Q4', folder: true, count: 128, size: '1.4 GB', bytes: 1.4 },
  { id: 'mov', name: '发布录屏.mov', count: 1, size: '842 MB', bytes: 0.84 },
  { id: 'pdf', name: '合同-终版.pdf', count: 1, size: '2.1 MB', bytes: 0.1 },
]

const place = reactive<Record<string, Place>>({ design: 'source', mov: 'source', pdf: 'source' })
const progress = reactive<Record<string, number>>({})
const pulse = ref(0)
const announce = ref('')
const remoteZone = ref<HTMLElement | null>(null)
const shelfZone = ref<HTMLElement | null>(null)
const hover = ref<'' | 'remote' | 'shelf'>('')
const drag = reactive({ id: '', dx: 0, dy: 0, sx: 0, sy: 0, moved: false })
const timers: number[] = []

const inSource = computed(() => items.filter((i) => place[i.id] === 'source'))
const onShelf = computed(() => items.filter((i) => place[i.id] === 'shelf'))
const sending = computed(() => items.filter((i) => place[i.id] === 'sending'))
const received = computed(() => items.filter((i) => place[i.id] === 'remote'))
const streaming = computed(() => sending.value.length > 0)

function sendToRemote(item: Item) {
  if (place[item.id] === 'sending' || place[item.id] === 'remote') return
  place[item.id] = 'sending'
  progress[item.id] = 0
  pulse.value++
  announce.value = `正在发送 ${item.name}`
  const duration = 850 + item.bytes * 1400
  const start = performance.now()
  const tick = () => {
    const t = Math.min(1, (performance.now() - start) / duration)
    progress[item.id] = t
    if (t < 1) {
      if (Math.random() < 0.18) pulse.value++
      timers.push(requestAnimationFrame(tick))
    } else {
      place[item.id] = 'remote'
      announce.value = `${item.name} 已发到 MacBook Pro 的「下载」文件夹`
    }
  }
  timers.push(requestAnimationFrame(tick))
}

function toShelf(item: Item) {
  place[item.id] = 'shelf'
  announce.value = `${item.name} 已放进暂存抽屉`
}

function reset() {
  for (const i of items) place[i.id] = 'source'
  announce.value = '已重置演示'
}

function hit(el: HTMLElement | null, x: number, y: number) {
  const r = el?.getBoundingClientRect()
  return Boolean(r && x >= r.left && x <= r.right && y >= r.top && y <= r.bottom)
}

function onDown(event: PointerEvent, item: Item) {
  if (event.button !== 0) return
  const control = (event.target as HTMLElement).closest('button')
  if (control) return
  ;(event.currentTarget as HTMLElement).setPointerCapture(event.pointerId)
  Object.assign(drag, { id: item.id, dx: 0, dy: 0, sx: event.clientX, sy: event.clientY, moved: false })
}

function onMove(event: PointerEvent) {
  if (!drag.id) return
  drag.dx = event.clientX - drag.sx
  drag.dy = event.clientY - drag.sy
  if (Math.hypot(drag.dx, drag.dy) > 4) drag.moved = true
  hover.value = hit(remoteZone.value, event.clientX, event.clientY)
    ? 'remote'
    : hit(shelfZone.value, event.clientX, event.clientY)
      ? 'shelf'
      : ''
}

function onUp() {
  const item = items.find((i) => i.id === drag.id)
  if (item && drag.moved) {
    if (hover.value === 'remote') sendToRemote(item)
    else if (hover.value === 'shelf') toShelf(item)
  }
  Object.assign(drag, { id: '', dx: 0, dy: 0, moved: false })
  hover.value = ''
}

onBeforeUnmount(() => timers.forEach((t) => cancelAnimationFrame(t)))
</script>

<template>
  <div class="bench">
    <div class="device">
      <div class="device__bar"><span class="device__name">Mac mini</span><span>访达</span></div>
      <div class="device__body src">
        <ul class="files">
          <li
            v-for="item in inSource"
            :key="item.id"
            class="file"
            :class="{ 'is-dragging': drag.id === item.id && drag.moved }"
            :style="drag.id === item.id ? { transform: `translate(${drag.dx}px, ${drag.dy}px)` } : undefined"
            @pointerdown="onDown($event, item)"
            @pointermove="onMove"
            @pointerup="onUp"
            @lostpointercapture="onUp"
          >
            <span class="file__icon" :class="{ 'is-folder': item.folder }" aria-hidden="true"></span>
            <span class="file__meta">
              <strong>{{ item.name }}</strong>
              <small class="tnum">{{ item.folder ? `${item.count} 个文件 · ` : '' }}{{ item.size }}</small>
            </span>
            <span class="file__actions">
              <button type="button" @click="sendToRemote(item)">发送<span class="sr-only"> {{ item.name }} 到 MacBook Pro</span></button>
              <button type="button" @click="toShelf(item)">暂存<span class="sr-only"> {{ item.name }}</span></button>
            </span>
          </li>
        </ul>
        <p v-if="!inSource.length" class="empty">
          {{ onShelf.length ? '剩下的在底下暂存抽屉里。' : '文件都发出去了。' }}
          <button type="button" class="link-btn" @click="reset">重新演示</button>
        </p>

        <div ref="shelfZone" class="shelf" :class="{ 'is-hover': hover === 'shelf' }">
          <span class="shelf__label">暂存抽屉</span>
          <span v-if="!onShelf.length" class="shelf__hint">暂时不急用的，拖到这里先放着</span>
          <span v-for="item in onShelf" :key="item.id" class="shelf__chip">
            {{ item.name }}
            <button type="button" @click="sendToRemote(item)">发送<span class="sr-only"> {{ item.name }}</span></button>
          </span>
        </div>
      </div>
    </div>

    <Wire :pulse="pulse" label="文件直传" :streaming="streaming" />

    <div class="device device--remote">
      <div class="device__bar"><span class="device__name">MacBook Pro</span><span>下载</span></div>
      <div ref="remoteZone" class="device__body dst" :class="{ 'is-hover': hover === 'remote' }">
        <p v-if="!sending.length && !received.length" class="dst__hint">
          <span aria-hidden="true">⤓</span>拖到这里，直接发到 MacBook Pro
        </p>
        <ul class="files">
          <li v-for="item in sending" :key="item.id" class="file file--in">
            <span class="file__icon" :class="{ 'is-folder': item.folder }" aria-hidden="true"></span>
            <span class="file__meta">
              <strong>{{ item.name }}</strong>
              <small class="tnum">
                接收中 · {{ item.folder ? `${Math.round(progress[item.id] * item.count)}/${item.count} 个文件` : `${Math.round(progress[item.id] * 100)}%` }}
              </small>
              <span class="bar"><i :style="{ transform: `scaleX(${progress[item.id]})` }"></i></span>
            </span>
          </li>
          <li v-for="item in received" :key="item.id" class="file file--done">
            <span class="file__icon" :class="{ 'is-folder': item.folder }" aria-hidden="true"></span>
            <span class="file__meta">
              <strong>{{ item.name }}</strong>
              <small class="tnum">已收到 · {{ item.size }} · 下载/{{ item.name }}</small>
            </span>
            <span class="tick" aria-hidden="true">✓</span>
          </li>
        </ul>
      </div>
    </div>
  </div>
  <p class="sr-only" aria-live="polite">{{ announce }}</p>
</template>

<style scoped>
.device {
  overflow: visible;
}

.device:first-child {
  z-index: 2;
}

.device__body {
  min-height: 344px;
}

.src {
  display: grid;
  grid-template-rows: 1fr auto;
  gap: 14px;
}

.files {
  display: grid;
  align-content: start;
  gap: 10px;
  padding: 0;
  list-style: none;
}

.file {
  position: relative;
  z-index: 1;
  display: grid;
  grid-template-columns: 34px minmax(0, 1fr) auto;
  align-items: center;
  gap: 12px;
  padding: 10px 12px;
  border: 1px solid var(--line);
  border-radius: 12px;
  background: var(--stage);
  cursor: grab;
  touch-action: none;
  user-select: none;
  -webkit-user-select: none;
  transition: border-color 0.18s var(--ease), box-shadow 0.18s var(--ease);
}

.file:hover {
  border-color: var(--line-strong);
}

.file.is-dragging {
  z-index: 10;
  border-color: var(--accent-border);
  box-shadow: 0 18px 36px -12px rgb(15 23 42 / 26%), 0 0 0 3px var(--accent-wash);
  cursor: grabbing;
}

.file--in,
.file--done {
  cursor: default;
  touch-action: auto;
}

.file--done {
  border-color: var(--accent-border);
  background: var(--accent-wash);
}

.file__icon {
  width: 28px;
  height: 34px;
  border: 1px solid var(--line);
  border-radius: 5px;
  background: linear-gradient(160deg, #ffffff, #dde3ef);
  clip-path: polygon(0 0, 70% 0, 100% 22%, 100% 100%, 0 100%);
}

.file__icon.is-folder {
  height: 25px;
  border: 0;
  border-radius: 5px;
  background: linear-gradient(180deg, #69a7ff, #3276f3);
  clip-path: polygon(0 0, 40% 0, 50% 16%, 100% 16%, 100% 100%, 0 100%);
}

.file__meta {
  display: grid;
  gap: 2px;
  min-width: 0;
}

.file__meta strong {
  overflow: hidden;
  font-size: 0.875rem;
  font-weight: 500;
  text-overflow: ellipsis;
  white-space: nowrap;
}

.file__meta small {
  overflow: hidden;
  text-overflow: ellipsis;
  white-space: nowrap;
  color: var(--text-3);
  font-size: 0.7rem;
}

.file__actions {
  display: flex;
  gap: 6px;
}

.file__actions button,
.shelf__chip button {
  min-height: 29px;
  padding: 0 10px;
  border: 1px solid var(--line-strong);
  border-radius: 999px;
  background: var(--porcelain);
  color: var(--text);
  font-size: 0.75rem;
  font-weight: 500;
  cursor: pointer;
  transition: border-color 0.16s var(--ease), color 0.16s var(--ease);
}

.file__actions button:hover,
.shelf__chip button:hover {
  border-color: var(--accent-border);
  color: var(--accent);
}

.bar {
  height: 3px;
  margin-top: 5px;
  border-radius: 999px;
  background: var(--line);
  overflow: hidden;
}

.bar i {
  display: block;
  height: 100%;
  background: linear-gradient(90deg, var(--accent-ice), var(--accent));
  transform-origin: left;
}

.tick {
  color: var(--accent);
  font-weight: 600;
}

.shelf {
  display: flex;
  flex-wrap: wrap;
  align-items: center;
  gap: 8px;
  min-height: 62px;
  padding: 10px 12px;
  border: 1px dashed var(--line-strong);
  border-radius: 12px;
  background: var(--stage-subtle);
  transition: border-color 0.18s var(--ease), background-color 0.18s var(--ease);
}

.shelf.is-hover {
  border-color: var(--accent-border);
  background: var(--accent-wash);
}

.shelf__label {
  color: var(--accent);
  font-family: var(--font-mono);
  font-size: 0.7rem;
  font-weight: 600;
}

.shelf__hint {
  color: var(--text-3);
  font-size: 0.8rem;
}

.shelf__chip {
  display: inline-flex;
  align-items: center;
  gap: 8px;
  padding: 4px 4px 4px 12px;
  border: 1px solid var(--line);
  border-radius: 999px;
  background: var(--stage);
  font-size: 0.8rem;
}

.dst {
  border: 1px dashed transparent;
  border-radius: 0 0 var(--r-block) var(--r-block);
  transition: border-color 0.18s var(--ease), background-color 0.18s var(--ease);
}

.dst.is-hover {
  border-color: var(--accent-border);
  background: var(--accent-wash);
}

.dst__hint {
  display: grid;
  place-items: center;
  gap: 6px;
  height: 100%;
  min-height: 304px;
  color: var(--text-3);
  font-size: 0.875rem;
  text-align: center;
}

.dst__hint span {
  color: var(--accent);
  font-size: 1.85rem;
}

.empty {
  color: var(--text-3);
  font-size: 0.875rem;
}

.link-btn {
  min-height: 30px;
  padding: 0 4px;
  border: 0;
  background: transparent;
  color: var(--accent);
  text-decoration: underline;
  text-underline-offset: 4px;
  cursor: pointer;
}

@media (max-width: 520px) {
  .file {
    grid-template-columns: 34px minmax(0, 1fr);
  }

  .file__actions {
    grid-column: 2;
  }

  .dst__hint {
    min-height: 140px;
  }
}
</style>
