import Foundation

/// Turns stepped mouse-wheel ticks into an eased stream of pixel deltas (the Mos curve, with the
/// owner's tuned step 20 / speed 3 / duration 3.9).
public struct ScrollSmoother: Sendable {
    /// Each tick scrolls at least this many points before `speed` amplifies it.
    static let step = 20.0
    static let speed = 3.0
    /// Share of the remaining distance covered per 1/60 s (Mos duration 3.9 → 1 − √(3.9 / 5.2)).
    static let fractionPer60Hz = 0.134
    static let deadZone = 1.0

    private var target = (y: 0.0, x: 0.0)
    private var current = (y: 0.0, x: 0.0)

    public init() {}

    public var isIdle: Bool {
        abs(target.y - current.y) <= Self.deadZone && abs(target.x - current.x) <= Self.deadZone
    }

    /// Adds one wheel tick in points. Reversing direction drops the unscrolled remainder so the
    /// page turns around immediately instead of finishing the old glide first.
    public mutating func add(y: Double, x: Double) {
        Self.accumulate(Self.amplified(y), into: &target.y, current: &current.y)
        Self.accumulate(Self.amplified(x), into: &target.x, current: &current.x)
    }

    /// The delta to post for a frame `elapsed` seconds after the previous one; `nil` once settled.
    public mutating func frame(elapsed: Double) -> (y: Double, x: Double)? {
        guard !isIdle else {
            self = ScrollSmoother()
            return nil
        }
        let fraction = 1 - pow(1 - Self.fractionPer60Hz, max(0, elapsed) * 60)
        let delta = (y: (target.y - current.y) * fraction, x: (target.x - current.x) * fraction)
        current = (current.y + delta.y, current.x + delta.x)
        return delta
    }

    private static func amplified(_ value: Double) -> Double {
        guard value != 0 else { return 0 }
        return (abs(value) < step ? (value < 0 ? -step : step) : value) * speed
    }

    private static func accumulate(_ value: Double, into target: inout Double, current: inout Double) {
        guard value != 0 else { return }
        let remaining = target - current
        if remaining * value < 0 {
            target = value
            current = 0
        } else {
            target += value
        }
    }
}
