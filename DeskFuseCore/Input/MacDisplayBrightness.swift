import CoreGraphics
import Darwin
import IOKit.hidsystem

/// Quartz can deliver an auxiliary key without changing the panel backlight.
/// Keep each press on one path through its repeats and matching release.
struct MacDisplayBrightness {
    private var directKeys: Set<InputControl> = []
    private var loggedDelivery = false

    mutating func handle(_ action: SemanticInput?, on display: CGDirectDisplayID) -> Bool {
        switch action {
        case let .press(key):
            guard adjust(key, on: display) else { return false }
            directKeys.insert(key)
        case let .keyRepeat(key):
            guard directKeys.contains(key) else { return false }
            _ = adjust(key, on: display)
        case let .release(key):
            return directKeys.remove(key) != nil
        default: return false
        }
        return true
    }

    private mutating func adjust(_ key: InputControl, on display: CGDirectDisplayID) -> Bool {
        guard case let .key(page, usage) = key, page == InputControl.macAuxPage else { return false }
        let step: Float
        switch usage {
        case UInt16(NX_KEYTYPE_BRIGHTNESS_UP): step = 1.0 / 16
        case UInt16(NX_KEYTYPE_BRIGHTNESS_DOWN): step = -1.0 / 16
        default: return false
        }
        guard CGDisplayIsActive(display) != 0 else {
            DFLog.warning("input", "亮度键目标屏幕未激活")
            return false
        }
        let panel = CGDisplayIsBuiltin(display) != 0 ? Self.coreDisplay : nil
        if !loggedDelivery {
            loggedDelivery = true
            DFLog.info("input", "被控端收到亮度键，内置屏=\(CGDisplayIsBuiltin(display) != 0)")
        }
        var current: Float = 0
        if let api = Self.api, api.get(display, &current) == 0, (0...1).contains(current) {
            let next = min(1, max(0, current + step))
            if current == next { return true }
            if api.set(display, next) == 0 {
                // A successful call can leave the panel unchanged. Never send
                // a second relative key for a possibly delayed write.
                var actual: Float = 0
                if let panel, api.get(display, &actual) == 0, actual == current {
                    panel.set(display, Double(next))
                }
                return true
            }
        } else if let panel {
            current = Float(panel.get(display))
        } else {
            DFLog.warning("input", "无法读取目标屏幕亮度，改用系统亮度键")
            return false
        }
        guard let panel, (0...1).contains(current) else {
            DFLog.warning("input", "无法直接调节目标屏幕亮度，改用系统亮度键")
            return false
        }
        panel.set(display, Double(min(1, max(0, current + step))))
        return true
    }

    // Optional at runtime. If unavailable, keep the existing system key path.
    private typealias Get = @convention(c) (CGDirectDisplayID, UnsafeMutablePointer<Float>) -> Int32
    private typealias SetBrightness = @convention(c) (CGDirectDisplayID, Float) -> Int32
    private static let api: (get: Get, set: SetBrightness)? = {
        guard let handle = dlopen("/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices", RTLD_LAZY),
              let get = dlsym(handle, "DisplayServicesGetBrightness"),
              let set = dlsym(handle, "DisplayServicesSetBrightness") else { return nil }
        return (unsafeBitCast(get, to: Get.self), unsafeBitCast(set, to: SetBrightness.self))
    }()

    // CoreDisplay's user-brightness API takes doubles and has no status return.
    // Only use it for the active built-in target, never a different display.
    private typealias PanelGet = @convention(c) (CGDirectDisplayID) -> Double
    private typealias PanelSet = @convention(c) (CGDirectDisplayID, Double) -> Void
    private static let coreDisplay: (get: PanelGet, set: PanelSet)? = {
        guard let handle = dlopen("/System/Library/Frameworks/CoreDisplay.framework/CoreDisplay", RTLD_LAZY),
              let get = dlsym(handle, "CoreDisplay_Display_GetUserBrightness"),
              let set = dlsym(handle, "CoreDisplay_Display_SetUserBrightness") else { return nil }
        return (unsafeBitCast(get, to: PanelGet.self), unsafeBitCast(set, to: PanelSet.self))
    }()
}
