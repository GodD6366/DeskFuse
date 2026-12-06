<script setup lang="ts">
import { computed, ref } from 'vue'
import GlyphIcon from '../GlyphIcon.vue'

/** 配对要两台都确认：在演示里亲手点两次「允许」。 */
const okLocal = ref(false)
const okRemote = ref(false)
const paired = computed(() => okLocal.value && okRemote.value)

function reset() {
  okLocal.value = false
  okRemote.value = false
}

const facts = [
  { icon: 'lock', title: '设备密钥配对', body: '每台设备一把密钥。第一次连接时，两台电脑上都要明确确认。' },
  { icon: 'pulse', title: '局域网加密直连', body: '键鼠、剪贴板、文件和音频都走同一条加密连接，不经过云端。' },
  { icon: 'check', title: '控制权在你手里', body: '每项能力独立开关，配对设备可以随时移除。没有账号体系。' },
]
</script>

<template>
  <section id="privacy" class="section privacy">
    <div class="page">
      <header class="section-head reveal">
        <p class="tag">隐私 · 没有账号，没有云</p>
        <h2>不必信任一台服务器，<br />只需确认面前的电脑。</h2>
        <p>DeskFuse 没有账号体系，也没有云端中转。连接发生在你自己的局域网里，第一次连接要在两台电脑上分别点头。</p>
      </header>

      <div class="pair reveal" :class="{ 'is-paired': paired }">
        <div class="pair__cloud" aria-hidden="true">
          <svg viewBox="0 0 48 32" width="48" height="32" fill="none" stroke="currentColor" stroke-width="1.6"><path d="M14 28h22a9 9 0 0 0 1-17.9A12 12 0 0 0 14.2 9 9.5 9.5 0 0 0 14 28Z" /><path d="M8 4l32 26" /></svg>
          <span>云端 · 不参与</span>
        </div>

        <div class="pair__dev" :class="{ 'is-ok': okLocal }">
          <span class="pair__name">Mac mini</span>
          <p>{{ okLocal ? '已允许' : '「MacBook Pro」请求与这台电脑配对' }}</p>
          <button type="button" class="btn btn--small" :class="okLocal ? 'btn--ghost' : 'btn--signal'" :disabled="okLocal" @click="okLocal = true">
            {{ okLocal ? '✓ 已允许' : '在 Mac mini 上允许' }}
          </button>
        </div>

        <div class="pair__link" aria-hidden="true">
          <span class="pair__line"></span>
          <span class="pair__lock"><GlyphIcon :name="paired ? 'lock' : 'shield'" :size="20" /></span>
        </div>

        <div class="pair__dev pair__dev--remote" :class="{ 'is-ok': okRemote }">
          <span class="pair__name">MacBook Pro</span>
          <p>{{ okRemote ? '已允许' : '「Mac mini」请求与这台电脑配对' }}</p>
          <button type="button" class="btn btn--small" :class="okRemote ? 'btn--ghost' : 'btn--remote'" :disabled="okRemote" @click="okRemote = true">
            {{ okRemote ? '✓ 已允许' : '在 MacBook Pro 上允许' }}
          </button>
        </div>

        <p class="pair__status" role="status">
          <template v-if="paired">已配对：设备密钥已交换，连接只在局域网内加密进行。<button type="button" class="pair__reset" @click="reset">移除配对</button></template>
          <template v-else-if="okLocal || okRemote">还差另一台。只有两边都允许，连接才会建立。</template>
          <template v-else>两台都允许后才会连接。试着点一下两边的按钮。</template>
        </p>
      </div>

      <div class="facts">
        <article v-for="f in facts" :key="f.title" class="fact reveal">
          <GlyphIcon :name="f.icon" :size="22" />
          <h3>{{ f.title }}</h3>
          <p>{{ f.body }}</p>
        </article>
      </div>
    </div>
  </section>
</template>

<style scoped>
.pair {
  position: relative;
  display: grid;
  grid-template-columns: minmax(0, 1fr) minmax(80px, 0.6fr) minmax(0, 1fr);
  align-items: center;
  gap: 0;
  padding: clamp(72px, 9vw, 104px) clamp(16px, 3vw, 40px) 28px;
  border: 1px solid var(--line);
  border-radius: 22px;
  background: radial-gradient(70% 90% at 50% 100%, rgb(255 255 255 / 3%), transparent);
}

.pair__cloud {
  position: absolute;
  left: 50%;
  top: 22px;
  display: grid;
  justify-items: center;
  gap: 4px;
  color: var(--text-3);
  font-family: var(--font-mono);
  font-size: 0.6875rem;
  transform: translateX(-50%);
}

.pair__dev {
  --dev: var(--signal);
  display: grid;
  gap: 12px;
  justify-items: start;
  min-height: 170px;
  padding: 20px;
  border: 1px solid var(--line-2);
  border-radius: 14px;
  background: var(--panel);
  transition: border-color 0.3s var(--ease), box-shadow 0.3s var(--ease);
}

.pair__dev--remote {
  --dev: var(--remote);
}

.pair__dev.is-ok {
  border-color: var(--dev);
  box-shadow: 0 0 0 4px color-mix(in srgb, var(--dev) 14%, transparent);
}

.pair__name {
  display: inline-flex;
  align-items: center;
  gap: 8px;
  font-family: var(--font-mono);
  font-size: 0.75rem;
}

.pair__name::before {
  width: 8px;
  height: 8px;
  border-radius: 50%;
  background: var(--dev);
  content: "";
}

.pair__dev p {
  color: var(--text-2);
  font-size: 0.9375rem;
}

.btn--remote {
  background: var(--remote);
  color: #1a1000;
}

.btn:disabled {
  cursor: default;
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
  background: repeating-linear-gradient(90deg, var(--line-2) 0 5px, transparent 5px 10px);
  transition: background 0.4s var(--ease);
}

.pair.is-paired .pair__line {
  background: linear-gradient(90deg, var(--signal), var(--remote));
  box-shadow: 0 0 16px rgb(200 255 46 / 40%);
}

.pair__lock {
  position: relative;
  display: grid;
  place-items: center;
  width: 48px;
  height: 48px;
  border: 1px solid var(--line-2);
  border-radius: 50%;
  background: var(--bg);
  color: var(--text-3);
  transition: color 0.3s var(--ease), border-color 0.3s var(--ease), transform 0.4s var(--ease-out);
}

.pair.is-paired .pair__lock {
  border-color: var(--signal);
  color: var(--signal);

  @media (prefers-reduced-motion: no-preference) {
    animation: lock-in 0.6s var(--ease-out);
  }
}

@keyframes lock-in {
  40% {
    transform: scale(1.25);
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
  min-height: 32px;
  margin-left: 10px;
  padding: 0 4px;
  border: 0;
  background: transparent;
  color: var(--text-3);
  text-decoration: underline;
  text-underline-offset: 4px;
  cursor: pointer;
}

.facts {
  display: grid;
  grid-template-columns: repeat(3, minmax(0, 1fr));
  gap: clamp(20px, 3vw, 40px);
  margin-top: clamp(40px, 5vw, 64px);
}

.fact {
  display: grid;
  gap: 10px;
  padding-top: 20px;
  border-top: 1px solid var(--line-2);
  color: var(--signal);
}

.fact h3 {
  color: var(--text);
  font-size: 1.125rem;
}

.fact p {
  color: var(--text-2);
  font-size: 0.9375rem;
  line-height: 1.7;
}

@media (max-width: 760px) {
  .pair {
    grid-template-columns: 1fr;
    grid-template-rows: auto 72px auto auto;
  }

  .pair__line {
    inset: 0 auto 0 50%;
    width: 2px;
    height: auto;
    background: repeating-linear-gradient(180deg, var(--line-2) 0 5px, transparent 5px 10px);
  }

  .pair.is-paired .pair__line {
    background: linear-gradient(180deg, var(--signal), var(--remote));
  }

  .pair__dev {
    min-height: 0;
  }

  .facts {
    grid-template-columns: 1fr;
  }
}
</style>
