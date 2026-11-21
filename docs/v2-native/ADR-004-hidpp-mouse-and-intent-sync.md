# ADR-004：驱动级 HID++ 鼠标自定义与跨屏按键意图同步

- **状态**：方向保留；设备能力与强杀恢复须逐项实测（2026-11-21）
- **决策者**：项目负责人

## 背景

高阶鼠标用户（尤其是 Logitech G502 与 MX Master 系列）通常依赖笨重且高占用的官方驱动软件（如 Logi Options+ / G HUB），并且在使用跨屏键鼠共享时存在两个体验断层：
1. 仅在系统事件层（`CGEventTap` / `WH_MOUSE_LL`）拦截无法控制硬件特性（DPI 档位、SmartShift 磁力滚轮阈值、拇指滚轮原始事件、硬件级按键 Divert）；
2. 当鼠标从 macOS 滑到 Windows（或反向）时，如果在主控端硬翻译成物理按键，既无法感知受控端的前台应用，也无法把 macOS 的 `Cmd+C` 自动适配为 Windows 的 `Ctrl+C`。

## 决策

### 1. 驱动级 HID++ 2.0 直连（层级 A）
- **macOS**：通过 `IOKit`（`IOHIDManager`）直接读写罗技 USB / Logi Bolt / Unifying / BLE HID++ 2.0 报告。
- **Windows（二期）**：通过 `HidD_*` + `RawInput` 直连 HID++ 2.0 端点。
- 候选硬件特性（按设备发现，不承诺每个型号都支持）：
  - `REPROG_CONTROLS_V4`（0x1B04）：将侧键、拇指键、手势键设为 Divert 模式，由 DeskFuse 接管原始硬件按压与手势位移；
  - `ADJUSTABLE_DPI`（0x2201）：实时读取与切换 DPI 档位；
  - `SMART_SHIFT` / `HIRES_WHEEL`（0x2110 / 0x2121）：磁力滚轮灵敏度与高精度滚轮像素事件。
- 正常退出显式恢复原配置；崩溃、SIGKILL、接收器拔出和系统休眠不能依赖进程清理代码。Phase 0A 验证具体固件是否会在客户端消失后恢复 Divert；不具自动恢复能力的设备，必须实现并验证独立 watchdog/恢复 helper，否则不开放 Divert。新增 helper 的内存和权限纳入 ADR-003，不暗中改变单主进程假设。
- 建立型号 × 固件 × USB/接收器/BLE × 操作系统能力矩阵，覆盖 G502 Hero/X/Lightspeed、MX Master 3/3S 的实际在手设备。未测试格标记未验证，缺失特性不发送命令。
- 与 G HUB / Options+ 同时运行时检测接管冲突；无法确认独占控制则停用硬件重映射，保留普通键鼠功能，不反复争抢配置。

### 2. 跨屏行为：按键意图（`ActionIntent`）与配置档案（`MouseProfile`）同步到受控端
- 主控端识别到 HID++ 硬件按键或手势触发后，**不直接发送硬编码 OS 键位**，而是：
  1. 在本地维护带版本号的 `MouseProfile`（按全局 + 应用规则映射 `ControlId → ActionIntent`），通过控制流同步到已配对受控端；
  2. 跨屏激活状态下，发送原始控制事件 `MouseIntentEvent(profile_id, profile_version:u64, control_id, phase, gesture_delta)`，封装在可靠输入 Transition 内；线上不发送已解析的 `intent_code`，与 [协议草案](PROTOCOL_SPEC.md) 一致。受控端必须先 Ack 对应配置版本；缺版本拒绝事件并请求同步，不猜测执行；
  3. **受控端**结合自身当前前台应用（macOS `NSWorkspace.frontmostApplication` / Windows `GetForegroundWindow`）与同步过来的 `MouseProfile`，将 `ActionIntent` 翻译为受控端原生语义动作（例如语义 `Copy` 在 macOS 注入 `Cmd+C`，在 Windows 注入 `Ctrl+C`；语义 `SwitchDesktopLeft` 分别触发 Mission Control 空间切换与 Win+Ctrl+Left；或直接触发受控端的 `WorkflowRule`）。

- 同一次 down/up 动作绑定同一已解析 ActionIntent；前台应用或 profile 在按压期间变化，不得把 up 解析到另一动作。撤权或断连释放该动作注入的键，远程 Workflow 仍检查受控端本地权限。

## 验收与后果

在已验证的设备／特性组合上替代相应官方驱动功能，不宣称全系列全能力支持。验收包含强杀恢复、正常退出恢复、接收器断连、官方驱动冲突、配置版本缺失、按压中切应用和跨屏撤权。没有恢复证据的 Divert 能力不得发布。
