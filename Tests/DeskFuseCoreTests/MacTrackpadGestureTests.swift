import CoreGraphics
import Testing
@testable import DeskFuseCore

@Suite("Trackpad system gestures replayed on the peer")
struct MacTrackpadGestureTests {
    private func swipe(_ motion: MacTrackpadGestureTracker.Motion, from start: CGPoint, to end: CGPoint) -> MacTrackpadGesture? {
        var tracker = MacTrackpadGestureTracker()
        _ = tracker.dockSwipe(phase: .began, motion: motion)
        tracker.touches(centroid: start)
        _ = tracker.dockSwipe(phase: .changed, motion: motion)
        tracker.touches(centroid: end)
        return tracker.dockSwipe(phase: .ended, motion: motion)
    }

    @Test func fingerTravelPicksTheGesture() {
        #expect(swipe(.horizontal, from: .init(x: 0.6, y: 0.5), to: .init(x: 0.3, y: 0.5)) == .spaceRight)
        #expect(swipe(.horizontal, from: .init(x: 0.3, y: 0.5), to: .init(x: 0.6, y: 0.5)) == .spaceLeft)
        #expect(swipe(.vertical, from: .init(x: 0.5, y: 0.3), to: .init(x: 0.5, y: 0.7)) == .missionControl)
        #expect(swipe(.vertical, from: .init(x: 0.5, y: 0.7), to: .init(x: 0.5, y: 0.3)) == .appExpose)
        #expect(swipe(.horizontal, from: .init(x: 0.5, y: 0.5), to: .init(x: 0.51, y: 0.5)) == nil)
    }

    @Test func cancelledOrTouchlessSwipeDoesNothing() {
        var tracker = MacTrackpadGestureTracker()
        _ = tracker.dockSwipe(phase: .began, motion: .horizontal)
        tracker.touches(centroid: .init(x: 0.8, y: 0.5))
        _ = tracker.dockSwipe(phase: .cancelled, motion: .horizontal)
        let afterCancel = tracker.dockSwipe(phase: .ended, motion: .horizontal)
        _ = tracker.dockSwipe(phase: .began, motion: .horizontal)
        let touchless = tracker.dockSwipe(phase: .ended, motion: .horizontal)
        #expect(afterCancel == nil && touchless == nil)
        #expect(!tracker.isSwiping)
    }

    @Test func pinchEmitsOneZoomPerStep() {
        var tracker = MacTrackpadGestureTracker()
        let small = tracker.magnify(0.1, began: true, ended: false)
        let twoSteps = tracker.magnify(0.45, began: false, ended: false)
        let remainder = tracker.magnify(-0.1, began: false, ended: true)
        let fresh = tracker.magnify(-0.3, began: true, ended: true)
        #expect(small.isEmpty && remainder.isEmpty)
        #expect(twoSteps == [.zoomIn, .zoomIn] && fresh == [.zoomOut])
    }

    @Test(arguments: [true, false])
    func reducerSendsThePeerShortcutAndConsumes(macPeer: Bool) {
        let buffer = MacCaptureBuffer(deadline: 1_000) { }
        var reducer = MacCaptureReducer(forwardsAux: macPeer)
        let consumed = reducer.append(.gesture(.spaceRight), synthetic: false, to: buffer, now: 1)
        #expect(consumed)
        let keys: [UInt16] = macPeer ? [224, 79] : [227, 224, 79]
        let controls = keys.map { InputControl.key(page: 7, usage: $0) }
        let expected = controls.map { CapturedInput.semantic(.press($0)) } + controls.reversed().map { .semantic(.release($0)) }
        #expect(buffer.drain().events == expected)
    }

    @Test func gestureWithoutPeerEquivalentIsStillSwallowed() {
        let buffer = MacCaptureBuffer(deadline: 1_000) { }
        var reducer = MacCaptureReducer(forwardsAux: false)
        let consumed = reducer.append(.gesture(.appExpose), synthetic: false, to: buffer, now: 1)
        #expect(consumed)
        #expect(buffer.drain().events.isEmpty)
    }

    @Test func heldModifierIsNotReleasedByTheChord() {
        let buffer = MacCaptureBuffer(deadline: 1_000) { }
        var reducer = MacCaptureReducer(forwardsAux: true)
        _ = reducer.append(.modifier(virtualKey: 59, down: true), synthetic: false, to: buffer, now: 1)  // left Control
        _ = buffer.drain()
        _ = reducer.append(.gesture(.missionControl), synthetic: false, to: buffer, now: 2)
        let up = InputControl.key(page: 7, usage: 82)
        #expect(buffer.drain().events == [.semantic(.press(up)), .semantic(.release(up))])
    }
}
