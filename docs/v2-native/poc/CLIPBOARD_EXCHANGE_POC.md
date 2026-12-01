# 原生主连接剪贴板业务

Phase 0A 探索实现，不是冻结协议或完整替换验收。主连接必须通过 pinned mTLS、双方 Ready、当前完整信任重读，再协商独立 `clipboard` 能力；`deliveryProbe` 不授予剪贴板访问。

## 用户操作与权限

- 每次连接的本机接收默认关闭，用户在设备窗口明确开启。已知设备和协商能力不等于本机接收许可。
- “发送当前剪贴板”只在用户点击时采集单份文字、PNG/TIFF 图片、RTF/HTML；敏感/临时内容和文件路径保持拒绝。当前没有自动采集或自动同步。
- 对本 App 当前拥有且仍匹配 generation 的 publication，显式发送可重分享已验证历史；新 Offer 绑定当前发送设备身份与新 ID，不信任任意外部 origin 标记。
- 收到引用和完整内容都进入独立 v2 历史，通知窗口刷新；到达、下载完成均不改系统剪贴板。用户点击“复制”才发布本机缓存，沿用异步准备期间的 generation 检查和同步 provider。
- 内联小文本立即可用；其它格式显示尚未下载，用户点击“下载”。已有相同本地内容按完整校验复用。接收状态是最近一次本地验证结果；复制时仍重新读取并验证历史与 Blob，不保证文件在外部删除/后续淘汰后仍可读。
- Receipt 仅表示 Offer 已接收，不表示内容已下载、系统已粘贴或对端 App 消费成功。

## 消息与对象边界

`DF2CLIP1` 使用类型化 Offer/Receipt/Pull/Chunk/Unavailable，外层 Control 固定本次 session/generation。解码后的 Offer 重新进入格式、来源、保留期、长度、SHA-256、内联 UTF-8、重复 ID 与内容 hash 的模型校验，不直接信任 Codable 字段。

每条消息最多64KiB；Chunk最多16KiB；当前主连接按需内容合计最多1MiB。超过1MiB的引用可以接收，但没有本地完整副本时明确标识需要尚未接通的 Bulk，不借 Control 隐式传大对象。源采集/缓存目前另受8MiB上限约束，不是流式存储。

每个绑定最多32个 incoming/32个 outgoing Offer、4个源读取缓存和一个接收下载。每个活跃 Offer 最多接受 1024 个请求 ID；公告滚动退休时回收其请求预算。下载为 stop-and-wait：精确请求 ID、格式 Blob ID 和连续 offset；每次仅响应一块，长度和 hash 验证后才落库/标可用。未公告的 Blob 不可读，活跃 Offer 的重复请求不会被重新执行。源端每次读取都有历史 read 保护，缓存形成后立即释放 token；空闲10s清缓存，接收等待5s超时，重放不延长 Offer 保留期。

AppSupport 的 `ClipboardConnection` 使用单个任务串行执行磁盘与网络effects；pending队列最多16项/256KiB，timer合并。actor本身不保证FIFO，因此业务actor还显式拒绝并发磁盘操作。协议/完整性/发送/队列溢出使当前主连接失败关闭；普通本地下载不可用可以反馈后重试。

关闭、断连、解除配对先同步停止socket和bridge effects，随后await actor及正在结束的read token，再关闭历史库或移除信任。撤回接收停止后续接收/下载与晚到响应；撤回前已接纳的存储事务或AppKit已物化内容无法追溯删除。撤回“接收”不撤销此前明确发送给对端的保留承诺；断开会话终止相应访问。

## 验证与剩余范围

核心测试覆盖默认拒收不落库、来源、不可变ID、本地去重、分块与hash、错offset/短块/超长/损坏、撤回/超时/迟到、保留期与时钟回退、1MiB边界、Offer/读取缓存上限及请求重放。桥接测试覆盖跨await的FIFO、撤回、溢出只终止一次、关闭后无晚到UI发布与数据库重开。

真实开发App自检使用两个独立历史库、内存身份及命名pasteboard，经过真实TCP配对和新的pinned主连接，验证默认拒收、开启后内联文本、112000字节文本引用/多块下载、PNG下载与provider复制、源端后续复制不改旧Offer、下载不覆盖本机新复制、显式重分享复用本地内容、关窗保持连接、unpair/EOF撤销。程序化夹具不代替人工带外核验、general pasteboard矩阵、两台Mac或Windows验收。

仍缺：自动采集/同步策略、离线下载重试/跨连接恢复、Bulk/流式大对象、文件物化、整库磁盘预算、跨设备故障/重启、general pasteboard应用矩阵、最低系统/Intel、Windows互操作。OCR冷初始化稳定性和资源预算门禁继续保留。
