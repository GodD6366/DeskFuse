import Foundation

/// Declarative local profiles only; permissions, peer Acks, active presses and
/// workflow grants never survive here. The directory has a single process owner.
public actor MouseProfileStore {
    private let url: URL
    private var directory: TransferDirectory?
    public init(directory: URL) { url = directory }
    private func opened() throws -> TransferDirectory {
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
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
        let bytes = try encoder.encode(profiles.sorted { $0.id.uuidString < $1.id.uuidString })
        guard bytes.count <= 1024 * 1024 else { throw MouseProfileError.capacity }
        try directory.atomicWrite("profiles.json", data: bytes)
    }
    public func close() { directory?.close(); directory = nil }
    private static func validate(_ profiles: [MouseProfile]) throws {
        guard profiles.count <= MouseProfileExchange.maximumProfiles, Set(profiles.map(\.id)).count == profiles.count else { throw MouseProfileError.capacity }
        for profile in profiles { _ = try MouseProfileWireMessage.sync(profile).encoded() }
    }
}
