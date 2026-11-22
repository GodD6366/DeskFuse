import Foundation

/// An explicit decision for one v1 layout profile.  Peer identity and display
/// choices are caller inputs: the v1 device id and topology are not trusted as
/// v2 identities.
public struct LegacyScreenLayoutChoice: Codable, Equatable, Sendable {
    public let legacyDeviceID: String
    public let localDisplayID: String?
    public let remoteDisplayID: String?
    /// Selects one profile when the v1 document remembers several topologies
    /// for the same device.
    public let localTopology: String?

    public init(
        legacyDeviceID: String,
        localDisplayID: String? = nil,
        remoteDisplayID: String? = nil,
        localTopology: String? = nil
    ) {
        self.legacyDeviceID = legacyDeviceID
        self.localDisplayID = localDisplayID
        self.remoteDisplayID = remoteDisplayID
        self.localTopology = localTopology
    }
}

public struct LegacySettingsConversion: Sendable {
    public let preferences: NativePreferences
    public let blocked: [LegacyMigrationBlockedItem]
    public let fieldMappings: [LegacyFieldMapping]
    public let issues: [MigrationConversionIssue]
    public let isPartial: Bool

    init(
        preferences: NativePreferences,
        blocked: [LegacyMigrationBlockedItem],
        fieldMappings: [LegacyFieldMapping],
        issues: [MigrationConversionIssue],
        isPartial: Bool
    ) {
        self.preferences = preferences
        self.blocked = blocked
        self.fieldMappings = fieldMappings
        self.issues = issues
        self.isPartial = isPartial
    }

    public var hasScreenLayouts: Bool { !preferences.screenLayouts.isEmpty }
    private var hasHistoryPolicy: Bool {
        fieldMappings.contains { $0.target == "NativePreferences.historyRetentionDays" || $0.target == "NativePreferences.historyExcludedBundleIDs" }
    }

    public func reviewOutputs() throws -> [MigrationConvertedOutput] {
        let review = LegacySettingsReviewDocument(
            screenLayouts: preferences.screenLayouts,
            preferences: preferences,
            blocked: blocked,
            fieldMappings: fieldMappings,
            partial: isPartial,
            issues: issues
        )
        let sidecar = LegacySettingsSidecar(
            blocked: blocked,
            fieldMappings: fieldMappings.filter { $0.status != .carried },
            issues: issues
        )
        return [
            try MigrationConvertedOutput(
                relativePath: MigrationRelativePath("migration/v2-native-preferences.review.json"),
                data: try LegacyV1JSON.encode(review)
            ),
            try MigrationConvertedOutput(
                relativePath: MigrationRelativePath("migration/v1-settings-sidecar.json"),
                data: try LegacyV1JSON.encode(sidecar)
            ),
        ]
    }

    public func conversionResult() throws -> MigrationConversionResult {
        guard hasScreenLayouts || hasHistoryPolicy else {
            return try MigrationConversionResult(outputs: [], issues: issues, activation: .backupOnly)
        }
        return try MigrationConversionResult(
            outputs: try reviewOutputs(),
            issues: issues,
            activation: .stagedForUserReview
        )
    }

    /// Merges the converted layouts into the caller's current preferences.
    /// Existing per-peer layouts are preserved unless the caller explicitly
    /// asks to replace a different value.
    public func activate(
        over base: NativePreferences,
        overwriteExisting: Bool = false,
        allowPartial: Bool = false
    ) throws -> NativePreferences {
        if isPartial, !allowPartial {
            throw MigrationError.unsupportedConversion(
                "this settings conversion is partial; review blocked items and pass allowPartial"
            )
        }
        var merged = try base.validated()
        if hasHistoryPolicy {
            if !overwriteExisting,
               (base.historyRetentionDays != nil && base.historyRetentionDays != preferences.historyRetentionDays
                || !base.historyExcludedBundleIDs.isEmpty && base.historyExcludedBundleIDs != preferences.historyExcludedBundleIDs) {
                throw MigrationError.invalidArgument("v2 already stores a different history policy; review and pass overwriteExisting")
            }
            merged.historyRetentionDays = preferences.historyRetentionDays
            merged.historyExcludedBundleIDs = preferences.historyExcludedBundleIDs
        }
        for (peer, layout) in preferences.screenLayouts {
            if let existing = merged.screenLayouts[peer] {
                guard existing == layout else {
                    if overwriteExisting {
                        merged.screenLayouts[peer] = layout
                        continue
                    }
                    throw MigrationError.invalidArgument(
                        "v2 already stores a different screen layout for peer \(peer); pass overwriteExisting after review"
                    )
                }
                continue
            }
            merged.screenLayouts[peer] = layout
        }
        return try merged.validated()
    }
}

public struct LegacySettingsConverter: Sendable {
    public init() {}

    fileprivate static func isLegacyDeviceID(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy {
            (48...57).contains($0) || (97...102).contains($0)
        }
    }

    /// v1 `input_sharing_v1` (`InputSharingSettings`).
    public func convertInputSharing(
        _ data: Data,
        legacyLocalDeviceID: String?,
        peerMappings: [String: DeviceID],
        choices: [LegacyScreenLayoutChoice] = []
    ) throws -> LegacySettingsConversion {
        if let legacyLocalDeviceID,
           !Self.isLegacyDeviceID(legacyLocalDeviceID) {
            throw MigrationError.invalidArgument(
                "legacyLocalDeviceID is not a 64-character lowercase v1 device id"
            )
        }
        var uniquePeers = Set<String>()
        for (legacyID, peer) in peerMappings {
            guard LegacySettingsConverter.isLegacyDeviceID(legacyID) else {
                throw MigrationError.invalidArgument(
                    "peer mapping key \(legacyID) is not a 64-character lowercase v1 device id"
                )
            }
            guard uniquePeers.insert(peer.fingerprint).inserted else {
                throw MigrationError.invalidArgument(
                    "two v1 device ids map to the same v2 peer \(peer.fingerprint)"
                )
            }
        }
        var choicesByDevice: [String: LegacyScreenLayoutChoice] = [:]
        for choice in choices {
            guard LegacySettingsConverter.isLegacyDeviceID(choice.legacyDeviceID) else {
                throw MigrationError.invalidArgument(
                    "layout choice \(choice.legacyDeviceID) is not a v1 device id"
                )
            }
            guard choicesByDevice[choice.legacyDeviceID] == nil else {
                throw MigrationError.invalidArgument(
                    "duplicate layout choice for \(choice.legacyDeviceID)"
                )
            }
            choicesByDevice[choice.legacyDeviceID] = choice
        }

        let value = try LegacyV1JSON.parse(data)
        let root = try LegacyV1JSON.object(
            value,
            path: "$",
            required: [],
            allowUnknown: true
        )
        var blocked: [LegacyMigrationBlockedItem] = []
        var mappings: [LegacyFieldMapping] = []
        var issues: [MigrationConversionIssue] = []
        var partial = false
        var layouts: [String: PeerScreenLayout] = [:]

        let knownFields: Set<String> = [
            "feature_enabled", "shortcuts", "disabled_corners", "corner_size",
            "enabled", "role", "authorized_controller", "participants",
            "switch_mode", "placements", "layout_profiles", "input_paths",
        ]
        for field in root.keys.sorted() where !knownFields.contains(field) {
            partial = true
            record(
                field: "$.\(field)",
                reason: "unknown v1 input-sharing field; it stays in the protected backup",
                severity: .unsupported,
                blocked: &blocked,
                mappings: &mappings,
                issues: &issues
            )
        }
        mappings.append(contentsOf: [
            LegacyFieldMapping(
                source: "layout_profiles",
                target: "NativePreferences.screenLayouts",
                status: .partial,
                reason: "only profiles with an explicit peer mapping and an unambiguous display pair are carried"
            ),
            LegacyFieldMapping(
                source: "layout_profiles[].placements",
                target: "PeerScreenLayout.remoteDisplayID",
                status: .partial,
                reason: "coordinates are not stored by v2; one placement must identify the remote display"
            ),
            LegacyFieldMapping(
                source: "layout_profiles[].attachment",
                target: "PeerScreenLayout.side",
                status: .partial,
                reason: "only an attachment whose neighbor is this v1 Mac is expressible"
            ),
            LegacyFieldMapping(
                source: "feature_enabled/enabled/role/authorized_controller/participants",
                target: nil,
                status: .unsupported,
                reason: "v2 input permission and leases are negotiated per session, never restored from preferences"
            ),
            LegacyFieldMapping(
                source: "shortcuts",
                target: nil,
                status: .unsupported,
                reason: "v2 has no persisted input-sharing shortcut binding for these v1 chords"
            ),
            LegacyFieldMapping(
                source: "disabled_corners/corner_size",
                target: nil,
                status: .unsupported,
                reason: "v2 screen crossing has no persisted corner-disable configuration"
            ),
            LegacyFieldMapping(
                source: "switch_mode",
                target: nil,
                status: .unsupported,
                reason: "v2 crossing is immediate and keeps no dwell/double-tap mode"
            ),
            LegacyFieldMapping(
                source: "placements",
                target: nil,
                status: .unsupported,
                reason: "global placements belong to a v1 multi-device topology, not a single peer layout"
            ),
            LegacyFieldMapping(
                source: "input_paths",
                target: nil,
                status: .unsupported,
                reason: "v2 has no persisted per-peer input path policy; the value stays in the backup"
            ),
        ])

        let profiles: [Any]
        if let rawProfiles = root["layout_profiles"], !LegacyV1JSON.isNull(rawProfiles) {
            profiles = try LegacyV1JSON.array(rawProfiles, path: "$.layout_profiles")
        } else {
            profiles = []
        }
        guard profiles.count <= 128 else {
            throw MigrationError.unsupportedConversion("v1 layout profile array is too large")
        }
        var grouped: [String: [(profile: V1LayoutProfile, path: String)]] = [:]
        for (index, raw) in profiles.enumerated() {
            let path = "$.layout_profiles[\(index)]"
            let profile = try parseProfile(raw, path: path)
            grouped[profile.deviceID, default: []].append((profile, path))
        }

        for legacyDeviceID in grouped.keys.sorted() {
            let entries = grouped[legacyDeviceID]!
            let choice = choicesByDevice[legacyDeviceID]
            let selected = choice?.localTopology.map { topology in
                entries.filter { $0.profile.localTopology == topology }
            } ?? entries

            guard let peer = peerMappings[legacyDeviceID] else {
                partial = true
                for entry in entries {
                    record(
                        field: entry.path,
                        reason: "v1 device \(legacyDeviceID) has no explicit v2 peer mapping; re-pair and choose the peer, never reuse v1 trust",
                        severity: .unsupported,
                        blocked: &blocked,
                        mappings: &mappings,
                        issues: &issues
                    )
                }
                continue
            }
            if selected.isEmpty {
                record(
                    field: "$.layout_profiles(\(legacyDeviceID))",
                    reason: "the requested local topology is not present in the v1 document",
                    severity: .unsupported,
                    blocked: &blocked,
                    mappings: &mappings,
                    issues: &issues
                )
                partial = true
                continue
            }

            var converted: [(path: String, layout: PeerScreenLayout)] = []
            for entry in selected {
                switch mapLayout(
                    entry.profile,
                    choice: choice,
                    legacyLocalDeviceID: legacyLocalDeviceID
                ) {
                case .success(let layout):
                    converted.append((entry.path, layout))
                case .failure(let reason):
                    partial = true
                    record(
                        field: entry.path,
                        reason: reason,
                        severity: .unsupported,
                        blocked: &blocked,
                        mappings: &mappings,
                        issues: &issues
                    )
                }
            }
            guard let first = converted.first else { continue }
            guard converted.allSatisfy({ $0.layout == first.layout }) else {
                record(
                    field: "$.layout_profiles(\(legacyDeviceID))",
                    reason: "several v1 topologies map to different v2 layouts; pass a localTopology/display choice instead of guessing",
                    severity: .unsupported,
                    blocked: &blocked,
                    mappings: &mappings,
                    issues: &issues
                )
                partial = true
                continue
            }
            if converted.count < entries.count {
                partial = true
            }
            layouts[peer.fingerprint] = first.layout
            mappings.append(LegacyFieldMapping(
                source: first.path,
                target: "NativePreferences.screenLayouts[\(peer.fingerprint)]",
                status: converted.count == entries.count ? .carried : .partial,
                reason: converted.count == entries.count
                    ? nil
                    : "other v1 topologies for this device were not representable"
            ))
        }

        for legacyDeviceID in choicesByDevice.keys where grouped[legacyDeviceID] == nil {
            record(
                field: "choices[\(legacyDeviceID)]",
                reason: "layout choice does not match any v1 profile",
                severity: .unsupported,
                blocked: &blocked,
                mappings: &mappings,
                issues: &issues
            )
            partial = true
        }

        var preferences = NativePreferences()
        preferences.screenLayouts = layouts
        do {
            preferences = try preferences.validated()
        } catch {
            throw MigrationError.unsupportedConversion(
                "the converted screen layout failed v2 preference validation"
            )
        }
        return LegacySettingsConversion(
            preferences: preferences,
            blocked: blocked,
            fieldMappings: mappings,
            issues: issues,
            isPartial: partial
        )
    }

    /// Day retention and source exclusions now have native carriers; the
    /// clipboard-library hot key remains an explicit unsupported binding.
    public func convertClipboardLibrary(_ data: Data) throws -> LegacySettingsConversion {
        let root = try LegacyV1JSON.object(try LegacyV1JSON.parse(data), path: "$",
                                          required: ["retention_days", "excluded_apps", "shortcut"])
        let days = try LegacyV1JSON.uint64(root["retention_days"], path: "$.retention_days", maximum: UInt64(UInt32.max))
        guard days > 0 else { throw MigrationError.unsupportedConversion("retention_days must be positive") }
        let apps = try LegacyV1JSON.array(root["excluded_apps"], path: "$.excluded_apps")
        guard apps.count <= 256 else { throw MigrationError.unsupportedConversion("excluded_apps exceeds 256 entries") }
        var ids: [String] = []
        for (index, raw) in apps.enumerated() {
            let app = try LegacyV1JSON.object(raw, path: "$.excluded_apps[\(index)]", required: ["bundle_id", "name"])
            let id = try LegacyV1JSON.string(app["bundle_id"], path: "$.excluded_apps[\(index)].bundle_id")
            _ = try LegacyV1JSON.string(app["name"], path: "$.excluded_apps[\(index)].name")
            if !ids.contains(id) { ids.append(id) }
        }
        let shortcut = try LegacyV1JSON.object(root["shortcut"], path: "$.shortcut", required: ["enabled", "key_code", "modifiers"])
        _ = try LegacyV1JSON.bool(shortcut["enabled"], path: "$.shortcut.enabled")
        _ = try LegacyV1JSON.uint64(shortcut["key_code"], path: "$.shortcut.key_code", maximum: UInt64(UInt16.max))
        _ = try LegacyV1JSON.uint64(shortcut["modifiers"], path: "$.shortcut.modifiers")
        var preferences = NativePreferences()
        preferences.historyRetentionDays = UInt32(days)
        preferences.historyExcludedBundleIDs = ids
        preferences = try preferences.validated()
        var blocked: [LegacyMigrationBlockedItem] = []
        var mappings = [
            LegacyFieldMapping(source: "retention_days", target: "NativePreferences.historyRetentionDays", status: .carriedWithNote,
                               reason: "age pruning preserves v2 favorites, lists, current clipboard and active offer protections"),
            LegacyFieldMapping(source: "excluded_apps.bundle_id", target: "NativePreferences.historyExcludedBundleIDs", status: .carried),
            LegacyFieldMapping(source: "excluded_apps.name", target: nil, status: .carriedWithNote,
                               reason: "bundle IDs determine exclusion; display names remain in the protected source backup"),
        ]
        var issues: [MigrationConversionIssue] = []
        record(field: "shortcut", reason: "clipboard-library shortcut needs explicit native rebinding", severity: .unsupported,
               blocked: &blocked, mappings: &mappings, issues: &issues)
        return LegacySettingsConversion(preferences: preferences, blocked: blocked, fieldMappings: mappings,
                                        issues: issues, isPartial: true)
    }

    /// v1 `clipboard_enabled` / `debug_logging` rows store plain `true`/`false`
    /// text.  Neither maps to a v2 preference.
    public func convertClipboardFlags(
        clipboardEnabled: Data?,
        debugLogging: Data?
    ) throws -> LegacySettingsConversion {
        var mappings: [LegacyFieldMapping] = []
        var issues: [MigrationConversionIssue] = []
        var blocked: [LegacyMigrationBlockedItem] = []
        for (name, data) in [("clipboard_enabled", clipboardEnabled), ("debug_logging", debugLogging)] {
            guard let data else { continue }
            guard let text = String(data: data, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased(),
                text == "true" || text == "false" else {
                throw MigrationError.unsupportedConversion(
                    "v1 setting \(name) is not a true/false value"
                )
            }
            let reason = name == "clipboard_enabled"
                ? "the v1 clipboard sync master switch is not the v2 local history capture preference"
                : "v2 does not persist the v1 debug logging flag"
            record(
                field: name,
                reason: reason,
                severity: .unsupported,
                blocked: &blocked,
                mappings: &mappings,
                issues: &issues
            )
        }
        return LegacySettingsConversion(
            preferences: NativePreferences(),
            blocked: blocked,
            fieldMappings: mappings,
            issues: issues,
            isPartial: true
        )
    }

    /// v1 `input_sharing_scenes_v1`.  Scenes carry activation and trust state;
    /// v2 has no equivalent and must not replay them.
    public func convertScenes(_ data: Data) throws -> LegacySettingsConversion {
        let value = try LegacyV1JSON.parse(data)
        let scenes = try LegacyV1JSON.array(value, path: "$")
        var mappings: [LegacyFieldMapping] = []
        var issues: [MigrationConversionIssue] = []
        var blocked: [LegacyMigrationBlockedItem] = []
        record(
            field: "input_sharing_scenes_v1",
            reason: "\(scenes.count) v1 input-sharing scene(s) include activation records; v2 has no scene model and re-applying them would recreate old trust/topology",
            severity: .unsupported,
            blocked: &blocked,
            mappings: &mappings,
            issues: &issues
        )
        return LegacySettingsConversion(
            preferences: NativePreferences(),
            blocked: blocked,
            fieldMappings: mappings,
            issues: issues,
            isPartial: true
        )
    }
}

// MARK: - Profiles

private struct V1LayoutProfile {
    let deviceID: String
    let localTopology: String
    let deviceTopology: String
    let placements: [(displayID: String, deviceID: String, x: Double, y: Double)]
    let attachment: (neighbor: String, side: ScreenSide)?
}

private struct V1TopologyDisplay {
    let id: String
}

private enum LayoutMappingResult {
    case success(PeerScreenLayout)
    case failure(String)
}

extension LegacySettingsConverter {
    private func parseProfile(_ raw: Any?, path: String) throws -> V1LayoutProfile {
        let object = try LegacyV1JSON.object(
            raw,
            path: path,
            required: ["device_id", "local_topology", "device_topology", "placements"],
            optional: ["attachment"]
        )
        let deviceID = try LegacyV1JSON.string(object["device_id"], path: path + ".device_id")
        let localTopology = try LegacyV1JSON.string(
            object["local_topology"], path: path + ".local_topology"
        )
        let deviceTopology = try LegacyV1JSON.string(
            object["device_topology"], path: path + ".device_topology"
        )
        let rawPlacements = try LegacyV1JSON.array(
            object["placements"], path: path + ".placements"
        )
        guard (1...32).contains(rawPlacements.count) else {
            throw MigrationError.unsupportedConversion("invalid placement count at \(path)")
        }
        var placements: [(displayID: String, deviceID: String, x: Double, y: Double)] = []
        for (index, rawPlacement) in rawPlacements.enumerated() {
            let placementPath = "\(path).placements[\(index)]"
            let placement = try LegacyV1JSON.object(
                rawPlacement,
                path: placementPath,
                required: ["display", "x", "y"]
            )
            let display = try LegacyV1JSON.object(
                placement["display"],
                path: placementPath + ".display",
                required: ["device_id", "display_id"]
            )
            placements.append((
                displayID: try LegacyV1JSON.string(
                    display["display_id"], path: placementPath + ".display.display_id"
                ),
                deviceID: try LegacyV1JSON.string(
                    display["device_id"], path: placementPath + ".display.device_id"
                ),
                x: try LegacyV1JSON.double(placement["x"], path: placementPath + ".x"),
                y: try LegacyV1JSON.double(placement["y"], path: placementPath + ".y")
            ))
        }
        var attachment: (neighbor: String, side: ScreenSide)?
        if let rawAttachment = object["attachment"], !LegacyV1JSON.isNull(rawAttachment) {
            let value = try LegacyV1JSON.object(
                rawAttachment,
                path: path + ".attachment",
                required: ["neighbor", "side"]
            )
            let neighbor = try LegacyV1JSON.string(
                value["neighbor"], path: path + ".attachment.neighbor"
            )
            let sideName = try LegacyV1JSON.string(
                value["side"], path: path + ".attachment.side"
            )
            let side: ScreenSide
            switch sideName {
            case "Left": side = .left
            case "Right": side = .right
            case "Above": side = .above
            case "Below": side = .below
            default:
                throw MigrationError.unsupportedConversion(
                    "unknown v1 layout side \(sideName) at \(path).attachment.side"
                )
            }
            attachment = (neighbor, side)
        }
        return V1LayoutProfile(
            deviceID: deviceID,
            localTopology: localTopology,
            deviceTopology: deviceTopology,
            placements: placements,
            attachment: attachment
        )
    }

    private func mapLayout(
        _ profile: V1LayoutProfile,
        choice: LegacyScreenLayoutChoice?,
        legacyLocalDeviceID: String?
    ) -> LayoutMappingResult {
        guard let legacyLocalDeviceID else {
            return .failure(
                "the v1 local device id was not supplied, so this Mac's own attachment edge cannot be verified"
            )
        }
        guard let attachment = profile.attachment else {
            return .failure("v1 profile records no attachment edge, so the v2 side is unknown")
        }
        guard attachment.neighbor == legacyLocalDeviceID else {
            return .failure(
                "profile attaches to v1 device \(attachment.neighbor), not this Mac; that multi-device seam has no single-peer v2 form"
            )
        }
        guard profile.placements.allSatisfy({ $0.deviceID == profile.deviceID }) else {
            return .failure("placement belongs to a different v1 device")
        }
        let localDisplays = parseTopologyDisplays(profile.localTopology)
        let localDisplayID: String
        if let chosen = choice?.localDisplayID {
            if let localDisplays, !localDisplays.contains(where: { $0.id == chosen }) {
                return .failure("chosen local display \(chosen) is not in the v1 local topology")
            }
            localDisplayID = chosen
        } else if let localDisplays, localDisplays.count == 1 {
            localDisplayID = localDisplays[0].id
        } else {
            return .failure(
                "v1 profile does not record which local display is adjacent; pass an explicit localDisplayID"
            )
        }
        let remoteDisplayID: String
        if let chosen = choice?.remoteDisplayID {
            guard profile.placements.contains(where: { $0.displayID == chosen }) else {
                return .failure("chosen remote display \(chosen) is not in this v1 profile")
            }
            remoteDisplayID = chosen
        } else if profile.placements.count == 1 {
            remoteDisplayID = profile.placements[0].displayID
        } else {
            return .failure(
                "v1 profile has \(profile.placements.count) remote displays; v2 stores one entry display, so an explicit remoteDisplayID is required"
            )
        }
        guard !localDisplayID.isEmpty, localDisplayID.utf8.count <= 128,
              !localDisplayID.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }),
              !remoteDisplayID.isEmpty, remoteDisplayID.utf8.count <= 128,
              !remoteDisplayID.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
            return .failure("v1 display identifiers are not valid v2 preference identifiers")
        }
        return .success(PeerScreenLayout(
            localDisplayID: localDisplayID,
            remoteDisplayID: remoteDisplayID,
            side: attachment.side
        ))
    }

    /// Parses the v1 `topology_key` string:
    /// `<idLength>:<id>:<x>,<y>,<width>,<height>,<scale>,<rotation>;`.
    private func parseTopologyDisplays(_ key: String) -> [V1TopologyDisplay]? {
        let bytes = Array(key.utf8)
        var index = 0
        var displays: [V1TopologyDisplay] = []
        while index < bytes.count {
            var length = 0
            var digits = 0
            while index < bytes.count, (48...57).contains(bytes[index]) {
                length = length * 10 + Int(bytes[index] - 48)
                digits += 1
                index += 1
                if digits > 4 { return nil }
            }
            guard digits > 0, index < bytes.count, bytes[index] == 58 else { return nil }
            index += 1
            guard length > 0, index + length <= bytes.count else { return nil }
            let id = String(decoding: bytes[index..<(index + length)], as: UTF8.self)
            index += length
            guard index < bytes.count, bytes[index] == 58 else { return nil }
            index += 1
            let start = index
            while index < bytes.count, bytes[index] != 59 { index += 1 }
            let fields = String(decoding: bytes[start..<index], as: UTF8.self).split(
                separator: ",",
                omittingEmptySubsequences: false
            )
            guard fields.count == 6,
                  fields.allSatisfy({ Double($0) != nil }) else { return nil }
            displays.append(V1TopologyDisplay(id: id))
            index += 1
        }
        return displays.isEmpty ? nil : displays
    }
}

// MARK: - Documents

private struct LegacySettingsReviewDocument: Encodable {
    let schema = "deskfuse.legacy-migration.review.v1"
    let kind = "nativePreferences"
    let activated = false
    let requiresUserActivation = true
    let mustMergeOverExistingPreferences = true
    let screenLayouts: [String: PeerScreenLayout]
    let preferences: NativePreferences
    let blocked: [LegacyMigrationBlockedItem]
    let fieldMappings: [LegacyFieldMapping]
    let partial: Bool
    let issues: [MigrationConversionIssue]
}

private struct LegacySettingsSidecar: Encodable {
    let schema = "deskfuse.legacy-migration.sidecar.v1"
    let kind = "nativePreferences"
    let activated = false
    let requiresUserActivation = true
    let blocked: [LegacyMigrationBlockedItem]
    let fieldMappings: [LegacyFieldMapping]
    let issues: [MigrationConversionIssue]
}

private func record(
    field: String,
    reason: String,
    severity: MigrationConversionIssue.Severity,
    blocked: inout [LegacyMigrationBlockedItem],
    mappings: inout [LegacyFieldMapping],
    issues: inout [MigrationConversionIssue]
) {
    blocked.append(LegacyMigrationBlockedItem(source: field, reason: reason, severity: severity))
    mappings.append(LegacyFieldMapping(
        source: field,
        target: nil,
        status: severity == .blocking ? .blocked : .unsupported,
        reason: reason
    ))
    issues.append(MigrationConversionIssue(field: field, severity: severity, reason: reason))
}
