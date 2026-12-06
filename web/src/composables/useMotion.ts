import { onBeforeUnmount, onMounted, ref } from 'vue'

/** 系统「减弱动态效果」偏好；演示类动画在为 true 时只保留结果状态。 */
export function useReducedMotion() {
  const reduced = ref(false)
  let query: MediaQueryList | undefined
  const sync = () => {
    reduced.value = Boolean(query?.matches)
  }
  onMounted(() => {
    query = window.matchMedia('(prefers-reduced-motion: reduce)')
    sync()
    query.addEventListener('change', sync)
  })
  onBeforeUnmount(() => query?.removeEventListener('change', sync))
  return reduced
}

/** 只在元素进入视口时运行的回调，用来让离屏演示停下来。 */
export function useInView(target: { value: Element | null }, margin = '120px') {
  const inView = ref(false)
  let observer: IntersectionObserver | undefined
  onMounted(() => {
    if (!target.value) return
    observer = new IntersectionObserver(
      (entries) => {
        inView.value = entries.some((entry) => entry.isIntersecting)
      },
      { rootMargin: margin },
    )
    observer.observe(target.value)
  })
  onBeforeUnmount(() => observer?.disconnect())
  return inView
}
