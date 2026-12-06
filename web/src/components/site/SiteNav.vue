<script setup lang="ts">
import { onBeforeUnmount, onMounted, ref } from 'vue'
import GlyphIcon from '../GlyphIcon.vue'
import { asset } from '../../modules/asset'
import { REPOSITORY_URL } from '../../config/distribution'

const links = [
  { label: '上手试', href: '#lab' },
  { label: '隐私', href: '#privacy' },
  { label: '对比', href: '#compare' },
  { label: '下载', href: '#download' },
  { label: '帮助', href: '#help' },
]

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
  <header ref="root" class="nav" :class="{ 'is-scrolled': scrolled || open }">
    <div class="page nav__inner">
      <a class="nav__brand" href="#top" aria-label="DeskFuse 首页" @click="open = false">
        <img :src="asset('assets/icon.png')" alt="" width="24" height="24" />
        <span>DeskFuse</span>
      </a>
      <nav class="nav__links" aria-label="页面导航">
        <a v-for="link in links" :key="link.href" :href="link.href">{{ link.label }}</a>
      </nav>
      <div class="nav__right">
        <a class="nav__icon" :href="REPOSITORY_URL" target="_blank" rel="noopener" aria-label="在 GitHub 查看 DeskFuse">
          <GlyphIcon name="github" :size="18" />
        </a>
        <a class="btn btn--signal btn--small" href="#download" @click="open = false">下载</a>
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
    <nav v-show="open" id="mobile-navigation" class="nav__sheet" aria-label="移动端页面导航">
      <a v-for="link in links" :key="link.href" :href="link.href" @click="open = false">
        {{ link.label }}<span aria-hidden="true">→</span>
      </a>
      <a :href="REPOSITORY_URL" target="_blank" rel="noopener" @click="open = false">GitHub<span aria-hidden="true">↗</span></a>
    </nav>
  </header>
</template>

<style scoped>
.nav {
  position: fixed;
  inset: 0 0 auto;
  z-index: 50;
  border-bottom: 1px solid transparent;
  transition:
    background-color 0.24s var(--ease),
    border-color 0.24s var(--ease);
}

.nav.is-scrolled {
  border-bottom-color: var(--line);
  background: rgb(7 8 10 / 72%);
  backdrop-filter: blur(16px) saturate(140%);
  -webkit-backdrop-filter: blur(16px) saturate(140%);
}

.nav__inner {
  display: flex;
  align-items: center;
  justify-content: space-between;
  gap: 20px;
  height: 64px;
}

.nav__brand {
  display: inline-flex;
  align-items: center;
  gap: 10px;
  min-height: 44px;
  font-weight: 600;
  text-decoration: none;
}

.nav__brand img {
  border-radius: 6px;
}

.nav__links {
  display: flex;
  gap: 4px;
}

.nav__links a {
  display: inline-flex;
  align-items: center;
  min-height: 40px;
  padding: 0 14px;
  border-radius: 999px;
  color: var(--text-2);
  font-size: 0.875rem;
  text-decoration: none;
  transition:
    color 0.18s var(--ease),
    background-color 0.18s var(--ease);
}

.nav__links a:hover {
  background: rgb(255 255 255 / 6%);
  color: var(--text);
}

.nav__right {
  display: flex;
  align-items: center;
  gap: 8px;
}

.nav__icon {
  display: grid;
  place-items: center;
  width: 40px;
  height: 40px;
  border-radius: 50%;
  color: var(--text-2);
  transition: color 0.18s var(--ease);
}

.nav__icon:hover {
  color: var(--text);
}

.nav__menu {
  display: none;
  place-items: center;
  width: 44px;
  height: 44px;
  padding: 0;
  border: 0;
  background: transparent;
  cursor: pointer;
}

.nav__menu span {
  display: grid;
  gap: 6px;
  width: 20px;
}

.nav__menu i {
  display: block;
  height: 1.5px;
  background: var(--text);
  transition: transform 0.2s var(--ease);
}

.nav__menu .is-open i:first-child {
  transform: translateY(3.75px) rotate(45deg);
}

.nav__menu .is-open i:last-child {
  transform: translateY(-3.75px) rotate(-45deg);
}

.nav__sheet {
  display: grid;
  padding: 8px 16px 20px;
}

.nav__sheet a {
  display: flex;
  align-items: center;
  justify-content: space-between;
  min-height: 52px;
  border-bottom: 1px solid var(--line);
  font-size: 1.0625rem;
  text-decoration: none;
}

.nav__sheet span {
  color: var(--text-3);
}

@media (max-width: 860px) {
  .nav__links,
  .nav__icon {
    display: none;
  }

  .nav__menu {
    display: grid;
  }
}
</style>
