import DeskFuseCore
import Foundation

public struct IncomingTransfer: Sendable, Identifiable {
    public var id: UUID { manifest.transferID }
    public let manifest: TransferManifest
    public var progress: TransferReceiveStatus?
    public var active = false
    public var failure: String?
    public var title: String { manifest.entries.filter { !$0.path.contains("/") }.map(\.path).joined(separator: "、") }
}
/// One authorized main peer. Reliable transfer state and bulk file data have
/// separate bounded queues, so an Offer/Receipt/Withdraw never waits behind
/// queued chunks. At most two files are received at once, each with its own
/// request ID, source reader and four-chunk window. A slot is released only
/// after the receiver's payload and receipt record are durable. Disk changes
/// stay on one ordered worker; the channels only overlap network waits.
@MainActor
public final class TransferConnection {
    public var onUpdate: @MainActor ([IncomingTransfer]) -> Void = { _ in }
    public var onOutgoing: @MainActor ([TransferManifest]) -> Void = { _ in }
    public var onError: @MainActor (String) -> Void = { _ in }
    public private(set) var isStopped = false
    public private(set) var receiveAllowed = false
    public private(set) var items: [IncomingTransfer] = []
    private enum Work { case control(TransferControlMessage), bulk(TransferBulkMessage), share([URL]), announce(UUID), removeSource(UUID), removeReceived(UUID), start(UUID), cancel(UUID), revoke, bulkClosed, tick }
    private struct Pending { let work: Work; let cost: Int; let completion: CheckedContinuation<Void, any Error>? }
    private struct Sending {
        let transfer: UUID
        let file: Int
        let token: UUID
        var lastActivity: UInt64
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
    }
    private struct Receiving {
        let transfer: UUID
        var files: [Int: ReceiveFile] = [:]
        var lastActivity: UInt64
        var inFlight: Int { files.values.reduce(0) { $0 + $1.inFlight.count } }
    }
    private let main: NativeMainNode
    private let bulk: ClipboardBulkTransport
    private let library: TransferLibrary
    private var outgoing: [UUID: TransferManifest] = [:]
    private var readers: [UUID: Sending] = [:]
    /// Recent request IDs only. Eviction is safe: a replay still has to pass
    /// transfer/hash/file/chunk validation and the four-reader limit.
    private var usedRequests: Set<UUID> = []
    private var usedRequestOrder: [UUID] = []
    private var receiving: Receiving?
    private var reliableQueue: [Pending] = []
    private var reliableBytes = 0
    private var bulkQueue: [Pending] = []
    private var bulkBytes = 0
    private var worker: Task<Void, Never>?
    private var timer: Task<Void, Never>?
    private var epoch: UInt64 = 0
    private var restored = false
    private var closeToken: UUID?
    public static let chunkWindow = 4
    public static let maximumConcurrentFiles = 2
    public static let maximumInFlightChunks = chunkWindow * maximumConcurrentFiles
    public static let maximumTrackedRequests = 1_024
    private static let reliableQueueLimit = 16
    private static let reliableByteLimit = 2 * 1024 * 1024
    private static let bulkQueueLimit = 16
    private static let bulkByteLimit = 256 * 1024
    private static var now: UInt64 { NativePairingClock.milliseconds }
    public init(main: NativeMainNode, bulk: ClipboardBulkTransport, library: TransferLibrary) {
        self.main = main; self.bulk = bulk; self.library = library
        main.onTransfer = { [weak self] message in guard let self else { throw TransferError.closed }; try self.receive(message) }
        bulk.onTransfer = { [weak self] message in guard let self else { throw TransferError.closed }; try self.receive(message) }
        timer = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
                guard let self, !self.isStopped else { return }
                if self.main.isActive, self.closeToken == nil {
                    self.closeToken = try? self.main.observeClose { [weak self] _ in self?.stop() }
                }
                if self.main.isActive, !self.hasQueuedWork { try? self.enqueue(.tick, cost: 1) }
            }
        }
    }
    public func setReceiveAllowed(_ allowed: Bool) throws {
        guard !isStopped else { throw TransferError.closed }
        receiveAllowed = allowed
        if !allowed { epoch += 1; try enqueue(.revoke, cost: 1) }
    }
    public func share(_ urls: [URL]) async throws { try await submit(.share(urls)) }
    public func announce(_ id: UUID) async throws { try await submit(.announce(id)) }
    public func removeSource(_ id: UUID) async throws { try await submit(.removeSource(id)) }
    public func removeReceived(_ id: UUID) async throws { try await submit(.removeReceived(id)) }
    public func download(_ id: UUID) async throws { try await submit(.start(id)) }
    public func cancel(_ id: UUID) throws {
        if receiving?.transfer == id { epoch += 1 }
        try enqueue(.cancel(id), cost: 1)
    }
    public func bulkClosed() throws { epoch += 1; try enqueue(.bulkClosed, cost: 1) }
    public func receive(_ message: TransferControlMessage) throws { try enqueue(.control(message), cost: message.encoded().count) }
    public func receive(_ message: TransferBulkMessage) throws { try enqueue(.bulk(message), cost: message.encoded().count) }
    public func stop() {
        guard !isStopped else { return }; isStopped = true; receiveAllowed = false; epoch += 1
        timer?.cancel(); timer = nil; worker?.cancel()
        for pending in reliableQueue { pending.completion?.resume(throwing: TransferError.closed) }
        for pending in bulkQueue { pending.completion?.resume(throwing: TransferError.closed) }
        reliableQueue.removeAll(); bulkQueue.removeAll(); reliableBytes = 0; bulkBytes = 0
        if let closeToken { main.removeCloseObserver(closeToken); self.closeToken = nil }
    }
    public func close() async {
        stop(); await worker?.value; worker = nil
        let active = readers.values.map(\.token); readers.removeAll(); receiving = nil
        for token in active { await library.source.endRead(token) }
    }
    private var hasQueuedWork: Bool { !reliableQueue.isEmpty || !bulkQueue.isEmpty }
    private func submit(_ work: Work) async throws {
        try Task.checkCancellation()
        try await withCheckedThrowingContinuation { continuation in
            do { try enqueue(work, cost: 128, completion: continuation) }
            catch { continuation.resume(throwing: error) }
        }
    }
    private func enqueue(_ work: Work, cost: Int, completion: CheckedContinuation<Void, any Error>? = nil) throws {
        guard !isStopped else { throw TransferError.closed }
        if Self.isDataWork(work) {
            guard bulkQueue.count < Self.bulkQueueLimit, cost <= Self.bulkByteLimit - bulkBytes else { throw TransferError.tooLarge }
            bulkQueue.append(Pending(work: work, cost: cost, completion: completion)); bulkBytes += cost
        } else {
            guard reliableQueue.count < Self.reliableQueueLimit, cost <= Self.reliableByteLimit - reliableBytes else {
                stop(); main.close(reason: "file-queue-overflow"); throw TransferError.tooLarge
            }
            reliableQueue.append(Pending(work: work, cost: cost, completion: completion)); reliableBytes += cost
        }
        if worker == nil { worker = Task { await self.run() } }
    }
    /// Done/Cancel/Unavailable are bounded state transitions, not bulk bodies.
    /// Keeping them on the reliable lane releases a sender reader or retires a
    /// receive channel without waiting behind queued Pull/Chunk records.
    private static func isDataWork(_ work: Work) -> Bool {
        guard case let .bulk(message) = work else { return false }
        switch message {
        case .pull, .chunk: return true
        case .done, .cancel, .unavailable: return false
        }
    }
    private func run() async {
        defer { worker = nil }
        while !isStopped {
            let pending: Pending
            if !reliableQueue.isEmpty {
                pending = reliableQueue.removeFirst(); reliableBytes -= pending.cost
            } else if !bulkQueue.isEmpty {
                pending = bulkQueue.removeFirst(); bulkBytes -= pending.cost
            } else { break }
            do { try await perform(pending.work); try live(); publish(); pending.completion?.resume() }
            catch {
                pending.completion?.resume(throwing: error)
                guard !isStopped else { break }
                onError(Self.recovery(error))
                await pauseDownloads(reason: Self.recovery(error))
                // A malformed/unauthorized object request is a protocol fault;
                // ordinary disk/Bulk failures preserve the independent main.
                if let error = error as? TransferError, [.bindingMismatch,.invalidChunk,.invalidManifest].contains(error) {
                    if case .control = pending.work { main.close(reason: "file-protocol") }
                    if case .bulk = pending.work { main.close(reason: "file-protocol") }
                }
                publish()
            }
        }
    }
    private func perform(_ work: Work) async throws {
        switch work {
        case let .share(urls):
            guard outgoing.count < 8 else { throw TransferError.tooLarge }
            let manifest = try await library.source.prepare(urls)
            try live(); outgoing[manifest.transferID] = manifest
            try await control(.offer(manifest)); onOutgoing(try await library.source.list())
        case let .announce(id):
            guard let manifest = try await library.source.list().first(where: { $0.transferID == id }) else { throw TransferError.missingTransfer }
            try live(); outgoing[id] = manifest; try await control(.offer(manifest))
        case let .removeSource(id):
            if let manifest = outgoing.removeValue(forKey: id) {
                await releaseReaders(id); try await control(.withdraw(transferID: id, manifestHash: manifest.sha256))
            }
            try await library.source.remove(id); try live(); onOutgoing(try await library.source.list())
        case let .removeReceived(id):
            if receiving?.transfer == id { try await cancelReceiving(reason: "已取消") }
            try await library.receiver.remove(id, allowMaterialized: true)
            try live(); items.removeAll { $0.id == id }
        case let .control(message): try await controlReceived(message)
        case let .bulk(message): try await bulkReceived(message)
        case let .start(id): try await beginDownload(id)
        case let .cancel(id):
            if receiving?.transfer == id { try await cancelReceiving(reason: "已暂停，可继续下载") }
            else if let manifest = outgoing.removeValue(forKey: id) {
                await releaseReaders(id); try await control(.withdraw(transferID: id, manifestHash: manifest.sha256))
            }
        case .revoke: try await cancelReceiving(reason: "本机已关闭文件接收")
        case .bulkClosed:
            for pending in bulkQueue { pending.completion?.resume(throwing: TransferError.closed) }
            bulkQueue.removeAll(); bulkBytes = 0
            await pauseDownloads(reason: "传输中断，已保存进度，可继续下载")
        case .tick:
            if !restored {
                let saved = try await library.receiver.list()
                for status in saved where status.source == main.snapshot.peer {
                    let manifest = try await library.receiver.manifest(status.transferID)
                    try live()
                    if !items.contains(where: { $0.id == status.transferID }) { items.append(IncomingTransfer(manifest: manifest, progress: status)) }
                }
                let source = try await library.source.list(); try live(); onOutgoing(source); restored = true
            }
            for (id, reader) in readers where Self.now - reader.lastActivity >= 10_000 {
                readers.removeValue(forKey: id); await library.source.endRead(reader.token)
            }
            if let receiving, Self.now - receiving.lastActivity >= 10_000 { try await cancelReceiving(reason: "下载超时，已保存进度，可继续") }
        }
    }
    private func controlReceived(_ message: TransferControlMessage) async throws {
        switch message {
        case let .offer(manifest):
            if let item = items.first(where: { $0.id == manifest.transferID }) {
                guard item.manifest == manifest else { throw TransferError.bindingMismatch }
                try await control(.receipt(transferID: item.id, manifestHash: manifest.sha256, status: receiveAllowed ? .accepted : .denied)); return
            }
            guard receiveAllowed else { try await control(.receipt(transferID: manifest.transferID, manifestHash: manifest.sha256, status: .denied)); return }
            guard items.count < 8 else { throw TransferError.tooLarge }
            // Metadata alone is not download consent and does not reserve disk.
            items.append(IncomingTransfer(manifest: manifest))
            try await control(.receipt(transferID: manifest.transferID, manifestHash: manifest.sha256, status: .accepted))
        case let .receipt(id, hash, status):
            guard let manifest = outgoing[id], manifest.sha256 == hash else { throw TransferError.bindingMismatch }
            if status == .denied { onError("对端尚未允许接收文件，请开启后重新发送") }
        case let .withdraw(id, hash):
            guard let index = items.firstIndex(where: { $0.id == id }), items[index].manifest.sha256 == hash else { throw TransferError.bindingMismatch }
            if receiving?.transfer == id { try await cancelReceiving(reason: "发送方取消了任务") }
            items[index].failure = "发送方取消了任务"
        }
    }
    private func beginDownload(_ id: UUID) async throws {
        try live(); guard receiveAllowed, receiving == nil, let index = items.firstIndex(where: { $0.id == id }) else { throw TransferError.inUse }
        let generation = epoch, manifest = items[index].manifest
        let progress = try await library.receiver.admit(manifest, source: main.snapshot.peer)
        try receiveLive(generation)
        items[index].progress = progress; items[index].failure = nil
        if progress.phase == .verified { return }
        let restored = try await library.receiver.retry(transferID: id, source: main.snapshot.peer, manifestHash: manifest.sha256)
        try receiveLive(generation); items[index].progress = restored
        try await bulk.ensureActive(); try receiveLive(generation)
        receiving = Receiving(transfer: id, lastActivity: Self.now)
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
            try receiveLive(generation)
        }
    }
    private func startNextFile(generation: UInt64) async throws -> Bool {
        guard let job = receiving, job.files.count < Self.maximumConcurrentFiles,
              let index = items.firstIndex(where: { $0.id == job.transfer }) else { return false }
        let manifest = items[index].manifest
        for (file, entry) in manifest.entries.enumerated() where entry.kind == .file {
            try receiveLive(generation)
            guard receiving?.files[file] == nil else { continue }
            let page = try await missingPage(job, manifest: manifest, file: file, start: 0, limit: 1, generation: generation)
            guard !page.isEmpty else { continue }
            guard var current = receiving, current.files.count < Self.maximumConcurrentFiles, current.files[file] == nil else { return false }
            current.files[file] = ReceiveFile(file: file, request: UUID(), lastActivity: Self.now)
            receiving = current
            return true
        }
        return false
    }
    private func refill(file: Int, generation: UInt64) async throws {
        guard let id = receiving?.transfer, let index = items.firstIndex(where: { $0.id == id }) else { return }
        let manifest = items[index].manifest, count = Self.chunkCount(manifest: manifest, file: file)
        guard count > 0 else { return }
        for _ in 0..<2 {
            guard let job = receiving, let channel = job.files[file],
                  channel.inFlight.count < Self.chunkWindow, job.inFlight < Self.maximumInFlightChunks else { return }
            let start = channel.scan < count ? channel.scan : 0
            let page = try await missingPage(job, manifest: manifest, file: file, start: start, limit: Self.chunkWindow, generation: generation)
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
                guard current.inFlight.count < Self.chunkWindow, job.inFlight < Self.maximumInFlightChunks else { break }
                current.inFlight.insert(chunk); current.lastActivity = Self.now
                let request = current.request
                job.files[file] = current; receiving = job
                try await send(.pull(transferID: id, manifestHash: manifest.sha256, requestID: request,
                                     fileIndex: UInt32(file), chunkIndex: chunk))
                try receiveLive(generation)
                nextScan = chunk + 1
            }
            guard var job = receiving, var current = job.files[file], current.request == channel.request else { return }
            current.scan = nextScan
            if current.scan >= count { current.scan = 0 }
            job.files[file] = current; receiving = job
            if page.count < Self.chunkWindow { return }
        }
    }
    private func finishIfComplete(generation: UInt64) async throws {
        guard let job = receiving, job.files.isEmpty,
              let index = items.firstIndex(where: { $0.id == job.transfer }) else { return }
        let manifest = items[index].manifest
        let progress = try await library.receiver.status(job.transfer)
        try receiveLive(generation)
        guard progress.phase == .verified else { throw TransferError.integrityFailure }
        items[index].progress = progress; items[index].active = false; receiving = nil
        try await control(.receipt(transferID: job.transfer, manifestHash: manifest.sha256, status: .complete))
    }
    private func missingPage(_ job: Receiving, manifest: TransferManifest, file: Int, start: UInt64,
                             limit: Int, generation: UInt64) async throws -> [UInt64] {
        let count = Self.chunkCount(manifest: manifest, file: file)
        guard start < count else { return [] }
        let page = try await library.receiver.missingChunks(
            transferID: job.transfer, source: main.snapshot.peer, manifestHash: manifest.sha256,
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
        guard manifest.entries.indices.contains(file), manifest.entries[file].kind == .file else { return 0 }
        let size = manifest.entries[file].byteCount
        return size == 0 ? 1 : (size - 1) / UInt64(TransferManifest.chunkBytes) + 1
    }
    private func bulkReceived(_ message: TransferBulkMessage) async throws {
        switch message {
        case let .pull(id, hash, request, file, chunk):
            guard let manifest = outgoing[id], manifest.sha256 == hash else { try await send(.unavailable(requestID: request)); return }
            let index = Int(file)
            do { _ = try manifest.chunkLength(fileIndex: index, chunkIndex: chunk) }
            catch { try await send(.unavailable(requestID: request)); return }
            var reader: Sending
            if let active = readers[request] {
                guard active.transfer == id, active.file == index else { try await send(.unavailable(requestID: request)); return }
                reader = active
            } else {
                if usedRequests.contains(request) { try await send(.unavailable(requestID: request)); return }
                guard readers.count < 4 else { try await send(.unavailable(requestID: request)); return }
                let token: UUID
                do { token = try await library.source.beginRead(transferID: id, manifestHash: hash, fileIndex: index) }
                catch { try live(); try await send(.unavailable(requestID: request)); return }
                guard !isStopped, outgoing[id]?.sha256 == hash else { await library.source.endRead(token); throw TransferError.closed }
                markUsed(request)
                reader = Sending(transfer: id, file: index, token: token, lastActivity: Self.now)
                readers[request] = reader
            }
            let bytes: Data
            do { bytes = try await library.source.readChunk(reader.token, chunkIndex: chunk) }
            catch {
                readers.removeValue(forKey: request); await library.source.endRead(reader.token)
                try live(); try await send(.unavailable(requestID: request)); return
            }
            try live(); reader.lastActivity = Self.now; readers[request] = reader
            try await send(.chunk(requestID: request, chunkIndex: chunk, bytes: bytes))
        case let .chunk(request, chunk, bytes):
            // An unknown or retired request is a stale generation or an
            // already-durable duplicate. It must not write or close the main.
            guard receiveAllowed, let job = receiving,
                  let file = job.files.first(where: { $0.value.request == request })?.key,
                  let channel = job.files[file], channel.inFlight.contains(chunk) else { return }
            let generation = epoch
            guard let index = items.firstIndex(where: { $0.id == job.transfer }) else { throw TransferError.missingTransfer }
            let manifest = items[index].manifest
            let status = try await library.receiver.appendChunk(
                transferID: job.transfer, source: main.snapshot.peer, manifestHash: manifest.sha256,
                fileIndex: file, chunkIndex: chunk, bytes: bytes
            )
            try receiveLive(generation); items[index].progress = status
            guard var current = receiving, var updated = current.files[file], updated.request == request else { return }
            updated.inFlight.remove(chunk); updated.lastActivity = Self.now
            current.files[file] = updated; receiving = current
            // Replenish only after appendChunk returned, which means payload
            // and receipt are durable. Resume still reads the same bitmap.
            try await pumpReceiving(generation: generation)
        case let .done(request), let .cancel(request):
            if let reader = readers.removeValue(forKey: request) { await library.source.endRead(reader.token) }
        case let .unavailable(request):
            guard let job = receiving, job.files.contains(where: { $0.value.request == request }) else { return }
            try await cancelReceiving(reason: "发送方文件不可用，请重新发送或重试")
        }
    }
    private func cancelReceiving(reason: String) async throws {
        guard let job = receiving else { return }
        receiving = nil
        for channel in job.files.values { markUsed(channel.request) }
        if let index = items.firstIndex(where: { $0.id == job.transfer }) { items[index].active = false; items[index].failure = reason }
        guard bulk.isActive else { return }
        for channel in job.files.values { try? await send(.cancel(requestID: channel.request)) }
    }
    private func pauseDownloads(reason: String) async {
        try? await cancelReceiving(reason: reason)
        let tokens = readers.values.map(\.token); readers.removeAll()
        for token in tokens { await library.source.endRead(token) }
    }
    private func releaseReaders(_ id: UUID) async {
        let tokens = readers.filter { $0.value.transfer == id }.map { ($0.key,$0.value.token) }
        for (request, token) in tokens { readers.removeValue(forKey: request); await library.source.endRead(token) }
    }
    private func markUsed(_ request: UUID) {
        guard usedRequests.insert(request).inserted else { return }
        usedRequestOrder.append(request)
        if usedRequestOrder.count > Self.maximumTrackedRequests {
            usedRequests.remove(usedRequestOrder.removeFirst())
        }
    }
    private func control(_ message: TransferControlMessage) async throws {
        try live(); try await main.sendTransfer(message) { !self.isStopped }; try live()
    }
    private func send(_ message: TransferBulkMessage) async throws { try live(); try await bulk.sendTransfer(message); try live() }
    private func live() throws { guard !isStopped, main.isActive else { throw TransferError.closed } }
    private func receiveLive(_ generation: UInt64) throws { try live(); guard receiveAllowed, generation == epoch else { throw TransferError.paused } }
    private func publish() { guard !isStopped else { return }; onUpdate(items) }
    public static func recovery(_ error: any Error) -> String {
        if error as? TransferError == .insufficientDiskSpace { return "磁盘可用空间不足。请释放空间后继续，已保存的传输进度会保留。" }
        return String(String(describing: error).prefix(512))
    }
}
