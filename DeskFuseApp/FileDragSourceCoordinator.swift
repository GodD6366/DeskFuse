import AppKit
import DeskFuseAppSupport
import DeskFuseCore
import Foundation

/// Source side of a cross-screen file drag: the machine the Finder drag started on. It announces the drag to the peer,
/// snapshots the files in the background, ends the local OS drag session once the pointer is captured, and releases
/// everything when the drag ends. The lifecycle is `FileDragSourceMachine`; this class only executes its effects.
@MainActor
final class FileDragSourceCoordinator {
    struct Carry {
        let summary: FileDragSummary
        let urls: [URL]
    }
    private var machine = FileDragSourceMachine()
    private weak var session: DevicesPeerSession?
    private var urls: [URL] = []
    private var ticker: Task<Void, Never>?

    var isActive: Bool { machine.isActive }
    var hasReleased: Bool { machine.hasReleased }

    /// Reads the drag pasteboard. Nil when the selection cannot travel (too many items, links, odd names).
    static func carryFromPasteboard() -> Carry? {
        let urls = FileDragPasteboard.fileURLs()
        guard !urls.isEmpty, let summary = try? FileDragPasteboard.summary(for: urls) else { return nil }
        return Carry(summary: summary, urls: urls)
    }

    /// Stage 1, before the lease request: tell the peer, so it is armed before the pressed button reaches it, and start
    /// snapshotting. False means nothing was started and the pointer must stay local.
    func start(_ carry: Carry, session: DevicesPeerSession) async -> Bool {
        guard !machine.isActive else { return false }
        do { try await session.announceFileDrag(carry.summary) }
        catch {
            DFLog.info("filedrag", "\(session.logTag) announce failed: \(error)")
            return false
        }
        self.session = session; urls = carry.urls
        session.onFileDragEnd = { [weak self] dragID, reason in self?.run(.peerEnded(dragID: dragID, reason)) }
        session.onFileDragRejected = { [weak self] dragID in self?.run(.snapshotFailed(dragID: dragID)) }
        run(.crossed(carry.summary, now: NativePairingClock.milliseconds))
        startTicker()
        return true
    }

    /// Capture of the pointer is running: end the local OS drag session so nothing is dropped at the edge.
    func captureStarted() { run(.captureStarted) }
    /// Entering the peer failed after the announce.
    func aborted() { run(.returnedLocal) }
    func buttonReleased() { run(.buttonReleased(now: NativePairingClock.milliseconds)) }
    /// Control of the peer ended (return, Esc chord, capture stop). A drag already released at the target keeps going.
    func controlEnded() {
        guard machine.isActive, !machine.hasReleased else { return }
        run(.returnedLocal)
    }
    func disconnected() { run(.disconnected) }

    private func run(_ event: FileDragSourceMachine.Event) {
        for effect in machine.handle(event) { execute(effect) }
        if !machine.isActive { ticker?.cancel(); ticker = nil }
    }

    private func execute(_ effect: FileDragSourceMachine.Effect) {
        guard let session else { return }
        switch effect {
        case .sendBegin:
            break // already sent by `start`, ahead of the lease request
        case let .prepareSnapshot(dragID):
            let urls = urls
            Task { [weak self] in
                do {
                    try await session.offerFileDragSnapshot(dragID: dragID, urls: urls)
                    self?.run(.snapshotReady(dragID: dragID, now: NativePairingClock.milliseconds))
                } catch {
                    DFLog.info("filedrag", "\(session.logTag) snapshot failed: \(error)")
                    self?.run(.snapshotFailed(dragID: dragID))
                }
            }
        case let .sendEnd(dragID, reason):
            Task { await session.endFileDrag(dragID: dragID, reason: reason, release: false) }
        case .cancelLocalDrag:
            MacDragCancel.postEscape()
        case let .releaseSnapshot(dragID):
            Task { await session.endFileDrag(dragID: dragID, reason: nil, release: true) }
        }
    }

    private func startTicker() {
        guard ticker == nil else { return }
        ticker = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(500))
                guard let self else { return }
                guard let session = self.session, session.fileDragAvailable else { self.run(.disconnected); return }
                self.run(.tick(now: NativePairingClock.milliseconds, pulling: session.isServingFileDrag))
            }
        }
    }
}
