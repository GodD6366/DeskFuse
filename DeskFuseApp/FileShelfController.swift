import AppKit
import DeskFuseAppSupport
import DeskFuseCore
import Observation
import SwiftUI

enum FileShelfPlacement {
    /// Converts a pointer position in AppKit screen coordinates (bottom-left origin) into a
    /// platform-neutral normalized anchor (0...1, top-left origin) inside the screen's visible frame.
    static func anchor(forPointer pointer: NSPoint, traySize: NSSize, in visibleFrame: NSRect, inset: CGFloat = DFSpace.m) -> ShelfAnchor {
        let bounds = placementBounds(visibleFrame: visibleFrame, traySize: traySize, inset: inset)
        let availW = max(0, bounds.width - traySize.width)
        let availH = max(0, bounds.height - traySize.height)
        let x = max(bounds.minX, min(bounds.minX + availW, pointer.x + inset))
        let y = max(bounds.minY, min(bounds.minY + availH, pointer.y - traySize.height / 2))
        let rx = availW > 0 ? Double((x - bounds.minX) / availW) : 0.5
        let topOffset = (bounds.maxY - traySize.height) - y
        let ry = availH > 0 ? Double(topOffset / availH) : 0.5
        return ShelfAnchor(x: rx, y: ry)
    }

    /// Maps a platform-neutral normalized anchor (0...1, top-left origin) back to the visible tray
    /// frame in AppKit coordinates for any display.
    static func trayRect(for anchor: ShelfAnchor, traySize: NSSize, in visibleFrame: NSRect, inset: CGFloat = DFSpace.m) -> NSRect {
        let bounds = placementBounds(visibleFrame: visibleFrame, traySize: traySize, inset: inset)
        let width = min(traySize.width, bounds.width)
        let height = min(traySize.height, bounds.height)
        let availW = max(0, bounds.width - width)
        let availH = max(0, bounds.height - height)
        let x = bounds.minX + CGFloat(anchor.x) * availW
        let y = (bounds.maxY - height) - CGFloat(anchor.y) * availH
        return NSRect(x: x.rounded(), y: y.rounded(), width: width, height: height)
    }

    /// Converts an already-positioned visible tray rect in AppKit coordinates into a
    /// platform-neutral normalized anchor (0...1, top-left origin) inside the screen's visible frame.
    static func anchor(forTrayRect trayRect: NSRect, in visibleFrame: NSRect, inset: CGFloat = DFSpace.m) -> ShelfAnchor {
        let bounds = placementBounds(visibleFrame: visibleFrame, traySize: trayRect.size, inset: inset)
        let availW = max(0, bounds.width - trayRect.width)
        let availH = max(0, bounds.height - trayRect.height)
        let clampedX = max(bounds.minX, min(bounds.minX + availW, trayRect.minX))
        let clampedY = max(bounds.minY, min(bounds.minY + availH, trayRect.minY))
        let rx = availW > 0 ? Double((clampedX - bounds.minX) / availW) : 0.5
        let topOffset = (bounds.maxY - trayRect.height) - clampedY
        let ry = availH > 0 ? Double(topOffset / availH) : 0.5
        return ShelfAnchor(x: rx, y: ry)
    }

    /// Expands the visible tray frame by the transparent shadow margin on every side so the
    /// floating glass drop shadow never clips at the panel edges.
    static func windowRect(for trayRect: NSRect, shadowPad: CGFloat = DFMetrics.fileShelfShadowPad) -> NSRect {
        trayRect.insetBy(dx: -shadowPad, dy: -shadowPad)
    }

    private static func placementBounds(visibleFrame: NSRect, traySize: NSSize, inset: CGFloat) -> NSRect {
        let candidate = visibleFrame.insetBy(dx: inset, dy: inset)
        if candidate.width >= traySize.width, candidate.height >= traySize.height {
            return candidate
        }
        return visibleFrame
    }
}

@MainActor @Observable
final class FileShelfController: NSObject, NSWindowDelegate {
    private(set) var shelf = NativeFileShelf()
    private(set) var selectedURL: URL?
    @ObservationIgnored let preview = HistoryPanelSystemQuickLook()
    private(set) var sending = false
    private(set) var preparingCount = 0
    private(set) var expanded = false
    private(set) var message: String?
    private(set) var currentAnchor: ShelfAnchor = .center
    var isVisible: Bool { !panels.isEmpty }
    @ObservationIgnored var onReveal: ((ShelfAnchor) -> Void)?
    @ObservationIgnored var onLocalClose: (() -> Void)?
    @ObservationIgnored var onLocalAdd: (([URL]) -> Void)?
    @ObservationIgnored var onLocalRemove: (([URL]) -> Void)?
    @ObservationIgnored private var panels: [NSPanel] = []
    @ObservationIgnored private var monitor: FileShelfShakeMonitor?
    @ObservationIgnored private var screenObserver: NSObjectProtocol?
    @ObservationIgnored private weak var boundRuntime: AppRuntime?
    @ObservationIgnored private var suppressCloseCallback = false

    func start(runtime: AppRuntime) {
        boundRuntime = runtime
        guard runtime.preferences.fileShelfAvailable, runtime.devices?.gameActive != true, monitor == nil else { return }
        monitor = FileShelfShakeMonitor(ignore: { [weak self] window in
            guard let self, let window else { return false }
            return self.panels.contains { $0 === window }
        }, reveal: { [weak self, weak runtime] in
            guard let runtime else { return }
            self?.revealFromShake(runtime: runtime)
        })
        if screenObserver == nil {
            screenObserver = NotificationCenter.default.addObserver(
                forName: NSApplication.didChangeScreenParametersNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, !self.panels.isEmpty, let runtime = self.boundRuntime else { return }
                    self.present(runtime: runtime, anchor: self.currentAnchor)
                }
            }
        }
    }

    func revealFromShake(runtime: AppRuntime) {
        guard runtime.preferences.fileShelfAvailable else { return }
        let anchor = pointerAnchor()
        present(runtime: runtime, anchor: anchor)
        onReveal?(anchor)
    }

    func toggle(runtime: AppRuntime) {
        guard runtime.preferences.fileShelfAvailable, runtime.devices?.gameActive != true else { return }
        if !panels.isEmpty { close(); return }
        let anchor = pointerAnchor()
        present(runtime: runtime, anchor: anchor)
        onReveal?(anchor)
    }

    func show(runtime: AppRuntime, anchor: ShelfAnchor? = nil) {
        guard runtime.preferences.fileShelfAvailable, runtime.devices?.gameActive != true else { return }
        present(runtime: runtime, anchor: anchor ?? currentAnchor)
    }

    func hideRemote() {
        closePanels(notifyLocal: false)
    }

    private func pointerAnchor() -> ShelfAnchor {
        let pointer = NSEvent.mouseLocation
        let screen = NSScreen.screens.first(where: { $0.frame.contains(pointer) }) ?? NSScreen.main
        guard let screen else { return .center }
        let traySize = expanded ? DFMetrics.fileShelfExpandedSize : DFMetrics.fileShelfSize
        return FileShelfPlacement.anchor(forPointer: pointer, traySize: traySize, in: screen.visibleFrame)
    }

    private func present(runtime: AppRuntime, anchor: ShelfAnchor) {
        boundRuntime = runtime
        currentAnchor = anchor
        if panels.isEmpty {
            expanded = false
            select(shelf.urls.last)
        }
        let screens = NSScreen.screens.isEmpty ? [NSScreen.main].compactMap { $0 } : NSScreen.screens
        let traySize = expanded ? DFMetrics.fileShelfExpandedSize : DFMetrics.fileShelfSize

        if panels.count > screens.count {
            let extras = Array(panels.dropFirst(screens.count))
            panels = Array(panels.prefix(screens.count))
            suppressCloseCallback = true
            for extra in extras { extra.close() }
            suppressCloseCallback = false
        }

        if screens.isEmpty {
            let window = panels.first ?? makePanel(runtime: runtime, size: traySize)
            if panels.isEmpty { panels = [window] }
            window.center()
            window.orderFrontRegardless()
            return
        }

        for (index, screen) in screens.enumerated() {
            let trayRect = FileShelfPlacement.trayRect(for: anchor, traySize: traySize, in: screen.visibleFrame)
            let frame = FileShelfPlacement.windowRect(for: trayRect)
            let window: NSPanel
            if index < panels.count {
                window = panels[index]
            } else {
                window = makePanel(runtime: runtime, size: traySize)
                panels.append(window)
            }
            window.setFrame(frame, display: true)
            window.orderFrontRegardless()
        }
    }

    private func makePanel(runtime: AppRuntime, size: NSSize) -> NSPanel {
        let windowSize = NSSize(width: size.width + DFMetrics.fileShelfShadowPad * 2,
                                height: size.height + DFMetrics.fileShelfShadowPad * 2)
        let rect = NSRect(origin: .zero, size: windowSize)
        let window = FileShelfPanel(contentRect: rect, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        window.onSpace = { [weak self, weak window] in
            if let window { self?.togglePreview(from: window) }
        }
        window.title = "文件暂存抽屉"
        window.isReleasedWhenClosed = false
        window.level = .floating
        window.becomesKeyOnlyIfNeeded = true
        window.isFloatingPanel = true
        window.hidesOnDeactivate = false
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        window.contentView = FileShelfView.surface(controller: self, runtime: runtime, rect: rect)
        window.delegate = self
        return window
    }

    func select(_ url: URL?) {
        guard selectedURL != url else { return }
        preview.close()
        selectedURL = url
    }

    private func togglePreview(from source: NSPanel) {
        if preview.close() { return }
        guard let runtime = boundRuntime, let url = selectedURL,
              shelf.urls.contains(url) else { return }
        guard FileManager.default.fileExists(atPath: url.path) else {
            report("原文件不可用，请确认位置后重新拖入。")
            return
        }
        message = nil
        let window = FileShelfPanel(
            contentRect: .zero, styleMask: [.titled, .closable, .resizable, .nonactivatingPanel],
            backing: .buffered, defer: false
        )
        window.level = NSWindow.Level(rawValue: NSWindow.Level.floating.rawValue + 1)
        window.hidesOnDeactivate = false
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        window.onSpace = { [weak self, weak source] in
            self?.preview.close()
            source?.makeKey()
        }
        window.onEscape = window.onSpace
        preview.showLocalFile(url, in: window, on: source.screen, runtime: runtime)
    }

    func toggleExpanded() {
        guard !panels.isEmpty else { return }
        expanded.toggle()
        select(shelf.urls.last)
        let traySize = expanded ? DFMetrics.fileShelfExpandedSize : DFMetrics.fileShelfSize
        let animate = !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let screens = NSScreen.screens
        for (index, panel) in panels.enumerated() {
            let screen = (index < screens.count ? screens[index] : nil) ?? panel.screen ?? NSScreen.main
            guard let screen else { continue }
            let trayRect = FileShelfPlacement.trayRect(for: currentAnchor, traySize: traySize, in: screen.visibleFrame)
            let frame = FileShelfPlacement.windowRect(for: trayRect)
            panel.setFrame(frame, display: true, animate: animate)
        }
    }

    /// Commits a user-driven window reposition, aligning all local displays to the new
    /// normalized relative position and syncing it to participating peers.
    func didReposition(panel: NSPanel) {
        let trayRect = panel.frame.insetBy(dx: DFMetrics.fileShelfShadowPad, dy: DFMetrics.fileShelfShadowPad)
        let center = NSPoint(x: trayRect.midX, y: trayRect.midY)
        let screen = NSScreen.screens.first(where: { $0.frame.contains(center) }) ?? panel.screen ?? NSScreen.main
        guard let screen else { return }
        let newAnchor = FileShelfPlacement.anchor(forTrayRect: trayRect, in: screen.visibleFrame)
        currentAnchor = newAnchor
        let traySize = expanded ? DFMetrics.fileShelfExpandedSize : DFMetrics.fileShelfSize
        let animate = !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let screens = NSScreen.screens
        for (index, candidate) in panels.enumerated() {
            let targetScreen = (index < screens.count ? screens[index] : nil) ?? candidate.screen ?? screen
            let alignedTray = FileShelfPlacement.trayRect(for: newAnchor, traySize: traySize, in: targetScreen.visibleFrame)
            let targetFrame = FileShelfPlacement.windowRect(for: alignedTray)
            candidate.setFrame(targetFrame, display: true, animate: candidate !== panel && animate)
        }
        onReveal?(newAnchor)
    }

    func stop() {
        monitor = nil
        if let screenObserver {
            NotificationCenter.default.removeObserver(screenObserver)
            self.screenObserver = nil
        }
        closePanels(notifyLocal: false)
    }
    func setPreparing(_ count: Int) { preparingCount = max(0, count) }
    func report(_ message: String) { self.message = message }
    func close() { closePanels(notifyLocal: true) }

    private func closePanels(notifyLocal: Bool) {
        preview.close()
        selectedURL = nil
        guard !panels.isEmpty else { return }
        let closing = panels
        panels.removeAll()
        suppressCloseCallback = true
        for panel in closing { panel.close() }
        suppressCloseCallback = false
        if notifyLocal { onLocalClose?() }
    }

    func windowWillClose(_ notification: Notification) {
        guard !suppressCloseCallback else { return }
        guard let closed = notification.object as? NSPanel else { return }
        preview.close()
        selectedURL = nil
        panels.removeAll { $0 === closed }
        if !panels.isEmpty {
            closePanels(notifyLocal: false)
        }
        onLocalClose?()
    }

    func add(_ urls: [URL]) {
        let count = shelf.urls.count
        addRemote(urls)
        if shelf.urls.count > count { onLocalAdd?(Array(shelf.urls.dropFirst(count))) }
    }

    func addRemote(_ urls: [URL]) {
        shelf.add(urls)
        DFLog.info("shelf", "add requested=\(urls.count) total=\(shelf.urls.count)")
        if !expanded || selectedURL == nil { select(shelf.urls.last) }
        message = nil
    }

    func move(_ source: URL, relativeTo target: URL, after: Bool) {
        guard expanded, !sending else { return }
        shelf.move(source, relativeTo: target, after: after)
    }

    func remove(_ urls: [URL]) {
        let old = shelf.urls
        removeRemote(urls)
        let remaining = Set(shelf.urls)
        let removed = old.filter { !remaining.contains($0) }
        if !removed.isEmpty { onLocalRemove?(removed) }
    }

    func removeRemote(_ urls: [URL]) {
        shelf.remove(urls)
        DFLog.info("shelf", "remove requested=\(urls.count) total=\(shelf.urls.count)")
        if let selectedURL, !shelf.urls.contains(selectedURL) { select(shelf.urls.last) }
    }
    func clear() { remove(shelf.urls) }

    /// Keep the CLI result bound to exactly the batch passed to the transfer connection.
    func sendCLI(to session: DevicesPeerSession, store: AITransferStore) async throws -> CLISendResult {
        guard !sending else { throw TransferError.inUse }
        sending = true; message = nil
        defer { sending = false }
        let urls = await shelf.refreshEntries().filter(\.isAvailable).map(\.url)
        try Task.checkCancellation()
        guard !urls.isEmpty else { throw NativeFileShelf.SendError.noAvailableFiles }
        return try await store.sendCLI(urls: urls, target: session)
    }

    func send(to session: DevicesPeerSession) async {
        guard !sending else { return }
        sending = true; message = nil
        defer { sending = false }
        do {
            try await shelf.send(using: session.sendFiles)
        } catch NativeFileShelf.SendError.noAvailableFiles {
            message = "原文件不可用，请确认位置后重新拖入。"
        } catch TransferError.closed {
            message = session.fileSendUnavailableReason ?? "文件通道已关闭，请重试。"
        } catch TransferError.inUse {
            message = "该设备正在传输，请稍后重试。"
        } catch {
            message = TransferConnection.recovery(error)
        }
    }
}
