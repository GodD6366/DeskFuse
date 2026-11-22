# HID++ Divert 通知与恢复生命周期

更新：2026-11-22

## 状态与边界

本阶段交付可独立编译的 REPROG_CONTROLS_V4 (`0x1b04`) 控制表、临时 Divert get/set、通知解码、精确设备/控制绑定、按软件标记过滤、有界通知、`MouseIntentEvent` 注入，以及独立的恢复 helper。

没有运行测试、App、helper、IOKit 设备探测或任何硬件写入；没有安装、签名或提交发布。用户仍需在真实设备上做验收。

Divert 写入门禁默认关闭。生产路径没有自动打开门禁的入口；helper 的 `--dev-apply` 只是显式开发验收入口，不是恢复证据。

## 完成范围

### Core/HIDPP

- `HIDPPReprogControls.swift`
  - `HIDPPControlID`、`HIDPPReprogControlFlags`、`HIDPPReprogReportingFlags`、`HIDPPReprogControlInfo`、`HIDPPReprogReportingState`。
  - `getCount`、`getCidInfo`、`getCidReporting`、`setCidReporting` 的有界编解码。
  - 只改变临时 divert 位；启用发送 `0x03`（divert + dvalid），清除发送 `0x02`（dvalid，divert=0）。
  - 每次 set 校验设备 echo，再单独 get 回读；不一致抛出 typed error。
  - 已处于 diverted、persistent、rawXY、remap 或其他非干净状态的控件不接管，明确报 unsupported/conflict，不猜测覆盖。
- `HIDPPDivertNotifications.swift`
  - `divertedButtonsEvent`（function 0，最多 4 个 CID）和 `divertedRawMouseXYEvent`（function 1，signed dx/dy）解码。
  - 只接受 software ID 0 的通知；设备/feature/software 标记必须精确匹配。
  - 只把绑定集合内的 CID 转成事件；其他客户端 divert 的 CID 计数后忽略。
  - 同步、有序 observer；按钮报告使用 token bucket（默认 512/s、burst 64），溢出时取消所有已按下事件并触发恢复，不静默丢弃状态变化。
  - `MouseIntentEvent` 由调用方注入的 builder 生成；Core 不依赖 profile 语义。
- `HIDPPDivertRecovery.swift`
  - 原设备状态 / 恢复清单：endpoint 标识、device index、feature index、control ID、task ID、control flags、原始 reporting flags/remap。
  - lease 文件：`preparing` / `armed` / `restorePending` / `restored`；`O_CREAT|O_EXCL` 原子创建，已有 lease 不会被隐式删除或覆盖。
  - 恢复执行器只清除清单记录的临时 divert 位，逐控件回读；`restored` 仅在全部控件为 `restored` 或 `alreadyClear` 时为 true。
  - 如果 persistent/rawXY/remap 在 arm 后被其他客户端改动，恢复不覆盖这些字段，标记 `conflict`，不声称恢复成功。
  - 恢复结果写入独立 `*.restore.json` receipt，保留清单。
- `HIDPPDivertSession.swift`
  - 一个精确 endpoint/device/feature/control 集合的显式 arm/restore 生命周期。
  - arm 顺序：校验控制表与原始状态 → 生成 manifest → 调用调用方 writer 持久化 → 安装通知 observer → 逐控件写前重新读取并确认仍为干净状态 → 写入 → 回读 → 激活通知。
  - arm 中途失败：按 manifest 回滚所有可能写入的控件（包括 set 已发出但回读失败的歧义写入）；回滚失败保留 `restorePending`，不伪造成功。
  - restore 先移除 observer 并发出 `.up`（显式 stop）或 `.cancel`（异常），再清除硬件 divert。

### AppSupport

- `HIDPPManager.swift`
  - `reprogControlTable`、`reprogReporting` 只读 API。
  - `armDivert` / `restoreDivert` / `divertSnapshot`。
  - `armDivert` 默认 `HIDPPDivertWriteGate.closed`；development gate 必须显式 `allowDevelopmentGate: true`。
  - 写入前持久化 manifest 到 `~/Library/Application Support/DeskFuse/HIDPPDivert/manifests`。
  - `stop()` / endpoint 移除时对活动会话调用 `abandonSynchronously()`：发出 `.cancel`，但不声称已恢复；崩溃恢复依赖 manifest + 独立 helper。
  - manager 的 arm 复用 `attachDevice` 的全量能力发现；如果设备对无关 feature 返回错误导致 attach 失败，使用 helper 的精确 `IRoot.GetFeature(0x1b04)` 路径。

### Helper 与脚本

- `native/macos/DeskFuseHIDRecoveryHelper/`
  - 默认只读巡检；`--dev-apply` 也只准备会话，必须从 stdin 收到 `arm` 才写设备。
  - 父进程 EOF、`--parent-pid` 失活、heartbeat 超时、系统休眠、endpoint 移除、显式 `stop` 都进入恢复路径。
  - 不安装 SIGKILL 清理 handler；helper 被强杀后 lease 留在磁盘，下一次 `--recover` 恢复。
- `scripts/build-v2-hid-helper.sh`
  - 只编译，不签名、不安装、不启动、不探测硬件。
  - 独立编译 Core 快照 + helper；输出 `target/v2-hid-helper/`。
- `native/macos/DeskFuseAppSupport/NativeHIDDivertHelperClient.swift`
  - App 侧唯一 helper IPC 客户端；只使用既有命令和 JSON 事件，不另造格式。
  - 有界 stdout 行帧（16 KiB/行、1024 行缓冲）和单一有序 consumer；intent 事件按 wire 顺序交给 MainActor。
  - 启动时传 `--parent-pid <App pid>`；按 `leaseTimeout / 3` 发送 heartbeat。
  - `stop()` 只发送 `stop` 并关闭 stdin，等待进程退出和 restore receipt；超时也不先 `terminate`。

## App 接线（2026-11-22）

### 文件与职责

- `DeskFuseApp/MouseHardwareModel.swift`
  - `readControlTable`：只读读取 `REPROG_CONTROLS_V4`，逐控件读取 reporting；读取失败或状态不干净的控件不可选。
  - `prepareHelper`：先等待生产 Divert 恢复，再停止 in-process `HIDPPManager`，最后以 `--dev-apply` 启动 helper；只到 `waiting-for-arm`，不写设备。
  - `armHelper`：单独的显式写入动作；要求 helper 已准备、远端控制仍可送达、profile 与准备时完全一致。
  - `stopHelper` / `stopAndWait` / `stopInputDiversion`：发送 `stop`、关闭 stdin、等待 helper 退出和 receipt。
  - `requestRecovery`：先停止 in-process manager，再对残留 manifest 执行一次性 `--recover` 并显示 receipt。
  - `armManagedDivert(evidence:device:)`：真正可调用的生产 evidence 接入点。参数不是 optional；内部用 `HIDPPDivertWriteGate(evidence:)`，不允许 development gate。
  - helper intent 只调用 `deliverIntent` 闭包，不直接注入 CGEvent。
- `DeskFuseApp/MouseHardwareView.swift`
  - 展示只读控件表、当前 profile/Ack、远端控制就绪状态、helper phase、restore receipt。
  - 明确标注“按键接管（开发验收）”和显式动作：启动 helper（只读准备）、arm、查询状态、停止并等待恢复；恢复未验证时另有“按 manifest 恢复”。
  - 生产 evidence 只显示 API 名称和“当前没有已验证证据，因此不提供 UI 按钮”；不伪造入口。
- `DeskFuseApp/DevicesModel.swift`
  - `acknowledgedProfile`：只有 `MouseProfileConnection.isAcknowledged(selected)` 为真时才返回 profile。
  - `deliverIntent`：`NativeInputController.send(.mouseIntent(event))`。该路径内部仍走 `admitMouseIntent`、profile Ack、lease 和可靠序号。
  - `canDeliverIntents`：`inputSource.canCapture` 为真，即正在 controlling 且 lease 有效。
  - `source.onChanged` 的 `releasing` / `idle` / `closed`、`endInputControl()`、`stopInput()`、`close()` 都停止 helper；`close()` 显式等待 `stopAndWait()`。
- `interop/build-native-dev-app.py`
  - 构建 `DeskFuseHIDRecoveryHelper`，复制到 `Contents/Helpers/`，设置 0755，单独 ad-hoc 签名。
  - 只构建、复制、签名，不执行 helper。

### 默认状态与独占

- App 初始化只构造 `HIDPPManager` 和 `NativeHIDDivertHelperClient`，不启动 IOKit、不启动 helper、不探测硬件。
- 只有用户点击“启用设备访问”“读取控件表”“启动 helper（只读准备）”才启动 IO。
- helper 需要独占设备访问，因此 `prepareHelper` 先停止 manager；如果存在生产 Divert 会话或未验证的生产 manifest，必须先 `restoreDivert` / `--recover` 并回读成功，否则拒绝启动 helper。
- 开发路径只对应 helper 的 `--dev-apply`，不是 recovery evidence；生产路径只接受真实 `HIDPPRecoveryEvidence`，没有自动构造或默认值。

### 从物理按键到现有可靠输入流

```text
REPROG_CONTROLS_V4 notification (helper, software ID 0)
  -> helper stdout {"event":"intent", ...}
  -> NativeHIDDivertHelperClient (bounded, ordered MainActor consumer)
  -> MouseIntentEvent
  -> MouseHardwareModel.deliverIntent
  -> DevicesModel.deliverMouseIntent
  -> guard inputSource.canCapture
  -> NativeInputController.send(.mouseIntent(event))
  -> admitMouseIntent -> MouseProfileConnection.admitOutgoing (exact Ack)
  -> sendReliable(sequence, lease)
```

失败处理：delivery 抛错时记录具体错误并请求 helper `stop`，不继续把后续按键当作已送达；helper 恢复完成前不声称成功。

### 生命周期触发

| 触发 | App 行为 |
| --- | --- |
| 用户显式 `stop` | 写 `stop`、关闭 stdin、等待进程退出；只接受 receipt 的 `restored == true` 为恢复成功 |
| 输入释放 / 失权 / 返回本机 | `source.onChanged(.releasing/.idle/.closed)` 或 `endInputControl()` 调用 `stopInputDiversion()` |
| 断连 | `stopInput()` 调用 `stopInputDiversion()`，然后关闭输入 owner |
| 睡眠 / 锁屏 / 会话失活 | `connectionEnvironmentChanged` 调用 `stopInput()`；helper 自己的 `willSleepNotification` 也会优先恢复 |
| App 退出 | `DevicesModel.close()` 先 `await mouseHardware.stopAndWait()`，再拆 transport |
| arm 失败 | 客户端从 stderr 识别 `arm failed:`，结束等待并请求 stop；不在同一 helper 上重试 |
| stop 超时 | 不 `terminate`；保留 helper 进程、lease 和 manifest，返回 `unresponsive`，提示用 `--recover` |
| helper 被强杀 | lease 留盘；下一次 `--recover` 处理 |

“不能先 kill helper”是客户端的硬约束：所有 stop 路径先发送 `stop`/EOF 并等待退出；客户端在所有模式下都不调用 `terminate`，inspect 超时也只发送 stop/EOF，不靠强杀收尾。

## 协议字段与证据

固定证据：

- Logitech `SpecialKeysMseButtons` v2（REPROG_CONTROLS_V4 的公开表 2/4/5/6/7、event0/event1）：
  <https://lekensteyn.nl/files/logitech/x1b04_specialkeysmsebuttons.html>
- Solaar 固定提交 `e7304c4c451cc9bb4f206a914844525e67856a28`：
  <https://github.com/pwr-Solaar/Solaar/blob/e7304c4c451cc9bb4f206a914844525e67856a28/lib/logitech_receiver/hidpp20.py>
  <https://github.com/pwr-Solaar/Solaar/blob/e7304c4c451cc9bb4f206a914844525e67856a28/lib/logitech_receiver/notifications.py>
- OpenLogi `0x1b04` typed decoder（仓库 `THIRD_PARTY_NOTICES.md` 已记录其 HID++ 知识来源）：
  <https://github.com/AprilNEA/OpenLogi>
- 仓库旧实现：
  - `apps/deskfuse-macos/Sources/DeskFuse/LogitechHIDProtocol.swift`
  - `apps/deskfuse-macos/Sources/DeskFuse/LogitechHIDDevice.swift`

字段：

- `getCount` = function 0，返回 1 字节 control count。
- `getCidInfo` = function 1，参数 index，返回至少 9 字节：
  `cid`(2)、`task`(2)、`flags1`(1)、`pos`(1)、`group`(1)、`gmask`(1)、`flags2`(1)。
  `flags = flags1 | (flags2 << 8)`；`divertable` = `0x20`，`virtual` = `0x80`，`persist` = `0x40`。
- `getCidReporting` = function 2，参数 cid(2)，返回至少 5 字节：
  `cid`(2)、`flags1`(1)、`remap`(2)，v4 可带第 6 字节 `flags2`。
  状态位：`diverted`=`0x01`、`persist`=`0x04`、`rawXY`=`0x10`、`forceRawXY`=`0x40`；
  `flags2` 提供 `analytics`/`rawWheel` 等附加状态。
  `*-valid` 位是请求控制位，不是 reporting 状态；若设备在 get 回复中回显，读取时会先屏蔽 `0x0aaa`，再判断未知状态位。
- `setCidReporting` = function 3，参数 `cid`(2)、`flags1`(1)、`remap`(2)，v4 可带 `flags2`。
  `dvalid`=`0x02`、`pvalid`=`0x08`、`rvalid`=`0x20`；本阶段只使用 `dvalid`，remap 固定 0（保持原值）。
  本阶段不发送第 6 字节 `flags2`，与 Solaar 的兼容做法一致，因此不修改 analytics/raw wheel 等附加状态。
- `divertedButtonsEvent` = function 0：最多 4 个 CID，按按下顺序从 payload 开头排列，零填充。
- `divertedRawMouseXYEvent` = function 1：`dx`(2, signed big-endian)、`dy`(2)。

未实现或明确 unsupported：

- function 2 analytics key events、function 4 raw wheel；证据不在本阶段固定的 v2 表中，解码器返回 unsupported 计数而不猜测。
- persistent divert、raw XY/force raw XY、analytics、raw wheel、remap 写入。
- 手势 `gesture_delta` 注入：本阶段不使用 rawXY 生成 `MouseIntentEvent.gesture`；rawXY 只作为解码事件/回调暴露。
- feature version 不作为门禁：固定证据没有给出 `0x1b04` 的版本范围；所有回复做结构校验、echo 和回读，异常布局一律报错。

## 绑定与通知过滤

- endpoint 绑定：`serialNumber` 优先（跨重连更稳定）；无 serial 时用 `registryID`，再退回 `vendorID + productID + locationID`。helper 不接受模糊 product 名称匹配；多个匹配直接报 ambiguous。
- 通知必须同时匹配：精确 `deviceIndex`、精确 `featureIndex`、software ID 0（通知标记）。
- HID++ 通知没有 owner 字段。软件侧用本次 arm 记录的 `controlIDs` 集合作为标记：
  - 集合内 CID 才生成 `MouseIntentEvent`；
  - 集合外 CID 计数并忽略，不冒充本软件接管；
  - arm 前发现 CID 已被 diverted，直接拒绝，不 adopt 其他客户端的状态。
- 有界：单条通知最多 4 个 CID；observer 在 transaction actor 内同步、顺序执行，不建无界队列；token bucket 溢出时取消所有 held 事件并请求恢复。
- rawXY 不生成 `MouseIntentEvent`；可选 observer 另有独立 token bucket（默认 256/s、burst 32），只用于解码/诊断，溢出计数不阻塞按钮路径。

## 恢复生命周期

### Helper 模式

- 默认 / `--inspect`：只读 endpoint、device、控制表和 reporting。绝不写设备。
- `--dev-apply`：显式 development gate；先打印控制表和原始状态，等待 stdin `arm`。
  - 收到 `arm` 后：创建 lease（失败则拒绝）→ 生成 manifest 并持久化 → 写 divert → 回读 → lease 进入 `armed`。
  - 收到 `stop`/`quit`、stdin EOF、父进程消失、heartbeat 超时、休眠、endpoint 移除：进入恢复。
- `--recover`：读取 lease/manifest，重新解析当前 feature index，只清除 manifest 记录的临时 divert 位，逐控件回读，写 receipt。设备不在线时保持 lease 为 `restorePending`，不伪造恢复。

### 触发覆盖

| 场景 | 行为 |
| --- | --- |
| 显式 `stop` | 恢复并回读，输出 `.up`，成功移除 lease |
| 父进程退出 / stdin EOF | 恢复；失败保持 lease `restorePending` |
| `--parent-pid` 失活 | watchdog 恢复 |
| heartbeat 超时 | watchdog 恢复 |
| 系统休眠（`willSleepNotification`） | 优先恢复后退出；若通知未送达，唤醒后 heartbeat 超时兜底。醒来不自动重新 arm |
| endpoint 拔插/移除 | 尝试恢复；设备已不可达时保留 lease，等待 `--recover` |
| helper 被 SIGKILL | 不依赖信号清理；lease + manifest 留在磁盘，下一次 `--recover` 恢复 |

### Lease 防双写

- lease 文件原子 `O_CREAT|O_EXCL` 创建；已存在时 `--dev-apply` 拒绝，不自动删除。
- 第二个 helper 只能走 `--recover`；恢复锁也是独占文件。
- `--recover` 在 lease owner PID 仍存活时拒绝恢复，避免和活动 helper 双写；owner 已消失后才允许接管。
- `*.recover.lock` 只保护恢复过程；其 owner PID 已消失时会自动清理。Divert lease 本身不会自动清理。
- 恢复成功才将 lease 标为 `restored` 并删除；失败/不可验证保留 `restorePending`。
- lease 已创建但还没记录 manifest 路径时，helper 会按 leaseID 在 manifests 目录内做最多 256 个文件的有限扫描；扫描不到才要求 `--manifest`。
- lease JSON 若因异常中断而损坏，使用 `--recover --manifest <path>` 直接按清单恢复；不会自动猜测清单路径。

## 门禁

`HIDPPDivertWriteGate`：

- `.closed`：默认；拒绝启用 Divert。
- `.open(HIDPPRecoveryEvidence)`：生产证据路径；本轮不创建证据。
- `.openForDevelopment(reason:)`：显式开发入口；`isDevelopmentOnly == true`，不是生产证据。

`HIDPPManager.armDivert` 默认 gate 为 `.closed`，并默认拒绝 development gate；只有调用方显式传 `allowDevelopmentGate: true` 才允许 dev gate。生产代码没有自动构造 dev gate 的路径。

清除临时 divert 不属于启用写入，始终允许，因为它是恢复动作；但仍逐控件回读，不以“已发送”代替“已恢复”。

`HIDPPManager` 的 `onIntent`/`onRawXY` 回调运行在 HID++ transaction actor 上，按报告顺序调用；回调不能阻塞，更新 UI 前应显式切回 main actor。

## 实机验收入口（本轮未执行）

构建：

```sh
scripts/build-v2-hid-helper.sh arm64 --out target/v2-hid-helper
```

只读巡检（不写设备）：

```sh
target/v2-hid-helper/DeskFuseHIDRecoveryHelper \
  --inspect --device 1 --endpoint-serial <exact-serial>
```

开发验收（收到 `arm` 才写；`heartbeat` 必须早于 lease timeout）：

```sh
target/v2-hid-helper/DeskFuseHIDRecoveryHelper \
  --dev-apply --device 1 --cid 0x00c3 \
  --profile-id <uuid> --profile-version 1 \
  --endpoint-serial <exact-serial>
```

然后在 helper 的 stdin 输入：

```text
heartbeat
arm
status
heartbeat
stop
```

恢复：

```sh
target/v2-hid-helper/DeskFuseHIDRecoveryHelper \
  --recover --manifest <manifest-path>
```

这些命令会写设备，必须由用户自己执行；本轮没有运行 helper、IOKit、硬件或权限流程。

### App UI 验收步骤（本轮未执行）

1. 打开“设备与配对”窗口，点击“启用设备访问”，读取直连接收器或槽位设备。默认没有任何 IO。
2. 点击该设备的“读取控件表”，确认只显示 read-only 控件和 reporting；不可接管项不应可勾选。
3. 在现有鼠标配置中发布当前 profile，等待“对端已确认当前版本”。
4. 开启并保持远端键鼠控制；底部应显示“远端控制：已就绪”。
5. 勾选干净的临时 divert 控件，点击“启动 helper（只读准备）”。此时 manager 已停止，helper 只到 `waiting-for-arm`，没有写设备。
6. 确认后点击“arm（写入 Divert）”。这是本轮唯一的开发写入入口。
7. 按物理按键，确认事件进入现有可靠输入流；如果 delivery 失败，界面应显示错误并请求恢复。
8. 点击“停止并等待恢复”，确认 receipt 的 `restored == true` 且逐控件结果可见。
9. 重新启用设备访问，确认 manager 可以重新读取；退出 App，确认退出等待 restore，不留 helper 子进程。

## Package.swift 与打包

`native/macos/Package.swift` 已由父 agent 添加 `DeskFuseHIDRecoveryHelper` product/target；本轮没有修改该文件。新增 Core/HIDPP 文件会自动进入 `DeskFuseCore`，`NativeHIDDivertHelperClient.swift` 自动进入 `DeskFuseAppSupport`。不需要新增测试 target。

`interop/build-native-dev-app.py` 只构建、复制、签名 helper 到 `Contents/Helpers/DeskFuseHIDRecoveryHelper`，不执行它。

开发时可用 `DESKFUSE_HID_HELPER_PATH=/absolute/path/to/DeskFuseHIDRecoveryHelper` 指向已构建的二进制；打包后的 Dev App 默认使用 `Contents/Helpers/`。

## 编译证据

本机 arm64、macOS 27.3、Swift 6.4.2、部署目标 macOS 15。

以下独立快照通过：

```sh
xcrun swiftc -typecheck -warnings-as-errors -swift-version 6 \
  -target arm64-apple-macos15.0 -sdk "$(xcrun --show-sdk-path)" \
  native/macos/DeskFuseCore/HIDPP/*.swift

# Core module + AppSupport manager typecheck
xcrun swiftc -emit-module ... -module-name DeskFuseCore ...
xcrun swiftc -typecheck -warnings-as-errors -swift-version 6 \
  -target arm64-apple-macos15.0 -sdk "$(xcrun --show-sdk-path)" \
  -I "$module_dir" native/macos/DeskFuseAppSupport/HIDPPManager.swift

# 独立 helper 构建（只编译）
scripts/build-v2-hid-helper.sh arm64 --out /tmp/deskfuse-hid-helper-script
scripts/build-v2-hid-helper.sh universal --out /tmp/deskfuse-hid-helper-universal
```

结果：Core typecheck 通过；AppSupport typecheck 通过；helper 的 arm64 和 universal（x86_64 + arm64）构建均成功，`DeskFuseHIDRecoveryHelper.build.json` 记录 `signed=false`、`installed=false`、`executed=false`、`packageSwiftUpdated=false`。

App 接线后的静态构建：

```sh
swift build --package-path native/macos --configuration debug \
  --product DeskFuseNativeApp
swift build --package-path native/macos --configuration release \
  --product DeskFuseHIDRecoveryHelper
swift build --package-path native/macos --configuration debug
swift build --package-path native/macos --configuration release
```

结果：Debug/Release 的 App、helper 和全包构建均通过。本轮只做静态编译和 diff 检查，没有运行 App、helper、权限请求或硬件流程。

## 未验证

- 没有真实设备上的 `getCount`/`getCidInfo`/`getCidReporting` 布局、feature version、通知时序或 rawXY。
- 没有正常退出、SIGKILL、接收器断连、休眠唤醒、官方驱动冲突下的硬件恢复证据。
- 没有运行 App/UI，因此没有验证 helper stdin 控制流、lease 竞争、休眠 observer、父进程 PID 检测的真实时序。
- 没有权限请求、安装、签名分发或实机双设备验收。
- 没有生产 `HIDPPRecoveryEvidence`；生产 gate 仍保持关闭。
- 没有 gesture delta 注入、persistent divert、raw XY 写入或 remap。
