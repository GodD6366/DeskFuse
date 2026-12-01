import DeskFuseCore
import Foundation

public enum WorkflowSyncState: Equatable, Sendable {
    case checking, synchronizing, synchronized(String), unavailable, failed(String), closed
}

/// One authenticated main's definition replication. Each page is committed by
/// the supplied merge before requesting another. Acks attest a current durable
/// catalog digest, never a successful socket write or a draft.
@MainActor
public final class WorkflowSyncConnection {
    public var onChanged: @MainActor (WorkflowSyncState) -> Void = { _ in }
    public private(set) var state: WorkflowSyncState = .checking
    private let main: NativeMainNode
    private let export: @Sendable () async throws -> WorkflowCatalog
    private let merge: @Sendable ([WorkflowRecord]) async throws -> Void
    private var queue: [WorkflowSyncMessage] = []
    private var queueBytes = 0
    private var worker: Task<Void, Never>?
    private var timer: Task<Void, Never>?
    private var closeToken: UUID?
    private var stopped = false
    private var outbound: (round: UUID, snapshot: WorkflowSyncSnapshot, cursor: String?, expires: ContinuousClock.Instant)?
    private var inbound: (round: UUID, cursor: String?, digest: String?, count: Int, expires: ContinuousClock.Instant)?
    private var abandonedRounds: Set<UUID> = []
    private var peerAcknowledged: String?
    private var lastSentDigest: String?
    private var polling = false

    public init(main: NativeMainNode, export: @escaping @Sendable () async throws -> WorkflowCatalog,
                merge: @escaping @Sendable ([WorkflowRecord]) async throws -> Void) throws {
        guard main.isActive, main.workflowsAvailable else { throw ControlProtocolError.unsupportedCapability }
        self.main = main; self.export = export; self.merge = merge
        closeToken = try main.observeClose { [weak self] _ in self?.close() }
        main.onWorkflow = { [weak self] message in
            guard let self, !self.stopped else { throw ControlProtocolError.closed }
            try self.enqueue(message)
        }
        timer = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, !self.stopped else { return }
                do { try await self.poll() } catch { self.fail(error); return }
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
            }
        }
    }
    public func close() {
        guard !stopped else { return }; stopped = true
        timer?.cancel(); timer = nil; worker?.cancel()
        queue.removeAll(); queueBytes = 0; inbound = nil; outbound = nil; abandonedRounds.removeAll()
        main.onWorkflow = { _ in } // Late frames after a local storage failure cannot close unrelated business.
        if let closeToken { main.removeCloseObserver(closeToken) }; closeToken = nil
        publish(.closed)
    }
    private func publish(_ value: WorkflowSyncState) { if state != value { state = value; onChanged(value) } }
    private func fail(_ error: any Error) {
        let description = String(String(describing: error).prefix(512))
        close(); publish(.failed(description))
    }
    private func enqueue(_ message: WorkflowSyncMessage) throws {
        let bytes = try message.encoded().count
        guard queue.count < 16, queueBytes + bytes <= 2 * 1024 * 1024 else { throw ControlProtocolError.backpressure }
        queue.append(message); queueBytes += bytes
        guard worker == nil else { return }
        worker = Task { [weak self] in
            guard let self else { return }
            defer { self.worker = nil }
            do {
                while !self.stopped, !Task.isCancelled, !self.queue.isEmpty {
                    let message = self.queue.removeFirst(); self.queueBytes -= try message.encoded().count
                    try await self.receive(message)
                }
            } catch { if !self.stopped { self.fail(error) } }
        }
    }
    private func send(_ message: WorkflowSyncMessage) async throws {
        guard !stopped, !Task.isCancelled else { throw WorkflowSyncError.unavailable }
        try await main.sendWorkflow(message) { !self.stopped && !Task.isCancelled }
    }
    private func poll() async throws {
        guard !polling, !stopped else { return }; polling = true
        defer { polling = false }
        let catalog = try await export()
        guard !stopped else { return }
        let digest = catalog.digest()
        if case .synchronized(let previous) = state, previous != digest {
            peerAcknowledged = nil; publish(.synchronizing)
        }
        if let inbound, ContinuousClock.now >= inbound.expires {
            guard abandonedRounds.count < 1024 else { throw WorkflowSyncError.timeout }
            abandonedRounds.insert(inbound.round); self.inbound = nil
            publish(.synchronizing)
        }
        if let outbound, ContinuousClock.now >= outbound.expires { self.outbound = nil }
        if lastSentDigest != digest || peerAcknowledged != digest {
            try await send(.summary(digest: digest)); lastSentDigest = digest
        }
    }
    private func receive(_ message: WorkflowSyncMessage) async throws {
        switch message {
        case let .summary(digest):
            let local = try await export().digest()
            guard !stopped else { return }
            if digest == local {
                try await send(.acknowledged(digest: local))
                if peerAcknowledged == local { publish(.synchronized(local)) }
            } else {
                peerAcknowledged = nil; publish(.synchronizing)
                if inbound == nil {
                    let round = UUID()
                    inbound = (round, nil, nil, 0, .now.advanced(by: .seconds(30)))
                    try await send(.request(round: round, after: nil))
                }
            }
        case let .request(round, after):
            if after == nil {
                if let outbound, outbound.round != round, ContinuousClock.now < outbound.expires {
                    try await send(.unavailable(round: round)); return
                }
                if outbound?.round != round {
                    let catalog = try await export()
                    guard !stopped else { return }
                    outbound = (round, WorkflowSyncSnapshot(catalog: catalog), nil, .now.advanced(by: .seconds(30)))
                }
            }
            guard let snapshot = outbound, snapshot.round == round,
                  snapshot.cursor == after, ContinuousClock.now < snapshot.expires else {
                try await send(.unavailable(round: round)); return
            }
            let page = try snapshot.snapshot.page(round: round, after: after)
            if case let .page(_, _, _, records, more) = page {
                if more { outbound = (round, snapshot.snapshot, records.last?.key, .now.advanced(by: .seconds(30))) }
                else { outbound = nil }
            }
            try await send(page)
        case let .page(round, after, digest, records, more):
            if abandonedRounds.contains(round) { return }
            guard let pending = inbound, pending.round == round, pending.cursor == after,
                  pending.digest == nil || pending.digest == digest,
                  pending.count + records.count <= WorkflowLimits.maximumRecords,
                  ContinuousClock.now < pending.expires else { throw WorkflowSyncError.unexpectedPage }
            try await merge(records)
            guard !stopped, inbound?.round == round else { return }
            if more {
                guard let cursor = records.last?.key else { throw WorkflowSyncError.unexpectedPage }
                inbound = (round, cursor, digest, pending.count + records.count, .now.advanced(by: .seconds(30)))
                try await send(.request(round: round, after: cursor))
            } else {
                inbound = nil
                let current = try await export().digest()
                guard !stopped else { return }
                if current == digest { try await send(.acknowledged(digest: current)) }
                try await send(.summary(digest: current)); lastSentDigest = current
            }
        case let .acknowledged(digest):
            let local = try await export().digest()
            guard !stopped else { return }
            if local == digest { peerAcknowledged = digest; publish(.synchronized(digest)) }
        case let .unavailable(round):
            guard inbound?.round == round else { return }
            guard abandonedRounds.count < 1024 else { throw WorkflowSyncError.unavailable }
            abandonedRounds.insert(round); inbound = nil
            publish(.unavailable)
        }
    }
}
