import CoreGraphics
import Foundation

/// Shared by the annotated local tap and the earlier cross-screen capture tap.
/// Each tap owns its glide. Only the preference is shared across threads.
package struct MacWheelGlide: Sendable {
    private static let enabled = Mutex(false)
    package static var isEnabled: Bool {
        get { enabled.withLock { $0 } }
        set { enabled.withLock { $0 = newValue } }
    }

    private var smoother = ScrollSmoother()
    private var remainder = (y: 0.0, x: 0.0)
    private var lastFrame: TimeInterval?
    package var isActive: Bool { lastFrame != nil }

    package init() {}

    package mutating func add(_ event: CGEvent, reversed: Bool, now: TimeInterval) -> Bool {
        guard MacScrollReversal.isMouseWheel(
            scrollPhase: event.getIntegerValueField(.scrollWheelEventScrollPhase),
            momentumPhase: event.getIntegerValueField(.scrollWheelEventMomentumPhase)
        ) else { return false }
        func points(_ point: CGEventField, _ fixed: CGEventField, _ line: CGEventField) -> Double {
            let value = event.getDoubleValueField(point)
            if value != 0 { return value }
            let lines = event.getDoubleValueField(fixed)
            return (lines != 0 ? lines : Double(event.getIntegerValueField(line))) * 10
        }
        let sign = reversed ? -1.0 : 1.0
        let y = sign * points(.scrollWheelEventPointDeltaAxis1, .scrollWheelEventFixedPtDeltaAxis1, .scrollWheelEventDeltaAxis1)
        let x = sign * points(.scrollWheelEventPointDeltaAxis2, .scrollWheelEventFixedPtDeltaAxis2, .scrollWheelEventDeltaAxis2)
        guard x.isFinite, y.isFinite, x != 0 || y != 0 else { return false }
        if remainder.y * y < 0 { remainder.y = 0 }
        if remainder.x * x < 0 { remainder.x = 0 }
        smoother.add(y: y, x: x)
        if lastFrame == nil { lastFrame = now }
        return true
    }

    /// Quartz truncates fractional point fields. Carry them until a whole point
    /// can be delivered. A blank frame during the tail does not end the glide.
    package mutating func frame(now: TimeInterval) -> MotionTotals? {
        guard let previous = lastFrame else { return nil }
        // A late callback must not turn an entire queued glide into one jump.
        // Keep the remaining distance for subsequent frames.
        let elapsed = min(now - previous, 1.0 / 30)
        guard let delta = smoother.frame(elapsed: elapsed) else {
            self = Self()
            return nil
        }
        lastFrame = now
        remainder.x += delta.x
        remainder.y += delta.y
        let x = remainder.x.rounded(.towardZero), y = remainder.y.rounded(.towardZero)
        remainder.x -= x
        remainder.y -= y
        guard x != 0 || y != 0 else { return nil }
        return MotionTotals(scrollX: x, scrollY: y)
    }

    package static func write(_ delta: MotionTotals, to event: CGEvent) {
        // Clear the original detent first. Writing line fields also resets point fields.
        event.setIntegerValueField(.scrollWheelEventDeltaAxis1, value: 0)
        event.setIntegerValueField(.scrollWheelEventDeltaAxis2, value: 0)
        event.setDoubleValueField(.scrollWheelEventPointDeltaAxis1, value: delta.scrollY)
        event.setDoubleValueField(.scrollWheelEventPointDeltaAxis2, value: delta.scrollX)
        event.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1, value: delta.scrollY / 10)
        event.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis2, value: delta.scrollX / 10)
        event.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
    }
}
