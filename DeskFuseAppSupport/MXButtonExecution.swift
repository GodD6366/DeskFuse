import DeskFuseCore
import Foundation

public enum MXButtonExecutionError: Error, Equatable {
    case unsupportedSystemShortcut
}

/// Executes the profile's native MX controls locally. The physical report is
/// already diverted, so every supported action must be applied here or the
/// button would become a no-op.
public struct MXButtonExecution {
    public static let controls: Set<UInt16> = [0xC3, 0xC4]
    public static let g502Controls: Set<UInt16> = [213, 214, 215, 216, 217, 218]
    private let profile: MouseProfile
    private let supportedControls: Set<UInt16>
    private let allowsNone: Bool
    private var held: [UInt16: MouseActionIntent] = [:]

    public init(
        profile: MouseProfile,
        controls: Set<UInt16> = Self.controls,
        allowsNone: Bool = true
    ) {
        self.profile = profile
        self.supportedControls = controls
        self.allowsNone = allowsNone
    }

    public static func supports(_ action: MouseActionIntent) -> Bool {
        switch action {
        case .scroll, .workflow: false
        default: true
        }
    }

    public static func supportsG502(_ action: MouseActionIntent) -> Bool {
        switch action {
        case .none, .scroll, .workflow: false
        default: true
        }
    }

    public static func configuredControls(_ profile: MouseProfile) -> Set<UInt16> {
        Set(profile.global.filter { controls.contains($0.controlID) && supports($0.action) }.map(\.controlID))
    }

    public static func configuredG502Controls(_ profile: MouseProfile) -> Set<UInt16> {
        let globalIDs = profile.global
            .filter { g502Controls.contains($0.controlID) && supportsG502($0.action) }
            .map(\.controlID)
        let appIDs = profile.applications.flatMap(\.controls)
            .filter { g502Controls.contains($0.controlID) && supportsG502($0.action) }
            .map(\.controlID)
        return Set(globalIDs + appIDs)
    }

    public static func resolvedAction(
        controlID: UInt16,
        in profile: MouseProfile,
        targetBundleID: String?
    ) -> MouseActionIntent? {
        if let targetBundleID,
           let app = profile.applications.first(where: { $0.bundleID == targetBundleID }),
           let mapping = app.controls.first(where: { $0.controlID == controlID }) {
            return mapping.action
        }
        return profile.global.first(where: { $0.controlID == controlID })?.action
    }

    public mutating func next(
        _ event: MouseIntentEvent,
        hotKeys: [String: Any] = [:],
        targetBundleID: String? = nil
    ) throws -> [InputInjection]? {
        guard event.profileID == profile.id, event.profileVersion == profile.version,
              supportedControls.contains(event.controlID) else { return nil }
        switch event.phase {
        case .up, .cancel:
            guard let action = held.removeValue(forKey: event.controlID) else { return nil }
            if case let .mouseButton(index) = action, !held.values.contains(action) {
                return [.semantic(.release(.button(index)))]
            }
            return nil
        case .gesture: return nil
        case .down:
            guard let action = Self.resolvedAction(controlID: event.controlID, in: profile, targetBundleID: targetBundleID),
                  (allowsNone ? Self.supports(action) : Self.supportsG502(action)),
                  held[event.controlID] == nil else { return nil }
            let alreadyHeld = held.values.contains(action)
            held[event.controlID] = action
            switch action {
            case .none: return nil
            case let .mouseButton(index): return alreadyHeld ? nil : [.semantic(.press(.button(index)))]
            case .scroll, .workflow: return nil
            default:
                let keys = try Self.keys(for: action, hotKeys: hotKeys)
                return keys.map { .semantic(.press($0)) } + keys.reversed().map { .semantic(.release($0)) }
            }
        }
    }

    public static func keys(for action: MouseActionIntent, hotKeys: [String: Any]) throws -> [InputControl] {
        let symbolicID: String?
        switch action {
        case .missionControl: symbolicID = "32"
        case .switchDesktopLeft: symbolicID = "79"
        case .switchDesktopRight: symbolicID = "81"
        case .keyChord([224, 81]): symbolicID = "33"
        case .keyChord([68]): symbolicID = "36"
        default: symbolicID = nil
        }
        guard let symbolicID, let entry = hotKeys[symbolicID] as? [String: Any] else {
            return try MouseIntentResolver.macControls(action)
        }
        if (entry["enabled"] as? NSNumber)?.boolValue == false { throw MXButtonExecutionError.unsupportedSystemShortcut }
        guard let binding = entry["value"] as? [String: Any] else { return try MouseIntentResolver.macControls(action) }
        guard binding["type"] as? String == "standard",
              let values = binding["parameters"] as? [NSNumber], values.count == 3,
              let keyCode = UInt16(exactly: values[1].intValue),
              let usage = MacHIDKeyMap.usageToVirtualKey.keys.sorted().first(where: {
                  $0 < 224 && MacHIDKeyMap.usageToVirtualKey[$0] == keyCode
              }), values[2].uint64Value & 0x800000 == 0 || (79...82).contains(usage) else {
            throw MXButtonExecutionError.unsupportedSystemShortcut
        }
        let flags = values[2].uint64Value
        let modifierUsages: [(UInt64, UInt16)] = [(0x40000, 224), (0x20000, 225), (0x80000, 226), (0x100000, 227)]
        return (modifierUsages.compactMap { flags & $0.0 != 0 ? $0.1 : nil } + [usage]).map { .key(page: 7, usage: $0) }
    }
}
