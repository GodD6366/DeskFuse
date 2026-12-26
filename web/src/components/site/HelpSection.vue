<script setup lang="ts">
import { REPOSITORY_URL } from '../../config/distribution'

const newIssueUrl = `${REPOSITORY_URL}/issues/new/choose`
const discussionsUrl = `${REPOSITORY_URL}/discussions`
const securityUrl = `${REPOSITORY_URL}/blob/main/SECURITY.md`

const questions = [
  {
    q: '需要登录同一个 Apple 账号吗？',
    a: '不用登录。在同一局域网内，一台点「添加」，另一台确认设备后点「允许」。同一设备网络的成员可以自动互联，请只添加你信任的电脑。',
  },
  {
    q: '数据会经过云端吗？',
    a: '配对电脑之间的键鼠、剪贴板和文件通过局域网加密直传。检查更新和下载应用会访问 GitHub 或官网，官网也会统计下载和 Homebrew 命令复制次数。',
  },
  {
    q: '鼠标移到屏幕边缘，为什么过不去？',
    a: '先确认两边都开了键鼠共享；Mac 需要在「系统设置 › 隐私与安全性 › 辅助功能」里勾选 DeskFuse。另外检查一下屏幕排布：鼠标只能从两块屏幕紧挨着的那段边滑过去。',
  },
  {
    q: '列表里看不到另一台电脑怎么办？',
    a: '先确认两台连着同一个局域网，并且允许了 DeskFuse 访问本地网络。公司或酒店 Wi-Fi 经常会屏蔽设备互相发现，如果网络允许设备互通，可以点「+」填入对方的 IP 地址尝试连接。',
  },
  {
    q: '支持 Windows 吗？',
    a: '支持 Windows 11 x64（Beta）。可以和 Mac 共用键鼠、同步剪贴板和互传文件。安装包暂未签名，系统可能提示「未知发布者」。',
  },
  {
    q: '源码公开吗？可以商用吗？',
    a: '自有代码采用 MITNC-1.1（MIT + No Capture）。未被许可条款排除的个人和组织可依约商用、修改和再分发。该协议限制部分主体使用，不符合 OSI 的开源定义。完整条款见页脚「许可说明」。',
  },
  {
    q: '怎么反馈问题？',
    a: '在 Mac 菜单栏点「帮助 › 反馈问题…」，也可以直接到 GitHub 提交问题。公开日志或截图前，先检查并移除设备名、网络地址、剪贴板内容和其他个人信息。',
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
          <a class="btn btn--glass btn--small" :href="discussionsUrl" target="_blank" rel="noopener">使用讨论</a>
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
