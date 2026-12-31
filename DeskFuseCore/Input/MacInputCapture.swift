import AppKit
import ApplicationServices
import CoreGraphics
import Carbon.HIToolbox
import Darwin
import Foundation

/// WindowServer background cursor opt-in so a background DeskFuse process can
/// hide/restore the local pointer during remote control without stealing focus.
enum MacBackgroundCursor {
    // Disassociation and the hide count belong to the process, not to a tap.
    // A retiring capture must finish its return warp before the next one parks.
    static let ownership = NSLock()
    private typealias DefaultConnectionFn = @convention(c) () -> Int32
    private typealias SetConnectionPropertyFn = @convention(c) (Int32, Int32, CFString, CFTypeRef) -> Int32
    // Swift no longer exposes this optional visibility query.
    private typealias VisibilityFn = @convention(c) () -> boolean_t
    private static let visibility = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGCursorIsVisible")
        .map { unsafeBitCast($0, to: VisibilityFn.self) }
    static var isVisible: Bool? { visibility.map { $0() != 0 } }

    private static let api: (connection: DefaultConnectionFn, setProperty: SetConnectionPropertyFn)? = {
        let rtldDefault = UnsafeMutableRawPointer(bitPattern: -2)
        guard let connSym = dlsym(rtldDefault, "_CGSDefaultConnection"),
              let setSym = dlsym(rtldDefault, "CGSSetConnectionProperty") else {
            return nil
        }
        return (
            unsafeBitCast(connSym, to: DefaultConnectionFn.self),
            unsafeBitCast(setSym, to: SetConnectionPropertyFn.self)
        )
    }()

    @discardableResult
    static func enable() -> Bool {
        guard let api else { return false }
        let connection = api.connection()
        guard connection > 0 else { return false }
        return api.setProperty(connection, connection, "SetsCursorInBackground" as CFString, kCFBooleanTrue) == 0
    }

    static func parkAndHide(disassociate: () -> Bool, park: () -> Bool, hide: () throws -> Void) throws {
        guard disassociate(), park() else { throw MacCaptureError.cursorUnavailable }
        try hide()
    }

    static func hideForCapture(enableBackground: () -> Bool = enable,
                               hide: () -> Bool = { CGDisplayHideCursor(CGMainDisplayID()) == .success }) throws {
        guard enableBackground(), hide() else { throw MacCaptureError.cursorUnavailable }
    }
}

/// Used only by the capture thread and its own run-loop timer.
private final class MacParkedCursor: @unchecked Sendable {
    private var hidden = false
    private var lastCheck: UInt64 = 0
    private var wasVisible = false

    init(near origin: CGPoint, carryingDrag: Bool) throws {
        // Until the lease is granted the original drag still belongs to Finder.
        // Do not warp its possible drop location away from the user's pointer.
        try MacBackgroundCursor.parkAndHide(
            disassociate: { CGAssociateMouseAndMouseCursorPosition(0) == .success },
            park: { carryingDrag || CGWarpMouseCursorPosition(MacInputCapture.parkingPoint(near: origin)) == .success },
            hide: { try MacBackgroundCursor.hideForCapture() }
        )
        hidden = true
    }

    func maintain(now: UInt64) -> Bool {
        guard now >= lastCheck + 150 else { return true }
        lastCheck = now
        // Park only while the tap is disabled. A visibility refresh must not
        // reposition the pointer while we are forwarding hardware deltas.
        guard let visible = MacBackgroundCursor.isVisible else { return true }
        defer { wasVisible = visible }
        guard visible, !wasVisible else { return true }
        guard restoreVisibility() else { return false }
        do {
            try MacBackgroundCursor.hideForCapture()
            hidden = true
            return true
        } catch { return false }
    }

    func restoreVisibility() -> Bool {
        guard hidden else { return true }
        guard CGDisplayShowCursor(CGMainDisplayID()) == .success else { return false }
        hidden = false
        return true
    }
}

/// `CGSetLocalEventsSuppressionInterval` is Swift-unavailable but still exported;
/// the window server otherwise drops local pointer motion for 0.25 s after a warp.
enum MacEventSuppression {
    private typealias SetIntervalFn = @convention(c) (Double) -> Int32
    private static let set: SetIntervalFn? = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGSetLocalEventsSuppressionInterval")
        .map { unsafeBitCast($0, to: SetIntervalFn.self) }
    static func clear() { _ = set?(0) }
}

public enum MacCaptureError: String, Error, Sendable { case permissionDenied, keysHeld, tapUnavailable, cursorUnavailable, expired, secureInput }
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
    /// The consumer is the main actor, so tolerate a UI/transport stall the
    /// same way the v1 512-slot capture queue did instead of aborting control.
    public static let maximumEvents = 512
    private enum DragHandoff { case inactive, pending, cancelled }
    private struct State {
        var deadline: UInt64
        var dragHandoff: DragHandoff
        var events: [CapturedInput] = []
        var stop: MacCaptureStop?
        var notificationPending = false
        var stopNotified = false
    }
    private let state: Mutex<State>
    private let wheel = Mutex(MacWheelGlide())

    func captureWheel(_ event: CGEvent, now: TimeInterval) -> Bool {
        let enabled = MacWheelGlide.isEnabled
        return wheel.withLock { glide in
            if enabled, glide.add(event, reversed: MacScrollReversal.isEnabled, now: now) { return true }
            // Do not inject the tail of a wheel glide into a phased trackpad gesture.
            glide = MacWheelGlide()
            return false
        }
    }

    func stopWheel() {
        wheel.withLock { $0 = MacWheelGlide() }
    }

    func flushWheel(now: TimeInterval, deadlineClock: UInt64) {
        let frame = wheel.withLock { glide -> (active: Bool, delta: MotionTotals?) in
            guard glide.isActive else { return (false, nil) }
            guard MacWheelGlide.isEnabled else { glide = MacWheelGlide(); return (false, nil) }
            return (true, glide.frame(now: now))
        }
        guard frame.active else { return }
        // The filter can emit an empty first frame. It still counts for lease expiry.
        if let delta = frame.delta { append(.motion(delta), now: deadlineClock) }
        else if !check(now: deadlineClock) { stopWheel() }
    }

    private let onReady: @Sendable () -> Void
    public init(deadline: UInt64, awaitingDragHandoff: Bool = false, onReady: @escaping @Sendable () -> Void) {
        state = Mutex(State(deadline: deadline, dragHandoff: awaitingDragHandoff ? .pending : .inactive)); self.onReady = onReady
    }
    public var isActive: Bool { state.withLock { $0.stop == nil } }
    public var dragCancelledLocally: Bool { state.withLock { $0.dragHandoff == .cancelled } }
    /// Commit the handoff atomically with respect to a physical release in the tap.
    public func claimDragHandoff() -> Bool {
        state.withLock { state in
            guard state.stop == nil, state.dragHandoff == .pending else { return false }
            state.dragHandoff = .inactive
            return true
        }
    }
    /// Before handoff, the original app owns the release or cancellation.
    fileprivate func cancelPendingDrag() -> Bool {
        var cancelled = false
        mutate { state in
            guard state.dragHandoff == .pending, state.stop == nil else { return }
            state.dragHandoff = .cancelled
            state.stop = .localStop
            state.events.removeAll()
            cancelled = true
        }
        return cancelled
    }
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
        case auxiliary(UInt16, down: Bool, repeating: Bool)
        case modifier(virtualKey: UInt16, down: Bool)
        case capsLock(down: Bool, on: Bool)
        case button(UInt8, down: Bool)
        case motion(MotionTotals)
        case trackpad(TrackpadEvent)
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
    /// Left/right HID usages for the modifiers whose sides share one aggregate
    /// CGEvent flag. Needed to tell "the other side is still down" apart from
    /// "this side is down".
    private static let modifierSides: [UInt16: UInt16] = [
        225: 229, 229: 225,
        224: 228, 228: 224,
        226: 230, 230: 226,
        227: 231, 231: 227,
    ]
    private static func otherSide(of control: InputControl) -> InputControl? {
        guard case let .key(page, usage) = control, page == 7, let other = modifierSides[usage] else { return nil }
        return .key(page: 7, usage: other)
    }
    private var held: Set<InputControl> = []
    private var capsDown = false
    private var capsToggleSent = false
    /// The real IOHIDSystem latch. It must not follow the event's would-be
    /// state: a HID tap may stop the OS from applying that state, and reading
    /// the event's edge instead would drop every second press.
    private var capsLatch = MacCapsLockState.currentLatch
    private let forwardsFn: Bool
    private let forwardsAux: Bool
    private let forwardsTrackpad: Bool
    /// `initiallyHeld`: buttons already physically down when capture starts (a file drag carried across the edge).
    /// They are announced to the peer in the Enter record, so their later release is a normal release, not a protocol fault.
    public init(forwardsFn: Bool = true, forwardsAux: Bool = false, forwardsTrackpad: Bool = false, initiallyHeld: Set<InputControl> = []) {
        self.forwardsFn = forwardsFn
        self.forwardsAux = forwardsAux
        self.forwardsTrackpad = forwardsTrackpad
        held = initiallyHeld
    }
    /// A tap disable can swallow the matching Caps up edge. Re-arm the edge
    /// tracker so the next physical press is still forwarded.
    public mutating func resetCapsEdge() { capsDown = false; capsToggleSent = false }
    /// Reconcile modifiers that were held across a tap disable. A swallowed
    /// release would otherwise leave the peer with a stuck modifier and turn
    /// the next press into a no-op. Session key state is current after the tap
    /// is re-enabled; only modifiers that actually came up are released.
    public mutating func reconcileModifiers(isDown: (UInt16) -> Bool, to buffer: MacCaptureBuffer, now: UInt64) {
        for control in Array(held) {
            if case let .key(page, _) = control, page == InputControl.macAuxPage {
                held.remove(control)
                _ = buffer.append(.semantic(.release(control)), now: now)
                continue
            }
            guard control.isModifier else { continue }
            guard let key = Self.virtualKey(of: control), !isDown(key) else { continue }
            held.remove(control)
            _ = buffer.append(.semantic(.release(control)), now: now)
        }
    }
    private static func virtualKey(of control: InputControl) -> UInt16? {
        if control == .appleFn { return MacHIDKeyMap.fnVirtualKey }
        guard case let .key(page, usage) = control, page == 7 else { return nil }
        return MacHIDKeyMap.usageToVirtualKey[usage]
    }

    public mutating func append(_ event: Event, synthetic: Bool,
                                restoreLocalCaps: ((Bool) -> Bool)? = nil,
                                currentLocalCaps: (() -> Bool?)? = nil,
                                to buffer: MacCaptureBuffer, now: UInt64) -> Bool {
        if synthetic { return false } // Never consume/rebroadcast our own injected event.
        guard buffer.check(now: now) else { return false }
        let action: CapturedInput
        switch event {
        case let .motion(totals):
            guard totals.isValid else { buffer.stop(.unsupported); return false }
            action = .motion(totals)
        case let .key(key, down, repeating), let .auxiliary(key, down, repeating):
            let control: InputControl
            if case .auxiliary = event {
                control = .key(page: InputControl.macAuxPage, usage: key)
                guard forwardsAux, control.isValid else { return true }
            } else {
                guard let usage = Self.reverseKeys[key], !(224...231).contains(usage) else { return true }
                control = .key(page: 7, usage: usage)
            }
            if repeating {
                guard down, held.contains(control) else { return true }
                action = .semantic(.keyRepeat(control))
            } else {
                guard down ? held.insert(control).inserted : held.remove(control) != nil else { return true }
                action = .semantic(down ? .press(control) : .release(control))
            }
        case let .modifier(key, rawDown):
            let control: InputControl
            if key == MacHIDKeyMap.fnVirtualKey {
                guard forwardsFn else { return true }
                control = .appleFn
            } else {
                guard let usage = Self.reverseKeys[key] else { return true }
                control = .key(page: 7, usage: usage)
                guard control.isModifier else { return true }
            }
            // A flagsChanged for one side can leave the aggregate modifier flag
            // set by the other side, so "flag is on" alone cannot distinguish a
            // second press from a release. When both sides are held, a still-set
            // flag for the same key means that side came up.
            var down = rawDown
            if down, held.contains(control), let other = Self.otherSide(of: control), held.contains(other) {
                down = false
            }
            if down == held.contains(control) { return true }
            if down { held.insert(control) } else { held.remove(control) }
            action = .semantic(down ? .press(control) : .release(control))
        case let .capsLock(down, on):
            let wasDown = capsDown
            if down && !wasDown { capsToggleSent = false }
            capsDown = down
            let specialty = InputControl.key(page: InputControl.macAuxPage, usage: 4)
            if down, !wasDown, forwardsAux, held.insert(specialty).inserted {
                guard buffer.append(.semantic(.press(specialty)), now: now) else { return false }
            }
            if !down, held.remove(specialty) != nil {
                guard buffer.append(.semantic(.release(specialty)), now: now) else { return false }
            }
            defer { if !down { capsToggleSent = false } }
            guard on != capsLatch else { return true }
            guard !capsToggleSent else { return true }
            capsToggleSent = true
            let control = MacHIDKeyMap.capsLockControl
            let pressed = buffer.append(.semantic(.press(control)), now: now)
            let released = buffer.append(.semantic(.release(control)), now: now)
            // Restore the real pre-press latch whether the tap ran before or
            // after IOHIDSystem applied the toggle. Before is a no-op; after
            // undoes the local toggle so it cannot leak to the controller.
            let previous = capsLatch
            if let restoreLocalCaps { _ = restoreLocalCaps(previous) }
            if let currentLocalCaps, let live = currentLocalCaps() { capsLatch = live }
            return pressed && released
        case let .trackpad(event):
            // A peer without the capability still never sees the gesture locally.
            guard forwardsTrackpad else { return true }
            action = .semantic(.trackpad(event))
        case let .button(index, down):
            let control = InputControl.button(index)
            guard control.isValid, down ? held.insert(control).inserted : held.remove(control) != nil else { buffer.stop(.unsupported); return false }
            action = .semantic(down ? .press(control) : .release(control))
        }
        return buffer.append(action, now: now)
    }
    /// HID-level taps run before IOHIDSystem applies the transition, so
    /// CGEventSource.keyState still reports the pre-event state. The event's
    /// own aggregate flags are already updated and are the only reliable
    /// source for modifier transitions here.
    static func modifierFlagIsOn(_ flags: CGEventFlags, key: UInt16) -> Bool {
        switch key {
        case 56, 60: return flags.contains(.maskShift)
        case 59, 62: return flags.contains(.maskControl)
        case 58, 61: return flags.contains(.maskAlternate)
        case 54, 55: return flags.contains(.maskCommand)
        case MacHIDKeyMap.fnVirtualKey: return flags.contains(.maskSecondaryFn)
        default: return false
        }
    }

    /// kCGScrollPhase began=1 ended=4 cancelled=8; momentum begin=1 end=3.
    static func scrollPhases(of event: CGEvent) -> (opening: TrackpadEvent.ScrollPhase?, closing: TrackpadEvent.ScrollPhase?) {
        switch (event.getIntegerValueField(.scrollWheelEventScrollPhase), event.getIntegerValueField(.scrollWheelEventMomentumPhase)) {
        case (1, _): (.began, nil)
        case (4, _), (8, _): (nil, .ended)
        case (_, 1): (.momentumBegan, nil)
        case (_, 3): (nil, .momentumEnded)
        default: (nil, nil)
        }
    }

    /// Normalize a macOS scrollWheel CGEvent into continuous point deltas
    /// (for trackpads, Magic Mouse, smooth-scroll utilities) or discrete line
    /// deltas (for stepped and HiRes mouse wheels).
    ///
    /// Quartz reports `scrollWheelEventPointDeltaAxis*` in pixels/points and
    /// `scrollWheelEventFixedPtDeltaAxis*` in 16.16 fixed-point lines (1/10 of
    /// points). Reading `fixedPtDelta` as pixels shrinks continuous scroll 10x
    /// and truncates gentle scrolls to 0; reading only integer `deltaAxis*` for
    /// discrete wheels drops HiRes/slow sub-line ticks to 0.
    /// Captured at the HID tap, before any local reversal, so the wheel preference is applied here once.
    static func scrollInput(from event: CGEvent) -> CapturedInput? {
        scrollInput(from: event, reversed: MacScrollReversal.reverses(event))
    }

    static func scrollInput(from event: CGEvent, reversed: Bool) -> CapturedInput? {
        let sign: Int64 = reversed ? -1 : 1
        return scrollInput(
            continuous: event.getIntegerValueField(.scrollWheelEventIsContinuous) != 0,
            deltaX: sign * event.getIntegerValueField(.scrollWheelEventDeltaAxis2),
            deltaY: sign * event.getIntegerValueField(.scrollWheelEventDeltaAxis1),
            pointDeltaX: sign * event.getIntegerValueField(.scrollWheelEventPointDeltaAxis2),
            pointDeltaY: sign * event.getIntegerValueField(.scrollWheelEventPointDeltaAxis1),
            fixedPtDeltaX: Double(sign) * event.getDoubleValueField(.scrollWheelEventFixedPtDeltaAxis2),
            fixedPtDeltaY: Double(sign) * event.getDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1)
        )
    }

    static func scrollInput(
        continuous: Bool,
        deltaX: Int64, deltaY: Int64,
        pointDeltaX: Int64, pointDeltaY: Int64,
        fixedPtDeltaX: Double, fixedPtDeltaY: Double
    ) -> CapturedInput? {
        if continuous {
            func axis(point: Int64, fixed: Double, line: Int64) -> Double {
                if point != 0 { return Double(point) }
                if !fixed.isFinite || fixed != 0 { return fixed * 10.0 }
                return Double(line) * 10.0
            }
            let x = axis(point: pointDeltaX, fixed: fixedPtDeltaX, line: deltaX)
            let y = axis(point: pointDeltaY, fixed: fixedPtDeltaY, line: deltaY)
            guard x != 0 || y != 0 else { return nil }
            return .motion(.init(scrollX: x, scrollY: y))
        } else {
            func axis(fixed: Double, point: Int64, line: Int64) -> Double {
                if !fixed.isFinite || fixed != 0 { return fixed }
                if point != 0 { return Double(point) / 10.0 }
                return Double(line)
            }
            let x = axis(fixed: fixedPtDeltaX, point: pointDeltaX, line: deltaX)
            let y = axis(fixed: fixedPtDeltaY, point: pointDeltaY, line: deltaY)
            guard x != 0 || y != 0 else { return nil }
            return .semantic(.discreteScroll(x: x, y: y))
        }
    }
}

private final class MacTapContext {
    let buffer: MacCaptureBuffer
    var reducer: MacCaptureReducer
    private var gestures = MacTrackpadGestureTracker()
    private lazy var brightnessKeys: MacBrightnessKeys = MacBrightnessKeys { [weak self] key, down in
        guard let self, MacInputEnvironment.cached().canCapture else { return }
        _ = self.reducer.append(.auxiliary(key, down: down, repeating: false),
                                synthetic: false, to: self.buffer, now: MacTapContext.now)
    }
    func startBrightnessKeys() { brightnessKeys.start() }
    func stopBrightnessKeys() { brightnessKeys.stop() }
    private var gestureTap: CFMachPort?
    private var restoreLocalCaps: ((Bool) -> Bool)?
    private var currentLocalCaps: (() -> Bool?)?
    private var tap: CFMachPort?
    private let forwardsTrackpad: Bool
    private let sharesKeyboard: Bool
    init(buffer: MacCaptureBuffer, forwardsFn: Bool, forwardsAux: Bool, forwardsTrackpad: Bool,
         sharesKeyboard: Bool, initiallyHeld: Set<InputControl>) {
        self.sharesKeyboard = sharesKeyboard
        self.buffer = buffer
        self.forwardsTrackpad = forwardsTrackpad
        reducer = MacCaptureReducer(forwardsFn: forwardsFn, forwardsAux: forwardsAux, forwardsTrackpad: forwardsTrackpad, initiallyHeld: initiallyHeld)
    }
    func attach(tap: CFMachPort, gestureTap: CFMachPort?) {
        self.tap = tap
        self.gestureTap = gestureTap
        restoreLocalCaps = { MacCapsLockState.set($0) }
        currentLocalCaps = { MacCapsLockState.isOn }
    }
    func receive(_ type: CGEventType, _ event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            // A timeout or a transient secure-input transition disables the tap
            // but does not revoke permission. Re-arm it; only a real gate
            // change ends control.
            if let blocker = MacInputEnvironment.cached().captureBlocker {
                buffer.stop(blocker == .secureInput ? .secureInput : .permissionRevoked)
            } else if let tap {
                reducer.reconcileModifiers(
                    isDown: { CGEventSource.keyState(.combinedSessionState, key: CGKeyCode($0)) },
                    to: buffer, now: Self.now)
                reducer.resetCapsEdge()
                CGEvent.tapEnable(tap: tap, enable: true)
                if let gestureTap { CGEvent.tapEnable(tap: gestureTap, enable: true) }
            } else {
                buffer.stop(.tapDisabled)
            }
            return Unmanaged.passUnretained(event)
        }
        let cgsType = event.getIntegerValueField(MacGestureField.cgsType)
        if cgsType == MacGestureField.gestureEvent || cgsType == MacGestureField.dockControlEvent {
            return receiveGesture(dockControl: cgsType == MacGestureField.dockControlEvent, event)
        }
        let synthetic = MacSyntheticInput.isSynthetic(
            userData: event.getIntegerValueField(.eventSourceUserData),
            sourcePID: event.getIntegerValueField(.eventSourceUnixProcessID))
        let input: MacCaptureReducer.Event
        switch type {
        case MacAuxiliaryKey.type:
            guard let auxiliary = MacAuxiliaryKey.decode(event) else { return Unmanaged.passUnretained(event) }
            if !synthetic, case let .auxiliary(key, true, false) = auxiliary,
               brightnessKeys.isDuplicate(key, hid: false, now: Self.now) { return nil }
            input = auxiliary
        case .keyDown, .keyUp:
            let key = UInt16(clamping: event.getIntegerValueField(.keyboardEventKeycode))
            // Reclaim here, before the shared keyboard can forward the shortcut into a viewer.
            if !synthetic, type == .keyDown, key == kVK_Escape,
               event.flags.contains([.maskControl, .maskAlternate, .maskCommand]) {
                buffer.stop(.emergency)
                return nil
            }
            if !synthetic, type == .keyDown, key == kVK_Escape, buffer.cancelPendingDrag() {
                return Unmanaged.passUnretained(event)
            }
            guard sharesKeyboard else { return Unmanaged.passUnretained(event) }
            if !synthetic, type == .keyDown, key == kVK_F1 || key == kVK_F2 {
                brightnessKeys.observeFunctionKey(key, now: Self.now)
            }
            if key == MacHIDKeyMap.capsLockVirtualKey {
                input = .capsLock(down: type == .keyDown, on: event.flags.contains(.maskAlphaShift))
            } else if key == MacHIDKeyMap.fnVirtualKey {
                input = .modifier(virtualKey: key, down: type == .keyDown)
            } else {
                input = .key(virtualKey: key, down: type == .keyDown,
                             repeating: event.getIntegerValueField(.keyboardEventAutorepeat) != 0)
            }
        case .flagsChanged:
            let key = UInt16(clamping: event.getIntegerValueField(.keyboardEventKeycode))
            if key == MacHIDKeyMap.capsLockVirtualKey {
                input = .capsLock(down: !event.flags.intersection(MacHIDKeyMap.capsLockStatelessFlags).isEmpty,
                                  on: event.flags.contains(.maskAlphaShift))
            } else {
                input = .modifier(virtualKey: key, down: MacCaptureReducer.modifierFlagIsOn(event.flags, key: key))
            }
        case .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged:
            // The receiver integrates logical deltas and posts an absolute
            // position. It does not run these deltas through another hardware
            // acceleration curve, so preserve the source pointer movement.
            input = .motion(.init(dx: event.getDoubleValueField(.mouseEventDeltaX), dy: event.getDoubleValueField(.mouseEventDeltaY)))
        case .leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp, .otherMouseDown, .otherMouseUp:
            if !synthetic, buffer.cancelPendingDrag() { return Unmanaged.passUnretained(event) }
            if type == .leftMouseDown && !synthetic { buffer.stopWheel() }
            let button = UInt8(clamping: event.getIntegerValueField(.mouseEventButtonNumber))
            input = .button(button, down: type == .leftMouseDown || type == .rightMouseDown || type == .otherMouseDown)
        case .scrollWheel:
            guard !synthetic, buffer.check(now: Self.now) else { return Unmanaged.passUnretained(event) }
            if buffer.captureWheel(event, now: ProcessInfo.processInfo.systemUptime) { return nil }
            // Phase markers bracket the deltas so the receiver can rebuild a
            // phased trackpad scroll (rubber-banding, back/forward swipes).
            let phases = MacCaptureReducer.scrollPhases(of: event)
            if let opening = phases.opening {
                _ = reducer.append(.trackpad(.scrollPhase(opening)), synthetic: false, to: buffer, now: Self.now)
            }
            defer {
                if let closing = phases.closing {
                    _ = reducer.append(.trackpad(.scrollPhase(closing)), synthetic: false, to: buffer, now: Self.now)
                }
            }
            guard let captured = MacCaptureReducer.scrollInput(from: event) else { return nil }
            switch captured {
            case let .motion(totals):
                let consumed = reducer.append(.motion(totals), synthetic: false, to: buffer, now: Self.now)
                return consumed ? nil : Unmanaged.passUnretained(event)
            case let .semantic(semantic):
                guard semantic.isValid else { buffer.stop(.unsupported); return Unmanaged.passUnretained(event) }
                return buffer.append(.semantic(semantic), now: Self.now) ? nil : Unmanaged.passUnretained(event)
            }
        default: return Unmanaged.passUnretained(event)
        }
        let consumed = reducer.append(input, synthetic: synthetic,
                                       restoreLocalCaps: restoreLocalCaps,
                                       currentLocalCaps: currentLocalCaps,
                                       to: buffer, now: Self.now)
        return consumed ? nil : Unmanaged.passUnretained(event)
    }
    /// Swallows every trackpad gesture while controlling, so neither the Dock
    /// nor the app under the hidden cursor acts on it, and forwards recognized
    /// ones to the peer.
    private func receiveGesture(dockControl: Bool, _ event: CGEvent) -> Unmanaged<CGEvent>? {
        guard buffer.check(now: Self.now) else { return Unmanaged.passUnretained(event) }
        var recognized: [TrackpadEvent] = []
        if dockControl {
            guard event.getIntegerValueField(MacGestureField.hidType) == MacGestureField.dockSwipe,
                  let phase = MacTrackpadGestureTracker.Phase(rawValue: event.getIntegerValueField(MacGestureField.phase))
            else { return nil }
            let rawMotion = event.getIntegerValueField(MacGestureField.swipeMotion)
            let motion = MacTrackpadGestureTracker.Motion(rawValue: rawMotion)
            let progress = event.getDoubleValueField(MacGestureField.swipeProgress)
            let velocity = event.getDoubleValueField(motion == .vertical ? MacGestureField.swipeVelocityY : MacGestureField.swipeVelocityX)
            let raw = phase == .changed ? progress : progress != 0 ? progress : velocity
            let gesture = gestures.dockSwipe(phase: phase, motion: motion, travel: raw * MacGestureField.travelSign)
            if let gesture { recognized.append(gesture) }
            if phase == .ended || phase == .cancelled {
                DFLog.info("trackpad", "capture dockSwipe \(phase) motion=\(rawMotion) progress=\(progress) velocity=\(velocity) "
                           + "result=\(gesture.map { "\($0)" } ?? "none") forward=\(forwardsTrackpad)")
            }
        } else if let ns = NSEvent(cgEvent: event) {
            if ns.type == .magnify {
                let phase: TrackpadEvent.Phase = ns.phase.contains(.began) ? .began
                    : ns.phase.isDisjoint(with: [.ended, .cancelled]) ? .changed : .ended
                recognized = [.magnify(phase, min(max(Double(ns.magnification), -10), 10))]
            } else if ns.type == .quickLook {
                recognized = [.threeFingerTap]
            } else if ns.type == .smartMagnify {
                recognized = [.smartMagnify]
            }
        }
        for gesture in recognized {
            if !dockControl, gesture.isLogWorthy {
                DFLog.info("trackpad", "capture \(gesture) forward=\(forwardsTrackpad)")
            }
            _ = reducer.append(.trackpad(gesture), synthetic: false, to: buffer, now: Self.now)
        }
        return nil
    }
    static var now: UInt64 { NativePairingClock.milliseconds }
}

/// Private CGS gesture event types and fields, as used by joshuarli/iss and
/// maman/pace. Undocumented but stable across macOS 14-27.
enum MacGestureField {
    static let cgsType = CGEventField(rawValue: 55)!
    static let hidType = CGEventField(rawValue: 110)!
    static let swipeMotion = CGEventField(rawValue: 123)!
    static let swipeProgress = CGEventField(rawValue: 124)!
    static let swipeVelocityX = CGEventField(rawValue: 129)!
    static let swipeVelocityY = CGEventField(rawValue: 130)!
    /// Raw travel is positive for fingers moving left (measured on macOS 27);
    /// macOS 26 reported it reversed (joshuarli/iss).
    static let travelSign: Double = ProcessInfo.processInfo.operatingSystemVersion.majorVersion == 26 ? 1 : -1
    static let phase = CGEventField(rawValue: 132)!
    static let gestureEvent: Int64 = 29
    static let dockControlEvent: Int64 = 30
    static let dockSwipe: Int64 = 23  // kIOHIDEventTypeDockSwipe
    static let tapMask = CGEventMask(1) << 29 | CGEventMask(1) << 30
}

/// Explicitly started global session event tap. Construction performs no capture
/// and prompts for no permission. The caller may start it while a remote lease is
/// requested or live, with a deadline no later than that lease's, and must revoke
/// the lease when buffer.stopped becomes non-nil.
public final class MacInputCapture: Sendable {
    /// Visual effects must disappear while the local pointer is parked or hidden.
    public static var systemCursorVisible: Bool { MacBackgroundCursor.isVisible ?? true }

    public let buffer: MacCaptureBuffer
    private let forwardsFn: Bool
    private let forwardsAux: Bool
    private let forwardsTrackpad: Bool
    /// Buttons allowed to be down when capture starts (see `FileDragGate`). Empty for every ordinary capture.
    public let initiallyHeldButtons: Set<UInt8>
    private let sharesKeyboard: Bool
    private let sharesMouse: Bool
    private final class Lifetime: Sendable {
        struct State {
            var started = false
            var finished = false
            var returnPoint: CGPoint?
            var restored = false
            var skipWarp = false
        }
        let state = Mutex(State())
    }
    private let lifetime = Lifetime()
    public init(deadline: UInt64, forwardsFn: Bool = true, forwardsAux: Bool = false, forwardsTrackpad: Bool = false,
                initiallyHeldButtons: Set<UInt8> = [],
                sharesKeyboard: Bool = true, sharesMouse: Bool = true,
                onReady: @escaping @Sendable () -> Void) {
        buffer = MacCaptureBuffer(deadline: deadline, awaitingDragHandoff: initiallyHeldButtons.contains(0), onReady: onReady)
        self.initiallyHeldButtons = initiallyHeldButtons
        self.sharesKeyboard = sharesKeyboard
        self.sharesMouse = sharesMouse
        self.forwardsFn = sharesKeyboard && forwardsFn
        self.forwardsAux = sharesKeyboard && forwardsAux
        self.forwardsTrackpad = sharesMouse && forwardsTrackpad
    }

    /// Returns true when a physical mouse button or active modifier key is held,
    /// blocking screen-edge crossing and capture start so drags/shortcuts are not stolen.
    ///
    /// Does not poll `CGEventSource.keyState` for arbitrary non-modifier keys (such as
    /// keycode 0 / `kVK_ANSI_A`), because macOS WindowServer can leave stale non-modifier
    /// bits latched `true` indefinitely across IME, tap, or Bluetooth transitions.
    public static func hasBlockingHeldControls(
        modifierFlags: CGEventFlags,
        forwardsFn: Bool = true,
        allowingButtons: Set<UInt32> = [],
        buttonIsDown: (UInt32) -> Bool
    ) -> Bool {
        var blockingModifiers: CGEventFlags = [.maskShift, .maskControl, .maskAlternate, .maskCommand]
        if forwardsFn {
            blockingModifiers.insert(.maskSecondaryFn)
        }
        if !modifierFlags.intersection(blockingModifiers).isEmpty {
            return true
        }
        return (0..<32).contains { !allowingButtons.contains($0) && buttonIsDown($0) }
    }

    public static func hasBlockingHeldControls(forwardsFn: Bool = true, allowingButtons: Set<UInt32> = []) -> Bool {
        hasBlockingHeldControls(
            modifierFlags: CGEventSource.flagsState(.hidSystemState),
            forwardsFn: forwardsFn,
            allowingButtons: allowingButtons,
            buttonIsDown: { index in
                guard let button = CGMouseButton(rawValue: index) else { return false }
                return CGEventSource.buttonState(.hidSystemState, button: button)
            }
        )
    }

    deinit { buffer.stop() }
    public func start() async throws {
        let first = lifetime.state.withLock { value in if value.started { return false }; value.started = true; return true }
        guard first else { throw MacCaptureError.tapUnavailable }
        let buffer = buffer, lifetime = lifetime, forwardsFn = forwardsFn, forwardsAux = forwardsAux, forwardsTrackpad = forwardsTrackpad
        let heldButtons = initiallyHeldButtons, sharesKeyboard = self.sharesKeyboard, sharesMouse = self.sharesMouse
        try await withCheckedThrowingContinuation { (completion: CheckedContinuation<Void, any Error>) in
            let thread = Thread {
                guard MacBackgroundCursor.ownership.lock(before: Date(timeIntervalSinceNow: 0.05)) else {
                    lifetime.state.withLock { $0.finished = true }
                    buffer.stop()
                    completion.resume(throwing: MacCaptureError.cursorUnavailable)
                    return
                }
                defer { MacBackgroundCursor.ownership.unlock() }
                defer {
                    buffer.stop()
                    // An early exit never hid the cursor; still honour a registered return point.
                    let pending = lifetime.state.withLock { state in
                        state.finished = true
                        return state.restored ? nil : state.returnPoint
                    }
                    if sharesMouse, let pending { _ = CGWarpMouseCursorPosition(pending); Self.recouple() }
                }
                if let blocker = MacInputEnvironment.current().captureBlocker {
                    completion.resume(throwing: blocker); return
                }
                guard buffer.check(now: MacTapContext.now) else { completion.resume(throwing: MacCaptureError.expired); return }
                guard !Self.hasBlockingHeldControls(forwardsFn: forwardsFn, allowingButtons: Set(heldButtons.map(UInt32.init))) else {
                    completion.resume(throwing: MacCaptureError.keysHeld)
                    return
                }
                let context = MacTapContext(buffer: buffer, forwardsFn: forwardsFn, forwardsAux: forwardsAux, forwardsTrackpad: forwardsTrackpad,
                                            sharesKeyboard: sharesKeyboard, initiallyHeld: Set(heldButtons.map { InputControl.button($0) }))
                // The emergency shortcut stays local even during mouse-only control.
                var types: [CGEventType] = [.keyDown]
                if sharesKeyboard { types += [MacAuxiliaryKey.type, .keyUp, .flagsChanged] }
                if sharesMouse {
                    types += [.mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged,
                              .leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp, .otherMouseDown, .otherMouseUp, .scrollWheel]
                }
                let mask = types.reduce(CGEventMask(0)) { $0 | (CGEventMask(1) << $1.rawValue) }
                let callback: CGEventTapCallBack = { _, type, event, info in
                    guard let info else { return Unmanaged.passUnretained(event) }
                    return Unmanaged<MacTapContext>.fromOpaque(info).takeUnretainedValue().receive(type, event)
                }
                let userInfo = Unmanaged.passUnretained(context).toOpaque()
                // Prefer the HID stage. A session tap runs after IOHIDSystem has
                // already applied a physical Caps Lock latch, so consuming the
                // event there still toggles the controller together with the
                // peer. Fall back to the session stage, then undo Caps locally.
                var installed = CGEvent.tapCreate(tap: .cghidEventTap, place: .headInsertEventTap, options: .defaultTap,
                                                  eventsOfInterest: mask, callback: callback, userInfo: userInfo)
                let sessionFallback = installed == nil
                if sessionFallback {
                    installed = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
                                                  eventsOfInterest: mask, callback: callback, userInfo: userInfo)
                }
                guard let tap = installed, let source = CFMachPortCreateRunLoopSource(nil, tap, 0) else {
                    completion.resume(throwing: MacCaptureError.tapUnavailable); return
                }
                // A new tap is enabled even before its run loop starts. Keep the
                // local parking warp out of the remote motion queue.
                CGEvent.tapEnable(tap: tap, enable: false)
                // Also catch auxiliary keys synthesized after the HID tap. Keys
                // already consumed at HID never reach this session tap.
                var sessionMask = sharesMouse ? MacGestureField.tapMask : 0
                if forwardsAux && !sessionFallback {
                    sessionMask |= CGEventMask(1) << MacAuxiliaryKey.type.rawValue
                }
                let gestureTap = sessionMask == 0 ? nil : CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
                                                   eventsOfInterest: sessionMask, callback: callback, userInfo: userInfo)
                let gestureSource = gestureTap.flatMap { CFMachPortCreateRunLoopSource(nil, $0, 0) }
                if sharesMouse, gestureSource == nil { DFLog.warning("trackpad", "gesture tap unavailable; gestures stay local") }
                guard buffer.isActive else {
                    if let gestureTap { CFMachPortInvalidate(gestureTap) }
                    CFMachPortInvalidate(tap)
                    completion.resume(throwing: MacCaptureError.expired)
                    return
                }
                MacEventSuppression.clear()
                let origin = CGEvent(source: nil)?.location
                let cursor: MacParkedCursor?
                do {
                    if sharesMouse {
                        guard let origin else { throw MacCaptureError.cursorUnavailable }
                        cursor = try MacParkedCursor(near: origin, carryingDrag: heldButtons.contains(0))
                        DFLog.info("input", "跨屏捕获已隐藏本机光标")
                    } else {
                        cursor = nil
                    }
                } catch {
                    if let origin, !lifetime.state.withLock({ $0.skipWarp }) { _ = CGWarpMouseCursorPosition(origin) }
                    Self.recouple()
                    DFLog.warning("input", "本机光标未能停放并隐藏，已取消跨屏")
                    if let gestureTap { CFMachPortInvalidate(gestureTap) }
                    CFMachPortInvalidate(tap)
                    completion.resume(throwing: error); return
                }
                defer {
                    if let cursor {
                        let point: CGPoint? = lifetime.state.withLock { state in
                            state.restored = true
                            return state.skipWarp ? nil : (state.returnPoint ?? origin)
                        }
                        if let point { _ = CGWarpMouseCursorPosition(point) }
                        Self.recouple()
                        if cursor.restoreVisibility() {
                            DFLog.info("input", "跨屏捕获结束，已恢复本机光标")
                        } else {
                            DFLog.warning("input", "跨屏捕获结束，系统未能恢复本机光标")
                        }
                    }
                }
                context.attach(tap: tap, gestureTap: gestureSource == nil ? nil : gestureTap)
                let loop = CFRunLoopGetCurrent()
                CFRunLoopAddSource(loop, source, .commonModes)
                if let gestureSource { CFRunLoopAddSource(loop, gestureSource, .commonModes) }
                let timer = Timer(timeInterval: 0.008, repeats: true) { _ in
                    if let blocker = MacInputEnvironment.cached().captureBlocker {
                        buffer.stop(blocker == .secureInput ? .secureInput : .permissionRevoked)
                    }
                    let now = MacTapContext.now
                    guard buffer.check(now: now) else { CFRunLoopStop(CFRunLoopGetCurrent()); return }
                    guard cursor?.maintain(now: now) != false else {
                        DFLog.warning("input", "无法维持本机光标隐藏，已停止跨屏捕获")
                        buffer.stop(.tapDisabled)
                        CFRunLoopStop(CFRunLoopGetCurrent())
                        return
                    }
                    buffer.flushWheel(now: ProcessInfo.processInfo.systemUptime, deadlineClock: now)
                }
                RunLoop.current.add(timer, forMode: .common)
                if forwardsAux { context.startBrightnessKeys() }
                CGEvent.tapEnable(tap: tap, enable: true)
                if let gestureTap, gestureSource != nil { CGEvent.tapEnable(tap: gestureTap, enable: true) }
                completion.resume()
                withExtendedLifetime(context) { CFRunLoopRun() }
                if forwardsAux { context.stopBrightnessKeys() }
                CGEvent.tapEnable(tap: tap, enable: false)
                timer.invalidate(); CFRunLoopRemoveSource(loop, source, .commonModes); CFMachPortInvalidate(tap)
                if let gestureTap {
                    CGEvent.tapEnable(tap: gestureTap, enable: false)
                    if let gestureSource { CFRunLoopRemoveSource(loop, gestureSource, .commonModes) }
                    CFMachPortInvalidate(gestureTap)
                }
            }
            thread.name = "DeskFuse v2 input capture"; thread.qualityOfService = .userInteractive; thread.start()
        }
    }
    public func stop() { buffer.stop() }
    /// Release our capture without moving a newly focused game's cursor.
    public func stopWithoutWarp() {
        lifetime.state.withLock { $0.skipWarp = true; $0.returnPoint = nil }
        buffer.stop()
    }
    static func parkingPoint(near point: CGPoint) -> CGPoint {
        var display = CGMainDisplayID(), count: UInt32 = 0
        _ = CGGetDisplaysWithPoint(point, 1, &display, &count)
        return parkingPoint(near: point, in: CGDisplayBounds(count > 0 ? display : CGMainDisplayID()))
    }

    /// Move only far enough to clear the Dock, menu bar and hot corners.
    /// Avoid a mid-screen jump along the seam when capture starts.
    static func parkingPoint(near point: CGPoint, in bounds: CGRect) -> CGPoint {
        // Clear an expanded Dock or full-screen toolbar without moving along
        // the seam unless the pointer is also close to a corner.
        func inset(_ value: CGFloat, _ low: CGFloat, _ high: CGFloat) -> CGFloat {
            let margin = min(144, (high - low) / 2)
            if value - low < min(64, margin) { return low + margin }
            if high - value < min(64, margin) { return high - margin }
            return value
        }
        return CGPoint(x: inset(point.x, bounds.minX, bounds.maxX),
                       y: inset(point.y, bounds.minY, bounds.maxY))
    }

    /// Re-couples hardware to the cursor after a warp and drops the ~250 ms of
    /// suppressed local motion macOS applies after one: the hitch on return.
    public static func recouple() {
        _ = CGAssociateMouseAndMouseCursorPosition(1)
        MacEventSuppression.clear()
    }
    /// Stops capture and places the local cursor at `point` on the capture thread,
    /// without waiting for the peer's release acknowledgement.
    /// Returns false when the cursor was already restored (or never hidden), so the
    /// caller must place it itself.
    @discardableResult
    public func stop(returningTo point: CGPoint) -> Bool {
        let registered = lifetime.state.withLock { state in
            guard state.started, !state.restored, !state.finished else { return false }
            state.returnPoint = point; return true
        }
        buffer.stop()
        return registered
    }
    public func close() async {
        stop()
        while lifetime.state.withLock({ $0.started && !$0.finished }) { try? await Task.sleep(for: .milliseconds(5)) }
    }
}
