# 文件传输独立 data 流与可靠状态实现

状态：2026-11-22，一期收尾。只完成静态编译检查；未运行测试、App、网络、provider、helper 或双设备验收，未提交、未发布。

## 本次结论

- 接收端仍最多同时打开 2 个文件通道，每个通道有独立 `requestID`、独立发送端 reader 和 4 块在途窗口；总在途上限 8 块（128 KiB 正文）。
- 每个文件通道现在绑定一条已认证 main 上的独立 `.data` 流，而不是把多个文件通道的逻辑并发挤在同一条 Bulk 正文流上。
- QUIC 使用真实的独立 bidirectional stream：每个文件一条 `nw_connection`，由 main 连接 initiator 通过 `nw_connection_group_extract_connection` 创建。TCP 使用 `TCPMultiplexer` 已有的 `.data` channel 多流能力；不新增伪 socket，也不改 Control/Input/Audio 的单例角色。
- 流头固定绑定当前 main `ControlBinding`、`transferID`、manifest SHA-256、`requestID`、`fileIndex` 和 opener role。流不能跨 main 复用，也不能把旧流上的迟到数据投递给新 owner。
- 可靠状态仍走 main Control 与 Bulk 状态道：Offer/Receipt/Withdraw 在 `ControlMessage.transfer`，Done/Cancel/Unavailable 在 Bulk 的 state 道。它们不排在文件正文后面；正文只在独立 `.data` 流上。
- 任一 `.data` 流失败只关闭该流并隔离对应文件/任务，不关闭 main、Control、Input、Motion 或 Audio。TCP `.data` 的 reset/timeout 不再是 mux 级 critical；QUIC data flow 的失败不再升级为 group failure。
- 对端未协商 `.dataStreams` 时保留现有 Bulk Pull/Chunk 路径，避免旧 peer 被误判为支持新流。

## 协议边界

### Capability

`ControlCapabilities.dataStreams` 为独立传输能力，只在 `ControlSession` Ready 后有效。`NativeMainNode.open` 在调用方已经声明 `.transfer` 与 `.bulk` 时自动补上该位；它不改变 `.transfer` 的授权含义，也不把流本身当成文件访问许可。

### 流头

`MainDataStreamHeader` 固定 102 字节：

```text
magic "DF2DATA1" (8)
version (1)
role (1)                 1 = sender opener, 2 = receiver opener
ControlBinding (24)      sessionID 16 + generation 8
transferID (16)
manifest SHA-256 (32)
requestID (16)
fileIndex (4)
```

TCP 把该头放在 `.data` OPEN 的 header 字段；QUIC 在 9 字节 `DF2QCH01 + channel` preface 后立即发送该头，再发送长度前缀的 `DF2FILE1` 记录。两端都先校验 main binding、capability、transferID/hash/fileIndex/requestID，再接受正文。

### 打开方向

只有 main 连接 initiator 创建 `.data` 流，避免依赖 QUIC listener 端不一定可用的 stream extraction，也避免双方为同一 request 竞争开流：

- initiator 是接收方：接收端打开 role=`receive` 的流并在该流上发 Pull；非 initiator 发送端接受该流，在同一 bidirectional 流上回 Chunk。
- initiator 是发送方：非 initiator 接收端先通过 Bulk 的可靠/正文 lane 发一个 priming Pull；initiator 发送端据此打开 role=`send` 的流并回 Chunk，后续 Pull 都走该流。
- 每文件只打开一条流。Pull、Chunk 共用该流的双向字节序；Done/Cancel/Unavailable 仍走 Bulk state 道。

## 传输层

### 公共 API

`MainBusinessTransport` 增加有界 `.data` 方法：

```text
openDataStream(header:) -> UInt32
enqueueDataStream(_:on:)
consumeDataStream(_:maximum:)
closeDataStream(_:)
containsDataStream(_:)
supportsDataStreams
```

`NativeControlPeer` 和 `NativeMainNode` 暴露同名业务入口，并用 `MainDataStreamEvent.opened/readable/closed` 回调。流 ID 单调分配，不复用；`NativeControlPeer` 保留有界的 retired ID 集合，迟到事件不会命中新 owner。

### TCP

`TCPMultiplexer` 原有的多 `.data` stream、每流窗口、8 MiB 全连接预留和加权调度不变。本次补齐：

- `.data` 的 reset timeout / open timeout 只 abandon 该流并发出 `closed`，不再作为 mux critical failure。
- `.data` 帧的 credit/状态错误只 reset 该流并发出 `reset`，不关闭 mux。
- 旧 `.data` ID 的迟到帧按 high-water 忽略；本地/远端 cancel 都会清空发送与接收缓冲，等 reset fence 后回收 ID。
- `NativeTCPPeer` 在 tick、receive 和 frame-written 后 drain mux 事件，保证隔离事件及时到达 owner。

### QUIC

`NativeQUICPeer` 从固定 4 条 singleton flow 扩展为 singleton + 至多 8 条 data flow（2 个接收文件 + 至多 4 个发送 reader + 余量）：

- initiator 的 `openDataStream` 为每文件 extract 一条 bidirectional QUIC stream；listener 通过 `new_connection_handler` 接受。
- data flow 的 read/write/path/viability/ready 失败只 `dropFlow` 并发出 `closed`；不再调用 group-level `fail`。
- data flow 每流最多缓存 256 KiB；达到上限后暂停读取，待 owner consume 到半窗以下再恢复，避免把慢磁盘放大成 group backpressure。
- 不改变 Control/InputControl/Motion/Audio 的现有 flow 角色与 datagram 语义。

## 文件层

### 接收端通道

`TransferConnection` 内部状态仍为：

```text
Receiving {
  transfer
  files: [fileIndex: ReceiveFile]
  lastActivity
}
ReceiveFile {
  file
  requestID
  inFlight: Set<chunkIndex>
  scan
  stream: UInt32?
}
```

约束不变：

- `maximumConcurrentFiles = 2`，`chunkWindow = 4`，`maximumInFlightChunks = 8`。
- 只有 `inFlight.count < 4` 且全局在途 `< 8` 时才发新 Pull。
- 每个文件的 `scan` 只用于减少重复扫描；`missingChunks` 始终从持久位图取缺失块。
- 文件在 `inFlight.isEmpty` 且从 `scan` 到尾部、回绕到 0 都没有缺失块时发 `Done`，关闭该文件的 `.data` 流，释放发送端 reader，再启动下一个文件。
- 全部文件通道清空后重新读取 `TransferReceiveStore.status`，只有 `.verified` 才发 `Complete`。最终全文件 SHA-256 校验没有放宽。

### 发送端 reader

- `readers[requestID]` 仍最多 4 个，和 `TransferSourceStore.maximumReaders` 一致。
- 同一个 request 只绑定一个 `transferID`/`fileIndex`/流 ID；发送端使用已校验 reader 随机 `seek`，允许接收端回绕窗口。
- `usedRequests` 仍为 1024 项 LRU。旧 request 重放仍要通过 transferID、manifest hash、fileIndex 和 chunk 边界校验。
- 未知/已退休 request 的 Chunk、Unavailable 在接收端直接忽略；不会写盘，也不会把旧 generation 的迟到帧升级成协议错误去关闭 main。

### 可靠状态与正文

`TransferConnection` 仍有两个有界队列：

| 队列 | 内容 | 上限 |
| --- | --- | --- |
| reliable | control、share/announce/start/cancel/revoke/tick、Bulk `done/cancel/unavailable` | 16 项、2 MiB |
| body | 独立 data 流的 Pull/Chunk，以及未协商新流时的 Bulk Pull/Chunk 回退 | 16 项、256 KiB |

worker 先取 reliable，再取 body。因此 Offer/Receipt/Withdraw、Done 或 Cancel 不会排在正文块后面；最多等待当前一块完成持久落盘和一次补窗。

`ClipboardBulkTransport` 的三道调度不变：

| 道 | 内容 |
| --- | --- |
| state | clipboard `committed/cancel/unavailable`、file `done/cancel/unavailable` |
| clipboard | clipboard `pull/chunk` |
| transfer | file `pull/chunk` 兼容回退 |

state 道优先；clipboard 与 transfer 数据道交替出队。总发送队列 64 项、1 MiB。协商 `.dataStreams` 时，文件正文不进入 transfer 道；该道只保留给旧 peer 回退。

### 失败隔离

- QUIC data flow 失败、TCP data stream reset/timeout、data 流解码失败：只关闭该流。
- 接收端当前文件流中断：暂停当前 transfer、保留持久位图、通过 state 道发 Cancel；main/input 不动，用户可继续下载。
- 发送端 reader 对应流中断：释放该 request 的 reader 与文件句柄；其它文件、其它 transfer、main/input 不动。
- 只有 Control/Bulk 上的既有协议错误路径仍可能关闭 main；`.dataStream` 工作项被显式排除在 `main.close(reason: "file-protocol")` 之外。

## 改动文件

- `native/macos/DeskFuseCore/Transport/MainDataStream.swift`
- `native/macos/DeskFuseCore/Transport/ControlMessage.swift`
- `native/macos/DeskFuseCore/Transport/ControlSession.swift`
- `native/macos/DeskFuseCore/Transport/MainBusinessTransport.swift`
- `native/macos/DeskFuseCore/Transport/NativeTCPPeer.swift`
- `native/macos/DeskFuseCore/Transport/TCPMultiplexer.swift`
- `native/macos/DeskFuseCore/Transport/NativeQUICPeer.swift`
- `native/macos/DeskFuseCore/Transport/NativeControlPeer.swift`
- `native/macos/DeskFuseCore/Transport/NativeMainNode.swift`
- `native/macos/DeskFuseAppSupport/TransferConnection.swift`
- `native/macos/DeskFuseAppSupport/ClipboardBulkTransport.swift`（仅注释/职责边界；三道队列实现未回退）

没有修改 Input/History/Settings/Package/音频文件；`NativeControlPeer`/`NativeMainNode` 中并行的 `workflowRemote` handler 保留。

## 编译证据

在当前共享工作区执行：

```text
swift build --package-path native/macos
Build complete!
```

`git diff --check` 通过。构建是静态产物检查，不包含测试、App 启动、网络连接、helper、权限或双设备验收。

## 未验证

- 双 Mac 实机、QUIC/TCP 切换、断线续传、磁盘满、强杀/断电、取消竞态、大量小文件、空目录/空文件、混合 clipboard Bulk。
- QUIC listener 端接受 initiator-opened data stream 的实际吞吐与调度；TCP `.data` 与输入/音频的实测优先级。
- 实际吞吐、RTT、流级 backpressure、fsync 成本和 8 流上限对真实文件集的影响。
