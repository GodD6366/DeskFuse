import DeskFuseCore
import Foundation
import Network

/// Per-main, on-demand Bulk socket owner. A listener/connector is never an
/// object authorization; the clipboard FIFO checks every Offer and Blob itself.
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
    private var attempts = 0
    public static let maximumAttempts = 16

    public init(main: NativeMainNode, bindHost: NWEndpoint.Host? = nil) {
        self.main = main; self.bindHost = bindHost
        // Main may still be prepared here; NativeBulkNode registers the actual
        // synchronous child gate once active. The app also stops this owner.
        main.onBulk = { [weak self] message in
            guard let self else { throw BulkProtocolError.closed }
            try self.receive(message)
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
        guard let node, isActive else { throw BulkProtocolError.notReady }
        do { try await node.send(message.encoded()) }
        catch { node.close(reason: "bulk-send:\(error)"); throw error }
    }
    public func sendTransfer(_ message: TransferBulkMessage) async throws {
        guard let node, isActive else { throw BulkProtocolError.notReady }
        do { try await node.send(message.encoded()) }
        catch { node.close(reason: "file-send:\(error)"); throw error }
    }
    /// Synchronously close socket and waiters; disk cleanup belongs to the FIFO.
    public func stop() {
        guard !isStopped else { return }
        isStopped = true; opening?.cancel(); opening = nil
        node?.close(reason: "clipboard-stop"); node = nil
        if let closeToken { main.removeCloseObserver(closeToken); self.closeToken = nil }
        settle(BulkProtocolError.closed)
    }
    private func makeNode(accepting: Bool, ticket: UUID? = nil) throws -> NativeBulkNode {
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
            self.settle(BulkProtocolError.closed)
            self.onClosed()
        }
        return opened
    }
    private func receive(_ message: BulkControlMessage) throws {
        guard !isStopped, main.isActive else { throw BulkProtocolError.notReady }
        switch message {
        case .confirmed:
            guard let node else { throw BulkProtocolError.unexpected }
            try node.confirmFromMain(message)
        case let .offer(ticket, port):
            if let existing = node {
                // Both peers may click Download together. Keep the listener of
                // the lower authenticated DeviceID, on both endpoints. A losing
                // unused listener has no business jobs or payloads to cancel.
                guard listening, !existing.isActive, existing.phase == .prepared || existing.phase == .waiting else { throw BulkProtocolError.unexpected }
                if main.localDeviceID.spkiSHA256.lexicographicallyPrecedes(main.snapshot.peer.spkiSHA256) { return }
                existing.onClosed = { _ in }; existing.close(reason: "simultaneous-open")
                node = nil; opening?.cancel(); opening = nil
            }
            guard let host = main.bulkConnectHost else { throw BulkProtocolError.notReady }
            let opened = try makeNode(accepting: false, ticket: ticket)
            node = opened; listening = false
            do { try opened.connect(host: host, port: port) }
            catch { opened.close(reason: "bulk-connect:\(error)"); throw error }
        }
    }
    private func settle(_ error: (any Error)?) {
        let pending = waiters; waiters.removeAll()
        for waiter in pending {
            if let error { waiter.resume(throwing: error) } else { waiter.resume() }
        }
    }
}
