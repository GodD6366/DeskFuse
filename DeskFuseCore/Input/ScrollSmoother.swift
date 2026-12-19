import Foundation

/// Distance interpolation, before the wheel's per-frame peak filter.
/// Mos settings: step 20, speed 3, duration 3.9 on a 5.2 scale.
public struct ScrollSmoother: Sendable {
    static let step = 20.0
    static let speed = 3.0
    static let deadZone = 1.0
    // 1 - sqrt(3.9 / 5.2), rounded to three decimal places.
    static let transition = 0.134
    private(set) var remaining = (y: 0.0, x: 0.0)

    public init() {}

    public var isIdle: Bool {
        max(abs(remaining.y), abs(remaining.x)) <= Self.deadZone
    }

    public mutating func add(y: Double, x: Double) {
        remaining.y = Self.accumulate(y, over: remaining.y)
        remaining.x = Self.accumulate(x, over: remaining.x)
    }

    private static func accumulate(_ tick: Double, over rest: Double) -> Double {
        guard tick != 0 else { return 0 }
        let distance = max(abs(tick), step) * speed
        return (tick * rest > 0 ? rest : 0) + (tick < 0 ? -distance : distance)
    }

    public mutating func frame(elapsed: Double) -> (y: Double, x: Double)? {
        guard !isIdle else {
            self = Self()
            return nil
        }
        return interpolate(frameScale: max(0, elapsed) * 60)
    }

    /// During momentum shutdown the peak filter still needs the sub-point tail.
    mutating func interpolate(frameScale: Double) -> (y: Double, x: Double) {
        let fraction = 1 - pow(1 - Self.transition, frameScale)
        let delta = (remaining.y * fraction, remaining.x * fraction)
        remaining.y -= delta.0
        remaining.x -= delta.1
        return delta
    }
}
