import AppKit
@testable import DeskFuseCore
import Testing

@Suite(.serialized)
struct MacWheelGlideTests {
    private func tick() throws -> CGEvent {
        try #require(CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 2,
                             wheel1: 1, wheel2: -1, wheel3: 0))
    }

    @Test(arguments: [0.008, 1.0 / 60, 1.0 / 120])
    func quartzRoundTripKeepsDistanceWithoutReplayingDetents(interval: Double) throws {
        let event = try tick()
        var glide = MacWheelGlide()
        #expect(glide.add(event, reversed: false, now: 0) == true)
        var x = 0.0, y = 0.0
        for i in 1...150 {
            guard let delta = glide.frame(now: Double(i) * interval) else { continue }
            #expect(delta != .zero)
            let copy = try #require(event.copy())
            MacWheelGlide.write(delta, to: copy)
            let delivered = try #require(NSEvent(cgEvent: copy))
            #expect(delivered.hasPreciseScrollingDeltas)
            #expect(copy.getIntegerValueField(.scrollWheelEventDeltaAxis1) == 0)
            #expect(copy.getIntegerValueField(.scrollWheelEventDeltaAxis2) == 0)
            #expect(abs(copy.getDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1) - delta.scrollY / 10) < 0.00002)
            y += delivered.scrollingDeltaY
            x += delivered.scrollingDeltaX
        }
        #expect(!glide.isActive)
        #expect(y == 59)
        #expect(x == -59)
    }

    @Test(arguments: [60, 120])
    func steadyTicksKeepPixelStepsEvenAcrossRefreshes(hz: Int) throws {
        let event = try tick()
        var glide = MacWheelGlide()
        var steps = [Double]()
        // Ten detents per second. Ignore the first second of startup.
        for i in 0..<(2 * hz) {
            if i.isMultiple(of: hz / 10) {
                try #require(glide.add(event, reversed: false, now: Double(i) / Double(hz)) == true)
            }
            let step = glide.frame(now: Double(i + 1) / Double(hz))?.scrollY ?? 0
            if i >= hz { steps.append(step) }
        }
        let average = 600.0 / Double(hz)
        #expect(abs(steps.reduce(0, +) - 600) <= 1)
        #expect(steps.min()! >= average - 1)
        #expect(steps.max()! <= average + 1)
    }

    @Test func delayedCallbackDoesNotDumpTheGlideInOneFrame() throws {
        var glide = MacWheelGlide()
        let event = try tick()
        try #require(glide.add(event, reversed: false, now: 0) == true)
        let delayed = glide.frame(now: 0.15)
        let step = try #require(delayed)
        #expect(step.scrollY <= 15)
        #expect(glide.isActive)
    }

    @Test func captureMatchesLocalReversalAndStopsOnPhaseDisableOrExpiry() throws {
        let previous = (MacWheelGlide.isEnabled, MacScrollReversal.isEnabled)
        defer { MacWheelGlide.isEnabled = previous.0; MacScrollReversal.isEnabled = previous.1 }
        let buffer = MacCaptureBuffer(deadline: 1_000) {}
        let event = try tick()
        MacWheelGlide.isEnabled = false
        #expect(!buffer.captureWheel(event, now: 0))
        MacWheelGlide.isEnabled = true
        MacScrollReversal.isEnabled = true
        #expect(buffer.captureWheel(event, now: 0))
        let reversed = try #require(event.copy())
        MacScrollReversal.reverse(reversed)
        var local = MacWheelGlide()
        #expect(local.add(reversed, reversed: false, now: 0) == true)
        for i in 1...80 {
            let time = 0.008 * Double(i)
            buffer.flushWheel(now: time, deadlineClock: UInt64(i * 8))
            let expected = local.frame(now: time).map { [CapturedInput.motion($0)] } ?? []
            #expect(buffer.drain().events == expected)
        }
        #expect(buffer.captureWheel(event, now: 0.7))
        MacWheelGlide.isEnabled = false
        buffer.flushWheel(now: 0.71, deadlineClock: 710)
        #expect(buffer.drain().events.isEmpty)
        MacWheelGlide.isEnabled = true
        #expect(buffer.captureWheel(event, now: 0.8))
        let trackpad = try #require(event.copy())
        trackpad.setIntegerValueField(.scrollWheelEventScrollPhase, value: 1)
        #expect(!buffer.captureWheel(trackpad, now: 0.801))
        buffer.flushWheel(now: 0.81, deadlineClock: 810)
        #expect(buffer.drain().events.isEmpty)
        #expect(buffer.captureWheel(event, now: 0.99))
        buffer.flushWheel(now: 1, deadlineClock: 1_000)
        #expect(buffer.drain().stopped == .expired)
    }
}
