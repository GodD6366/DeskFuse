# DeskFuse v2 协议草案（Protocol Specification）

> 状态：评审修订，尚未冻结；ALPN 主版本 `deskfuse/2`，不兼容 v1 网络协议。
>
> 本文定义必须保持的不变量与候选编码。Phase 0A 验证后，Phase 0B 将最小合同落入 `spec/`；未生成完整 schema、错误码和黄金向量前，不得宣称字节级互操作完成。

## 1. 发现、身份与配对

### 1.1 发现与认证

- DNS-SD 服务：`_deskfuse2._udp.local.` 与 `_deskfuse2._tcp.local.`，分别公告实际监听端口；支持手动地址与端口，不要求 UDP 阻断时 mDNS 仍可用。
- TXT 仅包含主版本、平台、能力位图、DeviceId 前缀；前缀和显示名只能用于发现，不能认证。接口筛选、IPv6 scope 与 VPN 限制见 [ADR-002](ADR-002-quic-mtls-transport-and-vpn-bypass.md)。
- `DeviceId = SHA-256(SPKI DER)`，32 字节；P-256 自签证书与 TLS 1.3 mTLS。双方必须呈现证书、验证私钥持有证明及完整 pin。业务连接拒绝未知／撤销身份。
- 证书续期不改变同一 SPKI 的身份；换密钥重新配对。关闭连接、清理租约和取消 Blob 访问必须随撤销一起执行。禁用有副作用业务的 TLS/QUIC 0-RTT。

### 1.2 首次配对状态机

一期首次配对采用**发起请求、对端弹窗允许/拒绝**（2026-11-22用户修订），不要求显示或核对指纹/短码。后台保留完整SPKI身份、mTLS及配对后的pin；设备名只作显示。新请求的首次信任由本地交互建立，不宣称带外核验保证，见ADR-002。

```text
Closed → PairingWindow → PeerObserved → LocalVerified
       → BothConfirmed → PendingPin → PinnedReconnect → Trusted
任一步取消／120s 到期／身份变化 → Closed（删除未完成状态）
```

- 只有用户主动开启 PairingWindow 才监听配对请求。QUIC 使用 `deskfuse/2-pair`，TCP 使用 `deskfuse/2-pair-tcp`；双方呈现证书，但此阶段不能授权业务。
- `PairingContext` 包含发起方／接受方完整 DeviceId、各自 32B CSPRNG nonce 和协议版本。确认、取消、完成消息必须携带整个 context 的标识；Phase 0B 固定其规范编码和哈希向量。
- `LocalVerified` 在发起端表示本机主动发起的请求，在接受端只能由本机弹窗允许触发；收到对端Confirm不得替代接受端本地允许。双方Confirm绑定同一context；身份/nonce变更要求重新请求并允许。
- PendingPin 是临时配对授权，仅允许新的 pinned mTLS 连接完成配对，不得执行输入、剪贴板、文件或工作流。双方通过新连接交换匹配 context 的 Complete 后各自事务化保存 TrustedPeer。
- 不假设跨机器持久化是原子的。新业务连接必须双方报告 Trusted/Ready 才激活；一端提交后另一端断电时显示未完成，仅允许有效窗口内受限恢复，否则重新配对。PendingPin 不跨进程重启恢复。
- PairingContext 不作为 bearer secret；首次信任依据是本地发起/对端允许，后续连接依据是已保存pin与TLS私钥证明。已配对 pin 冲突必须报错，不自动覆盖。

### 1.3 网络成员传递信任与自动互联（Mesh Membership）

配对的本质是将设备加入同一可信设备网络，无需在网内两两重复配对（A 与 B 配对、A 与 C 配对后，B 与 C 自动互信并直连）：

- 仅允许在已完成完整 SPKI pin mTLS 且双向 `Ready` 激活的主连接 Control 流上，协商 `networkMembership` 能力后交换有界 `NetworkMembershipMessage`（最多 64 成员、<=32KiB、仅含已校验设备名与可选 IPv4 定位提示，定位提示不授予任何信任）。
- 收到已信任对端发送的成员目录后，过滤本机与发送者自身，使用域分隔确定性上下文摘要 `SHA-256("DeskFuse/v2/mesh-trust\0" || min(local, peer) || max(local, peer) || introducer)` 并记录 `introducedBy` 持久化为 `TrustedPeer`；绝不覆盖已有 `.trusted`/`.revoked` 记录。
- 自动引入的任意两台设备按完整 `DeviceId` 字典序确定主连接发起方（较小者拨号、较大者监听，与 2.1 节一致），并按本机服务名 `DeskFuse-<self12>-main-<peer12>` 避免同主机多对端监听 Bonjour 命名冲突；真实业务会话仍须经双方独立 mTLS pin 验证与双向 `Ready`。
- 本机在网络内单独解除某设备配对时记录本地排除墓碑（`excludedPeers`），阻止其他在线成员再次通过同步复活该设备；显式重新配对或本机解除全部设备离开网络时清空墓碑。

## 2. 连接、逻辑会话与通道

### 2.1 连接绑定

- 主连接 `deskfuse/2`：控制、输入、音频及小 Blob；大流量连接 `deskfuse/2-bulk`：文件及 >1MiB Blob，空闲 30s 关闭。
- mTLS 后 Hello 协商版本、能力及接收上限。低版本或缺少必需能力时明确拒绝，不靠未知字段默认值继续运行。
- **基础连接前向兼容铁律**：`Hello` 固定 82 字节之后允许追加可选 TLV 扩展（`[type:u16 LE][len:u16 LE][value]`，空扩展时保持 82 字节向后兼容，旧端安全跳过未知 TLV）。核心会话控制帧（tag 1–4：`Hello` / `Ready` / `Ping` / `Pong`）与安全边界（mTLS pin、`ControlBinding` 匹配、帧长上限、接收速率限制、心跳超时）保持严格校验；所有可选业务帧（tag ≥ 5）遇到未知顶层 tag、未知子协议消息类型/扩展字段、或未协商的可选能力时，校验 `ControlBinding` 与速率后**安全忽略并记日志，严禁撕毁主连接**，确保心跳与局域网更新推送（`updates`）通道始终可用。能力位永不复用已废弃的历史位（如 bit 28）。
- `PeerSession` 带随机 128 位 `session_id` 和 `connection_generation`。由双方确定的主连接发起者创建（同时建连时按完整 DeviceId 字典序选发起者），另一方 Ack 后激活；重启必须新建 session。
- Bulk 与替代连接必须经同一完整 DeviceId 的 mTLS 验证，并绑定当前 session/generation，经主会话确认后才能访问数据。身份认证不等于任意会话、租约或 Blob 的访问授权。
- Windows 在 Hello 可选扩展 0x5244 中声明系统 RDP 端口（恰好 2 字节，小端；0 表示未启用）。旧端忽略；Mac 仅在已配对的活动连接上读取，用直连地址启动本机 RDP 客户端；RDP 自行验证证书、认证 Windows 用户，不继承 DeskFuse 信任。
- 新版双方在支持键鼠输入的主连接 Hello 中各自声明以下可选 TLV，值为单字节 1。业务帧仍使用当前 Control 绑定与原有流量限制。收到未知扩展、未协商能力或非法业务载荷时忽略该业务。以下选项均不授予对端额外的输入权限。
  - 0x4C4B，业务标签 0x21。单字节动作加 16 字节请求 UUID。1 锁定，2 唤醒验证，3 已请求锁定，4 已请求唤醒，5 拒绝，6 不可用，7 已是活动会话，8 系统报告会话已解锁。仅在原连接内回执，最多等待 30 秒，不能据此推断使用了哪种验证方式。仅按设备授权，不传递凭据。锁屏限制见 LOCK_SCREEN_INPUT.md。
  - 0x5341，业务标签 0x22。接收方发单字节 1 订阅或 0 取消。发送方本机也已授权时发送 2 加 960 个 48 kHz 单声道有符号 16 位小端样本，每帧 20 ms。要求两端接收上限至少 1946 字节。拥塞时丢弃声音帧，不重传过期声音。该方向与虚拟麦克风的 Audio 通道独立。
  - 0x4451，业务标签 0x23。仅在用户主动开启后发送本机实测的 RTT 毫秒值，两个字节小端无符号整数。本次连接内保留最近五分钟，不发送地址、设备名、日志和输入内容。
  - 0x4750，业务标签 0x24。载荷仅一个字节 1，授权后可请求紧急暂停同桌输入共享。接收端不转发，不存在远程恢复指令。

- 每代只有一个活跃主连接、一个 Control 双向流和一个 InputControl 双向流，由主连接发起者创建；重复流拒绝。主流丢失则结束该代并撤回输入，不静默重开后续接未知状态。

### 2.2 QUIC 角色路由

每条 QUIC Stream 由发起方首先写入 1B `stream_role`；响应方向不重复写角色字节。

| 角色／载体 | 用途 | 约束 |
|---|---|---|
| `0x01 Control` 双向流 | Hello、租约协商、拓扑、剪贴板 Offer、传输和音频控制 | 4B LE 长度前缀 + Protobuf，每条 <=4MiB |
| `0x02 InputControl` 双向流 | 可靠输入状态转换、快照与 Reset | 先校验绑定／长度，再解析；不可被持续 Datagram 饿死 |
| `0x03 Data` 多条双向流 | Blob 请求／响应或文件块发送／确认 | 单个流只关联一个数据操作，响应包含状态和实际长度 |
| Datagram `0x01 Motion` | 累计位移／平滑滚动 | 丢包后可从后续累计样本恢复净增量 |
| `0x04 Audio` 双向流 | 协商音频帧（4B LE 长度前缀） | 有界抖动缓冲、过期丢弃、PLC；QUIC 每连接只有一个 Datagram flow，归 Motion |
| Datagram `0x03 PathProbe` | nonce、发送时间、响应标记 | 只测当前绑定路径 RTT；不把两机时钟相减当单程延迟 |

双连接不能隔离物理链路拥塞。应用层限制 Bulk 发送队列和并发，为 Datagram 与可靠输入均保留预算；系统栈内调度能力由 PoC 验证。

### 2.3 热切与断连基线

1. 新路径完成 mTLS 与 session 绑定，但尚无输入权限。
2. 旧路径停止发送输入；双方撤销旧 lease、释放已注入按键，确认旧 generation 被隔离。未获确认则等待旧 lease 过期，不假设远端已停止控制。
3. 通过切换提议／确认选定新 generation；竞争提议按主连接发起者规则仲裁，旧 generation 后续消息拒绝。
4. 新路径重新授予 lease、Enter 和建立计数基线。不得自动重放 KeyDown 或恢复拖动。

只保证安全恢复，允许短暂中断。若未来保留租约无缝切换，须先定义旧流 drain watermark、双端 Ack、原子输入快照与旧连接 fencing，完成故障注入后再增加 capability。

### 2.4 远程画面分辨率（DF2VIEW1）

被控端在 `surface._0` 中用可选布尔字段 `supports4K` 声明 4K 串流能力。首次连接沿用原有档位。仅在对端明确支持时，控制端才可通过 `updateQuality` 发送 `quality: "uhd"`。旧端缺少该字段时保留原有三档，视频帧格式和包长上限不变。

| quality | 16∶9 画面上限 | 目标帧率 | 目标码率 |
| --- | --- | --- | --- |
| uhd | 3840 × 2160 | 60 | 36 Mbps |
| ultra | 2560 × 1440 | 60 | 16 Mbps |
| balanced | 1920 × 1080 | 60 | 9 Mbps |
| smooth | 1440 × 810 | 30 | 4 Mbps |

保持源画面比例，不放大小尺寸源。各档按表中宽度限制最长边，单帧最多 3840 × 2160 个像素，宽高取偶数。实际尺寸以视频帧为准。切换串流档位不改变被控端显示模式。

## 3. 输入状态机与候选热路径编码

### 3.1 授权与不变量

- 输入先通过 PeerSession、活跃 generation、`lease_id`、controller/target、display、topology_generation、有效期及本地权限校验，再进入解码／注入。
- 目标端授予随机 128 位 `lease_id` 并按接收端单调时钟计 TTL；Motion 不续租。LeaseRequest/Grant/Renew/Release/Revoked 走 Control，包含请求号、双方 DeviceId、目标显示器与拓扑代次。
- 一个共享控制组最多一个 Target；切换到其他 Target 前必须收到旧 Target 撤权确认或确认租约已过期。单个目标拒绝第二个有效 Controller；分区时优先停止控制，不自行形成两个全局主控。
- `control_seq` 与 `motion_seq` 是独立 u64 序号；`state_epoch` 只由可靠 Enter/Transition 推进。在同一 lease 内不归零、不允许回绕；耗尽前撤权重建 lease。
- `ResetInputState`、租约过期、断连、权限撤回、输入代理死亡和紧急收回均释放该 lease 注入的全部键／修饰键／按钮并关闭 motion gate；迟到包不能重开。新 lease + Enter 才能再次开放。
- Mac 的 Fn/地球键使用 Apple Top Case HID usage `0x00FF:0x0003` 作为按住型修饰键。只有双方协商 `inputAppleFn` 后发送其边沿；未协商时跳过 Fn 边沿而不结束键鼠控制。
- 双方协商 inputMacAux 后，使用厂商页 0xFF01、usage 0–23 转发 macOS 系统功能键（NX aux key type）。旧端不支持时主控消费该键，不交还控制。
- Caps 的物理按下和松开（0xFF01:4）与大写锁定切换（0x07:0x39）是两个独立信号。锁定状态可能在按住期间或松开时才改变；同一次按压不重复切换，只有锁定状态变化而没有物理按下标志时也要转发。

### 3.2 累计位移与状态屏障

每个 epoch 内累计四个有符号量 `total_dx, total_dy, total_scroll_x, total_scroll_y`。同 epoch 接收更新样本后，应用“新累计值 - 已应用累计值”，而非把最新包当单次增量。重复或旧 motion_seq 丢弃；因此中间丢包／乱序不丢失最终净增量，但不承诺恢复所有中间运动轨迹。

- Enter 指定目标显示器、拓扑代次、绝对位置锚点与全量输入状态，创建首个 epoch，累计基线为 0。
- Key/Button/DiscreteScroll/MouseIntent 等语义事件封装为可靠 Transition：携带上一 epoch 的最终累计值、最终 motion_seq、转换时绝对位置锚点、事件和下一 epoch。发送端从转换点起停止生成旧 epoch 样本，新 epoch 累计从 0 开始。
- 接收端把“结算上一 epoch 剩余位移／滚动 → 校准位置锚点 → 注入语义事件 → 切换 epoch”作为不可交错的注入批次。已由 Motion 应用的增量不能重复注入。
- 新 epoch Motion 早到时仅有界保留最新样本（初始上限 64 个未来 epoch、每 epoch 一份、TTL 100ms），等待对应可靠屏障；超限丢弃并请求快照，持续异常撤权。旧 epoch Motion 在屏障后丢弃。
- 发送停止移动／滚动时必须发可靠 MotionSnapshot，携带当前 epoch 最终累计值与 motion_seq；活跃期也周期发送快照（初始 100ms）。否则“最后一个 Datagram 丢失且不再移动”仍会永久损失增量。
- 同 epoch 快照与 Datagram 共用 motion 水位，快照不推进 epoch；用于结算而不是重复累计。Leave 前也结算最终状态，随后关闭 gate。
- 坐标单位、DPI／缩放、多显示器变换和指针加速归属在 Phase 0B 固定。运动累计值与锚点使用一致的目标逻辑坐标，不能双重应用源端和目标端加速。滚动使用协议逻辑单位并定义到平台像素／刻度的映射。

### 3.3 候选二进制布局

多字节字段统一 LE；逐字段读写，不将不对齐网络内存直接强转成本机结构体。浮点数必须有限且在协商范围内，NaN/Inf、未知必需标志、超长及截断帧拒绝。

`MotionDatagram` 候选 76B，不再以 32B 为硬约束：

```text
[1B magic=0x01][1B flags][2B reserved=0]
[16B lease_id][8B state_epoch:u64][8B motion_seq:u64][8B timestamp_us:u64]
[8B total_dx:f64][8B total_dy:f64][8B total_scroll_x:f64][8B total_scroll_y:f64]
```

session/generation 由已确认的连接绑定，不重复放入每包；timestamp 是源端单调时钟，仅用于排序辅助／诊断，不用于跨机 TTL。

InputControl 候选公共头为 40B，payload 上限 64KiB：

```text
[1B event_type][1B flags][2B reserved=0][4B payload_len:u32]
[16B lease_id][8B control_seq:u64][8B state_epoch:u64][payload...]
```

Phase 0B 固定下列 payload 的精确偏移及错误码，不沿用旧的裸 KeyEvent/MouseButtonEvent 帧：

| 类型 | 必需内容 |
|---|---|
| Enter | display_id、topology_generation、位置锚点、初始状态；头中 epoch 为新 epoch |
| Transition | 前一 epoch、最终累计值／motion_seq、位置锚点、语义事件；头中 epoch 为下一 epoch |
| MotionSnapshot | 当前 epoch 的累计值、motion_seq；不改变 epoch |
| Leave | 当前 epoch 最终累计值、motion_seq、位置；关闭输入 gate |
| ResetInputState | 原因；释放并撤销 lease，不等待丢失的旧事件 |

语义事件：USB HID Usage ID KeyEvent（down/up/repeat）、MouseButtonEvent、DiscreteScrollEvent、MouseIntentEvent、TrackpadEvent。离散滚轮可靠传输；鼠标意图事件统一为 `profile_id, profile_version:u64, control_id, phase, gesture_delta`，**不是已解析 intent_code**。受控端持有并 Ack 对应配置后按前台应用解析为 ActionIntent；缺版本请求同步并拒绝该事件，不猜测执行。down/up 使用同一次动作绑定，应用切换不得导致释放另一组键。

TrackpadEvent（语义 tag 6，需双方协商 `inputTrackpad` 能力，未协商时源端不发送、本机也不执行）：`[kind:u8][argument:u8][value:f64]`，描述触控板动作本身而非快捷键，由受控端按本机系统决定如何执行。kind：1 多指滑动（argument 为手指位移方向 left=1/right=2/up=3/down=4）、2 拇指加三指张开、3 拇指加三指捏合、4 自右边缘滑入、5 三指轻点、6 双指轻点两下、7 双指捏合（argument 为阶段 began=1/changed=2/ended=3，value 为放大率变化，有限且 |value|≤10）、8 滚动阶段（argument：began=1/ended=2/momentumBegan=3/momentumEnded=4，用于包住同一次连续滚动的位移，使受控端重建带阶段的滚动）。除 kind 7 外 value 必须为 0；无参数的 kind 其 argument 必须为 0，否则拒绝。

### 3.4 自由接管时同步屏幕摆放

- 双方协商 `screenLayoutSync` 后，沿用 Control 的 `DF2LEAS1` 消息，tag 10 后依次为版本号 `u64`、长度 `u32` 和最多 32 KiB 的 `ScreenLayout` JSON（schema 1）。发送者用自己的设备指纹填写 `localDevice`。
- 实屏预览须双方协商 `input`、`screenLayoutSync` 并在 Hello 中携带扩展 `0x4C50`（值为单字节 `01`）。`DF2LEAS1` tag 16 携带目标端在 tag 8 通告的拓扑代次 `u64`、长度 `u32` 和同格式的布局 JSON（最多 32 KiB），整数均为小端序。长度为零表示清除。仅同桌且允许参与排布的连接可预览，接收端核对身份、拓扑与屏幕清单。本机编辑优先，预览不转发、不加入新成员、不落盘，也不改变路由、输入授权或同步版本。
- 预览只保留最新一帧，连续变化时约每 50 毫秒发送一次，按住不动时约每 500 毫秒刷新。松手后约 1.2 秒结束，取消时立即结束。接收端在连接失效、场景或拓扑变化时清除预览，超过 1.8 秒未收到刷新也会清除。正式布局仍通过 tag 10 同步。
- 同桌且有权共享屏幕摆放的设备均可发起修改。接收端按设备指纹、显示器 ID 和已通告的 `nativeBounds` 核对显示器，按本机原点平移布局，保留屏幕相对位置。Windows 只应用当前主连接的两台设备。同步布局不授予输入权限。
- 布局缩放沿用 schema 1。每台电脑的显示器共用一个倍率，编辑范围 50%～200%，步长为 1 个百分点。用 `frame.width / nativeBounds.width` 和高度比恢复倍率，`nativeBounds` 保留通告时的逻辑坐标。Windows 在本机另存物理注入坐标。鼠标和文件拖拽只从共享边段跨屏，落点按目标整条边换算，跨屏后的鼠标速度仍由独立设置控制。
- 自由接管下，一端将另一台已配对电脑加入排布后，Mac 接收端校验双方的显示器清单和可达的跨屏边缘，将发送者加入当前场景。消息中的第三台设备不能因此加入。用户主动移出的设备须在本机重新加入。旧版显式名单无法区分未加入和已移出，名单外设备须在本次连接、当前场景实际获准共享键鼠后才能首次同步。
- 每个场景保存独立版本。编辑、撤销或重做时取当前 Unix 毫秒数和前一版本加一的较大值。重连、换手和重读布局沿用已保存版本。双方都有完整布局且版本相同、位置冲突时，取设备指纹字典序较大一方的布局。
- 本机向外控制、按键或鼠标按住、文件拖放期间，每个连接最多保留一份待处理布局。接收同一设备的键鼠且没有按住键鼠或拖动时，可以更新排布，保持输入目标的物理坐标不变。应用前重新核对授权、场景和显示器。暂停共享或连接失效时丢弃待处理布局。

## 4. 音频

- Control 协商随机音频会话 ID、方向、VirtualMic/SystemOutput、声道、码率、帧长、采样率、最大包长、静音及抖动缓冲范围。SystemOutput 只预留能力，不默认启用。
- AudioDatagram 候选字段：magic、audio_session_id、seq:u32、timestamp_48k:u64、kind、flags、opus_len、payload；绑定当前 PeerSession。序号回绕算法和迟到窗口由黄金向量固定；重启音频必须新 session ID。
- 常态目标 Opus 5ms / 48kHz，抖动缓冲初始 5–10ms；TCP 使用 20ms 帧和单独延迟预算。Opus 编码延迟、采集／播放缓冲、重采样和系统调度全部计入端到端测量。
- 包长不得超过协商的 Datagram 上限；不保证立体声所有码率都 <120B。接收端有界缓冲、PLC、时钟漂移补偿及欠载／溢出策略；断连输出静音，不播放无限积压的旧帧。

macOS 复用已认证的主连接。启用麦克风共享且双方已协商 Audio 时，主连接发起端尝试预开一条 Audio 流。停止使用时释放采集、播放和会话授权，保留空闲流。再次使用须重新协商，用新会话 ID 丢弃迟到的旧数据。旧端关闭空闲流或预开失败时，按需建流。当前 QUIC 和 TCP 均用可靠流承载 20 ms 帧，初始抖动缓冲目标为 40 ms，按网络抖动在 30–250 ms 内调整。

## 5. 剪贴板与文件数据

### 5.1 不可变 Offer

- ClipboardOffer 含 entry_id、来源、格式版本、各 representation 的 MIME/UTI、长度、SHA-256、blob_id、可用性及 `retention_ms`；小文本 <=16KiB 可内联。
- 第 31 位仅用于敏感剪贴板。新版在 Hello 扩展 `0x4343` 中以单字节值 1 确认该语义。兼容仅有可选 RDP 端口扩展的正式版。带有其他扩展但缺少此确认的对端可能是曾用第 31 位声明拖放的早期测试版，此时禁用敏感剪贴板同步。
- 双方协商 `clipboardConcealed`（`1 << 31`）与 `clipboard` 后，密码管理器等敏感剪贴板内容可携带可选字段 `"concealed": true` 跨设备传输（未协商该能力时不得发送，避免旧版对端落盘入历史）。敏感 Offer 仅限主通道内存传输（总大小 <=1 MiB，不走 Bulk 落盘），两端均不写入剪贴板历史数据库，接收端写入系统剪贴板时必须附带对应平台的隐藏/排除历史标记（macOS：`org.nspasteboard.ConcealedType` + `org.nspasteboard.TransientType`；Windows：`CanIncludeInClipboardHistory = 0` + `CanUploadToCloudClipboard = 0` + `ExcludeClipboardContentFromMonitorProcessing = 1`）。
- `blob_id` 对应不可变格式快照；后续复制不修改旧内容。跨端规范化格式清单和 content_hash 算法在 schema 中固定，不对未物化内容伪造 hash。
- BlobPull 先返回状态（OK/Expired/Unavailable/Denied/Cancelled）、长度和哈希，再发送字节。按实际请求者和当前会话授权；知道 blob_id 不等于有访问权。
- 保留、GC、限时渲染、离线 UI、OCR 和本地文件引用转换详见 [ADR-005](ADR-005-clipboard-lazy-fetch-and-local-store.md)。禁止把源机器 file URL 直接发布成目标端可用文件。

### 5.2 QUIC Data Stream

角色 `0x03` 后为 `[1B data_kind][1B flags][2B reserved][4B header_len]`，再跟 <=64KiB Protobuf 操作头与数据。请求／响应各自有明确状态头，不能靠 FIN 猜测成功。

- BlobPull：客户端发送 blob_id/representation 和请求结束；服务端响应状态／长度／哈希、字节、FIN。
- FileChunkPush：发送 job_id、manifest_hash、file_index、chunk_index、offset、length、可选 CRC32C、字节及 FIN；接收端校验并落盘后 Ack。CRC 使用显式 presence，不能用 0 同时表示合法 CRC 和缺失。
- 文件清单不可变，固定每文件分块大小：清单 v1（JSON `version` = 1）为 16 KiB（所有版本支持）；双方协商 `largeTransferChunks`（`1 << 26`）后新清单用 v2（`version` = 2）= 1 MiB，大于传输帧的分块消息在数据流上按帧切片续写。双方再协商 `transferLink`（`1 << 27`）时，文件 Pull/Chunk 改走独立 Bulk 连接（固定 TLS over TCP；单条 Bulk payload 上限放宽到一个 1 MiB 分块消息），主连接只承载控制、键鼠与音频；Bulk 断开时接收端按已落盘进度自动续传，键鼠或音频活跃时 Bulk 发送按主连接 Control ping RTT 自适应限速（发送端本地行为，不改线协议）：RTT 不高于近期基线 +3 ms 时上限 ×1.5 直至 2 GiB/s，高于基线 +12 ms 时减半（下限 8 MiB/s），期间 ping 间隔临时缩短到 100 ms；空闲时不限速，RTT ≥ 150 ms 固定 16 MiB/s。Windows 客户端与 macOS 一致：同样声明 `largeTransferChunks`/`transferLink`，Bulk 握手双方都可作监听方（本机监听并经主连接 Bulk 控制消息发 offer，对端拨入后依次 hello → 主连接 confirmed → ready）；双方同时发 offer 时两端都保留 DeviceID 较小一方的监听；接收端 Bulk 断开后换新 request ID 从已落盘进度重新 Pull，发送端接受新 request ID 取代旧请求。分块大小计入 manifest_hash；续传绑定 manifest_hash 并确认源文件未变。最终 SHA-256 验证后原子落盘。AEAD 不替代持久化完整性校验。
- 校验目录路径穿越、符号链接、跨平台文件名冲突、配额和块边界；失败保留可诊断任务状态，不报告完成。取消中断流和临时写入，临时文件按任务策略清理。

#### 右键请求在其他电脑打开

双方协商 `transfer`、`bulk` 且 Hello 声明 TLV `0x4F46`（值为单字节 `01`）时，可发送 `DF2XFER1` 类型 15。载荷与普通类型 1 相同，清单限一个普通文件，不传程序、命令行或接收端绝对路径。普通发送、历史重发和旧端继续使用类型 1。

接收端沿用本机文件接收策略，Windows 在接收前明确提示「接收并打开」或「接收并定位」。仅在本次请求首次校验、保存到「下载」成功后，按本机解决重名后的实际文件路径处理一次。文本、PDF 和允许的图片、音视频交给默认应用，其余格式只在文件管理器定位。取消、撤回、失败、恢复旧任务不触发打开。

### 5.3 键鼠共享暂存抽屉

第 28 位已被旧版跨屏拖拽和早期抽屉赋予不同含义，永久保留，不再声明。与仅声明旧位的设备保持主连接和普通文件发送，不启用共享抽屉。双方协商 `sharedShelf`（`1 << 29`）、`transfer` 与 `bulk` 后才发送抽屉控制帧；再协商 `sharedShelfSync`（`1 << 30`）后才启用相对位置同步与跨端关闭同步（对仅协商 `sharedShelf` 的旧端仅发 9 字节 `shelfShow`，不发 `shelfHide`）。仅配对或已连接不表示参加抽屉：主控按当前键鼠布局声明参与，被控仅向当前主控声明参与；两端均同意才展示、交换清单或读取文件。离开布局或断连时废止该会话的暂存授权。

控制消息沿用 `DF2XFER1`：类型 10 + 单字节 0/1 声明参与；6 呼出（9 字节无坐标，或协商 `sharedShelfSync` 时为 25 字节：`[6][x:f64 LE][y:f64 LE]`，归一化视觉坐标 0…1，左上为原点，双端所有屏幕按同一相对位置展示）；11 同步关闭（9 字节，协商 `sharedShelfSync` 后任一参与机关闭抽屉即通知其他参与机同步收起）；7 + 16 字节条目 UUID + 单根文件或目录清单追加；8 + 条目 UUID 确认取走；9 + 条目 UUID 撤回。条目 ID 在发送会话内解释，不是文件路径或跨会话读取凭据。正文沿用已协商的文件传输链路和清单哈希，写入私有暂存目录，不发布到剪贴板或「下载」。显式直发仍是普通类型 1 文件任务，和暂存取走互不替代。

### 5.4 跨屏直接拖放

仅同桌且已配对的键鼠会话使用 `fileDrag`（双方 Hello 扩展 `0x4644`，单字节值 2），同时要求 `input`、`transfer`、`bulk`、`transferLink`。为兼容合并前的测试版，仅在第 31 位和该版完整的 Hello 扩展序列均匹配时承认其直拖能力，此时禁用敏感剪贴板同步。该能力独立于默认关闭的暂存抽屉。旧端未协商时保留本地拖放，常规键鼠跨屏和手动传输不变。仅左键按住并检测到系统拖放对象时尝试跨屏。拖动窗口和普通框选留在本机。单项纯文本或图片可转为临时文件，内容只取自本次拖放。

沿用 `DF2XFER1` 前缀，使用以下子类型。

- 12 预告携带 16 字节拖动 UUID、1 字节根项数（1 至 16），每项依次为目录标志（0 文件、1 目录）、估算字节数（u64 LE）、UTF-8 名称长度（u8）及单一文件名。目录大小可填 0。
- 13 携带拖动 UUID 与现有文件清单。预告先于租约请求，源端在获得租约、开始捕获后才提供清单。接收端须将该次主连接的租约与左键按住的 Enter 关联，再将清单的根项及类型与预告比对。沿用传输 ID、清单哈希及独立 Bulk 通道校验内容。只允许复制，拒绝将远端路径当成本机目标。
- 14 携带拖动 UUID 与结果字节（1 取消、2 已投递、3 失败、4 超时）。松键前回到源屏或失去租约时取消，已接受的投递可在离屏后完成。断线清理临时状态。

macOS 接收窗口确认本次租约的合成左键按下且清单匹配后可预取文件。起拖前最多等待 350 毫秒，期间继续跟踪指针。整批文件校验完成后立即用本机文件 URL 发起原生拖动，目标接受后才确认投递。若先到达等待期限或收到松键指令，立即改用 Finder 文件承诺起拖，校验通过后也可按需提供本机文件 URL。预取完成回执只确认内容已接收，投递结果仍由子类型 14 表示。松键后按拖动 UUID 独立处理后续写入，不占用下一次拖动的指针。成功投递的 URL 副本在清理前额外保留两分钟供异步读取。

Windows 通过 OLE 的 `CF_HDROP` 提供已校验的本机副本，成功投递后保留临时副本供异步读取，下次拖入时清理超过 24 小时的副本。原始项目不会因目标选择移动而被删除。

## 6. TCP 降级逻辑流

`deskfuse/2-tcp` 使用与 QUIC 相同的身份、会话和输入状态机；`deskfuse/2-pair-tcp` 仅允许配对控制。TCP 监听端口通过 TCP DNS-SD 或手动配置取得。

候选外层头 12B：

```text
[1B channel_id][1B op][2B reserved=0][4B stream_id:u32][4B payload_len:u32]
[payload...]
```

- channel：Control=1、InputControl=2、Motion=3、Audio=4、Data=5。
- op：OPEN=1、DATA=2、FIN=3、RESET=4、WINDOW_UPDATE=5。
- TLS 客户端创建奇数 stream_id，服务端创建偶数；0 禁用，同一 TCP 连接内不复用 ID。每方向独立 FIN，双 FIN 或 RESET 后关闭；不存在的 ID、重复 OPEN 或 FIN 后 DATA 视为协议错误。
- Control 和 InputControl 各只有一个双向逻辑流；Motion、Audio 为独立逻辑流；每个 Blob／文件块有独立 Data stream_id。OPEN 绑定 channel、操作头和接收窗口；不再依赖 QUIC Stream ID 或隐含 FIN。
- 每个外层 payload <=32KiB，Control 内层 4MiB 消息及其他大帧可跨 DATA 分片。各逻辑流单独重组与长度检查；Motion/Audio 每条内层消息带 4B 长度，不把 TCP read 边界当消息边界。
- 每流窗口由双向 OPEN 协商，上限候选 256KiB；PoC 初始预留 128KiB，单连接接收／发送应用缓冲各上限 8MiB，最多 64 个活跃/等待确认的流。64×256KiB 会超过总预算，不能只限制已经收到的字节而继续超额授信。OPEN、FIN、RESET、WINDOW_UPDATE 不消耗数据窗口，另行限速并保留控制处理预算。WINDOW_UPDATE 只返回实际消费过的字节，不允许溢出。数值在 Phase 0A 测量后冻结。
- 调度优先输入与音频，并给 Control 保底；Bulk 队列背压，限制提交给 TLS/socket 的未完成写入量，不能把整个文件预排队。FIN 仅表示该方向字节发送结束；业务成功仍需 Blob 哈希校验／块 Ack。
- RESET 携带有限错误码，取消两方向并回收状态。断连丢弃所有逻辑流，按 session 重建、撤回输入；文件按持久化位图恢复，不续接半个 TCP 帧。
- Motion 以 125–250Hz 发送最新累计值；可靠屏障与快照保持。音频重新协商为 20ms 帧。TCP 仍有队头阻塞，不能沿用正常 QUIC SLO。

### Phase 0A 流控与关闭细化草案（尚未冻结）

- OPEN payload 为 `[kind:u8][value:u32 LE][operation_header...]`。kind=0 请求，value 是本端预留的接收窗口；kind=1 接受，value 是接收端独立预留的反向窗口；kind=2 拒绝，value 是有限错误码。接受/拒绝不得带 operation header；请求只允许 Data 携带 <=4KiB 的操作头。发起者收到接受之前不得发送 DATA；接受端必须先发出接受帧再发送 DATA。双方窗口上限分别生效，不借用另一方向的信用。
- PoC 默认每流预留 128KiB（上限 256KiB），总预留不超过 8MiB，最多 64 条流，其中为 Control/InputControl/Motion/Audio 各保留一份窗口及名额；Data 至多占 60 份。资源不足通过 OPEN 拒绝返回，不给未分配缓冲的流授信。该值是验证实现，不是已冻结的吞吐预算。
- 四种单例通道仅由已确定的主会话发起者 OPEN，单连接内不得重新创建；Data 允许双方发起。ID 各按本方奇/偶角色递增，不复用，拒绝重复或倒退的请求；拒绝掉的 ID 也不再使用。OPEN 接受/拒绝对应原 ID 和 channel，不是另开一个流。
- 两方向分别 FIN。正常流只有在双方 FIN、待消费字节清空、已发送信用全部返回及最终 WINDOW_UPDATE 已提交后回收；FIN 后仍允许处理信用结算。这样不会把跨方向交错的最后信用更新误判成未知流。FIN 不表示业务完整性通过。
- RESET payload 为 `[kind:u8][reason:u32 LE]`，kind=0 请求、kind=1 确认，确认回显对应原因。有限原因：Cancelled=0、NoResources=1、Unsupported=2、Failed=3、Protocol=4。请求后停止提交该流新 DATA 并丢弃未发送队列；在确认到达前保留有界取消状态，丢弃对端已在途的 DATA，但仍核算此前授出的剩余信用。对端确认排在已经提交 socket 的数据之后；确认后不存在合法的迟到 DATA。双方同时 RESET 时分别完成确认，不提前回收。
- 取消状态仍占流名额，初始确认等待上限 1s；超时关闭整个连接并撤回输入，而不是无限保留墓碑。Control/InputControl 的结束或 Reset 结束当前主会话，不能单独重开继续输入。
- 应用发送队列最多预留 8MiB，Data 不能耗尽为四类实时/控制通道保留的 512KiB。元数据队列另有帧数与字节上限，接收元数据另做速率限制；可靠队列无法维持正确性时关闭连接。提交给 TLS/socket 的 write 必须有界，不能把调度器中的全部帧一次取出交给系统。
- PoC 同时限制发送队列条目：每流 <=64 份、全连接 <=1024 份、Data <=960 份；只按 payload 字节计数不足以防止大量 1B 消息消耗堆对象。元数据待拒绝队列 <=128 帧，其他操作用每流有界标志/累计信用合并。接收元数据初始预算 16,384 帧/s；OPEN 等待接受上限 5s，超时关闭连接。以上限值仍需负载测量后冻结。

这些补充需要确定性故障与真实 TCP 连接验证，之后还须与最小 C++ 端对照，不能直接当 Phase 0B 冻结完成。

## 7. 控制消息、错误与互操作门禁

Phase 0B 生成可编译的 `spec/proto/control.proto`，不把只有 oneof 名称的示意代码当完整合同。最小消息族：

- 配对：PairHello / Confirm / Cancel / Complete（仅配对通道或受限 pending 连接）；
- 会话：Hello / Ready / Ping / Pong / BindConnection / SwitchPropose / SwitchAck / Error；
- 输入：LeaseRequest / Grant / Renew / Release / Revoked、TopologyUpdate、SnapshotRequest；
- 剪贴板：Offer / Withdraw / Blob 状态；传输：Offer / Decision / ResumeBitmap / Complete / Cancel；
- 扩展：AudioSessionRequest/State、MouseProfileSync/Ack、WorkflowRemoteTrigger/Result。

每条请求有 request_id、超时、幂等／重复语义和错误码。未知 capability 不启用；未经本地授权的远程工作流拒绝，不把配对等同任意执行许可。

`spec/` 建立后是冻结合同的唯一真理源：

```text
spec/
  proto/       # 最小完整 schema，后续能力逐项扩展
  binary/      # 字节布局、HID 映射、坐标／滚动单位
  state/       # 配对、会话切换、租约、输入屏障、Blob 生命周期、TCP 复用
  vectors/     # 编解码与状态转换输入、预期输出、失败样本
```

必须包含：证书 pin 错误／中间人替换、配对取消／单边提交、断连重启、重复建连、两个控制者竞争、旧 lease 重放、Motion 先于 Enter/Down/Up、最终包丢失、按键中热切、旧路径迟到、配置未 Ack、Blob 过期／换内容、TCP 并发流交错／取消／超长、音频迟到与时钟漂移。

先修改合同和向量再修改实现。Swift 与 C++ 编解码一致还不够；Phase 0A 即运行最小双向真实连接，后续持续扩展到完整业务。PoC 若推翻候选编码，修改本文和相关 ADR 后再冻结，不为保住草案而绕过平台限制。
