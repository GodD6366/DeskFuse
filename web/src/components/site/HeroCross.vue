<script setup lang="ts">
import { computed, onBeforeUnmount, reactive, ref, watch } from 'vue'
import { useDownloads } from '../../composables/useDownloads'
import { useInView, useReducedMotion } from '../../composables/useMotion'

/**
 * 首屏：三台电脑各干各的——Mac mini 写代码、MacBook Pro 放视频、Windows 打牌，
 * 同一套键鼠推过屏幕边缘就到了那一台。屏幕按应用图标排布（左上大屏、右侧略低、左下小屏）。
 * 离屏、暂停时停止；减弱动态效果时只显示静态画面。
 */
type Side = 'local' | 'remote' | 'win'
interface Pt { x: number; y: number }
interface Box { x: number; y: number; w: number; h: number }

const { tag, prerelease } = useDownloads()
const reduced = useReducedMotion()
const stage = ref<HTMLElement | null>(null)
const inView = useInView(stage)

// 屏幕区域（舞台单位）：与应用图标同一排布
const VB = { w: 1680, h: 1010 }
const SCREEN: Record<Side, Box> = {
  local: { x: 12, y: 12, w: 816, h: 510 },
  remote: { x: 868, y: 84, w: 800, h: 500 },
  win: { x: 188, y: 578, w: 640, h: 400 },
}
const DEVICES: { side: Side; name: string; task: string }[] = [
  { side: 'local', name: 'Mac mini', task: '写代码' },
  { side: 'remote', name: 'MacBook Pro', task: '看视频' },
  { side: 'win', name: 'Windows', task: '打牌' },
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
  return { left: `${((r.x + 4) / VB.w) * 100}%`, top: `${((r.y + r.h + 16) / VB.h) * 100}%` }
}
/** 屏幕内比例坐标 → 舞台比例坐标 */
function pt(side: Side, x: number, y: number): Pt {
  const r = SCREEN[side]
  return { x: (r.x + x * r.w) / VB.w, y: (r.y + y * r.h) / VB.h }
}
/** 舞台比例坐标 → 某块屏幕内的比例坐标（夹在屏幕内） */
function local(side: Side, p: Pt): Pt {
  const r = SCREEN[side]
  const c = (v: number) => Math.min(0.995, Math.max(0.005, v))
  return { x: c((p.x * VB.w - r.x) / r.w), y: c((p.y * VB.h - r.y) / r.h) }
}
const pctBox = (b: Box) => ({ left: `${b.x * 100}%`, top: `${b.y * 100}%`, width: `${b.w * 100}%`, height: `${b.h * 100}%` })
const pctAt = (p: Pt) => ({ left: `${p.x * 100}%`, top: `${p.y * 100}%` })

// ---------- Mac mini：代码编辑器 ----------
type Tok = [cls: string, text: string]
const CODE: Tok[][] = [
  [['cm', '// 光标到哪台，键盘就到哪台']],
  [['kw', 'func '], ['fn', 'handoff'], ['p', '(to peer: '], ['ty', 'Device'], ['p', ') {']],
  [['p', '  cursor.'], ['fn', 'move'], ['p', '(to: peer)']],
  [['p', '  keyboard.'], ['fn', 'follow'], ['p', '(cursor)']],
  [['p', '  clipboard.'], ['fn', 'sync'], ['p', '(with: peer)']],
  [['p', '}']],
]
const lineLen = CODE.map((l) => l.reduce((n, [, t]) => n + t.length, 0))
/** 打完前 n 行时的字符数（含换行） */
const upTo = (n: number) => lineLen.slice(0, n).reduce((a, b) => a + b + 1, 0)
const EDITOR: Box = { x: 0.05, y: 0.1, w: 0.62, h: 0.7 }

// ---------- MacBook Pro：视频 ----------
const PLAYER: Box = { x: 0.05, y: 0.1, w: 0.9, h: 0.76 }

// ---------- Windows：纸牌 ----------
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
const bursts = ref<{ id: number; x: number; y: number; side: Side }[]>([])
const stopped = ref(false)
let burstId = 0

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

function burst(p: Pt, side: Side) {
  const id = ++burstId
  bursts.value.push({ id, ...p, side })
  setTimeout(() => (bursts.value = bursts.value.filter((b) => b.id !== id)), 900)
}

// ---------- 播放控制 ----------
const STOP = Symbol('stop')
let token = 0
let running = false
let frame = 0
let glideDone: (() => void) | undefined

function stop() {
  token++
  running = false
  cancelAnimationFrame(frame)
  glideDone?.()
  glideDone = undefined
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
  if (running || reduced.value || stopped.value || !inView.value) return
  const t = ++token
  running = true
  const ck = () => {
    if (t !== token) throw STOP
  }
  const wait = async (ms: number) => {
    await new Promise((r) => setTimeout(r, ms))
    ck()
  }
  const go = async (p: Pt, ms = 700) => {
    await glide(p, ms)
    ck()
  }
  const click = async () => {
    cursor.down = true
    await wait(130)
    cursor.down = false
  }
  const press = async (side: Side, label: string, ms = 650) => {
    s.key = { side, label }
    await wait(ms)
    s.key = null
  }
  const typeTo = async (n: number) => {
    while (s.typed < n) {
      s.typed++
      await wait(40 + Math.random() * 50)
    }
  }
  /** 光标推过 from 屏幕上的边缘点，出现在相邻屏幕的同一位置 */
  const cross = async (from: Side, edge: Pt, to: Side) => {
    await go(pt(from, edge.x, edge.y), 650)
    const p = { x: cursor.x, y: cursor.y }
    const q = local(to, p)
    burst(p, to)
    Object.assign(cursor, { ...pt(to, q.x, q.y), side: to })
  }

  try {
    for (;;) {
      reset()
      await wait(600)

      // Mac mini：写代码
      await go(pt('local', EDITOR.x + EDITOR.w * 0.5, EDITOR.y + EDITOR.h * 0.55), 700)
      await click()
      await typeTo(upTo(4))
      await wait(500)

      // → MacBook Pro：暂停视频，再继续
      await cross('local', { x: 0.997, y: 0.45 }, 'remote')
      await go(pt('remote', PLAYER.x + PLAYER.w * 0.5, PLAYER.y + PLAYER.h * 0.45), 600)
      await press('remote', '空格')
      s.paused = true
      await wait(1100)
      await press('remote', '空格')
      s.paused = false
      await wait(500)

      // → 回到 Mac mini，再从底边下到 Windows：打一手牌
      await cross('remote', { x: 0.003, y: 0.6 }, 'local')
      await cross('local', { x: 0.5, y: 0.997 }, 'win')
      for (const i of PICK) {
        const c = inGame(handAt(i))
        await go(pt('win', c.x, c.y), 380)
        await click()
        s.sel = [...s.sel, i]
      }
      await go(pt('win', inGame(PLAY_BTN).x, inGame(PLAY_BTN).y), 500)
      await click()
      s.played = true
      await wait(500)
      s.toast = { side: 'win', text: '三条 K · +300' }
      for (let v = 1240; v <= 1540; v += 20) {
        s.score = v
        await wait(30)
      }
      await wait(900)
      s.toast = null

      // → 回到 Mac mini 接着写
      await cross('win', { x: 0.7, y: 0.003 }, 'local')
      await go(pt('local', EDITOR.x + EDITOR.w * 0.6, EDITOR.y + EDITOR.h * 0.7), 600)
      await typeTo(upTo(6))
      await press('local', '⌘ S')
      await wait(2200)
    }
  } catch (e) {
    if (e !== STOP) throw e
  }
}

watch([inView, stopped, reduced], () => {
  if (reduced.value) {
    stop()
    reset()
    s.typed = upTo(6)
  } else if (!inView.value || stopped.value) stop()
  else play()
})

onBeforeUnmount(stop)
</script>

<template>
  <section id="top" class="hero">
    <div class="page hero__grid">
      <div class="hero__copy">
        <p class="tag">DeskFuse {{ tag }}{{ prerelease ? ' · 预发行' : '' }}</p>
        <h1>一套键鼠，<br />连接<span class="hero__hl">每台电脑</span>。</h1>
        <p class="hero__lead">几台电脑各干各的：这台写代码，那台放视频，另一台打一局牌。光标推过屏幕边缘，同一套键鼠就到了那一台。局域网加密直连，不经过云端。</p>
        <div class="hero__actions">
          <a class="btn btn--signal" href="#download">下载 macOS 版</a>
          <a class="btn btn--ghost" href="#lab">上手试一试 ↓</a>
        </div>
      </div>

      <div class="hero__stagewrap">
        <div
          ref="stage"
          class="stage"
          :class="[`is-${cursor.side}`, { 'is-reduced': reduced }]"
          role="img"
          aria-label="演示：三台电脑各自工作——Mac mini 写代码，MacBook Pro 播放视频，Windows 电脑打纸牌。同一套键鼠在三台之间移动，光标到哪台就操作哪台。"
        >
          <!-- Mac mini：写代码 -->
          <div class="scr scr--local" :style="screenStyle('local')">
            <div class="menubar">
              <span class="menubar__logo" aria-hidden="true"></span><b>代码</b><span>文件</span><span>编辑</span><span>运行</span>
              <em>周六 10:24</em>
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
              <em>10:24</em>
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
                  <span class="video__time">12:48 / 42:10</span>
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
            <span class="score" :style="pctAt(inGame({ x: 0.06, y: 0.16 }))">得分 <b>{{ s.score.toLocaleString() }}</b></span>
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
              <em>10:24</em>
            </div>
          </div>

          <!-- 屏幕玻璃反光 -->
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

          <!-- 跨屏涟漪 -->
          <span v-for="b in bursts" :key="b.id" class="burst" :class="`burst--${b.side}`" :style="pctAt(b)" aria-hidden="true"><i></i><i></i><i></i></span>

          <!-- 光标 -->
          <span v-if="!reduced" class="cursor" :class="{ 'is-down': cursor.down }" :style="pctAt(cursor)" aria-hidden="true">
            <span class="cursor__halo"></span>
            <svg viewBox="0 0 20 24" width="18" height="22">
              <path d="M2 1.5v18.2l4.6-4.4 3 6.6 3.2-1.4-3-6.5h6.4z" />
            </svg>
          </span>

          <span class="dlabel" :class="{ 'is-on': cursor.side === 'local' }" :style="labelAt('local')">Mac mini</span>
          <span class="dlabel dlabel--remote" :class="{ 'is-on': cursor.side === 'remote' }" :style="labelAt('remote')">MacBook Pro</span>
          <span class="dlabel dlabel--win" :class="{ 'is-on': cursor.side === 'win' }" :style="labelAt('win')">Windows<small>即将推出</small></span>
        </div>

        <div class="hero__hud">
          <ul class="devs">
            <li class="devs__kbd">一套键鼠 →</li>
            <li v-for="d in DEVICES" :key="d.side" :class="[`is-${d.side}`, { 'is-on': cursor.side === d.side }]">
              <b>{{ d.name }}</b>{{ d.task }}
            </li>
          </ul>
          <button v-if="!reduced" type="button" class="hero__pause" @click="stopped = !stopped">
            {{ stopped ? '继续播放' : '暂停' }}
          </button>
        </div>
      </div>
    </div>
  </section>
</template>

<style scoped>
.hero {
  position: relative;
  padding: clamp(120px, 16vw, 176px) 0 clamp(64px, 8vw, 112px);
}

.hero__copy {
  display: grid;
  gap: 22px;
  justify-items: start;
}

.hero h1 {
  font-size: var(--t-h1);
  line-height: 1.04;
  letter-spacing: -0.02em;
}

.hero__hl {
  position: relative;
  color: var(--signal);
  white-space: nowrap;
}

.hero__lead {
  max-width: 560px;
  color: var(--text-2);
  font-size: var(--t-lead);
  line-height: 1.6;
}

.hero__actions {
  display: flex;
  flex-wrap: wrap;
  gap: 12px;
  margin-top: 6px;
}

.hero__stagewrap {
  min-width: 0;
  margin-top: clamp(40px, 6vw, 72px);
}

/* 宽屏：文案左、三块屏幕右 */
@media (min-width: 1100px) {
  .hero {
    padding-top: clamp(112px, 12vh, 150px);
  }

  .hero__grid {
    display: grid;
    grid-template-columns: minmax(0, 0.66fr) minmax(0, 1.34fr);
    gap: clamp(28px, 3.5vw, 56px);
    align-items: center;
  }

  .hero h1 {
    font-size: clamp(2.75rem, 3.9vw, 4.25rem);
  }

  .hero__stagewrap {
    margin-top: 0;
  }
}

/* ---------- 舞台 ---------- */

.stage {
  --win: #5ac8ff;
  position: relative;
  aspect-ratio: 1680 / 1010;
  container-type: inline-size;
  user-select: none;
  -webkit-user-select: none;
}

/* 屏幕：字号随舞台宽度缩放，内部尺寸都用 em */
.scr,
.glare,
.overlay {
  position: absolute;
  overflow: hidden;
  border-radius: 0.5cqw;
}

/* 只有屏幕：黑色边框 + 细描边，光标所在的那块亮起设备色 */
.scr {
  --dev: var(--signal);
  color: #f2f2f2;
  font-family: var(--font-sans);
  line-height: 1.35;
  box-shadow:
    0 0 0 0.45cqw #0b0b0d,
    0 0 0 calc(0.45cqw + 1px) rgb(255 255 255 / 16%),
    0 2cqw 4cqw -1.5cqw rgb(0 0 0 / 70%);
  transition: box-shadow 0.35s var(--ease);
}

.stage.is-local .scr--local,
.stage.is-remote .scr--remote,
.stage.is-win .scr--win {
  box-shadow:
    0 0 0 0.45cqw #0b0b0d,
    0 0 0 calc(0.45cqw + 1.5px) color-mix(in srgb, var(--dev) 75%, transparent),
    0 0 3cqw -0.5cqw color-mix(in srgb, var(--dev) 40%, transparent),
    0 2cqw 4cqw -1.5cqw rgb(0 0 0 / 70%);
}

.scr--local {
  font-size: 0.92cqw;
  background:
    radial-gradient(70% 90% at 12% 112%, #4f7419 0%, transparent 62%),
    radial-gradient(60% 80% at 100% -10%, #1d4a5a 0%, transparent 60%),
    linear-gradient(160deg, #101619, #090c0a);
}

.scr--remote {
  --dev: var(--remote);
  font-size: 0.92cqw;
  background:
    radial-gradient(80% 100% at 92% 112%, #a2600f 0%, transparent 62%),
    radial-gradient(60% 80% at 0% -10%, #24384a 0%, transparent 62%),
    linear-gradient(200deg, #14161b, #0b0a09);
}

.scr--win {
  --dev: var(--win);
  font-size: 0.76cqw;
  font-family: "Segoe UI Variable", "Segoe UI", var(--font-sans);
  background:
    radial-gradient(55% 75% at 50% 62%, #2f7fe0 0%, transparent 62%),
    linear-gradient(180deg, #0b1a33, #050a14);
}

.glare {
  z-index: 2;
  background: linear-gradient(118deg, rgb(255 255 255 / 8%) 0%, rgb(255 255 255 / 2%) 34%, transparent 35%);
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
  background: rgb(0 0 0 / 30%);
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
  background: #1d1e21;
  box-shadow: 0 1.4em 3em rgb(0 0 0 / 55%);
  overflow: hidden;
}

.win__bar {
  position: relative;
  display: flex;
  align-items: center;
  gap: 0.45em;
  height: 2.2em;
  padding: 0 0.8em;
  border-bottom: 1px solid rgb(0 0 0 / 50%);
  background: #2a2b2f;
  font-size: 0.82em;
}

.win__bar i {
  width: 0.9em;
  height: 0.9em;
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
  color: rgb(255 255 255 / 85%);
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
  border: 1px solid rgb(255 255 255 / 14%);
  border-radius: 1em;
  background: rgb(255 255 255 / 12%);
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
.dock i:nth-child(4) { background: linear-gradient(160deg, #ffcf5c, #ff8a2a); }
.dock i:nth-child(5) { background: linear-gradient(160deg, #5be38b, #1f9d55); }
.dock i:nth-child(6) { background: linear-gradient(160deg, #dbff6e, #8ab51a); }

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
  background: #232428;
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
  background: rgb(255 255 255 / 10%);
  color: #fff;
}

.ide__code {
  margin: 0;
  padding: 0.8em 0.8em 0.8em 3em;
  overflow: hidden;
  color: #e6e6e3;
  font-family: var(--font-mono);
  font-size: 0.92em;
  line-height: 1.75;
  white-space: pre;
}

.ide__code li::marker {
  color: rgb(255 255 255 / 28%);
  font-size: 0.85em;
}

.tk-cm { color: #7f8c79; }
.tk-kw { color: #ff7ab2; }
.tk-fn { color: #67d4c4; }
.tk-ty { color: #d0a8ff; }

.caret {
  display: inline-block;
  width: 0.1em;
  height: 1.15em;
  margin-left: 0.05em;
  background: var(--signal);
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
  background: rgb(12 12 14 / 94%);
}

.term pre {
  margin: 0;
  padding: 0.7em 0.9em;
  color: #cfcfcc;
  font-family: var(--font-mono);
  font-size: 0.78em;
  line-height: 1.7;
}

.term b {
  color: var(--signal);
  font-weight: 400;
}

.term em {
  color: #5be38b;
  font-style: normal;
}

/* 视频 */
.video {
  position: relative;
  overflow: hidden;
  background: #000;
}

.scene {
  position: absolute;
  inset: 0 -20% 0 0;
  animation: pan 26s ease-in-out infinite alternate;
}

.scene span {
  position: absolute;
}

.scene__sky {
  inset: 0;
  background: linear-gradient(180deg, #2b3d66 0%, #c76a4a 52%, #f2b06a 66%);
}

.scene__sun {
  left: 52%;
  top: 46%;
  width: 14%;
  aspect-ratio: 1;
  border-radius: 50%;
  background: radial-gradient(circle, #fff1c9 0 40%, #ffc46b 60%, transparent 72%);
}

.scene__far {
  inset: 42% 0 30%;
  background: #6a4a5e;
  clip-path: polygon(0 70%, 12% 30%, 24% 55%, 38% 10%, 52% 60%, 66% 25%, 80% 58%, 92% 35%, 100% 50%, 100% 100%, 0 100%);
}

.scene__near {
  inset: 52% 0 24%;
  background: #2c2233;
  clip-path: polygon(0 40%, 18% 0, 34% 55%, 48% 30%, 70% 70%, 86% 20%, 100% 60%, 100% 100%, 0 100%);
}

.scene__sea {
  inset: 74% 0 0;
  background: repeating-linear-gradient(180deg, #1c2a4a 0 0.5em, #26375c 0.5em 0.7em);
}

@keyframes pan {
  to {
    transform: translateX(-16%);
  }
}

.video__big {
  position: absolute;
  left: 50%;
  top: 42%;
  width: 4.5em;
  aspect-ratio: 1;
  border-radius: 50%;
  background:
    linear-gradient(#fff, #fff) 38% 50% / 14% 42% no-repeat,
    linear-gradient(#fff, #fff) 62% 50% / 14% 42% no-repeat,
    rgb(0 0 0 / 45%);
  opacity: 0;
  transform: translate(-50%, -50%) scale(0.8);
  transition: opacity 0.2s var(--ease), transform 0.3s var(--ease-out);
}

.player.is-paused .video__big {
  opacity: 1;
  transform: translate(-50%, -50%);
}

.player.is-paused .scene,
.player.is-paused .video__track i {
  animation-play-state: paused;
}

.video__bar {
  position: absolute;
  inset: auto 0 0;
  display: flex;
  align-items: center;
  gap: 0.8em;
  padding: 1.6em 1em 0.7em;
  background: linear-gradient(transparent, rgb(0 0 0 / 70%));
  font-size: 0.8em;
}

.video__btn {
  width: 0;
  height: 0;
  border-top: 0.55em solid transparent;
  border-bottom: 0.55em solid transparent;
  border-left: 0.85em solid #fff;
}

.player.is-paused .video__btn {
  width: 0.8em;
  height: 1em;
  border: 0;
  background:
    linear-gradient(#fff, #fff) 0 0 / 35% 100% no-repeat,
    linear-gradient(#fff, #fff) 100% 0 / 35% 100% no-repeat;
}

.video__track {
  flex: 1;
  height: 0.3em;
  border-radius: 1em;
  background: rgb(255 255 255 / 25%);
  overflow: hidden;
}

.video__track i {
  display: block;
  height: 100%;
  background: var(--remote);
  transform: scaleX(0.3);
  transform-origin: left;
  animation: progress 60s linear infinite;
}

@keyframes progress {
  to {
    transform: scaleX(1);
  }
}

.video__time {
  color: rgb(255 255 255 / 80%);
  font-family: var(--font-mono);
}

.stage.is-reduced .scene,
.stage.is-reduced .video__track i {
  animation: none;
}

/* Windows 窗口与纸牌 */
.wwin {
  position: absolute;
  display: grid;
  grid-template-rows: auto 1fr;
  border: 1px solid rgb(255 255 255 / 12%);
  border-radius: 0.6em;
  background: #202022;
  box-shadow: 0 1.4em 3em rgb(0 0 0 / 55%);
  overflow: hidden;
}

.wwin__bar {
  display: flex;
  align-items: center;
  gap: 1.6em;
  height: 2.4em;
  padding: 0 0 0 1em;
  background: #2b2b2e;
  font-size: 0.82em;
}

.wwin__bar span {
  margin-right: auto;
}

.wwin__bar em {
  width: 1.2em;
  color: rgb(255 255 255 / 70%);
  font-style: normal;
  text-align: center;
}

.wwin__bar em:last-child {
  margin-right: 1em;
}

.felt {
  background:
    radial-gradient(70% 60% at 50% 40%, #1f7a4a 0%, transparent 70%),
    #13502f;
  box-shadow: inset 0 0 3em rgb(0 0 0 / 45%);
}

.score {
  position: absolute;
  color: rgb(255 255 255 / 80%);
  font-size: 0.95em;
}

.score b {
  margin-left: 0.3em;
  color: #fff;
  font-family: var(--font-mono);
  font-size: 1.2em;
}

.card {
  position: absolute;
  display: grid;
  place-items: center;
  width: 3.4em;
  aspect-ratio: 0.7;
  border-radius: 0.35em;
  background: linear-gradient(180deg, #fff, #ececea);
  box-shadow: 0 0.3em 0.7em rgb(0 0 0 / 40%);
  color: #1b1b1d;
  transform: translate(-50%, -50%);
  transition: left 0.5s var(--ease-out), top 0.35s var(--ease-out), box-shadow 0.2s var(--ease);
}

.card b {
  position: absolute;
  left: 0.3em;
  top: 0.15em;
  font-size: 1em;
}

.card i {
  font-size: 1.5em;
  font-style: normal;
}

.card.is-red {
  color: #d22f3a;
}

.card.is-sel {
  box-shadow: 0 0 0 0.15em var(--win), 0 0.5em 1em rgb(0 0 0 / 45%);
}

.card.is-played {
  box-shadow: 0 0 0 0.15em #ffd65c, 0 0.6em 1.2em rgb(0 0 0 / 50%);
}

.playbtn {
  position: absolute;
  padding: 0.45em 1.1em;
  border-radius: 0.4em;
  background: rgb(255 255 255 / 14%);
  color: rgb(255 255 255 / 60%);
  font-size: 0.9em;
  white-space: nowrap;
  transform: translate(-50%, -50%);
  transition: background-color 0.2s var(--ease), color 0.2s var(--ease);
}

.playbtn.is-ready {
  background: #2f7fe0;
  color: #fff;
}

.taskbar {
  position: absolute;
  inset: auto 0 0;
  display: flex;
  justify-content: center;
  align-items: center;
  gap: 0.6em;
  height: 2.6em;
  background: rgb(28 30 36 / 88%);
  backdrop-filter: blur(14px);
}

.taskbar i {
  width: 1.6em;
  height: 1.6em;
  border-radius: 0.35em;
}

.taskbar i.is-on {
  box-shadow: 0 0 0 0.15em rgb(255 255 255 / 14%), 0 0.3em 0 -0.1em var(--win);
}

.tb__start {
  background:
    linear-gradient(#4cc2ff, #4cc2ff) 0 0 / 46% 46% no-repeat,
    linear-gradient(#4cc2ff, #4cc2ff) 100% 0 / 46% 46% no-repeat,
    linear-gradient(#4cc2ff, #4cc2ff) 0 100% / 46% 46% no-repeat,
    linear-gradient(#4cc2ff, #4cc2ff) 100% 100% / 46% 46% no-repeat;
}

.tb__folder { background: linear-gradient(160deg, #ffd65c, #e6a21a); }
.tb__web { border-radius: 50% !important; background: conic-gradient(#2bd0a0, #1a7fe0, #2bd0a0); }
.tb__cards { background: linear-gradient(160deg, #2fa866, #13502f); }
.tb__df { background: linear-gradient(135deg, var(--signal), var(--remote)); }

.taskbar em {
  position: absolute;
  right: 1em;
  font-size: 0.8em;
  font-style: normal;
}

/* 快捷键与通知 */
.keycap {
  position: absolute;
  left: 50%;
  bottom: 16%;
  padding: 0.3em 0.75em;
  border: 1px solid rgb(255 255 255 / 25%);
  border-radius: 0.4em;
  background: rgb(20 21 24 / 85%);
  backdrop-filter: blur(8px);
  box-shadow: 0 0.3em 1em rgb(0 0 0 / 50%), inset 0 -0.12em 0 rgb(255 255 255 / 10%);
  color: #fff;
  font-family: var(--font-sans);
  font-size: max(14px, 1.8cqw);
  font-weight: 600;
  transform: translateX(-50%);
}

.toast {
  position: absolute;
  right: 4%;
  top: 9%;
  display: flex;
  align-items: center;
  gap: 0.6em;
  padding: 0.55em 0.9em;
  border: 1px solid rgb(255 255 255 / 14%);
  border-radius: 0.8em;
  background: rgb(38 39 43 / 88%);
  backdrop-filter: blur(14px);
  box-shadow: 0 0.5em 1.4em rgb(0 0 0 / 45%);
  color: #fff;
  font-family: var(--font-sans);
  font-size: max(10px, 1cqw);
  white-space: nowrap;
}

.toast i {
  flex: none;
  width: 1.1em;
  height: 1.1em;
  border-radius: 0.3em;
  background: #ffd65c;
}

.key-enter-active,
.toast-enter-active {
  transition: opacity 0.2s var(--ease), transform 0.3s var(--ease-out);
}

.key-leave-active,
.toast-leave-active {
  transition: opacity 0.2s var(--ease);
}

.key-enter-from {
  opacity: 0;
  transform: translateX(-50%) scale(0.8);
}

.toast-enter-from {
  opacity: 0;
  transform: translateY(-30%);
}

.key-leave-to,
.toast-leave-to {
  opacity: 0;
}

/* 跨屏涟漪 */
.burst {
  position: absolute;
  z-index: 4;
  width: 0;
  height: 0;
  pointer-events: none;
}

.burst i {
  position: absolute;
  left: -3cqw;
  top: -3cqw;
  width: 6cqw;
  height: 6cqw;
  border: 1.5px solid var(--signal);
  border-radius: 50%;
  opacity: 0;
}

.burst--remote i {
  border-color: var(--remote);
}

.burst--win i {
  border-color: var(--win);
}

@media (prefers-reduced-motion: no-preference) {
  .burst i {
    animation: ripple 0.85s var(--ease-out) forwards;
  }

  .burst i:nth-child(2) {
    animation-delay: 0.08s;
  }

  .burst i:nth-child(3) {
    animation-delay: 0.16s;
  }
}

@keyframes ripple {
  from {
    opacity: 0.9;
    transform: scale(0.1);
  }
  to {
    opacity: 0;
    transform: scale(1.4);
  }
}

/* 光标 */
.cursor {
  position: absolute;
  z-index: 5;
  width: 0;
  height: 0;
  pointer-events: none;
}

.cursor svg {
  position: absolute;
  left: -2px;
  top: -2px;
  max-width: none;
  fill: #111;
  stroke: #fff;
  stroke-width: 1.5;
  stroke-linejoin: round;
  filter: drop-shadow(0 2px 3px rgb(0 0 0 / 60%));
  transform-origin: 2px 2px;
  transition: transform 0.12s var(--ease);
}

.cursor.is-down svg {
  transform: scale(0.82);
}

.cursor__halo {
  position: absolute;
  left: -14px;
  top: -14px;
  width: 28px;
  height: 28px;
  border-radius: 50%;
  background: radial-gradient(circle, rgb(200 255 46 / 45%), transparent 70%);
  transition: background 0.25s var(--ease);
}

.stage.is-remote .cursor__halo {
  background: radial-gradient(circle, rgb(255 174 61 / 50%), transparent 70%);
}

.stage.is-win .cursor__halo {
  background: radial-gradient(circle, rgb(90 200 255 / 50%), transparent 70%);
}

/* 设备名 */
.dlabel {
  position: absolute;
  display: inline-flex;
  align-items: center;
  gap: 6px;
  color: var(--text-3);
  font-family: var(--font-mono);
  font-size: max(8px, 0.72cqw);
  line-height: 1;
  white-space: nowrap;
  transition: color 0.25s var(--ease);
}

.dlabel::before {
  width: 6px;
  height: 6px;
  border-radius: 50%;
  background: var(--signal);
  content: "";
}

.dlabel--remote::before {
  background: var(--remote);
}

.dlabel--win::before {
  background: var(--win);
}

.dlabel small {
  padding: 1px 6px;
  border: 1px solid var(--line-2);
  border-radius: 999px;
  color: var(--text-3);
  font-size: 0.85em;
}

.dlabel.is-on {
  color: var(--text);
}

@media (max-width: 720px) {
  .dlabel small {
    display: none;
  }

  .dlabel::before {
    width: 4px;
    height: 4px;
  }
}

/* HUD：键鼠此刻在哪台 */
.hero__hud {
  display: flex;
  flex-wrap: wrap;
  align-items: center;
  justify-content: space-between;
  gap: 14px 24px;
  margin-top: 26px;
}

.devs {
  display: flex;
  flex-wrap: wrap;
  align-items: center;
  gap: 8px;
  padding: 0;
  margin: 0;
  color: var(--text-3);
  font-size: 0.8125rem;
  list-style: none;
}

.devs__kbd {
  margin-right: 4px;
  font-family: var(--font-mono);
  font-size: 0.75rem;
}

.devs li:not(.devs__kbd) {
  --dev: var(--signal);
  display: inline-flex;
  align-items: center;
  gap: 6px;
  padding: 6px 12px;
  border: 1px solid var(--line-2);
  border-radius: 999px;
  transition: color 0.25s var(--ease), border-color 0.25s var(--ease), background-color 0.25s var(--ease);
}

.devs li.is-remote {
  --dev: var(--remote);
}

.devs li.is-win {
  --dev: #5ac8ff;
}

.devs b {
  color: var(--text-2);
  font-weight: 500;
}

.devs li.is-on {
  border-color: var(--dev);
  background: color-mix(in srgb, var(--dev) 12%, transparent);
  color: var(--text);
}

.devs li.is-on b {
  color: var(--dev);
}

.hero__pause {
  min-height: 36px;
  padding: 0 14px;
  border: 1px solid var(--line-2);
  border-radius: 999px;
  background: transparent;
  color: var(--text-2);
  font-family: var(--font-sans);
  font-size: 0.75rem;
  cursor: pointer;
  transition: color 0.18s var(--ease), border-color 0.18s var(--ease);
}

.hero__pause:hover {
  border-color: var(--text-2);
  color: var(--text);
}
</style>
