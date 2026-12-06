<script setup lang="ts">
import { computed, nextTick, onBeforeUnmount, ref } from 'vue'
import { useReducedMotion } from '../../../composables/useMotion'

/**
 * 远程应用：应用在 MacBook Pro 的虚拟屏上运行，窗口单独出现在 Mac mini 上。
 */
interface App {
  id: string
  name: string
  color: string
  load: number
  mem: string
}
const apps: App[] = [
  { id: 'xcode', name: 'Xcode', color: '#3e8bff', load: 86, mem: '14.2 GB' },
  { id: 'fcp', name: 'Final Cut Pro', color: '#b06cff', load: 92, mem: '18.6 GB' },
  { id: 'blender', name: 'Blender', color: '#ff8a2a', load: 78, mem: '11.4 GB' },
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
  announce.value = `${app.name} 在 MacBook Pro 上运行，窗口显示在 Mac mini`
  await nextTick()
  if (reduced.value || !win.value || !stage.value) return
  const from = (event.currentTarget as HTMLElement).getBoundingClientRect()
  const to = win.value.getBoundingClientRect()
  const dx = from.left + from.width / 2 - (to.left + to.width / 2)
  const dy = from.top + from.height / 2 - (to.top + to.height / 2)
  win.value.animate(
    [
      { transform: `translate(${dx}px, ${dy}px) scale(0.08)`, opacity: 0.2 },
      { opacity: 1, offset: 0.4 },
      { transform: 'none', opacity: 1 },
    ],
    { duration: 720, easing: 'cubic-bezier(0.16, 1, 0.3, 1)' },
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
    <!-- 本机 -->
    <div class="device rscr">
      <div class="device__bar">
        <span class="device__name">Mac mini</span>
        <span>CPU {{ localLoad }}%</span>
      </div>
      <div class="device__body rscr__body">
        <div v-if="open" ref="win" class="rwin" :style="{ '--app': open.color }">
          <div class="rwin__bar">
            <button type="button" class="rwin__close" :aria-label="`关闭 ${open.name}`" @click="close"></button>
            <i></i><i></i>
            <span>{{ open.name }}</span>
            <em>运行于 MacBook Pro</em>
          </div>
          <div class="rwin__body" aria-hidden="true">
            <div class="rwin__side"><i></i><i></i><i></i><i></i></div>
            <div class="rwin__main">
              <i style="width: 72%"></i><i style="width: 54%"></i><i style="width: 88%"></i><i style="width: 40%"></i><i style="width: 66%"></i>
            </div>
          </div>
        </div>
        <p v-else class="rscr__hint">这里会出现远程应用的独立窗口</p>
      </div>
      <div class="loadbar" aria-hidden="true"><i :style="{ transform: `scaleX(${localLoad / 100})` }"></i></div>
    </div>

    <!-- 另一台 -->
    <div class="device device--remote rscr">
      <div class="device__bar">
        <span class="device__name">MacBook Pro</span>
        <span>CPU {{ remoteLoad }}%</span>
      </div>
      <div class="device__body rscr__body">
        <p class="vscreen">
          <span>虚拟屏幕</span>{{ open ? `${open.name} 在这里运行 · 内存 ${open.mem}` : '应用在独立虚拟屏上运行，不挡住这台的桌面' }}
        </p>
        <ul class="apps">
          <li v-for="app in apps" :key="app.id">
            <button type="button" class="app" :class="{ 'is-open': open?.id === app.id }" @click="launch(app, $event)">
              <span class="app__icon" :style="{ background: app.color }" aria-hidden="true">{{ app.name[0] }}</span>
              <span class="app__name">{{ app.name }}</span>
              <span class="sr-only">，在 Mac mini 上打开窗口</span>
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
  grid-template-columns: 1.35fr 1fr;
  gap: 18px;
}

.rscr {
  overflow: visible;
}

.rscr__body {
  position: relative;
  min-height: 340px;
}

.rscr__hint {
  position: absolute;
  inset: auto 16px 20px;
  color: var(--text-3);
  font-size: 0.8125rem;
  text-align: center;
}

.desk {
  display: grid;
  gap: 14px;
  justify-items: end;
}

.desk__icon {
  width: 32px;
  height: 26px;
  border-radius: 4px;
  background: rgb(255 255 255 / 7%);
}

.rwin {
  position: absolute;
  inset: 22px 22px 26px;
  z-index: 3;
  display: grid;
  grid-template-rows: auto 1fr;
  border: 1px solid var(--remote);
  border-radius: 10px;
  background: #15181d;
  box-shadow: 0 30px 70px -20px rgb(0 0 0 / 70%), 0 0 0 4px var(--remote-dim);
  overflow: hidden;
}

.rwin__bar {
  display: flex;
  align-items: center;
  gap: 6px;
  padding: 8px 10px;
  border-bottom: 1px solid var(--line);
  font-size: 0.75rem;
}

.rwin__bar i,
.rwin__close {
  width: 11px;
  height: 11px;
  padding: 0;
  border: 0;
  border-radius: 50%;
  background: #3a3d42;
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
  font-weight: 500;
}

.rwin__bar em {
  margin-left: auto;
  color: var(--remote);
  font-family: var(--font-mono);
  font-size: 0.6875rem;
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
  background: rgb(255 255 255 / 8%);
}

.rwin__side i:first-child {
  background: color-mix(in srgb, var(--app) 55%, transparent);
}

.rwin__main {
  display: grid;
  align-content: start;
  gap: 10px;
  padding: 14px;
}

.vscreen {
  display: grid;
  gap: 4px;
  margin-bottom: 18px;
  color: var(--text-2);
  font-size: 0.8125rem;
}

.vscreen span {
  color: var(--remote);
  font-family: var(--font-mono);
  font-size: 0.6875rem;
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
  padding: 14px 6px;
  border: 1px solid transparent;
  border-radius: 12px;
  background: transparent;
  cursor: pointer;
  transition: border-color 0.18s var(--ease), background-color 0.18s var(--ease);
}

.app:hover {
  background: rgb(255 255 255 / 4%);
}

.app.is-open {
  border-color: var(--remote);
  background: var(--remote-dim);
}

.app__icon {
  display: grid;
  place-items: center;
  width: 48px;
  height: 48px;
  border-radius: 12px;
  color: #fff;
  font-size: 1.25rem;
  font-weight: 600;
}

.app__name {
  font-size: 0.75rem;
}

.loadbar {
  height: 3px;
  margin: 0 14px 12px;
  border-radius: 3px;
  background: var(--line);
  overflow: hidden;
}

.loadbar i {
  display: block;
  height: 100%;
  background: var(--signal);
  transform-origin: left;
  transition: transform 0.6s var(--ease-out);
}

.loadbar--remote i {
  background: var(--remote);
}

@media (max-width: 760px) {
  .rstage {
    grid-template-columns: 1fr;
  }

  .rscr:last-child {
    order: -1;
  }

  .rscr__body {
    min-height: 260px;
  }
}
</style>
