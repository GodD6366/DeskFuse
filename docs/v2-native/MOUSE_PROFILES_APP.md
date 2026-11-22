# 鼠标配置 App 入口

状态：最小功能 UI 已接入设备窗口（2026-11-22）。只做静态编译，未运行 App、测试、IOKit、provider、权限、硬件或网络操作。

## 范围

- 新增 `native/macos/DeskFuseApp/MouseProfilesView.swift`。
- 修改 `native/macos/DeskFuseApp/DevicesView.swift`。
- 未修改 `DevicesModel`、`MouseProfilesModel`、Core、AppSupport 或其他批次文件。

## 设备入口

设备窗口的 Logitech `MouseHardwareView` 旁增加独立的“鼠标按键配置”入口。入口只展示本机配置数量并打开 `MouseProfilesView` sheet；不会启动硬件访问、Divert、输入接收或工作流。

打开 sheet 时调用 `MouseProfilesModel.refresh()`，读取本机 `profiles.json`。列表选择写回 `model.selection`，并加载该已保存版本到编辑器。

## 配置编辑

- 列表支持新建、复制和删除。新建与复制只形成未保存草稿，保存后才由模型生成本机 UUID；删除使用当前已保存配置的精确版本。
- 配置名称、全局 mapping 和按目标应用 mapping 都使用真实表单，不是 JSON 文本框。
- 每条 mapping 编辑 `controlID`（1–65535）和 `MouseActionIntent`。全局 control ID 必须唯一；应用条目按精确 `bundleID` 优先于全局。
- 常用语义动作包括复制、粘贴、剪切、全选、撤销、重做、查找、保存、桌面切换、调度中心、后退和前进。
- 自定义 keyChord 从 `MacHIDKeyMap.usageToVirtualKey` 的实际合法集合选择，最多 8 个互不重复的 USB HID usage。
- mouseButton 只能选择 0–31；`scroll` 表示按压期间的手势位移作为离散滚动；`workflow` 接受本机工作流 ID。
- workflow 只产生执行请求。远端 workflow 必须在目标 Mac 本机另行授权；界面不提供授权或绕过开关。

保存前 UI 用临时 `MouseProfile` 做同模型校验，然后调用：

```swift
model.save(previous: fixedBaseProfile, name: ..., global: ..., applications: ...)
```

`previous` 是进入编辑时固定的已保存版本，不是保存时的实时选中项。保存成功后重新从 `model.profiles` 取新版本；失败时保留草稿并显示模型错误。冲突提示出现后，可通过“重新读取”从 `profiles.json` 重新加载，再保存。

## 导入与导出

- 导出使用 `MouseProfilesModel.exportProfile(profile)` 生成当前已保存版本的 JSON，再通过 `NSSavePanel` 选择路径。
- 导入使用 `NSOpenPanel` 选择 JSON，最多读取 64 KiB，再调用 `MouseProfilesModel.importProfile(data)`。
- 文件读取和写入在 `@concurrent` 的受控 helper 中执行：读取先检查普通文件和文件大小，读取上限为 `MouseProfileWireMessage.maximumBodyBytes + 1`；写入前再次检查 64 KiB 上限并使用原子写入。
- 导入会生成本机新 ID 和 version 1，不导入对端 Ack、权限或硬件状态。全程不使用剪贴板或 `NSPasteboard`。

## 发布状态

“发布已保存 vN”按钮只调用 `model.publish(profile)`。按钮在有未保存修改、未连接支持鼠标配置的对端或模型忙碌时禁用。

界面直接展示 `MouseProfilesModel.status` 的真实结果，包括“已排队发送，等待对端确认”和“对端已确认当前版本”。发布只表示声明进入当前连接队列或已收到精确版本 Ack，不代表硬件按键映射已生效。

## 权限与硬件边界

- Divert 仍关闭。UI 不调用设备访问、Divert、IOKit、IOHID 或输入采集，不声称按键事件已经到达。
- 保存和发布不会授予输入、工作流或对端权限，也不会自动启用远程 workflow。
- 恢复 Divert 后仍需验证真实硬件事件采集、强杀/休眠恢复、驱动冲突和双端按键映射；这些都不属于本次 UI 验证。

## 静态验证

- `git diff --check`：通过。
- 以构建时 HEAD `fbc5de39` 做 `git archive` 临时快照，只叠加本批 `DevicesView.swift` 和新增 `MouseProfilesView.swift`，排除其他未提交的 Migration、Workflow、History、Audio 文件。
- 在快照的 `native/macos` 执行 `swift build --target DeskFuseApp`：`Build complete! (51.91秒)`；唯一警告是既有的 Opus 未优化编译提示，与本批无关。
- 父级鼠标 Core/Store/Model/Connection 尚未进入 HEAD 时，也按同样方式叠加父级鼠标文件和本批 UI 构建通过。

未验证：sheet 实际布局、列表选择与草稿切换、文件面板、真实 `profiles.json` 保存/冲突重读、导入导出、连接后的 Ack 展示、Divert 与硬件按键映射端到端行为。

集成审查增加草稿保护：切换配置、新建、导入或点击完成时，有未保存修改则提示先保存或显式重新读取放弃，避免静默覆盖草稿。复制当前草稿保留其值，但生成新的未保存配置。
