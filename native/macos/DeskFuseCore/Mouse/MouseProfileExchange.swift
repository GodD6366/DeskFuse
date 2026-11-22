import Foundation

public struct MouseProfileAcknowledgement: Codable, Equatable, Sendable {
    public let profileID: UUID
    public let version: UInt64
    public let sha256: Data
    public init(profile: MouseProfile) throws {
        profileID = profile.id; version = profile.version; sha256 = try profile.digest()
    }
}

/// Bound by the outer authenticated Control message. Receiving a profile only
/// stores declarative data; it never grants input or workflow permission.
public enum MouseProfileWireMessage: Codable, Equatable, Sendable {
    public static let maximumBodyBytes = 64 * 1024
    private static let magic = Data("DF2MPR01".utf8)
    case sync(MouseProfile)
    case ack(MouseProfileAcknowledgement)
    case request(profileID: UUID, version: UInt64)

    public func encoded() throws -> Data {
        try validate()
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        let bytes = Self.magic + (try encoder.encode(self))
        guard bytes.count <= Self.maximumBodyBytes else { throw MouseProfileError.capacity }
        return bytes
    }
    public static func decode(_ bytes: Data) throws -> Self {
        guard bytes.count <= maximumBodyBytes, bytes.starts(with: magic) else { throw MouseProfileError.invalidProfile }
        let value = try JSONDecoder().decode(Self.self, from: bytes.dropFirst(magic.count))
        try value.validate(); return value
    }
    private func validate() throws {
        switch self {
        case let .sync(profile): try profile.validate()
        case let .ack(ack):
            guard ack.version > 0, ack.version < .max, ack.sha256.count == 32 else { throw MouseProfileError.invalidProfile }
        case let .request(_, version): guard version > 0, version < .max else { throw MouseProfileError.invalidProfile }
        }
    }
}

/// Per-main-session state. Reconnect constructs a fresh exchange and has no
/// inherited Acks. Only exact announced content can become sender-ready.
public struct MouseProfileExchange: Sendable {
    public static let maximumProfiles = 16
    private var outgoing: [UUID: MouseProfile] = [:]
    private var incoming: [UUID: MouseProfile] = [:]
    private var acknowledged: [UUID: MouseProfileAcknowledgement] = [:]

    public init() {}
    public mutating func announce(_ profile: MouseProfile) throws -> MouseProfileWireMessage {
        _ = try MouseProfileWireMessage.sync(profile).encoded()
        try Self.checkUpdate(profile, existing: outgoing[profile.id])
        guard outgoing[profile.id] != nil || outgoing.count < Self.maximumProfiles else { throw MouseProfileError.capacity }
        outgoing[profile.id] = profile
        if acknowledged[profile.id] != (try MouseProfileAcknowledgement(profile: profile)) { acknowledged.removeValue(forKey: profile.id) }
        return .sync(profile)
    }
    public mutating func receive(_ message: MouseProfileWireMessage) throws -> MouseProfileWireMessage? {
        _ = try message.encoded()
        switch message {
        case let .sync(profile):
            try Self.checkUpdate(profile, existing: incoming[profile.id])
            guard incoming[profile.id] != nil || incoming.count < Self.maximumProfiles else { throw MouseProfileError.capacity }
            incoming[profile.id] = profile
            return .ack(try MouseProfileAcknowledgement(profile: profile))
        case let .ack(ack):
            guard let profile = outgoing[ack.profileID] else { throw MouseProfileError.notAcknowledged }
            // Old Acks cannot make a replacement profile ready, nor disconnect
            // a healthy connection just because an older send was in flight.
            if ack.version < profile.version { return nil }
            guard ack == (try MouseProfileAcknowledgement(profile: profile)) else { throw MouseProfileError.versionConflict }
            acknowledged[profile.id] = ack
            return nil
        case let .request(id, version):
            guard let profile = outgoing[id], profile.version == version else { return nil }
            return .sync(profile)
        }
    }
    public func isAcknowledged(_ profile: MouseProfile) -> Bool {
        guard let expected = try? MouseProfileAcknowledgement(profile: profile) else { return false }
        return outgoing[profile.id] == profile && acknowledged[profile.id] == expected
    }
    public func admitOutgoing(_ event: MouseIntentEvent) throws {
        try event.validate()
        guard let ack = acknowledged[event.profileID], ack.version == event.profileVersion else { throw MouseProfileError.notAcknowledged }
    }
    public func profile(for event: MouseIntentEvent) throws -> MouseProfile {
        try event.validate()
        guard let profile = incoming[event.profileID], profile.version == event.profileVersion else { throw MouseProfileError.missingVersion }
        return profile
    }
    public mutating func reset() { outgoing.removeAll(); incoming.removeAll(); acknowledged.removeAll() }
    private static func checkUpdate(_ next: MouseProfile, existing: MouseProfile?) throws {
        guard let existing else { return }
        guard next.version >= existing.version else { throw MouseProfileError.versionConflict }
        if next.version == existing.version, try next.digest() != existing.digest() { throw MouseProfileError.versionConflict }
    }
}
