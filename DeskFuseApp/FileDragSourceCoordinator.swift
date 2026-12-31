import AppKit
import DeskFuseAppSupport
import DeskFuseCore
import Foundation

/// Source side of a cross-screen file drag: the machine the Finder drag started on. It announces the drag to the peer,
/// snapshots the files in the background, ends the local OS drag session once the pointer is captured, and releases
/// everything when the drag ends. The lifecycle is `FileDragSourceMachine`; this class only executes its effects.
@MainActor
final class FileDragSourceCoordinator {
    final class Carry {
        let summary: FileDragSummary
        let urls: [URL]
        private let press: UInt32
        private let board: NSPasteboard
        private let generation: Int
        private let temporary: URL?
        private let scopedURLs: [URL]
        init(urls: [URL], press: UInt32, board: NSPasteboard, generation: Int, temporary: URL? = nil) throws {
            // A drag may carry a temporary sandbox grant. Keep that grant
            // alive through the asynchronous snapshot, even after local Esc.
            let scoped = urls.filter { $0.startAccessingSecurityScopedResource() }
            do { self.summary = try FileDragPasteboard.summary(for: urls) }
            catch {
                scoped.forEach { $0.stopAccessingSecurityScopedResource() }
                throw error
            }
            self.scopedURLs = scoped
            self.urls = urls
            self.press = press
            self.board = board
            self.generation = generation
            self.temporary = temporary
        }
        // Keep AppKit's destination live through the peer preflight. Ordering
        // it out as soon as URLs were read ends the native interaction early.
        @MainActor var sourcePanel: NSPanel?
        @MainActor func dismissProbe() {
            sourcePanel?.orderOut(nil)
            sourcePanel = nil
        }

        /// A later press can be a window drag with the previous file still on the drag pasteboard.
        @MainActor func isCurrent(forwardsFn: Bool) -> Bool {
            invalidReason(forwardsFn: forwardsFn) == nil
        }
        @MainActor func invalidReason(forwardsFn: Bool) -> String? {
            guard (sourcePanel?.contentView as? FileDragEdgeProbe)?.sessionIsCurrent != false else { return "native-changed" }
            guard board.changeCount == generation else { return "board-changed" }
            guard CGEventSource.counterForEventType(.hidSystemState, eventType: .leftMouseDown) == press else { return "press-changed" }
            guard CGEventSource.buttonState(.hidSystemState, button: .left) else { return "press-ended" }
            guard !MacInputCapture.hasBlockingHeldControls(forwardsFn: forwardsFn, allowingButtons: [FileDragGate.leftButton]) else { return "controls-held" }
            return nil
        }
        deinit {
            scopedURLs.forEach { $0.stopAccessingSecurityScopedResource() }
            if let temporary { FileDragStaging.remove(temporary) }
        }
    }
    private var machine = FileDragSourceMachine()
    private weak var session: DevicesPeerSession?
    private var carry: Carry?
    private weak var heldCapture: MacInputCapture?
    private var ticker: Task<Void, Never>?
    private var receivedSnapshot = false
    private var queueGraceUntil: UInt64 = 0

    var isActive: Bool { machine.isActive }
    var hasReleased: Bool { machine.hasReleased }
    var dragID: UUID? { machine.phase.dragID }

    // A clamped pointer can report the same refusal on every motion. Keep
    // the hardware counter local and generate a random tag only at the edge.
    private var tracedPress: UInt32?
    private var attempt = ""
    private var tracedEvents: Set<String> = []
    func traceEdge(_ press: UInt32, _ event: String, _ detail: String, dragID: UUID? = nil, warning: Bool = false) {
        if event == "routing-blocked", machine.isActive, tracedPress == press { return }
        if tracedPress != press {
            tracedPress = press
            attempt = DFLog.tag(UUID().uuidString)
            tracedEvents.removeAll()
        }
        guard event == "handoff" || tracedEvents.insert(event + " " + detail).inserted else { return }
        DFLog.fileDrag(.source, dragID, event, "attempt=\(attempt) \(detail)", warning: warning)
    }

    /// Last edge attempt only. Do not include file names, paths, or pasteboard data.
    enum Stage: String {
        case idle, controlsHeld, peerUnavailable, probing, noDragDetected, nativeDragNotAccepted
        case readFailed, identified, busy, announcing, waitingForInput, peerDeclined, inputStarted
    }
    var lastStage: Stage = .idle

    /// Do not attribute a drag board changed by another button or injected
    /// drag to the next local click, even if the physical left count matches.
    private struct PressCounters: Equatable {
        var physical = CGEventSource.counterForEventType(.hidSystemState, eventType: .leftMouseDown)
        var left = CGEventSource.counterForEventType(.combinedSessionState, eventType: .leftMouseDown)
        let up = CGEventSource.counterForEventType(.combinedSessionState, eventType: .leftMouseUp)
        let right = CGEventSource.counterForEventType(.combinedSessionState, eventType: .rightMouseDown)
        let other = CGEventSource.counterForEventType(.combinedSessionState, eventType: .otherMouseDown)
    }

    // Store only a generation, never a file URL or the general clipboard.
    private var idleBaseline: (next: PressCounters, at: UInt64, value: FileDragBaseline)?
    private var nextIdleSample: UInt64 = 0
    private var observedPress: (id: UInt32, value: FileDragBaseline, source: String)?
    private var nativeOnlyPress: UInt32?
    private var lastProbe: UInt32?
    private var lastUnavailablePress: UInt32?
    private var failedPress: UInt32?

    func observeIdle(force: Bool = false) {
        let now = NativePairingClock.milliseconds
        // A queued idle sample can run after the physical press. Never destroy
        // its pre-press baseline until a new idle snapshot is consistent.
        guard force || now >= nextIdleSample else { return }
        nextIdleSample = now + 250
        var counters = PressCounters()
        guard DevicesModel.heldMouseButtons().isEmpty,
              !CGEventSource.buttonState(.combinedSessionState, button: .left) else { return }
        var baseline = FileDragBaseline()
        baseline.observe(anyButtonDown: false, changeCount: FileDragPasteboard.board.changeCount)
        guard counters == PressCounters(), DevicesModel.heldMouseButtons().isEmpty else { return }
        counters.physical &+= 1
        counters.left &+= 1
        idleBaseline = (counters, now, baseline)
    }

    func bindIdleBaseline(to press: UInt32) {
        guard nativeOnlyPress != press,
              let idleBaseline, idleBaseline.next.physical == press,
              NativePairingClock.milliseconds <= idleBaseline.at + 3_000,
              idleBaseline.next == PressCounters() else { return }
        self.idleBaseline = nil
        nextIdleSample = 0
        // The main-queue down callback can run after Finder has populated
        // the board. Freeze the last pre-press count before it can be replaced.
        observedPress = (press, idleBaseline.value, "idle")
    }

    func observePress(_ press: UInt32) {
        guard CGEventSource.counterForEventType(.hidSystemState, eventType: .leftMouseDown) == press,
              CGEventSource.buttonState(.hidSystemState, button: .left) else { return }
        bindIdleBaseline(to: press)
        guard observedPress?.id != press, nativeOnlyPress != press else { return }
        var baseline = FileDragBaseline()
        baseline.observe(anyButtonDown: false, changeCount: FileDragPasteboard.board.changeCount)
        guard CGEventSource.counterForEventType(.hidSystemState, eventType: .leftMouseDown) == press,
              CGEventSource.buttonState(.hidSystemState, button: .left) else { return }
        observedPress = (press, baseline, "down")
    }

    private func baseline(for press: UInt32) -> FileDragBaseline? {
        guard nativeOnlyPress != press, let observedPress, observedPress.id == press else { return nil }
        return observedPress.value
    }

    private func baselineSource(for press: UInt32) -> String {
        if nativeOnlyPress == press { return "native-only" }
        guard let observedPress, observedPress.id == press else { return "none" }
        return observedPress.source
    }

    func reportUnavailable(at edge: FileDragEdge, press: UInt32, reason: String) {
        guard lastUnavailablePress != press, edge.containsPointer(inset: 2) else { return }
        lastUnavailablePress = press
        lastStage = .peerUnavailable
        traceEdge(press, "edge-blocked", "reason=\(reason)")
    }

    private func readable(_ selection: Carry, forwardsFn: Bool) async throws -> Bool {
        guard selection.isCurrent(forwardsFn: forwardsFn), !Task.isCancelled else { return false }
        let check = Task.detached(priority: .userInitiated) { [urls = selection.urls] in
            try TransferSourceStore.checkDragAccess(urls)
        }
        try await withTaskCancellationHandler {
            try await check.value
        } onCancel: {
            check.cancel()
        }
        return !Task.isCancelled && selection.isCurrent(forwardsFn: forwardsFn)
    }

    /// Without a baseline bound to this press, only AppKit may identify the drag.
    func carryAtEdge(_ edge: FileDragEdge, press: UInt32, draggedEvent: Bool, forwardsFn: Bool) async throws -> Carry? {
        guard failedPress != press, CGEventSource.counterForEventType(.hidSystemState, eventType: .leftMouseDown) == press,
              CGEventSource.buttonState(.hidSystemState, button: .left) else { return nil }
        let view = FileDragEdgeProbe(edge: edge, press: press)
        let panel = view.show()
        var handedOff = false
        defer {
            // Further pushes of this press must not revive stale named content
            // after AppKit has explicitly rejected or ended the drag.
            if view.receivedNativeEvent {
                nativeOnlyPress = press
                if observedPress?.id == press { observedPress = nil }
            }
            if !handedOff { panel.orderOut(nil) }
        }
        guard await view.waitForEdge() else { return nil }
        bindIdleBaseline(to: press)
        let firstProbe = lastProbe != press
        lastProbe = press
        lastStage = .probing
        let origin = baselineSource(for: press)
        traceEdge(press, "edge-reached", "baseline=\(baseline(for: press) != nil) origin=\(origin) sample=\(draggedEvent ? "drag" : "move")")
        do {
            let selection = try await view.read(baseline: {
                self.bindIdleBaseline(to: press)
                return self.baseline(for: press)
            }, reportFailure: firstProbe) { carry in
                try await self.readable(carry, forwardsFn: forwardsFn)
            }
            guard let selection else {
                lastStage = view.receivedNativeEvent ? .nativeDragNotAccepted : .noDragDetected
                traceEdge(press, "probe-stopped", "reason=\(view.stopReason) native=\(view.receivedNativeEvent) " +
                          "origin=\(baselineSource(for: press)) changed=\(view.sawBoardChange)")
                return nil
            }
            traceEdge(press, "probe-read", "native=\(view.receivedNativeEvent) origin=\(baselineSource(for: press))")
            lastStage = .identified
            selection.sourcePanel = panel
            handedOff = true
            return selection
        } catch {
            // A denied press can produce hundreds of further clamped moves.
            traceEdge(press, "probe-failed", "denied=\(FileDragPasteboard.isAccessDenied(error)) code=\((error as NSError).code)", warning: true)
            if !Task.isCancelled { failedPress = press; lastStage = .readFailed }
            throw error
        }
    }

    /// Nil when no usable payload is present. Preserve errors for an identified file selection.
    static func carryFromPasteboard(press: UInt32, board: NSPasteboard = FileDragPasteboard.board) throws -> Carry? {
        let generation = board.changeCount
        let urls = FileDragPasteboard.fileURLs(board)
        if !urls.isEmpty { return try Carry(urls: urls, press: press, board: board, generation: generation) }
        // A file's alternate representation may be its path or a thumbnail.
        guard !FileDragPasteboard.hasFileURLs(board) else { return nil }
        // No general clipboard reads or writes. A pure content drag travels
        // through the same verified, copy-only path as an ordinary file.
        guard board.pasteboardItems?.count == 1,
              let type = board.availableType(from: [.png, .tiff, .string]) else { return nil }
        let data: Data
        let name: String
        if type == .string {
            guard let text = board.string(forType: type), !text.isEmpty, text.utf8.count <= 1_048_576 else { return nil }
            data = Data(text.utf8)
            name = "拖入的文本.txt"
        } else {
            guard let image = board.data(forType: type), !image.isEmpty, image.count <= 16_777_216 else { return nil }
            data = image
            name = type == .png ? "拖入的图片.png" : "拖入的图片.tiff"
        }
        guard generation == board.changeCount, let directory = try? FileDragStaging.makeStagingDirectory() else { return nil }
        do {
            let file = directory.appendingPathComponent(name)
            try data.write(to: file, options: .withoutOverwriting)
            return try Carry(urls: [file], press: press, board: board, generation: generation, temporary: directory)
        } catch {
            FileDragStaging.remove(directory)
            return nil
        }
    }

    func remoteEnded(dragID: UUID, reason: FileDragEndReason) {
        guard machine.phase.dragID == dragID else { return }
        DFLog.fileDrag(.source, dragID, "peer-ended", "reason=\(reason) released=\(machine.hasReleased)")
        if reason == .cancelled, heldCapture == nil, !machine.hasReleased {
            lastStage = .peerDeclined
            FileDragToast.show("对方暂时无法接收拖放，请检查键鼠共享和文件接收状态。")
        }
        run(.peerEnded(dragID: dragID, reason))
    }

    func snapshotRejected(dragID: UUID) {
        guard machine.phase.dragID == dragID else { return }
        DFLog.fileDrag(.source, dragID, "snapshot-rejected", warning: true)
        FileDragToast.show("对方未接收这批文件，请检查对方的文件接收状态。")
        run(.snapshotFailed(dragID: dragID))
    }

    func snapshotReceived(dragID: UUID) {
        guard machine.phase.dragID == dragID else { return }
        if !receivedSnapshot { DFLog.fileDrag(.source, dragID, "snapshot-received", "released=\(machine.hasReleased)") }
        receivedSnapshot = true
        if machine.hasReleased { retireSource() }
    }

    func start(_ carry: Carry, session: DevicesPeerSession) async -> Bool {
        let id = carry.summary.dragID
        guard !machine.isActive else {
            DFLog.fileDrag(.source, id, "announce-blocked", "reason=active")
            return false
        }
        guard session.canStartFileDrag else {
            DFLog.fileDrag(.source, id, "announce-blocked", "reason=busy pending=\(session.fileDragPendingCount) held=\(session.hasHeldFileDrag)")
            failedPress = lastProbe
            lastStage = .busy
            FileDragToast.show("前几批文件仍在传输，请稍后再拖。")
            return false
        }
        self.session = session; self.carry = carry
        lastStage = .announcing
        DFLog.fileDrag(.source, id, "announce", "pending=\(session.fileDragPendingCount)")
        run(.crossed(carry.summary, now: NativePairingClock.milliseconds))
        do { try await session.announceFileDrag(carry.summary, source: self) }
        catch {
            DFLog.fileDrag(.source, id, "announce-failed", "code=\((error as NSError).code)", warning: true)
            if machine.phase.dragID == carry.summary.dragID {
                retireSource()
                FileDragToast.show("无法连接对方的文件传输通道，请稍后重试。")
            }
            return false
        }
        guard machine.phase.dragID == carry.summary.dragID else { return false }
        lastStage = .waitingForInput
        DFLog.fileDrag(.source, id, "announced")
        startTicker()
        return true
    }

    /// Capture of the pointer is running: end the local OS drag session so nothing is dropped at the edge.
    func captureStarted(_ capture: MacInputCapture, for expected: Carry) -> Bool {
        guard carry === expected, capture.buffer.claimDragHandoff() else { return false }
        heldCapture = capture
        run(.captureStarted)
        return machine.isActive
    }
    /// Entering the peer failed after the announce.
    func aborted() { run(.returnedLocal) }
    /// Only the peer session retains a released batch. A press can already have
    /// reached the edge monitor before capture drains the previous mouse-up.
    func releaseButtonAndResumeProbing() -> FileDragSourceCoordinator {
        DFLog.fileDrag(.source, dragID, "button-released", "received=\(receivedSnapshot)")
        heldCapture = nil
        let now = NativePairingClock.milliseconds
        queueGraceUntil = now + FileDragTargetMachine.pullTimeoutMilliseconds
        run(.buttonReleased(now: now))
        if receivedSnapshot { retireSource() }
        let next = FileDragSourceCoordinator()
        next.idleBaseline = idleBaseline
        next.nextIdleSample = nextIdleSample
        next.observedPress = observedPress
        next.nativeOnlyPress = nativeOnlyPress
        next.tracedPress = tracedPress
        next.attempt = attempt
        next.tracedEvents = tracedEvents
        next.lastStage = lastStage
        return next
    }
    /// Control of the peer ended (return, Esc chord, capture stop). A drag already released at the target keeps going.
    func controlEnded() {
        guard machine.isActive, !machine.hasReleased else { return }
        DFLog.fileDrag(.source, dragID, "control-ended", "released=false")
        heldCapture = nil
        run(.returnedLocal)
    }
    /// Local-only teardown. A verified receipt and physical release let us
    /// discard the snapshot without claiming or signalling a native drop.
    func retireSource() { run(.disconnected) }

    private func run(_ event: FileDragSourceMachine.Event) {
        for effect in machine.handle(event) { execute(effect) }
        if !machine.isActive {
            // Refusal, timeout or a failed snapshot must not leave ordinary remote
            // mouse motion running with the carried left button still held.
            heldCapture?.stop(); heldCapture = nil
            ticker?.cancel(); ticker = nil; carry = nil
            receivedSnapshot = false; queueGraceUntil = 0
        }
    }

    private func execute(_ effect: FileDragSourceMachine.Effect) {
        guard let session else { return }
        switch effect {
        case .sendBegin:
            break // sent by `start`, ahead of the lease request
        case let .prepareSnapshot(dragID):
            guard let carry else { return }
            Task { [weak self] in
                guard self?.carry === carry else { return }
                DFLog.fileDrag(.source, dragID, "snapshot-preparing")
                do {
                    defer { withExtendedLifetime(carry) {} }
                    try await session.offerFileDragSnapshot(dragID: dragID, urls: carry.urls)
                    guard self?.machine.phase.dragID == dragID else { return }
                    DFLog.fileDrag(.source, dragID, "snapshot-offered")
                    if session.coordinator?.fileDragAccessIssue == .read { session.coordinator?.fileDragAccessIssue = nil }
                    self?.run(.snapshotReady(dragID: dragID, now: NativePairingClock.milliseconds))
                } catch {
                    guard self?.machine.phase.dragID == dragID else { return }
                    DFLog.fileDrag(.source, dragID, "snapshot-failed", "denied=\(FileDragPasteboard.isAccessDenied(error)) code=\((error as NSError).code)", warning: true)
                    session.coordinator?.reportDragReadFailure(error)
                    self?.run(.snapshotFailed(dragID: dragID))
                }
            }
        case let .sendEnd(dragID, reason):
            DFLog.fileDrag(.source, dragID, "end", "reason=\(reason)", warning: reason == .timeout)
            session.sendFileDragEnd(dragID: dragID, source: self, reason: reason)
        case .cancelLocalDrag:
            if !MacDragCancel.postEscape() {
                DFLog.fileDrag(.source, dragID, "local-cancel-failed", warning: true)
                aborted()
            }
        case let .releaseSnapshot(dragID):
            session.releaseFileDrag(dragID: dragID, source: self)
            DFLog.fileDrag(.source, dragID, "retired", "received=\(receivedSnapshot) pending=\(session.fileDragPendingCount)")
        }
    }

    private func startTicker() {
        guard ticker == nil else { return }
        ticker = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(500))
                guard !Task.isCancelled, let self, let dragID = self.machine.phase.dragID else { return }
                guard let session = self.session, session.fileDragAvailable else {
                    DFLog.fileDrag(.source, dragID, "channel-lost", warning: true)
                    self.retireSource()
                    return
                }
                let now = NativePairingClock.milliseconds
                // The peer queues downloads. A prior batch can buy a bounded
                // wait for a released offer, never renew an unrelated hold.
                let allowQueued = now < self.queueGraceUntil && self.machine.phase == .offered(dragID)
                self.run(.tick(now: now, pulling: session.isServingFileDrag(dragID, allowQueued: allowQueued)))
            }
        }
    }
}
