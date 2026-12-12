<script setup lang="ts">
import { nextTick, onBeforeUnmount, onMounted, ref, watch } from 'vue'
import GlyphIcon from '../GlyphIcon.vue'
import { useTheme } from '../../composables/useTheme'
import { useReducedMotion } from '../../composables/useMotion'

export interface DockItem {
  id: string
  name: string
  icon: string
  badge?: string
}

const props = defineProps<{
  items: readonly DockItem[]
  modelValue: string
  ariaLabel?: string
}>()

const emit = defineEmits<{
  (e: 'update:modelValue', id: string): void
}>()

const { isDark } = useTheme()
const reduced = useReducedMotion()

const trackEl = ref<HTMLElement | null>(null)
const canvasEl = ref<HTMLCanvasElement | null>(null)
const btnEls = ref<HTMLButtonElement[]>([])
const glReady = ref(false)
const reduceTransparency = ref(false)

/**
 * WebGL2 真实光学液态玻璃分段胶囊：
 * - 底层由高 DPI Canvas 2D 清晰绘制轨道、标签与图标；
 * - 顶层 WebGL2 Fragment Shader 按 SDF 圆角胶囊法向计算真实折射、边缘色散与菲涅尔高光；
 * - 弹簧动力学 + 鼠标指数阻尼驱动，静止后自动停帧以保持 0% 空闲开销；
 * - 不可用或开启降低透明度/减弱动态效果时自动退回高清 CSS 镜面胶囊。
 */
interface Rect { x: number; w: number }
let rects: Rect[] = []
let trackW = 0
let trackH = 0
let dpr = 1

// 弹簧状态：当前胶囊中心 x、宽 w、速度 vx/vw、指针影响偏移
const spring = {
  x: 0,
  vx: 0,
  w: 0,
  vw: 0,
  tx: 0,
  tw: 0,
  pointerX: -1,
  hovering: false,
  press: 0,
  tPress: 0,
  settled: false,
}

let gl: WebGL2RenderingContext | null = null
let program: WebGLProgram | null = null
let tex: WebGLTexture | null = null
let bgCanvas: HTMLCanvasElement | null = null
let bgCtx: CanvasRenderingContext2D | null = null
let uLocs: Record<string, WebGLUniformLocation | null> = {}
let rafId = 0
let lastTime = 0
let resizeObs: ResizeObserver | null = null

const VERT = `#version 300 es
precision highp float;
const vec2 POS[3] = vec2[3](vec2(-1.0, -1.0), vec2(3.0, -1.0), vec2(-1.0, 3.0));
out vec2 vUv;
void main() {
  vec2 p = POS[gl_VertexID];
  vUv = p * 0.5 + 0.5;
  gl_Position = vec4(p, 0.0, 1.0);
}
`

const FRAG = `#version 300 es
precision highp float;

in vec2 vUv;
out vec4 outColor;

uniform sampler2D uBg;
uniform vec2 uRes;
uniform vec2 uLensCenter;
uniform vec2 uLensHalf;
uniform float uRadius;
uniform float uVelocity;
uniform float uPress;
uniform float uDark;

float sdRoundBox(vec2 p, vec2 b, float r) {
  vec2 q = abs(p) - b + vec2(r);
  return min(max(q.x, q.y), 0.0) + length(max(q, 0.0)) - r;
}

vec2 calcGrad(vec2 p, vec2 b, float r) {
  float e = 0.75;
  float dx = sdRoundBox(p + vec2(e, 0.0), b, r) - sdRoundBox(p - vec2(e, 0.0), b, r);
  float dy = sdRoundBox(p + vec2(0.0, e), b, r) - sdRoundBox(p - vec2(0.0, e), b, r);
  vec2 g = vec2(dx, dy);
  float l = length(g);
  return l > 1e-4 ? g / l : vec2(0.0);
}

vec4 sampleBg(vec2 px) {
  vec2 uv = clamp(px / uRes, vec2(0.001), vec2(0.999));
  return texture(uBg, uv);
}

void main() {
  vec2 px = vec2(vUv.x * uRes.x, (1.0 - vUv.y) * uRes.y);
  vec4 base = sampleBg(px);

  // 随水平速度与按压产生极克制的液态张力形变
  float stretch = clamp(abs(uVelocity) * 0.0016, 0.0, 0.07);
  vec2 halfSize = vec2(
    uLensHalf.x * (1.0 + stretch) * (1.0 - uPress * 0.02),
    uLensHalf.y * (1.0 - stretch * 0.55) * (1.0 - uPress * 0.025)
  );
  float radius = min(uRadius, min(halfSize.x, halfSize.y));

  vec2 rel = px - uLensCenter;
  float d = sdRoundBox(rel, halfSize, radius);

  // 透镜外部：两层阴影（中性环境影 + 淡冷蓝透射影）
  if (d > 0.0) {
    float amb = exp(-d * 0.16) * (uDark > 0.5 ? 0.34 : 0.09);
    float drop = exp(-sdRoundBox(rel - vec2(0.0, 3.0), halfSize * 0.96, radius) * 0.14);
    drop = clamp(drop, 0.0, 1.0) * (uDark > 0.5 ? 0.24 : 0.08);
    vec3 col = base.rgb;
    col = mix(col, vec3(0.03, 0.05, 0.1), amb);
    vec3 coolTint = uDark > 0.5 ? vec3(0.18, 0.42, 0.95) : vec3(0.19, 0.46, 0.95);
    col = mix(col, coolTint, drop * 0.38);
    outColor = vec4(col, base.a);
    return;
  }

  // 透镜内部：计算边缘曲率与法线
  float edgeWidth = min(15.0, halfSize.y * 0.85);
  float edgeT = clamp(1.0 - (-d) / edgeWidth, 0.0, 1.0);
  // 边缘陡峭、中心平滑通透（保证文字零畸变）
  float curve = pow(edgeT, 2.15);
  vec2 n = calcGrad(rel, halfSize, radius);

  // 轻微凸面中心放大 + 边缘法向折射 + RGB 微弱色散
  vec2 centerMag = -rel * 0.028 * (1.0 - curve * 0.65);
  float refractAmp = 10.5 * curve;
  float disp = 1.9 * curve;

  vec2 uvR = px + centerMag - n * (refractAmp + disp);
  vec2 uvG = px + centerMag - n * refractAmp;
  vec2 uvB = px + centerMag - n * (refractAmp - disp);

  float r = sampleBg(uvR).r;
  float g = sampleBg(uvG).g;
  float b = sampleBg(uvB).b;
  vec3 refracted = vec3(r, g, b);

  // 玻璃体内部极轻微通透提亮（绝不死白/死灰磨砂）
  vec3 glassBody = uDark > 0.5
    ? mix(refracted * 1.12, vec3(0.36, 0.58, 1.0), 0.09 + curve * 0.12)
    : mix(refracted, vec3(1.0), 0.26 + curve * 0.16);

  // 顶边 45° 菲涅尔镜面高光 + 底部冰蓝冷色透射反射
  float topRim = smoothstep(0.35, 1.0, curve) * clamp(-n.y * 0.85 - n.x * 0.25 + 0.35, 0.0, 1.0);
  float botRim = smoothstep(0.45, 1.0, curve) * clamp(n.y * 0.9 + n.x * 0.2 + 0.15, 0.0, 1.0);
  float hairline = smoothstep(1.8, 0.0, -d);

  vec3 specCol = vec3(1.0);
  vec3 iceCol = uDark > 0.5 ? vec3(0.36, 0.62, 1.0) : vec3(0.14, 0.64, 0.96);

  glassBody += specCol * topRim * (uDark > 0.5 ? 0.34 : 0.72);
  glassBody = mix(glassBody, iceCol, botRim * (uDark > 0.5 ? 0.34 : 0.24));
  glassBody = mix(
    glassBody,
    uDark > 0.5 ? vec3(0.75, 0.86, 1.0) : vec3(0.2, 0.47, 0.95),
    hairline * (uDark > 0.5 ? 0.32 : 0.28)
  );

  // 边缘抗锯齿融合
  float aa = smoothstep(0.0, -1.3, d);
  vec3 finalRgb = mix(base.rgb, glassBody, aa);
  outColor = vec4(finalRgb, base.a);
}
`

function compileShader(context: WebGL2RenderingContext, type: number, src: string): WebGLShader | null {
  const s = context.createShader(type)
  if (!s) return null
  context.shaderSource(s, src)
  context.compileShader(s)
  if (!context.getShaderParameter(s, context.COMPILE_STATUS)) {
    context.deleteShader(s)
    return null
  }
  return s
}

function drawIconPath(ctx: CanvasRenderingContext2D, name: string, cx: number, cy: number, size: number) {
  const s = size / 24
  ctx.save()
  ctx.translate(cx - size / 2, cy - size / 2)
  ctx.scale(s, s)
  ctx.lineWidth = 1.8
  ctx.lineCap = 'round'
  ctx.lineJoin = 'round'
  ctx.beginPath()
  if (name === 'clipboard') {
    ctx.roundRect(5, 4, 14, 17, 2)
    ctx.moveTo(9, 4)
    ctx.lineTo(9, 3.2)
    ctx.arcTo(9, 2, 10.2, 2, 1.2)
    ctx.lineTo(13.8, 2)
    ctx.arcTo(15, 2, 15, 3.2, 1.2)
    ctx.lineTo(15, 4)
    ctx.moveTo(8, 9)
    ctx.lineTo(16, 9)
    ctx.moveTo(8, 13)
    ctx.lineTo(16, 13)
    ctx.moveTo(8, 17)
    ctx.lineTo(13, 17)
  } else if (name === 'keyboard') {
    ctx.roundRect(2, 5, 20, 14, 3)
    for (const y of [9, 12]) {
      for (const x of [6, 10, 14, 18]) {
        ctx.moveTo(x, y)
        ctx.lineTo(x + 0.1, y)
      }
    }
    ctx.moveTo(8, 15)
    ctx.lineTo(16, 15)
  } else if (name === 'folder') {
    ctx.moveTo(3, 7.5)
    ctx.arcTo(3, 6, 4.5, 6, 1.5)
    ctx.lineTo(9.5, 6)
    ctx.lineTo(11.5, 8)
    ctx.lineTo(19.5, 8)
    ctx.arcTo(21, 8, 21, 9.5, 1.5)
    ctx.lineTo(21, 17.5)
    ctx.arcTo(21, 19, 19.5, 19, 1.5)
    ctx.lineTo(4.5, 19)
    ctx.arcTo(3, 19, 3, 17.5, 1.5)
    ctx.closePath()
  } else if (name === 'mic') {
    ctx.roundRect(9, 3, 6, 11, 3)
    ctx.moveTo(5.5, 11)
    ctx.arc(12, 11, 6.5, Math.PI, 0, true)
    ctx.moveTo(12, 17.5)
    ctx.lineTo(12, 21)
    ctx.moveTo(9, 21)
    ctx.lineTo(15, 21)
  } else if (name === 'window') {
    ctx.roundRect(3, 4, 18, 16, 2)
    ctx.moveTo(3, 8.5)
    ctx.lineTo(21, 8.5)
    ctx.moveTo(6, 6.2)
    ctx.lineTo(6.05, 6.2)
    ctx.moveTo(9, 6.2)
    ctx.lineTo(9.05, 6.2)
  }
  ctx.stroke()
  ctx.restore()
}

/** 用 Canvas 2D 高清绘制底层轨道与按钮标签，供给 WebGL2 着色器实时光学折射 */
function renderBackdropTexture() {
  if (!gl || !tex || !bgCanvas || !bgCtx || trackW <= 0 || trackH <= 0) return
  bgCanvas.width = Math.round(trackW * dpr)
  bgCanvas.height = Math.round(trackH * dpr)
  bgCtx.setTransform(dpr, 0, 0, dpr, 0, 0)
  bgCtx.clearRect(0, 0, trackW, trackH)

  const dark = isDark.value
  const pad = 1

  // 轨道底色
  bgCtx.beginPath()
  bgCtx.roundRect(pad, pad, trackW - pad * 2, trackH - pad * 2, (trackH - pad * 2) / 2)
  bgCtx.fillStyle = dark ? '#12151d' : '#eef1f7'
  bgCtx.fill()

  // 精密底纹微刻度（逢 5 加长，穿透玻璃边缘时能看到清晰光学折射）
  bgCtx.save()
  bgCtx.clip()
  const step = 8
  for (let x = 16, i = 0; x < trackW - 16; x += step, i++) {
    const major = i % 5 === 0
    const edgeFade = Math.min(1, Math.min(x, trackW - x) / 48)
    const h = major ? 5 : 2.5
    bgCtx.fillStyle = dark
      ? `rgba(255,255,255,${(major ? 0.14 : 0.06) * edgeFade})`
      : `rgba(15,23,42,${(major ? 0.14 : 0.055) * edgeFade})`
    bgCtx.fillRect(x, trackH - h - 3, 1, h)
  }
  bgCtx.restore()

  // 绘制每个 Tab 的图标与文字（分层清晰绘制）
  const activeIdx = props.items.findIndex((i) => i.id === props.modelValue)
  bgCtx.textAlign = 'left'
  bgCtx.textBaseline = 'middle'

  props.items.forEach((item, idx) => {
    const r = rects[idx]
    if (!r) return
    const selected = idx === activeIdx
    const color = selected
      ? dark
        ? '#ffffff'
        : '#0d1016'
      : dark
        ? 'rgba(220,226,238,0.68)'
        : 'rgba(13,16,22,0.58)'
    const iconColor = selected
      ? dark
        ? '#5c96ff'
        : '#3276f3'
      : color

    const font = `${selected ? 600 : 500} 14px -apple-system, BlinkMacSystemFont, "SF Pro Text", "PingFang SC", sans-serif`
    bgCtx!.font = font
    const textW = bgCtx!.measureText(item.name).width
    const iconSize = 16
    const gap = 7
    const totalW = iconSize + gap + textW
    const startX = r.x + (r.w - totalW) / 2
    const cy = trackH / 2

    bgCtx!.strokeStyle = iconColor
    drawIconPath(bgCtx!, item.icon, startX + iconSize / 2, cy, iconSize)
    bgCtx!.fillStyle = color
    bgCtx!.fillText(item.name, startX + iconSize + gap, cy + 0.5)
  })

  gl.bindTexture(gl.TEXTURE_2D, tex)
  gl.texImage2D(gl.TEXTURE_2D, 0, gl.RGBA, gl.RGBA, gl.UNSIGNED_BYTE, bgCanvas)
}

function measure(snap = false) {
  const track = trackEl.value
  if (!track) return
  const tr = track.getBoundingClientRect()
  trackW = Math.round(tr.width)
  trackH = Math.round(tr.height)
  dpr = Math.min(window.devicePixelRatio || 1, 2)

  rects = props.items.map((_, i) => {
    const btn = btnEls.value[i]
    if (!btn) return { x: 0, w: 0 }
    const br = btn.getBoundingClientRect()
    return { x: br.left - tr.left, w: br.width }
  })

  const idx = Math.max(
    0,
    props.items.findIndex((item) => item.id === props.modelValue),
  )
  const target = rects[idx]
  if (target) {
    spring.tx = target.x + target.w / 2
    spring.tw = target.w
    if (snap || spring.w === 0) {
      spring.x = spring.tx
      spring.w = spring.tw
      spring.vx = 0
      spring.vw = 0
    }
  }

  if (gl && canvasEl.value && trackW > 0 && trackH > 0) {
    canvasEl.value.width = Math.round(trackW * dpr)
    canvasEl.value.height = Math.round(trackH * dpr)
    gl.viewport(0, 0, canvasEl.value.width, canvasEl.value.height)
    renderBackdropTexture()
    wake()
  }
}

function drawFrame(now: number) {
  if (!gl || !program || !glReady.value) return
  const dt = Math.min(0.032, Math.max(0.001, (now - lastTime) / 1000))
  lastTime = now

  // 目标中心：悬停时带极克制的磁力跟随，松手弹簧回正到选中项
  let desiredX = spring.tx
  if (spring.hovering && spring.pointerX >= 0) {
    const delta = spring.pointerX - spring.tx
    desiredX = spring.tx + Math.tanh(delta / 90) * 14
  }

  // 欠阻尼微回弹弹簧（response ~0.3s, damping ~0.82）
  const k = 260
  const c = 26
  const ax = (desiredX - spring.x) * k - spring.vx * c
  spring.vx += ax * dt
  spring.x += spring.vx * dt

  const aw = (spring.tw - spring.w) * 240 - spring.vw * 26
  spring.vw += aw * dt
  spring.w += spring.vw * dt

  spring.press += (spring.tPress - spring.press) * (1 - Math.exp(-18 * dt))

  const halfW = Math.max(24, (spring.w - 4) / 2)
  const halfH = Math.max(14, (trackH - 10) / 2)

  gl.useProgram(program)
  gl.uniform2f(uLocs.uRes, trackW * dpr, trackH * dpr)
  gl.uniform2f(uLocs.uLensCenter, spring.x * dpr, (trackH / 2) * dpr)
  gl.uniform2f(uLocs.uLensHalf, halfW * dpr, halfH * dpr)
  gl.uniform1f(uLocs.uRadius, halfH * dpr)
  gl.uniform1f(uLocs.uVelocity, spring.vx)
  gl.uniform1f(uLocs.uPress, spring.press)
  gl.uniform1f(uLocs.uDark, isDark.value ? 1.0 : 0.0)
  gl.drawArrays(gl.TRIANGLES, 0, 3)

  const still =
    Math.abs(desiredX - spring.x) < 0.08 &&
    Math.abs(spring.vx) < 0.4 &&
    Math.abs(spring.tw - spring.w) < 0.08 &&
    Math.abs(spring.vw) < 0.4 &&
    Math.abs(spring.tPress - spring.press) < 0.01

  if (!still) {
    rafId = requestAnimationFrame(drawFrame)
  } else {
    rafId = 0
    spring.settled = true
  }
}

function wake() {
  if (!glReady.value) return
  spring.settled = false
  if (!rafId) {
    lastTime = performance.now()
    rafId = requestAnimationFrame(drawFrame)
  }
}

function initWebGL() {
  if (reduced.value || reduceTransparency.value) {
    glReady.value = false
    return
  }
  const canvas = canvasEl.value
  if (!canvas) return
  const context = canvas.getContext('webgl2', { alpha: true, antialias: true, premultipliedAlpha: false })
  if (!context) return
  const vs = compileShader(context, context.VERTEX_SHADER, VERT)
  const fs = compileShader(context, context.FRAGMENT_SHADER, FRAG)
  if (!vs || !fs) return
  const prog = context.createProgram()
  if (!prog) return
  context.attachShader(prog, vs)
  context.attachShader(prog, fs)
  context.linkProgram(prog)
  if (!context.getProgramParameter(prog, context.LINK_STATUS)) {
    context.deleteProgram(prog)
    return
  }

  gl = context
  program = prog
  bgCanvas = document.createElement('canvas')
  bgCtx = bgCanvas.getContext('2d')

  tex = gl.createTexture()
  gl.bindTexture(gl.TEXTURE_2D, tex)
  gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MIN_FILTER, gl.LINEAR)
  gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MAG_FILTER, gl.LINEAR)
  gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_S, gl.CLAMP_TO_EDGE)
  gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_T, gl.CLAMP_TO_EDGE)

  uLocs = {
    uBg: gl.getUniformLocation(program, 'uBg'),
    uRes: gl.getUniformLocation(program, 'uRes'),
    uLensCenter: gl.getUniformLocation(program, 'uLensCenter'),
    uLensHalf: gl.getUniformLocation(program, 'uLensHalf'),
    uRadius: gl.getUniformLocation(program, 'uRadius'),
    uVelocity: gl.getUniformLocation(program, 'uVelocity'),
    uPress: gl.getUniformLocation(program, 'uPress'),
    uDark: gl.getUniformLocation(program, 'uDark'),
  }
  gl.useProgram(program)
  gl.uniform1i(uLocs.uBg, 0)
  glReady.value = true
}

function select(id: string) {
  emit('update:modelValue', id)
}

function onKey(event: KeyboardEvent, index: number) {
  const map: Record<string, number> = {
    ArrowRight: index + 1,
    ArrowDown: index + 1,
    ArrowLeft: index - 1,
    ArrowUp: index - 1,
    Home: 0,
    End: props.items.length - 1,
  }
  if (!(event.key in map)) return
  event.preventDefault()
  const next = (map[event.key] + props.items.length) % props.items.length
  select(props.items[next].id)
  requestAnimationFrame(() => btnEls.value[next]?.focus())
}

function onPointerMove(e: PointerEvent) {
  if (!trackEl.value || e.pointerType !== 'mouse') return
  const r = trackEl.value.getBoundingClientRect()
  spring.hovering = true
  spring.pointerX = e.clientX - r.left
  wake()
}

function onPointerLeave() {
  spring.hovering = false
  spring.tPress = 0
  wake()
}

function onPointerDown() {
  spring.tPress = 1
  wake()
}

function onPointerUp() {
  spring.tPress = 0
  wake()
}

watch(
  () => props.modelValue,
  async () => {
    await nextTick()
    measure(false)
    if (glReady.value) {
      renderBackdropTexture()
      wake()
    }
  },
)

watch(isDark, () => {
  if (glReady.value) {
    renderBackdropTexture()
    wake()
  }
})

watch([reduced, reduceTransparency], () => {
  if (reduced.value || reduceTransparency.value) {
    cancelAnimationFrame(rafId)
    rafId = 0
    glReady.value = false
  } else if (!glReady.value) {
    initWebGL()
    measure(true)
  }
})

onMounted(async () => {
  const rtMedia = window.matchMedia('(prefers-reduced-transparency: reduce)')
  reduceTransparency.value = rtMedia.matches
  rtMedia.addEventListener('change', (e) => {
    reduceTransparency.value = e.matches
  })

  await nextTick()
  initWebGL()
  measure(true)

  if (trackEl.value && typeof ResizeObserver !== 'undefined') {
    resizeObs = new ResizeObserver(() => measure(true))
    resizeObs.observe(trackEl.value)
  }
})

onBeforeUnmount(() => {
  cancelAnimationFrame(rafId)
  resizeObs?.disconnect()
  if (gl && tex) gl.deleteTexture(tex)
  if (gl && program) gl.deleteProgram(program)
})
</script>

<template>
  <div
    ref="trackEl"
    class="lg-dock"
    :class="{ 'has-gl': glReady }"
    role="tablist"
    :aria-label="ariaLabel ?? '功能演示'"
    @pointermove="onPointerMove"
    @pointerleave="onPointerLeave"
    @pointerdown="onPointerDown"
    @pointerup="onPointerUp"
  >
    <canvas ref="canvasEl" class="lg-dock__gl" aria-hidden="true"></canvas>
    <button
      v-for="(item, i) in items"
      :key="item.id"
      :ref="(el) => { if (el) btnEls[i] = el as HTMLButtonElement }"
      class="lg-dock__tab"
      :class="{ 'is-active': modelValue === item.id }"
      type="button"
      role="tab"
      :id="`lab-tab-${item.id}`"
      :aria-selected="modelValue === item.id"
      :tabindex="modelValue === item.id ? 0 : -1"
      @click="select(item.id)"
      @keydown="onKey($event, i)"
    >
      <GlyphIcon :name="item.icon" :size="16" />
      <span>{{ item.name }}</span>
    </button>
  </div>
</template>

<style scoped>
.lg-dock {
  position: relative;
  display: inline-flex;
  align-items: center;
  gap: 4px;
  max-width: 100%;
  padding: 5px;
  border: 1px solid var(--line);
  border-radius: 999px;
  background: var(--stage-subtle);
  box-shadow:
    inset 0 1px 2px rgb(15 23 42 / 5%),
    0 1px 0 var(--glass-specular);
  overflow-x: auto;
  scrollbar-width: none;
}

.lg-dock__gl {
  position: absolute;
  inset: 0;
  z-index: 2;
  width: 100%;
  height: 100%;
  border-radius: inherit;
  pointer-events: none;
  opacity: 0;
}

.lg-dock.has-gl .lg-dock__gl {
  opacity: 1;
}

.lg-dock__tab {
  position: relative;
  z-index: 3;
  display: inline-flex;
  flex: none;
  align-items: center;
  gap: 7px;
  min-height: 42px;
  padding: 0 21px;
  border: 1px solid transparent;
  border-radius: 999px;
  background: transparent;
  color: var(--text-2);
  font-size: 0.875rem;
  font-weight: 500;
  white-space: nowrap;
  cursor: pointer;
  transition:
    background-color 0.2s var(--ease),
    color 0.2s var(--ease),
    border-color 0.2s var(--ease),
    box-shadow 0.2s var(--ease);
}

.lg-dock__tab:hover {
  color: var(--text);
}

/* 无 WebGL2 / 减弱动态效果时的干净镜面胶囊退回态 */
.lg-dock:not(.has-gl) .lg-dock__tab.is-active {
  border-color: var(--glass-rim);
  background: var(--bg-elevated);
  color: var(--text);
  font-weight: 600;
  box-shadow:
    inset 0 1px 0 var(--glass-specular),
    var(--shadow-card);
}

.lg-dock:not(.has-gl) .lg-dock__tab.is-active :deep(svg) {
  color: var(--accent);
}

/* WebGL2 接管光学折射绘制时，DOM 按钮文字透明但保持完整点击热区与键盘焦点环 */
.lg-dock.has-gl .lg-dock__tab {
  color: transparent;
}

.lg-dock.has-gl .lg-dock__tab :deep(svg) {
  opacity: 0;
}

@media (max-width: 640px) {
  /* Fit all five labels without clipping the WebGL texture on narrow screens. */
  .lg-dock {
    width: 100%;
    gap: 0;
    padding: 3px;
  }

  .lg-dock__gl,
  .lg-dock__tab :deep(svg) {
    display: none;
  }

  .lg-dock .lg-dock__tab {
    flex: 1 0 auto;
    justify-content: center;
    padding: 0 3px;
    color: var(--text-2);
    font-size: clamp(12px, 3.5vw, 14px);
  }

  .lg-dock .lg-dock__tab.is-active {
    background: var(--bg-elevated);
    box-shadow: var(--shadow-card);
    color: var(--text);
    font-weight: 600;
  }
}
</style>
