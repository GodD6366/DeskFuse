<script setup lang="ts">
import { REPOSITORY_URL } from '../../config/distribution'

const newIssueUrl = `${REPOSITORY_URL}/issues/new`
const issuesUrl = `${REPOSITORY_URL}/issues`
const securityUrl = `${REPOSITORY_URL}/blob/main/SECURITY.md`

const questions = [
  { q: '需要登录同一个 Apple 账号吗？', a: '不需要。不同电脑通过设备密钥配对，第一次连接时两台电脑上都要确认。配对过的设备可以随时移除。' },
  { q: '数据会经过云端吗？', a: '不会。设备在同一个局域网里直接连接，键鼠、剪贴板、文件和音频都走加密连接；没有账号，也没有云端中转。' },
  { q: '光标移到屏幕边缘，为什么过不去？', a: '先确认两台都打开了键鼠共享，并在「系统设置 › 隐私与安全性 › 辅助功能」里允许 DeskFuse。再看一眼屏幕排布：光标只能从两块屏幕相接的那段边过去。' },
  { q: '列表里看不到另一台电脑怎么办？', a: '确认两台连在同一个网络，并允许 DeskFuse 访问本地网络。公司或酒店网络常常不让设备互相发现，这时点「+」输入对方的 IP 地址。' },
  { q: '支持 Windows 吗？', a: '支持。Windows 11 x64 有随版本发布的原生客户端，和 Mac 直接配对、互传剪贴板与文件；首次安装会在 Windows 里看到「未知发布者」提示，选「仍要运行」即可。macOS 端需要 macOS 14 及更新系统。' },
  { q: '怎么反馈问题？', a: '在应用菜单栏点「帮助 › 反馈问题…」，会打开一个填好版本、系统和运行状态的 GitHub Issue，诊断文件已经脱敏。' },
]
</script>

<template>
  <section id="help" class="section faq">
    <div class="page faq__grid">
      <header class="section-head faq__head">
        <p class="tag">帮助</p>
        <h2>常见问题。</h2>
        <p>安装、连接和权限相关的问题，先看这里。</p>
        <div class="faq__contact">
          <a class="btn btn--signal btn--small" :href="newIssueUrl" target="_blank" rel="noopener">反馈问题</a>
          <a class="btn btn--ghost btn--small" :href="issuesUrl" target="_blank" rel="noopener">已报告的问题</a>
        </div>
        <p class="faq__sec">
          发现安全漏洞请按 <a class="link" :href="securityUrl" target="_blank" rel="noopener">安全说明</a> 私下报告，不要公开提交。
        </p>
      </header>
      <div class="faq__list">
        <details v-for="item in questions" :key="item.q" name="faq">
          <summary>{{ item.q }}<span aria-hidden="true"></span></summary>
          <p>{{ item.a }}</p>
        </details>
      </div>
    </div>
  </section>
</template>

<style scoped>
.faq__grid {
  display: grid;
  grid-template-columns: minmax(0, 0.8fr) minmax(0, 1.2fr);
  gap: clamp(32px, 6vw, 96px);
  align-items: start;
}

.faq__head {
  position: sticky;
  top: 96px;
  margin-bottom: 0;
}

.faq__contact {
  display: flex;
  flex-wrap: wrap;
  gap: 10px;
  margin-top: 8px;
}

.faq__sec {
  font-size: 0.8125rem !important;
  color: var(--text-3) !important;
}

.faq__list {
  border-top: 1px solid var(--line-2);
}

details {
  border-bottom: 1px solid var(--line-2);
}

summary {
  position: relative;
  display: flex;
  align-items: center;
  justify-content: space-between;
  gap: 16px;
  min-height: 72px;
  padding: 18px 0;
  font-size: 1.0625rem;
  font-weight: 500;
  list-style: none;
  cursor: pointer;
  transition: color 0.18s var(--ease);
}

summary::-webkit-details-marker {
  display: none;
}

summary:hover {
  color: var(--signal);
}

summary span {
  position: relative;
  flex: none;
  width: 14px;
  height: 14px;
}

summary span::before,
summary span::after {
  position: absolute;
  inset: 6px 0 auto;
  height: 1.5px;
  background: currentColor;
  content: "";
  transition: transform 0.25s var(--ease);
}

summary span::after {
  transform: rotate(90deg);
}

details[open] summary span::after {
  transform: rotate(0deg);
}

details p {
  max-width: 620px;
  padding: 0 0 22px;
  color: var(--text-2);
  line-height: 1.75;
}

@media (max-width: 860px) {
  .faq__grid {
    grid-template-columns: 1fr;
  }

  .faq__head {
    position: static;
  }
}
</style>
