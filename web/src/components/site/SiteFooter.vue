<script setup lang="ts">
import { asset } from '../../modules/asset'
import { REPOSITORY_URL } from '../../config/distribution'

const licenseUrl = import.meta.env.PROD ? asset('LICENSE.txt') : `${REPOSITORY_URL}/blob/main/LICENSE`

const groups = [
  {
    title: '产品',
    links: [
      { label: '直接试试', href: '#lab' },
      { label: '隐私', href: '#privacy' },
      { label: '对比', href: '#compare' },
      { label: '下载', href: '#download' },
    ],
  },
  {
    title: '资源',
    links: [
      { label: '全部版本', href: `${REPOSITORY_URL}/releases` },
      { label: '更新记录', href: `${REPOSITORY_URL}/blob/main/CHANGELOG.md` },
      { label: '第三方声明', href: `${REPOSITORY_URL}/blob/main/THIRD_PARTY_NOTICES.md` },
      { label: '许可说明', href: `${REPOSITORY_URL}/blob/main/LICENSE` },
      { label: '隐私说明', href: `${REPOSITORY_URL}/blob/main/PRIVACY.md` },
    ],
  },
  {
    title: '社区',
    links: [
      { label: 'GitHub', href: REPOSITORY_URL },
      { label: '使用支持', href: `${REPOSITORY_URL}/blob/main/SUPPORT.md` },
      { label: '反馈问题', href: `${REPOSITORY_URL}/issues/new/choose` },
      { label: '问题列表', href: `${REPOSITORY_URL}/issues` },
      { label: '安全说明', href: `${REPOSITORY_URL}/blob/main/SECURITY.md` },
    ],
  },
]
</script>

<template>
  <footer class="footer">
    <div class="page">
      <div class="footer__grid">
        <div class="footer__brand">
          <a href="#top" aria-label="回到顶部">
            <img :src="asset('assets/icon-96.png')" alt="" width="28" height="28" />
            <span>DeskFuse</span>
          </a>
          <p>一套键鼠，管桌上所有电脑。</p>
        </div>
        <nav v-for="group in groups" :key="group.title" class="footer__group" :aria-label="group.title">
          <h2>{{ group.title }}</h2>
          <a
            v-for="link in group.links"
            :key="link.label"
            :href="link.href"
            :target="link.href.startsWith('#') ? undefined : '_blank'"
            :rel="link.href.startsWith('#') ? undefined : 'noopener'"
          >{{ link.label }}</a>
        </nav>
      </div>

      <p class="footer__word" aria-hidden="true">DeskFuse</p>

      <div class="footer__bottom">
        <span>© 2026 GodD6366</span>
        <span>局域网加密直连</span>
        <span>源码公开 · <a class="link" :href="licenseUrl" target="_blank" rel="noopener">MITNC-1.1</a></span>
      </div>
    </div>
  </footer>
</template>

<style scoped>
.footer {
  position: relative;
  z-index: 1;
  padding: 68px 0 28px;
  border-top: 1px solid var(--line);
  background: var(--stage);
  overflow: hidden;
}

.footer__grid {
  display: grid;
  grid-template-columns: 1.4fr repeat(3, 1fr);
  gap: 32px;
}

.footer__brand a {
  display: inline-flex;
  align-items: center;
  gap: 10px;
  font-weight: 600;
  text-decoration: none;
}

.footer__brand img {
  border-radius: 7px;
  box-shadow: 0 1px 3px rgb(15 23 42 / 14%);
}

.footer__brand p {
  margin-top: 12px;
  color: var(--text-3);
  font-size: 0.875rem;
}

.footer__group {
  display: grid;
  align-content: start;
  gap: 4px;
}

.footer__group h2 {
  margin-bottom: 6px;
  color: var(--text-3);
  font-family: var(--font-mono);
  font-size: 0.7rem;
  font-weight: 500;
  letter-spacing: 0.06em;
}

.footer__group a {
  display: inline-flex;
  align-items: center;
  width: fit-content;
  min-height: 32px;
  color: var(--text-2);
  font-size: 0.875rem;
  text-decoration: none;
  transition: color 0.16s var(--ease);
}

.footer__group a:hover {
  color: var(--accent);
}

.footer__word {
  margin: 40px 0 12px;
  color: transparent;
  font-size: clamp(3.8rem, 15vw, 13rem);
  font-weight: 700;
  letter-spacing: -0.045em;
  line-height: 0.86;
  -webkit-text-stroke: 1px var(--line-strong);
  user-select: none;
}

.footer__bottom {
  display: flex;
  flex-wrap: wrap;
  gap: 8px 28px;
  padding-top: 20px;
  border-top: 1px solid var(--line);
  color: var(--text-3);
  font-size: 0.75rem;
}

@media (max-width: 760px) {
  .footer__grid {
    grid-template-columns: repeat(2, 1fr);
  }

  .footer__brand {
    grid-column: 1 / -1;
  }
}
</style>
