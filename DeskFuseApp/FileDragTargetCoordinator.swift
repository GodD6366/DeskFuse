import AppKit
import DeskFuseAppSupport
import DeskFuseCore
import Foundation
import UniformTypeIdentifiers

/// 接收端先准备文件承诺，输入执行器投递进入事件后，在对应屏幕的窗口发起系统拖拽。
@MainActor
final class FileDragTargetCoordinator: NSObject {
    private var machine = FileDragTargetMachine()
    private weak var files: TransferConnection?
    private let downloadsDirectory: URL
    private var panels: [FileDragPanel] = []
    private var escapeMonitor: Any?
    private var ticker: Task<Void, Never>?
    private var downloadTask: Task<Void, Never>?
    private var graceTask: Task<Void, Never>?
    private var staging: URL?
    private var transferID: UUID?
    private var escaped = false
    private var sessionActive = false
    private var pullDone = false
    private var lastReceived: UInt64 = 0
    private struct Promise { let url: URL; let completion: @Sendable (Error?) -> Void }
    private var promises: [Int: Promise] = [:]
    private var delivered: Set<Int> = []
    nonisolated let promiseQueue: OperationQueue = {
        let queue = OperationQueue()
        queue.name = "cc.godd.deskfuse.filedrag.promise"
        queue.maxConcurrentOperationCount = 1
        return queue
    }()

    /// Local consent: the user enabled receiving keyboard/mouse from this peer.
    var isAllowed: () -> Bool = { false }

    init(downloadsDirectory: URL) {
        self.downloadsDirectory = downloadsDirectory
    }

    // MARK: Wiring from the transfer connection

    func attach(_ connection: TransferConnection) {
        files = connection
        connection.onDragBegin = { [weak self] summary in self?.begin(summary) }
        connection.dragAdmitted = { [weak self] dragID in self?.machine.phase.summary?.dragID == dragID }
        connection.onDragOffer = { [weak self] dragID, transfer in self?.offerArrived(dragID: dragID, transferID: transfer) }
    }

    /// The main connection went away: nothing may stay held or half delivered.
    func disconnected() {
        run(.disconnected)
        files = nil
    }

    var isActive: Bool { machine.isActive }

    // MARK: Events

    func remoteEnded(dragID: UUID, reason: FileDragEndReason) {
        run(.sourceEnded(dragID: dragID, reason))
    }

    private func begin(_ summary: FileDragSummary) {
        DFLog.info("filedrag", "target dragBegin items=\(summary.items.count) allowed=\(isAllowed()) connected=\(files != nil)")
        guard files != nil, isAllowed() else {
            if let files { Task { try? await files.endDrag(dragID: summary.dragID, reason: .cancelled) } }
            return
        }
        escaped = false; sessionActive = false; pullDone = false; lastReceived = 0; promises = [:]; delivered = []; transferID = nil
        run(.begin(summary, now: NativePairingClock.milliseconds))
    }

    private func offerArrived(dragID: UUID, transferID: UUID) {
        guard machine.phase.summary?.dragID == dragID else { return }
        self.transferID = transferID
        run(.offer(dragID: dragID, transferID: transferID, now: NativePairingClock.milliseconds))
    }

    func enter(at anchor: InputAnchor, displayID: String) {
        guard case let .armed(summary) = machine.phase, isAllowed() else { return }
        guard let display = UInt32(displayID), let panel = panels.first(where: {
            ($0.screen?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == display
        }), let view = panel.contentView as? FileDragHostView else { run(.sessionFailedToBegin); return }
        // 输入锚点使用 Quartz 全局坐标，AppKit 事件使用窗口坐标。
        let screenPoint = NSPoint(x: anchor.x, y: CGDisplayBounds(CGMainDisplayID()).maxY - anchor.y)
        let location = panel.convertPoint(fromScreen: screenPoint)
        guard let event = NSEvent.mouseEvent(with: .leftMouseDown, location: location, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: panel.windowNumber, context: nil,
            eventNumber: 0, clickCount: 1, pressure: 1) else { run(.sessionFailedToBegin); return }
        let point = view.convert(location, from: nil)
        let items = summary.items.enumerated().map { index, item -> NSDraggingItem in
            let type = item.isDirectory ? UTType.folder : (UTType(filenameExtension: (item.name as NSString).pathExtension) ?? .data)
            let provider = NSFilePromiseProvider(fileType: type.identifier, delegate: view)
            provider.userInfo = index
            let dragItem = NSDraggingItem(pasteboardWriter: provider)
            let side: CGFloat = 56
            let frame = NSRect(x: point.x - side / 2 + CGFloat(index) * 6, y: point.y - side / 2 - CGFloat(index) * 6, width: side, height: side)
            dragItem.setDraggingFrame(frame, contents: NSWorkspace.shared.icon(for: type))
            return dragItem
        }
        let session = view.beginDraggingSession(with: items, event: event, source: view)
        DFLog.info("filedrag", "target drag session started items=\(items.count)")
        session.animatesToStartingPositionsOnCancelOrFail = false
        session.draggingFormation = .pile
        // From here on the session is driven by the injected moves. Our panels must stop being drop targets/hit targets.

        for panel in panels {
            panel.ignoresMouseEvents = true
            panel.setFrame(NSRect(x: screenPoint.x, y: screenPoint.y, width: 1, height: 1), display: false)
        }
        sessionActive = true
        run(.sessionBegan(now: NativePairingClock.milliseconds))
    }

    fileprivate func sessionEnded(operation: NSDragOperation) {
        DFLog.info("filedrag", "target session ended operation=\(operation.rawValue) escaped=\(escaped)")
        sessionActive = false
        run(.sessionEnded(accepted: !operation.isEmpty, escaped: escaped, now: NativePairingClock.milliseconds))
    }

    fileprivate func promiseRequested(index: Int, url: URL, completion: @escaping @Sendable (Error?) -> Void) {
        guard let summary = machine.phase.summary, summary.items.indices.contains(index) else {
            completion(FileDragError.notActive); return
        }
        promises[index] = Promise(url: url, completion: completion)
        run(.promiseRequested(now: NativePairingClock.milliseconds))
        deliverReadyPromises()
    }

    fileprivate func itemName(at index: Int) -> String {
        machine.phase.summary?.items[safe: index]?.name ?? "文件"
    }

    // MARK: Effects

    private func run(_ event: FileDragTargetMachine.Event) {
        for effect in machine.handle(event) { execute(effect) }
        if machine.isActive { startTicker() } else { ticker?.cancel(); ticker = nil }
    }

    private func execute(_ effect: FileDragTargetMachine.Effect) {
        switch effect {
        case .showDragWindow:
            showPanels()
        case .dismissDragWindow:
            dismissPanels()
        case .cancelSession:
            if sessionActive { MacDragCancel.postEscape() }
        case let .startPull(_, transfer, mode):
            startPull(transferID: transfer, mode: mode)
        case .cancelPull:
            cancelPull()
            cleanupFiles()
        case let .notifySavedToDownloads(summary):
            FileDragToast.show("已保存到下载：" + summary.items.prefix(2).map(\.name).joined(separator: "、") + (summary.items.count > 2 ? " 等 \(summary.items.count) 项" : ""))
        case let .notifyFailure(message):
            FileDragToast.show(message)
        case let .sendEnd(dragID, reason):
            finishCleanup(dragID: dragID, reason: reason)
        }
    }

    private func showPanels() {
        dismissPanels()
        DFLog.info("filedrag", "target panels shown screens=\(NSScreen.screens.count)")
        for screen in NSScreen.screens {
            let panel = FileDragPanel(screen: screen, coordinator: self)
            panel.orderFrontRegardless()
            panels.append(panel)
        }
        escapeMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard event.keyCode == 53 else { return }
            Task { @MainActor in self?.escaped = true }
        }
    }

    private func dismissPanels() {
        for panel in panels { panel.orderOut(nil) }
        panels.removeAll()
        if let escapeMonitor { NSEvent.removeMonitor(escapeMonitor) }
        escapeMonitor = nil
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

    private func startPull(transferID: UUID, mode: FileDragTargetMachine.PullMode) {
        guard let files else { run(.pullFailed("对端已断开。")); return }
        do {
            let destination: URL
            switch mode {
            case .promise: destination = try FileDragStaging.makeStagingDirectory(); staging = destination
            case .downloads: destination = downloadsDirectory
            }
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
                guard let self else { return }
                self.pullFinished(mode: mode)
            } catch is CancellationError {
                return
            } catch {
                guard let self else { return }
                self.run(.pullFailed(FinderPasteFailure.message(error)))
            }
        }
    }

    private func pullFinished(mode: FileDragTargetMachine.PullMode) {
        switch mode {
        case .downloads:
            if let transferID, let summary = machine.phase.summary { revealInDownloads(summary, transferID: transferID) }
            run(.pullFinished(.downloads))
        case .promise:
            pullDone = true
            deliverReadyPromises()
            // The destination accepted the drag but never asked for the files: do not leave them in a temp folder.
            graceTask?.cancel()
            graceTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(2))
                guard !Task.isCancelled else { return }
                self?.promiseGraceExpired()
            }
        }
    }

    private func deliverReadyPromises() {
        guard pullDone, let staging, let summary = machine.phase.summary else { return }
        for (index, promise) in promises where !delivered.contains(index) {
            delivered.insert(index)
            let name = summary.items[index].name
            do {
                try FileDragStaging.deliver(name: name, from: staging, to: promise.url)
                promise.completion(nil)
            } catch {
                promise.completion(error)
                delivered.remove(index)
                run(.pullFailed(FinderPasteFailure.message(error)))
                return
            }
        }
        if delivered.count == summary.items.count {
            graceTask?.cancel()
            run(.pullFinished(.promise))
        }
    }

    private func promiseGraceExpired() {
        guard pullDone, let staging, let summary = machine.phase.summary else { return }
        // Some (or all) promises were never requested: whatever is still staged goes to Downloads.
        do {
            let moved = try FileDragStaging.moveRemaining(from: staging, toDownloads: downloadsDirectory)
            if !moved.isEmpty { NSWorkspace.shared.activateFileViewerSelecting(moved) }
        } catch {
            run(.pullFailed(FinderPasteFailure.message(error))); return
        }
        run(.pullFinished(delivered.isEmpty ? .downloads : .promise))
        if delivered.isEmpty { _ = summary }
    }

    private func revealInDownloads(_ summary: FileDragSummary, transferID: UUID) {
        let urls = summary.items.map { downloadsDirectory.appendingPathComponent($0.name) }.filter { FileManager.default.fileExists(atPath: $0.path) }
        if !urls.isEmpty { NSWorkspace.shared.activateFileViewerSelecting(urls) }
    }

    private func cancelPull() {
        downloadTask?.cancel(); downloadTask = nil
        graceTask?.cancel(); graceTask = nil
        if let transferID, let files, files.items.contains(where: { $0.id == transferID && $0.active }) { try? files.cancel(transferID) }
        // Promises still waiting must be answered or the drop target hangs on them.
        for (_, promise) in promises { promise.completion(FileDragError.notActive) }
        promises = [:]
    }

    /// Drops the staged files and the received job. Idempotent.
    private func cleanupFiles() {
        let transferID = self.transferID
        let staging = self.staging
        self.transferID = nil; self.staging = nil; pullDone = false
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

private extension Array {
    subscript(safe index: Int) -> Element? { indices.contains(index) ? self[index] : nil }
}

// MARK: AppKit pieces

/// 会话建立前挡住远端左键，避免落到下方应用；建立后由系统处理落点。
private final class FileDragPanel: NSPanel {
    init(screen: NSScreen, coordinator: FileDragTargetCoordinator) {
        super.init(contentRect: screen.frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        level = .screenSaver
        isOpaque = false
        backgroundColor = NSColor.black.withAlphaComponent(0.001)
        hasShadow = false
        ignoresMouseEvents = false
        isReleasedWhenClosed = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        let host = FileDragHostView(frame: NSRect(origin: .zero, size: screen.frame.size), coordinator: coordinator)
        host.autoresizingMask = [.width, .height]
        contentView = host
    }
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

private final class FileDragHostView: NSView, NSDraggingSource, NSFilePromiseProviderDelegate {
    private weak var coordinator: FileDragTargetCoordinator?
    init(frame: NSRect, coordinator: FileDragTargetCoordinator) {
        self.coordinator = coordinator
        super.init(frame: frame)
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    // NSDraggingSource
    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation { .copy }
    func ignoreModifierKeys(for session: NSDraggingSession) -> Bool { true }
    func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        Task { @MainActor [weak self] in self?.coordinator?.sessionEnded(operation: operation) }
    }

    // NSFilePromiseProviderDelegate
    func filePromiseProvider(_ filePromiseProvider: NSFilePromiseProvider, fileNameForType fileType: String) -> String {
        let index = filePromiseProvider.userInfo as? Int ?? 0
        return MainActor.assumeIsolated { coordinator?.itemName(at: index) ?? "文件" }
    }
    func filePromiseProvider(_ filePromiseProvider: NSFilePromiseProvider, writePromiseTo url: URL, completionHandler: @escaping (Error?) -> Void) {
        let index = filePromiseProvider.userInfo as? Int ?? 0
        let completion = UncheckedCompletion(completionHandler)
        Task { @MainActor [weak self] in
            self?.coordinator?.promiseRequested(index: index, url: url) { completion.call($0) }
        }
    }
    func operationQueue(for filePromiseProvider: NSFilePromiseProvider) -> OperationQueue {
        MainActor.assumeIsolated { coordinator?.promiseQueue ?? .main }
    }
}

private struct UncheckedCompletion: @unchecked Sendable {
    let handler: (Error?) -> Void
    init(_ handler: @escaping (Error?) -> Void) { self.handler = handler }
    func call(_ error: Error?) { handler(error) }
}

/// Small transient notice (top-right of the main screen), for outcomes the system drag UI does not report.
@MainActor
enum FileDragToast {
    private static var panel: NSPanel?
    private static var dismissal: Task<Void, Never>?

    static func show(_ text: String) {
        dismissal?.cancel(); panel?.orderOut(nil)
        let label = NSTextField(labelWithString: text)
        label.font = .systemFont(ofSize: 13, weight: .medium)
        label.textColor = .white
        label.lineBreakMode = .byTruncatingMiddle
        label.maximumNumberOfLines = 2
        label.preferredMaxLayoutWidth = 320
        label.sizeToFit()
        let size = NSSize(width: min(360, label.frame.width + 32), height: label.frame.height + 22)
        let effect = NSVisualEffectView(frame: NSRect(origin: .zero, size: size))
        effect.material = .hudWindow; effect.state = .active; effect.blendingMode = .behindWindow
        effect.wantsLayer = true; effect.layer?.cornerRadius = 12; effect.layer?.masksToBounds = true
        label.frame.origin = NSPoint(x: 16, y: 11)
        effect.addSubview(label)
        let screen = NSScreen.main ?? NSScreen.screens.first
        let origin = NSPoint(x: (screen?.visibleFrame.maxX ?? 800) - size.width - 20, y: (screen?.visibleFrame.maxY ?? 600) - size.height - 20)
        let toast = NSPanel(contentRect: NSRect(origin: origin, size: size), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        toast.level = .statusBar; toast.isOpaque = false; toast.backgroundColor = .clear; toast.hasShadow = true
        toast.ignoresMouseEvents = true; toast.isReleasedWhenClosed = false
        toast.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        toast.contentView = effect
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
