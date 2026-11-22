import Foundation

/// A persistent plan bundle.  Converted bytes are stored beside the plan so
/// `run`/`resume`/`rollback` never re-read or re-convert a v1 source.  The
/// bundle is written once under an explicit directory and is immutable: a
/// different input fingerprint is refused rather than silently replacing the
/// plan that a journal may already reference.
public struct NativeMigrationPlanBundle: Sendable {
    public static let schema = 1

    private struct Document: Codable {
        let schema: Int
        let toolVersion: String
        let transactionID: MigrationTransactionID
        let planFingerprint: String
        let inputFingerprint: String
        let sourceManifestDigest: String
        let configurationSHA256: String
        let identityDigest: String
        let roots: NativeMigrationReportRoots
        let v1InstanceLock: URL
        let freeSpaceReserveBytes: UInt64
        let conversionInputs: [String: String]
        let manifest: MigrationSourceManifest
        let items: [Item]
        let reportSHA256: String
        let reportByteCount: UInt64
    }

    private struct Item: Codable {
        let sourceID: MigrationArtifactID
        let disposition: MigrationDisposition
        let activation: MigrationActivationPolicy
        let issues: [MigrationConversionIssue]
        let outputs: [OutputDescriptor]
    }

    private struct OutputDescriptor: Codable {
        let id: MigrationArtifactID
        let relativePath: MigrationRelativePath
        let finalMode: UInt16
        let expectedSHA256: String?
        let content: Content
    }

    private enum Content: Codable {
        case data(object: String, sha256: String, byteCount: UInt64)
        case source(MigrationArtifactID)

        private enum CodingKeys: String, CodingKey {
            case kind
            case object
            case sha256
            case byteCount
            case source
        }

        init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            switch try container.decode(String.self, forKey: .kind) {
            case "data":
                let object = try container.decode(String.self, forKey: .object)
                let sha256 = try container.decode(String.self, forKey: .sha256)
                let byteCount = try container.decode(UInt64.self, forKey: .byteCount)
                guard isObjectName(object), MigrationHash.isSHA256Hex(sha256) else {
                    throw DecodingError.dataCorruptedError(
                        forKey: .object, in: container,
                        debugDescription: "plan object metadata is invalid"
                    )
                }
                self = .data(object: object, sha256: sha256.lowercased(), byteCount: byteCount)
            case "source":
                self = .source(try container.decode(MigrationArtifactID.self, forKey: .source))
            case let kind:
                throw DecodingError.dataCorruptedError(
                    forKey: .kind, in: container,
                    debugDescription: "unknown plan output content \(kind)"
                )
            }
        }

        func encode(to encoder: any Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            switch self {
            case .data(let object, let sha256, let byteCount):
                try container.encode("data", forKey: .kind)
                try container.encode(object, forKey: .object)
                try container.encode(sha256, forKey: .sha256)
                try container.encode(byteCount, forKey: .byteCount)
            case .source(let id):
                try container.encode("source", forKey: .kind)
                try container.encode(id, forKey: .source)
            }
        }
    }

    public static func save(
        _ build: NativeMigrationPlanBuild,
        to bundleURL: URL
    ) throws {
        let resolvedBundle = try MigrationPaths.canonicalCandidate(bundleURL)
        guard !MigrationPaths.isSameOrAncestor(build.paths.resolvedTargetRoot, of: resolvedBundle),
              !MigrationPaths.isSameOrAncestor(build.paths.resolvedStagingRoot, of: resolvedBundle),
              !MigrationPaths.isSameOrAncestor(build.paths.resolvedSourceRoot, of: resolvedBundle) else {
            throw MigrationError.invalidArgument(
                "the plan bundle must be outside source, staging and target"
            )
        }
        let transactionRoot = build.paths.transactionRoot(build.transactionID)
        guard !MigrationPaths.isSameOrAncestor(transactionRoot, of: resolvedBundle),
              !MigrationPaths.isSameOrAncestor(resolvedBundle, of: transactionRoot) else {
            throw MigrationError.invalidArgument(
                "the plan bundle must not overlap the transaction workspace directory"
            )
        }

        let root = try MigrationPrivateDirectory.openOrCreate(resolvedBundle)
        defer { root.close() }
        let hasExistingPlan = try root.exists("plan.json")
        if hasExistingPlan {
            let existing = try readDocument(root)
            guard existing.document.inputFingerprint == build.inputFingerprint else {
                throw MigrationError.invalidArgument(
                    "refusing to overwrite an existing plan bundle with a different input fingerprint"
                )
            }
        } else {
            let names = try root.names(limit: 1024)
            if !names.isEmpty {
                let recoverable = Set(names).isSubset(
                    of: ["objects", "configuration.json", "report.json"]
                )
                guard recoverable else {
                    throw MigrationError.invalidArgument(
                        "the plan bundle directory is not empty and does not contain plan.json"
                    )
                }
            }
        }

        let objects = try root.migrationChild("objects", create: true)
        defer { objects.close() }
        if !hasExistingPlan {
            try removeStaleObjectTemporaries(objects)
        }
        var itemDescriptors: [Item] = []
        for item in build.plan.items {
            var outputs: [OutputDescriptor] = []
            for output in item.outputs {
                switch output.content {
                case .convertedData(let data):
                    let sha256 = MigrationHash.sha256Hex(data)
                    if let expected = output.expectedSHA256,
                       expected.caseInsensitiveCompare(sha256) != .orderedSame {
                        throw MigrationError.verificationFailed(
                            "planned output bytes changed before the plan bundle was written: \(output.id.rawValue)"
                        )
                    }
                    let name = "\(sha256).bin"
                    try storeObject(
                        data: data,
                        name: name,
                        sha256: sha256,
                        byteCount: UInt64(data.count),
                        objects: objects,
                        allowRepair: !hasExistingPlan
                    )
                    outputs.append(OutputDescriptor(
                        id: output.id,
                        relativePath: output.relativePath,
                        finalMode: output.finalMode,
                        expectedSHA256: sha256,
                        content: .data(
                            object: name, sha256: sha256, byteCount: UInt64(data.count)
                        )
                    ))
                case .convertedFile(let file):
                    if let expected = output.expectedSHA256,
                       expected.caseInsensitiveCompare(file.sha256) != .orderedSame {
                        throw MigrationError.verificationFailed(
                            "planned output bytes changed before the plan bundle was written: \(output.id.rawValue)"
                        )
                    }
                    let name = "\(file.sha256).bin"
                    try storeObject(
                        file: file,
                        name: name,
                        objects: objects,
                        allowRepair: !hasExistingPlan,
                        outputID: output.id
                    )
                    outputs.append(OutputDescriptor(
                        id: output.id,
                        relativePath: output.relativePath,
                        finalMode: output.finalMode,
                        expectedSHA256: file.sha256,
                        content: .data(
                            object: name, sha256: file.sha256, byteCount: file.byteCount
                        )
                    ))
                case .sourceObject(let source):
                    outputs.append(OutputDescriptor(
                        id: output.id,
                        relativePath: output.relativePath,
                        finalMode: output.finalMode,
                        expectedSHA256: output.expectedSHA256,
                        content: .source(source)
                    ))
                }
            }
            itemDescriptors.append(Item(
                sourceID: item.sourceID,
                disposition: item.disposition,
                activation: item.activation,
                issues: item.issues,
                outputs: outputs
            ))
        }

        let reportSHA256 = MigrationHash.sha256Hex(build.reportJSON)
        guard build.configurationJSON.count <= 16 * 1024 * 1024 else {
            throw MigrationError.invalidArgument("configuration.json is larger than 16 MiB")
        }
        guard build.reportJSON.count <= 128 * 1024 * 1024 else {
            throw MigrationError.invalidArgument("report.json is larger than 128 MiB")
        }
        let document = Document(
            schema: schema,
            toolVersion: NativeMigrationPlanReport.toolVersion,
            transactionID: build.transactionID,
            planFingerprint: build.plan.fingerprint,
            inputFingerprint: build.inputFingerprint,
            sourceManifestDigest: build.plan.sourceManifest.digest,
            configurationSHA256: MigrationHash.sha256Hex(build.configurationJSON),
            identityDigest: MigrationHash.sha256Hex(
                try canonicalJSON(build.report.identity)
            ),
            roots: NativeMigrationReportRoots(
                workspace: build.paths.resolvedWorkspaceRoot,
                source: build.paths.resolvedSourceRoot,
                staging: build.paths.resolvedStagingRoot,
                target: build.paths.resolvedTargetRoot
            ),
            v1InstanceLock: build.v1InstanceLock,
            freeSpaceReserveBytes: build.freeSpaceReserveBytes,
            conversionInputs: build.report.conversionInputs,
            manifest: build.plan.sourceManifest,
            items: itemDescriptors,
            reportSHA256: reportSHA256,
            reportByteCount: UInt64(build.reportJSON.count)
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let documentData = try encoder.encode(document)
        guard documentData.count <= 64 * 1024 * 1024 else {
            throw MigrationError.invalidArgument("plan document is larger than 64 MiB")
        }
        try root.atomicWrite("configuration.json", data: build.configurationJSON)
        try root.atomicWrite("report.json", data: build.reportJSON)
        // Objects must be durable before plan.json can reference them.
        try objects.synchronize()
        try root.atomicWrite("plan.json", data: documentData)
    }

    public static func load(from bundleURL: URL) throws -> NativeMigrationLoadedPlan {
        let canonicalBundle = try MigrationPaths.canonicalExisting(bundleURL)
        let root = try MigrationPrivateDirectory.openExisting(canonicalBundle)
        defer { root.close() }
        let loaded = try readDocument(root)
        let document = loaded.document
        let report = loaded.report
        let paths = try migrationPaths(for: document)

        let objects = try root.migrationChild("objects", create: false)
        defer { objects.close() }
        var items: [MigrationPlanItem] = []
        for item in document.items {
            var outputs: [MigrationOutput] = []
            for output in item.outputs {
                let content: MigrationOutputContent
                switch output.content {
                case .data(let object, let sha256, let byteCount):
                    try verifyObject(
                        objects, name: object, sha256: sha256, byteCount: byteCount
                    )
                    content = .convertedFile(try MigrationConvertedFile(
                        url: canonicalBundle
                            .appendingPathComponent("objects", isDirectory: true)
                            .appendingPathComponent(object, isDirectory: false),
                        sha256: sha256,
                        byteCount: byteCount
                    ))
                case .source(let source):
                    content = .sourceObject(source)
                }
                outputs.append(try MigrationOutput(
                    id: output.id,
                    relativePath: output.relativePath,
                    content: content,
                    finalMode: output.finalMode,
                    expectedSHA256: output.expectedSHA256
                ))
            }
            items.append(try MigrationPlanItem(
                sourceID: item.sourceID,
                disposition: item.disposition,
                activation: item.activation,
                outputs: outputs,
                issues: item.issues
            ))
        }
        let plan = try MigrationPlan(
            sourceManifest: document.manifest,
            items: items
        )
        guard plan.fingerprint == document.planFingerprint else {
            throw MigrationError.verificationFailed(
                "plan bundle objects no longer produce the stored plan fingerprint"
            )
        }
        return NativeMigrationLoadedPlan(
            bundleURL: bundleURL.standardizedFileURL,
            paths: paths,
            plan: plan,
            transactionID: document.transactionID,
            v1InstanceLock: document.v1InstanceLock,
            freeSpaceReserveBytes: document.freeSpaceReserveBytes,
            planFingerprint: document.planFingerprint,
            inputFingerprint: document.inputFingerprint,
            report: report,
            reportJSON: loaded.reportData
        )
    }

    /// Read-only status that does not load converted objects or require the
    /// source root to still exist.  It validates the plan bundle fingerprints
    /// and the journal header before reporting.
    public static func status(from bundleURL: URL) throws -> NativeMigrationStatusReport {
        let root = try MigrationPrivateDirectory.openExisting(bundleURL)
        defer { root.close() }
        let loaded = try readDocument(root)
        let document = loaded.document
        let journalDirectory = document.roots.workspace
            .appendingPathComponent(document.transactionID.rawValue, isDirectory: true)
            .appendingPathComponent("journal", isDirectory: true)
        let backupRoot = document.roots.workspace
            .appendingPathComponent(document.transactionID.rawValue, isDirectory: true)
            .appendingPathComponent("backup", isDirectory: true)
        let headerURL = journalDirectory.appendingPathComponent("header.json")
        guard try MigrationFS.lstat(headerURL) != nil else {
            return NativeMigrationStatusReport(
                planFingerprint: document.planFingerprint,
                inputFingerprint: document.inputFingerprint,
                transactionID: document.transactionID,
                started: false,
                phase: nil,
                committed: false,
                rolledBack: false,
                failed: false,
                failure: nil,
                publishedOutputs: 0,
                backupRoot: backupRoot,
                requiresUserActivation: loaded.report.requiresUserActivation
            )
        }
        let journal = try MigrationJournal(
            directoryURL: journalDirectory, transactionID: document.transactionID
        )
        let snapshot = try journal.snapshot()
        guard let header = snapshot.header else {
            throw MigrationError.journalCorrupt("journal has no header")
        }
        guard header.planFingerprint == document.planFingerprint else {
            throw MigrationError.phaseConflict(
                "the journal belongs to a different plan fingerprint"
            )
        }
        guard header.sourceRoot == document.roots.source,
              header.workspaceRoot == document.roots.workspace,
              header.stagingRoot == document.roots.staging,
              header.targetRoot == document.roots.target else {
            throw MigrationError.phaseConflict(
                "the journal belongs to different migration roots"
            )
        }
        return NativeMigrationStatusReport(
            planFingerprint: document.planFingerprint,
            inputFingerprint: document.inputFingerprint,
            transactionID: document.transactionID,
            started: true,
            phase: snapshot.lastPhase?.rawValue,
            committed: snapshot.reached(.commitCompleted)
                && !snapshot.reached(.rollbackStarted),
            rolledBack: snapshot.reached(.rollbackCompleted),
            failed: snapshot.lastPhase == .failed,
            failure: snapshot.failure,
            publishedOutputs: snapshot.publishedOutputs.count,
            backupRoot: backupRoot,
            requiresUserActivation: loaded.report.requiresUserActivation
        )
    }

    private struct LoadedDocument {
        let document: Document
        let reportData: Data
        let report: NativeMigrationPlanReport
    }

    private static func readDocument(_ root: TransferDirectory) throws -> LoadedDocument {
        guard try root.exists("plan.json") else {
            throw MigrationError.invalidArgument("plan bundle has no plan.json")
        }
        guard try root.exists("configuration.json"), try root.exists("report.json") else {
            throw MigrationError.invalidArgument(
                "plan bundle is missing configuration.json or report.json"
            )
        }
        let documentData = try root.read("plan.json", maximum: 64 * 1024 * 1024)
        let document: Document
        do {
            document = try JSONDecoder().decode(Document.self, from: documentData)
        } catch {
            throw MigrationError.invalidArgument(
                "plan.json is invalid: \(String(describing: error))"
            )
        }
        guard document.schema == schema,
              document.toolVersion == NativeMigrationPlanReport.toolVersion,
              MigrationHash.isSHA256Hex(document.planFingerprint),
              MigrationHash.isSHA256Hex(document.inputFingerprint),
              MigrationHash.isSHA256Hex(document.sourceManifestDigest),
              MigrationHash.isSHA256Hex(document.configurationSHA256),
              MigrationHash.isSHA256Hex(document.identityDigest),
              MigrationHash.isSHA256Hex(document.reportSHA256) else {
            throw MigrationError.invalidArgument("plan bundle metadata is invalid")
        }

        let configurationData = try root.read("configuration.json", maximum: 16 * 1024 * 1024)
        guard MigrationHash.sha256Hex(configurationData) == document.configurationSHA256 else {
            throw MigrationError.verificationFailed(
                "plan bundle configuration.json does not match its fingerprint"
            )
        }
        let reportData = try root.read("report.json", maximum: 128 * 1024 * 1024)
        guard MigrationHash.sha256Hex(reportData) == document.reportSHA256,
              UInt64(reportData.count) == document.reportByteCount else {
            throw MigrationError.verificationFailed(
                "plan bundle report.json does not match its fingerprint"
            )
        }
        let report: NativeMigrationPlanReport
        do {
            report = try JSONDecoder().decode(NativeMigrationPlanReport.self, from: reportData)
        } catch {
            throw MigrationError.invalidArgument(
                "plan bundle report.json is invalid: \(String(describing: error))"
            )
        }
        let reportIdentityDigest = MigrationHash.sha256Hex(try canonicalJSON(report.identity))
        guard report.schema == 1,
              report.toolVersion == NativeMigrationPlanReport.toolVersion,
              reportIdentityDigest == document.identityDigest,
              report.planFingerprint == document.planFingerprint,
              report.inputFingerprint == document.inputFingerprint,
              report.transactionID == document.transactionID,
              report.sourceManifestDigest == document.sourceManifestDigest,
              report.configurationSHA256 == document.configurationSHA256,
              report.v1InstanceLock == document.v1InstanceLock,
              report.conversionInputs == document.conversionInputs,
              report.roots.target == document.roots.target,
              report.roots.source == document.roots.source,
              report.roots.staging == document.roots.staging,
              report.roots.workspace == document.roots.workspace else {
            throw MigrationError.verificationFailed(
                "plan bundle documents disagree with each other"
            )
        }
        guard document.manifest.digest == document.sourceManifestDigest else {
            throw MigrationError.verificationFailed("plan source manifest digest changed")
        }
        let fingerprint = NativeMigrationFingerprintDocument(
            schema: 1,
            toolVersion: NativeMigrationPlanReport.toolVersion,
            transactionID: document.transactionID,
            planFingerprint: document.planFingerprint,
            sourceManifestDigest: document.sourceManifestDigest,
            roots: document.roots,
            configurationSHA256: document.configurationSHA256,
            identityDigest: document.identityDigest,
            conversionInputs: document.conversionInputs,
            v1InstanceLock: document.v1InstanceLock,
            freeSpaceReserveBytes: document.freeSpaceReserveBytes
        )
        let inputFingerprint = MigrationHash.sha256Hex(try canonicalJSON(fingerprint))
        guard inputFingerprint == document.inputFingerprint else {
            throw MigrationError.verificationFailed(
                "plan bundle input fingerprint does not match its inputs"
            )
        }
        return LoadedDocument(
            document: document,
            reportData: reportData,
            report: report
        )
    }

    private static func migrationPaths(for document: Document) throws -> MigrationPaths {
        let paths = try MigrationPaths(
            workspaceRoot: document.roots.workspace,
            sourceRoot: document.roots.source,
            targetRoot: document.roots.target,
            stagingRoot: document.roots.staging
        )
        guard paths.resolvedWorkspaceRoot == document.roots.workspace,
              paths.resolvedSourceRoot == document.roots.source,
              paths.resolvedStagingRoot == document.roots.staging,
              paths.resolvedTargetRoot == document.roots.target else {
            throw MigrationError.verificationFailed(
                "plan bundle roots no longer resolve to the same directories"
            )
        }
        return paths
    }

    private static func verifyObject(
        _ objects: TransferDirectory,
        name: String,
        sha256: String,
        byteCount: UInt64
    ) throws {
        guard isObjectName(name) else {
            throw MigrationError.invalidPath(name)
        }
        let digest = try MigrationTree.digest(
            at: objects, name: name, kind: .file, privateOnly: true
        )
        guard digest.byteCount == byteCount,
              digest.sha256.caseInsensitiveCompare(sha256) == .orderedSame else {
            throw MigrationError.verificationFailed(
                "plan object \(name) does not match its plan fingerprint"
            )
        }
    }

    /// Writes a converted file through an unreferenced temporary name and only
    /// renames it into `objects/` after the streamed copy matches the plan
    /// digest.  A crash during `plan` therefore leaves an unreferenced temp
    /// file instead of a partial object that plan.json could name.
    private static func storeObject(
        file: MigrationConvertedFile,
        name: String,
        objects: TransferDirectory,
        allowRepair: Bool,
        outputID: MigrationArtifactID
    ) throws {
        if try objects.exists(name) {
            do {
                try verifyObject(
                    objects, name: name, sha256: file.sha256, byteCount: file.byteCount
                )
                return
            } catch {
                guard allowRepair else { throw error }
                try objects.removeFile(name)
            }
        }
        let temporary = ".\(UUID().uuidString).object"
        do {
            let opened = try file.openVerified()
            defer { close(opened.fd) }
            let copied = try MigrationTree.copyVerifiedFile(
                descriptor: opened.fd,
                signature: opened.signature,
                sourcePath: file.url.path,
                into: objects,
                name: temporary,
                fileMode: 0o600
            )
            guard copied.sha256.caseInsensitiveCompare(file.sha256) == .orderedSame,
                  copied.byteCount == file.byteCount else {
                throw MigrationError.verificationFailed(
                    "planned converted file changed while the plan bundle was written: \(outputID.rawValue)"
                )
            }
            if try objects.exists(name) {
                try verifyObject(
                    objects, name: name, sha256: file.sha256, byteCount: file.byteCount
                )
                try objects.removeFile(temporary)
            } else {
                try objects.move(temporary, to: objects, name: name)
            }
        } catch {
            try? objects.removeFile(temporary)
            throw error
        }
    }

    private static func storeObject(
        data: Data,
        name: String,
        sha256: String,
        byteCount: UInt64,
        objects: TransferDirectory,
        allowRepair: Bool
    ) throws {
        if try objects.exists(name) {
            do {
                try verifyObject(
                    objects, name: name, sha256: sha256, byteCount: byteCount
                )
                return
            } catch {
                guard allowRepair else { throw error }
                try objects.removeFile(name)
            }
        }
        let temporary = ".\(UUID().uuidString).object"
        do {
            try objects.write(temporary, data: data)
            if try objects.exists(name) {
                try verifyObject(
                    objects, name: name, sha256: sha256, byteCount: byteCount
                )
                try objects.removeFile(temporary)
            } else {
                try objects.move(temporary, to: objects, name: name)
            }
        } catch {
            try? objects.removeFile(temporary)
            throw error
        }
    }

    /// A crash before plan.json was written can leave an unreferenced temp
    /// object.  Remove only our own temp naming; final objects are verified
    /// and repaired separately.
    private static func removeStaleObjectTemporaries(
        _ objects: TransferDirectory
    ) throws {
        for name in try objects.names(limit: 500_000)
        where name.hasPrefix(".") && name.hasSuffix(".object") {
            try objects.removeFile(name)
        }
    }

    private static func isObjectName(_ name: String) -> Bool {
        name.utf8.count == 68
            && name.utf8.suffix(4).elementsEqual(".bin".utf8)
            && MigrationHash.isSHA256Hex(String(name.dropLast(4)))
    }
}

public struct NativeMigrationLoadedPlan: Sendable {
    public let bundleURL: URL
    public let paths: MigrationPaths
    public let plan: MigrationPlan
    public let transactionID: MigrationTransactionID
    public let v1InstanceLock: URL
    public let freeSpaceReserveBytes: UInt64
    public let planFingerprint: String
    public let inputFingerprint: String
    public let report: NativeMigrationPlanReport
    public let reportJSON: Data

    public var requiresUserActivation: Bool { plan.requiresUserActivation }

    public func transaction() -> MigrationTransaction {
        MigrationTransaction(
            paths: paths,
            plan: plan,
            transactionID: transactionID,
            options: MigrationPrecheckOptions(
                sourceIsQuiescent: true,
                quiescenceLockURL: v1InstanceLock,
                freeSpaceReserveBytes: freeSpaceReserveBytes
            )
        )
    }

    public func status() throws -> NativeMigrationStatusReport {
        try NativeMigrationPlanBundle.status(from: bundleURL)
    }
}

public struct NativeMigrationStatusReport: Codable, Sendable {
    public let planFingerprint: String
    public let inputFingerprint: String
    public let transactionID: MigrationTransactionID
    public let started: Bool
    public let phase: String?
    public let committed: Bool
    public let rolledBack: Bool
    public let failed: Bool
    public let failure: String?
    public let publishedOutputs: Int
    public let backupRoot: URL
    public let requiresUserActivation: Bool

    public init(
        planFingerprint: String,
        inputFingerprint: String,
        transactionID: MigrationTransactionID,
        started: Bool,
        phase: String?,
        committed: Bool,
        rolledBack: Bool,
        failed: Bool,
        failure: String?,
        publishedOutputs: Int,
        backupRoot: URL,
        requiresUserActivation: Bool
    ) {
        self.planFingerprint = planFingerprint
        self.inputFingerprint = inputFingerprint
        self.transactionID = transactionID
        self.started = started
        self.phase = phase
        self.committed = committed
        self.rolledBack = rolledBack
        self.failed = failed
        self.failure = failure
        self.publishedOutputs = publishedOutputs
        self.backupRoot = backupRoot
        self.requiresUserActivation = requiresUserActivation
    }
}
