# v2 开发状态与下一门禁

更新：2026-11-22。已进入 **Phase 0A**；当前交付输入确定性模型与独立 Swift 6 开发入口。协议未冻结，v1 源码、安装、数据及发行入口保留。

## 本批交付

- `native/macos/Package.swift`：最低 macOS 15，Swift 6 语言模式，无第三方包或 Rust/Go/WebView 链接。
- `DeskFuseCore/Input/`：单 Target 的租约、session/generation/身份/display/topology 检查；累计四维运动；可靠屏障、快照和撤权释放批次。
- `Tests/`：确定性边界测试与可运行故障 PoC。独立接收器积分核对 1,000 个固定种子、8,000 个 epoch、256,000 个源样本，包含每 epoch 最后 Datagram 丢失、乱序、重复和未来 Motion 先到。
- `interop/run-native-input-poc.sh`：一条命令运行测试与 release 模式 PoC，保存环境、源码 SHA-256、原始日志与 JSON 报告；结束时重新校验源码哈希。

这里的“释放”指模型输出 Release 事件，尚未验证 OS sink 的真实效果。“路径切换”和“进程重启”是状态输入模拟，未拔线、未强杀远端。当前 `spec/` 不存在，PoC 类型、临时边界和日志格式均不构成冻结合同。

## Phase 0A 门禁

| PoC | 当前状态 | 完成所缺证据 |
|---|---|---|
| 原生网络跨栈 | 未开始 | 双 Mac + 最小 Windows MsQuic 端真实 QUIC/TCP 互通、证书失败、Datagram/多流、接口/Link-Local/Bulk |
| 配对 | 未开始 | 完整指纹带外核验、双确认、nonce/context、取消/超时、单边持久化与错误证书 |
| 输入 | **确定性模型已实现；平台 PoC 未完成** | 真实捕获/注入、专用线程与队列、强杀/权限/热切、双 Target 仲裁、两机故障及延迟/吞吐测量 |
| 剪贴板 | 未开始 | macOS provider / Windows 最小窗口壳、限时渲染与所有权/来源离线/文件物化 |
| HID++ | 未开始 | 在手具体型号/连接方式、Feature/Divert、SIGKILL/接收器恢复、官方驱动冲突 |
| 原生资源基线 | 未开始 | AppKit+SwiftUI+网络+SQLite，OCR/窗口生命周期、RSS 与 physical footprint |
| 音频系统边界 | 未开始 | HAL 回环/共享内存重启/安装卸载与 VAD 最小安装评估 |
| Windows 会话权限 | 未开始 | 签名服务/实际 Session 代理、IPC ACL、UIPI/UAC/锁屏、用户/RDP 切换 |

## 当前证据

本机 arm64，macOS 27.3，Xcode 27.2 / SDK 27.2，Swift 6.4.2，编译目标 macOS 15。最低系统、Intel、Windows、两机互操作仍未验证。原始输出与源码哈希见 [本批证据](evidence/2026-11-22-input-model/README.md)。

本批未修改 Rust 工作区、release descriptor 或生产配置，未启动旧客户端、未替换安装、未发布或推送。检查范围为新 Swift 包、PoC 执行入口与变更空白检查。

## 下一开发批次

1. 原生网络最小端：确认 Network.framework 的 QUIC mTLS、Datagram/多流、双连接和 TCP API 边界；同步建立最小 Windows C++23/MsQuic 互操作端。配对身份和 pending/trusted 先保持明确授权边界，不把本模型的 `bindAuthenticatedSession` 当认证实现。
2. 接入真实输入适配器：专用线程、有界队列、单调时钟 timer、CGEvent/HID 及注入失败后的释放；与当前模型输出比较。捕获/注入/时钟测量边界分别留证。
3. 并行于上述开发逐项加入剪贴板、HID++、资源及音频/Windows 系统边界 PoC；“未开始”必须保留到有可运行程序和原始结果。

只有 Phase 0A 架构门禁通过，才进入 Phase 0B 建立 `spec/`、规范二进制/schema/状态序列和两端黄金向量。单机模型通过不提前解锁 Phase 1 或发布。
