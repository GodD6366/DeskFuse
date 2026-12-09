<script setup lang="ts">
import { computed, nextTick, onBeforeUnmount, ref } from 'vue'
import { useReducedMotion } from '../../../composables/useMotion'

interface App {
  id: string
  name: string
  color: string
  load: number
  mem: string
}
const apps: App[] = [
  { id: 'xcode', name: 'Xcode', color: '#3276f3', load: 86, mem: '14.2 GB' },
  { id: 'fcp', name: 'Final Cut Pro', color: '#22a6e0', load: 92, mem: '18.6 GB' },
  { id: 'blender', name: 'Blender', color: '#ed8b23', load: 78, mem: '11.4 GB' },
]

const reduced = useReducedMotion()
const stage = ref<HTMLElement | null>(null)
const win = ref<HTMLElement | null>(null)
const open = ref<App | null>(null)
const announce = ref('')

const remoteLoad = computed(() => (open.value ? open.value.load : 12))
const localLoad = computed(() => (open.value ? 9 : 6))

async function launch(app: App, event: MouseEvent) {
  if (open.value?.id === app.id) return
  open.value = app
  announce.value = `${app.name} 在 MacBook Pro 上运行，窗口直接显示在 Mac mini 上`
  await nextTick()
  if (reduced.value || !win.value || !stage.value) return
  const from = (event.currentTarget as HTMLElement).getBoundingClientRect()
  const to = win.value.getBoundingClientRect()
  const dx = from.left + from.width / 2 - (to.left + to.width / 2)
  const dy = from.top + from.height / 2 - (to.top + to.height / 2)
  win.value.animate(
    [
      { transform: `translate(${dx}px, ${dy}px) scale(0.1)`, opacity: 0.2 },
      { opacity: 1, offset: 0.4 },
      { transform: 'none', opacity: 1 },
    ],
    { duration: 640, easing: 'cubic-bezier(0.16, 1, 0.3, 1)' },
  )
}

function close() {
  if (!open.value) return
  announce.value = `已关闭 ${open.value.name}`
  open.value = null
}

onBeforeUnmount(() => win.value?.getAnimations().forEach((a) => a.cancel()))
</script>

<template>
  <div ref="stage" class="rstage">
    <div class="device rscr">
      <div class="device__bar">
        <span class="device__name">Mac mini</span>
        <span class="tnum">CPU {{ localLoad }}%</span>
      </div>
      <div class="device__body rscr__body">
        <div v-if="open" ref="win" class="rwin" :style="{ '--app': open.color }">
          <div class="rwin__bar">
            <button type="button" class="rwin__close" :aria-label="`关闭 ${open.name}`" @click="close"></button>
            <i></i><i></i>
            <span>{{ open.name }}</span>
            <em>在 MacBook Pro 上运行</em>
          </div>
          <div class="rwin__body" aria-hidden="true">
            <div class="rwin__side"><i></i><i></i><i></i><i></i></div>
            <div class="rwin__main">
              <i style="width: 72%"></i><i style="width: 54%"></i><i style="width: 88%"></i><i style="width: 40%"></i><i style="width: 66%"></i>
            </div>
          </div>
        </div>
        <p v-else class="rscr__hint">点右边的应用，独立窗口就会拉到这里</p>
      </div>
      <div class="loadbar" aria-hidden="true"><i :style="{ transform: `scaleX(${localLoad / 100})` }"></i></div>
    </div>

    <div class="device device--remote rscr">
      <div class="device__bar">
        <span class="device__name">MacBook Pro</span>
        <span class="tnum">CPU {{ remoteLoad }}%</span>
      </div>
      <div class="device__body rscr__body">
        <p class="vscreen">
          <span>后台独立画面</span>
          {{ open ? `${open.name} 正在这里运行 · 内存 ${open.mem}` : '软件在后台自己跑，不会挡住这台电脑正在看的东西' }}
        </p>
        <ul class="apps">
          <li v-for="app in apps" :key="app.id">
            <button type="button" class="app" :class="{ 'is-open': open?.id === app.id }" @click="launch(app, $event)">
              <span class="app__icon" :style="{ background: app.color }" aria-hidden="true">{{ app.name[0] }}</span>
              <span class="app__name">{{ app.name }}</span>
              <span class="sr-only">，在 Mac mini 上打开独立窗口</span>
            </button>
          </li>
        </ul>
      </div>
      <div class="loadbar loadbar--remote" aria-hidden="true"><i :style="{ transform: `scaleX(${remoteLoad / 100})` }"></i></div>
    </div>
  </div>
  <p class="sr-only" aria-live="polite">{{ announce }}</p>
</template>

<style scoped>
.rstage {
  display: grid;
  grid-template-columns: 1.32fr 1fr;
  gap: 16px;
}

.rscr {
  overflow: visible;
}

.rscr__body {
  position: relative;
  min-height: 332px;
}

.rscr__hint {
  position: absolute;
  inset: 0;
  display: grid;
  place-items: center;
  padding: 20px;
  color: var(--text-3);
  font-size: 0.85rem;
  text-align: center;
}

.rwin {
  position: absolute;
  inset: 20px 20px 24px;
  z-index: 3;
  display: grid;
  grid-template-rows: auto 1fr;
  border: 1.5px solid var(--accent-border);
  border-radius: 12px;
  background: var(--stage);
  box-shadow: 0 22px 44px -18px rgb(15 23 42 / 34%), 0 0 0 3px var(--accent-wash);
  overflow: hidden;
}

.rwin__bar {
  display: flex;
  align-items: center;
  gap: 6px;
  padding: 9px 11px;
  border-bottom: 1px solid var(--line);
  background: var(--stage-subtle);
  font-size: 0.75rem;
}

.rwin__bar i,
.rwin__close {
  width: 11px;
  height: 11px;
  padding: 0;
  border: 0;
  border-radius: 50%;
  background: var(--line-strong);
}

.rwin__close {
  position: relative;
  background: #ff5f57;
  cursor: pointer;
}

.rwin__close::after {
  position: absolute;
  inset: -10px;
  content: "";
}

.rwin__bar span {
  margin-left: 8px;
  font-weight: 600;
}

.rwin__bar em {
  margin-left: auto;
  color: var(--accent);
  font-family: var(--font-mono);
  font-size: 0.68rem;
  font-style: normal;
}

.rwin__body {
  display: grid;
  grid-template-columns: 26% 1fr;
}

.rwin__side {
  display: grid;
  align-content: start;
  gap: 8px;
  padding: 12px;
  border-right: 1px solid var(--line);
}

.rwin__side i,
.rwin__main i {
  display: block;
  height: 8px;
  border-radius: 4px;
  background: var(--line);
}

.rwin__side i:first-child {
  background: var(--accent);
  opacity: 0.65;
}

.rwin__main {
  display: grid;
  align-content: start;
  gap: 10px;
  padding: 14px;
}

.vscreen {
  display: grid;
  gap: 5px;
  margin-bottom: 18px;
  padding: 11px 12px;
  border: 1px solid var(--line);
  border-radius: 10px;
  background: var(--stage);
  color: var(--text-2);
  font-size: 0.8rem;
  line-height: 1.55;
}

.vscreen span {
  color: var(--accent);
  font-family: var(--font-mono);
  font-size: 0.6875rem;
  font-weight: 600;
}

.apps {
  display: grid;
  grid-template-columns: repeat(3, 1fr);
  gap: 10px;
  padding: 0;
  list-style: none;
}

.app {
  display: grid;
  justify-items: center;
  gap: 8px;
  width: 100%;
  padding: 12px 6px;
  border: 1px solid var(--line);
  border-radius: 14px;
  background: var(--stage);
  cursor: pointer;
  transition: border-color 0.18s var(--ease), background-color 0.18s var(--ease), transform 0.14s var(--ease-out);
}

.app:hover {
  border-color: var(--line-strong);
  transform: translateY(-2px);
}

.app.is-open {
  border-color: var(--accent-border);
  background: var(--accent-wash);
  box-shadow: 0 0 0 3px var(--accent-wash);
}

.app__icon {
  display: grid;
  place-items: center;
  width: 46px;
  height: 46px;
  border-radius: 12px;
  color: #fff;
  font-size: 1.2rem;
  font-weight: 600;
  box-shadow: inset 0 1px 0 rgb(255 255 255 / 35%), 0 4px 10px rgb(15 23 42 / 14%);
}

.app__name {
  font-size: 0.75rem;
  font-weight: 500;
}

.loadbar {
  height: 3px;
  margin: 0 14px 12px;
  border-radius: 999px;
  background: var(--line);
  overflow: hidden;
}

.loadbar i {
  display: block;
  height: 100%;
  background: var(--accent);
  transform-origin: left;
  transition: transform 0.6s var(--ease-out);
}

.loadbar--remote i {
  background: linear-gradient(90deg, var(--accent), var(--accent-ice));
}

@media (max-width: 760px) {
  .rstage {
    grid-template-columns: 1fr;
  }

  .rscr:last-child {
    order: -1;
  }

  .rscr__body {
    min-height: 250px;
  }
}
</style>
