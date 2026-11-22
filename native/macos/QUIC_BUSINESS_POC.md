# QUIC 业务主会话与独立 Bulk

本阶段只实现和构建，不运行网络/输入/传输测试。旧QUIC通道echo证据不验证本阶段业务。

## 当前入口

已保存设备的手动连接可选择TCP或QUIC，两端须选择相同传输。主会话显示实际使用的传输。默认仍为TCP；配对后自动主连接和当前Bonjour入口继续使用TCP，QUIC自动选择/回退及UDP发现留给下一阶段。

QUIC主会话复用同一个ControlSession，业务能力、完整peer pin、当前信任重读、双Ready、binding和输入lease检查不变。每个原生flow从其自身QUIC security metadata再次验证证书、TLS1.3与ALPN，不能用共享listener verify回调代替实际socket绑定。

## 通道布局（未冻结的PoC合同）

- 一个Network.framework原生multiplex group代表main连接。
- session initiator只建立一个Control双向stream和一个可靠InputControl双向stream；各自以9B前缀 `DF2QCH01` + TCPChannel角色字节标识。角色编号是本地路由编号，不冒充QUIC stream ID。
- Motion使用单独的原生Datagram flow，没有stream前缀；每包必须是一条完整的4B长度+InputWirePacket，总长不超过协商可用大小与1100B。禁止跨Datagram重组。
- 每条stream单笔write、256KiB待发、64段上限；最多3个flow，额外/重复/错误角色关闭main。读入每次最多32KiB，业务处理必须消费本次内容后才继续读取。
- Motion累计位移允许将一个尚未发送的旧样本替换为最新样本；另有最多一笔正在处理的write。可靠Transition/最终快照仍走可靠InputControl，不因Datagram丢失释放不了按键。
- 主会话关闭同步停止group、streams和关联业务，旧lease不会迁入新会话。

## Bulk

在QUIC main下，NativeBulkNode也创建独立QUIC连接（Swift NWConnection/NWListener默认双向stream），使用 `deskfuse/2-bulk` ALPN。Bulk从已认证main实际远端地址连接，保留相同peer pin、当前main binding、单次ticket、main路径确认、业务级Offer/manifest授权；main关闭仍同步关闭Bulk。不会在main group提取一个所谓Bulk流来替代独立连接。

TCP main和TCP Bulk路径保留，仍使用原有逻辑mux/绑定合同。

## 尚缺

未做QUIC业务loopback或双机验证、错误pin/流角色/EOF故障矩阵、丢包/乱序、并发Bulk输入RTT和吞吐测量。自动QUIC选择与TCP回退、UDP Bonjour、多网卡/安全切换/恢复、公平限速、独立Snapshot流以及Windows互操作仍未完成。原生App尚不能替换现用客户端。

本阶段执行 `swift build --package-path native/macos`，全部产品构建通过；没有运行测试、CGEvent捕获/投递、登录项或系统安装操作。
