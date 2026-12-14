import Carbon.HIToolbox
import CoreGraphics
import Foundation
import Testing
@testable import DeskFuseCore

@Suite("Capture callback gate without global input access")
struct MacInputCaptureTests {
    @Test(arguments: [false, true], [false, true])
    func remoteCaptureRequiresBackgroundCursorAndSuccessfulHide(backgroundAllowed: Bool, hideSucceeded: Bool) {
        var calls: [String] = []
        let acquire = {
            try MacBackgroundCursor.hideForCapture(enableBackground: {
                calls.append("background"); return backgroundAllowed
            }, hide: {
                calls.append("hide"); return hideSucceeded
            })
        }
        if backgroundAllowed && hideSucceeded {
            #expect(throws: Never.self) { try acquire() }
        } else {
            #expect(throws: MacCaptureError.cursorUnavailable) { try acquire() }
        }
        #expect(calls == (backgroundAllowed ? ["background", "hide"] : ["background"]))
    }

    @Test(arguments: [false, true], [false, true])
    func cursorIsHiddenOnlyAfterSuccessfulParking(disassociated: Bool, parked: Bool) {
        var calls: [String] = []
        let acquire = {
            try MacBackgroundCursor.parkAndHide(
                disassociate: { calls.append("disconnect"); return disassociated },
                park: { calls.append("park"); return parked }, hide: { calls.append("hide") }
            )
        }
        if disassociated && parked {
            #expect(throws: Never.self) { try acquire() }
            #expect(calls == ["disconnect", "park", "hide"])
        } else {
            #expect(throws: MacCaptureError.cursorUnavailable) { try acquire() }
            #expect(calls == (disassociated ? ["disconnect", "park"] : ["disconnect"]))
        }
    }

    @Test func parkingPreservesPositionAlongStaggeredScreenEdges() {
        let display = CGRect(x: 1512, y: -996, width: 1920, height: 1080)
        for y: CGFloat in [-920, -456, -96] {
            let parked = MacInputCapture.parkingPoint(near: CGPoint(x: display.minX, y: y), in: display)
            #expect(parked.y == y)
            #expect(parked.x > display.minX && parked.x < display.midX)
        }
        let top = MacInputCapture.parkingPoint(near: CGPoint(x: 3000, y: display.minY), in: display)
        #expect(top.x == 3000 && top.y > display.minY)
        let corner = MacInputCapture.parkingPoint(near: display.origin, in: display)
        #expect(corner.x > display.minX && corner.y > display.minY)
    }

    @Test func leaseClockSharesTheUptimeEpochUsedByTapsAndTransports() {
        // Leases, the tap thread and transports must compare one epoch; a process-relative clock expired every capture.
        let uptime = DispatchTime.now().uptimeNanoseconds / 1_000_000
        #expect(NativePairingClock.milliseconds - uptime < 50)
        #expect(MacCaptureBuffer(deadline: NativePairingClock.milliseconds + 1_000) {}.check(now: uptime))
    }
    @Test func motionCoalescesOnlyBetweenReliableBarriersAndNotificationIsBounded() {
        let notices = Mutex(0), buffer = MacCaptureBuffer(deadline: 1_000) { notices.withLock { $0 += 1 } }
        for _ in 0..<1_000 { #expect(buffer.append(.motion(.init(dx: 1, scrollY: 0.25)), now: 1)) }
        #expect(buffer.append(.semantic(.press(.button(0))), now: 2))
        #expect(buffer.append(.motion(.init(dx: -2)), now: 3))
        #expect(notices.withLock { $0 } == 1)
        let batch = buffer.drain()
        #expect(batch.events == [.motion(.init(dx: 1_000, scrollY: 250)), .semantic(.press(.button(0))), .motion(.init(dx: -2))])
        #expect(batch.stopped == nil)
        #expect(buffer.append(.semantic(.release(.button(0))), now: 4))
        #expect(notices.withLock { $0 } == 2)
    }
    @Test func deadlineCannotBeExtendedAfterExpiryAndOverflowImmediatelyStopsSuppression() {
        let expired = MacCaptureBuffer(deadline: 100) { }
        #expect(expired.append(.motion(.init(dx: 1)), now: 99))
        expired.updateDeadline(1_000, now: 100)
        #expect(!expired.isActive && expired.drain().stopped == .expired)
        #expect(!expired.append(.motion(.init(dx: 1)), now: 101))
        let full = MacCaptureBuffer(deadline: 1_000) { }
        for _ in 0..<MacCaptureBuffer.maximumEvents { #expect(full.append(.semantic(.discreteScroll(x: 0, y: 1)), now: 1)) }
        #expect(!full.append(.semantic(.discreteScroll(x: 0, y: 1)), now: 1))
        let batch = full.drain()
        #expect(batch.events.isEmpty && batch.stopped == .overflow)
    }
    @Test func physicalKeysModifiersRepeatAndButtonsPreserveExactOrder() {
        let buffer = MacCaptureBuffer(deadline: 1_000) { }
        var reducer = MacCaptureReducer()
        let events: [MacCaptureReducer.Event] = [.modifier(virtualKey: 56, down: true), .modifier(virtualKey: 60, down: true),
                                                .modifier(virtualKey: 56, down: false), .key(virtualKey: 0, down: true, repeating: false),
                                                .key(virtualKey: 0, down: true, repeating: true), .key(virtualKey: 0, down: false, repeating: false),
                                                .modifier(virtualKey: 60, down: false), .button(0, down: true), .button(0, down: false)]
        for event in events { let consumed = reducer.append(event, synthetic: false, to: buffer, now: 1); #expect(consumed) }
        #expect(buffer.drain().events == [.semantic(.press(.key(page: 7, usage: 225))), .semantic(.press(.key(page: 7, usage: 229))),
                                         .semantic(.release(.key(page: 7, usage: 225))), .semantic(.press(.key(page: 7, usage: 4))),
                                         .semantic(.keyRepeat(.key(page: 7, usage: 4))), .semantic(.release(.key(page: 7, usage: 4))),
                                         .semantic(.release(.key(page: 7, usage: 229))), .semantic(.press(.button(0))), .semantic(.release(.button(0)))])
    }
    @Test(arguments: [true, false]) func fnIsForwardedOnlyToSupportingPeersWithoutStoppingCapture(forwardsFn: Bool) {
        let buffer = MacCaptureBuffer(deadline: 100) { }
        var reducer = MacCaptureReducer(forwardsFn: forwardsFn)
        let events: [MacCaptureReducer.Event] = [
            .modifier(virtualKey: 63, down: true), .modifier(virtualKey: 63, down: true),
            .key(virtualKey: 0, down: true, repeating: false), .key(virtualKey: 0, down: false, repeating: false),
            .modifier(virtualKey: 63, down: false),
        ]
        for event in events {
            let consumed = reducer.append(event, synthetic: false, to: buffer, now: 1)
            #expect(consumed)
        }
        let letter = InputControl.key(page: 7, usage: 4)
        let letters: [CapturedInput] = [.semantic(.press(letter)), .semantic(.release(letter))]
        let batch = buffer.drain()
        let expected = forwardsFn ? [.semantic(.press(.appleFn))] + letters + [.semantic(.release(.appleFn))] : letters
        #expect(batch.events == expected)
        #expect(batch.stopped == nil)
    }
    @Test func syntheticInputPassesThroughAndEscapeStaysRemote() {
        let buffer = MacCaptureBuffer(deadline: 1_000) { }
        var reducer = MacCaptureReducer()
        let consumed1 = reducer.append(.key(virtualKey: 0, down: true, repeating: false), synthetic: true, to: buffer, now: 1)
        #expect(!consumed1)
        #expect(buffer.drain().events.isEmpty && buffer.isActive)
        let escape = reducer.append(.key(virtualKey: 53, down: true, repeating: false), synthetic: false, to: buffer, now: 2)
        #expect(escape && buffer.isActive)
        #expect(buffer.drain().events == [.semantic(.press(.key(page: 7, usage: 41)))])
    }
    @Test func unusualKeyboardEdgesStayCaptured() {
        let buffer = MacCaptureBuffer(deadline: 1_000) { }
        var reducer = MacCaptureReducer()
        for event: MacCaptureReducer.Event in [.key(virtualKey: 65535, down: true, repeating: false), .key(virtualKey: 0, down: false, repeating: false), .modifier(virtualKey: 0, down: true), .key(virtualKey: 0, down: true, repeating: true)] {
            let consumed = reducer.append(event, synthetic: false, to: buffer, now: 1)
            #expect(consumed && buffer.isActive)
        }
    }
    @Test(arguments: [UInt16(2), 3, 0, 1, 16], [true, false]) func systemKeysRetainControl(key: UInt16, supported: Bool) throws {
        let buffer = MacCaptureBuffer(deadline: 100) { }
        var reducer = MacCaptureReducer(forwardsAux: supported)
        for (down, repeating) in [(true, false), (true, true), (false, false)] {
            let event = try #require(MacAuxiliaryKey.event(key, down: down, repeating: repeating))
            let physical = try #require(MacAuxiliaryKey.decode(event))
            let consumed = reducer.append(physical, synthetic: false, to: buffer, now: 1)
            #expect(consumed && buffer.isActive)
        }
        let control = InputControl.key(page: InputControl.macAuxPage, usage: key)
        let expected: [CapturedInput] = supported ? [.semantic(.press(control)), .semantic(.keyRepeat(control)), .semantic(.release(control))] : []
        #expect(buffer.drain().events == expected)
        let builder = try MacInputEventBuilder(bounds: CGRect(x: 0, y: 0, width: 100, height: 100), initialLocation: .zero)
        for case let .semantic(action) in expected {
            let prepared = try #require(builder.prepare([.semantic(action)]).first)
            #expect(prepared.mutation == action)
            #expect(prepared.event.getIntegerValueField(.eventSourceUserData) == MacSyntheticInput.marker)
            guard case let .auxiliary(code, down, repeating) = MacAuxiliaryKey.decode(prepared.event) else {
                Issue.record("Target injection did not generate a system key"); return
            }
            #expect(code == key && down == (action != .release(control)) && repeating == (action == .keyRepeat(control)))
        }
    }
    @Test func invalidPointerInputStopsCapture() {
        for event: MacCaptureReducer.Event in [.button(32, down: true), .motion(.init(dx: .nan))] {
            let buffer = MacCaptureBuffer(deadline: 1_000) { }
            var reducer = MacCaptureReducer()
            _ = buffer.append(.motion(.init(dx: 1)), now: 1)
            let consumed3 = reducer.append(event, synthetic: false, to: buffer, now: 2)
            #expect(!consumed3)
            let batch = buffer.drain()
            #expect(batch.events.isEmpty && batch.stopped == .unsupported)
        }
    }
    @Test func syntheticInputRuleCoversMarkersAndSameProcessPosts() {
        #expect(MacSyntheticInput.isSynthetic(userData: MacSyntheticInput.marker, sourcePID: 0, processPID: 10))
        #expect(MacSyntheticInput.isSynthetic(userData: 0, sourcePID: 10, processPID: 10))
        #expect(!MacSyntheticInput.isSynthetic(userData: 0, sourcePID: 0, processPID: 10))
        #expect(!MacSyntheticInput.isSynthetic(userData: 0, sourcePID: 11, processPID: 10))
    }
    @Test func capsTracksTheRealLatchAndRestoresEveryPhysicalPress() {
        let caps = InputControl.key(page: 7, usage: MacHIDKeyMap.capsLockUsage)
        let press = CapturedInput.semantic(.press(caps)), release = CapturedInput.semantic(.release(caps))
        let initial = MacCapsLockState.currentLatch
        let flipped = !initial

        // HID tap: the event reports the would-be latch, the real latch must not
        // follow it, and two physical presses must both reach the peer.
        let hidBuffer = MacCaptureBuffer(deadline: 1_000) { }
        var hid = MacCaptureReducer()
        var live = initial
        let restore: (Bool) -> Bool = { live = $0; return true }
        let current: () -> Bool? = { live }
        let down1 = hid.append(.capsLock(down: true, on: flipped), synthetic: false,
                               restoreLocalCaps: restore, currentLocalCaps: current, to: hidBuffer, now: 1)
        let up1 = hid.append(.capsLock(down: false, on: flipped), synthetic: false,
                             restoreLocalCaps: restore, currentLocalCaps: current, to: hidBuffer, now: 2)
        let down2 = hid.append(.capsLock(down: true, on: flipped), synthetic: false,
                               restoreLocalCaps: restore, currentLocalCaps: current, to: hidBuffer, now: 3)
        let dup = hid.append(.capsLock(down: true, on: flipped), synthetic: false,
                             restoreLocalCaps: restore, currentLocalCaps: current, to: hidBuffer, now: 4)
        let up2 = hid.append(.capsLock(down: false, on: flipped), synthetic: false,
                             restoreLocalCaps: restore, currentLocalCaps: current, to: hidBuffer, now: 5)
        #expect(down1 && up1 && down2 && dup && up2)
        #expect(live == initial)
        #expect(hidBuffer.drain().events == [press, release, press, release])

        // An input-source-only Caps press reports the real latch and must not
        // toggle Caps Lock on the peer.
        let imeBuffer = MacCaptureBuffer(deadline: 1_000) { }
        var ime = MacCaptureReducer(forwardsAux: true)
        let imeDown = ime.append(.capsLock(down: true, on: initial), synthetic: false,
                                 restoreLocalCaps: restore, currentLocalCaps: current, to: imeBuffer, now: 6)
        let imeUp = ime.append(.capsLock(down: false, on: initial), synthetic: false,
                               restoreLocalCaps: restore, currentLocalCaps: current, to: imeBuffer, now: 7)
        #expect(imeDown && imeUp)
        let specialty = InputControl.key(page: InputControl.macAuxPage, usage: 4)
        #expect(imeBuffer.drain().events == [.semantic(.press(specialty)), .semantic(.release(specialty))])

        // A failed restore leaves the real latch flipped; the next physical
        // press must still be forwarded instead of being mistaken for an IME
        // press.
        let failedBuffer = MacCaptureBuffer(deadline: 1_000) { }
        var failed = MacCaptureReducer()
        var failedLive = initial
        let failRestore: (Bool) -> Bool = { _ in failedLive = flipped; return false }
        let failCurrent: () -> Bool? = { failedLive }
        let failDown1 = failed.append(.capsLock(down: true, on: flipped), synthetic: false,
                                      restoreLocalCaps: failRestore, currentLocalCaps: failCurrent, to: failedBuffer, now: 8)
        let failUp1 = failed.append(.capsLock(down: false, on: flipped), synthetic: false,
                                    restoreLocalCaps: failRestore, currentLocalCaps: failCurrent, to: failedBuffer, now: 9)
        let failDown2 = failed.append(.capsLock(down: true, on: initial), synthetic: false,
                                      restoreLocalCaps: restore, currentLocalCaps: failCurrent, to: failedBuffer, now: 10)
        #expect(failDown1 && failUp1 && failDown2)
        #expect(failedBuffer.drain().events == [press, release, press, release])
    }
    @Test func capsForwardsLatchOnlyAndDelayedLatchOnceWithoutGivingBackControl() {
        let initial = MacCapsLockState.currentLatch
        let control = MacHIDKeyMap.capsLockControl
        let toggle: [CapturedInput] = [.semantic(.press(control)), .semantic(.release(control))]
        let buffer = MacCaptureBuffer(deadline: 100) { }
        var reducer = MacCaptureReducer(forwardsAux: true)
        for _ in 0..<2 {
            let consumed = reducer.append(.capsLock(down: false, on: !initial), synthetic: false, to: buffer, now: 1)
            #expect(consumed && buffer.drain().events == toggle)
        }
        for event in [MacCaptureReducer.Event.capsLock(down: true, on: initial), .capsLock(down: true, on: !initial),
                      .capsLock(down: true, on: !initial), .capsLock(down: false, on: !initial)] {
            let consumed = reducer.append(event, synthetic: false, to: buffer, now: 2)
            #expect(consumed && buffer.isActive)
        }
        let specialty = InputControl.key(page: InputControl.macAuxPage, usage: 4)
        #expect(buffer.drain().events == [.semantic(.press(specialty))] + toggle + [.semantic(.release(specialty))])
        for down in [true, true, false] {
            let consumed = reducer.append(.capsLock(down: down, on: !initial), synthetic: false, to: buffer, now: 3)
            #expect(consumed && buffer.isActive)
        }
        #expect(buffer.drain().events == [.semantic(.press(specialty))] + toggle + [.semantic(.release(specialty))])
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["DESKFUSE_TEST_LIVE_CAPS"] == "1"))
    func liveCapsTogglesTargetSystemLatchAndRestoresIt() throws {
        let initial = try #require(MacCapsLockState.isOn, "The system latch must be readable")
        defer { _ = MacCapsLockState.set(initial) }
        let sink = try MacCGEventSink(bounds: CGRect(x: 0, y: 0, width: 100, height: 100), initialLocation: .zero)
        let key = MacHIDKeyMap.capsLockControl
        for expected in [!initial, initial] {
            try sink.apply([.semantic(.press(key)), .semantic(.release(key))])
            #expect(MacCapsLockState.isOn == expected)
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["DESKFUSE_TEST_LIVE_CAPS_IME"] == "1"))
    @MainActor func liveShortCapsSwitchesTargetInputSource() async throws {
        let session = CGSessionCopyCurrentDictionary() as? [String: Any]
        try #require(session?["CGSSessionScreenIsLocked"] as? Bool != true, "Unlock this Mac before testing the user session input source")
        let original = TISCopyCurrentKeyboardInputSource().takeRetainedValue()
        defer { TISSelectInputSource(original) }
        let sink = try MacCGEventSink(bounds: CGRect(x: 0, y: 0, width: 100, height: 100), initialLocation: .zero)
        let key = InputControl.key(page: InputControl.macAuxPage, usage: 4)
        try sink.apply([.semantic(.press(key))])
        try await Task.sleep(for: .milliseconds(80))
        try sink.apply([.semantic(.release(key))])
        for _ in 0..<20 {
            try await Task.sleep(for: .milliseconds(50))
            if !CFEqual(TISCopyCurrentKeyboardInputSource().takeRetainedValue(), original) { return }
        }
        Issue.record("Caps did not change the active macOS input source")
    }

    @Test func hidFlagsChangedPostsTheModifierThatKeyStateHasNotAppliedYet() {
        // A HID tap runs before IOHIDSystem updates keyState. The event's own
        // flags are authoritative; reading keyState would drop the modifier and
        // deliver Cmd+C as a bare "c".
        #expect(MacCaptureReducer.modifierFlagIsOn([.maskCommand], key: 55))
        #expect(!MacCaptureReducer.modifierFlagIsOn([], key: 55))
        #expect(MacCaptureReducer.modifierFlagIsOn([.maskSecondaryFn], key: MacHIDKeyMap.fnVirtualKey))
        #expect(!MacCaptureReducer.modifierFlagIsOn([.maskShift], key: 59))

        let buffer = MacCaptureBuffer(deadline: 1_000) { }
        var reducer = MacCaptureReducer()
        let commandKey: UInt16 = 55
        let events: [MacCaptureReducer.Event] = [
            .modifier(virtualKey: commandKey, down: MacCaptureReducer.modifierFlagIsOn([.maskCommand], key: commandKey)),
            .key(virtualKey: 8, down: true, repeating: false),
            .key(virtualKey: 8, down: false, repeating: false),
            .modifier(virtualKey: commandKey, down: MacCaptureReducer.modifierFlagIsOn([], key: commandKey)),
        ]
        for event in events {
            let consumed = reducer.append(event, synthetic: false, to: buffer, now: 1)
            #expect(consumed)
        }
        let command = InputControl.key(page: 7, usage: 227)
        let letter = InputControl.key(page: 7, usage: 6)
        #expect(buffer.drain().events == [.semantic(.press(command)), .semantic(.press(letter)),
                                         .semantic(.release(letter)), .semantic(.release(command))])
    }
    @Test func releasingOneShiftSideKeepsTheOtherSideHeld() {
        let buffer = MacCaptureBuffer(deadline: 1_000) { }
        var reducer = MacCaptureReducer()
        let left = MacCaptureReducer.Event.modifier(virtualKey: 56, down: MacCaptureReducer.modifierFlagIsOn([.maskShift], key: 56))
        let rightDown = MacCaptureReducer.Event.modifier(virtualKey: 60, down: MacCaptureReducer.modifierFlagIsOn([.maskShift], key: 60))
        // The aggregate shift flag stays on after the right side comes up, so
        // the reducer must use its held set to produce the release.
        let rightUp = MacCaptureReducer.Event.modifier(virtualKey: 60, down: MacCaptureReducer.modifierFlagIsOn([.maskShift], key: 60))
        let leftUp = MacCaptureReducer.Event.modifier(virtualKey: 56, down: MacCaptureReducer.modifierFlagIsOn([], key: 56))
        for event in [left, rightDown, rightUp, leftUp] {
            let consumed = reducer.append(event, synthetic: false, to: buffer, now: 1)
            #expect(consumed)
        }
        let l = InputControl.key(page: 7, usage: 225), r = InputControl.key(page: 7, usage: 229)
        #expect(buffer.drain().events == [.semantic(.press(l)), .semantic(.press(r)),
                                         .semantic(.release(r)), .semantic(.release(l))])
    }
    @Test func tapReenableReleasesOnlyModifiersThatCameUpDuringTheGap() {
        let buffer = MacCaptureBuffer(deadline: 1_000) { }
        var reducer = MacCaptureReducer()
        let shift = InputControl.key(page: 7, usage: 225)
        let command = InputControl.key(page: 7, usage: 227)
        _ = reducer.append(.modifier(virtualKey: 56, down: true), synthetic: false, to: buffer, now: 1)
        _ = reducer.append(.modifier(virtualKey: 55, down: true), synthetic: false, to: buffer, now: 2)
        _ = buffer.drain()
        // Shift is still physically down; Command came up while the tap was off.
        reducer.reconcileModifiers(isDown: { $0 == 56 }, to: buffer, now: 3)
        #expect(buffer.drain().events == [.semantic(.release(command))])
        // The retained shift must still release exactly once.
        _ = reducer.append(.modifier(virtualKey: 56, down: false), synthetic: false, to: buffer, now: 4)
        #expect(buffer.drain().events == [.semantic(.release(shift))])
    }
    @Test func scrollCapturePreservesContinuousPointsAndHiResDiscreteWheelTicks() throws {
        // Continuous scroll (trackpad / Magic Mouse / smooth-scroll utility):
        // Quartz stores points in pointDeltaAxis and lines (points/10) in fixedPtDeltaAxis.
        let continuousEvent = try #require(CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2,
                                                   wheel1: -15, wheel2: 4, wheel3: 0))
        #expect(MacCaptureReducer.scrollInput(from: continuousEvent) == .motion(.init(scrollX: 4, scrollY: -15)))

        // Sub-pixel continuous scroll falls back to fixed-point lines converted to points.
        #expect(MacCaptureReducer.scrollInput(
            continuous: true, deltaX: 0, deltaY: 0, pointDeltaX: 0, pointDeltaY: 0,
            fixedPtDeltaX: 0.05, fixedPtDeltaY: -0.04
        ) == .motion(.init(scrollX: 0.5, scrollY: -0.4)))

        // Standard stepped mouse wheel (whole lines).
        let discreteEvent = try #require(CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 2,
                                                 wheel1: -3, wheel2: 1, wheel3: 0))
        #expect(MacCaptureReducer.scrollInput(from: discreteEvent) == .semantic(.discreteScroll(x: 1, y: -3)))

        // HiRes / slow mouse wheel tick where integer line delta is 0 while fixedPt/point are non-zero.
        let hiResEvent = try #require(CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 2,
                                              wheel1: 0, wheel2: 0, wheel3: 0))
        hiResEvent.setIntegerValueField(.scrollWheelEventPointDeltaAxis1, value: -2)
        hiResEvent.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1, value: -0.2)
        guard case let .semantic(.discreteScroll(hiResX, hiResY)) = MacCaptureReducer.scrollInput(from: hiResEvent) else {
            Issue.record("Expected discreteScroll for HiRes mouse wheel tick")
            return
        }
        #expect(hiResX == 0)
        #expect(abs(hiResY - (-0.2)) < 0.001)

        // Point-only discrete fallback and line-only discrete fallback.
        #expect(MacCaptureReducer.scrollInput(
            continuous: false, deltaX: 0, deltaY: 0, pointDeltaX: 0, pointDeltaY: -4,
            fixedPtDeltaX: 0, fixedPtDeltaY: 0
        ) == .semantic(.discreteScroll(x: 0, y: -0.4)))
        #expect(MacCaptureReducer.scrollInput(
            continuous: false, deltaX: 0, deltaY: -2, pointDeltaX: 0, pointDeltaY: 0,
            fixedPtDeltaX: 0, fixedPtDeltaY: 0
        ) == .semantic(.discreteScroll(x: 0, y: -2)))

        // Zero-delta scroll events produce no remote event.
        #expect(MacCaptureReducer.scrollInput(
            continuous: true, deltaX: 0, deltaY: 0, pointDeltaX: 0, pointDeltaY: 0,
            fixedPtDeltaX: 0, fixedPtDeltaY: 0
        ) == nil)
        #expect(MacCaptureReducer.scrollInput(
            continuous: false, deltaX: 0, deltaY: 0, pointDeltaX: 0, pointDeltaY: 0,
            fixedPtDeltaX: 0, fixedPtDeltaY: 0
        ) == nil)
    }

    @Test func heldControlGateBlocksModifiersAndMouseButtonsWhileIgnoringCapsLock() {
        #expect(!MacInputCapture.hasBlockingHeldControls(modifierFlags: [], forwardsFn: true, buttonIsDown: { _ in false }))
        #expect(!MacInputCapture.hasBlockingHeldControls(modifierFlags: [.maskAlphaShift], forwardsFn: true, buttonIsDown: { _ in false }))
        for flag: CGEventFlags in [.maskShift, .maskControl, .maskAlternate, .maskCommand] {
            #expect(MacInputCapture.hasBlockingHeldControls(modifierFlags: flag, forwardsFn: true, buttonIsDown: { _ in false }))
        }
        #expect(MacInputCapture.hasBlockingHeldControls(modifierFlags: [.maskSecondaryFn], forwardsFn: true, buttonIsDown: { _ in false }))
        #expect(!MacInputCapture.hasBlockingHeldControls(modifierFlags: [.maskSecondaryFn], forwardsFn: false, buttonIsDown: { _ in false }))
        for button: UInt32 in [0, 1, 2, 31] {
            #expect(MacInputCapture.hasBlockingHeldControls(modifierFlags: [], forwardsFn: true, buttonIsDown: { $0 == button }))
        }
    }

    @Test func constructorAndCloseDoNotStartTapOrReadGlobalInput() async {
        let capture = MacInputCapture(deadline: 100) { }
        await capture.close()
        #expect(capture.buffer.drain().stopped == .localStop)
        // No start() in tests: these checks do not access physical input, alter
        // event delivery or require TCC permission from the person using the Mac.
    }
}
