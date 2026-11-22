# 历史浮窗实现

## 范围

本批只补齐 `DEVELOPMENT_PLAN.md` Phase 4 中“历史浮窗”的核心路径：

- 真实 `NSPanel` + `NSCollectionView`，列表使用可复用 item，只实例化可见区域附近的行。
- 复用现有 `HistorySession` 数据与 `AppRuntime.copy` 发布入口，不建立第二个历史 store。
- 搜索、上下键选择、回车复制、Esc 关闭、点击选择、双击复制、受控粘贴。
- 应用菜单、状态菜单入口，以及默认关闭、用户显式启用的独占 Carbon 全局快捷键。
- 错误状态和反馈入口。

历史管理窗口、收藏/列表编辑、Quick Look、拖出、OCR 仍由现有 `HistoryView` / `HistoryModel` 负责，本批不替换、不迁走。

## 文件

- `native/macos/DeskFuseApp/HistoryPanel.swift`
- `native/macos/DeskFuseApp/HistoryPanelController.swift`
- `native/macos/DeskFuseAppSupport/NativeHistoryPanelHotKey.swift`
- `native/macos/DeskFuseApp/DeskFuseApp.swift`
- `native/macos/DeskFuseApp/SettingsView.swift`
- `native/macos/DeskFuseCore/Settings/NativePreferences.swift`

本批未改 `HistoryModel.swift`。浮窗直接调用 `runtime.session` 的公开查询接口和 `runtime.copy(_:)` 的现有发布路径。

## 数据与发布

浮窗只做展示和入口，不拥有数据库或剪贴板 provider：

1. 打开或搜索时调用 `HistorySession.rows(query:favorites:offset:listID:)`，单次最多 100 条。
2. 复制调用 `AppRuntime.copy(_:)`。该入口负责：
   - 从历史库物化内容；
   - 保护当前条目；
   - 校验剪贴板 generation；
   - 使用 `NativeClipboardPublication` 发布；
   - 维护现有 loop guard 和 protection 释放。
3. 浮窗不读取外部应用的 pasteboard provider，不同步等待其他应用写入。
4. 搜索输入有 90ms 合并窗口，旧查询用 generation 丢弃；关闭时取消任务并清空行。

因此浮窗与历史管理窗口共享同一个 `HistorySession`、同一个剪贴板发布状态和同一个保护引用。

## 面板与焦点

- `HistoryPanel` 使用 `NSPanel`，样式包含 `.nonactivatingPanel`，级别为 `.floating`。
- 打开时只调用 `orderFrontRegardless()` 和 `makeKey()`，不调用 `NSApp.activate`，不把 DeskFuse 主窗口带到前台。
- 搜索框获得焦点；按 Esc 或关闭按钮只关闭浮窗，不退出应用。
- 关闭时移除本地键盘 monitor、取消查询、释放 collection view 的 data source/delegate，并由 `ApplicationDelegate` 把 controller 置空。
- 退出时关闭浮窗、注销热键并停止目标应用跟踪。

## 键盘与点击

- `↑` / `↓`：移动选中行。
- `Return`：复制选中行，浮窗保留，状态区显示“已复制”。
- `Option+Return`：复制后执行受控粘贴。
- `Esc`：关闭浮窗。
- 单击：选中行。
- 双击或“复制”按钮：复制选中行。
- “粘贴”按钮：受控粘贴。
- 搜索框处于输入法组合状态时，方向键、Return、Esc 交给输入法，不拦截候选选择。

## 受控粘贴

1. `HistoryPanelTargetTracker` 从应用启动起监听前台应用切换，记录最后一个非 DeskFuse 前台应用。打开浮窗时如果当前前台是外部应用，会更新并冻结为目标。
2. 用户触发粘贴后，先走 `runtime.copy(_:)`，记录发布后的 `board.changeCount`。
3. 隐藏浮窗，激活原 target，等待它成为前台；随后复用 `NativeWorkflowPasteController.preflight` 和 `.paste`。
4. 粘贴前重新校验 target PID、bundle ID、launch date、前台状态、辅助功能权限和剪贴板 generation。
5. 任一步失败时恢复浮窗并显示具体原因；内容已经复制，可手动粘贴。

该路径不会主动弹出辅助功能授权窗口。未授权时只保留复制结果并显示说明。

## 全局快捷键

- `NativeHistoryPanelHotKey` 只注册一个 Carbon hot key，使用 `kEventHotKeyExclusive`。
- 构造函数只分配状态，不调用 Carbon、不读剪贴板、不查/请求权限。
- 只有 `NativePreferences.historyPanelHotKeyEnabled == true` 且存在 binding 时才注册。
- 默认关闭；默认候选为 `⌃⌥V`，但不会自动注册。
- `RegisterEventHotKey` 返回 `eventHotKeyExistsErr` 时映射为 `.conflict`，错误通过 `lastFailure` 发布到设置页。
- 注册失败不会回退到其他按键，也不会吞普通键盘事件。
- 关闭/退出时 `unregister()` 释放 `EventHotKeyRef` 和 event handler。

## 偏好兼容

`NativePreferences` 新增两个字段：

- `historyPanelHotKeyEnabled: Bool`，缺省 `false`
- `historyPanelHotKey: WorkflowHotKey?`，缺省 `nil`

两者都用 `decodeIfPresent` 读取，旧 `preferences.json` 不需要迁移即可继续打开；新版本写出的未知字段旧版本会忽略。`validated()` 要求启用时必须存在合法 binding，且 binding 仍遵守现有 `WorkflowHotKey` 规则（至少一个 Command/Option/Control）。

## 设置入口

设置页新增“历史浮窗”一节，只包含：

- 启用/停用全局快捷键；
- 按键与修饰键选择；
- 保存、恢复默认；
- 已注册状态或冲突错误；
- 默认关闭和权限边界说明。

不把历史策略、存储容量或其他设置迁入这一节。

## 已验证与未验证

本批只做静态编译和 diff 检查：

- `swift build`（`native/macos`，全包 debug 构建）通过。
- `git diff --check` 通过。

按本批约束，没有运行 App、helper、剪贴板、权限或服务，也没有做真实按键、真实粘贴目标、第三方热键冲突和 TCC 权限撤销测试。以下仍需后续人工验收：

- 非激活面板在真实前台应用上方接收键盘输入；
- Carbon 组合键与其他应用/工作流热键冲突时的实际提示；
- 辅助功能已授权/未授权两种情况下粘贴和手动回退；
- 多显示器、全屏 Space、输入法组合状态下的焦点与 Esc 行为。
