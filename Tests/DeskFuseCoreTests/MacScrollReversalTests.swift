import CoreGraphics
@testable import DeskFuseCore
import Testing

struct MacScrollReversalTests {
    @Test func reversingFlipsEveryAxisFieldOfAMouseWheelEvent() throws {
        let event = try #require(CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 2,
                                         wheel1: -3, wheel2: 1, wheel3: 0))
        #expect(MacCaptureReducer.scrollInput(from: event, reversed: false) == .semantic(.discreteScroll(x: 1, y: -3)))
        MacScrollReversal.reverse(event)
        #expect(event.getIntegerValueField(.scrollWheelEventDeltaAxis1) == 3)
        #expect(event.getIntegerValueField(.scrollWheelEventDeltaAxis2) == -1)
        // The locally reversed event reads the same as the capture path's reversed deltas.
        #expect(MacCaptureReducer.scrollInput(from: event, reversed: false) == .semantic(.discreteScroll(x: -1, y: 3)))
    }

    @Test func captureReversesWheelDeltasThatDriveAnotherDevice() throws {
        let wheel = try #require(CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 2,
                                         wheel1: -3, wheel2: 1, wheel3: 0))
        #expect(MacCaptureReducer.scrollInput(from: wheel, reversed: true) == .semantic(.discreteScroll(x: -1, y: 3)))
        let smooth = try #require(CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2,
                                          wheel1: -15, wheel2: 4, wheel3: 0))
        #expect(MacCaptureReducer.scrollInput(from: smooth, reversed: true) == .motion(.init(scrollX: -4, scrollY: 15)))
    }

    @Test func trackpadGesturesKeepTheirDirection() {
        #expect(MacScrollReversal.isMouseWheel(scrollPhase: 0, momentumPhase: 0))
        #expect(!MacScrollReversal.isMouseWheel(scrollPhase: 2, momentumPhase: 0))
        #expect(!MacScrollReversal.isMouseWheel(scrollPhase: 0, momentumPhase: 1))
    }
}
