# 一期音频网络接入

> 状态：Control 音频协商、已认证主会话绑定、QUIC Datagram 与 TCP Audio 逻辑流已实现，并在 HEAD 快照上完成整个 Swift 包的编译。**未运行测试、PoC、App、音频、网络或硬件**；没有端到端音质、延迟、丢包、权限或双设备验收。
>
> 代码边界：`native/macos/DeskFuseCore/Audio/AudioControlMessage.swift`（新增）、`native/macos/DeskFuseCore/Transport/**`（仅本任务涉及的文件）。没有修改 App、AppSupport、`Package.swift`、其他 `Audio/*` 文件、虚拟麦克风驱动或测试。

## 1. 结论

- Control tag `12` 承载 60 字节定长 `AudioControlMessage`，只做 `request / state / stop`，**音频数据从不进入 Control**。
- 能力位 `ControlCapabilities.audio = 512`，默认不广播；`NativeMainNode` 默认 `[.heartbeat]` 仍然不开放音频。双方都必须显式把 `.audio` 放进 `ControlSessionOptions.capabilities`，否则音频 Control 会被当作未协商能力拒绝。
- 媒体绑定不是 UI 状态：必须由本地 `AudioSessionGrant` 与当前已认证 `ControlBinding` 共同构造 `AudioMediaBinding`，peer 取 TLS SPKI；绑定同时保存完整 `ControlBinding`，arm 时逐字段比较，64 位派生 session ID 只作兼容索引。
- Control 协商按 `request_id` 做精确关联：只有真实入站请求才能被接受，只有真实出站请求的响应才能激活；同一 ID 的重复内容只允许原样重发，内容变化、超时后到达或复用媒体 ID 都不会覆盖当前方向。
- QUIC 使用独立 Datagram flow；TCP 使用独立 `.audio` 逻辑流和 4 字节内层长度。两条路径都复用现有 QUIC group / TCP mux，不新建连接。
- 早到媒体帧在未 arm 时也会被消费丢弃；TCP 非法长度直接 poison 并只关闭音频流。QUIC 音频/未识别 Datagram 错误只 drop 该 flow，不关闭 Control/Input；主连接断开时音频随主会话终止。
- 媒体队列在真正写入 socket 前按 40ms/250ms 预算丢弃过期音频；TCP 已经写入半帧的剩余部分必须完整发完，不能任意截断字节流。

## 2. 文件与职责

| 文件 | 职责 |
|---|---|
| `DeskFuseCore/Audio/AudioControlMessage.swift` | 60B 编解码、request/state/stop、绑定派生、`AudioMediaBinding`、请求跟踪与超时 |
| `DeskFuseCore/Transport/AudioMediaChannel.swift` | 媒体包结构准入、TCP 4B 分帧、媒体状态与错误 |
| `DeskFuseCore/Transport/ControlMessage.swift` | tag 12 与 capability 512 |
| `DeskFuseCore/Transport/ControlSession.swift` | 协商门禁、接收/发送音频 Control |
| `DeskFuseCore/Transport/MainBusinessTransport.swift` | 单通道关闭与发起者角色 |
| `DeskFuseCore/Transport/NativeTCPPeer.swift` | 允许单独 RESET `.audio`，不结束 mux |
| `DeskFuseCore/Transport/TCPMultiplexer.swift` | `.audio` 超时隔离、stream ID 高水位退休、发送时 TTL、同连接重新协商 |
| `DeskFuseCore/Transport/NativeQUICPeer.swift` | Audio Datagram flow、preface、逐 flow 故障隔离 |
| `DeskFuseCore/Transport/NativeControlPeer.swift` | 已认证绑定校验、媒体 arm/disarm、队列、超时、收发 |
| `DeskFuseCore/Transport/NativeMainNode.swift` | 对外 API、信任校验、关闭回调 |

## 3. Control 协议

### 3.1 外层

`ControlMessage.audio(binding, message)` 使用 tag `12`，消息体为：

```text
[4B body_len][1B tag=12][16B session_id][8B generation][60B AudioControlMessage]
```

与现有 Control 消息一样，外层 `session_id + generation` 必须等于当前已认证主会话；`ControlSession` 在 `ready` 之后才接受，且必须协商了 `.audio`。单条消息 `25 + 60 = 85B`，远低于最小接收上限 256B。

### 3.2 60B 内层

小端固定字段：

```text
0  [1B] version=1        1  [1B] kind: request=1 / state=2 / stop=3
2  [1B] flags            bit0 accepted, bit1 has_parameters, 其他位拒绝
3  [1B] reserved=0       4  [4B] request_id
8  [8B] media_session_id 16 [1B] direction: capture=1 / playback=2
17 [1B] endpoint         18 [1B] transport: quic=1 / tcp=2
19 [1B] frame_ms         20 [1B] channels
21 [1B] max_concealed    22 [2B] reserved=0
24 [4B] bitrate          28 [2B] maximum_packet_bytes
30 [2B] reason           32 [8B] minimum_jitter_ns
40 [8B] initial_jitter_ns 48 [8B] maximum_jitter_ns
56 [4B] reserved=0
```

严格规则：

- `request` 必须带参数；`state accepted` 必须带参数且 reason 为 `none`；`state rejected` 和 `stop` 不允许带参数。
- `state accepted` 的参数必须与请求逐字段相等，不能借 State 静默改码率/帧长/包长。
- `request_id != 0`、`media_session_id != 0`；未知版本/kind/flags/reason/枚举位全部拒绝。
- `capture + systemOutput` 非法；`systemOutput` 只保留给 playback，且仍需本地策略显式允许。
- TCP 只接受 20ms；QUIC 接受 5/10/20ms。帧长、抖动范围、包长再通过 `AudioJitterConfiguration` 与传输预算校验。
- QUIC 的 `maximum_packet_bytes ≤ 1100`；TCP `≤ 1400`。

### 3.3 语义

- `request(direction)` 表示请求方要启动“自己这一侧”的方向：`capture` 表示把本机麦克风发给对端，`playback` 表示接收对端媒体。媒体 session ID 由请求方生成，双方在 State 中原样回显。
- `direction` 在整个会话生命周期里都按请求方视角解释，State/Stop 不翻转。接受方本地的实际角色是相反方向：收到 `capture request` 时本地 arm `playback`，反之亦然。
- `state` 是对同一 `request_id` 的终态回答。接受方只能回答真实存在于 `pendingInbound` 的请求；接受状态必须逐字段回显 `direction / endpoint / transport / media_session_id / parameters`，拒绝必须带有限 reason。
- `stop` 必须复用原 `request_id`、会话方向、`endpoint`、`transport` 和 `media_session_id`；收到 Stop 必须精确匹配当前记录后才只关闭对应本地方向，不关闭主会话，也不让旧 Stop 终止新会话。
- 每个方向最多一个 pending 请求；收到重复 `request_id` 时 `AudioControlTracker` 返回 `.duplicateRequest`，调用方应重发之前同一个 State，不能重复 arm。同一 `request_id` 带不同内容返回 `duplicateContent`，不会替换原请求。
- 请求超时默认 3s（`AudioControlTracker.requestTimeoutNanos`）。超时后到达的 State 返回 `.expiredResponse` 或 `requestTimeout`，不会激活媒体；超时只清除 pending，不自动发 Stop，上层根据本地授权决定发送 `stop(reason: .timeout)`。
- 同一 `media_session_id` 在同一个主绑定内内容不可变；不同 `request_id` 复用同一 ID、或同一 ID 出现在相反授权方向，出站请求/接受会返回 `duplicateSession`，入站请求/状态则直接丢弃、不交付上层。已用媒体 ID 上限 1,024，达到上限只淘汰已退休条目，活跃授权和 pending 请求不被淘汰；被淘汰的旧 ID 之后只剩上层 `staleSession` 过滤。
- 所有 reason 是本地有限枚举，不是 UI 文案，也不是跨栈冻结错误码。

## 4. 绑定与授权

```swift
let peer = AudioPeerID(deviceID: authenticatedDevice)
let main = try AudioPeerSession(peer: peer, control: binding)
// 必须先用 main 绑定 AudioCoordinator/授权策略
let grant = /* AudioAuthorization.request(...) 成功后的 AudioSessionGrant */
let media = try AudioMediaBinding(grant: grant, control: binding)
try node.armAudio(media)
```

- `AudioPeerID` 来自 TLS 认证得到的 `DeviceID.spkiSHA256`，不读发现缓存，也不使用 Hello 中自报的身份。
- `AudioPeerSession.mainSessionID` 由 `ControlBinding.sessionID` 的前 8 字节确定性派生（小端；全零映射为 1），`generation` 直接使用 Control generation。它只是兼容索引，**不是**碰撞安全的会话身份；真正的隔离由 `AudioMediaBinding.control` 保存的完整 `ControlBinding` 完成。
- `AudioMediaBinding` 还保存 grant 的 `endpoint`，并要求 transport 与真实连接一致（QUIC group 或 TCP mux）、budget 等于该 transport 的标准预算、参数通过 `AudioControlMessage.validate`。
- 仅本地 grant 不够：`armAudio` 还要求完整 `ControlBinding`、peer、`direction / endpoint / transport / parameters / media_session_id / request_id` 与该方向唯一的 Control 接受记录逐项相等。发送/收到 `state accepted` 时记录，收到精确匹配的 `stop` 或主连接关闭时清除。
- 发送 State 时先对真实入站请求做关联校验，入队成功后才记录接受；这不等于对端已读。若媒体先于对端 arm 到达，对端消费并丢弃，不会误播，也不会让 QUIC flow 因未消费而 backpressure。
- 每方向容量为 1；第二个 arm 返回 `directionBusy`。同一连接内两个方向不允许使用相同 `media_session_id`（返回 `duplicateSession`）。
- 默认 `AudioAuthorizationPolicy.disabled`；即使 capability 已协商，未显式 grant 也不能 arm。

## 5. 媒体通道

### 5.1 QUIC Datagram

- 发起者在第一次 arm 时 `open(.audio)`，从现有 authenticated group 提取一个 Datagram connection。
- 先发送 9 字节 preface：`"DF2QCH01" + channel(4)`。服务端在未识别 Datagram 上先看 preface；没有 preface 但符合 Motion 4B 长度格式时仍按 Motion 识别，保持旧路径行为。
- 之后每个 Datagram 就是一个完整 `AudioPacket`（`DFA1`，32B 头 + Opus），不再加 4B 长度。
- 单包上限取协商包长与 1100B 的较小值；发送队列为 8 包 / 16KB 的 latest-wins ring，溢出丢弃最旧包。
- 每个音频包带绝对过期时间（入队时刻 + 40ms）。`pump` 在真正调用 `nw_connection_send` 前再次丢弃过期包，因此 8 × 5ms 的队列不会变成 80ms 的突发。
- 未识别的 Datagram flow 5s 后只关闭该 flow；Audio flow 的 read/write/cancel/viability/path 失败、空包、`complete == false`、preface 识别失败同样只关闭该 flow，不调用 group `fail`，并回调 `onAudioMediaClosed`。

### 5.2 TCP `.audio`

- 复用现有 `TCPMultiplexer` 的单例 `.audio` 逻辑流（channel=4），仍由已确定的主会话发起者 OPEN，服务端 ACCEPT。
- 每条内层消息前加 4B 小端长度；接收端按字节流重组，不把 TCP read 边界当消息边界。
- 帧长固定 20ms；上层预算沿用 `AudioTransportBudget.tcp`：初始 80ms、最大 250ms、迟到窗口 500ms、上层发送 32 包 / 32KB；transport 单例流另按 8 包 / 16KB 限流。协商参数里的初始延迟即使更小，实际 jitter 配置也取 `max(预算初始值, 参数初始值)`，因此 TCP 不会跑出 80ms 初始目标。
- `.audio` 的 RESET/FIN 不影响 `.control`/`.inputControl`；`NativeTCPPeer.closeChannel` 只取消该 stream。RESET/OPEN 在 1s/5s 内未完成时只退役该 stream 并释放 `.audio` 单例槽位，允许同一主连接重新协商，不会因音频超时关闭 mux。
- 旧 Audio stream 由 `highestAudioStreamID` 高水位永久隔离：任何未登记、ID 不大于高水位的 `.audio` DATA/OPEN/RESET 都直接忽略，不需要 5s tombstone 集合，也不会因集合过期后关掉整个 mux。
- 发送队列在 `nextFrame` 真正取帧时丢弃超过 250ms 的整帧音频。已经写入 socket 的半帧保留 `partiallySent` 标记，剩余字节必须继续发完；代码不会截断已进入字节流的帧。若需要提前放弃，只能显式 RESET/重新建立 `.audio` 流。
- TCP 仍有队头阻塞，不能把 80ms 初始值表述为正常 QUIC SLO。

### 5.3 传输层界限

| 项目 | 值 |
|---|---:|
| Audio Control 消息 | 60B |
| QUIC Datagram / 包长 | 1100B 上限，协商包长更小时取更小 |
| TCP 内层包长 | 1400B 上限 |
| TCP 重组缓冲 | 64KB，超过即丢缓冲 |
| 媒体发送队列 | 8 包 / 16KB（transport 侧），超过丢最旧 |
| 队列 TTL | 对应 transport 的 `maximumDelayNanos`（QUIC 40ms / TCP 250ms） |
| 已用媒体 ID | 每个主绑定 1,024；只淘汰已退休条目 |
| Control 关联 | 每方向 1 个 pending；请求/响应均 3s 过期 |
| 未打开媒体通道 | 5s 超时后只 disarm/关闭音频 |
| Control pending 请求 | 每方向 1，3s 超时 |

## 6. 对外接入 API

```swift
// 1. 建立主连接时显式启用音频 Control capability；默认不启用。
let node = try await NativeMainNode.open(
    identity: identity,
    peer: deviceID,
    directory: directory,
    options: ControlSessionOptions(capabilities: [.heartbeat, .audio]),
    transport: .quic,
    tcpFallback: true
)

// 2. 发送音频 Control；仍需本地 AudioAuthorization grant。
let request = try AudioControlMessage.request(
    requestID: 1,
    direction: .capture,
    transport: .quic,
    mediaSessionID: mediaSessionID,
    parameters: try AudioSessionParameters(channels: 1, frameDuration: .ms5, maximumPacketBytes: 1100)
)
try await node.sendAudioControl(request)

// 3. 收到 State accepted 之后再 arm；绑定使用当前 snapshot.binding。
let media = try AudioMediaBinding(grant: grant, control: binding)
try node.armAudio(media)

// 响应方顺序相反：先 sendAudioControl(accepting:)，再 armAudio。
// 两种顺序都由 armAudio 的“Control 已接受”检查兜底。

// 4. 编码后的 AudioPacket 原样交给媒体通道。
for packet in coordinator.pollOutbound(nowNanos: now) {
    try node.sendAudioPacket(try packet.encoded(maximumPacketBytes: 1100))
}

// 5. 入站媒体已是完整的 AudioPacket bytes，不在 Transport 解码 Opus。
node.onAudioPacket = { bytes, arrivalNanos in
    _ = coordinator.receiveDatagram(bytes, arrivalNanos: arrivalNanos)
}

// 6. 远端停止、重置或超时只影响音频。
node.onAudioMediaClosed = { reason in
    _ = coordinator.stop(direction: .capture, nowNanos: AudioMonotonicClock.nowNanos())
}
```

`AudioCoordinator`、授权策略的持久化、Codec 实例生命周期、采集/渲染调度仍由上层协调器和 App 负责。

非发起者不会自行创建 `.audio` 通道：它 arm 成功后等待发起者 OPEN，最多 5s。期间 `audioMediaStatus.channelOpen == false`，`sendAudioPacket` 会返回 `channelUnavailable`；采集循环应丢弃该帧或等待通道打开，而不是关闭主会话。

响应方的最小顺序（省略本地授权检查）：

```swift
node.onAudioControl = { request in
    guard request.kind == .request, let parameters = request.parameters else { return }
    let local: AudioDirection = request.direction == .capture ? .playback : .capture
    // 先用 local + request.mediaSessionID 请求本地 grant；失败则发送 rejecting。
    let grant = /* 本地授权成功 */
    Task {
        try await node.sendAudioControl(try .accepting(request))
        try node.armAudio(try AudioMediaBinding(grant: grant, control: binding))
        _ = coordinator.markNegotiated(direction: local, nowNanos: AudioMonotonicClock.nowNanos())
    }
}
```

## 7. 隔离规则

- **旧 ID**：媒体层按 `media_session_id` 精确过滤；同一主绑定内已用 ID 内容不可变，上限 1,024。`AudioCoordinator` 再做一次 `staleSession` 过滤，重连必须换新的随机 ID。
- **断连**：`NativeMainNode` 关闭会销毁 `NativeControlPeer`，音频队列、flow、binding 全部清空；不存在跨连接复用。
- **超时**：Control 请求/响应 3s；未打开媒体 5s；Audio session 自身仍有 negotiation 3s / stall 1.5s。超时响应不会晚到激活。
- **停止**：Stop 只 disarm 精确匹配的方向；两个方向都 disarm 后关闭 `.audio` flow/stream。
- **坏媒体**：结构不符、会话不符、长度超界只计数并丢弃；TCP 长度非法立即 poison 并关闭 `.audio`，剩余字节不会被当作新帧重同步。QUIC Audio flow 错误和未识别 Datagram 只 drop flow，不调用 group `fail`。Control/Input 保持可用。
- **单例释放**：只有 `.audio` 在 RESET fence、拒绝或退役后释放单例槽位；`.motion`、`.control`、`.inputControl` 保持原有生命周期语义。
- **PCM 冒充 Opus**：Transport 不接受裸 PCM；`AudioMediaWire` 要求 `DFA1`、版本、kind、保留位、长度字段一致，`AudioPacket.decode` 还要解析 Opus TOC。Transport 的结构检查不能替代真实 Opus 解码。

## 8. 编译验证

用 `git archive HEAD` 生成干净快照，只覆盖本任务文件，避免纳入其他任务未完工的 Clipboard/Migration/驱动改动：

```bash
swift build --package-path <snapshot>/native/macos --target DeskFuseCore
swift build --package-path <snapshot>/native/macos
swift build --package-path <snapshot>/native/macos --build-tests
```

实际结果（Swift 6.4.2 / macOS 27.3 SDK，arm64）：

- `DeskFuseCore`、App、AppSupport、全部 PoC executable targets 和 test targets 编译完成；
- 没有运行测试、PoC、App、网络、音频、权限或硬件。
- 没有纳入 Clipboard、Migration、Workflow、AudioBroker/Driver 或 AppSupport 的未提交改动。

## 9. 未覆盖 / 未验证

- 上层 `AudioCoordinator` 接线、授权 UI、默认关闭的开关、错误文案与“发现—诊断—反馈”入口。
- Render HAL、虚拟麦克风驱动、AudioServerPlugIn、驱动安装和麦克风权限流程；这些仍不在本任务边界。
- 真实 Opus 收发、抖动/丢包/时钟漂移、TCP 队头阻塞、QUIC Datagram 可用大小、端到端延迟和音质。
- 双设备、真实网络切换、休眠/锁屏、设备热插拔和跨架构互操作。
- `AudioAuthorization` 仍只保存 64 位派生 `AudioPeerSession`，无法在 grant 生成处验证完整 `ControlBinding`；当前在 `AudioMediaBinding`/`armAudio` 侧做完整比较，依赖上层不混用不同主绑定的 grant。
- Windows 实现、`spec/proto` 冻结合同、黄金向量和故障注入。
- `systemOutput`、立体声全码率、多个并发 peer、密钥轮换和媒体加密以外的访问控制。
- 媒体层没有重传；丢包由 Audio 核心的 jitter buffer/PLC 处理。TCP 只保证字节顺序，不保证业务成功。

主 Agent 审查补充：媒体 ID 达 1024 后拒绝新 ID，必须重新建立 main；不再淘汰退休 ID，从而不会重新开放极旧 ID。音频 App owner 默认关闭两个方向的许可，独立队列消费协商与媒体，原绑定/请求/generation 在每次 await 后重新检查。
