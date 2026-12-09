<script setup lang="ts">
import { computed, onBeforeUnmount, reactive, ref, watch } from 'vue'
import { useDownloads } from '../../composables/useDownloads'
import { useInView, useReducedMotion } from '../../composables/useMotion'
import { useTheme } from '../../composables/useTheme'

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
const { isDark } = useTheme()
const reduced = useReducedMotion()
const stage = ref<HTMLElement | null>(null)
const inView = useInView(stage)

const VB = { w: 1680, h: 990 }
const SCREEN: Record<Side, Box> = {
  local: { x: 24, y: 24, w: 806, h: 500 },
  remote: { x: 854, y: 86, w: 802, h: 496 },
  win: { x: 186, y: 548, w: 644, h: 400 },
}

const DEVICES: { side: Side; name: string; task: string; link: string; size: string; icon: 'monitor' | 'laptop' }[] = [
  { side: 'local', name: 'Mac mini', task: '写代码', link: '本机', size: '2560 × 1440', icon: 'monitor' },
  { side: 'remote', name: 'MacBook Pro', task: '看视频', link: '0.8 ms · 雷电', size: '1728 × 1117', icon: 'laptop' },
  { side: 'win', name: 'Windows', task: '打牌', link: '1.4 ms · 局域网', size: '1920 × 1080', icon: 'monitor' },
]

const deviceMap: Record<Side, (typeof DEVICES)[number]> = {
  local: DEVICES[0],
  remote: DEVICES[1],
  win: DEVICES[2],
}

const screenStyle = (side: Side) => {
  const r = SCREEN[side]
  return {
    left: `${(r.x / VB.w) * 100}%`,
    top: `${(r.y / VB.h) * 100}%`,
    width: `${(r.w / VB.w) * 100}%`,
    height: `${(r.h / VB.h) * 100}%`,
  }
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
            :class="[`is-${cursor.side}`, { 'is-reduced': reduced, 'is-manual': manual, 'is-dark': isDark }]"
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

            <!-- 屏幕内设备名称胶囊（参考应用内键鼠共享：左下角磨砂胶囊 + 右上角「控制中」徽标）与快捷键/通知 -->
            <template v-for="side in (['local', 'remote', 'win'] as const)" :key="side">
              <div class="overlay" :style="screenStyle(side)" aria-hidden="true">
                <span class="tile-pill" :class="{ 'is-local': side === 'local', 'is-on': cursor.side === side }">
                  <svg v-if="deviceMap[side].icon === 'monitor'" class="tile-pill__ico" viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.4" stroke-linecap="round" stroke-linejoin="round">
                    <rect x="2" y="2.5" width="12" height="8.5" rx="1.5" />
                    <path d="M5.5 13.5h5M8 11v2.5" />
                  </svg>
                  <svg v-else class="tile-pill__ico" viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.4" stroke-linecap="round" stroke-linejoin="round">
                    <rect x="3" y="3" width="10" height="7.5" rx="1.3" />
                    <path d="M1.5 12.5h13" />
                  </svg>
                  <i class="tile-pill__dot"></i>
                  <span class="tile-pill__text">
                    <b>{{ deviceMap[side].name }}</b>
                    <em class="tnum">{{ deviceMap[side].size }}</em>
                  </span>
                </span>
                <Transition name="badge">
                  <span v-if="cursor.side === side && side !== 'local'" class="tile-ctrl">控制中</span>
                </Transition>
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

/* ---------- 舞台（默认浅色液态玻璃三屏；.is-dark 自动切深色三屏） ---------- */

.stage {
  --s-bezel: #ffffff;
  --s-rim: rgb(15 23 42 / 14%);
  --s-shadow: rgb(15 23 42 / 14%);
  --s-ink: #161b26;
  --s-ink-2: rgb(22 27 38 / 72%);
  --s-ink-3: rgb(22 27 38 / 44%);
  --s-bar-bg: rgb(255 255 255 / 72%);
  --s-bar-line: rgb(15 23 42 / 8%);
  --s-logo: linear-gradient(140deg, #1f2533, #5b667a);
  --s-win-bg: #ffffff;
  --s-win-border: rgb(15 23 42 / 11%);
  --s-win-shadow: rgb(15 23 42 / 16%);
  --s-win-bar: #f3f5fa;
  --s-win-bar-line: rgb(15 23 42 / 8%);
  --s-ide-side: #f7f9fc;
  --s-ide-on-bg: rgb(50 118 243 / 11%);
  --s-ide-on-ink: #1d57d6;
  --s-code: #1d2433;
  --s-code-num: rgb(15 23 42 / 32%);
  --s-tk-cm: #7d889c;
  --s-tk-kw: #2563eb;
  --s-tk-fn: #0284c7;
  --s-tk-ty: #1e40af;
  --s-caret: #3276f3;
  --s-term-bg: rgb(255 255 255 / 96%);
  --s-term-ink: #273142;
  --s-term-ok: #15803d;
  --s-dock-bg: rgb(255 255 255 / 76%);
  --s-dock-border: rgb(15 23 42 / 10%);
  --s-video-bg: #dcebf9;
  --s-sky: linear-gradient(180deg, #c6e2f8 0%, #dfeffc 44%, #f2f8fd 72%, #ffffff 100%);
  --s-sun: radial-gradient(circle, #ffffff 0%, #e4f3ff 48%, transparent 74%);
  --s-far: #8fb6db;
  --s-near: #5d8cb8;
  --s-sea: linear-gradient(180deg, #4b82b5, #2f6091);
  --s-playbig-bg: rgb(255 255 255 / 84%);
  --s-playbig-border: rgb(15 23 42 / 12%);
  --s-playbig-icon: #161b26;
  --s-wwin-bg: #e2f1ec;
  --s-wwin-bar: #f8fafd;
  --s-felt: radial-gradient(75% 75% at 50% 44%, #e6f4ef, #cfe5dd);
  --s-score-bg: rgb(255 255 255 / 88%);
  --s-score-border: rgb(15 23 42 / 11%);
  --s-score-ink: #161b26;
  --s-score-val: #2563eb;
  --s-card-shadow: rgb(15 23 42 / 16%);
  --s-playbtn-bg: rgb(255 255 255 / 86%);
  --s-playbtn-border: rgb(15 23 42 / 14%);
  --s-playbtn-ink: #394354;
  --s-tb-bg: rgb(255 255 255 / 84%);
  --s-tb-line: rgb(15 23 42 / 9%);
  --s-tb-icon: rgb(15 23 42 / 16%);
  --s-tb-time: rgb(22 27 38 / 76%);
  --s-float-bg: rgb(255 255 255 / 88%);
  --s-float-border: rgb(15 23 42 / 12%);
  --s-float-ink: #0f141e;
  --s-float-shadow: rgb(15 23 42 / 18%);
  --s-cursor-fill: #0f141e;
  --s-cursor-stroke: #ffffff;

  position: relative;
  aspect-ratio: 1680 / 990;
  border-radius: 18px;
  container-type: inline-size;
  user-select: none;
  -webkit-user-select: none;
  overflow: hidden;
}

.stage.is-dark {
  --s-bezel: #0d1016;
  --s-rim: rgb(255 255 255 / 16%);
  --s-shadow: rgb(0 0 0 / 50%);
  --s-ink: #f3f5f9;
  --s-ink-2: rgb(255 255 255 / 84%);
  --s-ink-3: rgb(255 255 255 / 52%);
  --s-bar-bg: rgb(0 0 0 / 34%);
  --s-bar-line: transparent;
  --s-logo: linear-gradient(140deg, #fff, #b7bbc1);
  --s-win-bg: #1a1d24;
  --s-win-border: rgb(255 255 255 / 14%);
  --s-win-shadow: rgb(0 0 0 / 50%);
  --s-win-bar: #242832;
  --s-win-bar-line: rgb(0 0 0 / 45%);
  --s-ide-side: #20232c;
  --s-ide-on-bg: rgb(92 150 255 / 18%);
  --s-ide-on-ink: #ffffff;
  --s-code: #e6ecf5;
  --s-code-num: rgb(255 255 255 / 28%);
  --s-tk-cm: #7e8da3;
  --s-tk-kw: #7db4ff;
  --s-tk-fn: #46d8f0;
  --s-tk-ty: #b7d2ff;
  --s-caret: #5c96ff;
  --s-term-bg: rgb(12 14 20 / 94%);
  --s-term-ink: #cfd6e3;
  --s-term-ok: #34c759;
  --s-dock-bg: rgb(255 255 255 / 14%);
  --s-dock-border: rgb(255 255 255 / 18%);
  --s-video-bg: #0a101d;
  --s-sky: linear-gradient(180deg, #102447 0%, #1e4b7a 42%, #5ea0c9 70%, #b9d9eb 100%);
  --s-sun: radial-gradient(circle, #fff 0%, #d8f2ff 45%, transparent 72%);
  --s-far: #173459;
  --s-near: #0f2440;
  --s-sea: linear-gradient(180deg, #1b4b75, #0a1d33);
  --s-playbig-bg: rgb(10 14 22 / 56%);
  --s-playbig-border: rgb(255 255 255 / 24%);
  --s-playbig-icon: #ffffff;
  --s-wwin-bg: #0f2b22;
  --s-wwin-bar: #141923;
  --s-felt: radial-gradient(75% 75% at 50% 44%, #18513c, #0b2a20);
  --s-score-bg: rgb(0 0 0 / 38%);
  --s-score-border: rgb(255 255 255 / 16%);
  --s-score-ink: #f3f5f9;
  --s-score-val: #7cc4ff;
  --s-card-shadow: rgb(0 0 0 / 36%);
  --s-playbtn-bg: rgb(255 255 255 / 12%);
  --s-playbtn-border: rgb(255 255 255 / 20%);
  --s-playbtn-ink: rgb(255 255 255 / 78%);
  --s-tb-bg: rgb(12 16 24 / 78%);
  --s-tb-line: rgb(255 255 255 / 10%);
  --s-tb-icon: rgb(255 255 255 / 24%);
  --s-tb-time: rgb(255 255 255 / 80%);
  --s-float-bg: rgb(10 13 20 / 82%);
  --s-float-border: rgb(255 255 255 / 24%);
  --s-float-ink: #ffffff;
  --s-float-shadow: rgb(0 0 0 / 45%);
  --s-cursor-fill: #ffffff;
  --s-cursor-stroke: #0d1016;
}

.stage.is-manual {
  cursor: none;
}

.scr,
.glare,
.overlay {
  position: absolute;
  overflow: hidden;
  border-radius: 0.75cqw;
}

.scr {
  color: var(--s-ink);
  font-family: var(--font-sans);
  line-height: 1.35;
  box-shadow:
    0 0 0 0.42cqw var(--s-bezel),
    0 0 0 calc(0.42cqw + 1px) var(--s-rim),
    0 1.6cqw 3cqw -1cqw var(--s-shadow);
  transition: box-shadow 0.3s var(--ease);
}

/* 唯一焦点：冰蓝到钴蓝光学描边，不再多色混杂 */
.stage.is-local .scr--local,
.stage.is-remote .scr--remote,
.stage.is-win .scr--win {
  box-shadow:
    0 0 0 0.42cqw var(--s-bezel),
    0 0 0 calc(0.42cqw + 2px) var(--accent),
    0 0 0 calc(0.42cqw + 5px) var(--accent-soft),
    0 1.8cqw 3.6cqw -1cqw var(--accent-glow);
}

.scr--local {
  font-size: 0.92cqw;
  background:
    radial-gradient(75% 85% at 14% 106%, #c8defa 0%, transparent 62%),
    radial-gradient(62% 80% at 95% -8%, #cdecf7 0%, transparent 60%),
    linear-gradient(160deg, #f7faff, #eaf1fb);
}

.stage.is-dark .scr--local {
  background:
    radial-gradient(75% 85% at 15% 108%, #1d4e89 0%, transparent 62%),
    radial-gradient(60% 80% at 96% -8%, #155c78 0%, transparent 60%),
    linear-gradient(160deg, #10151e, #0a0d13);
}

.scr--remote {
  font-size: 0.92cqw;
  background:
    radial-gradient(78% 92% at 88% 108%, #d2e4fb 0%, transparent 62%),
    radial-gradient(62% 80% at 4% -10%, #d8f0fa 0%, transparent 62%),
    linear-gradient(200deg, #f9fbff, #edf3fb);
}

.stage.is-dark .scr--remote {
  background:
    radial-gradient(75% 95% at 88% 108%, #2a5f9e 0%, transparent 62%),
    radial-gradient(60% 80% at 4% -10%, #173a5e 0%, transparent 62%),
    linear-gradient(200deg, #121722, #0a0c12);
}

.scr--win {
  font-size: 0.76cqw;
  font-family: "Segoe UI Variable", "Segoe UI", var(--font-sans);
  background:
    radial-gradient(60% 78% at 50% 60%, #bedbff 0%, transparent 64%),
    linear-gradient(180deg, #f4f8ff, #e4effd);
}

.stage.is-dark .scr--win {
  background:
    radial-gradient(58% 78% at 50% 60%, #266dd3 0%, transparent 62%),
    linear-gradient(180deg, #0d1d38, #060b16);
}

.glare {
  z-index: 2;
  background: linear-gradient(118deg, rgb(255 255 255 / 26%) 0%, rgb(255 255 255 / 6%) 32%, transparent 34%);
  pointer-events: none;
}

.stage.is-dark .glare {
  background: linear-gradient(118deg, rgb(255 255 255 / 11%) 0%, rgb(255 255 255 / 2%) 34%, transparent 35%);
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
  border-bottom: 1px solid var(--s-bar-line);
  background: var(--s-bar-bg);
  backdrop-filter: blur(10px);
  color: var(--s-ink);
  font-size: 0.78em;
  white-space: nowrap;
}

.menubar b {
  font-weight: 600;
}

.menubar span {
  color: var(--s-ink-2);
}

.menubar__logo {
  width: 0.9em;
  height: 0.9em;
  border-radius: 0.25em;
  background: var(--s-logo);
}

.menubar em {
  margin-left: auto;
  color: var(--s-ink-2);
  font-style: normal;
}

.win {
  position: absolute;
  display: grid;
  grid-template-rows: auto 1fr;
  border: 1px solid var(--s-win-border);
  border-radius: 0.75em;
  background: var(--s-win-bg);
  box-shadow: 0 1.2em 2.6em var(--s-win-shadow);
  overflow: hidden;
}

.win__bar {
  position: relative;
  display: flex;
  align-items: center;
  gap: 0.45em;
  height: 2.2em;
  padding: 0 0.8em;
  border-bottom: 1px solid var(--s-win-bar-line);
  background: var(--s-win-bar);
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
  color: var(--s-ink-2);
  font-weight: 500;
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
  border: 1px solid var(--s-dock-border);
  border-radius: 1em;
  background: var(--s-dock-bg);
  backdrop-filter: blur(14px);
  box-shadow: 0 0.4em 1.2em var(--s-win-shadow);
  transform: translateX(-50%);
}

.dock i {
  width: 2.3em;
  aspect-ratio: 1;
  border-radius: 0.55em;
  background: linear-gradient(160deg, #6aa8ff, #2c5fd6);
  box-shadow: inset 0 0.08em 0 rgb(255 255 255 / 45%);
}

.dock i:nth-child(2) { background: linear-gradient(160deg, #ffffff, #cfd5df); }
.dock i:nth-child(3) { background: linear-gradient(160deg, #4b5262, #1f2430); }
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
  border-right: 1px solid var(--s-win-bar-line);
  background: var(--s-ide-side);
  color: var(--s-ink-2);
  font-size: 0.75em;
  list-style: none;
}

.ide__files li {
  padding: 0.2em 0.5em;
  border-radius: 0.3em;
  white-space: nowrap;
}

.ide__files li:first-child {
  color: var(--s-ink-3);
}

.ide__files li.is-on {
  background: var(--s-ide-on-bg);
  color: var(--s-ide-on-ink);
  font-weight: 500;
}

.ide__code {
  margin: 0;
  padding: 0.8em 0.8em 0.8em 3em;
  overflow: hidden;
  color: var(--s-code);
  font-family: var(--font-mono);
  font-size: 0.92em;
  line-height: 1.75;
  white-space: pre;
}

.ide__code li::marker {
  color: var(--s-code-num);
  font-size: 0.85em;
}

.tk-cm { color: var(--s-tk-cm); }
.tk-kw { color: var(--s-tk-kw); }
.tk-fn { color: var(--s-tk-fn); }
.tk-ty { color: var(--s-tk-ty); }

.caret {
  display: inline-block;
  width: 0.11em;
  height: 1.15em;
  margin-left: 0.05em;
  background: var(--s-caret);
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
  background: var(--s-term-bg);
}

.term pre {
  margin: 0;
  padding: 0.7em 0.9em;
  color: var(--s-term-ink);
  font-family: var(--font-mono);
  font-size: 0.78em;
  line-height: 1.7;
}

.term b {
  color: var(--s-caret);
  font-weight: 600;
}

.term em {
  color: var(--s-term-ok);
  font-style: normal;
  font-weight: 500;
}

/* 视频 */
.video {
  position: relative;
  overflow: hidden;
  background: var(--s-video-bg);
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
  background: var(--s-sky);
}

.scene__sun {
  left: 62%;
  top: 24%;
  width: 12%;
  aspect-ratio: 1;
  border-radius: 50%;
  background: var(--s-sun);
  opacity: 0.92;
}

.scene__far {
  inset: 42% 0 28%;
  background: var(--s-far);
  clip-path: polygon(0 65%, 16% 24%, 34% 48%, 54% 12%, 72% 44%, 88% 20%, 100% 42%, 100% 100%, 0 100%);
}

.scene__near {
  inset: 52% 0 22%;
  background: var(--s-near);
  clip-path: polygon(0 58%, 22% 30%, 42% 55%, 64% 28%, 82% 52%, 100% 34%, 100% 100%, 0 100%);
}

.scene__sea {
  inset: 72% 0 0;
  background: var(--s-sea);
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
  background: var(--s-playbig-bg);
  backdrop-filter: blur(10px);
  border: 1px solid var(--s-playbig-border);
  box-shadow: 0 0.6em 1.6em var(--s-win-shadow);
  opacity: 0;
  transform: translate(-50%, -50%) scale(0.8);
  transition: opacity 0.22s var(--ease), transform 0.22s var(--ease);
}

.video__big::before {
  position: absolute;
  left: 53%;
  top: 50%;
  border: 0.65em solid transparent;
  border-left: 1.05em solid var(--s-playbig-icon);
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
  background: linear-gradient(180deg, transparent, rgb(12 24 44 / 58%));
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
  background: rgb(255 255 255 / 34%);
  overflow: hidden;
}

.video__track i {
  display: block;
  width: 38%;
  height: 100%;
  background: #5c96ff;
}

.video__time {
  color: rgb(255 255 255 / 92%);
  font-size: 0.85em;
}

/* Windows 纸牌 */
.wwin {
  position: absolute;
  display: grid;
  grid-template-rows: auto 1fr;
  border: 1px solid var(--s-win-border);
  border-radius: 0.65em;
  background: var(--s-wwin-bg);
  overflow: hidden;
  box-shadow: 0 1em 2.4em var(--s-win-shadow);
}

.wwin__bar {
  display: flex;
  align-items: center;
  gap: 0.8em;
  height: 2.2em;
  padding: 0 0.8em;
  border-bottom: 1px solid var(--s-win-bar-line);
  background: var(--s-wwin-bar);
  font-size: 0.85em;
}

.wwin__bar span {
  margin-right: auto;
  color: var(--s-ink);
  font-weight: 500;
}

.wwin__bar em {
  color: var(--s-ink-3);
  font-style: normal;
  font-size: 0.9em;
}

.felt {
  background: var(--s-felt);
}

.score {
  position: absolute;
  padding: 0.3em 0.75em;
  border: 1px solid var(--s-score-border);
  border-radius: 999px;
  background: var(--s-score-bg);
  color: var(--s-score-ink);
  font-size: 0.95em;
  box-shadow: 0 0.25em 0.8em var(--s-card-shadow);
}

.score b {
  margin-left: 0.35em;
  color: var(--s-score-val);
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
  background: #ffffff;
  color: #16181f;
  font-size: 1.05em;
  box-shadow: 0 0.45em 1.05em var(--s-card-shadow);
  transform: translate(-50%, -50%);
  transition: left 0.38s var(--ease-out), top 0.38s var(--ease-out), box-shadow 0.2s var(--ease);
}

.card.is-red {
  color: #d93636;
}

.card.is-sel {
  box-shadow: 0 0 0 0.18em var(--accent), 0 0.7em 1.4em var(--s-card-shadow);
}

.card.is-played {
  box-shadow: 0 0.7em 1.5em var(--s-card-shadow);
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
  border: 1px solid var(--s-playbtn-border);
  border-radius: 999px;
  background: var(--s-playbtn-bg);
  color: var(--s-playbtn-ink);
  font-size: 0.95em;
  font-weight: 600;
  box-shadow: 0 0.25em 0.7em var(--s-card-shadow);
  transform: translate(-50%, -50%);
  transition: background-color 0.2s var(--ease), color 0.2s var(--ease), border-color 0.2s var(--ease);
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
  border-top: 1px solid var(--s-tb-line);
  background: var(--s-tb-bg);
  backdrop-filter: blur(12px);
}

.taskbar i {
  width: 1.25em;
  height: 1.25em;
  border-radius: 0.25em;
  background: var(--s-tb-icon);
}

.taskbar .tb__start {
  background: linear-gradient(135deg, #5cc8ff, #3276f3);
}

.taskbar .tb__cards.is-on {
  background: #28a745;
  box-shadow: 0 0.35em 0 -0.15em #3276f3;
}

.taskbar .tb__df {
  background: #3276f3;
}

.taskbar em {
  position: absolute;
  right: 1em;
  color: var(--s-tb-time);
  font-style: normal;
  font-size: 0.78em;
}

/* 快捷键、浮窗提示与跨屏光学涟漪 */
.keycap {
  position: absolute;
  left: 50%;
  bottom: 12%;
  padding: 0.35em 0.85em;
  border: 1px solid var(--s-float-border);
  border-radius: 0.55em;
  background: var(--s-float-bg);
  backdrop-filter: blur(12px);
  color: var(--s-float-ink);
  font-family: var(--font-mono);
  font-size: 1.25em;
  font-weight: 600;
  box-shadow: 0 0.6em 1.6em var(--s-float-shadow);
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
  border: 1px solid var(--s-float-border);
  border-radius: 999px;
  background: var(--s-float-bg);
  backdrop-filter: blur(12px);
  color: var(--s-float-ink);
  font-family: var(--font-mono);
  font-size: 1.05em;
  font-weight: 600;
  box-shadow: 0 0.6em 1.4em var(--s-float-shadow);
  transform: translateX(-50%);
}

.toast i {
  width: 0.5em;
  height: 0.5em;
  border-radius: 50%;
  background: var(--accent);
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
  border: 1px solid rgb(50 118 243 / 36%);
  border-radius: 50%;
  background: radial-gradient(circle at 35% 30%, rgb(255 255 255 / 55%), rgb(50 118 243 / 12%) 62%, transparent 100%);
  box-shadow: 0 2px 10px rgb(50 118 243 / 18%);
}

.cursor svg {
  position: relative;
  fill: var(--s-cursor-fill);
  stroke: var(--s-cursor-stroke);
  stroke-width: 1.4;
  filter: drop-shadow(0 2px 4px rgb(15 23 42 / 24%));
}

/* 屏幕内左下角设备名称胶囊 + 右上角「控制中」徽标（对齐客户端 InputPage.swift screenTile） */
.tile-pill {
  position: absolute;
  left: 2.2%;
  bottom: 3%;
  display: inline-flex;
  align-items: center;
  gap: 0.45cqw;
  padding: 0.42cqw 0.78cqw;
  border: 1px solid rgb(255 255 255 / 24%);
  border-radius: 999px;
  background: rgb(15 20 30 / 62%);
  backdrop-filter: blur(12px) saturate(140%);
  -webkit-backdrop-filter: blur(12px) saturate(140%);
  color: #ffffff;
  box-shadow: 0 2px 10px rgb(15 23 42 / 22%);
  transition: border-color 0.24s var(--ease), background-color 0.24s var(--ease);
}

.tile-pill.is-on {
  border-color: rgb(255 255 255 / 42%);
  background: rgb(15 20 30 / 74%);
}

.tile-pill__ico {
  flex: none;
  width: clamp(9px, 1.15cqw, 13px);
  height: clamp(9px, 1.15cqw, 13px);
  opacity: 0.9;
}

.tile-pill__dot {
  flex: none;
  width: clamp(4px, 0.52cqw, 6px);
  height: clamp(4px, 0.52cqw, 6px);
  border-radius: 50%;
  background: #34c759;
}

.tile-pill.is-local .tile-pill__dot {
  background: #5c96ff;
}

.tile-pill__text {
  display: grid;
  gap: 0.08cqw;
  line-height: 1.15;
}

.tile-pill__text b {
  font-size: clamp(8.5px, 1cqw, 11.5px);
  font-weight: 600;
  white-space: nowrap;
}

.tile-pill__text em {
  font-size: clamp(7px, 0.76cqw, 9.5px);
  font-style: normal;
  opacity: 0.8;
  white-space: nowrap;
}

.tile-ctrl {
  position: absolute;
  right: 2.2%;
  top: 7.5%;
  padding: 0.28cqw 0.72cqw;
  border-radius: 999px;
  background: var(--accent);
  color: #ffffff;
  font-size: clamp(8px, 0.88cqw, 10.5px);
  font-weight: 600;
  line-height: 1.3;
  box-shadow: 0 2px 8px var(--accent-glow);
}

.badge-enter-active,
.badge-leave-active {
  transition: opacity 0.18s var(--ease), transform 0.2s var(--ease-out);
}

.badge-enter-from,
.badge-leave-to {
  opacity: 0;
  transform: translateY(-3px) scale(0.94);
}

@container (width < 460px) {
  .tile-pill__text em {
    display: none;
  }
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
