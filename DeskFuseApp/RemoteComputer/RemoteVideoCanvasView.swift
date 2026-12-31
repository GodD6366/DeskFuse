import AppKit
@preconcurrency import AVFoundation
import CoreMedia
import DeskFuseAppSupport
import DeskFuseCore
import Foundation

struct RemoteStreamStats: Equatable, Sendable {
    var fps: Int = 0
    var bitrateMbps: Double = 0
    var codecLabel: String = "H.264"
    var pixelWidth: Int = 0
    var pixelHeight: Int = 0
}

enum RemoteWindowShortcut: Sendable {
    case releaseControl
    case toggleFullScreenOrZoom
    case minimizeWindow
    case closeWindow
}

/// Zero-copy hardware-accelerated video canvas (`AVSampleBufferDisplayLayer`)
/// with full mouse, trackpad scroll, keyboard, and native macOS IME (`NSTextInputClient`)
/// input forwarding. Shared by both Remote Application proxy windows and Remote Desktop windows.
@MainActor
final class RemoteVideoCanvasView: NSView, @preconcurrency NSTextInputClient {
    enum PresentationMode {
        case application
        case desktop
    }

    let mode: PresentationMode
    var isInputEnabled: Bool = true {
        didSet {
            guard oldValue != isInputEnabled else { return }
            window?.invalidateCursorRects(for: self)
            if pointerInsideCanvas, window?.isKeyWindow == true {
                (isInputEnabled ? remoteCursor : NSCursor.arrow).set()
            }
        }
    }
    var scaleMode: RemoteScaleMode = .fit {
        didSet {
            if oldValue != scaleMode {
                panOffset = .zero
                updateVideoLayerFrame()
            }
        }
    }
    var cornerRadius: CGFloat = 0 {
        didSet {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            videoLayer.cornerCurve = .continuous
            videoLayer.cornerRadius = cornerRadius
            videoLayer.masksToBounds = cornerRadius > 0
            CATransaction.commit()
        }
    }

    var onMouse: ((RemoteMouseEvent) -> Void)?
    var onScroll: ((RemoteScrollEvent) -> Void)?
    var onKey: ((RemoteKeyEvent) -> Void)?
    var onTextCommit: ((String) -> Void)?
    var onReleaseInput: (() -> Void)?
    var onRequestKeyFrame: (() -> Void)?
    var onLocalShortcut: ((RemoteWindowShortcut) -> Bool)?
    var onPointerHover: ((NSPoint, CGSize) -> Void)?
    var onStatsUpdate: ((RemoteStreamStats) -> Void)?
    var onLogicalSizeChanged: ((CGSize) -> Void)?

    private let videoLayer = AVSampleBufferDisplayLayer()
    private let sampleBuilder = RemoteSampleBufferBuilder()

    private var remoteLogicalSize: CGSize = .zero
    private(set) var videoSize: CGSize = .zero
    private var contentRect: CGRect = .zero
    private var panOffset: CGPoint = .zero
    private var trackingArea: NSTrackingArea?
    private var remoteCursor: NSCursor = .arrow
    private var pointerInsideCanvas = false
    private var forwardedButtons: Set<UInt8> = []
    /// Left press in progress: where it went down in the window and on screen, and the window origin.
    private var leftPress: (windowPoint: NSPoint, screenPoint: NSPoint, windowOrigin: NSPoint)?
    /// The press turned into moving this window: the remote app's own window drag was taken over.
    private var isMovingWindow = false

    private var rawPressedKeys: Set<UInt16> = []
    private var markedTextStorage = ""
    private var markedSelectedRange = NSRange(location: 0, length: 0)
    private var lastInsertedInKeyDown = false
    private var lastMarkedInKeyDown = false
    private var lastMouseWindowPoint = NSPoint(x: 200, y: 200)

    // Live telemetry counters (updated per frame, flushed every 1s).
    private var framesInWindow = 0
    private var bytesInWindow = 0
    private var statsWindowStart = CFAbsoluteTimeGetCurrent()
    private var lastCodecLabel = "H.264"
    private var lastKeyFrameRequestAt: CFAbsoluteTime = 0

    init(mode: PresentationMode) {
        self.mode = mode
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = (mode == .desktop) ? NSColor.black.cgColor : NSColor.clear.cgColor
        videoLayer.videoGravity = .resize
        videoLayer.backgroundColor = (mode == .desktop) ? NSColor.black.cgColor : NSColor.clear.cgColor
        videoLayer.contentsScale = NSScreen.main?.backingScaleFactor ?? 2.0
        layer?.addSublayer(videoLayer)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("Programmatic view")
    }

    func bindSession(_ session: RemoteComputerSession?, sessionID: UUID, owner: NSWindowController) {
        onMouse = { [weak session, weak owner] event in
            guard owner != nil else { return }
            session?.sendMouse(sessionID: sessionID, event: event)
        }
        onScroll = { [weak session, weak owner] event in
            guard owner != nil else { return }
            session?.sendScroll(sessionID: sessionID, event: event)
        }
        onKey = { [weak session, weak owner] event in
            guard owner != nil else { return }
            session?.sendKey(sessionID: sessionID, event: event)
        }
        onTextCommit = { [weak session, weak owner] text in
            guard owner != nil else { return }
            session?.sendTextCommit(sessionID: sessionID, text: text)
        }
        onReleaseInput = { [weak session, weak owner] in
            guard owner != nil else { return }
            session?.releaseInput(sessionID: sessionID)
        }
        onRequestKeyFrame = { [weak session, weak owner] in
            guard owner != nil else { return }
            session?.requestKeyFrame(sessionID: sessionID)
        }
    }

    override var isOpaque: Bool { mode == .desktop }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
        videoLayer.contentsScale = scale
    }

    override func layout() {
        super.layout()
        updateVideoLayerFrame()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseMoved, .mouseEnteredAndExited, .enabledDuringMouseDrag, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        addCursorRect(bounds, cursor: isInputEnabled ? remoteCursor : .arrow)
    }

    // MARK: - Video Frame Ingestion

    func enqueue(_ frame: RemoteStreamFrame) {
        let incomingLogical = CGSize(width: CGFloat(frame.logicalWidth), height: CGFloat(frame.logicalHeight))
        let pixels = CGSize(width: Int(frame.pixelWidth), height: Int(frame.pixelHeight))
        let pixelsChanged = pixels != videoSize
        videoSize = pixels
        let sizeChanged = abs(incomingLogical.width - remoteLogicalSize.width) > 1.5
            || abs(incomingLogical.height - remoteLogicalSize.height) > 1.5
        if sizeChanged {
            remoteLogicalSize = incomingLogical
            if scaleMode == .fill { panOffset = .zero }
            updateVideoLayerFrame()
            onLogicalSizeChanged?(incomingLogical)
        } else if pixelsChanged && scaleMode == .fill {
            updateVideoLayerFrame()
        }

        if videoLayer.status == .failed || videoLayer.sampleBufferRenderer.requiresFlushToResumeDecoding {
            videoLayer.sampleBufferRenderer.flush()
            sampleBuilder.reset()
            requestKeyFrameThrottled()
        }

        do {
            guard let sampleBuffer = try sampleBuilder.makeSampleBuffer(from: frame) else {
                requestKeyFrameThrottled()
                return
            }
            if videoLayer.sampleBufferRenderer.isReadyForMoreMediaData {
                videoLayer.sampleBufferRenderer.enqueue(sampleBuffer)
            } else {
                videoLayer.sampleBufferRenderer.flush()
                if frame.isKeyFrame {
                    videoLayer.sampleBufferRenderer.enqueue(sampleBuffer)
                } else {
                    sampleBuilder.reset()
                    requestKeyFrameThrottled()
                }
            }
        } catch {
            videoLayer.sampleBufferRenderer.flush()
            sampleBuilder.reset()
            requestKeyFrameThrottled()
        }

        recordTelemetry(frame)
    }

    func resetDisplay() {
        videoLayer.sampleBufferRenderer.flush(removingDisplayedImage: true, completionHandler: nil)
        sampleBuilder.reset()
        remoteLogicalSize = .zero
        videoSize = .zero
        panOffset = .zero
        framesInWindow = 0
        bytesInWindow = 0
    }

    func updateRemoteCursor(_ kind: RemoteCursorKind) {
        let next: NSCursor = switch kind {
        case .arrow: .arrow
        case .iBeam: .iBeam
        case .pointingHand: .pointingHand
        case .openHand: .openHand
        case .closedHand: .closedHand
        case .resizeLeftRight: .resizeLeftRight
        case .resizeUpDown: .resizeUpDown
        case .crosshair: .crosshair
        }
        guard next !== remoteCursor else { return }
        remoteCursor = next
        window?.invalidateCursorRects(for: self)
        if pointerInsideCanvas, isInputEnabled, window?.isKeyWindow == true {
            remoteCursor.set()
        }
    }

    func releaseAllLocalState() {
        leftPress = nil
        isMovingWindow = false
        forwardedButtons.removeAll()
        rawPressedKeys.removeAll()
        markedTextStorage = ""
        onReleaseInput?()
    }

    private func requestKeyFrameThrottled() {
        let now = CFAbsoluteTimeGetCurrent()
        guard now - lastKeyFrameRequestAt >= 0.45 else { return }
        lastKeyFrameRequestAt = now
        onRequestKeyFrame?()
    }

    private func recordTelemetry(_ frame: RemoteStreamFrame) {
        framesInWindow += 1
        bytesInWindow += frame.avccBytes.count + frame.sps.count + frame.pps.count + frame.vps.count
        lastCodecLabel = frame.codec.label

        let now = CFAbsoluteTimeGetCurrent()
        let elapsed = now - statsWindowStart
        if elapsed >= 1.0 {
            let fps = Int((Double(framesInWindow) / elapsed).rounded())
            let mbps = (Double(bytesInWindow) * 8.0) / (elapsed * 1_000_000.0)
            framesInWindow = 0
            bytesInWindow = 0
            statsWindowStart = now
            onStatsUpdate?(RemoteStreamStats(
                fps: fps,
                bitrateMbps: mbps,
                codecLabel: lastCodecLabel,
                pixelWidth: Int(frame.pixelWidth),
                pixelHeight: Int(frame.pixelHeight)
            ))
        }
    }

    private func updateVideoLayerFrame() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let scaling: RemoteScaleMode = mode == .application ? .fit : scaleMode
        // The encoder rounds to even pixels. Use the actual image aspect for both drawing and input.
        let source = scaling == .fill ? videoSize : remoteLogicalSize
        contentRect = RemoteVideoViewport.contentRect(
            logicalSize: source.width > 0 && source.height > 0 ? source : bounds.size,
            containerSize: bounds.size,
            scaleMode: scaling,
            panOffset: panOffset
        )
        if scaling == .fill {
            panOffset = CGPoint(x: contentRect.midX - bounds.midX, y: contentRect.midY - bounds.midY)
        }
        videoLayer.frame = contentRect
        videoLayer.videoGravity = scaling == .fill ? .resizeAspect : .resize
        CATransaction.commit()
    }

    // MARK: - Pointer & Scroll Input

    override func mouseEntered(with event: NSEvent) {
        pointerInsideCanvas = true
        if mode == .application { onPointerHover?(convert(event.locationInWindow, from: nil), bounds.size) }
        if isInputEnabled, window?.isKeyWindow == true {
            remoteCursor.set()
        }
    }

    override func mouseExited(with event: NSEvent) {
        pointerInsideCanvas = false
        NSCursor.arrow.set()
        onPointerHover?(NSPoint(x: -1, y: -1), bounds.size)
        if mode == .application, isInputEnabled, forwardedButtons.isEmpty {
            // The window still has keyboard focus. Preserve any local IME composition.
            onReleaseInput?()
        }
    }

    override func mouseMoved(with event: NSEvent) {
        let local = convert(event.locationInWindow, from: nil)
        lastMouseWindowPoint = event.locationInWindow
        onPointerHover?(local, bounds.size)
        sendPointer(event, action: .move, button: 0, clamp: false)
    }

    override func mouseDown(with event: NSEvent) {
        focusSelf()
        lastMouseWindowPoint = event.locationInWindow
        if isInputEnabled, let window {
            leftPress = (event.locationInWindow, NSEvent.mouseLocation, window.frame.origin)
        }
        isMovingWindow = false
        sendPointer(event, action: .down, button: 0, clamp: false)
    }

    override func mouseUp(with event: NSEvent) {
        defer { leftPress = nil; isMovingWindow = false }
        if isMovingWindow, let press = leftPress {
            // Release where the press began so the host app's drag ends with its window in place.
            sendPointer(event, at: press.windowPoint, action: .up, button: 0, clamp: true)
            return
        }
        sendPointer(event, action: .up, button: 0, clamp: true)
    }

    /// The host reported that this drag moved the remote app's window. Move this window instead,
    /// the way dragging a local app's window would.
    func takeOverWindowDrag() {
        guard leftPress != nil, NSEvent.pressedMouseButtons & 1 != 0 else { return }
        isMovingWindow = true
        followPointerWithWindow()
    }

    private func followPointerWithWindow() {
        guard let press = leftPress, let window else { return }
        let mouse = NSEvent.mouseLocation
        window.setFrameOrigin(NSPoint(
            x: press.windowOrigin.x + mouse.x - press.screenPoint.x,
            y: press.windowOrigin.y + mouse.y - press.screenPoint.y
        ))
    }

    override func mouseDragged(with event: NSEvent) {
        if isMovingWindow {
            followPointerWithWindow()
            return
        }
        let local = convert(event.locationInWindow, from: nil)
        lastMouseWindowPoint = event.locationInWindow
        onPointerHover?(local, bounds.size)
        sendPointer(event, action: .drag, button: 0, clamp: true)
    }

    override func rightMouseDown(with event: NSEvent) {
        focusSelf()
        lastMouseWindowPoint = event.locationInWindow
        sendPointer(event, action: .down, button: 1, clamp: false)
    }

    override func rightMouseUp(with event: NSEvent) {
        sendPointer(event, action: .up, button: 1, clamp: true)
    }

    override func rightMouseDragged(with event: NSEvent) {
        sendPointer(event, action: .drag, button: 1, clamp: true)
    }

    override func otherMouseDown(with event: NSEvent) {
        focusSelf()
        sendPointer(event, action: .down, button: 2, clamp: false)
    }

    override func otherMouseUp(with event: NSEvent) {
        sendPointer(event, action: .up, button: 2, clamp: true)
    }

    override func otherMouseDragged(with event: NSEvent) {
        sendPointer(event, action: .drag, button: 2, clamp: true)
    }

    override func scrollWheel(with event: NSEvent) {
        if mode == .desktop, scaleMode == .fill, event.modifierFlags.contains(.option),
           contentRect.width > bounds.width || contentRect.height > bounds.height {
            if contentRect.width > bounds.width {
                panOffset.x += event.scrollingDeltaX == 0 ? event.scrollingDeltaY : event.scrollingDeltaX
            } else {
                panOffset.y -= event.scrollingDeltaY
            }
            updateVideoLayerFrame()
            return
        }
        if mode == .desktop && scaleMode == .actualSize && event.modifierFlags.contains(.option) {
            panOffset.x += event.scrollingDeltaX
            panOffset.y -= event.scrollingDeltaY
            updateVideoLayerFrame()
            return
        }
        guard isInputEnabled else { return }
        let local = convert(event.locationInWindow, from: nil)
        guard let normalized = RemoteVideoViewport.normalizedPoint(viewPoint: local, in: contentRect, clamp: false) else {
            return
        }
        let scroll = RemoteScrollEvent(
            x: normalized.x,
            y: normalized.y,
            deltaX: event.scrollingDeltaX,
            deltaY: event.scrollingDeltaY,
            continuous: event.hasPreciseScrollingDeltas,
            scrollPhase: UInt32(event.phase.rawValue),
            momentumPhase: UInt32(event.momentumPhase.rawValue),
            modifiers: Self.cgModifierFlags(from: event.modifierFlags)
        )
        onScroll?(scroll)
    }

    private func focusSelf() {
        if window?.firstResponder !== self {
            window?.makeFirstResponder(self)
        }
    }

    private func sendPointer(_ event: NSEvent, action: RemoteMouseEvent.Action, button: UInt8, clamp: Bool) {
        sendPointer(event, at: event.locationInWindow, action: action, button: button, clamp: clamp)
    }

    private func sendPointer(_ event: NSEvent, at windowPoint: NSPoint, action: RemoteMouseEvent.Action, button: UInt8, clamp: Bool) {
        guard isInputEnabled else { return }
        let local = convert(windowPoint, from: nil)
        guard let normalized = RemoteVideoViewport.normalizedPoint(viewPoint: local, in: contentRect, clamp: clamp) else {
            if mode == .application, action == .up, !forwardedButtons.isEmpty { releaseAllLocalState() }
            return
        }
        if mode == .application {
            switch action {
            case .down: forwardedButtons.insert(button)
            case .drag: guard forwardedButtons.contains(button) else { return }
            case .up: guard forwardedButtons.remove(button) != nil else { return }
            case .move: break
            }
        }
        let packet = RemoteMouseEvent(
            x: normalized.x,
            y: normalized.y,
            action: action,
            button: button,
            clickCount: UInt8(clamping: max(1, event.clickCount)),
            modifiers: Self.cgModifierFlags(from: event.modifierFlags)
        )
        onMouse?(packet)
        if mode == .application, action == .up, forwardedButtons.isEmpty,
           !bounds.contains(convert(event.locationInWindow, from: nil)) {
            onReleaseInput?()
        }
    }

    // MARK: - Keyboard & Native macOS IME

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard window?.isKeyWindow == true, event.type == .keyDown else {
            return super.performKeyEquivalent(with: event)
        }
        if let shortcut = Self.matchLocalShortcut(event), onLocalShortcut?(shortcut) == true {
            return true
        }
        guard isInputEnabled else {
            return super.performKeyEquivalent(with: event)
        }
        // Forward Command/Control/Option shortcuts (e.g. Cmd+C, Cmd+V, Cmd+W, Cmd+A) directly
        // to the remote window instead of triggering DeskFuse's local mainMenu items.
        // macOS suppresses keyUp for Command-modified keys, so pair down+up immediately when Command is held.
        let mods = event.modifierFlags.intersection([.command, .control, .option])
        guard !mods.isEmpty else { return super.performKeyEquivalent(with: event) }
        sendRawKey(event, action: .down)
        if mods.contains(.command) {
            sendRawKey(event, action: .up)
        } else {
            rawPressedKeys.insert(event.keyCode)
        }
        return true
    }

    override func keyDown(with event: NSEvent) {
        if let shortcut = Self.matchLocalShortcut(event), onLocalShortcut?(shortcut) == true {
            return
        }
        guard isInputEnabled else { return }

        let hasShortcutMod = !event.modifierFlags.intersection([.command, .control, .option]).isEmpty
        if hasShortcutMod || Self.isRawControlKey(event.keyCode) {
            if !markedTextStorage.isEmpty {
                let pending = markedTextStorage
                markedTextStorage = ""
                inputContext?.discardMarkedText()
                if event.keyCode == 36 || event.keyCode == 76 {
                    onTextCommit?(pending)
                    return
                }
            }
            rawPressedKeys.insert(event.keyCode)
            sendRawKey(event, action: .down)
            return
        }

        lastInsertedInKeyDown = false
        lastMarkedInKeyDown = false
        interpretKeyEvents([event])

        if !lastInsertedInKeyDown && !lastMarkedInKeyDown && markedTextStorage.isEmpty {
            rawPressedKeys.insert(event.keyCode)
            sendRawKey(event, action: .down)
        }
    }

    override func keyUp(with event: NSEvent) {
        guard isInputEnabled else { return }
        if rawPressedKeys.remove(event.keyCode) != nil {
            sendRawKey(event, action: .up)
        }
    }

    override func flagsChanged(with event: NSEvent) {
        guard isInputEnabled else { return }
        sendRawKey(event, action: .flags)
    }

    private func sendRawKey(_ event: NSEvent, action: RemoteKeyEvent.Action) {
        let packet = RemoteKeyEvent(
            keyCode: event.keyCode,
            action: action,
            isRepeat: action == .down && event.isARepeat,
            modifiers: Self.cgModifierFlags(from: event.modifierFlags)
        )
        onKey?(packet)
    }

    // MARK: - NSTextInputClient (Local Chinese / Multilingual IME)

    func insertText(_ string: Any, replacementRange: NSRange) {
        let text: String
        if let plain = string as? String {
            text = plain
        } else if let attributed = string as? NSAttributedString {
            text = attributed.string
        } else {
            return
        }
        markedTextStorage = ""
        markedSelectedRange = NSRange(location: 0, length: 0)
        lastInsertedInKeyDown = true
        guard isInputEnabled, !text.isEmpty else { return }
        onTextCommit?(text)
    }

    func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        if let plain = string as? String {
            markedTextStorage = plain
        } else if let attributed = string as? NSAttributedString {
            markedTextStorage = attributed.string
        } else {
            markedTextStorage = ""
        }
        markedSelectedRange = selectedRange
        lastMarkedInKeyDown = true
    }

    func unmarkText() {
        markedTextStorage = ""
        markedSelectedRange = NSRange(location: 0, length: 0)
    }

    func selectedRange() -> NSRange {
        NSRange(location: markedSelectedRange.location, length: markedSelectedRange.length)
    }

    func markedRange() -> NSRange {
        markedTextStorage.isEmpty
            ? NSRange(location: NSNotFound, length: 0)
            : NSRange(location: 0, length: markedTextStorage.utf16.count)
    }

    func hasMarkedText() -> Bool { !markedTextStorage.isEmpty }

    func attributedSubstring(forProposedRange range: NSRange, actualRange: NSRangePointer?) -> NSAttributedString? {
        nil
    }

    func validAttributesForMarkedText() -> [NSAttributedString.Key] { [] }

    func firstRect(forCharacterRange range: NSRange, actualRange: NSRangePointer?) -> NSRect {
        guard let window else { return .zero }
        let clampedX = min(max(lastMouseWindowPoint.x, 24), max(24, window.frame.width - 24))
        let clampedY = min(max(lastMouseWindowPoint.y - 18, 24), max(24, window.frame.height - 24))
        let windowRect = NSRect(x: clampedX, y: clampedY, width: 2, height: 18)
        return window.convertToScreen(windowRect)
    }

    func characterIndex(for point: NSPoint) -> Int { 0 }

    override func doCommand(by selector: Selector) {
        // Handled by raw key fallback in keyDown when interpretKeyEvents invokes a command selector.
    }

    // MARK: - Helpers

    private static func matchLocalShortcut(_ event: NSEvent) -> RemoteWindowShortcut? {
        let mods = event.modifierFlags.intersection([.control, .option, .command, .shift])
        // Ctrl + Option + Esc -> Release focus
        if event.keyCode == 53 && mods == [.control, .option] {
            return .releaseControl
        }
        // Ctrl + Option + Cmd + F / W / M -> Local window controls
        if mods == [.control, .option, .command] {
            switch event.keyCode {
            case 3: return .toggleFullScreenOrZoom // F
            case 13: return .closeWindow           // W
            case 46: return .minimizeWindow        // M
            default: return nil
            }
        }
        return nil
    }

    private static func isRawControlKey(_ keyCode: UInt16) -> Bool {
        switch keyCode {
        case 36, 48, 51, 53, 71, 76, 96...101, 103, 105, 106, 107, 109, 111, 113, 114, 115, 116, 117, 118, 119, 120, 121, 122, 123, 124, 125, 126:
            return true
        default:
            return false
        }
    }

    private static func cgModifierFlags(from flags: NSEvent.ModifierFlags) -> UInt64 {
        var cg = CGEventFlags()
        if flags.contains(.capsLock) { cg.insert(.maskAlphaShift) }
        if flags.contains(.shift) { cg.insert(.maskShift) }
        if flags.contains(.control) { cg.insert(.maskControl) }
        if flags.contains(.option) { cg.insert(.maskAlternate) }
        if flags.contains(.command) { cg.insert(.maskCommand) }
        if flags.contains(.function) { cg.insert(.maskSecondaryFn) }
        return cg.rawValue
    }
}
