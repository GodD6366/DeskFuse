import DeskFuseCore
import Foundation

/// One main binding's bounded FIFO. A single task owns disk operations and
/// network effects in order; actor isolation alone would not preserve that order.
@MainActor
public final class ClipboardConnection {
    public var onUpdate: @MainActor ([IncomingClipboardItem], [ClipboardExchangeEffect]) -> Void = { _, _ in }
    public var onFailure: @MainActor (any Error) -> Void = { _ in }
    public private(set) var isStopped = false
    public private(set) var receiveAllowed = false
    public static let maximumPending = 16
    public static let maximumPendingBytes = 256 * 1024
    private enum Work { case message(ClipboardWireMessage), share(UUID), prepare(UUID), tick }
    private struct Pending {
        let work: Work
        let cost: Int
        let completion: CheckedContinuation<Void, any Error>?
    }
    private let exchange: ClipboardExchange
    private let send: @MainActor (ClipboardWireMessage) async throws -> Void
    private var queue: [Pending] = []
    private var queuedBytes = 0
    private var worker: Task<Void, Never>?
    private var timer: Task<Void, Never>?
    private var permissionGeneration = 0

    public init(exchange: ClipboardExchange, send: @escaping @MainActor (ClipboardWireMessage) async throws -> Void) {
        self.exchange = exchange; self.send = send
        timer = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
                guard let self, !self.isStopped else { return }
                // Maintenance is coalesced; never let timer work crowd out data.
                if self.queue.isEmpty { try? self.enqueue(.tick, cost: 1) }
            }
        }
    }
    public func receive(_ message: ClipboardWireMessage) throws {
        try enqueue(.message(message), cost: message.encoded().count)
    }
    public func share(_ historyID: UUID) async throws {
        try await submit(.share(historyID))
    }
    public func prepare(_ offerID: UUID) async throws {
        try await submit(.prepare(offerID))
    }
    public func setReceiveAllowed(_ allowed: Bool) async throws {
        guard !isStopped else { throw ClipboardWireError.notAllowed }
        permissionGeneration += 1
        let generation = permissionGeneration
        receiveAllowed = allowed
        try await exchange.setReceiveAllowed(allowed)
        guard !isStopped else { throw ClipboardWireError.notAllowed }
        // Permission withdrawal can interleave a disk await. If rapid toggles
        // race actor scheduling, settle the newest desired value before return.
        if generation != permissionGeneration { try await exchange.setReceiveAllowed(receiveAllowed) }
    }
    /// Synchronously revoke network/UI effects before any cleanup await.
    public func stop() {
        guard !isStopped else { return }
        isStopped = true; receiveAllowed = false
        timer?.cancel(); timer = nil
        worker?.cancel()
        for pending in queue { pending.completion?.resume(throwing: ClipboardWireError.notAllowed) }
        queue.removeAll(); queuedBytes = 0
    }
    /// Call before closing the history database. In-flight store reads still
    /// finish their token cleanup, but no stopped owner can send or publish.
    public func close() async {
        stop()
        await exchange.close()
        await worker?.value
        worker = nil
    }
    private func submit(_ work: Work) async throws {
        try Task.checkCancellation()
        try await withCheckedThrowingContinuation { completion in
            do { try enqueue(work, cost: 64, completion: completion) }
            catch { completion.resume(throwing: error) }
        }
    }
    private func enqueue(_ work: Work, cost: Int, completion: CheckedContinuation<Void, any Error>? = nil) throws {
        guard !isStopped else { throw ClipboardWireError.notAllowed }
        guard queue.count < Self.maximumPending, cost <= Self.maximumPendingBytes - queuedBytes else {
            fail(ClipboardWireError.tooLarge)
            throw ClipboardWireError.tooLarge
        }
        queue.append(Pending(work: work, cost: cost, completion: completion)); queuedBytes += cost
        if worker == nil { worker = Task { await self.run() } }
    }
    private func run() async {
        defer { worker = nil }
        while !isStopped, !queue.isEmpty {
            let pending = queue.removeFirst(); queuedBytes -= pending.cost
            do {
                let effects: [ClipboardExchangeEffect]
                switch pending.work {
                case let .message(message): effects = try await exchange.receive(message)
                case let .share(id): effects = try await exchange.share(id)
                case let .prepare(id): effects = try await exchange.prepareIncoming(id)
                case .tick: effects = try await exchange.tick()
                }
                guard !isStopped else { throw ClipboardWireError.notAllowed }
                for effect in effects {
                    if case let .send(message) = effect {
                        do { try await send(message) }
                        catch { fail(error); throw error }
                        guard !isStopped else { throw ClipboardWireError.notAllowed }
                    }
                }
                let items = await exchange.items()
                guard !isStopped else { throw ClipboardWireError.notAllowed }
                onUpdate(items, effects)
                pending.completion?.resume()
            } catch {
                pending.completion?.resume(throwing: error)
                if case .message = pending.work { fail(error) }
                if case .tick = pending.work { fail(error) }
            }
        }
    }
    private func fail(_ error: any Error) {
        guard !isStopped else { return }
        stop(); onFailure(error)
    }
}
