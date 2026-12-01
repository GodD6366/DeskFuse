import Darwin
import Foundation

public struct MigrationStagedOutput: Codable, Sendable {
    public let outputID: MigrationArtifactID
    public let relativePath: MigrationRelativePath
    public let kind: MigrationArtifactKind
    public let objectName: String
    public let digest: MigrationDigest
    public let finalMode: UInt16

    public init(
        outputID: MigrationArtifactID,
        relativePath: MigrationRelativePath,
        kind: MigrationArtifactKind,
        objectName: String,
        digest: MigrationDigest,
        finalMode: UInt16
    ) throws {
        guard kind == .file || kind == .directory else {
            throw MigrationError.invalidArgument("staged output must be a file or directory")
        }
        guard objectName == (kind == .directory ? "tree" : "payload") else {
            throw MigrationError.invalidArgument("staged object name does not match the output kind")
        }
        switch kind {
        case .directory:
            guard finalMode == 0o700 else {
                throw MigrationError.invalidArgument("staged directory must use mode 0700")
            }
        case .file:
            guard finalMode == 0o400 || finalMode == 0o600 else {
                throw MigrationError.invalidArgument("staged file must use mode 0400 or 0600")
            }
        case .sqliteDatabase:
            throw MigrationError.invalidArgument("staged output cannot be a SQLite database")
        }
        guard MigrationHash.isSHA256Hex(digest.sha256) else {
            throw MigrationError.invalidArgument("staged output digest must be SHA-256 hex")
        }
        self.outputID = outputID
        self.relativePath = relativePath
        self.kind = kind
        self.objectName = objectName
        self.digest = digest
        self.finalMode = finalMode
    }

    private enum CodingKeys: String, CodingKey {
        case outputID
        case relativePath
        case kind
        case objectName
        case digest
        case finalMode
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        do {
            try self.init(
                outputID: try container.decode(MigrationArtifactID.self, forKey: .outputID),
                relativePath: try container.decode(MigrationRelativePath.self, forKey: .relativePath),
                kind: try container.decode(MigrationArtifactKind.self, forKey: .kind),
                objectName: try container.decode(String.self, forKey: .objectName),
                digest: try container.decode(MigrationDigest.self, forKey: .digest),
                finalMode: try container.decode(UInt16.self, forKey: .finalMode)
            )
        } catch let error as DecodingError {
            throw error
        } catch {
            throw DecodingError.dataCorruptedError(
                forKey: .outputID, in: container,
                debugDescription: String(describing: error)
            )
        }
    }
}

public struct MigrationStagedManifest: Codable, Sendable {
    public static let currentSchema = 1
    public let schema: Int
    public let transactionID: MigrationTransactionID
    public let outputs: [MigrationStagedOutput]
    public let totalBytes: UInt64

    public init(
        transactionID: MigrationTransactionID,
        outputs: [MigrationStagedOutput]
    ) throws {
        let ids = Set(outputs.map(\.outputID))
        guard ids.count == outputs.count else {
            throw MigrationError.invalidArgument("staged manifest contains duplicate outputs")
        }
        var total: UInt64 = 0
        for output in outputs {
            let (next, overflow) = total.addingReportingOverflow(output.digest.byteCount)
            guard !overflow else {
                throw MigrationError.insufficientSpace(required: UInt64.max, available: 0)
            }
            total = next
        }
        schema = Self.currentSchema
        self.transactionID = transactionID
        self.outputs = outputs
        totalBytes = total
    }

    private enum CodingKeys: String, CodingKey {
        case schema
        case transactionID
        case outputs
        case totalBytes
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let schema = try container.decode(Int.self, forKey: .schema)
        guard schema == Self.currentSchema else {
            throw DecodingError.dataCorruptedError(
                forKey: .schema, in: container,
                debugDescription: "unsupported staged manifest schema \(schema)"
            )
        }
        let transactionID = try container.decode(MigrationTransactionID.self, forKey: .transactionID)
        let outputs = try container.decode([MigrationStagedOutput].self, forKey: .outputs)
        let totalBytes = try container.decode(UInt64.self, forKey: .totalBytes)
        do {
            let checked = try Self(transactionID: transactionID, outputs: outputs)
            guard checked.totalBytes == totalBytes else {
                throw MigrationError.verificationFailed("staged manifest byte total is inconsistent")
            }
            self = checked
        } catch let error as DecodingError {
            throw error
        } catch {
            throw DecodingError.dataCorruptedError(
                forKey: .outputs, in: container,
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

/// Builds the complete output tree in a caller-supplied staging root.  Nothing
/// is published here; the transaction commits with an exclusive rename.
public struct MigrationStaging: Sendable {
    public static let manifestName = "staged-manifest.json"
    private static let maximumManifestBytes = 8 * 1024 * 1024

    public init() {}

    public func create(
        plan: MigrationPlan,
        backup: MigrationBackupManifest,
        backupRoot: URL,
        root: URL,
        transactionID: MigrationTransactionID
    ) throws -> MigrationStagedManifest {
        guard backup.transactionID == transactionID else {
            throw MigrationError.verificationFailed("backup belongs to another transaction")
        }
        let limits = MigrationTree.Limits()
        let directory = try MigrationPrivateDirectory.openOrCreate(root)
        defer { directory.close() }
        try MigrationFS.requireEmptyDirectory(directory, path: root.path)
        let objects = try directory.child("objects", create: true)
        defer { objects.close() }
        let backupDirectory = try MigrationPrivateDirectory.openExisting(backupRoot)
        defer { backupDirectory.close() }
        var staged: [MigrationStagedOutput] = []

        for item in plan.items {
            for output in item.outputs {
                let expected = try plan.expectedObject(for: output, backup: backup)
                let objectDirectory = try objects.child(output.id.rawValue, create: true)
                defer { objectDirectory.close() }
                let kind: MigrationArtifactKind
                let objectName: String
                let digest: MigrationDigest
                switch output.content {
                case .convertedData(let data):
                    kind = .file
                    objectName = "payload"
                    try objectDirectory.write(objectName, data: data)
                    guard fchmod(objectDirectory.descriptor, 0o700) == 0 else {
                        throw MigrationError.io(operation: "fchmod staging object", code: errno)
                    }
                    let handle = try objectDirectory.openMutableFile(objectName)
                    guard fchmod(handle.fileDescriptor, 0o400) == 0 else {
                        try? handle.close()
                        throw MigrationError.io(operation: "fchmod staged file", code: errno)
                    }
                    try handle.close()
                    digest = try MigrationTree.digest(
                        at: objectDirectory,
                        name: objectName,
                        kind: .file,
                        privateOnly: true,
                        limits: limits
                    )
                case .convertedFile(let file):
                    kind = .file
                    objectName = "payload"
                    let opened = try file.openVerified()
                    defer { close(opened.fd) }
                    digest = try MigrationTree.copyVerifiedFile(
                        descriptor: opened.fd,
                        signature: opened.signature,
                        sourcePath: file.url.path,
                        into: objectDirectory,
                        name: objectName,
                        fileMode: 0o400,
                        limits: limits
                    )
                    guard fchmod(objectDirectory.descriptor, 0o700) == 0 else {
                        throw MigrationError.io(operation: "fchmod staging object", code: errno)
                    }
                case .sourceObject(let artifactID):
                    let source = try plan.sourceManifest.entry(artifactID)
                    guard let entry = backup.entries.first(where: { $0.artifactID == artifactID }),
                          entry.kind == source.kind,
                          entry.objectName == expected.objectName else {
                        throw MigrationError.verificationFailed(
                            "protected backup is missing \(artifactID.rawValue)"
                        )
                    }
                    let backupEntry = try backupDirectory.child(artifactID.rawValue)
                    defer { backupEntry.close() }
                    kind = expected.kind
                    objectName = expected.objectName
                    digest = try MigrationTree.copyObject(
                        from: backupEntry,
                        name: entry.objectName,
                        kind: source.kind.objectKind,
                        into: objectDirectory,
                        name: objectName,
                        fileMode: 0o400,
                        directoryMode: 0o700,
                        limits: limits
                    )
                }
                guard kind == expected.kind,
                      objectName == expected.objectName,
                      sameDigest(digest, expected.digest) else {
                    throw MigrationError.verificationFailed(
                        "staged bytes do not match the protected backup for \(output.id.rawValue); the source changed during migration"
                    )
                }
                guard fsync(objectDirectory.descriptor) == 0 else {
                    throw MigrationError.io(operation: "fsync staged object", code: errno)
                }
                staged.append(try MigrationStagedOutput(
                    outputID: output.id,
                    relativePath: output.relativePath,
                    kind: kind,
                    objectName: objectName,
                    digest: digest,
                    finalMode: output.finalMode
                ))
            }
        }

        guard fsync(objects.descriptor) == 0 else {
            throw MigrationError.io(operation: "fsync staging objects", code: errno)
        }
        let manifest = try MigrationStagedManifest(
            transactionID: transactionID, outputs: staged
        )
        try directory.atomicWrite(Self.manifestName, data: manifest.canonicalJSON())
        try directory.synchronize()
        return manifest
    }

    public func readManifest(at root: URL) throws -> MigrationStagedManifest {
        let directory = try MigrationPrivateDirectory.openExisting(root)
        defer { directory.close() }
        return try readManifest(directory)
    }

    @discardableResult
    public func verify(
        at root: URL,
        expected: MigrationPlan,
        backup: MigrationBackupManifest,
        transactionID: MigrationTransactionID
    ) throws -> MigrationStagedManifest {
        guard backup.transactionID == transactionID else {
            throw MigrationError.verificationFailed("backup belongs to another transaction")
        }
        let limits = MigrationTree.Limits()
        let directory = try MigrationPrivateDirectory.openExisting(root)
        defer { directory.close() }
        let manifest = try readManifest(directory)
        guard manifest.transactionID == transactionID else {
            throw MigrationError.verificationFailed("staging belongs to another transaction")
        }
        let expectedOutputs = expected.items.flatMap(\.outputs)
        guard manifest.outputs.count == expectedOutputs.count,
              Set(manifest.outputs.map(\.outputID)) == Set(expectedOutputs.map(\.id)) else {
            throw MigrationError.verificationFailed("staged outputs do not match the plan")
        }
        let objects = try directory.child("objects")
        defer { objects.close() }
        var total: UInt64 = 0
        for output in expectedOutputs {
            guard let staged = manifest.outputs.first(where: { $0.outputID == output.id }) else {
                throw MigrationError.verificationFailed("missing staged output \(output.id.rawValue)")
            }
            let required = try expected.expectedObject(for: output, backup: backup)
            guard staged.relativePath == output.relativePath,
                  staged.kind == required.kind,
                  staged.objectName == required.objectName,
                  staged.finalMode == output.finalMode,
                  sameDigest(staged.digest, required.digest) else {
                throw MigrationError.verificationFailed("staged metadata mismatch for \(output.id.rawValue)")
            }
            let objectDirectory = try objects.child(output.id.rawValue)
            defer { objectDirectory.close() }
            let actual = try MigrationTree.digest(
                at: objectDirectory,
                name: staged.objectName,
                kind: staged.kind.objectKind,
                privateOnly: true,
                limits: limits
            )
            guard sameDigest(actual, required.digest) else {
                throw MigrationError.verificationFailed(
                    "staged bytes do not match the protected backup or planned bytes for \(output.id.rawValue)"
                )
            }
            let (next, overflow) = total.addingReportingOverflow(actual.byteCount)
            guard !overflow else {
                throw MigrationError.verificationFailed("staged total byte count overflows")
            }
            total = next
        }
        guard total == manifest.totalBytes else {
            throw MigrationError.verificationFailed("staged total byte count mismatch")
        }
        return manifest
    }

    public func remove(at root: URL) throws {
        guard let info = try MigrationFS.lstat(root) else { return }
        guard info.st_mode & S_IFMT == S_IFDIR else {
            throw MigrationError.invalidPath("staging root is not a directory: \(root.path)")
        }
        try MigrationTree.makeOwnerWritable(url: root)
        let parent = try MigrationPrivateDirectory.openExisting(root.deletingLastPathComponent())
        defer { parent.close() }
        var remaining = 200_001
        try parent.removeTree(root.lastPathComponent, remaining: &remaining)
    }

    private func readManifest(_ directory: TransferDirectory) throws -> MigrationStagedManifest {
        guard try directory.exists(Self.manifestName) else {
            throw MigrationError.verificationFailed("staged manifest is missing")
        }
        let data = try directory.read(Self.manifestName, maximum: Self.maximumManifestBytes)
        let manifest: MigrationStagedManifest
        do {
            manifest = try JSONDecoder().decode(MigrationStagedManifest.self, from: data)
        } catch {
            throw MigrationError.journalCorrupt(
                "staged manifest is invalid: \(String(describing: error))"
            )
        }
        guard manifest.schema == MigrationStagedManifest.currentSchema,
              Set(manifest.outputs.map(\.outputID)).count == manifest.outputs.count,
              manifest.outputs.allSatisfy({ MigrationHash.isSHA256Hex($0.digest.sha256) }) else {
            throw MigrationError.journalCorrupt("staged manifest metadata is invalid")
        }
        var total: UInt64 = 0
        for output in manifest.outputs {
            let (next, overflow) = total.addingReportingOverflow(output.digest.byteCount)
            guard !overflow else {
                throw MigrationError.journalCorrupt("staged manifest byte total overflows")
            }
            total = next
        }
        guard total == manifest.totalBytes else {
            throw MigrationError.journalCorrupt("staged manifest byte total is inconsistent")
        }
        return manifest
    }

    private func sameDigest(_ left: MigrationDigest, _ right: MigrationDigest) -> Bool {
        left.sha256 == right.sha256
            && left.byteCount == right.byteCount
            && left.fileCount == right.fileCount
            && left.directoryCount == right.directoryCount
    }
}
