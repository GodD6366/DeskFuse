<script setup lang="ts">
import IntroFilm from './IntroFilm.vue'
import { useDownloads } from '../../composables/useDownloads'

const { tag, prerelease } = useDownloads()
</script>

<template>
  <section id="top" class="hero">
    <div class="page hero__grid">
      <div class="hero__copy">
        <p class="tag">DeskFuse {{ tag }}{{ prerelease ? ' · 预览版' : '' }}</p>
        <h1>一套键鼠，<br />管桌上<span class="hero__hl">所有电脑</span>。</h1>
        <p class="hero__lead">
          鼠标滑过屏幕边缘，就能在 Mac 和 Windows 之间切换。剪贴板和文件也跟着走。无需注册，局域网直连。
        </p>
        <div class="hero__actions">
          <a class="btn btn--primary" href="#download">免费下载</a>
          <a class="hero__try" href="#lab">往下试试看 ↓</a>
        </div>
        <p class="hero__meta">macOS 14+ · Windows 11 · 局域网端到端加密</p>
      </div>

      <div class="hero__stagewrap">
        <IntroFilm />
      </div>
    </div>
  </section>
</template>

<style scoped>
.hero {
  position: relative;
  display: grid;
  align-items: center;
  min-height: 100svh;
  padding: calc(70px + clamp(24px, 4svh, 44px)) 0 clamp(28px, 4svh, 44px);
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
  align-items: center;
  flex-wrap: wrap;
  gap: 10px;
  margin-top: 4px;
}

.hero__try {
  padding: 12px 6px;
  font-size: var(--t-small);
  color: var(--text-2);
}

.hero__try:hover {
  color: var(--accent-deep);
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

@media (max-width: 600px) {
  .hero__copy {
    gap: 14px;
  }

  .hero h1 {
    font-size: clamp(2rem, 10vw, 2.5rem);
  }

  .hero__meta {
    text-wrap: balance;
  }

  .hero__stagewrap {
    margin-top: 22px;
  }
}

@media (min-width: 1080px) {
  .hero {
    padding-block: calc(70px + clamp(24px, 4svh, 48px)) clamp(24px, 4svh, 48px);
  }

  .hero__grid {
    display: grid;
    grid-template-columns: minmax(0, 0.78fr) minmax(0, 1.22fr);
    gap: clamp(28px, 3.6vw, 52px);
    align-items: center;
  }

  .hero h1 {
    font-size: clamp(2.45rem, 3.25vw, 3.6rem);
  }

  .hero__stagewrap {
    margin-top: 0;
  }
}
</style>
