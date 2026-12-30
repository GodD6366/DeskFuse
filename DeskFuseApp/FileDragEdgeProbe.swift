import AppKit
import DeskFuseCore

/// Ask the active AppKit dragging session for its own pasteboard. The panel
/// only exists at an eligible seam and never accepts a drop on this Mac.
@MainActor
final class FileDragEdgeProbe: NSView {
    private let press: UInt32
    private var carry: FileDragSourceCoordinator.Carry?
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
        guard currentPress, sender.draggingSourceOperationMask.contains(.copy) else { return [] }
        let board = sender.draggingPasteboard
        carry = FileDragSourceCoordinator.carryFromPasteboard(press: press, board: board)
        unreadableFiles = carry == nil && board.availableType(from: [.fileURL]) != nil
        DFLog.info("filedrag", "source native drag entered readable=\(carry != nil)")
        return []
    }

    override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
        // Some sources publish types before the file URLs are readable.
        guard carry == nil, !retried else { return [] }
        retried = true
        return draggingEntered(sender)
    }

    override func prepareForDragOperation(_ sender: any NSDraggingInfo) -> Bool { false }

    private var currentPress: Bool {
        CGEventSource.buttonState(.hidSystemState, button: .left) &&
            CGEventSource.counterForEventType(.hidSystemState, eventType: .leftMouseDown) == press
    }

    static func read(at location: CGPoint, press: UInt32, reportFailure: Bool) async -> FileDragSourceCoordinator.Carry? {
        let center = NSPoint(x: location.x, y: CGDisplayBounds(CGMainDisplayID()).maxY - location.y)
        let frame = NSRect(x: center.x - 24, y: center.y - 24, width: 48, height: 48)
        let view = FileDragEdgeProbe(size: frame.size, press: press)
        guard view.currentPress, frame.contains(NSEvent.mouseLocation) else { return nil }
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
        let deadline = NativePairingClock.milliseconds + 180
        while !Task.isCancelled, view.currentPress, frame.contains(NSEvent.mouseLocation) {
            if let carry = view.carry { return carry }
            guard NativePairingClock.milliseconds < deadline else {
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
