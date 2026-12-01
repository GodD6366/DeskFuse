# 多显示器任意布局实现（一期）

状态：新增独立模型、精确边段路由、私有持久化和最小编辑入口；已编译 `DeskFuseCore`、`DeskFuseAppSupport`、`DeskFuseApp`。未运行测试、App、真实显示器、CGEvent 或双机输入。现有单边 `ScreenBoundary`、`DevicesModel/DevicesView`、`NativePreferences`、`Settings`、`Package.swift` 均未修改，最终接线由父级完成。

## 1. 目标与边界

- 一个布局同时保存多台本机显示器和多个对端显示器的二维矩形位置、尺寸与缩放关系。
- 共享边只按实际重叠的边段路由；角接触、缝隙和未覆盖的边段不产生跨屏。
- 输出可直接替换 `ScreenBoundary` 的进入/入点/返回/本机落点决策。
- 仍然只有一个输入控制者：路由的 `active` 是单一显示器，不能表示两个同时活跃的 peer。
- 布局模型和持久化不取得输入锁、不申请权限、不捕获事件、不移动光标。
- 对端/显示器 ID、设备数、显示器数和持久化字节数都有上限。

## 2. 新增文件

| 路径 | 作用 |
| --- | --- |
| `native/macos/DeskFuseCore/InputLayout/ScreenLayoutTypes.swift` | 上限、错误、矩形、显示器身份、显示器、边段、决策和路由选项 |
| `native/macos/DeskFuseCore/InputLayout/ScreenLayout.swift` | 布局校验、编辑、接缝/诊断、Codable |
| `native/macos/DeskFuseCore/InputLayout/ScreenLayoutRouting.swift` | 精确边段选择、入点计算、单活动路由 `ScreenLayoutRoute` |
| `native/macos/DeskFuseCore/InputLayout/ScreenLayoutComposer.swift` | 本机原生排列归一化、对端整组贴边放置、已保存位置保留 |
| `native/macos/DeskFuseCore/InputLayout/ScreenLayoutStore.swift` | 独立 actor、私有 JSON 持久化 |
| `native/macos/DeskFuseAppSupport/NativeScreenLayout.swift` | App 侧组合入口、旧 `PeerScreenLayout.side` 兼容、中文错误 |
| `native/macos/DeskFuseApp/ScreenLayoutEditorModel.swift` | 最小编辑模型：选择、改坐标、应用、保存 |
| `native/macos/DeskFuseApp/ScreenLayoutEditorView.swift` | 无装饰的 `Form` 风格编辑界面 |
| `native/macos/DeskFuseApp/ScreenLayoutMiniMap.swift` | 只读布局缩略图与接缝高亮 |
| `native/macos/DeskFuseApp/ScreenLayoutWindowController.swift` | 独立窗口入口，供父级从菜单/设备页打开 |

SwiftPM 会自动纳入目标目录下的新文件，因此不需要修改 `Package.swift`。

## 3. 模型与坐标空间

### 3.1 两套坐标

- `frame: ScreenLayoutRect`：共享布局空间，用户可编辑。它决定显示器之间的相对摆放、宽高和视觉缩放。
- `nativeBounds: InputDisplayBounds`：真正注入指针的坐标空间。本机是 CG 全局 point，对端是 peer 公告的显示器 bounds。

`ScreenLayoutTypes.swift` 只在新文件里为 `InputDisplayBounds` 补充 `Codable` / `Hashable` conformance，没有修改 `InputWireMessage.swift` 的定义或校验。

跨屏入口按比例映射，不把像素偏移直接相加：

1. 指针在源显示器 `nativeBounds` 中的比例 `u/v`。
2. 映射到源 `frame` 的共享布局坐标，用该坐标落在哪条重叠边段选择目标。
3. 把共享布局坐标按目标整条边的 native 比例换算到 `nativeBounds`，再应用入口内缩和远端溢出。

因此同一块 4K 显示器可以被缩成布局里的一半大小，边段仍按比例对应，不会因分辨率不同错位。

### 3.2 身份与上限

`ScreenLayoutDisplayKey` 由 `deviceFingerprint + displayID` 组成：

- 设备指纹必须是 64 位十六进制，内部规范化为 `DeviceID.fingerprint`。
- `displayID` 非空、UTF-8 不超过 128 字节、不含控制字符。
- 同一设备内 `displayID` 唯一；布局内 `key` 唯一。

`ScreenLayoutLimits`：

| 项 | 上限 |
| --- | --- |
| 设备数（含本机） | 8 |
| 显示器总数 | 32 |
| 单设备显示器数 | 16（与 `InputLeaseWireMessage.targets` 一致） |
| 坐标绝对值 | 1,000,000 |
| 显示器宽/高 | ≥ 1 |
| 边接触容差 | 0.5 point |
| 可路由边段最短长度 | 1 point |
| 持久化文件 | 512 KiB |

### 3.3 布局角色

`ScreenLayout.localDevice` 是唯一拥有指针的设备指纹。角色由设备推导，不能手写：

- `deviceFingerprint == localDevice` → `.local`
- 其他设备 → `.remote`

校验会拒绝角色与设备不一致、没有本机显示器、重复显示器、重复 peer 设备。

## 4. 校验与边段

`ScreenLayout` 的初始化、编辑和 JSON 解码都会走同一套校验：

1. 非空；修订号 > 0；设备/显示器数量在上限内。
2. 每个 `frame` 的坐标和宽高有限，宽高 ≥ 1，四边在坐标上限内。
3. 任意两块显示器不能有超过 `0.5 point` 的面积重叠；`0.5 point` 以内按接触处理。
4. 至少一台本机显示器；每台设备至少一台显示器。
5. `displayID` / 设备指纹 / 名称有效性。

`ScreenLayout.seams(from:key)` 生成有向边段：

- 两矩形垂直相接时，`overlap` 取双方 y 区间交集；水平相接时取 x 区间交集。
- 交集长度必须 ≥ `minimumSeamLength`，因此角接触不会生成边段。
- 每个方向都生成独立接缝（A→B 与 B→A），入点使用目标自己的宽高与内缩。
- 边段范围是共享布局坐标，不是 native point；这就是“精确边段”的来源。

`ScreenLayout.diagnostics()` 额外返回：所有接缝、仅角接触的显示器对、从本机经接缝不可达的显示器，以及本机↔本机接缝（macOS 自己处理，不申请对端租约）。

## 5. 路由语义

`ScreenLayoutRoute` 持有布局和一个 `active` 显示器。`activePeer` 只有在控制远端时才是单个指纹；没有“多个活跃 peer”的表示。

### 5.1 替换 `ScreenBoundary`

| 旧 API | 新 API |
| --- | --- |
| `shouldEnter(previous:current:otherLocalDisplays:)` | `route.decision(previous:current:)`，取 `.cross` 且 `intent == .enterRemote` |
| `remoteEntry(from:)` | `crossing.entry` |
| `shouldReturn(anchor:dx:dy:)` | `route.decision(anchor:dx:dy:)`，取 `.cross` 且 `intent == .returnLocal` |
| `localReturn(from:)` | `crossing.entry` |
| `otherLocalDisplays` 抢占检查 | `intent == .localNative`，调用方忽略，让 macOS 原生跨屏 |
| `side` 单边选择 | 布局中的任意接缝；`PeerScreenLayout.side` 只作为首次组合提示 |

### 5.2 触发规则

- 本机指针被系统钳制在屏内：距边 `0...localEdgeInset`（默认 2 point）且向外移动才触发。
- 对端指针由增量积分得到：必须真的越出边（距离 < 0）且继续向外移动才触发。
- 指针沿边滑动但不对该边向外移动时不触发。
- 同一位置同时满足两条边（角落）时，只有一条边的向外速度明显占优才通过；否则返回 `.blocked(.cornerAmbiguous)`。
- 同一侧有多块对端显示器时，只有包含当前沿边坐标的那段接缝参与选择；正好压在两段边界上返回 `.blocked(.ambiguousTargets)`。

### 5.3 入点

- 对端目标入口内缩 `2 point`，本机目标内缩 `7 point`（与旧 `remoteEntry` / `localReturn` 一致）。
- 沿边坐标按目标 native 长度映射，落在 `0...length-1` 内。
- 对端指针越出边的真实溢出量按布局缩放换算后保留，并限制在目标尺寸的一半以内；本机被钳制的指针溢出为零。
- 最终入口再用 `InputDisplayBounds.clamped` 兜底，不会落到目标矩形外。

### 5.4 意图

| 源 | 目标 | `intent` | 调用方动作 |
| --- | --- | --- | --- |
| 本机 | 本机 | `.localNative` | 不申请租约；用 `followLocalPointer` 更新活动屏 |
| 本机 | 对端 | `.enterRemote` | 申请目标显示器租约后 `commit` |
| 对端 | 本机 | `.returnLocal` | 释放租约、把光标放到 `entry` |
| 对端 | 对端 | `.switchRemote` | 先释放旧租约，再申请新显示器；仍只有一个执行线程 |

`ScreenLayoutRoute.commit(crossing)` 只在 `crossing.source == active` 时移动 `active`；过期决策不能激活第二个 peer。`.switchRemote` 必须等新租约授予后再 `commit`，旧租约未释放前不要提交。

## 6. 组合与默认摆放

`ScreenLayoutComposer.compose` 接收当前本机/对端描述符和已保存布局：

- 已保存布局属于同一本机设备时优先保留所有已有坐标，不因主屏原点变化而平移。
- 新本机显示器沿用它与现有本机显示器一致的原生相对偏移。
- 新对端显示器作为一组贴到锚点显示器边上，组内相对排列不变；`preferredSide`（旧 `PeerScreenLayout.side`）只用于首次无保存位置时选择方向。
- 锚点本机屏的物理边缘如果已被另一块本机屏占用，默认摆放会跳过该边（macOS 原生跨屏优先），改试整个桌面外框的同方向。
- 首选方向被占用时，先尝试整个桌面外框的同方向，再尝试其他方向，保证不重叠。
- 当前未连接的其他 peer 的已保存显示器保留，便于热插拔后恢复位置、由 UI 显示为不可用。
- 默认吸附只参考当前连接显示器的外框；离线 peer 的保存位置仍参与防重叠，但不会把新显示器拖到远处。
- 不读取 CG 状态、不改变 macOS 显示器排列；调用方传入已有的 `InputDisplayDescriptor`。

`NativeScreenLayout.compose(...)` 是 App 侧包装，额外接受旧 `PeerScreenLayout` 作为 `side` 提示。

## 7. 持久化

`ScreenLayoutStore` 是独立 actor，只做文件读写：

- 文件位置由 `ScreenLayoutStore(directory:)` 决定：`<directory>/screen-layout.json`。
- 当前 App 接线把 `directory` 设为应用目录下的 `ScreenLayouts/`，即 `~/Library/Application Support/DeskFuse-v2-Development/ScreenLayouts/screen-layout.json`。
- 读取前检查普通文件、大小上限；JSON 解码后重新走布局校验。
- 写入使用原子替换，最终权限 `0600`；目录不存在时创建。
- 损坏或超限文件不会被静默覆盖，返回明确错误；编辑器显示错误并保留原文件。
- 每次 `load()` 都读盘，不在 actor 内缓存布局，避免编辑窗口与连接侧两个 store 实例读到旧值。
- `revision` 在每次编辑/组合时递增，当前只用于诊断和未来冲突检测；多实例写盘仍是最后写入者获胜。
- 不持有输入锁、不创建 lease、不启动 capture。

该文件的边界是“当前用户私有目录 + 普通文件 + 0600”，不是对抗同用户恶意进程的安全沙箱。

## 8. 最小编辑入口

`ScreenLayoutEditorWindowController(store:layout:)` 打开一个独立窗口：

- 左侧选择显示器；
- 右侧编辑 X/Y/宽/高；
- “应用坐标”只改内存草稿；“保存”会先应用当前字段，再写盘；
- 显示共享边数量和每条接缝的目标/长度；
- 缩略图显示矩形与绿色共享边段；
- 不提供美化、自动吸附或拖拽；父级可以后续替换 UI。

模型 `ScreenLayoutEditorModel` 不依赖 `DevicesModel`，父级可以在连接建立后调用 `apply(layout)` 注入当前布局。
保存成功后模型调用可选的 `didSave(layout)`，父级用它把新布局同步回 `DevicesModel` 的内存路由。

## 9. `DevicesModel` 接线点（父级执行）

以下代码点位于 `native/macos/DeskFuseApp/DevicesModel.swift`。本批没有修改该文件。

### 9.1 字段与初始化

```swift
private let screenLayoutStore: ScreenLayoutStore
private var screenLayout: ScreenLayout?
private var screenRoute: ScreenLayoutRoute?
private var pendingScreenCrossing: ScreenLayoutCrossing?

// init(directory:ephemeral:runtime:)
screenLayoutStore = ScreenLayoutStore(directory: directory)
```

`ScreenLayoutStore.init` 不是 async，可以在现有 `init` 直接构造。它只保存 URL，不读写文件。

### 9.2 收到 peer `targets` 后组合布局

在 `onInputLease` 的 `.targets(generation:displays:)` 分支中，先完成现有 generation / `inputControlling` 检查和 `inputRemoteDisplays` 更新，再调用：

```swift
refreshScreenLayout(peerDisplays: displays, peer: opened.snapshot.peer)
```

新增方法：

```swift
private func refreshScreenLayout(peerDisplays: [InputDisplayDescriptor], peer: DeviceID) {
    guard let opened = main, !inputControlling,
          let localDevice = try? DeviceID(fullFingerprint: localFingerprint.replacingOccurrences(of: " ", with: "")),
          !inputLocalDisplays.isEmpty else { return }
    let localDisplays = inputLocalDisplays
    let anchor = try? ScreenLayoutDisplayKey(device: localDevice, displayID: inputLocalDisplayID)
    let legacy = runtime?.preferences.screenLayouts[peer.fingerprint]
    Task { [weak self] in
        guard let self else { return }
        do {
            let saved = try await self.screenLayoutStore.load()
            let layout = try NativeScreenLayout.compose(
                localDevice: localDevice,
                localDisplays: localDisplays,
                peerDevice: peer,
                peerDisplays: peerDisplays,
                saved: saved,
                legacy: legacy,
                anchor: anchor
            )
            guard self.main === opened, !self.inputControlling else { return }
            let active = try ScreenLayoutRoute(
                layout: layout,
                active: anchor ?? layout.localDisplays[0].key
            )
            self.screenLayout = layout
            self.screenRoute = active
        } catch {
            self.inputError = NativeScreenLayout.message(for: error)
        }
    }
}
```

说明：

- 现在 App 只有单个 peer，`peerDisplays` 就是这个 peer 的 `targets`。多 peer 时用 `ScreenLayoutComposer.compose(peers:)` 一次组合，路由目标仍只有一个 active。
- `anchor` 是当前 `inputLocalDisplayID`；没有选择时用第一块本机屏。
- 布局解码/校验失败只设置 `inputError`，不要断开已有的剪贴板/连接；除非布局热插拔导致输入目标失效，才走现有断开路径。

### 9.3 本机指针监视

`startBoundaryMonitor()` 的指针事件循环（`MacPointerMonitor`）里，保留现有 `screenCrossing`、权限、冷却和物理按键检查，把每次构造 `ScreenBoundary` 替换为：

```swift
guard var route = self.screenRoute,
      let previous = self.boundaryPoint else { self.boundaryPoint = current; continue }
self.boundaryPoint = current
_ = route.followLocalPointer(current)
self.screenRoute = route
guard let decision = self.screenRoute?.decision(previous: previous, current: current),
      case let .cross(crossing) = decision,
      crossing.intent == .enterRemote else { continue }
```

然后在现有“无按住键/按钮”检查通过后：

```swift
self.boundaryCooldown = NativePairingClock.milliseconds + 1_000
await self.beginInputControl(entry: crossing.entry, crossing: crossing)
```

`.localNative` 直接忽略，让 macOS 原生处理；`followLocalPointer` 会把 `active` 更新到指针真正所在的本机显示器。

### 9.4 开始控制

把现有签名：

```swift
func beginInputControl(entry: InputAnchor? = nil, boundary: ScreenBoundary? = nil) async
```

替换/扩展为：

```swift
func beginInputControl(entry: InputAnchor? = nil, crossing: ScreenLayoutCrossing? = nil) async
```

内部按 `crossing?.target.key.displayID ?? inputRemoteDisplayID` 找 peer 显示器，沿用现有 `source.request`、等待 grant、`source.begin(anchor:)`、`boundaryEnteredAt` 和 capture 生命周期。授租成功后再提交路由：

```swift
if var route = screenRoute, let crossing, route.commit(crossing) {
    screenRoute = route
}
inputRemoteDisplayID = crossing?.target.key.displayID ?? inputRemoteDisplayID
pendingScreenCrossing = nil
```

`.switchRemote` 不能在旧 lease 仍活跃时提交；先 `endInputControl()`，等 `source.phase == .idle` / 旧 capture 关闭，再以 `pendingScreenCrossing` 启动新目标。

### 9.5 返回本机

`drainInputCapture()` 的 `.motion(totals)` 分支中，把 `activeBoundary.shouldReturn/localReturn` 替换为：

```swift
if var route = screenRoute, !source.hasHeldControls,
   NativePairingClock.milliseconds - boundaryEnteredAt >= 300 {
    let decision = route.decision(anchor: source.currentAnchor, dx: totals.dx, dy: totals.dy)
    if let crossing = decision.crossing {
        switch crossing.intent {
        case .returnLocal:
            if route.commit(crossing) { screenRoute = route }
            boundaryReturn = crossing.entry
            endInputControl()
            return
        case .switchRemote:
            pendingScreenCrossing = crossing
            endInputControl()
            return
        default:
            break
        }
    }
}
try source.move(dx: totals.dx, dy: totals.dy, scrollX: totals.scrollX, scrollY: totals.scrollY)
```

`completeBoundaryReturn()` 不需要改：`boundaryReturn` 已经是本机 native 坐标。

### 9.6 持久化与 UI 入口

- 连接建立/布局组合成功后，调用 `try await screenLayoutStore.save(layout)` 一次；编辑窗口保存也写同一路径。
- `DevicesModel` 与编辑窗口必须用同一个应用 `directory` 构造 `ScreenLayoutStore`，否则会各自读写不同文件。
- 现有 `persistScreenLayout()` 继续保存旧 `PeerScreenLayout`，用于升级/回退兼容；不要用它替代任意布局。
- 在 `ApplicationDelegate.installMenus()` 增加“多显示器布局…”菜单项，打开：

```swift
ScreenLayoutWindowController(
    store: devicesController!.model.screenLayoutStore,
    layout: devicesController!.model.screenLayout
)
```

父级可以把 `screenLayoutStore` / `screenLayout` 改为 `internal` 可读，或在 `DevicesModel` 增加 `func makeScreenLayoutWindowController()` 统一创建。

### 9.7 不可破坏的约束

- 同一时刻只有一个 `ScreenLayoutRoute.active`，也只允许一个输入 lease/执行线程。
- 当前接线若用 `routingLayout + activeLayoutDisplay` 两个字段，语义必须与 `ScreenLayoutRoute` 相同：`activeLayoutDisplay` 最多一个，且只在新租约授予后更新；后续可收敛到 `ScreenLayoutRoute.commit`。
- 切换到另一个 peer 或另一块远端显示器前，先释放旧 lease 并等旧 capture 关闭；不要并发申请两个目标。
- `ScreenLayoutRoute.commit` 只接受从当前 `active` 出发且目标仍在布局中的决策；不要绕过它手动设置两个远端。
- 显示器热插拔使布局 `nativeBounds` 过期时，以最新 `targets` 重新组合；如果旧 lease 的显示器消失，按现有 topology 变化路径撤销，不要继续注入。
- 已断开但仍保存在布局里的本机/对端显示器，应加入路由的 `unavailable` 集合，避免返回一个已经不存在的光标落点。

## 10. 与 v1 布局的关系

v1 Rust 输入拓扑（`crates/deskfuse-input/src/topology.rs`、`layout.rs`、`crossing.rs`）已经验证了以下语义，本实现按 Swift 产品需要重新落地：

- 放置是任意矩形，不是“左/右/上/下”单边；
- 边段取交集，角接触不映射；
- 本机指针被钳制，源边需要触发区补偿；对端指针保留真实越界量；
- 布局记忆按本机/对端拓扑归一化，已保存位置优先；
- 同一时间只有一个 controller。

本批没有迁移 v1 `layout_profiles` 到新模型；现有 `LegacySettingsConversion` 仍按原规则处理。父级接入后，可以在迁移层把“恰好一个本机/远端显示器”的 v1 记录建成 `NativeScreenLayout.companion`，多显示器记录交由 `ScreenLayoutComposer` / 编辑器确认。

## 11. 验证记录

已执行（仅编译）：

```sh
swift build --package-path native/macos --target DeskFuseCore
swift build --package-path native/macos --target DeskFuseAppSupport
swift build --package-path native/macos --target DeskFuseApp
swift build --package-path native/macos --product DeskFuseNativeApp
git diff --check
```

新增文件是未跟踪文件，`git diff --check` 不会覆盖它们；已额外用 `rg` 检查没有行尾空白。

未执行：单元测试、App 启动、真实显示器读取、CGEvent、输入捕获、双机跨屏、热插拔、权限撤回、发布。

因此本文件证明的是 API 和实现可编译、类型边界完整；不能证明真实双机延迟、光标落点手感、TCC 权限、显示器缩放/旋转或 macOS 原生跨屏共存行为。父级接线后仍需集中验收：

- 本机多屏与对端多屏任意摆放/缩放；
- 窄边段、角接触、显示器上下错位；
- 快速触边、按住键/按钮、输入法/修饰键；
- 两端同时请求租约、返回确认超时；
- 热插拔和布局文件损坏/超限。


## 实际 App 集成收尾

`DevicesModel` 的对端 `.targets` 更新后组合当前本机/对端显示器与保存布局。设备页“排列显示器…”打开真实编辑器，保存回调更新跨屏几何；已保存任意布局时禁用旧方向选择器，防止界面方向与实际路由不一致。未保存时保留旧方向的首次布局提示。

本机边缘观察走 `layout.decision`，未在线的设备/显示器标记不可用；不能截走 macOS 已有本机邻接边。进入远端记录源屏逻辑缩放，远端运动按源/目标 scale 比值转换；返回和对端多显示器切换使用同一几何落点。切换显示器先停止捕获、等待旧 lease 释放确认，再为新 display 请求 lease，拒绝期间按压仍在的跨屏。

集成审查修正了部分重叠边段的目标整边比例，以及左右入屏时 X/Y 边界混用。布局文件改为同 FD 限长读取、读前后签名校验、`O_NOFOLLOW`、私有 owner/mode，损坏既存文件不会被普通保存静默覆盖。

App 当前仍只为一个已认证 main peer 建立输入连接；模型能保存多个设备，不代表已经并发连接全部 peer。真实多设备仲裁、跨设备屏幕切换和物理显示器手感仍未运行验证。
