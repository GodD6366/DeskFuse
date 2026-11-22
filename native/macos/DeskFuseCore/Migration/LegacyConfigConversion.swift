import Foundation

public enum LegacyConfigArtifact: String, Codable, Sendable {
    case fileTransferSettings
    case workflows
    case workflowRules
    case workflowCatalog
    case mouseSettings
    case inputSharingSettings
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

/// Pure conversion of v1 configuration documents whose schema is verifiable in
/// this repository.  Anything else is reported as unsupported and left to the
/// protected backup; no field is dropped silently.
public struct LegacyConfigConverter: Sendable {
    public init() {}

    public func convert(artifact: LegacyConfigArtifact, data: Data) throws -> MigrationConversionResult {
        guard data.count <= MigrationJSON.maximumBytes else {
            throw MigrationError.unsupportedConversion("configuration document is larger than 16 MiB")
        }
        switch artifact {
        case .fileTransferSettings:
            return try convertFileTransfer(data)
        case .workflows:
            return try preserveWorkflows(data)
        case .workflowRules:
            return try preserveRules(data)
        case .mouseSettings:
            return try preserveMouseSettings(data)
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
            return try result(
                outputs: [],
                issues: [issue(
                    "workflowCatalog",
                    .unsupported,
                    "v2 catalog revision, tombstone and conflict semantics are being implemented in parallel and are not bound here; the v1 catalog remains in the protected backup without reinterpretation."
                )],
                activation: .backupOnly
            )
        case .inputSharingSettings:
            return try result(
                outputs: [],
                issues: [issue(
                    "inputSharingSettings",
                    .unsupported,
                    "v1 display-layout profiles are topology-specific and have no confirmed v2 layout equivalent; re-author layouts after pairing."
                )],
                activation: .backupOnly
            )
        case .clipboardLibrarySettings:
            return try result(
                outputs: [],
                issues: [issue(
                    "clipboardLibrarySettings",
                    .unsupported,
                    "v1 retention-days and excluded-app settings have no confirmed v2 preferences mapping."
                )],
                activation: .backupOnly
            )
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

    // MARK: - Preserved v1 definitions

    private func preserveWorkflows(_ data: Data) throws -> MigrationConversionResult {
        let value = try MigrationJSON.parse(data)
        let workflows = try MigrationJSON.array(value, path: "$")
        guard workflows.count <= 256 else {
            throw MigrationError.unsupportedConversion("v1 workflow array is too large")
        }
        for (index, raw) in workflows.enumerated() {
            try validateWorkflow(raw, path: "$[\(index)]")
        }
        let envelope = try MigrationJSON.envelope(
            kind: "v1-workflows",
            source: "workflows_v2/image_workflows_v1/workflows_v1",
            key: "workflows",
            value: workflows
        )
        return try result(
            outputs: [try MigrationConvertedOutput(
                relativePath: MigrationRelativePath("migration/v1-workflows.json"),
                data: envelope
            )],
            issues: [issue(
                "workflows",
                .unsupported,
                "v2 WorkflowDefinition is being implemented in parallel, but it has no field for the v1 workflow-level shortcut and no confirmed execution-grant mapping; definitions are preserved inactive for explicit user review."
            )],
            activation: .stagedForUserReview
        )
    }

    private func preserveRules(_ data: Data) throws -> MigrationConversionResult {
        let value = try MigrationJSON.parse(data)
        let rules = try MigrationJSON.array(value, path: "$")
        guard rules.count <= 256 else {
            throw MigrationError.unsupportedConversion("v1 workflow rule array is too large")
        }
        for (index, raw) in rules.enumerated() {
            try validateRule(raw, path: "$[\(index)]")
        }
        let envelope = try MigrationJSON.envelope(
            kind: "v1-workflow-rules",
            source: "workflow_catalog rules",
            key: "rules",
            value: rules
        )
        return try result(
            outputs: [try MigrationConvertedOutput(
                relativePath: MigrationRelativePath("migration/v1-workflow-rules.json"),
                data: envelope
            )],
            issues: [issue(
                "workflowRules",
                .unsupported,
                "rules are preserved inactive and are never executed automatically; v2 requires explicit user confirmation and new peer identities."
            )],
            activation: .stagedForUserReview
        )
    }

    private func preserveMouseSettings(_ data: Data) throws -> MigrationConversionResult {
        let value = try MigrationJSON.parse(data)
        let root = try MigrationJSON.object(
            value,
            path: "$",
            required: [],
            optional: ["version", "platform", "revision", "settings", "enabled", "bindings"]
        )
        let settings: [String: Any]
        if let wrapped = root["settings"] {
            let requiredWrapper: Set<String> = ["version", "platform", "revision", "settings"]
            guard requiredWrapper.isSubset(of: Set(root.keys)), Set(root.keys).isSubset(of: requiredWrapper) else {
                throw MigrationError.unsupportedConversion(
                    "mouse document mixes wrapped and bare v1 shapes"
                )
            }
            guard try MigrationJSON.uint64(root["version"], path: "$.version") == 1 else {
                throw MigrationError.unsupportedConversion("unsupported mouse document version")
            }
            guard try MigrationJSON.string(root["platform"], path: "$.platform") == "macos" else {
                throw MigrationError.unsupportedConversion("unsupported mouse document platform")
            }
            let revision = try MigrationJSON.object(
                root["revision"], path: "$.revision", required: ["counter", "author"]
            )
            _ = try MigrationJSON.uint64(revision["counter"], path: "$.revision.counter")
            _ = try MigrationJSON.string(revision["author"], path: "$.revision.author")
            settings = try MigrationJSON.object(
                wrapped, path: "$.settings", required: ["enabled", "bindings"]
            )
        } else {
            guard Set(root.keys) == ["enabled", "bindings"] else {
                throw MigrationError.unsupportedConversion("unrecognized bare mouse settings shape")
            }
            settings = root
        }
        _ = try MigrationJSON.bool(settings["enabled"], path: "$.settings.enabled")
        let bindings = try MigrationJSON.array(settings["bindings"], path: "$.settings.bindings")
        guard bindings.count <= 64 else {
            throw MigrationError.unsupportedConversion("v1 mouse settings contain more than 64 bindings")
        }
        for (index, raw) in bindings.enumerated() {
            let path = "$.settings.bindings[\(index)]"
            let binding = try MigrationJSON.object(
                raw, path: path, required: ["button", "modifiers", "action"]
            )
            _ = try MigrationJSON.uint64(binding["button"], path: path + ".button", maximum: 255)
            _ = try MigrationJSON.uint64(binding["modifiers"], path: path + ".modifiers")
            let action = try MigrationJSON.object(
                binding["action"], path: path + ".action",
                required: ["kind"], optional: ["button", "key_code", "modifiers"]
            )
            let kind = try MigrationJSON.string(action["kind"], path: path + ".action.kind")
            switch kind {
            case "disabled":
                guard Set(action.keys) == ["kind"] else {
                    throw MigrationError.unsupportedConversion("unexpected fields on a disabled mouse action")
                }
            case "mouse":
                guard Set(action.keys) == ["kind", "button"] else {
                    throw MigrationError.unsupportedConversion("unexpected fields on a mouse action")
                }
                _ = try MigrationJSON.uint64(action["button"], path: path + ".action.button", maximum: 255)
            case "shortcut":
                guard Set(action.keys) == ["kind", "key_code", "modifiers"] else {
                    throw MigrationError.unsupportedConversion("unexpected fields on a shortcut action")
                }
                _ = try MigrationJSON.uint64(action["key_code"], path: path + ".action.key_code", maximum: 65_535)
                _ = try MigrationJSON.uint64(action["modifiers"], path: path + ".action.modifiers")
            default:
                throw MigrationError.unsupportedConversion("unknown mouse action kind \(kind)")
            }
        }
        let envelope = try MigrationJSON.envelope(
            kind: "v1-mouse-settings",
            source: "mouse settings document",
            key: "document",
            value: value
        )
        return try result(
            outputs: [try MigrationConvertedOutput(
                relativePath: MigrationRelativePath("migration/v1-mouse-settings.json"),
                data: envelope
            )],
            issues: [issue(
                "mouseSettings",
                .unsupported,
                "v2 has no equivalent persisted local mouse-mapping model yet; the v1 document is preserved inactive for review."
            )],
            activation: .stagedForUserReview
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

    // MARK: - Workflow validation

    private enum WorkflowStepKindV1: String {
        case compress = "Compress", resize = "Resize", convert = "Convert"
        case systemShortcut = "SystemShortcut", textReplace = "TextReplace", textTrim = "TextTrim"
        case rename = "Rename", zip = "Zip", copy = "Copy", paste = "Paste"
    }

    private enum ImageFormatV1: String {
        case png = "Png", jpeg = "Jpeg", webp = "Webp", heic = "Heic"
    }

    private enum OutputShapeV1: String {
        case followSource = "FollowSource", image = "Image", file = "File"
    }

    private enum ContentTypeV1: String {
        case any = "Any", text = "Text", image = "Image", files = "Files"
    }

    private func validateWorkflow(_ raw: Any, path: String) throws {
        let workflow = try MigrationJSON.object(
            raw,
            path: path,
            required: ["version", "id", "name", "enabled", "shortcut", "steps"],
            optional: ["input_type"]
        )
        let version = try MigrationJSON.uint64(workflow["version"], path: path + ".version")
        guard version == 1 || version == 2 else {
            throw MigrationError.unsupportedConversion("unsupported workflow version at \(path)")
        }
        let id = try MigrationJSON.string(workflow["id"], path: path + ".id")
        guard (1...128).contains(id.utf8.count) else {
            throw MigrationError.unsupportedConversion("invalid workflow id at \(path)")
        }
        let name = try MigrationJSON.string(workflow["name"], path: path + ".name")
        guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, name.count <= 80 else {
            throw MigrationError.unsupportedConversion("invalid workflow name at \(path)")
        }
        _ = try MigrationJSON.bool(workflow["enabled"], path: path + ".enabled")
        if let shortcut = workflow["shortcut"], !MigrationJSON.isNull(shortcut) {
            try validateShortcut(shortcut, path: path + ".shortcut")
        }
        if let inputType = workflow["input_type"], !MigrationJSON.isNull(inputType) {
            _ = try MigrationJSON.enumeration(
                inputType, path: path + ".input_type", as: ContentTypeV1.self
            )
        }
        let steps = try MigrationJSON.array(workflow["steps"], path: path + ".steps")
        guard (1...32).contains(steps.count) else {
            throw MigrationError.unsupportedConversion("workflow must contain 1...32 steps at \(path)")
        }
        for (index, rawStep) in steps.enumerated() {
            try validateStep(rawStep, path: "\(path).steps[\(index)]")
        }
    }

    private func validateStep(_ raw: Any, path: String) throws {
        let step = try MigrationJSON.object(
            raw,
            path: path,
            required: [
                "kind", "quality", "target_bytes", "max_edge", "scale_percent",
                "format", "shortcut_id", "shortcut_name", "output_shape",
            ],
            optional: ["find", "replacement", "prefix", "suffix", "shortcut_output"]
        )
        _ = try MigrationJSON.enumeration(step["kind"], path: path + ".kind", as: WorkflowStepKindV1.self)
        _ = try MigrationJSON.uint64(step["quality"], path: path + ".quality", maximum: 255)
        try MigrationJSON.optionalUInt64(step["target_bytes"], path: path + ".target_bytes")
        try MigrationJSON.optionalUInt64(step["max_edge"], path: path + ".max_edge")
        try MigrationJSON.optionalUInt64(step["scale_percent"], path: path + ".scale_percent")
        _ = try MigrationJSON.enumeration(step["format"], path: path + ".format", as: ImageFormatV1.self)
        _ = try MigrationJSON.string(step["shortcut_id"], path: path + ".shortcut_id")
        _ = try MigrationJSON.string(step["shortcut_name"], path: path + ".shortcut_name")
        _ = try MigrationJSON.enumeration(
            step["output_shape"], path: path + ".output_shape", as: OutputShapeV1.self
        )
        for key in ["find", "replacement", "prefix", "suffix"] {
            if let value = step[key] {
                _ = try MigrationJSON.string(value, path: path + "." + key)
            }
        }
        if let output = step["shortcut_output"], !MigrationJSON.isNull(output) {
            _ = try MigrationJSON.enumeration(
                output, path: path + ".shortcut_output", as: ContentTypeV1.self
            )
        }
    }

    private func validateShortcut(_ raw: Any, path: String) throws {
        let shortcut = try MigrationJSON.object(
            raw, path: path, required: ["key_code", "modifiers"]
        )
        _ = try MigrationJSON.uint64(shortcut["key_code"], path: path + ".key_code", maximum: 65_535)
        _ = try MigrationJSON.uint64(shortcut["modifiers"], path: path + ".modifiers")
    }

    private func validateRule(_ raw: Any, path: String) throws {
        let rule = try MigrationJSON.object(
            raw,
            path: path,
            required: [
                "id", "enabled", "sender_id", "target_id", "content_type",
                "workflow_id", "position",
            ]
        )
        for key in ["id", "sender_id", "target_id", "workflow_id"] {
            _ = try MigrationJSON.string(rule[key], path: path + "." + key)
        }
        _ = try MigrationJSON.bool(rule["enabled"], path: path + ".enabled")
        _ = try MigrationJSON.enumeration(
            rule["content_type"], path: path + ".content_type", as: ContentTypeV1.self
        )
        _ = try MigrationJSON.uint64(
            rule["position"], path: path + ".position", maximum: UInt64(UInt32.max)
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
        let double = number.doubleValue
        // 2^64 is the first Double that cannot be represented by UInt64.  Use an
        // exclusive bound to avoid a trap on a hostile JSON integer.
        let upperExclusive = maximum == UInt64.max
            ? 18_446_744_073_709_551_616.0
            : Double(maximum) + 1
        guard double >= 0, double.rounded(.towardZero) == double, double < upperExclusive else {
            throw MigrationError.unsupportedConversion("integer out of range at \(path)")
        }
        return UInt64(double)
    }

    static func optionalUInt64(_ value: Any?, path: String) throws {
        if let value, !isNull(value) {
            _ = try uint64(value, path: path)
        }
    }

    static func enumeration<T: RawRepresentable>(
        _ value: Any?, path: String, as type: T.Type
    ) throws -> T where T.RawValue == String {
        let string = try string(value, path: path)
        guard let parsed = T(rawValue: string) else {
            throw MigrationError.unsupportedConversion("unknown value \(string) at \(path)")
        }
        return parsed
    }

    static func isNull(_ value: Any?) -> Bool {
        guard let value else { return true }
        return value is NSNull
    }

    static func envelope(kind: String, source: String, key: String, value: Any) throws -> Data {
        let document: [String: Any] = [
            "schema": "deskfuse.migration.v1-preserved",
            "kind": kind,
            "source": source,
            "activated": false,
            "requiresUserConfirmation": true,
            key: value,
        ]
        do {
            return try JSONSerialization.data(
                withJSONObject: document, options: [.prettyPrinted, .sortedKeys]
            )
        } catch {
            throw MigrationError.unsupportedConversion("could not encode the preserved document")
        }
    }
}
