import Foundation

public struct PeerScreenLayout: Codable, Equatable, Sendable {
    public var localDisplayID: String
    public var remoteDisplayID: String
    public var side: ScreenSide
    public init(localDisplayID: String, remoteDisplayID: String, side: ScreenSide) {
        self.localDisplayID = localDisplayID; self.remoteDisplayID = remoteDisplayID; self.side = side
    }
}
/// Connection receive permissions deliberately do not belong to these settings.
/// Persisting display choices never silently restores an input lease or capture.
public struct NativePreferences: Codable, Equatable, Sendable {
    public var schema = 1
    public var automaticHistory = false
    public var historyEntries = 5000
    public var historyPayloadBytes = 1_073_741_824
    public var transferPayloadBytes: UInt64 = 1_073_741_824
    public var screenLayouts: [String: PeerScreenLayout] = [:]
    public var networkInterfaceName: String?
    public init() {}
    public func validated() throws -> Self {
        guard schema == 1, (100...100_000).contains(historyEntries),
              (8 * 1024 * 1024...16 * 1_073_741_824).contains(historyPayloadBytes),
              (16 * 1024 * 1024...TransferManifest.maximumTotalBytes).contains(transferPayloadBytes),
              screenLayouts.count <= 256 else { throw HistoryError.invalidData }
        if let name = networkInterfaceName {
            guard !name.isEmpty, name.utf8.count <= 31, name.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || [45,46,95].contains($0) }) else { throw HistoryError.invalidData }
        }
        for (id, layout) in screenLayouts {
            _ = try DeviceID(fullFingerprint: id)
            guard layout.localDisplayID.utf8.count <= 128, layout.remoteDisplayID.utf8.count <= 128,
                  !layout.localDisplayID.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }),
                  !layout.remoteDisplayID.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else { throw HistoryError.invalidData }
        }
        return self
    }
}
public actor NativePreferencesStore {
    private let url: URL
    private var directory: TransferDirectory?
    public init(directory: URL) { url = directory }
    private func opened() throws -> TransferDirectory {
        if let directory { return directory }
        let opened = try TransferDirectory(localURL: url); try opened.lease(); directory = opened; return opened
    }
    public func load() throws -> NativePreferences {
        let directory = try opened()
        guard try directory.exists("preferences.json") else { return NativePreferences() }
        return try JSONDecoder().decode(NativePreferences.self, from: directory.read("preferences.json", maximum: 128 * 1024)).validated()
    }
    public func save(_ value: NativePreferences) throws {
        let value = try value.validated(), directory = try opened()
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
        let data = try encoder.encode(value)
        guard data.count <= 128 * 1024 else { throw HistoryError.invalidData }
        try directory.atomicWrite("preferences.json", data: data)
    }
    public func close() { directory?.close(); directory = nil }
}
