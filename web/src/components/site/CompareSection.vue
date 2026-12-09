<script setup lang="ts">
type Mark = 'yes' | 'partial' | 'no'
interface Row {
  feature: string
  deskfuse: [Mark, string?]
  apple: [Mark, string?]
  deskflow: [Mark, string?]
}

const rows: Row[] = [
  {
    feature: '跨系统（Mac + Windows）',
    deskfuse: ['yes', 'Mac 与 Windows 直接互通'],
    apple: ['no', '仅限 Apple 设备'],
    deskflow: ['yes', 'macOS / Windows / Linux'],
  },
  {
    feature: '键鼠跨屏',
    deskfuse: ['yes', '按桌上真实位置摆放'],
    apple: ['yes', '需要同一个 Apple 账号'],
    deskflow: ['partial', '屏幕位置不能自由摆放'],
  },
  {
    feature: '剪贴板同步',
    deskfuse: ['yes', '文字、图片、代码、文件原样同步'],
    apple: ['yes', '需要同 Apple 账号，偶尔会断'],
    deskflow: ['partial', '只有文字和小图片'],
  },
  {
    feature: '剪贴板历史',
    deskfuse: ['yes', '跨设备同步，还能搜截图里的字'],
    apple: ['no'],
    deskflow: ['no'],
  },
  {
    feature: '文件传输',
    deskfuse: ['yes', '支持直接拖整个文件夹'],
    apple: ['yes', '隔空投送'],
    deskflow: ['no'],
  },
  {
    feature: '文件暂存抽屉',
    deskfuse: ['yes', '拖进去先放着，随时在另一台拿'],
    apple: ['no'],
    deskflow: ['no'],
  },
  {
    feature: '远程应用窗口',
    deskfuse: ['yes', '把单个软件拉成手边的独立窗口（Mac 之间）'],
    apple: ['partial', '屏幕共享只能看一整块屏幕'],
    deskflow: ['no'],
  },
  {
    feature: '共享麦克风',
    deskfuse: ['yes', '直接借另一台 Mac 的麦克风用'],
    apple: ['no'],
    deskflow: ['no'],
  },
  {
    feature: '加密与隐私',
    deskfuse: ['yes', '局域网端到端加密，不用账号'],
    apple: ['yes', '需要登录 Apple 账号'],
    deskflow: ['yes', '可开启加密'],
  },
]

const cols = [
  { id: 'deskfuse', name: 'DeskFuse' },
  { id: 'apple', name: 'macOS 连续互通' },
  { id: 'deskflow', name: 'Deskflow' },
] as const

const label: Record<Mark, string> = { yes: '支持', partial: '部分支持', no: '不支持' }
</script>

<template>
  <section id="compare" class="section compare">
    <div class="page">
      <header class="section-head reveal">
        <p class="tag">对比</p>
        <h2>怎么选，看你需要什么。</h2>
        <p>
          如果都是自己的 Mac、登着同一个 Apple 账号，而且只要鼠标跨屏，系统自带的通用控制其实够用。如果还要跨 Windows、用剪贴板历史、传文件夹或者拉远程窗口，再试试 DeskFuse。
        </p>
      </header>

      <div class="cmp stage-sheet reveal" role="region" aria-labelledby="compare-caption" tabindex="0">
        <table>
          <caption id="compare-caption" class="sr-only">DeskFuse、macOS 连续互通与 Deskflow 的功能对比</caption>
          <thead>
            <tr>
              <th scope="col"><span class="sr-only">功能</span></th>
              <th v-for="c in cols" :key="c.id" scope="col" :class="{ 'is-us': c.id === 'deskfuse' }">{{ c.name }}</th>
            </tr>
          </thead>
          <tbody>
            <tr v-for="row in rows" :key="row.feature">
              <th scope="row">{{ row.feature }}</th>
              <td
                v-for="c in cols"
                :key="c.id"
                :class="{ 'is-us': c.id === 'deskfuse' }"
                :data-col="c.name"
              >
                <span class="mark" :class="`mark--${row[c.id][0]}`">
                  <i aria-hidden="true"></i>{{ label[row[c.id][0]] }}
                </span>
                <small v-if="row[c.id][1]">{{ row[c.id][1] }}</small>
              </td>
            </tr>
          </tbody>
        </table>
      </div>
      <p class="cmp__src">
        依据 2026 年 12 月公开资料整理：
        <a class="link" href="https://support.apple.com/en-us/HT212757" target="_blank" rel="noopener">通用控制</a>、
        <a class="link" href="https://support.apple.com/en-us/102430" target="_blank" rel="noopener">通用剪贴板</a>、
        <a class="link" href="https://support.apple.com/guide/mac-help/mh14066/mac" target="_blank" rel="noopener">屏幕共享</a>、
        <a class="link" href="https://github.com/deskflow/deskflow" target="_blank" rel="noopener">Deskflow</a>。
      </p>
    </div>
  </section>
</template>

<style scoped>
.cmp {
  overflow: auto;
  container-type: inline-size;
}

table {
  width: 100%;
  border-collapse: separate;
  border-spacing: 0;
}

th,
td {
  padding: 15px 20px;
  border-bottom: 1px solid var(--line);
  text-align: left;
  vertical-align: top;
}

tbody tr:last-child th,
tbody tr:last-child td {
  border-bottom: 0;
}

thead th {
  position: sticky;
  inset-block-start: 0;
  z-index: 1;
  background: var(--stage-subtle);
  color: var(--text-2);
  font-family: var(--font-mono);
  font-size: 0.75rem;
  font-weight: 600;
}

thead th.is-us {
  color: var(--accent);
}

tbody th {
  width: 24%;
  font-size: 0.9375rem;
  font-weight: 600;
}

td.is-us {
  background: var(--accent-wash);
}

tbody tr {
  transition: background-color 0.16s var(--ease);
}

tbody tr:hover {
  background: var(--stage-subtle);
}

.mark {
  display: inline-flex;
  align-items: center;
  gap: 8px;
  font-size: 0.875rem;
  font-weight: 500;
}

.mark i {
  width: 8px;
  height: 8px;
  border-radius: 50%;
}

.mark--yes i {
  background: var(--accent);
}

.mark--partial i {
  border: 1.5px solid var(--warning);
}

.mark--no {
  color: var(--text-3);
  font-weight: 400;
}

.mark--no i {
  width: 8px;
  height: 1.5px;
  border-radius: 0;
  background: var(--text-3);
}

td small {
  display: block;
  margin-top: 4px;
  color: var(--text-2);
  font-size: 0.78rem;
  line-height: 1.5;
}

.cmp__src {
  margin-top: 14px;
  color: var(--text-3);
  font-size: 0.78rem;
}

/* 窄容器自动转为可读卡片布局（遵循 responsive-table 指南） */
@container (width < 620px) {
  table,
  thead,
  tbody,
  tr,
  th,
  td {
    display: block;
  }

  thead {
    display: none;
  }

  tbody {
    display: grid;
    gap: 12px;
    padding: 14px;
  }

  tbody tr {
    border: 1px solid var(--line);
    border-radius: 14px;
    overflow: hidden;
  }

  tbody th {
    width: auto;
    padding: 12px 14px;
    background: var(--stage-subtle);
    border-bottom: 1px solid var(--line);
  }

  tbody td {
    display: grid;
    gap: 2px;
    padding: 11px 14px;
  }

  tbody td::before {
    content: attr(data-col);
    color: var(--text-3);
    font-family: var(--font-mono);
    font-size: 0.7rem;
    font-weight: 600;
  }

  tbody td.is-us::before {
    color: var(--accent);
  }
}
</style>
