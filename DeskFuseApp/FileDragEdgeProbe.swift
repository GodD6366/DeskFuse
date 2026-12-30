import AppKit
import DeskFuseAppSupport
import DeskFuseCore

/// Only the shared part of a physical screen edge can receive a drag.
/// Keep hit testing in Quartz coordinates, including on displays above the primary.
struct FileDragEdge {
    static let approachInset = 64.0
    private let bounds: CGRect
    private let side: ScreenLayoutEdge

    init?(layout: ScreenLayout?, crossing: ScreenLayoutCrossing?, boundary: ScreenBoundary?) {
        if let crossing, let source = layout?.display(crossing.source) {
            let seam = crossing.seam
            let native = source.nativeBounds
            let scale = seam.sourceEdge.isVertical ? source.scaleY : source.scaleX
            let offset = (seam.overlap.lower - seam.sourceSpan.lower) / scale
            let span = seam.overlap.length / scale
            side = seam.sourceEdge
            bounds = side.isVertical
                ? CGRect(x: native.x, y: native.y + offset, width: native.width, height: span)
                : CGRect(x: native.x + offset, y: native.y, width: span, height: native.height)
        } else if let boundary, let edge = ScreenLayoutEdge(rawValue: boundary.side.rawValue) {
            let local = boundary.local
            side = edge
            bounds = CGRect(x: local.x, y: local.y, width: local.width, height: local.height)
        } else {
            return nil
        }
    }

    private func strip(_ depth: CGFloat) -> CGRect {
        let edge: CGRectEdge
        switch side {
        case .left: edge = .minXEdge
        case .right: edge = .maxXEdge
        case .above: edge = .minYEdge
        case .below: edge = .maxYEdge
        }
        return bounds.divided(atDistance: depth, from: edge).slice
    }

    func containsPointer(inset: CGFloat) -> Bool {
        guard let point = CGEvent(source: nil)?.location else { return false }
        return strip(inset).contains(point)
    }

    func panelFrame(depth: CGFloat) -> NSRect {
        // A pointer-centred panel can be half off-screen and never get a
        // draggingEntered callback. Stay fixed as the user slides along the seam.
        var rect = strip(depth).integral
        // WindowServer can truncate fractional negative positions toward zero.
        if side == .right, rect.maxX <= 0 { rect.size.width += 1 }
        if side == .below, rect.maxY <= 0 { rect.size.height += 1 }
        rect.origin.y = CGDisplayBounds(CGMainDisplayID()).maxY - rect.maxY
        return rect
    }
}

/// Register the destination before the pointer stops moving. Only inspect
/// content once the pointer actually reaches the edge. Never accept a local drop.
@MainActor
final class FileDragEdgeProbe: NSView {
    private let press: UInt32
    private let edge: FileDragEdge
    private var sessionBoard: (board: NSPasteboard, generation: Int)?

    init(edge: FileDragEdge, press: UInt32) {
        self.edge = edge
        self.press = press
        super.init(frame: NSRect(origin: .zero, size: edge.panelFrame(depth: 2).size))
        autoresizingMask = [.width, .height]
        registerForDraggedTypes([.fileURL, .png, .tiff, .string])
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    override var mouseDownCanMoveWindow: Bool { false }

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        guard currentPress, sender.draggingSourceOperationMask.contains(.copy) else {
            sessionBoard = nil
            return []
        }
        let board = sender.draggingPasteboard
        sessionBoard = (board, board.changeCount)
        return .copy
    }

    override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
        draggingEntered(sender)
    }

    override func draggingExited(_ sender: (any NSDraggingInfo)?) { sessionBoard = nil }
    override func prepareForDragOperation(_ sender: any NSDraggingInfo) -> Bool { false }

    private var currentPress: Bool {
        CGEventSource.buttonState(.hidSystemState, button: .left) &&
            CGEventSource.counterForEventType(.hidSystemState, eventType: .leftMouseDown) == press
    }

    func show() -> NSPanel {
        let panel = NSPanel(contentRect: edge.panelFrame(depth: 2), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.level = .screenSaver
        panel.animationBehavior = .none
        panel.isOpaque = false
        panel.backgroundColor = NSColor.black.withAlphaComponent(0.01)
        panel.hasShadow = false
        panel.hidesOnDeactivate = false
        panel.canHide = false
        panel.ignoresMouseEvents = false
        panel.isMovable = false
        panel.isMovableByWindowBackground = false
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.contentView = self
        panel.orderFrontRegardless()
        return panel
    }

    func waitForEdge() async -> Bool {
        // A clamped cursor may produce no further motion event. The monitor
        // resumes immediately on retreat, release, or a change of press.
        let deadline = NativePairingClock.milliseconds + 650
        while !Task.isCancelled, currentPress, edge.containsPointer(inset: FileDragEdge.approachInset) {
            if edge.containsPointer(inset: 2) {
                // Until contact, leave local drop targets outside the two-point
                // seam alone. A fast jump may need a wider in-screen destination.
                if sessionBoard == nil { window?.setFrame(edge.panelFrame(depth: 48), display: false) }
                return true
            }
            guard NativePairingClock.milliseconds < deadline else { break }
            try? await Task.sleep(for: .milliseconds(8))
        }
        return false
    }

    func read(reportFailure: Bool) async throws -> FileDragSourceCoordinator.Carry? {
        let deadline = NativePairingClock.milliseconds + 350
        var unreadableFiles = false
        while !Task.isCancelled, currentPress, edge.containsPointer(inset: 8) {
            if let (board, generation) = sessionBoard, generation == board.changeCount {
                if let carry = try FileDragSourceCoordinator.carryFromPasteboard(press: press, board: board) {
                    DFLog.info("filedrag", "source native drag detected")
                    return carry
                }
                unreadableFiles = FileDragPasteboard.hasFileURLs(board)
            }
            guard NativePairingClock.milliseconds < deadline else {
                if reportFailure {
                    DFLog.info("filedrag", "source probe timeout entered=\(sessionBoard != nil) fileURLs=\(unreadableFiles)")
                }
                if reportFailure, unreadableFiles {
                    FileDragToast.show("无法读取所选文件。一次最多拖动 \(FileDragSummary.maximumItems) 项，不支持符号链接。")
                }
                break
            }
            try? await Task.sleep(for: .milliseconds(15))
        }
        return nil
    }
}
