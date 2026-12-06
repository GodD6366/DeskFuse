import AppKit
@preconcurrency import ApplicationServices
import Carbon.HIToolbox
import CoreGraphics
import DeskFuseCore
import Dispatch
import Foundation

/// Exact `AXUIElement` <-> `CGWindowID` lookup so host window migration, fitting,
/// escape-window pulling, and restoration always target exact windows rather than `windows[0]`.
enum RemoteAXWindowLookup {
    private typealias GetWindowFn = @convention(c) (AXUIElement, UnsafeMutablePointer<CGWindowID>) -> AXError

    private static let getWindowFn: GetWindowFn? = {
        guard let handle = dlopen(
            "/System/Library/Frameworks/ApplicationServices.framework/ApplicationServices",
            RTLD_NOW
        ), let sym = dlsym(handle, "_AXUIElementGetWindow") else {
            return nil
        }
        return unsafeBitCast(sym, to: GetWindowFn.self)
    }()

    static func windowID(of element: AXUIElement) -> CGWindowID? {
        guard let fn = getWindowFn else { return nil }
        var wid: CGWindowID = 0
        return fn(element, &wid) == .success && wid != 0 ? wid : nil
    }

    static func find(pid: pid_t, windowID: CGWindowID, expectedFrame: CGRect?) -> AXUIElement? {
        let appAX = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appAX, 0.25)
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appAX, kAXWindowsAttribute as CFString, &ref) == .success,
              let windows = ref as? [AXUIElement] else {
            return nil
        }
        for win in windows {
            if let wid = self.windowID(of: win), wid == windowID {
                return win
            }
        }
        if let expectedFrame {
            var bestMatch: AXUIElement?
            var bestDelta = CGFloat.greatestFiniteMagnitude
            for win in windows {
                guard let frame = frame(of: win) else { continue }
                let delta = abs(frame.origin.x - expectedFrame.origin.x)
                    + abs(frame.origin.y - expectedFrame.origin.y)
                    + abs(frame.width - expectedFrame.width)
                    + abs(frame.height - expectedFrame.height)
                if delta < 24 && delta < bestDelta {
                    bestDelta = delta
                    bestMatch = win
                }
            }
            return bestMatch
        }
        return nil
    }

    static func frame(of element: AXUIElement) -> CGRect? {
        var posRef: CFTypeRef?
        var sizeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &posRef) == .success,
              AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &sizeRef) == .success,
              let posVal = posRef, CFGetTypeID(posVal) == AXValueGetTypeID(),
              let sizeVal = sizeRef, CFGetTypeID(sizeVal) == AXValueGetTypeID() else {
            return nil
        }
        var point = CGPoint.zero
        var size = CGSize.zero
        AXValueGetValue(unsafeDowncast(posVal, to: AXValue.self), .cgPoint, &point)
        AXValueGetValue(unsafeDowncast(sizeVal, to: AXValue.self), .cgSize, &size)
        return CGRect(origin: point, size: size)
    }

    @discardableResult
    static func setSize(_ size: CGSize, on element: AXUIElement) -> Bool {
        var mutable = size
        guard let value = AXValueCreate(.cgSize, &mutable) else { return false }
        return AXUIElementSetAttributeValue(element, kAXSizeAttribute as CFString, value) == .success
    }

    static func setPosition(_ origin: CGPoint, on element: AXUIElement) {
        var mutable = origin
        guard let value = AXValueCreate(.cgPoint, &mutable) else { return }
        AXUIElementSetAttributeValue(element, kAXPositionAttribute as CFString, value)
    }
}

/// Host-side input injector for Remote Desktop (physical or virtual display) and
/// Remote Application (dedicated per-app virtual display).
/// Because virtual-display capture maps 1:1 to a Quartz display/visible rect,
/// clicks on popups, Quick Look previews, Open/Save panels, and menus route natively
/// through macOS WindowServer without forcing a single window above dialogs.
public final class RemoteHostInputInjector: @unchecked Sendable {
    private struct SessionState {
        var target: RemoteCaptureTargetInfo
        var heldButtons: Set<UInt8> = []
        var heldKeys: Set<UInt16> = []
        var lastPoint: CGPoint = .zero
    }

    private let queue = DispatchQueue(label: "cc.godd.deskfuse.v2.remote-input", qos: .userInteractive)
    private let eventSource: CGEventSource?
    private var sessions: [UUID: SessionState] = [:]

    /// Notified whenever the user clicks or types in a remote application session,
    /// enabling cross-app launch detection (e.g. clicking a link in Feishu opens Chrome).
    public var onApplicationInteraction: (@Sendable (UUID, Int32) -> Void)?

    public init() {
        let source = CGEventSource(stateID: .privateState)
        source?.userData = MacSyntheticInput.marker
        source?.localEventsSuppressionInterval = 0
        if let combined = CGEventSource(stateID: .combinedSessionState) {
            source?.keyboardType = combined.keyboardType
        }
        self.eventSource = source
    }

    public static var hasAccessibilityPermission: Bool { AXIsProcessTrusted() }

    public func registerSession(_ sessionID: UUID, target: RemoteCaptureTargetInfo) {
        queue.async { [weak self] in
            guard let self else { return }
            if var existing = self.sessions[sessionID] {
                existing.target = target
                self.sessions[sessionID] = existing
            } else {
                self.sessions[sessionID] = SessionState(target: target)
            }
        }
    }

    public func removeSession(_ sessionID: UUID) {
        queue.async { [weak self] in
            guard let self else { return }
            self.releaseHeldInputsLocked(sessionID: sessionID)
            self.sessions.removeValue(forKey: sessionID)
        }
    }

    public func releaseInput(sessionID: UUID) {
        queue.async { [weak self] in
            self?.releaseHeldInputsLocked(sessionID: sessionID)
        }
    }

    public func releaseAll() {
        queue.async { [weak self] in
            guard let self else { return }
            for id in Array(self.sessions.keys) {
                self.releaseHeldInputsLocked(sessionID: id)
            }
            self.sessions.removeAll()
        }
    }

    public func injectMouse(sessionID: UUID, event: RemoteMouseEvent) {
        queue.async { [weak self] in
            self?.handleMouseLocked(sessionID: sessionID, event: event)
        }
    }

    public func injectScroll(sessionID: UUID, event: RemoteScrollEvent) {
        queue.async { [weak self] in
            self?.handleScrollLocked(sessionID: sessionID, event: event)
        }
    }

    public func injectKey(sessionID: UUID, event: RemoteKeyEvent) {
        queue.async { [weak self] in
            self?.handleKeyLocked(sessionID: sessionID, event: event)
        }
    }

    public func injectText(sessionID: UUID, text: String) {
        guard !text.isEmpty else { return }
        queue.async { [weak self] in
            self?.handleTextCommitLocked(sessionID: sessionID, text: text)
        }
    }

    public func injectSystemShortcut(sessionID: UUID, shortcut: RemoteSystemShortcut) {
        queue.async { [weak self] in
            self?.handleSystemShortcutLocked(sessionID: sessionID, shortcut: shortcut)
        }
    }

    public func focusWindow(sessionID: UUID) {
        queue.async { [weak self] in
            guard let self, let state = self.sessions[sessionID] else { return }
            if case let .application(pid, _, _, _, _) = state.target {
                NSRunningApplication(processIdentifier: pid)?.activate(options: [])
            }
        }
    }

    @MainActor
    public static func currentCursorKind() -> RemoteCursorKind {
        let current = NSCursor.currentSystem ?? NSCursor.arrow
        let targetHash = cursorSignature(current)
        let table: [(NSCursor, RemoteCursorKind)] = [
            (.iBeam, .iBeam),
            (.pointingHand, .pointingHand),
            (.openHand, .openHand),
            (.closedHand, .closedHand),
            (.resizeLeftRight, .resizeLeftRight),
            (.resizeUpDown, .resizeUpDown),
            (.crosshair, .crosshair),
        ]
        for (candidate, kind) in table {
            if cursorSignature(candidate) == targetHash {
                return kind
            }
        }
        return .arrow
    }

    @MainActor
    private static func cursorSignature(_ cursor: NSCursor) -> String {
        let size = cursor.image.size
        let hot = cursor.hotSpot
        let tiffCount = cursor.image.tiffRepresentation?.count ?? 0
        return "\(Int(size.width))x\(Int(size.height)):\(Int(hot.x)),\(Int(hot.y)):\(tiffCount)"
    }

    // MARK: - Queue-Confined Handlers

    private func handleMouseLocked(sessionID: UUID, event: RemoteMouseEvent) {
        guard AXIsProcessTrusted(), var state = sessions[sessionID] else { return }
        guard let targetBounds = resolveBounds(for: state.target),
              let point = RemoteVideoViewport.quartzPoint(
                normalized: CGPoint(x: event.x, y: event.y),
                in: targetBounds
              ) else {
            return
        }

        state.lastPoint = point
        if case let .application(pid, _, _, _, _) = state.target, event.action == .down {
            onApplicationInteraction?(sessionID, pid)
        }

        let button = min(event.button, 2)
        let cgButton = CGMouseButton(rawValue: UInt32(button)) ?? .left
        let cgType: CGEventType
        switch event.action {
        case .move:
            if let held = state.heldButtons.min() {
                cgType = held == 0 ? .leftMouseDragged : (held == 1 ? .rightMouseDragged : .otherMouseDragged)
            } else {
                cgType = .mouseMoved
            }
        case .down:
            state.heldButtons.insert(button)
            cgType = button == 0 ? .leftMouseDown : (button == 1 ? .rightMouseDown : .otherMouseDown)
        case .up:
            state.heldButtons.remove(button)
            cgType = button == 0 ? .leftMouseUp : (button == 1 ? .rightMouseUp : .otherMouseUp)
        case .drag:
            cgType = button == 0 ? .leftMouseDragged : (button == 1 ? .rightMouseDragged : .otherMouseDragged)
        }

        sessions[sessionID] = state
        guard let cgEvent = CGEvent(
            mouseEventSource: eventSource,
            mouseType: cgType,
            mouseCursorPosition: point,
            mouseButton: cgButton
        ) else { return }
        cgEvent.flags = CGEventFlags(rawValue: event.modifiers)
        cgEvent.setIntegerValueField(.mouseEventButtonNumber, value: Int64(button))
        if event.action == .down || event.action == .up {
            cgEvent.setIntegerValueField(.mouseEventClickState, value: Int64(max(1, min(3, event.clickCount))))
        }
        post(cgEvent)
    }

    private func handleScrollLocked(sessionID: UUID, event: RemoteScrollEvent) {
        guard AXIsProcessTrusted(), let state = sessions[sessionID] else { return }
        guard event.deltaX.isFinite, event.deltaY.isFinite,
              let targetBounds = resolveBounds(for: state.target),
              let point = RemoteVideoViewport.quartzPoint(
                normalized: CGPoint(x: event.x, y: event.y),
                in: targetBounds
              ) else {
            return
        }

        let units: CGScrollEventUnit = event.continuous ? .pixel : .line
        let clampedY = Int32(clamping: Int(event.deltaY.rounded()))
        let clampedX = Int32(clamping: Int(event.deltaX.rounded()))
        guard let cgEvent = CGEvent(
            scrollWheelEvent2Source: eventSource,
            units: units,
            wheelCount: 2,
            wheel1: clampedY,
            wheel2: clampedX,
            wheel3: 0
        ) else { return }
        cgEvent.location = point
        cgEvent.flags = CGEventFlags(rawValue: event.modifiers)
        cgEvent.setIntegerValueField(.scrollWheelEventIsContinuous, value: event.continuous ? 1 : 0)
        if event.continuous {
            cgEvent.setDoubleValueField(.scrollWheelEventPointDeltaAxis1, value: event.deltaY)
            cgEvent.setDoubleValueField(.scrollWheelEventPointDeltaAxis2, value: event.deltaX)
            cgEvent.setIntegerValueField(.scrollWheelEventScrollPhase, value: Int64(event.scrollPhase))
            cgEvent.setIntegerValueField(.scrollWheelEventMomentumPhase, value: Int64(event.momentumPhase))
        }
        postScroll(cgEvent, at: point)
    }

    /// The viewer already applied its own scroll direction and smoothing (natural scrolling, Mos…).
    /// Posting through the HID tap would run this Mac's global scroll taps a second time and invert
    /// the wheel, so deliver straight to the window under the point the way WindowServer would.
    private func postScroll(_ event: CGEvent, at point: CGPoint) {
        guard let (windowID, pid) = Self.topWindow(at: point) else {
            post(event)
            return
        }
        event.setIntegerValueField(.mouseEventWindowUnderMousePointer, value: Int64(windowID))
        event.setIntegerValueField(.mouseEventWindowUnderMousePointerThatCanHandleThisEvent, value: Int64(windowID))
        event.timestamp = CGEventTimestamp(DispatchTime.now().uptimeNanoseconds)
        event.postToPid(pid)
    }

    private static func topWindow(at point: CGPoint) -> (CGWindowID, pid_t)? {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
                as? [[String: Any]] else { return nil }
        let ownPID = getpid()
        for info in list {
            guard let pid = (info[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value, pid != ownPID,
                  let id = (info[kCGWindowNumber as String] as? NSNumber)?.uint32Value,
                  let dict = info[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: dict), bounds.contains(point) else { continue }
            if let alpha = (info[kCGWindowAlpha as String] as? NSNumber)?.doubleValue, alpha <= 0.01 { continue }
            // Menu bar and system chrome belong to WindowServer, which has no event port to post to.
            if (info[kCGWindowOwnerName as String] as? String) == "Window Server" { return nil }
            return (id, pid)
        }
        return nil
    }

    private func handleKeyLocked(sessionID: UUID, event: RemoteKeyEvent) {
        guard AXIsProcessTrusted(), var state = sessions[sessionID], event.keyCode < 128 else { return }
        if case let .application(pid, _, _, _, _) = state.target, event.action == .down {
            onApplicationInteraction?(sessionID, pid)
        }

        let keyDown: Bool
        switch event.action {
        case .down:
            keyDown = true
            state.heldKeys.insert(event.keyCode)
        case .up:
            keyDown = false
            state.heldKeys.remove(event.keyCode)
        case .flags:
            keyDown = Self.isModifierDown(keyCode: event.keyCode, flags: CGEventFlags(rawValue: event.modifiers))
            if keyDown { state.heldKeys.insert(event.keyCode) } else { state.heldKeys.remove(event.keyCode) }
        }
        sessions[sessionID] = state

        guard let cgEvent = CGEvent(keyboardEventSource: eventSource, virtualKey: event.keyCode, keyDown: keyDown) else {
            return
        }
        if event.action == .flags {
            cgEvent.type = .flagsChanged
        }
        cgEvent.flags = CGEventFlags(rawValue: event.modifiers)
        cgEvent.setIntegerValueField(.keyboardEventAutorepeat, value: (event.action == .down && event.isRepeat) ? 1 : 0)
        post(cgEvent)
    }

    private func handleTextCommitLocked(sessionID: UUID, text: String) {
        guard AXIsProcessTrusted(), let state = sessions[sessionID] else { return }
        if case let .application(pid, _, _, _, _) = state.target {
            onApplicationInteraction?(sessionID, pid)
        }
        let units = Array(text.utf16)
        let chunkSize = 20
        var offset = 0
        while offset < units.count {
            let end = min(offset + chunkSize, units.count)
            let chunk = Array(units[offset..<end])
            if let down = CGEvent(keyboardEventSource: eventSource, virtualKey: 0, keyDown: true),
               let up = CGEvent(keyboardEventSource: eventSource, virtualKey: 0, keyDown: false) {
                down.flags = []
                up.flags = []
                chunk.withUnsafeBufferPointer { buf in
                    guard let ptr = buf.baseAddress else { return }
                    down.keyboardSetUnicodeString(stringLength: buf.count, unicodeString: ptr)
                    up.keyboardSetUnicodeString(stringLength: buf.count, unicodeString: ptr)
                }
                post(down)
                post(up)
            }
            offset = end
        }
    }

    private func handleSystemShortcutLocked(sessionID: UUID, shortcut: RemoteSystemShortcut) {
        guard AXIsProcessTrusted(), sessions[sessionID] != nil else { return }
        let (keyCode, flags): (CGKeyCode, CGEventFlags) = switch shortcut {
        case .spotlight: (CGKeyCode(kVK_Space), .maskCommand)
        case .appSwitcher: (CGKeyCode(kVK_Tab), .maskCommand)
        case .missionControl: (CGKeyCode(kVK_UpArrow), .maskControl)
        case .hideApp: (CGKeyCode(kVK_ANSI_H), .maskCommand)
        case .forceQuit: (CGKeyCode(kVK_Escape), [.maskCommand, .maskAlternate])
        case .lockScreen: (CGKeyCode(kVK_ANSI_Q), [.maskControl, .maskCommand])
        }
        guard let down = CGEvent(keyboardEventSource: eventSource, virtualKey: keyCode, keyDown: true),
              let up = CGEvent(keyboardEventSource: eventSource, virtualKey: keyCode, keyDown: false) else {
            return
        }
        down.flags = flags
        up.flags = flags
        post(down)
        usleep(18_000)
        post(up)
    }

    private func releaseHeldInputsLocked(sessionID: UUID) {
        guard var state = sessions[sessionID] else { return }
        for button in state.heldButtons {
            let cgButton = CGMouseButton(rawValue: UInt32(button)) ?? .left
            let upType: CGEventType = button == 0 ? .leftMouseUp : (button == 1 ? .rightMouseUp : .otherMouseUp)
            if let event = CGEvent(mouseEventSource: eventSource, mouseType: upType, mouseCursorPosition: state.lastPoint, mouseButton: cgButton) {
                event.flags = []
                post(event)
            }
        }
        for key in state.heldKeys {
            if let event = CGEvent(keyboardEventSource: eventSource, virtualKey: key, keyDown: false) {
                event.flags = []
                post(event)
            }
        }
        state.heldButtons.removeAll()
        state.heldKeys.removeAll()
        sessions[sessionID] = state
    }

    private func resolveBounds(for target: RemoteCaptureTargetInfo) -> CGRect? {
        switch target {
        case let .desktop(displayID, quartzBounds):
            if !quartzBounds.isEmpty { return quartzBounds }
            let live = CGDisplayBounds(displayID)
            return live.isEmpty ? nil : live
        case let .application(_, _, _, displayID, quartzBounds):
            if !quartzBounds.isEmpty { return quartzBounds }
            let live = CGDisplayBounds(displayID)
            return live.isEmpty ? nil : live
        }
    }

    private func post(_ event: CGEvent) {
        event.timestamp = CGEventTimestamp(DispatchTime.now().uptimeNanoseconds)
        event.post(tap: .cghidEventTap)
    }

    private static func isModifierDown(keyCode: UInt16, flags: CGEventFlags) -> Bool {
        switch keyCode {
        case 54, 55: flags.contains(.maskCommand)
        case 56, 60: flags.contains(.maskShift)
        case 58, 61: flags.contains(.maskAlternate)
        case 59, 62: flags.contains(.maskControl)
        case 57: flags.contains(.maskAlphaShift)
        case 63: flags.contains(.maskSecondaryFn)
        default: false
        }
    }
}
