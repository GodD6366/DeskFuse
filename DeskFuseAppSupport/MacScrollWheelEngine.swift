import CoreGraphics
import DeskFuseCore
import Foundation

/// This Mac's own mouse-wheel handling (reverse and smooth), replacing tools such as Mos.
/// Events DeskFuse injected for a remote controller are skipped: the controller already
/// applied its own preference.
@MainActor
public final class MacScrollWheelEngine {
    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    private var retry: Task<Void, Never>?

    private var smoother = MacWheelGlide()
    private var template: CGEvent?
    private var targetPID: pid_t = 0
    private var timer: DispatchSourceTimer?

    public init() {}

    public func configure(reverse: Bool, smooth: Bool) {
        MacScrollReversal.isEnabled = reverse
        MacWheelGlide.isEnabled = smooth
        if !smooth { stopGlide() }
        retry?.cancel()
        retry = nil
        guard reverse || smooth else { return teardown() }
        guard !install() else { return }
        // The tap needs Accessibility; keep trying until it is granted.
        retry = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2))
                if self?.install() != false { return }
            }
        }
    }

    /// Returns whether the event continues down the tap chain.
    private func receive(_ type: CGEventType, _ event: CGEvent) -> Bool {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            install()
            return true
        }
        guard type == .scrollWheel,
              !MacSyntheticInput.isSynthetic(
                  userData: event.getIntegerValueField(.eventSourceUserData),
                  sourcePID: event.getIntegerValueField(.eventSourceUnixProcessID))
        else { return true }
        guard MacScrollReversal.isMouseWheel(
                  scrollPhase: event.getIntegerValueField(.scrollWheelEventScrollPhase),
                  momentumPhase: event.getIntegerValueField(.scrollWheelEventMomentumPhase))
        else { stopGlide(); return true }
        if MacScrollReversal.isEnabled { MacScrollReversal.reverse(event) }
        // The annotated session tap knows the receiving app; without one, deliver the step unsmoothed.
        let pid = pid_t(truncatingIfNeeded: event.getIntegerValueField(.eventTargetUnixProcessID))
        if targetPID != pid { stopGlide() }
        guard MacWheelGlide.isEnabled, pid > 1, let copy = event.copy() else { return true }
        guard smoother.add(event, reversed: false, now: ProcessInfo.processInfo.systemUptime) else { return true }
        template = copy
        targetPID = pid
        startGlide()
        return false
    }

    private func startGlide() {
        guard timer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + .milliseconds(8), repeating: .milliseconds(8), leeway: .milliseconds(1))
        timer.setEventHandler { [weak self] in
            MainActor.assumeIsolated { self?.postFrame() }
        }
        self.timer = timer
        timer.resume()
    }

    private func postFrame() {
        guard let delta = smoother.frame(now: ProcessInfo.processInfo.systemUptime) else {
            if !smoother.isActive { stopGlide() }
            return
        }
        guard let frame = template?.copy() else { return stopGlide() }
        MacWheelGlide.write(delta, to: frame)
        frame.setIntegerValueField(.eventSourceUserData, value: MacSyntheticInput.marker)
        frame.timestamp = CGEventTimestamp(DispatchTime.now().uptimeNanoseconds)
        frame.postToPid(targetPID)
    }

    package func stopGlide() {
        timer?.cancel()
        timer = nil
        template = nil
        smoother = MacWheelGlide()
    }

    @discardableResult
    private func install() -> Bool {
        if let tap, CFMachPortIsValid(tap) {
            CGEvent.tapEnable(tap: tap, enable: true)
            return true
        }
        teardown()
        guard let tap = CGEvent.tapCreate(
            tap: .cgAnnotatedSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
            eventsOfInterest: CGEventMask(1) << CGEventType.scrollWheel.rawValue,
            callback: { _, type, event, info in
                guard let info else { return Unmanaged.passUnretained(event) }
                nonisolated(unsafe) let callbackEvent = event
                let pass = MainActor.assumeIsolated {
                    Unmanaged<MacScrollWheelEngine>.fromOpaque(info).takeUnretainedValue().receive(type, callbackEvent)
                }
                return pass ? Unmanaged.passUnretained(event) : nil
            },
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        ), let source = CFMachPortCreateRunLoopSource(nil, tap, 0) else { return false }
        self.tap = tap
        self.source = source
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        return true
    }

    private func teardown() {
        stopGlide()
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
        if let tap { CFMachPortInvalidate(tap) }
        tap = nil
        source = nil
    }
}
