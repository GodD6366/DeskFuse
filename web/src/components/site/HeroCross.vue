<script setup lang="ts">
import { computed, onBeforeUnmount, reactive, ref, watch } from 'vue'
import { useDownloads } from '../../composables/useDownloads'
import { useInView, useReducedMotion } from '../../composables/useMotion'

/**
 * 首屏液态玻璃跨屏舞台：
 * - 三台电脑各干各的：Mac mini 写代码、MacBook Pro 看视频、Windows 打纸牌；
 * - 无人操作时自动无缝演示；鼠标移入舞台后平滑切换为指数阻尼亲自控制，滑过屏边触发折射涟漪，
 *   移出后自动平滑回到演示循环；支持暂停与减弱动态效果。
 */
type Side = 'local' | 'remote' | 'win'
interface Pt { x: number; y: number }
interface Box { x: number; y: number; w: number; h: number }

const { tag, prerelease } = useDownloads()
const reduced = useReducedMotion()
const stage = ref<HTMLElement | null>(null)
const inView = useInView(stage)

const VB = { w: 1680, h: 1052 }
const SCREEN: Record<Side, Box> = {
  local: { x: 24, y: 24, w: 800, h: 492 },
  remote: { x: 866, y: 88, w: 790, h: 486 },
  win: { x: 186, y: 564, w: 638, h: 392 },
}

const DEVICES: { side: Side; name: string; task: string; link: string }[] = [
  { side: 'local', name: 'Mac mini', task: '写代码', link: '本机' },
  { side: 'remote', name: 'MacBook Pro', task: '看视频', link: '0.8 ms · 雷电' },
  { side: 'win', name: 'Windows', task: '打牌', link: '1.4 ms · 局域网' },
]

const screenStyle = (side: Side) => {
  const r = SCREEN[side]
  return {
    left: `${(r.x / VB.w) * 100}%`,
    top: `${(r.y / VB.h) * 100}%`,
    width: `${(r.w / VB.w) * 100}%`,
    height: `${(r.h / VB.h) * 100}%`,
  }
}

const labelAt = (side: Side) => {
  const r = SCREEN[side]
  return { left: `${((r.x + 6) / VB.w) * 100}%`, top: `${((r.y + r.h + 14) / VB.h) * 100}%` }
}

function pt(side: Side, x: number, y: number): Pt {
  const r = SCREEN[side]
  return { x: (r.x + x * r.w) / VB.w, y: (r.y + y * r.h) / VB.h }
}

function local(side: Side, p: Pt): Pt {
  const r = SCREEN[side]
  const c = (v: number) => Math.min(0.992, Math.max(0.008, v))
  return { x: c((p.x * VB.w - r.x) / r.w), y: c((p.y * VB.h - r.y) / r.h) }
}

function hitSide(p: Pt): Side | null {
  const vx = p.x * VB.w
  const vy = p.y * VB.h
  for (const side of ['local', 'remote', 'win'] as const) {
    const r = SCREEN[side]
    if (vx >= r.x && vx <= r.x + r.w && vy >= r.y && vy <= r.y + r.h) return side
  }
  return null
}

const pctBox = (b: Box) => ({ left: `${b.x * 100}%`, top: `${b.y * 100}%`, width: `${b.w * 100}%`, height: `${b.h * 100}%` })
const pctAt = (p: Pt) => ({ left: `${p.x * 100}%`, top: `${p.y * 100}%` })

// ---------- Mac mini：代码编辑器 ----------
type Tok = [cls: string, text: string]
const CODE: Tok[][] = [
  [['cm', '// 鼠标滑到哪台，键盘就跟到哪台']],
  [['kw', 'func '], ['fn', 'handoff'], ['p', '(to peer: '], ['ty', 'Device'], ['p', ') {']],
  [['p', '  cursor.'], ['fn', 'move'], ['p', '(to: peer)']],
  [['p', '  keyboard.'], ['fn', 'follow'], ['p', '(cursor)']],
  [['p', '  clipboard.'], ['fn', 'sync'], ['p', '(with: peer)']],
  [['p', '}']],
]
const lineLen = CODE.map((l) => l.reduce((n, [, t]) => n + t.length, 0))
const upTo = (n: number) => lineLen.slice(0, n).reduce((a, b) => a + b + 1, 0)
const EDITOR: Box = { x: 0.05, y: 0.1, w: 0.62, h: 0.7 }
const PLAYER: Box = { x: 0.05, y: 0.1, w: 0.9, h: 0.76 }
const GAME: Box = { x: 0.03, y: 0.05, w: 0.94, h: 0.8 }
const inGame = (p: Pt) => ({ x: GAME.x + GAME.w * p.x, y: GAME.y + GAME.h * p.y })
const HAND = [
  { r: 'K', s: '♠' }, { r: 'K', s: '♥' }, { r: '7', s: '♣' }, { r: 'K', s: '♦' },
  { r: '4', s: '♥' }, { r: '9', s: '♠' }, { r: '2', s: '♣' },
]
const PICK = [0, 1, 3]
const handAt = (i: number): Pt => ({ x: 0.2 + i * 0.085, y: 0.74 })
const playAt = (k: number): Pt => ({ x: 0.38 + k * 0.1, y: 0.36 })
const PLAY_BTN: Pt = { x: 0.88, y: 0.74 }

const cursor = reactive({ x: 0, y: 0, side: 'local' as Side, down: false })
const s = reactive({
  typed: 0,
  paused: false,
  sel: [] as number[],
  played: false,
  score: 1240,
  key: null as null | { side: Side; label: string },
  toast: null as null | { side: Side; text: string },
})
const bursts = ref<{ id: number; x: number; y: number }[]>([])
const stopped = ref(false)
const manual = ref(false)
let burstId = 0

const activeDevice = computed(() => DEVICES.find((d) => d.side === cursor.side) ?? DEVICES[0])

const code = computed(() => {
  let budget = s.typed
  return CODE.map((line, i) => {
    const out: Tok[] = []
    for (const [cls, text] of line) {
      if (budget <= 0) break
      out.push([cls, text.slice(0, budget)])
      budget -= text.length
    }
    const shown = out.length > 0 || budget >= 0
    budget -= 1
    return { n: i + 1, toks: out, shown }
  })
})
const caretLine = computed(() => {
  const lines = code.value
  for (let i = lines.length - 1; i >= 0; i--) if (lines[i].shown) return i
  return 0
})

function cardAt(i: number) {
  const k = PICK.indexOf(i)
  if (s.played && k >= 0) return inGame(playAt(k))
  const p = inGame(handAt(i))
  return s.sel.includes(i) ? { x: p.x, y: p.y - 0.06 } : p
}

function reset() {
  Object.assign(s, { typed: upTo(1), paused: false, sel: [], played: false, score: 1240, key: null, toast: null })
  Object.assign(cursor, { ...pt('local', 0.4, 0.5), side: 'local', down: false })
}
reset()

function burst(p: Pt) {
  const id = ++burstId
  bursts.value.push({ id, ...p })
  setTimeout(() => (bursts.value = bursts.value.filter((b) => b.id !== id)), 850)
}

// ---------- 自动演示控制 ----------
const STOP = Symbol('stop')
let token = 0
let running = false
let frame = 0
let glideDone: (() => void) | undefined

// 手动接管时的指数阻尼目标与恢复定时器
const targetPt = { x: cursor.x, y: cursor.y }
let manualRaf = 0
let manualLast = 0
let resumeTimer = 0

function stopAuto() {
  token++
  running = false
  cancelAnimationFrame(frame)
  glideDone?.()
  glideDone = undefined
}

function stopManualLoop() {
  cancelAnimationFrame(manualRaf)
  manualRaf = 0
}

function runManualLoop(now: number) {
  const dt = Math.min(0.04, Math.max(0.001, (now - manualLast) / 1000))
  manualLast = now
  // 指数阻尼：跟手但不生硬跳动
  const k = 1 - Math.exp(-16 * dt)
  cursor.x += (targetPt.x - cursor.x) * k
  cursor.y += (targetPt.y - cursor.y) * k

  const over = hitSide(cursor)
  if (over && over !== cursor.side) {
    burst({ x: cursor.x, y: cursor.y })
    cursor.side = over
  }

  if (manual.value || Math.hypot(targetPt.x - cursor.x, targetPt.y - cursor.y) > 0.0006) {
    manualRaf = requestAnimationFrame(runManualLoop)
  } else {
    manualRaf = 0
  }
}

function onStageMove(e: PointerEvent) {
  if (reduced.value || e.pointerType !== 'mouse' || !stage.value) return
  const rect = stage.value.getBoundingClientRect()
  const nx = Math.min(0.99, Math.max(0.01, (e.clientX - rect.left) / rect.width))
  const ny = Math.min(0.99, Math.max(0.01, (e.clientY - rect.top) / rect.height))
  targetPt.x = nx
  targetPt.y = ny
  clearTimeout(resumeTimer)
  if (!manual.value) {
    manual.value = true
    stopAuto()
    s.typed = upTo(6)
    manualLast = performance.now()
    if (!manualRaf) manualRaf = requestAnimationFrame(runManualLoop)
  }
}

function onStageDown(e: PointerEvent) {
  if (reduced.value || e.pointerType !== 'mouse') return
  onStageMove(e)
  cursor.down = true
  const over = hitSide(targetPt)
  if (over === 'remote') {
    s.paused = !s.paused
    s.key = { side: 'remote', label: '空格' }
    setTimeout(() => {
      if (s.key?.side === 'remote') s.key = null
    }, 520)
  } else if (over === 'win') {
    s.played = !s.played
    s.sel = s.played ? [...PICK] : []
    s.score = s.played ? 1540 : 1240
    if (s.played) {
      s.toast = { side: 'win', text: '三条 K · +300' }
      setTimeout(() => {
        if (s.toast?.side === 'win') s.toast = null
      }, 1100)
    }
  } else if (over === 'local') {
    s.key = { side: 'local', label: '⌘ S' }
    setTimeout(() => {
      if (s.key?.side === 'local') s.key = null
    }, 520)
  }
}

function onStageUp() {
  cursor.down = false
}

function onStageLeave() {
  cursor.down = false
  if (!manual.value) return
  clearTimeout(resumeTimer)
  resumeTimer = window.setTimeout(() => {
    manual.value = false
    stopManualLoop()
    if (!reduced.value && !stopped.value && inView.value) void play()
  }, 1600)
}

function glide(to: Pt, ms: number) {
  cancelAnimationFrame(frame)
  const from = { x: cursor.x, y: cursor.y }
  const start = performance.now()
  return new Promise<void>((resolve) => {
    glideDone = resolve
    const tick = (now: number) => {
      const t = Math.min(1, (now - start) / ms)
      const e = t < 0.5 ? 4 * t * t * t : 1 - (-2 * t + 2) ** 3 / 2
      cursor.x = from.x + (to.x - from.x) * e
      cursor.y = from.y + (to.y - from.y) * e
      if (t < 1) frame = requestAnimationFrame(tick)
      else {
        glideDone = undefined
        resolve()
      }
    }
    frame = requestAnimationFrame(tick)
  })
}

async function play() {
  if (running || reduced.value || stopped.value || manual.value || !inView.value) return
  const t = ++token
  running = true
  const ck = () => {
    if (t !== token) throw STOP
  }
  const wait = async (ms: number) => {
    await new Promise((r) => setTimeout(r, ms))
    ck()
  }
  const go = async (p: Pt, ms = 680) => {
    await glide(p, ms)
    ck()
  }
  const click = async () => {
    cursor.down = true
    await wait(120)
    cursor.down = false
  }
  const press = async (side: Side, label: string, ms = 620) => {
    s.key = { side, label }
    await wait(ms)
    s.key = null
  }
  const typeTo = async (n: number) => {
    while (s.typed < n) {
      s.typed++
      await wait(38 + Math.random() * 44)
    }
  }
  const cross = async (from: Side, edge: Pt, to: Side) => {
    await go(pt(from, edge.x, edge.y), 620)
    const p = { x: cursor.x, y: cursor.y }
    const q = local(to, p)
    burst(p)
    Object.assign(cursor, { ...pt(to, q.x, q.y), side: to })
  }

  try {
    for (;;) {
      reset()
      await wait(520)

      await go(pt('local', EDITOR.x + EDITOR.w * 0.5, EDITOR.y + EDITOR.h * 0.55), 650)
      await click()
      await typeTo(upTo(4))
      await wait(440)

      await cross('local', { x: 0.995, y: 0.45 }, 'remote')
      await go(pt('remote', PLAYER.x + PLAYER.w * 0.5, PLAYER.y + PLAYER.h * 0.45), 560)
      await press('remote', '空格')
      s.paused = true
      await wait(1000)
      await press('remote', '空格')
      s.paused = false
      await wait(450)

      await cross('remote', { x: 0.005, y: 0.6 }, 'local')
      await cross('local', { x: 0.5, y: 0.995 }, 'win')
      for (const i of PICK) {
        const c = inGame(handAt(i))
        await go(pt('win', c.x, c.y), 350)
        await click()
        s.sel = [...s.sel, i]
      }
      await go(pt('win', inGame(PLAY_BTN).x, inGame(PLAY_BTN).y), 460)
      await click()
      s.played = true
      await wait(440)
      s.toast = { side: 'win', text: '三条 K · +300' }
      for (let v = 1240; v <= 1540; v += 20) {
        s.score = v
        await wait(26)
      }
      await wait(820)
      s.toast = null

      await cross('win', { x: 0.7, y: 0.005 }, 'local')
      await go(pt('local', EDITOR.x + EDITOR.w * 0.6, EDITOR.y + EDITOR.h * 0.7), 560)
      await typeTo(upTo(6))
      await press('local', '⌘ S')
      await wait(2000)
    }
  } catch (e) {
    if (e !== STOP) throw e
  }
}

watch([inView, stopped, reduced], () => {
  if (reduced.value) {
    stopAuto()
    stopManualLoop()
    manual.value = false
    reset()
    s.typed = upTo(6)
  } else if (!inView.value || stopped.value) {
    stopAuto()
  } else if (!manual.value) {
    void play()
  }
})

onBeforeUnmount(() => {
  clearTimeout(resumeTimer)
  stopAuto()
  stopManualLoop()
})
</script>

<template>
  <section id="top" class="hero">
    <div class="page hero__grid">
      <div class="hero__copy">
        <p class="tag">DeskFuse {{ tag }}{{ prerelease ? ' · 预览版' : '' }}</p>
        <h1>一套键鼠，<br />管桌上<span class="hero__hl">所有电脑</span>。</h1>
        <p class="hero__lead">
          几台电脑各干各的：这台写代码，那台看视频，另一台打局牌。鼠标滑过屏幕边缘就能切过去，剪贴板和文件也跟着走。不用注册，局域网直连。
        </p>
        <div class="hero__actions">
          <a class="btn btn--primary" href="#download">免费下载</a>
          <a class="btn btn--glass" href="#lab">往下试试看 ↓</a>
        </div>
        <p class="hero__meta">macOS 14+ · Windows 11 · 局域网端到端加密</p>
      </div>

      <div class="hero__stagewrap">
        <div class="hero__shell glass-surface">
          <div
            ref="stage"
            class="stage canvas-well"
            :class="[`is-${cursor.side}`, { 'is-reduced': reduced, 'is-manual': manual }]"
            role="img"
            aria-label="交互演示：三台电脑各自工作——Mac mini 写代码，MacBook Pro 看视频，Windows 电脑打纸牌。同一套键鼠在三台之间平滑移动，光标到哪台就操作哪台。"
            @pointermove="onStageMove"
            @pointerdown="onStageDown"
            @pointerup="onStageUp"
            @pointerleave="onStageLeave"
          >
            <!-- Mac mini：写代码 -->
            <div class="scr scr--local" :style="screenStyle('local')">
              <div class="menubar">
                <span class="menubar__logo" aria-hidden="true"></span><b>代码</b><span>文件</span><span>编辑</span><span>运行</span>
                <em class="tnum">周六 10:24</em>
              </div>
              <div class="win ide" :style="pctBox(EDITOR)">
                <div class="win__bar"><i></i><i></i><i></i><span>Handoff.swift</span></div>
                <div class="ide__body">
                  <ul class="ide__files" aria-hidden="true">
                    <li>Sources</li><li class="is-on">Handoff.swift</li><li>Cursor.swift</li><li>Keyboard.swift</li>
                  </ul>
                  <ol class="ide__code">
                    <template v-for="(l, i) in code" :key="l.n">
                      <li v-if="l.shown"><span v-for="(tk, j) in l.toks" :key="j" :class="`tk-${tk[0]}`">{{ tk[1] }}</span><i v-if="i === caretLine && cursor.side === 'local'" class="caret"></i></li>
                    </template>
                  </ol>
                </div>
              </div>
              <div class="win term" aria-hidden="true">
                <div class="win__bar"><i></i><i></i><i></i><span>zsh</span></div>
                <pre><b>$</b> swift build
<em>Build complete!</em> (2.31s)</pre>
              </div>
              <div class="dock" aria-hidden="true"><i></i><i></i><i></i><i></i><i></i><i></i></div>
            </div>

            <!-- MacBook Pro：看视频 -->
            <div class="scr scr--remote" :style="screenStyle('remote')">
              <div class="menubar">
                <span class="menubar__logo" aria-hidden="true"></span><b>播放器</b><span>文件</span><span>显示</span>
                <em class="tnum">10:24</em>
              </div>
              <div class="win player" :class="{ 'is-paused': s.paused }" :style="pctBox(PLAYER)">
                <div class="win__bar"><i></i><i></i><i></i><span>海岸线 · 第 3 集</span></div>
                <div class="video">
                  <div class="scene" aria-hidden="true">
                    <span class="scene__sky"></span>
                    <span class="scene__sun"></span>
                    <span class="scene__far"></span>
                    <span class="scene__near"></span>
                    <span class="scene__sea"></span>
                  </div>
                  <span class="video__big" aria-hidden="true"></span>
                  <div class="video__bar">
                    <span class="video__btn" aria-hidden="true"></span>
                    <span class="video__track"><i></i></span>
                    <span class="video__time tnum">12:48 / 42:10</span>
                  </div>
                </div>
              </div>
            </div>

            <!-- Windows：打牌 -->
            <div class="scr scr--win" :style="screenStyle('win')">
              <div class="wwin game" :style="pctBox(GAME)">
                <div class="wwin__bar"><span>纸牌 · 第 3 局</span><em>—</em><em>▢</em><em>✕</em></div>
                <div class="felt"></div>
              </div>
              <span class="score" :style="pctAt(inGame({ x: 0.06, y: 0.16 }))">得分 <b class="tnum">{{ s.score.toLocaleString() }}</b></span>
              <span
                v-for="(c, i) in HAND"
                :key="i"
                class="card"
                :class="{ 'is-red': c.s === '♥' || c.s === '♦', 'is-sel': s.sel.includes(i) && !s.played, 'is-played': s.played && PICK.includes(i) }"
                :style="pctAt(cardAt(i))"
                aria-hidden="true"
              ><b>{{ c.r }}</b><i>{{ c.s }}</i></span>
              <span class="playbtn" :class="{ 'is-ready': s.sel.length === PICK.length && !s.played }" :style="pctAt(inGame(PLAY_BTN))">出牌</span>
              <div class="taskbar" aria-hidden="true">
                <i class="tb__start"></i><i class="tb__folder"></i><i class="tb__web"></i><i class="tb__cards is-on"></i><i class="tb__df"></i>
                <em class="tnum">10:24</em>
              </div>
            </div>

            <!-- 屏幕镜面微反光 -->
            <div class="glare" :style="screenStyle('local')" aria-hidden="true"></div>
            <div class="glare" :style="screenStyle('remote')" aria-hidden="true"></div>
            <div class="glare glare--matte" :style="screenStyle('win')" aria-hidden="true"></div>

            <!-- 快捷键与通知 -->
            <template v-for="side in (['local', 'remote', 'win'] as const)" :key="side">
              <div class="overlay" :style="screenStyle(side)" aria-hidden="true">
                <Transition name="key">
                  <span v-if="s.key?.side === side" class="keycap">{{ s.key.label }}</span>
                </Transition>
                <Transition name="toast">
                  <span v-if="s.toast?.side === side" :key="s.toast.text" class="toast"><i></i>{{ s.toast.text }}</span>
                </Transition>
              </div>
            </template>

            <!-- 跨屏光学折射涟漪 -->
            <span v-for="b in bursts" :key="b.id" class="burst" :style="pctAt(b)" aria-hidden="true"><i></i><i></i></span>

            <!-- 光标与光学透镜光晕 -->
            <span v-if="!reduced" class="cursor" :class="{ 'is-down': cursor.down }" :style="pctAt(cursor)" aria-hidden="true">
              <span class="cursor__lens"></span>
              <svg viewBox="0 0 20 24" width="18" height="22">
                <path d="M2 1.5v18.2l4.6-4.4 3 6.6 3.2-1.4-3-6.5h6.4z" />
              </svg>
            </span>

            <span class="dlabel" :class="{ 'is-on': cursor.side === 'local' }" :style="labelAt('local')">Mac mini</span>
            <span class="dlabel" :class="{ 'is-on': cursor.side === 'remote' }" :style="labelAt('remote')">MacBook Pro</span>
            <span class="dlabel" :class="{ 'is-on': cursor.side === 'win' }" :style="labelAt('win')">Windows</span>
          </div>

          <div class="hero__hud">
            <ul class="devs">
              <li class="devs__kbd">一套键鼠 →</li>
              <li v-for="d in DEVICES" :key="d.side" :class="{ 'is-on': cursor.side === d.side }">
                <b>{{ d.name }}</b><span>{{ d.task }}</span>
              </li>
            </ul>
            <div class="hud__right">
              <span class="hud__link tnum">{{ manual ? '鼠标接管中' : activeDevice.link }}</span>
              <button v-if="!reduced" type="button" class="hero__pause" @click="stopped = !stopped">
                {{ stopped ? '继续播放' : '暂停' }}
              </button>
            </div>
          </div>
        </div>
      </div>
    </div>
  </section>
</template>

<style scoped>
.hero {
  position: relative;
  padding: clamp(104px, 12vw, 148px) 0 clamp(56px, 7vw, 96px);
}

.hero__copy {
  display: grid;
  gap: 20px;
  justify-items: start;
}

.hero h1 {
  font-size: var(--t-h1);
  line-height: 1.05;
  letter-spacing: -0.028em;
}

.hero__hl {
  color: var(--accent);
  white-space: nowrap;
}

.hero__lead {
  max-width: 500px;
  color: var(--text-2);
  font-size: var(--t-lead);
  line-height: 1.65;
}

.hero__actions {
  display: flex;
  flex-wrap: wrap;
  gap: 10px;
  margin-top: 4px;
}

.hero__meta {
  color: var(--text-3);
  font-family: var(--font-mono);
  font-size: 0.75rem;
  letter-spacing: 0.01em;
}

.hero__stagewrap {
  min-width: 0;
  margin-top: clamp(32px, 5vw, 56px);
}

.hero__shell {
  padding: 12px;
  border-radius: var(--r-shell);
}

@media (min-width: 1080px) {
  .hero {
    padding-top: clamp(112px, 11vh, 146px);
  }

  .hero__grid {
    display: grid;
    grid-template-columns: minmax(0, 0.72fr) minmax(0, 1.28fr);
    gap: clamp(28px, 3.6vw, 52px);
    align-items: center;
  }

  .hero h1 {
    font-size: clamp(2.6rem, 3.6vw, 3.9rem);
  }

  .hero__stagewrap {
    margin-top: 0;
  }
}

/* ---------- 舞台 ---------- */

.stage {
  position: relative;
  aspect-ratio: 1680 / 1052;
  border-radius: 18px;
  container-type: inline-size;
  user-select: none;
  -webkit-user-select: none;
  overflow: hidden;
}

.stage.is-manual {
  cursor: none;
}

.scr,
.glare,
.overlay {
  position: absolute;
  overflow: hidden;
  border-radius: 0.7cqw;
}

.scr {
  color: #f3f5f9;
  font-family: var(--font-sans);
  line-height: 1.35;
  box-shadow:
    0 0 0 0.42cqw #0d1016,
    0 0 0 calc(0.42cqw + 1px) rgb(255 255 255 / 16%),
    0 1.8cqw 3.4cqw -1.2cqw rgb(15 23 42 / 34%);
  transition: box-shadow 0.3s var(--ease);
}

/* 唯一焦点：冰蓝到钴蓝光学描边，不再多色混杂 */
.stage.is-local .scr--local,
.stage.is-remote .scr--remote,
.stage.is-win .scr--win {
  box-shadow:
    0 0 0 0.42cqw #0d1016,
    0 0 0 calc(0.42cqw + 2px) var(--accent),
    0 0 0 calc(0.42cqw + 5px) var(--accent-soft),
    0 2cqw 4cqw -1.2cqw var(--accent-glow);
}

.scr--local {
  font-size: 0.92cqw;
  background:
    radial-gradient(75% 85% at 15% 108%, #1d4e89 0%, transparent 62%),
    radial-gradient(60% 80% at 96% -8%, #155c78 0%, transparent 60%),
    linear-gradient(160deg, #10151e, #0a0d13);
}

.scr--remote {
  font-size: 0.92cqw;
  background:
    radial-gradient(75% 95% at 88% 108%, #2a5f9e 0%, transparent 62%),
    radial-gradient(60% 80% at 4% -10%, #173a5e 0%, transparent 62%),
    linear-gradient(200deg, #121722, #0a0c12);
}

.scr--win {
  font-size: 0.76cqw;
  font-family: "Segoe UI Variable", "Segoe UI", var(--font-sans);
  background:
    radial-gradient(58% 78% at 50% 60%, #266dd3 0%, transparent 62%),
    linear-gradient(180deg, #0d1d38, #060b16);
}

.glare {
  z-index: 2;
  background: linear-gradient(118deg, rgb(255 255 255 / 11%) 0%, rgb(255 255 255 / 2%) 34%, transparent 35%);
  pointer-events: none;
}

.glare--matte {
  opacity: 0.45;
}

.overlay {
  z-index: 3;
  pointer-events: none;
}

/* macOS 菜单栏、窗口、Dock */
.menubar {
  display: flex;
  align-items: center;
  gap: 1.1em;
  height: 1.9em;
  padding: 0 1em;
  background: rgb(0 0 0 / 34%);
  backdrop-filter: blur(10px);
  font-size: 0.78em;
  white-space: nowrap;
}

.menubar b {
  font-weight: 600;
}

.menubar span {
  color: rgb(255 255 255 / 85%);
}

.menubar__logo {
  width: 0.9em;
  height: 0.9em;
  border-radius: 0.25em;
  background: linear-gradient(140deg, #fff, #b7bbc1);
}

.menubar em {
  margin-left: auto;
  font-style: normal;
}

.win {
  position: absolute;
  display: grid;
  grid-template-rows: auto 1fr;
  border: 1px solid rgb(255 255 255 / 14%);
  border-radius: 0.75em;
  background: #1a1d24;
  box-shadow: 0 1.4em 3em rgb(0 0 0 / 50%);
  overflow: hidden;
}

.win__bar {
  position: relative;
  display: flex;
  align-items: center;
  gap: 0.45em;
  height: 2.2em;
  padding: 0 0.8em;
  border-bottom: 1px solid rgb(0 0 0 / 45%);
  background: #242832;
  font-size: 0.82em;
}

.win__bar i {
  width: 0.85em;
  height: 0.85em;
  border-radius: 50%;
  background: #ff5f57;
}

.win__bar i:nth-child(2) {
  background: #febc2e;
}

.win__bar i:nth-child(3) {
  background: #28c840;
}

.win__bar span {
  position: absolute;
  left: 50%;
  color: rgb(255 255 255 / 86%);
  white-space: nowrap;
  transform: translateX(-50%);
}

.dock {
  position: absolute;
  left: 50%;
  bottom: 0.6em;
  display: flex;
  gap: 0.45em;
  padding: 0.4em 0.5em;
  border: 1px solid rgb(255 255 255 / 18%);
  border-radius: 1em;
  background: rgb(255 255 255 / 14%);
  backdrop-filter: blur(14px);
  transform: translateX(-50%);
}

.dock i {
  width: 2.3em;
  aspect-ratio: 1;
  border-radius: 0.55em;
  background: linear-gradient(160deg, #6aa8ff, #2c5fd6);
  box-shadow: inset 0 0.08em 0 rgb(255 255 255 / 35%);
}

.dock i:nth-child(2) { background: linear-gradient(160deg, #f6f6f6, #b9bcc2); }
.dock i:nth-child(3) { background: linear-gradient(160deg, #3a3d42, #16181b); }
.dock i:nth-child(4) { background: linear-gradient(160deg, #42d4f0, #2374e1); }
.dock i:nth-child(5) { background: linear-gradient(160deg, #5be38b, #1f9d55); }
.dock i:nth-child(6) { background: linear-gradient(160deg, #9ec5ff, #3276f3); }

/* 代码编辑器 */
.ide__body {
  display: grid;
  grid-template-columns: 26% 1fr;
  min-height: 0;
}

.ide__files {
  display: grid;
  align-content: start;
  gap: 0.15em;
  padding: 0.7em 0.5em;
  margin: 0;
  background: #20232c;
  color: rgb(255 255 255 / 60%);
  font-size: 0.75em;
  list-style: none;
}

.ide__files li {
  padding: 0.2em 0.5em;
  border-radius: 0.3em;
  white-space: nowrap;
}

.ide__files li:first-child {
  color: rgb(255 255 255 / 40%);
}

.ide__files li.is-on {
  background: rgb(92 150 255 / 18%);
  color: #fff;
}

.ide__code {
  margin: 0;
  padding: 0.8em 0.8em 0.8em 3em;
  overflow: hidden;
  color: #e6ecf5;
  font-family: var(--font-mono);
  font-size: 0.92em;
  line-height: 1.75;
  white-space: pre;
}

.ide__code li::marker {
  color: rgb(255 255 255 / 28%);
  font-size: 0.85em;
}

.tk-cm { color: #7e8da3; }
.tk-kw { color: #7db4ff; }
.tk-fn { color: #46d8f0; }
.tk-ty { color: #b7d2ff; }

.caret {
  display: inline-block;
  width: 0.11em;
  height: 1.15em;
  margin-left: 0.05em;
  background: #5c96ff;
  vertical-align: -0.2em;

  @media (prefers-reduced-motion: no-preference) {
    animation: blink 1s steps(1) infinite;
  }
}

@keyframes blink {
  50% {
    opacity: 0;
  }
}

.term {
  left: 58%;
  top: 56%;
  width: 38%;
  height: 26%;
  background: rgb(12 14 20 / 94%);
}

.term pre {
  margin: 0;
  padding: 0.7em 0.9em;
  color: #cfd6e3;
  font-family: var(--font-mono);
  font-size: 0.78em;
  line-height: 1.7;
}

.term b {
  color: #5c96ff;
  font-weight: 500;
}

.term em {
  color: #34c759;
  font-style: normal;
}

/* 视频 */
.video {
  position: relative;
  overflow: hidden;
  background: #0a101d;
}

.scene {
  position: absolute;
  inset: 0 -20% 0 0;

  @media (prefers-reduced-motion: no-preference) {
    animation: pan 26s ease-in-out infinite alternate;
  }
}

.scene span {
  position: absolute;
}

.scene__sky {
  inset: 0;
  background: linear-gradient(180deg, #102447 0%, #1e4b7a 42%, #5ea0c9 70%, #b9d9eb 100%);
}

.scene__sun {
  left: 62%;
  top: 24%;
  width: 12%;
  aspect-ratio: 1;
  border-radius: 50%;
  background: radial-gradient(circle, #fff 0%, #d8f2ff 45%, transparent 72%);
  opacity: 0.9;
}

.scene__far {
  inset: 42% 0 28%;
  background: #173459;
  clip-path: polygon(0 65%, 16% 24%, 34% 48%, 54% 12%, 72% 44%, 88% 20%, 100% 42%, 100% 100%, 0 100%);
}

.scene__near {
  inset: 52% 0 22%;
  background: #0f2440;
  clip-path: polygon(0 58%, 22% 30%, 42% 55%, 64% 28%, 82% 52%, 100% 34%, 100% 100%, 0 100%);
}

.scene__sea {
  inset: 72% 0 0;
  background: linear-gradient(180deg, #1b4b75, #0a1d33);
}

.player.is-paused .scene {
  animation-play-state: paused;
}

@keyframes pan {
  from { transform: translateX(0); }
  to { transform: translateX(-14%); }
}

.video__big {
  position: absolute;
  left: 50%;
  top: 46%;
  width: 3.4em;
  height: 3.4em;
  border-radius: 50%;
  background: rgb(10 14 22 / 56%);
  backdrop-filter: blur(8px);
  border: 1px solid rgb(255 255 255 / 24%);
  opacity: 0;
  transform: translate(-50%, -50%) scale(0.8);
  transition: opacity 0.22s var(--ease), transform 0.22s var(--ease);
}

.video__big::before {
  position: absolute;
  left: 53%;
  top: 50%;
  border: 0.65em solid transparent;
  border-left: 1.05em solid #fff;
  transform: translate(-45%, -50%);
  content: "";
}

.player.is-paused .video__big {
  opacity: 1;
  transform: translate(-50%, -50%) scale(1);
}

.video__bar {
  position: absolute;
  inset: auto 0 0;
  display: flex;
  align-items: center;
  gap: 0.8em;
  padding: 0.7em 1em;
  background: linear-gradient(180deg, transparent, rgb(0 0 0 / 70%));
  font-size: 0.78em;
}

.video__btn {
  width: 0.9em;
  height: 0.9em;
  border-left: 0.25em solid #fff;
  border-right: 0.25em solid #fff;
}

.player.is-paused .video__btn {
  width: 0;
  height: 0;
  border: 0.45em solid transparent;
  border-left: 0.75em solid #fff;
  border-right: 0;
}

.video__track {
  flex: 1;
  height: 0.28em;
  border-radius: 999px;
  background: rgb(255 255 255 / 28%);
  overflow: hidden;
}

.video__track i {
  display: block;
  width: 38%;
  height: 100%;
  background: #5c96ff;
}

.video__time {
  color: rgb(255 255 255 / 86%);
  font-size: 0.85em;
}

/* Windows 纸牌 */
.wwin {
  position: absolute;
  display: grid;
  grid-template-rows: auto 1fr;
  border: 1px solid rgb(255 255 255 / 16%);
  border-radius: 0.65em;
  background: #0f2b22;
  overflow: hidden;
  box-shadow: 0 1.2em 2.8em rgb(0 0 0 / 48%);
}

.wwin__bar {
  display: flex;
  align-items: center;
  gap: 0.8em;
  height: 2.2em;
  padding: 0 0.8em;
  background: #141923;
  font-size: 0.85em;
}

.wwin__bar span {
  margin-right: auto;
  color: rgb(255 255 255 / 88%);
}

.wwin__bar em {
  color: rgb(255 255 255 / 60%);
  font-style: normal;
  font-size: 0.9em;
}

.felt {
  background: radial-gradient(75% 75% at 50% 44%, #18513c, #0b2a20);
}

.score {
  position: absolute;
  padding: 0.3em 0.7em;
  border: 1px solid rgb(255 255 255 / 16%);
  border-radius: 999px;
  background: rgb(0 0 0 / 35%);
  font-size: 0.95em;
}

.score b {
  margin-left: 0.35em;
  color: #7cc4ff;
}

.card {
  position: absolute;
  display: grid;
  align-content: space-between;
  width: 10.5%;
  aspect-ratio: 0.7;
  padding: 0.35em 0.45em;
  border: 1px solid rgb(15 23 42 / 14%);
  border-radius: 0.5em;
  background: #fbfcfe;
  color: #16181f;
  font-size: 1.05em;
  box-shadow: 0 0.5em 1.2em rgb(0 0 0 / 35%);
  transform: translate(-50%, -50%);
  transition: left 0.38s var(--ease-out), top 0.38s var(--ease-out), box-shadow 0.2s var(--ease);
}

.card.is-red {
  color: #d93636;
}

.card.is-sel {
  box-shadow: 0 0 0 0.18em #5c96ff, 0 0.8em 1.6em rgb(0 0 0 / 45%);
}

.card.is-played {
  box-shadow: 0 0.8em 1.8em rgb(0 0 0 / 42%);
}

.card b {
  font-weight: 700;
  line-height: 1;
}

.card i {
  justify-self: end;
  font-style: normal;
  font-size: 1.15em;
  line-height: 1;
}

.playbtn {
  position: absolute;
  padding: 0.4em 1.1em;
  border: 1px solid rgb(255 255 255 / 20%);
  border-radius: 999px;
  background: rgb(255 255 255 / 12%);
  color: rgb(255 255 255 / 75%);
  font-size: 0.95em;
  font-weight: 600;
  transform: translate(-50%, -50%);
  transition: background-color 0.2s var(--ease), color 0.2s var(--ease);
}

.playbtn.is-ready {
  border-color: transparent;
  background: #3276f3;
  color: #fff;
}

.taskbar {
  position: absolute;
  inset: auto 0 0;
  display: flex;
  align-items: center;
  justify-content: center;
  gap: 0.8em;
  height: 2.3em;
  padding: 0 1em;
  background: rgb(12 16 24 / 78%);
  backdrop-filter: blur(12px);
}

.taskbar i {
  width: 1.25em;
  height: 1.25em;
  border-radius: 0.25em;
  background: rgb(255 255 255 / 24%);
}

.taskbar .tb__start {
  background: linear-gradient(135deg, #5cc8ff, #3276f3);
}

.taskbar .tb__cards.is-on {
  background: #34c759;
  box-shadow: 0 0.35em 0 -0.15em #5c96ff;
}

.taskbar .tb__df {
  background: #5c96ff;
}

.taskbar em {
  position: absolute;
  right: 1em;
  color: rgb(255 255 255 / 80%);
  font-style: normal;
  font-size: 0.78em;
}

/* 快捷键、浮窗提示与跨屏光学涟漪 */
.keycap {
  position: absolute;
  left: 50%;
  bottom: 12%;
  padding: 0.35em 0.85em;
  border: 1px solid rgb(255 255 255 / 26%);
  border-radius: 0.55em;
  background: rgb(10 13 20 / 78%);
  backdrop-filter: blur(12px);
  color: #fff;
  font-family: var(--font-mono);
  font-size: 1.25em;
  font-weight: 600;
  box-shadow: 0 0.8em 2em rgb(0 0 0 / 45%);
  transform: translateX(-50%);
}

.toast {
  position: absolute;
  left: 50%;
  top: 22%;
  display: inline-flex;
  align-items: center;
  gap: 0.45em;
  padding: 0.35em 0.9em;
  border: 1px solid rgb(255 255 255 / 26%);
  border-radius: 999px;
  background: rgb(10 14 24 / 82%);
  backdrop-filter: blur(12px);
  color: #fff;
  font-family: var(--font-mono);
  font-size: 1.05em;
  box-shadow: 0 0.8em 1.8em rgb(0 0 0 / 45%);
  transform: translateX(-50%);
}

.toast i {
  width: 0.5em;
  height: 0.5em;
  border-radius: 50%;
  background: #22c9ea;
}

.key-enter-active,
.key-leave-active,
.toast-enter-active,
.toast-leave-active {
  transition: opacity 0.2s var(--ease), transform 0.22s var(--ease-out);
}

.key-enter-from,
.key-leave-to,
.toast-enter-from,
.toast-leave-to {
  opacity: 0;
  transform: translate(-50%, 6px) scale(0.94);
}

.burst {
  position: absolute;
  z-index: 4;
  pointer-events: none;
}

.burst i {
  position: absolute;
  left: 0;
  top: 0;
  width: 5.5cqw;
  height: 5.5cqw;
  border: 1.5px solid var(--accent);
  border-radius: 50%;
  transform: translate(-50%, -50%) scale(0.15);
  opacity: 0;
  animation: ripple 0.78s var(--ease-out) forwards;
}

.burst i:nth-child(2) {
  border-color: var(--accent-ice);
  animation-delay: 0.08s;
}

@keyframes ripple {
  0% {
    opacity: 0.9;
    transform: translate(-50%, -50%) scale(0.15);
  }
  100% {
    opacity: 0;
    transform: translate(-50%, -50%) scale(1.7);
  }
}

/* 光标 + 光学透镜圆环 */
.cursor {
  position: absolute;
  z-index: 6;
  pointer-events: none;
  transform: translate(-2px, -2px);
  transition: transform 0.08s var(--ease);
}

.cursor.is-down {
  transform: translate(-2px, -2px) scale(0.86);
}

.cursor__lens {
  position: absolute;
  left: -13px;
  top: -13px;
  width: 32px;
  height: 32px;
  border: 1px solid rgb(92 150 255 / 45%);
  border-radius: 50%;
  background: radial-gradient(circle at 35% 30%, rgb(255 255 255 / 38%), rgb(50 118 243 / 12%) 60%, transparent 100%);
  box-shadow: 0 2px 10px rgb(50 118 243 / 24%);
}

.cursor svg {
  position: relative;
  fill: #fff;
  stroke: #0d1016;
  stroke-width: 1.3;
  filter: drop-shadow(0 2px 4px rgb(0 0 0 / 32%));
}

.dlabel {
  position: absolute;
  z-index: 4;
  padding: 2px 8px;
  border: 1px solid transparent;
  border-radius: 999px;
  color: var(--text-3);
  font-family: var(--font-mono);
  font-size: clamp(10px, 1.05cqw, 12px);
  transition: color 0.22s var(--ease), background-color 0.22s var(--ease), border-color 0.22s var(--ease);
}

.dlabel.is-on {
  border-color: var(--line);
  background: var(--porcelain);
  color: var(--accent);
  font-weight: 600;
}

/* 舞台底栏 HUD */
.hero__hud {
  display: flex;
  flex-wrap: wrap;
  align-items: center;
  justify-content: space-between;
  gap: 10px 14px;
  padding: 12px 6px 2px;
}

.devs {
  display: flex;
  flex-wrap: wrap;
  align-items: center;
  gap: 6px;
  padding: 0;
  list-style: none;
  font-size: 0.78rem;
}

.devs__kbd {
  margin-right: 4px;
  color: var(--text-3);
  font-family: var(--font-mono);
  font-size: 0.72rem;
}

.devs li:not(.devs__kbd) {
  display: inline-flex;
  align-items: center;
  gap: 6px;
  padding: 4px 10px;
  border: 1px solid transparent;
  border-radius: 999px;
  color: var(--text-3);
  transition:
    color 0.22s var(--ease),
    background-color 0.22s var(--ease),
    border-color 0.22s var(--ease);
}

.devs li:not(.devs__kbd)::before {
  width: 6px;
  height: 6px;
  border-radius: 50%;
  background: var(--line-strong);
  content: "";
  transition: background-color 0.22s var(--ease), box-shadow 0.22s var(--ease);
}

.devs li.is-on {
  border-color: var(--line);
  background: var(--porcelain);
  color: var(--text);
}

.devs li.is-on::before {
  background: var(--accent);
  box-shadow: 0 0 0 3px var(--accent-soft);
}

.devs b {
  font-weight: 600;
}

.devs span {
  color: var(--text-3);
}

.devs li.is-on span {
  color: var(--text-2);
}

.hud__right {
  display: flex;
  align-items: center;
  gap: 10px;
}

.hud__link {
  color: var(--text-3);
  font-size: 0.72rem;
}

.hero__pause {
  min-height: 30px;
  padding: 0 12px;
  border: 1px solid var(--line-strong);
  border-radius: 999px;
  background: var(--porcelain);
  color: var(--text-2);
  font-size: 0.75rem;
  font-weight: 500;
  cursor: pointer;
  transition: border-color 0.16s var(--ease), color 0.16s var(--ease);
}

.hero__pause:hover {
  border-color: var(--accent-border);
  color: var(--text);
}
</style>
