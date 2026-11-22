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
/// One authorized main peer, one ordered business worker and at most one
/// incoming file job with a bounded pipelined chunk window. Bulk messages never
/// authorize unannounced snapshots. Disk changes stay on one ordered worker.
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
        var lastChunk: UInt64
        var lastActivity: UInt64
    }
    private struct Receiving {
        let transfer: UUID
        var request: UUID
        var file: Int
        var inFlight: Set<UInt64> = []
        var lastActivity: UInt64
    }
    private let main: NativeMainNode
    private let bulk: ClipboardBulkTransport
    private let library: TransferLibrary
    private var outgoing: [UUID: TransferManifest] = [:]
    private var readers: [UUID: Sending] = [:]
    private var usedRequests: Set<UUID> = []
    private var retiredRequests: Set<UUID> = []
    private var receiving: Receiving?
    private var queue: [Pending] = []
    private var queueBytes = 0
    private var worker: Task<Void, Never>?
    private var timer: Task<Void, Never>?
    private var epoch: UInt64 = 0
    private var restored = false
    private var closeToken: UUID?
    public static let chunkWindow = 4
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
                if self.main.isActive, self.queue.isEmpty { try? self.enqueue(.tick, cost: 1) }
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
        for pending in queue { pending.completion?.resume(throwing: TransferError.closed) }
        queue.removeAll(); queueBytes = 0
        if let closeToken { main.removeCloseObserver(closeToken); self.closeToken = nil }
    }
    public func close() async {
        stop(); await worker?.value; worker = nil
        let active = readers.values.map(\.token); readers.removeAll(); receiving = nil
        for token in active { await library.source.endRead(token) }
    }
    private func submit(_ work: Work) async throws {
        try Task.checkCancellation()
        try await withCheckedThrowingContinuation { continuation in
            do { try enqueue(work, cost: 128, completion: continuation) }
            catch { continuation.resume(throwing: error) }
        }
    }
    private func enqueue(_ work: Work, cost: Int, completion: CheckedContinuation<Void, any Error>? = nil) throws {
        guard !isStopped else { throw TransferError.closed }
        guard queue.count < 16, cost <= 2 * 1024 * 1024 - queueBytes else {
            stop(); main.close(reason: "file-queue-overflow"); throw TransferError.tooLarge
        }
        queue.append(Pending(work: work, cost: cost, completion: completion)); queueBytes += cost
        if worker == nil { worker = Task { await self.run() } }
    }
    private func run() async {
        defer { worker = nil }
        while !isStopped, !queue.isEmpty {
            let pending = queue.removeFirst(); queueBytes -= pending.cost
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
        case .bulkClosed: await pauseDownloads(reason: "传输中断，已保存进度，可继续下载")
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
        guard retiredRequests.count < 1024 else { throw TransferError.tooLarge }
        let generation = epoch, manifest = items[index].manifest
        let progress = try await library.receiver.admit(manifest, source: main.snapshot.peer)
        try receiveLive(generation)
        items[index].progress = progress; items[index].failure = nil
        if progress.phase == .verified { return }
        let restored = try await library.receiver.retry(transferID: id, source: main.snapshot.peer, manifestHash: manifest.sha256)
        try receiveLive(generation); items[index].progress = restored
        try await bulk.ensureActive(); try receiveLive(generation)
        receiving = Receiving(transfer: id, request: UUID(), file: -1, lastActivity: Self.now)
        items[index].active = true
        try await requestNext(generation: generation)
    }
    private func requestNext(generation: UInt64) async throws {
        guard var job = receiving, let index = items.firstIndex(where: { $0.id == job.transfer }) else { throw TransferError.missingTransfer }
        try receiveLive(generation)
        guard job.inFlight.count < Self.chunkWindow else { return }
        let manifest = items[index].manifest
        for (file, entry) in manifest.entries.enumerated() where entry.kind == .file {
            // Never cross a file boundary while any request still refers to the
            // previous reader. A page includes at most four in-flight indices.
            if !job.inFlight.isEmpty, file != job.file { continue }
            let missing = try await library.receiver.missingChunks(transferID: job.transfer, source: main.snapshot.peer, manifestHash: manifest.sha256, fileIndex: file, limit: Self.chunkWindow)
            try receiveLive(generation)
            if !missing.isEmpty {
                if file != job.file {
                    guard retiredRequests.count < 1024 else { throw TransferError.tooLarge }
                    if job.file >= 0 { retiredRequests.insert(job.request); try await send(.done(requestID: job.request)); try receiveLive(generation) }
                    job.request = UUID(); job.file = file
                }
                for chunk in missing where !job.inFlight.contains(chunk) {
                    guard job.inFlight.count < Self.chunkWindow else { break }
                    job.inFlight.insert(chunk); job.lastActivity = Self.now; receiving = job
                    try await send(.pull(transferID: job.transfer, manifestHash: manifest.sha256, requestID: job.request, fileIndex: UInt32(file), chunkIndex: chunk))
                    try receiveLive(generation)
                }
                return
            }
            guard job.inFlight.isEmpty else { return }
        }
        guard job.inFlight.isEmpty else { return }
        if job.file >= 0 { retiredRequests.insert(job.request); try await send(.done(requestID: job.request)); try receiveLive(generation) }
        let progress = try await library.receiver.status(job.transfer); try receiveLive(generation)
        guard progress.phase == .verified else { throw TransferError.integrityFailure }
        items[index].progress = progress; items[index].active = false; receiving = nil
        try await control(.receipt(transferID: job.transfer, manifestHash: manifest.sha256, status: .complete))
    }
    private func bulkReceived(_ message: TransferBulkMessage) async throws {
        switch message {
        case let .pull(id, hash, request, file, chunk):
            guard let manifest = outgoing[id], manifest.sha256 == hash else { try await send(.unavailable(requestID: request)); return }
            let index = Int(file); _ = try manifest.chunkLength(fileIndex: index, chunkIndex: chunk)
            var reader: Sending
            if let active = readers[request] {
                guard active.transfer == id, active.file == index, chunk > active.lastChunk else { throw TransferError.invalidChunk }
                reader = active
            } else {
                if usedRequests.contains(request) { try await send(.unavailable(requestID: request)); return }
                guard usedRequests.count < 1024, readers.count < 4 else { throw TransferError.invalidChunk }
                usedRequests.insert(request)
                let token: UUID
                do { token = try await library.source.beginRead(transferID: id, manifestHash: hash, fileIndex: index) }
                catch { try live(); try await send(.unavailable(requestID: request)); return }
                guard !isStopped, outgoing[id]?.sha256 == hash else { await library.source.endRead(token); throw TransferError.closed }
                reader = Sending(transfer: id, file: index, token: token, lastChunk: chunk, lastActivity: Self.now)
                readers[request] = reader
            }
            let bytes: Data
            do { bytes = try await library.source.readChunk(reader.token, chunkIndex: chunk) }
            catch { readers.removeValue(forKey: request); await library.source.endRead(reader.token); try live(); try await send(.unavailable(requestID: request)); return }
            try live(); reader.lastChunk = chunk; reader.lastActivity = Self.now; readers[request] = reader
            try await send(.chunk(requestID: request, chunkIndex: chunk, bytes: bytes))
        case let .chunk(request, chunk, bytes):
            if retiredRequests.contains(request) || !receiveAllowed { return }
            let generation = epoch
            guard receiveAllowed, var job = receiving, job.request == request, job.inFlight.contains(chunk),
                  let index = items.firstIndex(where: { $0.id == job.transfer }) else { throw TransferError.invalidChunk }
            let manifest = items[index].manifest
            let status = try await library.receiver.appendChunk(transferID: job.transfer, source: main.snapshot.peer, manifestHash: manifest.sha256, fileIndex: job.file, chunkIndex: chunk, bytes: bytes)
            try receiveLive(generation); items[index].progress = status
            job.inFlight.remove(chunk); job.lastActivity = Self.now; receiving = job
            // Replenish a window slot only after this block is durable. An
            // interrupted window is recovered solely from the persisted bitmap.
            try await requestNext(generation: generation)
        case let .done(request), let .cancel(request):
            if let reader = readers.removeValue(forKey: request) { await library.source.endRead(reader.token) }
        case let .unavailable(request):
            if retiredRequests.contains(request) { return }
            guard receiving?.request == request else { throw TransferError.invalidChunk }
            try await cancelReceiving(reason: "发送方文件不可用，请重新发送或重试")
        }
    }
    private func cancelReceiving(reason: String) async throws {
        guard let job = receiving else { return }
        receiving = nil
        guard retiredRequests.count < 1024 else { throw TransferError.tooLarge }
        retiredRequests.insert(job.request)
        if let index = items.firstIndex(where: { $0.id == job.transfer }) { items[index].active = false; items[index].failure = reason }
        if bulk.isActive, job.file >= 0 { try await send(.cancel(requestID: job.request)) }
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
