# v1 → v2 离线迁移事务基础（实现说明）

- **状态**：工具代码已实现，尚未接入 App、安装器或发布流程（2026-11-22）。
- **范围**：`native/macos/DeskFuseCore/Migration/**` 与本文档。
- **验证**：仅执行 Swift 编译；未运行测试、PoC 或 App，未读取任何迁移生产数据。

## 1. 这一阶段交付了什么

| 能力 | 实现 |
|---|---|
| 离线迁移计划 | `MigrationPlan`、`MigrationPlanBuilder`，计划本身不触碰文件系统 |
| 显式源清单 | `MigrationSourceManifest`、`MigrationSourceEntry`，所有路径由调用者传入 |
| 空间与来源预检 | `MigrationPrecheck`，元数据、可选固定哈希、SQLite sidecar、目标空目录、磁盘余量 |
| 受保护备份 | `MigrationBackup`，`0500` 目录、`0400` 文件、独立 manifest |
| 哈希校验 | `MigrationHash`、`MigrationTree.digest`，文件 SHA-256 与“内容 + 相对结构”的确定性目录树摘要 |
| 事务日志 | `MigrationJournal`，逐条 `fsync` 的 JSONL，含 header、阶段和已发布输出 |
| 暂存输出 | `MigrationStaging`，先写入 staging，再以 `RENAME_EXCL` 发布 |
| 串行租约 | `MigrationLease`，事务锁覆盖 `run`/`resume`/`rollback`，v1 实例锁从预检前持有到提交结束 |
| 恢复 | `MigrationTransaction.resume()`，从最后持久阶段继续 |
| 撤回 | `MigrationTransaction.rollback()`，删除日志记录或可证明已发布但未记录的输出；哈希不匹配时停止 |
| 纯配置转换 | `LegacyConfigConverter`，仅处理本仓库可确认的 v1 schema |

没有默认用户目录、没有生产数据自动发现、没有服务停止/App 替换/设置写入。

## 2. 文件边界

| 文件 | 作用 |
|---|---|
| `MigrationSupport.swift` | 错误、ID、相对路径、摘要、POSIX 校验、私有目录创建 |
| `MigrationPaths.swift` | 四个显式根目录、重叠/符号链接/同卷校验 |
| `MigrationTree.swift` | 目录树扫描、复制、摘要、权限收紧 |
| `MigrationPlan.swift` | 源清单、计划、转换问题、计划指纹与角色守卫 |
| `MigrationJournal.swift` | header、JSONL 日志、尾部损坏修复、快照 |
| `MigrationPrecheck.swift` | 离线预检报告 |
| `MigrationBackup.swift` | 受保护备份及再校验 |
| `MigrationStaging.swift` | 暂存输出及再校验 |
| `MigrationLease.swift` | 事务串行锁与 v1 quiescence `flock` 生命周期 |
| `MigrationTransaction.swift` | 事务编排、提交、恢复、撤回 |
| `LegacyConfigConversion.swift` | v1 JSON 严格解析与可确认的纯转换 |

## 3. 已核对的 v1 数据形态

这些事实来自 v1 源码，仅用于工具识别；工具不会自行拼出这些路径。

- v1 macOS 状态库：`~/Library/Application Support/DeskFuse/state.sqlite3`（`crates/deskfuse-store/src/lib.rs`）。迁移工具不解析这个默认路径，调用者必须显式传入库文件和需要一并备份的 `-wal`/`-shm`。
- `settings` 表中的文件传输策略键：`file_transfer_policy_v1`，值是 `FileTransferSettings` JSON，字段为 `enabled`、`small_file_prefetch_enabled`、`small_file_threshold_bytes`、`cache_max_bytes`、`download_directory`（`crates/deskfuse-core/src/file_transfer.rs`）。
- 工作流定义键：`workflows_v2`、`image_workflows_v1`、`workflows_v1`，值是 `Workflow[]` JSON（`crates/deskfuse-core/src/workflow.rs`）。规则结构是 `WorkflowRule`，含 `sender_id`/`target_id`/`workflow_id`/`position`。
- 工作流目录键：`workflow_catalog_v2`（读写同键）。v2 `WorkflowCatalog` 的 revision/tombstone/conflict 语义正在并行实现，本阶段不绑定；v1 文档只保留、不重解释。
- 鼠标文档键：`mouse_settings_v1`，支持 v1 的 `Settings`（`enabled`、`bindings`）以及引擎文档包装（`version`、`platform`、`revision`、`settings`）。
- 输入共享键：读写均为 `input_sharing_v1`，值含 `layout_profiles`、`placements`、`attachment` 等。v1 布局是拓扑相关数据，没有确认的 v2 `PeerScreenLayout` 等价映射。
- 其他 settings 键：`clipboard_enabled`/`debug_logging`（v1 `Settings`）与 `session_policy_v1`（Windows session-gate policy）没有确认的 v2 持久化映射；应显式列入清单并按备份/未支持处理，不能静默忽略。
- 身份：v1 `identity.key` 是 32 字节 Ed25519 私钥（`crates/deskfuse-identity/src/file.rs`）。它不是 v2 P-256 pin。
- v2 已有偏好模型：`NativePreferences`（`native/macos/DeskFuseCore/Settings/NativePreferences.swift`），文件位置是调用者数据根下的 `Settings/preferences.json`。

## 4. 转换矩阵

| v1 对象 | 处理 | 原因 |
|---|---|---|
| 文件传输策略 | 仅当 `cache_max_bytes` 落在 v2 `16 MiB...8 GiB` 配额范围时，写入完整 `Settings/preferences.json` 的 `transferPayloadBytes` | 同属传输缓存配额；不做 clamp，超范围直接报错 |
| 其他文件传输字段 | `unsupported` 问题条目 | v2 不持久化权限开关、预取阈值或下载目录 |
| 工作流定义 | `migration/v1-workflows.json` 非激活封套 | v2 `WorkflowDefinition` 正在并行实现，但没有 v1 workflow-level shortcut 字段；直接转换会丢功能 |
| 工作流规则 | `migration/v1-workflow-rules.json`，`activated: false` | 规则迁入默认不执行；必须人工确认并使用新身份重新识别设备 |
| 鼠标设置 | `migration/v1-mouse-settings.json` 非激活封套 | v2 尚无等价的本地鼠标映射持久化模型 |
| v1 身份 / TrustedPeer | 只进受保护备份，无输出 | 旧协议信任不能直接当 v2 P-256 pin；必须生成 v2 身份并重新配对 |
| 输入共享布局 | 只进备份，报告原因 | 拓扑相关，无法可靠映射到单侧 `PeerScreenLayout` |
| 工作流目录 | 只进备份，报告原因 | v2 catalog revision/tombstone/conflict 语义未在本阶段绑定；不重解释 v1 文档 |
| 剪贴板库设置 | 只进备份，报告原因 | 保留天数/排除应用没有确认的 v2 偏好映射 |
| 剪贴板开关 / 调试日志 | 只进备份，报告原因 | v2 不持久化这两个 v1 开关 |
| Windows session policy | 只进备份，报告原因 | 没有确认的 macOS v2 等价策略 |
| 未识别对象 | 只进备份，报告原因 | 不猜测历史格式 |

转换函数对未知字段、缺失字段、错误类型、未知枚举值直接报错，不会忽略后继续。

`.sqliteDatabase` 的计划项只支持受保护备份或**不透明字节复制**；工具不转换 SQLite schema。不要把 v1 `state.sqlite3` 直接 `copyToV2` 到 v2 活动库；历史库/Blob 迁移需要单独的 schema 转换器。

## 5. 事务与安全不变量

1. **四个根目录显式传入**：`workspaceRoot`、`sourceRoot`、`targetRoot`、`stagingRoot`。没有默认值。
2. **根目录两两不重叠**：源、工作区、暂存、目标任意方向互相包含都拒绝；源目录不会被写入。
3. **源根不是符号链接**；源树内任意符号链接、设备节点、硬链接、组/其他可写对象都拒绝。
4. **暂存与目标必须同卷**；提交使用 `renameatx_np(..., RENAME_EXCL)`，不会覆盖已有目标文件。
5. **目标必须为空或不存在**才允许首次提交；恢复提交时只接受计划输出及其祖先目录，其他条目直接报错。
6. **备份先于发布**：备份目录 `0500`、文件 `0400`，发布前再次校验备份摘要；备份在提交后保留。
7. **暂存必须与受保护备份同字节**：每个 `sourceObject` 直接从已校验的 backup 对象目录描述符复制，不再第二次读取 v1 源；复制后仍与 backup manifest 摘要比较。`verify` 再从 backup 和 plan 重新计算期望摘要，不把 staged manifest 自报的 `digest` 当作信任来源。`convertedData` 直接对计划中的 `Data` 计算 SHA-256 与字节数。
8. **发布前后都校验哈希**：暂存对象移动前重算摘要；发布后重算目标摘要；日志记录目标摘要。目录摘要不包含权限位，权限由 `O_NOFOLLOW` 私有打开检查和 manifest 中的 `finalMode` 单独验证。
9. **提交前崩溃**：重新暂存；**提交中崩溃**：目标已存在、staging 对象已消失且摘要等于 backup/计划期望值时认领为已发布，不重新复制。staging 对象仍在时认为目标不是本事务发布，报 `outputExists`。
10. **撤回只删自己的输出**：按日志逆序，删除前用 backup/计划期望摘要重算；任何不匹配都停止并报错，不删除用户改动。目录输出先 `RENAME_EXCL` 移到 staging 根下的 `withdrawn-<outputID>` 隔离区，再递归删除，因此撤回中途崩溃不会在发布路径留下半删目录；下次撤回会清理残留隔离区。若崩溃发生在 `RENAME_EXCL` 成功之后、`outputPublished` 持久化之前，只有“staging 对象已消失、目标摘要等于 backup/计划期望值”时才把该目标当作未记录发布撤回；否则报错保留目标。
11. **日志只丢弃未确认的尾行**：没有终止换行的最后一条记录一律忽略并在下次追加前截断，即使 JSON 恰好完整；完整但损坏的记录是硬错误；不重写历史。
12. **规则不自动执行**：工作流/规则输出只能位于 `migration/` 且标记为非激活；计划校验会拒绝把 v1 工作流复制到活动位置。
13. **身份不升级为 pin**：`legacyIdentity`/`trustedPeers` 的计划项只能是 `backupOnly`，转换结果无输出。
14. **源条目路径结构不变**：预检和备份共用同一套校验，比较 `realpath(entry)` 与“源根 canonical 路径 + 原相对路径”；源树内任意祖先符号链接都会拒绝，不只检查最后一级。暂存只读取受保护 backup，因此不会再打开 v1 源路径。
15. **恢复清单不能绕过初始化器**：`MigrationBackupEntry`、`MigrationStagedOutput`、`MigrationBackupManifest`、`MigrationStagedManifest`、`MigrationPublishedOutput` 和 journal header 都使用自定义 `init(from:)`，重新执行 `objectName`、`kind`、`finalMode`、路径、事务 ID 和总字节数校验。恢复只通过已打开目录描述符访问 `payload`/`tree`，不拼接清单中的任意对象名。
16. **租约覆盖整个事务**：`run`、`resume`、`rollback` 先取得 `<transaction>/transaction.lock` 的独占 `flock`，再取得调用方显式提供的 v1 实例锁；预检不会释放它们，锁一直持有到提交、恢复或撤回结束。`resume` 进入撤回路径时会先释放再重新取得租约，避免同一进程自锁。
17. **SQLite sidecar 一致性**：`-wal`/`-shm` 存在时必须显式列入源清单；若数据库被复制到 v2，sidecar 也必须复制到相邻的 `<db>-wal`/`<db>-shm`，否则预检失败。
18. **私有目录与持久化边界**：新建私有根逐组件 `mkdirat(O_NOFOLLOW)` 并 `fsync` 父目录；最近存在祖先必须是当前用户拥有且不允许组/其他写。源条目从 canonical 源根开始逐级 `openat(O_NOFOLLOW)`，不按 URL 第二次穿越祖先。发布 rename 后同时 `fsync` 目标父目录和 staging 对象目录，文件和目录权限变更后再 `fsync`；目录树递归完成时同步每个目录。

事务目录还会持久保存 `manifest.json`（源清单规范 JSON）；恢复时与计划重新计算的摘要不一致会直接拒绝。
`resume()`/`rollback()` 必须由调用者用同一份计划与同一组根目录重建 `MigrationTransaction`；header 中的计划指纹和路径不一致会拒绝继续。
目录条目的 `expectedSHA256` 使用工具同款的 v2 树摘要（内容 + 相对结构，不含权限位）。

## 6. 调用方式（示意，未执行）

```swift
let paths = try MigrationPaths(
    workspaceRoot: workspace,      // 调用者显式选择
    sourceRoot: v1DataRoot,       // 调用者显式选择
    targetRoot: v2DataRoot,       // 调用者显式选择
    stagingRoot: staging          // 必须与 target 同卷
)

let manifest = try MigrationSourceManifest(entries: [
    try MigrationSourceEntry(
        id: try MigrationArtifactID("state"),
        sourceURL: stateSQLite,
        kind: .sqliteDatabase,
        role: .clipboardHistory
    ),
    // state.sqlite3-wal / -shm 若存在，也必须作为条目显式列出。
])

var builder = MigrationPlanBuilder(manifest: manifest)
// v1 SQLite 只做受保护快照；不要把它直接 copyToV2 成 v2 活动库。
try builder.backupOnly(
    try MigrationArtifactID("state"),
    reason: "opaque v1 SQLite snapshot; schema conversion is a separate step"
)
let plan = try builder.build()

let transaction = MigrationTransaction(
    paths: paths,
    plan: plan,
    transactionID: .random(),
    options: MigrationPrecheckOptions(
        sourceIsQuiescent: true,
        quiescenceLockURL: v1InstanceLock // 调用方显式选择；事务全程持有 flock
    )
)
let result = try transaction.run()
```

`MigrationBackup.create` 需要同时传入原始 `sourceRoot` 与 `paths.resolvedSourceRoot`，以便
逐条证明源条目仍在源根内且没有祖先符号链接。`MigrationStaging.create` 只接收 backup
manifest 和 `paths.backupRoot(transactionID)`，从 backup 的描述符复制对象；事务调用内部
已经这样传递。直接调用底层 backup copy API 时必须自行完成同样的边界校验。

配置文本转换走 `LegacyConfigConverter`，输入是调用者从显式库/文件中读出的 `Data`，输出是 `MigrationConversionResult`；本阶段没有把 SQLite 读取器和它自动接起来。

## 7. 尚未接入

- 没有 v1 SQLite 读取器，也没有默认路径发现；调用者需要显式导出 `settings` 行、工作流 JSON、身份文件和数据库 sidecar。
- 没有历史库/Blob/收藏的 SQLite 结构转换。它们可以按不透明对象备份/复制，但 schema 级迁移仍需单独实现。
- 没有把 v1 工作流/规则/目录映射到并行开发中的 v2 `WorkflowDefinition`/`WorkflowCatalog`；缺少 v1 workflow-level shortcut 的对应字段，必须先确认目标 schema 才能做无损转换。
- 没有 Keychain、TCC、登录项、输入 helper、HAL/VAD 的停止、替换、恢复顺序。
- 没有 App 替换、安装器 UI、升级提示、降级入口或发布脚本改动。
- 没有把 `Settings/preferences.json` 自动写入运行中的 v2；必须在 v2 首次打开数据根之前由安装器/启动器执行。
- 没有“把备份自动写回源目录”的 restore API；降级恢复必须由显式外部流程选择目标目录，避免覆盖仍被 v1 使用的源数据。
- 没有执行任何迁移生产数据、停服务、改设置、改身份/数据库或发布。

## 8. 编译验证

最终执行（在 HEAD 快照中加入当前 `Migration/**`，不包含工作区里并行 Agent 的未提交文件）：

```sh
swift build --package-path native/macos \
  --scratch-path /tmp/deskfuse-migration-build --target DeskFuseCore
```

最终复核结果：`exit=0`、`Build complete`，日志中没有 `error:` 或 `warning:`。

随后执行了完整 native 包构建（不加 `--target`）：

```sh
swift build --package-path native/macos --scratch-path /tmp/deskfuse-migration-build-final4
```

最终复核结果同样为 `exit=0`、`Build complete`，说明新增公开 API 没有破坏 `DeskFuseApp`、`DeskFuseAppSupport`、OCR 或其余 native target。

编译使用 `git archive HEAD` 快照（含已提交 `7d6b180` 的 HIDPP 文件）叠加
`native/macos/DeskFuseCore/Migration/**`；共享工作区中其他 Agent 的未提交
`Workflow/*`、`Audio/*` 文件没有进入这次编译，也没有被修改。

静态检查、编译和 typecheck 不能替代崩溃恢复验证。以下仍未验证：真实
`RENAME_EXCL` 后强杀的回滚、目录隔离区在中断后的清理、v1 进程实际持锁时的 `resume`、断电后的目录持久性、以及
`MigrationStaging`/`MigrationBackup` 在真实 APFS 卷上的跨进程竞争。没有运行测试、PoC
或 App，没有读取迁移生产数据。
