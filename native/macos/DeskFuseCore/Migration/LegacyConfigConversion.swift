import Foundation

public enum LegacyConfigArtifact: String, Codable, Sendable {
    case fileTransferSettings
    case workflows
    case workflowRules
    case workflowCatalog
    case mouseSettings
    case inputSharingSettings
    case inputSharingScenes
    case clipboardLibrarySettings
    case clipboardSettings
    case sessionPolicy
    case identityKey
    case trustedPeers
    case unknown
}

public struct MigrationConvertedOutput: Sendable {
    public let relativePath: MigrationRelativePath
    public let data: Data
    public let finalMode: UInt16

    public init(relativePath: MigrationRelativePath, data: Data, finalMode: UInt16 = 0o600) throws {
        guard [0o400, 0o600].contains(finalMode) else {
            throw MigrationError.invalidArgument("converted output mode must be 0400 or 0600")
        }
        self.relativePath = relativePath
        self.data = data
        self.finalMode = finalMode
    }
}

public struct MigrationConversionResult: Sendable {
    public let outputs: [MigrationConvertedOutput]
    public let issues: [MigrationConversionIssue]
    public let activation: MigrationActivationPolicy

    public init(
        outputs: [MigrationConvertedOutput],
        issues: [MigrationConversionIssue],
        activation: MigrationActivationPolicy
    ) throws {
        if outputs.isEmpty {
            guard activation == .backupOnly else {
                throw MigrationError.invalidArgument("conversion without outputs must be backupOnly")
            }
        } else {
            guard activation != .backupOnly, outputs.count <= 256 else {
                throw MigrationError.invalidArgument("conversion outputs need a non-backup activation")
            }
        }
        if activation == .stagedForUserReview {
            for output in outputs {
                guard output.relativePath.rawValue == "migration"
                    || output.relativePath.rawValue.hasPrefix("migration/") else {
                    throw MigrationError.invalidArgument("review output must stay under migration/")
                }
            }
        }
        self.outputs = outputs
        self.issues = issues
        self.activation = activation
    }

    public var requiresUserActivation: Bool { activation != .readyForV2 }
}

/// Inputs the pure converter cannot invent: the new v2 device identity and the
/// explicit rebinding decisions for old peers and display layouts.
public struct LegacyConversionContext: Sendable {
    public var localDeviceID: String?
    public var legacyLocalDeviceID: String?
    /// v1 device id (`64` lowercase hex) to a newly paired v2 peer.
    public var peers: [String: DeviceID]
    public var screenLayoutChoices: [LegacyScreenLayoutChoice]
    /// Which v1 settings key produced `.workflows` (`workflows_v2`,
    /// `image_workflows_v1` or `workflows_v1`).
    public var workflowSource: LegacyWorkflowSource?

    public init(
        localDeviceID: String? = nil,
        legacyLocalDeviceID: String? = nil,
        peers: [String: DeviceID] = [:],
        screenLayoutChoices: [LegacyScreenLayoutChoice] = [],
        workflowSource: LegacyWorkflowSource? = nil
    ) {
        self.localDeviceID = localDeviceID
        self.legacyLocalDeviceID = legacyLocalDeviceID
        self.peers = peers
        self.screenLayoutChoices = screenLayoutChoices
        self.workflowSource = workflowSource
    }
}

/// Pure conversion of v1 configuration documents whose schema is verifiable in
/// this repository.  Anything else is reported as unsupported and left to the
/// protected backup; no field is dropped silently.
public struct LegacyConfigConverter: Sendable {
    public init() {}

    public func convert(artifact: LegacyConfigArtifact, data: Data) throws -> MigrationConversionResult {
        try convert(artifact: artifact, data: data, context: LegacyConversionContext())
    }

    public func convert(
        artifact: LegacyConfigArtifact,
        data: Data,
        context: LegacyConversionContext
    ) throws -> MigrationConversionResult {
        guard data.count <= MigrationJSON.maximumBytes else {
            throw MigrationError.unsupportedConversion("configuration document is larger than 16 MiB")
        }
        switch artifact {
        case .fileTransferSettings:
            return try convertFileTransfer(data)
        case .workflows:
            guard let source = context.workflowSource else {
                throw MigrationError.invalidArgument(
                    "choose the v1 settings key that produced this workflow document (workflows_v2, image_workflows_v1 or workflows_v1)"
                )
            }
            guard let localDeviceID = context.localDeviceID else {
                throw MigrationError.invalidArgument(
                    "workflow conversion needs the local v2 P-256 device fingerprint"
                )
            }
            return try LegacyWorkflowConverter().convertDefinitions(
                data,
                source: source,
                localDeviceID: localDeviceID,
                legacyLocalDeviceID: context.legacyLocalDeviceID
            ).conversionResult()
        case .workflowRules:
            return try LegacyWorkflowConverter().convertRules(
                data,
                legacyLocalDeviceID: context.legacyLocalDeviceID
            ).conversionResult()
        case .mouseSettings:
            return try LegacyMouseConverter().convert(data).conversionResult()
        case .identityKey:
            return try describeIdentity(data)
        case .trustedPeers:
            return try result(
                outputs: [],
                issues: [issue(
                    "trustedPeers",
                    .unsupported,
                    "v1 protocol trust records are not v2 P-256 pins; a v2 identity must be generated and peers re-paired."
                )],
                activation: .backupOnly
            )
        case .workflowCatalog:
            guard let localDeviceID = context.localDeviceID else {
                throw MigrationError.invalidArgument(
                    "workflow catalog conversion needs the local v2 P-256 device fingerprint"
                )
            }
            return try LegacyWorkflowConverter().convertCatalog(
                data,
                localDeviceID: localDeviceID,
                legacyLocalDeviceID: context.legacyLocalDeviceID
            ).conversionResult()
        case .inputSharingSettings:
            return try LegacySettingsConverter().convertInputSharing(
                data,
                legacyLocalDeviceID: context.legacyLocalDeviceID,
                peerMappings: context.peers,
                choices: context.screenLayoutChoices
            ).conversionResult()
        case .inputSharingScenes:
            return try LegacySettingsConverter().convertScenes(data).conversionResult()
        case .clipboardLibrarySettings:
            return try LegacySettingsConverter().convertClipboardLibrary(data).conversionResult()
        case .clipboardSettings:
            return try result(
                outputs: [],
                issues: [issue(
                    "clipboardSettings",
                    .unsupported,
                    "v2 does not persist the v1 clipboard master switch or debug-logging flag; the values remain in the protected backup."
                )],
                activation: .backupOnly
            )
        case .sessionPolicy:
            return try result(
                outputs: [],
                issues: [issue(
                    "sessionPolicy",
                    .unsupported,
                    "the v1 Windows session-gate policy has no macOS v2 equivalent; the raw document remains in the protected backup."
                )],
                activation: .backupOnly
            )
        case .unknown:
            return try result(
                outputs: [],
                issues: [issue(
                    "unknown",
                    .unsupported,
                    "the v1 artifact format was not identified; it is retained in the protected backup and was not converted."
                )],
                activation: .backupOnly
            )
        }
    }

    // MARK: - File transfer settings

    private func convertFileTransfer(_ data: Data) throws -> MigrationConversionResult {
        let value = try MigrationJSON.parse(data)
        let object = try MigrationJSON.object(
            value,
            path: "$",
            required: [
                "enabled", "small_file_prefetch_enabled", "small_file_threshold_bytes",
                "cache_max_bytes", "download_directory",
            ]
        )
        _ = try MigrationJSON.bool(object["enabled"], path: "$.enabled")
        _ = try MigrationJSON.bool(
            object["small_file_prefetch_enabled"], path: "$.small_file_prefetch_enabled"
        )
        let threshold = try MigrationJSON.uint64(
            object["small_file_threshold_bytes"], path: "$.small_file_threshold_bytes"
        )
        let cacheMax = try MigrationJSON.uint64(object["cache_max_bytes"], path: "$.cache_max_bytes")
        _ = try MigrationJSON.string(object["download_directory"], path: "$.download_directory")

        let tebibyte: UInt64 = 1 << 40
        guard threshold > 0, threshold <= tebibyte else {
            throw MigrationError.unsupportedConversion("v1 small_file_threshold_bytes is out of range")
        }
        guard (1024 * 1024)...(16 * tebibyte) ~= cacheMax else {
            throw MigrationError.unsupportedConversion("v1 cache_max_bytes is out of range")
        }

        let minimumV2Quota: UInt64 = 16 * 1024 * 1024
        guard (minimumV2Quota...TransferManifest.maximumTotalBytes).contains(cacheMax) else {
            throw MigrationError.unsupportedConversion(
                "cache_max_bytes \(cacheMax) is outside the v2 transfer quota range \(minimumV2Quota)...\(TransferManifest.maximumTotalBytes); it was not clamped"
            )
        }

        var preferences = NativePreferences()
        preferences.transferPayloadBytes = cacheMax
        do {
            _ = try preferences.validated()
        } catch {
            throw MigrationError.unsupportedConversion("the carried transfer quota failed v2 validation")
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let encoded = try encoder.encode(preferences)
        let output = try MigrationConvertedOutput(
            relativePath: MigrationRelativePath("Settings/preferences.json"),
            data: encoded,
            finalMode: 0o600
        )
        return try result(
            outputs: [output],
            issues: [
                issue("cache_max_bytes", .note, "carried to NativePreferences.transferPayloadBytes"),
                issue("enabled", .unsupported, "v2 does not persist connection or file-transfer permission; the v1 master switch is not carried"),
                issue("small_file_prefetch_enabled", .unsupported, "v2 has no persisted prefetch preference"),
                issue("small_file_threshold_bytes", .unsupported, "v2 has no persisted prefetch threshold"),
                issue("download_directory", .unsupported, "v2 has no persisted download directory field"),
            ],
            activation: .readyForV2
        )
    }

    private func describeIdentity(_ data: Data) throws -> MigrationConversionResult {
        guard data.count == 32 else {
            throw MigrationError.unsupportedConversion("v1 identity.key must be exactly 32 bytes")
        }
        return try result(
            outputs: [],
            issues: [issue(
                "identityKey",
                .unsupported,
                "the v1 Ed25519 identity is not a v2 P-256 pin; it is retained only in the protected backup. Generate a v2 identity and re-pair peers."
            )],
            activation: .backupOnly
        )
    }

    private func issue(
        _ field: String,
        _ severity: MigrationConversionIssue.Severity,
        _ reason: String
    ) -> MigrationConversionIssue {
        MigrationConversionIssue(field: field, severity: severity, reason: reason)
    }

    private func result(
        outputs: [MigrationConvertedOutput],
        issues: [MigrationConversionIssue],
        activation: MigrationActivationPolicy
    ) throws -> MigrationConversionResult {
        try MigrationConversionResult(outputs: outputs, issues: issues, activation: activation)
    }
}

private enum MigrationJSON {
    static let maximumBytes = 16 * 1024 * 1024

    static func parse(_ data: Data) throws -> Any {
        guard data.count <= maximumBytes else {
            throw MigrationError.unsupportedConversion("JSON document exceeds 16 MiB")
        }
        do {
            return try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
        } catch {
            throw MigrationError.unsupportedConversion("document is not valid JSON: \(error.localizedDescription)")
        }
    }

    static func object(
        _ value: Any?,
        path: String,
        required: Set<String>,
        optional: Set<String> = []
    ) throws -> [String: Any] {
        guard let value, !isNull(value), let dictionary = value as? [String: Any] else {
            throw MigrationError.unsupportedConversion("expected an object at \(path)")
        }
        let keys = Set(dictionary.keys)
        if let unexpected = keys.subtracting(required.union(optional)).sorted().first {
            throw MigrationError.unsupportedConversion("unexpected field \(unexpected) at \(path)")
        }
        if let missing = required.subtracting(keys).sorted().first {
            throw MigrationError.unsupportedConversion("missing field \(missing) at \(path)")
        }
        return dictionary
    }

    static func array(_ value: Any?, path: String) throws -> [Any] {
        guard let value, !isNull(value), let array = value as? [Any] else {
            throw MigrationError.unsupportedConversion("expected an array at \(path)")
        }
        return array
    }

    static func string(_ value: Any?, path: String) throws -> String {
        guard let value, let string = value as? String else {
            throw MigrationError.unsupportedConversion("expected a string at \(path)")
        }
        return string
    }

    static func bool(_ value: Any?, path: String) throws -> Bool {
        guard let value, let number = value as? NSNumber,
              CFGetTypeID(number) == CFBooleanGetTypeID() else {
            throw MigrationError.unsupportedConversion("expected a boolean at \(path)")
        }
        return number.boolValue
    }

    static func uint64(_ value: Any?, path: String, maximum: UInt64 = UInt64.max) throws -> UInt64 {
        guard let value, let number = value as? NSNumber,
              CFGetTypeID(number) != CFBooleanGetTypeID() else {
            throw MigrationError.unsupportedConversion("expected an integer at \(path)")
        }
        guard let integer = UInt64(number.stringValue), integer <= maximum else {
            throw MigrationError.unsupportedConversion("integer out of range at \(path)")
        }
        return integer
    }

    static func isNull(_ value: Any?) -> Bool {
        guard let value else { return true }
        return value is NSNull
    }
}
