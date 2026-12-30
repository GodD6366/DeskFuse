import AppKit
import DeskFuseAppSupport
import DeskFuseCore

/// Ask the active AppKit dragging session for its own pasteboard. The panel
/// only exists at an eligible seam and never accepts a drop on this Mac.
@MainActor
final class FileDragEdgeProbe: NSView {
    private let press: UInt32
    private var carry: FileDragSourceCoordinator.Carry?
    private var readError: (any Error)?
    private var unreadableFiles = false
    private var retried = false

    private init(size: NSSize, press: UInt32) {
        self.press = press
        super.init(frame: NSRect(origin: .zero, size: size))
        registerForDraggedTypes([.fileURL, .png, .tiff, .string])
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    override var mouseDownCanMoveWindow: Bool { false }

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        guard currentPress else { return [] }
        guard sender.draggingSourceOperationMask.contains(.copy) else {
            DFLog.info("filedrag", "source native drag does not allow copy")
            return []
        }
        let board = sender.draggingPasteboard
        do { carry = try FileDragSourceCoordinator.carryFromPasteboard(press: press, board: board) }
        catch { readError = error; return [] }
        unreadableFiles = carry == nil && FileDragPasteboard.hasFileURLs(board)
        DFLog.info("filedrag", "source native drag entered readable=\(carry != nil)")
        // Keep receiving native updates, but never complete a local drop.
        return .copy
    }

    override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
        // Some sources publish types before the file URLs are readable.
        guard currentPress, readError == nil else { return [] }
        if carry != nil { return .copy }
        guard !retried else { return [] }
        retried = true
        return draggingEntered(sender)
    }

    override func prepareForDragOperation(_ sender: any NSDraggingInfo) -> Bool { false }

    private var currentPress: Bool {
        CGEventSource.buttonState(.hidSystemState, button: .left) &&
            CGEventSource.counterForEventType(.hidSystemState, eventType: .leftMouseDown) == press
    }

    static func read(at location: CGPoint, press: UInt32, reportFailure: Bool) async throws -> FileDragSourceCoordinator.Carry? {
        // Sample Quartz just like the boundary monitor. NSEvent.mouseLocation
        // can lag while Finder is tracking a fast drag.
        let screenTop = CGDisplayBounds(CGMainDisplayID()).maxY
        func pointer() -> NSPoint? {
            guard let point = CGEvent(source: nil)?.location else { return nil }
            return NSPoint(x: point.x, y: screenTop - point.y)
        }
        guard let center = pointer(), abs(center.x - location.x) <= 48,
              abs(center.y - (screenTop - location.y)) <= 48 else { return nil }
        let frame = NSRect(x: center.x - 24, y: center.y - 24, width: 48, height: 48)
        let view = FileDragEdgeProbe(size: frame.size, press: press)
        guard view.currentPress else { return nil }
        let panel = NSPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.level = .screenSaver
        panel.animationBehavior = .none
        panel.isOpaque = false
        panel.backgroundColor = NSColor.black.withAlphaComponent(0.01)
        panel.hasShadow = false
        panel.hidesOnDeactivate = false
        panel.isMovable = false
        panel.isMovableByWindowBackground = false
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.contentView = view
        panel.orderFrontRegardless()
        defer { panel.orderOut(nil) }

        // Let AppKit dispatch draggingEntered without blocking the main thread.
        let deadline = NativePairingClock.milliseconds + 300
        while !Task.isCancelled, view.currentPress, let current = pointer(), frame.contains(current) {
            if let error = view.readError { throw error }
            if let carry = view.carry { return carry }
            guard NativePairingClock.milliseconds < deadline else {
                if reportFailure {
                    DFLog.info("filedrag", "source native probe timeout fileURLs=\(view.unreadableFiles)")
                }
                if reportFailure, view.unreadableFiles {
                    FileDragToast.show("无法读取所选文件。一次最多拖动 \(FileDragSummary.maximumItems) 项，不支持符号链接。")
                }
                break
            }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return nil
    }
}
