# ADR-008：Windows 原生远程桌面串流

- **状态**：方案已确定，待 Windows 实机 PoC
- **日期**：2026-12-12
- **范围**：Windows 作为被控端时的 DeskFuse 原生远程桌面；Windows RemoteApp 不在第一阶段闭环

## 1. 决策摘要

Windows 不再把 RDP 作为 DeskFuse 远程桌面的唯一实现。新增 Windows Host 端原生桌面串流，沿用现有 DF2VIEW1 独立 View 流、mTLS 主连接、远程控制包和输入租约；RDP 在第一阶段保留为兼容 fallback，不作为 DeskFuse 主路径。

推荐技术栈：

| 能力 | 方案 |
| :--- | :--- |
| 屏幕采集 | Windows.Graphics.Capture（WGC），按物理显示器采集 |
| 画面编码 | Media Foundation 硬件 H.264；编码器不可用时显式关闭 Host 能力，不偷偷切高 CPU 编码 |
| 传输 | 现有主连接上的独立 Remote View Data Stream；QUIC 与 TCP 使用相同帧和状态机 |
| 输入注入 | 现有 SendInput 平台层，补齐显示器坐标、DPI、鼠标、滚轮、键盘和系统快捷键映射 |
| 光标 | Windows Host 单独发送光标形状、热点和位置，不把光标绘制进视频帧 |
| 权限边界 | 先支持当前登录用户的普通桌面；管理员窗口、UAC Secure Desktop、锁屏和跨用户会话默认拒绝 |
| RemoteApp | 后续使用 WGC 按窗口捕获；第一阶段不引入虚拟显示器或 RDP RemoteApp |

## 2. 背景与现状

当前 Windows 客户端已经具备以下基础：

- native/windows/src/app/remote_view.cpp 已实现 Windows 端远程画面窗口和 H.264 / Media Foundation 解码。
- native/windows/src/app/engine.cpp 已协商 capRemoteView，并通过独立数据流收发远程 View 数据。
- DeskFuseCore/RemoteComputer/RemoteViewWire.swift 已定义 RemoteControlPacket、视频帧、桌面/虚拟桌面/应用会话和输入事件。
- Windows 平台层已有 SendInput 键鼠注入和输入释放路径。
- macOS 已有 ScreenCaptureKit + VideoToolbox 的 Host 端远程桌面/远程应用实现。

当前缺口是方向不对称：Windows 能接收并显示 Mac 桌面，但 Windows 作为 Host 时没有 WGC 采集、Media Foundation 编码、帧调度和 Host 端控制包处理。因此协议互通测试通过，不能代表 Windows 被控桌面已经可用。

当前提交已完成 W1 的第一版闭环：Windows 普通桌面使用 BitBlt 采集、Media Foundation H.264 编码和 SendInput，协议与会话层按本 ADR 接入。WGC 采集后端仍保留为后续替换项，Windows 端仍不提供虚拟显示器或 RemoteApp，且当前 Windows 实机画面、编码和输入尚未完成最终验收。

## 3. 目标与非目标

### 3.1 第一阶段目标

1. Mac 和 Windows 都可以在 DeskFuse 内打开对方的普通物理桌面。
2. Windows Host 支持单显示器和多显示器，保持远端真实排列、分辨率、DPI 和显示器 ID。
3. 鼠标、滚轮、键盘、文本提交和已定义系统快捷键在 Windows 普通桌面正确执行。
4. 视频拥塞、解码失败或关闭不能撕毁主连接、剪贴板、文件传输或键鼠共享。
5. 主连接断开、窗口关闭、权限变化和 Host 进程退出时释放所有输入状态。
6. 旧客户端遇到新 Remote View 扩展时保持前向兼容。

### 3.2 非目标

- 第一阶段不支持锁屏、登录界面、UAC Secure Desktop、Ctrl+Alt+Del、安全桌面或跨用户会话。
- 第一阶段不做 Windows 虚拟显示器，不依赖 RDP 虚拟通道，不安装显示驱动。
- 第一阶段不做 Windows RemoteApp；远程应用单独进入下一阶段。
- 不把关闭防火墙、降低 UAC 或以管理员权限运行作为验收前提。
- 不引入 Rust、Go、WebView、VNC 或第三方远程桌面服务作为核心实现。

## 4. 系统架构

数据路径为：

Windows Graphics Capture → D3D11 纹理 → Media Foundation H.264 → DF2VIEW1 独立流 → macOS RemoteComputerSession → VideoToolbox 解码显示。

反向控制路径为：

macOS RemoteControlPacket → DF2VIEW1 控制包 → Windows Engine → 坐标/DPI 校验 → WindowsRemoteInputExecutor → SendInput。

新增 WindowsRemoteHost 组合层，由 Engine 持有，但 UI 不直接操作平台对象：

| 组件 | 职责 | 线程约束 |
| :--- | :--- | :--- |
| WindowsDisplayEnumerator | 枚举显示器、DPI、工作区、旋转和稳定 ID | Engine 线程调用，发布不可变快照 |
| WindowsGraphicsCaptureHost | 创建 WGC item、frame pool 和 capture session | 独立 capture/COM 线程，关闭要等待完成 |
| WindowsRemoteVideoEncoder | 编码 BGRA/NV12 帧，维护关键帧和参考关系 | 独立 encoder 线程，有界输入队列 |
| WindowsRemoteViewSession | 维护 session、显示器、质量、暂停、关键帧和关闭原因 | Engine 线程，不持有 HWND 或 COM 对象 |
| WindowsRemoteInputExecutor | 校验并执行鼠标、键盘、滚轮和文本事件 | 实际登录用户 Agent 线程 |
| WindowsCursorProvider | 获取光标形状、热点和位置 | 不阻塞视频帧 |

正式 Service + Desktop Agent 的拆分继续遵循 ADR-006。本方案的普通桌面 PoC 不能宣称已支持 Service、UAC 或锁屏。

## 5. 会话与协议设计

### 5.1 能力协商

继续使用 capRemoteView 表示 Remote View 协议能力，但新增能力详情区分：

- remoteViewAvailable：当前主连接可以打开远程 View。
- remoteDesktopHostAvailable：本机普通桌面采集探针通过，当前 Session/权限允许作为 Host。
- remoteAppHostAvailable：RemoteApp 专用能力，第一阶段固定为 false。

新能力使用独立 capability bit 或版本化 capability detail，不能复用旧 bit 的含义。旧客户端只看到 capRemoteView 时继续按已有桌面串流工作；未知 detail 被忽略。

### 5.2 Remote View 数据流

保持现有 DF2VIEW1 header 和独立 Data Stream：

1. Viewer 发送 startDesktop(sessionID, displayID, quality)。
2. Host 校验 session 绑定、显示器 ID、本地权限和当前会话；失败只返回 View failure，不关闭主连接。
3. Host 创建 capture、encoder 和 stream 绑定，先发 surface 元数据，再发关键帧。
4. 后续视频帧使用现有 RemoteStreamFrame；帧引用只能指向仍在发送队列中的已确认参考帧。
5. Viewer 的 requestKeyFrame、updateQuality、setStreamPaused、stop 只作用于对应 session。
6. Data Stream RESET、FIN、编码器错误、屏幕锁定或权限撤回时关闭 View session 并释放资源；主连接保持可用。

### 5.3 第一阶段控制包

复用 RemoteControlPacket，只启用 listDisplays/displays、startDesktop/surface、mouse、scroll、key、textCommit、systemShortcut、releaseInput、requestKeyFrame、updateQuality、setStreamPaused、stop 和 failure。

Windows Host 暂不接受 startVirtualDesktop、startApplication、resizeVirtualDisplay、focusAppWindow 等虚拟显示器和 RemoteApp 操作。未知可选业务包返回会话级 failure 或忽略，不能关闭主连接。

## 6. 采集、编码与背压

### 6.1 WGC 采集

- 目标后端按显示器创建 GraphicsCaptureItem，不把多个显示器拼成一个不可控大画布。当前 W1 使用等价的 BitBlt 单显示器 fallback，以先闭环协议、编码和输入；WGC 替换不改变 Remote View 合同。
- 使用 Direct3D11CaptureFramePool，优先 BGRA8；设备支持时通过 GPU 纹理直接交给 Media Foundation，避免每帧 CPU 回读。
- 处理显示器热插拔、DPI/旋转变化和 capture item 重建；变化期间暂停发送并发出新的 surface 与关键帧。
- FramePool 使用固定上限。编码器忙时丢弃旧的未编码帧，只保留最新帧；不允许无限积压。
- WGC、D3D11 或权限初始化失败时，能力探针返回明确原因，不伪造黑屏流。

### 6.2 Media Foundation 编码

- 首选硬件 H.264 MFT，NV12 输入，AVCC 输出，与 macOS VideoToolbox 的 RemoteStreamFrame 封装对齐。
- 首帧、请求关键帧、分辨率变化、质量变化和参考帧丢失都触发关键帧。
- 每个 session 独立 encoder state；编码器异常只关闭本次 session。
- 质量预设沿用 macOS 的原画/高清/流畅语义，Windows 映射为分辨率、帧率、码率和关键帧间隔；映射表写入协议测试。
- 第一阶段目标：普通桌面 1920×1080、30 fps、局域网端到端 P95 延迟不超过 100 ms。

### 6.3 背压

- Remote View 使用独立有界队列；视频帧不能阻塞 Control、InputControl、Clipboard 或 Bulk。
- 队列接近上限时先丢未发送 delta frame，再生成新的关键帧；绝不发送引用已丢弃参考帧的增量帧。
- 发送窗口耗尽时降低帧率或跳帧，不扩大进程级无限缓存。
- 关闭 session 按停止 capture、停止 encoder、清空队列、关闭 stream、释放 input lease 的顺序执行，且每一步幂等。

## 7. 输入与权限边界

Viewer 发送远端逻辑坐标和显示器 ID，Host 结合当前显示器快照转换为 Windows 虚拟屏幕像素坐标：

viewer logical point → selected display logical bounds → Windows physical pixel bounds × effective DPI scale → SendInput absolute coordinate [0, 65535]

坐标快照带 revision。Host 发现 revision 过期、显示器不存在、坐标非有限或超出边界时拒绝事件并请求最新布局，不能静默落到主显示器。

- key down、key up、鼠标按钮和修饰键按 session/lease 绑定。
- releaseInput、View stop、Data Stream RESET、主连接关闭、权限撤回、Agent 退出都会幂等释放全部输入。
- SendInput 返回数量不足时记录 Win32 错误，立即释放 lease，并向 Viewer 发送 inputRejected。
- 第一阶段不承诺管理员窗口、跨用户窗口、UAC 或锁屏输入；Host 和 UI 必须显示普通桌面限制。

## 8. RemoteApp 后续方案

RemoteApp 不与 Windows 原生远程桌面混在第一阶段，因为 Windows 没有与 macOS CGVirtualDisplay 等价且可无安装运行的公开用户态 API。

后续优先评估 WGC 按窗口捕获，而不是先做虚拟显示器：

1. 通过 HWND 创建 GraphicsCaptureItem。
2. Host 维护窗口标题、图标、DPI、边界、最小化/关闭和跨显示器状态。
3. Viewer 用现有 startApplication 建立独立 session，窗口变化映射到 capture 尺寸。
4. 输入以窗口客户区坐标注入，窗口激活使用受限的 SetForegroundWindow/输入队列策略。
5. 应用关闭、窗口句柄变化或权限边界变化时结束 session。

特殊硬件覆盖层、受保护内容、管理员窗口和部分系统窗口可能无法捕获。只有真实应用矩阵通过后，才把 Windows RemoteApp 标为支持。若最终要求应用运行在独立屏幕，再以独立 ADR 评估 Windows Indirect Display Driver 或其他虚拟显示方案。

## 9. 错误与可观测性

统一错误类别：

| 类别 | 示例 | 行为 |
| :--- | :--- | :--- |
| permissionDenied | 未授权屏幕捕获、当前桌面不可共享 | 关闭本次 session，主连接保持 |
| captureUnavailable | WGC/Direct3D 初始化失败、显示器消失 | 重建一次；仍失败则 session failure |
| encoderUnavailable | 无可用 H.264 MFT、设备丢失 | 关闭本次 session，不回退无限 CPU 编码 |
| staleLayout | 显示器 revision 不一致 | 请求布局并暂停输入，不能猜坐标 |
| inputRejected | SendInput 部分失败、权限不够 | 全量释放输入并关闭 lease |
| streamCongested | Remote View 队列达到上限 | 丢帧/降帧，必要时请求关键帧 |
| sessionClosed | Viewer 关闭、断线、超时 | 回收 capture/encoder/stream/input |

日志记录 device ID 前缀、session ID、display ID、capture 尺寸、编码器类型、码率、发送/丢弃帧数、关键帧请求数、队列高水位、输入释放原因和错误码。禁止记录键盘内容、剪贴板正文、屏幕帧和凭据。

## 10. 实现分期

### Phase W0：平台探针

- Windows 真实机器验证 WGC 单显示器采集、D3D11 设备、Media Foundation H.264 硬件编码和 SendInput 普通桌面输入。
- 记录 Windows 版本、GPU、编码器、DPI、屏幕数量、权限、捕获帧率和编码延迟。
- 形成硬件支持矩阵，不用“开发机能跑”替代实机覆盖。

### Phase W1：单显示器闭环

- 新增 Host capture/encoder/session 模块。
- Mac Viewer 打开 Windows 桌面，完成画面、点击、键盘、滚轮、暂停、关键帧、关闭和断线回收。

### Phase W2：多显示器与恢复

- 支持布局、DPI/旋转、热插拔和窗口尺寸变化。
- QUIC 与 TCP 分别验证；Remote View 异常不能撕毁主连接。
- 覆盖进程强杀、锁屏/解锁和网络断开恢复。

### Phase W3：正式 Windows 架构接入

- 将 Host capture/input 绑定到实际登录 Session 的 Desktop Agent。
- 按 ADR-006 验证 Service/Agent IPC、session epoch、用户 SID 和会话切换。
- 安全桌面能力继续默认关闭，直到单独 PoC 通过。

### Phase W4：Windows RemoteApp 评估

- 先做 WGC 按窗口 PoC 和应用矩阵。
- 只有按窗口方案无法满足产品目标时，才提交虚拟显示器独立 ADR。

## 11. 测试与验收

### 11.1 单元与协议

- Remote View header、控制包、视频帧、错误码和未知扩展 round-trip。
- QUIC/TCP 独立 View stream 的 OPEN/DATA/FIN/RESET、窗口耗尽和主连接隔离。
- 关键帧/增量帧参考关系、丢帧重建和队列上限。
- 显示器布局、DPI、旋转、负坐标、热插拔和 stale revision。
- 修饰键、鼠标按钮、滚轮累计、重复 release 和迟到事件。

### 11.2 Windows 实机矩阵

| 场景 | 第一阶段要求 |
| :--- | :--- |
| Windows 11 普通桌面 | 必须通过 |
| 单显示器 100%/125%/150% DPI | 必须通过 |
| 多显示器、负坐标、不同 DPI | 必须通过 |
| Intel/AMD/NVIDIA 编码环境 | 至少覆盖两类，缺失项标明未验证 |
| 屏幕锁定/解锁 | 不捕获凭据，恢复后重新授权或关闭 session |
| UAC/管理员窗口 | 明确拒绝或单独标记未支持 |
| 网络断开、主连接重连 | 不残留输入，Remote View 可重新打开 |
| Windows 客户端强杀 | Mac 端收到关闭/超时，主连接可恢复 |
| Remote View 队列拥塞 | 不阻塞剪贴板、文件和键鼠主链路 |

### 11.3 通过门槛

- swift test --no-parallel 远程相关测试全部通过。
- Windows CMake dfw-tests、deskfuse-devhost 和协议互通测试全部通过。
- Windows 实机完成 Mac → Windows 桌面画面、鼠标、滚轮、键盘、文本提交和关闭验收。
- QUIC 与 TCP 各完成一次 View stream 断线/恢复测试。
- 主连接、剪贴板、文件传输和键鼠共享在 Remote View 失败后仍保持可用。
- 管理员窗口、锁屏、UAC、RemoteApp 等未通过项目必须在 UI 和发布说明中明确标为未支持。

## 12. 风险与取舍

| 风险 | 处理 |
| :--- | :--- |
| WGC 对特殊窗口或受保护内容不可捕获 | 普通桌面先闭环；按窗口 RemoteApp 单独建兼容矩阵 |
| 硬件编码器差异 | 启动探针报告能力；无能力时关闭 Host capability，避免隐式高 CPU |
| DPI/多显示器坐标错位 | 所有输入携带 display/layout revision；过期即拒绝并重新同步 |
| 视频拥塞拖垮主连接 | 独立 Data Stream、有界队列、丢帧和关键帧重建 |
| Windows 权限边界扩大 | 普通桌面默认允许，管理员/UAC/锁屏单独 capability 和单独验收 |
| 旧版本互操作 | 只新增 capability/detail 和可忽略业务包，不改变既有 DF2VIEW1 语义 |
| Windows 原型当前 TCP-only | W1 可先 TCP 闭环，W2 必须补 QUIC；发布前不能宣称完整 v2 支持 |

## 13. 结果

采用本方案后，DeskFuse 在普通 Windows 桌面上不再依赖 RDP；macOS 和 Windows 共用同一套 Remote View 会话、输入和错误语义。RDP 仍作为特殊权限场景或原生串流不可用时的 fallback。Windows RemoteApp 独立排期，第一阶段不承诺双端 RemoteApp 对称支持。
