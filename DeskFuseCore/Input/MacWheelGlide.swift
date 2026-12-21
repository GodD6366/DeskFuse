import CoreGraphics
import Foundation

/// Distance-preserving glide for cross-screen input.
/// The display-driven local wheel shares the preference and raw axis decoding.
package struct MacWheelGlide: Sendable {
    private static let enabled = Mutex(false)
    package static var isEnabled: Bool {
        get { enabled.withLock { $0 } }
        set { enabled.withLock { $0 = newValue } }
    }

    enum Phase: Equatable {
        case idle, tracking, momentum, settling(until: TimeInterval)

        var isSettling: Bool {
            if case .settling = self { return true }
            return false
        }
    }

    /// Store the distance waiting in the low-pass filter instead of a velocity
    /// sampled at a particular Hz. At constant cadence this is equivalent to
    /// output[n+1] = 0.77 * output[n] + 0.23 * interpolated[n].
    private struct Axis {
        var pending = 0.0
        var remainder = 0.0

        mutating func prepare(for tick: Double) {
            if tick == 0 || tick * (pending + remainder) < 0 { self = Self() }
        }

        mutating func emit(input: Double, fraction: Double, finishing: Bool, interval: Double) -> Double {
            let released: Double
            if finishing {
                // Do not leave isolated one-point jumps separated by long gaps.
                // Finish the queued distance at one point per reference frame.
                released = abs(pending) > ScrollSmoother.deadZone ? copysign(min(interval, 1), pending) : 0
            } else {
                released = pending * fraction
            }
            pending += input - released
            remainder += released
            let points = remainder.rounded(.towardZero)
            remainder -= points
            return points
        }
    }

    private var smoother = ScrollSmoother()
    private var vertical = Axis()
    private var horizontal = Axis()
    private var lastTick = 0.0
    private var lastFrame = 0.0
    private(set) var phase = Phase.idle
    package var isActive: Bool { phase != .idle }

    package init() {}

    package static func displacement(_ event: CGEvent) -> SIMD2<Double>? {
        func points(_ point: CGEventField, _ fixed: CGEventField, _ line: CGEventField) -> Double {
            let value = event.getDoubleValueField(point)
            if value != 0 { return value }
            let lines = event.getDoubleValueField(fixed)
            return lines != 0 ? lines : Double(event.getIntegerValueField(line))
        }
        let y = points(.scrollWheelEventPointDeltaAxis1, .scrollWheelEventFixedPtDeltaAxis1, .scrollWheelEventDeltaAxis1)
        let x = points(.scrollWheelEventPointDeltaAxis2, .scrollWheelEventFixedPtDeltaAxis2, .scrollWheelEventDeltaAxis2)
        guard x.isFinite, y.isFinite, x != 0 || y != 0 else { return nil }
        return SIMD2(x, y)
    }

    package mutating func add(_ event: CGEvent, reversed: Bool, now: TimeInterval) -> Bool {
        guard MacScrollReversal.isMouseWheel(event), let tick = Self.displacement(event) else { return false }
        let x = reversed ? -tick.x : tick.x
        let y = reversed ? -tick.y : tick.y
        if !isActive || now - lastTick >= 0.45 {
            self = Self()
            lastFrame = now
        } else if phase != .tracking {
            vertical.remainder = 0
            horizontal.remainder = 0
        }
        lastTick = now
        phase = .tracking
        vertical.prepare(for: y)
        horizontal.prepare(for: x)
        smoother.add(y: y, x: x)
        return true
    }

    package mutating func frame(now: TimeInterval, refreshPeriod: TimeInterval? = nil) -> MotionTotals? {
        guard isActive, now > lastFrame else { return nil }
        // Subdivide missed refreshes to keep both stages in order. Never catch
        // up more than two reference frames in one Quartz event.
        // Core Video callbacks can arrive unevenly even when the display's
        // video clock advances by exactly one period on every frame.
        let scale = min((refreshPeriod ?? (now - lastFrame)) * 60, 2)
        lastFrame = now
        let count = scale > 1.5 ? 2 : 1
        let interval = scale / Double(count)
        let fraction = 1 - pow(0.77, interval)
        // The gesture state is internal. A mouse wheel must not open a native
        // trackpad swipe in the browser or on a remote receiver.
        if phase == .tracking && now - lastTick > 0.18 { phase = .momentum }
        var delta = MotionTotals.zero
        for _ in 0..<count {
            // Mos gates the decaying output at one point per 60 Hz frame.
            // Preserve the remaining distance for DeskFuse's local/remote
            // point totals, without dragging the exponential tail out.
            let peak = max(abs(vertical.pending), abs(horizontal.pending)) * fraction
            let rest = smoother.remaining
            let residual = max(abs(rest.y), abs(rest.x))
            if phase == .momentum, peak <= ScrollSmoother.deadZone * interval,
               residual * ScrollSmoother.transition < ScrollSmoother.deadZone {
                vertical.pending += rest.y
                horizontal.pending += rest.x
                smoother = ScrollSmoother()
                phase = .settling(until: now + 0.13)
            }
            let input = smoother.interpolate(frameScale: interval)
            let finishing = phase.isSettling
            delta.scrollY += vertical.emit(input: input.y, fraction: fraction, finishing: finishing, interval: interval)
            delta.scrollX += horizontal.emit(input: input.x, fraction: fraction, finishing: finishing, interval: interval)
        }
        if case let .settling(until) = phase, now >= until,
           max(abs(vertical.pending), abs(horizontal.pending)) <= ScrollSmoother.deadZone {
            self = Self()
        }
        return delta == .zero ? nil : delta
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
