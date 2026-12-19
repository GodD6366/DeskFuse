import AppKit
@testable import DeskFuseAppSupport
import DeskFuseCore
import QuartzCore
import Testing

struct MacWheelSessionTests {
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
