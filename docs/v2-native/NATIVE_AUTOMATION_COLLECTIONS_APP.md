# Native 一期入口：自动规则与历史集合

本次只接入 App 层实际入口，不执行测试、PoC、真实剪贴板、热键、输入或权限探测，也不发布或提交。

## 已完成：工作流自动规则

### 所有权与生命周期

- `AppRuntime.openWorkflows` 在工作流会话打开后构造 `NativeWorkflowAutomationController`，目录为 `Workflows/Automation`，剪贴板对象使用 App 自己的 `board`（正式运行即系统通用剪贴板）。
- 构造不注册 Carbon 热键、不轮询剪贴板、不打开规则数据库。打开自动规则面板时只调用 `loadDocument()` 加载本机文档，不观察、不注册热键；只有用户打开总开关时才调用 `start()`；默认关闭，退出后再次启动仍为关闭。
- 启动时加载本机 `automation.json`；所有规则仍按文档中的 `isEnabled` 生效，新规则和导入规则默认停用。
- 退出顺序：`stop()` / `shutdown()` 先取消自动任务、注销热键、停止剪贴板观察，再关闭工作流会话和历史会话。窗口关闭不会停掉控制器，控制器只随 App 退出关闭。

### 真实执行与发布

`WorkflowsAutomationBridge` 提供控制器要求的全部 hook，直接复用现有单执行槽：

- `prepareInput`：按规则输入类型从 `AppRuntime.board` 读取文字、文件 URL 或图片；图片先落到 `WorkflowInputs` 临时目录。读取后校验 change count，并用触发时记录的 `byteCount`/`digest` 拒绝已经变化的输入。
- `run`：调用 `NativeWorkflowSession.run`，没有第二条执行路径。用户手动任务运行期间，hook 返回明确的 `manualRunActive`；不会调用 `session.run` 去暗中取消手动任务。
- `publish`：调用 `AppRuntime.publishWorkflowResult`，沿用现有的结果物化、复制、粘贴预检和结果保留逻辑。
- 每次激活在 App 侧保存 per-run 上下文：输入代次（`changeCount`）和触发时的原目标应用 PID/bundle/launchDate。发布时只使用这份上下文，从不把“发布时当前最前应用”当作原目标。
- 原目标只有在触发 bundle ID 仍与当前前台应用一致时才被捕获；否则按 `targetNotCaptured` 处理，结果仍复制/保留，但不粘贴。
- 自动发布写入剪贴板后返回 `clipboardGeneration` 和内容摘要，供引擎抑制自己的回环。

### 手动与自动的仲裁

- 手动运行开始时，`WorkflowsModel` 先调用 `beginManualWorkflowRun()`：设置手动占用标记，并显式取消正在执行的自动任务，然后才进入 `session.run`。
- 自动 hook 在进入 `session.run` 前检查该标记。若手动任务占用执行槽，自动动作以 `manualRunActive` 失败并写入活动日志，不排队等待、不取消手动任务。
- 当前控制器没有“跳过”活动类型，因此该情况显示为带原因的失败诊断；这是实际行为，不伪装成完成或静默跳过。

### 界面入口

工作流窗口新增“工作流 / 自动规则”分段入口：

- 规则列表：启停开关、触发方式、动作数量。
- 打开面板即加载本机规则；加载前禁止新建/导入/导出，避免空文档覆盖。保持总开关关闭时也可编辑，观察和热键注册仍需显式打开总开关。
- 规则编辑：名称、触发方式（手动 / 剪贴板变化 / 全局快捷键）、内容类型、前后台 bundle 包含/排除、最大输入体积、冷却、排序、启停。
- 动作：按顺序选择本机工作流和输出方式（按定义发布 / 只保留结果），支持添加、删除、上移、下移。
- 快捷键：按键与修饰键选择、绑定状态、本机 Carbon 注册失败列表（冲突、重复、无效、OSStatus）。
- 活动日志：启动/停止、激活、动作开始/完成、完成、取消、失败、跳过原因、配置诊断、热键冲突和发布警告。
- 导入/导出：导出不包含热键与授权；导入结果全部停用。
- 远端授权：只展示本机已存授权数量与说明，本期不提供创建/撤销入口，不调用 `submitRemote`，不接受远端任意执行。

## 未完成：历史标题与命名列表

Core 已有 `ClipboardHistoryStore` 的 title/list API，但 App 无法使用：`HistorySession.store` 是 `private`，`HistorySession` 也没有透传这些方法。单实例 `flock` 禁止 App 另开一个 `ClipboardHistoryStore`。

因此本次没有添加 title 编辑、列表新建/重命名/删除、成员添加/移除或列表筛选 UI，避免做出不能工作的入口。仅把已有 `HistoryEntry.title` 显示到历史列表和详情。

需要 `DeskFuseAppSupport/HistorySession.swift` 增加的最小 API（保持 actor 隔离，不改 Core）：

```swift
public func setTitle(_ id: UUID, title: String?) async throws
public func lists() async throws -> [HistoryList]
public func list(_ id: String) async throws -> HistoryListContents
public func createList(name: String) async throws -> HistoryList
public func renameList(_ id: String, to name: String) async throws
public func deleteList(_ id: String) async throws
public func addListMember(_ historyID: UUID, to listID: String) async throws
public func removeListMember(_ historyID: UUID, from listID: String) async throws
public func rows(query: String, favorites: Bool, listID: String?, offset: Int) async throws -> [HistoryEntry]
```

列表筛选若 Core 的 `search` 不支持 `listID`，需要 Core 增加对应查询；在该查询到位前，App 不应在内存里把 `favorite` 当成列表筛选。

## 静态验证

使用任务开始时的 HEAD（`7f3d6118`）做 `git archive` 临时快照，再加入已完成的 history schema/API、Automation Core/AppSupport 和本次 App 文件。当前 HEAD 已包含音频/驱动提交，按本次范围排除，不使用它们的 `Package.swift` 或 AppSupport 源文件。

```sh
cd <snapshot>/native/macos
swift build
```

结果：完整静态构建通过；未运行测试、App、PoC，未读写真实剪贴板，未注册真实热键，未请求辅助功能权限。

## 集成修正

- 执行请求新增可选 `ownerID`。自动 bridge 的取消只匹配自身 owner；即使调度器停止在 actor suspension 后继续，也不能取消后续手动任务。
- `loadDocument()` 是独立惰性入口；所有修改先确保文档已加载，损坏文件不会被空模型覆盖。
- HistorySession 已增加 title/list actor 透传，Core 搜索支持参数化 `listID` 和成员顺序分页，可与搜索、收藏条件组合。App 操作入口由后续批次接入。
