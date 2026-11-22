import ApplicationServices
import CoreGraphics
import Carbon.HIToolbox
import Foundation
import Synchronization

public enum MacCaptureError: String, Error, Sendable { case permissionDenied, keysHeld, tapUnavailable, expired, secureInput }
public enum MacCaptureStop: String, Sendable { case localStop, expired, emergency, overflow, unsupported, tapDisabled, permissionRevoked, secureInput }
public enum CapturedInput: Equatable, Sendable { case motion(MotionTotals), semantic(SemanticInput) }
public struct MacCaptureBatch: Sendable {
    public let events: [CapturedInput]
    public let stopped: MacCaptureStop?
}

/// Callback-side gate/queue. Its own monotonic deadline prevents a busy UI from
/// continuing to suppress local events after the source lease expires. No disk,
/// network, MainActor wait or unbounded task creation belongs in this object.
public final class MacCaptureBuffer: Sendable {
    public static let maximumEvents = 128
    private struct State {
        var deadline: UInt64
        var events: [CapturedInput] = []
        var stop: MacCaptureStop?
        var notificationPending = false
        var stopNotified = false
    }
    private let state: Mutex<State>
    private let onReady: @Sendable () -> Void
    public init(deadline: UInt64, onReady: @escaping @Sendable () -> Void) {
        state = Mutex(State(deadline: deadline)); self.onReady = onReady
    }
    public var isActive: Bool { state.withLock { $0.stop == nil } }
    public func updateDeadline(_ deadline: UInt64, now: UInt64) {
        mutate { state in
            if state.stop == nil, now >= state.deadline { state.stop = .expired; state.events.removeAll() }
            if state.stop == nil { state.deadline = deadline }
        }
    }
    @discardableResult public func check(now: UInt64) -> Bool {
        mutate { state in
            if state.stop == nil, now >= state.deadline { state.stop = .expired; state.events.removeAll() }
        }
        return isActive
    }
    /// false means the callback must pass the current physical event through.
    /// Overflow clears all queued events and closes local suppression immediately;
    /// the network/controller owner then terminates/releases the remote lease.
    @discardableResult public func append(_ event: CapturedInput, now: UInt64) -> Bool {
        mutate { state in
            guard state.stop == nil else { return }
            if now >= state.deadline { state.stop = .expired; state.events.removeAll(); return }
            let valid: Bool
            switch event { case let .motion(totals): valid = totals.isValid; case let .semantic(semantic): valid = semantic.isValid }
            guard valid else { state.stop = .unsupported; state.events.removeAll(); return }
            if case let .motion(next) = event, case let .motion(previous) = state.events.last {
                let sum = MotionTotals(dx: previous.dx + next.dx, dy: previous.dy + next.dy, scrollX: previous.scrollX + next.scrollX, scrollY: previous.scrollY + next.scrollY)
                guard sum.isValid else { state.stop = .overflow; state.events.removeAll(); return }
                state.events[state.events.count - 1] = .motion(sum)
            } else if state.events.count < Self.maximumEvents { state.events.append(event) }
            else { state.stop = .overflow; state.events.removeAll() }
        }
        return isActive
    }
    public func stop(_ reason: MacCaptureStop = .localStop) {
        mutate { state in
            if state.stop == nil { state.stop = reason; state.events.removeAll() }
        }
    }
    public func drain() -> MacCaptureBatch {
        state.withLock {
            let batch = MacCaptureBatch(events: $0.events, stopped: $0.stop)
            $0.events.removeAll(keepingCapacity: true); $0.notificationPending = false
            if $0.stop != nil { $0.stopNotified = true }
            return batch
        }
    }
    private func mutate(_ operation: (inout State) -> Void) {
        let notify = state.withLock { value in
            operation(&value)
            if !value.notificationPending, value.stop != nil && !value.stopNotified || !value.events.isEmpty {
                value.notificationPending = true
                if value.stop != nil { value.stopNotified = true }
                return true
            }
            return false
        }
        if notify { onReady() }
    }
}

/// Physical event normalization is independent from CGEventTap lifetime so its
/// ordering, marker filtering and emergency path can be exercised without reading
/// user input. One capture thread owns this reducer.
public struct MacCaptureReducer {
    public enum Event: Sendable {
        case key(virtualKey: UInt16, down: Bool, repeating: Bool)
        case modifier(virtualKey: UInt16, down: Bool)
        case capsLock(on: Bool)
        case button(UInt8, down: Bool)
        case motion(MotionTotals)
    }
    private static let reverseKeys: [CGKeyCode: UInt16] = {
        var result: [CGKeyCode: UInt16] = [:]
        for (usage, key) in MacHIDKeyMap.usageToVirtualKey.sorted(by: { $0.key < $1.key }) where result[key] == nil {
            result[key] = usage
        }
        // macOS Help and PC Insert share keycode 114. Prefer the HID Help usage
        // so a physical Help key is not mislabeled as Insert on the wire.
        result[CGKeyCode(kVK_Help)] = 0x75
        return result
    }()
    private var held: Set<InputControl> = []
    private var capsLockOn = CGEventSource.flagsState(.combinedSessionState).contains(.maskAlphaShift)
    public init() {}
    public mutating func append(_ event: Event, synthetic: Bool, emergency: Bool, to buffer: MacCaptureBuffer, now: UInt64) -> Bool {
        if synthetic { return false } // Never consume/rebroadcast our own injected event.
        guard buffer.check(now: now) else { return false }
        if emergency { buffer.stop(.emergency); return true }
        let action: CapturedInput
        switch event {
        case let .motion(totals):
            guard totals.isValid else { buffer.stop(.unsupported); return false }
            action = .motion(totals)
        case let .key(key, down, repeating):
            guard let usage = Self.reverseKeys[key], !(224...231).contains(usage) else { buffer.stop(.unsupported); return false }
            let control = InputControl.key(page: 7, usage: usage)
            if repeating {
                guard down, held.contains(control) else { buffer.stop(.unsupported); return false }
                action = .semantic(.keyRepeat(control))
            } else {
                guard down ? held.insert(control).inserted : held.remove(control) != nil else { buffer.stop(.unsupported); return false }
                action = .semantic(down ? .press(control) : .release(control))
            }
        case let .modifier(key, down):
            guard let usage = Self.reverseKeys[key], (224...231).contains(usage) else { buffer.stop(.unsupported); return false }
            let control = InputControl.key(page: 7, usage: usage)
            // A flagsChanged for one side can leave the aggregate modifier flag
            // set by the other side. The tap supplies the physical side's state.
            if down == held.contains(control) { return true }
            if down { held.insert(control) } else { held.remove(control) }
            action = .semantic(down ? .press(control) : .release(control))
        case let .capsLock(on):
            // Caps Lock is a latching modifier, not a held key. A flagsChanged
            // can arrive for both key-down and key-up without changing the
            // toggle, so only forward a real edge. One physical toggle is
            // represented as a complete press/release pair; the target sink
            // turns the press into one flagsChanged toggle and ignores the
            // release. This keeps the reliable held set empty between toggles.
            guard on != capsLockOn else { return true }
            capsLockOn = on
            let control = MacHIDKeyMap.capsLockControl
            let pressed = buffer.append(.semantic(.press(control)), now: now)
            let released = buffer.append(.semantic(.release(control)), now: now)
            return pressed && released
        case let .button(index, down):
            let control = InputControl.button(index)
            guard control.isValid, down ? held.insert(control).inserted : held.remove(control) != nil else { buffer.stop(.unsupported); return false }
            action = .semantic(down ? .press(control) : .release(control))
        }
        return buffer.append(action, now: now)
    }
}

private final class MacTapContext {
    let buffer: MacCaptureBuffer
    var reducer = MacCaptureReducer()
    init(buffer: MacCaptureBuffer) { self.buffer = buffer }
    func receive(_ type: CGEventType, _ event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            buffer.stop(.tapDisabled)
            return Unmanaged.passUnretained(event)
        }
        let synthetic = event.getIntegerValueField(.eventSourceUserData) == MacInputEventBuilder.syntheticMarker
        let emergencyFlags: CGEventFlags = [.maskCommand, .maskAlternate, .maskControl]
        let emergency = type == .keyDown && event.getIntegerValueField(.keyboardEventKeycode) == 53 && event.flags.intersection(emergencyFlags) == emergencyFlags
        let input: MacCaptureReducer.Event
        switch type {
        case .keyDown, .keyUp:
            input = .key(virtualKey: UInt16(clamping: event.getIntegerValueField(.keyboardEventKeycode)), down: type == .keyDown,
                         repeating: event.getIntegerValueField(.keyboardEventAutorepeat) != 0)
        case .flagsChanged:
            let key = UInt16(clamping: event.getIntegerValueField(.keyboardEventKeycode))
            if key == MacHIDKeyMap.capsLockVirtualKey {
                input = .capsLock(on: event.flags.contains(.maskAlphaShift))
            } else {
                input = .modifier(virtualKey: key, down: Self.modifierDown(event, key: key))
            }
        case .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged:
            // The receiver integrates logical deltas and posts an absolute
            // position. It does not run these deltas through another hardware
            // acceleration curve, so preserve the source pointer movement.
            input = .motion(.init(dx: event.getDoubleValueField(.mouseEventDeltaX), dy: event.getDoubleValueField(.mouseEventDeltaY)))
        case .leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp, .otherMouseDown, .otherMouseUp:
            let button = UInt8(clamping: event.getIntegerValueField(.mouseEventButtonNumber))
            input = .button(button, down: type == .leftMouseDown || type == .rightMouseDown || type == .otherMouseDown)
        case .scrollWheel:
            // Preserve fractional continuous point deltas; discrete wheels keep
            // line units. Phase/momentum semantics still need application QA.
            let continuous = event.getIntegerValueField(.scrollWheelEventIsContinuous) != 0
            let x = event.getDoubleValueField(continuous ? .scrollWheelEventFixedPtDeltaAxis2 : .scrollWheelEventDeltaAxis2)
            let y = event.getDoubleValueField(continuous ? .scrollWheelEventFixedPtDeltaAxis1 : .scrollWheelEventDeltaAxis1)
            if !continuous {
                guard !synthetic, buffer.check(now: Self.now) else { return Unmanaged.passUnretained(event) }
                guard SemanticInput.discreteScroll(x: x, y: y).isValid else { buffer.stop(.unsupported); return Unmanaged.passUnretained(event) }
                return buffer.append(.semantic(.discreteScroll(x: x, y: y)), now: Self.now) ? nil : Unmanaged.passUnretained(event)
            }
            input = .motion(.init(scrollX: x, scrollY: y))
        default: return Unmanaged.passUnretained(event)
        }
        let consumed = reducer.append(input, synthetic: synthetic, emergency: emergency, to: buffer, now: Self.now)
        return consumed ? nil : Unmanaged.passUnretained(event)
    }
    static var now: UInt64 { DispatchTime.now().uptimeNanoseconds / 1_000_000 }
    private static func modifierDown(_ event: CGEvent, key: UInt16) -> Bool {
        let mask: CGEventFlags?
        switch key {
        case 56, 60: mask = .maskShift
        case 59, 62: mask = .maskControl
        case 58, 61: mask = .maskAlternate
        case 54, 55: mask = .maskCommand
        case 63: mask = .maskSecondaryFn
        default: mask = nil
        }
        // The aggregate flag can remain set by the other side. Use it to reject
        // a stale "down" read, then use the physical side's key state to tell
        // left from right.
        if let mask, !event.flags.contains(mask) { return false }
        return CGEventSource.keyState(.hidSystemState, key: CGKeyCode(key))
    }
}

/// Explicitly started global session event tap. Construction performs no capture
/// and prompts for no permission. The caller must start only after a live remote
/// lease and must revoke that lease when buffer.stopped becomes non-nil.
public final class MacInputCapture: Sendable {
    public let buffer: MacCaptureBuffer
    private final class Lifetime: Sendable {
        struct State { var started = false; var finished = false }
        let state = Mutex(State())
    }
    private let lifetime = Lifetime()
    public init(deadline: UInt64, onReady: @escaping @Sendable () -> Void) { buffer = MacCaptureBuffer(deadline: deadline, onReady: onReady) }
    deinit { buffer.stop() }
    public func start() async throws {
        let first = lifetime.state.withLock { value in if value.started { return false }; value.started = true; return true }
        guard first else { throw MacCaptureError.tapUnavailable }
        let buffer = buffer, lifetime = lifetime
        try await withCheckedThrowingContinuation { (completion: CheckedContinuation<Void, any Error>) in
            let thread = Thread {
                defer { buffer.stop(); lifetime.state.withLock { $0.finished = true } }
                if let blocker = MacInputEnvironment.current().captureBlocker {
                    completion.resume(throwing: blocker); return
                }
                guard buffer.check(now: MacTapContext.now) else { completion.resume(throwing: MacCaptureError.expired); return }
                let keysHeld = MacHIDKeyMap.usageToVirtualKey.values.contains { key in
                    // Caps Lock is a latch, not a held key. A latched state must
                    // not block starting control.
                    key != MacHIDKeyMap.capsLockVirtualKey && CGEventSource.keyState(.hidSystemState, key: key)
                }
                let buttonsHeld = (0..<32).contains { index in
                    guard let button = CGMouseButton(rawValue: UInt32(index)) else { return false }
                    return CGEventSource.buttonState(.hidSystemState, button: button)
                }
                guard !keysHeld, !buttonsHeld else { completion.resume(throwing: MacCaptureError.keysHeld); return }
                let context = MacTapContext(buffer: buffer)
                let types: [CGEventType] = [.keyDown, .keyUp, .flagsChanged, .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged,
                                           .leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp, .otherMouseDown, .otherMouseUp, .scrollWheel]
                let mask = types.reduce(CGEventMask(0)) { $0 | (CGEventMask(1) << $1.rawValue) }
                guard let tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap, eventsOfInterest: mask, callback: { _, type, event, info in
                    guard let info else { return Unmanaged.passUnretained(event) }
                    return Unmanaged<MacTapContext>.fromOpaque(info).takeUnretainedValue().receive(type, event)
                }, userInfo: Unmanaged.passUnretained(context).toOpaque()), let source = CFMachPortCreateRunLoopSource(nil, tap, 0) else {
                    completion.resume(throwing: MacCaptureError.tapUnavailable); return
                }
                let loop = CFRunLoopGetCurrent()
                CFRunLoopAddSource(loop, source, .commonModes)
                let timer = Timer(timeInterval: 0.01, repeats: true) { _ in
                    if let blocker = MacInputEnvironment.current().captureBlocker {
                        buffer.stop(blocker == .secureInput ? .secureInput : .permissionRevoked)
                    }
                    if !buffer.check(now: MacTapContext.now) { CFRunLoopStop(CFRunLoopGetCurrent()) }
                }
                RunLoop.current.add(timer, forMode: .common)
                CGEvent.tapEnable(tap: tap, enable: true)
                completion.resume()
                withExtendedLifetime(context) { CFRunLoopRun() }
                CGEvent.tapEnable(tap: tap, enable: false)
                timer.invalidate(); CFRunLoopRemoveSource(loop, source, .commonModes); CFMachPortInvalidate(tap)
            }
            thread.name = "DeskFuse v2 input capture"; thread.qualityOfService = .userInteractive; thread.start()
        }
    }
    public func stop() { buffer.stop() }
    public func close() async {
        stop()
        while lifetime.state.withLock({ $0.started && !$0.finished }) { try? await Task.sleep(for: .milliseconds(5)) }
    }
}
