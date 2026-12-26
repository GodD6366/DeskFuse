<script setup lang="ts">
import IntroFilm from './IntroFilm.vue'
import { useDownloads } from '../../composables/useDownloads'

const { tag, prerelease } = useDownloads()
</script>

<template>
  <section id="top" class="hero">
    <div class="hero__main">
      <div class="hero__copy">
        <h1>一套键鼠，<br />管桌上<span class="hero__hl">所有电脑</span>。</h1>
        <p class="hero__lead">
          鼠标滑过屏幕边缘，就能在 Mac 和 Windows 之间切换。剪贴板和文件也跟着走。
        </p>
        <div class="hero__actions">
          <a class="btn btn--primary" href="#download">免费下载</a>
          <a class="btn btn--glass" href="#lab">直接试试 ↓</a>
        </div>
      </div>
      <div class="hero__stage">
        <IntroFilm />
      </div>
    </div>
    <div class="hero__meta">
      <p class="tag">DeskFuse {{ tag }}{{ prerelease ? ' · 预览版' : '' }}</p>
      <p>macOS 14+ · Windows 11 x64 Beta · 无需注册 · 局域网加密直连</p>
    </div>
  </section>
</template>

<style scoped>
.hero {
  position: relative;
  width: min(92%, 1920px);
  margin-inline: auto;
  padding-bottom: 24px;
  text-align: center;
}

.hero__main {
  padding-top: clamp(96px, 10svh, 148px);
}

.hero__copy {
  display: grid;
  justify-items: center;
  gap: clamp(12px, 1.6svh, 22px);
}

.hero h1 {
  font-size: clamp(2.5rem, min(5.4vw, 6.4svh), 5.75rem);
  line-height: 1.1;
  letter-spacing: -0.035em;
}

.hero h1 br {
  display: none;
}

.hero__hl {
  color: var(--accent);
}

.hero__lead {
  color: var(--text-2);
  font-size: var(--t-lead);
  line-height: 1.55;
  text-wrap: balance;
}

.hero__actions,
.hero__meta {
  display: flex;
  flex-wrap: wrap;
  align-items: center;
  justify-content: center;
  gap: 12px;
}

.hero__stage {
  margin-top: clamp(24px, 3svh, 48px);
}

.hero__meta {
  margin-top: 20px;
  color: var(--text-2);
  font-size: 0.8125rem;
  text-wrap: balance;
}

/* Let the title take its natural height and fit the entire film in the remaining viewport. */
@media (min-width: 900px) and (min-aspect-ratio: 6/5) {
  .hero__main {
    display: grid;
    grid-template-rows: auto minmax(0, 1fr);
    height: clamp(560px, 100svh, 1490px);
    padding-bottom: 20px;
  }

  .hero__meta {
    margin-top: 0;
  }

  .hero__stage {
    container-type: size;
  }

  .hero__stage :deep(.preview) {
    width: min(100%, 100cqh * 16 / 9);
    margin-inline: auto;
  }
}

@media (min-width: 900px) and (max-height: 760px) {
  .hero__main {
    padding-top: 86px;
    padding-bottom: 12px;
  }

  .hero__copy {
    gap: 8px;
  }

  .hero__stage {
    margin-top: 16px;
  }
}

@media (min-width: 900px) and (max-height: 640px) {
  .hero__lead {
    display: none;
  }
}

@media (max-width: 899px) {
  .hero {
    width: var(--page);
    min-height: 100svh;
    display: grid;
    align-content: center;
  }

  .hero h1 {
    font-size: clamp(2rem, 10vw, 3.75rem);
  }

  .hero h1 br {
    display: initial;
  }
}
</style>
