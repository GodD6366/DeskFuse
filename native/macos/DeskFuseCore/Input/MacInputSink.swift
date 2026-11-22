import CoreGraphics
import Foundation

public enum MacInputError: String, Error { case permissionDenied, unsupportedKey, invalidButton, eventCreation, invalidCoordinates, batchTooLarge, unsupportedProbeEvent }

public enum MacInputDestination: Sendable {
    case hid
    /// Explicit platform probe: keyboard events only, to this same process.
    /// Enter anchors are constructed but never posted; no cursor manipulation.
    case localProcessKeyboardProbe
}

/// Explicit physical USB page-7 to macOS virtual-key mapping. Unsupported keys
/// fail the whole prepared batch; never substitute Unicode or another shortcut.
public enum MacHIDKeyMap {
    public static let usageToVirtualKey: [UInt16: CGKeyCode] = [
        4:0, 5:11, 6:8, 7:2, 8:14, 9:3, 10:5, 11:4, 12:34, 13:38, 14:40, 15:37, 16:46,
        17:45, 18:31, 19:35, 20:12, 21:15, 22:1, 23:17, 24:32, 25:9, 26:13, 27:7, 28:16, 29:6,
        30:18, 31:19, 32:20, 33:21, 34:23, 35:22, 36:26, 37:28, 38:25, 39:29,
        40:36, 41:53, 42:51, 43:48, 44:49, 45:27, 46:24, 47:33, 48:30, 49:42,
        51:41, 52:39, 53:50, 54:43, 55:47, 56:44,
        58:122, 59:120, 60:99, 61:118, 62:96, 63:97, 64:98, 65:100, 66:101, 67:109, 68:103, 69:111,
        73:114, 74:115, 75:116, 76:117, 77:119, 78:121, 79:124, 80:123, 81:125, 82:126,
        83:71, 84:75, 85:67, 86:78, 87:69, 88:76, 89:83, 90:84, 91:85, 92:86, 93:87,
        94:88, 95:89, 96:91, 97:92, 98:82, 99:65, 100:10, 103:81,
        104:105, 105:107, 106:113, 107:106, 108:64, 109:79, 110:80, 111:90,
        224:59, 225:56, 226:58, 227:55, 228:62, 229:60, 230:61, 231:54,
    ]
    public static func virtualKey(page: UInt16, usage: UInt16) throws -> CGKeyCode {
        guard page == 7, let value = usageToVirtualKey[usage] else { throw MacInputError.unsupportedKey }
        return value
    }
}

public struct MacPreparedEvent {
    public let event: CGEvent
    public let mutation: SemanticInput?
}

/// Construct native events without posting them. Thread confined. The entire
/// batch is constructed before committing planned flags/location, so unsupported
/// HID usages cannot produce a partially posted modifier sequence.
public final class MacInputEventBuilder {
    public static let syntheticMarker: Int64 = 0x4446_5632_494E
    private let source: CGEventSource
    private let bounds: CGRect
    private var location: CGPoint
    private var held: Set<InputControl> = []
    private var scrollRemainderX = 0.0
    private var scrollRemainderY = 0.0
    private var fixedRemainderX = 0.0
    private var fixedRemainderY = 0.0
    public init(bounds: CGRect, initialLocation: CGPoint) throws {
        guard bounds.width >= 1, bounds.height >= 1, bounds.origin.x.isFinite, bounds.origin.y.isFinite,
              bounds.maxX.isFinite, bounds.maxY.isFinite, initialLocation.x.isFinite, initialLocation.y.isFinite else { throw MacInputError.invalidCoordinates }
        guard let source = CGEventSource(stateID: .privateState) else { throw MacInputError.eventCreation }
        self.source = source; self.bounds = bounds
        location = CGPoint(x: min(max(initialLocation.x, bounds.minX), bounds.maxX - 1), y: min(max(initialLocation.y, bounds.minY), bounds.maxY - 1))
    }
    public func prepare(_ injections: [InputInjection]) throws -> [MacPreparedEvent] {
        guard injections.count <= 1024 else { throw MacInputError.batchTooLarge }
        var point = location
        var controls = held
        var remainderX = scrollRemainderX
        var remainderY = scrollRemainderY
        var fixedX = fixedRemainderX
        var fixedY = fixedRemainderY
        var events: [MacPreparedEvent] = []
        func append(_ event: CGEvent?, mutation: SemanticInput? = nil) throws {
            guard let event else { throw MacInputError.eventCreation }
            event.flags = Self.flags(controls)
            event.setIntegerValueField(.eventSourceUserData, value: Self.syntheticMarker)
            events.append(MacPreparedEvent(event: event, mutation: mutation))
        }
        func moved() throws {
            let button = controls.compactMap { control -> UInt8? in if case let .button(value) = control { value } else { nil } }.min()
            let type: CGEventType = button == 0 ? .leftMouseDragged : button == 1 ? .rightMouseDragged : button == nil ? .mouseMoved : .otherMouseDragged
            let mouse = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: point, mouseButton: CGMouseButton(rawValue: UInt32(button ?? 0)) ?? .left)
            try append(mouse)
        }
        func scroll(_ x: Double, _ y: Double, continuous: Bool) throws {
            guard x.isFinite, y.isFinite, abs(x) <= Double(Int32.max), abs(y) <= Double(Int32.max) else { throw MacInputError.invalidCoordinates }
            if continuous { guard abs(x) <= 32767, abs(y) <= 32767 else { throw MacInputError.invalidCoordinates } }
            let pointX = continuous ? (x + remainderX).rounded(.towardZero) : x.rounded()
            let pointY = continuous ? (y + remainderY).rounded(.towardZero) : y.rounded()
            if continuous { remainderX += x - pointX; remainderY += y - pointY }
            let event = CGEvent(scrollWheelEvent2Source: source, units: continuous ? .pixel : .line, wheelCount: 2,
                                wheel1: Int32(pointY), wheel2: Int32(pointX), wheel3: 0)
            if continuous {
                let preciseX = ((x + fixedX) * 65536).rounded() / 65536
                let preciseY = ((y + fixedY) * 65536).rounded() / 65536
                fixedX += x - preciseX
                fixedY += y - preciseY
                event?.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
                event?.setIntegerValueField(.scrollWheelEventPointDeltaAxis1, value: Int64(pointY))
                event?.setIntegerValueField(.scrollWheelEventPointDeltaAxis2, value: Int64(pointX))
                event?.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1, value: preciseY)
                event?.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis2, value: preciseX)
            }
            try append(event)
        }
        for injection in injections {
            switch injection {
            case let .anchor(anchor):
                guard anchor.x.isFinite, anchor.y.isFinite else { throw MacInputError.invalidCoordinates }
                point = CGPoint(x: anchor.x, y: anchor.y)
                point = clamped(point)
                try moved()
            case let .motion(totals):
                guard totals.dx.isFinite, totals.dy.isFinite else { throw MacInputError.invalidCoordinates }
                if totals.dx != 0 || totals.dy != 0 { point = clamped(CGPoint(x: point.x + totals.dx, y: point.y + totals.dy)); try moved() }
                if totals.scrollX != 0 || totals.scrollY != 0 { try scroll(totals.scrollX, totals.scrollY, continuous: true) }
            case let .semantic(semantic):
                if case let .discreteScroll(x, y) = semantic { try scroll(x, y, continuous: false); continue }
                let control: InputControl
                let down: Bool
                let repeating: Bool
                switch semantic {
                case let .press(value): control = value; down = true; repeating = false
                case let .release(value): control = value; down = false; repeating = false
                case let .keyRepeat(value): control = value; down = true; repeating = true
                case .discreteScroll: continue
                case .mouseIntent: throw MouseProfileError.invalidEvent // Must be expanded by MouseIntentBatchSink.
                }
                if down { controls.insert(control) } else { controls.remove(control) }
                switch control {
                case let .key(page, usage):
                    let key = try MacHIDKeyMap.virtualKey(page: page, usage: usage)
                    let event = CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: down)
                    if (224...231).contains(usage) { event?.type = .flagsChanged }
                    if repeating { event?.setIntegerValueField(.keyboardEventAutorepeat, value: 1) }
                    try append(event, mutation: semantic)
                case let .button(number):
                    guard number < 32, !repeating, let button = CGMouseButton(rawValue: UInt32(number)) else { throw MacInputError.invalidButton }
                    let type: CGEventType = number == 0 ? (down ? .leftMouseDown : .leftMouseUp) : number == 1 ? (down ? .rightMouseDown : .rightMouseUp) : (down ? .otherMouseDown : .otherMouseUp)
                    let event = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: point, mouseButton: button)
                    event?.setIntegerValueField(.mouseEventButtonNumber, value: Int64(number))
                    try append(event, mutation: semantic)
                }
            }
        }
        location = point
        held = controls
        scrollRemainderX = remainderX
        scrollRemainderY = remainderY
        fixedRemainderX = fixedX
        fixedRemainderY = fixedY
        return events
    }
    public func fenceMotion() { scrollRemainderX = 0; scrollRemainderY = 0; fixedRemainderX = 0; fixedRemainderY = 0 }
    func resetForEmergency(held: Set<InputControl>) {
        fenceMotion()
        self.held = held
        if let position = CGEvent(source: nil)?.location { location = clamped(position) }
    }
    private func clamped(_ point: CGPoint) -> CGPoint {
        CGPoint(x: min(max(point.x, bounds.minX), bounds.maxX - 1), y: min(max(point.y, bounds.minY), bounds.maxY - 1))
    }
    private static func flags(_ controls: Set<InputControl>) -> CGEventFlags {
        var flags: CGEventFlags = []
        for control in controls {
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
    public init(bounds: CGRect, initialLocation: CGPoint, destination: MacInputDestination = .hid) throws {
        builder = try MacInputEventBuilder(bounds: bounds, initialLocation: initialLocation)
        self.destination = destination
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
        guard CGPreflightPostEventAccess() else { throw MacInputError.permissionDenied }
        let events = try builder.prepare(injections)
        for prepared in events {
            if case let .press(control) = prepared.mutation { submittedHeld.insert(control) }
            guard CGPreflightPostEventAccess() else { throw MacInputError.permissionDenied }
            post(prepared.event)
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
                let authorized = CGPreflightPostEventAccess()
                for event in events { post(event.event) }
                if authorized { submittedHeld.remove(control) } else { failures += 1 }
            } catch { failures += 1 }
        }
        return failures == 0 ? nil : "OS release submission uncertain for \(failures) controls"
    }
    public func fenceMotion() { builder.fenceMotion() }
    private func post(_ event: CGEvent) {
        switch destination {
        case .hid: event.post(tap: .cghidEventTap)
        case .localProcessKeyboardProbe:
            if event.type == .keyDown || event.type == .keyUp || event.type == .flagsChanged { event.postToPid(getpid()) }
        }
    }
}
