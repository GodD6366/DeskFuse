import Foundation

public enum MouseIntentEffect: Equatable, Sendable {
    case input(SemanticInput)
    /// A request, not permission to execute. The local workflow owner must
    /// validate permission again at execution and suppress trigger loops.
    case workflow(String)
}

/// Confined to the input execution owner. Down binds the target app and full
/// action. Up/cancel never consults the current app or a newer profile. It emits
/// ordinary semantic controls for the existing bounded native sink.
public struct MouseIntentResolver: Sendable {
    public static let maximumHeld = 32
    private struct Press: Sendable {
        let version: UInt64
        let action: MouseActionIntent
        let controls: [InputControl]
    }
    private struct Key: Hashable, Sendable { let profile: UUID; let control: UInt16 }
    private var held: [Key: Press] = [:]
    private var counts: [InputControl: Int] = [:]
    public var hasHeldControls: Bool { !held.isEmpty }
    public init() {}

    public mutating func resolve(_ event: MouseIntentEvent, profile: MouseProfile?, targetBundleID: String?,
                                 inputAllowed: Bool, locallyAllowedWorkflows: Set<String> = []) throws -> [MouseIntentEffect] {
        try event.validate()
        guard inputAllowed else { throw MouseProfileError.permissionDenied }
        let key = Key(profile: event.profileID, control: event.controlID)
        switch event.phase {
        case .down:
            guard held[key] == nil else { throw MouseProfileError.duplicateDown }
            guard held.count < Self.maximumHeld else { throw MouseProfileError.capacity }
            guard let profile, profile.id == event.profileID, profile.version == event.profileVersion else { throw MouseProfileError.missingVersion }
            try profile.validate()
            let action = profile.action(controlID: event.controlID, targetBundleID: targetBundleID)
            if case let .workflow(id) = action {
                guard locallyAllowedWorkflows.contains(id) else { throw MouseProfileError.permissionDenied }
            }
            let controls = try Self.macControls(action)
            held[key] = Press(version: event.profileVersion, action: action, controls: controls)
            var effects: [MouseIntentEffect] = []
            for control in controls {
                let previous = counts[control, default: 0]; counts[control] = previous + 1
                if previous == 0 { effects.append(.input(.press(control))) }
            }
            if case let .workflow(id) = action { effects.append(.workflow(id)) }
            return effects
        case .up, .cancel:
            guard let press = held[key], press.version == event.profileVersion else { throw MouseProfileError.unmatchedRelease }
            held.removeValue(forKey: key)
            var effects: [MouseIntentEffect] = []
            for control in press.controls.reversed() {
                let remaining = counts[control, default: 1] - 1
                if remaining == 0 { counts.removeValue(forKey: control); effects.append(.input(.release(control))) }
                else { counts[control] = remaining }
            }
            return effects
        case .gesture:
            guard let press = held[key], press.version == event.profileVersion else { throw MouseProfileError.unmatchedRelease }
            if press.action == .scroll { return [.input(.discreteScroll(x: event.deltaX, y: event.deltaY))] }
            return []
        }
    }
    /// Invoked by the lease's disconnect/revoke/emergency path. An integration
    /// must also call the native sink's emergencyRelease if OS submission fails.
    public mutating func releaseAll() -> [MouseIntentEffect] {
        let controls = counts.keys.sorted {
            if $0.isModifier != $1.isModifier { return !$0.isModifier }
            return $0.sortKey < $1.sortKey
        }
        held.removeAll(); counts.removeAll()
        return controls.map { .input(.release($0)) }
    }

    public static func macControls(_ action: MouseActionIntent) throws -> [InputControl] {
        try action.validate()
        let command: UInt16 = 0xE3, shift: UInt16 = 0xE1, control: UInt16 = 0xE0
        let keys: [UInt16]
        switch action {
        case .none, .scroll, .workflow: return []
        case .copy: keys = [command, 0x06]
        case .paste: keys = [command, 0x19]
        case .cut: keys = [command, 0x1B]
        case .selectAll: keys = [command, 0x04]
        case .undo: keys = [command, 0x1D]
        case .redo: keys = [command, shift, 0x1D]
        case .find: keys = [command, 0x09]
        case .save: keys = [command, 0x16]
        case .back: keys = [command, 0x2F]
        case .forward: keys = [command, 0x30]
        case .switchDesktopLeft: keys = [control, 0x50]
        case .switchDesktopRight: keys = [control, 0x4F]
        case .missionControl: keys = [control, 0x52]
        case let .keyChord(values):
            // Press modifiers first, retain user order for the remaining keys.
            keys = values.filter { (0xE0...0xE7).contains($0) } + values.filter { !(0xE0...0xE7).contains($0) }
        case let .mouseButton(button): return [.button(button)]
        }
        return keys.map { .key(page: 7, usage: $0) }
    }
}
