import Foundation

/// Explicit inputs for the offline v1 -> v2 migration CLI.  Every path is
/// supplied by the caller; this type never derives a home directory, an
/// AppSupport location or a v1 instance lock.
public struct NativeMigrationRoots: Codable, Sendable {
    public let workspace: URL
    public let source: URL
    public let staging: URL
    public let target: URL

    public init(workspace: URL, source: URL, staging: URL, target: URL) {
        self.workspace = workspace
        self.source = source
        self.staging = staging
        self.target = target
    }
}

/// The new v2 identity and the explicit old-peer rebinding decisions.  The v1
/// Ed25519 key is never an input here: only a newly generated P-256 SPKI
/// fingerprint and peer mappings that were chosen after re-pairing.
public struct NativeMigrationIdentity: Codable, Sendable {
    public let localDeviceID: String
    public let legacyLocalDeviceID: String?
    public let peers: [String: String]?
    public let screenLayouts: [LegacyScreenLayoutChoice]?

    public init(
        localDeviceID: String,
        legacyLocalDeviceID: String? = nil,
        peers: [String: String]? = nil,
        screenLayouts: [LegacyScreenLayoutChoice]? = nil
    ) {
        self.localDeviceID = localDeviceID
        self.legacyLocalDeviceID = legacyLocalDeviceID
        self.peers = peers
        self.screenLayouts = screenLayouts
    }
}

/// Explicit JSON export or stopped SQLite database containing the v1 settings
/// table. Both retain the original key/value for the pure converter.
public struct NativeMigrationSettingsInput: Codable, Sendable {
    /// Relative to `roots.source`, or an absolute path below that root.
    public let export: String?
    public let database: String?
    public let keys: [String]?

    public init(export: String) {
        self.export = export
        self.database = nil; self.keys = nil
    }

    public init(database: String, keys: [String]? = nil) {
        self.export = nil; self.database = database; self.keys = keys
    }
}

public struct NativeMigrationHistoryLimits: Codable, Sendable {
    public let maximumDatabaseBytes: Int?
    public let maximumSnapshotBytes: Int?
    public let maximumInMemoryBlobBytes: Int?
    public let maximumSingleBlobBytes: Int?
    public let maximumTotalMaterializedBytes: Int?
    public let maximumItems: Int?
    public let maximumRecords: Int?
    public let maximumLegacyRows: Int?
    public let maximumBlobFiles: Int?
    public let maximumReportBytes: Int?

    public init(
        maximumDatabaseBytes: Int? = nil,
        maximumSnapshotBytes: Int? = nil,
        maximumInMemoryBlobBytes: Int? = nil,
        maximumSingleBlobBytes: Int? = nil,
        maximumTotalMaterializedBytes: Int? = nil,
        maximumItems: Int? = nil,
        maximumRecords: Int? = nil,
        maximumLegacyRows: Int? = nil,
        maximumBlobFiles: Int? = nil,
        maximumReportBytes: Int? = nil
    ) {
        self.maximumDatabaseBytes = maximumDatabaseBytes
        self.maximumSnapshotBytes = maximumSnapshotBytes
        self.maximumInMemoryBlobBytes = maximumInMemoryBlobBytes
        self.maximumSingleBlobBytes = maximumSingleBlobBytes
        self.maximumTotalMaterializedBytes = maximumTotalMaterializedBytes
        self.maximumItems = maximumItems
        self.maximumRecords = maximumRecords
        self.maximumLegacyRows = maximumLegacyRows
        self.maximumBlobFiles = maximumBlobFiles
        self.maximumReportBytes = maximumReportBytes
    }

    func resolved() -> LegacyHistoryLimits {
        LegacyHistoryLimits(
            maximumDatabaseBytes: maximumDatabaseBytes ?? 8 * 1024 * 1024 * 1024,
            maximumSnapshotBytes: maximumSnapshotBytes ?? 1 * 1024 * 1024 * 1024,
            maximumInMemoryBlobBytes: maximumInMemoryBlobBytes ?? 128 * 1024 * 1024,
            maximumSingleBlobBytes: maximumSingleBlobBytes ?? 1 * 1024 * 1024 * 1024,
            maximumTotalMaterializedBytes: maximumTotalMaterializedBytes ?? 16 * 1024 * 1024 * 1024,
            maximumItems: maximumItems ?? 200_000,
            maximumRecords: maximumRecords ?? 200_000,
            maximumLegacyRows: maximumLegacyRows ?? 200_000,
            maximumBlobFiles: maximumBlobFiles ?? 200_000,
            maximumReportBytes: maximumReportBytes ?? 64 * 1024 * 1024
        )
    }
}

public struct NativeMigrationHistoryInput: Codable, Sendable {
    /// Relative to `roots.source`, or an absolute path below that root.
    public let database: String
    /// Relative to `roots.source`, or an absolute path below that root.
    public let blobs: String
    public let databaseArtifactID: String?
    public let blobArtifactID: String?
    public let expectedDatabaseSHA256: String?
    public let expectedDatabaseBytes: Int?
    public let limits: NativeMigrationHistoryLimits?

    public init(
        database: String,
        blobs: String,
        databaseArtifactID: String? = nil,
        blobArtifactID: String? = nil,
        expectedDatabaseSHA256: String? = nil,
        expectedDatabaseBytes: Int? = nil,
        limits: NativeMigrationHistoryLimits? = nil
    ) {
        self.database = database
        self.blobs = blobs
        self.databaseArtifactID = databaseArtifactID
        self.blobArtifactID = blobArtifactID
        self.expectedDatabaseSHA256 = expectedDatabaseSHA256
        self.expectedDatabaseBytes = expectedDatabaseBytes
        self.limits = limits
    }
}

public struct NativeMigrationArtifactInput: Codable, Sendable {
    public let id: String
    /// Relative to `roots.source`, or an absolute path below that root.
    public let path: String
    public let kind: MigrationArtifactKind
    public let role: MigrationArtifactRole
    /// Optional pure conversion for this single file.  Identity and trust are
    /// rejected even when this field is present.
    public let artifact: LegacyConfigArtifact?
    public let workflowSource: LegacyWorkflowSource?
    public let reason: String?

    public init(
        id: String,
        path: String,
        kind: MigrationArtifactKind,
        role: MigrationArtifactRole,
        artifact: LegacyConfigArtifact? = nil,
        workflowSource: LegacyWorkflowSource? = nil,
        reason: String? = nil
    ) {
        self.id = id
        self.path = path
        self.kind = kind
        self.role = role
        self.artifact = artifact
        self.workflowSource = workflowSource
        self.reason = reason
    }
}

public struct NativeMigrationConfiguration: Codable, Sendable {
    public static let currentSchema = 1
    public static let maximumConfigurationBytes = 16 * 1024 * 1024
    public static let maximumSourceFileBytes = 64 * 1024 * 1024

    /// Reads a CLI configuration through a verified descriptor, enforcing the
    /// limit before or while bytes are read instead of decoding first.
    public static func readConfigurationFile(at url: URL) throws -> Data {
        try MigrationFS.readFile(url, maximum: maximumConfigurationBytes)
    }

    public let schema: Int
    public let transactionID: String?
    public let roots: NativeMigrationRoots
    public let v1InstanceLock: URL
    public let identity: NativeMigrationIdentity
    public let settings: NativeMigrationSettingsInput?
    public let history: NativeMigrationHistoryInput?
    public let artifacts: [NativeMigrationArtifactInput]?
    public let freeSpaceReserveBytes: UInt64?

    public init(
        schema: Int = Self.currentSchema,
        transactionID: String? = nil,
        roots: NativeMigrationRoots,
        v1InstanceLock: URL,
        identity: NativeMigrationIdentity,
        settings: NativeMigrationSettingsInput? = nil,
        history: NativeMigrationHistoryInput? = nil,
        artifacts: [NativeMigrationArtifactInput]? = nil,
        freeSpaceReserveBytes: UInt64? = nil
    ) {
        self.schema = schema
        self.transactionID = transactionID
        self.roots = roots
        self.v1InstanceLock = v1InstanceLock
        self.identity = identity
        self.settings = settings
        self.history = history
        self.artifacts = artifacts
        self.freeSpaceReserveBytes = freeSpaceReserveBytes
    }
}

public struct NativeMigrationPlanBuild {
    public let paths: MigrationPaths
    public let plan: MigrationPlan
    public let transactionID: MigrationTransactionID
    public let v1InstanceLock: URL
    public let freeSpaceReserveBytes: UInt64
    public let planFingerprint: String
    public let inputFingerprint: String
    public let report: NativeMigrationPlanReport
    public let reportJSON: Data
    public let configurationJSON: Data
    /// Removes temporary history conversion material.  Call after the plan
    /// bundle has been saved and any in-memory report has been consumed.
    public let cleanup: () -> Void
}

/// Builds a deterministic plan from explicit v1 inputs.  The builder holds the
/// caller-supplied v1 instance lock for the whole read/conversion phase and
/// never touches the target.  History conversion is performed now so the plan
/// contains the actual v2 bytes; `resume` loads those bytes instead of
/// re-converting a source that may have changed.
public struct NativeMigrationPlanner: Sendable {
    public init() {}

    public func build(
        configurationData: Data,
        conversionWorkRoot: URL? = nil
    ) throws -> NativeMigrationPlanBuild {
        guard configurationData.count <= NativeMigrationConfiguration.maximumConfigurationBytes else {
            throw MigrationError.invalidArgument(
                "migration configuration is larger than 16 MiB"
            )
        }
        try validateConfigurationKeys(configurationData)
        let configuration: NativeMigrationConfiguration
        do {
            configuration = try JSONDecoder().decode(
                NativeMigrationConfiguration.self, from: configurationData
            )
        } catch {
            throw MigrationError.invalidArgument(
                "migration configuration is not valid JSON: \(String(describing: error))"
            )
        }
        guard configuration.schema == NativeMigrationConfiguration.currentSchema else {
            throw MigrationError.invalidArgument(
                "unsupported migration configuration schema \(configuration.schema)"
            )
        }
        guard configuration.settings != nil
            || configuration.history != nil
            || !(configuration.artifacts ?? []).isEmpty else {
            throw MigrationError.invalidArgument(
                "configuration declares no settings export, history source or artifact"
            )
        }
        let declaredArtifacts = configuration.artifacts ?? []
        guard declaredArtifacts.count <= 512 else {
            throw MigrationError.invalidArgument(
                "configuration declares more than 512 artifacts"
            )
        }

        let paths = try MigrationPaths(
            workspaceRoot: configuration.roots.workspace,
            sourceRoot: configuration.roots.source,
            targetRoot: configuration.roots.target,
            stagingRoot: configuration.roots.staging
        )
        let quiescence = try MigrationQuiescenceLease(url: configuration.v1InstanceLock)
        defer { quiescence.close() }

        let transactionID = try configuration.transactionID.map {
            try MigrationTransactionID($0)
        } ?? .random()
        let identity = try resolvedIdentity(configuration.identity)
        let freeSpaceReserveBytes = configuration.freeSpaceReserveBytes ?? 64 * 1024 * 1024
        let treeLimits = MigrationTree.Limits()

        var manifestEntries: [MigrationSourceEntry] = []
        var items: [MigrationPlanItem] = []
        var conversionInputs: [String: String] = [:]
        let workRoot: URL
        var cleanupActions: [() -> Void] = []
        var retainedWork = false
        defer {
            if !retainedWork {
                for action in cleanupActions { action() }
            }
        }
        if let conversionWorkRoot {
            workRoot = conversionWorkRoot
        } else {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(
                "deskfuse-migration-\(UUID().uuidString.lowercased())", isDirectory: true
            )
            workRoot = root
            cleanupActions.append {
                try? FileManager.default.removeItem(at: root)
            }
        }

        if let settings = configuration.settings {
            guard (settings.export == nil) != (settings.database == nil),
                  settings.database != nil || settings.keys == nil else {
                throw MigrationError.invalidArgument("settings must choose exactly one of export or database; keys only applies to database")
            }
            let sourceURL = try sourceURL(settings.export ?? settings.database ?? "", sourceRoot: paths.sourceRoot)
            let entry = try MigrationSourceEntry(
                id: try MigrationArtifactID(settings.database == nil ? "settings-export" : "settings-database"),
                sourceURL: sourceURL,
                kind: settings.database == nil ? .file : .sqliteDatabase,
                role: .userConfig
            )
            let pinnedSource = try pinnedEntry(entry, paths: paths, limits: treeLimits)
            let canonical = try paths.canonicalSourceEntry(pinnedSource)
            let data: Data
            if settings.database != nil {
                let keys = settings.keys ?? Self.databaseSettingsKeys
                guard !keys.isEmpty, keys.count <= 512, Set(keys).count == keys.count,
                      keys.allSatisfy({ Self.knownSettingsKeys[$0] != nil }) else {
                    throw MigrationError.invalidArgument("settings.keys must be unique, supported v1 settings keys")
                }
                data = try LegacySettingsDatabaseReader().read(database: canonical, root: paths.resolvedSourceRoot, keys: keys, selectWorkflowByPrecedence: settings.keys == nil)
            } else { data = try readSourceFile(canonical) }
            let built = try buildSettings(data: data, entry: pinnedSource, identity: identity, startIndex: items.count)
            manifestEntries.append(pinnedSource)
            if settings.database != nil {
                items.append(try MigrationPlanItem(sourceID: built.item.sourceID,
                    disposition: built.item.disposition, activation: built.item.activation, outputs: built.item.outputs,
                    issues: built.item.issues + [MigrationConversionIssue(field: "settings.database", severity: .note,
                        reason: "only selected supported settings are converted; every other database row remains in the protected full database backup; default workflow selection follows v1 precedence")]))
            } else { items.append(built.item) }
            conversionInputs["settings"] = built.reportSHA256
        }

        if let history = configuration.history {
            let databaseURL = try sourceURL(history.database, sourceRoot: paths.sourceRoot)
            let blobsURL = try sourceURL(history.blobs, sourceRoot: paths.sourceRoot)
            let conversion = try LegacyHistoryConverter().convert(
                options: try LegacyHistoryConversionOptions(
                    sourceRoot: paths.sourceRoot,
                    databaseURL: databaseURL,
                    blobDirectoryURL: blobsURL,
                    workRoot: workRoot,
                    newLocalDeviceID: identity.deviceID,
                    expectedDatabaseSHA256: history.expectedDatabaseSHA256,
                    expectedDatabaseBytes: history.expectedDatabaseBytes,
                    limits: history.limits?.resolved() ?? LegacyHistoryLimits(),
                    databaseArtifactID: try history.databaseArtifactID.map {
                        try MigrationArtifactID($0)
                    },
                    blobArtifactID: try history.blobArtifactID.map {
                        try MigrationArtifactID($0)
                    }
                )
            )
            cleanupActions.append(conversion.cleanup)
            for entry in conversion.sourceEntries {
                guard let item = conversion.planItems.first(where: { $0.sourceID == entry.id }) else {
                    throw MigrationError.invalidArgument("history conversion omitted source item")
                }
                if let index = manifestEntries.firstIndex(where: { $0.sourceURL.standardizedFileURL.path == entry.sourceURL.standardizedFileURL.path }) {
                    let previous = manifestEntries[index]
                    guard previous.id.rawValue == "settings-database", entry.kind == .sqliteDatabase,
                          previous.expectedSHA256 == entry.expectedSHA256,
                          let itemIndex = items.firstIndex(where: { $0.sourceID == previous.id }) else {
                        throw MigrationError.sourceChanged("shared settings/history database changed or overlaps another artifact")
                    }
                    let settingsItem = items.remove(at: itemIndex)
                    manifestEntries[index] = entry
                    items.append(try MigrationPlanItem(sourceID: entry.id, disposition: .convertToV2,
                        activation: item.activation,
                        outputs: item.outputs + settingsItem.outputs,
                        issues: item.issues + settingsItem.issues))
                } else {
                    manifestEntries.append(entry); items.append(item)
                }
            }
            conversionInputs["history-report"] = MigrationHash.sha256Hex(conversion.reportJSON)
            conversionInputs["history-sidecar"] = MigrationHash.sha256Hex(conversion.sidecarJSON)
            conversionInputs["history-status"] = conversion.status
            conversionInputs["history-complete"] = conversion.isComplete ? "true" : "false"
        }

        for artifact in declaredArtifacts {
            let entry = try MigrationSourceEntry(
                id: try MigrationArtifactID(artifact.id),
                sourceURL: try sourceURL(artifact.path, sourceRoot: paths.sourceRoot),
                kind: artifact.kind,
                role: artifact.role
            )
            let pinnedSource = try pinnedEntry(entry, paths: paths, limits: treeLimits)
            let canonical = try paths.canonicalSourceEntry(pinnedSource)
            if artifact.role == .legacyIdentity || artifact.role == .trustedPeers {
                manifestEntries.append(pinnedSource)
                items.append(try backupOnlyItem(
                    pinnedSource,
                    reason: artifact.reason
                        ?? "v1 identity and protocol trust are never converted into a v2 P-256 pin; the bytes remain in the protected backup"
                ))
                continue
            }
            if let legacyArtifact = artifact.artifact {
                guard artifact.kind != .directory else {
                    throw MigrationError.invalidArgument(
                        "artifact \(artifact.id) declares a conversion but is a directory; conversions require a regular file"
                    )
                }
                let data = try readSourceFile(canonical)
                let built = try buildSingleConversion(
                    artifact: legacyArtifact,
                    data: data,
                    entry: pinnedSource,
                    identity: identity,
                    workflowSource: artifact.workflowSource,
                    startIndex: items.count
                )
                manifestEntries.append(pinnedSource)
                items.append(built.item)
                conversionInputs["artifact-\(artifact.id)"] = built.reportSHA256
            } else {
                manifestEntries.append(pinnedSource)
                items.append(try backupOnlyItem(
                    pinnedSource,
                    reason: artifact.reason
                        ?? "no v2 conversion was declared for this artifact; it remains in the protected backup"
                ))
            }
        }

        let pinned = try manifestEntries.map {
            try pinnedEntry($0, paths: paths, limits: treeLimits)
        }
        let manifest = try MigrationSourceManifest(entries: pinned)
        let plan = try MigrationPlan(sourceManifest: manifest, items: items)
        let reportEntries = try items.map {
            try reportEntry(item: $0, manifest: manifest)
        }
        let configurationSHA256 = MigrationHash.sha256Hex(configurationData)
        let identityDigest = MigrationHash.sha256Hex(try canonicalJSON(identity.reportValue))
        let fingerprintDocument = NativeMigrationFingerprintDocument(
            schema: 1,
            toolVersion: NativeMigrationPlanReport.toolVersion,
            transactionID: transactionID,
            planFingerprint: plan.fingerprint,
            sourceManifestDigest: manifest.digest,
            roots: NativeMigrationReportRoots(
                workspace: paths.resolvedWorkspaceRoot,
                source: paths.resolvedSourceRoot,
                staging: paths.resolvedStagingRoot,
                target: paths.resolvedTargetRoot
            ),
            configurationSHA256: configurationSHA256,
            identityDigest: identityDigest,
            conversionInputs: conversionInputs,
            v1InstanceLock: quiescence.url,
            freeSpaceReserveBytes: freeSpaceReserveBytes
        )
        let inputFingerprint = MigrationHash.sha256Hex(
            try canonicalJSON(fingerprintDocument)
        )
        let report = try NativeMigrationPlanReport(
            schema: 1,
            transactionID: transactionID,
            planFingerprint: plan.fingerprint,
            inputFingerprint: inputFingerprint,
            configurationSHA256: configurationSHA256,
            sourceManifestDigest: manifest.digest,
            roots: fingerprintDocument.roots,
            v1InstanceLock: quiescence.url,
            identity: identity.reportValue,
            artifacts: reportEntries.sorted {
                $0.id.rawValue.utf8.lexicographicallyPrecedes($1.id.rawValue.utf8)
            },
            conversionInputs: conversionInputs,
            requiresUserActivation: plan.requiresUserActivation,
            issues: plan.issues
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let reportJSON = try encoder.encode(report)
        retainedWork = true
        return NativeMigrationPlanBuild(
            paths: paths,
            plan: plan,
            transactionID: transactionID,
            v1InstanceLock: quiescence.url,
            freeSpaceReserveBytes: freeSpaceReserveBytes,
            planFingerprint: plan.fingerprint,
            inputFingerprint: inputFingerprint,
            report: report,
            reportJSON: reportJSON,
            configurationJSON: configurationData,
            cleanup: {
                for action in cleanupActions { action() }
            }
        )
    }

    // MARK: - Settings export

    private struct SettingsExportDocument: Codable {
        let schema: Int
        let entries: [SettingsExportEntry]
    }

    private struct SettingsExportEntry: Codable {
        let key: String
        let artifact: LegacyConfigArtifact?
        let value: String?
        let valueBase64: String?
        let workflowSource: LegacyWorkflowSource?

        init(
            key: String,
            artifact: LegacyConfigArtifact?,
            value: String?,
            valueBase64: String?,
            workflowSource: LegacyWorkflowSource?
        ) {
            self.key = key
            self.artifact = artifact
            self.value = value
            self.valueBase64 = valueBase64
            self.workflowSource = workflowSource
        }

        func data() throws -> Data {
            switch (value, valueBase64) {
            case (.some(let text), .none):
                return Data(text.utf8)
            case (.none, .some(let encoded)):
                guard let data = Data(base64Encoded: encoded) else {
                    throw MigrationError.invalidArgument(
                        "settings export valueBase64 for \(key) is not valid base64"
                    )
                }
                return data
            default:
                throw MigrationError.invalidArgument(
                    "settings export entry \(key) must set exactly one of value or valueBase64"
                )
            }
        }
    }

    private struct BuiltItem: Sendable {
        let item: MigrationPlanItem
        let reportSHA256: String
    }

    private func buildSettings(
        data: Data,
        entry: MigrationSourceEntry,
        identity: ResolvedIdentity,
        startIndex: Int
    ) throws -> BuiltItem {
        let entries = try settingsExportEntries(data)
        guard (1...512).contains(entries.count) else {
            throw MigrationError.invalidArgument("settings export must contain 1...512 entries")
        }
        var keys = Set<String>()
        for item in entries {
            guard keys.insert(item.key).inserted else {
                throw MigrationError.invalidArgument("duplicate settings export key \(item.key)")
            }
        }
        let workflowKeys = entries.filter { $0.artifact == .workflows }
        if workflowKeys.count > 1 {
            throw MigrationError.invalidArgument(
                "settings export contains multiple v1 workflow keys; export only the key v1 would read (workflows_v2, image_workflows_v1 or workflows_v1)"
            )
        }

        var outputs: [MigrationOutput] = []
        var issues: [MigrationConversionIssue] = []
        var usedPaths = Set<String>()
        var reportRows: [NativeMigrationPlanReport.SettingsRow] = []
        let ordered = entries.sorted { $0.key.utf8.lexicographicallyPrecedes($1.key.utf8) }

        for (index, row) in ordered.enumerated() {
            guard let artifact = row.artifact else {
                throw MigrationError.invalidArgument(
                    "settings export key \(row.key) is not a recognized v1 settings key"
                )
            }
            var context = identity.context
            context.workflowSource = row.workflowSource ?? context.workflowSource
            let entryData = try row.data()
            let result = try LegacyConfigConverter().convert(
                artifact: artifact,
                data: entryData,
                context: context
            )
            if let blocking = result.issues.first(where: { $0.severity == .blocking }) {
                throw MigrationError.unsupportedConversion(
                    "settings key \(row.key) has a blocking conversion issue: \(blocking.reason)"
                )
            }
            let prefix = try MigrationRelativePath(
                "migration/settings/\(index)-\(slug(row.key))"
            )
            var rowOutputs: [String] = []
            for (outputIndex, converted) in result.outputs.enumerated() {
                let name = converted.relativePath.components.last ?? "output.json"
                var relative = prefix.rawValue + "/" + name
                if usedPaths.contains(relative.lowercased()) {
                    relative = prefix.rawValue + "/\(outputIndex)-" + name
                }
                guard usedPaths.insert(relative.lowercased()).inserted else {
                    throw MigrationError.invalidArgument(
                        "settings output path collision at \(relative)"
                    )
                }
                let path = try MigrationRelativePath(relative)
                outputs.append(try MigrationOutput(
                    id: try MigrationArtifactID("settings-\(startIndex)-\(index)-\(outputIndex)"),
                    relativePath: path,
                    content: .convertedData(converted.data),
                    finalMode: converted.finalMode,
                    expectedSHA256: MigrationHash.sha256Hex(converted.data)
                ))
                rowOutputs.append(path.rawValue)
            }
            let prefixed = result.issues.map {
                MigrationConversionIssue(
                    field: "\(row.key).\($0.field)",
                    severity: $0.severity,
                    reason: $0.reason
                )
            }
            issues.append(contentsOf: prefixed)
            reportRows.append(NativeMigrationPlanReport.SettingsRow(
                key: row.key,
                artifact: artifact,
                converterActivation: result.activation,
                outputs: rowOutputs,
                issues: prefixed
            ))
        }

        let reportRowDocument = NativeMigrationPlanReport.SettingsReport(
            schema: 1,
            entries: reportRows
        )
        let reportJSON = try canonicalJSON(reportRowDocument)
        let reportPath = try MigrationRelativePath("migration/settings/conversion-report.json")
        outputs.append(try MigrationOutput(
            id: try MigrationArtifactID("settings-\(startIndex)-report"),
            relativePath: reportPath,
            content: .convertedData(reportJSON),
            finalMode: 0o600,
            expectedSHA256: MigrationHash.sha256Hex(reportJSON)
        ))
        issues.append(MigrationConversionIssue(
            field: "settings",
            severity: .note,
            reason: "all settings and workflow outputs are staged under migration/ for review; the CLI does not activate them"
        ))
        let item = try MigrationPlanItem(
            sourceID: entry.id,
            disposition: .convertToV2,
            activation: .stagedForUserReview,
            outputs: outputs,
            issues: issues
        )
        return BuiltItem(
            item: item,
            reportSHA256: MigrationHash.sha256Hex(reportJSON)
        )
    }

    private func settingsExportEntries(_ data: Data) throws -> [SettingsExportEntry] {
        let decoder = JSONDecoder()
        if let document = try? decoder.decode(SettingsExportDocument.self, from: data) {
            guard document.schema == 1 else {
                throw MigrationError.invalidArgument(
                    "unsupported settings export schema \(document.schema)"
                )
            }
            return try document.entries.map { try resolvedExportEntry($0) }
        }
        if let rows = try? decoder.decode([SettingsExportEntry].self, from: data) {
            return try rows.map { try resolvedExportEntry($0) }
        }
        if let flat = try? decoder.decode([String: String].self, from: data) {
            return try flat.keys.sorted().map { key in
                try resolvedExportEntry(SettingsExportEntry(
                    key: key,
                    artifact: nil,
                    value: flat[key],
                    valueBase64: nil,
                    workflowSource: nil
                ))
            }
        }
        throw MigrationError.invalidArgument(
            "settings export must be {schema, entries}, an array of {key, value} rows, or an object of key/value strings"
        )
    }

    private func resolvedExportEntry(
        _ entry: SettingsExportEntry
    ) throws -> SettingsExportEntry {
        if entry.artifact != nil {
            return entry
        }
        guard let mapping = Self.knownSettingsKeys[entry.key] else {
            throw MigrationError.invalidArgument(
                "settings export key \(entry.key) has no artifact mapping; use {\"key\", \"artifact\", \"value\"} to declare it"
            )
        }
        return SettingsExportEntry(
            key: entry.key,
            artifact: mapping.artifact,
            value: entry.value,
            valueBase64: entry.valueBase64,
            workflowSource: entry.workflowSource ?? mapping.workflowSource
        )
    }

    // Actual v1 store keys, matching the current Rust store read paths.
    private static let databaseSettingsKeys = [
        "file_transfer_policy_v1", "workflows_v2", "image_workflows_v1", "workflows_v1",
        "mouse_settings_v1", "session_policy_v1", "workflow_catalog_v2",
        "input_sharing_v1", "input_sharing_scenes_v1", "clipboard_enabled", "debug_logging",
    ]

    private static let knownSettingsKeys: [String: (
        artifact: LegacyConfigArtifact, workflowSource: LegacyWorkflowSource?
    )] = [
        "file_transfer_policy_v1": (.fileTransferSettings, nil),
        "workflows_v2": (.workflows, .workflowsV2),
        "image_workflows_v1": (.workflows, .imageWorkflowsV1),
        "workflows_v1": (.workflows, .workflowsV1),
        "workflow_catalog_v2": (.workflowCatalog, nil),
        "mouse_settings_v1": (.mouseSettings, nil),
        "session_policy_v1": (.sessionPolicy, nil),
        "input_sharing_v1": (.inputSharingSettings, nil),
        "input_sharing_scenes_v1": (.inputSharingScenes, nil),
        "clipboard_enabled": (.clipboardSettings, nil),
        "debug_logging": (.clipboardSettings, nil),
    ]

    private func buildSingleConversion(
        artifact: LegacyConfigArtifact,
        data: Data,
        entry: MigrationSourceEntry,
        identity: ResolvedIdentity,
        workflowSource: LegacyWorkflowSource?,
        startIndex: Int
    ) throws -> BuiltItem {
        var context = identity.context
        if let workflowSource { context.workflowSource = workflowSource }
        let result = try LegacyConfigConverter().convert(
            artifact: artifact, data: data, context: context
        )
        if let blocking = result.issues.first(where: { $0.severity == .blocking }) {
            throw MigrationError.unsupportedConversion(
                "artifact \(entry.id.rawValue) has a blocking conversion issue: \(blocking.reason)"
            )
        }
        guard !result.outputs.isEmpty else {
            let item = try backupOnlyItem(
                entry,
                reason: "the declared converter produced no v2 output; the source remains in the protected backup",
                issues: result.issues
            )
            return BuiltItem(
                item: item,
                reportSHA256: MigrationHash.sha256Hex(
                    try canonicalJSON(reportEntry(item: item, entry: entry))
                )
            )
        }
        let outputs = try result.outputs.enumerated().map { index, converted in
            let name = converted.relativePath.components.last ?? "output.json"
            return try MigrationOutput(
                id: try MigrationArtifactID("artifact-\(startIndex)-\(index)"),
                relativePath: try MigrationRelativePath(
                    "migration/artifacts/\(entry.id.rawValue)/\(index)-\(name)"
                ),
                content: .convertedData(converted.data),
                finalMode: converted.finalMode,
                expectedSHA256: MigrationHash.sha256Hex(converted.data)
            )
        }
        let item = try MigrationPlanItem(
            sourceID: entry.id,
            disposition: .convertToV2,
            activation: .stagedForUserReview,
            outputs: outputs,
            issues: result.issues + [MigrationConversionIssue(
                field: entry.id.rawValue,
                severity: .note,
                reason: "conversion output is staged under migration/ for review and is not activated"
            )]
        )
        let reportData = try canonicalJSON(reportEntry(item: item, entry: entry))
        return BuiltItem(
            item: item,
            reportSHA256: MigrationHash.sha256Hex(reportData)
        )
    }

    private func backupOnlyItem(
        _ entry: MigrationSourceEntry,
        reason: String,
        issues: [MigrationConversionIssue] = []
    ) throws -> MigrationPlanItem {
        try MigrationPlanItem(
            sourceID: entry.id,
            disposition: .backupOnly,
            activation: .backupOnly,
            outputs: [],
            issues: issues + [MigrationConversionIssue(
                field: entry.id.rawValue,
                severity: .unsupported,
                reason: reason
            )]
        )
    }

    // MARK: - Pinning

    private func pinnedEntry(
        _ entry: MigrationSourceEntry,
        paths: MigrationPaths,
        limits: MigrationTree.Limits
    ) throws -> MigrationSourceEntry {
        let canonical = try paths.canonicalSourceEntry(entry)
        let digest = try MigrationTree.digest(
            url: canonical, kind: entry.kind.objectKind, privateOnly: false, limits: limits
        )
        if let expected = entry.expectedSHA256,
           expected.caseInsensitiveCompare(digest.sha256) != .orderedSame {
            throw MigrationError.hashMismatch(
                "\(canonical.path) changed after it was converted"
            )
        }
        if let expected = entry.expectedByteCount, expected != digest.byteCount {
            throw MigrationError.sizeMismatch(
                "\(canonical.path) expected \(expected) bytes, found \(digest.byteCount)"
            )
        }
        return try MigrationSourceEntry(
            id: entry.id,
            sourceURL: entry.sourceURL,
            kind: entry.kind,
            role: entry.role,
            expectedByteCount: digest.byteCount,
            expectedSHA256: digest.sha256
        )
    }

    // MARK: - Identity

    private struct ResolvedIdentity: Sendable {
        let deviceID: DeviceID
        let context: LegacyConversionContext
        let reportValue: NativeMigrationPlanReport.Identity
    }

    private func resolvedIdentity(_ identity: NativeMigrationIdentity) throws -> ResolvedIdentity {
        let localBytes = try decodeDeviceID(identity.localDeviceID, field: "identity.localDeviceID")
        let deviceID = try DeviceID(spkiSHA256: localBytes)
        var peers: [String: DeviceID] = [:]
        for (legacy, v2) in identity.peers ?? [:] {
            guard isLegacyDeviceID(legacy) else {
                throw MigrationError.invalidArgument(
                    "identity.peers key \(legacy) is not a 64-character lowercase v1 device id"
                )
            }
            peers[legacy] = try DeviceID(spkiSHA256: try decodeDeviceID(
                v2, field: "identity.peers.\(legacy)"
            ))
        }
        if let legacy = identity.legacyLocalDeviceID, !isLegacyDeviceID(legacy) {
            throw MigrationError.invalidArgument(
                "identity.legacyLocalDeviceID must be a 64-character lowercase device id"
            )
        }
        if let legacy = identity.legacyLocalDeviceID,
           legacy.caseInsensitiveCompare(identity.localDeviceID) == .orderedSame {
            throw MigrationError.invalidArgument(
                "identity.localDeviceID must be a newly generated v2 P-256 fingerprint, not the v1 device id"
            )
        }
        let choices = identity.screenLayouts ?? []
        let context = LegacyConversionContext(
            localDeviceID: identity.localDeviceID.lowercased(),
            legacyLocalDeviceID: identity.legacyLocalDeviceID,
            peers: peers,
            screenLayoutChoices: choices
        )
        return ResolvedIdentity(
            deviceID: deviceID,
            context: context,
            reportValue: NativeMigrationPlanReport.Identity(
                localDeviceID: identity.localDeviceID.lowercased(),
                legacyLocalDeviceID: identity.legacyLocalDeviceID,
                peers: identity.peers ?? [:],
                screenLayouts: choices
            )
        )
    }

    private func decodeDeviceID(_ value: String, field: String) throws -> [UInt8] {
        let bytes = Array(value.utf8)
        guard bytes.count == 64 else {
            throw MigrationError.invalidArgument(
                "\(field) must be a 64-character SHA-256 hex fingerprint"
            )
        }
        var output: [UInt8] = []
        output.reserveCapacity(32)
        var index = 0
        while index < bytes.count {
            guard let high = hexValue(bytes[index]),
                  let low = hexValue(bytes[index + 1]) else {
                throw MigrationError.invalidArgument("\(field) is not hexadecimal")
            }
            output.append(high << 4 | low)
            index += 2
        }
        return output
    }

    private func hexValue(_ byte: UInt8) -> UInt8? {
        switch byte {
        case 48...57: byte - 48
        case 65...70: byte - 55
        case 97...102: byte - 87
        default: nil
        }
    }

    private func isLegacyDeviceID(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy {
            (48...57).contains($0) || (97...102).contains($0)
        }
    }

    // MARK: - Helpers

    private func sourceURL(_ raw: String, sourceRoot: URL) throws -> URL {
        let root = sourceRoot.standardizedFileURL
        let candidate: URL
        if raw.hasPrefix("/") {
            candidate = URL(fileURLWithPath: raw).standardizedFileURL
        } else {
            candidate = root.appendingPathComponent(raw).standardizedFileURL
        }
        guard MigrationPaths.isSameOrAncestor(root, of: candidate) else {
            throw MigrationError.invalidPath(
                "\(raw) is not below the explicit source root \(root.path)"
            )
        }
        return candidate
    }

    private func readSourceFile(_ url: URL) throws -> Data {
        guard let info = try MigrationFS.lstat(url) else {
            throw MigrationError.sourceMissing(url.path)
        }
        guard info.st_mode & S_IFMT != S_IFLNK else {
            throw MigrationError.symlinkRejected(url.path)
        }
        try MigrationFS.requireRegularFile(info, path: url.path, privateOnly: false)
        guard info.st_size >= 0, info.st_size <= NativeMigrationConfiguration.maximumSourceFileBytes else {
            throw MigrationError.invalidArgument(
                "settings export must be at most 64 MiB: \(url.path)"
            )
        }
        return try MigrationFS.readFile(
            url, maximum: NativeMigrationConfiguration.maximumSourceFileBytes
        )
    }

    private func reportEntry(
        item: MigrationPlanItem,
        entry: MigrationSourceEntry
    ) -> NativeMigrationPlanReport.Entry {
        NativeMigrationPlanReport.Entry(
            id: entry.id,
            path: entry.sourceURL.path,
            kind: entry.kind,
            role: entry.role,
            byteCount: entry.expectedByteCount,
            sha256: entry.expectedSHA256,
            disposition: item.disposition,
            activation: item.activation,
            outputs: item.outputs.map { output in
                switch output.content {
                case .convertedData(let data):
                    return NativeMigrationPlanReport.Output(
                        path: output.relativePath.rawValue,
                        sha256: output.expectedSHA256 ?? MigrationHash.sha256Hex(data),
                        byteCount: UInt64(data.count)
                    )
                case .convertedFile(let file):
                    return NativeMigrationPlanReport.Output(
                        path: output.relativePath.rawValue,
                        sha256: output.expectedSHA256 ?? file.sha256,
                        byteCount: file.byteCount
                    )
                case .sourceObject(let source):
                    return NativeMigrationPlanReport.Output(
                        path: output.relativePath.rawValue,
                        sha256: source == entry.id ? entry.expectedSHA256 : nil,
                        byteCount: source == entry.id ? entry.expectedByteCount : nil
                    )
                }
            },
            issues: item.issues
        )
    }

    private func reportEntry(
        item: MigrationPlanItem,
        manifest: MigrationSourceManifest
    ) throws -> NativeMigrationPlanReport.Entry {
        reportEntry(item: item, entry: try manifest.entry(item.sourceID))
    }

    private func slug(_ value: String) -> String {
        let scalars = value.lowercased().unicodeScalars.map { scalar -> Character in
            if (48...57).contains(scalar.value) || (97...122).contains(scalar.value)
                || scalar == "-" || scalar == "_" {
                return Character(scalar)
            }
            return "-"
        }
        let result = String(scalars).trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        if result.isEmpty { return "entry" }
        return String(result.prefix(64))
    }

    private func validateConfigurationKeys(_ data: Data) throws {
        let parsed: Any
        do {
            parsed = try JSONSerialization.jsonObject(with: data)
        } catch {
            throw MigrationError.invalidArgument(
                "migration configuration is not valid JSON: \(error.localizedDescription)"
            )
        }
        guard let root = parsed as? [String: Any] else {
            throw MigrationError.invalidArgument(
                "migration configuration must be a JSON object"
            )
        }
        try rejectUnknown(root, path: "$", allowed: [
            "schema", "transactionID", "roots", "v1InstanceLock", "identity",
            "settings", "history", "artifacts", "freeSpaceReserveBytes",
        ])
        guard let roots = try object(root["roots"], path: "$.roots") else {
            throw MigrationError.invalidArgument("configuration has no roots object")
        }
        try rejectUnknown(roots, path: "$.roots", allowed: [
            "workspace", "source", "staging", "target",
        ])
        guard let identity = try object(root["identity"], path: "$.identity") else {
            throw MigrationError.invalidArgument("configuration has no identity object")
        }
        try rejectUnknown(identity, path: "$.identity", allowed: [
            "localDeviceID", "legacyLocalDeviceID", "peers", "screenLayouts",
        ])
        if let layouts = try array(identity["screenLayouts"], path: "$.identity.screenLayouts") {
            for (index, value) in layouts.enumerated() {
                guard let layout = try object(
                    value, path: "$.identity.screenLayouts[\(index)]"
                ) else { continue }
                try rejectUnknown(
                    layout, path: "$.identity.screenLayouts[\(index)]",
                    allowed: [
                        "legacyDeviceID", "localDisplayID", "remoteDisplayID", "localTopology",
                    ]
                )
            }
        }
        if let settings = try object(root["settings"], path: "$.settings") {
            try rejectUnknown(settings, path: "$.settings", allowed: ["export", "database", "keys"])
        }
        if let history = try object(root["history"], path: "$.history") {
            try rejectUnknown(history, path: "$.history", allowed: [
                "database", "blobs", "databaseArtifactID", "blobArtifactID",
                "expectedDatabaseSHA256", "expectedDatabaseBytes", "limits",
            ])
            if let limits = try object(history["limits"], path: "$.history.limits") {
                try rejectUnknown(limits, path: "$.history.limits", allowed: [
                    "maximumDatabaseBytes", "maximumSnapshotBytes",
                    "maximumInMemoryBlobBytes", "maximumSingleBlobBytes",
                    "maximumTotalMaterializedBytes", "maximumItems",
                    "maximumRecords", "maximumLegacyRows", "maximumBlobFiles",
                    "maximumReportBytes",
                ])
            }
        }
        if let artifacts = try array(root["artifacts"], path: "$.artifacts") {
            for (index, value) in artifacts.enumerated() {
                guard let artifact = try object(
                    value, path: "$.artifacts[\(index)]"
                ) else { continue }
                try rejectUnknown(
                    artifact, path: "$.artifacts[\(index)]",
                    allowed: [
                        "id", "path", "kind", "role", "artifact",
                        "workflowSource", "reason",
                    ]
                )
            }
        }
    }

    private func rejectUnknown(
        _ object: [String: Any],
        path: String,
        allowed: Set<String>
    ) throws {
        if let unexpected = Set(object.keys).subtracting(allowed).sorted().first {
            throw MigrationError.invalidArgument(
                "unexpected field \(unexpected) at \(path)"
            )
        }
    }

    private func object(_ value: Any?, path: String) throws -> [String: Any]? {
        guard let value, !(value is NSNull) else { return nil }
        guard let object = value as? [String: Any] else {
            throw MigrationError.invalidArgument("expected an object at \(path)")
        }
        return object
    }

    private func array(_ value: Any?, path: String) throws -> [Any]? {
        guard let value, !(value is NSNull) else { return nil }
        guard let array = value as? [Any] else {
            throw MigrationError.invalidArgument("expected an array at \(path)")
        }
        return array
    }
}

struct NativeMigrationFingerprintDocument: Codable, Sendable {
    let schema: Int
    let toolVersion: String
    let transactionID: MigrationTransactionID
    let planFingerprint: String
    let sourceManifestDigest: String
    let roots: NativeMigrationReportRoots
    let configurationSHA256: String
    let identityDigest: String
    let conversionInputs: [String: String]
    let v1InstanceLock: URL
    let freeSpaceReserveBytes: UInt64
}

public struct NativeMigrationReportRoots: Codable, Sendable {
    public let workspace: URL
    public let source: URL
    public let staging: URL
    public let target: URL

    public init(workspace: URL, source: URL, staging: URL, target: URL) {
        self.workspace = workspace
        self.source = source
        self.staging = staging
        self.target = target
    }
}

public struct NativeMigrationPlanReport: Codable, Sendable {
    public static let toolVersion = "deskfuse-native-migration-cli/1"

    public struct Identity: Codable, Sendable {
        public let localDeviceID: String
        public let legacyLocalDeviceID: String?
        public let peers: [String: String]
        public let screenLayouts: [LegacyScreenLayoutChoice]

        public init(
            localDeviceID: String,
            legacyLocalDeviceID: String?,
            peers: [String: String],
            screenLayouts: [LegacyScreenLayoutChoice]
        ) {
            self.localDeviceID = localDeviceID
            self.legacyLocalDeviceID = legacyLocalDeviceID
            self.peers = peers
            self.screenLayouts = screenLayouts
        }
    }

    public struct Output: Codable, Sendable {
        public let path: String
        public let sha256: String?
        public let byteCount: UInt64?

        public init(path: String, sha256: String?, byteCount: UInt64?) {
            self.path = path
            self.sha256 = sha256
            self.byteCount = byteCount
        }
    }

    public struct Entry: Codable, Sendable {
        public let id: MigrationArtifactID
        public let path: String
        public let kind: MigrationArtifactKind
        public let role: MigrationArtifactRole
        public let byteCount: UInt64?
        public let sha256: String?
        public let disposition: MigrationDisposition
        public let activation: MigrationActivationPolicy
        public let outputs: [Output]
        public let issues: [MigrationConversionIssue]

        public init(
            id: MigrationArtifactID,
            path: String,
            kind: MigrationArtifactKind,
            role: MigrationArtifactRole,
            byteCount: UInt64?,
            sha256: String?,
            disposition: MigrationDisposition,
            activation: MigrationActivationPolicy,
            outputs: [Output],
            issues: [MigrationConversionIssue]
        ) {
            self.id = id
            self.path = path
            self.kind = kind
            self.role = role
            self.byteCount = byteCount
            self.sha256 = sha256
            self.disposition = disposition
            self.activation = activation
            self.outputs = outputs
            self.issues = issues
        }
    }

    public struct SettingsRow: Codable, Sendable {
        public let key: String
        public let artifact: LegacyConfigArtifact
        public let converterActivation: MigrationActivationPolicy
        public let outputs: [String]
        public let issues: [MigrationConversionIssue]

        public init(
            key: String,
            artifact: LegacyConfigArtifact,
            converterActivation: MigrationActivationPolicy,
            outputs: [String],
            issues: [MigrationConversionIssue]
        ) {
            self.key = key
            self.artifact = artifact
            self.converterActivation = converterActivation
            self.outputs = outputs
            self.issues = issues
        }
    }

    public struct SettingsReport: Codable, Sendable {
        public let schema: Int
        public let entries: [SettingsRow]

        public init(schema: Int, entries: [SettingsRow]) {
            self.schema = schema
            self.entries = entries
        }
    }

    public let schema: Int
    public let toolVersion: String
    public let transactionID: MigrationTransactionID
    public let planFingerprint: String
    public let inputFingerprint: String
    public let configurationSHA256: String
    public let sourceManifestDigest: String
    public let roots: NativeMigrationReportRoots
    public let v1InstanceLock: URL
    public let identity: Identity
    public let artifacts: [Entry]
        public let conversionInputs: [String: String]
    public let requiresUserActivation: Bool
    public let issues: [MigrationConversionIssue]

    public init(
        schema: Int,
        transactionID: MigrationTransactionID,
        planFingerprint: String,
        inputFingerprint: String,
        configurationSHA256: String,
        sourceManifestDigest: String,
        roots: NativeMigrationReportRoots,
        v1InstanceLock: URL,
        identity: Identity,
        artifacts: [Entry],
        conversionInputs: [String: String],
        requiresUserActivation: Bool,
        issues: [MigrationConversionIssue]
    ) throws {
        guard schema == 1,
              MigrationHash.isSHA256Hex(planFingerprint),
              MigrationHash.isSHA256Hex(inputFingerprint),
              MigrationHash.isSHA256Hex(configurationSHA256),
              MigrationHash.isSHA256Hex(sourceManifestDigest) else {
            throw MigrationError.invalidArgument("migration report metadata is invalid")
        }
        self.schema = schema
        toolVersion = Self.toolVersion
        self.transactionID = transactionID
        self.planFingerprint = planFingerprint
        self.inputFingerprint = inputFingerprint
        self.configurationSHA256 = configurationSHA256
        self.sourceManifestDigest = sourceManifestDigest
        self.roots = roots
        self.v1InstanceLock = v1InstanceLock
        self.identity = identity
        self.artifacts = artifacts
        self.conversionInputs = conversionInputs
        self.requiresUserActivation = requiresUserActivation
        self.issues = issues
    }
}

func canonicalJSON<T: Encodable>(_ value: T) throws -> Data {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    return try encoder.encode(value)
}
