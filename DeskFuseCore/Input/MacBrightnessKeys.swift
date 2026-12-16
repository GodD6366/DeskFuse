import Carbon.HIToolbox
import CoreGraphics
import Foundation
import IOKit
import IOKit.hid
import IOKit.hidsystem

/// Observe display brightness controls and the two mappable top-row keys on
/// the capture run loop, without seizing the keyboard or requesting access.
final class MacBrightnessKeys {
    private static let up = UInt16(NX_KEYTYPE_BRIGHTNESS_UP)
    private static let down = UInt16(NX_KEYTYPE_BRIGHTNESS_DOWN)
    private static let controls: [(page: UInt32, usage: UInt32, key: UInt16)] = [
        (0x0C, 0x6F, up), (0x0C, 0x70, down), // Consumer display, not keyboard backlight
        (0xFF01, 0x20, up), (0xFF01, 0x21, down), // Apple vendor keyboard
        (0xFF, 0x04, up), (0xFF, 0x05, down), // Apple top case
    ]

    private static let topRow: [UInt32: UInt16] = [UInt32(kHIDUsage_KeyboardF1): down, UInt32(kHIDUsage_KeyboardF2): up]
    private static let pairingWindowMS: UInt64 = 40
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
            + Self.topRow.keys.map { [kIOHIDElementUsagePageKey: 7, kIOHIDElementUsageKey: $0] }
        IOHIDManagerSetInputValueMatchingMultiple(manager, elements as CFArray)
        IOHIDManagerRegisterInputValueCallback(manager, { context, result, _, value in
            guard result == kIOReturnSuccess, let context else { return }
            let element = IOHIDValueGetElement(value)
            let page = IOHIDElementGetUsagePage(element), usage = IOHIDElementGetUsage(element)
            let keys = Unmanaged<MacBrightnessKeys>.fromOpaque(context).takeUnretainedValue()
            let pressed = IOHIDValueGetIntegerValue(value) != 0
            if page == 7, let key = MacBrightnessKeys.topRow[usage] {
                let device = IOHIDElementGetDevice(element)
                if pressed {
                    let fn = CGEventSource.keyState(.hidSystemState, key: CGKeyCode(kVK_Function))
                    let standard = UserDefaults.standard.bool(forKey: "com.apple.keyboard.fnState")
                    guard let map = IORegistryEntrySearchCFProperty(IOHIDDeviceGetService(device), kIOServicePlane,
                              kFnFunctionUsageMapKey as CFString, nil, IOOptionBits(kIORegistryIterateRecursively)) as? String,
                          MacBrightnessKeys.mapsToBrightness(usage, in: map, fn: fn, standard: standard) else { return }
                }
                keys.topRowEdge(key, pressed: pressed, now: NativePairingClock.milliseconds)
                return
            }
            guard let control = MacBrightnessKeys.controls.first(where: { $0.page == page && $0.usage == usage }) else { return }
            if page != 0x0C {
                let device = IOHIDElementGetDevice(element)
                guard let vendor = IOHIDDeviceGetProperty(device, kIOHIDVendorIDKey as CFString) as? NSNumber,
                      vendor.uint32Value == 0x05AC else { return }
            }
            if pressed, keys.isDuplicate(control.key, hid: true, now: NativePairingClock.milliseconds) { return }
            keys.deliver(control.key, pressed)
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
        for timer in pending.values { CFRunLoopTimerInvalidate(timer) }
        pending.removeAll()
        mappedHeld.removeAll()
        guard let manager else { return }
        IOHIDManagerUnscheduleFromRunLoop(manager, CFRunLoopGetCurrent(), CFRunLoopMode.commonModes.rawValue)
        IOHIDManagerClose(manager, 0)
        self.manager = nil
    }

    // Built-in keyboards can report only F1/F2. Their HID event service
    // publishes the Fn mapping as pairs, with either 16- or 32-bit fields.
    static func mapsToBrightness(_ usage: UInt32, in map: String, fn: Bool, standard: Bool) -> Bool {
        guard fn == standard, let key = topRow[usage] else { return false }
        let values = map.split(separator: ",", omittingEmptySubsequences: false).map { field -> UInt64? in
            let hex = field.trimmingCharacters(in: .whitespaces)
            return hex.hasPrefix("0x") ? UInt64(hex.dropFirst(2), radix: 16) : nil
        }
        for i in stride(from: 0, to: values.count - 1, by: 2) {
            guard let source = values[i], let target = values[i + 1] else { continue }
            let shift = source > UInt32.max ? 32 : 16
            if source == (7 << shift) | UInt64(usage) {
                return controls.contains { $0.key == key && target == (UInt64($0.page) << shift) | UInt64($0.usage) }
            }
        }
        return false
    }

    // Give the actual Quartz event (including ordinary F1/F2) priority in
    // either callback order. Only fill a gap when the system sends neither.
    private var pending: [UInt16: CFRunLoopTimer] = [:]
    private var mappedHeld: Set<UInt16> = []
    private var observed: [UInt16: UInt64] = [:]

    func observeFunctionKey(_ code: UInt16, now: UInt64) {
        if code == kVK_F1 { observe(Self.down, now: now) }
        if code == kVK_F2 { observe(Self.up, now: now) }
    }

    private func observe(_ key: UInt16, now: UInt64) {
        if let timer = pending.removeValue(forKey: key) {
            CFRunLoopTimerInvalidate(timer)
            mappedHeld.remove(key)
        } else {
            observed[key] = now
        }
    }

    func topRowEdge(_ key: UInt16, pressed: Bool, now: UInt64) {
        if !pressed {
            if mappedHeld.remove(key) != nil, pending[key] == nil { deliver(key, false) }
            return
        }
        if let time = observed.removeValue(forKey: key), now < time + Self.pairingWindowMS { return }
        guard !mappedHeld.contains(key) else { return }
        if pending[key] != nil { flushTopRow(key) }
        mappedHeld.insert(key)
        let deadline = CFAbsoluteTimeGetCurrent() + Double(Self.pairingWindowMS) / 1000
        let timer = CFRunLoopTimerCreateWithHandler(nil, deadline, 0, 0, 0) { [weak self] _ in
            self?.flushTopRow(key)
        }
        pending[key] = timer
        CFRunLoopAddTimer(CFRunLoopGetCurrent(), timer, .commonModes)
    }

    private func flushTopRow(_ key: UInt16) {
        guard let timer = pending.removeValue(forKey: key) else { return }
        CFRunLoopTimerInvalidate(timer)
        if !loggedCapture {
            loggedCapture = true
            DFLog.info("input", "跨屏亮度键来自键盘功能行映射")
        }
        deliver(key, true)
        if !mappedHeld.contains(key) { deliver(key, false) }
    }

    // The reducer already coalesces overlapping down edges. For a quick tap
    // one source may deliver both edges before the other delivers its down.
    private var loggedCapture = false
    private var lastPress: [UInt16: (hid: Bool, time: UInt64)] = [:]

    func isDuplicate(_ key: UInt16, hid: Bool, now: UInt64) -> Bool {
        guard key == Self.up || key == Self.down else { return false }
        observe(key, now: now)
        if let previous = lastPress[key], previous.hid != hid, now < previous.time + Self.pairingWindowMS {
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
