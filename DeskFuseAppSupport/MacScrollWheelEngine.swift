import AppKit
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

    private let clock = MacWheelClock()
    private var target: (pid: pid_t, bundle: String?)?
    private var wheelSource: (pid: pid_t, logitech: Bool, remote: Bool)?

    public init() {}

    public func configure(reverse: Bool, smooth: Bool) {
        MacScrollReversal.isEnabled = reverse
        MacWheelGlide.isEnabled = smooth
        if !smooth { clock.disable() }
        retry?.cancel()
        retry = nil
        guard reverse || smooth else { return teardown() }
        guard !install() else { return }
        // The tap needs Accessibility; keep trying until it is granted.
        retry = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2))
                guard !Task.isCancelled, self?.install() == false else { return }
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
        let sourcePID = event.getIntegerValueField(.eventSourceUnixProcessID)
        guard !MacSyntheticInput.isSynthetic(
            userData: event.getIntegerValueField(.eventSourceUserData),
            sourcePID: sourcePID
        ) else { return true }
        if type == .leftMouseDown { stopGlide(); return true }
        if type == .flagsChanged {
            clock.session.shift(event.flags.contains(.maskShift))
            return true
        }
        guard type == .scrollWheel else { return true }
        let smooth = MacWheelGlide.isEnabled
        if smooth { identifySource(pid_t(truncatingIfNeeded: sourcePID)) }
        guard MacScrollReversal.isMouseWheel(event) || (smooth && wheelSource?.logitech == true) else { return true }
        if smooth, wheelSource?.remote == true, event.getIntegerValueField(.scrollWheelEventIsContinuous) == 1 {
            return true
        }
        if MacScrollReversal.isEnabled { MacScrollReversal.reverse(event) }
        let pid = pid_t(truncatingIfNeeded: event.getIntegerValueField(.eventTargetUnixProcessID))
        guard smooth, pid > 1, !event.flags.contains(.maskCommand) else { return true }
        if target?.pid != pid {
            target = (pid, NSRunningApplication(processIdentifier: pid)?.bundleIdentifier)
        }
        if #unavailable(macOS 26.0), target?.bundle == "com.apple.dock" { return true }
        return !clock.add(event, pid: pid, chrome: target?.bundle == "com.google.Chrome")
    }

    // Logi Options may attach trackpad phases to a wheel. Conversely, remote
    // controllers may already deliver continuous, smoothed scroll events.
    private func identifySource(_ pid: pid_t) {
        guard wheelSource?.pid != pid else { return }
        let app = pid > 0 ? NSRunningApplication(processIdentifier: pid) : nil
        let bundle = app?.bundleIdentifier ?? ""
        let path = app?.executableURL?.path ?? ""
        let remote = ["screensharingd", "ScreensharingAgent", "ARDAgent"].contains { path.contains($0) }
            || ["com.teamviewer.TeamViewer", "com.teamviewer.TeamViewerHost", "com.anydesk.anydesk",
                "com.parsec.www", "com.rustdesk.RustDesk", "com.microsoft.rdc.macos",
                "com.realvnc.vncviewer", "com.tigervnc.vncviewer", "com.netease.uuremote"].contains(bundle)
        wheelSource = (pid, bundle == "com.logitech.manager.daemon", remote)
    }

    package func stopGlide() {
        clock.stop()
    }

    @discardableResult
    private func install() -> Bool {
        defer { if tap != nil, MacWheelGlide.isEnabled { clock.enable() } }
        if let tap, CFMachPortIsValid(tap) {
            CGEvent.tapEnable(tap: tap, enable: true)
            return true
        }
        teardown()
        guard let tap = CGEvent.tapCreate(
            tap: .cgAnnotatedSessionEventTap, place: .tailAppendEventTap, options: .defaultTap,
            eventsOfInterest: (CGEventMask(1) << CGEventType.scrollWheel.rawValue)
                | (CGEventMask(1) << CGEventType.leftMouseDown.rawValue)
                | (CGEventMask(1) << CGEventType.flagsChanged.rawValue),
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
        clock.disable()
        target = nil
        wheelSource = nil
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
        if let tap { CFMachPortInvalidate(tap) }
        tap = nil
        source = nil
    }
}
