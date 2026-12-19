import Foundation

/// Turns stepped wheel input into continuous pixel motion. Each axis follows its
/// target with critical damping so adding another tick doesn't jump the velocity.
public struct ScrollSmoother: Sendable {
    static let step = 20.0
    static let speed = 3.0
    static let deadZone = 1.0

    private struct Axis: Sendable {
        // At 16/s a step from rest reaches 90% in about 240 ms at any refresh rate.
        static let rate = 16.0
        var remaining = 0.0
        var velocity = 0.0

        mutating func add(_ value: Double) {
            guard value != 0 else { return }
            let distance = max(abs(value), step) * speed * (value < 0 ? -1 : 1)
            if remaining * distance <= 0 {
                // Start promptly (including reversals) even on high-refresh displays.
                remaining = distance
                velocity = distance * Self.rate / 4
            } else {
                remaining += distance
            }
        }

        mutating func advance(seconds: Double, decay: Double) -> Double {
            // Exact critically damped solution for a constant target between ticks.
            let offset = (Self.rate * remaining - velocity) * seconds
            let next = (remaining + offset) * decay
            velocity = (velocity + Self.rate * offset) * decay
            let delta = remaining - next
            remaining = next
            return delta
        }
    }

    private var y = Axis()
    private var x = Axis()

    public init() {}

    public var isIdle: Bool {
        abs(y.remaining) <= Self.deadZone && abs(x.remaining) <= Self.deadZone
    }

    public mutating func add(y: Double, x: Double) {
        self.y.add(y)
        self.x.add(x)
    }

    public mutating func frame(elapsed: Double) -> (y: Double, x: Double)? {
        guard !isIdle else {
            self = ScrollSmoother()
            return nil
        }
        let seconds = max(0, elapsed)
        let decay = exp(-Axis.rate * seconds)
        return (y.advance(seconds: seconds, decay: decay), x.advance(seconds: seconds, decay: decay))
    }
}
