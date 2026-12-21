import AppKit
import CoreVideo
import QuartzCore

/// Display clock for the default Mos 4.4.1 scrolling profile (Caldis/Mos).
/// Start, stop and rebuild on the tap thread, outside the rendering lock.
@MainActor
final class MacWheelClock {
    let session = MacDisplayWheel()
    private var link: CVDisplayLink?
    private var monitor: Task<Void, Never>?
    private var rateCheck: Task<Void, Never>?
    private var screenChange: Task<Void, Never>?
    private var observer: NSObjectProtocol?
    private var lastRebuild = -Double.infinity

    func enable() {
        guard monitor == nil else { return }
        prepare()
        observer = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.displayChanged() }
        }
        monitor = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(5)) } catch { return }
                guard let self else { return }
                if self.link == nil || self.session.stalled(at: CACurrentMediaTime()) {
                    self.rebuild()
                }
            }
        }
    }

    func disable() {
        stop()
        link = nil
        monitor?.cancel()
        monitor = nil
        rateCheck?.cancel()
        screenChange?.cancel()
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        lastRebuild = -.infinity
    }

    func stop() {
        if let link, CVDisplayLinkIsRunning(link) { CVDisplayLinkStop(link) }
        session.stop()
    }

    func add(_ event: CGEvent, pid: pid_t, chrome: Bool) -> Bool {
        guard session.add(event, pid: pid, chrome: chrome, now: CACurrentMediaTime()) else { return false }
        if start() { return true }
        rebuild()
        if let link, CVDisplayLinkIsRunning(link) { return true }
        session.stop()
        return false
    }

    private func start() -> Bool {
        guard let link else { return false }
        return CVDisplayLinkIsRunning(link) || CVDisplayLinkStart(link) == kCVReturnSuccess
    }

    private func displayChanged() {
        screenChange?.cancel()
        screenChange = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(1)) } catch { return }
            self?.rebuild()
        }
    }

    private func rebuild() {
        let now = CACurrentMediaTime()
        guard now - lastRebuild >= 3 else { return }
        lastRebuild = now
        prepare()
    }

    private func prepare(verify: Bool = true) {
        if let link, CVDisplayLinkIsRunning(link) { CVDisplayLinkStop(link) }
        link = session.makeLink { [weak self] in
            // Another detent may have arrived before this main-queue callback.
            guard let self, self.session.finished else { return }
            self.stop()
        }
        if session.active && !start() { session.stop() }
        guard verify else { return }
        rateCheck?.cancel()
        rateCheck = Task { [weak self] in
            for delay in [2, 4, 8] {
                do { try await Task.sleep(for: .seconds(delay)) } catch { return }
                guard let self, let link = self.link, Self.needsRefresh(link) else { return }
                self.prepare(verify: false)
                self.lastRebuild = -.infinity
            }
        }
    }

    // A waking display may advertise a temporary lower refresh rate.
    private static func needsRefresh(_ link: CVDisplayLink) -> Bool {
        let period = CVDisplayLinkGetNominalOutputVideoRefreshPeriod(link)
        var count: UInt32 = 0
        guard period.timeValue > 0, period.timeScale > 0,
              CGGetActiveDisplayList(0, nil, &count) == .success, count > 0 else { return false }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetActiveDisplayList(count, &ids, &count) == .success else { return false }
        let hz = Double(period.timeScale) / Double(period.timeValue)
        return ids.prefix(Int(count)).contains { hz < (CGDisplayCopyDisplayMode($0)?.refreshRate ?? 0) * 0.7 }
    }
}
