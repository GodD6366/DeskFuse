<script setup lang="ts">
import { onBeforeUnmount, onMounted, ref } from 'vue'
import GlyphIcon from '../GlyphIcon.vue'
import { asset } from '../../modules/asset'
import { REPOSITORY_URL } from '../../config/distribution'
import { useTheme } from '../../composables/useTheme'

const links = [
  { label: '直接试试', href: '#lab' },
  { label: '隐私', href: '#privacy' },
  { label: '对比', href: '#compare' },
  { label: '下载', href: '#download' },
  { label: '帮助', href: '#help' },
]

const { isDark, toggle } = useTheme()
const root = ref<HTMLElement | null>(null)
const open = ref(false)
const scrolled = ref(false)

function onKeydown(event: KeyboardEvent) {
  if (event.key !== 'Escape' || !open.value) return
  open.value = false
  root.value?.querySelector<HTMLButtonElement>('.nav__menu')?.focus()
}

function onPointerDown(event: PointerEvent) {
  if (open.value && event.target instanceof Node && !root.value?.contains(event.target)) open.value = false
}

function onScroll() {
  scrolled.value = window.scrollY > 24
}

onMounted(() => {
  document.addEventListener('keydown', onKeydown)
  document.addEventListener('pointerdown', onPointerDown)
  window.addEventListener('scroll', onScroll, { passive: true })
  onScroll()
})

onBeforeUnmount(() => {
  document.removeEventListener('keydown', onKeydown)
  document.removeEventListener('pointerdown', onPointerDown)
  window.removeEventListener('scroll', onScroll)
})
</script>

<template>
  <header ref="root" class="nav-wrap" :class="{ 'is-scrolled': scrolled || open }">
    <div class="nav glass-surface">
      <a class="nav__brand" href="#top" aria-label="DeskFuse 首页" @click="open = false">
        <img :src="asset('assets/icon-96.png')" alt="" width="24" height="24" />
        <span>DeskFuse</span>
      </a>

      <nav class="nav__links" aria-label="页面导航">
        <a v-for="link in links" :key="link.href" :href="link.href">{{ link.label }}</a>
      </nav>

      <div class="nav__right">
        <span class="nav__sep" aria-hidden="true"></span>
        <button
          type="button"
          class="nav__icon"
          :aria-label="isDark ? '切换到浅色外观' : '切换到深色外观'"
          @click="toggle"
        >
          <GlyphIcon :name="isDark ? 'sun' : 'moon'" :size="17" />
        </button>
        <a class="nav__icon" :href="REPOSITORY_URL" target="_blank" rel="noopener" aria-label="在 GitHub 查看 DeskFuse">
          <GlyphIcon name="github" :size="17" />
        </a>
        <a class="btn btn--primary btn--small nav__cta" href="#download" @click="open = false">免费下载</a>
        <button
          class="nav__menu"
          type="button"
          :aria-expanded="open"
          aria-controls="mobile-navigation"
          :aria-label="open ? '关闭导航' : '打开导航'"
          @click="open = !open"
        >
          <span :class="{ 'is-open': open }" aria-hidden="true"><i></i><i></i></span>
        </button>
      </div>
    </div>

    <nav v-show="open" id="mobile-navigation" class="nav__sheet glass-surface" aria-label="移动端页面导航">
      <a v-for="link in links" :key="link.href" :href="link.href" @click="open = false">
        {{ link.label }}<span aria-hidden="true">→</span>
      </a>
      <a :href="REPOSITORY_URL" target="_blank" rel="noopener" @click="open = false">
        GitHub<span aria-hidden="true">↗</span>
      </a>
    </nav>
  </header>
</template>

<style scoped>
.nav-wrap {
  position: fixed;
  inset: 14px 16px auto;
  z-index: 60;
  display: grid;
  justify-items: center;
  gap: 8px;
  pointer-events: none;
  transition: inset-block-start 0.28s var(--ease);
}

.nav-wrap.is-scrolled {
  inset-block-start: 10px;
}

.nav {
  pointer-events: auto;
  display: flex;
  align-items: center;
  justify-content: space-between;
  gap: 14px;
  width: min(860px, 100%);
  height: 56px;
  padding: 0 8px 0 16px;
  border-radius: 999px;
  transition:
    width 0.3s var(--ease),
    box-shadow 0.3s var(--ease),
    background-color 0.25s var(--ease);
}

.nav-wrap.is-scrolled .nav {
  width: min(812px, 100%);
}

.nav__brand {
  display: inline-flex;
  align-items: center;
  gap: 9px;
  min-height: 40px;
  font-size: 0.9375rem;
  font-weight: 600;
  letter-spacing: -0.015em;
  text-decoration: none;
}

.nav__brand img {
  border-radius: 7px;
  box-shadow: 0 1px 3px rgb(15 23 42 / 14%);
}

.nav__links {
  display: flex;
  align-items: center;
  gap: 2px;
}

.nav__links a {
  display: inline-flex;
  align-items: center;
  min-height: 36px;
  padding: 0 13px;
  border-radius: 999px;
  color: var(--text-2);
  font-size: 0.875rem;
  font-weight: 500;
  text-decoration: none;
  transition:
    color 0.16s var(--ease),
    background-color 0.16s var(--ease);
}

.nav__links a:hover {
  background: var(--glass-track);
  color: var(--text);
}

.nav__right {
  display: flex;
  align-items: center;
  gap: 4px;
}

.nav__sep {
  width: 1px;
  height: 18px;
  margin-inline: 4px;
  background: var(--line-strong);
}

.nav__icon {
  display: grid;
  place-items: center;
  width: 36px;
  height: 36px;
  padding: 0;
  border: 0;
  border-radius: 50%;
  background: transparent;
  color: var(--text-2);
  cursor: pointer;
  transition:
    color 0.16s var(--ease),
    background-color 0.16s var(--ease),
    transform 0.14s var(--ease-out);
}

.nav__icon:hover {
  background: var(--glass-track);
  color: var(--text);
}

.nav__icon:active {
  transform: scale(0.93);
}

.nav__cta {
  margin-inline-start: 4px;
}

.nav__menu {
  display: none;
  place-items: center;
  width: 40px;
  height: 40px;
  padding: 0;
  border: 0;
  border-radius: 50%;
  background: transparent;
  cursor: pointer;
}

.nav__menu span {
  display: grid;
  gap: 5px;
  width: 18px;
}

.nav__menu i {
  display: block;
  height: 1.5px;
  border-radius: 2px;
  background: var(--text);
  transition: transform 0.2s var(--ease);
}

.nav__menu .is-open i:first-child {
  transform: translateY(3.25px) rotate(45deg);
}

.nav__menu .is-open i:last-child {
  transform: translateY(-3.25px) rotate(-45deg);
}

.nav__sheet {
  pointer-events: auto;
  display: grid;
  width: min(860px, 100%);
  padding: 8px 18px 14px;
  border-radius: var(--r-stage);
}

.nav__sheet a {
  display: flex;
  align-items: center;
  justify-content: space-between;
  min-height: 48px;
  font-size: 0.9375rem;
  font-weight: 500;
  text-decoration: none;
}

.nav__sheet a:not(:last-child) {
  border-bottom: 1px solid var(--line);
}

.nav__sheet span {
  color: var(--text-3);
}

@media (max-width: 820px) {
  .nav__links,
  .nav__sep {
    display: none;
  }

  .nav__menu {
    display: grid;
  }
}

@media (max-width: 480px) {
  .nav__cta {
    padding: 0 12px;
  }
}

@media (max-width: 360px) {
  .nav {
    gap: 4px;
    padding-inline: 10px 6px;
  }

  .nav__right a.nav__icon {
    display: none;
  }

  .nav__cta {
    white-space: nowrap;
  }
}
</style>
