import CoreGraphics
import Darwin
import IOKit.hidsystem

/// Quartz can deliver an auxiliary key without changing the panel backlight.
/// Keep each press on one path through its repeats and matching release.
struct MacDisplayBrightness {
    private var directKeys: Set<InputControl> = []

    mutating func handle(_ action: SemanticInput?, on display: CGDirectDisplayID) -> Bool {
        switch action {
        case let .press(key):
            guard Self.adjust(key, on: display) else { return false }
            directKeys.insert(key)
        case let .keyRepeat(key):
            guard directKeys.contains(key) else { return false }
            _ = Self.adjust(key, on: display)
        case let .release(key):
            return directKeys.remove(key) != nil
        default: return false
        }
        return true
    }

    private static func adjust(_ key: InputControl, on display: CGDirectDisplayID) -> Bool {
        guard case let .key(page, usage) = key, page == InputControl.macAuxPage else { return false }
        let step: Float
        switch usage {
        case UInt16(NX_KEYTYPE_BRIGHTNESS_UP): step = 1.0 / 16
        case UInt16(NX_KEYTYPE_BRIGHTNESS_DOWN): step = -1.0 / 16
        default: return false
        }
        guard let api, CGDisplayIsActive(display) != 0 else { return false }
        var current: Float = 0
        guard api.get(display, &current) == 0, (0...1).contains(current) else { return false }
        let next = min(1, max(0, current + step))
        return current == next || api.set(display, next) == 0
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
}
