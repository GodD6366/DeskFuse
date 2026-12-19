import CoreGraphics
import QuartzCore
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

    private let delivery = DispatchQueue(label: "DeskFuse.wheel.delivery", qos: .userInteractive)
    private var session: MacWheelSession?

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
            stopGlide()
            install()
            return true
        }
        guard !MacSyntheticInput.isSynthetic(
            userData: event.getIntegerValueField(.eventSourceUserData),
            sourcePID: event.getIntegerValueField(.eventSourceUnixProcessID)
        ) else { return true }
        if type == .leftMouseDown { stopGlide(); return true }
        guard type == .scrollWheel else { return true }
        guard MacScrollReversal.isMouseWheel(event) else { stopGlide(); return true }
        if MacScrollReversal.isEnabled { MacScrollReversal.reverse(event) }
        let pid = pid_t(truncatingIfNeeded: event.getIntegerValueField(.eventTargetUnixProcessID))
        guard MacWheelGlide.isEnabled, pid > 1 else { stopGlide(); return true }

        var display = CGMainDisplayID(), count: UInt32 = 0
        CGGetDisplaysWithPoint(event.location, 1, &display, &count)
        if count == 0 { display = CGMainDisplayID() }
        let now = CACurrentMediaTime()
        if session?.pid != pid || session?.display != display || session?.stalled(at: now) == true {
            stopGlide()
            session = MacWheelSession(pid: pid, display: display, queue: delivery)
        }
        guard let session, session.add(event, now: now) else { return true }
        session.startIfNeeded()
        return false
    }

    package func stopGlide() {
        session?.cancel()
        session = nil
    }

    @discardableResult
    private func install() -> Bool {
        if let tap, CFMachPortIsValid(tap) {
            CGEvent.tapEnable(tap: tap, enable: true)
            return true
        }
        teardown()
        guard let tap = CGEvent.tapCreate(
            tap: .cgAnnotatedSessionEventTap, place: .tailAppendEventTap, options: .defaultTap,
            eventsOfInterest: (CGEventMask(1) << CGEventType.scrollWheel.rawValue)
                | (CGEventMask(1) << CGEventType.leftMouseDown.rawValue),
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
