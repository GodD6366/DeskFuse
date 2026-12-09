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
  { id: 'hex', kind: 'color', label: '颜色', value: '#3276F3' },
  {
    id: 'shot',
    kind: 'image',
    label: '图片',
    value: '截图 2026-12-08 21.14',
    ocr: '电子发票 No.0428 7731 金额 ¥1,280.00 开票日期 2026-12-08',
  },
]

const kindName: Record<Kind, string> = { text: '文本', code: '代码', color: '颜色', image: '图片' }

let key = 0
const history = ref<Entry[]>([
  {
    id: 'old1',
    kind: 'text',
    label: '文本',
    value: '下午 3 点产品评审，资料放在共享文件夹',
    from: 'MacBook Pro',
    at: '12 分钟前',
    key: key++,
  },
  {
    id: 'old2',
    kind: 'code',
    label: '代码',
    value: 'git status --short',
    from: 'MacBook Pro',
    at: '1 小时前',
    key: key++,
  },
])
const query = ref('')
const pulse = ref(0)
const copiedId = ref('')
const { copied, copy } = useCopy(2600)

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
  }, 560)
  setTimeout(() => {
    if (copiedId.value === clip.id) copiedId.value = ''
  }, 1300)
}
</script>

<template>
  <div class="bench">
    <div class="device">
      <div class="device__bar"><span class="device__name">Mac mini</span><span>复制源</span></div>
      <ul class="device__body clips">
        <li v-for="clip in sources" :key="clip.id" class="clip" :class="`clip--${clip.kind}`">
          <span class="clip__kind">{{ clip.label }}</span>
          <span v-if="clip.kind === 'image'" class="clip__shot" aria-hidden="true">
            <b>电子发票</b><i class="tnum">No.0428 7731</i><i class="tnum">¥1,280.00</i>
          </span>
          <span class="clip__value">
            <span v-if="clip.kind === 'color'" class="clip__swatch" :style="{ background: clip.value }"></span>
            {{ clip.value }}
          </span>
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
          <svg viewBox="0 0 24 24" width="15" height="15" fill="none" stroke="currentColor" stroke-width="1.8" aria-hidden="true">
            <circle cx="11" cy="11" r="6.5" /><path d="m16 16 4 4" />
          </svg>
          <input v-model="query" type="search" placeholder="搜索历史，连截图里的字也能搜" autocomplete="off" />
        </label>
        <TransitionGroup tag="ul" name="hist" class="hist__list">
          <li v-for="e in filtered" :key="e.key" class="hist__item" :class="{ 'is-fresh': e.fresh }">
            <span class="hist__meta">
              <span class="hist__kind">{{ kindName[e.kind] }}</span>
              <span :class="e.from === 'Mac mini' ? 'from-local' : 'from-remote'">来自 {{ e.from }}</span>
              <span class="tnum">{{ e.at }}</span>
            </span>
            <span class="hist__value">
              <span v-if="e.kind === 'color'" class="clip__swatch" :style="{ background: e.value }"></span>
              {{ e.value }}
            </span>
            <span v-if="ocrHit(e)" class="hist__ocr">截图里的字：{{ e.ocr }}</span>
          </li>
        </TransitionGroup>
        <p v-if="!filtered.length" class="hist__empty">
          没找到「{{ query }}」。先在左边点一下截图「复制」，再来搜「发票」或「1280」。
        </p>
      </div>
    </div>
  </div>
  <p class="lab-toast" :class="{ 'is-on': copied }" role="status">
    {{ copied ? '已经顺手写进你电脑的剪贴板了，按 ⌘V / Ctrl+V 粘贴试试。' : '' }}
  </p>
</template>

<style scoped>
.device__body {
  min-height: 344px;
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
  grid-template-columns: minmax(0, 1fr) auto;
  align-items: center;
  gap: 6px 12px;
  padding: 11px 12px 11px 14px;
  border: 1px solid var(--line);
  border-radius: 12px;
  background: var(--stage);
  transition: border-color 0.18s var(--ease);
}

.clip:hover {
  border-color: var(--line-strong);
}

.clip__kind {
  grid-column: 1 / -1;
  color: var(--text-3);
  font-family: var(--font-mono);
  font-size: 0.6875rem;
}

.clip__value {
  display: inline-flex;
  align-items: center;
  gap: 7px;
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
  flex: none;
  display: inline-block;
  width: 14px;
  height: 14px;
  border: 1px solid var(--line-strong);
  border-radius: 4px;
}

.clip__shot {
  display: grid;
  grid-column: 1 / -1;
  gap: 2px;
  padding: 9px 12px;
  border: 1px solid var(--line);
  border-radius: 8px;
  background: #f5f7fb;
  color: #161b26;
  font-size: 0.6875rem;
  line-height: 1.4;
}

.clip__shot b {
  font-size: 0.75rem;
}

.clip__shot i {
  font-style: normal;
  color: #495264;
}

.clip__btn {
  min-width: 64px;
  min-height: 32px;
  padding: 0 13px;
  border: 1px solid var(--line-strong);
  border-radius: 999px;
  background: var(--porcelain);
  color: var(--text);
  font-size: 0.8rem;
  font-weight: 500;
  cursor: pointer;
  transition:
    background-color 0.16s var(--ease),
    color 0.16s var(--ease),
    border-color 0.16s var(--ease),
    transform 0.12s var(--ease-out);
}

.clip__btn:hover {
  border-color: var(--accent-border);
  color: var(--accent);
}

.clip__btn:active {
  transform: scale(0.95);
}

.clip__btn.is-done {
  border-color: transparent;
  background: var(--accent);
  color: #ffffff;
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
  height: 38px;
  padding: 0 12px;
  border: 1px solid var(--line-strong);
  border-radius: 999px;
  background: var(--stage);
  color: var(--text-3);
  transition: border-color 0.18s var(--ease), box-shadow 0.18s var(--ease);
}

.hist__search:focus-within {
  border-color: var(--accent-border);
  box-shadow: 0 0 0 3px var(--accent-wash);
}

.hist__search input {
  flex: 1;
  min-width: 0;
  border: 0;
  outline: 0;
  background: transparent;
  color: var(--text);
  font: inherit;
  font-size: 0.85rem;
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
  gap: 5px;
  padding: 10px 12px;
  border: 1px solid var(--line);
  border-radius: 12px;
  background: var(--stage);
  transition: border-color 0.5s var(--ease), background-color 0.5s var(--ease), box-shadow 0.5s var(--ease);
}

.hist__item.is-fresh {
  border-color: var(--accent-border);
  background: var(--accent-wash);
  box-shadow: 0 0 0 3px var(--accent-wash);
}

.hist__meta {
  display: flex;
  flex-wrap: wrap;
  align-items: center;
  gap: 4px 8px;
  color: var(--text-3);
  font-family: var(--font-mono);
  font-size: 0.6875rem;
}

.hist__kind {
  padding: 1px 6px;
  border-radius: 6px;
  background: var(--glass-track);
  color: var(--text-2);
}

.from-local {
  color: var(--accent);
}

.from-remote {
  color: var(--text-2);
}

.hist__value {
  display: inline-flex;
  align-items: center;
  gap: 7px;
  overflow: hidden;
  font-size: 0.875rem;
  text-overflow: ellipsis;
  white-space: nowrap;
}

.hist__ocr {
  color: var(--accent);
  font-size: 0.75rem;
}

.hist__empty {
  color: var(--text-3);
  font-size: 0.8125rem;
  line-height: 1.6;
}

.hist-enter-from {
  opacity: 0;
  transform: translateX(-14px);
}

.hist-enter-active,
.hist-move {
  transition: opacity 0.3s var(--ease-out), transform 0.3s var(--ease-out);
}

.hist-leave-active {
  position: absolute;
  width: 100%;
  opacity: 0;
  transition: opacity 0.18s var(--ease);
}

@media (prefers-reduced-motion: reduce) {
  .hist-enter-from {
    transform: none;
  }
}

.lab-toast {
  min-height: 1.5em;
  margin-top: 12px;
  color: var(--accent);
  font-size: 0.8125rem;
  font-weight: 500;
  opacity: 0;
  transition: opacity 0.22s var(--ease);
}

.lab-toast.is-on {
  opacity: 1;
}
</style>
