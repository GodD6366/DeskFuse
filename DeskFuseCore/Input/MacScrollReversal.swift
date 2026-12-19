import CoreGraphics

/// Mouse-wheel direction preference. It is applied exactly once, on the Mac the physical wheel
/// belongs to: in place by `MacScrollReverser` for local use, or to the captured deltas when the
/// wheel drives another device, which then delivers them unchanged.
public enum MacScrollReversal {
    private static let enabled = Mutex(false)

    public static var isEnabled: Bool {
        get { enabled.withLock { $0 } }
        set { enabled.withLock { $0 = newValue } }
    }

    /// Trackpads and Magic Mouse report gesture phases and keep the system natural-scrolling direction.
    public static func reverses(_ event: CGEvent) -> Bool {
        isEnabled && isMouseWheel(event)
    }

    package static func isMouseWheel(_ event: CGEvent) -> Bool {
        event.getIntegerValueField(.scrollWheelEventScrollCount) == 0 && isMouseWheel(
            scrollPhase: event.getIntegerValueField(.scrollWheelEventScrollPhase),
            momentumPhase: event.getIntegerValueField(.scrollWheelEventMomentumPhase)
        )
    }

    public static func isMouseWheel(scrollPhase: Int64, momentumPhase: Int64) -> Bool {
        scrollPhase == 0 && momentumPhase == 0
    }

    /// Reads every axis before writing: Quartz recomputes the point and fixed-point deltas
    /// whenever the integer delta is set, so they must be written back after it.
    public static func reverse(_ event: CGEvent) {
        let axes: [(CGEventField, CGEventField, CGEventField)] = [
            (.scrollWheelEventDeltaAxis1, .scrollWheelEventPointDeltaAxis1, .scrollWheelEventFixedPtDeltaAxis1),
            (.scrollWheelEventDeltaAxis2, .scrollWheelEventPointDeltaAxis2, .scrollWheelEventFixedPtDeltaAxis2),
        ]
        for (line, point, fixed) in axes {
            let lineValue = event.getIntegerValueField(line)
            let pointValue = event.getDoubleValueField(point)
            let fixedValue = event.getDoubleValueField(fixed)
            event.setIntegerValueField(line, value: -lineValue)
            event.setDoubleValueField(point, value: -pointValue)
            event.setDoubleValueField(fixed, value: -fixedValue)
        }
    }
}
