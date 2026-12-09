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
            return [.sendBegin(summary), .prepareSnapshot(dragID: summary.dragID)]
        case (.preparing, .captureStarted), (.offered, .captureStarted):
            return [.cancelLocalDrag]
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
            if let releasedAt {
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

    public enum PullMode: Equatable, Sendable {
        /// The drop target accepted the file promise: stage, then move into the promised locations.
        case promise
        /// The drop target refused: save into Downloads and say so.
        case downloads
    }
    public enum Phase: Equatable, Sendable {
        case idle
        case armed(FileDragSummary)
        case dragging(FileDragSummary)
        /// The drop was decided; the pull starts as soon as the offer is known.
        case dropped(FileDragSummary, PullMode)
        case pulling(FileDragSummary, PullMode)
        public var summary: FileDragSummary? {
            switch self {
            case .idle: nil
            case let .armed(s), let .dragging(s), let .dropped(s, _), let .pulling(s, _): s
            }
        }
    }
    public enum Event: Equatable, Sendable {
        case begin(FileDragSummary, now: UInt64)
        case offer(dragID: UUID, transferID: UUID, now: UInt64)
        case sessionBegan(now: UInt64)
        case sessionFailedToBegin
        /// `accepted`: the destination took a drop (operation != none). `escaped`: Esc was pressed while dragging.
        case sessionEnded(accepted: Bool, escaped: Bool, now: UInt64)
        /// The drop target asked for the first promised file (the system hands over the destination).
        case promiseRequested(now: UInt64)
        case pullFinished(PullMode)
        case pullFailed(String)
        case sourceEnded(dragID: UUID, FileDragEndReason)
        case disconnected
        case tick(now: UInt64, pullProgressed: Bool)
    }
    public enum Effect: Equatable, Sendable {
        case showDragWindow(FileDragSummary)
        case dismissDragWindow
        /// Cancel the OS drag session (post Esc) so nothing is dropped.
        case cancelSession
        case startPull(dragID: UUID, transferID: UUID, mode: PullMode)
        case cancelPull(dragID: UUID)
        case notifySavedToDownloads(FileDragSummary)
        case notifyFailure(String)
        case sendEnd(dragID: UUID, FileDragEndReason)
    }
    public private(set) var phase: Phase = .idle
    public private(set) var offered: UUID?
    private var startedAt: UInt64 = 0
    private var lastActivity: UInt64 = 0
    private var droppedAt: UInt64 = 0
    public init() {}
    public var isActive: Bool { phase != .idle }

    public mutating func handle(_ event: Event) -> [Effect] {
        switch (phase, event) {
        case let (.idle, .begin(summary, now)):
            phase = .armed(summary); offered = nil; startedAt = now; lastActivity = now; droppedAt = 0
            return [.showDragWindow(summary)]
        case let (_, .begin(summary, _)):
            return [.sendEnd(dragID: summary.dragID, .cancelled)]
        case let (.armed(summary), .sessionBegan(now)):
            phase = .dragging(summary); lastActivity = now
            return []
        case let (.armed(summary), .sessionFailedToBegin):
            return finish(summary, end: .failed, effects: [.notifyFailure("无法开始跨屏文件拖拽。")])
        case let (_, .offer(dragID, transferID, now)):
            guard let summary = phase.summary, summary.dragID == dragID else { return [] }
            offered = transferID; lastActivity = now
            if case let .dropped(_, mode) = phase { return startPull(summary, mode: mode, now: now) }
            return []
        case let (.dragging(summary), .promiseRequested(now)):
            return decideDrop(summary, mode: .promise, now: now)
        case let (.dropped(summary, .downloads), .promiseRequested(now)):
            // The target app did take the promise after all (events race): the promise wins.
            return decideDrop(summary, mode: .promise, now: now, replacing: true)
        case let (.dragging(summary), .sessionEnded(accepted, escaped, now)):
            if accepted { return decideDrop(summary, mode: .promise, now: now) }
            if escaped { return finish(summary, end: .cancelled, effects: [.cancelPull(dragID: summary.dragID)]) }
            return decideDrop(summary, mode: .downloads, now: now)
        case (.armed(let summary), .sessionEnded):
            return finish(summary, end: .cancelled, effects: [])
        case let (.dropped(summary, mode), .pullFinished(done)), let (.pulling(summary, mode), .pullFinished(done)):
            _ = mode
            switch done {
            case .promise: return finish(summary, end: .dropped, effects: [])
            case .downloads: return finish(summary, end: .savedToDownloads, effects: [.notifySavedToDownloads(summary)])
            }
        case let (.dropped(summary, _), .pullFailed(message)), let (.pulling(summary, _), .pullFailed(message)),
             let (.dragging(summary), .pullFailed(message)):
            return finish(summary, end: .failed, effects: [.cancelPull(dragID: summary.dragID), .notifyFailure(message)])
        case let (phase, .sourceEnded(dragID, reason)):
            guard let summary = phase.summary, summary.dragID == dragID else { return [] }
            _ = reason
            self.phase = .idle; offered = nil
            return [.cancelPull(dragID: dragID), .cancelSession, .dismissDragWindow]
        case let (phase, .disconnected):
            guard let summary = phase.summary else { return [] }
            self.phase = .idle; offered = nil
            return [.cancelPull(dragID: summary.dragID), .cancelSession, .dismissDragWindow]
        case let (.armed(summary), .tick(now, _)):
            guard now &- startedAt >= Self.armTimeoutMilliseconds else { return [] }
            return finish(summary, end: .failed, effects: [.notifyFailure("无法开始跨屏文件拖拽。")])
        case let (.dragging(summary), .tick(now, _)):
            guard now &- lastActivity >= Self.holdTimeoutMilliseconds else { return [] }
            return finish(summary, end: .timeout, effects: [.cancelSession])
        case let (.dropped(summary, _), .tick(now, _)):
            guard now &- droppedAt >= Self.offerTimeoutMilliseconds else { return [] }
            return finish(summary, end: .timeout, effects: [.cancelPull(dragID: summary.dragID), .notifyFailure("文件还没准备好，已取消。")])
        case let (.pulling(summary, _), .tick(now, progressed)):
            if progressed { lastActivity = now; return [] }
            guard now &- lastActivity >= Self.pullTimeoutMilliseconds else { return [] }
            return finish(summary, end: .timeout, effects: [.cancelPull(dragID: summary.dragID), .notifyFailure("文件传输超时，已取消。")])
        default:
            return []
        }
    }

    private mutating func decideDrop(_ summary: FileDragSummary, mode: PullMode, now: UInt64, replacing: Bool = false) -> [Effect] {
        if case .pulling(_, let current) = phase, !replacing { _ = current; return [] }
        droppedAt = replacing ? droppedAt : now; lastActivity = now
        if let offered {
            return startPull(summary, mode: mode, now: now, transferID: offered)
        }
        phase = .dropped(summary, mode)
        return []
    }
    private mutating func startPull(_ summary: FileDragSummary, mode: PullMode, now: UInt64, transferID: UUID? = nil) -> [Effect] {
        guard let id = transferID ?? offered else { phase = .dropped(summary, mode); return [] }
        phase = .pulling(summary, mode); lastActivity = now
        return [.startPull(dragID: summary.dragID, transferID: id, mode: mode)]
    }
    private mutating func finish(_ summary: FileDragSummary, end reason: FileDragEndReason, effects: [Effect]) -> [Effect] {
        phase = .idle; offered = nil
        return effects + [.dismissDragWindow, .sendEnd(dragID: summary.dragID, reason)]
    }
}
