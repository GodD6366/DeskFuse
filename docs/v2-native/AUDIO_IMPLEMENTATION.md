# 一期音频独立核心

> 状态：Phase 1 音频核心、真实 libopus 编解码和显式 CoreAudio 采集适配已实现并通过双架构编译/链接检查；**未接入 Transport、App/UI、Control 消息层和虚拟麦克风驱动**，未运行音频、麦克风、驱动、硬件、App、PoC 或测试，也没有端到端延迟/音质/权限验收。
>
> 代码边界：`native/macos/DeskFuseCore/Audio/**`、`native/macos/DeskFuseAppSupport/NativeAudioCapture.swift`、`native/macos/COpus/**`、`native/third-party/opus/**`。`Package.swift` 只新增 `COpus` 目标及 `DeskFuseCore` 对它的依赖；未修改 Transport、旧音频实现、App/UI 或其他目录。

## 1. 目标与结论

本阶段把音频从旧版 Rust/QUIC 麦克风链路中拆出，形成可独立编译、无 Rust 依赖的 Swift 音频核心。它提供：

- 默认关闭、绑定主 `PeerSession`、双向独立、可撤销的会话授权状态机；
- 有界 Opus 包格式、序号回绕处理、48 kHz 单调时间戳；
- 有界 jitter buffer、自适应目标延迟、丢包 PLC 调度、欠载/溢出/重同步；
- 时钟漂移估计与 ±0.5% 有界线性重采样；
- 静音/DTX、淡入淡出、基础噪声门；
- 真实的 libopus 1.5.2 encode/decode/PLC（每会话独立状态）和显式 start/stop 的 CoreAudio 麦克风采集适配。

`AudioCodecUnavailable` 仍是核心的默认值，避免调用方在未显式注入时误以为有 codec。生产路径必须用 `OpusCodecFactory.makeCodec(for:)` 为每个会话创建实例。`NativeAudioCapture` 构造时不创建设备，只有调用 `start()` 才打开麦克风。**编译和链接通过不等于音频可用。**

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
| `OpusCodec.swift` | libopus 编解码/PLC、每会话实例、互斥、包长与帧数校验、确定性销毁 |

核心 `Audio/` 仍不 `import CoreAudio`/`AVFoundation`，也不建立 socket、设备或进程。C 边界和采集适配分别在 `COpus` 与 `DeskFuseAppSupport`。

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

## 7. 真实 libopus 接入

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
- `OpusCodec` 实现真实 `opus_encode_float` / `opus_decode_float` / 原生 PLC（`opus_decode_float(NULL)`），固定 48 kHz，支持 mono/stereo 和 5/10/20 ms。
- 每次 `makeCodec` 创建独立的 encoder/decoder。解码器的 PLC 历史属于实例状态，不能跨会话共享；`AudioSourceSession` 与 `AudioSinkSession` 应各自持有自己的实例。
- `OpusCodec` 用 `Mutex` 串行化 C 调用；`close()` 与 `deinit` 释放两个 libopus 对象，关闭后的调用返回 `codecRejected`，不会解引用已释放指针。
- 编码输出必须为正数、≤1276B，并再次通过 `AudioOpusPayload` 的 TOC/帧表/时长校验；解码与 PLC 的返回帧数必须精确等于协商帧长，否则报错。
- 默认 `AudioCodecUnavailable` 仍报告 `.notLinked`，用于明确“未注入”；不再声称默认路径可用。
- `OpusCodecFactory` 默认 32 kbps（取 `AudioSessionParameters.bitrate`）、complexity 10、VOIP/voice、VBR、关闭 libopus 内置 DTX（静音由核心的 `silence` 包负责）。

### 7.1 vendored 版本与构建

- 版本固定为 Opus **1.5.2**（上游 2024-09-11 Release）。
- 归档：`https://downloads.xiph.org/releases/opus/opus-1.5.2.tar.gz`
- SHA-256：`65c1d2f78b9f2fb20082c38cbe47c951ad5839345876e46941612ee87f9a7ce1`
- 许可证：BSD 3-Clause，见 `native/third-party/opus/COPYING`。
- `native/third-party/opus/PROVENANCE.md` 记录来源、裁剪范围与唯一本地补丁；`PATCHES.md` 给出补丁 diff。
- 只保留 `include/`、`src/`（核心 + repacketizer/extensions + float analysis）、`celt/`、`silk/`、`silk/float/`；排除 tests、demo、DNN/DRED/OSCE、multistream/projection 和架构汇编。
- `native/macos/Package.swift` 新增 C 目标 `COpus`，由 SwiftPM 直接编译 vendored 源码：

```text
-DOPUS_BUILD -DFLOAT -DVAR_ARRAYS -DPACKAGE_VERSION="1.5.2" -DHAVE_LRINT -DHAVE_LRINTF -DHAVE_ALLOCA_H
```

- `native/macos/COpus/vendor` 是指向 `native/third-party/opus/opus-1.5.2` 的相对符号链接。SwiftPM 要求 target 源码位于 package 根内，符号链接避免把同一份第三方源码复制两份。
- 不读取 Homebrew、pkg-config、`DYLD_*`、系统级 libopus 或网络；不存在运行时 `dlopen`/全局 dylib 查找。`df_opus_version_string()` 来自同一次静态编译。
- `AudioIntegrationStatus` 仍把 render HAL、虚拟驱动标为未连接，`isEndToEndCapable == false`。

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

### 10.1 CoreAudio 采集适配

`DeskFuseAppSupport/NativeAudioCapture.swift` 实现 `AudioCaptureSource`，边界固定：

- `init` 和静态设备枚举都不创建设备或启动采集；只有显式 `start()` 才创建 input-only HAL Output Unit。
- `start()` 先检查 `AVCaptureDevice.authorizationStatus(for: .audio)`；未决定时返回 `.permissionNotDetermined`，**不会自动弹权限**。只有显式调用 `requestMicrophonePermission()` 才触发系统授权。
- 默认使用系统默认输入设备；`configuration.deviceUID` 可指定设备。`inputDevices()` 通过 CoreAudio HAL 枚举带输入流的设备。
- 客户格式固定为 48 kHz、Float32、packed、interleaved；设备原生采样率由 HAL 的 AudioUnit 转换。硬件声道数取 `min(2, deviceInputChannels)`，回调里再按配置做 mono→stereo 复制或 stereo→mono 平均。
- 回调只做 `AudioUnitRender`、声道适配和写入固定容量环形缓冲；持有 `Mutex` 的时间很短，不等待 actor、不读写磁盘、不发网络请求、不创建 Task。
- 环形队列容量为 `maximumQueuedFrames × samplesPerFrame`（默认 8 帧；合法范围 1…64）。容量不足时按整帧丢弃最旧数据，避免破坏声道/帧对齐，并计入 `droppedFrames`。
- `read(nowNanos:)` 在不足一帧时返回 `nil`；`readOrSilence` 在运行中返回等长静音帧，保持采集时间线。`setMuted(true)` 让回调写入零样本而不是停止设备。
- 采集实例的 `channelCount`/`frameDuration` 必须与 `AudioSourceSession` 的协商参数一致；`AudioSourceSession.submit` 会拒绝不匹配的帧。
- 每次 `start` 分配新的 generation；回调携带该值，`stop` 递增 generation 并在 `AudioOutputUnitStop` 返回前保持 context 强引用。旧 generation 的回调直接返回，不会写入新会话。
- `stop()` 与 `start()` 共用生命周期互斥；`deinit` 兜底停止。停止顺序是先在锁内撤销 running/generation，再在锁外 `AudioOutputUnitStop`/`Uninitialize`/`Dispose`，避免回调与停设备互相等待。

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
let codec = try OpusCodecFactory().makeCodec(for: params) // 每会话一个新实例
_ = coordinator.startSource(
    peer: peer,
    parameters: params,
    transport: .quic,
    sessionID: mediaID,
    codec: codec,
    nowNanos: AudioMonotonicClock.nowNanos()
)
_ = coordinator.markNegotiated(direction: .capture, nowNanos: AudioMonotonicClock.nowNanos())

// AppSupport 适配层：显式 start/stop；read 只返回固定帧长
let capture = try NativeAudioCapture(
    configuration: .init(channelCount: params.channels, frameDuration: params.frameDuration)
)
try capture.start()
while let frame = try capture.readOrSilence(nowNanos: now) {
    _ = coordinator.submitCapture(frame, nowNanos: now)
}
capture.stop()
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
    // 渲染 HAL 尚未实现；此处只保留 PCM
    _ = pcm
default:
    break
}

let closures = coordinator.tick(nowNanos: AudioMonotonicClock.nowNanos())
```

Control 层尚未生成 `AudioSessionRequest/State`；调用方需要把协商结果映射到 `markNegotiated`，把错误映射为本模块的关闭原因。

## 12. 编译验证

因为同一 `DeskFuseCore` target 中可能同时存在其他 agent 的未完工文件，验证不编译整个产品，只编译本次边界：

```bash
# 1. vendored libopus + C 桥，双架构
swift build --package-path native/macos -c release --target COpus
swift build --package-path native/macos -c release --target COpus --arch x86_64

# 2. 用 COpus 头文件生成临时 Clang module，供 Swift 编译器解析 import COpus
M=$(mktemp -d /tmp/deskfuse-copus.XXXXXX)
printf 'module COpus [system] {\n  header "%s"\n  export *\n}\n' \
  "$PWD/native/macos/COpus/include/df_opus.h" > "$M/module.modulemap"

# 3. 核心 + 采集适配分别 emit-library（链接 COpus.o，验证符号完整）
swiftc -emit-library -swift-version 6 -target arm64-apple-macos15.0 \
  -module-name DeskFuseCore -I "$M" \
  native/macos/DeskFuseCore/Audio/*.swift \
  native/macos/.build/out/Products/Release/COpus.o \
  -o /tmp/libDeskFuseCore.dylib
swiftc -emit-library -swift-version 6 -target arm64-apple-macos15.0 \
  -module-name DeskFuseAppSupport -I "$M" -I /tmp \
  native/macos/DeskFuseAppSupport/NativeAudioCapture.swift \
  -L /tmp -lDeskFuseCore -o /tmp/libNativeAudioCapture.dylib
```

`--arch x86_64` 会覆盖 `.build/out/Products/Release/COpus.o` 的架构；双架构检查时应先复制 arm64 对象，再用 x86_64 对象分别链接。链接不执行任何音频/设备代码。

实际结果（Swift 6.4.2 / macOS 26 SDK）：

- `COpus` 在 arm64 与 x86_64 下均编译并生成对象；
- `Audio/*.swift` 与 `NativeAudioCapture.swift` 在 `-warnings-as-errors`、Swift 6 下通过类型检查；
- 两个架构都能把 `DeskFuseCore` 与 `DeskFuseAppSupport` 链接成 dylib，libopus/Opus 符号无未解析项；
- 没有运行测试、PoC、App、音频或麦克风。

## 13. 尚未接入 / 未验证

- 没有把 `AudioCoordinator`、`OpusCodecFactory`、`NativeAudioCapture` 接到真实会话/Transport/App；当前只提供可编译的适配层。
- 没有运行真实 encode/decode/PLC 或麦克风，因此 codec 音质、PLC 连续性、HAL 48 kHz 转换、回调时序、队列深度与过载阈值都未实测。
- 权限只实现了“检查 + 显式请求”API；没有 UI 解释、系统设置跳转、TCC 被拒后的恢复流程，也没有验证打包产物的 mic entitlement/usage description 在运行时生效。
- 采集设备选择只在启动时读取 `deviceUID`；没有设备热插拔、默认设备切换、运行中切换设备或重启策略。
- 没有 render HAL、AudioServerPlugIn、虚拟麦克风驱动、共享内存生命周期、驱动安装状态、HAL 读者检测、锁屏/休眠暂停、回环反馈通道。
- Control `AudioSessionRequest/State`、TCP Audio 逻辑流、QUIC Datagram 发送；
- 真实抖动/丢包/时钟漂移测量、TCP 队头阻塞预算冻结、端到端 <20 ms 验收；
- 完整黄金向量（序号回绕、连续丢包、重连旧包、时钟跳变）、确定性故障注入；
- Windows 对应实现与跨栈互操作；
- UI 错误文案和“发现—诊断—反馈”入口。当前错误以枚举返回，尚未投影到界面。

因此当前支持声明应为：**音频核心、真实 Opus codec 与 CoreAudio 采集适配已编译/链接通过；音频功能未接入产品、未运行、未验收。**

集成审查补充：接收窗口接受恰好等于expected sequence的迟到补包；漂移重采样方向按本机耗时相对源采样时钟校正，输入步长限制±0.5%，源时钟跳变重置估计。同一main binding内不复用媒体session ID，最多1024次，防止已释放会话的旧包进入新会话。Opus TOC/framing仅结构校验，不能代替真实解码器验证。

全量Swift产品以HEAD源码快照叠加本Audio目录编译通过；没有运行测试、音频或驱动。
