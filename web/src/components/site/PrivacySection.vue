<script setup lang="ts">
import { computed, ref } from 'vue'
import GlyphIcon from '../GlyphIcon.vue'

/** 配对要两台当面都点允许，在演示里亲手点两次「允许」。 */
const okLocal = ref(false)
const okRemote = ref(false)
const paired = computed(() => okLocal.value && okRemote.value)

function reset() {
  okLocal.value = false
  okRemote.value = false
}

const facts = [
  {
    icon: 'lock',
    title: '两台当面确认',
    body: '每台电脑都有独立加密身份，第一次连必须两边都点「允许」，陌生设备连不进来。',
  },
  {
    icon: 'pulse',
    title: '全程加密直连',
    body: '键鼠、剪贴板、文件、声音都在你自己的局域网里直接走，绝不绕第三方服务器。',
  },
  {
    icon: 'check',
    title: '用什么开什么',
    body: '每项功能都能单独开关，配对过的电脑随时可以删掉，也不用登任何账号。',
  },
]
</script>

<template>
  <section id="privacy" class="section privacy">
    <div class="page">
      <header class="section-head reveal">
        <p class="tag">隐私 · 不注册，不上云</p>
        <h2>数据留在你的局域网里，<br />谁都不经过。</h2>
        <p>不用注册账号，也没有中转服务器。两台电脑第一次连接时，在各自屏幕上点一下「允许」就行；3 台以上拉进同一个网络自动互通，不用两两重复配对。</p>
      </header>

      <div class="pair-shell stage-sheet reveal">
        <div class="pair canvas-well" :class="{ 'is-paired': paired }">
          <div class="pair__cloud" aria-hidden="true">
            <svg viewBox="0 0 48 32" width="44" height="30" fill="none" stroke="currentColor" stroke-width="1.6">
              <path d="M14 28h22a9 9 0 0 0 1-17.9A12 12 0 0 0 14.2 9 9.5 9.5 0 0 0 14 28Z" />
              <path d="M8 4l32 26" />
            </svg>
            <span>不走云端</span>
          </div>

          <div class="pair__dev porcelain" :class="{ 'is-selected': okLocal }">
            <span class="pair__name">Mac mini</span>
            <p>{{ okLocal ? '已允许这台电脑连接' : '「MacBook Pro」请求与这台电脑配对' }}</p>
            <button
              type="button"
              class="btn btn--small"
              :class="okLocal ? 'btn--glass' : 'btn--primary'"
              :disabled="okLocal"
              @click="okLocal = true"
            >
              {{ okLocal ? '✓ 已允许' : '在 Mac mini 上允许' }}
            </button>
          </div>

          <div class="pair__link" aria-hidden="true">
            <span class="pair__line"></span>
            <span class="pair__lock glass-surface">
              <GlyphIcon :name="paired ? 'lock' : 'shield'" :size="19" />
            </span>
          </div>

          <div class="pair__dev pair__dev--remote porcelain" :class="{ 'is-selected': okRemote }">
            <span class="pair__name">MacBook Pro</span>
            <p>{{ okRemote ? '已允许这台电脑连接' : '「Mac mini」请求与这台电脑配对' }}</p>
            <button
              type="button"
              class="btn btn--small"
              :class="okRemote ? 'btn--glass' : 'btn--accent'"
              :disabled="okRemote"
              @click="okRemote = true"
            >
              {{ okRemote ? '✓ 已允许' : '在 MacBook Pro 上允许' }}
            </button>
          </div>

          <p class="pair__status" role="status">
            <template v-if="paired">
              配对好了！以后这两台电脑只在你的局域网里加密直连。
              <button type="button" class="pair__reset" @click="reset">移除配对</button>
            </template>
            <template v-else-if="okLocal || okRemote">还差另一台，两边都点「允许」才会连上。</template>
            <template v-else>两台都点「允许」才会连接，试着点一下两边的按钮。</template>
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
  grid-template-columns: minmax(0, 1fr) minmax(88px, 0.55fr) minmax(0, 1fr);
  align-items: center;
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
  gap: 12px;
  justify-items: start;
  min-height: 162px;
  padding: 20px;
}

.pair__name {
  display: inline-flex;
  align-items: center;
  gap: 8px;
  font-size: 0.85rem;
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

.pair__dev p {
  color: var(--text-2);
  font-size: 0.92rem;
  line-height: 1.55;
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
