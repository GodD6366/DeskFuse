# DeskFuse v2 原生架构与开发方案

> 当前实现以 main 的构建目标与双端互操作测试为准。ADR 保留决策背景和未落地的设想。平台能力与性能需要独立验收，详见 [Windows 实现边界](WINDOWS_IMPLEMENTATION.md)。
>
> 定位：不兼容 v1 网络协议；最终 v2 客户端及发行构建不依赖 Rust、Go 或共享 WebView。正确性、故障恢复和可升级性是性能优化的前提。

## 架构方向与验证边界

| 维度 | 方案 | 依据文档 |
|---|---|---|
| 客户端技术栈 | macOS 14+（arm64 / x86_64）使用 Swift 6 + AppKit/SwiftUI，Windows 11 x64 使用 C++23 + WinUI 3 | [ADR-001](ADR-001-native-per-platform-no-rust.md) |
| 传输与安全 | macOS 支持 QUIC 与 TCP，Windows 支持 MsQuic 主动连接与 TLS over TCP 回退。直接配对需确认，网内成员引入遵循本地排除策略，业务连接校验完整 SPKI pin | [ADR-002](ADR-002-quic-mtls-transport-and-vpn-bypass.md) |
| 输入正确性 | 租约、状态屏障、累计位移／滚动、可靠转换锚点；热切失败时撤权并释放输入，不承诺拖动无缝延续 | [协议草案](PROTOCOL_SPEC.md) |
| 进程与内存 | macOS 主 App、专用输入线程、按需辅助进程与虚拟麦克风 HAL。Windows 在普通用户会话内加载原生核心，服务分层仍为设想 | [ADR-003](ADR-003-process-model-and-memory-reclamation.md)、[ADR-006](ADR-006-windows-session-and-privilege-boundaries.md) |
| 鼠标自定义 | HID++ 按型号／连接方式验证能力与崩溃恢复；发送原始控制事件，由受控端按应用规则解析意图 | [ADR-004](ADR-004-hidpp-mouse-and-intent-sync.md) |
| 剪贴板 | 小文本内联、大内容按需拉取；不可变快照、限时渲染、本地缓存、离线状态和文件引用物化 | [ADR-005](ADR-005-clipboard-lazy-fetch-and-local-store.md) |
| 音频 | 双向虚拟麦克风，QUIC 常态拟用 Opus 5ms / 48kHz，端到端目标 <20ms；TCP 独立降级预算 | [协议草案](PROTOCOL_SPEC.md) |
| 工作流 | Trigger → Conditions → Actions 的轻量规则引擎；远端触发受本地授权约束 | [词汇表](GLOSSARY.md) |
| 首次启动与发行 | 1.0 首次启动直接使用原生存储，macOS 按权限状态决定是否展示引导 | [ADR-007](ADR-007-first-launch-and-release.md) |
| Windows 远程桌面 | 普通桌面使用 GDI + Media Foundation 原生串流，保留 RDP 回退。WGC 与 RemoteApp 仍待验证 | [ADR-008](ADR-008-windows-native-remote-desktop.md) |

## 当前运行边界

- [锁屏跨屏键鼠](LOCK_SCREEN_INPUT.md) 沿用键鼠共享授权。Mac 仅保留当前主控的受限连接，Windows 在跨屏前请求亮屏并检查桌面可用性。系统锁屏输入仍需分平台验收。
- 双端独立实现协议。设备身份、连接绑定、拓扑和输入租约按对端核验。Windows 选择主设备时保留其他连接，并释放不再有效的输入。
- 剪贴板自动捕获复用同一快照的指纹。系统回读、远端回写判断、用户主动复制和传输完整性校验各有独立语义。
- 文件直发、剪贴板文件引用和暂存抽屉有不同的目标位置及生命周期。可选通道失败只关闭对应功能，主连接继续服务其他功能。
- Windows 服务、独立桌面代理和安全桌面属于 ADR-006 的设计范围。当前普通用户进程不据此获得管理员窗口或安全桌面能力。

```mermaid
flowchart TB
    MacUI["AppKit / SwiftUI"] --- MacCore["Swift 核心与应用服务"]
    MacCore --- MacInput["输入线程 / HID++"]
    MacCore --- MacHelpers["OCR / 剪贴板等辅助进程"]
    MacCore -. "共享内存 PCM" .-> MacHAL["coreaudiod 托管 HAL"]
    WinUI["WinUI 3"] --- WinCore["进程内 C++ 核心"]
    WinCore --- WinPlatform["Win32 平台适配"]
    MacCore <== "跨端 mTLS over TCP" ==> WinCore
    Tests["Swift 与 C++ 互操作测试"] -.-> MacCore
    Tests -.-> WinCore
```

## 阅读顺序

1. [协议草案与输入状态机](PROTOCOL_SPEC.md)
2. [统一词汇表](GLOSSARY.md)
3. [原生开发入口](MACOS_DEV_GUIDE.md)
4. [原生界面设计系统与交互契约](../../DESIGN.md)
5. 上表对应 ADR（001–008）

早期 Phase 0A 阶段性 PoC 原始日志与历史批次记录已从工作树归档至 Git 历史，不再作为并行文档维护。文档中的目标不代表已经实机双设备验收通过。
