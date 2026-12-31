import Darwin
import DeskFuseCore
import Foundation

public struct IncomingTransfer: Sendable, Identifiable {
    public var id: UUID { manifest.transferID }
    public let manifest: TransferManifest
    public var progress: TransferReceiveStatus?
    public var active = false
    public var isOffered = false
    var shelfItem: UUID?
    var shelfProtection: UUID?
    public var isClipboard = false
    /// Offered by a cross-screen file drag. Only an admitted drag may start the pull.
    public fileprivate(set) var dragID: UUID?
    public var isDrag: Bool { dragID != nil }
    /// Where the finished files go instead of Downloads (drag staging/drop location).
    fileprivate var destination: URL?
    public fileprivate(set) var clipboardHistoryProcessed = false
    fileprivate var awaitingAutomaticDownload = false
    fileprivate var revealInDownloads = false
    public var failure: String?
    public var title: String { manifest.entries.filter { !$0.path.contains("/") }.map(\.path).joined(separator: "、") }
}

public enum OutgoingTransferState: Equatable, Sendable {
    case awaitingReceipt, transferring, receipt(TransferWireStatus)
}

@MainActor
protocol TransferMainLink: AnyObject {
    var peer: DeviceID { get }
    var transferBinding: ControlBinding? { get }
    var isActive: Bool { get }
    var isMainInitiator: Bool { get }
    var dataStreamsAvailable: Bool { get }
    var largeTransferChunksAvailable: Bool { get }
    var transferLinkAvailable: Bool { get }
    var sharedShelfSyncAvailable: Bool { get }
    var onTransfer: @MainActor (TransferControlMessage) throws -> Void { get set }
    var onDataStream: @MainActor (MainDataStreamEvent) throws -> Void { get set }
    func observeClose(_ handler: @escaping @MainActor (String) -> Void) throws -> UUID
    func removeCloseObserver(_ token: UUID)
    func close(reason: String)
    func sendTransfer(_ message: TransferControlMessage, admitted: @MainActor () -> Bool) async throws
    func dataStreamHeader(transferID: UUID, manifestHash: Data, requestID: UUID, fileIndex: UInt32, role: MainDataStreamRole) throws -> MainDataStreamHeader
    func openDataStream(_ header: MainDataStreamHeader) throws -> UInt32
    func sendDataStream(_ bytes: Data, on id: UInt32) throws
    func consumeDataStream(_ id: UInt32, maximum: Int) throws -> Data
    func closeDataStream(_ id: UInt32)
}

extension NativeMainNode: TransferMainLink {
    var peer: DeviceID { snapshot.peer }
    var transferBinding: ControlBinding? { snapshot.binding }
}

@MainActor
protocol TransferBulkLink: AnyObject {
    var isActive: Bool { get }
    var onTransfer: @MainActor (TransferBulkMessage) throws -> Void { get set }
    func ensureActive() async throws
    func sendTransfer(_ message: TransferBulkMessage) async throws
}

extension ClipboardBulkTransport: TransferBulkLink {}

/// One authorized main peer. Reliable transfer state, file bodies and the
/// legacy Bulk fallback have separate bounded queues, so an Offer/Receipt/
/// Withdraw or Cancel/Done never waits behind queued chunks. At most two files
/// are received at once, each bound to its own authenticated main `.data`
/// stream, request ID, source reader and four-chunk window. A slot is released
/// only after the receiver's payload and receipt record are durable. Disk
/// changes stay on one ordered worker; the streams only overlap network waits.
@MainActor
public final class TransferConnection {
    public var onUpdate: @MainActor ([IncomingTransfer]) -> Void = { _ in }
    public var onOutgoing: @MainActor ([TransferManifest]) -> Void = { _ in }
    public var onOutgoingStatus: @MainActor ([UUID: OutgoingTransferState]) -> Void = { _ in }
    public var onError: @MainActor (String) -> Void = { _ in }
    // Cross-screen file drag (needs the file drag Hello extension; never reached on an unnegotiated peer).
    public var onDragBegin: @MainActor (FileDragSummary) -> Void = { _ in }
    /// Target: the snapshot offer for `dragID` arrived as transfer `transferID`.
    public var onDragOffer: @MainActor (_ dragID: UUID, _ transferID: UUID) -> Void = { _, _ in }
    public var onDragEnd: @MainActor (_ dragID: UUID, FileDragEndReason) -> Void = { _, _ in }
    /// Source: the peer refused (or could not take) the snapshot offer for this drag.
    public var onDragRejected: @MainActor (_ dragID: UUID) -> Void = { _ in }
    /// Source: the peer has the entire snapshot. Its native drop may still be pending.
    public var onDragReceived: @MainActor (_ dragID: UUID) -> Void = { _ in }
    /// Target: may the offer for this drag be accepted (a drag begin was admitted and is still live)?
    public var dragAdmitted: @MainActor (_ dragID: UUID, TransferManifest) -> Bool = { _, _ in false }
    /// Source: may this drag's snapshot still be served (the drag session is alive)?
    public var dragSourceAdmitted: @MainActor (_ dragID: UUID) -> Bool = { _ in false }
    /// Source: the peer has an active reader on one of our drag snapshots (a large drop keeps pulling after the button went up).
    public var isServingDrag: Bool { readers.values.contains { outgoingDrag[$0.transfer] != nil } }
    public func isServingDrag(_ dragID: UUID) -> Bool { readers.values.contains { outgoingDrag[$0.transfer] == dragID } }
    public var clipboardSendingAllowed: (@MainActor () -> Bool)?
    public var clipboardGeneration: @MainActor () -> Int? = { nil }
    public var onClipboardOffer: @MainActor (IncomingTransfer, Int) -> Void = { _, _ in }
    public var shelfAdmitted: @MainActor () -> Bool = { false }
    public var onShelfEvent: @MainActor (PeerShelfEvent) -> Void = { _ in }
    private var localShelf = false
    private var remoteShelf = false
    private var localShelfRevocations: UInt64 = 0
    private var remoteShelfRevocations: UInt64 = 0
    private var shelfEpoch: UInt64 = 0
    private var shelfCache: PeerShelfCache?
    private var shelfOffers: [UUID: TransferManifest] = [:]
    private var shelfActive: Bool { !isStopped && main.isActive && localShelf && remoteShelf && shelfAdmitted() }
    public var onVerifiedClipboardFiles: @MainActor (TransferManifest) async -> Void = { _ in }
    public var onRevealDownloads: @MainActor ([URL]) -> Void = { _ in }
    public private(set) var peerAllowsClipboardFiles = false
    public private(set) var isStopped = false
    public private(set) var receiveAllowed = false
    public private(set) var items: [IncomingTransfer] = []
    private enum Work {
        case control(TransferControlMessage, clipboardGeneration: Int?)
        case bulk(TransferBulkMessage)
        case dataStream(TransferBulkMessage, UInt32)
        case streamReady(UInt32)
        case streamClosed(UInt32, String)
        case shelfParticipation(Bool, remote: Bool, version: UInt64)
        case shelfAction(TransferControlMessage, UInt64)
        case shelfShare(UUID, URL, UInt64)
        case share([URL], revealInDownloads: Bool, rootLimit: Int, admitted: @MainActor () -> Bool,
                   beforeOffer: (@MainActor (UUID) async throws -> Void)?)
        case announce(UUID)
        case announceClipboard(TransferManifest, @MainActor () -> Bool)
        case clipboardAvailability(Bool)
        case dragBegin(FileDragSummary)
        case dragOffer(UUID, [URL])
        case dragEnd(UUID, FileDragEndReason)
        case dragRelease(UUID)
        case removeSource(UUID)
        case removeReceived(UUID)
        case start(UUID, retryOpening: Bool = true)
        case cancel(UUID, outgoingOnly: Bool = false)
        case revoke
        case bulkClosed
        case tick
    }
    private struct Pending { let work: Work; let cost: Int; let completion: CheckedContinuation<Void, any Error>? }
    private struct InterruptedOpening: Error { let id: UUID }
    private struct Sending {
        let transfer: UUID
        let file: Int
        let token: UUID
        let source: TransferSourceStore
        var lastActivity: UInt64
        var stream: UInt32? = nil
    }
    private struct ReceiveFile {
        let file: Int
        let request: UUID
        var inFlight: Set<UInt64> = []
        /// Next low-water cursor for the bounded missing page. The sender
        /// accepts chunks in any order, so a wrapped page is never a protocol
        /// error; it is still measured only from the persisted bitmap.
        var scan: UInt64 = 0
        var lastActivity: UInt64
        var stream: UInt32? = nil
    }
    private struct Receiving {
        let transfer: UUID
        var files: [Int: ReceiveFile] = [:]
        var nextFile = 0
        var lastActivity: UInt64
        var inFlight: Int { files.values.reduce(0) { $0 + $1.inFlight.count } }

        func timedOut(at now: UInt64) -> Bool {
            now - lastActivity >= 10_000 || files.values.contains { now - $0.lastActivity >= 10_000 }
        }
    }
    private let main: any TransferMainLink
    private let bulk: any TransferBulkLink
    private let library: TransferLibrary
    private let downloadsDirectory: URL
    private var outgoing: [UUID: TransferManifest] = [:] {
        didSet { if Set(outgoing.keys) != Set(oldValue.keys) { publishClaims() } }
    }
    private var claimsVersion: UInt64 = 0
    /// 让共享缓存知道哪些发送快照仍挂在某条连接上；不属于任何连接的（如重启前的发送记录）在配额不足时可释放。
    private func publishClaims() {
        claimsVersion += 1
        let library = library, owner = ObjectIdentifier(self), version = claimsVersion
        let ids = isStopped ? [] : Set(outgoing.keys)
        Task { await library.setClaims(ids, owner: owner, version: version) }
    }
    private var outgoingClipboard: [UUID] = []
    /// Drag snapshots on the source: transfer ID → drag ID. Served from the disposable drag store, never listed as ordinary sends.
    private var outgoingDrag: [UUID: UUID] = [:]
    private var outgoingStatus: [UUID: OutgoingTransferState] = [:]
    private var readers: [UUID: Sending] = [:]
    /// Recent request IDs only. Eviction is safe: a replay still has to pass
    /// transfer/hash/file/chunk validation and the four-reader limit.
    private var usedRequests: Set<UUID> = []
    private var usedRequestOrder: [UUID] = []
    private var receiving: Receiving?
    private struct DataStream {
        let id: UInt32
        let localRole: MainDataStreamRole
        let transfer: UUID
        let manifestHash: Data
        let file: Int
        let request: UUID
        var decoder: ControlMessageDecoder
    }
    private var dataStreams: [UInt32: DataStream] = [:]
    private var dataStreamByRequest: [UUID: UInt32] = [:]
    // The drag announcement gates input capture. Keep it and its cancellation
    // ordered with each other, independent of the disk/snapshot worker.
    private var dragSignals: [Pending] = []
    private var dragSignalWorker: Task<Void, Never>?
    private var reliableQueue: [Pending] = []
    private var reliableBytes = 0
    private var bulkQueue: [Pending] = []
    private var bulkBytes = 0
    private var worker: Task<Void, Never>?
    private var timer: Task<Void, Never>?
    private var epoch: UInt64 = 0
    private var restored = false
    private var closeToken: UUID?
    public static let chunkWindow = 32
    /// 大分块下在途 4 × 1 MiB = 4 MiB/文件，两个文件并发仍在接收队列字节上限内。
    public static let largeChunkWindow = 4
    public static let maximumConcurrentFiles = 2
    public static let maximumInFlightChunks = chunkWindow * maximumConcurrentFiles
    private static func window(_ manifest: TransferManifest) -> Int {
        manifest.chunkBytes == TransferManifest.chunkBytes ? chunkWindow : largeChunkWindow
    }
    /// 新建清单的分块大小：只有对端协商了大分块（必然也走主连接数据流）才用 1 MiB。
    public var manifestChunkBytes: Int {
        main.largeTransferChunksAvailable ? TransferManifest.largeChunkBytes : TransferManifest.chunkBytes
    }
    public static let maximumTrackedRequests = 1_024
    private static let reliableQueueLimit = 16
    private static let reliableByteLimit = 2 * 1024 * 1024
    private static let bulkQueueLimit = 128
    private static let bulkByteLimit = 12 * 1024 * 1024
    private static let dataStreamDecodeMaximum = max(BulkMessage.maximumPayloadBytes, TransferBulkMessage.maximumEncodedBytes)
    private static let backpressureTimeoutMs: UInt64 = 10_000
    private static let maximumDataStreams = 8
    private var lastProgressPublishMs: UInt64 = 0
    private let now: @MainActor () -> UInt64
    public convenience init(main: NativeMainNode, bulk: ClipboardBulkTransport, library: TransferLibrary, downloadsDirectory: URL = .downloadsDirectory) {
        self.init(main: main, bulk: bulk, library: library, downloadsDirectory: downloadsDirectory, now: { NativePairingClock.milliseconds })
    }
    init(main: any TransferMainLink, bulk: any TransferBulkLink, library: TransferLibrary, downloadsDirectory: URL = .downloadsDirectory, now: @escaping @MainActor () -> UInt64 = { NativePairingClock.milliseconds }) {
        self.main = main; self.bulk = bulk; self.library = library
        self.downloadsDirectory = downloadsDirectory
        self.now = now
        main.onTransfer = { [weak self] message in guard let self else { throw TransferError.closed }; try self.receive(message) }
        main.onDataStream = { [weak self] event in guard let self else { throw TransferError.closed }; try self.receive(event) }
        bulk.onTransfer = { [weak self] message in guard let self else { throw TransferError.closed }; try self.receive(message) }
        startMaintenanceIfNeeded()
    }

    // Once attached and restored, only active readers and downloads have deadlines.
    private var needsMaintenance: Bool {
        closeToken == nil || !restored || !readers.isEmpty || receiving != nil
    }

    private func startMaintenanceIfNeeded() {
        guard !isStopped, timer == nil, needsMaintenance else { return }
        timer = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
                guard let self, !self.isStopped else { return }
                if self.main.isActive, self.closeToken == nil {
                    self.closeToken = try? self.main.observeClose { [weak self] _ in self?.stop() }
                }
                if !self.needsMaintenance { self.timer = nil; return }
                if self.main.isActive, !self.hasQueuedWork { try? self.enqueue(.tick, cost: 1) }
            }
        }
    }
    public func setReceiveAllowed(_ allowed: Bool) throws {
        guard !isStopped else { throw TransferError.closed }
        receiveAllowed = allowed
        if !allowed { epoch += 1; try enqueue(.revoke, cost: 1) }
    }
    public func sendShelfParticipation(_ enabled: Bool) async throws {
        if !enabled { localShelf = false; shelfEpoch &+= 1; localShelfRevocations &+= 1 }
        try await submit(.shelfParticipation(enabled, remote: false, version: localShelfRevocations))
    }
    public func showSharedShelf(anchor: ShelfAnchor? = nil) async throws {
        let wireAnchor = main.sharedShelfSyncAvailable ? anchor : nil
        try await submit(.shelfAction(.shelfShow(wireAnchor), shelfEpoch))
    }
    public func hideSharedShelf() async throws {
        guard main.sharedShelfSyncAvailable else { return }
        try await submit(.shelfAction(.shelfHide, shelfEpoch))
    }
    public func offerSharedShelf(itemID: UUID, url: URL) async throws { try await submit(.shelfShare(itemID, url, shelfEpoch)) }
    public func consumeSharedShelf(itemID: UUID) async throws { try await submit(.shelfAction(.shelfConsumed(itemID), shelfEpoch)) }
    public func withdrawSharedShelf(itemID: UUID) async throws { try await submit(.shelfAction(.shelfWithdraw(itemID), shelfEpoch)) }
    public func share(_ urls: [URL], revealInDownloads: Bool = false,
                      rootLimit: Int = TransferSourceStore.defaultRootLimit,
                      admitted: @escaping @MainActor () -> Bool = { true },
                      beforeOffer: (@MainActor (UUID) async throws -> Void)? = nil) async throws {
        try await submit(.share(urls, revealInDownloads: revealInDownloads, rootLimit: rootLimit,
                                admitted: admitted, beforeOffer: beforeOffer))
    }
    public func announce(_ id: UUID) async throws { try await submit(.announce(id)) }
    public func announceClipboard(_ manifest: TransferManifest, admitted: @escaping @MainActor () -> Bool) async throws {
        try await submit(.announceClipboard(manifest, admitted))
    }
    public func setClipboardAvailability(_ allowed: Bool) async throws { try await submit(.clipboardAvailability(allowed)) }
    // MARK: Cross-screen file drag
    /// Source: tell the target a drag is arriving (names/sizes only, so its drag can start before the snapshot is ready).
    public func beginDrag(_ summary: FileDragSummary) async throws { try await submit(.dragBegin(summary)) }
    /// A queued drop may wait behind another drag on the same receive stream.
    public func predecessorBytes(forQueuedDrag id: UUID) -> UInt64? {
        guard let receiving, receiving.transfer != id,
              items.contains(where: { $0.id == id && $0.isDrag && $0.awaitingAutomaticDownload }),
              let active = items.first(where: { $0.id == receiving.transfer && $0.isDrag }) else { return nil }
        return active.progress?.receivedBytes
    }

    /// Source: offer the snapshot for a native drag or an already accepted drop.
    public func offerDrag(dragID: UUID, urls: [URL]) async throws { try await submit(.dragOffer(dragID, urls)) }
    public func endDrag(dragID: UUID, reason: FileDragEndReason) async throws { try await submit(.dragEnd(dragID, reason)) }
    /// Source: drop the snapshot and any reader of a finished/aborted drag.
    public func releaseDrag(dragID: UUID) async throws { try await submit(.dragRelease(dragID)) }
    /// Target: send the finished files to `directory` instead of Downloads. Call before `download`.
    public func setDragDestination(_ id: UUID, directory: URL) {
        guard let index = items.firstIndex(where: { $0.id == id && $0.isDrag }) else { return }
        items[index].destination = directory
    }
    public func removeSource(_ id: UUID) async throws { try await submit(.removeSource(id)) }
    public func removeReceived(_ id: UUID) async throws { try await submit(.removeReceived(id)) }
    public func download(_ id: UUID) async throws { try await submit(.start(id)) }
    func checkTimeouts() async throws { try await submit(.tick) }
    public func cancel(_ id: UUID) throws {
        if let index = items.firstIndex(where: { $0.id == id }) { items[index].revealInDownloads = false }
        if receiving?.transfer == id { epoch += 1 }
        try enqueue(.cancel(id), cost: 1)
    }
    /// An outbound task must never cancel a peer-originated download with the same ID.
    public func cancelOutgoing(_ id: UUID) async throws {
        try await submit(.cancel(id, outgoingOnly: true))
    }
    /// 文件正文走 main 数据流时，Bulk 只承载零星的 done/pull/cancel，传输中会因空闲 30s 被关闭；
    /// 这不是传输中断，不能作废接收代次或撤掉发送端读流，只让下一条 Bulk 消息重新建连。
    public func bulkClosed() throws {
        if !fileStreamsActive { epoch += 1 }
        try enqueue(.bulkClosed, cost: 1)
    }
    public func receive(_ message: TransferControlMessage) throws {
        // Preserve ordering with the immediately following InputLease request,
        // even if the file worker is busy preparing a different snapshot.
        if !isStopped {
            switch message {
            case let .dragBegin(summary):
                onDragBegin(summary)
                return
            case let .dragEnd(dragID, reason):
                // Don't leave a cancelled drag armed ahead of the next begin.
                onDragEnd(dragID, reason)
                return
            case let .withdraw(id, hash):
                // The receiver may be publishing files while the worker queues this withdrawal.
                if let index = items.firstIndex(where: { $0.id == id && $0.manifest.sha256 == hash }) {
                    items[index].revealInDownloads = false
                }
            default: break
            }
        }
        if case let .shelfParticipation(enabled) = message {
            if !enabled { remoteShelf = false; shelfEpoch &+= 1; remoteShelfRevocations &+= 1 }
            try enqueue(.shelfParticipation(enabled, remote: true, version: remoteShelfRevocations), cost: 10)
            return
        }
        if case let .clipboardAvailability(allowed) = message { peerAllowsClipboardFiles = allowed }
        let generation: Int? = if case .clipboardOffer = message { clipboardGeneration() } else { nil }
        try enqueue(.control(message, clipboardGeneration: generation), cost: message.encoded().count)
    }
    public func receive(_ message: TransferBulkMessage) throws { try enqueue(.bulk(message), cost: message.encoded().count) }
    /// Transport events are consumed synchronously so a readable stream never
    /// sits behind disk work. The decoded record then joins the bounded body
    /// lane with its stream ID, which keeps per-file ordering intact.
    private func receive(_ event: MainDataStreamEvent) throws {
        switch event {
        case let .opened(id, header):
            try bindDataStream(id: id, header: header)
        case let .readable(id):
            try readDataStream(id)
        case let .closed(id, reason):
            try enqueue(.streamClosed(id, reason.rawValue), cost: 1)
        }
    }
    public func stop() {
        guard !isStopped else { return }; isStopped = true; receiveAllowed = false; epoch += 1
        publishClaims(); onShelfEvent(.closed)
        timer?.cancel(); timer = nil; worker?.cancel()
        dragSignalWorker?.cancel()
        for pending in dragSignals { pending.completion?.resume(throwing: TransferError.closed) }
        dragSignals.removeAll()
        for pending in reliableQueue { pending.completion?.resume(throwing: TransferError.closed) }
        for pending in bulkQueue { pending.completion?.resume(throwing: TransferError.closed) }
        reliableQueue.removeAll(); bulkQueue.removeAll(); reliableBytes = 0; bulkBytes = 0
        closeAllDataStreams()
        if let closeToken { main.removeCloseObserver(closeToken); self.closeToken = nil }
    }
    public func close() async {
        stop(); await dragSignalWorker?.value; await worker?.value; worker = nil
        let active = Array(readers.values); readers.removeAll(); receiving = nil
        for reader in active { await reader.source.endRead(reader.token) }
        for id in outgoingDrag.keys { try? await library.dragSource.remove(id) }
        outgoingDrag.removeAll()
        for item in items where item.isDrag {
            try? await library.receiver.remove(item.id, binding: (main.peer, item.manifest.sha256), allowMaterialized: true)
        }
        await resetShelf()
    }
    private func closeAllDataStreams() {
        for id in dataStreams.keys { main.closeDataStream(id) }
        dataStreams.removeAll(); dataStreamByRequest.removeAll()
        readers = readers.mapValues { reader in
            var reader = reader; reader.stream = nil; return reader
        }
    }
    private var hasQueuedWork: Bool { !reliableQueue.isEmpty || !bulkQueue.isEmpty }
    private var clipboardSendAdmitted: Bool { peerAllowsClipboardFiles && (clipboardSendingAllowed?() ?? (clipboardGeneration() != nil)) }
    private var clipboardFilesAdmitted: Bool { peerAllowsClipboardFiles && clipboardGeneration() != nil }
    private func submit(_ work: Work) async throws {
        try Task.checkCancellation()
        try await withCheckedThrowingContinuation { continuation in
            do { try enqueue(work, cost: 128, completion: continuation) }
            catch { continuation.resume(throwing: error) }
        }
    }
    private func enqueue(_ work: Work, cost: Int, completion: CheckedContinuation<Void, any Error>? = nil) throws {
        guard !isStopped else { throw TransferError.closed }
        switch work {
        case .dragBegin, .dragEnd:
            guard dragSignals.count < Self.reliableQueueLimit else { throw TransferError.tooLarge }
            dragSignals.append(Pending(work: work, cost: cost, completion: completion))
            if dragSignalWorker == nil {
                dragSignalWorker = Task {
                    defer { self.dragSignalWorker = nil }
                    while !self.isStopped, !self.dragSignals.isEmpty {
                        let signal = self.dragSignals.removeFirst()
                        do {
                            try await self.perform(signal.work)
                            try self.live()
                            signal.completion?.resume()
                        } catch { signal.completion?.resume(throwing: error) }
                    }
                }
            }
            return
        default: break
        }
        if Self.isDataWork(work) {
            guard bulkQueue.count < Self.bulkQueueLimit, cost <= Self.bulkByteLimit - bulkBytes else { throw TransferError.tooLarge }
            bulkQueue.append(Pending(work: work, cost: cost, completion: completion)); bulkBytes += cost
        } else {
            guard reliableQueue.count < Self.reliableQueueLimit, cost <= Self.reliableByteLimit - reliableBytes else {
                stop()
                onError(Self.recovery(TransferError.tooLarge))
                throw TransferError.tooLarge
            }
            reliableQueue.append(Pending(work: work, cost: cost, completion: completion)); reliableBytes += cost
        }
        if worker == nil { worker = Task { await self.run() } }
    }
    /// Done/Cancel/Unavailable are bounded state transitions, not bulk bodies.
    /// Keeping them on the reliable lane releases a sender reader or retires a
    /// receive channel without waiting behind queued Pull/Chunk records.
    private static func isDataWork(_ work: Work) -> Bool {
        if case .dataStream = work { return true }
        guard case let .bulk(message) = work else { return false }
        switch message {
        case .pull, .chunk: return true
        case .done, .cancel, .unavailable: return false
        }
    }
    /// 文件正文走主连接 `.data` 流；协商了独立传输链路时改走 Bulk 连接，主连接只留控制/键鼠/音频。
    private var fileStreamsActive: Bool { main.dataStreamsAvailable && !main.transferLinkAvailable }
    private var opensDataStreams: Bool {
        main.isActive && fileStreamsActive && main.isMainInitiator
    }
    private func bindDataStream(id: UInt32, header: MainDataStreamHeader) throws {
        guard !isStopped, main.isActive, fileStreamsActive else { throw TransferError.closed }
        guard header.binding == main.transferBinding else { throw TransferError.bindingMismatch }
        guard dataStreams[id] == nil, dataStreamByRequest[header.requestID] == nil,
              dataStreams.count < Self.maximumDataStreams else { throw TransferError.inUse }
        let file = Int(header.fileIndex)
        let decoder = try ControlMessageDecoder(maximum: Self.dataStreamDecodeMaximum)
        switch header.role {
        case .send:
            // The peer is the sender; this side is receiving this file.
            guard let job = receiving, job.transfer == header.transferID,
                  job.files[file]?.request == header.requestID,
                  let index = items.firstIndex(where: { $0.id == job.transfer }),
                  items[index].manifest.sha256 == header.manifestHash else {
                throw TransferError.bindingMismatch
            }
            var updated = job
            updated.files[file]?.stream = id
            receiving = updated
        case .receive:
            // The peer is the receiver; this side serves this file.
            guard let manifest = authorizedOffer(header.transferID),
                  manifest.sha256 == header.manifestHash,
                  manifest.entries.indices.contains(file), manifest.entries[file].kind == .file else {
                throw TransferError.bindingMismatch
            }
            if var reader = readers[header.requestID] {
                guard reader.transfer == header.transferID, reader.file == file else { throw TransferError.bindingMismatch }
                reader.stream = id
                readers[header.requestID] = reader
            }
        }
        dataStreams[id] = DataStream(id: id, localRole: header.role == .send ? .receive : .send,
                                     transfer: header.transferID,
                                     manifestHash: header.manifestHash, file: file,
                                     request: header.requestID, decoder: decoder)
        dataStreamByRequest[header.requestID] = id
        try enqueue(.streamReady(id), cost: 1)
    }
    private func readDataStream(_ id: UInt32) throws {
        guard dataStreams[id] != nil else { return }
        do {
            while true {
                let bytes = try main.consumeDataStream(id, maximum: TCPFrame.maximumPayload)
                if bytes.isEmpty { break }
                // 原地修改字典里的解码器：拷出副本再写回会让缓冲区双引用，每次追加都整段复制（大分块下呈平方级开销）。
                guard let bodies = try dataStreams[id]?.decoder.append(bytes, now: NativePairingClock.milliseconds) else { break }
                for body in bodies {
                    try enqueue(.dataStream(try TransferBulkMessage.decode(body), id), cost: body.count)
                }
            }
        } catch {
            try? enqueue(.streamClosed(id, "stream-read"), cost: 1)
        }
    }
    private func openDataStream(transfer: UUID, manifestHash: Data, request: UUID,
                                file: Int, role: MainDataStreamRole) throws -> UInt32 {
        guard opensDataStreams, dataStreams.count < Self.maximumDataStreams,
              dataStreamByRequest[request] == nil else { throw TransferError.inUse }
        let header = try main.dataStreamHeader(transferID: transfer, manifestHash: manifestHash,
                                               requestID: request, fileIndex: UInt32(file), role: role)
        let id = try main.openDataStream(header)
        let decoder = try ControlMessageDecoder(maximum: Self.dataStreamDecodeMaximum)
        dataStreams[id] = DataStream(id: id, localRole: role, transfer: transfer, manifestHash: manifestHash,
                                     file: file, request: request, decoder: decoder)
        dataStreamByRequest[request] = id
        return id
    }
    /// 数据流是字节流：大分块消息按传输帧上限切片写入，切片遇到背压就等对端消费后续写，
    /// 不能丢弃已写出的半条消息。
    private func sendDataStream(_ message: TransferBulkMessage, on id: UInt32) async throws {
        let body = try message.encoded()
        guard body.count <= Self.dataStreamDecodeMaximum else { throw TransferError.tooLarge }
        let length = UInt32(body.count)
        let framed = Data([UInt8(length & 255), UInt8((length >> 8) & 255),
                           UInt8((length >> 16) & 255), UInt8(length >> 24)]) + body
        var offset = framed.startIndex
        var waitingSince: UInt64?
        while offset < framed.endIndex {
            let end = min(offset + TCPFrame.maximumPayload, framed.endIndex)
            do {
                try main.sendDataStream(framed.subdata(in: offset..<end), on: id)
                offset = end; waitingSince = nil
            } catch TCPMuxError.backpressure {
                let start = waitingSince ?? now()
                waitingSince = start
                guard now() - start < Self.backpressureTimeoutMs, !isStopped else { throw TCPMuxError.backpressure }
                try await Task.sleep(nanoseconds: 500_000)
            }
        }
    }
    private var nextAutomaticDownload: Int? {
        // A drop already accepted by another app waits behind the current receive,
        // but takes precedence over ordinary offers that have not started yet.
        items.firstIndex { $0.isDrag && $0.isOffered && $0.awaitingAutomaticDownload }
            ?? items.firstIndex { $0.isOffered && $0.awaitingAutomaticDownload }
    }
    private func run() async {
        defer {
            worker = nil
            startMaintenanceIfNeeded()
        }
        while !isStopped {
            let pending: Pending
            if !reliableQueue.isEmpty {
                pending = reliableQueue.removeFirst(); reliableBytes -= pending.cost
            } else if !bulkQueue.isEmpty {
                pending = bulkQueue.removeFirst(); bulkBytes -= pending.cost
            } else if receiveAllowed, receiving == nil, let index = nextAutomaticDownload {
                items[index].awaitingAutomaticDownload = false
                pending = Pending(work: .start(items[index].id), cost: 0, completion: nil)
            } else { break }
            do {
                try await perform(pending.work); try live()
                let isChunkProgress: Bool
                switch pending.work {
                case .bulk(.chunk), .dataStream(.chunk, _): isChunkProgress = true
                default: isChunkProgress = false
                }
                if isChunkProgress {
                    let currentMs = now()
                    if currentMs >= lastProgressPublishMs + 80 || receiving == nil {
                        lastProgressPublishMs = currentMs
                        publish()
                    }
                } else {
                    lastProgressPublishMs = now()
                    publish()
                }
                pending.completion?.resume()
            }
            catch let retry as InterruptedOpening {
                // Drain the old connection's close before opening a new one. The caller
                // still awaits the same start, including drag and clipboard consumers.
                do { try enqueue(.start(retry.id, retryOpening: false), cost: pending.cost, completion: pending.completion) }
                catch { pending.completion?.resume(throwing: error) }
            }
            catch is StaleGeneration {
                // 代际号被撤销/断链/停止推进过；推进方已排队自己的处理，过期结果直接丢弃，不能再暂停新一代任务。
                pending.completion?.resume(throwing: TransferError.paused)
                guard !isStopped else { break }
                publish()
            }
            catch {
                pending.completion?.resume(throwing: error)
                guard !isStopped else { break }
                if pending.completion == nil {
                    let reason = Self.recovery(error)
                    DFLog.warning("transfer", "work failed reason=\(Self.failureCode(error))")
                    onError(reason)
                    switch pending.work {
                    case .start, .control(.shelfOffer, _): break
                    default: await pauseDownloads(reason: reason)
                    }
                }
                // A malformed/unauthorized object request is a protocol fault;
                // isolate it to TransferConnection without tearing down main or input.
                if let error = error as? TransferError, [.bindingMismatch,.invalidChunk,.invalidManifest].contains(error) {
                    if case .control = pending.work { stop(); break }
                    if case .bulk = pending.work { stop(); break }
                }
                publish()
            }
            if shelfCache != nil, items.contains(where: { $0.shelfItem != nil && $0.failure != nil }) { await finishFailedShelfEntries() }
        }
    }
    private func finishFailedShelfEntries() async {
        for entry in items {
            guard entry.shelfItem != nil, let failure = entry.failure, !entry.active,
                  !reliableQueue.contains(where: { if case .start(entry.id, _) = $0.work { true } else { false } }) else { continue }
            await failShelfEntry(entry, reason: failure)
        }
    }
    private func failShelfEntry(_ entry: IncomingTransfer, reason: String) async {
        guard let item = entry.shelfItem else { return }
        if shelfActive { onShelfEvent(.failed(item, reason)) }
        try? await removeShelfEntry(entry)
        try? await control(.receipt(transferID: entry.id, manifestHash: entry.manifest.sha256, status: .failed))
    }
    private func perform(_ work: Work) async throws {
        switch work {
        case let .shelfParticipation(enabled, remote, version):
            if enabled, version != (remote ? remoteShelfRevocations : localShelfRevocations) { return }
            if remote { remoteShelf = enabled } else { localShelf = enabled }
            DFLog.info("shelf", "participation remote=\(remote) enabled=\(enabled)")
            if !enabled { await resetShelf() }
            if remote { onShelfEvent(.participation(enabled)) }
            else {
                do { try await control(.shelfParticipation(enabled)) }
                catch { localShelf = false; await resetShelf(); throw error }
            }
        case let .shelfShare(item, url, version):
            try requireShelf(version)
            guard shelfOffers[item] == nil, !items.contains(where: { $0.shelfItem == item }) else { throw TransferError.inUse }
            let cache = try await openShelf()
            try requireShelf(version)
            let manifest = try await cache.source.prepare([url], chunkBytes: manifestChunkBytes)
            do {
                try await sendShelf(.shelfOffer(item, manifest), version: version)
                shelfOffers[item] = manifest
                DFLog.info("shelf", "offered transfer=\(DFLog.tag(manifest.transferID.uuidString)) bytes=\(manifest.totalBytes)")
            } catch { try? await cache.source.remove(manifest.transferID); throw error }
        case let .shelfAction(message, version):
            switch message {
            case let .shelfConsumed(item):
                guard let entry = items.first(where: { $0.shelfItem == item }), entry.shelfProtection != nil else { throw TransferError.missingTransfer }
                try await sendShelf(message, version: version)
                try await removeShelfEntry(entry)
            case let .shelfWithdraw(item):
                guard shelfOffers[item] != nil else { return }
                try await removeShelfOffer(item)
                try await sendShelf(message, version: version)
            default: try await sendShelf(message, version: version)
            }
        case let .share(urls, revealInDownloads, rootLimit, admitted, beforeOffer):
            guard admitted() else { throw TransferError.closed }
            if ordinaryOutgoingCount >= 8 { _ = try await releaseDeliveredSources() }
            guard ordinaryOutgoingCount < 8 else { throw TransferError.announcementLimit }
            let manifest: TransferManifest
            do { manifest = try await library.source.prepare(urls, chunkBytes: manifestChunkBytes, rootLimit: rootLimit) }
            catch TransferError.tooLarge {
                guard try await releaseDeliveredSources() else { throw TransferError.tooLarge }
                manifest = try await library.source.prepare(urls, chunkBytes: manifestChunkBytes, rootLimit: rootLimit)
            }
            do {
                try live()
                try await beforeOffer?(manifest.transferID)
                try live()
                onOutgoing(try await library.source.list())
                try await sendOffer(manifest, revealInDownloads: revealInDownloads, admitted: admitted)
            } catch {
                if beforeOffer != nil {
                    try? await library.source.remove(manifest.transferID)
                    if !isStopped, let remaining = try? await library.source.list() { onOutgoing(remaining) }
                }
                throw error
            }
        case let .announce(id):
            guard let manifest = try await library.source.list().first(where: { $0.transferID == id }) else { throw TransferError.missingTransfer }
            try await sendOffer(manifest)
        case let .announceClipboard(manifest, admitted):
            guard admitted(), clipboardSendAdmitted else { return }
            if outgoingClipboard.count == TransferSourceStore.maximumJobs,
               let index = outgoingClipboard.firstIndex(where: { id in !readers.values.contains { $0.transfer == id } }) {
                let old = outgoingClipboard.remove(at: index)
                if let previous = outgoing.removeValue(forKey: old) {
                    try await control(.withdraw(transferID: old, manifestHash: previous.sha256))
                }
            }
            guard outgoingClipboard.count < TransferSourceStore.maximumJobs, admitted(), clipboardSendAdmitted else { return }
            let id = manifest.transferID
            outgoing[id] = manifest; outgoingClipboard.append(id)
            do {
                try await main.sendTransfer(.clipboardOffer(manifest)) {
                    !self.isStopped && self.clipboardSendAdmitted && admitted()
                }
            } catch {
                outgoing.removeValue(forKey: id); outgoingClipboard.removeAll { $0 == id }
                throw error
            }
        case let .clipboardAvailability(allowed):
            if !allowed { try await cancelClipboardReception() }
            try await control(.clipboardAvailability(allowed))
        case let .dragBegin(summary):
            guard main.isActive else { throw TransferError.closed }
            try await main.sendTransfer(.dragBegin(summary)) { !self.isStopped && self.dragSourceAdmitted(summary.dragID) }
        case let .dragOffer(dragID, urls):
            guard dragSourceAdmitted(dragID) else { return }
            let manifest = try await library.dragSource.prepare(urls, chunkBytes: manifestChunkBytes)
            guard !isStopped, dragSourceAdmitted(dragID) else { try? await library.dragSource.remove(manifest.transferID); return }
            outgoing[manifest.transferID] = manifest; outgoingDrag[manifest.transferID] = dragID
            do {
                try await main.sendTransfer(.dragOffer(dragID: dragID, manifest: manifest)) { !self.isStopped && self.dragSourceAdmitted(dragID) }
            } catch {
                outgoing.removeValue(forKey: manifest.transferID); outgoingDrag.removeValue(forKey: manifest.transferID)
                try? await library.dragSource.remove(manifest.transferID)
                throw error
            }
        case let .dragEnd(dragID, reason):
            guard main.isActive else { return }
            try await main.sendTransfer(.dragEnd(dragID: dragID, reason: reason)) { !self.isStopped }
        case let .dragRelease(dragID):
            for (transfer, owner) in outgoingDrag where owner == dragID {
                await releaseReaders(transfer)
                outgoing.removeValue(forKey: transfer); outgoingDrag.removeValue(forKey: transfer)
                try? await library.dragSource.remove(transfer)
            }
        case let .removeSource(id):
            if let manifest = outgoing.removeValue(forKey: id) {
                await releaseReaders(id); try await control(.withdraw(transferID: id, manifestHash: manifest.sha256))
            }
            try await library.source.remove(id); try live(); onOutgoing(try await library.source.list())
            outgoingStatus.removeValue(forKey: id); onOutgoingStatus(outgoingStatus)
        case let .removeReceived(id):
            guard let item = items.first(where: { $0.id == id && $0.shelfItem == nil }) else { return }
            if receiving?.transfer == id { try await cancelReceiving(reason: "已取消") }
            do { try await library.receiver.remove(id, binding: (main.peer, item.manifest.sha256), allowMaterialized: true) }
            catch TransferError.missingTransfer { }
            try live(); items.removeAll { $0.id == id }
            if item.isOffered, item.progress?.phase != .verified {
                try await control(.receipt(transferID: id, manifestHash: item.manifest.sha256, status: .cancelled))
            }
        case let .control(message, generation): try await controlReceived(message, clipboardGeneration: generation)
        case let .bulk(message): try await bulkReceived(message)
        case let .dataStream(message, id): try await dataStreamReceived(message, on: id)
        case let .streamReady(id): try await streamReady(id)
        case let .streamClosed(id, reason): try await streamClosed(id, reason: reason)
        case let .start(id, retryOpening):
            let generation = epoch
            do { try await beginDownload(id) }
            catch is StaleGeneration {
                if let index = items.firstIndex(where: { $0.id == id && $0.shelfItem != nil }), !items[index].active {
                    items[index].failure = Self.bulkInterrupted
                    if main.transferLinkAvailable && shelfActive && receiveAllowed { try enqueue(.start(id), cost: 0) }
                }
                throw StaleGeneration()
            }
            catch {
                // A failed first handshake has no receiving job for .bulkClosed to
                // resume yet. Retry only that closure, once, with no intervening work.
                if retryOpening, error as? BulkProtocolError == .closed, generation != epoch,
                   !isStopped, main.isActive, main.transferLinkAvailable, receiveAllowed, receiving == nil,
                   reliableQueue.count == 1, case .bulkClosed = reliableQueue[0].work {
                    throw InterruptedOpening(id: id)
                }
                if receiving?.transfer == id { try await cancelReceiving(reason: Self.recovery(error)) }
                try await recordDownloadFailure(id, error: error)
                throw error
            }
        case let .cancel(id, outgoingOnly):
            if outgoingOnly {
                // Recheck after earlier queued receipts, before withdrawing the offer.
                guard !outgoingClipboard.contains(id), outgoingDrag[id] == nil,
                      let status = outgoingStatus[id] else { return }
                switch status {
                case .awaitingReceipt, .transferring, .receipt(.accepted): break
                default: return
                }
            }
            if !outgoingOnly, receiving?.transfer == id { try await cancelReceiving(reason: "已暂停，可继续下载") }
            else if !outgoingOnly, let index = items.firstIndex(where: { $0.id == id && $0.isDrag }) {
                items[index].awaitingAutomaticDownload = false
                items[index].failure = "已取消"
            } else if let manifest = outgoing.removeValue(forKey: id) {
                await releaseReaders(id); try await control(.withdraw(transferID: id, manifestHash: manifest.sha256))
                if outgoingClipboard.contains(id) { outgoingClipboard.removeAll { $0 == id } }
                else { updateOutgoingStatus(.receipt(.cancelled), for: id) }
            }
        case .revoke:
            for index in items.indices {
                items[index].revealInDownloads = false
                if items[index].isDrag && items[index].awaitingAutomaticDownload { items[index].failure = "本机已关闭文件接收" }
                items[index].awaitingAutomaticDownload = false
            }
            try await cancelReceiving(reason: "本机已关闭文件接收")
            for index in items.indices where items[index].shelfItem != nil && items[index].shelfProtection == nil {
                items[index].failure = "本机已关闭文件接收"
            }
        case .bulkClosed:
            // 数据流的文件块与 Bulk 消息共用这条正文队列；只丢弃 Bulk 自己的消息，数据流照常处理。
            let (lost, kept) = bulkQueue.reduce(into: ([Pending](), [Pending]())) { split, pending in
                if case .bulk = pending.work { split.0.append(pending) } else { split.1.append(pending) }
            }
            for pending in lost { pending.completion?.resume(throwing: TransferError.closed) }
            bulkQueue = kept; bulkBytes = kept.reduce(0) { $0 + $1.cost }
            if !fileStreamsActive {
                let interrupted = receiving?.transfer
                if let interrupted, let dragID = items.first(where: { $0.id == interrupted })?.dragID {
                    DFLog.fileDrag(.target, dragID, "bulk-closed",
                                   "retry=\(main.transferLinkAvailable && receiveAllowed)", warning: true)
                }
                await pauseDownloads(reason: Self.bulkInterrupted)
                // 独立链路上正文随连接断开而中断：按已落盘的进度自动续传一次，重连失败由 Bulk 的尝试次数上限兜住。
                if main.transferLinkAvailable, receiveAllowed, let interrupted { try? enqueue(.start(interrupted), cost: 0) }
            }
        case .tick:
            if !restored {
                let saved = try await library.receiver.list()
                for status in saved where status.source == main.peer {
                    let manifest = try await library.receiver.manifest(status.transferID)
                    try live()
                    if let index = items.firstIndex(where: { $0.id == status.transferID }) {
                        if items[index].manifest == manifest, items[index].progress == nil { items[index].progress = status }
                    } else { items.append(IncomingTransfer(manifest: manifest, progress: status)) }
                }
                let source = try await library.source.list(); try live(); onOutgoing(source); restored = true
            }
            let time = now()
            for (id, reader) in readers where time - reader.lastActivity >= 10_000 {
                await releaseReader(id)
            }
            if let receiving, receiving.timedOut(at: time) {
                if let dragID = items.first(where: { $0.id == receiving.transfer })?.dragID {
                    DFLog.fileDrag(.target, dragID, "download-timeout", warning: true)
                }
                try await cancelReceiving(reason: "下载超时，已保存进度，可继续")
            }
        }
    }
    private var ordinaryOutgoingCount: Int { outgoing.count - outgoingClipboard.count - outgoingDrag.count }
    private func sendOffer(_ manifest: TransferManifest, revealInDownloads: Bool = false,
                           admitted: @MainActor () -> Bool = { true }) async throws {
        let id = manifest.transferID
        guard outgoing[id] != nil || ordinaryOutgoingCount < 8 else { throw TransferError.announcementLimit }
        try live()
        outgoing[id] = manifest
        updateOutgoingStatus(.awaitingReceipt, for: id)
        do { try await control(revealInDownloads ? .revealOffer(manifest) : .offer(manifest), admitted: admitted) }
        catch {
            outgoing.removeValue(forKey: id)
            outgoingStatus.removeValue(forKey: id); onOutgoingStatus(outgoingStatus)
            throw error
        }
    }
    private func updateOutgoingStatus(_ status: OutgoingTransferState, for id: UUID) {
        guard !outgoingClipboard.contains(id), outgoingDrag[id] == nil, outgoingStatus[id] != status else { return }
        DFLog.info("transfer", "outgoing transfer=\(DFLog.tag(id.uuidString)) status=\(status)")
        outgoingStatus[id] = status; onOutgoingStatus(outgoingStatus)
    }
    private func controlReceived(_ message: TransferControlMessage, clipboardGeneration generation: Int?) async throws {
        switch message {
        case .shelfParticipation: break
        case let .shelfShow(anchor): if shelfActive { onShelfEvent(.show(anchor)) }
        case .shelfHide: if shelfActive { onShelfEvent(.hide) }
        case let .shelfOffer(item, manifest):
            DFLog.info("shelf", "incoming transfer=\(DFLog.tag(manifest.transferID.uuidString))")
            let version = shelfEpoch
            guard shelfActive, receiveAllowed,
                  shelfOffers[item] == nil, !items.contains(where: { $0.id == manifest.transferID || $0.shelfItem == item }),
                  items.lazy.filter({ $0.shelfItem != nil }).count < TransferSourceStore.maximumJobs,
                  manifest.totalBytes + items.lazy.filter({ $0.shelfItem != nil }).reduce(0, { $0 + $1.manifest.totalBytes }) <= library.quotaBytes else {
                try await control(.receipt(transferID: manifest.transferID, manifestHash: manifest.sha256, status: .denied)); return
            }
            do { _ = try await openShelf(); try requireShelf(version) }
            catch {
                if shelfActive { onShelfEvent(.failed(item, Self.recovery(error))) }
                try await control(.receipt(transferID: manifest.transferID, manifestHash: manifest.sha256, status: .failed)); return
            }
            var entry = IncomingTransfer(manifest: manifest, isOffered: true, shelfItem: item)
            entry.awaitingAutomaticDownload = true; items.append(entry)
            onShelfEvent(.offered(item, manifest))
            try await control(.receipt(transferID: manifest.transferID, manifestHash: manifest.sha256, status: .accepted))
        case let .shelfConsumed(item):
            guard shelfActive, shelfOffers[item] != nil else { return }
            try await removeShelfOffer(item)
            if shelfActive { onShelfEvent(.consumed(item)) }
        case let .shelfWithdraw(item):
            guard shelfActive, let entry = items.first(where: { $0.shelfItem == item }) else { return }
            try await removeShelfEntry(entry)
            if shelfActive { onShelfEvent(.withdrawn(item)) }
        case let .offer(manifest), let .revealOffer(manifest), let .clipboardOffer(manifest):
            let fromClipboard = if case .clipboardOffer = message { true } else { false }
            let reveal = if case .revealOffer = message { true } else { false }
            let id = manifest.transferID
            let index = items.firstIndex(where: { $0.id == id })
            if let index, items[index].shelfItem != nil || items[index].isDrag { return }
            if let index, items[index].manifest != manifest { throw TransferError.bindingMismatch }
            let status: TransferWireStatus
            if !receiveAllowed || (fromClipboard && (generation == nil || !clipboardFilesAdmitted)) { status = .denied }
            else if index.map({ items[$0].isOffered || items[$0].progress?.phase == .verified }) != true,
                    items.filter({ $0.isClipboard == fromClipboard && $0.isOffered && $0.progress?.phase != .verified }).count >= 8 { status = .unavailable }
            else {
                if let index {
                    if items[index].isOffered, items[index].isClipboard != fromClipboard { throw TransferError.bindingMismatch }
                    items[index].isOffered = true; items[index].failure = nil
                    items[index].isClipboard = fromClipboard
                    let completed = fromClipboard ? items[index].progress?.phase == .verified : items[index].progress?.savedToDownloads == true
                    status = completed ? .complete : .accepted
                    if receiving?.transfer != id { items[index].revealInDownloads = reveal && !completed }
                } else {
                    items.append(IncomingTransfer(manifest: manifest, isOffered: true, isClipboard: fromClipboard,
                                                  revealInDownloads: reveal))
                    status = .accepted
                }
            }
            DFLog.info("transfer", "incoming transfer=\(DFLog.tag(id.uuidString)) clipboard=\(fromClipboard) status=\(status)")
            try await control(.receipt(transferID: id, manifestHash: manifest.sha256, status: status))
            if !fromClipboard, status == .accepted, receiving?.transfer != id, let index = items.firstIndex(where: { $0.id == id }) {
                items[index].awaitingAutomaticDownload = true
            }
            if fromClipboard, peerAllowsClipboardFiles, [.accepted, .complete].contains(status), let generation, clipboardGeneration() == generation,
               let item = items.first(where: { $0.id == id }) { onClipboardOffer(item, generation) }
        case let .clipboardAvailability(allowed):
            if !allowed { try await cancelClipboardReception() }
        case let .dragBegin(summary):
            onDragBegin(summary)
        case let .dragOffer(dragID, manifest):
            let id = manifest.transferID
            guard items.first(where: { $0.id == id }) == nil else { throw TransferError.bindingMismatch }
            let status: TransferWireStatus = receiveAllowed && dragAdmitted(dragID, manifest) ? .accepted : .denied
            DFLog.fileDrag(.target, dragID, "manifest",
                           "transfer=\(DFLog.tag(id.uuidString)) reception=\(receiveAllowed) status=\(status)", warning: status != .accepted)
            if status == .accepted {
                var item = IncomingTransfer(manifest: manifest, isOffered: true)
                item.dragID = dragID
                items.append(item)
                // Cancellation during the receipt must be able to release this
                // item. The actual pull stays queued behind the receipt.
                onDragOffer(dragID, id)
            }
            try await control(.receipt(transferID: id, manifestHash: manifest.sha256, status: status))
        case let .dragEnd(dragID, reason):
            onDragEnd(dragID, reason)
        case let .receipt(id, hash, status):
            if let offer = shelfOffers.first(where: { $0.value.transferID == id }) {
                guard offer.value.sha256 == hash else { return }
                DFLog.info("shelf", "receipt transfer=\(DFLog.tag(id.uuidString)) status=\(status)")
                if [.denied, .unavailable, .cancelled, .failed].contains(status) {
                    try await removeShelfOffer(offer.key)
                    if shelfActive { onShelfEvent(.failed(offer.key, "对端未能接收暂存文件，请重新放入。")) }
                }
                return
            }
            guard let manifest = outgoing[id] else { return }
            if let dragID = outgoingDrag[id] {
                DFLog.fileDrag(.source, dragID, "receipt",
                               "transfer=\(DFLog.tag(id.uuidString)) status=\(status) matches=\(manifest.sha256 == hash)",
                               warning: manifest.sha256 != hash || (status != .accepted && status != .complete))
            }
            guard manifest.sha256 == hash else { throw TransferError.bindingMismatch }
            if [.denied, .unavailable, .cancelled].contains(status) || (status == .failed && outgoingDrag[id] != nil) {
                outgoing.removeValue(forKey: id)
                if outgoingClipboard.contains(id) {
                    await releaseReaders(id); outgoingClipboard.removeAll { $0 == id }; return
                }
                if let dragID = outgoingDrag[id] {
                    await releaseReaders(id); outgoingDrag.removeValue(forKey: id)
                    try? await library.dragSource.remove(id)
                    onDragRejected(dragID); return
                }
                await releaseReaders(id)
            }
            if let dragID = outgoingDrag[id] {
                if status == .complete { onDragReceived(dragID) }
                return
            }
            updateOutgoingStatus(.receipt(status), for: id)
        case let .withdraw(id, hash):
            guard let index = items.firstIndex(where: { $0.id == id }) else { return }
            guard items[index].shelfItem == nil else { return }
            guard items[index].manifest.sha256 == hash else { throw TransferError.bindingMismatch }
            guard items[index].isOffered else { return }
            items[index].revealInDownloads = false
            if receiving?.transfer == id { try await cancelReceiving(reason: "发送方取消了任务") }
            if let progress = items[index].progress {
                items[index].isOffered = false
                items[index].failure = progress.phase == .verified ? nil : "发送方已撤回，请让对方重发后继续下载。"
            } else { items.remove(at: index) }
        }
    }
    /// 新发送放不下时释放：本连接对方已确认收完的快照（仍占配额与任务名额），以及不属于任何连接的快照（重启前的发送记录）。
    private func releaseDeliveredSources() async throws -> Bool {
        let delivered = outgoing.keys.filter { outgoingStatus[$0] == .receipt(.complete) && !outgoingClipboard.contains($0) && outgoingDrag[$0] == nil }
        let orphaned = try await library.unclaimedSources()
        for id in Set(delivered).union(orphaned) { try await perform(.removeSource(id)) }
        return !delivered.isEmpty || !orphaned.isEmpty
    }
    private static func failureCode(_ error: any Error) -> String {
        guard let transfer = error as? TransferError else { return String(describing: type(of: error)) }
        if case .nameConflict = transfer { return "nameConflict" }
        return String(describing: transfer)
    }

    private func recordDownloadFailure(_ id: UUID, error: any Error) async throws {
        DFLog.warning("transfer", "download failed transfer=\(DFLog.tag(id.uuidString)) reason=\(Self.failureCode(error))")
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        if let dragID = items[index].dragID {
            DFLog.fileDrag(.target, dragID, "download-failed",
                           "reason=\(Self.failureCode(error)) code=\((error as NSError).code)", warning: true)
        }
        items[index].failure = Self.recovery(error)
        if items[index].isOffered, Self.isCapacityFailure(error) {
            try await control(.receipt(transferID: id, manifestHash: items[index].manifest.sha256, status: .failed))
        }
    }
    private func beginDownload(_ id: UUID) async throws {
        try live(); guard receiveAllowed, let index = items.firstIndex(where: { $0.id == id && $0.isOffered }) else { throw TransferError.inUse }
        if let dragID = items[index].dragID {
            guard items[index].destination != nil, dragAdmitted(dragID, items[index].manifest) else { throw TransferError.paused }
            if let receiving {
                if receiving.transfer != id {
                    if !items[index].awaitingAutomaticDownload {
                        let blocker = items.first(where: { $0.id == receiving.transfer })?.dragID
                        DFLog.fileDrag(.target, dragID, "download-queued", "behind=\(blocker.map { DFLog.tag($0.uuidString) } ?? "other")")
                    }
                    items[index].awaitingAutomaticDownload = true
                }
                return
            }
            DFLog.fileDrag(.target, dragID, "download-start", "streams=\(fileStreamsActive) link=\(main.transferLinkAvailable)")
        }
        guard receiving == nil else { throw TransferError.inUse }
        guard !items[index].isClipboard || clipboardFilesAdmitted else { throw TransferError.paused }
        let generation = epoch, manifest = items[index].manifest
        let shelfVersion = shelfEpoch
        let fromClipboard = items[index].isClipboard
        DFLog.info("transfer", "download transfer=\(DFLog.tag(id.uuidString)) bytes=\(manifest.totalBytes) "
            + "shelf=\(items[index].shelfItem != nil) clipboard=\(fromClipboard)")
        items[index].awaitingAutomaticDownload = false
        let receiver = try receiveStore(for: id)
        let progress = try await receiver.admit(manifest, source: main.peer)
        try receiveLive(generation)
        guard !fromClipboard || clipboardFilesAdmitted else { throw TransferError.paused }
        items[index].progress = progress; items[index].failure = nil
        if progress.phase == .verified {
            try await finishDownload(index, generation: generation); return
        }
        let restored = try await receiver.retry(transferID: id, source: main.peer, manifestHash: manifest.sha256)
        try receiveLive(generation); items[index].progress = restored
        try await bulk.ensureActive(); try receiveLive(generation)
        guard !fromClipboard || clipboardFilesAdmitted else { throw TransferError.paused }
        if let dragID = items[index].dragID, !dragAdmitted(dragID, manifest) { throw TransferError.paused }
        if items[index].shelfItem != nil { try requireShelf(shelfVersion) }
        receiving = Receiving(transfer: id, lastActivity: now())
        items[index].active = true
        try await pumpReceiving(generation: generation)
    }
    /// Fill at most two independent file channels. Every channel has a distinct
    /// request ID and therefore a distinct source reader on the sender; this is
    /// not one enlarged per-file window.
    private func pumpReceiving(generation: UInt64) async throws {
        try receiveLive(generation)
        try await retireCompletedFiles(generation: generation)
        for _ in 0..<Self.maximumConcurrentFiles {
            guard let job = receiving, job.files.count < Self.maximumConcurrentFiles else { break }
            guard try await startNextFile(generation: generation) else { break }
        }
        for file in receiving?.files.keys.sorted() ?? [] {
            try await refill(file: file, generation: generation)
        }
        try await finishIfComplete(generation: generation)
    }
    private func retireCompletedFiles(generation: UInt64) async throws {
        guard let current = receiving else { return }
        for file in current.files.keys.sorted() {
            guard let job = receiving, let channel = job.files[file], channel.inFlight.isEmpty else { continue }
            if try await hasMissing(job, file: file, start: channel.scan, generation: generation) { continue }
            if channel.scan > 0, try await hasMissing(job, file: file, start: 0, generation: generation) {
                guard var job = receiving, var balanced = job.files[file] else { return }
                balanced.scan = 0; job.files[file] = balanced; receiving = job
                continue
            }
            guard var job = receiving, let retired = job.files.removeValue(forKey: file) else { continue }
            receiving = job
            markUsed(retired.request)
            try await send(.done(requestID: retired.request))
            retireDataStream(retired.stream)
            closeRequestStream(retired.request)
            try receiveLive(generation)
        }
    }
    private func startNextFile(generation: UInt64) async throws -> Bool {
        guard let job = receiving, job.files.count < Self.maximumConcurrentFiles,
              let index = items.firstIndex(where: { $0.id == job.transfer }) else { return false }
        let manifest = items[index].manifest
        for file in job.nextFile..<manifest.entries.count {
            guard manifest.entries[file].kind == .file else { continue }
            try receiveLive(generation)
            let page = try await missingPage(job, manifest: manifest, file: file, start: 0, limit: 1, generation: generation)
            guard !page.isEmpty else { continue }
            guard var current = receiving, current.files.count < Self.maximumConcurrentFiles, current.files[file] == nil else { return false }
            current.nextFile = file + 1
            current.files[file] = ReceiveFile(file: file, request: UUID(), lastActivity: now())
            receiving = current
            return true
        }
        receiving?.nextFile = manifest.entries.count
        return false
    }
    private func refill(file: Int, generation: UInt64) async throws {
        guard let id = receiving?.transfer, let index = items.firstIndex(where: { $0.id == id }) else { return }
        let manifest = items[index].manifest, count = Self.chunkCount(manifest: manifest, file: file)
        guard count > 0 else { return }
        let window = Self.window(manifest)
        for _ in 0..<2 {
            guard let job = receiving, let channel = job.files[file],
                  channel.inFlight.count < window, job.inFlight < window * Self.maximumConcurrentFiles else { return }
            if channel.stream == nil, fileStreamsActive, !opensDataStreams, !channel.inFlight.isEmpty {
                // Wait for the main initiator's sender-opened stream before
                // filling the window. One priming Pull is already in flight.
                return
            }
            let start = channel.scan < count ? channel.scan : 0
            let page = try await missingPage(job, manifest: manifest, file: file, start: start, limit: window, generation: generation)
            if page.isEmpty {
                if start != 0 {
                    guard var job = receiving, var wrapped = job.files[file] else { return }
                    wrapped.scan = 0; job.files[file] = wrapped; receiving = job
                    continue
                }
                return
            }
            var nextScan = start
            for chunk in page {
                guard var job = receiving, var current = job.files[file], current.request == channel.request else { return }
                if current.inFlight.contains(chunk) { nextScan = chunk + 1; continue }
                guard current.inFlight.count < window, job.inFlight < window * Self.maximumConcurrentFiles else { break }
                current.inFlight.insert(chunk)
                let request = current.request
                job.files[file] = current; receiving = job
                try await sendPull(transferID: id, manifest: manifest, file: file, request: request,
                                   chunk: chunk, generation: generation)
                try receiveLive(generation)
                nextScan = chunk + 1
            }
            guard var job = receiving, var current = job.files[file], current.request == channel.request else { return }
            current.scan = nextScan
            if current.scan >= count { current.scan = 0 }
            job.files[file] = current; receiving = job
            if page.count < window { return }
        }
    }
    /// One file uses exactly one independently bound main stream. The main
    /// initiator opens the receiver-side stream; the non-initiator sends one
    /// priming Pull so the initiator can open the sender-side stream. If the
    /// peer never negotiated data streams, the old Bulk lane remains the
    /// fallback and keeps working unchanged.
    private func sendPull(transferID: UUID, manifest: TransferManifest, file: Int,
                          request: UUID, chunk: UInt64, generation: UInt64) async throws {
        _ = try receiveStore(for: transferID)
        let pull = TransferBulkMessage.pull(transferID: transferID, manifestHash: manifest.sha256,
                                            requestID: request, fileIndex: UInt32(file), chunkIndex: chunk)
        if let stream = receiving?.files[file]?.stream {
            try await sendDataStream(pull, on: stream)
        } else if opensDataStreams {
            let stream = try openDataStream(transfer: transferID, manifestHash: manifest.sha256,
                                            request: request, file: file, role: .receive)
            guard var job = receiving, job.files[file]?.request == request else {
                retireDataStream(stream); return
            }
            job.files[file]?.stream = stream
            receiving = job
            try await sendDataStream(pull, on: stream)
        } else {
            try await send(pull)
        }
        try receiveLive(generation)
    }
    private func finishIfComplete(generation: UInt64) async throws {
        guard let job = receiving, job.files.isEmpty,
              let index = items.firstIndex(where: { $0.id == job.transfer }) else { return }
        let progress = try await receiveStore(for: job.transfer).status(job.transfer)
        try receiveLive(generation)
        guard progress.phase == .verified else { throw TransferError.integrityFailure }
        items[index].progress = progress; items[index].active = false; receiving = nil
        try await finishDownload(index, generation: generation)
    }
    private func finishDownload(_ index: Int, generation: UInt64) async throws {
        let manifest = items[index].manifest
        if let item = items[index].shelfItem {
            let version = shelfEpoch
            do {
                try requireShelf(version)
                guard let shelfCache else { throw TransferError.paused }
                let result = try await shelfCache.receiver.materialize(transferID: manifest.transferID, source: main.peer, manifestHash: manifest.sha256)
                items[index].shelfProtection = result.protection
                try requireShelf(version)
                guard result.roots.count == 1, let root = result.roots.first else { throw TransferError.invalidManifest }
                onShelfEvent(.ready(item, root))
            } catch {
                DFLog.warning("shelf", "materialize failed transfer=\(DFLog.tag(manifest.transferID.uuidString)) reason=\(Self.failureCode(error))")
                await failShelfEntry(items[index], reason: Self.recovery(error))
                return
            }
        } else if items[index].isClipboard {
            await onVerifiedClipboardFiles(manifest)
            items[index].clipboardHistoryProcessed = true
        } else {
            let roots: [URL]
            do {
                let batch = try await library.receiver.saveDownloadBatch(transferID: manifest.transferID, source: main.peer,
                    manifestHash: manifest.sha256, directory: items[index].destination ?? downloadsDirectory)
                items[index].progress = batch.status
                roots = batch.newRoots
            } catch {
                DFLog.warning("transfer", "save failed transfer=\(DFLog.tag(manifest.transferID.uuidString)) reason=\(Self.failureCode(error))")
                if let dragID = items[index].dragID {
                    DFLog.fileDrag(.target, dragID, "staging-failed",
                                   "reason=\(Self.failureCode(error)) code=\((error as NSError).code)", warning: true)
                }
                items[index].failure = "未能保存到下载文件夹。请检查文件夹权限和可用空间后重试。"
                try await control(.receipt(transferID: manifest.transferID, manifestHash: manifest.sha256, status: .failed))
                return
            }
            try receiveLive(generation)
            if items[index].revealInDownloads {
                items[index].revealInDownloads = false
                if items[index].isOffered, !items[index].isDrag, items[index].destination == nil, !roots.isEmpty {
                    onRevealDownloads(roots)
                }
            }
        }
        DFLog.info("transfer", "download complete transfer=\(DFLog.tag(manifest.transferID.uuidString))")
        try await control(.receipt(transferID: manifest.transferID, manifestHash: manifest.sha256, status: .complete))
    }
    private func missingPage(_ job: Receiving, manifest: TransferManifest, file: Int, start: UInt64,
                             limit: Int, generation: UInt64) async throws -> [UInt64] {
        let count = Self.chunkCount(manifest: manifest, file: file)
        guard start < count else { return [] }
        let page = try await receiveStore(for: job.transfer).missingChunks(
            transferID: job.transfer, source: main.peer, manifestHash: manifest.sha256,
            fileIndex: file, startingAt: start, limit: limit
        )
        try receiveLive(generation)
        return page
    }
    private func hasMissing(_ job: Receiving, file: Int, start: UInt64, generation: UInt64) async throws -> Bool {
        guard let index = items.firstIndex(where: { $0.id == job.transfer }) else { throw TransferError.missingTransfer }
        let manifest = items[index].manifest
        return !(try await missingPage(job, manifest: manifest, file: file, start: start, limit: 1, generation: generation)).isEmpty
    }
    private static func chunkCount(manifest: TransferManifest, file: Int) -> UInt64 {
        manifest.chunkCount(fileIndex: file)
    }
    private func bulkReceived(_ message: TransferBulkMessage) async throws {
        switch message {
        case let .pull(id, hash, request, file, chunk):
            if opensDataStreams {
                // The receiver is the non-initiator, so the initiator opens the
                // sender-side stream when the priming Pull arrives. Subsequent
                // Pulls travel on that same stream.
                let stream: UInt32
                if let existing = readers[request]?.stream ?? dataStreamByRequest[request] {
                    stream = existing
                } else {
                    guard authorizedOffer(id)?.sha256 == hash else {
                        try await send(.unavailable(requestID: request)); return
                    }
                    do {
                        stream = try openDataStream(transfer: id, manifestHash: hash, request: request,
                                                    file: Int(file), role: .send)
                    } catch {
                        try await send(.unavailable(requestID: request)); return
                    }
                }
                try await servePull(transferID: id, manifestHash: hash, request: request,
                                    fileIndex: file, chunk: chunk) { [weak self] reply in
                    guard let self else { throw TransferError.closed }
                    try await self.sendDataStream(reply, on: stream)
                }
                return
            }
            try await servePull(transferID: id, manifestHash: hash, request: request,
                                fileIndex: file, chunk: chunk) { [weak self] reply in
                guard let self else { throw TransferError.closed }
                try await self.send(reply)
            }
        case let .chunk(request, chunk, bytes):
            try await applyChunk(request: request, chunk: chunk, bytes: bytes)
        case let .done(request), let .cancel(request):
            await releaseReader(request)
        case let .unavailable(request):
            closeRequestStream(request)
            guard let job = receiving, job.files.contains(where: { $0.value.request == request }) else { return }
            try await cancelReceiving(reason: "发送方文件不可用，请重新发送或重试")
        }
    }
    private func servePull(transferID: UUID, manifestHash: Data, request: UUID, fileIndex: UInt32,
                           chunk: UInt64, reply: (TransferBulkMessage) async throws -> Void) async throws {
        let shelf = shelfOffers.values.first { $0.transferID == transferID }
        let version = shelfEpoch
        guard let manifest = outgoing[transferID] ?? shelf, shelf == nil || shelfActive, manifest.sha256 == manifestHash else {
            try await reply(.unavailable(requestID: request)); return
        }
        let fromClipboard = outgoingClipboard.contains(transferID)
        let dragID = outgoingDrag[transferID]
        guard (!fromClipboard || clipboardSendAdmitted), dragID.map({ dragSourceAdmitted($0) }) ?? true else {
            try await reply(.unavailable(requestID: request)); await releaseReader(request); return
        }
        let source: TransferSourceStore
        if shelf != nil { guard let shelfCache else { throw TransferError.closed }; source = shelfCache.source }
        else if dragID != nil { source = library.dragSource }
        else { source = fromClipboard ? library.clipboardSource : library.source }
        let index = Int(fileIndex)
        do { _ = try manifest.chunkLength(fileIndex: index, chunkIndex: chunk) }
        catch { try await reply(.unavailable(requestID: request)); return }
        var reader: Sending
        if let active = readers[request] {
            guard active.transfer == transferID, active.file == index else {
                try await reply(.unavailable(requestID: request)); return
            }
            reader = active
        } else {
            if usedRequests.contains(request) { try await reply(.unavailable(requestID: request)); return }
            guard readers.count < 4 else { try await reply(.unavailable(requestID: request)); return }
            let token: UUID
            do { token = try await source.beginRead(transferID: transferID, manifestHash: manifestHash, fileIndex: index) }
            catch { try live(); try await reply(.unavailable(requestID: request)); return }
            guard !isStopped, shelf != nil ? shelfActive && version == shelfEpoch : outgoing[transferID]?.sha256 == manifestHash else {
                await source.endRead(token); throw TransferError.closed
            }
            markUsed(request)
            reader = Sending(transfer: transferID, file: index, token: token, source: source, lastActivity: now())
            reader.stream = dataStreamByRequest[request]
            readers[request] = reader
        }
        if reader.stream == nil, let stream = dataStreamByRequest[request] {
            reader.stream = stream
            readers[request] = reader
        }
        let bytes: Data
        do { bytes = try await reader.source.readChunk(reader.token, chunkIndex: chunk) }
        catch {
            do { try live(); try await reply(.unavailable(requestID: request)) }
            catch { await releaseReader(request); throw error }
            await releaseReader(request)
            return
        }
        try live(); reader.lastActivity = now(); readers[request] = reader
        if shelf != nil, !shelfActive || shelfEpoch != version { await releaseReader(request); try await reply(.unavailable(requestID: request)); return }
        guard (!fromClipboard || clipboardSendAdmitted), dragID.map({ dragSourceAdmitted($0) }) ?? true else {
            try await reply(.unavailable(requestID: request)); await releaseReader(request); return
        }
        try await reply(.chunk(requestID: request, chunkIndex: chunk, bytes: bytes))
        if shelf == nil, outgoingStatus[transferID] != .receipt(.complete) {
            updateOutgoingStatus(.transferring, for: transferID)
        }
    }
    private func applyChunk(request: UUID, chunk: UInt64, bytes: Data) async throws {
        // An unknown or retired request is a stale generation or an
        // already-durable duplicate. It must not write or close the main.
        guard receiveAllowed, let job = receiving,
              let file = job.files.first(where: { $0.value.request == request })?.key,
              let channel = job.files[file], channel.inFlight.contains(chunk) else { return }
        let generation = epoch
        guard let index = items.firstIndex(where: { $0.id == job.transfer }) else { throw TransferError.missingTransfer }
        if items[index].isClipboard, !clipboardFilesAdmitted { try await cancelClipboardReception(); return }
        let manifest = items[index].manifest
        let status: TransferReceiveStatus
        do {
            status = try await receiveStore(for: job.transfer).appendChunk(
                transferID: job.transfer, source: main.peer, manifestHash: manifest.sha256,
                fileIndex: file, chunkIndex: chunk, bytes: bytes
            )
        } catch {
            guard Self.isCapacityFailure(error) else { throw error }
            try await cancelReceiving(reason: Self.recovery(error))
            try await recordDownloadFailure(job.transfer, error: error)
            return
        }
        try receiveLive(generation)
        if let dragID = items[index].dragID, let previous = items[index].progress?.receivedBytes {
            if previous == 0, status.receivedBytes > 0 {
                DFLog.fileDrag(.target, dragID, "first-chunk-saved")
            } else if previous < status.totalBytes / 2, status.receivedBytes >= status.totalBytes / 2 {
                DFLog.fileDrag(.target, dragID, "download-halfway")
            }
        }
        items[index].progress = status
        guard var current = receiving, var updated = current.files[file], updated.request == request else { return }
        let time = now()
        updated.inFlight.remove(chunk); updated.lastActivity = time
        current.lastActivity = time
        current.files[file] = updated; receiving = current
        // Replenish only after appendChunk returned, which means payload
        // and receipt are durable. Resume still reads the same bitmap.
        try await pumpReceiving(generation: generation)
    }
    private func dataStreamReceived(_ message: TransferBulkMessage, on id: UInt32) async throws {
        guard let channel = dataStreams[id] else { return }
        switch message {
        case let .pull(transferID, hash, request, file, chunk):
            guard channel.localRole == .send, channel.transfer == transferID,
                  channel.manifestHash == hash, channel.file == Int(file),
                  channel.request == request else { throw TransferError.bindingMismatch }
            try await servePull(transferID: transferID, manifestHash: hash, request: request,
                                fileIndex: file, chunk: chunk) { [weak self] reply in
                guard let self else { throw TransferError.closed }
                try await self.sendDataStream(reply, on: id)
            }
        case let .chunk(request, chunk, bytes):
            guard channel.localRole == .receive, channel.request == request else {
                // A stale request on a live stream is ignored, not a main fault.
                return
            }
            try await applyChunk(request: request, chunk: chunk, bytes: bytes)
        case let .done(request), let .cancel(request):
            await releaseReader(request)
        case let .unavailable(request):
            closeRequestStream(request)
            guard let job = receiving, job.files.contains(where: { $0.value.request == request }) else { return }
            try await cancelReceiving(reason: "发送方文件不可用，请重新发送或重试")
        }
    }
    private func streamReady(_ id: UInt32) async throws {
        guard let channel = dataStreams[id] else { return }
        if channel.localRole == .receive {
            // The peer opened the sender-side stream; fill the receiver window
            // on that exact stream instead of the Bulk body lane.
            guard receiving?.files[channel.file]?.stream == id else { return }
            try await pumpReceiving(generation: epoch)
        }
    }
    private func streamClosed(_ id: UInt32, reason: String) async throws {
        guard let channel = dataStreams.removeValue(forKey: id) else { return }
        dataStreamByRequest.removeValue(forKey: channel.request)
        switch channel.localRole {
        case .receive:
            if receiving?.files[channel.file]?.stream == id {
                DFLog.warning("transfer", "receive stream \(id) closed reason=\(reason)")
                try await cancelReceiving(reason: Self.streamInterrupted)
            }
        case .send:
            await releaseReader(channel.request)
        }
    }
    private func retireDataStream(_ id: UInt32?) {
        guard let id, let channel = dataStreams.removeValue(forKey: id) else { return }
        dataStreamByRequest.removeValue(forKey: channel.request)
        main.closeDataStream(id)
    }
    private func closeRequestStream(_ request: UUID) {
        if let stream = dataStreamByRequest[request] { retireDataStream(stream) }
    }
    private func cancelReceiving(reason: String) async throws {
        guard let job = receiving else { return }
        DFLog.info("transfer", "download cancelled transfer=\(DFLog.tag(job.transfer.uuidString))")
        receiving = nil
        for channel in job.files.values {
            markUsed(channel.request)
            retireDataStream(channel.stream)
            closeRequestStream(channel.request)
        }
        if let index = items.firstIndex(where: { $0.id == job.transfer }) { items[index].active = false; items[index].failure = reason }
        guard bulk.isActive else { return }
        for channel in job.files.values { try? await send(.cancel(requestID: channel.request)) }
    }
    private func cancelClipboardReception() async throws {
        guard let job = receiving, items.contains(where: { $0.id == job.transfer && $0.isClipboard }) else { return }
        try await cancelReceiving(reason: "剪贴板同步已暂停")
    }
    private func pauseDownloads(reason: String) async {
        try? await cancelReceiving(reason: reason)
        for request in Array(readers.keys) { await releaseReader(request) }
    }
    private func releaseReaders(_ id: UUID) async {
        for request in readers.filter({ $0.value.transfer == id }).keys { await releaseReader(request) }
    }
    private func releaseReader(_ request: UUID) async {
        let reader = readers.removeValue(forKey: request)
        retireDataStream(reader?.stream); closeRequestStream(request)
        guard let reader else { return }
        await reader.source.endRead(reader.token)
        if outgoingStatus[reader.transfer] == .transferring,
           !readers.values.contains(where: { $0.transfer == reader.transfer }) {
            updateOutgoingStatus(.receipt(.accepted), for: reader.transfer)
        }
    }
    private func markUsed(_ request: UUID) {
        guard usedRequests.insert(request).inserted else { return }
        usedRequestOrder.append(request)
        if usedRequestOrder.count > Self.maximumTrackedRequests {
            usedRequests.remove(usedRequestOrder.removeFirst())
        }
    }
    private func authorizedOffer(_ id: UUID) -> TransferManifest? {
        outgoing[id] ?? (shelfActive ? shelfOffers.values.first(where: { $0.transferID == id }) : nil)
    }
    private func requireShelf(_ version: UInt64) throws {
        guard shelfActive, version == shelfEpoch else { throw TransferError.paused }
    }
    private func sendShelf(_ message: TransferControlMessage, version: UInt64) async throws {
        try requireShelf(version)
        try await main.sendTransfer(message) { self.shelfActive && self.shelfEpoch == version }
        try requireShelf(version)
    }
    private func openShelf() async throws -> PeerShelfCache {
        if let shelfCache { return shelfCache }
        let cache = try await library.openShelfCache()
        shelfCache = cache
        return cache
    }
    private func receiveStore(for id: UUID) throws -> TransferReceiveStore {
        guard shelfCache != nil, items.contains(where: { $0.id == id && $0.shelfItem != nil }) else { return library.receiver }
        guard shelfActive, let shelfCache else { throw TransferError.paused }
        return shelfCache.receiver
    }
    private func removeShelfEntry(_ entry: IncomingTransfer) async throws {
        if receiving?.transfer == entry.id { try await cancelReceiving(reason: "暂存已撤回") }
        items.removeAll { $0.id == entry.id }
        guard let receiver = shelfCache?.receiver else { return }
        if let token = entry.shelfProtection { try await receiver.releaseMaterialization(transferID: entry.id, protection: token) }
        do { try await receiver.remove(entry.id, binding: (main.peer, entry.manifest.sha256), allowMaterialized: true) }
        catch TransferError.missingTransfer { }
    }
    private func removeShelfOffer(_ item: UUID) async throws {
        guard let manifest = shelfOffers.removeValue(forKey: item) else { return }
        await releaseReaders(manifest.transferID)
        try await shelfCache?.source.remove(manifest.transferID)
    }
    private func resetShelf() async {
        if let id = receiving?.transfer, items.contains(where: { $0.id == id && $0.shelfItem != nil }) {
            try? await cancelReceiving(reason: "已退出共享暂存")
        }
        for manifest in shelfOffers.values { await releaseReaders(manifest.transferID) }
        shelfOffers.removeAll(); items.removeAll { $0.shelfItem != nil }
        await shelfCache?.close(); shelfCache = nil
    }
    private func control(_ message: TransferControlMessage, admitted: @MainActor () -> Bool = { true }) async throws {
        try live(); try await main.sendTransfer(message) { !self.isStopped && admitted() }; try live()
    }
    private func send(_ message: TransferBulkMessage) async throws {
        try live(); try await bulk.ensureActive(); try live()
        try await bulk.sendTransfer(message); try live()
    }
    private func live() throws { guard !isStopped, main.isActive else { throw TransferError.closed } }
    private struct StaleGeneration: Error {}
    private func receiveLive(_ generation: UInt64) throws {
        try live(); guard receiveAllowed else { throw TransferError.paused }
        guard generation == epoch else { throw StaleGeneration() }
    }
    private func publish() { guard !isStopped else { return }; onUpdate(items.filter { $0.shelfItem == nil && !$0.isDrag }) }
    private static func isDiskFull(_ error: any Error) -> Bool {
        if error as? TransferError == .insufficientDiskSpace { return true }
        let systemError = error as NSError
        return (systemError.domain == NSPOSIXErrorDomain && systemError.code == Int(ENOSPC))
            || (systemError.domain == NSCocoaErrorDomain && systemError.code == CocoaError.fileWriteOutOfSpace.rawValue)
    }
    private static func isCapacityFailure(_ error: any Error) -> Bool {
        let errorCode = error as? TransferError
        return errorCode == .receiveCacheFull || errorCode == .receiveQuotaExceeded || isDiskFull(error)
    }
    static let streamInterrupted = "文件流中断，已保存进度，可继续"
    static let bulkInterrupted = "传输中断，已保存进度，可继续下载"
    /// 连接仍在、只是子通道掉了：进度已落盘，直接再次 download 即可续传。
    public static func isResumableInterruption(_ reason: String) -> Bool {
        reason == streamInterrupted || reason == bulkInterrupted
    }
    public static func recovery(_ error: any Error) -> String {
        if isDiskFull(error) { return "磁盘可用空间不足。请释放空间后继续，已保存的传输进度会保留。" }
        if error as? ControlProtocolError == .unsupportedCapability { return "对方暂不可用文件传输。请确认对方的文件缓存可用后重新连接。" }
        switch error as? TransferError {
        case let .nameConflict(first, second): return "「\(first)」和「\(second)」的文件名冲突。请改名或分别发送。"
        case .receiveCacheFull: return "已保存的下载任务达到上限。请清理不再需要的任务后重试。"
        case .receiveQuotaExceeded: return "文件超出传输缓存的可用容量。请清理已下载的文件，或让对方拆分后重发。"
        case .announcementLimit: return "待对方处理的文件任务已达上限。请移除不再需要的任务后重试。"
        case .inUse: return "文件仍在使用中。请等待下载结束；如要清理缓存，请先从历史中移除该文件并复制其他内容。"
        case .integrityFailure: return "文件未通过校验。请重试，或让发送方重新发送。"
        case .paused: return "文件接收已暂停。请恢复同步或重新开启文件接收后重试。"
        case .tooLarge: return "文件过大或文件数量过多。请减少文件数量或分批发送。"
        default: return "文件操作未完成。请重试；仍失败时可反馈问题。"
        }
    }
}
