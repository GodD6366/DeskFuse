<script setup lang="ts">
import { computed, ref } from 'vue'
import Wire from '../Wire.vue'
import { useCopy } from '../../../composables/useCopy'

type Kind = 'text' | 'code' | 'color' | 'image'
interface Clip {
  id: string
  kind: Kind
  label: string
  value: string
  /** 图片中识别出的文字，用于搜索 */
  ocr?: string
}
interface Entry extends Clip {
  key: number
  from: 'Mac mini' | 'MacBook Pro'
  at: string
  fresh?: boolean
}

const sources: Clip[] = [
  { id: 'meet', kind: 'text', label: '文本', value: '周五 14:00 设计评审，会议室 B3' },
  { id: 'ssh', kind: 'code', label: '代码', value: 'ssh build@10.0.1.24 -p 2222' },
  { id: 'hex', kind: 'color', label: '颜色', value: '#C8FF2E' },
  {
    id: 'shot', kind: 'image', label: '图片', value: '截图 2026-12-05 21.14',
    ocr: '电子发票 No.0428 7731 金额 ¥1,280.00 开票日期 2026-12-05',
  },
]

const kindName: Record<Kind, string> = { text: '文本', code: '代码', color: '颜色', image: '图片' }

let key = 0
const history = ref<Entry[]>([
  { id: 'old1', kind: 'text', label: '文本', value: '发布前检查：签名 → 公证 → DMG 校验', from: 'MacBook Pro', at: '12 分钟前', key: key++ },
  { id: 'old2', kind: 'code', label: '代码', value: 'swift test --no-parallel', from: 'MacBook Pro', at: '1 小时前', key: key++ },
])
const query = ref('')
const pulse = ref(0)
const copiedId = ref('')
const { copied, copy } = useCopy(2200)

const filtered = computed(() => {
  const q = query.value.trim().toLowerCase()
  if (!q) return history.value
  return history.value.filter((e) => `${e.value} ${e.ocr ?? ''} ${kindName[e.kind]}`.toLowerCase().includes(q))
})
const ocrHit = (e: Entry) => {
  const q = query.value.trim().toLowerCase()
  return Boolean(q && e.ocr?.toLowerCase().includes(q) && !e.value.toLowerCase().includes(q))
}

function send(clip: Clip) {
  pulse.value++
  copiedId.value = clip.id
  if (clip.kind !== 'image') void copy(clip.value)
  setTimeout(() => {
    history.value = history.value.filter((e) => e.id !== clip.id)
    const entry: Entry = { ...clip, from: 'Mac mini', at: '刚刚', key: key++, fresh: true }
    history.value.unshift(entry)
    setTimeout(() => {
      entry.fresh = false
      history.value = [...history.value]
    }, 1200)
  }, 620)
  setTimeout(() => {
    if (copiedId.value === clip.id) copiedId.value = ''
  }, 1400)
}
</script>

<template>
  <div class="bench">
    <div class="device">
      <div class="device__bar"><span class="device__name">Mac mini</span><span>复制</span></div>
      <ul class="device__body clips">
        <li v-for="clip in sources" :key="clip.id" class="clip" :class="`clip--${clip.kind}`">
          <span class="clip__kind">{{ clip.label }}</span>
          <span v-if="clip.kind === 'color'" class="clip__swatch" :style="{ background: clip.value }"></span>
          <span v-if="clip.kind === 'image'" class="clip__shot" aria-hidden="true">
            <b>电子发票</b><i>No.0428 7731</i><i>¥1,280.00</i>
          </span>
          <span class="clip__value">{{ clip.value }}</span>
          <button type="button" class="clip__btn" :class="{ 'is-done': copiedId === clip.id }" @click="send(clip)">
            {{ copiedId === clip.id ? '已复制' : '复制' }}
            <span class="sr-only">{{ clip.value }}</span>
          </button>
        </li>
      </ul>
    </div>

    <Wire :pulse="pulse" label="剪贴板同步" />

    <div class="device device--remote">
      <div class="device__bar"><span class="device__name">MacBook Pro</span><span>剪贴板历史</span></div>
      <div class="device__body hist">
        <label class="hist__search">
          <span class="sr-only">搜索剪贴板历史</span>
          <svg viewBox="0 0 24 24" width="15" height="15" fill="none" stroke="currentColor" stroke-width="1.8" aria-hidden="true"><circle cx="11" cy="11" r="6.5" /><path d="m16 16 4 4" /></svg>
          <input v-model="query" type="search" placeholder="搜索，包括图片里的文字" autocomplete="off" />
        </label>
        <TransitionGroup tag="ul" name="hist" class="hist__list">
          <li v-for="e in filtered" :key="e.key" class="hist__item" :class="{ 'is-fresh': e.fresh }">
            <span class="hist__meta">
              <span>{{ kindName[e.kind] }}</span>
              <span :class="e.from === 'Mac mini' ? 'from-local' : 'from-remote'">来自 {{ e.from }}</span>
              <span>{{ e.at }}</span>
            </span>
            <span class="hist__value">
              <span v-if="e.kind === 'color'" class="clip__swatch" :style="{ background: e.value }"></span>
              {{ e.value }}
            </span>
            <span v-if="ocrHit(e)" class="hist__ocr">图中文字：{{ e.ocr }}</span>
          </li>
        </TransitionGroup>
        <p v-if="!filtered.length" class="hist__empty">没有匹配「{{ query }}」的内容。试试搜「发票」或「1280」。</p>
      </div>
    </div>
  </div>
  <p class="lab-toast" :class="{ 'is-on': copied }" role="status">{{ copied ? '同时写进了你真实的剪贴板，可以粘贴试试。' : '' }}</p>
</template>

<style scoped>
.device__body {
  min-height: 340px;
}

.clips {
  display: grid;
  align-content: start;
  gap: 10px;
  padding: 14px;
  list-style: none;
}

.clip {
  display: grid;
  grid-template-columns: 1fr auto;
  align-items: center;
  gap: 6px 12px;
  padding: 12px 12px 12px 14px;
  border: 1px solid var(--line);
  border-radius: 10px;
  background: rgb(255 255 255 / 2%);
}

.clip__kind {
  grid-column: 1 / -1;
  color: var(--text-3);
  font-family: var(--font-mono);
  font-size: 0.6875rem;
}

.clip__value {
  min-width: 0;
  overflow: hidden;
  font-size: 0.875rem;
  text-overflow: ellipsis;
  white-space: nowrap;
}

.clip--code .clip__value {
  font-family: var(--font-mono);
  font-size: 0.8125rem;
}

.clip__swatch {
  display: inline-block;
  width: 14px;
  height: 14px;
  border-radius: 4px;
  vertical-align: -2px;
}

.clip--color .clip__swatch {
  display: none;
}

.clip__shot {
  display: grid;
  grid-column: 1 / -1;
  gap: 2px;
  padding: 10px 12px;
  border-radius: 6px;
  background: #f3f1ea;
  color: #222;
  font-size: 0.6875rem;
  line-height: 1.4;
}

.clip__shot b {
  font-size: 0.75rem;
}

.clip__shot i {
  font-style: normal;
  font-family: var(--font-mono);
}

.clip__btn {
  min-width: 68px;
  min-height: 34px;
  padding: 0 14px;
  border: 1px solid var(--line-2);
  border-radius: 999px;
  background: transparent;
  font-size: 0.8125rem;
  cursor: pointer;
  transition:
    background-color 0.18s var(--ease),
    color 0.18s var(--ease),
    border-color 0.18s var(--ease),
    transform 0.15s var(--ease);
}

.clip__btn:hover {
  border-color: var(--signal);
  color: var(--signal);
}

.clip__btn:active {
  transform: scale(0.95);
}

.clip__btn.is-done {
  border-color: var(--signal);
  background: var(--signal);
  color: var(--signal-ink);
}

.hist {
  display: grid;
  align-content: start;
  gap: 12px;
  padding: 14px;
}

.hist__search {
  display: flex;
  align-items: center;
  gap: 8px;
  height: 40px;
  padding: 0 12px;
  border: 1px solid var(--line-2);
  border-radius: 10px;
  color: var(--text-3);
  transition: border-color 0.18s var(--ease);
}

.hist__search:focus-within {
  border-color: var(--remote);
}

.hist__search input {
  flex: 1;
  min-width: 0;
  border: 0;
  outline: 0;
  background: transparent;
  color: var(--text);
  font: inherit;
  font-size: 0.875rem;
}

.hist__list {
  position: relative;
  display: grid;
  gap: 8px;
  padding: 0;
  list-style: none;
}

.hist__item {
  display: grid;
  gap: 4px;
  padding: 10px 12px;
  border: 1px solid var(--line);
  border-radius: 10px;
  transition: border-color 0.6s var(--ease), background-color 0.6s var(--ease);
}

.hist__item.is-fresh {
  border-color: var(--signal);
  background: var(--signal-dim);
}

.hist__meta {
  display: flex;
  flex-wrap: wrap;
  gap: 4px 10px;
  color: var(--text-3);
  font-family: var(--font-mono);
  font-size: 0.6875rem;
}

.from-local {
  color: var(--signal);
}

.from-remote {
  color: var(--remote);
}

.hist__value {
  overflow: hidden;
  font-size: 0.875rem;
  text-overflow: ellipsis;
  white-space: nowrap;
}

.hist__ocr {
  color: var(--remote);
  font-size: 0.75rem;
}

.hist__empty {
  color: var(--text-3);
  font-size: 0.8125rem;
}

.hist-enter-from {
  opacity: 0;
  transform: translateX(-16px);
}

.hist-enter-active,
.hist-move {
  transition: opacity 0.35s var(--ease-out), transform 0.35s var(--ease-out);
}

.hist-leave-active {
  position: absolute;
  width: 100%;
  opacity: 0;
  transition: opacity 0.2s var(--ease);
}

@media (prefers-reduced-motion: reduce) {
  .hist-enter-from {
    transform: none;
  }
}

.lab-toast {
  min-height: 1.6em;
  margin-top: 14px;
  color: var(--signal);
  font-size: 0.8125rem;
  opacity: 0;
  transition: opacity 0.25s var(--ease);
}

.lab-toast.is-on {
  opacity: 1;
}
</style>
