<script setup lang="ts">
import { ref } from 'vue'
import { REPOSITORY_URL } from '../../config/distribution'
import GlyphIcon from '../GlyphIcon.vue'

/**
 * 真实配对流程演示（对齐客户端 DevicesPage.swift / MainWindow.swift）：
 * 1. 发起端在附近设备里点「添加」发出配对请求；
 * 2. 接收端弹出「配对请求」提示，选择「允许」或「拒绝」；
 * 3. 对方允许后完成双向证书绑定，以后仅在局域网加密直连。
 */
type Phase = 'idle' | 'requested' | 'paired' | 'rejected'
const phase = ref<Phase>('idle')

function requestPair() {
  phase.value = 'requested'
}

function approve() {
  phase.value = 'paired'
}

function reject() {
  phase.value = 'rejected'
}

function reset() {
  phase.value = 'idle'
}

const facts = [
  {
    icon: 'lock',
    title: '发起请求，对方允许',
    body: '每台电脑都有独立身份。收到配对请求时，请先核对设备，再点「允许」。',
  },
  {
    icon: 'pulse',
    title: '电脑之间加密直连',
    body: '配对电脑间的键鼠、剪贴板、文件和声音加密直传，无需云端中转。',
  },
  {
    icon: 'check',
    title: '用什么开什么',
    body: '可以单独关闭剪贴板同步或键鼠共享。停用一台电脑前，记得解除配对。',
  },
]
</script>

<template>
  <section id="privacy" class="section privacy">
    <div class="page">
      <header class="section-head reveal">
        <p class="tag">隐私 · 无需注册</p>
        <h2>在局域网里，<br />和信任的电脑直连。</h2>
        <p>
          在这台点「添加」，另一台点「允许」，就能加入同一设备网络。网内成员会自动互信并直接连接，无需两两配对。请只添加你信任的电脑。
          <a class="link" :href="`${REPOSITORY_URL}/blob/main/PRIVACY.md`" target="_blank" rel="noopener">查看隐私说明 ↗</a>
        </p>
      </header>

      <div class="pair-shell stage-sheet reveal">
        <div
          class="pair canvas-well"
          :class="{
            'is-requested': phase === 'requested',
            'is-paired': phase === 'paired',
          }"
        >
          <div class="pair__cloud" aria-hidden="true">
            <svg viewBox="0 0 48 32" width="44" height="30" fill="none" stroke="currentColor" stroke-width="1.6">
              <path d="M14 28h22a9 9 0 0 0 1-17.9A12 12 0 0 0 14.2 9 9.5 9.5 0 0 0 14 28Z" />
              <path d="M8 4l32 26" />
            </svg>
            <span>不走云端</span>
          </div>

          <!-- 左：发起端 Mac mini -->
          <div class="pair__dev porcelain" :class="{ 'is-selected': phase === 'paired' }">
            <div class="pair__head">
              <span class="pair__name">Mac mini</span>
              <span class="pair__role">{{ phase === 'paired' ? '已连接' : '添加电脑' }}</span>
            </div>

            <template v-if="phase === 'idle'">
              <div class="pair__nearby">
                <div>
                  <strong>MacBook Pro</strong>
                  <small>在线 · 可配对</small>
                </div>
                <button type="button" class="btn btn--primary btn--small" @click="requestPair">添加</button>
              </div>
            </template>

            <template v-else-if="phase === 'requested'">
              <p>已向「MacBook Pro」发出配对请求，等待对方允许…</p>
              <div class="pair__actions">
                <button type="button" class="btn btn--glass btn--small" disabled>等待对方允许…</button>
                <button type="button" class="pair__textbtn" @click="reset">取消</button>
              </div>
            </template>

            <template v-else-if="phase === 'paired'">
              <p>已与「MacBook Pro」建立互信，正在局域网内加密直连。</p>
              <span class="pair__done">✓ 已加入设备网络</span>
            </template>

            <template v-else>
              <p>「MacBook Pro」拒绝了这次配对请求，未建立连接。</p>
              <button type="button" class="btn btn--primary btn--small" @click="requestPair">重新添加</button>
            </template>
          </div>

          <!-- 中：连线与锁状态 -->
          <div class="pair__link" aria-hidden="true">
            <span class="pair__line"></span>
            <span class="pair__lock glass-surface">
              <GlyphIcon :name="phase === 'paired' ? 'lock' : 'shield'" :size="19" />
            </span>
          </div>

          <!-- 右：接收端 MacBook Pro -->
          <div
            class="pair__dev pair__dev--remote porcelain"
            :class="{ 'is-selected': phase === 'requested' || phase === 'paired' }"
          >
            <div class="pair__head">
              <span class="pair__name">MacBook Pro</span>
              <span class="pair__role">{{ phase === 'requested' ? '收到配对请求' : phase === 'paired' ? '已连接' : '已就绪' }}</span>
            </div>

            <template v-if="phase === 'idle'">
              <p class="pair__muted">已在同一局域网中打开 DeskFuse，可被附近设备发现。</p>
              <span class="pair__standby">等待附近设备发起请求</span>
            </template>

            <template v-else-if="phase === 'requested'">
              <div class="pair__prompt">
                <strong>「Mac mini」请求加入设备网络</strong>
                <small>允许后将保存互信，网内已配对设备自动互联。</small>
              </div>
              <div class="pair__actions">
                <button type="button" class="btn btn--accent btn--small" @click="approve">允许</button>
                <button type="button" class="btn btn--glass btn--small" @click="reject">拒绝</button>
              </div>
            </template>

            <template v-else-if="phase === 'paired'">
              <p>已允许「Mac mini」加入，网内其他已配对电脑也会自动互通。</p>
              <span class="pair__done">✓ 已加入设备网络</span>
            </template>

            <template v-else>
              <p class="pair__muted">已拒绝「Mac mini」的配对请求，不会保存任何信任记录。</p>
              <span class="pair__standby">已拦截未授权连接</span>
            </template>
          </div>

          <p class="pair__status" role="status">
            <template v-if="phase === 'paired'">
              配对好了！以后这两台电脑只在你的局域网里加密直连。
              <button type="button" class="pair__reset" @click="reset">解除配对</button>
            </template>
            <template v-else-if="phase === 'requested'">
              请求已发到 MacBook Pro，在右边点「允许」完成配对，点「拒绝」则直接拦截。
            </template>
            <template v-else-if="phase === 'rejected'">
              对方点「拒绝」后不会建立连接，陌生设备也连不进来。
              <button type="button" class="pair__reset" @click="reset">重新演示</button>
            </template>
            <template v-else>
              试一下真实流程：先在左边点「添加」，再到右边点「允许」。
            </template>
          </p>
        </div>
      </div>

      <div class="facts">
        <article v-for="f in facts" :key="f.title" class="fact porcelain reveal">
          <span class="fact__icon"><GlyphIcon :name="f.icon" :size="20" /></span>
          <h3>{{ f.title }}</h3>
          <p>{{ f.body }}</p>
        </article>
      </div>
    </div>
  </section>
</template>

<style scoped>
.pair-shell {
  padding: 14px;
}

.pair {
  position: relative;
  display: grid;
  grid-template-columns: minmax(0, 1fr) minmax(88px, 0.5fr) minmax(0, 1fr);
  align-items: stretch;
  gap: 0;
  padding: clamp(72px, 8vw, 96px) clamp(16px, 3vw, 36px) 26px;
  border-radius: 18px;
}

.pair__cloud {
  position: absolute;
  left: 50%;
  top: 20px;
  display: grid;
  justify-items: center;
  gap: 4px;
  color: var(--text-3);
  font-family: var(--font-mono);
  font-size: 0.7rem;
  transform: translateX(-50%);
}

.pair__dev {
  display: grid;
  align-content: start;
  gap: 14px;
  min-height: 176px;
  padding: 20px;
}

.pair__head {
  display: flex;
  align-items: center;
  justify-content: space-between;
  gap: 10px;
}

.pair__name {
  display: inline-flex;
  align-items: center;
  gap: 8px;
  font-size: 0.875rem;
  font-weight: 600;
}

.pair__name::before {
  width: 8px;
  height: 8px;
  border-radius: 50%;
  background: var(--accent);
  box-shadow: 0 0 0 3px var(--accent-soft);
  content: "";
}

.pair__dev--remote .pair__name::before {
  background: var(--accent-ice);
  box-shadow: 0 0 0 3px rgb(34 201 234 / 15%);
}

.pair__role {
  color: var(--text-3);
  font-family: var(--font-mono);
  font-size: 0.7rem;
}

.pair__dev p {
  color: var(--text-2);
  font-size: 0.9rem;
  line-height: 1.58;
}

.pair__muted {
  color: var(--text-3) !important;
}

.pair__nearby {
  display: flex;
  align-items: center;
  justify-content: space-between;
  gap: 12px;
  padding: 12px 14px;
  border: 1px solid var(--line);
  border-radius: 12px;
  background: var(--stage-subtle);
}

.pair__nearby div {
  display: grid;
  gap: 2px;
}

.pair__nearby strong {
  font-size: 0.9rem;
  font-weight: 600;
}

.pair__nearby small {
  color: var(--success);
  font-size: 0.75rem;
}

.pair__prompt {
  display: grid;
  gap: 4px;
  padding: 11px 13px;
  border: 1px solid var(--accent-border);
  border-radius: 12px;
  background: var(--accent-wash);
}

.pair__prompt strong {
  font-size: 0.875rem;
  font-weight: 600;
}

.pair__prompt small {
  color: var(--text-2);
  font-size: 0.76rem;
  line-height: 1.5;
}

.pair__actions {
  display: flex;
  flex-wrap: wrap;
  align-items: center;
  gap: 8px;
}

.pair__textbtn {
  min-height: 32px;
  padding: 0 8px;
  border: 0;
  background: transparent;
  color: var(--text-3);
  font-size: 0.8125rem;
  cursor: pointer;
}

.pair__textbtn:hover {
  color: var(--text);
}

.pair__standby {
  display: inline-flex;
  align-items: center;
  width: fit-content;
  padding: 4px 10px;
  border: 1px solid var(--line);
  border-radius: 999px;
  background: var(--stage-subtle);
  color: var(--text-3);
  font-size: 0.75rem;
}

.pair__done {
  display: inline-flex;
  align-items: center;
  width: fit-content;
  padding: 5px 12px;
  border: 1px solid var(--line);
  border-radius: 999px;
  background: var(--accent-wash);
  color: var(--accent);
  font-size: 0.78rem;
  font-weight: 600;
}

.pair__link {
  position: relative;
  display: grid;
  place-items: center;
  height: 100%;
}

.pair__line {
  position: absolute;
  inset: 50% 0 auto;
  height: 2px;
  background: repeating-linear-gradient(90deg, var(--line-strong) 0 5px, transparent 5px 10px);
  transition: background 0.38s var(--ease), box-shadow 0.38s var(--ease);
}

.pair.is-requested .pair__line {
  background: repeating-linear-gradient(90deg, var(--accent) 0 5px, transparent 5px 10px);
  background-size: 20px 2px;

  @media (prefers-reduced-motion: no-preference) {
    animation: pair-flow 0.65s linear infinite;
  }
}

@keyframes pair-flow {
  to {
    background-position: 20px 0;
  }
}

.pair.is-paired .pair__line {
  background: linear-gradient(90deg, var(--accent), var(--accent-ice));
  box-shadow: 0 0 14px var(--accent-glow);
}

.pair__lock {
  position: relative;
  display: grid;
  place-items: center;
  width: 48px;
  height: 48px;
  border-radius: 50%;
  color: var(--text-3);
  transition: color 0.28s var(--ease), border-color 0.28s var(--ease), transform 0.36s var(--ease-spring);
}

.pair.is-requested .pair__lock {
  border-color: var(--accent-border);
  color: var(--accent);
}

.pair.is-paired .pair__lock {
  border-color: var(--accent-border);
  color: var(--accent);

  @media (prefers-reduced-motion: no-preference) {
    animation: lock-in 0.52s var(--ease-out);
  }
}

@keyframes lock-in {
  45% {
    transform: scale(1.18);
  }
}

.pair__status {
  grid-column: 1 / -1;
  margin-top: 22px;
  color: var(--text-2);
  font-size: 0.875rem;
  text-align: center;
}

.pair__reset {
  min-height: 30px;
  margin-inline-start: 8px;
  padding: 0 4px;
  border: 0;
  background: transparent;
  color: var(--accent);
  text-decoration: underline;
  text-underline-offset: 4px;
  cursor: pointer;
}

.facts {
  display: grid;
  grid-template-columns: repeat(3, minmax(0, 1fr));
  gap: 16px;
  margin-top: 24px;
}

.fact {
  display: grid;
  align-content: start;
  gap: 10px;
  padding: 22px;
}

.fact__icon {
  display: inline-grid;
  place-items: center;
  width: 38px;
  height: 38px;
  border: 1px solid var(--line);
  border-radius: 10px;
  background: var(--accent-wash);
  color: var(--accent);
}

.fact h3 {
  font-size: 1.0625rem;
}

.fact p {
  color: var(--text-2);
  font-size: 0.9rem;
  line-height: 1.68;
}

@media (max-width: 760px) {
  .pair {
    grid-template-columns: 1fr;
    grid-template-rows: auto 68px auto auto;
  }

  .pair__line {
    inset: 0 auto 0 50%;
    width: 2px;
    height: auto;
    background: repeating-linear-gradient(180deg, var(--line-strong) 0 5px, transparent 5px 10px);
  }

  .pair.is-requested .pair__line {
    background: repeating-linear-gradient(180deg, var(--accent) 0 5px, transparent 5px 10px);
    background-size: 2px 20px;
  }

  .pair.is-paired .pair__line {
    background: linear-gradient(180deg, var(--accent), var(--accent-ice));
  }

  .pair__dev {
    min-height: 0;
  }

  .facts {
    grid-template-columns: 1fr;
  }
}
</style>
