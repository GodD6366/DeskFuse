import CoreGraphics
import Darwin

/// Dock overlays have no key event that works regardless of the user's
/// shortcut settings. CoreDock notifications are what Hammerspoon's hs.spaces
/// uses for the same actions.
enum MacDockAction {
    private typealias SendFn = @convention(c) (CFString, UnsafeMutableRawPointer?) -> Void
    private static let send: SendFn? = {
        guard let handle = dlopen("/System/Library/Frameworks/ApplicationServices.framework/ApplicationServices", RTLD_LAZY),
              let symbol = dlsym(handle, "CoreDockSendNotification") else { return nil }
        return unsafeBitCast(symbol, to: SendFn.self)
    }()

    static func notification(for gesture: TrackpadEvent) -> String? {
        switch gesture {
        case .swipe(.up): "com.apple.expose.awake"
        case .swipe(.down): "com.apple.expose.front.awake"
        case .spread: "com.apple.showdesktop.awake"
        case .pinch: "com.apple.launchpad.toggle"
        default: nil
        }
    }

    static func post(_ name: String) throws {
        guard let send else { throw MacInputError.eventCreation }
        send(name as CFString, nil)
    }
}

/// Synthetic kCGSEventGesture (29) events, the shape apps read pinch and smart
/// zoom from. Field numbers as in MacGestureField / AXElements CGEventAdditions.h.
enum MacGestureEvent {
    static let pinchValue = CGEventField(rawValue: 113)!
    static let zoom: Int64 = 8         // kIOHIDEventTypeZoom
    static let zoomToggle: Int64 = 22  // kIOHIDEventTypeZoomToggle

    static func make(source: CGEventSource, hidType: Int64, phase: TrackpadEvent.Phase? = nil, value: Double = 0) -> CGEvent? {
        guard let event = CGEvent(source: source), let gesture = CGEventType(rawValue: UInt32(MacGestureField.gestureEvent)) else { return nil }
        event.type = gesture
        event.setIntegerValueField(MacGestureField.cgsType, value: MacGestureField.gestureEvent)
        event.setIntegerValueField(MacGestureField.hidType, value: hidType)
        if let phase {
            event.setIntegerValueField(MacGestureField.phase, value: phase == .began ? 1 : phase == .changed ? 2 : 4)
            event.setDoubleValueField(pinchValue, value: value)
        }
        return event
    }
}
