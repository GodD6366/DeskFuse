# 离线迁移审核激活（activate-review）

- **状态**：Core 导入器、CLI 命令、激活 journal 和回滚已实现（2026-11-22）。
- **范围**：`DeskFuseCore/Migration/NativeMigrationReviewImporter.swift`、`DeskFuseMigrationTool/main.swift`、本文件与 `MIGRATION_CLI.md`。
- **验证**：只做 Swift 静态编译和 diff 检查；没有运行 CLI、测试、真实库、App 或 helper，没有修改权限或发布。

## 1. 目的

`plan`/`run` 已经把 v1 settings、workflow catalog、automation、mouse profile 转换成**真实 v2 模型**，但只发布到 target `migration/**`，并标记 `activated: false` / `requiresUserActivation: true`。

`activate-review` 是这个审核文档到运行中 store 的唯一入口：

1. 默认只读，逐项显示将写入的差异、partial/blocked 和冲突；
2. 只有显式 `--apply` 才写隔离 v2 target 的真实 store；
3. 通过私有 activation journal 和备份支持恢复；
4. 永不自动启用定义、规则、热键、远端授权或 v1 信任。

不会把 review JSON 改名成 `workflows.json`/`automation.json` 之类“等价导入”；工具会解码 review 文档，校验 v2 模型，再用 store 相同的格式写入。

## 2. CLI

```sh
# 只读差异
deskfuse-migration activate-review --plan /absolute/migration-plan

# 确认 partial 审核模型
deskfuse-migration activate-review --plan /absolute/migration-plan --allow-partial

# 写入目标 store
deskfuse-migration activate-review --plan /absolute/migration-plan \
  --apply --v1-stopped --v2-stopped

# 恢复激活前的目标 store
deskfuse-migration rollback-review --plan /absolute/migration-plan
deskfuse-migration rollback-review --plan /absolute/migration-plan \
  --apply --v1-stopped --v2-stopped
```

`--json` 输出完整报告。只读模式下，如果报告不可应用，退出码为 `3`；`--apply` 同样不会在冲突未解决时写任何文件。

### 显式开关

| 开关 | 语义 |
|---|---|
| `--apply` | 真正写目标 store；没有它永远只读 |
| `--v1-stopped` | 调用者声明 v1 已退出；工具仍会实际持有 v1 实例锁 |
| `--v2-stopped` | 调用者声明 v2 已退出；工具仍会对目标 store 目录取 `flock` |
| `--allow-partial` | 确认导入 partial review 中已携带的部分 |
| `--overwrite-preferences` | 替换目标已有的不同历史策略/同一 peer 屏幕布局 |
| `--overwrite-definitions` | 替换目标已有的不同 workflow 定义或 tombstone |
| `--overwrite-automation` | 替换目标已有的不同 rule/hot-key binding（仍强制 disabled） |
| `--overwrite-mouse-profiles` | 用新 version 替换同一 id 的不同 mouse profile |

overwrite 只作用于本次审核明确携带的条目，不清理无关数据。

## 3. 目标 store

目标目录来自计划 bundle 的 `roots.target`，与 AppRuntime 的实际布局一致：

| 文件 | 实际 owner |
|---|---|
| `Settings/preferences.json` | `NativePreferencesStore` |
| `Workflows/Catalog/workflows.json` | `WorkflowCatalogStore` |
| `Workflows/Automation/automation.json` | `WorkflowAutomationStore` |
| `Peers/MouseProfiles/profiles.json` | `MouseProfileStore` |

审核输入有两类 `NativePreferences` 来源：

1. `v2-native-preferences.review.json`：历史保留策略和 `screenLayouts`；
2. `migration/settings/**` 或 `migration/artifacts/**` 下的 `preferences.json`（artifact 输出可能带序号前缀，如 `0-preferences.json`）：转换器直接产出的真实 `NativePreferences`，当前只导入 `transferPayloadBytes`。

第二类不会被当成完整偏好文件整体替换；它只贡献文件传输缓存配额，避免把转换器的默认字段（例如热键开关）误写进目标。

读取和写入使用与 store 相同的私有目录、`0600` 文件、原子替换和大小上限；损坏或超限的现有 store 直接拒绝，不会被激活覆盖。

审核文档来源只允许计划 bundle 中声明的输出，并且必须满足：

- 路径位于 `migration/**`；
- 目标文件 SHA-256 和字节数与计划输出一致；
- envelope `schema == deskfuse.legacy-migration.review.v1`；
- `kind` 与文件名一致；
- `activated != true` 且 `requiresUserActivation != false`。

## 4. v2 identity 与摘要绑定

激活不接受新的隐式身份，也不从 v1 推导身份。它使用计划 bundle 已验证的：

- `planFingerprint`
- `inputFingerprint`
- `sourceManifestDigest`
- `report.identity.localDeviceID`（调用者显式提供的新 v2 P-256 指纹）
- review manifest 的排序路径/SHA-256/字节数摘要

以下位置必须一致，否则拒绝：

- review 顶层 `localDeviceID`（存在时）
- review catalog document 的 `localDeviceID`
- 目标 `Workflows/Catalog/workflows.json` 的 `localDeviceID`（存在且非空时）

activation journal 固定这些摘要；`rollback-review` 重新计算并比对，防止用另一份计划或另一个身份回滚。

## 5. 导入语义

### NativePreferences

只合并审核文档携带的字段：

- `historyRetentionDays`
- `historyExcludedBundleIDs`
- 每个 peer 的 `screenLayouts`
- 直接 `NativePreferences` 输出中的 `transferPayloadBytes`

以目标现有 `NativePreferences` 为 base，其他 preference 字段保持原值。不同值需要 `--overwrite-preferences`；相同条目是 no-op。

### Workflows

- 每个 definition 重建为 `enabled = false` 后写入 catalog；不会复制 v1 record 的 revision/clock，而是用目标本地 identity 生成新 revision。
- 目标已有相同内容（忽略 enabled 状态）的定义时跳过，并保留用户当前的 enabled 状态。
- 目标已有不同定义或 tombstone 时，需要 `--overwrite-definitions`。
- v1 tombstone 默认不应用；不会删除目标定义。
- 不修改无关 records、conflicts 或 catalog counter 以外的同步状态。

### Automation

- 每个 rule 和 hot-key binding 强制 `isEnabled = false`。
- 已存在相同内容（忽略 enabled 状态）时跳过，并保留现有 enabled 状态。
- 不同 rule/binding 需要 `--overwrite-automation`。
- 与无关现有 hot-key chord 冲突时不能 overwrite；只有 `--allow-partial` 才跳过该 binding。
- review 中的 remote grant 一律拒绝；目标已有 grants 原样保留，从不新增或启用。
- 引用的 workflow 不存在时默认冲突；`--allow-partial` 可跳过该 rule/binding。

### MouseProfiles

- 同一 id 且内容完全相同是 no-op。
- 同一 id 内容不同且没有 `--overwrite-mouse-profiles` 时冲突。
- overwrite 使用目标现有 version + 1，满足 `MouseProfileStore` 的单调版本规则。
- 列表已满或 profile 校验失败时拒绝，不删除其他 profile。

## 6. partial 与 blocked

review 文档中的 `partial` 表示部分 v1 字段没有 v2 载体。只要有实际可导入内容：

- 默认不写目标，并在报告中显示 `requiresAllowPartial`；
- 显式 `--allow-partial` 后才导入已携带部分；
- `blocked` 条目始终逐项显示，包含 source、reason、severity 和所属 review 路径；
- partial 不会把未携带字段“猜”成 v2 值。

## 7. 锁与并发

`--apply` 期间同时持有：

1. v1 实例锁的独占 `flock`（复用 `MigrationQuiescenceLease`）；
2. `<workspace>/<transactionID>/activation/transaction.lock` 的独占 `flock`；
3. `Settings`、`Workflows`、`Workflows/Automation`、`MouseProfiles` 四个目录的独占 `flock`。

store 自身在打开时对同一目录取 `flock`。因此 App 正在运行时，激活会在写入前失败，而不是与运行中的 store 竞争。

只读 `activate-review` 不创建目录、不取目录锁，也不写 target；它只读取已发布的 review 文件和现有 store。

## 8. 事务与恢复

activation 目录：

```
<workspace>/<transactionID>/activation/
  activation.json
  transaction.lock
  backup/
    preferences.json
    workflows.json
    automation.json
    mouse-profiles.json
  archive/<attempt>/
```

`activation.json` 记录：

- 计划/输入/source manifest/identity/review manifest 摘要；
- 状态：`prepared` → `backedUp` → `applying` → `committed`，异常时为 `rolledBack`/`failed`；
- 每个目标文件的 before/after SHA-256、字节数、是否存在、备份文件名。

写入顺序：

1. 生成并持久化 `prepared` journal（包含计划写入集）；
2. 备份所有 `existedBefore` 的目标文件，文件 `0400`，目录仅 owner 可访问；
3. 持久化 `backedUp`，再持久化 `applying`；
4. 逐个原子写入目标 store；
5. 重新读取并校验每个 after SHA-256；
6. 写入 `committed`。

失败处理：

- 写目标过程中失败，自动按 journal 恢复备份；恢复成功标记 `rolledBack`；
- 自动恢复失败标记 `failed`，保留 journal/backup，`rollback-review` 可再次尝试；
- `prepared`/`backedUp` 崩溃没有写过目标，下一次 `activate-review --apply` 会归档旧 attempt 后重新开始；
- `applying`/`failed` 必须先 `rollback-review --apply`，不会盲目覆盖；
- `committed` 已激活，必须先回滚才能再次激活。

`rollback-review` 先对所有目标文件做 preflight：

- 当前字节等于 before：跳过；
- 当前字节等于 after：恢复 before；
- 其他情况：拒绝，说明文件在激活后被改动，保留现场。

因此回滚不会覆盖 App 或用户后来写入的无关修改。

## 9. 明确不做

- 不读取或迁移 v1 identity/trusted peers 到 v2 pin；
- 不修改 TCC、Keychain、登录项、helper、HAL/VAD 或系统权限；
- 不创建或启用 Shortcuts 绑定；
- 不启用 workflow definition、automation rule、hot-key binding；
- 不导入 remote grant；
- 不删除或清理无关 definition、rule、hot-key、grant、mouse profile、preference；
- 不自动启动 v2 App，也不调用运行中 App 的 store API；
- 没有 App/安装器入口，激活只能由 CLI 显式执行。

## 10. 静态验证

```sh
swift build --package-path native/macos \
  --product deskfuse-migration \
  --scratch-path /tmp/deskfuse-review-activation-build1
```

结果：干净 scratch 下 `Build complete!`。新增 Core/CLI 代码没有 `error:` 或 `warning:`，只有 `COpus/vendor/src/opus_decoder.c` 既有的未优化构建 pragma warning。没有运行二进制、测试、CLI、真实 store 或 App。
