import CoreVideo
import DeskFuseCore
import Foundation
import QuartzCore

/// A session has one destination. The tap owns input, Core Video advances
/// the curve, and only the serial delivery queue ever mutates the event copy.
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
    }

    let pid: pid_t
    let display: CGDirectDisplayID
    private let state = Mutex(State())
    private let queue: DispatchQueue
    private let post: Post

    init(pid: pid_t, display: CGDirectDisplayID, queue: DispatchQueue,
         post: @escaping Post = { $0.postToPid($1) }) {
        self.pid = pid
        self.display = display
        self.queue = queue
        self.post = post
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

    func cancel() {
        state.withLock { $0 = State() }
    }

    var isActive: Bool { state.withLock { $0.glide.isActive } }

    func stalled(at now: TimeInterval) -> Bool {
        state.withLock { now - ($0.lastRefresh ?? now) > 0.1 }
    }

    func refresh(at now: TimeInterval, period: TimeInterval? = nil) {
        state.withLock { state in
            guard let template = state.template, state.glide.isActive else { return }
            state.lastRefresh = now
            guard let delta = state.glide.frame(now: now, refreshPeriod: period) else { return }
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

    // Keep the handler outside MainActor isolation. Core Video calls it on
    // the display thread even when the app's main run loop is busy.
    func startLink() -> CVDisplayLink? {
        var link: CVDisplayLink?
        guard CVDisplayLinkCreateWithCGDisplay(display, &link) == kCVReturnSuccess, let link,
              CVDisplayLinkSetOutputHandler(link, { [weak self] _, _, output, _, _ in
                  let time = output.pointee
                  let period = Double(time.videoRefreshPeriod) / Double(time.videoTimeScale)
                  self?.refresh(at: CACurrentMediaTime(), period: period.isFinite && period > 0 ? period : nil)
                  return kCVReturnSuccess
              }) == kCVReturnSuccess,
              CVDisplayLinkStart(link) == kCVReturnSuccess else { return nil }
        return link
    }
}
