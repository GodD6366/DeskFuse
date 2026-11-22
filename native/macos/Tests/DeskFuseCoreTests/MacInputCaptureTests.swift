import Foundation
import Synchronization
import Testing
@testable import DeskFuseCore

@Suite("Capture callback gate without global input access")
struct MacInputCaptureTests {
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
        for event in events { let consumed = reducer.append(event, synthetic: false, emergency: false, to: buffer, now: 1); #expect(consumed) }
        #expect(buffer.drain().events == [.semantic(.press(.key(page: 7, usage: 225))), .semantic(.press(.key(page: 7, usage: 229))),
                                         .semantic(.release(.key(page: 7, usage: 225))), .semantic(.press(.key(page: 7, usage: 4))),
                                         .semantic(.keyRepeat(.key(page: 7, usage: 4))), .semantic(.release(.key(page: 7, usage: 4))),
                                         .semantic(.release(.key(page: 7, usage: 229))), .semantic(.press(.button(0))), .semantic(.release(.button(0)))])
    }
    @Test func syntheticInputPassesThroughAndEmergencyStopsWithoutQueueingChord() {
        let buffer = MacCaptureBuffer(deadline: 1_000) { }
        var reducer = MacCaptureReducer()
        let consumed1 = reducer.append(.key(virtualKey: 0, down: true, repeating: false), synthetic: true, emergency: false, to: buffer, now: 1)
        #expect(!consumed1)
        #expect(buffer.drain().events.isEmpty && buffer.isActive)
        let emergencyConsumed = reducer.append(.key(virtualKey: 53, down: true, repeating: false), synthetic: false, emergency: true, to: buffer, now: 2)
        #expect(emergencyConsumed)
        let batch = buffer.drain()
        #expect(batch.events.isEmpty && batch.stopped == .emergency)
        let consumed2 = reducer.append(.motion(.init(dx: 1)), synthetic: false, emergency: false, to: buffer, now: 3)
        #expect(!consumed2)
    }
    @Test func unsupportedOrInconsistentPhysicalEventsFailOpenLocallyAndClearRemoteQueue() {
        for event: MacCaptureReducer.Event in [.key(virtualKey: 65535, down: true, repeating: false), .key(virtualKey: 0, down: false, repeating: false),
                                               .key(virtualKey: 0, down: true, repeating: true), .button(32, down: true), .motion(.init(dx: .nan))] {
            let buffer = MacCaptureBuffer(deadline: 1_000) { }
            var reducer = MacCaptureReducer()
            _ = buffer.append(.motion(.init(dx: 1)), now: 1)
            let consumed3 = reducer.append(event, synthetic: false, emergency: false, to: buffer, now: 2)
            #expect(!consumed3)
            let batch = buffer.drain()
            #expect(batch.events.isEmpty && batch.stopped == .unsupported)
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
