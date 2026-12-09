<script setup lang="ts">
import { REPOSITORY_URL } from '../../config/distribution'

const newIssueUrl = `${REPOSITORY_URL}/issues/new`
const issuesUrl = `${REPOSITORY_URL}/issues`
const securityUrl = `${REPOSITORY_URL}/blob/main/SECURITY.md`

const questions = [
  {
    q: '需要登录同一个 Apple 账号吗？',
    a: '不需要，根本没有账号这一步。同一局域网打开就能看到对方，在这台点「添加」、另一台弹窗点「允许」就能连上，随时可以解除配对。',
  },
  {
    q: '数据会经过云端吗？',
    a: '不会。所有东西都在你自己的局域网里加密直传，不经过任何外部服务器。',
  },
  {
    q: '鼠标移到屏幕边缘，为什么过不去？',
    a: '先确认两边都开了键鼠共享；Mac 需要在「系统设置 › 隐私与安全性 › 辅助功能」里勾选 DeskFuse。另外检查一下屏幕排布：鼠标只能从两块屏幕紧挨着的那段边滑过去。',
  },
  {
    q: '列表里看不到另一台电脑怎么办？',
    a: '先确认两台连着同一个局域网，并且允许了 DeskFuse 访问本地网络。公司或酒店 Wi-Fi 经常会屏蔽设备互相发现，这时点「+」直接填对方的 IP 地址就能连。',
  },
  {
    q: '支持 Windows 吗？',
    a: '支持。Windows 11（64 位）已经有随版本发布的原生客户端，可以直接和 Mac 配对、共用键鼠、同步剪贴板、互传文件，还能在 Windows 上看 Mac 桌面。首次打开如果被系统拦截，点「更多信息 → 仍要运行」就行。Mac 端需要 macOS 14 及以上。',
  },
  {
    q: '怎么反馈问题？',
    a: '在顶部菜单栏点「帮助 › 反馈问题…」，会自动帮你填好版本和系统信息，打好日志包并打开 GitHub 页面。日志已经去掉了隐私内容，不会带上你的剪贴板。',
  },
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
          <a class="btn btn--primary btn--small" :href="newIssueUrl" target="_blank" rel="noopener">反馈问题</a>
          <a class="btn btn--glass btn--small" :href="issuesUrl" target="_blank" rel="noopener">问题列表</a>
        </div>
        <p class="faq__sec">
          如果发现安全漏洞，请按
          <a class="link" :href="securityUrl" target="_blank" rel="noopener">安全说明</a>
          私下联系我们，不要发公开 Issue。
        </p>
      </header>

      <div class="faq__list stage-sheet">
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
  grid-template-columns: minmax(0, 0.78fr) minmax(0, 1.22fr);
  gap: clamp(28px, 5vw, 72px);
  align-items: start;
}

.faq__head {
  position: sticky;
  top: 92px;
  margin-bottom: 0;
}

.faq__contact {
  display: flex;
  flex-wrap: wrap;
  gap: 10px;
  margin-top: 6px;
}

.faq__sec {
  font-size: 0.8125rem !important;
  color: var(--text-3) !important;
}

.faq__list {
  padding: 6px 24px;
}

details:not(:last-child) {
  border-bottom: 1px solid var(--line);
}

summary {
  position: relative;
  display: flex;
  align-items: center;
  justify-content: space-between;
  gap: 16px;
  min-height: 66px;
  padding: 16px 0;
  font-size: 1.02rem;
  font-weight: 500;
  list-style: none;
  cursor: pointer;
  transition: color 0.16s var(--ease);
}

summary::-webkit-details-marker {
  display: none;
}

summary:hover {
  color: var(--accent);
}

summary span {
  position: relative;
  flex: none;
  width: 14px;
  height: 14px;
  color: var(--text-3);
}

summary span::before,
summary span::after {
  position: absolute;
  inset: 6px 0 auto;
  height: 1.5px;
  border-radius: 2px;
  background: currentColor;
  content: "";
  transition: transform 0.24s var(--ease);
}

summary span::after {
  transform: rotate(90deg);
}

details[open] summary span {
  color: var(--accent);
}

details[open] summary span::after {
  transform: rotate(0deg);
}

details p {
  max-width: 620px;
  padding: 0 0 20px;
  color: var(--text-2);
  font-size: 0.9375rem;
  line-height: 1.72;
}

@media (max-width: 860px) {
  .faq__grid {
    grid-template-columns: 1fr;
  }

  .faq__head {
    position: static;
  }

  .faq__list {
    padding: 4px 18px;
  }
}
</style>
