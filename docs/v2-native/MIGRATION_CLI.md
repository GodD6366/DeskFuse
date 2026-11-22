# DeskFuse v1 → v2 离线迁移 CLI（实现说明）

- **状态**：CLI、计划持久化与真实转换接线已实现；未接入 App、安装器或发布流程（2026-11-22）。
- **范围**：`native/macos/DeskFuseMigrationTool/**`、`DeskFuseCore/Migration/NativeMigrationConfiguration.swift`、`DeskFuseCore/Migration/NativeMigrationPlanBundle.swift`、`native/macos/Package.swift` 的本工具 product/target，以及本文档。
- **验证**：只执行 Swift 编译。没有运行测试、PoC、App 或 CLI，没有读取迁移生产数据，没有停止服务、修改权限或发布。

## 1. 结论

`deskfuse-migration` 现在是可调用的离线迁移工具：

- `plan` 读取显式配置，真实执行 v1 settings JSON 转换和 v1 历史库/Blob 读取转换，输出固定指纹的计划；默认不写 target，不访问默认用户路径。
- `status` 只读计划 bundle 和事务 journal；它不加载转换对象，也不要求 v1 source 仍然存在。
- `run` 不带 `--apply` 只做只读预检；带 `--apply --v1-stopped` 才修改隔离 target。
- `resume` 从持久计划 bundle 加载已转换字节，不会重新读取或重新转换可能变化的 v1 源。
- `rollback` 只撤回本事务 journal 记录或可证明由本事务发布的输出。
- 备份、摘要校验、v1 实例锁由现有 `MigrationTransaction` 贯穿整个提交过程。
- 计划对象、历史数据库和 Blob 不再整体读入 `Data`：转换输出、bundle 保存/加载、预检、暂存和指纹计算都通过私有 `O_NOFOLLOW` 文件描述符按 1 MiB 缓冲流式读取/复制，内存占用与对象大小无关。

没有默认 `~/Library/Application Support/DeskFuse` 发现，没有生产路径猜测，没有停止 App，没有安装、替换或发布。

## 2. 构建与调用

```sh
cd /Users/godd/workspace/DeskFuse
swift build --package-path native/macos --product deskfuse-migration
```

二进制位置由 SwiftPM 决定，通常是：

```sh
native/macos/.build/debug/deskfuse-migration
```

也可以在 `swift build` 时指定 `--scratch-path`，二进制在对应 scratch 的 `debug/` 下。

命令：

```sh
deskfuse-migration plan \
  --config /absolute/migration.json \
  --out /absolute/migration-plan

deskfuse-migration status --plan /absolute/migration-plan

deskfuse-migration run --plan /absolute/migration-plan
deskfuse-migration run --plan /absolute/migration-plan --apply --v1-stopped

deskfuse-migration resume --plan /absolute/migration-plan --apply --v1-stopped
deskfuse-migration rollback --plan /absolute/migration-plan --apply --v1-stopped
```

所有路径参数必须是绝对路径。`--json` 输出机器可读报告。退出码：

| 退出码 | 含义 |
|---|---|
| `0` | 成功，或只读预检成功 |
| `2` | 命令行/配置错误 |
| `3` | 迁移安全或校验失败 |
| `1` | 未分类错误 |

`plan` 不接受 `--apply`。`run`/`resume`/`rollback` 的 `--apply` 必须同时带 `--v1-stopped`；工具不会替你判断 App 是否已退出。
只有带 `--out` 的 `plan` 会生成可被 `status`/`run`/`resume`/`rollback` 使用的持久 bundle；不带 `--out` 的 `plan` 只打印报告，不会留下计划文件。

## 3. 配置 JSON

示例（所有根路径必须由调用者显式提供）：

```json
{
  "schema": 1,
  "transactionID": "review-2026-11-22",
  "roots": {
    "workspace": "/Users/me/DeskFuseMigration/workspace",
    "source": "/Users/me/DeskFuseMigration/v1",
    "staging": "/Users/me/DeskFuseMigration/staging",
    "target": "/Users/me/DeskFuseMigration/v2"
  },
  "v1InstanceLock": "/Users/me/DeskFuseMigration/v1/instance.lock",
  "identity": {
    "localDeviceID": "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef",
    "legacyLocalDeviceID": "fedcba9876543210fedcba9876543210fedcba9876543210fedcba9876543210",
    "peers": {
      "fedcba9876543210fedcba9876543210fedcba9876543210fedcba9876543210":
        "abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789"
    },
    "screenLayouts": [
      {
        "legacyDeviceID": "fedcba9876543210fedcba9876543210fedcba9876543210fedcba9876543210",
        "localDisplayID": "1",
        "remoteDisplayID": "2"
      }
    ]
  },
  "settings": {
    "export": "settings-export.json"
  },
  "history": {
    "database": "state.sqlite3",
    "blobs": "blobs",
    "expectedDatabaseSHA256": "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
  },
  "artifacts": [
    {
      "id": "identity",
      "path": "identity.key",
      "kind": "file",
      "role": "legacyIdentity"
    },
    {
      "id": "trusted",
      "path": "trusted-peers.json",
      "kind": "file",
      "role": "trustedPeers"
    }
  ],
  "freeSpaceReserveBytes": 67108864
}
```

约束：

- `roots.source`、`roots.workspace`、`roots.staging`、`roots.target` 两两不重叠，且都必须在显式位置。
- `roots.staging` 与 `roots.target` 必须在同一卷；发布使用 `RENAME_EXCL`。
- 已存在的 `workspace`/`staging`/`target` 必须是当前用户拥有的私有目录（`0700`）。
- `v1InstanceLock` 必须是当前用户拥有的私有普通文件；`plan` 从一开始就持有它的 `flock`，`run`/`resume`/`rollback` 由事务继续持有。
- `identity.localDeviceID` 是新 v2 P-256 SPKI SHA-256 指纹（64 位十六进制），不是 v1 Ed25519 公钥。
- `identity.peers` 只接受显式选择的新 v2 peer 指纹；工具不会把 v1 TrustedPeer 自动升级成 v2 pin。
- 历史转换的临时材料放在系统临时目录下新建的 `0700` 目录里，计划 bundle 写入后删除；不使用 `~/Library` 或任何默认生产数据目录。

## 4. settings 输入

`settings.export` 是相对 `roots.source` 的路径，或位于该根下的绝对路径。它不会访问默认用户目录。
它必须是独立文件；工具不会把 SQLite 设置行写回 v1 source，也不会把 `state.sqlite3` 同时当作 settings 导出和历史库。

支持三种形态：

1. `sqlite3 -json` 直接导出的行数组（v1 `settings` 表的 `key`/`value`）：

```sh
sqlite3 -json /absolute/v1/state.sqlite3 \
  "select key, value from settings where key in (
     'file_transfer_policy_v1',
     'workflows_v2',
     'workflows_v1',
     'image_workflows_v1',
     'workflow_catalog_v2',
     'mouse_settings_v1',
     'input_sharing_v1',
     'input_sharing_scenes_v1',
     'clipboard_enabled',
     'debug_logging',
     'session_policy_v1'
   )" > /absolute/v1/settings-export.json
```

2. 平铺对象 `{ "key": "value", ... }`。

3. 显式声明每条记录的 artifact：

```json
{
  "schema": 1,
  "entries": [
    {
      "key": "file_transfer_policy_v1",
      "artifact": "fileTransferSettings",
      "value": "{\"enabled\":true,\"small_file_prefetch_enabled\":true,\"small_file_threshold_bytes\":1048576,\"cache_max_bytes\":1073741824,\"download_directory\":\"/Users/me/Downloads\"}"
    }
  ]
}
```

已知 key 自动映射：

| v1 settings key | artifact |
|---|---|
| `file_transfer_policy_v1` | `fileTransferSettings` |
| `workflows_v2` / `image_workflows_v1` / `workflows_v1` | `workflows`（同时固定 `workflowSource`） |
| `workflow_catalog_v2` | `workflowCatalog` |
| `mouse_settings_v1` | `mouseSettings` |
| `input_sharing_v1` | `inputSharingSettings` |
| `input_sharing_scenes_v1` | `inputSharingScenes` |
| `clipboard_enabled` / `debug_logging` | `clipboardSettings` |
| `session_policy_v1` | `sessionPolicy` |

同一份导出里只能有一个 v1 工作流 key，因为 v1 只读取优先级最高的那一个；工具会直接拒绝多个 key，不会猜。

`cl_meta.settings` 不是 `settings` 表的行。需要单独导出成文件，并用 `artifacts` 声明：

```json
{
  "id": "clipboard-library",
  "path": "clipboard-settings.json",
  "kind": "file",
  "role": "clipboardLibrarySettings",
  "artifact": "clipboardLibrarySettings"
}
```

## 5. 真实转换接线

`plan` 只做读取与转换，不写 target：

| 输入 | 实际处理 |
|---|---|
| settings export | 逐条调用 `LegacyConfigConverter`，真实解析 v1 JSON、校验字段/类型/枚举；文件传输配额写入 `NativePreferences` 数据，工作流/规则/目录、鼠标、输入共享、剪贴板库设置调用各自转换器 |
| history | `LegacyHistoryConverter` 真实读取 v1 SQLite、bincode 快照与 Blob，生成 v2 `History/history.sqlite`、外部 Blob、历史报告和 sidecar |
| identity / trusted peers | 只做备份项；v1 Ed25519 身份和旧协议信任不进入 v2 pin |
| 其他声明 artifact | 有 `artifact` 的走同一纯转换；没有转换的作为 `backupOnly` 保留 |

输出策略：

- **settings/工作流/鼠标/输入共享** 的输出全部放在 `migration/settings/**` 或 `migration/artifacts/**`，并标记为 `stagedForUserReview`。即使某条转换原本可以直接写入 `Settings/preferences.json`，CLI 也只发布审核文档，不激活。
- **历史** 输出是 `History/history.sqlite`、`History/blobs/<sha256>`、`migration/legacy-history-report.json` 和 sidecar；只有转换完整时才标记 `readyForV2`，部分/阻断时整项留在 `migration/` 审核。
- **身份/信任** 没有任何转换输出，只在受保护备份中。
- 每条计划项都有 `issues`；未知字段、类型错误、超范围值会直接报错，不会静默丢弃。

## 6. 计划 bundle 与指纹

`plan --out <directory>` 生成：

```
<directory>/
  plan.json
  report.json
  configuration.json
  objects/<sha256>.bin
```

- `plan.json` 保存 manifest、每个输出的相对路径/权限/内容摘要，以及事务 ID、四个根目录、v1 lock、预留空间。
- `objects/` 保存真实转换后的字节；历史数据库和 Blob 也在这里，所以 `resume` 不需要再读 v1 源。对象按 `<sha256>.bin` 命名，`plan.json` 绑定每个对象的 byte count 与 SHA-256。
- `load` 逐对象流式重算大小和 SHA-256 后才构造计划；任何对象被替换、截断或改名都会在构造 `MigrationPlan` 前拒绝。构造出的计划只保留私有文件描述符（URL + 摘要 + 大小），不保留对象内容。
- `report.json` 是人工审核报告，包含每条 artifact 的 disposition、activation、输出摘要和 issues。
- `configuration.json` 是原始配置副本，用于复算输入指纹。

两个指纹：

1. `planFingerprint`：现有 `MigrationPlan.fingerprint`，覆盖 manifest（源路径、期望字节数、期望 SHA-256）和所有计划项/输出数据摘要。
2. `inputFingerprint`：额外覆盖事务 ID、四个解析后的根目录、配置 SHA-256、v2 身份摘要、转换报告摘要、v1 lock 和预留空间。

计划 bundle 不允许被不同输入覆盖：已存在 `plan.json` 时，只有 `inputFingerprint` 相同才允许重写。bundle 不能放在 source/staging/target 内，也不能与 `<workspace>/<transactionID>` 重叠。

事务 journal header 固定 `planFingerprint`、`sourceManifestDigest` 和四个根目录。`run`/`resume`/`rollback` 会从 bundle 对象重新计算 `planFingerprint`；`status` 只验证 bundle 文档、`inputFingerprint` 和 journal header。任何对象字节、计划项、目录或身份不一致都会拒绝继续。

## 7. 事务与安全不变量

这些仍由现有 `MigrationTransaction` 保证：

1. `plan` 阶段持有 v1 实例锁，事务 `run`/`resume`/`rollback` 再次从预检前持有到结束。
2. 源清单中每个 artifact 都有固定字节数和 SHA-256；`run`/`resume` 预检重新计算，源变化直接失败。
3. 受保护备份先于发布创建（目录 `0500`、文件 `0400`），发布前再次校验备份摘要，提交后保留。
4. staging 只从已校验的受保护备份复制，不第二次打开 v1 源。
5. 发布使用同卷 `RENAME_EXCL`，不覆盖已有目标；发布前后都校验摘要。
6. `resume` 从 journal 的持久阶段继续，不重新转换；`rollback` 只删除 journal 记录或可证明匹配备份/计划摘要的输出。
7. 目录输出撤回先移动到 staging 下的隔离区，避免半删目录留在发布路径。
8. 工作流规则/热键转换默认非激活；CLI 不会调用任何激活 API。
9. `convertedData`/`convertedFile` 在计划指纹中都绑定同一 `data:<sha256>` 语义；大对象使用 `convertedFile`，转换器先流式算出摘要再登记，不会为了取摘要而整体物化。
10. `--config`、settings export 和 plan bundle 的 `configuration.json`/`report.json` 都先按 FD 限长读取（分别为 16 MiB、64 MiB、16 MiB、128 MiB），再解码；不存在 `Data(contentsOf:)` 后再检查上限的路径。

## 8. 尚未接线

- 没有 App/安装器入口，没有启动时自动迁移，没有“一键替换”.
- 没有默认用户目录发现，没有读取生产 `~/Library/Application Support/DeskFuse`.
- 没有停止 v1、停止 helper/HAL/VAD、修改 TCC/Keychain/登录项或恢复顺序。
- 没有把审核文档自动合并进运行中的 v2 `NativePreferences`，也没有自动激活工作流规则。
- 没有 SQLite settings 表的通用读取器；settings 必须由调用者显式导出成 JSON。历史库仍按现有读取器直接读取。
- 没有 DMG/发布/Homebrew cask 改动。
- 没有在真实 APFS 卷上验证强杀后的 `RENAME_EXCL` 恢复、跨进程竞争或断电持久性；这些需要实机验收。

## 9. 编译证据

共享工作区中其他 Agent 的未跟踪 `InputLayout/**` 会让整包编译在无关类型上失败。本次用 `HEAD` 快照叠加本批文件验证，不包含并行 Agent 的 `InputLayout/**`、`Transport/ControlMessage.swift` 等未提交改动：

```sh
swift build \
  --package-path /tmp/deskfuse-migration-cli-src-<snapshot>/native/macos \
  --scratch-path /tmp/deskfuse-migration-cli-build10
```

结果：`Build complete!`。本次新增代码没有 `error:` 或 `warning:`；完整构建只有 `COpus/vendor/src/opus_decoder.c` 既有的“未优化构建”pragma warning。同一快照也单独构建了：

```sh
swift build --package-path ... --product deskfuse-migration
```

结果：构建成功。没有运行二进制、测试、PoC 或 App。
