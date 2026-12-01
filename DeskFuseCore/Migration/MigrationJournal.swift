import Darwin
import Foundation

public enum MigrationPhase: String, Codable, Sendable {
    case planned
    case prechecked
    case backupStarted
    case backupCompleted
    case backupVerified
    case stagingStarted
    case stagingCompleted
    case stagedVerified
    case commitStarted
    case outputPublished
    case commitCompleted
    case rollbackStarted
    case outputWithdrawn
    case rollbackCompleted
    case failed
    case journalRepaired
}

public struct MigrationJournalHeader: Codable, Sendable {
    public static let currentSchema = 1
    public static let toolVersion = "deskfuse-native-migration/1"

    public let schema: Int
    public let transactionID: MigrationTransactionID
    public let planFingerprint: String
    public let sourceManifestDigest: String
    public let sourceRoot: URL
    public let workspaceRoot: URL
    public let stagingRoot: URL
    public let targetRoot: URL
    public let createdAt: String
    public let toolVersion: String

    public init(
        transactionID: MigrationTransactionID,
        planFingerprint: String,
        sourceManifestDigest: String,
        paths: MigrationPaths
    ) throws {
        guard MigrationHash.isSHA256Hex(planFingerprint),
              MigrationHash.isSHA256Hex(sourceManifestDigest) else {
            throw MigrationError.invalidArgument("journal digests must be SHA-256 hex")
        }
        schema = Self.currentSchema
        self.transactionID = transactionID
        self.planFingerprint = planFingerprint.lowercased()
        self.sourceManifestDigest = sourceManifestDigest.lowercased()
        sourceRoot = paths.resolvedSourceRoot
        workspaceRoot = paths.resolvedWorkspaceRoot
        stagingRoot = paths.resolvedStagingRoot
        targetRoot = paths.resolvedTargetRoot
        createdAt = Self.timestamp()
        toolVersion = Self.toolVersion
    }

    private enum CodingKeys: String, CodingKey {
        case schema
        case transactionID
        case planFingerprint
        case sourceManifestDigest
        case sourceRoot
        case workspaceRoot
        case stagingRoot
        case targetRoot
        case createdAt
        case toolVersion
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let schema = try container.decode(Int.self, forKey: .schema)
        guard schema == Self.currentSchema else {
            throw DecodingError.dataCorruptedError(
                forKey: .schema, in: container,
                debugDescription: "unsupported journal header schema \(schema)"
            )
        }
        let planFingerprint = try container.decode(String.self, forKey: .planFingerprint)
        let sourceManifestDigest = try container.decode(String.self, forKey: .sourceManifestDigest)
        guard MigrationHash.isSHA256Hex(planFingerprint),
              MigrationHash.isSHA256Hex(sourceManifestDigest) else {
            throw DecodingError.dataCorruptedError(
                forKey: .planFingerprint, in: container,
                debugDescription: "journal header digests are not SHA-256 hex"
            )
        }
        self.schema = schema
        self.transactionID = try container.decode(MigrationTransactionID.self, forKey: .transactionID)
        self.planFingerprint = planFingerprint.lowercased()
        self.sourceManifestDigest = sourceManifestDigest.lowercased()
        self.sourceRoot = try container.decode(URL.self, forKey: .sourceRoot)
        self.workspaceRoot = try container.decode(URL.self, forKey: .workspaceRoot)
        self.stagingRoot = try container.decode(URL.self, forKey: .stagingRoot)
        self.targetRoot = try container.decode(URL.self, forKey: .targetRoot)
        self.createdAt = try container.decode(String.self, forKey: .createdAt)
        self.toolVersion = try container.decode(String.self, forKey: .toolVersion)
    }

    static func timestamp() -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: Date())
    }
}

public struct MigrationPublishedOutput: Codable, Hashable, Sendable {
    public let outputID: MigrationArtifactID
    public let relativePath: MigrationRelativePath
    public let kind: MigrationArtifactKind
    public let sha256: String
    public let byteCount: UInt64
    public let fileCount: UInt64
    public let directoryCount: UInt64

    public init(
        outputID: MigrationArtifactID,
        relativePath: MigrationRelativePath,
        kind: MigrationArtifactKind,
        digest: MigrationDigest
    ) throws {
        guard kind == .file || kind == .directory else {
            throw MigrationError.invalidArgument("published output must be a file or directory")
        }
        guard MigrationHash.isSHA256Hex(digest.sha256) else {
            throw MigrationError.invalidArgument("published output digest is not SHA-256 hex")
        }
        self.outputID = outputID
        self.relativePath = relativePath
        self.kind = kind
        sha256 = digest.sha256.lowercased()
        byteCount = digest.byteCount
        fileCount = digest.fileCount
        directoryCount = digest.directoryCount
    }

    private enum CodingKeys: String, CodingKey {
        case outputID
        case relativePath
        case kind
        case sha256
        case byteCount
        case fileCount
        case directoryCount
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        do {
            try self.init(
                outputID: try container.decode(MigrationArtifactID.self, forKey: .outputID),
                relativePath: try container.decode(MigrationRelativePath.self, forKey: .relativePath),
                kind: try container.decode(MigrationArtifactKind.self, forKey: .kind),
                digest: MigrationDigest(
                    sha256: try container.decode(String.self, forKey: .sha256),
                    byteCount: try container.decode(UInt64.self, forKey: .byteCount),
                    fileCount: try container.decode(UInt64.self, forKey: .fileCount),
                    directoryCount: try container.decode(UInt64.self, forKey: .directoryCount)
                )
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

    public var digest: MigrationDigest {
        MigrationDigest(
            sha256: sha256, byteCount: byteCount,
            fileCount: fileCount, directoryCount: directoryCount
        )
    }
}

public struct MigrationJournalRecord: Codable, Sendable {
    public let sequence: Int
    public let phase: MigrationPhase
    public let timestamp: String
    public let detail: String
    public let artifactIDs: [String]
    public let output: MigrationPublishedOutput?
    public let error: String?

    public init(
        sequence: Int,
        phase: MigrationPhase,
        detail: String,
        artifactIDs: [String],
        output: MigrationPublishedOutput?,
        error: String?
    ) {
        self.sequence = sequence
        self.phase = phase
        timestamp = MigrationJournalHeader.timestamp()
        self.detail = detail
        self.artifactIDs = artifactIDs
        self.output = output
        self.error = error
    }

    private enum CodingKeys: String, CodingKey {
        case sequence
        case phase
        case timestamp
        case detail
        case artifactIDs
        case output
        case error
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let sequence = try container.decode(Int.self, forKey: .sequence)
        guard sequence >= 0 else {
            throw DecodingError.dataCorruptedError(
                forKey: .sequence, in: container,
                debugDescription: "journal sequence is negative"
            )
        }
        self.sequence = sequence
        phase = try container.decode(MigrationPhase.self, forKey: .phase)
        timestamp = try container.decode(String.self, forKey: .timestamp)
        detail = try container.decode(String.self, forKey: .detail)
        artifactIDs = try container.decode([String].self, forKey: .artifactIDs)
        output = try container.decodeIfPresent(MigrationPublishedOutput.self, forKey: .output)
        error = try container.decodeIfPresent(String.self, forKey: .error)
    }
}

public struct MigrationJournalSnapshot: Sendable {
    public let header: MigrationJournalHeader?
    public let records: [MigrationJournalRecord]
    /// A trailing record without its terminating newline was never acknowledged.
    /// It is ignored on read and truncated before the next append.
    public let truncatedTail: Bool

    public var lastPhase: MigrationPhase? { records.last?.phase }

    public var publishedOutputs: [MigrationPublishedOutput] {
        records.filter { $0.phase == .outputPublished }.compactMap(\.output)
    }

    public var failure: String? {
        records.last(where: { $0.phase == .failed })?.error
    }

    public func reached(_ phase: MigrationPhase) -> Bool {
        records.contains { $0.phase == phase }
    }

    public func record(_ phase: MigrationPhase) -> MigrationJournalRecord? {
        records.last { $0.phase == phase }
    }
}

/// Append-only, fsynced JSONL journal.  A partial trailing line is the only
/// thing this type may discard; a complete malformed line is a hard error.
public struct MigrationJournal: Sendable {
    public let directoryURL: URL
    public let transactionID: MigrationTransactionID

    private static let headerName = "header.json"
    private static let journalName = "journal.jsonl"
    private static let maximumJournalBytes = 64 * 1024 * 1024
    private static let maximumHeaderBytes = 1024 * 1024

    public init(directoryURL: URL, transactionID: MigrationTransactionID) throws {
        guard directoryURL.isFileURL, directoryURL.path.hasPrefix("/") else {
            throw MigrationError.invalidPath(directoryURL.path)
        }
        self.directoryURL = directoryURL.standardizedFileURL
        self.transactionID = transactionID
    }

    public func createHeader(_ header: MigrationJournalHeader) throws {
        guard header.transactionID == transactionID else {
            throw MigrationError.invalidArgument("journal header transaction id does not match")
        }
        let directory = try MigrationPrivateDirectory.openExisting(directoryURL)
        defer { directory.close() }
        if try directory.exists(Self.headerName) {
            guard let existing = try readHeader(directory) else {
                throw MigrationError.journalCorrupt("header file exists but could not be read")
            }
            guard existing.planFingerprint == header.planFingerprint,
                  existing.transactionID == header.transactionID,
                  existing.sourceRoot == header.sourceRoot,
                  existing.workspaceRoot == header.workspaceRoot,
                  existing.stagingRoot == header.stagingRoot,
                  existing.targetRoot == header.targetRoot,
                  existing.sourceManifestDigest == header.sourceManifestDigest else {
                throw MigrationError.phaseConflict("journal header belongs to a different migration plan")
            }
            return
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(header)
        try directory.atomicWrite(Self.headerName, data: data)
        try directory.synchronize()
    }

    public func readHeader() throws -> MigrationJournalHeader? {
        let directory = try MigrationPrivateDirectory.openExisting(directoryURL)
        defer { directory.close() }
        return try readHeader(directory)
    }

    public func snapshot() throws -> MigrationJournalSnapshot {
        let directory = try MigrationPrivateDirectory.openExisting(directoryURL)
        defer { directory.close() }
        let header = try readHeader(directory)
        guard try directory.exists(Self.journalName) else {
            return MigrationJournalSnapshot(header: header, records: [], truncatedTail: false)
        }
        let data = try directory.read(Self.journalName, maximum: Self.maximumJournalBytes)
        let decoded = try Self.decode(data)
        return MigrationJournalSnapshot(
            header: header, records: decoded.records, truncatedTail: decoded.truncatedTail
        )
    }

    public func append(
        phase: MigrationPhase,
        detail: String,
        artifactIDs: [String] = [],
        output: MigrationPublishedOutput? = nil,
        error: String? = nil
    ) throws -> MigrationJournalRecord {
        let directory = try MigrationPrivateDirectory.openExisting(directoryURL)
        defer { directory.close() }
        _ = try repairPartialTail(directory)
        let snapshot = try readExistingRecords(directory)
        let record = MigrationJournalRecord(
            sequence: snapshot.count,
            phase: phase,
            detail: detail,
            artifactIDs: artifactIDs,
            output: output,
            error: error
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        var line = try encoder.encode(record)
        line.append(0x0A)

        let fd = openat(
            directory.descriptor, Self.journalName,
            O_WRONLY | O_APPEND | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600
        )
        guard fd >= 0 else { throw MigrationError.io(operation: "open journal", code: errno) }
        defer { close(fd) }
        let signature = try MigrationFileSignature(fd)
        guard signature.kind == S_IFREG, signature.owner == getuid(),
              signature.links == 1, signature.mode & 0o077 == 0 else {
            throw MigrationError.unsafePermissions("journal file")
        }
        try MigrationFS.writeAll(fd: fd, data: line)
        guard fsync(fd) == 0 else { throw MigrationError.io(operation: "fsync journal", code: errno) }
        try directory.synchronize()
        return record
    }

    /// Truncates only an unterminated trailing line.  Returns true when bytes
    /// were discarded.
    public func repairPartialTail() throws -> Bool {
        let directory = try MigrationPrivateDirectory.openExisting(directoryURL)
        defer { directory.close() }
        return try repairPartialTail(directory)
    }

    private func readHeader(_ directory: TransferDirectory) throws -> MigrationJournalHeader? {
        guard try directory.exists(Self.headerName) else { return nil }
        let data = try directory.read(Self.headerName, maximum: Self.maximumHeaderBytes)
        let header: MigrationJournalHeader
        do {
            header = try JSONDecoder().decode(MigrationJournalHeader.self, from: data)
        } catch {
            throw MigrationError.journalCorrupt(
                "header is invalid: \(String(describing: error))"
            )
        }
        guard header.schema == MigrationJournalHeader.currentSchema,
              header.transactionID == transactionID,
              MigrationHash.isSHA256Hex(header.planFingerprint),
              MigrationHash.isSHA256Hex(header.sourceManifestDigest) else {
            throw MigrationError.journalCorrupt("header metadata is invalid")
        }
        return header
    }

    private func readExistingRecords(_ directory: TransferDirectory) throws -> [MigrationJournalRecord] {
        guard try directory.exists(Self.journalName) else { return [] }
        let data = try directory.read(Self.journalName, maximum: Self.maximumJournalBytes)
        return try Self.decode(data).records
    }

    private func repairPartialTail(_ directory: TransferDirectory) throws -> Bool {
        guard try directory.exists(Self.journalName) else { return false }
        let fd = openat(
            directory.descriptor, Self.journalName,
            O_RDWR | O_NOFOLLOW | O_CLOEXEC
        )
        guard fd >= 0 else { throw MigrationError.io(operation: "open journal", code: errno) }
        defer { close(fd) }
        let signature = try MigrationFileSignature(fd)
        guard signature.kind == S_IFREG, signature.owner == getuid(),
              signature.links == 1, signature.mode & 0o077 == 0 else {
            throw MigrationError.unsafePermissions("journal file")
        }
        guard signature.size <= Int64(Self.maximumJournalBytes) else {
            throw MigrationError.journalCorrupt("journal exceeds its size limit")
        }
        guard signature.size > 0 else { return false }
        let last = try readLastByte(fd: fd, size: signature.size)
        guard last != 0x0A else { return false }
        let offset = try lastNewlineOffset(fd: fd, size: signature.size)
        guard ftruncate(fd, offset) == 0 else {
            throw MigrationError.io(operation: "ftruncate journal", code: errno)
        }
        guard fsync(fd) == 0 else { throw MigrationError.io(operation: "fsync journal", code: errno) }
        try directory.synchronize()
        _ = try? append(
            phase: .journalRepaired,
            detail: "discarded an unacknowledged partial journal record"
        )
        return true
    }

    private func readLastByte(fd: Int32, size: Int64) throws -> UInt8 {
        var byte: UInt8 = 0
        let count = pread(fd, &byte, 1, off_t(size - 1))
        guard count == 1 else { throw MigrationError.io(operation: "pread journal", code: errno) }
        return byte
    }

    private func lastNewlineOffset(fd: Int32, size: Int64) throws -> off_t {
        let chunkSize = 64 * 1024
        var end = size
        var buffer = [UInt8](repeating: 0, count: chunkSize)
        while end > 0 {
            let start = max(0, end - Int64(chunkSize))
            let length = Int(end - start)
            let count = pread(fd, &buffer, length, off_t(start))
            guard count == length else { throw MigrationError.io(operation: "pread journal", code: errno) }
            if let index = buffer[0..<length].lastIndex(of: 0x0A) {
                return off_t(start) + off_t(index + 1)
            }
            end = start
        }
        return 0
    }

    private static func decode(
        _ data: Data
    ) throws -> (records: [MigrationJournalRecord], truncatedTail: Bool) {
        var records: [MigrationJournalRecord] = []
        var truncatedTail = false
        let lines = data.split(separator: 0x0A, omittingEmptySubsequences: false)
        for (index, line) in lines.enumerated() {
            if line.isEmpty {
                if index == lines.count - 1 { continue }
                throw MigrationError.journalCorrupt("empty complete journal line at \(index)")
            }
            let isLast = index == lines.count - 1
            let unterminated = isLast && (data.last != 0x0A)
            if unterminated {
                // A record without its terminating newline was never
                // acknowledged.  Ignore it even when the JSON happens to be
                // complete, so a crash cannot promote a half-durable record.
                truncatedTail = true
                continue
            }
            let record: MigrationJournalRecord
            do {
                record = try JSONDecoder().decode(MigrationJournalRecord.self, from: Data(line))
            } catch {
                throw MigrationError.journalCorrupt("unreadable record at line \(index + 1)")
            }
            guard record.sequence == records.count else {
                throw MigrationError.journalCorrupt("journal sequence is not contiguous")
            }
            if let output = record.output, !MigrationHash.isSHA256Hex(output.sha256) {
                throw MigrationError.journalCorrupt("published output digest is invalid")
            }
            records.append(record)
        }
        return (records, truncatedTail)
    }
}
