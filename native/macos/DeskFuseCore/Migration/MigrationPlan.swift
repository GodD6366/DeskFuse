import Foundation

/// What a v1 artifact represents.  The role drives the safety guards: v1
/// identity and trust can only be backed up, and workflow definitions can only
/// be placed in the inactive `migration/` review area.
public enum MigrationArtifactRole: String, Codable, Sendable {
    case userConfig
    case clipboardHistory
    case clipboardBlobs
    case clipboardFavorites
    case legacyIdentity
    case trustedPeers
    case fileTransferSettings
    case mouseSettings
    case displayLayouts
    case workflows
    case workflowRules
    case workflowCatalog
    case clipboardLibrarySettings
    case generic
}

public struct MigrationSourceEntry: Codable, Sendable {
    public let id: MigrationArtifactID
    public let sourceURL: URL
    public let kind: MigrationArtifactKind
    public let role: MigrationArtifactRole
    public let expectedByteCount: UInt64?
    public let expectedSHA256: String?

    public init(
        id: MigrationArtifactID,
        sourceURL: URL,
        kind: MigrationArtifactKind,
        role: MigrationArtifactRole,
        expectedByteCount: UInt64? = nil,
        expectedSHA256: String? = nil
    ) throws {
        guard sourceURL.isFileURL, sourceURL.path.hasPrefix("/"), sourceURL.path.utf8.count <= 4096 else {
            throw MigrationError.invalidPath(sourceURL.path)
        }
        if let expectedSHA256, !MigrationHash.isSHA256Hex(expectedSHA256) {
            throw MigrationError.invalidArgument("expectedSHA256 must be 64 hexadecimal characters")
        }
        self.id = id
        self.sourceURL = sourceURL.standardizedFileURL
        self.kind = kind
        self.role = role
        self.expectedByteCount = expectedByteCount
        self.expectedSHA256 = expectedSHA256?.lowercased()
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case sourceURL
        case kind
        case role
        case expectedByteCount
        case expectedSHA256
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let id = try container.decode(MigrationArtifactID.self, forKey: .id)
        let sourceURL = try container.decode(URL.self, forKey: .sourceURL)
        let kind = try container.decode(MigrationArtifactKind.self, forKey: .kind)
        let role = try container.decode(MigrationArtifactRole.self, forKey: .role)
        let byteCount = try container.decodeIfPresent(UInt64.self, forKey: .expectedByteCount)
        let sha256 = try container.decodeIfPresent(String.self, forKey: .expectedSHA256)
        do {
            try self.init(
                id: id, sourceURL: sourceURL, kind: kind, role: role,
                expectedByteCount: byteCount, expectedSHA256: sha256
            )
        } catch {
            throw DecodingError.dataCorruptedError(
                forKey: .sourceURL, in: container,
                debugDescription: String(describing: error)
            )
        }
    }
}

public struct MigrationSourceManifest: Codable, Sendable {
    public static let currentSchema = 1
    public let schema: Int
    public let entries: [MigrationSourceEntry]

    public init(entries: [MigrationSourceEntry]) throws {
        guard (1...4096).contains(entries.count) else {
            throw MigrationError.invalidArgument("manifest must contain 1...4096 entries")
        }
        var ids = Set<MigrationArtifactID>()
        var paths = Set<String>()
        for entry in entries {
            guard ids.insert(entry.id).inserted else {
                throw MigrationError.invalidArgument("duplicate artifact id \(entry.id.rawValue)")
            }
            let key = entry.sourceURL.path.lowercased()
            guard paths.insert(key).inserted else {
                throw MigrationError.invalidArgument("duplicate source path \(entry.sourceURL.path)")
            }
        }
        for left in entries {
            for right in entries where left.id != right.id {
                if MigrationPaths.isSameOrAncestor(left.sourceURL, of: right.sourceURL)
                    || MigrationPaths.isSameOrAncestor(right.sourceURL, of: left.sourceURL) {
                    throw MigrationError.pathOverlap(
                        "\(left.sourceURL.path) and \(right.sourceURL.path)"
                    )
                }
            }
        }
        schema = Self.currentSchema
        self.entries = entries
    }

    private enum CodingKeys: String, CodingKey {
        case schema
        case entries
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let schema = try container.decode(Int.self, forKey: .schema)
        let entries = try container.decode([MigrationSourceEntry].self, forKey: .entries)
        guard schema == Self.currentSchema else {
            throw DecodingError.dataCorruptedError(
                forKey: .schema, in: container,
                debugDescription: "unsupported source manifest schema \(schema)"
            )
        }
        do {
            self = try Self(entries: entries)
        } catch {
            throw DecodingError.dataCorruptedError(
                forKey: .entries, in: container,
                debugDescription: String(describing: error)
            )
        }
    }

    public func entry(_ id: MigrationArtifactID) throws -> MigrationSourceEntry {
        guard let entry = entries.first(where: { $0.id == id }) else {
            throw MigrationError.invalidArgument("unknown artifact id \(id.rawValue)")
        }
        return entry
    }

    public func canonicalJSON() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(self)
    }

    var digest: String {
        (try? MigrationHash.sha256Hex(canonicalJSON())) ?? ""
    }
}

public enum MigrationDisposition: String, Codable, Sendable {
    case backupOnly
    case copyToV2
    case convertToV2
}

/// How staged output may be consumed.  `.stagedForUserReview` is never read by
/// the v2 runtime; it exists for a human to inspect and confirm.
public enum MigrationActivationPolicy: String, Codable, Sendable {
    case backupOnly
    case stagedForUserReview
    case readyForV2
}

public struct MigrationConversionIssue: Codable, Hashable, Sendable {
    public enum Severity: String, Codable, Sendable {
        case note
        case unsupported
        case blocking
    }

    public let field: String
    public let severity: Severity
    public let reason: String

    public init(field: String, severity: Severity, reason: String) {
        self.field = field
        self.severity = severity
        self.reason = reason
    }
}

/// A converted output that stays on disk.  The descriptor binds the exact byte
/// count and SHA-256 committed by the plan fingerprint; every consumer opens
/// the private file with `O_NOFOLLOW` and streams it in bounded chunks instead
/// of retaining the whole object in memory.
public struct MigrationConvertedFile: Hashable, Sendable {
    public let url: URL
    public let sha256: String
    public let byteCount: UInt64

    public init(url: URL, sha256: String, byteCount: UInt64) throws {
        guard url.isFileURL, url.path.hasPrefix("/"), url.path.utf8.count <= 4096 else {
            throw MigrationError.invalidPath(url.path)
        }
        guard MigrationHash.isSHA256Hex(sha256) else {
            throw MigrationError.invalidArgument(
                "converted file SHA-256 must be 64 hexadecimal characters"
            )
        }
        self.url = url.standardizedFileURL
        self.sha256 = sha256.lowercased()
        self.byteCount = byteCount
    }

    public var digest: MigrationDigest {
        .file(sha256: sha256, byteCount: byteCount)
    }

    /// Rehashes the file without materializing it and compares both the byte
    /// count and the SHA-256 bound into the plan.
    func verify() throws {
        let opened = try openVerified()
        defer { close(opened.fd) }
        let actual = try MigrationTree.digestVerifiedFile(
            descriptor: opened.fd, signature: opened.signature
        )
        guard actual.sha256.caseInsensitiveCompare(sha256) == .orderedSame,
              actual.byteCount == byteCount else {
            throw MigrationError.verificationFailed(
                "converted file does not match its plan digest: \(url.path)"
            )
        }
    }

    /// Opens the final component below a private, verified parent directory.
    func openVerified() throws -> (fd: Int32, signature: MigrationFileSignature) {
        let parent = try MigrationFS.openPrivateDirectory(url.deletingLastPathComponent())
        let opened: (fd: Int32, signature: MigrationFileSignature)
        do {
            opened = try MigrationFS.openVerifiedFileAt(
                parent.fd, name: url.lastPathComponent, privateOnly: true
            )
        } catch {
            close(parent.fd)
            throw error
        }
        close(parent.fd)
        guard opened.signature.size >= 0,
              UInt64(opened.signature.size) == byteCount else {
            close(opened.fd)
            throw MigrationError.sizeMismatch(url.path)
        }
        return opened
    }
}

public enum MigrationOutputContent: Sendable {
    case convertedData(Data)
    case convertedFile(MigrationConvertedFile)
    case sourceObject(MigrationArtifactID)
}

public struct MigrationOutput: Sendable {
    public let id: MigrationArtifactID
    public let relativePath: MigrationRelativePath
    public let content: MigrationOutputContent
    public let finalMode: UInt16
    public let expectedSHA256: String?

    public init(
        id: MigrationArtifactID,
        relativePath: MigrationRelativePath,
        content: MigrationOutputContent,
        finalMode: UInt16,
        expectedSHA256: String? = nil
    ) throws {
        guard [0o400, 0o600, 0o700].contains(finalMode) else {
            throw MigrationError.invalidArgument("output mode must be 0400, 0600 or 0700")
        }
        switch content {
        case .convertedData:
            guard finalMode != 0o700 else {
                throw MigrationError.invalidArgument("converted data cannot use directory mode 0700")
            }
        case .convertedFile(let file):
            guard finalMode != 0o700 else {
                throw MigrationError.invalidArgument("converted files cannot use directory mode 0700")
            }
            if let expectedSHA256,
               expectedSHA256.caseInsensitiveCompare(file.sha256) != .orderedSame {
                throw MigrationError.invalidArgument(
                    "converted file digest does not match expectedSHA256"
                )
            }
        case .sourceObject:
            break
        }
        if let expectedSHA256, !MigrationHash.isSHA256Hex(expectedSHA256) {
            throw MigrationError.invalidArgument("expected output SHA-256 must be hexadecimal")
        }
        self.id = id
        self.relativePath = relativePath
        self.content = content
        self.finalMode = finalMode
        self.expectedSHA256 = expectedSHA256?.lowercased()
    }
}

/// The immutable bytes one output must contain.  `digest` comes from the plan
/// itself for converted data and from the protected backup for copied source
/// objects; it never comes from a staging manifest digest field.
struct MigrationOutputObject: Sendable {
    let kind: MigrationArtifactKind
    let objectName: String
    let digest: MigrationDigest
}

public struct MigrationPlanItem: Sendable {
    public let sourceID: MigrationArtifactID
    public let disposition: MigrationDisposition
    public let activation: MigrationActivationPolicy
    public let outputs: [MigrationOutput]
    public let issues: [MigrationConversionIssue]

    public init(
        sourceID: MigrationArtifactID,
        disposition: MigrationDisposition,
        activation: MigrationActivationPolicy,
        outputs: [MigrationOutput],
        issues: [MigrationConversionIssue] = []
    ) throws {
        switch disposition {
        case .backupOnly:
            guard activation == .backupOnly, outputs.isEmpty else {
                throw MigrationError.invalidArgument("backupOnly items cannot publish outputs")
            }
        case .copyToV2:
            guard activation == .readyForV2, !outputs.isEmpty else {
                throw MigrationError.invalidArgument("copyToV2 needs readyForV2 outputs")
            }
        case .convertToV2:
            guard activation != .backupOnly, !outputs.isEmpty else {
                throw MigrationError.invalidArgument("convertToV2 needs non-backup outputs")
            }
        }
        if activation == .stagedForUserReview {
            for output in outputs {
                guard output.relativePath.rawValue == "migration"
                    || output.relativePath.rawValue.hasPrefix("migration/") else {
                    throw MigrationError.invalidArgument(
                        "stagedForUserReview output must stay under migration/: \(output.relativePath.rawValue)"
                    )
                }
            }
        }
        self.sourceID = sourceID
        self.disposition = disposition
        self.activation = activation
        self.outputs = outputs
        self.issues = issues
    }
}

/// A deterministic, offline migration plan.  Building the plan is pure; it does
/// not touch the filesystem.  Running it is the transaction's responsibility.
public struct MigrationPlan: Sendable {
    public let sourceManifest: MigrationSourceManifest
    public let items: [MigrationPlanItem]
    public let fingerprint: String

    public init(sourceManifest: MigrationSourceManifest, items: [MigrationPlanItem]) throws {
        let expected = Set(sourceManifest.entries.map(\.id))
        let covered = items.map(\.sourceID)
        guard Set(covered).count == covered.count, Set(covered) == expected else {
            throw MigrationError.invalidArgument(
                "plan must cover every manifest artifact exactly once and no unknown artifact"
            )
        }

        var outputIDs = Set<MigrationArtifactID>()
        var outputs: [MigrationOutput] = []
        for item in items {
            let source = try sourceManifest.entry(item.sourceID)
            if source.role == .legacyIdentity || source.role == .trustedPeers {
                guard item.disposition == .backupOnly, item.outputs.isEmpty else {
                    throw MigrationError.invalidArgument(
                        "v1 identity and trust must never be converted into a v2 pin"
                    )
                }
            }
            if [.workflows, .workflowRules, .workflowCatalog].contains(source.role) {
                guard item.disposition != .copyToV2 || item.activation == .stagedForUserReview else {
                    throw MigrationError.invalidArgument(
                        "workflow definitions may not be copied into an active v2 location"
                    )
                }
                if item.disposition == .convertToV2 {
                    guard item.activation == .stagedForUserReview else {
                        throw MigrationError.invalidArgument(
                            "workflow definitions require stagedForUserReview activation"
                        )
                    }
                }
            }
            for output in item.outputs {
                guard outputIDs.insert(output.id).inserted else {
                    throw MigrationError.invalidArgument("duplicate output id \(output.id.rawValue)")
                }
                if case .sourceObject(let referenced) = output.content {
                    guard referenced == item.sourceID else {
                        throw MigrationError.invalidArgument(
                            "copy output may only reference its own source artifact"
                        )
                    }
                    guard item.disposition == .copyToV2 else {
                        throw MigrationError.invalidArgument("sourceObject output requires copyToV2")
                    }
                } else {
                    guard item.disposition == .convertToV2 else {
                        throw MigrationError.invalidArgument("convertedData output requires convertToV2")
                    }
                }
                if source.kind != .directory {
                    guard output.finalMode != 0o700 else {
                        throw MigrationError.invalidArgument("file output cannot use directory mode")
                    }
                } else {
                    guard output.finalMode == 0o700 else {
                        throw MigrationError.invalidArgument("directory output must use mode 0700")
                    }
                }
                outputs.append(output)
            }
        }

        for left in outputs {
            for right in outputs where left.id != right.id {
                if left.relativePath.isSameOrDescendant(of: right.relativePath)
                    || right.relativePath.isSameOrDescendant(of: left.relativePath) {
                    throw MigrationError.pathOverlap(
                        "output \(left.relativePath.rawValue) and \(right.relativePath.rawValue)"
                    )
                }
            }
        }

        self.sourceManifest = sourceManifest
        self.items = items
        fingerprint = try Self.makeFingerprint(manifest: sourceManifest, items: items)
    }

    func expectedObject(
        for output: MigrationOutput,
        backup: MigrationBackupManifest
    ) throws -> MigrationOutputObject {
        switch output.content {
        case .convertedData(let data):
            let sha256 = MigrationHash.sha256Hex(data)
            if let expected = output.expectedSHA256,
               expected.caseInsensitiveCompare(sha256) != .orderedSame {
                throw MigrationError.verificationFailed(
                    "planned converted data no longer matches its expected hash: \(output.id.rawValue)"
                )
            }
            return MigrationOutputObject(
                kind: .file,
                objectName: "payload",
                digest: .file(sha256: sha256, byteCount: UInt64(data.count))
            )
        case .convertedFile(let file):
            if let expected = output.expectedSHA256,
               expected.caseInsensitiveCompare(file.sha256) != .orderedSame {
                throw MigrationError.verificationFailed(
                    "planned converted file no longer matches its expected hash: \(output.id.rawValue)"
                )
            }
            return MigrationOutputObject(
                kind: .file,
                objectName: "payload",
                digest: file.digest
            )
        case .sourceObject(let id):
            guard let source = sourceManifest.entries.first(where: { $0.id == id }) else {
                throw MigrationError.invalidArgument("unknown source artifact \(id.rawValue)")
            }
            guard let entry = backup.entries.first(where: { $0.artifactID == id }) else {
                throw MigrationError.verificationFailed(
                    "protected backup is missing \(id.rawValue)"
                )
            }
            guard entry.kind == source.kind,
                  entry.objectName == (source.kind == .directory ? "tree" : "payload") else {
                throw MigrationError.verificationFailed(
                    "protected backup metadata does not match \(id.rawValue)"
                )
            }
            if let expected = output.expectedSHA256,
               expected.caseInsensitiveCompare(entry.digest.sha256) != .orderedSame {
                throw MigrationError.verificationFailed(
                    "protected backup does not match the planned hash for \(id.rawValue)"
                )
            }
            return MigrationOutputObject(
                kind: source.kind == .directory ? .directory : .file,
                objectName: entry.objectName,
                digest: entry.digest
            )
        }
    }

    func outputKind(for output: MigrationOutput) throws -> MigrationArtifactKind {
        switch output.content {
        case .convertedData:
            return .file
        case .convertedFile:
            return .file
        case .sourceObject(let id):
            guard let source = sourceManifest.entries.first(where: { $0.id == id }) else {
                throw MigrationError.invalidArgument("unknown source artifact \(id.rawValue)")
            }
            return source.kind == .directory ? .directory : .file
        }
    }

    public var issues: [MigrationConversionIssue] {
        items.flatMap(\.issues)
    }

    public var requiresUserActivation: Bool {
        items.contains { $0.activation != .readyForV2 }
    }

    private static func makeFingerprint(
        manifest: MigrationSourceManifest, items: [MigrationPlanItem]
    ) throws -> String {
        struct OutputDescriptor: Codable {
            let id: MigrationArtifactID
            let path: MigrationRelativePath
            let mode: UInt16
            let content: String
        }
        struct ItemDescriptor: Codable {
            let source: MigrationArtifactID
            let disposition: MigrationDisposition
            let activation: MigrationActivationPolicy
            let outputs: [OutputDescriptor]
        }
        struct Document: Codable {
            let schema: Int
            let manifest: MigrationSourceManifest
            let items: [ItemDescriptor]
        }
        let descriptors = items.map { item in
            ItemDescriptor(
                source: item.sourceID,
                disposition: item.disposition,
                activation: item.activation,
                outputs: item.outputs.map { output in
                    let content: String
                    switch output.content {
                    case .convertedData(let data): content = "data:" + MigrationHash.sha256Hex(data)
                    case .convertedFile(let file): content = "data:" + file.sha256
                    case .sourceObject(let id): content = "source:" + id.rawValue
                    }
                    return OutputDescriptor(
                        id: output.id, path: output.relativePath, mode: output.finalMode, content: content
                    )
                }
            )
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(Document(schema: 1, manifest: manifest, items: descriptors))
        return MigrationHash.sha256Hex(data)
    }
}

/// Convenience builder that enforces the per-role guards before a plan exists.
public struct MigrationPlanBuilder: Sendable {
    private let manifest: MigrationSourceManifest
    private var items: [MigrationPlanItem] = []

    public init(manifest: MigrationSourceManifest) {
        self.manifest = manifest
    }

    public mutating func backupOnly(
        _ id: MigrationArtifactID,
        reason: String,
        severity: MigrationConversionIssue.Severity = .unsupported
    ) throws {
        try reserve(id)
        items.append(try MigrationPlanItem(
            sourceID: id,
            disposition: .backupOnly,
            activation: .backupOnly,
            outputs: [],
            issues: [MigrationConversionIssue(field: id.rawValue, severity: severity, reason: reason)]
        ))
    }

    public mutating func copy(_ id: MigrationArtifactID, to path: MigrationRelativePath) throws {
        let source = try manifest.entry(id)
        try reserve(id)
        let mode: UInt16 = source.kind == .directory ? 0o700 : 0o600
        let output = try MigrationOutput(
            id: MigrationArtifactID("output-\(items.count)-0"),
            relativePath: path,
            content: .sourceObject(id),
            finalMode: mode
        )
        var issues: [MigrationConversionIssue] = []
        if source.kind == .sqliteDatabase {
            issues.append(MigrationConversionIssue(
                field: id.rawValue,
                severity: .note,
                reason: "opaque byte copy; SQLite schema is not converted"
            ))
        }
        items.append(try MigrationPlanItem(
            sourceID: id,
            disposition: .copyToV2,
            activation: .readyForV2,
            outputs: [output],
            issues: issues
        ))
    }

    public mutating func convert(_ id: MigrationArtifactID, result: MigrationConversionResult) throws {
        let source = try manifest.entry(id)
        try reserve(id)
        if let blocking = result.issues.first(where: { $0.severity == .blocking }) {
            throw MigrationError.unsupportedConversion(blocking.reason)
        }
        if result.outputs.isEmpty {
            guard result.activation == .backupOnly else {
                throw MigrationError.invalidArgument("empty conversion must be backupOnly")
            }
            items.append(try MigrationPlanItem(
                sourceID: id,
                disposition: .backupOnly,
                activation: .backupOnly,
                outputs: [],
                issues: result.issues
            ))
            return
        }
        guard result.activation != .backupOnly else {
            throw MigrationError.invalidArgument("conversion with outputs cannot be backupOnly")
        }
        let outputs = try result.outputs.enumerated().map { index, converted in
            try MigrationOutput(
                id: MigrationArtifactID("output-\(items.count)-\(index)"),
                relativePath: converted.relativePath,
                content: .convertedData(converted.data),
                finalMode: converted.finalMode,
                expectedSHA256: MigrationHash.sha256Hex(converted.data)
            )
        }
        if [.workflows, .workflowRules, .workflowCatalog].contains(source.role) {
            for output in outputs {
                guard output.relativePath.rawValue == "migration"
                    || output.relativePath.rawValue.hasPrefix("migration/") else {
                    throw MigrationError.invalidArgument(
                        "workflow output must stay under migration/"
                    )
                }
            }
        }
        items.append(try MigrationPlanItem(
            sourceID: id,
            disposition: .convertToV2,
            activation: result.activation,
            outputs: outputs,
            issues: result.issues
        ))
    }

    public func build() throws -> MigrationPlan {
        try MigrationPlan(sourceManifest: manifest, items: items)
    }

    private func reserve(_ id: MigrationArtifactID) throws {
        _ = try manifest.entry(id)
        guard !items.contains(where: { $0.sourceID == id }) else {
            throw MigrationError.invalidArgument("artifact \(id.rawValue) was already planned")
        }
    }
}
