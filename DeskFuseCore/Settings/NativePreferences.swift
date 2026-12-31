import Foundation

public struct PeerScreenLayout: Codable, Equatable, Sendable {
    public var localDisplayID: String
    public var remoteDisplayID: String
    public var side: ScreenSide
    public init(localDisplayID: String, remoteDisplayID: String, side: ScreenSide) {
        self.localDisplayID = localDisplayID; self.remoteDisplayID = remoteDisplayID; self.side = side
    }
}
public enum NativeFeature: String, CaseIterable, Codable, Identifiable, Hashable, Sendable {
    case clipboard
    case input
    case remoteControl
    case files
    case microphone
    case mouse
    case workflows

    public var id: Self { self }
}

public enum NativeKeepAwakeDuration: String, CaseIterable, Codable, Hashable, Sendable {
    case thirtyMinutes
    case oneHour
    case twoHours
    case untilOff
}

public enum NativeAppearanceMode: String, CaseIterable, Codable, Identifiable, Hashable, Sendable {
    case system
    case light
    case dark

    public var id: Self { self }
}

public enum ClipboardSyncDirection: String, Codable, Sendable {
    case both, sendOnly, receiveOnly, paused

    public var canSend: Bool { self == .both || self == .sendOnly }
    public var canReceive: Bool { self == .both || self == .receiveOnly }
}

/// Clipboard sync choices are per trusted device. Other receive permissions
/// and input leases are not persisted here.
public struct NativePreferences: Codable, Equatable, Sendable {
    public var schema = 1
    public var automaticHistory = true
    public var automaticImageOCR = true
    public var historyPanelHotKeyEnabled = true
    public var historyPanelHotKey: WorkflowHotKey? = try? WorkflowHotKey(keyCode: 0x09, modifiers: [.control, .option])
    public var fileShelfEnabled = false
    public var pasteAsFileEnabled = true
    public var fileShelfAvailable: Bool { fileShelfEnabled && isFeatureEnabled(.files) }
    public var shelfHotKey: WorkflowHotKey?
    /// nil preserves the existing count/byte-only policy until explicitly set.
    public var historyRetentionDays: UInt32?
    public var historyExcludedBundleIDs: [String] = []
    public var historyEntries = 5000
    public var historyPayloadBytes = 1_073_741_824
    public var historyUnlimitedCapacity = true
    public var clipboardSyncBufferBytes = HistoryLimits.defaultSyncBufferBytes
    public var clipboardSyncBufferUnlimited = true
    public var transferPayloadBytes: UInt64 = 1_073_741_824
    public var screenLayouts: [String: PeerScreenLayout] = [:]
    /// Explicit set of paired peer fingerprints included in the local controller's
    /// screen sharing / KVM layout. `nil` preserves legacy configs by falling back
    /// to peers already present in `screenLayouts`.
    public var screenIncludedPeers: [String]? = nil
    /// Per-scene explicit set of paired peer fingerprints included in the local
    /// controller's screen sharing / KVM layout, keyed by scene storage key
    /// (Wi-Fi SSID or `tb:<16 hex>`).
    public var screenIncludedPeersByScene: [String: [String]] = [:]
    /// Distinguish a local removal from a peer that has never joined this desk.
    /// An empty key denotes the default scene, which has no SSID.
    private var screenRemovalsByScene: [String: [String]] = [:]
    /// Older explicit lists did not distinguish omission from removal.
    private var legacyScreenSelections: [String] = []
    public var automaticPeerReconnect = true
    public var automaticPeerUpdate = false
    public var defaultMainTransport: MainTransportMode = .automatic
    public var peerConnections: [String: NativePeerConnectionPreference] = [:]
    public private(set) var clipboardPausedPeers: [String] = []
    public private(set) var clipboardDirections: [String: ClipboardSyncDirection] = [:]
    public var networkInterfaceName: String?
    public var lanWebEnabled = false
    public var aiMcpEnabled = false
    public var aiMcpPort: UInt16 = 27182
    public var newPairingPaused = false
    public var hideDockIcon = false
    public var appearance: NativeAppearanceMode = .system
    public var keepAwakeDuringInput = false
    // Old manual durations only remembered the last timer, not whether it was active.
    public var keepAwakeAlways = false
    public var keepAwakeManualDuration: NativeKeepAwakeDuration = .thirtyMinutes
    public var disabledFeatures: [NativeFeature] = []
    // Older profiles wrote an empty disabled list even when the user never chose workflows.
    private var hasWorkflowPreference = false
    public var groupPauseEnabled = false
    public var inputEmergencyPaused = false
    /// Physical input may claim control only within the current shared desk.
    public var inputFreeHandoff = true
    public var shareLocalKeyboard = true
    public var shareLocalMouse = true
    /// Local controller intent for keyboard/mouse sharing (independent of per-Wi-Fi overrides).
    public var inputControllerEnabled = false
    /// Unix millisecond timestamp when this Mac was last explicitly claimed as input controller.
    public var inputControllerClaimedAtMs: UInt64?
    /// Remembered input controller device fingerprint keyed by Wi-Fi SSID (max 64 networks).
    public var inputWifiControllerRules: [String: String] = [:]
    /// Whether the first-launch permission setup flow has been completed or skipped.
    public var permissionOnboardingCompleted = false
    public init() {}

    /// Apply device defaults when the user has not made an explicit choice.
    fileprivate var applyingFeatureDefaults: Self {
        guard !hasWorkflowPreference else { return self }
        var value = self
        value.setFeature(.workflows, enabled: false)
        return value
    }

    public static let appDefaults = NativePreferences().applyingFeatureDefaults

    public func isFeatureEnabled(_ feature: NativeFeature) -> Bool {
        !disabledFeatures.contains(feature)
    }

    public func isClipboardSyncPaused(for peer: DeviceID) -> Bool {
        clipboardPausedPeers.contains(peer.fingerprint)
    }

    public func allowsClipboardSync(for peer: DeviceID) -> Bool {
        isFeatureEnabled(.clipboard) && !isClipboardSyncPaused(for: peer)
    }

    public func clipboardDirection(for peer: DeviceID) -> ClipboardSyncDirection {
        if isClipboardSyncPaused(for: peer) { return .paused }
        return clipboardDirections[peer.fingerprint] ?? .both
    }

    public mutating func setClipboardDirection(_ direction: ClipboardSyncDirection, for peer: DeviceID) {
        setClipboardSyncPaused(direction == .paused, for: peer)
        clipboardDirections[peer.fingerprint] = direction == .both ? nil : direction
    }

    public mutating func setClipboardSyncPaused(_ paused: Bool, for peer: DeviceID) {
        if paused, !isClipboardSyncPaused(for: peer) {
            clipboardPausedPeers.append(peer.fingerprint)
            clipboardPausedPeers.sort()
        } else if !paused {
            clipboardPausedPeers.removeAll { $0 == peer.fingerprint }
            if clipboardDirections[peer.fingerprint] == .paused { clipboardDirections[peer.fingerprint] = nil }
        }
    }

    public mutating func setFeature(_ feature: NativeFeature, enabled: Bool) {
        if feature == .workflows { hasWorkflowPreference = true }
        if enabled {
            disabledFeatures.removeAll { $0 == feature }
        } else if !disabledFeatures.contains(feature) {
            disabledFeatures.append(feature)
            disabledFeatures.sort { $0.rawValue < $1.rawValue }
        }
    }

    public func isPeerIncludedInScreenLayout(_ fingerprint: String) -> Bool {
        if let included = screenIncludedPeers {
            return included.contains(fingerprint)
        }
        return screenLayouts[fingerprint] != nil
    }

    public func hasExplicitScreenIncludedPeers(forSceneKey sceneKey: String?) -> Bool {
        guard let key = sceneKey else {
            return screenIncludedPeers != nil
        }
        return screenIncludedPeersByScene[key] != nil
    }

    public func screenIncludedPeers(forSceneKey sceneKey: String?) -> [String]? {
        guard let key = sceneKey else {
            return screenIncludedPeers
        }
        return screenIncludedPeersByScene[key]
    }

    public func isPeerIncludedInScreenLayout(
        _ fingerprint: String,
        sceneKey: String?,
        peerIsSameDesk: Bool = true
    ) -> Bool {
        if let key = sceneKey {
            if let list = screenIncludedPeersByScene[key] {
                return list.contains(fingerprint)
            }
            return isPeerIncludedInScreenLayout(fingerprint) && peerIsSameDesk
        }
        return isPeerIncludedInScreenLayout(fingerprint)
    }

    public func needsActiveScreenShareForFirstJoin(sceneKey: String?) -> Bool {
        let key = sceneKey.flatMap { screenIncludedPeersByScene[$0] == nil ? nil : $0 } ?? ""
        return legacyScreenSelections.contains(key)
    }

    public func wasRemovedFromScreenLayout(_ fingerprint: String, sceneKey: String?) -> Bool {
        if let key = sceneKey, screenIncludedPeersByScene[key]?.contains(fingerprint) == true { return false }
        return screenRemovalsByScene[sceneKey ?? ""]?.contains(fingerprint) == true ||
            screenRemovalsByScene[""]?.contains(fingerprint) == true
    }

    private mutating func recordScreenMembership(_ included: Bool, fingerprint: String, sceneKey: String?) {
        let key = sceneKey ?? ""
        var removed = Set(screenRemovalsByScene[key] ?? [])
        if included { removed.remove(fingerprint) } else { removed.insert(fingerprint) }
        screenRemovalsByScene[key] = removed.isEmpty ? nil : removed.sorted()
    }

    public mutating func setPeerIncludedInScreenLayout(_ included: Bool, fingerprint: String) {
        recordScreenMembership(included, fingerprint: fingerprint, sceneKey: nil)
        var next = screenIncludedPeers ?? Array(screenLayouts.keys)
        if included {
            if !next.contains(fingerprint) {
                next.append(fingerprint)
            }
        } else {
            next.removeAll { $0 == fingerprint }
        }
        screenIncludedPeers = Array(Set(next)).sorted()
    }

    public mutating func setPeerIncludedInScreenLayout(
        _ included: Bool,
        fingerprint: String,
        sceneKey: String?,
        seedPeers: [String] = []
    ) {
        guard let key = sceneKey else {
            setPeerIncludedInScreenLayout(included, fingerprint: fingerprint)
            return
        }
        recordScreenMembership(included, fingerprint: fingerprint, sceneKey: key)
        var next = screenIncludedPeersByScene[key] ?? seedPeers
        if included {
            if !next.contains(fingerprint) {
                next.append(fingerprint)
            }
        } else {
            next.removeAll { $0 == fingerprint }
        }
        screenIncludedPeersByScene[key] = Array(Set(next)).sorted()
    }

    public mutating func removePeerFromScreenLayoutPreferences(_ fingerprint: String) {
        screenLayouts.removeValue(forKey: fingerprint)
        if var included = screenIncludedPeers {
            included.removeAll { $0 == fingerprint }
            screenIncludedPeers = included
        }
        for key in Array(screenIncludedPeersByScene.keys) {
            screenIncludedPeersByScene[key]?.removeAll { $0 == fingerprint }
        }
        for key in Array(screenRemovalsByScene.keys) {
            screenRemovalsByScene[key]?.removeAll { $0 == fingerprint }
            if screenRemovalsByScene[key]?.isEmpty == true { screenRemovalsByScene[key] = nil }
        }
    }

    private enum CodingKeys: String, CodingKey {
        case schema, automaticHistory, automaticImageOCR, historyPanelHotKeyEnabled, historyPanelHotKey, fileShelfEnabled, shelfHotKey
        case pasteAsFileEnabled
        case clipboardPausedPeers, clipboardDirections
        case screenRemovalsByScene, legacyScreenSelections
        case historyRetentionDays, historyExcludedBundleIDs
        case keepAwakeDuringInput, keepAwakeAlways, keepAwakeManualDuration
        case historyEntries, historyPayloadBytes, historyUnlimitedCapacity, clipboardSyncBufferBytes, clipboardSyncBufferUnlimited, transferPayloadBytes, screenLayouts, screenIncludedPeers, screenIncludedPeersByScene, networkInterfaceName, peerConnections, automaticPeerReconnect, automaticPeerUpdate, defaultMainTransport, lanWebEnabled, aiMcpEnabled, aiMcpPort, newPairingPaused, hideDockIcon, appearance, disabledFeatures
        case groupPauseEnabled, inputEmergencyPaused, shareLocalKeyboard, shareLocalMouse
        case inputFreeHandoff, inputControllerEnabled, inputControllerClaimedAtMs, inputWifiControllerRules
        case permissionOnboardingCompleted, hasWorkflowPreference
    }
    private enum LegacyAICodingKeys: String, CodingKey {
        case aiCliEnabled
    }
    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        schema = try values.decode(Int.self, forKey: .schema)
        automaticHistory = try values.decode(Bool.self, forKey: .automaticHistory)
        automaticImageOCR = try values.decodeIfPresent(Bool.self, forKey: .automaticImageOCR) ?? true
        historyPanelHotKeyEnabled = try values.decodeIfPresent(Bool.self, forKey: .historyPanelHotKeyEnabled) ?? false
        historyPanelHotKey = try values.decodeIfPresent(WorkflowHotKey.self, forKey: .historyPanelHotKey)
        fileShelfEnabled = try values.decodeIfPresent(Bool.self, forKey: .fileShelfEnabled) ?? false
        pasteAsFileEnabled = try values.decodeIfPresent(Bool.self, forKey: .pasteAsFileEnabled) ?? true
        shelfHotKey = try values.decodeIfPresent(WorkflowHotKey.self, forKey: .shelfHotKey)
        historyRetentionDays = try values.decodeIfPresent(UInt32.self, forKey: .historyRetentionDays)
        historyExcludedBundleIDs = try values.decodeIfPresent([String].self, forKey: .historyExcludedBundleIDs) ?? []
        historyEntries = try values.decode(Int.self, forKey: .historyEntries)
        historyPayloadBytes = try values.decode(Int.self, forKey: .historyPayloadBytes)
        historyUnlimitedCapacity = try values.decodeIfPresent(Bool.self, forKey: .historyUnlimitedCapacity) ?? true
        clipboardSyncBufferBytes = try values.decodeIfPresent(Int.self, forKey: .clipboardSyncBufferBytes) ?? HistoryLimits.defaultSyncBufferBytes
        clipboardSyncBufferUnlimited = try values.decodeIfPresent(Bool.self, forKey: .clipboardSyncBufferUnlimited) ?? true
        transferPayloadBytes = try values.decode(UInt64.self, forKey: .transferPayloadBytes)
        screenLayouts = try values.decode([String: PeerScreenLayout].self, forKey: .screenLayouts)
        screenIncludedPeers = try values.decodeIfPresent([String].self, forKey: .screenIncludedPeers)
        screenIncludedPeersByScene = try values.decodeIfPresent([String: [String]].self, forKey: .screenIncludedPeersByScene) ?? [:]
        screenRemovalsByScene = try values.decodeIfPresent([String: [String]].self, forKey: .screenRemovalsByScene) ?? [:]
        if values.contains(.screenRemovalsByScene) {
            legacyScreenSelections = try values.decodeIfPresent([String].self, forKey: .legacyScreenSelections) ?? []
        } else {
            legacyScreenSelections = screenIncludedPeersByScene.keys.sorted()
            if screenIncludedPeers != nil { legacyScreenSelections.append("") }
        }
        automaticPeerReconnect = try values.decodeIfPresent(Bool.self, forKey: .automaticPeerReconnect) ?? false
        automaticPeerUpdate = try values.decodeIfPresent(Bool.self, forKey: .automaticPeerUpdate) ?? false
        defaultMainTransport = try values.decodeIfPresent(MainTransportMode.self, forKey: .defaultMainTransport) ?? .automatic
        peerConnections = try values.decodeIfPresent([String: NativePeerConnectionPreference].self, forKey: .peerConnections) ?? [:]
        clipboardPausedPeers = try values.decodeIfPresent([String].self, forKey: .clipboardPausedPeers) ?? []
        clipboardDirections = try values.decodeIfPresent([String: ClipboardSyncDirection].self, forKey: .clipboardDirections) ?? [:]
        networkInterfaceName = try values.decodeIfPresent(String.self, forKey: .networkInterfaceName)
        lanWebEnabled = try values.decodeIfPresent(Bool.self, forKey: .lanWebEnabled) ?? false
        let legacyAI = try? decoder.container(keyedBy: LegacyAICodingKeys.self)
        aiMcpEnabled = try values.decodeIfPresent(Bool.self, forKey: .aiMcpEnabled)
            ?? (try? legacyAI?.decodeIfPresent(Bool.self, forKey: .aiCliEnabled))
            ?? false
        aiMcpPort = try values.decodeIfPresent(UInt16.self, forKey: .aiMcpPort) ?? 27182
        newPairingPaused = try values.decodeIfPresent(Bool.self, forKey: .newPairingPaused) ?? false
        hideDockIcon = try values.decodeIfPresent(Bool.self, forKey: .hideDockIcon) ?? false
        appearance = try values.decodeIfPresent(NativeAppearanceMode.self, forKey: .appearance) ?? .system
        keepAwakeDuringInput = try values.decodeIfPresent(Bool.self, forKey: .keepAwakeDuringInput) ?? false
        keepAwakeAlways = try values.decodeIfPresent(Bool.self, forKey: .keepAwakeAlways) ?? false
        keepAwakeManualDuration = try values.decodeIfPresent(NativeKeepAwakeDuration.self, forKey: .keepAwakeManualDuration) ?? .thirtyMinutes
        disabledFeatures = try values.decodeIfPresent([NativeFeature].self, forKey: .disabledFeatures) ?? []
        hasWorkflowPreference = try values.decodeIfPresent(Bool.self, forKey: .hasWorkflowPreference) ?? false
        groupPauseEnabled = try values.decodeIfPresent(Bool.self, forKey: .groupPauseEnabled) ?? false
        inputEmergencyPaused = try values.decodeIfPresent(Bool.self, forKey: .inputEmergencyPaused) ?? false
        shareLocalKeyboard = try values.decodeIfPresent(Bool.self, forKey: .shareLocalKeyboard) ?? true
        shareLocalMouse = try values.decodeIfPresent(Bool.self, forKey: .shareLocalMouse) ?? true
        inputFreeHandoff = try values.decodeIfPresent(Bool.self, forKey: .inputFreeHandoff) ?? true
        inputControllerEnabled = try values.decodeIfPresent(Bool.self, forKey: .inputControllerEnabled) ?? false
        inputControllerClaimedAtMs = try values.decodeIfPresent(UInt64.self, forKey: .inputControllerClaimedAtMs)
        inputWifiControllerRules = try values.decodeIfPresent([String: String].self, forKey: .inputWifiControllerRules) ?? [:]
        permissionOnboardingCompleted = try values.decodeIfPresent(Bool.self, forKey: .permissionOnboardingCompleted) ?? false
        self = try validated()
    }
    public func validated() throws -> Self {
        guard schema == 1, (100...100_000).contains(historyEntries),
              (8 * 1024 * 1024...HistoryDiskBudget.maximumPayloadBytes).contains(historyPayloadBytes),
              (64 * 1024 * 1024...HistoryDiskBudget.maximumPayloadBytes).contains(clipboardSyncBufferBytes),
              (16 * 1024 * 1024...TransferManifest.maximumTotalBytes).contains(transferPayloadBytes),
              screenLayouts.count <= 256 else { throw HistoryError.invalidData }
        guard historyRetentionDays.map({ $0 > 0 }) ?? true,
              historyExcludedBundleIDs.count <= 256,
              Set(historyExcludedBundleIDs).count == historyExcludedBundleIDs.count,
              historyExcludedBundleIDs.allSatisfy({ !$0.isEmpty && $0.utf8.count <= 255
                  && !$0.unicodeScalars.contains(where: { CharacterSet.whitespacesAndNewlines.union(.controlCharacters).contains($0) }) }) else {
            throw HistoryError.invalidData
        }
        guard Set(disabledFeatures).count == disabledFeatures.count else {
            throw HistoryError.invalidData
        }
        if historyPanelHotKeyEnabled, historyPanelHotKey == nil {
            throw HistoryError.invalidData
        }
        try historyPanelHotKey?.validate()
        try shelfHotKey?.validate()
        guard peerConnections.count <= 256,
              peerConnections.values.filter(\.restoreOnLaunch).count <= 8 else { throw HistoryError.invalidData }
        guard clipboardPausedPeers.count <= 256, Set(clipboardPausedPeers).count == clipboardPausedPeers.count else { throw HistoryError.invalidData }
        guard clipboardDirections.count <= 256 else { throw HistoryError.invalidData }
        for id in clipboardDirections.keys { _ = try DeviceID(fullFingerprint: id) }
        for id in clipboardPausedPeers { _ = try DeviceID(fullFingerprint: id) }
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
        if let included = screenIncludedPeers {
            guard included.count <= 256, Set(included).count == included.count else {
                throw HistoryError.invalidData
            }
            for id in included {
                _ = try DeviceID(fullFingerprint: id)
            }
        }
        guard legacyScreenSelections.count <= InputSharingEnvironmentRules.maximumRules + 1,
              legacyScreenSelections.allSatisfy({ $0.isEmpty || InputSharingEnvironmentRules.isValidSceneStorageKey($0) }),
              screenRemovalsByScene.count <= InputSharingEnvironmentRules.maximumRules + 1 else {
            throw HistoryError.invalidData
        }
        for (sceneKey, removed) in screenRemovalsByScene {
            guard sceneKey.isEmpty || InputSharingEnvironmentRules.isValidSceneStorageKey(sceneKey),
                  removed.count <= 256, Set(removed).count == removed.count else { throw HistoryError.invalidData }
            for id in removed { _ = try DeviceID(fullFingerprint: id) }
        }
        guard screenIncludedPeersByScene.count <= InputSharingEnvironmentRules.maximumRules else {
            throw HistoryError.invalidData
        }
        for (sceneKey, included) in screenIncludedPeersByScene {
            guard InputSharingEnvironmentRules.isValidSceneStorageKey(sceneKey),
                  included.count <= 256,
                  Set(included).count == included.count else {
                throw HistoryError.invalidData
            }
            for id in included {
                _ = try DeviceID(fullFingerprint: id)
            }
        }
        guard inputWifiControllerRules.count <= InputSharingEnvironmentRules.maximumRules else {
            throw HistoryError.invalidData
        }
        for (sceneKey, controller) in inputWifiControllerRules {
            guard InputSharingEnvironmentRules.isValidSceneStorageKey(sceneKey) else { throw HistoryError.invalidData }
            _ = try DeviceID(fullFingerprint: controller)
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
    public func load(requiringPersisted: Bool = false) throws -> NativePreferences {
        let directory = try opened()
        if !requiringPersisted, try !directory.exists("preferences.json") { return .appDefaults }
        return try JSONDecoder().decode(NativePreferences.self, from: directory.read("preferences.json", maximum: 128 * 1024)).validated().applyingFeatureDefaults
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
