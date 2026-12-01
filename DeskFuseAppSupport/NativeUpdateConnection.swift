import CryptoKit
import DeskFuseCore
import Foundation
import OSLog

@MainActor
protocol NativeUpdateTransport: AnyObject {
    var updateBinding: ControlBinding? { get }
    var updatesAvailable: Bool { get }
    var updateVersionAvailable: Bool { get }
    var updatePullAvailable: Bool { get }
    var updateSendChunkMaximum: Int { get }
    var updateReceiveChunkMaximum: Int { get }
    var onUpdate: @MainActor (UpdateWireMessage) -> Void { get set }
    func sendUpdate(_ message: UpdateWireMessage, admitted: @MainActor () -> Bool) async throws
}

extension NativeMainNode: NativeUpdateTransport {
    var updateBinding: ControlBinding? { snapshot.binding }
}

/// Per-peer LAN update transport layered on top of an authenticated `NativeMainNode`.
/// Supports announcing local self-packaged builds, serving pull-based chunks from
/// the cached ZIP, downloading verified updates from a newer peer, and triggering
/// remote peer installation.
@MainActor
public final class NativeUpdateConnection {
    public struct LocalPackage: Sendable {
        public let offer: PeerUpdateOffer
        public let zipURL: URL

        public init(offer: PeerUpdateOffer, zipURL: URL) {
            self.offer = offer
            self.zipURL = zipURL
        }
    }

    private weak var main: (any NativeUpdateTransport)?
    private let localPackageProvider: @MainActor () -> LocalPackage?
    private var stopped = false
    private static let logger = Logger(subsystem: "com.deskfuse.app", category: "LANUpdate")

    struct DownloadTimeouts {
        var firstChunk: Duration = .seconds(10)
        var progress: Duration = .seconds(15)
        var total: Duration = .seconds(600)
    }
    var downloadTimeouts = DownloadTimeouts()

    public private(set) var peerOffer: PeerUpdateOffer?
    public var onPeerOffer: @MainActor (PeerUpdateOffer) -> Void = { _ in }
    public var onPeerVersion: @MainActor (PeerUpdateVersion) -> Void = { _ in }
    public var onServingError: @MainActor (UUID, String) -> Void = { _, _ in }
    public var onServingProgress: @MainActor (UUID, UInt64, UInt64) -> Void = { _, _, _ in }
    public var onTriggerReceived: @MainActor (UUID) async -> (accepted: Bool, message: String) = { _ in
        (false, "本机暂未就绪")
    }
    public var onTriggerAck: @MainActor (UUID, Bool, String) -> Void = { _, _, _ in }
    public var onOfferRequested: @MainActor () -> Void = {}
    public var canRequestOffer: Bool { main?.updatePullAvailable == true }

    private struct ActiveDownload {
        let id: UUID
        let offer: PeerUpdateOffer
        let releaseID: UUID
        let partURL: URL
        let finalURL: URL
        let handle: FileHandle
        var hasher: SHA256
        var nextOffset: UInt64
        let onProgress: @MainActor (UInt64, UInt64) -> Void
        let continuation: CheckedContinuation<URL, any Error>
        let deadline: ContinuousClock.Instant
    }

    private var activeDownload: ActiveDownload?
    private var downloadTimeout: Task<Void, Never>?
    private var chunkRequest: Task<Void, Never>?
    private var serveTasks: [UUID: Task<Void, Never>] = [:]

    public convenience init(
        main: NativeMainNode,
        localPackageProvider: @escaping @MainActor () -> LocalPackage?
    ) {
        self.init(transport: main, localPackageProvider: localPackageProvider)
    }

    init(
        transport: any NativeUpdateTransport,
        localPackageProvider: @escaping @MainActor () -> LocalPackage?
    ) {
        self.main = transport
        self.localPackageProvider = localPackageProvider
        transport.onUpdate = { [weak self] message in
            self?.handle(message)
        }
    }

    public func announceVersion(_ info: PeerUpdateVersion) async throws {
        guard main?.updateVersionAvailable == true else { return }
        try await send(.version(info))
    }

    public func requestOffer() async throws {
        guard canRequestOffer else { throw NativeUpdateError.message("对端版本不支持从本机发起拉取，请从对端推送") }
        try await send(.offerRequest)
    }

    public func announce(_ local: LocalPackage) async throws {
        try await send(.announce(local.offer))
    }

    public func push(
        prepare: @MainActor () async throws -> LocalPackage,
        sending: @MainActor (PeerUpdateOffer) -> Void,
        awaitingAck: @MainActor () -> Void
    ) async throws {
        guard let binding = main?.updateBinding else {
            throw NativeUpdateError.message("对端未连接或不支持局域网更新")
        }
        func sendOnOriginalBinding(_ message: UpdateWireMessage) async throws {
            guard self.main?.updateBinding == binding else {
                throw NativeUpdateError.message("对端连接已变更，请重新连接后重试")
            }
            try await self.send(message)
        }
        let local = try await prepare()
        try Task.checkCancellation()
        guard let releaseID = local.offer.release.releaseUUID else {
            throw NativeUpdateError.message("本机更新版本无效")
        }
        sending(local.offer)
        try await sendOnOriginalBinding(.announce(local.offer))
        try Task.checkCancellation()
        awaitingAck()
        try await sendOnOriginalBinding(.trigger(releaseID: releaseID))
    }

    private func send(_ message: UpdateWireMessage) async throws {
        guard !stopped, let main, main.updatesAvailable, let binding = main.updateBinding else {
            throw NativeUpdateError.message("对端未连接或不支持局域网更新")
        }
        do {
            try await main.sendUpdate(message) { !self.stopped && !Task.isCancelled && main.updateBinding == binding }
        } catch {
            try Task.checkCancellation()
            Self.logger.error("LAN update control send failed: \(String(describing: error), privacy: .public)")
            throw NativeUpdateError.message("无法向对端发送更新消息，请检查连接后重试")
        }
    }

    public func download(
        offer: PeerUpdateOffer,
        destination: URL,
        onProgress: @escaping @MainActor (UInt64, UInt64) -> Void
    ) async throws -> URL {
        guard !stopped, let main, main.updatesAvailable else {
            throw NativeUpdateError.message("对端连接不可用")
        }
        try offer.validate()
        guard let releaseID = offer.release.releaseUUID else {
            throw NativeUpdateError.message("对端发布 ID 无效")
        }
        if activeDownload != nil {
            throw NativeUpdateError.message("已有正在下载的对端更新")
        }
        let parent = destination.deletingLastPathComponent()
        try NativeUpdateInstaller.ensurePrivateDirectory(parent)
        try NativeUpdateInstaller.requireAvailableSpace(for: offer.size, at: parent)
        let partURL = parent.appendingPathComponent("\(destination.lastPathComponent).part")
        try? FileManager.default.removeItem(at: partURL)
        guard FileManager.default.createFile(atPath: partURL.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
            throw NativeUpdateError.message("无法创建局域网更新缓存文件，请检查磁盘权限和空间")
        }
        let handle = try FileHandle(forWritingTo: partURL)

        let id = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                self.activeDownload = ActiveDownload(
                    id: id,
                    offer: offer,
                    releaseID: releaseID,
                    partURL: partURL,
                    finalURL: destination,
                    handle: handle,
                    hasher: SHA256(),
                    nextOffset: 0,
                    onProgress: onProgress,
                    continuation: continuation,
                    deadline: .now + downloadTimeouts.total
                )
                if Task.isCancelled { self.cancelDownload() } else { self.requestNextChunk() }
            }
        } onCancel: {
            Task { @MainActor in
                if self.activeDownload?.id == id { self.cancelDownload() }
            }
        }
    }

    public func cancelDownload(reason: String = "已取消") {
        guard let download = activeDownload else { return }
        failActiveDownload(CancellationError())
        sendCancel(releaseID: download.releaseID, reason: reason)
    }

    public func notifyPeerOfTransferFailure(releaseID: UUID, reason: String) {
        sendCancel(releaseID: releaseID, reason: reason)
    }

    public func stop() {
        stopped = true
        for task in serveTasks.values { task.cancel() }
        serveTasks.removeAll()
        failActiveDownload("对端连接已关闭")
        main?.onUpdate = { _ in }
        main = nil
    }

    // MARK: - Incoming Message Dispatch

    private func handle(_ message: UpdateWireMessage) {
        guard !stopped else { return }
        switch message {
        case let .announce(offer):
            guard (try? offer.validate()) != nil else { return }
            peerOffer = offer
            onPeerOffer(offer)
        case let .version(info):
            onPeerVersion(info)
        case .offerRequest:
            onOfferRequested()
        case let .request(releaseID, offset, length):
            serveChunkRequest(releaseID: releaseID, offset: offset, length: length)
        case let .chunk(releaseID, offset, data, eof):
            receiveChunk(releaseID: releaseID, offset: offset, data: data, eof: eof)
        case let .cancel(releaseID, reason):
            let message = reason.isEmpty ? "对端取消了更新传输" : reason
            if activeDownload?.releaseID == releaseID {
                failActiveDownload(message)
            }
            onServingError(releaseID, message)
        case let .trigger(releaseID):
            Task { @MainActor [weak self] in
                guard let self, !self.stopped else { return }
                let reply = await self.onTriggerReceived(releaseID)
                do {
                    try await self.send(.triggerAck(releaseID: releaseID, accepted: reply.accepted, message: reply.message))
                } catch {
                    Self.logger.error("LAN update acknowledgement failed: \(error.localizedDescription, privacy: .public)")
                }
            }
        case let .triggerAck(releaseID, accepted, message):
            onTriggerAck(releaseID, accepted, message)
        }
    }

    private func serveChunkRequest(releaseID: UUID, offset: UInt64, length: UInt32) {
        guard serveTasks.count < 4 else { return }
        guard let local = localPackageProvider(),
              local.offer.release.releaseUUID == releaseID,
              offset <= local.offer.size else {
            sendCancel(releaseID: releaseID, reason: "请求的更新包已变更或不存在")
            return
        }
        guard let main, main.updateSendChunkMaximum > 0 else {
            sendCancel(releaseID: releaseID, reason: "连接允许的更新分片大小不足")
            return
        }
        let clampedLength = min(UInt64(length), UInt64(main.updateSendChunkMaximum))
        let remaining = local.offer.size - offset
        let readCount = Int(min(clampedLength, remaining))
        let zipURL = local.zipURL
        let totalSize = local.offer.size

        let taskID = UUID()
        let task = Task { @MainActor [weak self] in
            defer { self?.serveTasks.removeValue(forKey: taskID) }
            let result: Result<(Data, Bool), any Error> = await Task.detached(priority: .utility) {
                do {
                    let handle = try FileHandle(forReadingFrom: zipURL)
                    defer { try? handle.close() }
                    try handle.seek(toOffset: offset)
                    let bytes = readCount > 0 ? (try handle.read(upToCount: readCount) ?? Data()) : Data()
                    let eof = offset + UInt64(bytes.count) >= totalSize
                    return .success((bytes, eof))
                } catch {
                    return .failure(error)
                }
            }.value
            guard let self, !self.stopped else { return }
            do {
                let (data, eof) = try result.get()
                guard !data.isEmpty || eof else { throw NativeUpdateError.message("本机更新包内容不完整") }
                try await self.send(.chunk(releaseID: releaseID, offset: offset, data: data, eof: eof))
                self.onServingProgress(releaseID, offset + UInt64(data.count), totalSize)
            } catch {
                let message = "发送更新分片失败：\(error.localizedDescription)"
                self.onServingError(releaseID, message)
                self.sendCancel(releaseID: releaseID, reason: message)
            }
        }
        serveTasks[taskID] = task
    }

    private func requestNextChunk() {
        guard let download = activeDownload, let main, main.updatesAvailable else {
            failActiveDownload("对端连接中断")
            return
        }
        let remaining = download.offer.size - download.nextOffset
        let chunkLen = UInt32(min(remaining, UInt64(main.updateReceiveChunkMaximum)))
        guard chunkLen > 0 else {
            failActiveDownload("连接允许的更新分片大小不足")
            return
        }
        let releaseID = download.releaseID
        let offset = download.nextOffset
        let id = download.id
        let timeout = offset == 0 ? downloadTimeouts.firstChunk : downloadTimeouts.progress
        let deadline = min(ContinuousClock.now + timeout, download.deadline)
        let totalDeadline = download.deadline
        downloadTimeout?.cancel()
        downloadTimeout = Task { @MainActor [weak self] in
            do { try await ContinuousClock().sleep(until: deadline) } catch { return }
            guard let self, self.activeDownload?.id == id else { return }
            let message = deadline == totalDeadline ? "下载局域网更新超过总时限" :
                (offset == 0 ? "等待对端发送首个更新分片超时" : "下载局域网更新停滞超时")
            self.failActiveDownload(message)
            self.sendCancel(releaseID: releaseID, reason: message)
        }
        chunkRequest = Task { @MainActor [weak self] in
            guard let self, self.activeDownload?.id == id else { return }
            do {
                try await self.send(.request(releaseID: releaseID, offset: offset, length: chunkLen))
            } catch {
                if self.activeDownload?.id == id, self.activeDownload?.nextOffset == offset {
                    self.failActiveDownload("发送更新分片请求失败")
                }
            }
        }
    }

    private func receiveChunk(releaseID: UUID, offset: UInt64, data: Data, eof: Bool) {
        guard var download = activeDownload, download.releaseID == releaseID else { return }
        guard ContinuousClock.now < download.deadline else {
            failActiveDownload("下载局域网更新超过总时限")
            sendCancel(releaseID: releaseID, reason: "下载局域网更新超过总时限")
            return
        }
        guard offset == download.nextOffset else {
            failActiveDownload("更新分片偏移不连续")
            return
        }
        guard !data.isEmpty || eof else {
            failActiveDownload("对端发送了空的更新分片")
            sendCancel(releaseID: releaseID, reason: "收到空的更新分片")
            return
        }
        let nextOffset = offset + UInt64(data.count)
        guard nextOffset <= download.offer.size else {
            failActiveDownload("对端更新包超过声明大小")
            return
        }
        do {
            if !data.isEmpty {
                try download.handle.write(contentsOf: data)
                download.hasher.update(data: data)
            }
            download.nextOffset = nextOffset
            activeDownload = download
            download.onProgress(nextOffset, download.offer.size)
        } catch {
            failActiveDownload("写入更新包缓存失败")
            return
        }
        guard activeDownload?.id == download.id else { return }
        if eof || nextOffset == download.offer.size {
            finalizeActiveDownload()
        } else {
            requestNextChunk()
        }
    }

    private func finalizeActiveDownload() {
        guard let download = activeDownload else { return }
        clearActiveDownload()
        do {
            try download.handle.close()
            guard download.nextOffset == download.offer.size else {
                try? FileManager.default.removeItem(at: download.partURL)
                download.continuation.resume(throwing: NativeUpdateError.message("更新包传输未完成"))
                return
            }
            let hex = download.hasher.finalize().map { String(format: "%02x", $0) }.joined()
            guard hex == download.offer.sha256 else {
                try? FileManager.default.removeItem(at: download.partURL)
                download.continuation.resume(throwing: NativeUpdateError.invalidPackage("对端更新包 SHA-256 校验失败"))
                return
            }
            try? FileManager.default.removeItem(at: download.finalURL)
            try FileManager.default.moveItem(at: download.partURL, to: download.finalURL)
            download.continuation.resume(returning: download.finalURL)
        } catch {
            try? FileManager.default.removeItem(at: download.partURL)
            download.continuation.resume(throwing: error)
        }
    }

    private func failActiveDownload(_ message: String) {
        failActiveDownload(NativeUpdateError.message(message))
    }

    private func failActiveDownload(_ error: any Error) {
        guard let download = activeDownload else { return }
        clearActiveDownload()
        try? download.handle.close()
        try? FileManager.default.removeItem(at: download.partURL)
        download.continuation.resume(throwing: error)
    }

    private func clearActiveDownload() {
        activeDownload = nil
        downloadTimeout?.cancel(); downloadTimeout = nil
        chunkRequest?.cancel(); chunkRequest = nil
    }

    private func sendCancel(releaseID: UUID, reason: String) {
        Task { @MainActor [weak self] in
            do { try await self?.send(.cancel(releaseID: releaseID, reason: reason)) }
            catch { Self.logger.error("LAN update cancellation failed: \(error.localizedDescription, privacy: .public)") }
        }
    }
}
