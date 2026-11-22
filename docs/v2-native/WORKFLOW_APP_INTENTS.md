# 工作流 AppIntents 本机入口

## 结论

本批给隔离的原生 App 补上了可构建的 AppIntents 本机入口：

- `RunWorkflowIntent`：按本机已启用的 `workflowID` 运行工作流，剪贴板输入经现有 disposable helper 采集，结果以 `IntentFile` 返回。
- `RunWorkflowRuleIntent`：按本机已启用的手动 `ruleID` 调用现有 `NativeWorkflowAutomationController.submitManual`，不绕过规则授权、条件、冷却和串行执行槽。
- `WorkflowEntity`、`WorkflowRuleEntity` 以及各自的 `EntityQuery` 只暴露本机已启用项。
- `DeskFuseWorkflowAppShortcuts` 提供两条 AppShortcut 短语。
- `interop/build-native-dev-app.py` 现在会实际让 SwiftPM 产出 `*.swiftconstvalues`，调用 SDK 的 `appintentsmetadataprocessor`，并把 `Metadata.appintents` 放进开发 App bundle 后签名。

这只是构建与 bundle 元数据证据。**没有**启动 App、intent、Shortcuts、helper，也没有请求权限或验证 OS 注册/可发现性。

## 入口与边界

### RunWorkflowIntent

参数只有：

- `workflow`：`WorkflowEntity`，实体查询过滤 `definition.enabled`。
- `performOutput`：默认关闭。关闭时用 `.returnResult` 只返回结果；开启时用 `.configured`，再交给现有 `AppRuntime.publishWorkflowResult` 按工作流配置复制或粘贴。

输入始终来自当前剪贴板。没有文件路径、脚本文本、shell 命令、native Shortcuts ID 或任意 URL 参数。图片输入由 `WorkflowClipboardCapture` 物化到私有临时目录，文字和文件 URL 由现有执行器读取。

### RunWorkflowRuleIntent

参数只有 `rule`：`WorkflowRuleEntity`，实体查询只返回 `isEnabled && trigger == .manual` 的规则。执行走：

```text
WorkflowIntentBridge.runRule
  -> NativeWorkflowAutomationController.submitManual(ruleIDs: [ruleID])
  -> 现有 NativeWorkflowAutomationEngine 授权/条件/冷却/去重
  -> 现有 WorkflowAutomationBridge.run/publish
  -> NativeWorkflowSession.run
```

这个入口不会自动调用 `automation.start()`，因此不会因为一次 intent 就注册 Carbon 热键或启动剪贴板观察。自动规则未启用时返回明确错误，要求用户先在 App 中启用。

规则 intent 的返回值是“调度已接纳”的确认，包含规则名、动作数和 run ID；后续执行结果、跳过原因或失败在 App 的自动规则活动日志中。它不会把尚未完成的规则运行伪装成已完成结果。

## 本机桥与并发行为

`WorkflowIntentBridge` 是 `@MainActor` 单例，App 启动时只调用 `attach(runtime)`，不执行工作流、不启动自动规则、不注册全局 hook。

- 工作流 intent 在开始前检查 `runtime.manualWorkflowRunActive`；已有手动任务时直接拒绝，不取消它。
- 工作流 intent 通过 `beginManualWorkflowRun()` 取得与 UI 手动运行相同的单槽所有权，因此会像 UI 手动运行一样显式取消自动规则运行；结束用 `defer` 释放。
- 规则 intent 不取得手动槽；如果手动槽正在运行，直接拒绝。之后如果用户启动手动运行，现有 `beginManualWorkflowRun` 会取消自动规则，规则 intent 不会反向取消手动任务。
- 剪贴板读取走 `WorkflowClipboardCapture` actor 和 `DeskFuseClipboardWorker` helper，不在 MainActor 同步读取 pasteboard provider；文件结果读取在 `@concurrent` 函数中完成。
- 工作流结果通过 `AppRuntime.publishWorkflowResult` 统一物化；默认 `.returnResult` 不写剪贴板、不粘贴。

`HistoryModel`、`WorkflowsAutomationModel` 和 `WorkflowAutomationBridge` 没有改动；桥只使用现有 internal 入口，避免与并行 peer 的 `HistoryModel.close` 修改冲突。

## 构建元数据流水线

`interop/build-native-dev-app.py` 对 `DeskFuseNativeApp` 的 SwiftPM 构建追加：

```text
-Xswiftc -const-gather-protocols-list -Xswiftc <protocols.json>
-Xswiftc -emit-const-values-path -Xswiftc <const-values>
```

`protocols.json` 包含 `AppIntent`、`AppEntity`、`AppEnum`、`AppShortcutsProvider`。构建后脚本收集 `DeskFuseNativeApp` 的 release `*.swiftconstvalues`，写入 source/const 列表，并调用：

```text
xcrun --find appintentsmetadataprocessor
appintentsmetadataprocessor
  --output <App>/Contents/Resources
  --toolchain-dir <Xcode toolchain>
  --module-name DeskFuseApp
  --sdk-root <macOS SDK>
  --xcode-version <Xcode build>
  --platform-family macos
  --deployment-target 15.0
  --target-triple <binary arch>-apple-macosx15.0
  --source-file-list <all DeskFuseApp Swift files>
  --swift-const-vals-list <release swiftconstvalues>
  --force
```

输出为 `Contents/Resources/Metadata.appintents/{extract.actionsdata,version.json}`。脚本会解析 `extract.actionsdata` 并要求：

- actions 包含 `RunWorkflowIntent`、`RunWorkflowRuleIntent`；
- entities 包含 `WorkflowEntity`、`WorkflowRuleEntity`；
- 两个 action 的 `fullyQualifiedTypeName` 以 `DeskFuseApp.` 开头；
- `autoShortcuts` 同时包含两个 action。

任何一步缺失都会让构建失败，不会用空 provider 或跳过提取来“完成”。签名 identity、bundle id 和 arch 选项保持原脚本结构，metadata 在最终 `codesign` 之前写入。

## 静态验证

实际执行：

```sh
swift build --package-path native/macos --configuration release --product DeskFuseNativeApp
python3 interop/build-native-dev-app.py --output "artifacts/v2-native/DeskFuse AppIntents Dev.app"
codesign --verify --deep --strict "artifacts/v2-native/DeskFuse AppIntents Dev.app"
plutil -lint "artifacts/v2-native/DeskFuse AppIntents Dev.app/Contents/Info.plist"
```

结果：

- SwiftPM release 构建通过。
- metadata processor 报告 `Writing Metadata.appintents`，输出到 bundle 的 `Contents/Resources/Metadata.appintents`。
- `extract.actionsdata` 中 actions 为 `RunWorkflowIntent`、`RunWorkflowRuleIntent`；entities 为 `WorkflowEntity`、`WorkflowRuleEntity`；queries 为 `WorkflowEntityQuery`、`WorkflowRuleEntityQuery`；autoShortcuts 同时包含两条。
- 两个 intent 的 `openAppWhenRun` 为 `false`。
- `codesign --verify --deep --strict` 和 `plutil -lint` 通过。

没有运行 App、intent、Shortcuts、clipboard helper，也没有读取或修改真实剪贴板、请求辅助功能/自动化权限或验证 OS 注册。

## 仍未验证

- macOS 是否把 AppIntents/AppShortcuts 注册到 Shortcuts、Spotlight 或 Siri。
- 系统首次触发时的 App 启动、bridge attach 时序和实体选择 UI。
- 真实剪贴板 helper 采集、图片物化、结果发布和粘贴权限边界。
- 自动规则启动后的真实 `submitManual` 排队、取消和远端授权行为。

上述都需要用户在实机验收；构建成功和 metadata 提取成功不等于 OS 已发现或注册。
