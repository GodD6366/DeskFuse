import AppKit
import DeskFuseAppSupport
import DeskFuseCore
import Foundation
import SwiftUI
import UniformTypeIdentifiers

/// 只让目标屏上的接收窗口用实际收到的左键事件发起系统文件拖拽。
@MainActor
final class FileDragTargetCoordinator: NSObject {
    private var machine = FileDragTargetMachine()
    private weak var files: TransferConnection?
    private var panel: FileDragPanel?
    private var ticker: Task<Void, Never>?
    private var downloadTask: Task<Void, Never>?
    private var graceTask: Task<Void, Never>?
    private var staging: URL?
    private var transferID: UUID?
    private var sessionActive = false
    private var pullDone = false
    private var lastReceived: UInt64 = 0
    private struct Promise { let url: URL; let completion: @Sendable (Error?) -> Void }
    // AppKit can request a write after the native dragging session has ended.
    private var providers: [NSFilePromiseProvider] = []
    private var promises: [Int: Promise] = [:]
    private var delivered: Set<Int> = []
    /// Local consent: the user enabled receiving keyboard/mouse from this peer.
    var isAllowed: () -> Bool = { false }
    var onDismiss: (UUID) -> Void = { _ in }
    var onDestinationAccess: (Bool) -> Void = { _ in }

    // MARK: Wiring from the transfer connection

    func attach(_ connection: TransferConnection) {
        files = connection
        connection.onDragBegin = { [weak self] summary in self?.begin(summary) }
        connection.dragAdmitted = { [weak self] dragID, manifest in
            guard let self, self.isAllowed(), self.transferID == nil || self.transferID == manifest.transferID,
                  let summary = self.machine.phase.summary, summary.dragID == dragID else { return false }
            let roots = manifest.entries.filter { !$0.path.contains("/") }
            return roots.count == summary.items.count && summary.items.allSatisfy { item in
                roots.contains { $0.path == item.name && ($0.kind == .directory) == item.isDirectory }
            }
        }
        connection.onDragOffer = { [weak self] dragID, transfer in self?.offerArrived(dragID: dragID, transferID: transfer) }
    }

    /// The main connection went away: nothing may stay held or half delivered.
    func disconnected() {
        run(.disconnected)
        files = nil
    }

    func cancelForEmergencyPause() { run(.disconnected) }

    var isActive: Bool { machine.isActive }

    var hasAcceptedDrop: Bool {
        switch machine.phase {
        case .dropped, .pulling: true
        default: false
        }
    }

    // MARK: Events

    func remoteEnded(dragID: UUID, reason: FileDragEndReason) {
        run(.sourceEnded(dragID: dragID))
    }

    private func begin(_ summary: FileDragSummary) {
        DFLog.info("filedrag", "target dragBegin items=\(summary.items.count) allowed=\(isAllowed()) connected=\(files != nil)")
        guard files != nil, !machine.isActive, isAllowed() else {
            if let files { Task { try? await files.endDrag(dragID: summary.dragID, reason: .cancelled) } }
            return
        }
        sessionActive = false; pullDone = false; lastReceived = 0; promises = [:]; delivered = []; transferID = nil
        run(.begin(summary, now: NativePairingClock.milliseconds))
    }

    private func offerArrived(dragID: UUID, transferID: UUID) {
        guard machine.phase.summary?.dragID == dragID else { return }
        self.transferID = transferID
        run(.offer(dragID: dragID, transferID: transferID, now: NativePairingClock.milliseconds))
    }

    /// Only a pending drag needs a host. Enter supplies the exact press point later.
    func prepare(for lease: InputLease) async -> Bool {
        guard case let .armed(summary) = machine.phase else { return true }
        guard panel == nil, isAllowed(),
              let display = UInt32(lease.displayID), let screen = NSScreen.screens.first(where: {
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
            guard panel === host, case let .armed(current) = machine.phase, current.dragID == summary.dragID else { return false }
            guard isAllowed() else { return rejectEntry("not-allowed") }
            guard ContinuousClock.now < deadline else { return rejectEntry("host-timeout") }
            if host.pressPoint(at: probe, display: display) != nil {
                DFLog.info("filedrag", "target drag host prepared")
                return true
            }
            do { try await Task.sleep(for: .milliseconds(5)) } catch { return false }
        }
        return false
    }

    func leaseEnded() {
        guard panel != nil else { return }
        if !hasAcceptedDrop { run(.disconnected) }
    }

    func admitEntry(lease: InputLease, dragAnchor: InputAnchor?) -> Bool {
        guard case .armed = machine.phase else {
            if dragAnchor != nil { DFLog.warning("filedrag", "target entry rejected reason=no-announcement") }
            return dragAnchor == nil
        }
        let now = NativePairingClock.milliseconds
        guard let dragAnchor else {
            // A cancelled preflight must not intercept an ordinary crossing.
            run(.sessionEnded(accepted: false, now: now))
            return true
        }
        run(.tick(now: now, pullProgressed: false))
        guard case .armed = machine.phase else { return rejectEntry("expired") }
        guard isAllowed() else { return rejectEntry("not-allowed") }
        guard let panel, panel.leaseID == lease.id, panel.expectedPress == nil else { return rejectEntry("host-mismatch") }
        guard !CGEventSource.buttonState(.hidSystemState, button: .left) else { return rejectEntry("local-press") }
        guard let display = UInt32(lease.displayID), let point = panel.pressPoint(at: dragAnchor, display: display) else {
            return rejectEntry("host-not-hit")
        }
        panel.expectedPress = point
        return true
    }

    private func rejectEntry(_ reason: String) -> Bool {
        DFLog.warning("filedrag", "target entry rejected reason=\(reason)")
        run(.sessionFailedToBegin)
        return false
    }

    fileprivate func startDrag(in view: FileDragHostView, event: NSEvent) {
        guard let panel, let expected = panel.expectedPress, view.window === panel, event.window === panel else {
            DFLog.warning("filedrag", "target press ignored reason=unexpected-host")
            return
        }
        // Other event taps can replace the marker while keeping the injector's
        // PID. Never consume the pending press for an unrelated physical click.
        guard event.type == .leftMouseDown, let cg = event.cgEvent,
              MacSyntheticInput.isSynthetic(userData: cg.getIntegerValueField(.eventSourceUserData),
                                            sourcePID: cg.getIntegerValueField(.eventSourceUnixProcessID)) else {
            DFLog.warning("filedrag", "target press ignored reason=unrecognized-source")
            return
        }
        // A PID alone could identify another click generated by this app.
        // Allow point rounding, but only accept that fallback at this entry.
        if cg.getIntegerValueField(.eventSourceUserData) != MacSyntheticInput.marker {
            guard abs(cg.location.x - expected.x) <= 1, abs(cg.location.y - expected.y) <= 1 else {
                DFLog.warning("filedrag", "target press ignored reason=anchor-mismatch")
                return
            }
        }
        panel.expectedPress = nil
        guard case let .armed(summary) = machine.phase, isAllowed() else { run(.sessionFailedToBegin); return }
        let point = view.convert(event.locationInWindow, from: nil)
        let items = summary.items.enumerated().map { index, item -> NSDraggingItem in
            // NSFilePromiseProvider raises an exception for a non-file UTI.
            let ext = (item.name as NSString).pathExtension
            let inferred = ext.isEmpty ? nil : UTType(filenameExtension: ext)
            let type: UTType = item.isDirectory ? .folder : (inferred.flatMap { $0.conforms(to: .data) ? $0 : nil } ?? .data)
            let delegate = FileDragPromise(name: item.name) { [weak self] url, completion in
                guard let self, self.machine.phase.summary?.dragID == summary.dragID else {
                    completion.call(FileDragError.notActive); return
                }
                self.promiseRequested(index: index, url: url) { completion.call($0) }
            }
            let provider = NSFilePromiseProvider(fileType: type.identifier, delegate: delegate)
            provider.userInfo = delegate
            providers.append(provider)
            let dragItem = NSDraggingItem(pasteboardWriter: provider)
            let side: CGFloat = 56
            let frame = NSRect(x: point.x - side / 2 + CGFloat(index) * 6, y: point.y - side / 2 - CGFloat(index) * 6, width: side, height: side)
            dragItem.setDraggingFrame(frame, contents: NSWorkspace.shared.icon(for: type))
            return dragItem
        }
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
        DFLog.info("filedrag", "target native drag session began")
        run(.sessionBegan(now: NativePairingClock.milliseconds))
    }

    fileprivate func sessionEnded(in view: FileDragHostView, operation: NSDragOperation) {
        guard let panel, view.window === panel else { return }
        DFLog.info("filedrag", "target session ended operation=\(operation.rawValue)")
        sessionActive = false
        let accepted = !operation.intersection(FileDragHostView.copyOperations).isEmpty
        run(.sessionEnded(accepted: accepted, now: NativePairingClock.milliseconds))
    }

    fileprivate func promiseRequested(index: Int, url: URL, completion: @escaping @Sendable (Error?) -> Void) {
        guard let summary = machine.phase.summary, summary.items.indices.contains(index) else {
            completion(FileDragError.notActive); return
        }
        guard promises[index] == nil, !delivered.contains(index) else {
            completion(FileDragError.notActive); return
        }
        promises[index] = Promise(url: url, completion: completion)
        DFLog.info("filedrag", "target file promise requested")
        run(.promiseRequested(now: NativePairingClock.milliseconds))
        deliverReadyPromises()
    }

    // MARK: Effects

    private func run(_ event: FileDragTargetMachine.Event) {
        for effect in machine.handle(event) { execute(effect) }
        if machine.isActive { startTicker() } else { ticker?.cancel(); ticker = nil }
    }

    private func execute(_ effect: FileDragTargetMachine.Effect) {
        switch effect {
        case .dismissDragWindow:
            if let panel {
                self.panel = nil
                onDismiss(panel.leaseID)
                panel.orderOut(nil)
            }
        case .cancelSession:
            if sessionActive { MacDragCancel.postEscape() }
        case let .startPull(transfer):
            startPull(transferID: transfer)
        case .cancelPull:
            cancelPull()
            cleanupFiles()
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
                guard let self else { return }
                let received = self.currentReceivedBytes()
                let progressed = received != self.lastReceived
                self.lastReceived = received
                self.run(.tick(now: NativePairingClock.milliseconds, pullProgressed: progressed))
            }
        }
    }

    private func currentReceivedBytes() -> UInt64 {
        guard let transferID, let item = files?.items.first(where: { $0.id == transferID }) else { return 0 }
        return UInt64(item.progress?.receivedBytes ?? 0)
    }

    private func startPull(transferID: UUID) {
        guard let files else { run(.pullFailed("对端已断开。")); return }
        do {
            let destination = try FileDragStaging.makeStagingDirectory()
            staging = destination
            files.setDragDestination(transferID, directory: destination)
        } catch {
            run(.pullFailed("无法准备接收位置。")); return
        }
        downloadTask?.cancel()
        downloadTask = Task { [weak self] in
            do {
                try await files.download(transferID)
                while true {
                    try Task.checkCancellation()
                    guard let item = files.items.first(where: { $0.id == transferID }) else { throw FileDragError.withdrawn }
                    if let failure = item.failure { throw FileDragError.transfer(failure) }
                    if item.progress?.savedToDownloads == true { break }
                    try await Task.sleep(for: .milliseconds(100))
                }
                guard let self, self.transferID == transferID else { return }
                self.pullFinished()
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled, let self, self.transferID == transferID else { return }
                self.run(.pullFailed(FinderPasteFailure.message(error)))
            }
        }
    }

    private func pullFinished() {
        pullDone = true
        deliverReadyPromises()
        guard pullDone else { return }
        graceTask?.cancel()
        graceTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(10))
            guard !Task.isCancelled else { return }
            self?.run(.pullFailed("目标应用未接收所有文件，请拖到支持文件承诺的位置。"))
        }
    }

    private func deliverReadyPromises() {
        guard pullDone, let staging, let summary = machine.phase.summary else { return }
        for (index, promise) in promises where !delivered.contains(index) {
            delivered.insert(index)
            let name = summary.items[index].name
            do {
                try FileDragStaging.deliver(name: name, from: staging, to: promise.url)
                promises.removeValue(forKey: index)
                promise.completion(nil)
            } catch {
                promises.removeValue(forKey: index)
                promise.completion(error)
                delivered.remove(index)
                if FileDragPasteboard.isAccessDenied(error) {
                    onDestinationAccess(false)
                    run(.pullFailed("写入被拒绝。请在「键鼠共享」中检查文件访问权限，或换一个可写的文件夹。"))
                } else {
                    run(.pullFailed(FinderPasteFailure.message(error)))
                }
                return
            }
        }
        if delivered.count == summary.items.count {
            onDestinationAccess(true)
            graceTask?.cancel()
            run(.pullFinished)
        }
    }

    private func cancelPull() {
        downloadTask?.cancel(); downloadTask = nil
        graceTask?.cancel(); graceTask = nil
        if let transferID, let files { try? files.cancel(transferID) }
        // Promises still waiting must be answered or the drop target hangs on them.
        for (_, promise) in promises { promise.completion(FileDragError.notActive) }
        promises = [:]
    }

    /// Drops the staged files and the received job. Idempotent.
    private func cleanupFiles() {
        let transferID = self.transferID
        let staging = self.staging
        self.transferID = nil; self.staging = nil; pullDone = false
        providers.removeAll()
        graceTask?.cancel(); graceTask = nil
        downloadTask = nil
        if let staging { FileDragStaging.remove(staging) }
        if let transferID, let files { Task { try? await files.removeReceived(transferID) } }
    }

    private func finishCleanup(dragID: UUID, reason: FileDragEndReason) {
        cleanupFiles()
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

    init(screen: NSScreen, leaseID: UUID, coordinator: FileDragTargetCoordinator) {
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

private final class FileDragHostView: NSView, NSDraggingSource {
    private weak var coordinator: FileDragTargetCoordinator?
    init(frame: NSRect, coordinator: FileDragTargetCoordinator) {
        self.coordinator = coordinator
        super.init(frame: frame)
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) { coordinator?.startDrag(in: self, event: event) }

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

    static func show(_ text: String) {
        dismissal?.cancel(); panel?.orderOut(nil)
        guard let screen = NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) }) ?? NSScreen.main else { return }
        let content = HStack(spacing: DFSpace.m) {
            DFIconTile(icon: .alert, tone: .warning)
            VStack(alignment: .leading, spacing: DFSpace.xxs) {
                Text("文件拖放未完成").font(DFType.bodyMedium)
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
