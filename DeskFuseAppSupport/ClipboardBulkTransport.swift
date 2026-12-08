import DeskFuseCore
import Foundation
import Network

/// Per-main, on-demand Bulk socket owner. It carries clipboard objects, file
/// relay state (Done/Cancel/Unavailable) and file bodies: with `.transferLink`
/// this is the dedicated transfer connection; peers without it use main `.data`
/// streams, and the oldest peers fall back to Bulk bodies as before. A listener/connector
/// is never an object authorization; the clipboard FIFO checks every Offer and
/// Blob itself.
@MainActor
public final class ClipboardBulkTransport {
    public var onPayload: @MainActor (ClipboardBulkMessage) throws -> Void = { _ in throw ClipboardWireError.notAllowed }
    public var onTransfer: @MainActor (TransferBulkMessage) throws -> Void = { _ in throw ControlProtocolError.unsupportedCapability }
    public var onClosed: @MainActor () -> Void = {}
    public private(set) var isStopped = false
    public var isActive: Bool { node?.isActive == true && !isStopped }
    private let main: NativeMainNode
    private let bindHost: NWEndpoint.Host?
    private var node: NativeBulkNode?
    private var listening = false
    private var opening: Task<Void, Never>?
    private var waiters: [CheckedContinuation<Void, any Error>] = []
    private var closeToken: UUID?
    private var attemptPeriod: UInt64 = 0
    private var attempts = 0
    private enum Lane { case state, clipboard, transfer }
    private struct Outbound {
        let bytes: Data
        /// nil：文件分块入队即返回，读盘与写网络重叠；写失败会关闭 Bulk，由传输层按断链续传。
        let completion: CheckedContinuation<Void, any Error>?
    }
    private var capacityWaiters: [CheckedContinuation<Void, any Error>] = []
    private var stateQueue: [Outbound] = []
    private var clipboardQueue: [Outbound] = []
    private var transferQueue: [Outbound] = []
    private var outboundBytes = 0
    private var outboundCount: Int { stateQueue.count + clipboardQueue.count + transferQueue.count }
    private var pumping = false
    private var outboundEpoch: UInt64 = 0
    private var turn = 0
    private static let maximumOutbound = 64
    private static let maximumOutboundBytes = 4 * 1024 * 1024
    public static let maximumAttempts = 16

    public init(main: NativeMainNode, bindHost: NWEndpoint.Host? = nil) {
        self.main = main; self.bindHost = bindHost
        // Main may still be prepared here; NativeBulkNode registers the actual
        // synchronous child gate once active. The app also stops this owner.
        main.onBulk = { [weak self] message in
            guard let self else { return }
            self.receive(message)
        }
    }
    public func ensureActive() async throws {
        guard !isStopped, main.isActive else { throw BulkProtocolError.notReady }
        if isActive { return }
        try Task.checkCancellation()
        guard waiters.count < 4 else { throw BulkProtocolError.backpressure }
        try await withCheckedThrowingContinuation { waiter in
            waiters.append(waiter)
            guard node == nil else { return }
            do {
                let opened = try makeNode(accepting: true)
                node = opened; listening = true
                opening = Task { [weak self, weak opened] in
                    guard let self, let opened else { return }
                    do {
                        let port = try await opened.startAccepting(bindHost: self.bindHost)
                        guard !self.isStopped, self.node === opened else { return }
                        try await self.main.sendBulk(.offer(ticket: opened.ticket, port: port)) { !self.isStopped && self.node === opened }
                    } catch {
                        guard self.node === opened else { return }
                        opened.close(reason: "bulk-offer:\(error)")
                    }
                }
            } catch { settle(error) }
        }
    }
    public func send(_ message: ClipboardBulkMessage) async throws {
        let lane: Lane
        switch message {
        case .committed, .cancel, .unavailable: lane = .state
        case .pull, .chunk: lane = .clipboard
        }
        try await enqueue(try message.encoded(), lane: lane)
    }
    public func sendTransfer(_ message: TransferBulkMessage) async throws {
        let lane: Lane
        switch message {
        case .done, .cancel, .unavailable: lane = .state
        case .pull, .chunk: lane = .transfer
        }
        if lane == .transfer { try await enqueueDetached(try message.encoded()) }
        else { try await enqueue(try message.encoded(), lane: lane) }
    }
    private func enqueueDetached(_ bytes: Data) async throws {
        while isActive, node != nil, !(outboundCount < Self.maximumOutbound && bytes.count <= Self.maximumOutboundBytes - outboundBytes) {
            try Task.checkCancellation()
            try await withCheckedThrowingContinuation { capacityWaiters.append($0) }
        }
        guard isActive, node != nil else { throw BulkProtocolError.notReady }
        transferQueue.append(Outbound(bytes: bytes, completion: nil))
        outboundBytes += bytes.count
        pumpOutbound()
    }
    private func wakeCapacityWaiters(_ error: (any Error)? = nil) {
        let waiters = capacityWaiters; capacityWaiters.removeAll()
        for waiter in waiters { if let error { waiter.resume(throwing: error) } else { waiter.resume() } }
    }
    /// Synchronously close socket and waiters; disk cleanup belongs to the FIFO.
    public func stop() {
        guard !isStopped else { return }
        isStopped = true; opening?.cancel(); opening = nil
        node?.close(reason: "clipboard-stop"); node = nil
        if let closeToken { main.removeCloseObserver(closeToken); self.closeToken = nil }
        outboundEpoch &+= 1; pumping = false
        failQueued(BulkProtocolError.closed)
        settle(BulkProtocolError.closed)
    }
    private func makeNode(accepting: Bool, ticket: UUID? = nil) throws -> NativeBulkNode {
        let now = NativePairingClock.milliseconds
        if now - attemptPeriod >= 60_000 { attemptPeriod = now; attempts = 0 }
        guard !isStopped, attempts < Self.maximumAttempts else { throw BulkProtocolError.tooLarge }
        if closeToken == nil { closeToken = try main.observeClose { [weak self] _ in self?.stop() } }
        let opened = try NativeBulkNode(main: main, accepting: accepting, ticket: ticket)
        attempts += 1
        opened.onPayload = { [weak self, weak opened] bytes in
            guard let self, !self.isStopped, self.node === opened else { throw BulkProtocolError.closed }
            if TransferBulkMessage.matches(bytes) { try self.onTransfer(TransferBulkMessage.decode(bytes)) }
            else { try self.onPayload(ClipboardBulkMessage.decode(bytes)) }
        }
        opened.onActive = { [weak self, weak opened] in
            guard let self, !self.isStopped, self.node === opened else { throw BulkProtocolError.closed }
            self.settle(nil)
        }
        opened.onClosed = { [weak self, weak opened] _ in
            guard let self, self.node === opened else { return }
            self.node = nil; self.listening = false
            self.opening?.cancel(); self.opening = nil
            self.outboundEpoch &+= 1; self.pumping = false
            self.failQueued(BulkProtocolError.closed)
            self.settle(BulkProtocolError.closed)
            self.onClosed()
        }
        return opened
    }
    /// One bounded FIFO per lane. Completion/cancel/error records cannot sit
    /// behind a large clipboard or file stream, and clipboard/file data take
    /// alternating turns when both are active. File Pull/Chunk use this lane
    /// only as the compatibility fallback; negotiated file bodies use one main
    /// `.data` stream per file. `NativeBulkNode` still owns the single
    /// authenticated Bulk socket and its own four-slot write queue.
    private func enqueue(_ bytes: Data, lane: Lane) async throws {
        try Task.checkCancellation()
        guard isActive, node != nil else { throw BulkProtocolError.notReady }
        guard outboundCount < Self.maximumOutbound, bytes.count <= Self.maximumOutboundBytes - outboundBytes else {
            throw BulkProtocolError.backpressure
        }
        try await withCheckedThrowingContinuation { continuation in
            let pending = Outbound(bytes: bytes, completion: continuation)
            switch lane {
            case .state: stateQueue.append(pending)
            case .clipboard: clipboardQueue.append(pending)
            case .transfer: transferQueue.append(pending)
            }
            outboundBytes += bytes.count
            pumpOutbound()
        }
    }
    private func pumpOutbound() {
        guard !isStopped, !pumping, let node, isActive else { return }
        let next: Outbound?
        if !stateQueue.isEmpty { next = stateQueue.removeFirst() }
        else if !clipboardQueue.isEmpty, !transferQueue.isEmpty {
            next = turn % 2 == 0 ? clipboardQueue.removeFirst() : transferQueue.removeFirst()
            turn += 1
        } else if !clipboardQueue.isEmpty { next = clipboardQueue.removeFirst() }
        else if !transferQueue.isEmpty { next = transferQueue.removeFirst() }
        else { next = nil }
        guard let next else { return }
        outboundBytes -= next.bytes.count
        wakeCapacityWaiters()
        pumping = true
        let epoch = outboundEpoch
        Task { [weak self, node] in
            guard let self else { next.completion?.resume(throwing: BulkProtocolError.closed); return }
            do {
                try await node.send(next.bytes)
                self.finish(next, error: nil, node: node, epoch: epoch)
            } catch { self.finish(next, error: error, node: node, epoch: epoch) }
        }
    }
    private func finish(_ pending: Outbound, error: (any Error)?, node: NativeBulkNode, epoch: UInt64) {
        guard epoch == outboundEpoch, self.node === node, !isStopped else {
            pending.completion?.resume(throwing: BulkProtocolError.closed)
            return
        }
        pumping = false
        if let error {
            pending.completion?.resume(throwing: error)
            failQueued(error)
            if self.node === node { node.close(reason: "bulk-send:\(error)") }
            return
        }
        pending.completion?.resume()
        pumpOutbound()
    }
    private func failQueued(_ error: any Error) {
        let pending = stateQueue + clipboardQueue + transferQueue
        stateQueue.removeAll(); clipboardQueue.removeAll(); transferQueue.removeAll()
        outboundBytes = 0
        for item in pending { item.completion?.resume(throwing: error) }
        wakeCapacityWaiters(error)
    }
    private func receive(_ message: BulkControlMessage) {
        guard !isStopped, main.isActive else { return }
        switch message {
        case .confirmed:
            guard let node else { return }
            do { try node.confirmFromMain(message) }
            catch { node.close(reason: "bulk-confirm:\(error)") }
        case let .offer(ticket, port):
            if let existing = node {
                if listening, !existing.isActive, existing.phase == .prepared || existing.phase == .waiting {
                    // Both peers may click Download together. Keep the listener of
                    // the lower authenticated DeviceID, on both endpoints. A losing
                    // unused listener has no business jobs or payloads to cancel.
                    if main.localDeviceID.spkiSHA256.lexicographicallyPrecedes(main.snapshot.peer.spkiSHA256) { return }
                    existing.onClosed = { _ in }; existing.close(reason: "simultaneous-open")
                    node = nil; listening = false; opening?.cancel(); opening = nil
                } else {
                    // Peer already retired its previous Bulk socket (e.g. 30s idle
                    // timeout) and opened a fresh listener before our local socket
                    // observed EOF. Replace the stale child cleanly without tearing
                    // down the authenticated main session.
                    existing.onClosed = { _ in }; existing.close(reason: "replaced-by-offer")
                    node = nil; listening = false; opening?.cancel(); opening = nil
                    outboundEpoch &+= 1; pumping = false
                    failQueued(BulkProtocolError.closed)
                    onClosed()
                }
            }
            guard let host = main.bulkConnectHost else { settle(BulkProtocolError.notReady); return }
            do {
                let opened = try makeNode(accepting: false, ticket: ticket)
                node = opened; listening = false
                do { try opened.connect(host: host, port: port) }
                catch { opened.close(reason: "bulk-connect:\(error)") }
            } catch {
                settle(error)
            }
        }
    }
    private func settle(_ error: (any Error)?) {
        let pending = waiters; waiters.removeAll()
        for waiter in pending {
            if let error { waiter.resume(throwing: error) } else { waiter.resume() }
        }
    }
}
