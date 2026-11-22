# ADR-002：QUIC、mTLS、首次配对与网络降级

- **状态**：评审修订；架构方向保留，系统 API 与跨端行为待 Phase 0A 验证（2026-11-21）
- **取代**：静态 6 位公钥哈希配对方案，以及“接口直绑保证绕过所有 VPN”“双连接保证零拥塞干扰”的结论

## 背景

键鼠、音频、控制消息与大文件具有不同延迟和可靠性需求。采用原生网络和密码 API 是实现偏好，不构成安全性、可用性或硬件加速的证明。输入正确性见 [协议草案](PROTOCOL_SPEC.md)，性能口径见 [开发计划](DEVELOPMENT_PLAN.md)。

## 1. QUIC 主连接与大流量连接

- macOS 候选实现：Network.framework；Windows：MsQuic。Phase 0A 必须验证双向客户端证书、Datagram、多流、接口选择及跨栈互操作。
- `deskfuse/2` 主连接承载控制、输入、音频与小消息；`deskfuse/2-bulk` 按需承载大文件与 >1MiB Blob，空闲 30s 关闭。
- 独立连接只隔离各自的拥塞窗口，不隔离物理链路、系统队列和路由器 Bufferbloat。实时流活跃且 RTT／排队上升时，对 Bulk 限速、缩小并发，必要时暂停。需测量吞吐损失，不同时承诺“链路跑满”和固定实时延迟。
- 应用层优先调度输入与音频，但可靠按键、租约和控制消息必须有发送预算，避免被持续 Datagram 饿死。系统 QUIC 栈内部优先级能否控制由 PoC 确认。
- Datagram 负载上限取协商／路径允许值与 1100B 的较小者；不能假设固定 Opus 码率或永远不超 MTU。超限重新协商编码参数，不任意截断音频。

## 2. 身份与首次配对

### 已配对设备

- `DeviceId = SHA-256(SPKI DER)`，32 字节；ECDSA P-256 自签证书，mTLS 双向验证完整指纹、私钥持有证明和本地信任状态。mDNS 前缀不用于认证。
- macOS 使用 Keychain，Windows 使用 CNG；Secure Enclave / TPM 作为可用时的增强，必须覆盖无相应硬件的 Intel Mac / Windows 软件密钥路径。
- 自签证书不依赖公共 CA。证书有效期、用途和本地时钟容差在 Phase 0A 明确并跨栈验证；不再用固定 50 年有效期代替续证设计。同一 SPKI 可续证，换密钥必须重新配对；撤销立即关闭关联连接并撤回输入租约。
- MsQuic 候选路径为证书接收通知与延迟验证、内存证书库和 CNG 持久化私钥。必须实测未知、缺失、错误及已撤销证书被拒绝，不能用关闭默认验证代替自己的校验。
- 不使用应用层自制密码学 Session Proof；应用会话绑定与权限检查仍然必需。

### 首次配对：对端弹窗允许（2026-11-22 用户修订）

当前产品流程按用户明确要求调整：本机主动发起配对请求，对端弹窗选择“允许”或“拒绝”。不再显示、输入或要求核对指纹，不增加短码/二维码流程。发起端的主动连接动作就是本地请求意愿，接受端必须有本机弹窗允许动作；远端 Confirm 不能替代该动作。

- 配对仍仅在用户主动开启的120s窗口接受未知设备；主连接拒绝尚未保存信任的设备。
- 保留双向自签证书/私钥持有验证、双方DeviceID/fresh nonce/角色/version组成的context。弹窗按钮绑定本次context，过期/关闭/新请求不继承旧允许。
- 通过独立有界消息交换设备名称（最多128字节，拒绝控制/方向覆盖字符），仅供弹窗和已保存设备显示；名称不作为认证凭据。已有信任文件兼容没有名称的旧记录，显示“Mac”。
- 发起端观察到本次Hello后发送Confirm；接受端收到请求意愿且本地允许后发送Confirm。之后才进入pending pin，用新的pinned mTLS交换Complete并各自事务化保存TrustedPeer。
- 未允许、拒绝、取消、超时、进程重启或context/身份变化均不默认保存信任。配对成功也不自动授权输入、剪贴板或文件访问。
- 已保存pin冲突不能按名称覆盖，解除配对仍为独立本地操作。

这是用户选择的首次使用确认信任模型，不再提供带外完整指纹比较对主动中间人的保证；后续连接依然严格pin已保存密钥。历史纯模型/网络PoC可显式使用`fullFingerprint`模式保留已有证据，但普通App及NativePairingNode默认走`receiverConfirmation`，不以历史核验测试证明新弹窗已验收。

## 3. 发现与路径选择

- mDNS 与手动 IPv4/IPv6+端口并存；同时公告 QUIC 与 TCP 服务，UDP 被阻断时不能只依赖 mDNS。
- 排除已识别的 VPN／隧道接口，保留物理以太网、Wi-Fi 和实际 Thunderbolt Bridge；不能仅以名字等于 `bridge0` 判断桥接。Windows 的虚拟交换机也可能承载真实物理联网，不能一刀切排除全部 Hyper-V 适配器。
- 支持 Link-Local IPv6 的本地接口作用域和 APIPA IPv4。远端 scope index 不能直接当成本机接口编号。
- macOS 验证 `NWParameters.requiredInterface`；Windows 验证 MsQuic 所暴露的源地址／接口选择能力，不假定应用能直接操作其内部 socket 的 `IP_UNICAST_IF`。
- 物理接口选择不能绕过所有 Network Extension / WFP 出口过滤或 VPN kill switch；非 443 端口也不能保证 UDP 可达。记录实际路径与错误，失败进入降级或明确报告不可达。
- 首选 Thunderbolt/USB4、有线、Wi-Fi，再结合 RTT、丢包与稳定窗口选择，避免路径抖动。SSID 场景只是本地策略，不授予信任或输入权限。

## 4. 路径切换

采用先建新连接的 Make-Before-Break，但不把“切换指针”等同于分布式原子切换。新连接需 mTLS、逻辑会话绑定、切换代次及双方确认。

基线实现先撤销旧输入租约、释放所有按键、隔离旧连接，再在确认的新路径申请新租约并 Enter。允许短暂中断；不得重放旧 KeyDown 或擅自恢复拖动。无中断保留租约仅作为后续优化，需可靠流 drain/ack、输入状态快照与 fencing 的故障测试。旧路径骤断时走超时撤权与重建，不承诺即时切换到未建立的备用路径。

## 5. TCP 降级

- QUIC 候选握手预算初值 1500ms，超时可触发 TCP 尝试，但不能据此断言防火墙拦截 UDP。认证失败不得触发降低认证强度的回退。
- 业务使用 `deskfuse/2-tcp`，首次配对使用 `deskfuse/2-pair-tcp`；证书与配对规则不变。
- TCP 定义完整逻辑流复用：流 ID、OPEN/DATA/FIN/RESET、长度界限、取消与断连行为，见协议草案。不能只用 channel ID 拼接并发数据流。
- 鼠标发送端以 125–250Hz 发送最新累计计数；音频协商为 20ms Opus 帧及更大抖动缓冲；大流量以 <=32KiB 分片交错并限制预排队数据。
- `TCP_NODELAY` 和分片不消除 TCP 丢包队头阻塞。TCP 使用独立性能预算，UI 展示“QUIC 不可用，正在使用 TCP，延迟可能升高”，只有有诊断证据时才归因为 UDP 拦截。

## 后果

保留纯原生网络栈和双连接方向，但以跨栈 PoC 为落地门禁。当前产品采用对端弹窗确认，首次配对体验与信任模型以本ADR的2026-11-22修订为准。连接隔离、接口绑定和释放缓存是优化手段，不是性能达标结论。

## Phase 0A 当前实现证据（2026-11-22，未冻结）

`native/macos` 已实现软件 P-256、标准 SPKI 指纹、自签证书和双向 TLS 1.3 pin 校验。候选证书有效期 30 天、起始回退 5 分钟；显式检查有效期及自签名，不依赖 trust anchor 自动检查自身签名。`PairingContext` 暂以带域分隔的固定字段序列哈希，双端确认/受限新连接/Complete 和持久信任/双 Ready 分离；编码仍需 Phase 0B 与 C++ 一起冻结。

TCP 与 QUIC 单机 loopback 已验证正确双向 pin、双端错误 pin、缺少客户端证书、有效/过期配对窗口及实际 TLS/ALPN。单端 Network `.ready` 可先于对端拒绝证书出现，必须保持业务双 Ready 门禁。多流/Datagram、双机、MsQuic、持久 Keychain 和真实配对尚未验收，详见 [本批证据](evidence/2026-11-22-native-auth/README.md)。

后续单机探针已通过三个活跃双向流、1MiB Bulk 与 Datagram 往返，见 [通道证据](evidence/2026-11-22-quic-channels/README.md)。Swift overlay 未暴露实际 QUIC flow type，入站 `parameters` 的默认 `isDatagram` 也不足以判别；使用公开 Network C metadata `nw_quic_get_stream_type` 路由，保持 macOS 15 最低部署声明。配置 1100B 时本机可用 Datagram payload 为 1097B，继续以协商值为准。此处仍未验证业务 schema、TCP 复用、负载性能和跨设备/跨栈互操作。
