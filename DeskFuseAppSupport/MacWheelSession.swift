import CoreGraphics
import DeskFuseCore
import Foundation
import QuartzCore

/// The tap adds detents for one destination. The serial delivery queue
/// advances the curve and owns the mutable event copy.
final class MacWheelSession: Sendable {
    typealias Post = @Sendable (CGEvent, pid_t) -> Void

    private final class Template: @unchecked Sendable {
        let event: CGEvent
        init(_ copy: CGEvent) { event = copy }
    }

    private struct State {
        var glide = MacWheelGlide()
        var template: Template?
        var lastRefresh: TimeInterval?
        var timer: DispatchSourceTimer?
    }

    let pid: pid_t
    let display: CGDirectDisplayID
    private let state = Mutex(State())
    private let queue: DispatchQueue
    private let post: Post
    private let period: TimeInterval

    init(pid: pid_t, display: CGDirectDisplayID, queue: DispatchQueue,
         post: @escaping Post = { $0.postToPid($1) }) {
        self.pid = pid
        self.display = display
        self.queue = queue
        self.post = post
        period = Self.samplePeriod(displayHz: CGDisplayCopyDisplayMode(display)?.refreshRate ?? 0)
    }

    func add(_ event: CGEvent, now: TimeInterval) -> Bool {
        guard let copy = event.copy() else { return false }
        return state.withLock { state in
            guard state.glide.add(event, reversed: false, now: now) else { return false }
            if state.template == nil { state.lastRefresh = now }
            state.template = Template(copy)
            return true
        }
    }

    // A single large packet near the browser's frame boundary can miss
    // one paint and double the next. Split the same distance into two
    // samples per refresh. Unknown/variable displays share the 120 Hz base.
    static func samplePeriod(displayHz: Double) -> TimeInterval {
        guard displayHz.isFinite, displayHz > 0 else { return 1.0 / 120 }
        return 1 / min(240, max(120, 2 * displayHz))
    }

    func startIfNeeded() {
        state.withLock { state in
            guard state.timer == nil, state.glide.isActive else { return }
            // Keep the timer and posting on one queue. A blocked queue
            // coalesces timer fires instead of accumulating stale frames.
            let timer = DispatchSource.makeTimerSource(flags: .strict, queue: queue)
            timer.schedule(deadline: .now(), repeating: period, leeway: .microseconds(100))
            timer.setEventHandler { @Sendable [weak self, period] in
                self?.refresh(at: CACurrentMediaTime(), period: period)
            }
            state.timer = timer
            timer.resume()
        }
    }

    func cancel() {
        state.withLock { state in
            state.timer?.cancel()
            state = State()
        }
    }

    var isActive: Bool { state.withLock { $0.glide.isActive } }

    func stalled(at now: TimeInterval) -> Bool {
        state.withLock { now - ($0.lastRefresh ?? now) > 0.1 }
    }

    func refresh(at now: TimeInterval, period: TimeInterval? = nil) {
        state.withLock { state in
            guard let template = state.template, state.glide.isActive else { return }
            state.lastRefresh = now
            let delta = state.glide.frame(now: now, refreshPeriod: period)
            if !state.glide.isActive {
                state.timer?.cancel()
                state.timer = nil
            }
            guard let delta else { return }
            queue.async { [weak self] in
                guard let self, self.state.withLock({ $0.template != nil }),
                      CACurrentMediaTime() - now < 0.1 else { return }
                let frame = template.event
                MacWheelGlide.write(delta, to: frame)
                frame.setIntegerValueField(.eventSourceUserData, value: MacSyntheticInput.marker)
                frame.timestamp = DispatchTime.now().uptimeNanoseconds
                self.post(frame, self.pid)
            }
        }
    }
}
