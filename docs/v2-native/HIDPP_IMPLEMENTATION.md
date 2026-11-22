# HID++ 设备发现、事务与鼠标特性基础

更新：2026-11-22

本阶段交付可编译的 native 基础层。没有启动真实 IOKit、发现设备、打开端点、写设备、接 App/UI，也没有运行测试、PoC 或实机验证。设备兼容性、权限、休眠恢复和强杀恢复仍未验证。

## 完成范围

- `native/macos/DeskFuseCore/HIDPP/HIDPPWire.swift`
  - bounded HID++ short (`0x10`) / long (`0x11`) report 编解码。
  - 软件 ID、device index、feature index、function/software byte 的显式类型。
  - HID++ 1.0 只读寄存器 Sub ID `0x81`/`0x83`。
  - 请求与响应头部匹配，HID++ 2.0 `0xff` 和 HID++ 1.0 `0x8f` 错误帧识别。
  - HID report descriptor 的有界解析，判断端点是否同时提供输入/输出 `0x11` long report。
- `native/macos/DeskFuseCore/HIDPP/HIDPPTransaction.swift`
  - 单个物理端点上的串行事务通道。
  - 有界 FIFO、单事务在途、发送后超时、协作取消、关闭时失败所有等待者。
  - 只有完整匹配 device index、feature index、function/software byte 的响应才会完成事务。
  - 已发送请求超时、取消或发送失败时退役整个通道，避免迟到响应完成下一请求。
  - HID++ 1.0 只读寄存器请求复用同一事务、匹配和错误路径。
- `native/macos/DeskFuseCore/HIDPP/HIDPPDevice.swift`
  - IRoot `GetFeature` 与 `GetProtocolVersion`，协议探测检查 ping 回显。
  - Device Information `0x0003`、DPI `0x2201`、SmartShift `0x2110`、HiRes Wheel `0x2121`、REPROG_CONTROLS_V4 `0x1b04` 的 feature index 查询。
  - 能力只在 Root 返回非零 feature index 时出现；支持 `HIDPPDeviceSession`。
  - `HIDPPDivertWriteGate` 默认关闭；没有 Divert 写入 API。
- `native/macos/DeskFuseCore/HIDPP/HIDPPFeatures.swift`
  - DPI 的 sensor count、支持档位/范围、当前值与 set + 回读。
  - SmartShift 的 get、部分字段 set、echo 校验 + 回读。
  - HiRes Wheel 的 capability、mode get/set、ratchet switch state 和回读。
  - 字段范围、feature version、保留位、能力位和回读不一致均在发送/返回边界校验。
- `native/macos/DeskFuseCore/HIDPP/HIDPPReceiver.swift`
  - Device Information `0x0003` 的 device identity 与 firmware entity 标识。
  - Unifying receiver `0x02` connection count、`0xb5 0x20...0x25` slot pairing、`0xb5 0x40...0x45` slot name。
  - 只读 slot 探测；存在 slot 时尝试查询设备固件标识。
- `native/macos/DeskFuseCore/HIDPP/HIDPPHID.swift`
  - 显式生命周期 `HIDPPHIDDiscovery`：未调用 `start()` 时不创建 `IOHIDManager`。
  - Logitech vendor (`0x046d`) 匹配、公开 `IOHIDManager` 设备/移除回调。
  - report descriptor 过滤后再创建 `HIDPPHIDEndpoint`。
  - 非独占打开；不请求 `kIOHIDOptionsTypeSeizeDevice`，不接管普通鼠标接口。
  - `IOHIDDeviceSetReport` 写入和最终 close 在同一串行队列；输入用最多 64 条的 `AsyncStream` 顺序交给事务 actor，溢出关闭端点。
- `native/macos/DeskFuseAppSupport/HIDPPManager.swift`
  - 显式 `start()` / `stop()`，不自动探测或写入设备。
  - endpoint/device/receiver 状态、最近操作的回读或错误、生命周期代次。
  - 读取/写入共用一个 FIFO 串行门；写入仍受每个端点单事务通道约束。
  - Options+ / G HUB / Solaar 冲突检测只在 `start()`、`refresh()` 和每次写前执行；冲突时拒绝写。

本阶段不修改 `Package.swift`、Input、App 或 UI。

## 协议与字段

### 报告布局

Logitech 公开 HID++ 2.0 文档：

- <https://github.com/Logitech/cpg-docs/blob/f9107a4e3190d798f9be8c5d596f255f5e5741d2/hidpp20/README.rst>

固定证据给出：

- short report `0x10`，7 字节（含 report ID）。
- long report `0x11`，20 字节（含 report ID）。
- 字节 0 为 report ID，1 为 device index，2 为 feature index，3 的高四位为 function、低四位为 software ID，之后为参数。
- `0xff` 为 receiver/corded endpoint 的 device index。
- feature table 的 IRoot 必须存在且索引为 `0`。

实现对应：

- `HIDPPReportID.byteCount` 固定为 7/20，参数容量分别为 3/16。
- `HIDPPHeader.functionByte = function << 4 | softwareID`。
- `HIDPPHeader.matches` 直接比较 `functionByte`，避免把 function 与 software ID 分开比较造成误匹配。
- receiver slot `1...6` 仍要求精确相等；不把 `0x00`/`0xff` 互相代用。
- `HIDPPReport.encoded()` 固定补齐到 7/20 字节。

device index 的 `1...6` receiver slot 约定同时来自公开 HID++ 1.0 receiver 文档和仓库旧实现。调用方必须显式给出 device index 或 receiver slot，不在匹配层猜测拓扑。

### IRoot

Logitech 公开 IRoot 文档：

- <https://github.com/Logitech/cpg-docs/blob/f9107a4e3190d798f9be8c5d596f255f5e5741d2/hidpp20/features/0x0000-IRoot.rst>

实现对应：

- `GetFeature` 使用 feature index `0x00`、function `0x00`、2 字节大端 feature ID。
- feature index 为 `0` 时，除 IRoot 自身外返回 `.unsupported`。
- `GetProtocolVersion` 为 function `0x01`；实现把 ping 放在第三参数并检查回显。
- protocol major `0x02`/`0x04` 视为 HID++ 2.0，`0x8f` 视为 HID++ 1.0。
- `HIDPPFeatureInfo` 保留 type/version，并暴露 obsolete/hidden。

### 错误帧与软件 ID

Solaar 固定提交 `e7304c4c451cc9bb4f206a914844525e67856a28`：

- <https://github.com/pwr-Solaar/Solaar/blob/e7304c4c451cc9bb4f206a914844525e67856a28/lib/logitech_receiver/base.py>
- <https://github.com/pwr-Solaar/Solaar/blob/e7304c4c451cc9bb4f206a914844525e67856a28/lib/logitech_receiver/hidpp20.py>
- <https://github.com/pwr-Solaar/Solaar/blob/e7304c4c451cc9bb4f206a914844525e67856a28/lib/logitech_receiver/hidpp20_constants.py>

公开协议与实现共同支持以下边界：

- 错误响应的 feature index 为 `0xff`（HID++ 2.0）或 `0x8f`（HID++ 1.0）。
- HID++ 2.0 错误帧要求 device、原 feature、原 function/software 和错误码同时匹配。
- HID++ 1.0 错误帧 `10 ix 8F cm rg er 00` 要求 device、原 Sub ID `cm`、原地址 `rg` 同时匹配。
- software ID 位于 function byte 低四位；请求使用 `1...15`，`0` 留给通知。
- Solaar 将 `0x0b` 作为自身 software ID；本实现默认 `0x0b`，配置可覆盖。

实现对应：

- `HIDPPSoftwareID` 允许解析 `0...15`；请求通道拒绝 software ID `0`。
- `HIDPPReport.deviceError(matching:)` 同时识别 `0xff`/`0x8f`，不把 `0x00`/`0xff` 地址互相代用。
- `HIDPPTransactionChannel.receive` 对匹配错误立即结束事务，不等待超时。

### ADJUSTABLE_DPI (`0x2201`)

Logitech 公开 feature 文档，文档版本 1，最后更新 2015-06-02：

- <https://www.lekensteyn.nl/files/logitech/x2201_adjustabledpi.html>
- SHA-256 `6587ad80aca71121b117132a72746a0be5fd83e386b6b1714ed3d4de8cc60734`

协议字段：

- `[0] getSensorCount()` 返回 1 字节 sensor count。
- `[1] getSensorDpiList(sensorIdx)` 返回 sensor echo 和最多 6 个 16 位大端值。
- `[2] getSensorDpi(sensorIdx)` 返回 sensor echo、当前 DPI、默认 DPI；version 0 不返回默认值。
- `[3] setSensorDpi(sensorIdx, dpi)` 返回 echo；version 0 不回显参数。
- DPI 值 `1...57343`；`0x0000` 结束列表；`0xe001...0xffff` 是 hyphen step `1...8191`。

实现对应：

- 支持 feature version 0 和 1；其他版本不发送读写。
- sensor index 必须小于 sensor count。
- DPI 必须在 `1...57343`，并且命中设备返回的列表或 range。
- 列表必须递增且落在公开范围；range 必须 `low <= high` 且可整除 step。
- set 后单独执行 get 回读；读回 DPI 不一致时抛出 `readbackMismatch`。

### SMART_SHIFT (`0x2110`)

Logitech 公开 feature 文档，文档版本 0，最后更新 2014-10-27：

- <https://www.lekensteyn.nl/files/logitech/x2110_smartshift.html>
- SHA-256 `682f0c386acc234475cdc253c61078d82b809389d48f60890f05219e3c8f9544`

协议字段：

- `[0] getRatchetControlMode()` 返回 wheelMode、autoDisengage、autoDisengageDefault。
- `[1] setRatchetControlMode(wheelMode, autoDisengage, autoDisengageDefault)` 回显三个参数。
- wheelMode get 为 `1` Freespin、`2` Ratchet；set 的 `0` 表示不改变。
- autoDisengage/default 为 `0x01...0xfe` 阈值或 `0xff` 始终啮合；set 的 `0x00` 表示不改变。
- 公开文档只定义 version 0，因此其他版本不发送读写。

实现对应：

- get 校验 wheelMode 为 1/2，threshold 为 `1...255`。
- `HIDPPSmartShiftPatch` 只允许非空修改；nil 字段编码为 `0`。
- set 校验 echo，再 get 回读并逐字段比较被修改字段。

### HIRES_WHEEL (`0x2121`)

Logitech 公开 feature PDF，文档版本 0，最后更新 2017-03-23：

- <https://www.lekensteyn.nl/files/logitech/x2121_hires_wheel.pdf>
- SHA-256 `83150f653a2605a517b1547a46ac568c0681c51c53963b8509863492a4fee7c2`

协议字段：

- `[0] getWheelCapability()` 返回 multiplier、capabilities；bit1 为 switch，bit2 为 invert。
- `[1] getWheelMode()` 和 `[2] setWheelMode()` 的 wheelmode 只用 bit0 target、bit1 resolution、bit2 invert。
- `[3] getRatchetSwitchState()` 返回 bit0 ratchet；只有 capability.hasSwitch 时可调用。
- 公开文档只定义 version 0，因此其他版本不发送读写。

实现对应：

- capability multiplier 必须非零，保留位必须为 0。
- mode 保留位必须为 0；invert 只有 `hasInvert` 时允许。
- `target = software` 会把滚轮运动从 HID 转到 HID++ 通知，和 Divert 一样受默认关闭的恢复门禁限制；没有强杀恢复证据时拒绝。
- set 后 get 回读并比较完整 mode。

### Device Information (`0x0003`)

Logitech 公开 feature 文档，文档版本 1，最后更新 2015-06-03：

- <https://www.lekensteyn.nl/files/logitech/x0003_deviceinfo.html>
- SHA-256 `0aed3b6ce854d142c6c472f2df2ebabdbd60f22709b63a9b0a55482cf981145f`

协议字段：

- `[0] getDeviceInfo()` 返回 entityCnt、4 字节 unitId、transport bitfield、最多 3 个 model PID；version 0 只返回 entityCnt。
- `[1] getFwInfo(entityIdx)` 返回 type、3 字节 firmware name prefix、BCD firmware number、BCD revision、BCD build、active、transport PID 和 5 字节 extra version。

实现对应：

- 支持 version 0 和 1；其他版本不发送读写。
- firmware entity 最多读取 8 个，避免无界请求；超过时标记 `firmwareTruncated`。
- main application/bootloader 的 firmware prefix 只接受可打印 ASCII 或全零；hardware/other entity 不按 app firmware 字段解释。BCD 字段保留原始值并提供可空十进制解析。
- 这是识别信息，不是型号 × 固件能力矩阵。

### Unifying receiver slot 与名字

Logitech 公开 HID++ 1.0 Unifying receiver 摘录：

- <https://www.lekensteyn.nl/files/logitech/logitech_hidpp10_specification_for_Unifying_Receivers.pdf>
- SHA-256 `24aca57c431863fbfdba9a2b838a5a4dad59deb90ebe5718a675cdc0bf54642c`

协议字段：

- `0x02` 短寄存器读取返回连接设备数；Unifying 最大 6。
- `0xb5 0x20...0x25` 长寄存器读取 slot pairing：destination ID、report interval、wireless PID、device type。
- `0xb5 0x40...0x45` 长寄存器读取名字：segment length 和最多 14 字节 UTF-8。
- `0x81` 为 short register read，`0x83` 为 long register read。

实现对应：

- `HIDPPReceiverProbe` 只发送只读寄存器请求，不发送 set/pair/unpair。
- slot pairing 成功且 destination/wireless PID 非零时视为存在；legacy invalid-address/unknown-device 或全零视为空。
- “存在”只表示有 pairing 记录，不表示设备在线；本阶段没有 HID++ 1.0 通知/在线状态。
- 名字长度限制 14，严格 UTF-8 解码。
- 存在 slot 时通过该 slot 的精确 device index 查询 `0x0003`；不把 receiver 地址当设备地址。

Unifying 之外的 Bolt/Lightspeed/27MHz 寄存器布局没有在本阶段确认，因此不探测、不写入。

## 公开接口

### 编解码与事务

- `HIDPPReportID`
- `HIDPPSoftwareID`
- `HIDPPDeviceIndex`
- `HIDPPFeatureIndex`
- `HIDPPRegisterSubID`
- `HIDPPFunction`
- `HIDPPHeader`
- `HIDPPReport`
- `HIDPPDeviceError`
- `HIDPPProtocolError`
- `HIDPPReportLayout`
- `HIDPPReportSender`
- `HIDPPTransactionChannel`
- `HIDPPTransactionChannel.Configuration`
- `HIDPPTransactionError`

默认配置：software ID `0x0b`、单事务超时 600ms、最多 8 个等待请求、硬上限 64。短参数自动使用 `0x10`；端点不支持 short 时固定使用 `0x11`。

`requestRegister(deviceIndex:subID:address:parameters:timeout:)` 只接受 `0x81/0x83`，并要求端点支持 short report（HID++ 1.0 register request 固定为 `0x10`）。请求仍走同一个单事务通道，不创建旁路。

### Root 与能力

- `HIDPPFeatureID`
- `HIDPPFeatureInfo`
- `HIDPPFeatureLookupResult`
- `HIDPPProtocolVersion`
- `HIDPPRootFeature`
- `HIDPPCapabilityDiscovery`
- `HIDPPCapabilities`
- `HIDPPDeviceSession`

`HIDPPCapabilities` 的 `nil` 表示 Root 未返回该 feature；index `0` 不会作为可用能力出现。Root 返回设备错误时 discovery 直接抛错，不把错误猜成 unsupported。

### 鼠标 feature

- `HIDPPAdjustableDPIFeature`
- `HIDPPDPILevels`
- `HIDPPDPILevels.Range`
- `HIDPPDPISetting`
- `HIDPPDPIWriteResult`
- `HIDPPSmartShiftFeature`
- `HIDPPWheelMode`
- `HIDPPSmartShiftConfiguration`
- `HIDPPSmartShiftPatch`
- `HIDPPSmartShiftWriteResult`
- `HIDPPHiResWheelFeature`
- `HIDPPHiResWheelCapability`
- `HIDPPHiResWheelMode`
- `HIDPPHiResWheelTarget`
- `HIDPPWheelResolution`
- `HIDPPHiResWheelWriteResult`
- `HIDPPFeatureError`

feature 类型只能从 `HIDPPCapabilities` 中存在的 feature index 构造。set 方法返回请求值和实际回读，不接受无效字段或未知 feature version。

### Receiver 与设备标识

- `HIDPPReceiverProbe`
- `HIDPPReceiverConnectionState`
- `HIDPPReceiverPairingInfo`
- `HIDPPReceiverSlot`
- `HIDPPReceiverSnapshot`
- `HIDPPReceiverDeviceKind`
- `HIDPPDeviceInformationFeature`
- `HIDPPDeviceIdentity`
- `HIDPPDeviceIdentification`
- `HIDPPFirmwareInfo`
- `HIDPPFirmwareKind`

`HIDPPReceiverProbe.probe(includeDeviceIdentities:)` 依次读取 connection state 和 6 个 slot。单个 slot 的名字/固件查询失败记录在 slot 错误字段；通道超时/关闭/取消等事务错误直接向上抛出，因为该事务通道已退役。

### AppSupport 管理器

- `HIDPPManager`
- `HIDPPManagerState`
- `HIDPPManagerError`
- `HIDPPManagerEndpointStatus`
- `HIDPPManagerDeviceStatus`
- `HIDPPManagerReceiverStatus`
- `HIDPPManagerOperationKind`
- `HIDPPManagerOperationRecord`
- `HIDPPManagerWriteReceipt`
- `HIDPPOfficialDriver`
- `HIDPPDriverConflict`
- `HIDPPOfficialDriverDetector`

管理器方法：

- `start()` / `stop()` / `refresh()`
- `probeReceiver(endpointID:includeDeviceIdentities:)`
- `attachDevice(endpointID:deviceIndex:)`
- DPI：`dpiSensorCount`、`dpiLevels`、`readDPI`、`writeDPI`
- SmartShift：`readSmartShift`、`writeSmartShift`
- HiRes：`hiResWheelCapability`、`readHiResWheel`、`writeHiResWheel`、`readHiResRatchetSwitch`

管理器的 `start()` 只启动发现，不自动 probe、attach 或写设备。`attachDevice` 要求调用方给出精确 device index；不自动在 `0x00`/`0xff` 之间重试，也不猜 receiver slot。

## 生命周期、串行与冲突门禁

- 每次 `start()` 和 `stop()` 都递增 `generation`。
- 所有异步操作在获得串行门后、执行前和完成后检查代次、运行状态和任务取消。
- `stop()` 先递增代次，再关闭 discovery 和端点；排队中的旧操作恢复后只能得到 `staleGeneration`，不会开始新的配置写入。
- `HIDPPManagerSerialGate` 为 FIFO 单执行者；读和写共用，不能并发交错。
- 每个端点的 `HIDPPTransactionChannel` 仍保证单事务在途；管理器的串行门不替代该约束。
- 已经交给 `IOHIDDeviceSetReport` 的写入无法撤回；代次/取消只能阻止后续新配置，不能伪造“已撤销硬件写入”。
- 每次成功操作记录 `HIDPPManagerOperationRecord`，含代次、目标、回读摘要或错误；写方法还返回带代次的 typed receipt。
- endpoint/device 的 `lastError` 反映该目标最近一次操作结果；device 的 `identificationError` 单独保留 attach 时的 0x0003 标识错误，不会被后续成功读写清除。
- `HIDPPOfficialDriverDetector` 只在 `start()`、`refresh()` 和写前调用 `NSWorkspace.runningApplications`。构造 manager 不查进程。
- 检测到任一 Options+ / G HUB / Solaar 时 `isWriteAllowed == false`；所有 manager 写方法抛 `officialDriverConflict`。读取仍允许，因为不改变设备配置。
- 写前冲突检查完成后会再次检查代次和运行状态，防止状态回调在检查期间触发 `stop()` 后继续写。

## Divert 写入门禁

`HIDPPDivertWriteGate` 默认 `.closed`。本阶段新增 REPROG_CONTROLS_V4 控制表、临时 Divert get/set、通知解码和独立恢复 helper；详细范围、协议字段和恢复顺序见 [HIDPP_RECOVERY_IMPLEMENTATION.md](HIDPP_RECOVERY_IMPLEMENTATION.md)。

`HIDPPReprogControlsFeature.setTemporaryDivert` 只改变临时 divert 位，启用前要求 gate 打开，清除时允许无 gate 恢复；每次写入都校验 echo 和回读。persistent divert、raw XY、analytics、raw wheel 和 remap 仍没有写入接口。

`HIDPPHIDEndpoint.send` 是通用 report 发送边界，不理解 feature 语义；调用方不得绕过 `HIDPPDivertSession` 的 manifest/lease/gate 顺序自行拼接 Divert 写入。

HiRes Wheel 的 `target = software` 同样受该 gate 限制。门禁要求 `HIDPPRecoveryEvidence` 同时覆盖：

- normalExit
- sigkill
- receiverDisconnect
- systemSleep
- officialDriverConflict

证据记录必须显式引用可复查的验证材料；`HIDPPRecoveryEvidence` 只是门禁输入，不会自行产生证据。没有满足门禁前，不允许把 REPROG_CONTROLS_V4 的发现结果接入 Divert 写入，也不允许切换 HiRes 到 HID++ 通知目标。

## 编译检查

本机：arm64、macOS 27.3、Swift 6.4.2，部署目标 macOS 15。

以下命令通过：

```sh
xcrun swiftc -typecheck -warnings-as-errors -swift-version 6 \
  -target arm64-apple-macos15.0 -sdk "$(xcrun --show-sdk-path)" \
  native/macos/DeskFuseCore/HIDPP/*.swift

module_dir=$(mktemp -d /tmp/deskfuse-hidpp-module.XXXXXX)
xcrun swiftc -emit-module -emit-module-path "$module_dir/DeskFuseCore.swiftmodule" \
  -module-name DeskFuseCore -swift-version 6 -target arm64-apple-macos15.0 \
  -sdk "$(xcrun --show-sdk-path)" native/macos/DeskFuseCore/HIDPP/*.swift

xcrun swiftc -typecheck -warnings-as-errors -swift-version 6 \
  -target arm64-apple-macos15.0 -sdk "$(xcrun --show-sdk-path)" \
  -I "$module_dir" native/macos/DeskFuseAppSupport/HIDPPManager.swift
```

这是按要求构建的独立快照，不包含工作树中其他未完工的 Workflow/Migration/Audio 文件，也未修改 `Package.swift`。全包 `swift build` 没有作为本阶段通过条件运行。

## 未完成与未验证

- 没有启动真实 `IOHIDManager`，没有打开任何 HID 设备，没有发送任何 report。
- 没有在真实设备上验证 DPI/SmartShift/HiRes 的 get/set、回读、范围或版本矩阵。
- 没有 receiver 实机 slot、名字或固件结果；slot 存在性不代表在线。
- 没有实现 Bolt/Lightspeed/27MHz 的配对/名字寄存器变体。
- 没有实现 HID++ 1.0 通知、在线状态或 receiver firmware 寄存器。
- Divert 写入、恢复清单/lease 和独立 helper 已有代码，但没有运行 helper、没有设备写入，也没有强杀/断连/休眠恢复证据。
- 没有验证正常退出、SIGKILL、接收器断连、休眠唤醒后的 Divert/HiRes-software 恢复；相关 gate 保持关闭。
- 没有 App/UI 集成、权限请求、前端状态或真实设备验收。
- 官方驱动冲突检测只实现进程存在性门禁，没有验证与官方驱动的实际独占控制结果。

下一步必须先在真实设备上验证 feature 返回布局和回读行为，再建立型号 × 固件 × 连接方式 × OS 的能力矩阵。只有拿到独立强杀/断连恢复证据后，才能讨论 Divert 或 HiRes HID++ 通知目标。

## App功能入口与集成审查

设备窗口增加显式“启用设备访问”，读取选定端点/设备地址、Unifying槽位、DPI/SmartShift/HiRes状态，并允许相应配置写入后回读。关窗或退出停止发现与设备访问；已应用配置不因停止自动撤销。未进行UI美化或真实设备操作。软件目标/Divert仍不开放。

管理器最多16个等待/在途操作、64个已附加设备，地址只接受0、255和1–6。配置写入前再次检查生命周期/取消/驱动冲突；旧代次操作失败不覆盖新代次状态。冲突探测仍只识别可见运行应用，不证明已获得硬件独占。全量Swift产品以HEAD叠加本阶段源码快照编译通过，未运行测试或IOKit。
