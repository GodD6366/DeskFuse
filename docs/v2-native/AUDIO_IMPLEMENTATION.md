# 一期音频独立核心

> 状态：Phase 1 音频核心已实现并通过编译检查；**未接入 libopus、CoreAudio HAL、虚拟驱动和 Control 消息层**，未运行音频、麦克风、驱动、硬件、App、PoC 或测试，也没有端到端延迟/音质验收。
>
> 代码边界：`native/macos/DeskFuseCore/Audio/**`。本文档是唯一相关文档；未修改 `Package.swift`、旧音频实现或其他目录。

## 1. 目标与结论

本阶段把音频从旧版 Rust/QUIC 麦克风链路中拆出，形成可独立编译、无 Rust 依赖的 Swift 音频核心。它提供：

- 默认关闭、绑定主 `PeerSession`、双向独立、可撤销的会话授权状态机；
- 有界 Opus 包格式、序号回绕处理、48 kHz 单调时间戳；
- 有界 jitter buffer、自适应目标延迟、丢包 PLC 调度、欠载/溢出/重同步；
- 时钟漂移估计与 ±0.5% 有界线性重采样；
- 静音/DTX、淡入淡出、基础噪声门；
- 明确的 codec 依赖注入接口和未接入状态。

当前代码可以编译、可以调用，但默认注入的是 `AudioCodecUnavailable`：采集方向的编码会返回 `codecUnavailable`，播放方向的解码/播放同样会失败。**不能把当前编译通过表述为音频可用。**

## 2. 文件结构

| 文件 | 职责 |
|---|---|
| `AudioTypes.swift` | 会话/方向/端点/传输类型、参数校验、QUIC/TCP 预算、PCM 帧、单调时间函数 |
| `AudioPacket.swift` | 32B 音频包头、严格编解码、序号回绕、时间戳边界、Opus TOC/帧表校验 |
| `AudioCodec.swift` | `AudioOpusCoding` 注入协议、`AudioCodecUnavailable`、集成状态与 HAL 边界协议 |
| `AudioAuthorization.swift` | 默认关闭的授权、可信 peer、主会话 binding、双向 grant、撤销效果 |
| `AudioJitterBuffer.swift` | 有界重排/丢包窗口、自适应目标延迟、PLC 调度、欠载/溢出/重同步 |
| `AudioDrift.swift` | 端点回归漂移估计、±0.5% 有界重采样与斜率限制 |
| `AudioDSP.swift` | 静音检测、噪声门、淡入淡出、PLC 淡出回退、采集/渲染处理链 |
| `AudioSession.swift` | 会话生命周期、`AudioSourceSession`、`AudioSinkSession`、`AudioCoordinator` |

核心不 `import CoreAudio`/`AVFoundation`，也不建立 socket、设备或进程。

## 3. 授权与主会话 binding

`AudioAuthorizationPolicy` 默认 `isEnabled = false`，可信 peer 集合最多 64 个。`AudioCoordinator` 默认使用 `.disabled` 策略。

关键规则：

- 音频请求必须同时满足：功能已启用、peer 在可信集合、存在主 `AudioPeerSession` binding、请求 peer 等于 binding peer。
- `AudioPeerSession` 包含 `peer + mainSessionID + generation`；音频包必须绑定当前主会话。调用 `bindMainSession` 切换到新的主会话时，旧方向的 grant 全部关闭并返回 `.mainSessionChanged` 效果。
- `.capture` 与 `.playback` 各自独立持有 grant、音频 session ID、预算和失败状态；播放方向失败不会关闭采集方向。
- 每个方向容量为 1；第二个请求得到 `.directionBusy`，不会静默替换。
- `revoke(peer:)` 清除该 peer 的信任、主 binding 和两个方向；`revokeAll()` 清除全部信任与 binding。撤销通过 `AudioAuthorizationEffect` 返回需要关闭的具体 grant，不依赖 UI 猜测。
- `systemOutput` 是预留能力，默认不允许；即使策略允许，当前也没有 HAL 实现，`AudioIntegrationStatus` 会报告 `render_hal=not_attached`。

`AudioAuthorization` 只做本地状态判断，不把配对成功当作音频授权，也不读取发现缓存。

## 4. 会话生命周期

`AudioSessionLifecycle` 的相位为 `negotiating → active → draining → closed`。

- 协商超时：3 s（与旧版打开/应答超时一致）。
- 播放媒体停顿：1.5 s 无有效包后失败并关闭该方向；采集方向不因 DTX 停顿而误判。
- 优雅停止：播放方向可进入 500 ms draining，先做淡出再关闭；采集方向立即停止并清空有界队列。
- 本地单调时钟回退：返回/记录 `clockRegressed` 并关闭对应方向，不产生负延迟或负数组下标。
- 重连隔离：每次重启音频必须使用新的随机 `AudioSessionID`。旧 session 的包在 coordinator 和 sink 两层都被拒绝（`staleSession`），不会进入 jitter buffer。

`AudioCoordinator` 是可序列化调用的纯状态结构，不做 actor 隔离；调用方必须保证同一实例的调用顺序（例如在音频/会话 actor 内）。

所有 `nowNanos` 必须来自同一单调时钟。接收与播放回调可以使用各自的采样点；jitter buffer 和会话生命周期分别维护接收侧/控制侧时钟守卫，避免两个回调交错时把正常调度误判为时钟回退。

## 5. 传输预算

QUIC 与 TCP 明确分开，当前数值是 Phase 1 候选值，不是冻结预算：

| 项目 | QUIC | TCP |
|---|---:|---:|
| 帧长 | 5 ms（允许 5/10/20） | 固定 20 ms（其他帧长直接拒绝） |
| 初始目标延迟 | 10 ms | 80 ms |
| 最小/最大目标延迟 | 3/40 ms | 30/250 ms |
| 迟到窗口 | 250 ms | 500 ms |
| 发送队列 | 64 包 / 64 KB | 32 包 / 32 KB |
| 接收 buffer | 64 包 | 48 包 |

TCP 使用独立的 `AudioTransportBudget.tcp`。没有把 QUIC 的 <20 ms 目标套到 TCP 上，也没有在 TCP 模式宣称正常 QUIC 音频 SLO。最终值需 Phase 0A 实测后冻结。

## 6. 音频包与 Opus 边界

候选包头 32B（小端）：

```text
0   [4B] magic "DFA1"
4   [1B] version=1
5   [1B] kind: opus=1 / silence=2 / discontinuity=3
6   [1B] flags（仅 bit0 endOfBurst；其他位拒绝）
7   [1B] reserved=0
8   [8B] audio_session_id
16  [4B] seq
20  [8B] timestamp_48k
28  [2B] opus_len
30  [2B] reserved=0
32  ...  payload
```

严格校验：

- 总包长必须在 `header … 1400B` 与协商上限内；`opus_len` 必须等于实际载荷长度。
- 未知版本、未知 kind、未知 flags、非零保留字节、错误 magic 全部拒绝。
- 时间戳上限 `1 << 42` 个 48 kHz 样本，避免后续纳秒换算和加法溢出。
- 序号使用半区间回绕比较；重复、过旧、相等序号不会覆盖新音频。回绕后的序列仍保持“新序号距离小于 2^31”约束。
- 包类型 `opus` 不能由裸 `Data` 构造：公共 API 只接受已验证的 `AudioOpusPayload`；`AudioPacket.decode` 会解析 Opus TOC 后才接受。静音/断流包必须为空载荷。

`AudioOpusPayload` 解析 RFC 6716 TOC：

- 支持 code 0/1/2/3 的 1/2/任意帧布局、CBR/VBR、padding；
- 每帧 1…1275B，帧数 1…48，总时长不超过 120 ms；
- 包总时长必须等于协商的 5/10/20 ms；
- 立体声位不能超过协商声道数。

这保证 PCM 不会被当作 Opus 直接发包；但它不是密码学证明，也不能验证码流内容是否真的是可解码语音。真正的解码仍由注入的 codec 完成。

## 7. Codec 注入与未接入状态

```swift
public protocol AudioOpusCoding: Sendable {
    var identifier: String { get }
    var availability: AudioCodecAvailability { get }
    func encode(pcm: AudioPCMFrame, duration: AudioFrameDuration, bitrate: Int) throws -> AudioOpusPayload
    func decode(_ payload: AudioOpusPayload, targetChannelCount: Int) throws -> AudioPCMFrame
    func conceal(duration: AudioFrameDuration, channelCount: Int) throws -> AudioPCMFrame
}
```

- 采集链路调用 `encodeFrame`，要求输入正好是一帧 48 kHz PCM；播放链路再次校验解码帧长和声道。
- 默认 `AudioCodecUnavailable` 的 `availability` 为 `.notLinked`，三个方法都抛出 `codecUnavailable`，不会生成假 Opus。
- `AudioIntegrationStatus.phase1Unattached` 明确报告 `opus=not_linked`、capture/render HAL 与虚拟驱动均未连接；`isEndToEndCapable == false`。
- 本机虽然存在 `/opt/homebrew/lib/libopus.dylib`（仅只读定位），代码没有引用该绝对路径。后续接入必须由构建系统提供模块/库路径，不能把 Homebrew 绝对依赖写死。
- `AudioCaptureSource` / `AudioRenderSink` 只定义边界协议，没有实现；当前模块不会打开麦克风、设备或驱动。

## 8. 接收路径

`AudioSinkSession.receive` → `AudioJitterBuffer` → `AudioSinkSession.pull`：

1. 校验 session ID、binding、方向授权、生命周期相位。
2. 按序号插入有界重排窗口；重复/过旧/溢出丢包，最新包优先。
3. 用到达间隔与源时间戳间隔的 EWMA 估计抖动；目标延迟 `minDelay + 2 × jitter`，单次上调最多 5 ms，下降最多 1 ms/s，限制在传输预算内。
4. 到达播放 deadline 时：
   - 有连续包：输出包；
   - 缺包：按帧调度 PLC，最多 `maximumConcealedFrames`（默认 6）；
   - PLC 超限：丢弃旧队列并重同步到最新包；
   - 空队列/迟到超过窗口：回到静音，等待新锚点，不无限补帧。
5. 解码成功后做漂移补偿；重采样器需要一帧预热，预热帧输出静音而不是重复播放同一帧。
6. 渲染链 sanitize → 噪声门 → 淡入淡出；PLC 内容优先用注入 codec 的原生 concealment，失败时使用有界淡出回退。

时钟/溢出边界：

- jitter buffer 容量、目标延迟、迟到窗口、PLC 帧数都有硬上限；
- 本地时钟回退立即返回 `clockRegressed`；
- 源时间戳回退返回 `timestampRegression`；
- 超大时间戳跳跃（超过 buffer 容量 + 最大延迟）直接重锚，不播放积压旧语音；
- 所有播放推进都使用饱和加法，时间戳/序号不会产生负值。

## 9. 漂移与重采样

`AudioDriftEstimator` 在最多 512 个观测的窗口内用首尾端点回归估计 ppm，至少 500 ms 才标记 reliable；结果限制在 ±5000 ppm，任何本地/源时钟不连续都会重置。

`AudioBoundedResampler`：

- 比例限制 `1 ± 0.005`；
- 每次处理最多改变 50 ppm，避免音高跳变；
- 待处理帧最多 8192，输出每次最多输入帧数 + 8；
- 线性插值保留 1 帧 lookahead，`flush()` 最多输出 2 帧；
- 非有限样本替换为 0，溢出的旧帧计入 `overflowDroppedFrames`。

下一阶段若需要更好音质，可在同一 `AudioOpusCoding` 边界之外替换为窗函数/多相重采样，但必须先保持现有比例和缓冲上限。

## 10. 采集路径

`AudioSourceSession.submit`：

1. 要求固定帧长的 48 kHz PCM；不对不完整帧做隐式拼接。
2. 采集链做 sanitize、静音检测（默认 -60 dBFS、3 帧 hangover）、噪声门（默认 -55 dBFS、6 dB 回差）和 20 ms 淡入。
3. 静音时不编码伪 Opus，而是发送显式 `silence` 包，保持序号和时间戳连续。
4. 编码成功后检查 `header + payload ≤ maximumPacketBytes`，再进入有界发送队列。
5. `pollOutbound` 每次最多取一个预算的包，丢弃超过传输延迟预算的旧包；队列满时丢最旧包，统计 `expiredPackets`/`overflowDrops`。

默认噪声门是语音场景的候选参数，尚未做主观音质验收；需要时可注入自定义 `AudioCaptureProcessor`。

## 11. 调用方式

```swift
var coordinator = AudioCoordinator() // 默认关闭
let peer = try AudioPeerID(publicKeyHash: hash)

_ = coordinator.setPeerTrusted(peer, trusted: true)
_ = coordinator.setFeatureEnabled(true)
let main = try AudioPeerSession(peer: peer, mainSessionID: 42, generation: 7)
_ = coordinator.bindMainSession(main)

let params = try AudioSessionParameters(channels: 1, frameDuration: .ms5)
let mediaID = AudioSessionID.systemRandom()
_ = coordinator.startSource(
    peer: peer,
    parameters: params,
    transport: .quic,
    sessionID: mediaID,
    codec: codec,          // 当前默认 AudioCodecUnavailable()
    nowNanos: AudioMonotonicClock.nowNanos()
)
_ = coordinator.markNegotiated(direction: .capture, nowNanos: AudioMonotonicClock.nowNanos())

// 采集回调：固定 5 ms 帧
_ = coordinator.submitCapture(frame, nowNanos: now)
for packet in coordinator.pollOutbound(nowNanos: now) {
    let bytes = try packet.encoded(maximumPacketBytes: params.maximumPacketBytes)
    // 交给 Transport；当前模块不建立连接
}

// 接收/播放
for received in datagrams {
    _ = coordinator.receiveDatagram(received.data, arrivalNanos: now)
}
switch coordinator.render(nowNanos: now) {
case let .samples(pcm), let .conceal(pcm, _):
    // 交给 HAL；当前未接入
    _ = pcm
default:
    break
}

let closures = coordinator.tick(nowNanos: AudioMonotonicClock.nowNanos())
```

Control 层尚未生成 `AudioSessionRequest/State`；调用方需要把协商结果映射到 `markNegotiated`，把错误映射为本模块的关闭原因。

## 12. 编译验证

因为同一 target 中可能同时存在其他 agent 的未完工文件，验证使用只包含 `Audio/*.swift` 的临时快照，不修改 `Package.swift`：

```bash
D=$(mktemp -d /tmp/deskfuse-audio-check.XXXXXX)
cp native/macos/DeskFuseCore/Audio/*.swift "$D"/
swiftc -typecheck -warnings-as-errors -swift-version 6 \
  -target arm64-apple-macos15.0 "$D"/*.swift
swiftc -typecheck -warnings-as-errors -swift-version 6 \
  -target x86_64-apple-macos15.0 "$D"/*.swift
swiftc -emit-module -parse-as-library -warnings-as-errors -swift-version 6 \
  -target arm64-apple-macos15.0 -module-name DeskFuseAudioCore \
  -emit-module-path "$D/DeskFuseAudioCore.swiftmodule" "$D"/*.swift
```

另用只含公共 API 调用的临时客户端文件，对生成的 `.swiftmodule` 做 `import` + `-typecheck`，确认授权、binding、启动、协商、提交帧和 tick 均可从外部模块调用。

实际结果：arm64/x86_64 typecheck、module 生成和外部客户端 typecheck 均通过（Swift 6.4.2）。这是编译结论，不是运行时、音频设备或双机互操作结论。

## 13. 尚未接入 / 未验证

- libopus 本体与 C 桥接、Opus 原生 PLC、编码器码率/复杂度调优；
- CoreAudio 采集/渲染、AudioServerPlugIn、虚拟麦克风驱动、共享内存生命周期；
- 旧版的输入设备选择、采集电平/波形、驱动安装状态、HAL 读者进程检测、锁屏/休眠暂停、回环反馈通道属于平台/UI 层，本核心只保留会话与授权状态；
- Control `AudioSessionRequest/State`、TCP Audio 逻辑流、QUIC Datagram 发送；
- 真实抖动/丢包/时钟漂移测量、TCP 队头阻塞预算冻结、端到端 <20 ms 验收；
- 完整黄金向量（序号回绕、连续丢包、重连旧包、时钟跳变）、确定性故障注入；
- Windows 对应实现与跨栈互操作；
- UI 错误文案和“发现—诊断—反馈”入口。当前错误以枚举返回，尚未投影到界面。

因此当前支持声明应为：**音频核心逻辑已编译通过；音频功能未接入、未验收。**

集成审查补充：接收窗口接受恰好等于expected sequence的迟到补包；漂移重采样方向按本机耗时相对源采样时钟校正，输入步长限制±0.5%，源时钟跳变重置估计。同一main binding内不复用媒体session ID，最多1024次，防止已释放会话的旧包进入新会话。Opus TOC/framing仅结构校验，不能代替真实解码器验证。

全量Swift产品以HEAD源码快照叠加本Audio目录编译通过；没有运行测试、音频或驱动。
