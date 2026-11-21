# ADR-001：采用各端纯原生架构并彻底移除 Rust 与共享 WebView

- **状态**：技术方向保留；性能假设待 PoC，移除时序按 ADR-007 执行（2026-11-21）
- **决策者**：项目负责人

## 背景

DeskFuse v1 经历了“Rust 共享核心 + Swift 原生 UI + WinUI 3”向“Go 中间层 + Vue WebView”的混合迁移。以下是原方案记录的背景观察；其中数值尚未附测试环境与原始证据，需在 Phase 0A 重建可复现基线，不能作为框架的固定成本：
1. 空白 WKWebView 底座即带来约 240–290MB 常驻内存税，叠加 Go 进程后空载达 340MB+，违背常驻菜单栏效率工具的极致轻量定位；
2. 剪贴板非激活浮窗（`NSPanel`）、系统 Quick Look、原生拖放（`NSDraggingSource` / OLE）、中文输入法与大列表虚拟化在 WebView 桥接层持续出现边界妥协；
3. 现有实现包含 UniFFI、双构建链、独立服务进程及 JSON-RPC 等边界，需要测量其中的拷贝、调度和序列化成本；这些成本来自具体实现，不是 Rust 语言必然引入的开销，也不能据此推导原生网络 API 天然零拷贝或更快。

本项目的新约束为：**不兼容 v1 网络协议，优先追求最终产品的性能、延迟、内存占用与原生体验；输入正确性、安全配对、故障恢复和可升级性必须先满足。** 原生语言选择不等于已证明性能上限。

## 决策

1. **最终 v2 客户端及发行构建移除 Rust、Go 与 Vue WebView 依赖**。开发期保留旧工作区与 v1 维护路径；替代发布工具、迁移和回退验收完成后再清理，见 [ADR-007](ADR-007-migration-and-release-contract.md)。
2. **各端采用原生语言与框架，实际收益通过同负载基准验证**：
   - **一期（macOS 15+，Apple Silicon + Intel x86_64）**：Swift 6（严格并发检查 + Actors）+ AppKit（核心浮窗、菜单栏、列表、Quick Look、拖放）+ SwiftUI（设置与次级视图）+ `Network.framework` + `CryptoKit` + `CoreAudio` + `IOKit/IOHIDManager` + `Vision`。
   - **二期（Windows 11 23H2+，x64 + ARM64）**：C++23 + Win32（热路径服务、输入 Hook/注入、剪贴板延迟渲染、非激活浮窗）+ WinUI 3（主界面与设置页）+ `MsQuic` + `CNG/Schannel` + `WASAPI/VAD` + `RawInput/HID`。
   - **移动端 / Linux**：不在本次原生客户端范围。
3. **跨端一致性不再依赖共享运行时代码，而依赖 Spec-Driven 合同**：所有协议、状态机、加密参数与二进制帧格式统一定义在仓库根目录 `spec/`，并配套确定性黄金测试向量（Golden Vectors）与双端互操作测试套件。

## 后果

### 正面
- 减少共享核心 FFI 和 WebView 成本；macOS 空闲 RSS <=30MiB、Windows Service <=25MiB 是候选目标，不是语言选型的推论。服务外代理、HAL 与框架缓存也需测量。
- 输入与音频使用专用执行路径；QoS、Actor 与无锁队列不能保证硬实时，1000Hz 输入和 <20ms 音频必须在规定负载下实测。
- 原生 UI 更直接接入焦点、拖放、Quick Look 与输入法；延迟渲染失败、生命周期和资源回收仍需设计与验收。

### 代价与缓解
- 两端需独立实现协议栈与业务编排逻辑 → 通过 `spec/` 形式化规范、Protobuf 控制面代码生成、二进制黄金测试向量与 CI 双向互操作矩阵防止协议分叉。
- UI 体验可能随时间分叉 → 以 macOS 为体验基准，维护设计 Token 与行为对齐清单约束 Windows 端。
