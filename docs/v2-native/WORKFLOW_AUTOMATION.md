# 工作流自动规则（一期）

> 状态：2026-11-22。本批只新增文件，没有接入主 App 菜单、窗口或网络同步，没有修改现有工作流文件，也没有提交或发布。结论来自 Swift 编译与静态审查，不是运行时验收。

## 结论与边界

本批补齐 Trigger → Conditions → 有序 Actions 的规则引擎、本机规则/快捷键持久化、Carbon 全局快捷键适配、剪贴板变化观察和注入式运行控制器。

- 规则只能引用已有工作流并调用同一个 `NativeWorkflowSession.run(NativeWorkflowRunRequest)` 路径。动作集合没有 shell、URL、按键注入或任意 Shortcuts 参数。
- 本机规则、快捷键绑定和远端授权保存在独立私有文件，不进入工作流目录同步，也不会随规则导出。
- 从文件导入或从远端收到的规则一律以停用状态落盘；授权只由本机显式创建。
- Carbon 适配只使用 `RegisterEventHotKey`，没有全局 event tap，不吞普通键盘事件。构造控制器或热键中心不会注册任何快捷键。
- 本批没有迁移 `image_workflows_v1`；v1 `WorkflowRule` 只作为字段参考。

新增文件：

| 文件 | 内容 |
| --- | --- |
| `native/macos/DeskFuseCore/Workflow/WorkflowAutomationModel.swift` | 规则、触发、条件、动作、快捷键、授权、事件、活动、错误和限制 |
| `native/macos/DeskFuseCore/Workflow/WorkflowAutomationStore.swift` | 本机私有 `automation.json` 的独占租约与原子持久化 |
| `native/macos/DeskFuseCore/Workflow/WorkflowAutomationEngine.swift` | 纯规则调度：排序、冷却、去重、回环防护、有界队列 |
| `native/macos/DeskFuseAppSupport/NativeWorkflowAutomationCarbon.swift` | 真实 Carbon `RegisterEventHotKey` 适配与冲突/按键生命周期 |
| `native/macos/DeskFuseAppSupport/NativeWorkflowAutomationHooks.swift` | 注入接口、发布上下文、剪贴板变化观察器 |
| `native/macos/DeskFuseAppSupport/NativeWorkflowAutomationController.swift` | 串联规则、热键、剪贴板、取消、状态和持久化 |

## 规则模型

`WorkflowAutomationRule` 的持久化版本为 1：

```swift
WorkflowAutomationRule(
    id: String,
    name: String,
    trigger: .manual | .clipboardChange | .hotKey | .remote,
    conditions: WorkflowAutomationConditions,
    actions: [WorkflowAutomationAction],
    isEnabled: Bool = false,
    cooldownMilliseconds: UInt32 = 1_000,
    order: UInt32 = 0
)
```

约束：

- `id` 使用现有工作流标识规则，最多 128 字节；名称最多 80 个字符。
- `actions` 为 1–8 条，按数组顺序执行；顺序由规则保存，不由字典或哈希决定。
- 执行顺序为 `order` 升序，相同 `order` 按 `id` 的 UTF-8 字节序。
- 冷却上限 10 分钟；默认 1 秒。
- 规则默认 `isEnabled = false`，导入/接收路径会再次强制设为停用。

### Conditions

`WorkflowAutomationConditions` 支持：

- `contentTypes`：空数组或 `.any` 匹配全部；否则匹配文字、图片或文件输入。
- `frontmostBundleIDs`：精确 bundle ID 列表，空列表表示不限制；匹配不区分大小写。
- `excludedFrontmostBundleIDs`：优先排除，即使也在允许列表中也不匹配。
- `maximumInputBytes`：输入字节上限，1 字节到普通文件传输上限之间。

没有实现正则、脚本谓词或任意事件字段匹配，避免规则获得超出运行工作流的能力。

### Actions

`WorkflowAutomationAction` 当前只有一种动作：

```swift
WorkflowAutomationAction(
    workflowID: String,
    outputMode: WorkflowOutputMode = .configured
)
```

执行前会重新读取工作流目录并确认目标工作流存在且已启用；随后调用注入的 `run` 闭包。自动运行和手动运行使用同一个请求类型、同一个会话串行槽和同一个发布上下文。规则不能携带步骤、快捷键内容或文件路径。

## 本机持久化

`WorkflowAutomationStore` 在独立目录保存 `automation.json`，包含规则、快捷键绑定和远端授权：

- 目录权限 `0700`，`TransferDirectory` 独占 `flock`，写入使用同目录临时文件和 fsync。
- 单文件上限 4 MiB；超过上限或 JSON 损坏时拒绝读取，也拒绝覆盖原文件。
- 该文件不属于 `WorkflowCatalog` 同步文档；`WorkflowAutomationExchange` 只含规则，不含快捷键和授权。
- `exportRules()` 生成规则交换文档；`importRules(from:)` 和 `receiveRemoteRules(from:)` 都会调用 `importedCopy()`，把 `isEnabled` 强制改为 `false`。
- 导入遇到重复规则 ID 时跳过并返回 `duplicateRuleID`，不会覆盖本机已有规则。
- 授权没有导出或接收 API；`grantRemoteTrigger` 只能在本机控制器上调用。

## 远端授权

`WorkflowAutomationRemoteGrant` 绑定：

- `peerID`
- `sessionID`
- `generation`（必须大于 0）
- 允许的 `ruleIDs`
- `issuedAt` / 可选 `expiresAt`

远端触发必须同时满足：规则触发类型为 `.remote`、存在精确匹配 peer/session/代次的本机授权、授权包含该规则且未过期。授权不会因为收到一条远端规则而自动创建，也不会随规则文档复制。

`grantRemoteTrigger` 只接受本机目录中已经存在且触发类型为 `.remote` 的规则；同一 peer/session 的新代次授权会替换该会话的旧代次授权，避免旧代次继续生效。

## 调度与回环防护

`WorkflowAutomationEngine` 是 actor，只负责准入和排队，不执行工作流：

- 队列上限 32，包含正在运行的一条；控制器只有一个消费循环，不会并发冲刷会话。
- 深度上限 8。事件携带 `depth`；由自动化输出引起的剪贴板变化使用 `causation` 的深度加一。
- 规则冷却按准入时间计算；同一规则在冷却期内返回 `cooldown`。
- 非手动事件使用 1 秒去重窗口，去重表最多保留 512 条；同一规则已在运行或排队时返回 `alreadyQueued`；剪贴板代次必须递增，旧代次返回 `staleClipboard`。
- 自身输出：如果事件能归因到刚发布的运行，产生该输出的规则被跳过，其他规则可以按 `depth + 1` 继续；没有归因时，代次与最近发布相同会整体抑制，发布未提供代次时 5 秒内摘要相同也会整体抑制。这样既不让 A 规则自触发，也允许有界的 A → B 链，并在深度 8 停止。
- 最近发布记录中，按代次匹配的最后一条会保留到出现更新的剪贴板代次；摘要匹配只在 5 秒内生效。它们仅用于回声识别，不作为内容完整性或授权依据。

准入结果同时包含 `activations` 和 `skips`。队列满、条件不匹配、冷却、未授权、深度超限、回声抑制等都会以 `WorkflowAutomationSkip` 暴露，不会静默丢弃。

## 注入式接入 API

`NativeWorkflowAutomationController` 通过 `NativeWorkflowAutomationHooks` 接入现有会话，不持有新的执行器。下面闭包体是接入示意，`runtime.prepareAutomationInput` / `runtime.publishWorkflowResult` 的方法名由主 App 按自己的现有输入和发布路径提供：

```swift
let automation = NativeWorkflowAutomationController(
    directory: runtime.directory.appendingPathComponent(
        "Automation",
        isDirectory: true
    ),
    hooks: NativeWorkflowAutomationHooks(
        prepareInput: { activation in
            // 读取当前剪贴板/文件并物化；必须校验代次，返回 cleanup。
            try await runtime.prepareAutomationInput(activation)
        },
        run: { request in
            try await session.run(request)
        },
        publish: { result, context in
            // 与手动运行相同的复制/粘贴/结果保留路径。
            // 返回剪贴板代次和摘要，供回声识别使用。
            try await runtime.publishWorkflowResult(
                result,
                automation: context
            )
        },
        cancelActiveRun: {
            await session.cancelActive()
        },
        definitions: {
            try await session.snapshot().definitions
        },
        frontmostBundleID: {
            NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        }
    )
)

try await automation.start()
```

关键契约：

- `prepareInput` 每个 activation 只调用一次，返回的输入在同一 activation 的所有有序动作间复用；`cleanup` 在最后一个动作结束后调用。
- `prepareInput` 返回的 `descriptor` 必须描述同一份 `input`（内容类型、字节数、摘要）；控制器用 descriptor 做条件判断，用 input 执行。
- `run` 必须是现有 `session.run` 的薄闭包；不要创建第二个执行器或绕过会话串行槽。
- `publish` 必须在返回前复制/物化结果。控制器返回后立即关闭 `WorkflowExecutionResult.lease`。
- `publish` 返回的 `clipboardGeneration` 应是观察器读取的系统剪贴板代次；`contentDigest` 只用于短时回声识别。
- `cancelActiveRun` 只在控制器确实持有自动运行槽时调用；空闲时不会误取消手动运行。
- `NativeWorkflowAutomationPublishContext` 提供 `runID`、`ruleID`、`workflowID`、动作序号、origin、depth 和触发时前台 bundle ID。

公开入口：

- `start()` / `stop()` / `shutdown()`：生命周期；`shutdown` 关闭存储和活动流。
- `snapshot()`：规则、快捷键、授权、诊断、注册失败、活动运行、队列长度和最近错误。
- `activities()`：有界 `AsyncStream`，最多缓冲 64 条活动。
- `upsertRule` / `removeRule` / `setRuleEnabled`：规则编辑；运行或保存中返回 `busy`。
- `bindHotKey` / `removeHotKey`：本机快捷键绑定；删除绑定时会停用对应规则。
- `importRules` / `receiveRemoteRules` / `exportRules`：只交换规则，不交换授权和快捷键。
- `grantRemoteTrigger` / `revokeRemoteGrant`：本机远端授权。
- `submitManual` / `submitRemote`：手动和远端准入；远端触发只选择已授权规则，输入取本机当前剪贴板。
- `cancelActive()`：只取消当前自动运行并等待其退出；已排队项保留。需要同时清空队列时使用 `stop()`。

手动指定输入时只允许针对一条规则，避免同一个临时输入被多个排队 activation 共享后提前清理。没有指定输入时，手动和热键触发读取当前系统剪贴板，并在执行时再次由 `prepareInput` 物化。

## Carbon 全局快捷键

`NativeWorkflowHotKeyCenter` 使用 `Carbon.HIToolbox`：

- `init` 只分配状态；`start(bindings:onTrigger:)` 才安装事件处理器并调用 `RegisterEventHotKey`。
- `stop()` 逐项 `UnregisterEventHotKey`，移除事件处理器，清空按键状态；`remove(bindingID:)` 只注销一个组合。
- 注册使用 `kEventHotKeyExclusive`。`eventHotKeyExistsErr` 映射为 `conflict`；同进程重复组合和重复 binding 在调用 OS 前就被拒绝。
- 同时监听 `kEventHotKeyPressed` 和 `kEventHotKeyReleased`。按下后记录 OS hot key ID；按住产生的重复 pressed 事件不会重复触发。释放后清除状态；如果释放事件缺失，超过 5 秒的后续按下会重新武装。
- 事件处理器只解析 Carbon hot key ID 和事件类型，再切回主 actor 处理；没有 `CGEventTap`，没有 `NSEvent` 全局监听，也不会拦截普通按键。
- `deinit` 做一次尽力注销，但正常生命周期必须显式调用 `stop()` 或控制器 `shutdown()`。

限制：Carbon 只能可靠发现“独占注册冲突”和本进程重复；其他应用的非独占组合、系统符号快捷键是否真正生效，需要实机验证。当前不会尝试抢占或修改系统快捷键。

## 剪贴板变化

`NativeWorkflowClipboardObserver` 在 main actor 上按默认 250 ms 轮询 `NSPasteboard.changeCount`。内容读取不在 App 进程内进行，而是交给一次性的 `DeskFuseClipboardWorker`：

- 启动时记录当前代次但不触发初始规则；只有代次变化才回调。
- 一次观察循环只允许一个 helper 在途；generation 在等待期间变化时丢弃结果，下一轮只读最新代次。
- 优先读取文件 URL，其次文字，其次 PNG/TIFF；文件只解析 URL 和统计元数据，不读取文件字节。
- 文件最多 4096 项、单项 URL 封顶 8 KiB、列表封顶 4 MiB；文字/图片只在不超过 1 MiB 时计算 SHA-256，超过时仍触发但摘要为空。
- 敏感/临时标记始终拒绝；自动观察拒绝 `cc.godd.deskfuse.origin`，手动和热键读取允许本 App 自己的发布。
- 不请求辅助功能权限，不写剪贴板，不注入按键。
- 轮询期间多次快速变化可能合并为最后一次；这是有界观察，不宣称逐事件不丢失。

控制器收到变化后先查询引擎的 `causation(forClipboardGeneration:)`，命中则把事件标记为由该运行引起并增加深度；未命中按外部复制处理。触发边界捕获的原前台 target 会随 activation 保留，运行准备和发布沿用同一目标。

## v1 规则参考

Rust v1 的 `WorkflowRule` 字段为：

```text
id, enabled, sender_id, target_id, content_type, workflow_id, position
```

它与本批模型的关系：

- `id`、`enabled`、`content_type`、`workflow_id` 有直接语义对应。
- `sender_id` / `target_id` 在 v1 表示同步规则的发送端/目标端；本批用本机 rule 的 `.remote` 触发和 `WorkflowAutomationRemoteGrant(peerID, sessionID, generation, ruleIDs)` 表达，不复制旧授权。
- `position` 对应本批 `order`，但本批动作是数组，不再只有单个 `workflow_id`。
- v1 目录中共享规则已被标记为不再执行、展示或新建；本批没有修改迁移逻辑，也没有把 v1 规则自动激活。

## AppIntents 本机入口

2026-11-22 已新增 `native/macos/DeskFuseApp/WorkflowAppIntents.swift` 和 `WorkflowIntentBridge.swift`。工作流 intent 走 `NativeWorkflowSession.run`，规则 intent 走 `NativeWorkflowAutomationController.submitManual`；实体查询和 `perform()` 都只接受本机已启用项。开发 App 构建脚本实际产出 Swift const values 并调用 SDK `appintentsmetadataprocessor`，把 `Metadata.appintents` 放入 bundle 后签名。

构建成功只证明 bundle 元数据包含这两个 intent 和 AppShortcuts；macOS 的 Shortcuts/Spotlight/Siri 注册与外部触发仍需实机验收。细节见 [WORKFLOW_APP_INTENTS.md](WORKFLOW_APP_INTENTS.md)。

## 编译与静态检查

本批没有运行测试、App、工作流、键盘 tap、剪贴板写入、Shortcuts、网络或两台设备验收。

使用的检查：

```sh
git diff --check
# 新文件不在 git diff 中，额外检查行尾空白
for f in native/macos/DeskFuseCore/Workflow/WorkflowAutomation*.swift \
         native/macos/DeskFuseAppSupport/NativeWorkflowAutomation*.swift; do
  awk '/[ \t]+$/{print FILENAME ":" FNR}' "$f"
done
```

编译使用已提交的 `HEAD` 快照，只叠加本批 6 个新文件，避免把共享工作区里其他 Agent 未完成的改动算进来：

```sh
SNAPSHOT=$(mktemp -d /tmp/deskfuse-auto-XXXXXX)
git archive HEAD native/macos | tar -x -C "$SNAPSHOT"
# 快照归档不含 COpus/vendor 的符号链接目标，构建前补入
mkdir -p "$SNAPSHOT/native/third-party/opus"
cp -R native/third-party/opus/opus-1.5.2 "$SNAPSHOT/native/third-party/opus/"
cp native/macos/DeskFuseCore/Workflow/WorkflowAutomation*.swift \
  "$SNAPSHOT/native/macos/DeskFuseCore/Workflow/"
cp native/macos/DeskFuseAppSupport/NativeWorkflowAutomation*.swift \
  "$SNAPSHOT/native/macos/DeskFuseAppSupport/"
swift build --package-path "$SNAPSHOT/native/macos" \
  --scratch-path /tmp/deskfuse-auto-scratch
```

结果：`Build complete!`，干净构建日志中没有本批文件的 warning/error。该结果证明当前 Swift 6 工具链下 Core、AppSupport 和主 App 产品目标能一起编译链接，**不证明** Carbon 在真实按键、冲突、睡眠唤醒或辅助功能边界下的行为，也不证明剪贴板轮询、粘贴、远端授权或取消时序。

公开 API 另外用独立客户端文件做了 `swiftc -typecheck`，覆盖：

- Core：`WorkflowAutomationRule`、`WorkflowAutomationConditions`、`WorkflowAutomationAction`、`WorkflowHotKey`、`WorkflowAutomationHotKeyBinding`、`WorkflowAutomationRemoteGrant`、`WorkflowAutomationEvent`、`WorkflowAutomationEngine`、`WorkflowAutomationStore`、`WorkflowAutomationDocument`、`WorkflowAutomationExchange`。
- AppSupport：`NativeWorkflowAutomationController`、`NativeWorkflowAutomationHooks`、`NativeWorkflowAutomationInput`、`NativeWorkflowAutomationPublishContext`、`NativeWorkflowAutomationPublication`、`NativeWorkflowAutomationSnapshot`、`NativeWorkflowClipboardObserver`、`NativeWorkflowHotKeyCenter`。

## 仍未完成

1. 主 App 最小入口：菜单/窗口、规则编辑器、快捷键录制控件、授权列表和活动展示。由主 Agent 随后集成。
2. 远端传输接线：见 `WORKFLOW_REMOTE_IMPLEMENTATION.md`。可信 main 会话上只发送触发请求，接收端按 peer/session/代次和本机授权准入；已接线，未做双机实机验收。
3. v1 `image_workflow_rules` 迁移：本批不读写旧规则，不自动激活。
4. 真实 Carbon 验收：组合冲突、按住重复、释放丢失、睡眠唤醒、注册/注销循环。
5. 真实剪贴板验收：大文本、图片、文件集合、快速连续变化、自身发布回声。
6. AppIntents OS 注册与实机触发：见 [WORKFLOW_APP_INTENTS.md](WORKFLOW_APP_INTENTS.md)。

主 Agent 审查补充：每个动作执行前和结果发布前重新校验活跃 run 与远端授权有效期；取消后不发布结果，墙钟回退到 issuedAt 之前的授权无效。网络远端触发接线已在 `WORKFLOW_REMOTE_IMPLEMENTATION.md` 中补齐，但尚未完成双机实机验收，不据此宣称跨机触发已验证。
