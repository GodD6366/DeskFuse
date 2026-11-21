# ADR-003：进程模型、实时路径与内存预算

- **状态**：评审修订；主 App 方向保留，预算及必要隔离边界待 PoC（2026-11-21）

## 1. macOS 主 App + CoreAudio HAL

- 主 App 承载 UI、Swift 引擎和网络；输入默认整合进主 App，减少旧 helper IPC。合并前必须移植现有输入释放、超时和异常保护，不能只迁移正常路径。
- `CGEventTap` / HID++ 使用专用线程与有界队列，不在回调中同步等待网络、MainActor 或磁盘。User-Interactive QoS 不等于硬实时；音频实时回调遵守 CoreAudio 约束，避免分配、锁、Actor hop 和非实时 API。编码／网络调度放在相邻工作线程，实际延迟靠测量。
- 环形缓冲区必须定义溢出策略：可合并累计位移，不能静默丢掉 KeyUp、Reset 或租约撤回。可靠输入队列无法保持正确性时撤权并释放所有已注入状态。
- 主 App 崩溃时不承诺远端控制不断联。对端依据租约 TTL 释放输入，不能依赖崩溃进程发送 Reset；本地 EventTap 失效恢复、权限撤回、睡眠唤醒也要测试。
- HAL 安装于 `/Library/Audio/Plug-Ins/HAL/`，由 coreaudiod 托管，因此“单进程”只描述主应用，不包括系统音频服务。共享内存需要明确所有者、访问权限、版本、尺寸与生产／消费代次；任一端重启清空旧 PCM，欠载输出静音。
- HAL 安装／卸载、更新时 coreaudiod 行为、签名公证与授权引导列为独立 PoC。免 kext 不等于无需安装权限或无更新风险。

## 2. 资源释放与测量

- 关闭主窗口释放 NSWindowController / NSHostingController；剪贴板浮窗关闭 15s 后清理缩略图缓存，图片按需缩略解码。
- 不可见时保持菜单栏应用生命周期；`.accessory` 是激活策略，不是内存回收 API。
- OCR 低优先级串行处理并释放图像／request handler；框架和分配器可能保留模型、堆页、Metal/CoreAnimation 缓存，不能承诺销毁对象立即降低 RSS。
- Phase 0A 测量新启动空闲、开关窗口、首次／批量 OCR 后 30s 和 5min，以及音频／文件传输活跃时的 RSS、physical footprint、CPU 与能耗。候选空闲 RSS <=30MiB，活跃预算另定；保留原始测量口径，不把 Activity Monitor 的 Memory 列直接当 RSS。
- 如 OCR 常驻缓存无法达标，评估按需 OCR helper；如 HID++ 无硬件自动恢复，评估独立恢复 helper。必须更新进程图、权限边界与总内存预算，再确认采用，不能为了维持“单进程”标签牺牲可恢复性。

## 3. Windows Service + 实际用户会话代理

不是固定“Session 0 + Session 1 双进程”，而是：

- Session 0 Service：网络、设备身份／信任、会话路由、经过授权的后台任务；只承担确实需要服务的职责。
- 实际登录 Session 内 Desktop Agent：该用户的输入、剪贴板监听与延迟渲染、前台应用、HID 和 WASAPI 桥接；不假定 Session ID 恒为 1。
- 用户 UI：Win32 剪贴板浮窗、WinUI 3 设置页与托盘，可与普通 Agent 合并或单独实现，取决于生命周期 PoC。
- 安全桌面代理：独立能力和授权边界，未验证前不开启；普通 uiAccess 不是 Secure Desktop 支持证明。
- VAD：驱动边界独立于 UI/Service，不能把其安装签名与普通应用 Authenticode 混为一谈。

代理认证、ACL、会话切换及撤权详见 [ADR-006](ADR-006-windows-session-and-privilege-boundaries.md)。Service <=25MiB 是候选分项预算；同时报告 Agent、UI、共享内存和驱动相关开销，不能通过把工作移到别的进程来“达标”。

## 验收

UI 高负载、窗口反复创建销毁、OCR 后回落、队列溢出、输入线程异常、App/Agent 强杀、HAL 重启、锁屏与会话切换均需覆盖。基础正确性先达标，再根据 [开发计划](DEVELOPMENT_PLAN.md) 冻结有环境条件的性能门禁。

## Phase 0A 首次原生 App 基线（2026-11-22）

已有真实 AppKit/SwiftUI+SQLite+同进程双 loopback mTLS Control 端点。20 次关窗后的 NSWindow/Controller/Model 弱引用均释放，首次及 5 张批量 Vision OCR 各测至 5min。关窗空闲 30s RSS 为122.8MiB；首次 OCR 后5min RSS为29.6MiB，而 physical footprint仍222.7MiB，批量后5min footprint约220.2MiB。候选空闲预算未通过，不能把系统压缩后的 RSS 当总内存已归还。

原始口径与曲线见 [OCR/资源证据](evidence/2026-11-22-local-ocr-resources/README.md)。这是本机单次进程基线，不含系统服务成本、不含输入/HAL/文件负载，尚未改变默认进程图。下一步按本 ADR 第2节评估按需 OCR helper，明确受控 IPC、私有数据/身份边界、退出/取消/失败回收和主进程+helper总预算，再决定是否采用；窗口/框架冷启本身超预算也要单独分析。
