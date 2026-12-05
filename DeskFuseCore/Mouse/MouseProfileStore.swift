import Foundation

/// Declarative local profiles only; permissions, peer Acks, active presses and
/// workflow grants never survive here. The directory has a single process owner.
public actor MouseProfileStore {
    private let url: URL
    private var directory: TransferDirectory?
    private var closed = false
    public init(directory: URL) { url = directory }
    private func opened() throws -> TransferDirectory {
        guard !closed else { throw MouseProfileError.closed }
        if let directory { return directory }
        let value = try TransferDirectory(localURL: url); try value.lease(); directory = value; return value
    }
    public func load() throws -> [MouseProfile] {
        let directory = try opened()
        guard try directory.exists("profiles.json") else { return [] }
        let profiles = try JSONDecoder().decode([MouseProfile].self, from: directory.read("profiles.json", maximum: 1024 * 1024))
        try Self.validate(profiles); return profiles
    }
    public func save(_ profiles: [MouseProfile]) throws {
        try Self.validate(profiles)
        let directory = try opened(), encoder = JSONEncoder()
        // Do not overwrite a damaged catalog or reuse an immutable revision.
        let previous = try load()
        for next in profiles {
            guard let old = previous.first(where: { $0.id == next.id }) else { continue }
            guard next.version >= old.version else { throw MouseProfileError.versionConflict }
            if next.version == old.version, try next.digest() != old.digest() {
                throw MouseProfileError.versionConflict
            }
        }
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
        let bytes = try encoder.encode(profiles.sorted { $0.id.uuidString < $1.id.uuidString })
        guard bytes.count <= 1024 * 1024 else { throw MouseProfileError.capacity }
        try directory.atomicWrite("profiles.json", data: bytes)
    }
    /// Compare-and-save runs synchronously on the store actor; a stale editor
    /// cannot replace another editor's revision after suspension.
    public func upsert(_ profile: MouseProfile, replacingVersion expected: UInt64?) throws {
        var profiles = try load()
        if let index = profiles.firstIndex(where: { $0.id == profile.id }) {
            let previous = profiles[index]
            guard expected == previous.version, previous.version < UInt64.max - 1,
                  profile.version == previous.version + 1 else { throw MouseProfileError.versionConflict }
            profiles[index] = profile
        } else {
            guard expected == nil, profile.version == 1 else { throw MouseProfileError.missingVersion }
            profiles.append(profile)
        }
        try save(profiles)
    }
    public static func active(in profiles: [MouseProfile]) -> MouseProfile? {
        profiles.max { ($0.version, $0.id.uuidString) < ($1.version, $1.id.uuidString) }
    }

    public func edit(previous: MouseProfile?, name: String, global: [MouseControlMapping],
                     applications: [MouseApplicationMapping]) throws -> [MouseProfile] {
        var profiles = try load()
        let current = Self.active(in: profiles)
        guard current == previous else { throw MouseProfileError.versionConflict }
        let version = current?.version ?? 0
        guard version < UInt64.max - 1 else { throw MouseProfileError.versionConflict }
        let directory = try opened()
        let writer: UUID
        if try directory.exists("writer.json") {
            writer = try JSONDecoder().decode(UUID.self, from: directory.read("writer.json", maximum: 128))
        } else {
            writer = UUID()
            try directory.atomicWrite("writer.json", data: JSONEncoder().encode(writer))
        }
        let next = try MouseProfile(id: writer, version: version + 1, name: name, global: global, applications: applications)
        profiles.removeAll { $0.id == writer }
        profiles.append(next)
        try save(profiles)
        return profiles
    }

    public func accept(_ profile: MouseProfile) throws -> [MouseProfile] {
        var profiles = try load()
        if let current = Self.active(in: profiles), (profile.version, profile.id.uuidString) <= (current.version, current.id.uuidString) {
            if current.id == profile.id, current.version == profile.version, try current.digest() != profile.digest() {
                throw MouseProfileError.versionConflict
            }
            return profiles
        }
        profiles.removeAll { $0.id == profile.id }
        profiles.append(profile)
        try save(profiles)
        return profiles
    }

    public func remove(_ id: UUID, replacingVersion expected: UInt64) throws {
        var profiles = try load()
        guard let index = profiles.firstIndex(where: { $0.id == id }) else { throw MouseProfileError.missingVersion }
        guard profiles[index].version == expected else { throw MouseProfileError.versionConflict }
        profiles.remove(at: index)
        try save(profiles)
    }
    public func close() { closed = true; directory?.close(); directory = nil }
    private static func validate(_ profiles: [MouseProfile]) throws {
        guard profiles.count <= MouseProfileExchange.maximumProfiles, Set(profiles.map(\.id)).count == profiles.count else { throw MouseProfileError.capacity }
        for profile in profiles { _ = try MouseProfileWireMessage.sync(profile).encoded() }
    }
}
