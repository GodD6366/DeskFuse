import AppKit
import DeskFuseAppSupport
import DeskFuseCore
import Foundation
import os
import SwiftUI
import UniformTypeIdentifiers

/// A peer may have one live pointer drag and several already accepted
/// deliveries. Finder may request a promised write after the pointer left.
@MainActor
final class FileDragTargetCoordinator {
    private weak var files: TransferConnection?
    private var batches: [UUID: FileDragTargetBatch] = [:]
    fileprivate var foreground: FileDragTargetBatch? { batches.values.first { $0.ownsPointer } }
    var isActive: Bool { foreground != nil }
    var pendingCount: Int { batches.count }
    var admissionFailure: (_ accepted: Bool) -> String? = { _ in "unavailable" }
    var onDismiss: (UUID) -> Void = { _ in }
    var onDestinationAccess: (Bool) -> Void = { _ in }

    func attach(_ connection: TransferConnection) {
        files = connection
        connection.onDragBegin = { [weak self] summary in self?.begin(summary) }
        connection.dragAdmitted = { [weak self] id, manifest in
            guard let batch = self?.batches[id] else {
                DFLog.fileDrag(.target, id, "offer-rejected", "reason=unknown-drag", warning: true)
                return false
            }
            return batch.admits(manifest)
        }
        connection.onDragOffer = { [weak self] id, transfer in
            self?.batches[id]?.offerArrived(dragID: id, transferID: transfer)
        }
    }

    private func begin(_ summary: FileDragSummary) {
        let id = summary.dragID
        guard let files else {
            DFLog.fileDrag(.target, id, "begin-rejected", "reason=disconnected", warning: true)
            return
        }
        guard batches[id] == nil else {
            DFLog.fileDrag(.target, id, "begin-ignored", "reason=duplicate")
            return
        }
        // A verified URL drop can still get a late Finder promise request.
        // It no longer occupies a transfer slot while its delegate stays alive.
        let rejection: String?
        if foreground != nil { rejection = "pointer-busy" }
        else if batches.count >= 16 { rejection = "batch-limit" }
        else if batches.values.lazy.filter({ !$0.awaitingLatePromise }).count >= 4 { rejection = "transfer-limit" }
        else { rejection = admissionFailure(false) }
        if let rejection {
            DFLog.fileDrag(.target, id, "begin-rejected", "reason=\(rejection) pending=\(pendingCount)", warning: true)
            Task { try? await files.endDrag(dragID: id, reason: .cancelled) }
            return
        }
        let batch = FileDragTargetBatch(dragID: id, files: files, owner: self)
        batches[id] = batch
        batch.begin(summary)
    }

    fileprivate func finished(_ batch: FileDragTargetBatch, id: UUID) {
        if batches[id] === batch {
            batches[id] = nil
            DFLog.fileDrag(.target, id, "retired", "pending=\(pendingCount)")
        }
    }

    func prepare(for lease: InputLease) async -> Bool {
        guard let batch = foreground else { return true }
        return await batch.prepare(for: lease)
    }

    func admitEntry(lease: InputLease, dragAnchor: InputAnchor?) -> Bool {
        guard let foreground else {
            if dragAnchor != nil { DFLog.fileDrag(.target, nil, "entry-rejected", "reason=no-announcement", warning: true) }
            return dragAnchor == nil
        }
        return foreground.admitEntry(lease: lease, dragAnchor: dragAnchor)
    }

    func willRelease(leaseID: UUID) { foreground?.willRelease(leaseID: leaseID) }
    func leaseEnded() { foreground?.leaseEnded() }

    func remoteEnded(dragID: UUID, reason: FileDragEndReason) {
        guard let batch = batches[dragID] else {
            // A released source may already have retired on the transfer receipt.
            DFLog.fileDrag(.local, dragID, "end-without-batch", "reason=\(reason)")
            return
        }
        batch.remoteEnded(dragID: dragID, reason: reason)
    }

    func cancelForEmergencyPause() {
        for batch in Array(batches.values) { batch.disconnected(reason: "emergency-pause") }
    }

    func disconnected() {
        for batch in Array(batches.values) { batch.disconnected(reason: "disconnected") }
        files = nil
    }
}

/// All AppKit delegates, promises, tasks and temporary files belong to one drag ID.
@MainActor
private final class FileDragTargetBatch: NSObject {
    // The machine clears its summary before emitting terminal cleanup effects.
    private let dragID: UUID
    private weak var owner: FileDragTargetCoordinator?
    init(dragID: UUID, files: TransferConnection, owner: FileDragTargetCoordinator) {
        self.dragID = dragID
        self.files = files
        self.owner = owner
        super.init()
    }

    private var machine = FileDragTargetMachine()
    private weak var files: TransferConnection?
    private var panel: FileDragPanel?
    private var ticker: Task<Void, Never>?
    private var downloadTask: Task<Void, Never>?
    private var graceTask: Task<Void, Never>?
    private var staging: URL?
    private var transferID: UUID?
    private var pendingEvent: NSEvent?
    private var promiseDeadline: Task<Void, Never>?
    private var releaseQueued = false
    private var usingFileURLs = false
    private var sessionActive = false
    var ownsPointer: Bool { sessionActive || (machine.isActive && !hasAcceptedDrop) }
    private var writing: Task<Void, any Error>?
    private var writingIndex: Int?
    var awaitingLatePromise: Bool { acceptedSession && pullDone && graceTask != nil && writing == nil }
    private var pullDone = false
    private var lastReceived: UInt64 = 0
    private var lastQueueBytes: UInt64 = 0
    private var queueGraceUntil: UInt64?
    private struct Promise { let url: URL; let completion: @Sendable (Error?) -> Void }
    // AppKit can request a write after the native dragging session has ended.
    private var providers: [FileDragProvider] = []
    private var acceptedSession = false
    private var promises: [Int: Promise] = [:]
    private var delivered: Set<Int> = []
    private var admissionFailure: String? {
        guard let owner else { return "owner-unavailable" }
        return owner.admissionFailure(hasAcceptedDrop)
    }

    func admits(_ manifest: TransferManifest) -> Bool {
        func reject(_ reason: String) -> Bool {
            DFLog.fileDrag(.target, dragID, "offer-rejected", "reason=\(reason)", warning: true)
            return false
        }
        if let admissionFailure { return reject(admissionFailure) }
        guard transferID == nil || transferID == manifest.transferID else { return reject("transfer-mismatch") }
        guard let summary = machine.phase.summary else { return reject("inactive") }
        let roots = manifest.entries.filter { !$0.path.contains("/") }
        guard roots.count == summary.items.count else { return reject("root-count") }
        guard summary.items.allSatisfy({ item in
            roots.contains { $0.path == item.name && ($0.kind == .directory) == item.isDirectory }
        }) else { return reject("root-mismatch") }
        return true
    }

    /// The main connection went away: nothing may stay held or half delivered.
    func disconnected(reason: String) {
        run(.disconnected, reason: reason)
        files = nil
    }

    var hasAcceptedDrop: Bool {
        switch machine.phase {
        case .dropped, .pulling: true
        default: false
        }
    }

    // MARK: Events

    func remoteEnded(dragID: UUID, reason: FileDragEndReason) {
        run(.sourceEnded(dragID: dragID), reason: "peer-\(reason)")
    }

    func begin(_ summary: FileDragSummary) {
        DFLog.fileDrag(.target, dragID, "begin", "items=\(summary.items.count) pending=\(owner?.pendingCount ?? 0)")
        run(.begin(summary, now: NativePairingClock.milliseconds))
    }

    func offerArrived(dragID: UUID, transferID: UUID) {
        guard machine.phase.summary?.dragID == dragID else { return }
        self.transferID = transferID
        DFLog.fileDrag(.target, dragID, "offer-received", "session=\(sessionActive) accepted=\(hasAcceptedDrop)")
        run(.offer(dragID: dragID, transferID: transferID, now: NativePairingClock.milliseconds))
        prefetchIfReady()
    }

    /// Only a pending drag needs a host. Enter supplies the exact press point later.
    func prepare(for lease: InputLease) async -> Bool {
        guard case let .armed(summary) = machine.phase else { return true }
        guard panel == nil else { return rejectEntry("host-busy") }
        if let admissionFailure { return rejectEntry(admissionFailure) }
        guard let display = UInt32(lease.displayID), let screen = NSScreen.screens.first(where: {
                  ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == display
              }) else { return rejectEntry("host-unavailable") }
        let host = FileDragPanel(screen: screen, leaseID: lease.id, coordinator: self)
        panel = host
        host.orderFrontRegardless()
        // orderFrontRegardless can return while clicks still go to the app below.
        // Probe the full-screen panel without moving the pointer or posting input.
        let rect = CGDisplayBounds(display)
        let probe = InputAnchor(x: rect.midX, y: rect.midY)
        let deadline = ContinuousClock.now.advanced(by: .milliseconds(120))
        while !Task.isCancelled {
            guard panel === host, case let .armed(current) = machine.phase, current.dragID == summary.dragID else {
                DFLog.fileDrag(.target, dragID, "host-aborted", "reason=superseded")
                return false
            }
            if let admissionFailure { return rejectEntry(admissionFailure) }
            guard ContinuousClock.now < deadline else { return rejectEntry("host-timeout") }
            if host.pressPoint(at: probe, display: display) != nil {
                DFLog.fileDrag(.target, dragID, "host-ready", "lease=\(DFLog.tag(lease.id.uuidString))")
                return true
            }
            do { try await Task.sleep(for: .milliseconds(5)) } catch { break }
        }
        DFLog.fileDrag(.target, dragID, "host-aborted", "reason=cancelled")
        return false
    }

    func leaseEnded() {
        guard panel != nil else { return }
        if !hasAcceptedDrop { run(.disconnected, reason: "lease-ended") }
    }

    func admitEntry(lease: InputLease, dragAnchor: InputAnchor?) -> Bool {
        guard case .armed = machine.phase else {
            if dragAnchor != nil { DFLog.fileDrag(.target, dragID, "entry-rejected", "reason=not-armed", warning: true) }
            return dragAnchor == nil
        }
        let now = NativePairingClock.milliseconds
        guard let dragAnchor else {
            // A cancelled preflight must not intercept an ordinary crossing.
            run(.sessionEnded(accepted: false, now: now), reason: "ordinary-entry")
            return true
        }
        run(.tick(now: now, pullProgressed: false))
        guard case .armed = machine.phase else { return rejectEntry("expired") }
        if let admissionFailure { return rejectEntry(admissionFailure) }
        guard let panel else { return rejectEntry("host-missing") }
        guard panel.leaseID == lease.id else { return rejectEntry("lease-mismatch") }
        guard panel.expectedPress == nil, pendingEvent == nil else { return rejectEntry("entry-pending") }
        guard !CGEventSource.buttonState(.hidSystemState, button: .left) else { return rejectEntry("local-press") }
        guard let display = UInt32(lease.displayID), let point = panel.pressPoint(at: dragAnchor, display: display) else {
            return rejectEntry("host-not-hit")
        }
        panel.expectedPress = point
        DFLog.fileDrag(.target, dragID, "entry-admitted", "lease=\(DFLog.tag(lease.id.uuidString))")
        return true
    }

    private func rejectEntry(_ reason: String) -> Bool {
        DFLog.fileDrag(.target, dragID, "entry-rejected", "reason=\(reason)", warning: true)
        run(.sessionFailedToBegin, reason: reason)
        return false
    }

    fileprivate func startDrag(in view: FileDragHostView, event: NSEvent) {
        // A second press must never inherit the previous gesture's files.
        if pendingEvent != nil {
            cancelPendingDrag(reason: "host-new-press")
            return
        }
        guard let panel, let expected = panel.expectedPress, view.window === panel, event.window === panel else {
            DFLog.fileDrag(.target, dragID, "press-ignored", "reason=unexpected-host", warning: true)
            return
        }
        // Other event taps can replace the marker while keeping the injector's
        // PID. Never consume the pending press for an unrelated physical click.
        guard event.type == .leftMouseDown, let cg = event.cgEvent,
              MacSyntheticInput.isSynthetic(userData: cg.getIntegerValueField(.eventSourceUserData),
                                            sourcePID: cg.getIntegerValueField(.eventSourceUnixProcessID)) else {
            DFLog.fileDrag(.target, dragID, "press-ignored", "reason=unrecognized-source", warning: true)
            return
        }
        // A PID alone could identify another click generated by this app.
        // Allow point rounding, but only accept that fallback at this entry.
        if cg.getIntegerValueField(.eventSourceUserData) != MacSyntheticInput.marker {
            guard abs(cg.location.x - expected.x) <= 1, abs(cg.location.y - expected.y) <= 1 else {
                DFLog.fileDrag(.target, dragID, "press-ignored", "reason=anchor-mismatch", warning: true)
                return
            }
        }
        panel.expectedPress = nil
        guard case let .armed(summary) = machine.phase else { _ = rejectEntry("not-armed"); return }
        if let admissionFailure { _ = rejectEntry(admissionFailure); return }
        // Some attachment fields inspect only the initial drag items. Give a
        // fast transfer a chance to supply real NSURL writers on the first pass.
        // The panel continues receiving motion; never wait on the input thread.
        pendingEvent = event
        if releaseQueued { beginNativeDrag(reason: "release"); return }
        view.showPreview(for: summary.items[0], at: event)
        DFLog.fileDrag(.target, dragID, "press-confirmed", "offer=\(transferID != nil)")
        promiseDeadline = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(350)) } catch { return }
            self?.beginNativeDrag(reason: "deadline")
        }
        prefetchIfReady()
    }

    fileprivate func trackDrag(_ event: NSEvent) {
        guard pendingEvent != nil, let panel, event.window === panel, let cg = event.cgEvent,
              MacSyntheticInput.isSynthetic(userData: cg.getIntegerValueField(.eventSourceUserData),
                                            sourcePID: cg.getIntegerValueField(.eventSourceUnixProcessID)) else { return }
        pendingEvent = event
        (panel.contentView as? FileDragHostView)?.movePreview(to: event)
    }

    func willRelease(leaseID: UUID) {
        guard panel?.leaseID == leaseID, case .armed = machine.phase else { return }
        // The press may still be in the AppKit event queue. In either order
        // start immediately, without delaying or synthesizing another release.
        releaseQueued = true
        beginNativeDrag(reason: "release")
    }

    fileprivate func cancelPendingDrag(reason: String) {
        guard pendingEvent != nil else { return }
        run(.sessionEnded(accepted: false, now: NativePairingClock.milliseconds), reason: reason)
    }

    private func clearPendingDrag() {
        promiseDeadline?.cancel()
        promiseDeadline = nil
        pendingEvent = nil
        (panel?.contentView as? FileDragHostView)?.hidePreview()
    }

    private func beginNativeDrag(urls: [URL]? = nil, reason: String) {
        guard let event = pendingEvent, case let .armed(summary) = machine.phase else { return }
        clearPendingDrag()
        guard let panel, let view = panel.contentView as? FileDragHostView,
              view.window === panel, event.window === panel else { _ = rejectEntry("host-missing"); return }
        if let admissionFailure { _ = rejectEntry(admissionFailure); return }
        usingFileURLs = urls != nil
        let items = summary.items.enumerated().map { index, item -> NSDraggingItem in
            let type = item.dragType
            let dragItem: NSDraggingItem
            if let urls {
                dragItem = NSDraggingItem(pasteboardWriter: urls[index] as NSURL)
            } else {
                let delegate = FileDragPromise(name: item.name) { [weak self] url, completion in
                    guard let self, self.machine.phase.summary?.dragID == summary.dragID else {
                        DFLog.fileDrag(.target, summary.dragID, "promise-rejected", "index=\(index) reason=inactive", warning: true)
                        completion.call(FileDragError.notActive); return
                    }
                    self.promiseRequested(index: index, url: url) { completion.call($0) }
                }
                let provider = FileDragProvider(fileType: type.identifier, delegate: delegate)
                provider.setLogContext(dragID: summary.dragID, index: index)
                provider.userInfo = delegate
                providers.append(provider)
                dragItem = NSDraggingItem(pasteboardWriter: provider)
            }
            dragItem.setDraggingFrame(view.iconFrame(at: event, index: index), contents: NSWorkspace.shared.icon(for: type))
            return dragItem
        }
        DFLog.fileDrag(.target, dragID, "native-start",
                       "items=\(items.count) mode=\(usingFileURLs ? "file-url" : "promise") reason=\(reason)")
        let session = view.beginDraggingSession(with: items, event: event, source: view)
        session.animatesToStartingPositionsOnCancelOrFail = false
        session.draggingFormation = .pile
    }

    fileprivate func sessionBegan(in view: FileDragHostView, at screenPoint: NSPoint) {
        guard let panel, view.window === panel, case .armed = machine.phase else { return }
        // Only expose the destination once AppKit owns this exact drag.
        panel.ignoresMouseEvents = true
        panel.setFrame(NSRect(x: screenPoint.x, y: screenPoint.y, width: 1, height: 1), display: false)
        sessionActive = true
        DFLog.fileDrag(.target, dragID, "native-began", "offer=\(transferID != nil)")
        run(.sessionBegan(now: NativePairingClock.milliseconds))
        prefetchIfReady()
    }

    // An offer or Enter alone cannot start a download. AppKit must have
    // delivered the authenticated press to this lease's host first.
    private func prefetchIfReady() {
        guard pendingEvent != nil || sessionActive, let transferID, downloadTask == nil else { return }
        if let admissionFailure {
            DFLog.fileDrag(.target, dragID, "prefetch-rejected", "reason=\(admissionFailure)", warning: true)
            return
        }
        DFLog.fileDrag(.target, dragID, "prefetch-start")
        startPull(transferID: transferID)
    }

    fileprivate func sessionEnded(in view: FileDragHostView, operation: NSDragOperation) {
        guard let panel, view.window === panel else { return }
        let earlyRead = providers.contains { $0.requestedBeforeReady }
        sessionActive = false
        acceptedSession = !operation.intersection(FileDragHostView.copyOperations).isEmpty
        DFLog.fileDrag(.target, dragID, "native-ended", "operation=\(operation.rawValue) accepted=\(acceptedSession) ready=\(pullDone) early=\(earlyRead)")
        panel.orderOut(nil)
        run(.sessionEnded(accepted: acceptedSession, now: NativePairingClock.milliseconds),
            reason: operation.isEmpty ? "native-no-drop" : "native-operation")
        settleDelivery()
    }

    fileprivate func promiseRequested(index: Int, url: URL, completion: @escaping @Sendable (Error?) -> Void) {
        guard let summary = machine.phase.summary, summary.items.indices.contains(index) else {
            DFLog.fileDrag(.target, dragID, "promise-rejected", "index=\(index) reason=inactive", warning: true)
            completion(FileDragError.notActive); return
        }
        guard promises[index] == nil, writingIndex != index, !delivered.contains(index) else {
            DFLog.fileDrag(.target, dragID, "promise-rejected", "index=\(index) reason=duplicate", warning: true)
            completion(FileDragError.notActive); return
        }
        promises[index] = Promise(url: url, completion: completion)
        DFLog.fileDrag(.target, dragID, "promise-requested", "index=\(index) ready=\(pullDone) session=\(sessionActive)")
        run(.promiseRequested(now: NativePairingClock.milliseconds))
        settleDelivery()
    }

    // MARK: Effects

    private func run(_ event: FileDragTargetMachine.Event, reason: String? = nil) {
        let prior = machine.phase
        let effects = machine.handle(event)
        if prior.summary != nil, !machine.isActive {
            // Capture the evidence before cancelPull and cleanup clear it. Reading
            // a URL during hover alone never makes the outcome a successful drop.
            let phase: String
            switch prior {
            case .idle: phase = "idle"
            case .armed: phase = "armed"
            case .dragging: phase = "dragging"
            case .dropped: phase = "awaiting-offer"
            case .pulling: phase = "pulling"
            }
            let outcome: String
            switch event {
            case .tick: outcome = "timeout"
            case .pullFinished: outcome = "dropped"
            case .pullFailed, .sessionFailedToBegin: outcome = "failed"
            case .sourceEnded: outcome = "peer-ended"
            default: outcome = "cancelled"
            }
            let reads = providers.filter { $0.providedURL }.count
            DFLog.fileDrag(.target, dragID, "finished",
                           "outcome=\(outcome) reason=\(reason ?? outcome) phase=\(phase) accepted=\(acceptedSession) ready=\(pullDone) reads=\(reads) writes=\(delivered.count)",
                           warning: outcome == "failed" || outcome == "timeout")
        }
        for effect in effects { execute(effect) }
        if machine.isActive {
            startTicker()
        } else if prior.summary != nil {
            ticker?.cancel(); ticker = nil
            owner?.finished(self, id: dragID)
        }
    }

    private func execute(_ effect: FileDragTargetMachine.Effect) {
        switch effect {
        case .dismissDragWindow:
            clearPendingDrag()
            if let panel {
                self.panel = nil
                owner?.onDismiss(panel.leaseID)
                panel.orderOut(nil)
            }
        case .cancelSession:
            if sessionActive, owner?.foreground === self { MacDragCancel.postEscape() }
        case let .startPull(transfer):
            startPull(transferID: transfer)
            settleDelivery()
        case .cancelPull:
            cancelPull()
            // A disconnect can arrive during the late-promise grace period
            // after a chat client already accepted and read the file URLs.
            cleanupFiles(keepURLs: acceptedSession && pullDone)
        case let .notifyFailure(message):
            FileDragToast.show(message)
        case let .sendEnd(dragID, reason):
            finishCleanup(dragID: dragID, reason: reason)
        }
    }

    private func startTicker() {
        guard ticker == nil else { return }
        ticker = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(250))
                guard !Task.isCancelled, let self else { return }
                let now = NativePairingClock.milliseconds
                let received = self.currentReceivedBytes()
                // A cross-volume promise write can take longer than the
                // network inactivity timeout. Its own completion settles it.
                let progressed = self.writing != nil || received != self.lastReceived || self.queuedTransferAdvanced(now: now)
                self.lastReceived = received
                self.run(.tick(now: now, pullProgressed: progressed))
            }
        }
    }

    // Allow up to one additional timeout window only while a preceding
    // drag is actually advancing. A stalled queue cannot renew itself.
    private func queuedTransferAdvanced(now: UInt64) -> Bool {
        guard hasAcceptedDrop, let transferID,
              let bytes = files?.predecessorBytes(forQueuedDrag: transferID) else { return false }
        if queueGraceUntil == nil { queueGraceUntil = now + FileDragTargetMachine.pullTimeoutMilliseconds }
        guard let queueGraceUntil, now < queueGraceUntil else { return false }
        defer { lastQueueBytes = bytes }
        return bytes > lastQueueBytes
    }

    private func currentReceivedBytes() -> UInt64 {
        guard let transferID, let item = files?.items.first(where: { $0.id == transferID }) else { return 0 }
        return UInt64(item.progress?.receivedBytes ?? 0)
    }

    private func startPull(transferID: UUID) {
        guard downloadTask == nil else { return }
        guard let files else { run(.pullFailed("对端已断开。"), reason: "disconnected"); return }
        do {
            let destination = try FileDragStaging.makeStagingDirectory()
            staging = destination
            files.setDragDestination(transferID, directory: destination)
        } catch {
            run(.pullFailed("无法准备接收位置。"), reason: "staging-create"); return
        }
        DFLog.fileDrag(.target, dragID, "pull-start", "accepted=\(hasAcceptedDrop)")
        downloadTask = Task { [weak self] in
            do {
                try await files.download(transferID)
                while true {
                    try Task.checkCancellation()
                    guard let item = files.items.first(where: { $0.id == transferID }) else { throw FileDragError.withdrawn }
                    if let failure = item.failure { throw FileDragError.transfer(failure) }
                    if item.progress?.phase == .verified, item.progress?.savedToDownloads == true { break }
                    guard !files.isStopped else { throw FileDragError.withdrawn }
                    try await Task.sleep(for: .milliseconds(20))
                }
                guard let self, self.transferID == transferID else { return }
                self.pullFinished()
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled, let self, self.transferID == transferID else { return }
                let failure: String
                if let issue = error as? FileDragError {
                    switch issue {
                    case .withdrawn: failure = "withdrawn"
                    case .transfer: failure = "receive-failed"
                    case .notActive: failure = "inactive"
                    }
                } else if error as? TransferError == .integrityFailure {
                    failure = "integrity"
                } else {
                    failure = FileDragPasteboard.isAccessDenied(error) ? "access-denied" : "download-failed"
                }
                self.run(.pullFailed(FinderPasteFailure.message(error)), reason: failure)
            }
        }
    }

    private func pullFinished() {
        guard let staging, let summary = machine.phase.summary,
              pendingEvent != nil || providers.count == summary.items.count else {
            run(.pullFailed("文件接收已停止。"), reason: "staging-mismatch")
            return
        }
        if let admissionFailure {
            run(.pullFailed("文件接收已停止。"), reason: admissionFailure)
            return
        }
        // Publish only our verified local copies. A remote path or half-written
        // file must never reach an app reading public.file-url.
        let urls = summary.items.map { staging.appendingPathComponent($0.name, isDirectory: $0.isDirectory) }
        guard urls.allSatisfy({ FileManager.default.fileExists(atPath: $0.path) }) else {
            run(.pullFailed("未找到已接收的文件。"), reason: "staging-missing")
            return
        }
        pullDone = true
        DFLog.fileDrag(.target, dragID, "files-verified", "items=\(urls.count) accepted=\(acceptedSession)")
        if pendingEvent != nil {
            beginNativeDrag(urls: urls, reason: "verified")
            return
        }
        for (provider, url) in zip(providers, urls) { provider.publish(url) }
        settleDelivery()
    }

    private func settleDelivery() {
        // Preloading and hover queries do not commit a drop. A target can ask
        // for URLs, promises, or both, including after the drag session ends.
        guard pullDone, case .pulling = machine.phase else { return }
        if usingFileURLs {
            // A native URL drag has no promise callback. Only the destination's
            // accepted operation ends it; verification alone never commits it.
            if acceptedSession && !sessionActive { run(.pullFinished, reason: "accepted-file-urls") }
            return
        }
        if let summary = machine.phase.summary, delivered.count == summary.items.count {
            if !sessionActive { run(.pullFinished, reason: "promises-written") }
            return
        }
        deliverReadyPromises()
        guard pullDone, writing == nil, graceTask == nil, !sessionActive else { return }
        DFLog.fileDrag(.target, dragID, "awaiting-late-promise", "accepted=\(acceptedSession) writes=\(delivered.count)")
        graceTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(10))
            guard !Task.isCancelled, let self, case .pulling = self.machine.phase else { return }
            if self.acceptedSession, self.providers.indices.allSatisfy({
                self.delivered.contains($0) || self.providers[$0].providedURL
            }) {
                self.run(.pullFinished, reason: "accepted-with-url")
            } else {
                let tooEarly = self.providers.indices.contains {
                    !self.delivered.contains($0) && self.providers[$0].requestedBeforeReady && !self.providers[$0].providedURL
                }
                self.run(.pullFailed(tooEarly
                    ? "应用读取附件时文件还没传完。请重试，跨屏后稍等再拖入输入框。"
                    : "目标应用未接收所有文件，请拖到支持文件附件的位置。"), reason: tooEarly ? "url-too-early" : "incomplete-drop")
            }
        }
    }

    private func deliverReadyPromises() {
        guard writing == nil, let staging, let summary = machine.phase.summary,
              let (index, promise) = promises.first else { return }
        promises.removeValue(forKey: index)
        graceTask?.cancel(); graceTask = nil
        let preserve = providers[index].claimPromise()
        let name = summary.items[index].name
        let destination = promise.url
        DFLog.fileDrag(.target, dragID, "promise-write-start", "index=\(index) preserve=\(preserve)")
        // A folder copy may outlive this mouse gesture. Keep file I/O off
        // the main actor and resolve each AppKit callback exactly once.
        let job = Task.detached(priority: .userInitiated) {
            try Task.checkCancellation()
            try FileDragStaging.deliver(name: name, from: staging, to: destination, preserveSource: preserve)
        }
        writing = job
        writingIndex = index
        Task { [weak self] in
            let result = await job.result
            switch result {
            case .success: promise.completion(nil)
            case let .failure(error): promise.completion(error)
            }
            guard let self, self.machine.phase.summary?.dragID == summary.dragID else {
                DFLog.fileDrag(.target, summary.dragID, "promise-write-retired", "index=\(index)")
                return
            }
            self.writing = nil
            self.writingIndex = nil
            switch result {
            case .success:
                self.delivered.insert(index)
                DFLog.fileDrag(.target, self.dragID, "promise-written", "index=\(index) writes=\(self.delivered.count)")
                if self.delivered.count == summary.items.count { self.owner?.onDestinationAccess(true) }
                self.settleDelivery()
            case let .failure(error):
                DFLog.fileDrag(.target, self.dragID, "promise-write-failed", "index=\(index) code=\((error as NSError).code)", warning: true)
                if FileDragPasteboard.isAccessDenied(error) {
                    self.owner?.onDestinationAccess(false)
                    self.run(.pullFailed("写入被拒绝。请在「键鼠共享」中检查文件访问权限，或换一个可写的文件夹。"), reason: "write-denied")
                } else if (error as? CocoaError)?.code == .fileWriteFileExists {
                    self.run(.pullFailed("目标位置已有同名文件，请换一个文件夹或重命名后再拖动。"), reason: "write-conflict")
                } else {
                    self.run(.pullFailed(FinderPasteFailure.message(error)), reason: "write-failed")
                }
            }
        }
    }

    private func cancelPull() {
        DFLog.fileDrag(.target, dragID, "pull-cancel", "started=\(downloadTask != nil) writing=\(writing != nil) waiting=\(promises.count)")
        downloadTask?.cancel(); downloadTask = nil
        graceTask?.cancel(); graceTask = nil
        writing?.cancel()
        if let transferID, let files { try? files.cancel(transferID) }
        // Promises still waiting must be answered or the drop target hangs on them.
        for (_, promise) in promises { promise.completion(FileDragError.notActive) }
        promises = [:]
    }

    /// Drops the staged files and the received job. Idempotent.
    private func cleanupFiles(keepURLs: Bool = false) {
        let transferID = self.transferID
        let staging = self.staging
        self.transferID = nil; self.staging = nil; pullDone = false
        let retained = keepURLs && (usingFileURLs || providers.contains { $0.providedURL })
        if staging != nil || transferID != nil || !providers.isEmpty {
            DFLog.fileDrag(.target, dragID, "cleanup", "retain=\(retained) staging=\(staging != nil) transfer=\(transferID != nil)")
        }
        providers.removeAll()
        graceTask?.cancel(); graceTask = nil
        downloadTask = nil
        if let staging {
            let delivery = writing
            Task.detached(priority: .utility) {
                _ = await delivery?.result
                if retained { FileDragStaging.retainForDrop(staging) }
                else { FileDragStaging.remove(staging) }
            }
        }
        if let transferID, let files { Task { try? await files.removeReceived(transferID) } }
    }

    private func finishCleanup(dragID: UUID, reason: FileDragEndReason) {
        cleanupFiles(keepURLs: reason == .dropped)
        if let files { Task { try? await files.endDrag(dragID: dragID, reason: reason) } }
    }
}

private enum FileDragError: LocalizedError {
    case notActive, withdrawn, transfer(String)
    var errorDescription: String? {
        switch self {
        case .notActive: "拖拽已结束。"
        case .withdrawn: "对方已撤回这批文件。"
        case let .transfer(reason): reason
        }
    }
}

// MARK: AppKit pieces

/// 会话建立前挡住远端左键，避免落到下方应用；建立后由系统处理落点。
private final class FileDragPanel: NSPanel {
    let leaseID: UUID
    var expectedPress: InputAnchor?

    init(screen: NSScreen, leaseID: UUID, coordinator: FileDragTargetBatch) {
        self.leaseID = leaseID
        super.init(contentRect: screen.frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        level = .screenSaver
        animationBehavior = .none
        isOpaque = false
        // A nearly transparent pixel can round to alpha zero and let clicks through.
        backgroundColor = NSColor.black.withAlphaComponent(0.01)
        isMovable = false
        isMovableByWindowBackground = false
        hidesOnDeactivate = false
        canHide = false
        hasShadow = false
        ignoresMouseEvents = false
        isReleasedWhenClosed = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        let host = FileDragHostView(frame: NSRect(origin: .zero, size: screen.frame.size), coordinator: coordinator)
        host.autoresizingMask = [.width, .height]
        contentView = host
    }

    func pressPoint(at anchor: InputAnchor, display: CGDirectDisplayID) -> InputAnchor? {
        let rect = CGDisplayBounds(display)
        guard isVisible, !ignoresMouseEvents, windowNumber > 0,
              let bounds = try? InputDisplayBounds(x: rect.minX, y: rect.minY, width: rect.width, height: rect.height) else { return nil }
        // Use integer Quartz coordinates before flipping. A fractional negative
        // coordinate can be truncated toward zero onto the adjacent display.
        let point = bounds.clamped(anchor)
        let hit = NSPoint(x: floor(point.x), y: CGDisplayBounds(CGMainDisplayID()).maxY - floor(point.y))
        return NSWindow.windowNumber(at: hit, belowWindowWithWindowNumber: 0) == windowNumber ? point : nil
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

private extension FileDragItem {
    // NSFilePromiseProvider raises an exception for a non-file UTI.
    var dragType: UTType {
        if isDirectory { return .folder }
        let ext = (name as NSString).pathExtension
        guard !ext.isEmpty, let type = UTType(filenameExtension: ext), type.conforms(to: .data) else { return .data }
        return type
    }
}

private final class FileDragHostView: NSView, NSDraggingSource {
    private weak var coordinator: FileDragTargetBatch?
    private var preview: NSImage?
    private var previewFrame = NSRect.zero
    init(frame: NSRect, coordinator: FileDragTargetBatch) {
        self.coordinator = coordinator
        super.init(frame: frame)
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    // Keep the leading icon under the pointer until AppKit takes over.
    // Drawing it here adds no subview that could intercept a new press.
    func iconFrame(at event: NSEvent, index: Int) -> NSRect {
        let point = convert(event.locationInWindow, from: nil)
        let side: CGFloat = 56
        return NSRect(x: point.x - side / 2 + CGFloat(index) * 6, y: point.y - side / 2 - CGFloat(index) * 6, width: side, height: side)
    }

    func showPreview(for item: FileDragItem, at event: NSEvent) {
        preview = NSWorkspace.shared.icon(for: item.dragType)
        movePreview(to: event)
    }

    func movePreview(to event: NSEvent) {
        setNeedsDisplay(previewFrame)
        previewFrame = iconFrame(at: event, index: 0)
        setNeedsDisplay(previewFrame)
    }

    func hidePreview() {
        preview = nil
        setNeedsDisplay(previewFrame)
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        preview?.draw(in: previewFrame, from: .zero, operation: .sourceOver, fraction: 0.85)
    }

    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) { coordinator?.startDrag(in: self, event: event) }
    override func mouseDragged(with event: NSEvent) { coordinator?.trackDrag(event) }
    override func mouseUp(with event: NSEvent) { coordinator?.cancelPendingDrag(reason: "host-released") }

    // NSDraggingSource
    static let copyOperations: NSDragOperation = [.copy, .generic]
    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation { Self.copyOperations }
    func ignoreModifierKeys(for session: NSDraggingSession) -> Bool { true }
    func draggingSession(_ session: NSDraggingSession, willBeginAt screenPoint: NSPoint) {
        coordinator?.sessionBegan(in: self, at: screenPoint)
    }
    func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        // Record an accepted drop before a returning pointer releases the lease.
        coordinator?.sessionEnded(in: self, operation: operation)
    }

}

/// Keep Finder's file promise and additionally vend a real file URL to
/// attachment fields. AppKit can ask off the main thread or during a hover.
private final class FileDragProvider: NSFilePromiseProvider, @unchecked Sendable {
    private struct State {
        var url: URL?
        var provided = false
        var earlyRead = false
        var published = false
        var logContext: (dragID: UUID, index: Int)?
    }
    private let state = OSAllocatedUnfairLock(initialState: State())
    var providedURL: Bool { state.withLock { $0.provided } }
    var requestedBeforeReady: Bool { state.withLock { $0.earlyRead } }
    func setLogContext(dragID: UUID, index: Int) { state.withLock { $0.logContext = (dragID, index) } }
    func publish(_ url: URL) { state.withLock { $0.url = url; $0.published = true } }

    /// A promised write may move the file only if no URL reader can still use it.
    func claimPromise() -> Bool {
        state.withLock { value in
            if !value.provided { value.url = nil }
            return value.provided
        }
    }

    override func writableTypes(for pasteboard: NSPasteboard) -> [NSPasteboard.PasteboardType] {
        var types = super.writableTypes(for: pasteboard)
        if !types.contains(.fileURL) { types.append(.fileURL) }
        return types
    }

    override func writingOptions(forType type: NSPasteboard.PasteboardType,
                                 pasteboard: NSPasteboard) -> NSPasteboard.WritingOptions {
        if type == .fileURL { return .promised }
        return super.writingOptions(forType: type, pasteboard: pasteboard)
    }

    override func pasteboardPropertyList(forType type: NSPasteboard.PasteboardType) -> Any? {
        guard type == .fileURL else { return super.pasteboardPropertyList(forType: type) }
        // AppKit can poll during a hover. Report only the first missing and
        // first available representation per item, outside the provider lock.
        let (url, context, published) = state.withLock { value in
            let first = value.url == nil ? !value.earlyRead : !value.provided
            if value.url == nil { value.earlyRead = true }
            else { value.provided = true }
            return (value.url, first ? value.logContext : nil, value.published)
        }
        guard let url else {
            if let context {
                let reason = published ? "promise-claimed" : "not-ready"
                DFLog.fileDrag(.target, context.dragID, "url-unavailable", "index=\(context.index) reason=\(reason)")
            }
            return nil
        }
        let representation = (url as NSURL).pasteboardPropertyList(forType: .fileURL)
        if let context {
            DFLog.fileDrag(.target, context.dragID, "url-read", "index=\(context.index) available=\(representation != nil)")
        }
        return representation
    }
}

/// A promise delegate can be called by AppKit from a file operation queue.
/// Bind each one permanently to its original drag ID and index.
private final class FileDragPromise: NSObject, NSFilePromiseProviderDelegate, Sendable {
    let name: String
    let request: @MainActor @Sendable (URL, UncheckedCompletion) -> Void

    init(name: String, request: @escaping @MainActor @Sendable (URL, UncheckedCompletion) -> Void) {
        self.name = name
        self.request = request
    }

    func filePromiseProvider(_ filePromiseProvider: NSFilePromiseProvider, fileNameForType fileType: String) -> String { name }
    nonisolated func filePromiseProvider(_ filePromiseProvider: NSFilePromiseProvider, writePromiseTo url: URL,
                                         completionHandler: @escaping (Error?) -> Void) {
        let completion = UncheckedCompletion(completionHandler)
        Task { @MainActor in request(url, completion) }
    }
}

private struct UncheckedCompletion: @unchecked Sendable {
    let handler: (Error?) -> Void
    init(_ handler: @escaping (Error?) -> Void) { self.handler = handler }
    func call(_ error: Error?) { handler(error) }
}

/// Small transient notice on the screen under the pointer, for outcomes the system drag UI does not report.
@MainActor
enum FileDragToast {
    private static var panel: NSPanel?
    private static var dismissal: Task<Void, Never>?

    static func show(_ text: String, title: String = "文件拖放未完成", success: Bool = false) {
        dismissal?.cancel(); panel?.orderOut(nil)
        guard let screen = NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) }) ?? NSScreen.main else { return }
        let content = HStack(spacing: DFSpace.m) {
            DFIconTile(icon: success ? .checkCircle : .alert, tone: success ? .success : .warning)
            VStack(alignment: .leading, spacing: DFSpace.xxs) {
                Text(title).font(DFType.bodyMedium)
                Text(text).font(DFType.detail).dfSecondaryText().lineLimit(3)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(DFSpace.m)
        .frame(width: DFMetrics.sideColumnWidth)
        .fixedSize(horizontal: false, vertical: true)
        .dfGlassFloatingSurface(cornerRadius: DFRadius.glassInner)
        let hosting = NSHostingView(rootView: content)
        let size = hosting.fittingSize
        let origin = NSPoint(x: screen.visibleFrame.maxX - size.width - DFSpace.m,
                             y: screen.visibleFrame.maxY - size.height - DFSpace.m)
        let toast = NSPanel(contentRect: NSRect(origin: origin, size: size), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        toast.level = .statusBar; toast.isOpaque = false; toast.backgroundColor = .clear; toast.hasShadow = true
        toast.ignoresMouseEvents = true; toast.isReleasedWhenClosed = false
        toast.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        toast.hidesOnDeactivate = false
        toast.contentView = hosting
        toast.orderFrontRegardless()
        panel = toast
        dismissal = Task {
            try? await Task.sleep(for: .seconds(3.5))
            guard !Task.isCancelled else { return }
            toast.orderOut(nil)
            if panel === toast { panel = nil }
        }
    }
}
