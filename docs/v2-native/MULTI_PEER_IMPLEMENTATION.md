# 多 Peer Main 与跨设备输入实现

## 结论

原生 App 现在可以同时保持最多 8 台已信任设备的 main 会话。每台设备拥有独立的 main、剪贴板、文件传输、工作流、远端工作流、音频和鼠标配置 owner；本机键鼠仍由一个显式仲裁器串行管理。跨 peer 自动跨屏会先停止旧 capture、释放旧 peer 的输入 lease、等待 HID helper 恢复，再申请新 peer，最多只有一个 active 控制 lease。

## 结构

- `DevicesPeerSession`：一台 peer 的完整业务 owner。持有自己的 `NativeMainNode`、`ClipboardConnection`/`ClipboardBulkTransport`、`TransferConnection`、`WorkflowSyncConnection`、`NativeWorkflowRemoteConnection`、`NativeAudioConnection`、`MouseProfileConnection`、`NativeInputTarget` 和按需创建的 `NativeInputController`。
- `NativePeerSessionPool`：以 `DeviceID` 为键的有界容器，上限 `8`。同一 peer 只允许一个 session；`createSession` 在达到上限时拒绝新增。屏幕布局最多接受 9 台设备（本机 + 8 个 peer）。
- `DevicesModel`：继续负责身份、发现、配对和信任记录，同时作为唯一输入仲裁器、屏幕布局组合器和 UI 门面。单 main 兼容属性（例如自检使用的 `mainSnapshot`、`clipboardItems`）转发到 primary session，不再承担业务 owner。

## 每个 peer 独立的部分

- main 打开、TCP/QUIC、监听端口、自动重连计划、持续退避重试计数和自动线路选择。
- 剪贴板接收许可、自动同步、Offer/批量通道和错误状态。
- 文件接收许可、下载/继续/清理、发送快照。
- 工作流目录同步、远端规则授权、触发/取消、结果文件共享。
- 音频发送/接收许可与音频会话；默认全部关闭。
- 鼠标配置连接与 HID++ intent 上下文。
- 输入目标 lease（是否允许该 peer 控制本机）及其远端显示器拓扑。

睡眠/锁屏/用户切换会关闭所有 peer 的 main 与业务 owner；恢复后每个 session 只按自己的 `automaticReconnect` 和计划重试。解除配对只退休对应 peer，不影响其他 main。

## 输入仲裁

本机同一时间只有一种键鼠身份：

- `.armed`：开启自动跨屏但尚未进入远端。
- `.receive(peer)`：接收某一台 peer 的控制。
- `.control(peer)`：本机控制某一台 peer。

输入栈 lease 只有一份 `NativeInputStackLease`，由 `inputStackOwner` 明确归属。不会为每台 peer 各建一份 v1 flock。

### 进入与跨 peer 切换

1. 停止本地 `MacInputCapture`。
2. 对旧 `NativeInputController` 发送 release。
3. 等待旧 lease 进入 `idle`/`closed`，同时等待 `MouseHardwareModel.helperRunning == false`，释放 HID helper。
4. 确认旧 owner 仍是 `.control(old)` 后，把同一个输入栈 lease 的 owner 改为 `.control(target)`。
5. 向 target 申请 display lease，收到 `grant` 后 `begin`，最后才启动新的 capture。

任何一步超时、被拒绝或输入栈归属变化，都会停在本地：不启动 capture，不申请第二个 peer 的 lease。不会出现两个 active 控制 lease。

同一 peer 内切换显示器仍走“释放再申请”的 barriers；跨 peer 切换额外处理 HID helper 恢复。

### 本机接收

每台 peer 都有自己的 `NativeInputTarget`，但只有 `receiveOwner` 的那一台允许 `setAllowed(true)`。开启第二台前必须先关闭第一台，避免两个本地注入 owner 同时工作。辅助功能权限撤回会同步关闭当前接收并释放 owner。

## 屏幕布局

`ScreenLayout` 本来就以 `(deviceFingerprint, displayID)` 为稳定身份。现在组合时会传入全部 active peer：

- 本机显示器来自 `NSScreen`。
- 每个 active session 提供自己 `targets` lease 声明的远端显示器。
- 已保存但当前未连接的 peer 显示器仍保留在布局中，由 `unavailable` 标为“未连接”。
- 路由决策会把 `unavailable` 当作墙，不会跨入未连接设备。
- 布局编辑器列出设备指纹前缀和“未连接”状态；保存的仍是完整 peer 身份。

## UI

“已保存设备”按 peer 展开：

- 每个 peer 单独显示 main 状态、传输、断开/重连/解除配对。
- 每个 peer 单独显示剪贴板、文件、工作流、远端工作流、音频和输入接收许可。
- 全局“键鼠与跨屏”显示当前正在控制或接收的设备。开始控制按钮位于具体 peer 卡片内，避免操作对象不明。
- 已管理数量显示为 `n/8`。

## 静态验证

本次只执行静态 Swift 6 构建和 diff 检查，不运行 App、测试、网络、helper、权限或硬件：

```sh
swift build --package-path native/macos
git diff --check
```

## 已知边界

- 本机虚拟麦克风是单一 HAL 设备。多 peer 可以建立音频 owner，但 playback 接收由 `audioPlaybackOwner` 串行化；第二台会收到明确提示，而不是争用同一个驱动。
- 本机辅助功能/输入监控仍需要用户在系统设置中授予；代码不会自动弹权限或绕过。
- 配对新增 peer 时最多保留 8 个 session；达到上限需要先解除一台。

本地自动剪贴板同步由协调器串行采集，每个 generation 仅采集一次，再向当时已开启同步的 peer 分发同一 historyID；只保留最新等待代次，各 peer 分发前复核 sync epoch、当前 generation 与会话。避免多个 peer 争用同一个 disposable worker。
