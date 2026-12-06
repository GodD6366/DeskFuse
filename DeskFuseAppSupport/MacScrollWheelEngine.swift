import CoreGraphics
import DeskFuseCore
import Foundation

/// This Mac's own mouse-wheel handling (reverse and smooth), replacing tools such as Mos.
/// Events DeskFuse injected for a remote controller are skipped: the controller already
/// applied its own preference.
@MainActor
public final class MacScrollWheelEngine {
    private var smooth = false
    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    private var retry: Task<Void, Never>?

    private var smoother = ScrollSmoother()
    private var template: CGEvent?
    private var targetPID: pid_t = 0
    private var timer: DispatchSourceTimer?
    private var lastFrame: CFAbsoluteTime = 0

    public init() {}

    public func configure(reverse: Bool, smooth: Bool) {
        MacScrollReversal.isEnabled = reverse
        self.smooth = smooth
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
                  sourcePID: event.getIntegerValueField(.eventSourceUnixProcessID)),
              MacScrollReversal.isMouseWheel(
                  scrollPhase: event.getIntegerValueField(.scrollWheelEventScrollPhase),
                  momentumPhase: event.getIntegerValueField(.scrollWheelEventMomentumPhase))
        else { return true }
        if MacScrollReversal.isEnabled { MacScrollReversal.reverse(event) }
        // The annotated session tap knows the receiving app; without one, deliver the step unsmoothed.
        let pid = pid_t(truncatingIfNeeded: event.getIntegerValueField(.eventTargetUnixProcessID))
        guard smooth, pid > 1, let copy = event.copy() else { return true }
        smoother.add(y: Self.points(event, axis: 1), x: Self.points(event, axis: 2))
        template = copy
        targetPID = pid
        startGlide()
        return false
    }

    /// Mos's reading order: point delta, then fixed-point lines, then whole lines.
    private static func points(_ event: CGEvent, axis: Int) -> Double {
        let (line, point, fixed): (CGEventField, CGEventField, CGEventField) = axis == 1
            ? (.scrollWheelEventDeltaAxis1, .scrollWheelEventPointDeltaAxis1, .scrollWheelEventFixedPtDeltaAxis1)
            : (.scrollWheelEventDeltaAxis2, .scrollWheelEventPointDeltaAxis2, .scrollWheelEventFixedPtDeltaAxis2)
        let pointValue = event.getDoubleValueField(point)
        if pointValue != 0 { return pointValue }
        let fixedValue = event.getDoubleValueField(fixed)
        if fixedValue != 0 { return fixedValue }
        return Double(event.getIntegerValueField(line))
    }

    private func startGlide() {
        guard timer == nil else { return }
        lastFrame = CFAbsoluteTimeGetCurrent()
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now(), repeating: .milliseconds(8), leeway: .milliseconds(1))
        timer.setEventHandler { [weak self] in
            MainActor.assumeIsolated { self?.postFrame() }
        }
        self.timer = timer
        timer.resume()
    }

    private func postFrame() {
        let now = CFAbsoluteTimeGetCurrent()
        defer { lastFrame = now }
        guard let delta = smoother.frame(elapsed: now - lastFrame),
              let frame = template?.copy() else { return stopGlide() }
        // Same fields Mos writes: a continuous pixel scroll aimed at the app the wheel was over.
        frame.setDoubleValueField(.scrollWheelEventPointDeltaAxis1, value: delta.y)
        frame.setDoubleValueField(.scrollWheelEventPointDeltaAxis2, value: delta.x)
        frame.setDoubleValueField(.scrollWheelEventIsContinuous, value: 1)
        frame.setIntegerValueField(.eventSourceUserData, value: MacSyntheticInput.marker)
        frame.timestamp = CGEventTimestamp(DispatchTime.now().uptimeNanoseconds)
        frame.postToPid(targetPID)
    }

    private func stopGlide() {
        timer?.cancel()
        timer = nil
        template = nil
        smoother = ScrollSmoother()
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
