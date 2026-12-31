import CryptoKit
import Foundation

public enum MouseProfileError: String, Error, Sendable {
    case invalidProfile, invalidEvent, capacity, versionConflict, missingVersion, closed
    case notAcknowledged, duplicateDown, unmatchedRelease, permissionDenied
}

/// Logical actions, resolved on the target OS. No executable or native Shortcut
/// identifier is accepted from a peer. Workflow IDs require a local grant.
public enum MouseActionIntent: Codable, Equatable, Sendable {
    case none, copy, paste, cut, selectAll, undo, redo, find, save
    case switchDesktopLeft, switchDesktopRight, missionControl
    case back, forward
    case keyChord([UInt16])
    case mouseButton(UInt8)
    case scroll
    case workflow(String)

    public func validate() throws {
        switch self {
        #if os(iOS)
        // Mobile controllers do not negotiate desktop mouse profiles.
        case .keyChord: throw MouseProfileError.invalidProfile
        #else
        case let .keyChord(keys):
            guard !keys.isEmpty, keys.count <= 8, Set(keys).count == keys.count,
                  keys.allSatisfy({ MacHIDKeyMap.usageToVirtualKey[$0] != nil }) else { throw MouseProfileError.invalidProfile }
        #endif
        case let .mouseButton(index): guard index < 32 else { throw MouseProfileError.invalidProfile }
        case let .workflow(id):
            guard !id.isEmpty, id.utf8.count <= 128, !id.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else { throw MouseProfileError.invalidProfile }
        default: break
        }
    }
}

public struct MouseControlMapping: Codable, Equatable, Sendable {
    public let controlID: UInt16
    public let action: MouseActionIntent
    public init(controlID: UInt16, action: MouseActionIntent) { self.controlID = controlID; self.action = action }

    public static func setting(_ controlID: UInt16, to action: MouseActionIntent?, in mappings: [Self]) -> [Self] {
        var updated = mappings.filter { $0.controlID != controlID }
        if let action { updated.append(Self(controlID: controlID, action: action)) }
        return updated.sorted { $0.controlID < $1.controlID }
    }
}

public enum StandardMouseControl {
    public static let primaryID: UInt16 = 0xFF00

    public static func id(forButton button: UInt8) -> UInt16? {
        guard button < 32 else { return nil }
        return button == 0 ? primaryID : UInt16(button)
    }

    public static func isStandard(_ controlID: UInt16) -> Bool {
        controlID == primaryID || (1..<32).contains(controlID)
    }
}

public struct MouseApplicationMapping: Codable, Equatable, Sendable {
    /// Exact target-side bundle ID, never a process name substring or sender app.
    public let bundleID: String
    public let controls: [MouseControlMapping]
    public init(bundleID: String, controls: [MouseControlMapping]) { self.bundleID = bundleID; self.controls = controls }
}

public struct MouseProfile: Codable, Equatable, Sendable {
    public static let maximumMappings = 256
    public let id: UUID
    public let version: UInt64
    public let name: String
    public let global: [MouseControlMapping]
    public let applications: [MouseApplicationMapping]

    public init(id: UUID = UUID(), version: UInt64, name: String, global: [MouseControlMapping], applications: [MouseApplicationMapping] = []) throws {
        self.id = id; self.version = version; self.name = name; self.global = global; self.applications = applications
        try validate()
    }
    public func validate() throws {
        guard version > 0, version < .max, Self.validText(name, maximum: 128), applications.count <= 32,
              Set(applications.map(\.bundleID)).count == applications.count,
              global.count + applications.reduce(0, { $0 + $1.controls.count }) <= Self.maximumMappings else { throw MouseProfileError.invalidProfile }
        try Self.validate(global)
        for application in applications {
            guard Self.validText(application.bundleID, maximum: 255), !application.bundleID.contains(" ") else { throw MouseProfileError.invalidProfile }
            try Self.validate(application.controls)
        }
    }
    public var hasAnyMapping: Bool {
        !global.isEmpty || applications.contains { !$0.controls.isEmpty }
    }

    public func mapsStandardButton(_ button: UInt8) -> Bool {
        guard let control = StandardMouseControl.id(forButton: button) else { return false }
        return global.contains { $0.controlID == control } || applications.contains { app in
            app.controls.contains { $0.controlID == control }
        }
    }

    public func action(controlID: UInt16, targetBundleID: String?) -> MouseActionIntent {
        if let targetBundleID, let application = applications.first(where: { $0.bundleID == targetBundleID }),
           let mapping = application.controls.first(where: { $0.controlID == controlID }) { return mapping.action }
        if let mapping = global.first(where: { $0.controlID == controlID }) { return mapping.action }
        let button = controlID == StandardMouseControl.primaryID ? UInt8(0) : UInt8(exactly: controlID)
        if let button, mapsStandardButton(button) { return .mouseButton(button) }
        return .none
    }
    /// Stable field ordering, independent of collection insertion order, gives
    /// Ack an immutable-content identity as well as an ID/version pair.
    public func digest() throws -> Data {
        try validate()
        let sorted = try MouseProfile(id: id, version: version, name: name,
                                      global: global.sorted { $0.controlID < $1.controlID },
                                      applications: applications.sorted { $0.bundleID < $1.bundleID }.map {
            MouseApplicationMapping(bundleID: $0.bundleID, controls: $0.controls.sorted { $0.controlID < $1.controlID })
        })
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        return Data(SHA256.hash(data: try encoder.encode(sorted)))
    }
    private static func validText(_ value: String, maximum: Int) -> Bool {
        !value.isEmpty && value.utf8.count <= maximum && !value.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) }
    }
    private static func validate(_ mappings: [MouseControlMapping]) throws {
        guard mappings.count <= maximumMappings, Set(mappings.map(\.controlID)).count == mappings.count,
              mappings.allSatisfy({ $0.controlID > 0 }) else { throw MouseProfileError.invalidProfile }
        for mapping in mappings { try mapping.action.validate() }
    }
}

public enum MouseIntentPhase: UInt8, Codable, Sendable { case down = 1, up, gesture, cancel }

/// This is the raw event carried by a reliable input Transition, never a
/// controller-resolved intent. The session/lease live in its outer envelope.
public struct MouseIntentEvent: Codable, Equatable, Sendable {
    public let profileID: UUID
    public let profileVersion: UInt64
    public let controlID: UInt16
    public let phase: MouseIntentPhase
    public let deltaX: Double
    public let deltaY: Double
    public init(profileID: UUID, profileVersion: UInt64, controlID: UInt16, phase: MouseIntentPhase, deltaX: Double = 0, deltaY: Double = 0) throws {
        self.profileID = profileID; self.profileVersion = profileVersion; self.controlID = controlID; self.phase = phase
        self.deltaX = deltaX; self.deltaY = deltaY
        try validate()
    }
    public func validate() throws {
        guard profileVersion > 0, profileVersion < .max, controlID > 0,
              deltaX.isFinite, deltaY.isFinite, abs(deltaX) <= 32_767, abs(deltaY) <= 32_767,
              phase == .gesture || deltaX == 0 && deltaY == 0 else { throw MouseProfileError.invalidEvent }
    }
}
