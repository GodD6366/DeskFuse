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
    // Give AppKit an in-screen destination before the cursor is clamped.
    // The wider hit area never authorizes crossing by itself.
    private static let approachDepth: CGFloat = 16
    private let press: UInt32
    private let edge: FileDragEdge
    private(set) var receivedNativeEvent = false
    private(set) var sawBoardChange = false
    private(set) var stopReason = "interrupted"
    private var selectedSequence: Int?
    private var sessionBoard: (sequence: Int, board: NSPasteboard, generation: Int)?

    init(edge: FileDragEdge, press: UInt32) {
        self.edge = edge
        self.press = press
        super.init(frame: NSRect(origin: .zero, size: edge.panelFrame(depth: Self.approachDepth).size))
        autoresizingMask = [.width, .height]
        registerForDraggedTypes([.fileURL, .URL, NSPasteboard.PasteboardType("NSFilenamesPboardType"), .png, .tiff, .string])
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    override var mouseDownCanMoveWindow: Bool { false }

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        receivedNativeEvent = true
        let mask = sender.draggingSourceOperationMask
        // Generic lets the destination define its operation. We only make a
        // copy, never accept a move/link-only source or commit a local drop.
        guard currentPress, !mask.intersection([.copy, .generic]).isEmpty else {
            stopReason = "native-rejected"
            sessionBoard = nil
            return []
        }
        stopReason = "native-unreadable"
        let board = sender.draggingPasteboard
        sessionBoard = (sender.draggingSequenceNumber, board, board.changeCount)
        return mask.contains(.copy) ? .copy : .generic
    }

    override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
        draggingEntered(sender)
    }

    override func draggingExited(_ sender: (any NSDraggingInfo)?) {
        stopReason = "native-exited"
        sessionBoard = nil
    }
    override func prepareForDragOperation(_ sender: any NSDraggingInfo) -> Bool { false }

    private var currentPress: Bool {
        CGEventSource.buttonState(.hidSystemState, button: .left) &&
            CGEventSource.counterForEventType(.hidSystemState, eventType: .leftMouseDown) == press
    }

    var sessionIsCurrent: Bool {
        if !receivedNativeEvent { return true }
        guard let sessionBoard, sessionBoard.board.changeCount == sessionBoard.generation else { return false }
        return selectedSequence == nil || sessionBoard.sequence == selectedSequence
    }

    func show() -> NSPanel {
        let panel = NSPanel(contentRect: edge.panelFrame(depth: Self.approachDepth),
                            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isFloatingPanel = true
        panel.becomesKeyOnlyIfNeeded = true
        panel.level = .popUpMenu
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
        let start = NativePairingClock.milliseconds
        // The tap can see a jump to the edge before the global cursor query
        // catches up. Keep the host alive briefly for that same press only.
        while !Task.isCancelled, currentPress, !edge.containsPointer(inset: FileDragEdge.approachInset),
              NativePairingClock.milliseconds < start + 48 {
            try? await Task.sleep(for: .milliseconds(4))
        }
        while !Task.isCancelled, currentPress, edge.containsPointer(inset: FileDragEdge.approachInset) {
            if edge.containsPointer(inset: 2) {
                // A jump straight to the seam can miss the earlier entry.
                // Never resize under a live or explicitly rejected session.
                if !receivedNativeEvent { window?.setFrame(edge.panelFrame(depth: 48), display: true) }
                return true
            }
            guard NativePairingClock.milliseconds < start + 650 else { break }
            try? await Task.sleep(for: .milliseconds(8))
        }
        return false
    }

    func read(baseline: @MainActor () -> FileDragBaseline?, reportFailure: Bool,
              verify: @MainActor (FileDragSourceCoordinator.Carry) async throws -> Bool) async throws -> FileDragSourceCoordinator.Carry? {
        let start = NativePairingClock.milliseconds
        var unreadableFiles = false
        var boardError: (any Error)?
        while !Task.isCancelled, currentPress, edge.containsPointer(inset: 8) {
            if let (sequence, board, generation) = sessionBoard, generation == board.changeCount {
                if let carry = try FileDragSourceCoordinator.carryFromPasteboard(press: press, board: board) {
                    guard try await verify(carry), sessionBoard?.sequence == sequence,
                          sessionBoard?.generation == generation else {
                        stopReason = "native-changed"
                        return nil
                    }
                    selectedSequence = sequence
                    return carry
                }
                unreadableFiles = FileDragPasteboard.hasFileURLs(board)
            } else if !receivedNativeEvent, boardError == nil, NativePairingClock.milliseconds >= start + 15,
                      let currentBaseline = baseline(),
                      FileDragPasteboard.board.changeCount != currentBaseline.changeCount {
                sawBoardChange = true
                // Finder and the down callback may arrive after the first edge sample. Never let a
                // named board override an explicit rejection or a native exit.
                let probe = FileDragPasteboard.probe(heldButtons: [FileDragGate.leftButton], modifierHeld: false, baseline: currentBaseline)
                if FileDragGate.decide(probe, peerSupportsFileDrag: true) == .fileDrag {
                    do {
                        if let carry = try FileDragSourceCoordinator.carryFromPasteboard(press: press),
                           try await verify(carry), !receivedNativeEvent {
                            return carry
                        }
                    } catch {
                        // A native session may carry an additional file grant.
                        boardError = error
                    }
                    // File access can take longer than the probe deadline.
                    // Always process a native arrival during that await once.
                    if sessionBoard != nil { continue }
                }
            }
            // A one-sample jump can beat both Finder's first pasteboard write
            // and AppKit's draggingEntered. Keep watching while still held.
            let window: UInt64 = reportFailure && !receivedNativeEvent && !sawBoardChange ? 900 : 350
            guard NativePairingClock.milliseconds < start + window else {
                if !receivedNativeEvent, let boardError { throw boardError }
                if !receivedNativeEvent {
                    if baseline() == nil { stopReason = "no-baseline" }
                    else { stopReason = sawBoardChange ? "no-readable-payload" : "no-fresh-board" }
                } else if unreadableFiles { stopReason = "file-unreadable" }
                if reportFailure, unreadableFiles {
                    FileDragToast.show("无法读取所选文件。一次最多拖动 \(FileDragSummary.maximumItems) 项，不支持符号链接。")
                }
                return nil
            }
            try? await Task.sleep(for: .milliseconds(15))
        }
        stopReason = Task.isCancelled ? "cancelled" : currentPress ? "left-edge" : "press-ended"
        return nil
    }
}
