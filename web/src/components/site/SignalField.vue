<script setup lang="ts">
import { onBeforeUnmount, onMounted, ref } from 'vue'

/**
 * 全页背景：一张点阵「局域网」。指针附近的节点被点亮，偶尔有数据包沿网格线经过。
 * 纯装饰，aria-hidden；减弱动态效果时只绘制一次静态点阵。
 */
const canvas = ref<HTMLCanvasElement | null>(null)
let frame = 0
let cleanup: (() => void) | undefined

onMounted(() => {
  const el = canvas.value
  const ctx = el?.getContext('2d')
  if (!el || !ctx) return
  const reduced = window.matchMedia('(prefers-reduced-motion: reduce)').matches
  const GAP = 30
  let w = 0
  let h = 0
  let dpr = 1
  const pointer = { x: -9999, y: -9999, tx: -9999, ty: -9999 }
  type Packet = { x: number; y: number; dx: number; dy: number; life: number; hue: string }
  const packets: Packet[] = []

  function resize() {
    dpr = Math.min(window.devicePixelRatio || 1, 2)
    w = window.innerWidth
    h = window.innerHeight
    el!.width = Math.round(w * dpr)
    el!.height = Math.round(h * dpr)
    ctx!.setTransform(dpr, 0, 0, dpr, 0, 0)
    if (reduced) draw(0)
  }

  function spawn() {
    const horizontal = Math.random() > 0.5
    const col = Math.floor(Math.random() * (w / GAP)) * GAP + GAP / 2
    const row = Math.floor(Math.random() * (h / GAP)) * GAP + GAP / 2
    const dir = Math.random() > 0.5 ? 1 : -1
    packets.push({
      x: horizontal ? (dir > 0 ? 0 : w) : col,
      y: horizontal ? row : dir > 0 ? 0 : h,
      dx: horizontal ? dir * 3.2 : 0,
      dy: horizontal ? 0 : dir * 3.2,
      life: 1,
      hue: Math.random() > 0.35 ? '200,255,46' : '255,174,61',
    })
  }

  function draw(t: number) {
    ctx!.clearRect(0, 0, w, h)
    pointer.x += (pointer.tx - pointer.x) * 0.14
    pointer.y += (pointer.ty - pointer.y) * 0.14
    const R = 180
    for (let y = GAP / 2; y < h; y += GAP) {
      for (let x = GAP / 2; x < w; x += GAP) {
        const d = Math.hypot(x - pointer.x, y - pointer.y)
        const k = d < R ? 1 - d / R : 0
        if (k > 0) {
          ctx!.fillStyle = `rgba(200,255,46,${0.12 + k * 0.7})`
          const s = 1.2 + k * 1.6
          ctx!.fillRect(x - s / 2, y - s / 2, s, s)
        } else {
          ctx!.fillStyle = 'rgba(255,255,255,0.07)'
          ctx!.fillRect(x - 0.6, y - 0.6, 1.2, 1.2)
        }
      }
    }
    if (reduced) return
    if (packets.length < 4 && Math.random() < 0.015) spawn()
    for (let i = packets.length - 1; i >= 0; i--) {
      const p = packets[i]
      p.x += p.dx
      p.y += p.dy
      const len = 90
      const grad = ctx!.createLinearGradient(p.x - p.dx * (len / 3.2), p.y - p.dy * (len / 3.2), p.x, p.y)
      grad.addColorStop(0, `rgba(${p.hue},0)`)
      grad.addColorStop(1, `rgba(${p.hue},0.3)`)
      ctx!.strokeStyle = grad
      ctx!.lineWidth = 1
      ctx!.beginPath()
      ctx!.moveTo(p.x - p.dx * (len / 3.2), p.y - p.dy * (len / 3.2))
      ctx!.lineTo(p.x, p.y)
      ctx!.stroke()
      if (p.x < -len || p.x > w + len || p.y < -len || p.y > h + len) packets.splice(i, 1)
    }
    void t
  }

  function loop(t: number) {
    draw(t)
    frame = requestAnimationFrame(loop)
  }

  function onMove(event: PointerEvent) {
    if (event.pointerType !== 'mouse') return
    pointer.tx = event.clientX
    pointer.ty = event.clientY
    if (pointer.x < -1000) {
      pointer.x = pointer.tx
      pointer.y = pointer.ty
    }
    if (reduced) draw(0)
  }

  function onVisibility() {
    cancelAnimationFrame(frame)
    if (!document.hidden && !reduced) frame = requestAnimationFrame(loop)
  }

  resize()
  window.addEventListener('resize', resize)
  window.addEventListener('pointermove', onMove, { passive: true })
  document.addEventListener('visibilitychange', onVisibility)
  if (!reduced) frame = requestAnimationFrame(loop)

  cleanup = () => {
    cancelAnimationFrame(frame)
    window.removeEventListener('resize', resize)
    window.removeEventListener('pointermove', onMove)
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
