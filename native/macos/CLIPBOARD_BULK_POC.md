# 剪贴板 Bulk 业务 PoC

Phase 0A 的可运行实现，承接 `BULK_SESSION_POC.md` 与 `STREAMING_BLOB_POC.md`；仍不是 Phase 0B 的冻结跨平台协议。

## 实际功能

原生 App 发送当前剪贴板的操作继续通过当前 main 公告不可变 Offer。接收默认关闭，接收引用或下载不会自动覆盖本机剪贴板。显式下载时，总量超过 1MiB 的内容按需建立独立 pinned TCP Bulk socket，经当前 main 的 session/generation/ticket 确认及双方 Ready 后才发送对象请求。下载完成后由用户显式复制。

本批不调整界面布局或视觉设计，仅让现有下载按钮进入大对象功能路径，并替换原来“未接通”的状态说明。

## 连接与对象授权

- `ClipboardBulkTransport` 只连接实际 main 连接的对端 host；对端消息只提供端口，不提供重定向主机、URL 或文件路径。保留已解析 endpoint 的 IPv6 scope。
- 两端同时开始时，保留 DeviceID 较小一端的 listener，另一端转为 connector；不会留下两条业务 Bulk。每个 main 最多尝试 16 次建连，同时最多 4 个等待者。
- `ClipboardExchange` 仍是同一 main-peer 的对象授权 owner。只有该 owner 通过 main 公告过的 Offer/Blob 能打开源端读取 token；TLS 身份、历史内容 hash 和猜到 Blob ID 都不能独自授权。
- 旧 Bulk 随 main 同步关闭；新 Bulk 使用新随机 ticket。Bulk 故障只撤销对应对象作业，保留 main 与输入。格式/对象授权违规仍可使业务 FIFO 失败并关闭 main。

## 有界对象流

业务消息使用 `DF2BLOB1`，包括 `Pull(offer,blob,request,offset)`、`Chunk(request,offset,bytes,final)`、`Committed(request)`、`Cancel(request)` 和 `Unavailable(request,status)`。长度/hash/类型来自已接受且重新校验过的不可变 Offer，不再接受第二份可变元数据。

- 单块最多 16KiB；offset 和表示大小最多 1GiB。编码与解码均检查边界，禁止多余固定字段/非法状态/未知消息。
- 接收端同一 main 只下载一个 Offer，逐个处理非 inline 表示。只有当前块已写入历史 store，才 Pull 下一块；没有全对象 Data 缓冲、无限 producer 或逐块独立 Task。
- 源端 main/Bulk 共享最多 4 个 serving 作业；每个 Bulk 作业持有受保护的同 inode 读 token。首次暴露前完整流式 hash 校验，后续每块复查文件签名。
- 单连接累计至多 1024 个源请求 ID，以及 1024 个已结束/放弃的下载请求。重复 Pull、跨对象请求或乱序 offset 不会打开额外读取。重复/未知 Cancel 无副作用；晚到的已完成 Chunk/Unavailable 和已超时源端 ACK 不重开作业。
- 共用现有 16 项/256KiB FIFO；Bulk 传输队列的独立上限继续生效。

## 完成和失败边界

接收端完整长度/hash、文件 fsync、原子 rename、目录 fsync 与历史事务提交成功后，才发 `Committed`。源端发送最后一块后仍保留 read token，收到该完成回执才释放；socket `contentProcessed` 不等于持久化成功。多表示 Offer 全部下载后才标为本地完整可用。

权限撤回立即禁止新接收，取消当前 writer/临时文件，并由 FIFO 发送 Cancel。对象 5s 无进展时清理并发送失败/取消；Bulk EOF、main 关闭、unpair 或 App 关闭均清理相关读写 token。App 先同步停止网络/界面效果，再等待 store 作业收尾，最后关闭数据库。已经受理的事务不能被事后撤回；已完整落盘但完成 ACK 丢失的对象仍保留本地可用状态和历史刷新。

可在同一个 main 上显式重新下载，建立新 ticket/新请求，从每个表示的 offset 0 开始。当前没有字节级断点续传；已完整提交的表示留在历史库，不完整表示的临时文件清理。

本地历史重新分享已改为复制元数据/新 Offer 与 Blob ID，并逐表示有界完整校验，不再为了公告内容创建整对象 provider cache。因此已在磁盘的 >8MiB 内容也能走 Bulk 重新分享。普通系统剪贴板捕获与同步 provider 的 8MiB 缓存限制仍保留；10MiB 测试只证明磁盘对象/网络业务可用，不能据此声称大于 8MiB 的系统复制/粘贴已支持。

## 验证

定向测试覆盖真实独立 mTLS socket 的 2MiB 双向消息/对象业务、同时建连、失败后新 ticket 重连、main 关闭、Bulk 失败后 main 小对象继续工作，以及 10MiB 只分块生成/读写/重分享/校验。对象错误矩阵包括未知 Offer/Blob、过期/replay、4 个读取预算、hash/长度/offset/空块错误、权限撤回、超时、EOF/owner 关闭、空对象和持久 ACK 丢失。

App 自检使用两个隔离 runtime、命名 pasteboard、临时库和 loopback；新增约 2MiB 文本的引用/下载/显式复制/源端后续复制隔离/本地新复制保护/重新分享，且 main 与 input owner 保持可用。源码哈希与完整原始结果归档在 `docs/v2-native/evidence/2026-11-22-clipboard-bulk/`。

尚未验收：双 Mac/Windows、真实全局 pasteboard 大对象矩阵、>8MiB provider、文件/文件夹物化、整库/磁盘空间预算、进程强杀/断电、Bulk 限速与实际输入 RTT、公平性/吞吐、QUIC 业务与多网卡。这些仍属于一期替换前的后续开发和验收。
