import Foundation

/// Reliable raw press sequencing. It contains no resolved action and can be
/// used independently by the controller and target protocol model.
public struct MouseIntentState: Sendable {
    private struct Key: Hashable, Sendable { let profile: UUID; let control: UInt16 }
    private var presses: [Key: MouseIntentEvent] = [:]
    public var isEmpty: Bool { presses.isEmpty }
    public init() {}
    public func captured(_ input: SemanticInput, profile: MouseProfile?, bypassPrimary: Bool = false) throws -> SemanticInput {
        switch input {
        case let .press(.button(button)):
            guard !(button == 0 && bypassPrimary), let profile, profile.mapsStandardButton(button),
                  let control = StandardMouseControl.id(forButton: button) else { return input }
            return .mouseIntent(try MouseIntentEvent(profileID: profile.id, profileVersion: profile.version,
                                                      controlID: control, phase: .down))
        case let .release(.button(button)):
            guard let control = StandardMouseControl.id(forButton: button),
                  let down = presses.values.first(where: { $0.controlID == control }) else { return input }
            return .mouseIntent(try MouseIntentEvent(profileID: down.profileID, profileVersion: down.profileVersion,
                                                      controlID: control, phase: .up))
        default: return input
        }
    }

    public mutating func apply(_ event: MouseIntentEvent) throws {
        try event.validate()
        let key = Key(profile: event.profileID, control: event.controlID)
        switch event.phase {
        case .down:
            guard presses[key] == nil else { throw MouseProfileError.duplicateDown }
            guard presses.count < MouseIntentResolver.maximumHeld else { throw MouseProfileError.capacity }
            presses[key] = event
        case .up, .cancel, .gesture:
            guard presses[key]?.profileVersion == event.profileVersion else { throw MouseProfileError.unmatchedRelease }
            if event.phase != .gesture { presses.removeValue(forKey: key) }
        }
    }
    public mutating func cancelAll() -> [MouseIntentEvent] {
        let events = presses.values.sorted {
            if $0.profileID != $1.profileID { return $0.profileID.uuidString < $1.profileID.uuidString }
            return $0.controlID < $1.controlID
        }.map {
            // Stored events passed validation, with no gesture displacement.
            try! MouseIntentEvent(profileID: $0.profileID, profileVersion: $0.profileVersion, controlID: $0.controlID, phase: .cancel)
        }
        presses.removeAll(); return events
    }
}
