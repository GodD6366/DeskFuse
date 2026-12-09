import AppKit
import DeskFuseAppSupport
import DeskFuseCore
import Observation
import SwiftUI

@MainActor @Observable
final class FileShelfController: NSObject, NSWindowDelegate {
    private(set) var shelf = NativeFileShelf()
    private(set) var sending = false
    private(set) var preparingCount = 0
    private(set) var expanded = false
    private(set) var message: String?
    @ObservationIgnored var onReveal: (() -> Void)?
    @ObservationIgnored var onLocalAdd: (([URL]) -> Void)?
    @ObservationIgnored var onLocalRemove: (([URL]) -> Void)?
    @ObservationIgnored private var panel: NSPanel?
    @ObservationIgnored private var monitor: FileShelfShakeMonitor?

    func start(runtime: AppRuntime) {
        guard runtime.preferences.fileShelfAvailable, monitor == nil else { return }
        monitor = FileShelfShakeMonitor(ignore: { [weak self] window in
            window != nil && window === self?.panel
        }, reveal: { [weak self, weak runtime] in
            guard let runtime else { return }
            self?.revealFromShake(runtime: runtime)
        })
    }

    func revealFromShake(runtime: AppRuntime) {
        guard runtime.preferences.fileShelfAvailable else { return }
        present(runtime: runtime, followPointer: true)
        onReveal?()
    }

    func toggle(runtime: AppRuntime) {
        guard runtime.preferences.fileShelfAvailable else { return }
        if panel != nil { close(); return }
        present(runtime: runtime, followPointer: false)
        onReveal?()
    }

    func show(runtime: AppRuntime) {
        guard runtime.preferences.fileShelfAvailable else { return }
        present(runtime: runtime, followPointer: false)
    }

    private func present(runtime: AppRuntime, followPointer: Bool) {
        let window: NSPanel
        if let panel {
            guard followPointer else { panel.orderFrontRegardless(); return }
            window = panel
        } else {
            expanded = false
            let rect = NSRect(origin: .zero, size: DFMetrics.fileShelfSize)
            window = NSPanel(contentRect: rect, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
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
            panel = window
        }
        let pointer = NSEvent.mouseLocation
        if let screen = NSScreen.screens.first(where: { $0.frame.contains(pointer) }) ?? NSScreen.main {
            let size = window.frame.size
            let origin = NSPoint(x: pointer.x + DFSpace.m, y: pointer.y - size.height / 2)
            window.setFrame(Self.constrained(origin: origin, size: size, screen: screen), display: true)
        } else { window.center() }
        window.orderFrontRegardless()
    }

    private static func constrained(origin: NSPoint, size: NSSize, screen: NSScreen) -> NSRect {
        let visible = screen.visibleFrame.insetBy(dx: DFSpace.m, dy: DFSpace.m)
        return NSRect(x: max(visible.minX, min(visible.maxX - size.width, origin.x)),
                      y: max(visible.minY, min(visible.maxY - size.height, origin.y)), width: size.width, height: size.height)
    }

    func toggleExpanded() {
        guard let panel, let screen = panel.screen ?? NSScreen.main else { return }
        expanded.toggle()
        let size = expanded ? DFMetrics.fileShelfExpandedSize : DFMetrics.fileShelfSize
        let origin = NSPoint(x: panel.frame.minX, y: panel.frame.maxY - size.height)
        panel.setFrame(Self.constrained(origin: origin, size: size, screen: screen), display: true,
                       animate: !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
    }

    func stop() { monitor = nil; close() }
    func setPreparing(_ count: Int) { preparingCount = max(0, count) }
    func report(_ message: String) { self.message = message }
    func close() { panel?.close() }
    func windowWillClose(_ notification: Notification) { panel = nil }

    func add(_ urls: [URL]) {
        let count = shelf.urls.count
        addRemote(urls)
        if shelf.urls.count > count { onLocalAdd?(Array(shelf.urls.dropFirst(count))) }
    }

    func addRemote(_ urls: [URL]) { shelf.add(urls); message = nil }

    func remove(_ urls: [URL]) {
        let old = shelf.urls
        removeRemote(urls)
        let remaining = Set(shelf.urls)
        let removed = old.filter { !remaining.contains($0) }
        if !removed.isEmpty { onLocalRemove?(removed) }
    }

    func removeRemote(_ urls: [URL]) { shelf.remove(urls) }
    func clear() { remove(shelf.urls) }

    func send(to session: DevicesPeerSession) async {
        guard !sending else { return }
        sending = true; message = nil
        defer { sending = false }
        do {
            try await shelf.send(using: session.sendFiles)
        } catch NativeFileShelf.SendError.noAvailableFiles {
            message = "原文件不可用，请确认位置后重新拖入。"
        } catch TransferError.closed {
            message = "设备已断开，请连接后重试。"
        } catch TransferError.inUse {
            message = "该设备正在传输，请稍后重试。"
        } catch {
            message = TransferConnection.recovery(error)
        }
    }
}
