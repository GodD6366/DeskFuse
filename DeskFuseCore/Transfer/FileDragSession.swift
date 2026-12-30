import Foundation

/// Pure lifecycle of a cross-screen file drag on the machine the files come from.
/// The app feeds it events and executes the effects; nothing here touches AppKit, the network or disk.
public struct FileDragSourceMachine: Sendable {
    /// No release within this long: the user is just holding the mouse; give up cleanly.
    public static let holdTimeoutMilliseconds: UInt64 = 180_000
    /// After the button went up the target has this long to start pulling (or report) before we give up.
    public static let releaseTimeoutMilliseconds: UInt64 = 30_000
    /// Snapshot (copy + hash) must be ready within this long of the crossing.
    public static let snapshotTimeoutMilliseconds: UInt64 = 120_000

    public enum Phase: Equatable, Sendable {
        case idle
        case preparing(UUID)
        case offered(UUID)
        public var dragID: UUID? {
            switch self { case .idle: nil; case let .preparing(id), let .offered(id): id }
        }
    }
    public enum Event: Equatable, Sendable {
        case crossed(FileDragSummary, now: UInt64)
        /// Local capture of the pointer is running: the OS drag session still held here can be ended now.
        case captureStarted
        case snapshotReady(dragID: UUID, now: UInt64)
        case snapshotFailed(dragID: UUID)
        case buttonReleased(now: UInt64)
        case peerEnded(dragID: UUID, FileDragEndReason)
        case returnedLocal
        case emergency
        case disconnected
        /// `pulling`: the peer currently has an active reader on our snapshot (large transfers keep going after the drop).
        case tick(now: UInt64, pulling: Bool)
    }
    public enum Effect: Equatable, Sendable {
        case sendBegin(FileDragSummary)
        /// Copy + hash the dragged files and offer the snapshot to the peer (reports `snapshotReady`/`snapshotFailed`).
        case prepareSnapshot(dragID: UUID)
        case sendEnd(dragID: UUID, FileDragEndReason)
        /// End the OS drag session still held on this machine (the files have moved on to the target).
        case cancelLocalDrag
        case releaseSnapshot(dragID: UUID)
    }
    public private(set) var phase: Phase = .idle
    private var startedAt: UInt64 = 0
    private var releasedAt: UInt64?
    private var lastActivity: UInt64 = 0
    public init() {}
    public var isActive: Bool { phase != .idle }
    /// The physical button already went up: the drop is happening at the target, so ending local control no longer cancels it.
    public var hasReleased: Bool { releasedAt != nil }

    public mutating func handle(_ event: Event) -> [Effect] {
        switch (phase, event) {
        case let (.idle, .crossed(summary, now)):
            phase = .preparing(summary.dragID); startedAt = now; lastActivity = now; releasedAt = nil
            return [.sendBegin(summary)]
        case let (.preparing(id), .captureStarted):
            return [.cancelLocalDrag, .prepareSnapshot(dragID: id)]
        case (_, .crossed):
            return []   // one drag at a time
        case let (.preparing(id), .snapshotReady(ready, now)) where id == ready:
            phase = .offered(id); lastActivity = now
            return []
        case let (.preparing(id), .snapshotFailed(failed)) where id == failed,
             let (.offered(id), .snapshotFailed(failed)) where id == failed:
            // Also reached when the peer refuses the offer after the snapshot was ready.
            return finish(id, reason: .failed, notifyPeer: true)
        case let (.preparing(id), .peerEnded(ended, _)) where id == ended,
             let (.offered(id), .peerEnded(ended, _)) where id == ended:
            return finish(id, reason: nil, notifyPeer: false)
        case let (.preparing(id), .buttonReleased(now)), let (.offered(id), .buttonReleased(now)):
            _ = id; releasedAt = now; lastActivity = now
            return []
        case let (.preparing(id), .returnedLocal), let (.offered(id), .returnedLocal),
             let (.preparing(id), .emergency), let (.offered(id), .emergency):
            return finish(id, reason: .cancelled, notifyPeer: true)
        case let (.preparing(id), .disconnected), let (.offered(id), .disconnected):
            return finish(id, reason: nil, notifyPeer: false)
        case let (.preparing(id), .tick(now, pulling)), let (.offered(id), .tick(now, pulling)):
            if pulling { lastActivity = now; return [] }
            if case .preparing = phase, now &- startedAt >= Self.snapshotTimeoutMilliseconds {
                return finish(id, reason: .timeout, notifyPeer: true)
            }
            if let releasedAt, case .offered = phase {
                if now &- max(releasedAt, lastActivity) >= Self.releaseTimeoutMilliseconds { return finish(id, reason: .timeout, notifyPeer: true) }
            } else if now &- startedAt >= Self.holdTimeoutMilliseconds {
                return finish(id, reason: .timeout, notifyPeer: true)
            }
            return []
        default:
            return []
        }
    }

    private mutating func finish(_ id: UUID, reason: FileDragEndReason?, notifyPeer: Bool) -> [Effect] {
        phase = .idle; releasedAt = nil
        var effects: [Effect] = []
        if notifyPeer, let reason { effects.append(.sendEnd(dragID: id, reason)) }
        effects.append(.releaseSnapshot(dragID: id))
        return effects
    }
}

/// Pure lifecycle on the machine the pointer carries the drag to.
public struct FileDragTargetMachine: Sendable {
    /// The injected mouse-down must start a drag session within this long.
    public static let armTimeoutMilliseconds: UInt64 = 3_000
    public static let holdTimeoutMilliseconds: UInt64 = 200_000
    /// After the drop is decided the snapshot offer must show up within this long.
    public static let offerTimeoutMilliseconds: UInt64 = 120_000
    /// Silence after the drop while pulling.
    public static let pullTimeoutMilliseconds: UInt64 = 60_000

    public enum Phase: Equatable, Sendable {
        case idle
        case armed(FileDragSummary)
        case dragging(FileDragSummary)
        case dropped(FileDragSummary)
        case pulling(FileDragSummary)
        public var summary: FileDragSummary? {
            switch self {
            case .idle: nil
            case let .armed(s), let .dragging(s), let .dropped(s), let .pulling(s): s
            }
        }
    }
    public enum Event: Equatable, Sendable {
        case begin(FileDragSummary, now: UInt64)
        case offer(dragID: UUID, transferID: UUID, now: UInt64)
        case sessionBegan(now: UInt64)
        case sessionFailedToBegin
        case sessionEnded(accepted: Bool, now: UInt64)
        case promiseRequested(now: UInt64)
        case pullFinished
        case pullFailed(String)
        case sourceEnded(dragID: UUID)
        case disconnected
        case tick(now: UInt64, pullProgressed: Bool)
    }
    public enum Effect: Equatable, Sendable {
        case dismissDragWindow
        case cancelSession
        case startPull(transferID: UUID)
        case cancelPull
        case notifyFailure(String)
        case sendEnd(dragID: UUID, FileDragEndReason)
    }
    public private(set) var phase: Phase = .idle
    private var offered: UUID?
    private var lastActivity: UInt64 = 0
    public init() {}
    public var isActive: Bool { phase != .idle }

    public mutating func handle(_ event: Event) -> [Effect] {
        if case let .begin(summary, now) = event {
            guard !isActive else { return [.sendEnd(dragID: summary.dragID, .cancelled)] }
            phase = .armed(summary); offered = nil; lastActivity = now
            return []
        }
        guard let summary = phase.summary else { return [] }
        switch (phase, event) {
        case let (.armed, .sessionBegan(now)):
            phase = .dragging(summary); lastActivity = now
        case (.armed, .sessionFailedToBegin):
            return finish(summary, end: .failed, error: "无法开始跨屏文件拖拽。")
        case let (_, .offer(dragID, transferID, now)) where dragID == summary.dragID && offered == nil:
            offered = transferID
            if case .dropped = phase { return pull(summary, now: now) }
        case let (.dragging, .promiseRequested(now)), let (.dragging, .sessionEnded(true, now)):
            return pull(summary, now: now)
        case (.dragging, .sessionEnded(false, _)), (.armed, .sessionEnded):
            return finish(summary, end: .cancelled)
        case (.pulling, .pullFinished):
            return finish(summary, end: .dropped)
        case let (_, .pullFailed(message)):
            return finish(summary, end: .failed, error: message)
        case let (_, .sourceEnded(dragID)) where dragID == summary.dragID:
            return finish(summary, end: nil)
        case (_, .disconnected):
            return finish(summary, end: nil)
        case let (_, .tick(now, progressed)):
            let limit: UInt64
            switch phase {
            case .idle: return []
            case .armed: limit = Self.armTimeoutMilliseconds
            case .dragging: limit = Self.holdTimeoutMilliseconds
            case .dropped: limit = Self.offerTimeoutMilliseconds
            case .pulling:
                if progressed { lastActivity = now }
                limit = Self.pullTimeoutMilliseconds
            }
            if now &- lastActivity >= limit { return finish(summary, end: .timeout, error: "文件拖拽超时，已取消。") }
        default: break
        }
        return []
    }

    private mutating func pull(_ summary: FileDragSummary, now: UInt64) -> [Effect] {
        lastActivity = now
        guard let offered else { phase = .dropped(summary); return [] }
        phase = .pulling(summary)
        return [.startPull(transferID: offered)]
    }

    private mutating func finish(_ summary: FileDragSummary, end: FileDragEndReason?, error: String? = nil) -> [Effect] {
        var effects: [Effect] = end == .dropped ? [] : [.cancelSession, .cancelPull]
        phase = .idle; offered = nil
        effects.append(.dismissDragWindow)
        if let error { effects.append(.notifyFailure(error)) }
        if let end { effects.append(.sendEnd(dragID: summary.dragID, end)) }
        return effects
    }
}
