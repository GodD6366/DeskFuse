import CoreGraphics
import CoreVideo
import DeskFuseCore
import Foundation
import QuartzCore

/// Local mouse-wheel curve, following the default profile of Mos by Caldis.
/// https://github.com/Caldis/Mos/tree/4.4.1/Mos/ScrollCore
/// Each display callback advances one step, including on high-refresh displays.
struct DisplayWheelCurve {
    typealias Delta = SIMD2<Double>
    private static let fraction: Double = ((1 - sqrt(4.35 / 5.2)) * 1000).rounded() / 1000
    private var position = Delta.zero
    private var destination = Delta.zero
    private var previousTick = Delta.zero
    private var filtered = Delta.zero
    private var lastInput: TimeInterval?
    private var momentum = false
    private var finishAt: TimeInterval?
    private(set) var finished = false
    var shifted = false

    /// A new gesture sends a boundary event. Resuming during inertia also closes
    /// the previous momentum segment. Neither boundary carries movement.
    mutating func add(_ tick: Delta, accelerated: Bool, now: TimeInterval) -> Int {
        let separate = lastInput.map { now - $0 >= 0.45 } ?? true
        let boundaries = momentum ? 2 : (separate ? 1 : 0)
        lastInput = now
        momentum = false
        finishAt = nil
        finished = false
        for axis in 0..<2 {
            let value = tick[axis]
            if value * previousTick[axis] <= 0 {
                destination[axis] = 0
                position[axis] = 0
            }
            if value != 0 {
                let step = max(33.6, abs(value)) * 2.7
                destination[axis] += copysign(accelerated ? step * 5 : step, value)
            }
        }
        previousTick = tick
        return boundaries
    }

    mutating func advance(at now: TimeInterval) -> (trackingEnded: Bool, movement: Delta?) {
        // Emit the previous filter sample. Reversing a detent resets the
        // destination above, but the filter must decelerate through zero.
        var output = filtered
        let step = (destination - position) * Self.fraction
        position += step
        filtered += (step - filtered) * 0.23
        if shifted, output.x == 0 { output = Delta(output.y, 0) }
        let moving = max(abs(output.x), abs(output.y)) > 1
        let remaining = destination - position
        let settled = max(abs(remaining.x), abs(remaining.y)) <= 1
        let trackingEnded = lastInput.map { now - $0 > 0.18 } ?? false
        if trackingEnded {
            lastInput = nil
            momentum = !settled
            if !momentum { finishAt = now + 0.04 }
        }
        if momentum, finishAt == nil, settled {
            finishAt = now + 0.13
        }
        if let finishAt, now >= finishAt, momentum || !moving { finished = true }
        return (trackingEnded, moving ? output : nil)
    }
}

/// The tap supplies immutable snapshots. Core Video advances the curve under
/// the lock and only the delivery queue writes to or posts Quartz events.
final class MacDisplayWheel: Sendable {
    private final class Input: @unchecked Sendable {
        let event: CGEvent
        let pid: pid_t
        let chrome: Bool
        let time: TimeInterval

        init(event: CGEvent, pid: pid_t, chrome: Bool, time: TimeInterval) {
            self.event = event
            self.pid = pid
            self.chrome = chrome
            self.time = time
        }
    }

    private struct State {
        var curve = DisplayWheelCurve()
        var input: Input?
        var lastFrame: TimeInterval = 0
        var generation: UInt64 = 0
    }

    private let state = Mutex(State())
    private let queue = DispatchQueue(label: "DeskFuse.wheel.delivery", qos: .userInteractive)

    func makeLink(idle: @escaping @MainActor @Sendable () -> Void) -> CVDisplayLink? {
        var created: CVDisplayLink?
        guard CVDisplayLinkCreateWithActiveCGDisplays(&created) == kCVReturnSuccess, let link = created,
              CVDisplayLinkSetOutputHandler(link, { [weak self] _, _, _, _, _ in
                  if self?.refresh(at: CACurrentMediaTime()) == true {
                      DispatchQueue.main.async { idle() }
                  }
                  return kCVReturnSuccess
              }) == kCVReturnSuccess else { return nil }
        return link
    }

    var active: Bool { state.withLock { $0.input != nil } }
    var finished: Bool { state.withLock { $0.curve.finished } }

    func stalled(at now: TimeInterval) -> Bool {
        state.withLock { $0.input != nil && now - $0.lastFrame > 2 }
    }

    func shift(_ enabled: Bool) {
        state.withLock { $0.curve.shifted = enabled }
    }

    func add(_ event: CGEvent, pid: pid_t, chrome: Bool, now: TimeInterval) -> Bool {
        guard let tick = MacWheelGlide.displacement(event), let copy = event.copy() else { return false }
        let input = Input(event: copy, pid: pid, chrome: chrome, time: now)
        state.withLock { state in
            if state.input == nil { state.lastFrame = now }
            state.input = input
            state.curve.shifted = event.flags.contains(.maskShift)
            let boundaries = state.curve.add(tick, accelerated: event.flags.contains(.maskAlternate), now: now)
            for _ in 0..<boundaries { enqueue(input, .zero, generation: state.generation) }
        }
        return true
    }

    private func refresh(at now: TimeInterval) -> Bool {
        state.withLock { state in
            guard let input = state.input, !state.curve.finished else { return false }
            state.lastFrame = now
            let frame = state.curve.advance(at: now)
            if frame.trackingEnded { enqueue(input, .zero, generation: state.generation) }
            if let movement = frame.movement { enqueue(input, movement, generation: state.generation) }
            return state.curve.finished
        }
    }

    func stop() {
        state.withLock { state in
            guard let input = state.input else { return }
            state = State(generation: state.generation &+ 1)
            if input.chrome { enqueue(input, .zero, generation: state.generation, end: true) }
        }
    }

    private func enqueue(_ input: Input, _ delta: SIMD2<Double>, generation: UInt64, end: Bool = false) {
        queue.async { [weak self] in
            guard let self, CACurrentMediaTime() - input.time <= 5,
                  let event = input.event.copy() else { return }
            event.setDoubleValueField(.scrollWheelEventPointDeltaAxis1, value: delta.y)
            event.setDoubleValueField(.scrollWheelEventPointDeltaAxis2, value: delta.x)
            event.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
            if end {
                event.setIntegerValueField(.scrollWheelEventScrollPhase, value: 4)
                event.setIntegerValueField(.scrollWheelEventMomentumPhase, value: 0)
            }
            event.setIntegerValueField(.eventSourceUserData, value: MacSyntheticInput.marker)
            guard self.state.withLock({ $0.generation == generation }) else { return }
            event.postToPid(input.pid)
        }
    }
}
