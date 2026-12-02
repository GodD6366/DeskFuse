import Foundation

public enum WorkflowAutomationError: Error, Equatable, Sendable {
    case invalidRule(id: String)
    case invalidConditions
    case invalidAction
    case duplicateRule(id: String)
    case invalidHotKey
    case duplicateHotKey
    case invalidGrant
    case duplicateGrant
    case invalidEvent
    case capacityExceeded
    case corruptStore
    case busy
    case closed
}

public enum WorkflowAutomationLimits {
    public static let maximumRules = 256
    public static let maximumActions = 8
    public static let maximumHotKeys = 128
    public static let maximumGrants = 128
    public static let maximumQueuedRuns = 32
    public static let maximumDepth: UInt32 = 8
    public static let maximumCooldownMilliseconds: UInt32 = 600_000
    public static let defaultCooldownMilliseconds: UInt32 = 1_000
    public static let maximumDocumentBytes = 4 * 1024 * 1024
    public static let eventDeduplicationSeconds: TimeInterval = 1
    public static let publicationEchoSeconds: TimeInterval = 5
    public static let maximumRecentEvents = 512
    public static let maximumDigestBytes = 1024 * 1024
}

public enum WorkflowAutomationDigest {
    /// A short-lived event fingerprint only. It is not a content signature and
    /// must not be used to decide whether clipboard data is trustworthy.
    public static func sha256Hex(_ data: Data) -> String {
        WorkflowCanonical.sha256Hex(data)
    }
}

/// Carbon virtual key codes are intentionally kept in the core model so a rule
/// can be persisted without importing HIToolbox into the workflow engine.
public struct WorkflowHotKeyModifiers: OptionSet, Codable, Hashable, Sendable {
    public let rawValue: UInt32

    public init(rawValue: UInt32) {
        self.rawValue = rawValue
    }

    public static let command = WorkflowHotKeyModifiers(rawValue: 1 << 0)
    public static let shift = WorkflowHotKeyModifiers(rawValue: 1 << 1)
    public static let option = WorkflowHotKeyModifiers(rawValue: 1 << 2)
    public static let control = WorkflowHotKeyModifiers(rawValue: 1 << 3)
    public static let allowed: WorkflowHotKeyModifiers = [.command, .shift, .option, .control]

    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        self.init(rawValue: try container.decode(UInt32.self))
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

public struct WorkflowHotKey: Codable, Hashable, Sendable {
    public let keyCode: UInt32
    public let modifiers: WorkflowHotKeyModifiers

    public init(keyCode: UInt32, modifiers: WorkflowHotKeyModifiers) throws {
        try Self.validate(keyCode: keyCode, modifiers: modifiers)
        self.keyCode = keyCode
        self.modifiers = modifiers
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            keyCode: try container.decode(UInt32.self, forKey: .keyCode),
            modifiers: try container.decode(WorkflowHotKeyModifiers.self, forKey: .modifiers)
        )
    }

    public func validate() throws {
        try Self.validate(keyCode: keyCode, modifiers: modifiers)
    }

    private static func validate(
        keyCode: UInt32,
        modifiers: WorkflowHotKeyModifiers
    ) throws {
        guard keyCode <= UInt32(UInt16.max),
              modifiers.subtracting(.allowed).isEmpty,
              modifiers.contains(.command) || modifiers.contains(.option) || modifiers.contains(.control) else {
            throw WorkflowAutomationError.invalidHotKey
        }
    }

    public var displayName: String {
        keycapTokens.joined()
    }

    public var keycapTokens: [String] {
        var tokens: [String] = []
        if modifiers.contains(.control) { tokens.append("⌃") }
        if modifiers.contains(.option) { tokens.append("⌥") }
        if modifiers.contains(.shift) { tokens.append("⇧") }
        if modifiers.contains(.command) { tokens.append("⌘") }
        tokens.append(Self.keyName(keyCode) ?? "Key \(keyCode)")
        return tokens
    }

    /// Validates a user-recorded global shortcut, returning a localized Chinese
    /// rejection reason if modifiers are missing or the combination is reserved.
    public static func recordedConflictReason(
        keyCode: UInt32,
        modifiers: WorkflowHotKeyModifiers
    ) -> String? {
        guard modifiers.contains(.command) || modifiers.contains(.option) || modifiers.contains(.control) else {
            return "请同时按住 ⌘、⌥ 或 ⌃ 中的至少一个修饰键"
        }
        if keyCode == 0x09 && modifiers == [.command] {
            return "⌘V 保留给系统粘贴，请换一组按键"
        }
        if keyCode == 0x08 && modifiers == [.command] {
            return "⌘C 保留给系统复制，请换一组按键"
        }
        if keyCode == 0x35 && modifiers == [.control, .option, .command] {
            return "⌃⌥⌘Esc 保留给紧急收回，请换一组按键"
        }
        return nil
    }

    private static func keyName(_ code: UInt32) -> String? {
        switch code {
        case 0x00: "A"
        case 0x0B: "B"
        case 0x08: "C"
        case 0x02: "D"
        case 0x0E: "E"
        case 0x03: "F"
        case 0x05: "G"
        case 0x04: "H"
        case 0x22: "I"
        case 0x26: "J"
        case 0x28: "K"
        case 0x25: "L"
        case 0x2E: "M"
        case 0x2D: "N"
        case 0x1F: "O"
        case 0x23: "P"
        case 0x0C: "Q"
        case 0x0F: "R"
        case 0x01: "S"
        case 0x11: "T"
        case 0x20: "U"
        case 0x09: "V"
        case 0x0D: "W"
        case 0x07: "X"
        case 0x10: "Y"
        case 0x06: "Z"
        case 0x1D: "0"
        case 0x12: "1"
        case 0x13: "2"
        case 0x14: "3"
        case 0x15: "4"
        case 0x17: "5"
        case 0x16: "6"
        case 0x1A: "7"
        case 0x1C: "8"
        case 0x19: "9"
        case 0x31: "Space"
        case 0x24: "Return"
        case 0x30: "Tab"
        case 0x35: "Escape"
        case 0x33: "Delete"
        case 0x75: "Forward Delete"
        case 0x7B: "←"
        case 0x7C: "→"
        case 0x7D: "↓"
        case 0x7E: "↑"
        case 0x73: "Home"
        case 0x77: "End"
        case 0x74: "Page Up"
        case 0x79: "Page Down"
        case 0x7A: "F1"
        case 0x78: "F2"
        case 0x63: "F3"
        case 0x76: "F4"
        case 0x60: "F5"
        case 0x61: "F6"
        case 0x62: "F7"
        case 0x64: "F8"
        case 0x65: "F9"
        case 0x6D: "F10"
        case 0x67: "F11"
        case 0x6F: "F12"
        case 0x21: "["
        case 0x1E: "]"
        case 0x27: "'"
        case 0x2B: ","
        case 0x2C: "/"
        case 0x2A: "\\"
        case 0x2F: "."
        case 0x29: ";"
        case 0x18: "="
        case 0x32: "`"
        case 0x1B: "-"
        default: nil
        }
    }
}

public enum WorkflowAutomationTrigger: String, Codable, CaseIterable, Sendable {
    case manual
    case clipboardChange
    case hotKey
    case remote
}

public struct WorkflowAutomationConditions: Codable, Equatable, Sendable {
    /// An empty list means every concrete input type. `.any` explicitly matches
    /// every type as well.
    public var contentTypes: [WorkflowContentType]
    /// Exact bundle identifiers. An empty list means the rule does not restrict
    /// the foreground application.
    public var frontmostBundleIDs: [String]
    public var excludedFrontmostBundleIDs: [String]
    public var maximumInputBytes: Int?

    public init(
        contentTypes: [WorkflowContentType] = [],
        frontmostBundleIDs: [String] = [],
        excludedFrontmostBundleIDs: [String] = [],
        maximumInputBytes: Int? = nil
    ) {
        self.contentTypes = contentTypes
        self.frontmostBundleIDs = frontmostBundleIDs
        self.excludedFrontmostBundleIDs = excludedFrontmostBundleIDs
        self.maximumInputBytes = maximumInputBytes
    }

    public func matches(input: WorkflowAutomationInput, frontmostBundleID: String?) -> Bool {
        if !contentTypes.isEmpty,
           !contentTypes.contains(.any),
           !contentTypes.contains(input.contentType) {
            // Finder 里复制的图片文件按“图片”处理，让图片工作流也能自动触发。
            let imageFiles = input.contentType == .files
                && input.isImageOnly
                && contentTypes.contains(.image)
            guard imageFiles else { return false }
        }
        if let maximumInputBytes, input.byteCount > maximumInputBytes {
            return false
        }
        guard !frontmostBundleIDs.isEmpty || !excludedFrontmostBundleIDs.isEmpty else {
            return true
        }
        guard let frontmostBundleID else { return frontmostBundleIDs.isEmpty }
        let frontmost = frontmostBundleID.trimmingCharacters(in: .whitespacesAndNewlines)
        if excludedFrontmostBundleIDs.contains(where: {
            $0.trimmingCharacters(in: .whitespacesAndNewlines)
                .caseInsensitiveCompare(frontmost) == .orderedSame
        }) {
            return false
        }
        if frontmostBundleIDs.isEmpty { return true }
        return frontmostBundleIDs.contains(where: {
            $0.trimmingCharacters(in: .whitespacesAndNewlines)
                .caseInsensitiveCompare(frontmost) == .orderedSame
        })
    }

    func validate() throws {
        guard contentTypes.count <= WorkflowContentType.allCases.count else {
            throw WorkflowAutomationError.invalidConditions
        }
        try Self.validateBundleIDs(frontmostBundleIDs)
        try Self.validateBundleIDs(excludedFrontmostBundleIDs)
        if let maximumInputBytes,
           maximumInputBytes < 1
               || maximumInputBytes > Int(WorkflowLimits.maximumFileTotalBytes) {
            throw WorkflowAutomationError.invalidConditions
        }
    }

    private static func validateBundleIDs(_ values: [String]) throws {
        guard values.count <= 32 else { throw WorkflowAutomationError.capacityExceeded }
        for value in values {
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty,
                  trimmed.utf8.count <= 256,
                  !trimmed.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
                throw WorkflowAutomationError.invalidConditions
            }
        }
    }
}

/// The only action a rule may perform is running an existing, enabled workflow.
/// Rules never carry shell commands, URLs, keystrokes or shortcut bodies.
public struct WorkflowAutomationAction: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable {
        case runWorkflow
    }

    public var kind: Kind
    public var workflowID: String
    public var outputMode: WorkflowOutputMode

    public init(workflowID: String, outputMode: WorkflowOutputMode = .configured) {
        self.kind = .runWorkflow
        self.workflowID = workflowID
        self.outputMode = outputMode
    }

    func validate() throws {
        guard kind == .runWorkflow,
              WorkflowIdentifierRules.isValid(workflowID) else {
            throw WorkflowAutomationError.invalidAction
        }
    }
}

public struct WorkflowAutomationRule: Codable, Equatable, Sendable {
    public static let currentVersion: UInt32 = 1

    public var version: UInt32
    public var id: String
    public var name: String
    public var isEnabled: Bool
    public var trigger: WorkflowAutomationTrigger
    public var conditions: WorkflowAutomationConditions
    public var actions: [WorkflowAutomationAction]
    public var cooldownMilliseconds: UInt32
    /// Lower values run first. Ties are resolved by the rule identifier.
    public var order: UInt32

    public init(
        id: String,
        name: String,
        trigger: WorkflowAutomationTrigger,
        conditions: WorkflowAutomationConditions = WorkflowAutomationConditions(),
        actions: [WorkflowAutomationAction],
        isEnabled: Bool = false,
        cooldownMilliseconds: UInt32 = WorkflowAutomationLimits.defaultCooldownMilliseconds,
        order: UInt32 = 0
    ) {
        self.version = Self.currentVersion
        self.id = id
        self.name = name
        self.isEnabled = isEnabled
        self.trigger = trigger
        self.conditions = conditions
        self.actions = actions
        self.cooldownMilliseconds = cooldownMilliseconds
        self.order = order
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let version = try container.decodeIfPresent(UInt32.self, forKey: .version) ?? Self.currentVersion
        guard version == Self.currentVersion else {
            throw WorkflowAutomationError.invalidRule(id: "")
        }
        self.init(
            id: try container.decode(String.self, forKey: .id),
            name: try container.decode(String.self, forKey: .name),
            trigger: try container.decode(WorkflowAutomationTrigger.self, forKey: .trigger),
            conditions: try container.decodeIfPresent(
                WorkflowAutomationConditions.self,
                forKey: .conditions
            ) ?? WorkflowAutomationConditions(),
            actions: try container.decode([WorkflowAutomationAction].self, forKey: .actions),
            isEnabled: try container.decodeIfPresent(Bool.self, forKey: .isEnabled) ?? false,
            cooldownMilliseconds: try container.decodeIfPresent(
                UInt32.self,
                forKey: .cooldownMilliseconds
            ) ?? WorkflowAutomationLimits.defaultCooldownMilliseconds,
            order: try container.decodeIfPresent(UInt32.self, forKey: .order) ?? 0
        )
    }

    public func validate() throws {
        guard version == Self.currentVersion,
              WorkflowIdentifierRules.isValid(id),
              !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              name.count <= WorkflowLimits.maximumNameCharacters,
              name.utf8.count <= 1024,
              (1...WorkflowAutomationLimits.maximumActions).contains(actions.count),
              cooldownMilliseconds <= WorkflowAutomationLimits.maximumCooldownMilliseconds else {
            throw WorkflowAutomationError.invalidRule(id: id)
        }
        try conditions.validate()
        for action in actions { try action.validate() }
    }

    /// Import and remote receive always come back disabled. A person must
    /// explicitly enable the rule on this Mac.
    public func importedCopy() -> WorkflowAutomationRule {
        var copy = self
        copy.isEnabled = false
        return copy
    }
}

public struct WorkflowAutomationHotKeyBinding: Codable, Equatable, Sendable {
    public static let currentVersion: UInt32 = 1

    public var version: UInt32
    public var id: String
    public var ruleID: String
    public var hotKey: WorkflowHotKey
    public var isEnabled: Bool

    public init(
        id: String,
        ruleID: String,
        hotKey: WorkflowHotKey,
        isEnabled: Bool = true
    ) throws {
        guard WorkflowIdentifierRules.isValid(id),
              WorkflowIdentifierRules.isValid(ruleID) else {
            throw WorkflowAutomationError.invalidHotKey
        }
        self.version = Self.currentVersion
        self.id = id
        self.ruleID = ruleID
        self.hotKey = hotKey
        self.isEnabled = isEnabled
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let version = try container.decodeIfPresent(UInt32.self, forKey: .version) ?? Self.currentVersion
        guard version == Self.currentVersion else {
            throw WorkflowAutomationError.invalidHotKey
        }
        try self.init(
            id: try container.decode(String.self, forKey: .id),
            ruleID: try container.decode(String.self, forKey: .ruleID),
            hotKey: try container.decode(WorkflowHotKey.self, forKey: .hotKey),
            isEnabled: try container.decodeIfPresent(Bool.self, forKey: .isEnabled) ?? true
        )
    }

    public func validate() throws {
        guard version == Self.currentVersion,
              WorkflowIdentifierRules.isValid(id),
              WorkflowIdentifierRules.isValid(ruleID) else {
            throw WorkflowAutomationError.invalidHotKey
        }
        try hotKey.validate()
    }
}

/// A grant is local process state. It is never exported, synchronized or
/// included in an imported rule document.
public struct WorkflowAutomationRemoteGrant: Codable, Equatable, Sendable {
    public static let currentVersion: UInt32 = 1

    public var version: UInt32
    public var id: String
    public var peerID: String
    public var sessionID: String
    public var generation: UInt64
    public var ruleIDs: [String]
    public var issuedAt: Date
    public var expiresAt: Date?

    public init(
        id: String = UUID().uuidString.lowercased(),
        peerID: String,
        sessionID: String,
        generation: UInt64,
        ruleIDs: [String],
        issuedAt: Date = Date(),
        expiresAt: Date? = nil
    ) throws {
        let normalizedRules = Array(Set(ruleIDs)).sorted { $0.utf8.lexicographicallyPrecedes($1.utf8) }
        try Self.validate(
            id: id,
            peerID: peerID,
            sessionID: sessionID,
            generation: generation,
            ruleIDs: normalizedRules,
            issuedAt: issuedAt,
            expiresAt: expiresAt
        )
        self.version = Self.currentVersion
        self.id = id
        self.peerID = peerID
        self.sessionID = sessionID
        self.generation = generation
        self.ruleIDs = normalizedRules
        self.issuedAt = issuedAt
        self.expiresAt = expiresAt
    }

    public func validate() throws {
        let normalized = Array(Set(ruleIDs)).sorted { $0.utf8.lexicographicallyPrecedes($1.utf8) }
        guard normalized == ruleIDs else { throw WorkflowAutomationError.invalidGrant }
        try Self.validate(
            id: id,
            peerID: peerID,
            sessionID: sessionID,
            generation: generation,
            ruleIDs: ruleIDs,
            issuedAt: issuedAt,
            expiresAt: expiresAt
        )
    }

    private static func validate(
        id: String,
        peerID: String,
        sessionID: String,
        generation: UInt64,
        ruleIDs: [String],
        issuedAt: Date,
        expiresAt: Date?
    ) throws {
        guard WorkflowIdentifierRules.isValid(id),
              WorkflowIdentifierRules.isValid(peerID),
              WorkflowIdentifierRules.isValid(sessionID),
              generation > 0,
              !ruleIDs.isEmpty,
              ruleIDs.count <= WorkflowAutomationLimits.maximumRules,
              ruleIDs.allSatisfy(WorkflowIdentifierRules.isValid),
              expiresAt.map({ $0 > issuedAt }) ?? true else {
            throw WorkflowAutomationError.invalidGrant
        }
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let version = try container.decodeIfPresent(UInt32.self, forKey: .version) ?? Self.currentVersion
        guard version == Self.currentVersion else {
            throw WorkflowAutomationError.invalidGrant
        }
        try self.init(
            id: try container.decode(String.self, forKey: .id),
            peerID: try container.decode(String.self, forKey: .peerID),
            sessionID: try container.decode(String.self, forKey: .sessionID),
            generation: try container.decode(UInt64.self, forKey: .generation),
            ruleIDs: try container.decode([String].self, forKey: .ruleIDs),
            issuedAt: try container.decode(Date.self, forKey: .issuedAt),
            expiresAt: try container.decodeIfPresent(Date.self, forKey: .expiresAt)
        )
    }

    public func isValid(
        peerID: String,
        sessionID: String,
        generation: UInt64,
        ruleID: String,
        at date: Date
    ) -> Bool {
        guard self.peerID == peerID,
              self.sessionID == sessionID,
              self.generation == generation,
              ruleIDs.contains(ruleID), date >= issuedAt else {
            return false
        }
        return expiresAt.map { date < $0 } ?? true
    }
}

public struct WorkflowAutomationOrigin: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, CaseIterable, Sendable {
        case manual
        case clipboardChange
        case hotKey
        case remote
    }

    public var kind: Kind
    public var peerID: String?
    public var sessionID: String?
    public var grantGeneration: UInt64?
    public var hotKeyBindingID: String?
    public var clipboardGeneration: Int?
    /// The automation run whose published output caused this event. A nil value
    /// means the event originated outside the automation engine.
    public var causedByRunID: UUID?
    public var depth: UInt32

    public init(
        kind: Kind,
        peerID: String? = nil,
        sessionID: String? = nil,
        grantGeneration: UInt64? = nil,
        hotKeyBindingID: String? = nil,
        clipboardGeneration: Int? = nil,
        causedByRunID: UUID? = nil,
        depth: UInt32 = 0
    ) {
        self.kind = kind
        self.peerID = peerID
        self.sessionID = sessionID
        self.grantGeneration = grantGeneration
        self.hotKeyBindingID = hotKeyBindingID
        self.clipboardGeneration = clipboardGeneration
        self.causedByRunID = causedByRunID
        self.depth = depth
    }

    func validate() throws {
        // One extra step is accepted so the engine can report a policy
        // `depthExceeded` skip instead of treating the event as malformed.
        guard depth <= WorkflowAutomationLimits.maximumDepth + 1 else {
            throw WorkflowAutomationError.invalidEvent
        }
        switch kind {
        case .manual:
            guard peerID == nil, sessionID == nil, grantGeneration == nil,
                  hotKeyBindingID == nil, clipboardGeneration == nil else {
                throw WorkflowAutomationError.invalidEvent
            }
        case .clipboardChange:
            guard peerID == nil, sessionID == nil, grantGeneration == nil,
                  hotKeyBindingID == nil,
                  clipboardGeneration.map({ $0 >= 0 }) ?? false else {
                throw WorkflowAutomationError.invalidEvent
            }
        case .hotKey:
            guard peerID == nil, sessionID == nil, grantGeneration == nil,
                  clipboardGeneration == nil,
                  let hotKeyBindingID,
                  WorkflowIdentifierRules.isValid(hotKeyBindingID) else {
                throw WorkflowAutomationError.invalidEvent
            }
        case .remote:
            guard hotKeyBindingID == nil, clipboardGeneration == nil,
                  let peerID, WorkflowIdentifierRules.isValid(peerID),
                  let sessionID, WorkflowIdentifierRules.isValid(sessionID),
                  let grantGeneration, grantGeneration > 0 else {
                throw WorkflowAutomationError.invalidEvent
            }
        }
    }
}

public struct WorkflowAutomationInput: Codable, Equatable, Sendable {
    public var contentType: WorkflowContentType
    public var byteCount: Int
    /// Optional SHA-256 of the exact input. It is used only for short-lived
    /// echo detection, never as an authorization or content-integrity claim.
    public var digest: String?
    /// 仅对 `.files` 有意义：复制的全是图片文件（例如在 Finder 里复制了一张图片）。
    /// 这类输入与“图片”规则等价，但仍保持 `.files` 类型，不影响文件类工作流。
    public var isImageOnly: Bool

    public init(
        contentType: WorkflowContentType,
        byteCount: Int,
        digest: String? = nil,
        isImageOnly: Bool = false
    ) {
        self.contentType = contentType
        self.byteCount = byteCount
        self.digest = digest
        self.isImageOnly = isImageOnly
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            contentType: try container.decode(WorkflowContentType.self, forKey: .contentType),
            byteCount: try container.decode(Int.self, forKey: .byteCount),
            digest: try container.decodeIfPresent(String.self, forKey: .digest),
            isImageOnly: try container.decodeIfPresent(Bool.self, forKey: .isImageOnly) ?? false
        )
    }

    /// 全部是普通图片文件（不含文件夹）时为 true。
    public static func areAllImageFiles(_ urls: [URL]) -> Bool {
        guard !urls.isEmpty else { return false }
        return urls.allSatisfy { url in
            guard WorkflowNames.isImageExtension(url.lastPathComponent) else { return false }
            let isDirectory = (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory
            return isDirectory != true
        }
    }

    func validate() throws {
        guard contentType != .any,
              byteCount >= 0,
              byteCount <= Int(WorkflowLimits.maximumFileTotalBytes) else {
            throw WorkflowAutomationError.invalidEvent
        }
        if let digest {
            guard digest.count == 64,
                  digest.utf8.allSatisfy({
                      ($0 >= 48 && $0 <= 57) || ($0 >= 97 && $0 <= 102)
                  }) else {
                throw WorkflowAutomationError.invalidEvent
            }
        }
    }
}

public struct WorkflowAutomationEvent: Sendable {
    public let id: UUID
    public let origin: WorkflowAutomationOrigin
    public let frontmostBundleID: String?
    public let input: WorkflowAutomationInput

    public init(
        id: UUID = UUID(),
        origin: WorkflowAutomationOrigin,
        frontmostBundleID: String?,
        input: WorkflowAutomationInput
    ) {
        self.id = id
        self.origin = origin
        self.frontmostBundleID = frontmostBundleID
        self.input = input
    }

    func validate() throws {
        try origin.validate()
        try input.validate()
        if let frontmostBundleID {
            guard !frontmostBundleID.isEmpty,
                  frontmostBundleID.utf8.count <= 256,
                  !frontmostBundleID.unicodeScalars.contains(where: {
                      CharacterSet.controlCharacters.contains($0)
                  }) else {
                throw WorkflowAutomationError.invalidEvent
            }
        }
    }
}

public struct WorkflowAutomationActivation: Identifiable, Equatable, Sendable {
    public let eventID: UUID
    public let runID: UUID
    public let ruleID: String
    public let ruleName: String
    public let origin: WorkflowAutomationOrigin
    public let frontmostBundleID: String?
    public let input: WorkflowAutomationInput
    public let actions: [WorkflowAutomationAction]
    public let depth: UInt32
    public let enqueuedAt: Date

    public var id: UUID { runID }

    public init(
        eventID: UUID,
        runID: UUID,
        ruleID: String,
        ruleName: String,
        origin: WorkflowAutomationOrigin,
        frontmostBundleID: String?,
        input: WorkflowAutomationInput,
        actions: [WorkflowAutomationAction],
        depth: UInt32,
        enqueuedAt: Date
    ) {
        self.eventID = eventID
        self.runID = runID
        self.ruleID = ruleID
        self.ruleName = ruleName
        self.origin = origin
        self.frontmostBundleID = frontmostBundleID
        self.input = input
        self.actions = actions
        self.depth = depth
        self.enqueuedAt = enqueuedAt
    }
}

public struct WorkflowAutomationSkip: Equatable, Sendable {
    public enum Reason: String, Equatable, Sendable {
        case notTargeted
        case disabled
        case triggerMismatch
        case conditionsNotMatched
        case cooldown
        case remoteUnauthorized
        case missingHotKeyBinding
        case duplicateEvent
        case alreadyQueued
        case queueFull
        case depthExceeded
        case echoSuppressed
        case staleClipboard
        case noMatchingRule
        case duplicateRuleID
        case invalidRule
    }

    public let ruleID: String?
    public let reason: Reason
    public let detail: String?

    public init(ruleID: String? = nil, reason: Reason, detail: String? = nil) {
        self.ruleID = ruleID
        self.reason = reason
        self.detail = detail
    }
}

public struct WorkflowAutomationAdmission: Equatable, Sendable {
    public let eventID: UUID
    public let activations: [WorkflowAutomationActivation]
    public let skips: [WorkflowAutomationSkip]

    public var accepted: Bool { !activations.isEmpty }

    public init(
        eventID: UUID,
        activations: [WorkflowAutomationActivation],
        skips: [WorkflowAutomationSkip]
    ) {
        self.eventID = eventID
        self.activations = activations
        self.skips = skips
    }
}

public struct WorkflowAutomationDiagnostic: Equatable, Sendable {
    public enum Kind: String, Equatable, Sendable {
        case missingHotKeyBinding
        case missingRemoteGrant
        case invalidRule
    }

    public let ruleID: String?
    public let kind: Kind
    public let message: String

    public init(ruleID: String?, kind: Kind, message: String) {
        self.ruleID = ruleID
        self.kind = kind
        self.message = message
    }
}

public struct WorkflowAutomationCausation: Equatable, Sendable {
    public let runID: UUID
    public let ruleID: String
    public let depth: UInt32

    public init(runID: UUID, ruleID: String, depth: UInt32) {
        self.runID = runID
        self.ruleID = ruleID
        self.depth = depth
    }
}

public enum WorkflowAutomationRunOutcome: Equatable, Sendable {
    case completed(actionCount: Int)
    case cancelled(actionIndex: Int?)
    case failed(actionIndex: Int?, message: String)
}

public enum WorkflowAutomationActivity: Equatable, Sendable {
    case started
    case stopped
    case activated(WorkflowAutomationActivation)
    case actionStarted(runID: UUID, ruleID: String, actionIndex: Int, workflowID: String)
    case actionCompleted(
        runID: UUID,
        ruleID: String,
        actionIndex: Int,
        workflowID: String,
        executedStepCount: Int
    )
    case completed(runID: UUID, ruleID: String, actionCount: Int)
    case cancelled(runID: UUID, ruleID: String, actionIndex: Int?)
    case failed(runID: UUID, ruleID: String, actionIndex: Int?, message: String)
    case skipped(WorkflowAutomationSkip)
    case diagnostic(WorkflowAutomationDiagnostic)
    case hotKeyConflict(ruleID: String, hotKey: WorkflowHotKey, message: String)
    case error(String)
}

public struct WorkflowAutomationExchange: Codable, Equatable, Sendable {
    public static let currentVersion: UInt32 = 1

    public var version: UInt32
    public var rules: [WorkflowAutomationRule]

    public init(rules: [WorkflowAutomationRule]) throws {
        guard rules.count <= WorkflowAutomationLimits.maximumRules else {
            throw WorkflowAutomationError.capacityExceeded
        }
        var ids = Set<String>()
        for rule in rules {
            try rule.validate()
            guard ids.insert(rule.id).inserted else {
                throw WorkflowAutomationError.duplicateRule(id: rule.id)
            }
        }
        self.version = Self.currentVersion
        self.rules = rules
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let version = try container.decodeIfPresent(UInt32.self, forKey: .version) ?? Self.currentVersion
        guard version == Self.currentVersion else {
            throw WorkflowAutomationError.invalidRule(id: "")
        }
        try self.init(rules: try container.decode([WorkflowAutomationRule].self, forKey: .rules))
    }
}

public struct WorkflowAutomationImportResult: Equatable, Sendable {
    public let imported: [WorkflowAutomationRule]
    public let skipped: [WorkflowAutomationSkip]

    public init(imported: [WorkflowAutomationRule], skipped: [WorkflowAutomationSkip]) {
        self.imported = imported
        self.skipped = skipped
    }
}

public struct WorkflowAutomationDocument: Codable, Equatable, Sendable {
    public static let currentVersion: UInt32 = 1

    public var version: UInt32
    public var rules: [WorkflowAutomationRule]
    public var hotKeys: [WorkflowAutomationHotKeyBinding]
    public var grants: [WorkflowAutomationRemoteGrant]

    public init() {
        self.version = Self.currentVersion
        self.rules = []
        self.hotKeys = []
        self.grants = []
    }

    public init(
        rules: [WorkflowAutomationRule],
        hotKeys: [WorkflowAutomationHotKeyBinding],
        grants: [WorkflowAutomationRemoteGrant]
    ) throws {
        self.version = Self.currentVersion
        self.rules = rules
        self.hotKeys = hotKeys
        self.grants = grants
        try validate()
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let version = try container.decodeIfPresent(UInt32.self, forKey: .version) ?? Self.currentVersion
        guard version == Self.currentVersion else {
            throw WorkflowAutomationError.corruptStore
        }
        try self.init(
            rules: try container.decodeIfPresent([WorkflowAutomationRule].self, forKey: .rules) ?? [],
            hotKeys: try container.decodeIfPresent(
                [WorkflowAutomationHotKeyBinding].self,
                forKey: .hotKeys
            ) ?? [],
            grants: try container.decodeIfPresent([WorkflowAutomationRemoteGrant].self, forKey: .grants) ?? []
        )
    }

    public func validate() throws {
        guard version == Self.currentVersion,
              rules.count <= WorkflowAutomationLimits.maximumRules,
              hotKeys.count <= WorkflowAutomationLimits.maximumHotKeys,
              grants.count <= WorkflowAutomationLimits.maximumGrants else {
            throw WorkflowAutomationError.capacityExceeded
        }

        var ruleIDs = Set<String>()
        for rule in rules {
            try rule.validate()
            guard ruleIDs.insert(rule.id).inserted else {
                throw WorkflowAutomationError.duplicateRule(id: rule.id)
            }
        }

        var hotKeyIDs = Set<String>()
        var hotKeyRules = Set<String>()
        var combinations = Set<String>()
        for binding in hotKeys {
            try binding.validate()
            guard hotKeyIDs.insert(binding.id).inserted,
                  hotKeyRules.insert(binding.ruleID).inserted else {
                throw WorkflowAutomationError.duplicateHotKey
            }
            guard let rule = rules.first(where: { $0.id == binding.ruleID }),
                  rule.trigger == .hotKey else {
                throw WorkflowAutomationError.invalidHotKey
            }
            let combination = "\(binding.hotKey.keyCode):\(binding.hotKey.modifiers.rawValue)"
            guard combinations.insert(combination).inserted else {
                throw WorkflowAutomationError.duplicateHotKey
            }
        }

        var grantIDs = Set<String>()
        var grantTuples = Set<String>()
        for grant in grants {
            try grant.validate()
            guard grantIDs.insert(grant.id).inserted else {
                throw WorkflowAutomationError.duplicateGrant
            }
            let tuple = "\(grant.peerID)\u{0}\(grant.sessionID)\u{0}\(grant.generation)"
            guard grantTuples.insert(tuple).inserted else {
                throw WorkflowAutomationError.duplicateGrant
            }
            for ruleID in grant.ruleIDs {
                guard let rule = rules.first(where: { $0.id == ruleID }),
                      rule.trigger == .remote else {
                    throw WorkflowAutomationError.invalidGrant
                }
            }
        }
    }
}
