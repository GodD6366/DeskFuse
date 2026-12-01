import CryptoKit
import Foundation

public struct LegacyMouseConversion: Sendable {
    /// `nil` when no v1 binding has a v2 representation.
    public let profile: MouseProfile?
    public let v1Enabled: Bool?
    public let revisionAuthor: String?
    public let blocked: [LegacyMigrationBlockedItem]
    public let fieldMappings: [LegacyFieldMapping]
    public let issues: [MigrationConversionIssue]
    public let isPartial: Bool

    init(
        profile: MouseProfile?,
        v1Enabled: Bool?,
        revisionAuthor: String?,
        blocked: [LegacyMigrationBlockedItem],
        fieldMappings: [LegacyFieldMapping],
        issues: [MigrationConversionIssue],
        isPartial: Bool
    ) {
        self.profile = profile
        self.v1Enabled = v1Enabled
        self.revisionAuthor = revisionAuthor
        self.blocked = blocked
        self.fieldMappings = fieldMappings
        self.issues = issues
        self.isPartial = isPartial
    }

    public func reviewOutputs() throws -> [MigrationConvertedOutput] {
        let review = LegacyMouseReviewDocument(
            profile: profile,
            v1Enabled: v1Enabled,
            revisionAuthor: revisionAuthor,
            blocked: blocked,
            fieldMappings: fieldMappings,
            partial: isPartial,
            issues: issues
        )
        let sidecar = LegacyMouseSidecar(
            blocked: blocked,
            fieldMappings: fieldMappings.filter { $0.status != .carried },
            issues: issues
        )
        return [
            try MigrationConvertedOutput(
                relativePath: MigrationRelativePath("migration/v2-mouse-profile.review.json"),
                data: try LegacyV1JSON.encode(review)
            ),
            try MigrationConvertedOutput(
                relativePath: MigrationRelativePath("migration/v1-mouse-sidecar.json"),
                data: try LegacyV1JSON.encode(sidecar)
            ),
        ]
    }

    public func conversionResult() throws -> MigrationConversionResult {
        guard profile != nil else {
            return try MigrationConversionResult(outputs: [], issues: issues, activation: .backupOnly)
        }
        return try MigrationConversionResult(
            outputs: try reviewOutputs(),
            issues: issues,
            activation: .stagedForUserReview
        )
    }

    /// Returns the profile only after v2 validation.  Persisting it and turning
    /// on local Divert/HID capture remain explicit caller actions.
    public func activate(allowPartial: Bool = false) throws -> MouseProfile {
        if isPartial, !allowPartial {
            throw MigrationError.unsupportedConversion(
                "this mouse conversion is partial; review blocked bindings and pass allowPartial"
            )
        }
        guard let profile else {
            throw MigrationError.unsupportedConversion(
                "no v1 mouse binding has a v2 representation; nothing can be activated"
            )
        }
        do {
            try profile.validate()
            return profile
        } catch {
            throw MigrationError.unsupportedConversion(
                "converted mouse profile failed v2 validation"
            )
        }
    }
}

public struct LegacyMouseConverter: Sendable {
    public init() {}

    private static let reverseKeyMap: [UInt16: UInt16] = {
        var result: [UInt16: UInt16] = [:]
        for (usage, key) in MacHIDKeyMap.usageToVirtualKey where result[key] == nil {
            result[key] = usage
        }
        return result
    }()

    /// v1 `mouse_settings_v1`: either the bare `{enabled, bindings}` settings or
    /// the engine wrapper `{version, platform, revision, settings}`.
    public func convert(_ data: Data) throws -> LegacyMouseConversion {
        let value = try LegacyV1JSON.parse(data)
        let root = try LegacyV1JSON.object(
            value,
            path: "$",
            required: [],
            optional: ["version", "platform", "revision", "settings", "enabled", "bindings"]
        )
        let settings: [String: Any]
        var version: UInt64 = 1
        var revisionAuthor: String?
        var revisionWasZero = false
        if let wrapped = root["settings"], !LegacyV1JSON.isNull(wrapped) {
            guard Set(root.keys) == ["version", "platform", "revision", "settings"] else {
                throw MigrationError.unsupportedConversion(
                    "mouse document mixes wrapped and bare v1 shapes"
                )
            }
            guard try LegacyV1JSON.uint64(root["version"], path: "$.version") == 1 else {
                throw MigrationError.unsupportedConversion("unsupported mouse document version")
            }
            guard try LegacyV1JSON.string(root["platform"], path: "$.platform") == "macos" else {
                throw MigrationError.unsupportedConversion("unsupported mouse document platform")
            }
            let revision = try LegacyV1JSON.object(
                root["revision"],
                path: "$.revision",
                required: ["counter", "author"]
            )
            let counter = try LegacyV1JSON.uint64(
                revision["counter"], path: "$.revision.counter"
            )
            guard counter < UInt64.max - 1 else {
                throw MigrationError.unsupportedConversion(
                    "v1 mouse revision counter cannot become a v2 profile version"
                )
            }
            revisionWasZero = counter == 0
            version = counter == 0 ? 1 : counter
            revisionAuthor = try LegacyV1JSON.string(
                revision["author"], path: "$.revision.author"
            )
            settings = try LegacyV1JSON.object(
                wrapped,
                path: "$.settings",
                required: ["enabled", "bindings"]
            )
        } else {
            guard Set(root.keys) == ["enabled", "bindings"] else {
                throw MigrationError.unsupportedConversion("unrecognized bare mouse settings shape")
            }
            settings = root
        }

        let enabled = try LegacyV1JSON.bool(settings["enabled"], path: "$.settings.enabled")
        let rawBindings = try LegacyV1JSON.array(
            settings["bindings"], path: "$.settings.bindings"
        )
        guard rawBindings.count <= 64 else {
            throw MigrationError.unsupportedConversion("v1 mouse settings contain more than 64 bindings")
        }

        var blocked: [LegacyMigrationBlockedItem] = []
        var mappings: [LegacyFieldMapping] = []
        var issues: [MigrationConversionIssue] = []
        var partial = false
        var global: [MouseControlMapping] = []
        var usedControls = Set<UInt16>()
        if revisionWasZero {
            issues.append(MigrationConversionIssue(
                field: "revision.counter",
                severity: .note,
                reason: "v1 revision counter 0 was raised to the v2 minimum profile version 1"
            ))
        }

        mappings.append(contentsOf: [
            LegacyFieldMapping(
                source: "bindings[].button",
                target: "MouseControlMapping.controlID",
                status: .carriedWithNote,
                reason: "the v1 primary button (0) uses the reserved v2 standard primary control ID"
            ),
            LegacyFieldMapping(
                source: "bindings[].modifiers",
                target: nil,
                status: .partial,
                reason: "v2 has no modifier dimension on a mouse control; only the v1 modifier-free default is expressible"
            ),
            LegacyFieldMapping(
                source: "bindings[].action.kind=disabled",
                target: "MouseActionIntent.none",
                status: .carried
            ),
            LegacyFieldMapping(
                source: "bindings[].action.kind=mouse",
                target: "MouseActionIntent.mouseButton",
                status: .carried
            ),
            LegacyFieldMapping(
                source: "bindings[].action.kind=shortcut",
                target: "MouseActionIntent.keyChord / semantic intent",
                status: .partial,
                reason: "v2 key chords cannot carry modifier usages; exact Command-C/V/X/A/Z/F/S chords map to their semantic v2 intents, other chords stay unsupported"
            ),
            LegacyFieldMapping(
                source: "enabled",
                target: nil,
                status: .unsupported,
                reason: "v2 profiles are declarative; local capture/Divert stays off until a person turns it on"
            ),
            LegacyFieldMapping(
                source: "revision",
                target: "MouseProfile.version",
                status: .carriedWithNote,
                reason: "the v1 counter becomes the profile version; zero is raised to the v2 minimum of 1"
            ),
        ])

        let parsedBindings = try rawBindings.enumerated().map { index, raw in
            try parseBinding(raw, path: "$.settings.bindings[\(index)]")
        }
        for binding in parsedBindings.sorted(by: {
            $0.button == $1.button ? $0.modifiers < $1.modifiers : $0.button < $1.button
        }) {
            let path = "$.settings.bindings[button=\(binding.button),modifiers=\(binding.modifiers)]"
            guard binding.modifiers == 0 else {
                partial = true
                block(
                    path,
                    "v1 binding applies to modified clicks; v2 MouseControlMapping has no modifier dimension",
                    severity: .unsupported,
                    blocked: &blocked,
                    mappings: &mappings,
                    issues: &issues
                )
                continue
            }
            guard binding.button >= 0, binding.button <= Int(UInt16.max), binding.button != Int(StandardMouseControl.primaryID) else {
                partial = true
                block(
                    path,
                    "v1 button \(binding.button) has no distinct v2 control id",
                    severity: .unsupported,
                    blocked: &blocked,
                    mappings: &mappings,
                    issues: &issues
                )
                continue
            }
            let controlID = binding.button == 0 ? StandardMouseControl.primaryID : UInt16(binding.button)
            guard usedControls.insert(controlID).inserted else {
                partial = true
                block(
                    path,
                    "duplicate v1 binding for control \(controlID)",
                    severity: .unsupported,
                    blocked: &blocked,
                    mappings: &mappings,
                    issues: &issues
                )
                continue
            }
            do {
                let action = try Self.mapAction(binding.action, path: path + ".action")
                global.append(MouseControlMapping(controlID: controlID, action: action))
            } catch let error as MigrationError {
                partial = true
                if case .unsupportedConversion(let reason) = error {
                    block(
                        path + ".action",
                        reason,
                        severity: .unsupported,
                        blocked: &blocked,
                        mappings: &mappings,
                        issues: &issues
                    )
                } else {
                    throw error
                }
            }
        }

        var profile: MouseProfile?
        if !global.isEmpty {
            let identifier = Self.deterministicProfileID(
                data: try Self.canonicalDocumentData(
                    enabled: enabled,
                    version: version,
                    revisionAuthor: revisionAuthor,
                    bindings: parsedBindings
                )
            )
            do {
                profile = try MouseProfile(
                    id: identifier,
                    version: version,
                    name: "v1 鼠标映射",
                    global: global
                )
            } catch {
                throw MigrationError.unsupportedConversion(
                    "converted mouse mappings failed v2 profile validation"
                )
            }
        } else if !parsedBindings.isEmpty {
            partial = true
        }

        issues.append(MigrationConversionIssue(
            field: "enabled",
            severity: .note,
            reason: "v1 enabled=\(enabled) is not carried; the v2 profile stays inactive until a person opts in"
        ))
        return LegacyMouseConversion(
            profile: profile,
            v1Enabled: enabled,
            revisionAuthor: revisionAuthor,
            blocked: blocked,
            fieldMappings: mappings,
            issues: issues,
            isPartial: partial
        )
    }

    // MARK: - Bindings

    fileprivate struct ParsedBinding {
        let button: Int
        let modifiers: UInt64
        let action: ParsedAction
    }

    fileprivate enum ParsedAction {
        case disabled
        case mouse(button: Int)
        case shortcut(keyCode: UInt16, modifiers: UInt64)
    }

    private func parseBinding(_ raw: Any?, path: String) throws -> ParsedBinding {
        let binding = try LegacyV1JSON.object(
            raw,
            path: path,
            required: ["button", "modifiers", "action"]
        )
        let button = try LegacyV1JSON.uint64(
            binding["button"], path: path + ".button", maximum: 255
        )
        let modifiers = try LegacyV1JSON.uint64(
            binding["modifiers"], path: path + ".modifiers"
        )
        let actionObject = try LegacyV1JSON.object(
            binding["action"],
            path: path + ".action",
            required: ["kind"],
            optional: ["button", "key_code", "modifiers"]
        )
        let kind = try LegacyV1JSON.string(actionObject["kind"], path: path + ".action.kind")
        let action: ParsedAction
        switch kind {
        case "disabled":
            guard Set(actionObject.keys) == ["kind"] else {
                throw MigrationError.unsupportedConversion(
                    "unexpected fields on a disabled mouse action at \(path)"
                )
            }
            action = .disabled
        case "mouse":
            guard Set(actionObject.keys) == ["kind", "button"] else {
                throw MigrationError.unsupportedConversion(
                    "unexpected fields on a mouse action at \(path)"
                )
            }
            let pressed = try LegacyV1JSON.uint64(
                actionObject["button"], path: path + ".action.button", maximum: 255
            )
            action = .mouse(button: Int(pressed))
        case "shortcut":
            guard Set(actionObject.keys) == ["kind", "key_code", "modifiers"] else {
                throw MigrationError.unsupportedConversion(
                    "unexpected fields on a shortcut action at \(path)"
                )
            }
            let keyCode = try LegacyV1JSON.uint64(
                actionObject["key_code"], path: path + ".action.key_code", maximum: UInt64(UInt16.max)
            )
            let chordModifiers = try LegacyV1JSON.uint64(
                actionObject["modifiers"], path: path + ".action.modifiers"
            )
            action = .shortcut(keyCode: UInt16(keyCode), modifiers: chordModifiers)
        default:
            throw MigrationError.unsupportedConversion("unknown mouse action kind \(kind)")
        }
        return ParsedBinding(button: Int(button), modifiers: modifiers, action: action)
    }

    private static func mapAction(_ action: ParsedAction, path: String) throws -> MouseActionIntent {
        switch action {
        case .disabled:
            return .none
        case let .mouse(button):
            guard button < 32 else {
                throw MigrationError.unsupportedConversion(
                    "v1 action injects mouse button \(button); v2 accepts fewer than 32"
                )
            }
            return .mouseButton(UInt8(button))
        case let .shortcut(keyCode, modifiers):
            let knownMask: UInt64 = 0x20000 | 0x40000 | 0x80000 | 0x100000
            guard modifiers & ~knownMask == 0 else {
                throw MigrationError.unsupportedConversion(
                    "v1 shortcut uses modifier flags v2 cannot express"
                )
            }
            if let semantic = semanticIntent(keyCode: keyCode, modifiers: modifiers) {
                return semantic
            }
            guard modifiers == 0 else {
                throw MigrationError.unsupportedConversion(
                    "v1 shortcut is a modified chord; v2 keyChord does not accept modifier usages"
                )
            }
            guard let usage = Self.reverseKeyMap[keyCode] else {
                throw MigrationError.unsupportedConversion(
                    "v1 shortcut key code \(keyCode) has no HID usage"
                )
            }
            return .keyChord([usage])
        }
    }

    private static func semanticIntent(keyCode: UInt16, modifiers: UInt64) -> MouseActionIntent? {
        let command: UInt64 = 0x100000
        let shift: UInt64 = 0x20000
        switch (keyCode, modifiers) {
        case (8, command): return .copy
        case (9, command): return .paste
        case (7, command): return .cut
        case (0, command): return .selectAll
        case (6, command): return .undo
        case (6, command | shift): return .redo
        case (3, command): return .find
        case (1, command): return .save
        default: return nil
        }
    }

    private static func canonicalDocumentData(
        enabled: Bool,
        version: UInt64,
        revisionAuthor: String?,
        bindings: [ParsedBinding]
    ) throws -> Data {
        let canonical = V1MouseCanonical(
            enabled: enabled,
            version: version,
            revisionAuthor: revisionAuthor,
            bindings: bindings.sorted(by: { left, right in
                if left.button != right.button { return left.button < right.button }
                if left.modifiers != right.modifiers { return left.modifiers < right.modifiers }
                return left.canonicalDescription < right.canonicalDescription
            }).map(\.canonicalDescription)
        )
        return try LegacyV1JSON.encode(canonical, pretty: false)
    }

    private static func deterministicProfileID(data: Data) -> UUID {
        var bytes = Array(SHA256.hash(data: Data("deskfuse-legacy-mouse-profile-v1".utf8) + data).prefix(16))
        bytes[6] = (bytes[6] & 0x0F) | 0x50
        bytes[8] = (bytes[8] & 0x3F) | 0x80
        return UUID(uuid: (
            bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
            bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]
        ))
    }
}

private struct V1MouseCanonical: Encodable {
    let schema = "deskfuse.v1-mouse-settings.v1"
    let enabled: Bool
    let version: UInt64
    let revisionAuthor: String?
    let bindings: [String]
}

extension LegacyMouseConverter.ParsedBinding {
    fileprivate var canonicalDescription: String {
        let actionValue: String
        switch action {
        case .disabled:
            actionValue = "disabled"
        case let .mouse(button):
            actionValue = "mouse:\(button)"
        case let .shortcut(keyCode, modifiers):
            actionValue = "shortcut:\(keyCode):\(modifiers)"
        }
        return "\(button):\(modifiers):\(actionValue)"
    }
}

// MARK: - Documents

private struct LegacyMouseReviewDocument: Encodable {
    let schema = "deskfuse.legacy-migration.review.v1"
    let kind = "mouseProfile"
    let activated = false
    let requiresUserActivation = true
    let profile: MouseProfile?
    let v1Enabled: Bool?
    let revisionAuthor: String?
    let blocked: [LegacyMigrationBlockedItem]
    let fieldMappings: [LegacyFieldMapping]
    let partial: Bool
    let issues: [MigrationConversionIssue]
}

private struct LegacyMouseSidecar: Encodable {
    let schema = "deskfuse.legacy-migration.sidecar.v1"
    let kind = "mouseProfile"
    let activated = false
    let requiresUserActivation = true
    let blocked: [LegacyMigrationBlockedItem]
    let fieldMappings: [LegacyFieldMapping]
    let issues: [MigrationConversionIssue]
}

private func block(
    _ source: String,
    _ reason: String,
    severity: MigrationConversionIssue.Severity,
    blocked: inout [LegacyMigrationBlockedItem],
    mappings: inout [LegacyFieldMapping],
    issues: inout [MigrationConversionIssue]
) {
    blocked.append(LegacyMigrationBlockedItem(source: source, reason: reason, severity: severity))
    mappings.append(LegacyFieldMapping(
        source: source,
        target: nil,
        status: severity == .blocking ? .blocked : .unsupported,
        reason: reason
    ))
    issues.append(MigrationConversionIssue(field: source, severity: severity, reason: reason))
}
