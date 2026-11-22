# 文件传输并发块与可靠状态实现

状态：2026-11-22，一期功能收尾。只完成编译检查；未运行测试、App、网络、provider 或双设备验收，未提交、未发布。

## 本次结论

- 接收端不再使用“单文件 + 4 块窗口”。现在最多同时打开 2 个文件通道，每个通道有独立 `requestID`、独立发送端 reader 和 4 块在途窗口；总在途上限 8 块（128 KiB 正文）。
- 这不是把单个窗口数字调大。两个文件通道可以交错请求、交错落盘，发送端按 `requestID` 各持一个已校验 reader；任一路等待磁盘或网络时，另一路仍可推进。
- 持久确认边界没有变化：`TransferReceiveStore.appendChunk` 先写 payload 并 `fsync`，再追加 receipt 并 `fsync`，返回后接收端才释放窗口槽并补发下一个 Pull。续传只读取重新校验后的持久位图。
- 可靠状态与 bulk 数据分流：`TransferConnection` 的 Offer/Receipt/Withdraw/Start/Cancel 等进入 reliable 队列，文件 Pull/Chunk 进入独立 bulk 队列；reliable 队列优先。`ClipboardBulkTransport` 再把 committed/cancel/unavailable/done 这类状态帧放在状态优先道，clipboard 数据与 file 数据在两条数据道之间轮转。
- 没有新增文件传输 wire 类型。现有可靠快照状态仍走 `ControlMessage.transfer` 内的 `DF2XFER1`（Offer/Receipt/Withdraw），文件正文仍走已确认 Bulk socket 内的 `DF2FILE1`。仓库没有独立的 `snapshot` wire 类型，因此没有接一个不存在的协议。
- TCP main mux 未改：Control/InputControl/Motion/Audio 与 `.data` 的既有公平调度和输入优先保持不变。本次没有把文件传输塞进 main TCP mux，也没有改动 `ControlMessage`、`NativeMainNode`、`NativeControlPeer`。

## 改动文件

- `native/macos/DeskFuseAppSupport/TransferConnection.swift`
- `native/macos/DeskFuseAppSupport/ClipboardBulkTransport.swift`

`NativeQUICPeer.swift`、`NativeTCPPeer.swift`、`TCPMultiplexer.swift` 经复核不需要为本次方案修改：

- `TCPMultiplexer` 已支持多条 `.data` 流、每流窗口、全连接 8 MiB 预留和输入/音频优先的加权调度；本次应用层文件通道没有绕过它。
- `NativeQUICPeer` 的单例 Control/Input/Motion/Audio 路由仍由 `NativeControlPeer` 独占。新增 main `.data` 流会触碰当前远端工作流 agent 正在修改的 `NativeControlPeer`/`NativeMainNode`，不属于本次最小方案。
- 当前 Bulk 是一条已确认的独立 QUIC/TCP socket。应用层多 request/reader 通道在该 socket 上实现真正的并发逻辑处理，而不是伪造多个 socket。

## 接收端通道

`TransferConnection` 内部状态从单个 `Receiving { request, file, inFlight }` 改为：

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
  scan: 下一段 missing 页起点
}
```

约束：

- `maximumConcurrentFiles = 2`，`chunkWindow = 4`，`maximumInFlightChunks = 8`。
- 只有 `inFlight.count < 4` 且全局在途 `< 8` 时才发新 Pull。
- 每个文件的 `scan` 只用于减少重复扫描；`missingChunks` 始终从持久位图取缺失块。`scan` 到尾部会回绕到 0，发送端允许同一 request 的乱序/回绕块，因此不会把正常回绕当协议错误。
- 文件在 `inFlight.isEmpty` 且从 `scan` 到尾部、回绕到 0 都没有缺失块时发 `Done`，释放发送端 reader，再启动下一个文件。
- 全部文件通道清空后重新读取 `TransferReceiveStore.status`，只有 `.verified` 才发 `Complete`。最终全文件 SHA-256 校验没有放宽。

## 发送端 reader

- `readers[requestID]` 仍是最多 4 个，和 `TransferSourceStore.maximumReaders` 一致。
- 同一个 request 只绑定一个 `transferID`/`fileIndex`；不再要求 chunk 严格递增。发送端使用已校验 reader 随机 `seek`，允许接收端回绕窗口或重发较低 chunk。
- `usedRequests` 改为 1024 项 LRU，而不是永久集合。旧 request 被淘汰后若重放，仍必须通过 `transferID`、manifest hash、fileIndex 和 chunk 边界校验，且 reader 总数仍受 4 限制；不会因为文件数量超过 1024 而中断合法传输。
- 未知/已退休 request 的 Chunk、Unavailable 在接收端直接忽略；不会写盘，也不会把旧 generation 的迟到帧升级成协议错误去关闭 main。

## 可靠状态与 bulk 公平

`TransferConnection` 现在有两个有界队列：

| 队列 | 内容 | 上限 |
| --- | --- | --- |
| reliable | control、share/announce/start/cancel/revoke/tick、bulk `done/cancel/unavailable` | 16 项、2 MiB |
| bulk | bulk `pull/chunk` 正文 | 16 项、256 KiB |

worker 先取 reliable，再取 bulk。因此一个 Offer/Receipt/Withdraw、Done 或 Cancel 不会排在 16 个 chunk 后面；最多等待当前一个块完成持久落盘和一次补窗。

`ClipboardBulkTransport` 增加一个仅有界的发送调度器：

| 道 | 内容 |
| --- | --- |
| state | clipboard `committed/cancel/unavailable`、file `done/cancel/unavailable` |
| clipboard | clipboard `pull/chunk` |
| transfer | file `pull/chunk` |

state 道优先；clipboard 与 transfer 数据道在两者都有积压时交替出队。总发送队列 64 项、1 MiB。底层仍是同一个 `NativeBulkNode` 的 4 项/128 KiB 写队列和 64 KiB 突发 token bucket，输入活跃/RTT 阈值限速逻辑未改。

bulk 关闭或接收权限撤回时：

- `epoch` 递增，接收通道整体退休；迟到 Chunk 找不到活动 request 就忽略。
- `bulkClosed` 清空尚未处理的 bulk 队列，释放源 reader，保留磁盘位图。
- 每个活动文件通道发送 `Cancel`（Bulk 仍活动时）；发送端按 request 释放 reader。

## 快照/可靠状态边界

现有 wire 没有独立 snapshot 类型：

- 文件清单和接收状态：`DF2XFER1`，在可靠 Control 流的 `ControlMessage.transfer` 内。
- 文件块：`DF2FILE1`，在已确认 Bulk socket 内。
- Clipboard 快照元数据：`DF2CLIP1`，在 Control 内；大对象正文：`DF2BLOB1`，在 Bulk 内。

因此本次没有新增 snapshot protocol。可靠状态不经过 bulk 大对象路径；`ClipboardBulkTransport` 的状态优先道只保证 bulk 内部的小状态帧不被大 blob/文件流长期压住。

如果后续要 main QUIC `.data` 多流而不是 Bulk 单流，需要父 agent 在以下被占用接口接线（本次未改）：

1. `Core/Transport/MainBusinessTransport.swift` 增加 `TransferDataStreamPeer` 协议：`openDataStream`、`sendDataStream`、`consumeDataStream`、`closeDataStream` 和独立事件回调。
2. `Core/Transport/NativeControlPeer.swift` 的 `event(_:)` 把 `.data` 的 `.opened/.readable/.closed` 路由给该协议，而不是 `unexpectedStream`；Control/Input/Motion/Audio 分支不动。
3. `Core/Transport/NativeMainNode.swift` 暴露 `socket as? TransferDataStreamPeer`，并在 close/unpair 时同步停止。
4. `DeskFuseApp/DevicesModel.swift` 的 `attachClipboard` 把该 peer 传给 `TransferConnection`；`TransferConnection` 再把每个 `ReceiveFile` 绑定到一条 `.data` 流。
5. `NativeQUICPeer` 需要把 `flows.count < 4` 改成单例通道 + 有界 Data 流集合；`TCPMultiplexer` 已有 `.data` 多流，只需复用。

## 编译证据

在共享工作区当前 HEAD `f3c7e040` 的隔离 worktree 中，只替换本次两个文件后执行：

```text
swift build --package-path native/macos --product DeskFuseNativeApp
Build complete!
```

共享工作区直接构建会被其他并行 agent 未完成的文件阻断（本次观察到 `NativeWorkflowRemoteReceiver.swift` 的类型错误和 `HistoryPanelController.swift` 的 `NSEvent` Sendable 错误）；这些文件不属于本次范围，隔离构建用于证明本次两个文件与当前 HEAD 的其余代码可编译。

## 未验证

- 双 Mac 实机、QUIC/TCP 切换、断线续传、磁盘满、强杀/断电、取消竞态、大量小文件、空目录/空文件、混合 clipboard Bulk。
- 实际吞吐、RTT、输入优先级和 fsync 成本没有测量。
- 多文件通道是应用层并发；不是 main QUIC 多 stream，也不是多 socket 并行。需要网络级多流时按上面的父 agent 接线点继续。
