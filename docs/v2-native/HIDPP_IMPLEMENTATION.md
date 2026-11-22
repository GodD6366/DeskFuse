# HID++ 设备发现与协议事务基础

更新：2026-11-22

本阶段只交付可编译的 native 基础层，不启动 IOKit、不访问真实设备、不写硬件、不接 App，也没有 PoC 或测试。设备兼容性、权限、休眠恢复和强杀恢复均未被验证。

## 完成范围

- `native/macos/DeskFuseCore/HIDPP/HIDPPWire.swift`
  - bounded HID++ short (`0x10`) / long (`0x11`) report 编解码。
  - 软件 ID、device index、feature index、function/software byte 的显式类型。
  - 请求与响应的头部匹配，HID++ 2.0 `0xff` 和 HID++ 1.0 `0x8f` 错误帧识别。
  - HID report descriptor 的有界解析，判断端点是否同时提供输入/输出 `0x11` long report。
- `native/macos/DeskFuseCore/HIDPP/HIDPPTransaction.swift`
  - 单个物理端点上的串行事务通道。
  - 有界 FIFO、单事务在途、发送后超时、协作取消、关闭时失败所有等待者。
  - 只有完整匹配 device index、feature index、function/software byte 的响应才会完成事务。
- `native/macos/DeskFuseCore/HIDPP/HIDPPDevice.swift`
  - IRoot `GetFeature` 与 `GetProtocolVersion`。
  - DPI `0x2201`、SmartShift `0x2110`、HiRes Wheel `0x2121`、REPROG_CONTROLS_V4 `0x1b04` 的 feature index 查询。
  - 能力只在 Root 返回非零 feature index 时出现；支持 `HIDPPDeviceSession`。
  - `HIDPPDivertWriteGate` 默认关闭；本阶段没有 Divert 写入 API。
- `native/macos/DeskFuseCore/HIDPP/HIDPPHID.swift`
  - 显式生命周期 `HIDPPHIDDiscovery`：未调用 `start()` 时不创建 `IOHIDManager`。
  - Logitech vendor (`0x046d`) 匹配、公开 `IOHIDManager` 设备/移除回调。
  - report descriptor 过滤后再创建 `HIDPPHIDEndpoint`。
  - 非独占打开；不请求 `kIOHIDOptionsTypeSeizeDevice`，不接管普通鼠标接口。
  - `IOHIDDeviceRegisterInputReportCallback` 解码入口和 `IOHIDDeviceSetReport` 发送适配。
  - `HIDPPHIDEndpoint.makeDeviceSession(deviceIndex:)` 连接端点、事务通道与能力查询。

本基础层不修改Package.swift、Input或App；后续鼠标意图阶段独立接入Input/App。

集成审查补充：IOHID写入及最终close在同一串行队列，MainActor不做阻塞SetReport。输入用最多64条的AsyncStream顺序交给事务actor，溢出关闭端点。全量Swift产品以排除其他未完工目录的源码快照编译通过，未运行任何设备操作。

## 协议证据

### 包结构与头部

Logitech 公开 HID++ 2.0 文档：

- <https://github.com/Logitech/cpg-docs/blob/master/hidpp20/README.rst>

该文档给出：

- short report `0x10`，7 字节（含 report ID）。
- long report `0x11`，20 字节（含 report ID）。
- 字节 0 为 report ID，1 为 device index，2 为 feature index，3 的高四位为 function、低四位为 software ID，之后为参数。
- `0xff` 为 receiver/corded endpoint 的 device index。
- feature table 的 IRoot 必须存在且索引为 `0`。

实现对应：

- `HIDPPReportID.byteCount` 固定为 7/20，参数容量分别为 3/16。
- `HIDPPHeader.functionByte = function << 4 | softwareID`。
- `HIDPPHeader.matches` 直接比较 `functionByte`，避免把 function 与 software ID 分开比较造成误匹配。
- 响应匹配允许直接 Bluetooth 端点使用 `0x00`/`0xff` 别名；receiver slot `1...6` 仍要求精确相等。该规则来自 Solaar 的响应匹配和仓库旧实现的双候选探测。
- `HIDPPReport.encoded()` 固定补齐到 7/20 字节。

device index 的 `1...6` receiver slot 约定来自仓库旧实现和实际使用路径；官方 README 只明确 `0xff`。因此 `HIDPPDeviceIndex` 不猜测接收器拓扑，调用方必须显式给出要访问的 device index。

### IRoot

Logitech 公开 IRoot 文档：

- <https://github.com/Logitech/cpg-docs/blob/master/hidpp20/features/0x0000-IRoot.rst>

该文档给出：

- `GetFeature` 是 function `0`，参数为 2 字节大端 feature ID。
- 返回 `featureIndex`、`featureType`、`featureVersion`。
- `featureType` 的 bit 7 为 obsolete，bit 6 为 hidden。
- `GetProtocolVersion` 是 function `1`，返回 protocol major、minor、pingData。
- protocol major `0x02` 和 `0x04` 都是 HID++ 2.0，`0x8f` 是 HID++ 1.0。

实现对应：

- `HIDPPRootFeature.lookup` 使用 feature index `0x00`、function `0x00`。
- feature index 为 `0` 时，除 IRoot 自身外返回 `.unsupported`。
- `HIDPPFeatureInfo` 保留 type/version，并暴露 obsolete/hidden。
- `HIDPPProtocolVersion.isHIDPP2` 按公开文档判断。

### 错误帧与软件 ID

Solaar 固定提交 `e7304c4c451cc9bb4f206a914844525e67856a28` 的公开实现：

- <https://github.com/pwr-Solaar/Solaar/blob/e7304c4c451cc9bb4f206a914844525e67856a28/lib/logitech_receiver/base.py>
- <https://github.com/pwr-Solaar/Solaar/blob/e7304c4c451cc9bb4f206a914844525e67856a28/lib/logitech_receiver/hidpp20.py>
- <https://github.com/pwr-Solaar/Solaar/blob/e7304c4c451cc9bb4f206a914844525e67856a28/lib/logitech_receiver/hidpp20_constants.py>

仓库旧实现：

- `apps/deskfuse-macos/Sources/DeskFuse/LogitechHIDProtocol.swift`
- `apps/deskfuse-macos/Sources/DeskFuse/LogitechHIDDevice.swift`
- `apps/deskfuse-macos/Sources/DeskFuse/LogitechHIDManager.swift`
- `apps/deskfuse-macos/Tests/DeskFuseTests/LogitechHIDProtocolTests.swift`
- `docs/features/macos-mouse-buttons.md`

这些实现共同支持以下边界：

- 错误响应的 feature index 为 `0xff`（HID++ 2.0）或 `0x8f`（HID++ 1.0）。
- 错误帧按 body 的 device、error marker、原feature、原function/software、error code 布局解析；需要同时匹配原feature与function/software。
- software ID 位于 function byte 低四位；请求使用 `1...15`，`0` 留给 HID++ 2.0 通知。
- Solaar 将 `0x0b` 作为自身 software ID，并记录 `0x07`、`0x0a`、`0x0d`、`0x0f` 等已知占用值。因此本实现默认使用 `0x0b`，但配置可覆盖。

实现对应：

- `HIDPPSoftwareID` 允许解析 `0...15`，请求通道默认 `0x0b`。
- 请求通道拒绝 software ID `0`；解析层保留它仅用于识别通知。
- `HIDPPReport.deviceError(matching:)` 同时识别 `0xff`/`0x8f`，并要求device index、原feature index与原function/software byte均精确匹配。不把0x00/0xff地址互相代用。
- `HIDPPTransactionChannel.receive` 对匹配错误立即结束事务，不等待超时。

### HID 端点过滤

仓库旧实现已验证的规则：

- 只打开 report descriptor 中 `0x11` long report 在输入和输出方向都存在且至少 19 个数据字节的接口。
- 不把普通 `0xffbc` 鼠标 collection 当作 HID++ 端点。
- 以非独占 `IOHIDManagerOpen` / `IOHIDDeviceOpen` 访问，不 seize 普通鼠标。

本实现沿用相同的边界，并使用结构化 descriptor parser，而不是固定字节串匹配。`HIDPPReportLayout` 解析 `Report ID`、`Report Size`、`Report Count`、`Input`、`Output`、`Push`/`Pop`，对 descriptor 大小、item 数、单 report 位数和乘法溢出设上限。

## 公开接口

### 编解码

- `HIDPPReportID`
- `HIDPPSoftwareID`
- `HIDPPDeviceIndex`
- `HIDPPFeatureIndex`
- `HIDPPFunction`
- `HIDPPHeader`
- `HIDPPReport`
- `HIDPPDeviceError`
- `HIDPPProtocolError`
- `HIDPPReportLayout`

`HIDPPReport(payload:reportID:)` 接收去掉 report ID 的 body；`HIDPPReport(body:reportID:)` 同时接受带 report ID 和不带 report ID 的 IOHID 回调数据。

### 事务

- `HIDPPReportSender`
- `HIDPPTransactionChannel`
- `HIDPPTransactionChannel.Configuration`
- `HIDPPTransactionError`

默认配置：

- software ID `0x0b`
- 单事务超时 600ms
- 最多 8 个等待请求；配置硬上限为 64
- 端点支持 `0x10` 时，短参数自动使用 `0x10`；否则固定使用 `0x11`。超过 3 字节仍使用 `0x11`。

取消和超时不能撤销已经发送到硬件的report。已经交给sender的请求超时、取消或发送失败时，整个通道关闭并取消等待者，避免相同头部的迟到响应完成下一请求；发送前取消可继续队列。超时限制为1ms至5秒，默认600ms，从交给sender开始计时。Root协议探测把ping放在第三参数并检查回显。

### Root、能力与会话

- `HIDPPFeatureID`
- `HIDPPFeatureInfo`
- `HIDPPFeatureLookupResult`
- `HIDPPProtocolVersion`
- `HIDPPRootFeature`
- `HIDPPCapabilityDiscovery`
- `HIDPPCapabilities`
- `HIDPPDeviceSession`

能力开放规则：

- Root 返回 feature index `0`：对应能力为 `nil`，不开放。
- Root 返回非零 feature index：只在 `HIDPPFeatureInfo` 中保留索引、type、version。
- `HIDPPCapabilities` 拒绝 index `0` 的“可用能力”，避免把 unsupported 当成 supported。
- Root 返回设备错误时 discovery 直接抛错，不把错误猜成 unsupported。

本阶段只做 presence discovery，不实现 DPI/SmartShift/HiRes 的 get/set 参数布局，也不发送任何配置写入。

### macOS IOKit

- `HIDPPHIDDiscovery`
- `HIDPPHIDEndpoint`
- `HIDPPHIDEndpointIdentity`
- `HIDPPIOError`

`HIDPPHIDDiscovery` 默认不启动。只有显式调用 `start()` 才创建并打开 `IOHIDManager`。`stop()` 先注销 manager 回调、关闭端点，再关闭 manager。
最多保留 32 个 HID++ 端点，超出的 vendor 接口只计入 `ignoredEndpointCount`。

`HIDPPHIDEndpoint` 提供：

- `onReport`：已解码 `HIDPPReport`
- `onFailure`：有限频率的输入失败信息
- `send(_:)`：`IOHIDDeviceSetReport` 适配
- `makeReportSender()`
- `makeTransactionChannel(configuration:)`
- `makeDeviceSession(deviceIndex:configuration:)`

每个 `HIDPPHIDEndpoint` 只缓存一个 `HIDPPTransactionChannel`；重复调用 `makeTransactionChannel` 返回同一通道，第一次配置生效，避免多个通道绕开单事务约束。端点关闭时会关闭该通道。

## Divert 写入门禁

`HIDPPDivertWriteGate` 默认 `.closed`。当前没有 `setCidReporting`、Divert、raw XY 或 persistent remap 的编码/发送接口。

`HIDPPHIDEndpoint.send` 是通用 report 发送边界，不理解 feature 语义；本阶段不提供 REPROG_CONTROLS_V4 写入编码，调用方不得绕过 gate 自行拼接 Divert 写入。

门禁要求 `HIDPPRecoveryEvidence` 同时覆盖：

- normalExit
- sigkill
- receiverDisconnect
- systemSleep
- officialDriverConflict

证据记录必须显式引用可复查的验证材料；`HIDPPRecoveryEvidence` 只是门禁输入，不会自行产生证据。没有满足门禁前，不允许把 REPROG_CONTROLS_V4 的发现结果接入 Divert 写入。

## 编译检查

本机：arm64、macOS 27.3、Swift 6.4.2，部署目标 macOS 15。

以下命令通过：

```sh
xcrun swiftc -typecheck -warnings-as-errors -swift-version 6 \
  -target arm64-apple-macos15.0 -sdk "$(xcrun --show-sdk-path)" \
  native/macos/DeskFuseCore/HIDPP/*.swift

xcrun swiftc -emit-module -emit-module-path /tmp/deskfuse-hidpp-module-20261122/HIDPP.swiftmodule \
  -module-name HIDPPCheck -swift-version 6 -target arm64-apple-macos15.0 \
  -sdk "$(xcrun --show-sdk-path)" native/macos/DeskFuseCore/HIDPP/*.swift
```

指定的全包命令未通过：

```sh
swift build --package-path native/macos --scratch-path /tmp/deskfuse-hidpp-build
```

最新一次运行的首个失败阶段是 `DeskFuseCore` 编译 `native/macos/DeskFuseCore/Workflow/WorkflowNames.swift`，直接错误为 `type 'WorkflowError' has no member 'unsafeFileName'`；此前一次运行首先卡在 `Migration/MigrationSupport.swift` 的 `lstat` 解析错误。两者都是本次未修改的 Workflow/Migration 工作树文件造成的构建阻塞，属于其他 Agent 的未提交工作。HIDPP 文件没有出现在错误列表中（`/HIDPP/.*error:` 计数为 0）。

## 未完成与未验证

- 没有启动真实 `IOHIDManager`，没有打开任何 HID 设备，没有发送任何 report。
- 没有 receiver slot `1...6` 或 Bluetooth 逻辑设备的自动枚举，也没有 device name 查询；调用方必须提供 `HIDPPDeviceIndex`。
- 只实现 HID++ 2.0 report；没有实现 HID++ 1.0 寄存器/通知路径。
- 端点过滤要求 `0x11` long report 双向存在；只有 short report 的接口不会被接受。
- 没有 DPI/SmartShift/HiRes 的读取、写入或能力矩阵；当前只有 feature presence。
- 没有 Divert 写入、恢复、watchdog helper 或官方驱动冲突检测。
- 没有验证正常退出、SIGKILL、接收器断连、休眠唤醒后的 Divert 恢复；因此 Divert gate 保持关闭。
- 没有 App 集成、权限请求、前端状态或真实设备验收。

下一步必须先完成真实设备上的端点/feature 探测，再建立型号 × 固件 × 连接方式 × OS 的能力矩阵；只有拿到强杀/断连恢复证据后，才能讨论 Divert 写入。
