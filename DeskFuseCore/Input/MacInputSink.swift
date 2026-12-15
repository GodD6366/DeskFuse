import AppKit
import Carbon.HIToolbox
import CoreGraphics
import Foundation

struct MacAuxiliaryKey {
    static let type = CGEventType(rawValue: UInt32(NSEvent.EventType.systemDefined.rawValue))!
    static func decode(_ event: CGEvent) -> MacCaptureReducer.Event? {
        guard event.type == type, let native = NSEvent(cgEvent: event), native.subtype.rawValue == 8 else { return nil }
        let state = (native.data1 >> 8) & 255
        guard state == 10 || state == 11 else { return nil }
        return .auxiliary(UInt16(truncatingIfNeeded: native.data1 >> 16), down: state == 10, repeating: native.data1 & 1 != 0)
    }
    static func event(_ key: UInt16, down: Bool, repeating: Bool) -> CGEvent? {
        let state = down ? 10 : 11
        let data = Int(key) << 16 | state << 8 | (repeating ? 1 : 0)
        return NSEvent.otherEvent(with: .systemDefined, location: .zero, modifierFlags: [], timestamp: 0,
                                  windowNumber: 0, context: nil, subtype: 8, data1: data, data2: -1)?.cgEvent
    }
}

public enum MacInputError: String, Error { case permissionDenied, secureInput, unsupportedKey, invalidButton, eventCreation, invalidCoordinates, batchTooLarge, unsupportedProbeEvent, capsDeliveryFailed }

public enum MacInputDestination: Sendable {
    case hid
    /// Explicit platform probe: keyboard events only, to this same process.
    /// Enter anchors are constructed but never posted; no cursor manipulation.
    case localProcessKeyboardProbe
}

/// Explicit physical USB page-7 to macOS virtual-key mapping. Unsupported keys
/// fail the whole prepared batch; never substitute Unicode or another shortcut.
public enum MacHIDKeyMap {
    public static let capsLockUsage: UInt16 = 0x39
    public static let capsLockVirtualKey: CGKeyCode = CGKeyCode(kVK_CapsLock)
    public static let capsLockControl = InputControl.key(page: 7, usage: capsLockUsage)
    /// IOLLEvent.h: NX_ALPHASHIFT_STATELESS_MASK and
    /// NX_DEVICE_ALPHASHIFT_STATELESS_MASK describe the physical Caps key;
    /// NX_ALPHASHIFTMASK is the latched uppercase state.
    public static let capsLockStatelessFlags: CGEventFlags = [
        CGEventFlags(rawValue: 0x0000_0080), CGEventFlags(rawValue: 0x0100_0000),
    ]
    static let fnVirtualKey: CGKeyCode = CGKeyCode(kVK_Function)
    public static let usageToVirtualKey: [UInt16: CGKeyCode] = [
        4:0, 5:11, 6:8, 7:2, 8:14, 9:3, 10:5, 11:4, 12:34, 13:38, 14:40, 15:37, 16:46,
        17:45, 18:31, 19:35, 20:12, 21:15, 22:1, 23:17, 24:32, 25:9, 26:13, 27:7, 28:16, 29:6,
        30:18, 31:19, 32:20, 33:21, 34:23, 35:22, 36:26, 37:28, 38:25, 39:29,
        40:36, 41:53, 42:51, 43:48, 44:49, 45:27, 46:24, 47:33, 48:30, 49:42,
        51:41, 52:39, 53:50, 54:43, 55:47, 56:44,
        57: capsLockVirtualKey,
        58:122, 59:120, 60:99, 61:118, 62:96, 63:97, 64:98, 65:100, 66:101, 67:109, 68:103, 69:111,
        73:114, 74:115, 75:116, 76:117, 77:119, 78:121, 79:124, 80:123, 81:125, 82:126,
        83:71, 84:75, 85:67, 86:78, 87:69, 88:76, 89:83, 90:84, 91:85, 92:86, 93:87,
        94:88, 95:89, 96:91, 97:92, 98:82, 99:65,
        100: CGKeyCode(kVK_ISO_Section), 101: CGKeyCode(kVK_ContextualMenu), 103:81,
        104:105, 105:107, 106:113, 107:106, 108:64, 109:79, 110:80, 111:90,
        117: CGKeyCode(kVK_Help),
        133: CGKeyCode(kVK_JIS_KeypadComma), 135: CGKeyCode(kVK_JIS_Yen),
        137: CGKeyCode(kVK_JIS_Underscore), 144: CGKeyCode(kVK_JIS_Eisu), 145: CGKeyCode(kVK_JIS_Kana),
        224:59, 225:56, 226:58, 227:55, 228:62, 229:60, 230:61, 231:54,
    ]
    public static func virtualKey(page: UInt16, usage: UInt16) throws -> CGKeyCode {
        if InputControl.key(page: page, usage: usage) == .appleFn { return fnVirtualKey }
        guard page == 7, let value = usageToVirtualKey[usage] else { throw MacInputError.unsupportedKey }
        return value
    }
}

public struct MacPreparedEvent {
    public let event: CGEvent
    public let mutation: SemanticInput?
    /// Desired IOHIDSystem Caps Lock latch when this event is a Caps press.
    public let capsLockState: Bool?
}

/// Construct native events without posting them. Thread confined. The entire
/// batch is constructed before committing planned flags/location, so unsupported
/// HID usages cannot produce a partially posted modifier sequence.
public final class MacInputEventBuilder {
    public static let syntheticMarker = MacSyntheticInput.marker
    private struct ClickState {
        var time: TimeInterval
        var count: Int64
        var point: CGPoint
    }
    private let source: CGEventSource
    private let bounds: CGRect
    private var location: CGPoint
    private var held: Set<InputControl> = []
    private var capsLockOn: Bool
    private var clicks: [UInt8: ClickState] = [:]
    private let doubleClickInterval: TimeInterval
    private var scrollRemainderX = 0.0
    private var scrollRemainderY = 0.0
    private var fixedRemainderX = 0.0
    private var fixedRemainderY = 0.0
    private var discreteLineRemainderX = 0.0
    private var discreteLineRemainderY = 0.0
    private var discretePointRemainderX = 0.0
    private var discretePointRemainderY = 0.0
    private var discreteFixedRemainderX = 0.0
    private var discreteFixedRemainderY = 0.0
    /// Where the forwarded trackpad scroll is, so posted deltas carry the
    /// phases apps use for rubber-banding and back/forward swipes.
    private enum ScrollGesture { case idle, pending, active, momentumPending, momentum }
    private var scrollGesture = ScrollGesture.idle
    public init(bounds: CGRect, initialLocation: CGPoint) throws {
        guard bounds.width >= 1, bounds.height >= 1, bounds.origin.x.isFinite, bounds.origin.y.isFinite,
              bounds.maxX.isFinite, bounds.maxY.isFinite, initialLocation.x.isFinite, initialLocation.y.isFinite else { throw MacInputError.invalidCoordinates }
        guard let source = CGEventSource(stateID: .privateState) else { throw MacInputError.eventCreation }
        // Tag the source, never individual events: a per-event
        // `.eventSourceUserData` override becomes immutable across `CGEvent.copy()`
        // in Quartz, preventing downstream scroll processors such as Mos from
        // replacing it with their own recursion marker and causing them to swallow
        // all remote scroll events. Also avoid suppressing the target Mac's real
        // hardware for 250 ms after each post, and match the real keyboard type.
        source.localEventsSuppressionInterval = 0
        source.userData = Self.syntheticMarker
        if let combined = CGEventSource(stateID: .combinedSessionState) { source.keyboardType = combined.keyboardType }
        self.source = source; self.bounds = bounds
        capsLockOn = MacCapsLockState.currentLatch
        doubleClickInterval = Self.systemDoubleClickInterval()
        location = CGPoint(x: min(max(initialLocation.x, bounds.minX), bounds.maxX - 1), y: min(max(initialLocation.y, bounds.minY), bounds.maxY - 1))
    }
    public func prepare(_ injections: [InputInjection]) throws -> [MacPreparedEvent] {
        guard injections.count <= 1024 else { throw MacInputError.batchTooLarge }
        var point = location
        var controls = held
        var capsLock = capsLockOn
        var clickStates = clicks
        var remainderX = scrollRemainderX
        var remainderY = scrollRemainderY
        var fixedX = fixedRemainderX
        var fixedY = fixedRemainderY
        var discreteLineX = discreteLineRemainderX
        var discreteLineY = discreteLineRemainderY
        var discretePointX = discretePointRemainderX
        var discretePointY = discretePointRemainderY
        var discreteFixedX = discreteFixedRemainderX
        var discreteFixedY = discreteFixedRemainderY
        var scrollGesture = scrollGesture
        var events: [MacPreparedEvent] = []
        func append(_ event: CGEvent?, mutation: SemanticInput? = nil,
                    capsLockState: Bool? = nil, extraFlags: CGEventFlags = []) throws {
            guard let event else { throw MacInputError.eventCreation }
            event.flags = Self.modifierFlags(controls).union(extraFlags)
            if capsLock { event.flags.insert(.maskAlphaShift) }
            event.timestamp = CGEventTimestamp(DispatchTime.now().uptimeNanoseconds)
            events.append(MacPreparedEvent(event: event, mutation: mutation, capsLockState: capsLockState))
        }
        func move(to destination: CGPoint) throws {
            guard destination.x.isFinite, destination.y.isFinite else { throw MacInputError.invalidCoordinates }
            let button = controls.compactMap { control -> UInt8? in if case let .button(value) = control { value } else { nil } }.min()
            let next = clamped(destination)
            if button != nil, next == point { return }
            point = next
            let type: CGEventType = button == 0 ? .leftMouseDragged : button == 1 ? .rightMouseDragged : button == nil ? .mouseMoved : .otherMouseDragged
            let mouse = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: point, mouseButton: CGMouseButton(rawValue: UInt32(button ?? 0)) ?? .left)
            mouse?.setIntegerValueField(.mouseEventButtonNumber, value: Int64(button ?? 0))
            try append(mouse)
        }
        func scroll(_ x: Double, _ y: Double, continuous: Bool) throws {
            guard x.isFinite, y.isFinite else { throw MacInputError.invalidCoordinates }
            var remainingX = x, remainingY = y
            var chunks = 0
            repeat {
                // CGEvent's point/fixed fields use 32-bit-ish practical ranges;
                // a large accumulated scroll must be split instead of failing
                // the whole batch and releasing an unrelated held key.
                let limit = continuous ? 32_767.0 : 1_000.0
                let chunkX = min(limit, max(-limit, remainingX))
                let chunkY = min(limit, max(-limit, remainingY))
                let event: CGEvent?
                if continuous {
                    let pointX = (chunkX + remainderX).rounded(.towardZero)
                    let pointY = (chunkY + remainderY).rounded(.towardZero)
                    remainderX += chunkX - pointX
                    remainderY += chunkY - pointY
                    let lineChunkX = chunkX / 10.0
                    let lineChunkY = chunkY / 10.0
                    let preciseX = ((lineChunkX + fixedX) * 65536).rounded() / 65536
                    let preciseY = ((lineChunkY + fixedY) * 65536).rounded() / 65536
                    fixedX += lineChunkX - preciseX
                    fixedY += lineChunkY - preciseY
                    event = CGEvent(scrollWheelEvent2Source: source, units: .pixel, wheelCount: 2,
                                    wheel1: Int32(clamping: Int(pointY)), wheel2: Int32(clamping: Int(pointX)), wheel3: 0)
                    event?.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
                    event?.setIntegerValueField(.scrollWheelEventPointDeltaAxis1, value: Int64(pointY))
                    event?.setIntegerValueField(.scrollWheelEventPointDeltaAxis2, value: Int64(pointX))
                    event?.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1, value: preciseY)
                    event?.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis2, value: preciseX)
                    switch scrollGesture {
                    case .idle: break
                    case .pending: event?.setIntegerValueField(.scrollWheelEventScrollPhase, value: 1); scrollGesture = .active
                    case .active: event?.setIntegerValueField(.scrollWheelEventScrollPhase, value: 2)
                    case .momentumPending: event?.setIntegerValueField(.scrollWheelEventMomentumPhase, value: 1); scrollGesture = .momentum
                    case .momentum: event?.setIntegerValueField(.scrollWheelEventMomentumPhase, value: 2)
                    }
                } else {
                    let lineX = (chunkX + discreteLineX).rounded(.towardZero)
                    let lineY = (chunkY + discreteLineY).rounded(.towardZero)
                    discreteLineX += chunkX - lineX
                    discreteLineY += chunkY - lineY
                    event = CGEvent(scrollWheelEvent2Source: source, units: .line, wheelCount: 2,
                                    wheel1: Int32(clamping: Int(lineY)), wheel2: Int32(clamping: Int(lineX)), wheel3: 0)
                    if chunkX != lineX || chunkY != lineY
                        || discretePointX != 0 || discretePointY != 0
                        || discreteFixedX != 0 || discreteFixedY != 0 {
                        let pointX = (chunkX * 10.0 + discretePointX).rounded(.towardZero)
                        let pointY = (chunkY * 10.0 + discretePointY).rounded(.towardZero)
                        discretePointX += chunkX * 10.0 - pointX
                        discretePointY += chunkY * 10.0 - pointY
                        let preciseX = ((chunkX + discreteFixedX) * 65536).rounded() / 65536
                        let preciseY = ((chunkY + discreteFixedY) * 65536).rounded() / 65536
                        discreteFixedX += chunkX - preciseX
                        discreteFixedY += chunkY - preciseY
                        event?.setIntegerValueField(.scrollWheelEventPointDeltaAxis1, value: Int64(pointY))
                        event?.setIntegerValueField(.scrollWheelEventPointDeltaAxis2, value: Int64(pointX))
                        event?.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1, value: preciseY)
                        event?.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis2, value: preciseX)
                    }
                }
                // Scroll must be associated with the window under the target
                // cursor, not with whatever location the event source defaults
                // to. Otherwise a remote scroll can land in another window.
                event?.location = point
                try append(event)
                remainingX -= chunkX
                remainingY -= chunkY
                chunks += 1
                guard chunks < 64 || (remainingX == 0 && remainingY == 0) else { throw MacInputError.invalidCoordinates }
            } while remainingX != 0 || remainingY != 0
        }
        func clickCount(button: UInt8, down: Bool) -> Int64 {
            let now = ProcessInfo.processInfo.systemUptime
            if down {
                if let previous = clickStates[button], now - previous.time <= doubleClickInterval,
                   hypot(point.x - previous.point.x, point.y - previous.point.y) <= 8 {
                    let next = min(3, previous.count + 1)
                    clickStates[button] = ClickState(time: now, count: next, point: point)
                    return next
                }
                clickStates[button] = ClickState(time: now, count: 1, point: point)
                return 1
            }
            return clickStates[button]?.count ?? 1
        }
        /// Presses keyboard-page usages in order and releases them in reverse,
        /// skipping keys the controller is already holding.
        func chord(_ usages: [UInt16]) throws {
            let keys = usages.map { InputControl.key(page: 7, usage: $0) }.filter { !controls.contains($0) }
            var down: Set<InputControl> = []
            func key(_ control: InputControl, pressed: Bool) throws {
                guard case let .key(_, usage) = control else { return }
                if pressed { down.insert(control) } else { down.remove(control) }
                let event = CGEvent(keyboardEventSource: source, virtualKey: try MacHIDKeyMap.virtualKey(page: 7, usage: usage), keyDown: pressed)
                if control.isModifier { event?.type = .flagsChanged }
                let arrow: CGEventFlags = (79...82).contains(usage) ? [.maskNumericPad, .maskSecondaryFn] : []
                try append(event, extraFlags: Self.modifierFlags(down).union(arrow))
            }
            for control in keys { try key(control, pressed: true) }
            for control in keys.reversed() { try key(control, pressed: false) }
        }
        func perform(_ gesture: TrackpadEvent) throws {
            if gesture.isLogWorthy { DFLog.info("trackpad", "perform \(gesture)") }
            if MacDockAction.notification(for: gesture) != nil {
                // Posted as a CoreDock notification; the placeholder only carries it.
                try append(CGEvent(source: source), mutation: .trackpad(gesture)); return
            }
            switch gesture {
            case let .scrollPhase(phase):
                switch phase {
                case .began: scrollGesture = .pending
                case .momentumBegan: scrollGesture = .momentumPending
                case .ended, .momentumEnded:
                    scrollGesture = .idle
                    let close = CGEvent(scrollWheelEvent2Source: source, units: .pixel, wheelCount: 2, wheel1: 0, wheel2: 0, wheel3: 0)
                    close?.location = point
                    close?.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
                    if phase == .ended { close?.setIntegerValueField(.scrollWheelEventScrollPhase, value: 4) }
                    else { close?.setIntegerValueField(.scrollWheelEventMomentumPhase, value: 3) }
                    try append(close)
                }
            // Fingers moving left reveal the space on the right.
            case .swipe(.left): try chord([224, 79])
            case .swipe(.right): try chord([224, 80])
            case .threeFingerTap: try chord([224, 227, 7])  // Look Up: Control-Command-D
            case .smartMagnify:
                let event = MacGestureEvent.make(source: source, hidType: MacGestureEvent.zoomToggle)
                event?.location = point
                try append(event)
            case let .magnify(phase, delta):
                let event = MacGestureEvent.make(source: source, hidType: MacGestureEvent.zoom, phase: phase, value: delta)
                event?.location = point
                try append(event)
            // macOS has no API or default shortcut that opens Notification Center.
            case .swipeFromRightEdge, .swipe, .spread, .pinch: break
            }
        }
        var remaining = injections[...]
        while let injection = remaining.popFirst() {
            switch injection {
            case let .anchor(anchor):
                try move(to: CGPoint(x: anchor.x, y: anchor.y))
            case let .motion(totals):
                guard totals.dx.isFinite, totals.dy.isFinite else { throw MacInputError.invalidCoordinates }
                // Transition/Leave may settle a missing motion sample immediately
                // before its absolute endpoint. Never post an intermediate drag
                // or scroll at an extrapolated position before the actual click.
                if case let .anchor(anchor)? = remaining.first {
                    remaining.removeFirst()
                    try move(to: CGPoint(x: anchor.x, y: anchor.y))
                } else if totals.dx != 0 || totals.dy != 0 {
                    try move(to: CGPoint(x: point.x + totals.dx, y: point.y + totals.dy))
                }
                if totals.scrollX != 0 || totals.scrollY != 0 { try scroll(totals.scrollX, totals.scrollY, continuous: true) }
            case let .semantic(semantic):
                if case let .discreteScroll(x, y) = semantic { try scroll(x, y, continuous: false); continue }
                if case let .trackpad(gesture) = semantic { try perform(gesture); continue }
                let control: InputControl
                let down: Bool
                let repeating: Bool
                switch semantic {
                case let .press(value): control = value; down = true; repeating = false
                case let .release(value): control = value; down = false; repeating = false
                case let .keyRepeat(value): control = value; down = true; repeating = true
                case .discreteScroll: continue
                case .mouseIntent: throw MouseProfileError.invalidEvent // Must be expanded by MouseIntentBatchSink.
                case .trackpad: continue
                }
                if control == MacHIDKeyMap.capsLockControl {
                    // Caps Lock is a latching toggle. Forward one flagsChanged
                    // event for the down edge and ignore the matching release;
                    // this keeps the receiver's held set clean and avoids
                    // toggling the target twice for one physical press. The
                    // IOHIDSystem latch is written when the event is posted:
                    // Quartz flags alone do not change it.
                    if down, !repeating {
                        capsLock.toggle()
                        let event = CGEvent(keyboardEventSource: source, virtualKey: MacHIDKeyMap.capsLockVirtualKey, keyDown: capsLock)
                        event?.type = .flagsChanged
                        try append(event, capsLockState: capsLock)
                    }
                    continue
                }
                if down { controls.insert(control) } else { controls.remove(control) }
                switch control {
                case let .key(page, usage):
                    if page == InputControl.macAuxPage, usage <= 23 {
                        let event = MacAuxiliaryKey.event(usage, down: down, repeating: repeating)
                        event?.setIntegerValueField(.eventSourceUserData, value: MacSyntheticInput.marker)
                        try append(event, mutation: semantic, extraFlags: CGEventFlags(rawValue: down ? 0xA00 : 0xB00))
                        continue
                    }
                    let key = try MacHIDKeyMap.virtualKey(page: page, usage: usage)
                    let event = CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: down)
                    if control.isModifier { event?.type = .flagsChanged }
                    if repeating { event?.setIntegerValueField(.keyboardEventAutorepeat, value: 1) }
                    let extra: CGEventFlags = switch usage {
                    case 79...82: [.maskNumericPad, .maskSecondaryFn]
                    default: Self.numericPadKeys.contains(key) ? .maskNumericPad : []
                    }
                    try append(event, mutation: semantic, extraFlags: extra)
                case let .button(number):
                    guard number < 32, !repeating, let button = CGMouseButton(rawValue: UInt32(number)) else { throw MacInputError.invalidButton }
                    let type: CGEventType = number == 0 ? (down ? .leftMouseDown : .leftMouseUp) : number == 1 ? (down ? .rightMouseDown : .rightMouseUp) : (down ? .otherMouseDown : .otherMouseUp)
                    let event = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: point, mouseButton: button)
                    event?.setIntegerValueField(.mouseEventButtonNumber, value: Int64(number))
                    event?.setIntegerValueField(.mouseEventClickState, value: clickCount(button: number, down: down))
                    try append(event, mutation: semantic)
                }
            }
        }
        location = point
        held = controls
        capsLockOn = capsLock
        clicks = clickStates
        scrollRemainderX = remainderX
        scrollRemainderY = remainderY
        fixedRemainderX = fixedX
        fixedRemainderY = fixedY
        discreteLineRemainderX = discreteLineX
        discreteLineRemainderY = discreteLineY
        discretePointRemainderX = discretePointX
        discretePointRemainderY = discretePointY
        discreteFixedRemainderX = discreteFixedX
        discreteFixedRemainderY = discreteFixedY
        self.scrollGesture = scrollGesture
        return events
    }
    /// A locally executed button action must click where the system cursor is
    /// now, not where the builder started. Remote-control batches never call
    /// this: their position comes from the peer's motion stream.
    public func syncCursor(_ point: CGPoint) { location = clamped(point) }

    public func fenceMotion() {
        scrollRemainderX = 0; scrollRemainderY = 0
        fixedRemainderX = 0; fixedRemainderY = 0
        discreteLineRemainderX = 0; discreteLineRemainderY = 0
        discretePointRemainderX = 0; discretePointRemainderY = 0
        discreteFixedRemainderX = 0; discreteFixedRemainderY = 0
        // A lease/owner boundary must not make the next down look like the
        // second click of a double click whose first click belonged to another
        // controller.
        clicks.removeAll()
        // Re-read the target's latch at an owner boundary. A local Caps Lock
        // change outside the remote stream must not leave every later key event
        // with the old alphaShift flag.
        capsLockOn = MacCapsLockState.currentLatch
    }
    func resetForEmergency(held: Set<InputControl>) {
        fenceMotion()
        self.held = held
        if let position = CGEvent(source: nil)?.location { location = clamped(position) }
    }
    private func clamped(_ point: CGPoint) -> CGPoint {
        CGPoint(x: min(max(point.x, bounds.minX), bounds.maxX - 1), y: min(max(point.y, bounds.minY), bounds.maxY - 1))
    }
    private static func systemDoubleClickInterval() -> TimeInterval {
        let key = "com.apple.mouse.doubleClickThreshold" as CFString
        let value = CFPreferencesCopyValue(key, kCFPreferencesAnyApplication, kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
        if let number = value as? NSNumber { return min(2, max(0.1, number.doubleValue)) }
        return 0.5
    }
    private static let numericPadKeys: Set<CGKeyCode> = [
        CGKeyCode(kVK_ANSI_Keypad0), CGKeyCode(kVK_ANSI_Keypad1), CGKeyCode(kVK_ANSI_Keypad2),
        CGKeyCode(kVK_ANSI_Keypad3), CGKeyCode(kVK_ANSI_Keypad4), CGKeyCode(kVK_ANSI_Keypad5),
        CGKeyCode(kVK_ANSI_Keypad6), CGKeyCode(kVK_ANSI_Keypad7), CGKeyCode(kVK_ANSI_Keypad8),
        CGKeyCode(kVK_ANSI_Keypad9), CGKeyCode(kVK_ANSI_KeypadDecimal), CGKeyCode(kVK_ANSI_KeypadMultiply),
        CGKeyCode(kVK_ANSI_KeypadPlus), CGKeyCode(kVK_ANSI_KeypadClear), CGKeyCode(kVK_ANSI_KeypadDivide),
        CGKeyCode(kVK_ANSI_KeypadEnter), CGKeyCode(kVK_ANSI_KeypadMinus), CGKeyCode(kVK_ANSI_KeypadEquals),
    ]
    private static func modifierFlags(_ controls: Set<InputControl>) -> CGEventFlags {
        var flags: CGEventFlags = []
        for control in controls {
            if control == .appleFn { flags.insert(.maskSecondaryFn); continue }
            guard case let .key(page, usage) = control, page == 7 else { continue }
            switch usage {
            case 224, 228: flags.insert(.maskControl)
            case 225, 229: flags.insert(.maskShift)
            case 226, 230: flags.insert(.maskAlternate)
            case 227, 231: flags.insert(.maskCommand)
            default: break
            }
        }
        return flags
    }
}

/// OS submission has no acknowledgement in CGEvent.post. Preflight only checks
/// current local permission; delivery and real release still need physical QA.
public final class MacCGEventSink: InputBatchSink {
    private let builder: MacInputEventBuilder
    private var submittedHeld: Set<InputControl> = []
    private let destination: MacInputDestination
    private let tracksCursor: Bool
    private let displayID: CGDirectDisplayID?
    private var brightness = MacDisplayBrightness()
    public init(bounds: CGRect, initialLocation: CGPoint, destination: MacInputDestination = .hid,
                tracksCursor: Bool = false, displayID: CGDirectDisplayID? = nil) throws {
        builder = try MacInputEventBuilder(bounds: bounds, initialLocation: initialLocation)
        self.destination = destination
        self.tracksCursor = tracksCursor
        self.displayID = displayID
    }
    public func apply(_ injections: [InputInjection]) throws {
        guard !injections.isEmpty else { return }
        if case .localProcessKeyboardProbe = destination {
            for injection in injections {
                switch injection {
                case .anchor: break
                case .semantic(.press(.key)), .semantic(.release(.key)), .semantic(.keyRepeat(.key)): break
                default: throw MacInputError.unsupportedProbeEvent
                }
            }
        }
        if let blocker = MacInputEnvironment.cached().postBlocker { throw blocker }
        if tracksCursor, let live = CGEvent(source: nil)?.location { builder.syncCursor(live) }
        let events = try builder.prepare(injections)
        for prepared in events {
            if case let .press(control) = prepared.mutation { submittedHeld.insert(control) }
            try post(prepared)
            if case let .release(control) = prepared.mutation { submittedHeld.remove(control) }
        }
    }
    public func emergencyRelease() -> String? {
        builder.resetForEmergency(held: submittedHeld)
        let controls = submittedHeld.sorted {
            if $0.isModifier != $1.isModifier { return !$0.isModifier }
            return $0.sortKey < $1.sortKey
        }
        var failures = 0
        for control in controls {
            do {
                let events = try builder.prepare([.semantic(.release(control))])
                // Try releases even after preflight denial; posting can still be
                // denied by the OS. Keep/report uncertainty for that condition.
                let authorized = MacInputEnvironment.current().canPost
                for event in events { try post(event) }
                if authorized { submittedHeld.remove(control) } else { failures += 1 }
            } catch { failures += 1 }
        }
        return failures == 0 ? nil : "OS release submission uncertain for \(failures) controls"
    }
    public func fenceMotion() { builder.fenceMotion() }
    private func post(_ prepared: MacPreparedEvent) throws {
        if case let .trackpad(gesture)? = prepared.mutation, let name = MacDockAction.notification(for: gesture) {
            if case .hid = destination { try MacDockAction.post(name) }
            return
        }
        if case .hid = destination {
            if let displayID, brightness.handle(prepared.mutation, on: displayID) { return }
            if let latched = prepared.capsLockState, !MacCapsLockState.set(latched) { throw MacInputError.capsDeliveryFailed }
            let specialty = InputControl.key(page: InputControl.macAuxPage, usage: 4)
            switch prepared.mutation {
            case .press(specialty), .release(specialty):
                guard MacCapsLockState.postPhysicalEdge(down: prepared.mutation == .press(specialty)) else { throw MacInputError.capsDeliveryFailed }
                return
            case .keyRepeat(specialty): return
            default: break
            }
        }
        let event = prepared.event
        switch destination {
        case .hid: event.post(tap: .cghidEventTap)
        case .localProcessKeyboardProbe:
            if event.type == .keyDown || event.type == .keyUp || event.type == .flagsChanged { event.postToPid(getpid()) }
        }
    }
}
