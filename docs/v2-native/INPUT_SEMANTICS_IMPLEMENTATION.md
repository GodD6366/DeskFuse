# 一期输入语义补齐

状态：2026-11-22，代码与编译。未运行测试、App、CGEvent 注入、系统设置、TCC 权限或真实硬件；以下不是实机验收记录。

## 范围

- 只修改 `native/macos/DeskFuseCore/Input/**` 和输入平台文件 `MacInputCapture.swift`、`MacInputSink.swift`、`NativeInputTarget.swift`，新增 `MacInputEnvironment.swift`。
- 未改 `InputWireMessage.swift`、`InputTypes.swift`、`InputReceiver.swift` 的 wire 编码/解码和协议状态机；没有新增消息 tag、字段或能力位。
- 未改 Transport、DevicesModel、History/Settings、Package、MouseProfile/网络 Control 文件。
- 没有新增 AppSupport observer。capture 已有 10 ms RunLoop timer，target 已有 10 ms monitor；在这两个现有轮询点读取环境快照即可，新增一个没有接线的 observer 文件没有收益。

## 逐项实现

### 1. IME、CapsLock 与键盘布局

实际代码：

- `MacInputSink.swift` 的 `MacHIDKeyMap` 增加 Caps Lock（`0x39`）、ISO Section（`0x64`）、Contextual Menu（`0x65`）、JIS Keypad Comma（`0x85`）、JIS Yen（`0x87`）、JIS Underscore（`0x89`）、LANG1/Eisu（`0x90`）、LANG2/Kana（`0x91`）和 Help（`0x75`）的物理 keycode。未映射键仍然整批失败，不伪造 Unicode 或快捷键。
- `MacCaptureReducer` 新增 `.capsLock(on:)`。Caps Lock 的 `flagsChanged` 只在 alphaShift 真正翻转时生成一次 press/release 对；target 把 press 变成一次 `flagsChanged` 切换，release 不重复注入。这样 receiver 的 held 集合在一次物理按压后保持干净。
- `MacInputEventBuilder` 初始化 private `CGEventSource` 时复制当前硬件 `keyboardType`，避免 JIS/ISO keycode 被按 ANSI 解释；keyboard type 不读取或修改输入法内容。
- `MacInputEventBuilder` 在每次事件上合并目标本机 Caps Lock 状态到 `CGEventFlags.maskAlphaShift`。此前 key event 只带 Shift/Control/Option/Command，目标本机 caps lock 打开时应用可能按未大写处理。
- `MacCaptureReducer` 的反向 keycode 表改为确定性构建；Help 优先使用 HID `0x75`，避免与 PC Insert 的同一 macOS keycode 混淆。

验收边界：

- 真实双机下 Caps Lock 在源端/目标端初始状态不一致时，没有 wire 字段可以同步初始 latch。当前只保证“源端每次物理翻转会翻转目标端一次”；初始同态需要用户实机确认，未猜测新协议。
- Fn/Globe、媒体键、系统定义的亮度/音量键不在 page-7 key event 路径；仍按不支持处理，不会静默模拟成其他键。
- 输入法组合、候选窗、JIS Eisu/Kana 的实际应用行为需要真实中文/日文输入法验收；代码只保证物理 keycode 和 flags。

### 2. 修饰键

实际代码：

- `MacTapContext.modifierDown` 先用 `event.flags` 排除已经不该按下的侧，再用 `CGEventSource.keyState(.hidSystemState, key:)` 区分左右修饰键。这样左右 Shift 同时按住时，释放一侧不会被聚合 flag 误判成仍按下。
- `MacCaptureReducer` 继续按物理侧维护 held；重复 flagsChanged 去重，不把另一侧的聚合状态当成当前侧状态。
- `MacInputEventBuilder` 的 `flagsChanged` 事件按 held 重新计算 Shift/Control/Option/Command，并合并 Caps Lock；不再只写 `event.flags` 的原始值。

验收边界：

- 真实左右修饰键、Caps Lock、Input Source 切换组合需要在目标应用和输入法中验收。
- 修饰键在按压中撤权、断连、路径切换时仍由既有 execution thread 的 held 释放批次处理；本批没有改变该释放顺序。

### 3. 缩放与滚动

实际代码：

- `MacInputEventBuilder.scroll` 显式设置 `CGEvent.location = point`，滚动事件绑定到目标光标所在窗口，而不是事件源默认位置。
- 连续滚动继续同时写 `scrollWheelEventIsContinuous`、`pointDelta` 和 16.16 `fixedPtDelta`；小数余量按轴保留，不把四次 0.25 合成一次超大整数。
- 大累计滚动不再因为单轴超过 32767 让整批失败。连续滚动按 32767、离散滚动按 1000 拆分；拆分批仍保持顺序和余量，避免因为一个滚动值触发无关按键的 emergency release。
- 显示坐标仍使用 `CGDisplayBounds` 的 Quartz 逻辑点；`InputDisplayBounds` 的 clamp、anchor 和 relative motion 使用同一坐标系，未新增像素/点混算。

验收边界：

- Pinch/magnify 缩放不在现有语义事件里，未新增 wire 事件，因此没有伪造 Command+加减号。
- 连续滚动 phase/momentum 没有 wire 字段，未伪造 began/ended；真实触控板惯性需要后续协议能力或平台侧完整验收。
- 源端自然滚动/目标端自然滚动、Retina 与非 Retina 混排、滚动加速度曲线未在本批固定；当前保持同一数值语义，需实机确认方向和距离。
- 超过 64 个滚动分片的极端累计值会按非法坐标失败并由上层撤权，不静默丢弃。

### 4. 事件位置语义

实际代码：

- `MacInputEventBuilder` 对 anchor 和 motion 统一 clamp 到调用方提供的显示 bounds；负坐标和多显示器全局坐标继续可用。
- 鼠标移动/拖动事件显式写 `mouseEventButtonNumber`，拖动类型由当前 held 的最小按钮决定。
- 滚动事件显式写 location；鼠标事件使用 `mouseCursorPosition: point`。
- 所有合成事件写单调 `CGEventTimestamp`，避免同批事件使用零或陈旧时间戳导致 IME/应用排序异常。

验收边界：

- Quartz 全局点、Retina backing scale、显示器旋转和窗口层级需要真实多显示器验收；本批没有改显示描述 wire。
- 事件位置不等于窗口接收证明；`CGEvent.post` 仍没有投递回执。

### 5. 权限与 Secure Event Input 撤销

实际代码：

- 新增 `MacInputEnvironment`：非提示式读取 `AXIsProcessTrusted()`、`CGPreflightListenEventAccess()`、`CGPreflightPostEventAccess()`、`IsSecureEventInputEnabled()` 和当前 Caps Lock。没有 `AXIsProcessTrustedWithOptions`、`CGRequest...` 或任何会弹 TCC/系统设置提示的调用。
- `MacInputCapture.start` 和 10 ms timer 使用 `captureBlocker`；Accessibility/Input Monitoring 撤回映射为 `.permissionRevoked`，Secure Event Input 映射为 `.secureInput`。capture 关闭后由既有 owner 停止 source、发送 Release 并等待 target 释放。
- `MacCGEventSink.apply` 在批前检查 `postBlocker`，每个事件前再检查 secure input 和 `CGPreflightPostEventAccess()`；失败抛出 `MacInputError.secureInput` 或 `.permissionDenied`，由 execution thread 走 revoke + emergency release。
- `NativeInputTarget.receive` 在解码/入队前检查 `canPost`；不满足时同步 `revokeLocally(.permissionRevoked)`，不把 payload 交给线程。
- `NativeInputTarget.run` 的 Request 在创建 executor 前检查环境；不能 post 时返回 `denied(permissionDenied)`。Renew 前检查环境，目标端 10 ms monitor 也会撤回空闲 lease。

验收边界：

- wire 的 `InputRevocation` 没有 `secureInput` 原因；目标端因 Secure Event Input 撤权时仍发送 `.permissionRevoked`，本地 capture 侧才有 `.secureInput` 停止原因。没有为了这个本地原因扩展 wire。
- 系统撤销权限后 `CGEvent.post` 是否仍能提交 release 由 OS 决定；`emergencyRelease` 会尝试并报告不确定，不把 held 清空当作物理释放成功。
- TCC 授权/撤回、Secure Event Input 开关、锁屏/睡眠需要用户实机验收；本批没有打开权限或系统设置。

### 6. CGEvent 源加速、按钮与按压释放

实际代码：

- `MacTapContext` 保持 `mouseEventDeltaX/Y` 的源端逻辑位移；接收端累加后以绝对坐标定位，没有第二次硬件加速。集成审查撤掉了改读 unaccelerated 字段的方案，避免丢失源端指针速度语义。
- private `CGEventSource` 设置 `localEventsSuppressionInterval = 0`，避免每次合成后 250 ms 抑制目标 Mac 的真实硬件；没有修改全局鼠标加速设置。
- `MacInputEventBuilder` 按系统 `com.apple.mouse.doubleClickThreshold`（无值时 0.5 s）和同按钮/近位置生成 `mouseEventClickState`，支持双击/三击识别；按钮 down/up 都写 clickState。
- 鼠标按钮 0–31 按既有 `InputControl.button` 映射；按钮释放、修饰键释放和 emergency release 仍由 sink 的独立 `submittedHeld` 跟踪。
- 所有事件带独立合成 marker；capture 继续过滤 marker，避免回环。

验收边界：

- 源端逻辑 delta 在不同鼠标驱动、拖动和显示器缩放下的实际距离仍需真实硬件验收；没有运行加速度曲线测试。
- 双击阈值读取的是全局偏好；应用自定义点击间隔、跨设备拖拽和按钮 4+ 的语义需要实机验收。
- `CGEventSource` 的键盘类型/事件抑制是平台 API 行为，不等于输入法或目标应用已经消费事件。

## 编译结果

已执行并通过：

```bash
swift build --package-path native/macos --product DeskFuseCore
swift build --package-path native/macos --product deskfuse-input-platform-poc
swift build --package-path native/macos --product DeskFuseNativeApp
```

结果：三个目标均构建通过。`deskfuse-input-platform-poc` 直接依赖 `DeskFuseCore`，覆盖本次新增的输入环境、capture reducer 和 sink 构造代码；`DeskFuseNativeApp` 覆盖 App/AppSupport/Core 的完整产品编译。

收尾期间共享工作区里另一个并行剪贴板改动曾短暂导致 `ClipboardCaptureWorkerClient.swift` 缺少 `markers` 参数、全 App 编译失败；该文件不在本次输入范围，本批未修改它。并行改动落定后重新执行，全 App 构建通过。

## 未做与仍需验收

- 未运行 `swift test`、任何 POC、App、CGEvent 注入、全局 tap、TCC 授权、系统设置或真实键鼠。
- 未提交、未发布、未改 `Package.swift`/Transport/DevicesModel/History/Settings/MouseProfile。
- 仍需用户实机验收：双 Mac Caps Lock 初始状态、JIS/ISO 键、中文/日文输入法、Secure Event Input 撤权、权限撤回后的释放、Retina/多显示器滚动方向与距离、双击/三击、按钮 4+、滚轮惯性、Fn/媒体键不支持提示。
