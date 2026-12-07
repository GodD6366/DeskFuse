# DeskFuse v2 统一词汇表与领域边界

> 状态：随评审修订；类型名与不变量供 Phase 0B schema 使用。精确字段和状态转换以冻结后的 `spec/` 为准，当前候选合同见 [协议草案](PROTOCOL_SPEC.md)。

## 1. 领域关系

```mermaid
flowchart LR
    Identity["Identity & Trust"] --> Transport["Peer Transport"]
    Transport --> Input["Input Sharing"]
    Transport --> Clipboard["Clipboard & Library"]
    Transport --> Transfer["File Transfer"]
    Transport --> Audio["Audio Bridge"]
    Mouse["Mouse HID++"] --> Input
    Mouse --> Workflow["Workflow Engine"]
    Clipboard --> Workflow
    Input --> Workflow
    Clipboard --> Transfer
```

平台权限和会话归属约束所有领域。已配对身份不等于允许所有文件、输入或工作流操作。

## 2. 身份与传输

| 术语 | 标识 | 定义与不变量 |
|---|---|---|
| 设备身份 | `DeviceIdentity` | P-256 私钥与自签证书；Keychain/CNG 保存，硬件支持可选，软件密钥路径必须可用 |
| 设备 ID | `DeviceId` | 完整 32B SHA-256(SPKI DER)；发现前缀不能替代它 |
| 可信对端 | `TrustedPeer` | 双端直接配对或经已信任网内成员同步自动引入的身份与本地授权策略；换密钥重新配对，网络引入记录 `introducedBy` |
| 网络成员同步 | `NetworkMembershipMessage` | 仅在活跃 mTLS Control 流协商 `networkMembership` 后交换的有界成员目录；触发网内传递性互信与按 `DeviceId` 字典序的确定性自动建连；受本地排除墓碑约束防复活 |
| 配对会话 | `PairingSession` | 120s 用户开启窗口、对端弹窗允许/拒绝、pending pin、pinned reconnect；不显示或比较指纹，无静态 6 位码 |
| 配对上下文 | `PairingContext` | 双方 DeviceId、双方新鲜 nonce、协议版本和角色；确认/取消/完成必须绑定同一上下文 |
| 临时 pin | `PendingPin` | 仅允许完成配对的受限认证记录；不授权业务，不跨重启恢复 |
| 候选路径 | `NetworkPath` | 本地接口、地址/scope、质量与可达性；接口绑定不是绕过所有出口过滤的保证 |
| 逻辑会话 | `PeerSession` | 双方确认的 session_id、连接代次、主连接及按需 Bulk；新进程建立新会话 |
| 连接代次 | `connection_generation` | 已确认的路径切换代次；旧代次被隔离，不能仅换本地指针 |
| TCP 逻辑流 | `LogicalStream` | TCP 连接内唯一 stream_id，具有 channel、窗口与 OPEN/DATA/FIN/RESET 状态；断连后不续接半帧 |
| 网络场景 | `NetworkScene` | SSID/网关等本地布局偏好；不授予信任和输入权限 |

## 3. 输入与 HID++

| 术语 | 标识 | 定义与不变量 |
|---|---|---|
| 桌面拓扑 | `DesktopTopology` | 设备/显示器/坐标变换及 topology_generation；过期拓扑的输入不注入 |
| 主控租约 | `ControlLease` | target 授予 controller 的随机 lease_id、显示器和有效期；按接收端单调时钟过期，Motion 不续租 |
| 状态屏障 | `state_epoch` | 只由可靠 Enter/Transition 推进；未来 epoch 位移有界等待，旧 epoch 不跨越输入转换 |
| 输入转换 | `InputTransition` | 结算旧累计值、位置锚点、注入语义事件、进入新 epoch 的不可交错批次 |
| 累计位移包 | `MotionDatagram` | 每 epoch 的累计移动/平滑滚动与 motion_seq；差分应用，重复/旧包丢弃，不是可任意丢弃的单包增量 |
| 可靠快照 | `MotionSnapshot` | 当前 epoch 的最终/周期累计值与 motion_seq；补偿最后包丢失，不推进 epoch、不重复注入 |
| 重置输入 | `ResetInputState` | 释放该 lease 注入的全部状态并撤权；旧包不能重新打开 motion gate |
| HID++ 设备 | `HidppDevice` | 以型号/固件/连接方式/OS 能力矩阵确认特性；Divert 无恢复证据时不开启 |
| 鼠标配置 | `MouseProfile` | profile_id/version、原始 control_id 到按应用 ActionIntent 的映射；受控端 Ack 后才能使用 |
| 鼠标控制事件 | `MouseIntentEvent` | profile_id、profile_version:u64、control_id、phase、gesture_delta；发送原始控制事件，不发送预解析 intent_code |
| 触控板手势事件 | `TrackpadEvent` | 多指滑动方向、拇指张开/捏合、边缘滑入、轻点、捏合阶段与放大率、滚动阶段；只描述动作，受控端按本机系统执行，需协商 `inputTrackpad` |
| 本地动作意图 | `ActionIntent` | 受控端按前台应用解析的 Copy/Paste/CustomShortcut/RunWorkflow 等；down/up 绑定同一动作，本地权限仍生效 |

同一共享控制组切换 Target 前撤销旧 lease 或等其过期；分区时不能各自形成两个主控。基线热切释放输入并重建租约，不自动恢复拖动。

## 4. 音频

| 术语 | 标识 | 定义与不变量 |
|---|---|---|
| 音频会话 | `AudioStreamSession` | 协商方向、类型、声道、帧长、码率、采样率和缓冲预算；重启生成新 ID |
| 音频类型 | `AudioKind` | VirtualMic 一期；SystemOutput 仅预留，不默认启用 |
| 音频帧 | `AudioDatagram` | 带会话、seq、采集时间和 Opus 长度；有界缓冲/PLC，迟到丢弃，包长受协商 MTU 限制 |
| 虚拟音频设备 | `VirtualAudioDriver` | macOS HAL / Windows VAD；共享内存代次、重启清空、欠载静音与用户音频路由独立验证 |

QUIC 5ms 帧与 TCP 20ms 帧使用不同延迟预算；帧长不等于端到端延迟。

## 5. 剪贴板与文件

| 术语 | 标识 | 定义与不变量 |
|---|---|---|
| 剪贴板条目 | `ClipboardEntry` | entry_id、规范内容哈希、来源、格式清单和可用状态；旧条目不因再次复制变更字节 |
| 格式快照 | `ClipboardRepresentation` | MIME/UTI、长度、SHA-256、不可变 blob_id；本机 URL 不能直接作为跨设备文件内容 |
| 可拉取通知 | `ClipboardOffer` | 元数据/小文本与 retention_ms；未下载不等于本地可用，来源离线时无法保证即时读取 |
| 延迟渲染 | `LazyPasteboardOffer` | 系统读取时提供缓存或有界拉取；可被后台格式探测触发，不只在用户粘贴时触发 |
| 本地历史库 | `ClipboardLibrary` | SQLite WAL/FTS5 + 外部 Blob；按哈希去重，GC 尊重收藏、当前剪贴板、承诺期和活跃引用 |
| 传输任务 | `TransferJob` | 不可变 manifest/hash、每文件固定分块、持久化位图、最终 SHA-256 和接收策略 |
| 文件块 | `FileChunk` | 候选 1–4MiB，在独立数据操作中发送；Ack 表示已校验落盘，不只是网络收到 |
| 文件引用物化 | `FileMaterialization` | 下载校验后建立目标端本地 URL/文件列表；未就绪不伪造可用路径 |

OCR 只对本地可用且已校验图片运行；收藏远端引用与下载后离线收藏是不同状态，详见 ADR-005。

## 6. 平台会话与工作流

| 术语 | 标识 | 定义与不变量 |
|---|---|---|
| 用户桌面代理 | `DesktopAgent` | 绑定实际用户 SID/Session/Desktop 的输入、剪贴板和前台应用代理；不是固定 Session 1 |
| 安全桌面代理 | `SecureDesktopAgent` | 独立认证、授权与实测能力；uiAccess/SYSTEM 不自动证明可用 |
| 代理代次 | `agent_epoch` / `service_epoch` | 进程重启和归属变化时隔离旧 IPC/共享内存，立即撤回旧输入权限 |
| 工作流规则 | `WorkflowRule` | Trigger → Conditions → 有序 Actions；防回环，远端触发受本地授权约束 |

发行迁移不属于网络兼容层。v1 维护、数据备份、重新配对、更新资产和回退合同见 [ADR-007](ADR-007-migration-and-release-contract.md)。
