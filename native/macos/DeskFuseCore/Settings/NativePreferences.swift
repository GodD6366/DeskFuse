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
    /// The floating history panel stays dormant until both this flag and a
    /// binding exist. Older preference files decode as disabled.
    public var historyPanelHotKeyEnabled = false
    public var historyPanelHotKey: WorkflowHotKey?
    /// nil preserves the existing count/byte-only policy until explicitly set.
    public var historyRetentionDays: UInt32?
    public var historyExcludedBundleIDs: [String] = []
    public var historyEntries = 5000
    public var historyPayloadBytes = 1_073_741_824
    public var transferPayloadBytes: UInt64 = 1_073_741_824
    public var screenLayouts: [String: PeerScreenLayout] = [:]
    public var automaticPeerReconnect = false
    public var defaultMainTransport: MainTransportMode = .automatic
    public var peerConnections: [String: NativePeerConnectionPreference] = [:]
    public var networkInterfaceName: String?
    public init() {}
    private enum CodingKeys: String, CodingKey {
        case schema, automaticHistory, historyPanelHotKeyEnabled, historyPanelHotKey
        case historyRetentionDays, historyExcludedBundleIDs
        case historyEntries, historyPayloadBytes, transferPayloadBytes, screenLayouts, networkInterfaceName, peerConnections, automaticPeerReconnect, defaultMainTransport
    }
    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        schema = try values.decode(Int.self, forKey: .schema)
        automaticHistory = try values.decode(Bool.self, forKey: .automaticHistory)
        historyPanelHotKeyEnabled = try values.decodeIfPresent(Bool.self, forKey: .historyPanelHotKeyEnabled) ?? false
        historyPanelHotKey = try values.decodeIfPresent(WorkflowHotKey.self, forKey: .historyPanelHotKey)
        historyRetentionDays = try values.decodeIfPresent(UInt32.self, forKey: .historyRetentionDays)
        historyExcludedBundleIDs = try values.decodeIfPresent([String].self, forKey: .historyExcludedBundleIDs) ?? []
        historyEntries = try values.decode(Int.self, forKey: .historyEntries)
        historyPayloadBytes = try values.decode(Int.self, forKey: .historyPayloadBytes)
        transferPayloadBytes = try values.decode(UInt64.self, forKey: .transferPayloadBytes)
        screenLayouts = try values.decode([String: PeerScreenLayout].self, forKey: .screenLayouts)
        automaticPeerReconnect = try values.decodeIfPresent(Bool.self, forKey: .automaticPeerReconnect) ?? false
        defaultMainTransport = try values.decodeIfPresent(MainTransportMode.self, forKey: .defaultMainTransport) ?? .automatic
        peerConnections = try values.decodeIfPresent([String: NativePeerConnectionPreference].self, forKey: .peerConnections) ?? [:]
        networkInterfaceName = try values.decodeIfPresent(String.self, forKey: .networkInterfaceName)
        self = try validated()
    }
    public func validated() throws -> Self {
        guard schema == 1, (100...100_000).contains(historyEntries),
              (8 * 1024 * 1024...16 * 1_073_741_824).contains(historyPayloadBytes),
              (16 * 1024 * 1024...TransferManifest.maximumTotalBytes).contains(transferPayloadBytes),
              screenLayouts.count <= 256 else { throw HistoryError.invalidData }
        guard historyRetentionDays.map({ $0 > 0 }) ?? true,
              historyExcludedBundleIDs.count <= 256,
              Set(historyExcludedBundleIDs).count == historyExcludedBundleIDs.count,
              historyExcludedBundleIDs.allSatisfy({ !$0.isEmpty && $0.utf8.count <= 255
                  && !$0.unicodeScalars.contains(where: { CharacterSet.whitespacesAndNewlines.union(.controlCharacters).contains($0) }) }) else {
            throw HistoryError.invalidData
        }
        if historyPanelHotKeyEnabled, historyPanelHotKey == nil {
            throw HistoryError.invalidData
        }
        try historyPanelHotKey?.validate()
        guard peerConnections.count <= 256,
              peerConnections.values.filter(\.restoreOnLaunch).count <= 8 else { throw HistoryError.invalidData }
        for (id, connection) in peerConnections {
            _ = try DeviceID(fullFingerprint: id)
            try connection.validate()
        }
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
