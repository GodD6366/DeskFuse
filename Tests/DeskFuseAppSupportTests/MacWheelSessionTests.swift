import AppKit
@testable import DeskFuseAppSupport
import DeskFuseCore
import QuartzCore
import Testing

struct MacWheelSessionTests {
    @Test func clockSplitsCommonRefreshIntervalsAndBoundsUnknownDisplays() {
        #expect(MacWheelSession.samplePeriod(displayHz: 60) == 1.0 / 120)
        #expect(MacWheelSession.samplePeriod(displayHz: 90) == 1.0 / 180)
        #expect(MacWheelSession.samplePeriod(displayHz: 120) == 1.0 / 240)
        #expect(MacWheelSession.samplePeriod(displayHz: 240) == 1.0 / 240)
        #expect(MacWheelSession.samplePeriod(displayHz: 0) == 1.0 / 120)
        #expect(MacWheelSession.samplePeriod(displayHz: .nan) == 1.0 / 120)
    }

    @Test func browserPaintWindowsKeepMovingWhenOneSampleMissesTheCutoff() throws {
        // Two callbacks either side of a browser deadline can be consumed
        // together. Alternate a two-millisecond delay at the frame boundary.
        let event = try #require(CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 1,
                                         wheel1: 1, wheel2: 0, wheel3: 0))
        let period = MacWheelSession.samplePeriod(displayHz: 60)
        let start = CACurrentMediaTime()
        let samples = Mutex([Int64]())
        let queue = DispatchQueue(label: "test.wheel.paint")
        let session = MacWheelSession(pid: 42, display: 1, queue: queue) { event, _ in
            samples.withLock { $0.append(event.getIntegerValueField(.scrollWheelEventPointDeltaAxis1)) }
        }
        var paints = Array(repeating: Int64.zero, count: 121)
        for index in 0..<240 {
            let seconds = Double(index) * period
            if index.isMultiple(of: 12) { try #require(session.add(event, now: start + seconds)) }
            let delivery = seconds + (index.isMultiple(of: 4) ? 0.002 : 0)
            session.refresh(at: start + delivery + 0.0001, period: period)
            queue.sync {}
            let step = samples.withLock { $0.popLast() ?? 0 }
            paints[Int((delivery + 1.0 / 60 - 0.001) * 60)] += step
        }
        let steady = paints[60..<120]
        #expect(steady.allSatisfy { (4...16).contains($0) })
        #expect(abs(steady.reduce(0, +) - 600) <= 1)
        session.cancel()
    }

    @Test func deliveryClockSurvivesAStallAndStopsAtRest() async throws {
        let samples = Mutex([Int64]())
        let queue = DispatchQueue(label: "test.wheel.stalled")
        let session = MacWheelSession(pid: 42, display: CGMainDisplayID(), queue: queue) { event, _ in
            #expect(!Thread.isMainThread)
            samples.withLock { $0.append(event.getIntegerValueField(.scrollWheelEventPointDeltaAxis1)) }
        }
        defer { session.cancel() }
        let event = try #require(CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 1,
                                         wheel1: 1, wheel2: 0, wheel3: 0))
        try #require(session.add(event, now: CACurrentMediaTime()))
        queue.suspend()
        do {
            defer { queue.resume() }
            session.startIfNeeded()
            session.startIfNeeded()
            try await Task.sleep(for: .milliseconds(70))
            #expect(samples.withLock { $0.isEmpty })
        }
        let deadline = ContinuousClock.now + .seconds(3)
        while session.isActive && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        queue.sync {}
        #expect(!session.isActive)
        let steps = samples.withLock { $0 }
        #expect(steps.reduce(0, +) == 59)
        #expect(steps.allSatisfy { (1...3).contains($0) })
    }

    @Test func jitteryCallbacksFollowVideoTimeAndPostToOriginalProcess() throws {
        let samples = Mutex([Int64]())
        let queue = DispatchQueue(label: "test.wheel.delivery")
        let session = MacWheelSession(pid: 42, display: 1, queue: queue) { event, pid in
            #expect(!Thread.isMainThread)
            #expect(pid == 42)
            #expect(event.getIntegerValueField(.eventSourceUserData) == MacSyntheticInput.marker)
            #expect(event.getIntegerValueField(.scrollWheelEventIsContinuous) == 1)
            samples.withLock { $0.append(event.getIntegerValueField(.scrollWheelEventPointDeltaAxis1)) }
        }
        let event = try #require(CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 1,
                                         wheel1: 1, wheel2: 0, wheel3: 0))
        let start = CACurrentMediaTime()
        try #require(session.add(event, now: start))
        for ms in [8, 32, 42, 65, 79, 99] {
            session.refresh(at: start + Double(ms) / 1000, period: 1.0 / 60)
        }
        queue.sync {}
        #expect(samples.withLock { $0 } == [1, 3, 4, 4, 4])
        #expect(event.getIntegerValueField(.scrollWheelEventDeltaAxis1) == 1)
        #expect(session.stalled(at: start + 0.25))
    }

    @Test func cancelledDestinationDropsAlreadyQueuedFrames() throws {
        let queue = DispatchQueue(label: "test.wheel.cancel")
        let session = MacWheelSession(pid: 42, display: 1, queue: queue) { _, _ in
            Issue.record("Posted a frame after the destination was cancelled")
        }
        let event = try #require(CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 1,
                                         wheel1: 1, wheel2: 0, wheel3: 0))
        let start = CACurrentMediaTime()
        try #require(session.add(event, now: start))
        queue.suspend()
        session.refresh(at: start + 0.032)
        session.cancel()
        queue.resume()
        queue.sync {}
        #expect(!session.isActive)
    }
}
