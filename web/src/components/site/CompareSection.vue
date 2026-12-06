<script setup lang="ts">
type Mark = 'yes' | 'partial' | 'no'
interface Row {
  feature: string
  deskfuse: [Mark, string?]
  apple: [Mark, string?]
  deskflow: [Mark, string?]
}

const rows: Row[] = [
  { feature: '键鼠跨屏', apple: ['yes', '需要同一个 Apple 账号'], deskflow: ['partial', '屏幕位置不能自由摆放'], deskfuse: ['yes', '按真实位置摆放'] },
  { feature: '远程应用窗口', apple: ['partial', '屏幕共享只能看整块屏幕'], deskflow: ['no'], deskfuse: ['yes', '单个应用开成本机窗口'] },
  { feature: '共享麦克风', apple: ['no'], deskflow: ['no'], deskfuse: ['yes', '多出一个虚拟麦克风'] },
  { feature: '剪贴板同步', apple: ['yes', '依赖 iCloud，时好时坏'], deskflow: ['partial', '只有文字和小图片'], deskfuse: ['yes', '保留原生格式'] },
  { feature: '剪贴板历史', apple: ['no'], deskflow: ['no'], deskfuse: ['yes', '跨设备同步，可搜图中文字'] },
  { feature: '文件传输', apple: ['yes', '隔空投送'], deskflow: ['no'], deskfuse: ['yes', '支持整个文件夹'] },
  { feature: '文件暂存抽屉', apple: ['no'], deskflow: ['no'], deskfuse: ['yes'] },
  { feature: '加密传输', apple: ['yes'], deskflow: ['yes', 'TLS'], deskfuse: ['yes'] },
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
        <h2>选适合你的连接方式。</h2>
        <p>只需要键鼠跨屏，且电脑都登录同一个 Apple 账号，系统自带的通用控制就够用。需要更多，再看 DeskFuse。</p>
      </header>

      <div class="cmp reveal" role="region" aria-label="功能对比表" tabindex="0">
        <table>
          <thead>
            <tr>
              <th scope="col"><span class="sr-only">功能</span></th>
              <th v-for="c in cols" :key="c.id" scope="col" :class="{ 'is-us': c.id === 'deskfuse' }">{{ c.name }}</th>
            </tr>
          </thead>
          <tbody>
            <tr v-for="row in rows" :key="row.feature">
              <th scope="row">{{ row.feature }}</th>
              <td v-for="c in cols" :key="c.id" :class="{ 'is-us': c.id === 'deskfuse' }">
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
        依据 2026 年 9 月的公开资料：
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
  border: 1px solid var(--line);
  border-radius: 18px;
  overflow-x: auto;
}

table {
  width: 100%;
  min-width: 640px;
  border-collapse: collapse;
}

th,
td {
  padding: 16px 20px;
  border-bottom: 1px solid var(--line);
  text-align: left;
  vertical-align: top;
}

tbody tr:last-child th,
tbody tr:last-child td {
  border-bottom: 0;
}

thead th {
  color: var(--text-2);
  font-family: var(--font-mono);
  font-size: 0.75rem;
  font-weight: 400;
}

thead th.is-us {
  color: var(--signal);
}

tbody th {
  width: 22%;
  font-size: 0.9375rem;
  font-weight: 500;
}

td.is-us {
  background: rgb(200 255 46 / 4%);
}

tbody tr {
  transition: background-color 0.18s var(--ease);
}

tbody tr:hover {
  background: rgb(255 255 255 / 2.5%);
}

.mark {
  display: inline-flex;
  align-items: center;
  gap: 8px;
  font-size: 0.875rem;
}

.mark i {
  width: 8px;
  height: 8px;
  border-radius: 50%;
}

.mark--yes i {
  background: var(--signal);
}

.mark--partial i {
  border: 1.5px solid var(--remote);
}

.mark--no {
  color: var(--text-3);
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
  color: var(--text-3);
  font-size: 0.75rem;
}

.cmp__src {
  margin-top: 16px;
  color: var(--text-3);
  font-size: 0.75rem;
}
</style>
