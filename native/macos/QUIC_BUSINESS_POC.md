# QUIC 业务主会话与独立 Bulk

本阶段只实现和构建，不运行网络/输入/传输测试。旧QUIC通道echo证据不验证本阶段业务。

## 当前入口

已保存设备的手动连接可选择自动、TCP或QUIC。自动模式在同一个数字端口等待TCP与UDP，连接端优先QUIC，握手失败后仅尝试一次全新TCP会话；纯TCP/QUIC模式不回退。主会话显示实际使用的传输。配对后默认走自动模式，对端允许后无需再选择协议。当前Bonjour入口仍使用TCP定位与连接，UDP发现/接口选择仍未完成。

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

未做QUIC业务loopback或双机验证、错误pin/流角色/EOF故障矩阵、丢包/乱序、并发Bulk输入RTT和吞吐测量。UDP Bonjour、多网卡/安全切换/恢复、公平限速、独立Snapshot流以及Windows互操作仍未完成。原生App尚不能替换现用客户端。

本阶段执行 `swift build --package-path native/macos`，全部产品构建通过；没有运行测试、CGEvent捕获/投递、登录项或系统安装操作。

## 后续：自动模式与回退边界

等待端先建立TCP，再在相同数字端口创建QUIC listener，任意一条完成业务Ready/当前trust检查后关闭两个listener。UDP listener不可用时保留TCP；端口族交由Network.framework选择，不硬编码IPv4或IPv6通配地址。

连接端最多QUIC→TCP两次尝试，每次使用独立ControlSession/随机binding。等待端可用TCP替换尚未Ready的QUIC尝试，避免UDP超时与TCP到达次序造成拒绝；只能替换一次待完成尝试，同一admission仍限制16次/分钟。旧尝试关闭前先从owner摘除，迟到回调不能关闭新socket。双Ready后不再走这种回退，必须关闭owner并撤销输入/Bulk；网络故障后的重连仍待实现。

listener ready事件不能把已连接状态覆盖回等待；取消的trust检查必须确认仍是当前socket才发布/关闭。退出关闭等待continuation，外层启动在await后重查终止状态。

本阶段仍只构建所有Swift产品，未运行自动回退、双机或故障测试。

## 后续：Bulk发送预算与Control RTT

每个独立Bulk owner在既有128KiB/4项队列与单笔write之外，增加64KiB突发额度的token bucket。默认上限16MiB/s，500ms内有有效输入收发时降为2MiB/s，最近认证Control ping/pong的RTT达到30ms时降为512KiB/s；TCP/QUIC均适用。握手hello/ready不受业务额度限制，额度等待使用可取消Task，关闭同时结算全部等待者。速率下降按新旧较低速率补充额度，不因等待或旧高速率积累无限额度。

ControlSession仅对匹配当前binding/pending nonce的Pong记录本机单调时间差。设备诊断包含实际传输、Control RTT和当前Bulk字节上限。这个数包含调度与Control排队，不是单向网络延迟、输入sink回执或物理应用延迟；不得作为输入P99验收。

这些上限是当前候选策略，尚未跑并发负载、CPU/能耗或实际公平性测试，不能因此宣布输入SLO达标。
