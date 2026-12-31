import Foundation
import IOKit
import IOKit.hid
import IOKit.hidsystem

/// Observes only the Escape HID element. CGEvent injection and keyboard repeats cannot start a hold.
@MainActor
final class GroupPauseKey {
    private var manager: IOHIDManager?
    private var hold: Task<Void, Never>?
    private var trigger: (@MainActor () -> Void)?

    func start(trigger: @escaping @MainActor () -> Void) {
        guard manager == nil, IOHIDCheckAccess(kIOHIDRequestTypeListenEvent) == kIOHIDAccessTypeGranted else { return }
        self.trigger = trigger
        let manager = IOHIDManagerCreate(kCFAllocatorDefault, 0)
        let keyboard = [kIOHIDDeviceUsagePageKey: 1, kIOHIDDeviceUsageKey: 6]
        let escape = [kIOHIDElementUsagePageKey: 7, kIOHIDElementUsageKey: 0x29]
        IOHIDManagerSetDeviceMatching(manager, keyboard as CFDictionary)
        IOHIDManagerSetInputValueMatching(manager, escape as CFDictionary)
        let pointer = Unmanaged.passUnretained(self).toOpaque()
        IOHIDManagerRegisterInputValueCallback(manager, { context, result, _, value in
            guard let context, result == kIOReturnSuccess else { return }
            let element = IOHIDValueGetElement(value)
            guard IOHIDElementGetUsagePage(element) == 7, IOHIDElementGetUsage(element) == 0x29 else { return }
            let observer = Unmanaged<GroupPauseKey>.fromOpaque(context).takeUnretainedValue()
            let pressed = IOHIDValueGetIntegerValue(value) != 0
            MainActor.assumeIsolated { observer.changed(pressed) }
        }, pointer)
        IOHIDManagerRegisterDeviceRemovalCallback(manager, { context, _, _, _ in
            guard let context else { return }
            let observer = Unmanaged<GroupPauseKey>.fromOpaque(context).takeUnretainedValue()
            MainActor.assumeIsolated { observer.changed(false) }
        }, pointer)
        IOHIDManagerScheduleWithRunLoop(manager, CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue)
        self.manager = manager
        if IOHIDManagerOpen(manager, 0) != kIOReturnSuccess { stop() }
    }

    private func changed(_ pressed: Bool) {
        guard pressed else { hold?.cancel(); hold = nil; return }
        guard hold == nil, manager != nil else { return }
        hold = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(5)) } catch { return }
            guard !Task.isCancelled else { return }
            self?.trigger?()
        }
    }

    func stop() {
        changed(false)
        trigger = nil
        guard let manager else { return }
        IOHIDManagerUnscheduleFromRunLoop(manager, CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue)
        IOHIDManagerClose(manager, 0)
        self.manager = nil
    }
}
