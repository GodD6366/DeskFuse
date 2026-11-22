# v1 工作流、原生设置与鼠标映射转换（原生实现说明）

- **状态**：转换器已实现并通过 Swift 编译；未接入 App、安装器或发布流程（2026-11-22）。
- **范围**：`native/macos/DeskFuseCore/Migration/LegacyWorkflow*.swift`、`LegacySettings*.swift`、`LegacyMouse*.swift`、`LegacyConfigConversion.swift` 与本文档。
- **替代关系**：本文替代 `MIGRATION_IMPLEMENTATION.md` 中“工作流 / 规则 / 鼠标 / 输入共享只保存 v1 封套”的描述；事务、备份、日志、预检、历史库相关合同不变。
- **验证边界**：仅执行 Swift 编译与静态检查。没有运行测试、PoC、App，没有读取迁移生产数据，没有修改权限、Divert、输入注入或用户配置。

## 1. 结论与边界

- v1 的 `workflows_v1`、`image_workflows_v1`、`workflows_v2`、`workflow_catalog_v2` 工作流目录、`WorkflowRule[]`、鼠标映射与输入共享布局现在会转成 **实际 v2 模型**，而不是把原 JSON 装进封套。
- 输出始终是 `migration/` 下的非激活审核文档；没有任何规则、热键或鼠标映射会自动执行或启用。
- 系统 Shortcuts 的 v1 原生 identifier 只作为证据写入 sidecar，绝不写入 v2 绑定表；需要用户显式选择本机 identifier。
- v1 身份与 TrustedPeer 不转成 v2 pin；规则里的 v1 `sender_id` 也不能转成自动授权，必须在激活时显式映射到新配对的 v2 peer。
- 不能无损表达的值进入 `blocked` / `unsupported`，同时保留在受保护备份；不会 clamp、猜测或静默丢弃。

## 2. v1 事实来源（本仓库已核对）

| 对象 | v1 位置 / 结构 |
|---|---|
| 工作流行 | `settings` 键 `workflows_v2`、`image_workflows_v1`、`workflows_v1`，值为 `Workflow[]`（`crates/deskfuse-core/src/workflow.rs`） |
| 行读取优先级 | `workflows_v2` → `image_workflows_v1` → `workflows_v1`；仅第一个存在的键被读取 |
| 旧行升级 | 非 `workflows_v2` 来源且 `version == 1` 时：`version = 2`、`input_type = Image`、`SystemShortcut` 步骤 `shortcut_output = Image` |
| 工作流目录 | `settings` 键 `workflow_catalog_v2`；`{local_device_id, counter, records, conflicts, bindings}`（`crates/deskfuse-engine/src/workflow_catalog.rs`） |
| 目录记录 | `{key, revision:{counter,author}, clock:{device:counter}, definition}`；`definition` 为 `null` 表示 tombstone |
| 目录定义 | `{"kind":"Workflow","value":{...}}` 或 `{"kind":"Rule","value":{...}}` |
| 同步快捷指令 | 目录中的 `SystemShortcut.shortcut_id` 是 `deskfuse-workflow-step:<sha256>` 逻辑标识；本机 identifier 只在 `bindings` |
| 共享规则 | `WorkflowRule {id, enabled, sender_id, target_id, content_type, workflow_id, position}` |
| 鼠标映射 | `settings` 键 `mouse_settings_v1`；裸 `{enabled, bindings}` 或 `{version:1, platform:"macos", revision, settings}` |
| 输入共享 | `settings` 键 `input_sharing_v1`；`InputSharingSettings`（含 `layout_profiles`、`placements`、`attachment` 等） |
| 输入共享场景 | `settings` 键 `input_sharing_scenes_v1`；包含激活/信任/拓扑状态 |
| 剪贴板库设置 | 剪贴板库 `cl_meta.settings`；`{retention_days, excluded_apps, shortcut}` |
| 剪贴板开关 | `settings` 键 `clipboard_enabled`、`debug_logging`；值为纯文本 `true` / `false` |

## 3. 工作流与规则转换

### 3.1 行工作流

`LegacyWorkflowConverter.convertDefinitions(_:source:localDeviceID:legacyLocalDeviceID:)`

| v1 字段 | v2 目标 | 处理 |
|---|---|---|
| `version` | `WorkflowDefinition.version` | 固定为 2；`workflows_v1`/`image_workflows_v1` 且 v1 版本 1 时按 v1 读取器升级为图片流程 |
| `id` | `WorkflowDefinition.id` | 原样保留；重复 id 阻断 |
| `name` | `WorkflowDefinition.name` | 原样保留，由 v2 校验空值与 80 字符上限 |
| `enabled` | `WorkflowDefinition.enabled` | 原样保留 |
| `input_type` | `WorkflowDefinition.inputType` | `Any/Text/Image/Files` 原样映射 |
| `steps[].kind` | `WorkflowStep.kind` | `Compress/Resize/Convert/SystemShortcut/TextReplace/TextTrim/Rename/Zip/Copy/Paste` |
| `steps[].quality` | `WorkflowStep.quality` | 原样 |
| `steps[].target_bytes` | `WorkflowStep.targetBytes` | 原样，v2 校验 1 KiB...128 MiB |
| `steps[].max_edge` | `WorkflowStep.maxEdge` | 原样，v2 校验 1...16384 |
| `steps[].scale_percent` | `WorkflowStep.scalePercent` | 原样，v2 校验 1...100 |
| `steps[].format` | `WorkflowStep.format` | `Png/Jpeg/Webp/Heic` → 小写枚举 |
| `steps[].shortcut_id` | `WorkflowStep.shortcutID` + sidecar | 系统 Shortcuts 步骤生成新的稳定逻辑 id；v1 原生 id 不进入绑定表 |
| `steps[].shortcut_name` | `WorkflowStep.shortcutName` | 原样 |
| `steps[].output_shape` | `WorkflowStep.outputShape` | `FollowSource/Image/File` → `followSource/image/file` |
| `steps[].shortcut_output` | `WorkflowStep.shortcutOutput` | 缺省按 v1 语义为 `Any` |
| `steps[].find/replacement/prefix/suffix` | 同名 v2 字段 | 原样 |
| `shortcut` | `WorkflowAutomationRule(trigger: .hotKey)` + `WorkflowAutomationHotKeyBinding` | v2 工作流没有流程级热键字段；转成**默认禁用**的独立热键规则 |

逻辑快捷指令 id：

- 已是 `deskfuse-workflow-step:<hex>` 的值原样保留。
- v1 行里的原生 identifier 用 `SHA-256(localDeviceID|workflowID|stepIndex|legacyIdentifier)` 生成新逻辑 id，重复转换稳定。
- 原生 identifier 只出现在 `migration/v1-workflow-sidecar.json` 的 `shortcuts[]`，不会被当成 v2 绑定。
- 若热键工作流仍有未绑定的系统快捷指令步骤，`activate(options:)` 在 `enableHotKeys` 时拒绝启用。

### 3.2 工作流目录（revision / vector clock / tombstone / conflict）

`LegacyWorkflowConverter.convertCatalog(_:localDeviceID:legacyLocalDeviceID:)`

| v1 | v2 | 处理 |
|---|---|---|
| `local_device_id` | `WorkflowCatalogDocument.localDeviceID` | 必须替换为新的 v2 P-256 fingerprint；若传入值等于 v1 id 直接拒绝 |
| `counter` | `WorkflowCatalogDocument.counter` | 原样；v2 要求不小于所有 revision |
| `records[].key` | `WorkflowRecord.key` | `workflow:<id>` 原样；`rule:<id>` 不进入目录 |
| `records[].revision` | `WorkflowRecord.revision` | counter/author 原样 |
| `records[].clock` | `WorkflowRecord.clock` | 原样 |
| `records[].definition` | `WorkflowRecord.definition` | `kind/value` 标签改为普通 v2 定义；**不复制 v1 JSON 文本** |
| `definition == null` | `WorkflowRecord` tombstone | 工作流 tombstone 原样保留 |
| `rule:*` 墓碑 | 无 | v2 automation 无 revisioned 墓碑，sidecar + 备份 |
| `conflicts[]` | `WorkflowCatalogDocument.conflicts` | 工作流冲突按 v2 canonical digest 重新标识 |
| `rule:*` 冲突 | 无 | sidecar + 备份 |
| `bindings[]` | `migration/v1-workflow-sidecar.json` | 只作为本机重绑证据，不进入 v2 绑定表 |
| 任意记录损坏 | 无 | 整个目录拒绝转换；不做带洞的部分目录 |

规则记录转换为 `WorkflowAutomationRule`：

| v1 | v2 | 处理 |
|---|---|---|
| `id` | `WorkflowAutomationRule.id` | 与原规则 `rule:<id>` 一致；与热键规则冲突时阻断 |
| `enabled` | `isEnabled` | **一律 `false`**；原值只写入 `ruleCandidates[].legacyEnabled` |
| `sender_id` | 无字段 | 写入 candidate，激活时必须显式映射到 v2 peer；不继承旧信任 |
| `target_id` | 无字段 | 空 = 所有 peer；非空且不等于本机 v1 id 时阻断（无法证明是这台 Mac 的接收规则） |
| `content_type` | `conditions.contentTypes` | `Any` → `[]`（v2 空列表匹配全部具体类型），其余单项映射 |
| `workflow_id` | `actions[0].workflowID` | 原样 |
| `position` | `order` | 原样 |
| 无对应字段 | `cooldownMilliseconds` | v2 默认 1000 ms；v1 没有限流，审核文档标为 note |
| revision / clock | 无 | 规则自身的 revision/clock 不能进入 v2 automation；sidecar 明确记录 |

### 3.3 独立规则数组

`LegacyWorkflowConverter.convertRules(_:legacyLocalDeviceID:)` 处理 `WorkflowRule[]`。规则不依赖目录，但：

- 没有 `legacyLocalDeviceID` 时，`target_id` 非空的规则无法判定接收方，按 unsupported 阻断。
- 所有规则仍默认禁用。

## 4. NativePreferences（屏幕布局）

`LegacySettingsConverter.convertInputSharing(_:legacyLocalDeviceID:peerMappings:choices:)`

| v1 | v2 | 处理 |
|---|---|---|
| `layout_profiles[].device_id` | `NativePreferences.screenLayouts` 的键 | 必须由 `peerMappings` 显式映射到新配对的 `DeviceID`；不自动复用 v1 id |
| `layout_profiles[].attachment.neighbor` | 判定 `PeerScreenLayout.side` | 只有 neighbor 等于本机 v1 device id 时可表达 |
| `layout_profiles[].attachment.side` | `PeerScreenLayout.side` | `Left/Right/Above/Below` 原样 |
| `layout_profiles[].local_topology` | 推断 `localDisplayID` | 解析 v1 topology key；仅当恰好一个本机显示器时自动采用，否则要求显式 `localDisplayID` |
| `layout_profiles[].placements[].display.display_id` | `remoteDisplayID` | 仅当恰好一个远端显示器时自动采用，否则要求显式 `remoteDisplayID` |
| `layout_profiles[].placements[].x/y` | 无 | v2 只存进入边与两端显示器，不存坐标 |
| `layout_profiles[].device_topology` | 无 | 仅用于 v1 选择匹配；不进入 v2 偏好 |
| 同一设备多个 topology | 无歧义才转换 | 布局不同则阻断，必须传 `localTopology` 选择 |
| `feature_enabled/enabled/role/authorized_controller/participants` | 无 | 连接、输入租约与权限必须重新协商，不能从偏好恢复 |
| `shortcuts` | 无 | v2 没有对应的持久化输入共享快捷键 |
| `disabled_corners/corner_size/switch_mode` | 无 | v2 没有对应的角禁用/停留模式配置 |
| `placements`（顶层） | 无 | 属于 v1 多设备拓扑，不能压成单 peer 布局 |
| `input_paths` | 无 | v2 没有持久化 per-peer 输入路径策略 |

显式激活：

```swift
let converted = try LegacySettingsConverter().convertInputSharing(
    data, legacyLocalDeviceID: v1LocalDeviceID,
    peerMappings: [v1PeerID: v2PeerDeviceID],
    choices: [LegacyScreenLayoutChoice(legacyDeviceID: v1PeerID,
                                       localDisplayID: "69733248",
                                       remoteDisplayID: "123456789")]
)
let preferences = try converted.activate(over: currentPreferences,
                                          allowPartial: converted.isPartial)
```

`activate(over:overwriteExisting:)` 默认不覆盖已存在的不同布局；需要先审核并显式传 `overwriteExisting: true`。传入的 base 应已包含文件传输配额等其他 v2 偏好，避免审核模型的默认值回写。

## 5. 剪贴板与场景

| v1 | v2 | 处理 |
|---|---|---|
| 剪贴板库 `retention_days` | 无 | v2 是条数/字节上限，不是按天保留；unsupported |
| 剪贴板库 `excluded_apps` | 无 | v2 没有持久化来源 App 排除表；unsupported |
| 剪贴板库 `shortcut` | 无 | v2 没有剪贴板库快捷键持久化；unsupported |
| `clipboard_enabled` | 无 | v1 同步总开关不等同于 v2 本机历史捕获偏好；unsupported |
| `debug_logging` | 无 | v2 不持久化该开关；unsupported |
| `input_sharing_scenes_v1` | 无 | 场景含激活/信任记录；v2 没有场景模型，重放会重建旧拓扑与授权；unsupported |

这些对象不产生“转换成功”的输出，只产生逐字段 issue；原始数据留在受保护备份。

## 6. 鼠标映射

`LegacyMouseConverter.convert(_:)` → 有效 `MouseProfile`（仅当至少一个映射可表达）

| v1 | v2 | 处理 |
|---|---|---|
| `bindings[].button` | `MouseControlMapping.controlID` | 1...65535；v1 左键 `0` 不能成为 v2 control id，单条 unsupported |
| `bindings[].modifiers == 0` | 控制本身 | 可表达 |
| `bindings[].modifiers != 0` | 无 | v2 控件没有 modifier 维度；单条 unsupported，默认映射仍保留 |
| `action.kind=disabled` | `.none` | 原样 |
| `action.kind=mouse(button)` | `.mouseButton(UInt8)` | 只接受 `< 32` |
| `action.kind=shortcut` 且无 modifier | `.keyChord([HID usage])` | 通过现有 HID 映射表转换；无对应 usage 时 unsupported |
| `action.kind=shortcut` 且为精确 ⌘C/⌘V/⌘X/⌘A/⌘Z/⌘⇧Z/⌘F/⌘S | 语义 intent | 与 v2 现有语义动作完全等价 |
| 其他 modified chord | 无 | v2 `keyChord` 校验不接受 modifier usage；unsupported，不猜测 |
| `enabled` | 无 | v2 profile 是声明式；不启用 Divert、不安装捕获、不注入 |
| `revision.counter` | `MouseProfile.version` | `0` 提升为 v2 最小值 `1` 并记录 note |
| `revision.author` | 审核文档 `revisionAuthor` | 仅证据；不进入 profile 身份 |
| 无 v1 profile id | `MouseProfile.id` | 由规范化 v1 内容 SHA-256 生成稳定 UUIDv5 形式 id |

激活 API 只返回通过 `MouseProfile.validate()` 的模型：

```swift
let converted = try LegacyMouseConverter().convert(data)
let profile = try converted.activate(allowPartial: converted.isPartial)
// caller persists it explicitly; this API never turns on capture/Divert.
```

## 7. 审核输出与 sidecar

所有输出位于 `migration/`，`activated = false`、`requiresUserActivation = true`：

| 文件 | 内容 |
|---|---|
| `migration/v2-workflow-migration.review.json` | 实际 `WorkflowCatalogDocument` + `WorkflowAutomationDocument` + 每字段映射 + blocked + issues |
| `migration/v1-workflow-sidecar.json` | 逻辑快捷指令候选、v1 原生 identifier、规则候选、未转换项 |
| `migration/v2-native-preferences.review.json` | 实际 `NativePreferences`（含 `screenLayouts`，`mustMergeOverExistingPreferences = true`）+ 每字段映射 + blocked |
| `migration/v1-settings-sidecar.json` | 输入共享未转换字段与需要本机决定的布局候选 |
| `migration/v2-mouse-profile.review.json` | 实际 `MouseProfile`（若可形成）+ 每字段映射 + blocked |
| `migration/v1-mouse-sidecar.json` | 不可表达的 modifier 绑定、按钮、快捷键和不启用的说明 |

审核文档是目标模型的非激活快照，不是可执行配置。sidecar 是决定依据，不是功能转换；不能把备份或 sidecar 当作已迁移功能。

当某个对象没有任何可表达字段（剪贴板库设置、剪贴板开关、输入共享场景、仅剩不可表达鼠标绑定时），转换结果为 `backupOnly`：没有审核输出，只有逐字段 issue 与受保护备份。NativePreferences 审核模型中的其他字段是 v2 默认值，激活时必须 `merge` 到现有偏好，不能把该文件直接当成完整偏好覆盖。

## 8. 显式激活合同

### 工作流

```swift
let converted = try LegacyWorkflowConverter().convertCatalog(
    catalogData, localDeviceID: v2DeviceFingerprint, legacyLocalDeviceID: v1DeviceID
)
let activation = try converted.activate(options: .init(
    shortcutChoices: [
        .init(logicalID: candidate.logicalID,
              identifier: locallyChosenShortcutIdentifier,
              name: "本机快捷指令")
    ],
    peerBindings: [
        .init(legacyDeviceID: v1SenderID, peerID: v2PeerID,
              sessionID: explicitSessionID, generation: explicitGeneration)
    ],
    enableRules: false,
    enableHotKeys: false,
    allowPartial: converted.isPartial
))
// activation.catalog / activation.automation / activation.shortcutBindings
```

保证：

- 默认 `enableRules = false`、`enableHotKeys = false`；所有迁入规则与热键绑定保持禁用。
- `enableHotKeys` 要求对应工作流的系统快捷指令步骤已有本机绑定。
- `enableRules` 要求每条 remote 规则的 v1 `sender_id` 都有显式 v2 peer 映射；否则整体拒绝。
- 只有调用者同时给出 session 与 generation 时才生成 `WorkflowAutomationRemoteGrant`；不生成隐式授权。
- 传入的 Shortcuts identifier 通过 `WorkflowShortcutBinding` 校验后才返回；不自动写存储。
- `isPartial` 为 true 时，三个 `activate` API 都要求调用者显式传 `allowPartial: true`，否则拒绝激活；这是对 sidecar 中被阻断项的确认。

### 鼠标与偏好

- `LegacyMouseConversion.activate()` 只返回校验后的 `MouseProfile`；不写 store、不启用捕获。
- `LegacySettingsConversion.activate(over:)` 只返回校验后的 `NativePreferences`；不覆盖已有不同布局，除非显式批准。

## 9. 明确不支持 / 阻断

- v1 Ed25519 身份、TrustedPeer、`reconnect_suspended`、输入租约与授权：不转换为 v2 pin 或自动信任。
- v1 Windows session policy：没有 macOS v2 等价策略。
- v1 输入共享场景、顶层 placements、input paths、switch mode、corner 配置：无 v2 持久化模型。
- 多设备 attachment seam、多个本机/远端显示器且无显式选择、同一设备多个不同布局：阻断并要求人工选择。
- 鼠标 modifier 绑定、左键控件、非 HID 快捷键、非精确语义 chord：逐条 unsupported。
- 任何未知字段、未知枚举、错误类型：解析失败或 issue，不忽略后继续。

## 10. 调用与编译

```swift
let result = try LegacyConfigConverter().convert(
    artifact: .workflowCatalog,
    data: catalogJSON,
    context: .init(localDeviceID: v2Fingerprint, legacyLocalDeviceID: v1DeviceID)
)
// result.outputs 只含 migration/ 下的非激活审核与 sidecar。
```

`LegacyConfigArtifact.workflows` 需要同时传 `workflowSource`；否则无法判断 v1 行来自哪个设置键。`inputSharingSettings` 需要 `peers`、可选的 `legacyLocalDeviceID` 与显示选择。

编译检查（HEAD 快照 + 本批新增/修改的 Migration 文件）：

```sh
swift build --package-path native/macos \
  --scratch-path /tmp/deskfuse-legacy-settings-workflows-build \
  --target DeskFuseCore
```

本次从 `306acc6d` 的 HEAD 快照叠加本批 Migration 文件后执行全包构建，结果为
`Build complete!`；唯一 warning 是既有 `COpus` 未优化编译提示，没有 Swift `error:`
或新增 warning。编译与静态检查不能替代真实 v1 数据库、显示拓扑、Shortcuts 绑定或
鼠标硬件的验收。

## 集成审查修正

无符号 JSON 整数从 NSNumber 的十进制整数串精确解析，不经过 Double；否则大于 2^53 的 revision、counter 或 vector clock 会在迁移时被舍入。数值越界或浮点表示明确拒绝，不把接近 UInt64.max 的值转换为近似整数。此处仅静态审查和编译，边界向量留到集中测试。

## 历史策略后续接入

`retention_days` 和 `excluded_apps.bundle_id` 已有真实 NativePreferences carrier，转换输出待审核偏好并可显式激活；不再整体 backup-only。应用显示名留备份，历史窗口快捷键仍需重绑，转换保持 partial。新字段兼容原 schema 1，未配置的旧 v2 数据默认不自动按天删除。见 [历史策略](HISTORY_POLICY_IMPLEMENTATION.md)。
