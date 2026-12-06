import CoreGraphics
import DeskFuseCore
import Foundation

/// Reverses this Mac's own mouse-wheel events in place. Events DeskFuse injected for a remote
/// controller are skipped: the controller already applied its own preference.
@MainActor
public final class MacScrollReverser {
    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    private var retry: Task<Void, Never>?

    public init() {}

    public func setEnabled(_ enabled: Bool) {
        MacScrollReversal.isEnabled = enabled
        retry?.cancel()
        retry = nil
        guard enabled else { return teardown() }
        guard !install() else { return }
        // The tap needs Accessibility; keep trying until it is granted.
        retry = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2))
                if self?.install() != false { return }
            }
        }
    }

    @discardableResult
    private func install() -> Bool {
        if let tap, CFMachPortIsValid(tap) {
            CGEvent.tapEnable(tap: tap, enable: true)
            return true
        }
        teardown()
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
            eventsOfInterest: CGEventMask(1) << CGEventType.scrollWheel.rawValue,
            callback: { _, type, event, info in
                if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                    if let info {
                        MainActor.assumeIsolated {
                            Unmanaged<MacScrollReverser>.fromOpaque(info).takeUnretainedValue().install()
                        }
                    }
                    return Unmanaged.passUnretained(event)
                }
                if type == .scrollWheel,
                   !MacSyntheticInput.isSynthetic(
                       userData: event.getIntegerValueField(.eventSourceUserData),
                       sourcePID: event.getIntegerValueField(.eventSourceUnixProcessID)),
                   MacScrollReversal.reverses(event) {
                    MacScrollReversal.reverse(event)
                }
                return Unmanaged.passUnretained(event)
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
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
        if let tap { CFMachPortInvalidate(tap) }
        tap = nil
        source = nil
    }
}
