import { computed, onBeforeUnmount, onMounted, ref } from 'vue'

export type ThemeMode = 'light' | 'dark'

const STORAGE_KEY = 'df-theme'
const override = ref<ThemeMode | null>(null)
const systemDark = ref(false)
let initialized = false
let mediaQuery: MediaQueryList | null = null

function apply(mode: ThemeMode | null) {
  if (typeof document === 'undefined') return
  if (mode) document.documentElement.dataset.theme = mode
  else delete document.documentElement.dataset.theme
}

function init() {
  if (initialized || typeof window === 'undefined') return
  initialized = true
  mediaQuery = window.matchMedia('(prefers-color-scheme: dark)')
  systemDark.value = mediaQuery.matches
  mediaQuery.addEventListener('change', (e) => {
    systemDark.value = e.matches
  })
  try {
    const saved = localStorage.getItem(STORAGE_KEY)
    if (saved === 'light' || saved === 'dark') {
      override.value = saved
      apply(saved)
    }
  } catch {
    // 忽略受限环境下的存储错误
  }
}

/**
 * 浅色（纯白/冷白液态玻璃）与深色（深黑光学舞台）双模式管理。
 * 默认完全跟随系统 `prefers-color-scheme`，并允许访客一键临时/持久切换。
 */
export function useTheme() {
  init()

  const resolved = computed<ThemeMode>(() => override.value ?? (systemDark.value ? 'dark' : 'light'))
  const isDark = computed(() => resolved.value === 'dark')

  function toggle() {
    const next: ThemeMode = resolved.value === 'dark' ? 'light' : 'dark'
    override.value = next
    apply(next)
    try {
      localStorage.setItem(STORAGE_KEY, next)
    } catch {
      // 忽略受限存储
    }
  }

  onMounted(init)
  onBeforeUnmount(() => {})

  return { resolved, isDark, toggle }
}
