import Darwin
import Foundation

public struct MigrationBackupEntry: Codable, Sendable {
    public let artifactID: MigrationArtifactID
    public let sourcePath: URL
    public let kind: MigrationArtifactKind
    public let objectName: String
    public let digest: MigrationDigest

    public init(
        artifactID: MigrationArtifactID,
        sourcePath: URL,
        kind: MigrationArtifactKind,
        objectName: String,
        digest: MigrationDigest
    ) throws {
        guard sourcePath.isFileURL, sourcePath.path.hasPrefix("/") else {
            throw MigrationError.invalidPath(sourcePath.path)
        }
        guard objectName == (kind == .directory ? "tree" : "payload") else {
            throw MigrationError.invalidArgument("backup object name does not match the artifact kind")
        }
        guard MigrationHash.isSHA256Hex(digest.sha256) else {
            throw MigrationError.invalidArgument("backup digest must be SHA-256 hex")
        }
        self.artifactID = artifactID
        self.sourcePath = sourcePath
        self.kind = kind
        self.objectName = objectName
        self.digest = digest
    }

    private enum CodingKeys: String, CodingKey {
        case artifactID
        case sourcePath
        case kind
        case objectName
        case digest
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        do {
            try self.init(
                artifactID: try container.decode(MigrationArtifactID.self, forKey: .artifactID),
                sourcePath: try container.decode(URL.self, forKey: .sourcePath),
                kind: try container.decode(MigrationArtifactKind.self, forKey: .kind),
                objectName: try container.decode(String.self, forKey: .objectName),
                digest: try container.decode(MigrationDigest.self, forKey: .digest)
            )
        } catch let error as DecodingError {
            throw error
        } catch {
            throw DecodingError.dataCorruptedError(
                forKey: .artifactID, in: container,
                debugDescription: String(describing: error)
            )
        }
    }
}

public struct MigrationBackupManifest: Codable, Sendable {
    public static let currentSchema = 1
    public let schema: Int
    public let transactionID: MigrationTransactionID
    public let sourceRoot: URL
    public let createdAt: String
    public let entries: [MigrationBackupEntry]
    public let totalBytes: UInt64

    public init(
        transactionID: MigrationTransactionID,
        sourceRoot: URL,
        entries: [MigrationBackupEntry]
    ) throws {
        guard sourceRoot.isFileURL, sourceRoot.path.hasPrefix("/") else {
            throw MigrationError.invalidPath(sourceRoot.path)
        }
        guard !entries.isEmpty else {
            throw MigrationError.invalidArgument("backup manifest is empty")
        }
        let ids = Set(entries.map(\.artifactID))
        guard ids.count == entries.count else {
            throw MigrationError.invalidArgument("backup manifest contains duplicate artifacts")
        }
        var total: UInt64 = 0
        for entry in entries {
            let (next, overflow) = total.addingReportingOverflow(entry.digest.byteCount)
            guard !overflow else {
                throw MigrationError.insufficientSpace(required: UInt64.max, available: 0)
            }
            total = next
        }
        schema = Self.currentSchema
        self.transactionID = transactionID
        self.sourceRoot = sourceRoot
        createdAt = MigrationJournalHeader.timestamp()
        self.entries = entries
        totalBytes = total
    }

    private enum CodingKeys: String, CodingKey {
        case schema
        case transactionID
        case sourceRoot
        case createdAt
        case entries
        case totalBytes
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let schema = try container.decode(Int.self, forKey: .schema)
        guard schema == Self.currentSchema else {
            throw DecodingError.dataCorruptedError(
                forKey: .schema, in: container,
                debugDescription: "unsupported backup manifest schema \(schema)"
            )
        }
        let transactionID = try container.decode(MigrationTransactionID.self, forKey: .transactionID)
        let sourceRoot = try container.decode(URL.self, forKey: .sourceRoot)
        let createdAt = try container.decode(String.self, forKey: .createdAt)
        let entries = try container.decode([MigrationBackupEntry].self, forKey: .entries)
        let totalBytes = try container.decode(UInt64.self, forKey: .totalBytes)
        do {
            let checked = try Self(
                transactionID: transactionID,
                sourceRoot: sourceRoot,
                entries: entries
            )
            guard checked.totalBytes == totalBytes else {
                throw MigrationError.verificationFailed("backup manifest byte total is inconsistent")
            }
            self.schema = schema
            self.transactionID = transactionID
            self.sourceRoot = sourceRoot
            self.createdAt = createdAt
            self.entries = entries
            self.totalBytes = totalBytes
        } catch let error as DecodingError {
            throw error
        } catch {
            throw DecodingError.dataCorruptedError(
                forKey: .entries, in: container,
                debugDescription: String(describing: error)
            )
        }
    }

    public func canonicalJSON() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(self)
    }
}

/// Protected backup: owner-only directories, read-only files, and a manifest
/// whose digests are re-verified before publish and before rollback.
public struct MigrationBackup: Sendable {
    public static let manifestName = "backup-manifest.json"
    private static let maximumManifestBytes = 4 * 1024 * 1024

    public init() {}

    public func create(
        sourceManifest: MigrationSourceManifest,
        sourceRoot: URL,
        resolvedSourceRoot: URL? = nil,
        root: URL,
        transactionID: MigrationTransactionID
    ) throws -> MigrationBackupManifest {
        let limits = MigrationTree.Limits()
        let resolvedSource: URL
        if let resolvedSourceRoot {
            resolvedSource = resolvedSourceRoot
        } else {
            resolvedSource = try MigrationPaths.canonicalExisting(sourceRoot)
        }
        let directory = try MigrationPrivateDirectory.openOrCreate(root)
        defer { directory.close() }
        try MigrationFS.requireEmptyDirectory(directory, path: root.path)
        var entries: [MigrationBackupEntry] = []
        for source in sourceManifest.entries.sorted(by: { $0.id.rawValue < $1.id.rawValue }) {
            let canonical = try MigrationPaths.canonicalSourceEntry(
                source,
                sourceRoot: sourceRoot,
                resolvedSourceRoot: resolvedSource
            )
            let entryDirectory = try directory.child(source.id.rawValue, create: true)
            let objectKind = source.kind.objectKind
            let objectName = source.kind == .directory ? "tree" : "payload"
            let digest: MigrationDigest
            if let (parent, name) = try MigrationPaths.openSourceParent(
                source, sourceRoot: sourceRoot, resolvedSourceRoot: resolvedSource
            ) {
                defer { parent.close() }
                digest = try MigrationTree.copyObject(
                    from: parent,
                    name: name,
                    kind: objectKind,
                    into: entryDirectory,
                    name: objectName,
                    fileMode: 0o400,
                    directoryMode: 0o500,
                    sourcePrivateOnly: false,
                    limits: limits
                )
            } else {
                digest = try MigrationTree.copyObject(
                    from: canonical,
                    kind: objectKind,
                    into: entryDirectory,
                    name: objectName,
                    fileMode: 0o400,
                    directoryMode: 0o500,
                    limits: limits
                )
            }
            if let expected = source.expectedByteCount, expected != digest.byteCount {
                entryDirectory.close()
                throw MigrationError.sizeMismatch(
                    "\(canonical.path) changed after precheck: expected \(expected) bytes, backed up \(digest.byteCount)"
                )
            }
            if let expected = source.expectedSHA256,
               expected.caseInsensitiveCompare(digest.sha256) != .orderedSame {
                entryDirectory.close()
                throw MigrationError.hashMismatch(
                    "\(canonical.path) changed after precheck; the protected backup does not match the pinned hash"
                )
            }
            guard fsync(entryDirectory.descriptor) == 0 else {
                entryDirectory.close()
                throw MigrationError.io(operation: "fsync backup entry", code: errno)
            }
            guard fchmod(entryDirectory.descriptor, 0o500) == 0 else {
                entryDirectory.close()
                throw MigrationError.io(operation: "fchmod backup entry", code: errno)
            }
            guard fsync(entryDirectory.descriptor) == 0 else {
                entryDirectory.close()
                throw MigrationError.io(operation: "fsync backup entry mode", code: errno)
            }
            entryDirectory.close()
            entries.append(try MigrationBackupEntry(
                artifactID: source.id,
                sourcePath: source.sourceURL,
                kind: source.kind,
                objectName: objectName,
                digest: digest
            ))
        }
        let manifest = try MigrationBackupManifest(
            transactionID: transactionID,
            sourceRoot: sourceRoot,
            entries: entries
        )
        try directory.atomicWrite(Self.manifestName, data: manifest.canonicalJSON())
        guard fchmod(directory.descriptor, 0o500) == 0 else {
            throw MigrationError.io(operation: "fchmod backup root", code: errno)
        }
        try directory.synchronize()
        return manifest
    }

    public func readManifest(at root: URL) throws -> MigrationBackupManifest {
        let directory = try MigrationPrivateDirectory.openExisting(root)
        defer { directory.close() }
        return try readManifest(directory)
    }

    /// Rehashes every backed-up object and compares it with both the backup
    /// manifest and the expected source manifest.
    @discardableResult
    public func verify(
        at root: URL,
        expected: MigrationSourceManifest,
        transactionID: MigrationTransactionID
    ) throws -> MigrationBackupManifest {
        let limits = MigrationTree.Limits()
        let directory = try MigrationPrivateDirectory.openExisting(root)
        defer { directory.close() }
        let manifest = try readManifest(directory)
        guard manifest.transactionID == transactionID else {
            throw MigrationError.verificationFailed("backup belongs to another transaction")
        }
        let expectedIDs = Set(expected.entries.map(\.id))
        guard Set(manifest.entries.map(\.artifactID)) == expectedIDs,
              manifest.entries.count == expected.entries.count else {
            throw MigrationError.verificationFailed("backup does not cover the source manifest")
        }
        var total: UInt64 = 0
        for source in expected.entries {
            guard let entry = manifest.entries.first(where: { $0.artifactID == source.id }) else {
                throw MigrationError.verificationFailed("backup is missing \(source.id.rawValue)")
            }
            guard entry.sourcePath.standardizedFileURL == source.sourceURL.standardizedFileURL,
                  entry.kind == source.kind else {
                throw MigrationError.verificationFailed("backup metadata mismatch for \(source.id.rawValue)")
            }
            guard entry.objectName == (source.kind == .directory ? "tree" : "payload") else {
                throw MigrationError.verificationFailed(
                    "backup object name mismatch for \(source.id.rawValue)"
                )
            }
            // Resolve every manifest name through verified descriptors.  A
            // tampered objectName or a replaced entry directory cannot escape
            // the protected backup root.
            let entryDirectory = try directory.child(source.id.rawValue)
            defer { entryDirectory.close() }
            let actual = try MigrationTree.digest(
                at: entryDirectory,
                name: entry.objectName,
                kind: source.kind.objectKind,
                privateOnly: true,
                limits: limits
            )
            guard actual.sha256 == entry.digest.sha256,
                  actual.byteCount == entry.digest.byteCount,
                  actual.fileCount == entry.digest.fileCount,
                  actual.directoryCount == entry.digest.directoryCount else {
                throw MigrationError.verificationFailed(
                    "backup digest mismatch for \(source.id.rawValue)"
                )
            }
            if let expected = source.expectedByteCount, expected != actual.byteCount {
                throw MigrationError.verificationFailed(
                    "backup size does not match the pinned source size for \(source.id.rawValue)"
                )
            }
            if let expected = source.expectedSHA256,
               expected.caseInsensitiveCompare(actual.sha256) != .orderedSame {
                throw MigrationError.verificationFailed(
                    "backup does not match the pinned source hash for \(source.id.rawValue)"
                )
            }
            let (next, overflow) = total.addingReportingOverflow(actual.byteCount)
            guard !overflow else {
                throw MigrationError.verificationFailed("backup total byte count overflows")
            }
            total = next
        }
        guard total == manifest.totalBytes else {
            throw MigrationError.verificationFailed("backup total byte count mismatch")
        }
        return manifest
    }

    public func remove(at root: URL) throws {
        guard let info = try MigrationFS.lstat(root) else { return }
        guard info.st_mode & S_IFMT == S_IFDIR else {
            throw MigrationError.invalidPath("backup root is not a directory: \(root.path)")
        }
        try MigrationTree.makeOwnerWritable(url: root)
        let parent = try MigrationPrivateDirectory.openExisting(root.deletingLastPathComponent())
        defer { parent.close() }
        var remaining = 200_001
        try parent.removeTree(root.lastPathComponent, remaining: &remaining)
    }

    private func readManifest(_ directory: TransferDirectory) throws -> MigrationBackupManifest {
        guard try directory.exists(Self.manifestName) else {
            throw MigrationError.verificationFailed("backup manifest is missing")
        }
        let data = try directory.read(Self.manifestName, maximum: Self.maximumManifestBytes)
        let manifest: MigrationBackupManifest
        do {
            manifest = try JSONDecoder().decode(MigrationBackupManifest.self, from: data)
        } catch {
            throw MigrationError.journalCorrupt(
                "backup manifest is invalid: \(String(describing: error))"
            )
        }
        guard manifest.schema == MigrationBackupManifest.currentSchema,
              !manifest.entries.isEmpty,
              Set(manifest.entries.map(\.artifactID)).count == manifest.entries.count,
              manifest.entries.allSatisfy({ MigrationHash.isSHA256Hex($0.digest.sha256) }) else {
            throw MigrationError.journalCorrupt("backup manifest metadata is invalid")
        }
        var total: UInt64 = 0
        for entry in manifest.entries {
            let (next, overflow) = total.addingReportingOverflow(entry.digest.byteCount)
            guard !overflow else {
                throw MigrationError.journalCorrupt("backup manifest byte total overflows")
            }
            total = next
        }
        guard total == manifest.totalBytes else {
            throw MigrationError.journalCorrupt("backup manifest byte total is inconsistent")
        }
        return manifest
    }
}
