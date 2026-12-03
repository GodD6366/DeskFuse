import AppKit
import CoreGraphics
import DeskFuseCore
import Foundation

public enum StandardMouseMappingState: Equatable, Sendable {
    case disabled
    case idleNoMappings
    case missingPermissions
    case secureInputBlocked
    case tapUnavailable
    case active
}

@MainActor
public final class StandardMouseMapper {
    private enum Press {
        case suppress
        case replace(UInt8)
    }

    private enum Phase { case down, up, drag }

    private var profile: MouseProfile?
    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    private var held: [UInt8: Press] = [:]
    private var sink: MacCGEventSink?
    private let foregroundBundleID: @MainActor () -> String?
    public private(set) var state: StandardMouseMappingState = .disabled
    public var isActive: Bool { state == .active && profile != nil && (tap.map(CGEvent.tapIsEnabled(tap:)) ?? false) }

    public init(foregroundBundleID: (@MainActor () -> String?)? = nil) {
        self.foregroundBundleID = foregroundBundleID ?? {
            NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        }
    }

    public static func hasStandardMappings(in profile: MouseProfile?) -> Bool {
        guard let profile else { return false }
        if profile.global.contains(where: { StandardMouseControl.isStandard($0.controlID) }) {
            return true
        }
        return profile.applications.contains { app in
            app.controls.contains { StandardMouseControl.isStandard($0.controlID) }
        }
    }

    public static func resolvedAction(
        controlID: UInt16,
        in profile: MouseProfile,
        bundleID: String?
    ) -> MouseActionIntent? {
        if let bundleID,
           let app = profile.applications.first(where: { $0.bundleID == bundleID }),
           let mapping = app.controls.first(where: { $0.controlID == controlID }) {
            return mapping.action
        }
        return profile.global.first(where: { $0.controlID == controlID })?.action
    }

    public func update(profile: MouseProfile?, enabled: Bool, environment: MacInputEnvironment) {
        guard enabled else {
            self.profile = nil
            if held.isEmpty, tap != nil { close() }
            state = .disabled
            return
        }
        if !environment.accessibilityTrusted || !environment.listenAccess || !environment.postAccess {
            self.profile = nil
            if held.isEmpty, tap != nil { close() }
            state = .missingPermissions
            return
        }
        if environment.secureInput {
            self.profile = nil
            if held.isEmpty, tap != nil { close() }
            state = .secureInputBlocked
            return
        }
        guard let profile, Self.hasStandardMappings(in: profile) else {
            self.profile = nil
            if held.isEmpty, tap != nil { close() }
            state = .idleNoMappings
            return
        }
        self.profile = profile
        if let existingTap = tap {
            if !CFMachPortIsValid(existingTap) {
                teardownTap()
            } else if !CGEvent.tapIsEnabled(tap: existingTap) {
                CGEvent.tapEnable(tap: existingTap, enable: true)
                if !CGEvent.tapIsEnabled(tap: existingTap) {
                    teardownTap()
                } else {
                    state = .active
                    return
                }
            } else {
                state = .active
                return
            }
        }
        let types: [CGEventType] = [.leftMouseDown, .leftMouseUp, .leftMouseDragged, .rightMouseDown,
                                     .rightMouseUp, .rightMouseDragged, .otherMouseDown, .otherMouseUp, .otherMouseDragged]
        let mask = types.reduce(CGEventMask(0)) { $0 | (CGEventMask(1) << $1.rawValue) }
        guard let tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .tailAppendEventTap, options: .defaultTap,
                                         eventsOfInterest: mask, callback: { _, type, event, info in
            guard let info else { return Unmanaged.passUnretained(event) }
            nonisolated(unsafe) let callbackEvent = event
            let pass = MainActor.assumeIsolated {
                Unmanaged<StandardMouseMapper>.fromOpaque(info).takeUnretainedValue().receive(type, event: callbackEvent)
            }
            return pass ? Unmanaged.passUnretained(event) : nil
        }, userInfo: Unmanaged.passUnretained(self).toOpaque()),
              let source = CFMachPortCreateRunLoopSource(nil, tap, 0) else {
            state = .tapUnavailable
            return
        }
        self.tap = tap
        self.source = source
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        state = CGEvent.tapIsEnabled(tap: tap) ? .active : .tapUnavailable
    }

    public func close() {
        teardownTap()
        profile = nil
        releaseReplacements()
        held.removeAll()
        sink = nil
        state = .disabled
    }

    private func teardownTap() {
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
        if let tap { CFMachPortInvalidate(tap) }
        tap = nil
        source = nil
    }

    private func receive(_ type: CGEventType, event: CGEvent) -> Bool {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            releaseReplacements()
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            return true
        }
        guard !MacSyntheticInput.isSynthetic(
                userData: event.getIntegerValueField(.eventSourceUserData),
                sourcePID: event.getIntegerValueField(.eventSourceUnixProcessID)),
              let button = UInt8(exactly: event.getIntegerValueField(.mouseEventButtonNumber)),
              let controlID = StandardMouseControl.id(forButton: button) else { return true }
        let phase: Phase
        switch type {
        case .leftMouseDown, .rightMouseDown, .otherMouseDown: phase = .down
        case .leftMouseUp, .rightMouseUp, .otherMouseUp: phase = .up
        case .leftMouseDragged, .rightMouseDragged, .otherMouseDragged: phase = .drag
        default: return true
        }
        if phase == .down {
            held.removeValue(forKey: button)
            guard button != 0 || !event.flags.contains(.maskAlternate),
                  let profile,
                  let action = Self.resolvedAction(controlID: controlID, in: profile, bundleID: foregroundBundleID())
            else { return true }
            switch action {
            case let .mouseButton(target): held[button] = .replace(target)
            case .none: held[button] = .suppress
            case .scroll, .workflow: return true
            default:
                guard runShortcut(action) else { return true }
                held[button] = .suppress
            }
        }
        guard let press = held[button] else { return true }
        if phase == .up { held.removeValue(forKey: button) }
        guard case let .replace(target) = press else { return false }
        event.type = Self.eventType(target, phase)
        event.setIntegerValueField(.mouseEventButtonNumber, value: Int64(target))
        return true
    }

    private static func eventType(_ target: UInt8, _ phase: Phase) -> CGEventType {
        switch (target, phase) {
        case (0, .down): .leftMouseDown
        case (0, .up): .leftMouseUp
        case (0, .drag): .leftMouseDragged
        case (1, .down): .rightMouseDown
        case (1, .up): .rightMouseUp
        case (1, .drag): .rightMouseDragged
        case (_, .down): .otherMouseDown
        case (_, .up): .otherMouseUp
        case (_, .drag): .otherMouseDragged
        }
    }

    private func runShortcut(_ action: MouseActionIntent) -> Bool {
        do {
            if sink == nil {
                sink = try MacCGEventSink(bounds: CGRect(x: 0, y: 0, width: 1, height: 1), initialLocation: .zero)
            }
            let keys = try MouseIntentResolver.macControls(action)
            guard !keys.isEmpty, let sink else { return false }
            try sink.apply(keys.map { .semantic(.press($0)) } + keys.reversed().map { .semantic(.release($0)) })
            return true
        } catch {
            _ = sink?.emergencyRelease()
            sink = nil
            return false
        }
    }

    private func releaseReplacements() {
        guard let point = CGEvent(source: nil)?.location else { return }
        for (button, press) in held {
            guard case let .replace(target) = press,
                  let quartzButton = CGMouseButton(rawValue: UInt32(target)),
                  let event = CGEvent(mouseEventSource: nil, mouseType: Self.eventType(target, .up),
                                      mouseCursorPosition: point, mouseButton: quartzButton) else { continue }
            event.setIntegerValueField(.mouseEventButtonNumber, value: Int64(target))
            event.setIntegerValueField(.eventSourceUserData, value: MacInputEventBuilder.syntheticMarker)
            event.post(tap: .cgSessionEventTap)
            held[button] = .suppress
        }
    }
}
