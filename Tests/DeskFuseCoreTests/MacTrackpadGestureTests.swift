import CoreGraphics
import Foundation
import Testing
@testable import DeskFuseCore

@Suite("Trackpad gestures forwarded to the peer")
struct MacTrackpadGestureTests {
    private func swipe(_ motion: MacTrackpadGestureTracker.Motion, progress: [Double], endVelocity: Double = 0) -> TrackpadEvent? {
        var tracker = MacTrackpadGestureTracker()
        _ = tracker.dockSwipe(phase: .began, motion: motion)
        for value in progress { _ = tracker.dockSwipe(phase: .changed, motion: motion, travel: value) }
        return tracker.dockSwipe(phase: .ended, motion: motion, travel: endVelocity)
    }

    @Test func signedTravelPicksTheDirection() {
        #expect(swipe(.horizontal, progress: [-0.1, -0.4]) == .swipe(.left))
        #expect(swipe(.horizontal, progress: [0.2, 0.5]) == .swipe(.right))
        #expect(swipe(.vertical, progress: [-0.3]) == .swipe(.up))
        #expect(swipe(.vertical, progress: [0.3]) == .swipe(.down))
        #expect(swipe(.scale, progress: [0.2]) == .spread)
        #expect(swipe(.scale, progress: [-0.2]) == .pinch)
        // The last cumulative progress wins over an early wobble.
        #expect(swipe(.horizontal, progress: [0.05, -0.3]) == .swipe(.left))
    }

    @Test func aFlickWithoutChangesUsesTheEndingVelocity() {
        #expect(swipe(.horizontal, progress: [], endVelocity: -400) == .swipe(.left))
        #expect(swipe(.horizontal, progress: [0, 0], endVelocity: 300) == .swipe(.right))
        #expect(swipe(.fromRightEdge, progress: []) == .swipeFromRightEdge)
    }

    @Test func cancelledOrMotionlessSwipeDoesNothing() {
        var tracker = MacTrackpadGestureTracker()
        _ = tracker.dockSwipe(phase: .began, motion: .horizontal)
        _ = tracker.dockSwipe(phase: .changed, motion: .horizontal, travel: -0.5)
        _ = tracker.dockSwipe(phase: .cancelled, motion: .horizontal)
        let afterCancel = tracker.dockSwipe(phase: .ended, motion: .horizontal, travel: -1)
        #expect(afterCancel == nil)
        #expect(swipe(.horizontal, progress: [0]) == nil)
        #expect(swipe(.horizontal, progress: [.nan], endVelocity: .infinity) == nil)
        #expect(!tracker.isSwiping)
    }

    @Test(arguments: [true, false])
    func reducerForwardsOnlyWhenThePeerNegotiatedIt(negotiated: Bool) {
        let buffer = MacCaptureBuffer(deadline: 1_000) { }
        var reducer = MacCaptureReducer(forwardsTrackpad: negotiated)
        let consumed = reducer.append(.trackpad(.swipe(.left)), synthetic: false, to: buffer, now: 1)
        #expect(consumed)  // never acts locally either way
        #expect(buffer.drain().events == (negotiated ? [.semantic(.trackpad(.swipe(.left)))] : []))
    }

    private static let binding = ControlBinding(sessionID: UUID(), generation: 1)
    private static let lease = InputLease(
        id: UUID(),
        session: InputSession(id: binding.sessionID, generation: 1,
                              controller: try! DeviceID(spkiSHA256: Array(repeating: 92, count: 32)),
                              target: try! DeviceID(spkiSHA256: Array(repeating: 91, count: 32))),
        displayID: "display-1", topologyGeneration: 1)

    private func transition(_ event: TrackpadEvent) -> InputWirePacket {
        InputWirePacket(lease: Self.lease, payload: .reliable(.transition(final: MotionSample(epoch: 1, sequence: 0, totals: .zero),
                                                                          nextEpoch: 2, anchor: .init(x: 0, y: 0), event: .trackpad(event)), sequence: 2))
    }

    private func decode(_ framed: Data) throws -> InputWirePacket {
        var decoder = try ControlMessageDecoder(maximum: InputWireEnvelope.maximumBodyBytes)
        let body = try #require(try decoder.append(framed, now: 1).first)
        return try InputWireEnvelope(body: body, channel: .inputControl, expectedBinding: Self.binding).decode(authorized: Self.lease)
    }

    /// Same tail bytes as the C++ testTrackpadGestureWireAndWindowsActions vector.
    @Test func trackpadSemanticBytesMatchTheWindowsVector() throws {
        let packet = transition(.magnify(.changed, 0.5))
        let framed = try packet.framed()
        #expect(Array(framed.suffix(11)) == [0x06, 0x07, 0x02, 0, 0, 0, 0, 0, 0, 0xE0, 0x3F])
        #expect(try decode(framed) == packet)
        let events: [TrackpadEvent] = [.swipe(.up), .spread, .pinch, .swipeFromRightEdge, .threeFingerTap, .smartMagnify,
                                       .magnify(.ended, -0.2), .scrollPhase(.momentumEnded)]
        for event in events {
            #expect(try decode(try transition(event).framed()) == transition(event))
        }
        // Out-of-range argument, stray argument, stray value and unknown kind are rejected.
        for tail: [UInt8] in [[0x06, 0x01, 0x05, 0, 0, 0, 0, 0, 0, 0, 0], [0x06, 0x02, 0x01, 0, 0, 0, 0, 0, 0, 0, 0],
                              [0x06, 0x02, 0x00, 0, 0, 0, 0, 0, 0, 0xF0, 0x3F], [0x06, 0x09, 0x00, 0, 0, 0, 0, 0, 0, 0, 0]] {
            let forged = Data(framed.dropLast(11)) + Data(tail)
            #expect(throws: (any Error).self) { try decode(forged) }
        }
        #expect(!SemanticInput.trackpad(.magnify(.changed, .nan)).isValid)
        #expect(!SemanticInput.trackpad(.magnify(.changed, 11)).isValid)
    }

    @Test func receiverPhasesForwardedScrollDeltas() throws {
        let builder = try MacInputEventBuilder(bounds: CGRect(x: 0, y: 0, width: 100, height: 100), initialLocation: .zero)
        let scroll = InputInjection.motion(.init(scrollY: 5))
        let events = try builder.prepare([.semantic(.trackpad(.scrollPhase(.began))), scroll, scroll,
                                          .semantic(.trackpad(.scrollPhase(.ended))),
                                          .semantic(.trackpad(.scrollPhase(.momentumBegan))), scroll,
                                          .semantic(.trackpad(.scrollPhase(.momentumEnded))), scroll]).map(\.event)
        #expect(events.map { $0.getIntegerValueField(.scrollWheelEventScrollPhase) } == [1, 2, 4, 0, 0, 0])
        #expect(events.map { $0.getIntegerValueField(.scrollWheelEventMomentumPhase) } == [0, 0, 0, 1, 3, 0])
    }

    @Test func receiverPerformsGesturesWithoutTouchingHeldKeys() throws {
        let builder = try MacInputEventBuilder(bounds: CGRect(x: 0, y: 0, width: 100, height: 100), initialLocation: .zero)
        let ctrl = InputControl.key(page: 7, usage: 224)
        _ = try builder.prepare([.semantic(.press(ctrl))])
        let swipe = try builder.prepare([.semantic(.trackpad(.swipe(.left)))])
        // Control is already held: only Right Arrow goes down and up, still with Control.
        #expect(swipe.map { $0.event.getIntegerValueField(.keyboardEventKeycode) } == [124, 124])
        #expect(swipe.allSatisfy { $0.event.flags.contains(.maskControl) && $0.mutation == nil })
        let dock = try builder.prepare([.semantic(.trackpad(.swipe(.up)))])
        #expect(dock.count == 1 && dock[0].mutation == .trackpad(.swipe(.up)))
        let pinch = try builder.prepare([.semantic(.trackpad(.magnify(.began, 0.3)))])
        // The pinch field is stored as a 32-bit float, like real gesture events.
        #expect(pinch.count == 1 && pinch[0].event.getDoubleValueField(MacGestureEvent.pinchValue) == Double(Float(0.3)))
        #expect(pinch.first?.event.getIntegerValueField(MacGestureField.hidType) == MacGestureEvent.zoom)
        #expect(try builder.prepare([.semantic(.trackpad(.swipeFromRightEdge))]).isEmpty)
    }
}
