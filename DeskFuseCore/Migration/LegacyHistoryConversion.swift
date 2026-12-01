import CryptoKit
import Darwin
import Foundation

public struct LegacyHistoryConversionOptions {
    public let sourceRoot: URL
    public let databaseURL: URL
    public let blobDirectoryURL: URL
    public let workRoot: URL
    public let newLocalDeviceID: DeviceID
    public let expectedDatabaseSHA256: String?
    public let expectedDatabaseBytes: Int?
    public let limits: LegacyHistoryLimits
    public let databaseArtifactID: MigrationArtifactID
    public let blobArtifactID: MigrationArtifactID
    public let shouldCancel: () -> Bool
    public let progress: (LegacyHistoryProgress) -> Void

    public init(
        sourceRoot: URL,
        databaseURL: URL,
        blobDirectoryURL: URL,
        workRoot: URL,
        newLocalDeviceID: DeviceID,
        expectedDatabaseSHA256: String? = nil,
        expectedDatabaseBytes: Int? = nil,
        limits: LegacyHistoryLimits = LegacyHistoryLimits(),
        databaseArtifactID: MigrationArtifactID? = nil,
        blobArtifactID: MigrationArtifactID? = nil,
        shouldCancel: @escaping () -> Bool = { false },
        progress: @escaping (LegacyHistoryProgress) -> Void = { _ in }
    ) throws {
        self.sourceRoot = sourceRoot
        self.databaseURL = databaseURL
        self.blobDirectoryURL = blobDirectoryURL
        self.workRoot = workRoot
        self.newLocalDeviceID = newLocalDeviceID
        guard expectedDatabaseBytes == nil || expectedDatabaseBytes! >= 0 else {
            throw MigrationError.invalidArgument("expectedDatabaseBytes must be nonnegative")
        }
        self.expectedDatabaseSHA256 = expectedDatabaseSHA256
        self.expectedDatabaseBytes = expectedDatabaseBytes
        try limits.validate()
        self.limits = limits
        self.databaseArtifactID = try databaseArtifactID ?? MigrationArtifactID("legacy-history-database")
        self.blobArtifactID = try blobArtifactID ?? MigrationArtifactID("legacy-history-blobs")
        guard self.databaseArtifactID != self.blobArtifactID else {
            throw MigrationError.invalidArgument("history database and Blob artifact ids must differ")
        }
        self.shouldCancel = shouldCancel
        self.progress = progress
    }
}

public struct LegacyHistoryConversion {
    public let sourceEntries: [MigrationSourceEntry]
    public let planItems: [MigrationPlanItem]
    public let reportJSON: Data
    public let sidecarJSON: Data
    public let workDirectory: URL
    public let temporaryFiles: [URL]
    public let status: String
    public let isComplete: Bool

    public func makePlan() throws -> MigrationPlan {
        try MigrationPlan(
            sourceManifest: MigrationSourceManifest(entries: sourceEntries),
            items: planItems
        )
    }

    /// Removes only directories and files this conversion created below its
    /// explicit work root.  Call after the migration transaction has staged
    /// (or failed) the mapped output files.
    public func cleanup() {
        try? FileManager.default.removeItem(at: workDirectory)
    }
}

public struct LegacyHistoryConverter {
    public init() {}

    public func convert(options: LegacyHistoryConversionOptions) throws -> LegacyHistoryConversion {
        let sourceRoot = try MigrationPaths.canonicalExisting(options.sourceRoot)
        let workRoot = try MigrationPaths.canonicalCandidate(options.workRoot)
        guard !MigrationPaths.isSameOrAncestor(sourceRoot, of: workRoot),
              !MigrationPaths.isSameOrAncestor(workRoot, of: sourceRoot) else {
            throw MigrationError.pathOverlap(
                "history work root \(workRoot.path) overlaps the v1 source root \(sourceRoot.path)"
            )
        }
        try Self.requirePrivateWorkRoot(options.workRoot)
        let workDirectory = options.workRoot.appendingPathComponent(
            "legacy-history-\(UUID().uuidString.lowercased())", isDirectory: true
        )
        try FileManager.default.createDirectory(
            at: workDirectory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700]
        )
        do {
            let materializationRoot = workDirectory.appendingPathComponent("materialized", isDirectory: true)
            let readOptions = LegacyHistoryReadOptions(
                sourceRoot: options.sourceRoot,
                databaseURL: options.databaseURL,
                blobDirectoryURL: options.blobDirectoryURL,
                materializationRoot: materializationRoot,
                expectedDatabaseSHA256: options.expectedDatabaseSHA256,
                expectedDatabaseBytes: options.expectedDatabaseBytes,
                limits: options.limits,
                shouldCancel: options.shouldCancel,
                progress: options.progress
            )
            let verifiedBlobRoot = try LegacyHistoryFS.openDirectory(options.blobDirectoryURL, under: sourceRoot)
            close(verifiedBlobRoot.fd)
            // Bind the later protected backup to precisely the source tree
            // from which this conversion was made, including orphan Blobs.
            let blobDigest = try MigrationTree.digest(
                url: options.blobDirectoryURL, kind: .directory, privateOnly: false
            )
            let read = try LegacyHistoryReader(options: readOptions).read()
            guard try MigrationTree.digest(url: options.blobDirectoryURL, kind: .directory, privateOnly: false) == blobDigest else {
                throw MigrationError.sourceChanged("v1 Blob tree changed during history conversion")
            }
            let analysis = try LegacyHistoryAnalysis(
                read: read, options: options
            ).analyze()

            let hasBlocking = analysis.issues.contains { $0.severity == .blocking }
            let status: String = hasBlocking ? "blocked" : (analysis.isPartial ? "partial" : "complete")
            var verification = LegacyHistoryReport.Verification(
                entries: 0, offers: 0, representations: 0, blobs: 0, bytes: 0,
                contentHashesChecked: 0, contentHashesMatched: 0,
                blobsChecked: 0, blobsMatched: 0,
                titlesChecked: 0, titlesMatched: 0,
                listsChecked: 0, listsMatched: 0,
                membershipsChecked: 0, membershipsMatched: 0, ok: false
            )
            var outputs: [MigrationOutput] = []
            var counts = analysis.counts

            if !hasBlocking {
                let historyDirectory = workDirectory.appendingPathComponent("History", isDirectory: true)
                let imported = try ClipboardHistoryStore.importMigration(
                    at: historyDirectory, entries: analysis.entries,
                    source: options.newLocalDeviceID, lists: analysis.migrationLists
                )
                verification = try verifyV2(
                    historyDirectory: historyDirectory,
                    expected: analysis.entries,
                    expectedLists: analysis.migrationLists,
                    imported: imported,
                    limits: options.limits,
                    shouldCancel: options.shouldCancel
                )
                guard verification.ok else {
                    throw MigrationError.verificationFailed(
                        "v2 history content hash or Blob verification failed"
                    )
                }
                counts.importedEntries = imported.entries
                counts.importedOffers = imported.offers
                counts.importedRepresentations = imported.representations
                counts.importedBlobs = verification.blobs
                counts.importedInlineBlobs = imported.inlineBlobs
                counts.importedExternalBlobs = imported.externalBlobs
                counts.importedBytes = verification.bytes
                counts.importedTitles = imported.titles
                counts.importedLists = imported.lists
                counts.importedMemberships = imported.listMembers
                let database = historyDirectory.appendingPathComponent("history.sqlite")
                outputs.append(try Self.output(
                    id: "legacy-history-v2-database",
                    path: "History/history.sqlite",
                    file: database
                ))
                let blobDirectory = historyDirectory.appendingPathComponent("blobs", isDirectory: true)
                for hash in try Self.externalBlobHashes(database: database) {
                    outputs.append(try Self.output(
                        id: "legacy-history-v2-blob-\(hash)",
                        path: "History/blobs/\(hash)",
                        file: blobDirectory.appendingPathComponent(hash)
                    ))
                }
            }

            let report = LegacyHistoryReport(
                schema: 1,
                status: status,
                complete: !hasBlocking && !analysis.isPartial,
                source: analysis.source,
                counts: counts,
                issues: analysis.issues,
                entries: analysis.reportEntries,
                lists: analysis.lists,
                verification: verification
            )
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            let reportJSON = try encoder.encode(report)
            let sidecar = LegacyHistorySidecar(
                schema: 1,
                source: analysis.source,
                records: read.records.map {
                    LegacyHistorySidecar.Record(
                        key: $0.key, revision: $0.revision, author: $0.author,
                        deleted: $0.deleted, value: $0.value
                    )
                },
                items: analysis.sidecarItems
            )
            let sidecarJSON = try encoder.encode(sidecar)
            guard reportJSON.count <= options.limits.maximumReportBytes,
                  sidecarJSON.count <= options.limits.maximumReportBytes else {
                throw MigrationError.unsupportedConversion(
                    "v1 history report exceeds the \(options.limits.maximumReportBytes)-byte report budget"
                )
            }

            let reportPath = try MigrationRelativePath("migration/legacy-history-report.json")
            let sidecarPath = try MigrationRelativePath("migration/legacy-history-source.json")
            outputs.append(try MigrationOutput(
                id: try MigrationArtifactID("legacy-history-report"),
                relativePath: reportPath,
                content: .convertedData(reportJSON),
                finalMode: 0o600,
                expectedSHA256: MigrationHash.sha256Hex(reportJSON)
            ))
            outputs.append(try MigrationOutput(
                id: try MigrationArtifactID("legacy-history-source"),
                relativePath: sidecarPath,
                content: .convertedData(sidecarJSON),
                finalMode: 0o600,
                expectedSHA256: MigrationHash.sha256Hex(sidecarJSON)
            ))

            let activation: MigrationActivationPolicy = hasBlocking ? .stagedForUserReview : .readyForV2
            if hasBlocking {
                for output in outputs {
                    guard output.relativePath.rawValue.hasPrefix("migration/") else {
                        throw MigrationError.invalidArgument("blocked history conversion cannot publish active outputs")
                    }
                }
            }
            let databaseItem = try MigrationPlanItem(
                sourceID: options.databaseArtifactID,
                disposition: .convertToV2,
                activation: activation,
                outputs: outputs,
                issues: analysis.issues
            )
            let blobItem = try MigrationPlanItem(
                sourceID: options.blobArtifactID,
                disposition: .backupOnly,
                activation: .backupOnly,
                outputs: [],
                issues: [MigrationConversionIssue(
                    field: options.blobArtifactID.rawValue,
                    severity: .note,
                    reason: "v1 Blob tree is retained in the protected backup; referenced bytes are converted into v2 outputs"
                )]
            )
            let entries = [
                try MigrationSourceEntry(
                    id: options.databaseArtifactID,
                    sourceURL: options.databaseURL,
                    kind: .sqliteDatabase,
                    role: .clipboardHistory,
                    expectedByteCount: UInt64(read.databaseBytes),
                    expectedSHA256: read.databaseSHA256
                ),
                try MigrationSourceEntry(
                    id: options.blobArtifactID,
                    sourceURL: options.blobDirectoryURL,
                    kind: .directory,
                    role: .clipboardBlobs,
                    expectedByteCount: blobDigest.byteCount,
                    expectedSHA256: blobDigest.sha256
                ),
            ]
            return LegacyHistoryConversion(
                sourceEntries: entries,
                planItems: [databaseItem, blobItem],
                reportJSON: reportJSON,
                sidecarJSON: sidecarJSON,
                workDirectory: workDirectory,
                temporaryFiles: read.temporaryFiles,
                status: status,
                isComplete: !hasBlocking && !analysis.isPartial
            )
        } catch {
            try? FileManager.default.removeItem(at: workDirectory)
            throw error
        }
    }

    private static func requirePrivateWorkRoot(_ root: URL) throws {
        let directory = try MigrationPrivateDirectory.openOrCreate(root)
        directory.close()
    }

    private static func output(id: String, path: String, file: URL) throws -> MigrationOutput {
        let digest = try MigrationTree.digest(url: file, kind: .file, privateOnly: true)
        return try MigrationOutput(
            id: try MigrationArtifactID(id),
            relativePath: try MigrationRelativePath(path),
            content: .convertedFile(try MigrationConvertedFile(
                url: file, sha256: digest.sha256, byteCount: digest.byteCount
            )),
            finalMode: 0o600,
            expectedSHA256: digest.sha256
        )
    }

    private static func externalBlobHashes(database: URL) throws -> [String] {
        let db = try LegacySQLite(path: database.path, shouldCancel: { false })
        defer { db.close() }
        return try db.rows("SELECT hash FROM blobs WHERE inline_data IS NULL ORDER BY hash")
            .compactMap { $0["hash"]?.text }
    }
}

struct LegacyHistoryReport: Codable {
    struct Source: Codable {
        let schemaVersion: Int64
        let databaseSHA256: String
        let databaseBytes: Int
        let blobRows: Int
        let blobFiles: Int
        let legacyRows: Int
        let records: Int
        let lists: Int
        let memberships: Int
    }

    struct Counts: Codable {
        var v1Items: Int
        var v1LegacyRows: Int
        var v1BlobRows: Int
        var v1BlobFiles: Int
        var v1Records: Int
        var v1Lists: Int
        var v1Memberships: Int
        var deletedItems: Int
        var deduplicatedItems: Int
        var titleConflicts: Int
        var referenceEntries: Int
        var blockingIssues: Int
        var importedEntries: Int
        var importedOffers: Int
        var importedRepresentations: Int
        var importedBlobs: Int
        var importedInlineBlobs: Int
        var importedExternalBlobs: Int
        var importedBytes: Int
        var importedTitles: Int
        var importedLists: Int
        var importedMemberships: Int
    }

    struct Format: Codable {
        let type: String
        let sha256: String?
        let bytes: Int
        let active: Bool
        let reason: String?
    }

    struct Entry: Codable {
        let v1IDs: [Int64]
        let globalIDs: [String]
        let contentHash: String?
        let referenceKey: String?
        let formats: [Format]
        let favorite: Bool
        let offlineFavorite: Bool
        let lastUsedMilliseconds: Int64
        let copiedMilliseconds: Int64?
        let importedMilliseconds: Int64?
        let preview: String
        let title: String?
        let titleConflict: Bool
        let byteCount: Int
        let lists: [String]
        let reasons: [String]
    }

    struct List: Codable {
        let id: String
        let name: String
        let kind: String
        let position: Int64
        let deleted: Bool
        let members: [String]
    }

    struct Verification: Codable {
        let entries: Int
        let offers: Int
        let representations: Int
        let blobs: Int
        let bytes: Int
        let contentHashesChecked: Int
        let contentHashesMatched: Int
        let blobsChecked: Int
        let blobsMatched: Int
        let titlesChecked: Int
        let titlesMatched: Int
        let listsChecked: Int
        let listsMatched: Int
        let membershipsChecked: Int
        let membershipsMatched: Int
        let ok: Bool
    }

    let schema: Int
    let status: String
    let complete: Bool
    let source: Source
    let counts: Counts
    let issues: [MigrationConversionIssue]
    let entries: [Entry]
    let lists: [List]
    let verification: Verification
}

struct LegacyHistorySidecar: Codable {
    struct Record: Codable {
        let key: String
        let revision: Int64
        let author: String
        let deleted: Bool
        let value: String
    }

    struct Item: Codable {
        let id: Int64
        let globalID: String
        let digest: String
        let summary: String
        let copiedMilliseconds: Int64?
        let importedMilliseconds: Int64?
        let lastUsedMilliseconds: Int64?
        let ordinary: Bool
        let remote: Bool
        let blobHash: String?
        let originDevice: String?
        let title: String?
        let ocrText: String?
        let ocrVersion: Int64
        let encodedSHA256: String?
        let encodedBytes: Int
        let referenceReason: String?
        let fileURLs: [String]
        let formats: [LegacyHistoryReport.Format]
        let lists: [String]
        let issues: [String]
        let status: String
    }

    let schema: Int
    let source: LegacyHistoryReport.Source
    let records: [Record]
    let items: [Item]
}

private struct LegacyConvertedEntry {
    var contentHash: Data?
    var referenceKey: String?
    var preview: String
    var titles: [String: Int64]
    var sourceAppID: String
    var searchText: String
    var lastUsedMilliseconds: Int64
    var copiedMilliseconds: Int64?
    var importedMilliseconds: Int64?
    var favorite: Bool
    var offlineFavorite: Bool
    var representations: [HistoryMigrationEntry.Representation]
    var ocr: HistoryMigrationEntry.OCR?
    var v1IDs: [Int64]
    var globalIDs: [String]
    var formatReports: [LegacyHistoryReport.Format]
    var lists: [String]
    var reasons: [String]
    var byteCount: Int
}

private enum LegacyV2ContentHash {
    static func compute(_ representations: [(type: String, byteCount: Int, sha256: Data)]) -> Data {
        var canonical = Data("DeskFuse/v2/clipboard-content\0".utf8)
        for item in representations.sorted(by: { $0.type < $1.type }) {
            canonical.append(UInt32(item.type.utf8.count).littleEndianData)
            canonical.append(Data(item.type.utf8))
            canonical.append(UInt32(item.byteCount).littleEndianData)
            canonical.append(item.sha256)
        }
        return Data(SHA256.hash(data: canonical))
    }
}

enum LegacyDeterministicUUID {
    static func make(_ material: String) -> UUID {
        var bytes = Array(SHA256.hash(data: Data(material.utf8)).prefix(16))
        bytes[6] = (bytes[6] & 0x0F) | 0x50
        bytes[8] = (bytes[8] & 0x3F) | 0x80
        return UUID(uuid: (
            bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
            bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]
        ))
    }
}

private final class LegacyHistoryAnalysis {
    struct Output {
        var entries: [HistoryMigrationEntry]
        var issues: [MigrationConversionIssue]
        var counts: LegacyHistoryReport.Counts
        var reportEntries: [LegacyHistoryReport.Entry]
        var lists: [LegacyHistoryReport.List]
        var migrationLists: [HistoryMigrationList]
        var sidecarItems: [LegacyHistorySidecar.Item]
        var source: LegacyHistoryReport.Source
        var isPartial: Bool
    }

    private struct ParsedList {
        let id: String
        let name: String
        let kind: String
        let position: Int64
        let deleted: Bool
    }

    private let read: LegacyHistoryReadResult
    private let options: LegacyHistoryConversionOptions
    private var issues: [MigrationConversionIssue] = []
    private var converted: [String: LegacyConvertedEntry] = [:]
    private var order: [String] = []
    private var lists: [String: ParsedList] = [:]
    private var memberships: [String: Set<String>] = [:]
    private var membershipItems: Set<String> = []
    private var membershipLists: [String: Set<String>] = [:]
    private var deletedItems: Set<String> = []
    private var deduplicated = 0
    private var referenceEntries = 0
    private var sidecarItems: [LegacyHistorySidecar.Item] = []
    private var itemByGlobal: [String: LegacyItemRecord] = [:]

    init(read: LegacyHistoryReadResult, options: LegacyHistoryConversionOptions) {
        self.read = read
        self.options = options
    }

    func analyze() throws -> Output {
        try parseRecords()
        for record in read.items {
            itemByGlobal[record.globalID] = record
        }
        try validateMemberships()

        for item in read.items {
            try analyzeItem(item)
        }
        let entries = order.compactMap { converted[$0] }.map(historyEntry)
        let reportEntries = entries.map { reportEntry($0) }
        let titleConflicts = converted.values.filter { $0.titles.count > 1 }.count
        if titleConflicts > 0 {
            issues.append(.init(
                field: "cl_items.title",
                severity: .note,
                reason: "\(titleConflicts) deduplicated content rows have multiple v1 titles; the newest title is stored in v2 and every source title remains in legacy-history-source.json"
            ))
        }
        if lists.values.contains(where: { $0.kind == "smart" && !$0.deleted }) {
            issues.append(.init(
                field: "cl_records.smart_list",
                severity: .note,
                reason: "v1 smart list definitions are dynamic queries; their names and source definitions remain in the report/sidecar and are not materialized as v2 manual lists"
            ))
        }
        let migrationLists = makeMigrationLists()
        if read.items.contains(where: { item in
            (item.snapshot?.fileURLs.isEmpty == false)
                || (item.snapshot?.representations.contains(where: { $0.isFileReference }) ?? false)
        }) {
            issues.append(.init(
                field: "cl_items.file_references",
                severity: .unsupported,
                reason: "v1 file paths/references are preserved in the sidecar; file bytes are not copied into history"
            ))
        }
        if referenceEntries > 0 {
            issues.append(.init(
                field: "cl_items.remote",
                severity: .unsupported,
                reason: "v1 remote index rows without a local payload are imported as reference-only history"
            ))
        }
        issues = deduplicateIssues(issues)
        let blocking = issues.filter { $0.severity == .blocking }.count
        let isPartial = issues.contains { $0.severity != .note }
            || referenceEntries > 0
        let counts = LegacyHistoryReport.Counts(
            v1Items: read.items.count - read.legacyRowCount,
            v1LegacyRows: read.legacyRowCount,
            v1BlobRows: read.blobRowCount,
            v1BlobFiles: read.blobFileCount,
            v1Records: read.records.count,
            v1Lists: lists.count,
            v1Memberships: membershipLists.values.reduce(0) { $0 + $1.count },
            deletedItems: deletedItems.count,
            deduplicatedItems: deduplicated,
            titleConflicts: titleConflicts,
            referenceEntries: referenceEntries,
            blockingIssues: blocking,
            importedEntries: 0,
            importedOffers: 0,
            importedRepresentations: 0,
            importedBlobs: 0,
            importedInlineBlobs: 0,
            importedExternalBlobs: 0,
            importedBytes: 0,
            importedTitles: 0,
            importedLists: 0,
            importedMemberships: 0
        )
        let source = LegacyHistoryReport.Source(
            schemaVersion: read.schemaVersion,
            databaseSHA256: read.databaseSHA256,
            databaseBytes: read.databaseBytes,
            blobRows: read.blobRowCount,
            blobFiles: read.blobFileCount,
            legacyRows: read.legacyRowCount,
            records: read.records.count,
            lists: lists.count,
            memberships: counts.v1Memberships
        )
        let resolvedLists = lists.values
            .sorted { $0.id < $1.id }
            .map {
                LegacyHistoryReport.List(
                    id: $0.id, name: $0.name, kind: $0.kind, position: $0.position,
                    deleted: $0.deleted,
                    members: Array(membershipLists[$0.id] ?? []).sorted()
                )
            }
        return Output(
            entries: entries,
            issues: issues,
            counts: counts,
            reportEntries: reportEntries,
            lists: resolvedLists,
            migrationLists: migrationLists,
            sidecarItems: sidecarItems,
            source: source,
            isPartial: isPartial
        )
    }

    private func parseRecords() throws {
        for record in read.records {
            if record.key.hasPrefix("list:") {
                let id = String(record.key.dropFirst(5))
                guard !id.isEmpty, id.utf8.count <= 128, !id.utf8.contains(0) else {
                    issues.append(.init(
                        field: record.key, severity: .blocking,
                        reason: "v1 list id is empty or exceeds the accepted bounds"
                    ))
                    continue
                }
                guard let object = jsonObject(record.value) else {
                    if record.deleted, !id.isEmpty {
                        lists[id] = ParsedList(
                            id: id, name: "", kind: "unknown", position: 0, deleted: true
                        )
                        continue
                    }
                    issues.append(.init(
                        field: record.key, severity: .blocking,
                        reason: "v1 list record is not a JSON object"
                    ))
                    continue
                }
                let name = object["name"] as? String ?? ""
                let kind = object["kind"] as? String ?? "unknown"
                let position = (object["position"] as? NSNumber)?.int64Value ?? 0
                if let valueID = object["id"] as? String, valueID != id {
                    issues.append(.init(
                        field: record.key, severity: .blocking,
                        reason: "v1 list key and embedded id disagree"
                    ))
                    continue
                }
                guard name.utf8.count <= 4096, kind.utf8.count <= 64 else {
                    issues.append(.init(
                        field: record.key, severity: .blocking,
                        reason: "v1 list record exceeds the accepted bounds"
                    ))
                    continue
                }
                guard record.deleted || kind == "manual" || kind == "smart" else {
                    issues.append(.init(
                        field: record.key, severity: .blocking,
                        reason: "v1 list kind \(kind) has no known membership semantics"
                    ))
                    continue
                }
                lists[id] = ParsedList(
                    id: id, name: name, kind: kind, position: position, deleted: record.deleted
                )
            } else if record.key.hasPrefix("member:") && !record.deleted {
                guard let object = jsonObject(record.value),
                      let listID = object["list_id"] as? String,
                      let itemID = object["item_id"] as? String,
                      !listID.isEmpty, !itemID.isEmpty,
                      listID.utf8.count <= 128, itemID.utf8.count <= 512 else {
                    issues.append(.init(
                        field: record.key, severity: .blocking,
                        reason: "v1 membership record is not a valid list/item pair"
                    ))
                    continue
                }
                guard let list = lists[listID] else {
                    issues.append(.init(
                        field: record.key, severity: .blocking,
                        reason: "v1 membership references a missing list \(listID)"
                    ))
                    continue
                }
                guard record.key == "member:\(listID):\(itemID)" else {
                    issues.append(.init(
                        field: record.key, severity: .blocking,
                        reason: "v1 membership key and value disagree"
                    ))
                    continue
                }
                if list.deleted { continue }
                membershipLists[listID, default: []].insert(itemID)
                if list.kind == "manual" {
                    memberships[stripArchive(itemID), default: []].insert(listID)
                    membershipItems.insert(itemID)
                }
            } else if record.key.hasPrefix("item:") && record.deleted {
                let id = String(record.key.dropFirst(5))
                if !id.isEmpty { deletedItems.insert(id) }
            }
        }
    }

    private func validateMemberships() throws {
        for itemID in membershipItems.sorted() {
            let base = stripArchive(itemID)
            let resolved = itemByGlobal[itemID] != nil
                || itemByGlobal[base] != nil
                || itemByGlobal["archive:" + base] != nil
            if !resolved, !deletedItems.contains(itemID), !deletedItems.contains(base) {
                issues.append(.init(
                    field: "cl_records.member.\(itemID)",
                    severity: .unsupported,
                    reason: "a v1 manual-list member has no corresponding history row; preserved in the migration report/sidecar and omitted from v2 list memberships"
                ))
            }
        }
    }

    private func makeMigrationLists() -> [HistoryMigrationList] {
        var historyIDByGlobal: [String: UUID] = [:]
        for (key, entry) in converted {
            let historyID = LegacyDeterministicUUID.make("history\0" + key)
            for globalID in entry.globalIDs {
                let base = stripArchive(globalID)
                historyIDByGlobal[globalID] = historyID
                historyIDByGlobal[base] = historyID
                historyIDByGlobal["archive:" + base] = historyID
            }
        }
        return lists.values
            .filter { list in
                guard list.kind == "manual", !list.deleted else { return false }
                guard !list.name.isEmpty else {
                    issues.append(.init(
                        field: "cl_records.list.\(list.id)",
                        severity: .unsupported,
                        reason: "v1 manual list has no name; its definition and memberships remain in the report/sidecar and are not materialized as a v2 named list"
                    ))
                    return false
                }
                return true
            }
            .sorted { $0.position == $1.position ? $0.id < $1.id : $0.position < $1.position }
            .map { list in
                var seen: Set<UUID> = []
                let members = (membershipLists[list.id] ?? []).sorted().compactMap { itemID -> UUID? in
                    guard let historyID = historyIDByGlobal[itemID] ?? historyIDByGlobal[stripArchive(itemID)],
                          seen.insert(historyID).inserted else { return nil }
                    return historyID
                }
                return HistoryMigrationList(
                    id: list.id, name: list.name, position: list.position, members: members
                )
            }
    }

    private func analyzeItem(_ item: LegacyItemRecord) throws {
        if deletedItems.contains(item.globalID) {
            sidecarItems.append(sidecarItem(item, formats: [], status: "tombstone"))
            return
        }
        if item.issues.contains(where: { $0.severity == .blocking }) {
            issues.append(contentsOf: item.issues)
            sidecarItems.append(sidecarItem(item, formats: sidecarFormats(item), status: "blocked"))
            return
        }
        // v1 has no independent favorite flag. Archive rows and manual-list
        // membership belong to list semantics; promoting either to `favorite`
        // would make the two v2 concepts indistinguishable.
        let favorite = false
        let listNames = listNames(for: item)
        let fallbackPreview = preview(item)
        let appID = sourceAppID(item)

        guard let snapshot = item.snapshot else {
            let referenceKey = makeReferenceKey(item)
            let entry = LegacyConvertedEntry(
                contentHash: nil,
                referenceKey: referenceKey,
                preview: fallbackPreview,
                titles: titles(for: item),
                sourceAppID: appID,
                searchText: searchText(item, preview: fallbackPreview),
                lastUsedMilliseconds: lastUsed(item),
                copiedMilliseconds: item.copiedMilliseconds,
                importedMilliseconds: item.importedMilliseconds,
                favorite: favorite,
                offlineFavorite: false,
                representations: [],
                ocr: nil,
                v1IDs: [item.id],
                globalIDs: [item.globalID],
                formatReports: [],
                lists: listNames,
                reasons: ["reference-only: \(item.referenceReason ?? "no local snapshot")"],
                byteCount: 0
            )
            referenceEntries += 1
            append(entry, key: referenceKey)
            sidecarItems.append(sidecarItem(item, formats: [], status: "reference"))
            return
        }

        let mapped = mapFormats(snapshot, item: item)
        if mapped.blocking {
            sidecarItems.append(sidecarItem(item, formats: mapped.formats, status: "blocked"))
            return
        }
        if mapped.representations.isEmpty {
            let referenceKey = makeReferenceKey(item)
            var reasons = mapped.reasons
            reasons.append("reference-only: v1 snapshot has no v2-importable local format")
            let entry = LegacyConvertedEntry(
                contentHash: nil, referenceKey: referenceKey,
                preview: fallbackPreview,
                titles: titles(for: item),
                sourceAppID: appID,
                searchText: searchText(item, preview: fallbackPreview),
                lastUsedMilliseconds: lastUsed(item),
                copiedMilliseconds: item.copiedMilliseconds,
                importedMilliseconds: item.importedMilliseconds,
                favorite: favorite, offlineFavorite: false,
                representations: [], ocr: nil,
                v1IDs: [item.id], globalIDs: [item.globalID],
                formatReports: mapped.formats, lists: listNames, reasons: reasons, byteCount: 0
            )
            referenceEntries += 1
            append(entry, key: referenceKey)
            sidecarItems.append(sidecarItem(item, formats: mapped.formats, status: "reference"))
            return
        }

        let contentHash = LegacyV2ContentHash.compute(
            mapped.representations.map { ($0.type, $0.blob.byteCount, $0.blob.sha256) }
        )
        let offerID = LegacyDeterministicUUID.make("offer\0" + contentHash.hexString)
        let clipRepresentations = try mapped.representations.map { item in
            try ClipboardRepresentation(
                type: item.type, blobID: LegacyDeterministicUUID.make(
                    "blob\0\(item.type)\0\(item.blob.sha256.hexString)"
                ),
                byteCount: item.blob.byteCount, sha256: item.blob.sha256
            )
        }
        let offer: ClipboardOffer
        do {
            offer = try ClipboardOffer(
                entryID: offerID, source: options.newLocalDeviceID,
                representations: clipRepresentations, retentionMilliseconds: 600_000
            )
        } catch {
            issues.append(.init(
                field: "cl_items[\(item.id)].formats",
                severity: .blocking,
                reason: "v1 formats cannot be represented by a v2 Offer: \(error)"
            ))
            sidecarItems.append(sidecarItem(item, formats: mapped.formats, status: "blocked"))
            return
        }
        guard offer.contentHash == contentHash else {
            throw MigrationError.verificationFailed("local and store content hash calculations disagree")
        }
        let ocr = makeOCR(item, representations: mapped.representations)
        let entry = LegacyConvertedEntry(
            contentHash: contentHash,
            referenceKey: nil,
            preview: fallbackPreview,
            titles: titles(for: item),
            sourceAppID: appID,
            searchText: searchText(item, preview: fallbackPreview),
            lastUsedMilliseconds: lastUsed(item),
            copiedMilliseconds: item.copiedMilliseconds,
            importedMilliseconds: item.importedMilliseconds,
            favorite: favorite,
            offlineFavorite: favorite && !mapped.hasFileReference && snapshot.fileURLs.isEmpty,
            representations: mapped.historyRepresentations,
            ocr: ocr,
            v1IDs: [item.id],
            globalIDs: [item.globalID],
            formatReports: mapped.formats,
            lists: listNames,
            reasons: mapped.reasons,
            byteCount: mapped.byteCount
        )
        append(entry, key: contentHash.hexString)
        sidecarItems.append(sidecarItem(item, formats: mapped.formats, status: "converted"))
    }

    private struct MappedFormats {
        var representations: [LegacyMaterializedRepresentation]
        var historyRepresentations: [HistoryMigrationEntry.Representation]
        var formats: [LegacyHistoryReport.Format]
        var reasons: [String]
        var hasFileReference: Bool
        var blocking: Bool
        var byteCount: Int
    }

    private func mapFormats(_ snapshot: LegacyMaterializedSnapshot, item: LegacyItemRecord) -> MappedFormats {
        var active: [String: LegacyMaterializedRepresentation] = [:]
        var formats: [LegacyHistoryReport.Format] = []
        var reasons: [String] = []
        var hasFileReference = false
        var blocking = false

        for representation in snapshot.representations {
            let classification = classify(representation)
            formats.append(classification.report)
            if classification.active, let reason = classification.reason {
                reasons.append(reason)
            }
            if classification.fileReference { hasFileReference = true }
            if classification.blocking { blocking = true; continue }
            guard classification.active else { continue }
            if let existing = active[representation.type] {
                if existing.blob.sha256 != representation.blob.sha256 {
                    blocking = true
                    issues.append(.init(
                        field: "cl_items[\(item.id)].formats.\(representation.type)",
                        severity: .blocking,
                        reason: "v1 snapshot contains the same format with different bytes; v2 format keys cannot represent both"
                    ))
                }
                continue
            }
            active[representation.type] = representation
        }

        if !active.values.contains(where: {
            Self.readableTextTypes.contains($0.type) && $0.blob.byteCount > 0
        }),
           let text = snapshot.text, text.byteCount > 0 {
            let representation = LegacyMaterializedRepresentation(
                type: "public.utf8-plain-text",
                blob: text,
                isInternalMarker: false, isFileReference: false
            )
            active[representation.type] = representation
            formats.append(.init(
                type: representation.type, sha256: text.sha256.hexString, bytes: text.byteCount,
                active: true, reason: "synthesized from v1 snapshot.text"
            ))
        }
        if (active["public.png"]?.blob.byteCount ?? 0) == 0, let png = snapshot.png, png.byteCount > 0 {
            let representation = LegacyMaterializedRepresentation(
                type: "public.png", blob: png, isInternalMarker: false, isFileReference: false
            )
            active[representation.type] = representation
            formats.append(.init(
                type: "public.png", sha256: png.sha256.hexString, bytes: png.byteCount,
                active: true, reason: "synthesized from v1 snapshot.png"
            ))
        }
        if active.count > 32 {
            blocking = true
            issues.append(.init(
                field: "cl_items[\(item.id)].formats",
                severity: .blocking,
                reason: "v1 snapshot has more than 32 active formats, exceeding the v2 Offer limit"
            ))
        }
        let representations = active.values.sorted { $0.type < $1.type }
        let history = representations.map { representation in
            HistoryMigrationEntry.Representation(
                type: representation.type,
                sha256: representation.blob.sha256,
                byteCount: representation.blob.byteCount,
                blobID: LegacyDeterministicUUID.make(
                    "blob\0\(representation.type)\0\(representation.blob.sha256.hexString)"
                ),
                source: representation.blob.source
            )
        }
        return MappedFormats(
            representations: representations,
            historyRepresentations: history,
            formats: formats,
            reasons: reasons,
            hasFileReference: hasFileReference,
            blocking: blocking,
            byteCount: representations.reduce(0) { $0 + $1.blob.byteCount }
        )
    }

    private struct Classification {
        let active: Bool
        let fileReference: Bool
        let blocking: Bool
        let reason: String?
        let report: LegacyHistoryReport.Format
    }

    private func classify(_ representation: LegacyMaterializedRepresentation) -> Classification {
        let type = representation.type
        if representation.isInternalMarker || Self.markerTypes.contains(type) || Self.noHistoryTypes.contains(type) {
            return Classification(
                active: false, fileReference: false, blocking: false,
                reason: "internal marker is not user content",
                report: .init(
                    type: type, sha256: representation.blob.sha256.hexString,
                    bytes: representation.blob.byteCount, active: false,
                    reason: "internal marker is not user content"
                )
            )
        }
        if Self.fileReferenceTypes.contains(type) {
            let keep = type == "com.deskfuse.library-file-reference-v1"
            return Classification(
                active: keep, fileReference: true, blocking: false,
                reason: "file reference/path is host-local; file bytes are not copied",
                report: .init(
                    type: type, sha256: representation.blob.sha256.hexString,
                    bytes: representation.blob.byteCount, active: keep,
                    reason: "file reference/path is host-local; file bytes are not copied"
                )
            )
        }
        if !ClipboardRepresentation.allowedType(type) {
            return Classification(
                active: false, fileReference: false, blocking: true,
                reason: "format is not representable in a v2 Offer",
                report: .init(
                    type: type, sha256: representation.blob.sha256.hexString,
                    bytes: representation.blob.byteCount, active: false,
                    reason: "format is not representable in a v2 Offer"
                )
            )
        }
        return Classification(
            active: true, fileReference: false, blocking: false, reason: nil,
            report: .init(
                type: type, sha256: representation.blob.sha256.hexString,
                bytes: representation.blob.byteCount, active: true, reason: nil
            )
        )
    }

    private static let readableTextTypes: Set<String> = [
        "public.utf8-plain-text", "public.plain-text", "NSStringPboardType",
    ]
    private static let markerTypes: Set<String> = [
        "com.deskfuse.clipboard-source-v1",
        "com.deskfuse.clipboard-origin",
        "com.apple.is-remote-clipboard",
        "com.deskfuse.lan-photo-v1",
    ]
    private static let noHistoryTypes: Set<String> = [
        "org.nspasteboard.AutoGeneratedType",
        "org.nspasteboard.TransientType",
        "org.nspasteboard.ConcealedType",
    ]
    private static let fileReferenceTypes: Set<String> = [
        "public.file-url",
        "NSFilenamesPboardType",
        "NSFilesPromisePboardType",
        "com.apple.pasteboard.promised-file-url",
        "com.apple.pasteboard.promised-file-content-type",
        "com.deskfuse.library-file-reference-v1",
    ]

    private func listNames(for item: LegacyItemRecord) -> [String] {
        let base = stripArchive(item.globalID)
        var ids = memberships[base] ?? []
        ids.formUnion(memberships[item.globalID] ?? [])
        return ids.sorted().map { id in
            guard let list = lists[id], !list.name.isEmpty else { return id }
            return list.name
        }
    }

    private func titles(for item: LegacyItemRecord) -> [String: Int64] {
        guard let raw = item.title, !raw.isEmpty else { return [:] }
        let maximum = HistoryCollectionLimits.standard.titleBytes
        let title = utf8Prefix(raw, maximumBytes: maximum)
        if title != raw {
            issues.append(.init(
                field: "cl_items[\(item.id)].title",
                severity: .unsupported,
                reason: "v1 title exceeds the v2 \(maximum)-byte title bound and is preserved in full only in the sidecar"
            ))
        }
        return [title: lastUsed(item)]
    }

    private func stripArchive(_ value: String) -> String {
        value.hasPrefix("archive:") ? String(value.dropFirst(8)) : value
    }

    private func makeReferenceKey(_ item: LegacyItemRecord) -> String {
        let material = "v1-reference\0\(item.globalID)\0\(item.digest)\0\(item.encodedSHA256 ?? "")\0\(item.id)"
        return "v1ref:" + LegacyHistoryHash.sha256(Data(material.utf8)).hexString
    }

    private func sourceAppID(_ item: LegacyItemRecord) -> String {
        guard let object = jsonObject(item.summaryJSON),
              let raw = object["source_app_id"] as? String else {
            return ""
        }
        return ClipboardHistoryStore.normalizeSourceAppID(raw)
    }

    private func preview(_ item: LegacyItemRecord) -> String {
        if let object = jsonObject(item.summaryJSON), let value = object["preview"] as? String {
            return utf8Prefix(value, maximumBytes: 16 * 1024)
        }
        if let text = item.snapshot?.text {
            return utf8Prefix(textPrefix(text, maximum: 1_048_576), maximumBytes: 16 * 1024)
        }
        if let text = item.snapshot?.representations.first(where: { Self.readableTextTypes.contains($0.type) }) {
            return utf8Prefix(textPrefix(text.blob, maximum: 1_048_576), maximumBytes: 16 * 1024)
        }
        return ""
    }

    private func searchText(_ item: LegacyItemRecord, preview: String) -> String {
        var value = item.searchText
        if value.isEmpty {
            value = [preview, item.title ?? "", item.ocrText ?? ""]
                .filter { !$0.isEmpty }
                .joined(separator: "\n")
        }
        if value.isEmpty, let text = item.snapshot?.text {
            value = textPrefix(text, maximum: 1_048_576)
        }
        if value.isEmpty,
           let text = item.snapshot?.representations.first(where: { Self.readableTextTypes.contains($0.type) }) {
            value = textPrefix(text.blob, maximum: 1_048_576)
        }
        return utf8Prefix(value, maximumBytes: 1_048_576)
    }

    private func textPrefix(_ blob: LegacyMaterializedBlob, maximum: Int) -> String {
        let count = min(maximum, blob.byteCount)
        guard count > 0, let data = try? blob.source.read(offset: 0, length: count) else { return "" }
        return String(decoding: data, as: UTF8.self)
    }

    private func utf8Prefix(_ value: String, maximumBytes: Int) -> String {
        var result = ""
        var count = 0
        for character in value {
            let bytes = String(character).utf8.count
            guard count + bytes <= maximumBytes else { break }
            result.append(character)
            count += bytes
        }
        return result
    }

    private func lastUsed(_ item: LegacyItemRecord) -> Int64 {
        max(item.lastUsedMilliseconds ?? 0, max(item.copiedMilliseconds ?? 0, item.importedMilliseconds ?? 0))
    }

    private func makeOCR(
        _ item: LegacyItemRecord,
        representations: [LegacyMaterializedRepresentation]
    ) -> HistoryMigrationEntry.OCR? {
        guard let text = item.ocrText?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else {
            return nil
        }
        guard text.utf8.count <= HistoryRecognizedText.maximumUTF8Bytes else {
            issues.append(.init(
                field: "cl_items[\(item.id)].ocr_text",
                severity: .unsupported,
                reason: "v1 OCR text exceeds the v2 64 KiB derived-text bound and is preserved only in the sidecar"
            ))
            return nil
        }
        guard let image = representations.first(where: {
            ["public.png", "public.tiff"].contains($0.type)
        }) else {
            issues.append(.init(
                field: "cl_items[\(item.id)].ocr_text",
                severity: .unsupported,
                reason: "v1 OCR text has no local image format for the v2 history_ocr relationship; preserved in the sidecar"
            ))
            return nil
        }
        return HistoryMigrationEntry.OCR(
            imageSHA256: image.blob.sha256, text: text, truncated: false
        )
    }

    private func append(_ entry: LegacyConvertedEntry, key: String) {
        guard var existing = converted[key] else {
            converted[key] = entry
            order.append(key)
            return
        }
        existing.v1IDs.append(contentsOf: entry.v1IDs)
        existing.globalIDs.append(contentsOf: entry.globalIDs)
        existing.favorite = existing.favorite || entry.favorite
        existing.offlineFavorite = existing.offlineFavorite || entry.offlineFavorite
        if entry.lastUsedMilliseconds > existing.lastUsedMilliseconds {
            existing.lastUsedMilliseconds = entry.lastUsedMilliseconds
            if !entry.preview.isEmpty { existing.preview = entry.preview }
            if !entry.searchText.isEmpty { existing.searchText = entry.searchText }
            if !entry.sourceAppID.isEmpty { existing.sourceAppID = entry.sourceAppID }
        } else if existing.preview.isEmpty {
            existing.preview = entry.preview
        }
        if existing.sourceAppID.isEmpty { existing.sourceAppID = entry.sourceAppID }
        if existing.searchText.isEmpty { existing.searchText = entry.searchText }
        existing.copiedMilliseconds = existing.copiedMilliseconds ?? entry.copiedMilliseconds
        existing.importedMilliseconds = existing.importedMilliseconds ?? entry.importedMilliseconds
        existing.ocr = existing.ocr ?? entry.ocr
        for (title, milliseconds) in entry.titles {
            existing.titles[title] = max(existing.titles[title] ?? 0, milliseconds)
        }
        existing.lists = Array(Set(existing.lists + entry.lists)).sorted()
        existing.reasons = Array(Set(existing.reasons + entry.reasons)).sorted()
        if existing.byteCount != entry.byteCount {
            issues.append(.init(
                field: "contentHash.\(key)",
                severity: .blocking,
                reason: "two v1 snapshots share a v2 content hash but have different byte counts"
            ))
        }
        let existingHashes = Set(existing.formatReports.filter(\.active).map { "\($0.type):\($0.sha256 ?? "")" })
        let newHashes = Set(entry.formatReports.filter(\.active).map { "\($0.type):\($0.sha256 ?? "")" })
        if existingHashes != newHashes {
            issues.append(.init(
                field: "contentHash.\(key)",
                severity: .blocking,
                reason: "two v1 snapshots share a v2 content hash but have different active formats"
            ))
        }
        if existing.formatReports.isEmpty { existing.formatReports = entry.formatReports }
        converted[key] = existing
        deduplicated += 1
    }

    private func historyEntry(_ entry: LegacyConvertedEntry) -> HistoryMigrationEntry {
        let key = entry.contentHash?.hexString ?? entry.referenceKey ?? ""
        return HistoryMigrationEntry(
            contentHash: entry.contentHash,
            historyID: LegacyDeterministicUUID.make("history\0" + key),
            offerID: entry.contentHash.map { LegacyDeterministicUUID.make("offer\0" + $0.hexString) },
            referenceKey: entry.referenceKey,
            preview: entry.preview,
            title: selectedTitle(entry) ?? "",
            sourceAppID: entry.sourceAppID,
            searchText: entry.searchText,
            lastUsedMilliseconds: entry.lastUsedMilliseconds,
            favorite: entry.favorite,
            offlineFavorite: entry.offlineFavorite,
            representations: entry.representations,
            ocr: entry.ocr
        )
    }

    private func reportEntry(_ entry: HistoryMigrationEntry) -> LegacyHistoryReport.Entry {
        let key = entry.contentHash?.hexString ?? entry.referenceKey ?? ""
        guard let converted = converted[key] else {
            return LegacyHistoryReport.Entry(
                v1IDs: [], globalIDs: [], contentHash: entry.contentHash?.hexString,
                referenceKey: entry.referenceKey, formats: [], favorite: entry.favorite,
                offlineFavorite: entry.offlineFavorite,
                lastUsedMilliseconds: entry.lastUsedMilliseconds,
                copiedMilliseconds: nil, importedMilliseconds: nil,
                preview: entry.preview,
                title: nil, titleConflict: false,
                byteCount: entry.representations.reduce(0) { $0 + $1.byteCount },
                lists: [], reasons: []
            )
        }
        return LegacyHistoryReport.Entry(
            v1IDs: converted.v1IDs.sorted(),
            globalIDs: converted.globalIDs.sorted(),
            contentHash: converted.contentHash?.hexString,
            referenceKey: converted.referenceKey,
            formats: converted.formatReports.sorted { $0.type < $1.type },
            favorite: converted.favorite,
            offlineFavorite: converted.offlineFavorite,
            lastUsedMilliseconds: converted.lastUsedMilliseconds,
            copiedMilliseconds: converted.copiedMilliseconds,
            importedMilliseconds: converted.importedMilliseconds,
            preview: utf8Prefix(converted.preview, maximumBytes: 512),
            title: selectedTitle(converted),
            titleConflict: converted.titles.count > 1,
            byteCount: converted.byteCount,
            lists: converted.lists,
            reasons: converted.reasons
        )
    }

    /// A v2 history row has one title. When deduplicated v1 rows disagree, keep
    /// the title from the most recently used row, then the lexicographically
    /// smallest title for determinism. Every source title stays in the sidecar.
    private func selectedTitle(_ entry: LegacyConvertedEntry) -> String? {
        entry.titles.sorted {
            $0.value == $1.value ? $0.key < $1.key : $0.value > $1.value
        }.first?.key
    }

    private func sidecarFormats(_ item: LegacyItemRecord) -> [LegacyHistoryReport.Format] {
        guard let snapshot = item.snapshot else { return [] }
        return snapshot.representations.map { classify($0).report }
    }

    private func sidecarItem(
        _ item: LegacyItemRecord,
        formats: [LegacyHistoryReport.Format],
        status: String
    ) -> LegacyHistorySidecar.Item {
        LegacyHistorySidecar.Item(
            id: item.id,
            globalID: item.globalID,
            digest: item.digest,
            summary: item.summaryJSON,
            copiedMilliseconds: item.copiedMilliseconds,
            importedMilliseconds: item.importedMilliseconds,
            lastUsedMilliseconds: item.lastUsedMilliseconds,
            ordinary: item.ordinary,
            remote: item.remote,
            blobHash: item.blobHash,
            originDevice: item.originDevice,
            title: item.title,
            ocrText: item.ocrText,
            ocrVersion: item.ocrVersion,
            encodedSHA256: item.encodedSHA256,
            encodedBytes: item.encodedByteCount,
            referenceReason: item.referenceReason,
            fileURLs: item.snapshot?.fileURLs ?? [],
            formats: formats,
            lists: listNames(for: item),
            issues: item.issues.map(\.reason),
            status: status
        )
    }

    private func jsonObject(_ value: String) -> [String: Any]? {
        guard value.utf8.count <= 1_048_576,
              let data = value.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        return object
    }

    private func deduplicateIssues(_ values: [MigrationConversionIssue]) -> [MigrationConversionIssue] {
        var seen = Set<String>()
        return values.filter {
            seen.insert("\($0.severity.rawValue)|\($0.field)|\($0.reason)").inserted
        }
    }
}

private func verifyV2(
    historyDirectory: URL,
    expected: [HistoryMigrationEntry],
    expectedLists: [HistoryMigrationList],
    imported: HistoryMigrationImportResult,
    limits: LegacyHistoryLimits,
    shouldCancel: @escaping () -> Bool
) throws -> LegacyHistoryReport.Verification {
    let database = historyDirectory.appendingPathComponent("history.sqlite")
    let blobDirectory = historyDirectory.appendingPathComponent("blobs", isDirectory: true)
    let db = try LegacySQLite(path: database.path, shouldCancel: shouldCancel)
    defer { db.close() }

    let historyRows = try db.rows("SELECT id,content_hash,title FROM history ORDER BY id")
    let expectedTitles = Dictionary(uniqueKeysWithValues: expected.map { ($0.historyID.uuidString, $0.title) })
    var contentChecked = 0
    var contentMatched = 0
    var titleChecked = 0
    var titleMatched = 0
    var actualHashes = Set<String>()
    var actualReferences = Set<String>()
    for row in historyRows {
        guard let historyID = row["id"]?.text, let contentHash = row["content_hash"]?.text else {
            throw MigrationError.verificationFailed("v2 history row has no id/content hash")
        }
        titleChecked += 1
        if (row["title"]?.text ?? "") == (expectedTitles[historyID] ?? "") {
            titleMatched += 1
        }
        if contentHash.hasPrefix("v1ref:") {
            actualReferences.insert(contentHash)
            continue
        }
        actualHashes.insert(contentHash)
        let representations = try db.rows(
            "SELECT r.type,r.hash,r.size FROM representations r JOIN offers o ON o.id=r.offer_id WHERE o.history_id=? ORDER BY r.type",
            [SQLiteValue.text(historyID)]
        ).compactMap { row -> (type: String, byteCount: Int, sha256: Data)? in
            guard let type = row["type"]?.text, let hash = row["hash"]?.text,
                  let size = row["size"]?.int, size >= 0, size <= Int64(Int32.max) else {
                return nil
            }
            return (type, Int(size), Data(hexString: hash))
        }
        guard !representations.isEmpty,
              representations.count == Int(try db.scalar(
                "SELECT COUNT(*) FROM representations r JOIN offers o ON o.id=r.offer_id WHERE o.history_id=?",
                [SQLiteValue.text(historyID)]
              )) else {
            throw MigrationError.verificationFailed("v2 history row has no complete representation set")
        }
        let computed = LegacyV2ContentHash.compute(representations)
        contentChecked += 1
        if computed.hexString == contentHash { contentMatched += 1 }
    }

    let blobRows = try db.rows("SELECT hash,size,inline_data FROM blobs ORDER BY hash")
    var blobChecked = 0
    var blobMatched = 0
    var totalBytes = 0
    for row in blobRows {
        guard let hash = row["hash"]?.text, LegacyHistoryReader.isLowercaseSHA256(hash),
              let size = row["size"]?.int, size >= 0, size <= Int64(limits.maximumSingleBlobBytes) else {
            throw MigrationError.verificationFailed("v2 Blob row has an invalid hash or size")
        }
        totalBytes += Int(size)
        blobChecked += 1
        if let inline = row["inline_data"]?.bytes {
            if inline.count == Int(size), LegacyHistoryHash.sha256(inline).hexString == hash {
                blobMatched += 1
            }
        } else {
            let path = blobDirectory.appendingPathComponent(hash)
            let descriptor = open(path.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
            guard descriptor >= 0 else {
                throw MigrationError.verificationFailed("v2 external Blob is missing: \(hash)")
            }
            defer { close(descriptor) }
            let signature = try MigrationFileSignature(descriptor)
            guard signature.kind == S_IFREG, signature.size == size else {
                throw MigrationError.verificationFailed("v2 external Blob length differs: \(hash)")
            }
            let actual = try LegacyHistoryHash.sha256(
                descriptor: descriptor, length: Int(size), shouldCancel: shouldCancel
            )
            if actual.hexString == hash { blobMatched += 1 }
        }
    }

    let entries = Int(try db.scalar("SELECT COUNT(*) FROM history"))
    let offers = Int(try db.scalar("SELECT COUNT(*) FROM offers"))
    let representations = Int(try db.scalar("SELECT COUNT(*) FROM representations"))
    let blobs = Int(try db.scalar("SELECT COUNT(*) FROM blobs"))
    let actualListRows = try db.rows("SELECT id,name,position FROM history_lists ORDER BY position,id")
    var actualLists: [String: (name: String, position: Int64)] = [:]
    for row in actualListRows {
        guard let id = row["id"]?.text, let name = row["name"]?.text, let position = row["position"]?.int else {
            throw MigrationError.verificationFailed("v2 history list row has invalid metadata")
        }
        actualLists[id] = (name, position)
    }
    var listsChecked = 0
    var listsMatched = 0
    var membershipsChecked = 0
    var membershipsMatched = 0
    for expectedList in expectedLists {
        listsChecked += 1
        guard let actual = actualLists[expectedList.id],
              actual.name == expectedList.name, actual.position == expectedList.position else { continue }
        let actualMembers = try db.rows(
            "SELECT history_id FROM history_list_members WHERE list_id=? ORDER BY position,history_id",
            [SQLiteValue.text(expectedList.id)]
        ).compactMap { $0["history_id"]?.text }
        membershipsChecked += expectedList.members.count
        if actualMembers == expectedList.members.map(\.uuidString) {
            listsMatched += 1
            membershipsMatched += expectedList.members.count
        }
    }
    let titleIndex = Int(try db.scalar("SELECT COUNT(*) FROM history_title_fts"))
    let expectedTitleIndex = expected.reduce(0) { $0 + ($1.title.isEmpty ? 0 : 1) }
    let expectedHashes = Set(expected.compactMap { $0.contentHash?.hexString })
    let expectedReferences = Set(expected.compactMap(\.referenceKey))
    let expectedOffers = expected.filter { $0.contentHash != nil }.count
    let expectedRepresentations = expected.reduce(0) { $0 + $1.representations.count }
    let ok = entries == expected.count
        && offers == expectedOffers
        && representations == expectedRepresentations
        && blobs == imported.blobs
        && contentChecked == expectedHashes.count
        && contentMatched == contentChecked
        && blobMatched == blobChecked
        && actualHashes == expectedHashes
        && actualReferences == expectedReferences
        && titleChecked == expected.count
        && titleMatched == titleChecked
        && titleIndex == expectedTitleIndex
        && actualListRows.count == expectedLists.count
        && listsMatched == listsChecked
        && membershipsMatched == membershipsChecked
    return LegacyHistoryReport.Verification(
        entries: entries, offers: offers, representations: representations,
        blobs: blobs, bytes: totalBytes,
        contentHashesChecked: contentChecked, contentHashesMatched: contentMatched,
        blobsChecked: blobChecked, blobsMatched: blobMatched,
        titlesChecked: titleChecked, titlesMatched: titleMatched,
        listsChecked: listsChecked, listsMatched: listsMatched,
        membershipsChecked: membershipsChecked, membershipsMatched: membershipsMatched,
        ok: ok
    )
}

private extension Data {
    init(hexString: String) {
        var bytes: [UInt8] = []
        bytes.reserveCapacity(hexString.utf8.count / 2)
        var index = hexString.startIndex
        while index < hexString.endIndex {
            let next = hexString.index(index, offsetBy: 2)
            guard let byte = UInt8(hexString[index..<next], radix: 16) else {
                self = Data()
                return
            }
            bytes.append(byte)
            index = next
        }
        self = Data(bytes)
    }
}

/// One-time, read-only-on-v1 backfill for v2 directories that were migrated
/// before `history.source_app_id` existed. Maps each migrated entry's v2
/// `content_hash` / `referenceKey` back to `cl_item_metadata.summary.source_app_id`.
public enum LegacySourceAppBackfill {
    private struct MinimalReport: Decodable {
        struct Entry: Decodable {
            let contentHash: String?
            let referenceKey: String?
            let v1IDs: [Int64]
        }
        let entries: [Entry]
    }

    public static func markerURL(runtimeDirectory: URL) -> URL {
        runtimeDirectory
            .appendingPathComponent("migration", isDirectory: true)
            .appendingPathComponent("source-app-backfilled.v1")
    }

    /// Reads the `content_hash -> source_app_id` mapping from an imported v2
    /// runtime's `migration/legacy-history-report.json` and the legacy v1
    /// `state.sqlite3` (opened read-only). Returns `nil` when either file is
    /// absent or unreadable so callers leave the marker unwritten.
    public static func readMapping(runtimeDirectory: URL, legacySource: URL) -> [String: String]? {
        let reportURL = runtimeDirectory
            .appendingPathComponent("migration", isDirectory: true)
            .appendingPathComponent("legacy-history-report.json")
        let legacyDBURL = legacySource.appendingPathComponent("state.sqlite3")
        guard FileManager.default.fileExists(atPath: reportURL.path),
              FileManager.default.fileExists(atPath: legacyDBURL.path) else {
            return nil
        }
        guard let reportData = try? Data(contentsOf: reportURL),
              reportData.count <= 64 * 1024 * 1024,
              let report = try? JSONDecoder().decode(MinimalReport.self, from: reportData) else {
            return nil
        }
        guard let db = try? LegacySQLite(path: legacyDBURL.path, shouldCancel: { false }) else {
            return nil
        }
        defer { db.close() }
        let rows: [[String: SQLiteValue]]
        if let metaRows = try? db.rows(
            "SELECT id, json_extract(summary, '$.source_app_id') AS app_id FROM cl_item_metadata WHERE json_extract(summary, '$.source_app_id') IS NOT NULL"
        ) {
            rows = metaRows
        } else if let itemRows = try? db.rows(
            "SELECT id, json_extract(summary, '$.source_app_id') AS app_id FROM cl_items WHERE json_extract(summary, '$.source_app_id') IS NOT NULL"
        ) {
            rows = itemRows
        } else {
            return nil
        }
        var appByV1ID: [Int64: String] = [:]
        appByV1ID.reserveCapacity(rows.count)
        for row in rows {
            guard let id = row["id"]?.int, let raw = row["app_id"]?.text else { continue }
            let normalized = ClipboardHistoryStore.normalizeSourceAppID(raw)
            if !normalized.isEmpty {
                appByV1ID[id] = normalized
            }
        }
        var mapping: [String: String] = [:]
        mapping.reserveCapacity(report.entries.count)
        for entry in report.entries {
            guard let key = entry.contentHash ?? entry.referenceKey, !key.isEmpty else { continue }
            for v1ID in entry.v1IDs.sorted(by: >) {
                if let appID = appByV1ID[v1ID] {
                    mapping[key] = appID
                    break
                }
            }
        }
        return mapping
    }

    public static func markCompleted(runtimeDirectory: URL) {
        let url = markerURL(runtimeDirectory: runtimeDirectory)
        let dir = url.deletingLastPathComponent()
        guard FileManager.default.fileExists(atPath: dir.path) else { return }
        try? Data("ok\n".utf8).write(to: url, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
}
