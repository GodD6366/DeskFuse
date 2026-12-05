# DeskFuse v2 原生架构与开发方案

> 状态：评审修订稿（2026-11-21）；原生化方向保留，协议尚未冻结，平台能力与性能目标待 PoC 验证。
>
> 定位：不兼容 v1 网络协议；最终 v2 客户端及发行构建不依赖 Rust、Go 或共享 WebView。正确性、故障恢复和可升级性是性能优化的前提。

## 架构方向与验证边界

| 维度 | 方案 | 依据文档 |
|---|---|---|
| 客户端技术栈 | 一期 macOS 15+（arm64 / x86_64）：Swift 6 + AppKit/SwiftUI；二期 Windows 11 23H2+（x64 / ARM64）：C++23 + Win32 / WinUI 3 | [ADR-001](ADR-001-native-per-platform-no-rust.md) |
| 传输与安全 | 主／大流量 QUIC 连接隔离拥塞窗口，P-256 mTLS，首次配对由对端弹窗允许，后台保留完整SPKI pin；TCP 支持配对及业务降级 | [ADR-002](ADR-002-quic-mtls-transport-and-vpn-bypass.md) |
| 输入正确性 | 租约、状态屏障、累计位移／滚动、可靠转换锚点；热切失败时撤权并释放输入，不承诺拖动无缝延续 | [协议草案](PROTOCOL_SPEC.md) |
| 进程与内存 | macOS 主 App + HAL，专用输入线程；Windows Service + 实际用户 Session 内代理／UI + VAD；内存预算实测后冻结 | [ADR-003](ADR-003-process-model-and-memory-reclamation.md)、[ADR-006](ADR-006-windows-session-and-privilege-boundaries.md) |
| 鼠标自定义 | HID++ 按型号／连接方式验证能力与崩溃恢复；发送原始控制事件，由受控端按应用规则解析意图 | [ADR-004](ADR-004-hidpp-mouse-and-intent-sync.md) |
| 剪贴板 | 小文本内联、大内容按需拉取；不可变快照、限时渲染、本地缓存、离线状态和文件引用物化 | [ADR-005](ADR-005-clipboard-lazy-fetch-and-local-store.md) |
| 音频 | 双向虚拟麦克风，QUIC 常态拟用 Opus 5ms / 48kHz，端到端目标 <20ms；TCP 独立降级预算 | [协议草案](PROTOCOL_SPEC.md)、[开发计划](DEVELOPMENT_PLAN.md) |
| 工作流 | Trigger → Conditions → Actions 的轻量规则引擎；远端触发受本地授权约束 | [词汇表](GLOSSARY.md) |
| 迁移与发行 | 先并存、验证、迁移与发布工具替换，后删除旧工作区；保留 v1 维护和回退路径 | [ADR-007](ADR-007-migration-and-release-contract.md) |

## 分期范围

- **Phase 0A**：验证会改变架构的假设，包括双 Mac 与最小 Windows 互操作端、输入故障模型、剪贴板超时、HID++ 强杀恢复及内存基线。
- **Phase 0B**：根据 PoC 冻结最小协议与状态机；扩展能力逐项补充合同，不预先冻结全部业务。
- **一期 macOS 闭环**：剪贴板与历史（含本地 OCR）、文件／文件夹传输、跨屏键鼠、多网卡、虚拟麦克风、已验证鼠标能力和工作流。经过迁移与发行阶段后才能发布。
- **二期 Windows 完整客户端**：与一期互操作；管理员窗口、UAC 安全桌面、锁屏分别验收，失败项不得宣称支持。
- **二期扩展**：手机 LAN Web 文件传输、Shelf、macOS 远程桌面与远程应用已实现；Windows RemoteApp 保留在 v1。扩展不阻塞基础能力验收。

## 架构全景

```mermaid
flowchart TB
    Spec["spec/（Phase 0B 建立）<br/>协议、状态机、黄金向量"]
    subgraph Mac["macOS 主 App + HAL"]
        MacUI["AppKit / SwiftUI"]
        MacCore["Swift 引擎 / 网络 / 存储"]
        MacInput["专用输入线程 / HID++"]
        MacHAL["coreaudiod 托管 HAL"]
        MacUI --- MacCore
        MacCore --- MacInput
        MacCore -. "共享内存 PCM" .-> MacHAL
    end
    subgraph Win["Windows 服务 + 用户会话代理"]
        WinSvc["Session 0 Service<br/>网络 / 信任 / 路由"]
        WinAgent["实际活动 Session 内代理<br/>输入 / 剪贴板 / 前台应用"]
        WinUI["用户 UI / 托盘"]
        WinSecure["可选安全桌面代理<br/>独立授权与 PoC 门禁"]
        WinVAD["VAD / WASAPI 桥接"]
        WinSvc -. "认证 IPC" .-> WinAgent
        WinAgent --- WinUI
        WinSvc -. "认证 IPC" .-> WinSecure
        WinAgent --- WinVAD
    end
    Spec -. "合同与互操作" .-> MacCore
    Spec -. "合同与互操作" .-> WinSvc
    MacCore <== "mTLS QUIC / TCP 降级" ==> WinSvc
```

## 阅读顺序与证据

1. [完整开发方案与验收门禁](DEVELOPMENT_PLAN.md)
2. [协议草案与输入状态机](PROTOCOL_SPEC.md)
3. [统一词汇表](GLOSSARY.md)
4. 原生界面：[Liquid Glass 呈现稿](../../design/glass/README.md)；实现契约见 [历史窗口](../../DeskFuseApp/DESIGN.md) 与 [设备窗口](../../DeskFuseApp/DEVICES_DESIGN.md)
5. 上表对应 ADR（001–007）

文档中的目标不代表已经实测通过；PoC 需记录系统／硬件版本、命令、原始结果和失败边界。2026-11-22 已开始 Phase 0A，已交付独立 Swift 6 包、输入故障模型、P-256 身份/配对模型和 TCP/QUIC 单机 mTLS PoC，详见 [开发状态](IMPLEMENTATION_STATUS.md) 和 [开发入口](MACOS_DEV_GUIDE.md)。完整平台 PoC 尚未验收，也没有建立冻结后的 `spec/`。文档修订不授权删除旧源码、移动 tag、发布或修改生产配置。
