import Foundation
import IOKit
import IOKit.hid
import IOKit.hidsystem

/// Some keyboards expose display brightness directly as HID consumer controls
/// without producing a Quartz system-defined key. Observe just those elements
/// on the capture run loop, without seizing the keyboard or requesting access.
final class MacBrightnessKeys {
    private static let up = UInt16(NX_KEYTYPE_BRIGHTNESS_UP)
    private static let down = UInt16(NX_KEYTYPE_BRIGHTNESS_DOWN)
    private static let controls: [(page: UInt32, usage: UInt32, key: UInt16)] = [
        (0x0C, 0x6F, up), (0x0C, 0x70, down), // Consumer display, not keyboard backlight
        (0xFF01, 0x20, up), (0xFF01, 0x21, down), // Apple vendor keyboard
        (0xFF, 0x04, up), (0xFF, 0x05, down), // Apple top case
    ]

    private var manager: IOHIDManager?
    private let deliver: (UInt16, Bool) -> Void

    init(deliver: @escaping (UInt16, Bool) -> Void) {
        self.deliver = deliver
    }

    func start() {
        guard IOHIDCheckAccess(kIOHIDRequestTypeListenEvent) == kIOHIDAccessTypeGranted else {
            DFLog.info("input", "硬件监听未授权，仅使用系统亮度键事件")
            return
        }
        let manager = IOHIDManagerCreate(kCFAllocatorDefault, 0)
        let devices = [
            [kIOHIDDeviceUsagePageKey: 1, kIOHIDDeviceUsageKey: 6],
            [kIOHIDDeviceUsagePageKey: 0x0C, kIOHIDDeviceUsageKey: 1],
            [kIOHIDDeviceUsagePageKey: 0xFF01, kIOHIDVendorIDKey: 0x05AC],
            [kIOHIDDeviceUsagePageKey: 0xFF, kIOHIDVendorIDKey: 0x05AC],
        ]
        IOHIDManagerSetDeviceMatchingMultiple(manager, devices as CFArray)
        let elements = Self.controls.map { [kIOHIDElementUsagePageKey: $0.page, kIOHIDElementUsageKey: $0.usage] }
        IOHIDManagerSetInputValueMatchingMultiple(manager, elements as CFArray)
        IOHIDManagerRegisterInputValueCallback(manager, { context, result, _, value in
            guard result == kIOReturnSuccess, let context else { return }
            let element = IOHIDValueGetElement(value)
            let page = IOHIDElementGetUsagePage(element), usage = IOHIDElementGetUsage(element)
            guard let control = MacBrightnessKeys.controls.first(where: { $0.page == page && $0.usage == usage }) else { return }
            if page != 0x0C {
                guard let device = IOHIDElementGetDevice(element),
                      let vendor = IOHIDDeviceGetProperty(device, kIOHIDVendorIDKey as CFString) as? NSNumber,
                      vendor.uint32Value == 0x05AC else { return }
            }
            let keys = Unmanaged<MacBrightnessKeys>.fromOpaque(context).takeUnretainedValue()
            let down = IOHIDValueGetIntegerValue(value) != 0
            if down, keys.isDuplicate(control.key, hid: true, now: NativePairingClock.milliseconds) { return }
            keys.deliver(control.key, down)
        }, Unmanaged.passUnretained(self).toOpaque())
        IOHIDManagerScheduleWithRunLoop(manager, CFRunLoopGetCurrent(), CFRunLoopMode.commonModes.rawValue)
        self.manager = manager
        guard IOHIDManagerOpen(manager, 0) == kIOReturnSuccess else {
            stop()
            DFLog.warning("input", "亮度键硬件监听不可用，仅使用系统按键事件")
            return
        }
    }

    func stop() {
        guard let manager else { return }
        IOHIDManagerUnscheduleFromRunLoop(manager, CFRunLoopGetCurrent(), CFRunLoopMode.commonModes.rawValue)
        IOHIDManagerClose(manager, 0)
        self.manager = nil
    }

    // The reducer already coalesces overlapping down edges. For a quick tap
    // one source may deliver both edges before the other delivers its down.
    private var loggedCapture = false
    private var lastPress: [UInt16: (hid: Bool, time: UInt64)] = [:]

    func isDuplicate(_ key: UInt16, hid: Bool, now: UInt64) -> Bool {
        guard key == Self.up || key == Self.down else { return false }
        if let previous = lastPress[key], previous.hid != hid, now < previous.time + 40 {
            lastPress[key] = nil
            return true
        }
        if !loggedCapture {
            loggedCapture = true
            DFLog.info("input", hid ? "跨屏亮度键来自硬件" : "跨屏亮度键来自系统事件")
        }
        lastPress[key] = (hid, now)
        return false
    }
}
