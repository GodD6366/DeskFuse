<script setup lang="ts">
import { onBeforeUnmount, onMounted, ref, watch } from 'vue'
import { useTheme } from '../../composables/useTheme'

/**
 * 精密点阵舞台底纹：24px 基准点阵，逢 5 节点微亮形成游标尺节奏；
 * 鼠标经过时以指数阻尼在附近呈现极克制的冰蓝光学聚焦，页面不可见或减弱动态效果时静止。
 */
const canvas = ref<HTMLCanvasElement | null>(null)
const { isDark } = useTheme()
let frame = 0
let dirty = true
let cleanup: (() => void) | undefined

onMounted(() => {
  const el = canvas.value
  const ctx = el?.getContext('2d')
  if (!el || !ctx) return
  const reduced = window.matchMedia('(prefers-reduced-motion: reduce)').matches
  const GAP = 24
  let w = 0
  let h = 0
  let dpr = 1
  let lastT = performance.now()
  const pointer = { x: -9999, y: -9999, tx: -9999, ty: -9999, active: false }

  function resize() {
    dpr = Math.min(window.devicePixelRatio || 1, 2)
    w = window.innerWidth
    h = window.innerHeight
    el!.width = Math.round(w * dpr)
    el!.height = Math.round(h * dpr)
    ctx!.setTransform(dpr, 0, 0, dpr, 0, 0)
    dirty = true
    draw(performance.now())
  }

  function draw(now: number) {
    const dt = Math.min(0.05, Math.max(0.001, (now - lastT) / 1000))
    lastT = now

    // 指数阻尼跟随鼠标，快甩不跳
    const alpha = 1 - Math.exp(-10 * dt)
    pointer.x += (pointer.tx - pointer.x) * alpha
    pointer.y += (pointer.ty - pointer.y) * alpha

    const moving = Math.hypot(pointer.tx - pointer.x, pointer.ty - pointer.y) > 0.4
    if (!dirty && !moving) return
    dirty = false

    ctx!.clearRect(0, 0, w, h)
    const dark = isDark.value
    const baseRGB = dark ? '255,255,255' : '15,23,42'
    const accentRGB = dark ? '92,150,255' : '50,118,243'
    const R = 190

    let row = 0
    for (let y = GAP / 2; y < h; y += GAP, row++) {
      let col = 0
      for (let x = GAP / 2; x < w; x += GAP, col++) {
        const major = row % 5 === 0 && col % 5 === 0
        const d = pointer.active ? Math.hypot(x - pointer.x, y - pointer.y) : R + 1
        if (d < R) {
          const k = Math.pow(1 - d / R, 1.8)
          const r = (major ? 1.45 : 0.95) + k * 1.1
          ctx!.fillStyle = `rgba(${accentRGB},${(dark ? 0.14 : 0.1) + k * (dark ? 0.56 : 0.48)})`
          ctx!.beginPath()
          ctx!.arc(x, y, r, 0, Math.PI * 2)
          ctx!.fill()
        } else {
          const r = major ? 1.25 : 0.85
          const op = major ? (dark ? 0.14 : 0.14) : (dark ? 0.055 : 0.06)
          ctx!.fillStyle = `rgba(${baseRGB},${op})`
          ctx!.fillRect(x - r, y - r, r * 2, r * 2)
        }
      }
    }
  }

  function loop(now: number) {
    draw(now)
    frame = requestAnimationFrame(loop)
  }

  function onMove(event: PointerEvent) {
    if (event.pointerType !== 'mouse') return
    pointer.tx = event.clientX
    pointer.ty = event.clientY
    if (!pointer.active) {
      pointer.x = pointer.tx
      pointer.y = pointer.ty
      pointer.active = true
    }
    dirty = true
    if (reduced) draw(performance.now())
  }

  function onLeave() {
    pointer.active = false
    dirty = true
    if (reduced) draw(performance.now())
  }

  function onVisibility() {
    cancelAnimationFrame(frame)
    if (!document.hidden && !reduced) {
      lastT = performance.now()
      frame = requestAnimationFrame(loop)
    }
  }

  const stopWatch = watch(isDark, () => {
    dirty = true
    draw(performance.now())
  })

  resize()
  window.addEventListener('resize', resize)
  window.addEventListener('pointermove', onMove, { passive: true })
  document.addEventListener('pointerleave', onLeave)
  document.addEventListener('visibilitychange', onVisibility)
  if (!reduced) frame = requestAnimationFrame(loop)

  cleanup = () => {
    stopWatch()
    cancelAnimationFrame(frame)
    window.removeEventListener('resize', resize)
    window.removeEventListener('pointermove', onMove)
    document.removeEventListener('pointerleave', onLeave)
    document.removeEventListener('visibilitychange', onVisibility)
  }
})

onBeforeUnmount(() => cleanup?.())
</script>

<template>
  <canvas ref="canvas" class="field" aria-hidden="true"></canvas>
</template>

<style scoped>
.field {
  position: fixed;
  inset: 0;
  z-index: 0;
  width: 100%;
  height: 100%;
  pointer-events: none;
}
</style>
