import Darwin
import Foundation

/// One review document published under `migration/**` by the offline planner.
/// Importing it is a separate, explicit step: the review bytes are decoded into
/// the real v2 models and written to the target stores only when `--apply` is
/// present.
public enum NativeMigrationReviewKind: String, Codable, Sendable {
    case nativePreferences
    case nativePreferencesModel
    case workflow
    case mouseProfile

    var fileName: String {
        switch self {
        case .nativePreferences: "v2-native-preferences.review.json"
        case .nativePreferencesModel: "preferences.json"
        case .workflow: "v2-workflow-migration.review.json"
        case .mouseProfile: "v2-mouse-profile.review.json"
        }
    }

    var title: String {
        switch self {
        case .nativePreferences, .nativePreferencesModel: "preferences"
        case .workflow: "workflows"
        case .mouseProfile: "mouseProfiles"
        }
    }
}

public struct NativeMigrationReviewFile: Codable, Sendable {
    public let kind: NativeMigrationReviewKind
    public let path: MigrationRelativePath
    public let sha256: String
    public let byteCount: UInt64
    public let partial: Bool
    public let blockedCount: Int
    public let issueCount: Int
}

public struct NativeMigrationReviewBlocked: Codable, Sendable {
    public let reviewPath: MigrationRelativePath
    public let source: String
    public let reason: String
    public let severity: String
}

public struct NativeMigrationReviewChange: Codable, Sendable {
    /// `preferences`, `workflows`, `automation` or `mouseProfiles`.
    public let section: String
    public let identifier: String
    /// `add`, `replace`, `skip`, `conflict` or `blocked`.
    public let action: String
    public let detail: String
    /// The additional flag that would turn this conflict into an explicit
    /// replacement, when one exists.
    public let requiredFlag: String?

    public init(
        section: String,
        identifier: String,
        action: String,
        detail: String,
        requiredFlag: String? = nil
    ) {
        self.section = section
        self.identifier = identifier
        self.action = action
        self.detail = detail
        self.requiredFlag = requiredFlag
    }
}

public struct NativeMigrationReviewReport: Codable, Sendable {
    public let schema: Int
    public let planFingerprint: String
    public let inputFingerprint: String
    public let sourceManifestDigest: String
    public let identityFingerprint: String
    public let targetRoot: URL
    public let journalPath: URL
    public let backupPath: URL
    public let reviews: [NativeMigrationReviewFile]
    public let changes: [NativeMigrationReviewChange]
    public let blocked: [NativeMigrationReviewBlocked]
    public let requiredFlags: [String]
    public let requiresAllowPartial: Bool
    public let canApply: Bool
    public let applied: Bool
    public let journalState: String?

    public var conflicts: [NativeMigrationReviewChange] {
        changes.filter { $0.action == "conflict" }
    }
}

public struct NativeMigrationReviewActivationOptions: Sendable {
    public var allowPartial: Bool
    public var overwritePreferences: Bool
    public var overwriteDefinitions: Bool
    public var overwriteAutomation: Bool
    public var overwriteMouseProfiles: Bool

    public init(
        allowPartial: Bool = false,
        overwritePreferences: Bool = false,
        overwriteDefinitions: Bool = false,
        overwriteAutomation: Bool = false,
        overwriteMouseProfiles: Bool = false
    ) {
        self.allowPartial = allowPartial
        self.overwritePreferences = overwritePreferences
        self.overwriteDefinitions = overwriteDefinitions
        self.overwriteAutomation = overwriteAutomation
        self.overwriteMouseProfiles = overwriteMouseProfiles
    }
}

public struct NativeMigrationReviewRollbackRecord: Codable, Sendable {
    public let targetPath: String
    public let action: String
    public let detail: String
}

public struct NativeMigrationReviewRollbackReport: Codable, Sendable {
    public let schema: Int
    public let planFingerprint: String
    public let inputFingerprint: String
    public let targetRoot: URL
    public let journalPath: URL
    public let backupPath: URL
    public let journalState: String
    public let restorable: Bool
    public let performed: Bool
    public let records: [NativeMigrationReviewRollbackRecord]
    public let conflicts: [String]
}

/// Applies the staged review models to the isolated v2 stores.  It shares the
/// v1 quiescence lock with the migration transaction, leases every target store
/// directory (the stores themselves hold the same flock while open), and writes
/// an activation journal before touching the target.
public struct NativeMigrationReviewActivator: Sendable {
    public static let journalName = "activation.json"
    public static let archiveName = "archive"
    public static let backupName = "backup"

    public init() {}

    public func hasReviewModels(in loaded: NativeMigrationLoadedPlan) -> Bool {
        for item in loaded.plan.items {
            for output in item.outputs {
                guard let name = output.relativePath.components.last else { continue }
                let isPreferencesModel = (name == "preferences.json" || name.hasSuffix("-preferences.json"))
                    && (output.relativePath.rawValue.hasPrefix("migration/settings/")
                        || output.relativePath.rawValue.hasPrefix("migration/artifacts/"))
                if isPreferencesModel || NativeMigrationReviewKind.reviewKinds.contains(where: { $0.fileName == name }) {
                    return true
                }
            }
        }
        return false
    }

    public func inspect(
        loaded: NativeMigrationLoadedPlan,
        options: NativeMigrationReviewActivationOptions = .init()
    ) throws -> NativeMigrationReviewReport {
        try requireCommittedRun(loaded)
        let reviews = try loadReviews(loaded)
        let stores = try TargetStores(
            targetRoot: loaded.paths.resolvedTargetRoot, create: false, lock: false
        )
        return try buildActivation(
            loaded: loaded,
            reviews: reviews,
            stores: stores,
            options: options,
            applied: false,
            journalState: readJournalState(loaded)
        ).report
    }

    public func apply(
        loaded: NativeMigrationLoadedPlan,
        options: NativeMigrationReviewActivationOptions = .init()
    ) throws -> NativeMigrationReviewReport {
        try requireCommittedRun(loaded)
        let lease = try MigrationQuiescenceLease(url: loaded.v1InstanceLock)
        defer { lease.close() }

        let activationRootURL = try activationRoot(loaded)
        let activationRoot = try MigrationPrivateDirectory.openOrCreate(activationRootURL)
        let transactionLease = try MigrationTransactionLease(
            transactionRoot: activationRootURL, create: true
        )
        defer { transactionLease.close() }
        try archiveRecoveredAttemptIfNeeded(activationRoot)

        let reviews = try loadReviews(loaded)
        let readOnlyStores = try TargetStores(
            targetRoot: loaded.paths.resolvedTargetRoot, create: false, lock: false
        )
        let preview = try buildActivation(
            loaded: loaded,
            reviews: reviews,
            stores: readOnlyStores,
            options: options,
            applied: false,
            journalState: nil
        )
        guard preview.report.canApply else { return preview.report }
        guard !preview.writes.isEmpty else {
            return copy(preview.report, applied: false, journalState: "unchanged")
        }
        let stores = try TargetStores(
            targetRoot: loaded.paths.resolvedTargetRoot, create: true, lock: true
        )
        let built = try buildActivation(
            loaded: loaded,
            reviews: reviews,
            stores: stores,
            options: options,
            applied: false,
            journalState: nil
        )
        guard built.report.canApply else { return built.report }
        guard !built.writes.isEmpty else {
            return copy(built.report, applied: false, journalState: "unchanged")
        }

        let journal = try ActivationJournal(
            loaded: loaded,
            reviews: reviews,
            writes: built.writes
        )
        try writeJournal(activationRoot, journal)
        let backup = try activationRoot.migrationChild(Self.backupName, create: true)
        try MigrationFS.requireEmptyDirectory(backup, path: "activation backup")
        try writeBackups(journal.writes, stores: stores, into: backup)
        var backedUp = journal
        backedUp.state = .backedUp
        try writeJournal(activationRoot, backedUp)

        var applying = backedUp
        applying.state = .applying
        try writeJournal(activationRoot, applying)
        do {
            for write in built.writes {
                try stores.write(write)
            }
            try stores.verify(applying.writes)
        } catch {
            let original = error
            do {
                try restore(
                    applying.writes, stores: stores, backup: backup
                )
                var rolledBack = applying
                rolledBack.state = .rolledBack
                rolledBack.failure = String(describing: original)
                try? writeJournal(activationRoot, rolledBack)
            } catch {
                var failed = applying
                failed.state = .failed
                failed.failure = "write failed: \(original); rollback failed: \(error)"
                try? writeJournal(activationRoot, failed)
            }
            throw original
        }

        var committed = applying
        committed.state = .committed
        try writeJournal(activationRoot, committed)
        return copy(
            built.report,
            applied: true,
            journalState: committed.state.rawValue
        )
    }

    public func inspectRollback(
        loaded: NativeMigrationLoadedPlan
    ) throws -> NativeMigrationReviewRollbackReport {
        let activationRootURL = try activationRoot(loaded)
        let activationRoot = try MigrationPrivateDirectory.openExisting(activationRootURL)
        let journal = try readJournal(activationRoot, loaded: loaded)
        let backup: TransferDirectory?
        if try activationRoot.exists(Self.backupName) {
            backup = try activationRoot.migrationChild(Self.backupName, create: false)
        } else {
            backup = nil
        }
        let stores = try TargetStores(
            targetRoot: loaded.paths.resolvedTargetRoot, create: false, lock: false
        )
        return try rollbackReport(
            loaded: loaded,
            journal: journal,
            stores: stores,
            backup: backup,
            performed: false
        )
    }

    public func rollback(
        loaded: NativeMigrationLoadedPlan
    ) throws -> NativeMigrationReviewRollbackReport {
        let lease = try MigrationQuiescenceLease(url: loaded.v1InstanceLock)
        defer { lease.close() }
        let activationRootURL = try activationRoot(loaded)
        let activationRoot = try MigrationPrivateDirectory.openExisting(activationRootURL)
        let transactionLease = try MigrationTransactionLease(
            transactionRoot: activationRootURL, create: false
        )
        defer { transactionLease.close() }
        var journal = try readJournal(activationRoot, loaded: loaded)
        let backup: TransferDirectory?
        if try activationRoot.exists(Self.backupName) {
            backup = try activationRoot.migrationChild(Self.backupName, create: false)
        } else {
            backup = nil
        }
        let stores = try TargetStores(
            targetRoot: loaded.paths.resolvedTargetRoot, create: true, lock: true
        )
        if journal.state == .rolledBack {
            return try rollbackReport(
                loaded: loaded,
                journal: journal,
                stores: stores,
                backup: backup,
                performed: false
            )
        }
        let preflight = try rollbackReport(
            loaded: loaded,
            journal: journal,
            stores: stores,
            backup: backup,
            performed: false
        )
        guard preflight.restorable else { return preflight }
        try restore(journal.writes, stores: stores, backup: backup)
        try stores.verifyRestored(journal.writes)
        journal.state = .rolledBack
        try writeJournal(activationRoot, journal)
        return try rollbackReport(
            loaded: loaded,
            journal: journal,
            stores: stores,
            backup: backup,
            performed: true
        )
    }

    // MARK: - Plan

    private struct BuiltActivation {
        let report: NativeMigrationReviewReport
        let writes: [StoreWrite]
    }

    private func copy(
        _ report: NativeMigrationReviewReport,
        applied: Bool,
        journalState: String?
    ) -> NativeMigrationReviewReport {
        NativeMigrationReviewReport(
            schema: report.schema,
            planFingerprint: report.planFingerprint,
            inputFingerprint: report.inputFingerprint,
            sourceManifestDigest: report.sourceManifestDigest,
            identityFingerprint: report.identityFingerprint,
            targetRoot: report.targetRoot,
            journalPath: report.journalPath,
            backupPath: report.backupPath,
            reviews: report.reviews,
            changes: report.changes,
            blocked: report.blocked,
            requiredFlags: report.requiredFlags,
            requiresAllowPartial: report.requiresAllowPartial,
            canApply: report.canApply,
            applied: applied,
            journalState: journalState
        )
    }

    private func buildActivation(
        loaded: NativeMigrationLoadedPlan,
        reviews: ReviewInputs,
        stores: TargetStores,
        options: NativeMigrationReviewActivationOptions,
        applied: Bool,
        journalState: String?
    ) throws -> BuiltActivation {
        var builder = try ActivationBuilder(
            identity: loaded.report.identity.localDeviceID.lowercased(),
            options: options,
            targetStores: stores
        )
        try builder.planPreferences(
            reviews.preferences, models: reviews.preferenceModels
        )
        try builder.planWorkflows(reviews.workflow)
        try builder.planAutomation(reviews.workflow)
        try builder.planMouse(reviews.mouse)

        let activationRootURL = try activationRoot(loaded)
        return BuiltActivation(
            report: NativeMigrationReviewReport(
                schema: 1,
                planFingerprint: loaded.planFingerprint,
                inputFingerprint: loaded.inputFingerprint,
                sourceManifestDigest: loaded.report.sourceManifestDigest,
                identityFingerprint: loaded.report.identity.localDeviceID,
                targetRoot: loaded.paths.resolvedTargetRoot,
                journalPath: activationRootURL.appendingPathComponent(Self.journalName),
                backupPath: activationRootURL.appendingPathComponent(Self.backupName),
                reviews: reviews.descriptors,
                changes: builder.changes,
                blocked: builder.blocked,
                requiredFlags: builder.requiredFlags.sorted(),
                requiresAllowPartial: builder.requiresAllowPartial,
                canApply: builder.canApply,
                applied: applied,
                journalState: journalState
            ),
            writes: builder.writes
        )
    }

    private func requireCommittedRun(_ loaded: NativeMigrationLoadedPlan) throws {
        let status = try loaded.status()
        guard status.started, status.committed, !status.rolledBack else {
            throw MigrationError.phaseConflict(
                "the migration transaction has not committed; run --apply --v1-stopped first"
            )
        }
    }

    private func activationRoot(_ loaded: NativeMigrationLoadedPlan) throws -> URL {
        loaded.paths.transactionRoot(loaded.transactionID)
            .appendingPathComponent("activation", isDirectory: true)
    }

    // MARK: - Reviews

    private struct ReviewInputs {
        let descriptors: [NativeMigrationReviewFile]
        let preferences: [PreferencesReviewInput]
        let preferenceModels: [PreferencesModelInput]
        let workflow: WorkflowReviewInput?
        let mouse: MouseReviewInput?
    }

    fileprivate struct PreferencesReviewInput {
        let path: MigrationRelativePath
        let conversion: LegacySettingsConversion
        let partial: Bool
        let blocked: [LegacyMigrationBlockedItem]
    }

    fileprivate struct PreferencesModelInput {
        let path: MigrationRelativePath
        let preferences: NativePreferences
    }

    fileprivate struct WorkflowReviewInput {
        let path: MigrationRelativePath
        let source: String
        let localDeviceID: String?
        let catalog: WorkflowCatalogDocument?
        let automation: WorkflowAutomationDocument
        let shortcutCandidates: [LegacyWorkflowShortcutCandidate]
        let ruleCandidates: [LegacyWorkflowRuleCandidate]
        let partial: Bool
        let blocked: [LegacyMigrationBlockedItem]
    }

    fileprivate struct MouseReviewInput {
        let path: MigrationRelativePath
        let profile: MouseProfile?
        let partial: Bool
        let blocked: [LegacyMigrationBlockedItem]
    }

    private struct ReviewEnvelope: Decodable {
        let schema: String
        let kind: String
        let activated: Bool?
        let requiresUserActivation: Bool?
    }

    private struct PreferencesReviewDocument: Decodable {
        let kind: String
        let preferences: NativePreferences
        let blocked: [LegacyMigrationBlockedItem]
        let fieldMappings: [LegacyFieldMapping]
        let partial: Bool
        let issues: [MigrationConversionIssue]
    }

    private struct WorkflowReviewDocument: Decodable {
        let kind: String
        let source: String
        let localDeviceID: String?
        let catalog: WorkflowCatalogDocument?
        let automation: WorkflowAutomationDocument
        let shortcutCandidates: [LegacyWorkflowShortcutCandidate]
        let ruleCandidates: [LegacyWorkflowRuleCandidate]
        let blocked: [LegacyMigrationBlockedItem]
        let fieldMappings: [LegacyFieldMapping]
        let partial: Bool
        let issues: [MigrationConversionIssue]
    }

    private struct MouseReviewDocument: Decodable {
        let kind: String
        let profile: MouseProfile?
        let v1Enabled: Bool?
        let revisionAuthor: String?
        let blocked: [LegacyMigrationBlockedItem]
        let fieldMappings: [LegacyFieldMapping]
        let partial: Bool
        let issues: [MigrationConversionIssue]
    }

    private func loadReviews(_ loaded: NativeMigrationLoadedPlan) throws -> ReviewInputs {
        let root = try MigrationPrivateDirectory.openExisting(
            loaded.paths.resolvedTargetRoot
        )
        var planned: [(kind: NativeMigrationReviewKind, output: MigrationOutput)] = []
        for item in loaded.plan.items {
            for output in item.outputs {
                guard let name = output.relativePath.components.last else { continue }
                let kind: NativeMigrationReviewKind?
                let isPreferencesModel = name == "preferences.json"
                    || name.hasSuffix("-preferences.json")
                if isPreferencesModel,
                   (output.relativePath.rawValue.hasPrefix("migration/settings/")
                    || output.relativePath.rawValue.hasPrefix("migration/artifacts/")) {
                    kind = .nativePreferencesModel
                } else {
                    kind = NativeMigrationReviewKind.reviewKinds.first(where: {
                        $0.fileName == name
                    })
                }
                guard let kind else { continue }
                guard output.relativePath.rawValue == "migration"
                    || output.relativePath.rawValue.hasPrefix("migration/") else {
                    throw MigrationError.invalidArgument(
                        "review output is outside migration/: \(output.relativePath.rawValue)"
                    )
                }
                planned.append((kind, output))
            }
        }
        guard !planned.isEmpty else {
            throw MigrationError.unsupportedConversion(
                "the plan contains no review model to activate"
            )
        }
        let workflows = planned.filter { $0.kind == .workflow }
        let mice = planned.filter { $0.kind == .mouseProfile }
        guard workflows.count <= 1 else {
            throw MigrationError.invalidArgument(
                "the plan contains more than one workflow review document"
            )
        }
        guard mice.count <= 1 else {
            throw MigrationError.invalidArgument(
                "the plan contains more than one mouse review document"
            )
        }

        var descriptors: [NativeMigrationReviewFile] = []
        var preferences: [PreferencesReviewInput] = []
        var preferenceModels: [PreferencesModelInput] = []
        var workflow: WorkflowReviewInput?
        var mouse: MouseReviewInput?
        for entry in planned.sorted(by: { $0.output.relativePath.rawValue < $1.output.relativePath.rawValue }) {
            let data = try readPublishedReview(entry.output, root: root)
            if entry.kind == .nativePreferencesModel {
                let model: NativePreferences
                do {
                    model = try JSONDecoder().decode(NativePreferences.self, from: data)
                } catch {
                    throw MigrationError.invalidArgument(
                        "preferences model is invalid: \(entry.output.relativePath.rawValue)"
                    )
                }
                preferenceModels.append(PreferencesModelInput(
                    path: entry.output.relativePath,
                    preferences: model
                ))
                descriptors.append(try descriptor(
                    kind: .nativePreferencesModel,
                    path: entry.output.relativePath,
                    data: data,
                    partial: false,
                    blocked: 0,
                    issues: 0
                ))
                continue
            }
            let envelope: ReviewEnvelope
            do {
                envelope = try JSONDecoder().decode(ReviewEnvelope.self, from: data)
            } catch {
                throw MigrationError.invalidArgument(
                    "review document is invalid: \(entry.output.relativePath.rawValue)"
                )
            }
            guard envelope.schema == "deskfuse.legacy-migration.review.v1",
                  envelope.kind == Self.expectedKind(entry.kind),
                  envelope.activated != true,
                  envelope.requiresUserActivation != false else {
                throw MigrationError.unsupportedConversion(
                    "review document is not a staged, non-activated \(entry.kind.rawValue) model: \(entry.output.relativePath.rawValue)"
                )
            }
            switch entry.kind {
            case .nativePreferencesModel:
                break
            case .nativePreferences:
                let document: PreferencesReviewDocument
                do {
                    document = try JSONDecoder().decode(
                        PreferencesReviewDocument.self, from: data
                    )
                } catch {
                    throw MigrationError.invalidArgument(
                        "preferences review is invalid: \(entry.output.relativePath.rawValue)"
                    )
                }
                let conversion = LegacySettingsConversion(
                    preferences: document.preferences,
                    blocked: document.blocked,
                    fieldMappings: document.fieldMappings,
                    issues: document.issues,
                    isPartial: document.partial
                )
                preferences.append(PreferencesReviewInput(
                    path: entry.output.relativePath,
                    conversion: conversion,
                    partial: document.partial,
                    blocked: document.blocked
                ))
                descriptors.append(try descriptor(
                    kind: .nativePreferences,
                    path: entry.output.relativePath,
                    data: data,
                    partial: document.partial,
                    blocked: document.blocked.count,
                    issues: document.issues.count
                ))
            case .workflow:
                let document: WorkflowReviewDocument
                do {
                    document = try JSONDecoder().decode(
                        WorkflowReviewDocument.self, from: data
                    )
                } catch {
                    throw MigrationError.invalidArgument(
                        "workflow review is invalid: \(entry.output.relativePath.rawValue)"
                    )
                }
                workflow = WorkflowReviewInput(
                    path: entry.output.relativePath,
                    source: document.source,
                    localDeviceID: document.localDeviceID,
                    catalog: document.catalog,
                    automation: document.automation,
                    shortcutCandidates: document.shortcutCandidates,
                    ruleCandidates: document.ruleCandidates,
                    partial: document.partial,
                    blocked: document.blocked
                )
                descriptors.append(try descriptor(
                    kind: .workflow,
                    path: entry.output.relativePath,
                    data: data,
                    partial: document.partial,
                    blocked: document.blocked.count,
                    issues: document.issues.count
                ))
            case .mouseProfile:
                let document: MouseReviewDocument
                do {
                    document = try JSONDecoder().decode(
                        MouseReviewDocument.self, from: data
                    )
                } catch {
                    throw MigrationError.invalidArgument(
                        "mouse review is invalid: \(entry.output.relativePath.rawValue)"
                    )
                }
                mouse = MouseReviewInput(
                    path: entry.output.relativePath,
                    profile: document.profile,
                    partial: document.partial,
                    blocked: document.blocked
                )
                descriptors.append(try descriptor(
                    kind: .mouseProfile,
                    path: entry.output.relativePath,
                    data: data,
                    partial: document.partial,
                    blocked: document.blocked.count,
                    issues: document.issues.count
                ))
            }
        }
        return ReviewInputs(
            descriptors: descriptors,
            preferences: preferences,
            preferenceModels: preferenceModels,
            workflow: workflow,
            mouse: mouse
        )
    }

    private static func expectedKind(_ kind: NativeMigrationReviewKind) -> String {
        switch kind {
        case .nativePreferences: "nativePreferences"
        case .nativePreferencesModel: "nativePreferencesModel"
        case .workflow: "workflow"
        case .mouseProfile: "mouseProfile"
        }
    }

    private func descriptor(
        kind: NativeMigrationReviewKind,
        path: MigrationRelativePath,
        data: Data,
        partial: Bool,
        blocked: Int,
        issues: Int
    ) throws -> NativeMigrationReviewFile {
        NativeMigrationReviewFile(
            kind: kind,
            path: path,
            sha256: MigrationHash.sha256Hex(data),
            byteCount: UInt64(data.count),
            partial: partial,
            blockedCount: blocked,
            issueCount: issues
        )
    }

    private func readPublishedReview(
        _ output: MigrationOutput,
        root: TransferDirectory
    ) throws -> Data {
        let data = try readRelativeFile(
            root, path: output.relativePath, maximum: 16 * 1024 * 1024
        )
        let expected: (sha256: String, byteCount: UInt64)
        switch output.content {
        case .convertedFile(let file):
            expected = (file.sha256, file.byteCount)
        case .convertedData(let data):
            expected = (MigrationHash.sha256Hex(data), UInt64(data.count))
        case .sourceObject:
            throw MigrationError.invalidArgument(
                "review output cannot reference a source object: \(output.relativePath.rawValue)"
            )
        }
        guard UInt64(data.count) == expected.byteCount,
              MigrationHash.sha256Hex(data).caseInsensitiveCompare(expected.sha256)
                == .orderedSame else {
            throw MigrationError.verificationFailed(
                "published review does not match the plan: \(output.relativePath.rawValue)"
            )
        }
        return data
    }

    private func readRelativeFile(
        _ root: TransferDirectory,
        path: MigrationRelativePath,
        maximum: Int
    ) throws -> Data {
        let components = path.components
        guard let name = components.last else { throw MigrationError.invalidPath(path.rawValue) }
        var current = root
        var opened: [TransferDirectory] = []
        do {
            for component in components.dropLast() {
                let next = try current.migrationChild(component, create: false)
                if current !== root { opened.append(current) }
                current = next
            }
            defer {
                for directory in opened.reversed() { directory.close() }
                if current !== root { current.close() }
            }
            return try current.read(name, maximum: maximum)
        } catch {
            for directory in opened.reversed() { directory.close() }
            if current !== root { current.close() }
            throw error
        }
    }

    // MARK: - Journal

    private enum JournalState: String, Codable {
        case prepared
        case backedUp
        case applying
        case committed
        case rolledBack
        case failed
    }

    fileprivate struct WriteRecord: Codable {
        let targetPath: String
        let existedBefore: Bool
        let beforeSHA256: String?
        let beforeByteCount: UInt64?
        let afterSHA256: String
        let afterByteCount: UInt64
        let backupName: String
    }

    private struct ActivationJournal: Codable {
        let schema: Int
        let planFingerprint: String
        let inputFingerprint: String
        let sourceManifestDigest: String
        let identityDigest: String
        let targetRoot: URL
        let reviewManifestDigest: String
        let reviews: [NativeMigrationReviewFile]
        let createdAt: String
        var state: JournalState
        let writes: [WriteRecord]
        var failure: String?

        init(
            loaded: NativeMigrationLoadedPlan,
            reviews: ReviewInputs,
            writes: [StoreWrite]
        ) throws {
            schema = 1
            planFingerprint = loaded.planFingerprint
            inputFingerprint = loaded.inputFingerprint
            sourceManifestDigest = loaded.report.sourceManifestDigest
            identityDigest = MigrationHash.sha256Hex(
                try canonicalJSON(loaded.report.identity)
            )
            targetRoot = loaded.paths.resolvedTargetRoot
            let descriptorDocument = reviews.descriptors.sorted {
                $0.path.rawValue < $1.path.rawValue
            }
            reviewManifestDigest = MigrationHash.sha256Hex(
                try canonicalJSON(descriptorDocument)
            )
            self.reviews = descriptorDocument
            createdAt = MigrationJournalHeader.timestamp()
            state = .prepared
            self.writes = writes.map {
                WriteRecord(
                    targetPath: $0.targetPath,
                    existedBefore: $0.existedBefore,
                    beforeSHA256: $0.beforeSHA256,
                    beforeByteCount: $0.beforeByteCount,
                    afterSHA256: $0.afterSHA256,
                    afterByteCount: UInt64($0.data.count),
                    backupName: $0.backupName
                )
            }
            failure = nil
        }
    }

    private func writeJournal(
        _ root: TransferDirectory,
        _ journal: ActivationJournal
    ) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(journal)
        guard data.count <= 4 * 1024 * 1024 else {
            throw MigrationError.invalidArgument("activation journal exceeds 4 MiB")
        }
        try root.atomicWrite(Self.journalName, data: data)
    }

    private func readJournal(
        _ root: TransferDirectory,
        loaded: NativeMigrationLoadedPlan
    ) throws -> ActivationJournal {
        guard try root.exists(Self.journalName) else {
            throw MigrationError.phaseConflict("no review activation journal exists")
        }
        let data = try root.read(Self.journalName, maximum: 4 * 1024 * 1024)
        let journal: ActivationJournal
        do {
            journal = try JSONDecoder().decode(ActivationJournal.self, from: data)
        } catch {
            throw MigrationError.journalCorrupt("activation journal is not decodable")
        }
        let identityDigest = MigrationHash.sha256Hex(
            try canonicalJSON(loaded.report.identity)
        )
        let descriptorDocument = journal.reviews.sorted {
            $0.path.rawValue < $1.path.rawValue
        }
        let reviewDigest = MigrationHash.sha256Hex(
            try canonicalJSON(descriptorDocument)
        )
        guard journal.schema == 1,
              journal.planFingerprint == loaded.planFingerprint,
              journal.inputFingerprint == loaded.inputFingerprint,
              journal.sourceManifestDigest == loaded.report.sourceManifestDigest,
              journal.identityDigest == identityDigest,
              journal.targetRoot == loaded.paths.resolvedTargetRoot,
              journal.reviewManifestDigest == reviewDigest else {
            throw MigrationError.phaseConflict(
                "the activation journal belongs to a different plan, identity or review set"
            )
        }
        return journal
    }

    private func readJournalState(_ loaded: NativeMigrationLoadedPlan) -> String? {
        guard let root = try? MigrationPrivateDirectory.openExisting(
            try activationRoot(loaded)
        ), let exists = try? root.exists(Self.journalName), exists else { return nil }
        return (try? readJournal(root, loaded: loaded))?.state.rawValue
    }

    private func archiveRecoveredAttemptIfNeeded(_ root: TransferDirectory) throws {
        guard try root.exists(Self.journalName) else {
            if try root.exists(Self.backupName) {
                let archive = try root.migrationChild(Self.archiveName, create: true)
                let stamp = MigrationJournalHeader.timestamp()
                    .replacingOccurrences(of: ":", with: "-")
                let destination = try archive.migrationChild(
                    "orphan-\(stamp)-\(UUID().uuidString.lowercased())", create: true
                )
                try root.move(Self.backupName, to: destination, name: Self.backupName)
                try root.synchronize()
            }
            return
        }
        let data = try root.read(Self.journalName, maximum: 4 * 1024 * 1024)
        let state: JournalState
        do {
            state = try JSONDecoder().decode(JournalStateHolder.self, from: data).state
        } catch {
            throw MigrationError.journalCorrupt("activation journal is not decodable")
        }
        switch state {
        case .prepared, .backedUp, .rolledBack:
            break
        case .applying, .failed:
            throw MigrationError.phaseConflict(
                "a previous activation did not finish; run rollback-review --apply first"
            )
        case .committed:
            throw MigrationError.phaseConflict(
                "the review was already activated; run rollback-review --apply to restore"
            )
        }
        let archive = try root.migrationChild(Self.archiveName, create: true)
        let stamp = MigrationJournalHeader.timestamp()
            .replacingOccurrences(of: ":", with: "-")
        let destination = try archive.migrationChild(
            "attempt-\(stamp)-\(UUID().uuidString.lowercased())", create: true
        )
        if try root.exists(Self.journalName) {
            try root.move(Self.journalName, to: destination, name: Self.journalName)
        }
        if try root.exists(Self.backupName) {
            try root.move(Self.backupName, to: destination, name: Self.backupName)
        }
        try root.synchronize()
    }

    private struct JournalStateHolder: Decodable {
        let state: JournalState
    }

    private func writeBackups(
        _ writes: [WriteRecord],
        stores: TargetStores,
        into backup: TransferDirectory
    ) throws {
        for write in writes where write.existedBefore {
            let data = try stores.readOriginal(write)
            guard UInt64(data.count) == write.beforeByteCount,
                  let before = write.beforeSHA256,
                  MigrationHash.sha256Hex(data).caseInsensitiveCompare(before)
                    == .orderedSame else {
                throw MigrationError.verificationFailed(
                    "target store changed while the activation journal was prepared: \(write.targetPath)"
                )
            }
            try backup.write(write.backupName, data: data)
            _ = fchmodat(backup.descriptor, write.backupName, 0o400, 0)
        }
        try backup.synchronize()
    }

    private func restore(
        _ writes: [WriteRecord],
        stores: TargetStores,
        backup: TransferDirectory?
    ) throws {
        for write in writes {
            let current = try stores.currentDigest(write)
            if write.existedBefore {
                if current == write.beforeSHA256 { continue }
                guard current == write.afterSHA256 else {
                    throw MigrationError.verificationFailed(
                        "target store changed during activation: \(write.targetPath)"
                    )
                }
                guard let backup else {
                    throw MigrationError.journalCorrupt(
                        "activation backup is missing \(write.targetPath)"
                    )
                }
                guard try backup.exists(write.backupName) else {
                    throw MigrationError.journalCorrupt(
                        "activation backup is missing \(write.targetPath)"
                    )
                }
                let data = try backup.read(
                    write.backupName, maximum: 64 * 1024 * 1024
                )
                guard let before = write.beforeSHA256,
                      UInt64(data.count) == write.beforeByteCount,
                      MigrationHash.sha256Hex(data).caseInsensitiveCompare(before)
                        == .orderedSame else {
                    throw MigrationError.verificationFailed(
                        "activation backup does not match its journal: \(write.targetPath)"
                    )
                }
                try stores.restore(write, data: data)
            } else {
                if current == nil { continue }
                guard current == write.afterSHA256 else {
                    throw MigrationError.verificationFailed(
                        "target store changed during activation: \(write.targetPath)"
                    )
                }
                try stores.removeIfPresent(write)
            }
        }
    }

    private func rollbackReport(
        loaded: NativeMigrationLoadedPlan,
        journal: ActivationJournal,
        stores: TargetStores,
        backup: TransferDirectory?,
        performed: Bool
    ) throws -> NativeMigrationReviewRollbackReport {
        var records: [NativeMigrationReviewRollbackRecord] = []
        var conflicts: [String] = []
        for write in journal.writes.sorted(by: { $0.targetPath < $1.targetPath }) {
            let current = try stores.currentDigest(write)
            if write.existedBefore {
                if current == write.beforeSHA256 {
                    records.append(.init(
                        targetPath: write.targetPath,
                        action: "skip",
                        detail: "already at the pre-activation bytes"
                    ))
                } else if current == write.afterSHA256 {
                    if backup == nil {
                        conflicts.append("backup is missing for \(write.targetPath)")
                        records.append(.init(
                            targetPath: write.targetPath,
                            action: "conflict",
                            detail: "activation backup is missing"
                        ))
                        continue
                    }
                    do {
                        guard let backup else { continue }
                        guard try backup.exists(write.backupName) else {
                            throw MigrationError.journalCorrupt(
                                "activation backup is missing \(write.targetPath)"
                            )
                        }
                        let data = try backup.read(
                            write.backupName, maximum: 64 * 1024 * 1024
                        )
                        guard let before = write.beforeSHA256,
                              UInt64(data.count) == write.beforeByteCount,
                              MigrationHash.sha256Hex(data)
                                .caseInsensitiveCompare(before) == .orderedSame else {
                            throw MigrationError.verificationFailed(
                                "activation backup does not match its journal: \(write.targetPath)"
                            )
                        }
                    } catch {
                        conflicts.append(
                            "\(write.targetPath): \(String(describing: error))"
                        )
                        records.append(.init(
                            targetPath: write.targetPath,
                            action: "conflict",
                            detail: "activation backup is unusable"
                        ))
                        continue
                    }
                    records.append(.init(
                        targetPath: write.targetPath,
                        action: "restore",
                        detail: "restore the pre-activation store"
                    ))
                } else {
                    let detail = current == nil
                        ? "target file is missing; refusing to recreate over unknown state"
                        : "target file changed after activation; refusing to overwrite it"
                    conflicts.append("\(write.targetPath): \(detail)")
                    records.append(.init(
                        targetPath: write.targetPath,
                        action: "conflict",
                        detail: detail
                    ))
                }
            } else if current == nil || current == write.beforeSHA256 {
                records.append(.init(
                    targetPath: write.targetPath,
                    action: "skip",
                    detail: "no pre-existing file"
                ))
            } else if current == write.afterSHA256 {
                records.append(.init(
                    targetPath: write.targetPath,
                    action: "remove",
                    detail: "remove the store file created by activation"
                ))
            } else {
                conflicts.append(
                    "\(write.targetPath): file changed after activation; refusing to remove it"
                )
                records.append(.init(
                    targetPath: write.targetPath,
                    action: "conflict",
                    detail: "file changed after activation"
                ))
            }
        }
        return NativeMigrationReviewRollbackReport(
            schema: 1,
            planFingerprint: loaded.planFingerprint,
            inputFingerprint: loaded.inputFingerprint,
            targetRoot: loaded.paths.resolvedTargetRoot,
            journalPath: try activationRoot(loaded)
                .appendingPathComponent(Self.journalName),
            backupPath: try activationRoot(loaded)
                .appendingPathComponent(Self.backupName),
            journalState: journal.state.rawValue,
            restorable: conflicts.isEmpty,
            performed: performed,
            records: records,
            conflicts: conflicts
        )
    }
}

private typealias WriteRecord = NativeMigrationReviewActivator.WriteRecord
private typealias PreferencesReviewInput = NativeMigrationReviewActivator.PreferencesReviewInput
private typealias PreferencesModelInput = NativeMigrationReviewActivator.PreferencesModelInput
private typealias WorkflowReviewInput = NativeMigrationReviewActivator.WorkflowReviewInput
private typealias MouseReviewInput = NativeMigrationReviewActivator.MouseReviewInput

extension NativeMigrationReviewKind {
    static let reviewKinds: [Self] = [.nativePreferences, .workflow, .mouseProfile]
}

// MARK: - Store access

private struct StoreWrite {
    let targetPath: String
    let data: Data
    let existedBefore: Bool
    let beforeSHA256: String?
    let beforeByteCount: UInt64?
    let afterSHA256: String

    var backupName: String {
        switch targetPath {
        case "Settings/preferences.json": "preferences.json"
        case "Workflows/Catalog/workflows.json": "workflows.json"
        case "Workflows/Automation/automation.json": "automation.json"
        case "Peers/MouseProfiles/profiles.json": "mouse-profiles.json"
        default: "store.bin"
        }
    }

    static func make(
        targetPath: String,
        data: Data,
        before: Data?
    ) -> StoreWrite {
        StoreWrite(
            targetPath: targetPath,
            data: data,
            existedBefore: before != nil,
            beforeSHA256: before.map(MigrationHash.sha256Hex),
            beforeByteCount: before.map { UInt64($0.count) },
            afterSHA256: MigrationHash.sha256Hex(data)
        )
    }
}

private final class TargetStores {
    let root: TransferDirectory
    let settings: TransferDirectory?
    let workflows: TransferDirectory?
    let automation: TransferDirectory?
    let mouseProfiles: TransferDirectory?

    init(targetRoot: URL, create: Bool, lock: Bool) throws {
        let root = create
            ? try MigrationPrivateDirectory.openOrCreate(targetRoot)
            : try MigrationPrivateDirectory.openExisting(targetRoot)
        let settings: TransferDirectory?
        let workflows: TransferDirectory?
        let automation: TransferDirectory?
        let mouseProfiles: TransferDirectory?
        do {
            settings = try Self.child(root, "Settings", create: create)
            let workflowRoot = try Self.child(root, "Workflows", create: create)
            if let workflowRoot {
                workflows = try Self.child(workflowRoot, "Catalog", create: create)
                automation = try Self.child(workflowRoot, "Automation", create: create)
            } else {
                workflows = nil
                automation = nil
            }
            if let peers = try Self.child(root, "Peers", create: create) {
                mouseProfiles = try Self.child(peers, "MouseProfiles", create: create)
            } else {
                mouseProfiles = nil
            }
            if lock {
                for (label, directory) in [
                    ("Settings", settings),
                    ("Workflows/Catalog", workflows),
                    ("Workflows/Automation", automation),
                    ("Peers/MouseProfiles", mouseProfiles),
                ] {
                    guard let directory else { continue }
                    do {
                        try directory.lease()
                    } catch {
                        throw MigrationError.phaseConflict(
                            "the v2 \(label) store is open in another process"
                        )
                    }
                }
            }
        } catch {
            root.close()
            throw error
        }
        self.root = root
        self.settings = settings
        self.workflows = workflows
        self.automation = automation
        self.mouseProfiles = mouseProfiles
    }

    private static func child(
        _ parent: TransferDirectory,
        _ name: String,
        create: Bool
    ) throws -> TransferDirectory? {
        if !create, try !parent.exists(name) { return nil }
        return try parent.migrationChild(name, create: create)
    }

    private struct StoreFiles {
        let preferences: Data?
        let workflows: Data?
        let automation: Data?
        let mouseProfiles: Data?
    }

    private func files() throws -> StoreFiles {
        StoreFiles(
            preferences: try read(
                settings, name: "preferences.json", maximum: 128 * 1024
            ),
            workflows: try read(
                workflows, name: "workflows.json", maximum: 64 * 1024 * 1024
            ),
            automation: try read(
                automation, name: "automation.json", maximum: 4 * 1024 * 1024
            ),
            mouseProfiles: try read(
                mouseProfiles, name: "profiles.json", maximum: 1024 * 1024
            )
        )
    }

    private func read(
        _ directory: TransferDirectory?,
        name: String,
        maximum: Int
    ) throws -> Data? {
        guard let directory else { return nil }
        guard try directory.exists(name) else { return nil }
        return try directory.read(name, maximum: maximum)
    }

    func readOriginal(_ write: WriteRecord) throws -> Data {
        switch write.targetPath {
        case "Settings/preferences.json":
            guard let data = try files().preferences else {
                throw MigrationError.sourceMissing(write.targetPath)
            }
            return data
        case "Workflows/Catalog/workflows.json":
            guard let data = try files().workflows else {
                throw MigrationError.sourceMissing(write.targetPath)
            }
            return data
        case "Workflows/Automation/automation.json":
            guard let data = try files().automation else {
                throw MigrationError.sourceMissing(write.targetPath)
            }
            return data
        case "Peers/MouseProfiles/profiles.json":
            guard let data = try files().mouseProfiles else {
                throw MigrationError.sourceMissing(write.targetPath)
            }
            return data
        default:
            throw MigrationError.invalidPath(write.targetPath)
        }
    }

    func currentDigest(_ write: WriteRecord) throws -> String? {
        let data: Data?
        switch write.targetPath {
        case "Settings/preferences.json":
            data = try read(settings, name: "preferences.json", maximum: 128 * 1024)
        case "Workflows/Catalog/workflows.json":
            data = try read(workflows, name: "workflows.json", maximum: 64 * 1024 * 1024)
        case "Workflows/Automation/automation.json":
            data = try read(automation, name: "automation.json", maximum: 4 * 1024 * 1024)
        case "Peers/MouseProfiles/profiles.json":
            data = try read(mouseProfiles, name: "profiles.json", maximum: 1024 * 1024)
        default:
            throw MigrationError.invalidPath(write.targetPath)
        }
        return data.map(MigrationHash.sha256Hex)
    }

    func write(_ write: StoreWrite) throws {
        try self.write(data: write.data, to: write.targetPath)
    }

    func write(data: Data, to targetPath: String) throws {
        guard let (directory, name) = try destination(targetPath) else {
            throw MigrationError.phaseConflict(
                "the target store directory is missing for \(targetPath)"
            )
        }
        try directory.atomicWrite(name, data: data)
        try directory.synchronize()
    }

    func restore(_ write: WriteRecord, data: Data) throws {
        try self.write(data: data, to: write.targetPath)
    }

    func removeIfPresent(_ write: WriteRecord) throws {
        guard let (directory, name) = try destination(write.targetPath) else {
            return
        }
        if try directory.exists(name) {
            try directory.removeFile(name)
            try directory.synchronize()
        }
    }

    func verify(_ writes: [WriteRecord]) throws {
        for write in writes {
            guard try currentDigest(write) == write.afterSHA256 else {
                throw MigrationError.verificationFailed(
                    "target store does not match the activated model: \(write.targetPath)"
                )
            }
        }
    }

    func verifyRestored(_ writes: [WriteRecord]) throws {
        for write in writes {
            if write.existedBefore {
                guard try currentDigest(write) == write.beforeSHA256 else {
                    throw MigrationError.verificationFailed(
                        "restored store does not match the activation backup: \(write.targetPath)"
                    )
                }
            } else if try currentDigest(write) != nil {
                throw MigrationError.verificationFailed(
                    "rollback did not remove the activated store file: \(write.targetPath)"
                )
            }
        }
    }

    private func destination(
        _ targetPath: String
    ) throws -> (TransferDirectory, String)? {
        switch targetPath {
        case "Settings/preferences.json":
            return settings.map { ($0, "preferences.json") }
        case "Workflows/Catalog/workflows.json":
            return workflows.map { ($0, "workflows.json") }
        case "Workflows/Automation/automation.json":
            return automation.map { ($0, "automation.json") }
        case "Peers/MouseProfiles/profiles.json":
            return mouseProfiles.map { ($0, "profiles.json") }
        default:
            throw MigrationError.invalidPath(targetPath)
        }
    }
}

// MARK: - Model planning

private struct CurrentStores {
    let preferences: NativePreferences
    let preferencesData: Data?
    let catalog: WorkflowCatalog?
    let catalogData: Data?
    let automation: WorkflowAutomationDocument
    let automationData: Data?
    let mouseProfiles: [MouseProfile]
    let mouseProfilesData: Data?
}

private struct ActivationBuilder {
    let identity: String
    let options: NativeMigrationReviewActivationOptions
    let stores: CurrentStores

    var changes: [NativeMigrationReviewChange] = []
    var blocked: [NativeMigrationReviewBlocked] = []
    var requiredFlags: Set<String> = []
    var requiresAllowPartial = false
    var writes: [StoreWrite] = []
    var conflicts: [String] = []

    var canApply: Bool {
        conflicts.isEmpty
            && (!requiresAllowPartial || options.allowPartial)
    }

    init(
        identity: String,
        options: NativeMigrationReviewActivationOptions,
        targetStores: TargetStores
    ) throws {
        self.identity = identity
        self.options = options
        let files: (preferences: Data?, workflows: Data?, automation: Data?, mouse: Data?)
        do {
            files = (
                try Self.readStore(targetStores.settings, "preferences.json", 128 * 1024),
                try Self.readStore(targetStores.workflows, "workflows.json", 64 * 1024 * 1024),
                try Self.readStore(targetStores.automation, "automation.json", 4 * 1024 * 1024),
                try Self.readStore(targetStores.mouseProfiles, "profiles.json", 1024 * 1024)
            )
        } catch {
            throw MigrationError.phaseConflict(
                "a target v2 store is unreadable; refusing to import: \(error)"
            )
        }

        let preferences: NativePreferences
        if let data = files.preferences {
            do {
                preferences = try JSONDecoder().decode(
                    NativePreferences.self, from: data
                )
            } catch {
                throw MigrationError.phaseConflict(
                    "Settings/preferences.json is not a valid v2 preferences document"
                )
            }
        } else {
            preferences = NativePreferences()
        }

        let catalog: WorkflowCatalog?
        if let data = files.workflows {
            do {
                let document = try JSONDecoder().decode(
                    WorkflowCatalogDocument.self, from: data
                )
                if !document.localDeviceID.isEmpty,
                   document.localDeviceID.lowercased() != identity {
                    throw MigrationError.phaseConflict(
                        "Workflows/Catalog/workflows.json belongs to a different v2 identity \(document.localDeviceID)"
                    )
                }
                catalog = try WorkflowCatalog(
                    document: document, localDeviceID: identity
                )
            } catch let error as MigrationError {
                throw error
            } catch {
                throw MigrationError.phaseConflict(
                    "Workflows/Catalog/workflows.json is not a valid v2 catalog"
                )
            }
        } else {
            catalog = nil
        }

        let automation: WorkflowAutomationDocument
        if let data = files.automation {
            do {
                automation = try JSONDecoder().decode(
                    WorkflowAutomationDocument.self, from: data
                )
            } catch {
                throw MigrationError.phaseConflict(
                    "Workflows/Automation/automation.json is not a valid v2 document"
                )
            }
        } else {
            automation = WorkflowAutomationDocument()
        }

        let mouseProfiles: [MouseProfile]
        if let data = files.mouse {
            do {
                mouseProfiles = try JSONDecoder().decode(
                    [MouseProfile].self, from: data
                )
                try Self.validateMouse(mouseProfiles)
            } catch {
                throw MigrationError.phaseConflict(
                    "Peers/MouseProfiles/profiles.json is not a valid v2 profile list"
                )
            }
        } else {
            mouseProfiles = []
        }

        self.stores = CurrentStores(
            preferences: preferences,
            preferencesData: files.preferences,
            catalog: catalog,
            catalogData: files.workflows,
            automation: automation,
            automationData: files.automation,
            mouseProfiles: mouseProfiles,
            mouseProfilesData: files.mouse
        )
    }

    private static func readStore(
        _ directory: TransferDirectory?,
        _ name: String,
        _ maximum: Int
    ) throws -> Data? {
        guard let directory else { return nil }
        guard try directory.exists(name) else { return nil }
        return try directory.read(name, maximum: maximum)
    }

    mutating func planPreferences(
        _ reviews: [PreferencesReviewInput],
        models: [PreferencesModelInput]
    ) throws {
        var merged = stores.preferences
        let defaultTransfer = NativePreferences().transferPayloadBytes
        for model in models.sorted(by: { $0.path.rawValue < $1.path.rawValue }) {
            let quota = model.preferences.transferPayloadBytes
            if quota == defaultTransfer || quota == merged.transferPayloadBytes {
                changes.append(.init(
                    section: "preferences",
                    identifier: "transferPayloadBytes",
                    action: "skip",
                    detail: "no carried transfer quota change in \(model.path.rawValue)"
                ))
                continue
            }
            if merged.transferPayloadBytes != defaultTransfer,
               !options.overwritePreferences {
                requiredFlags.insert("--overwrite-preferences")
                conflicts.append(
                    "\(model.path.rawValue): target already stores a different transfer quota"
                )
                changes.append(.init(
                    section: "preferences",
                    identifier: "transferPayloadBytes",
                    action: "conflict",
                    detail: "\(merged.transferPayloadBytes) -> \(quota)",
                    requiredFlag: "--overwrite-preferences"
                ))
                continue
            }
            let previous = merged.transferPayloadBytes
            merged.transferPayloadBytes = quota
            do {
                merged = try merged.validated()
            } catch {
                conflicts.append(
                    "\(model.path.rawValue): transfer quota fails NativePreferences validation"
                )
                changes.append(.init(
                    section: "preferences",
                    identifier: "transferPayloadBytes",
                    action: "conflict",
                    detail: "\(quota) is not a valid v2 transfer quota"
                ))
                continue
            }
            changes.append(.init(
                section: "preferences",
                identifier: "transferPayloadBytes",
                action: "replace",
                detail: "\(previous) -> \(quota)"
            ))
        }
        for review in reviews.sorted(by: { $0.path.rawValue < $1.path.rawValue }) {
            for item in review.blocked {
                blocked.append(NativeMigrationReviewBlocked(
                    reviewPath: review.path,
                    source: item.source,
                    reason: item.reason,
                    severity: item.severity.rawValue
                ))
            }
            let source = review.conversion.preferences
            let hasFields = !source.screenLayouts.isEmpty
                || source.historyRetentionDays != nil
                || !source.historyExcludedBundleIDs.isEmpty
            guard hasFields else {
                changes.append(.init(
                    section: "preferences",
                    identifier: review.path.rawValue,
                    action: "skip",
                    detail: "review has no activatable preference field"
                ))
                continue
            }
            let probe: NativePreferences
            do {
                probe = try review.conversion.activate(
                    over: merged, overwriteExisting: true, allowPartial: true
                )
            } catch {
                conflicts.append(
                    "\(review.path.rawValue): preference model is not activatable"
                )
                changes.append(.init(
                    section: "preferences",
                    identifier: review.path.rawValue,
                    action: "conflict",
                    detail: String(describing: error)
                ))
                continue
            }
            appendPreferenceDiff(from: merged, to: probe, reviewPath: review.path)
            if probe == merged { continue }
            if review.partial, !options.allowPartial {
                requiresAllowPartial = true
                changes.append(.init(
                    section: "preferences",
                    identifier: review.path.rawValue,
                    action: "blocked",
                    detail: "review is partial; pass --allow-partial to import the carried fields",
                    requiredFlag: "--allow-partial"
                ))
                continue
            }
            do {
                merged = try review.conversion.activate(
                    over: merged,
                    overwriteExisting: options.overwritePreferences,
                    allowPartial: options.allowPartial
                )
            } catch {
                conflicts.append(
                    "\(review.path.rawValue): target preferences already contain different values"
                )
                requiredFlags.insert("--overwrite-preferences")
                changes.append(.init(
                    section: "preferences",
                    identifier: review.path.rawValue,
                    action: "conflict",
                    detail: String(describing: error),
                    requiredFlag: "--overwrite-preferences"
                ))
            }
        }
        guard merged != stores.preferences else { return }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
        let data = try encoder.encode(merged)
        guard data.count <= 128 * 1024 else {
            throw MigrationError.invalidArgument("merged preferences exceed 128 KiB")
        }
        writes.append(.make(
            targetPath: "Settings/preferences.json",
            data: data,
            before: stores.preferencesData
        ))
    }

    private mutating func appendPreferenceDiff(
        from before: NativePreferences,
        to after: NativePreferences,
        reviewPath: MigrationRelativePath
    ) {
        guard before != after else {
            changes.append(.init(
                section: "preferences",
                identifier: reviewPath.rawValue,
                action: "skip",
                detail: "already represented in the target preferences"
            ))
            return
        }
        if before.historyRetentionDays != after.historyRetentionDays {
            changes.append(.init(
                section: "preferences",
                identifier: "historyRetentionDays",
                action: before.historyRetentionDays == nil ? "add" : "replace",
                detail: "\(before.historyRetentionDays.map(String.init) ?? "nil") -> "
                    + "\(after.historyRetentionDays.map(String.init) ?? "nil")"
            ))
        }
        if before.historyExcludedBundleIDs != after.historyExcludedBundleIDs {
            changes.append(.init(
                section: "preferences",
                identifier: "historyExcludedBundleIDs",
                action: "replace",
                detail: "\(before.historyExcludedBundleIDs.count) -> "
                    + "\(after.historyExcludedBundleIDs.count) excluded bundle IDs"
            ))
        }
        for peer in Set(before.screenLayouts.keys).union(after.screenLayouts.keys).sorted() {
            let old = before.screenLayouts[peer]
            let new = after.screenLayouts[peer]
            guard old != new else { continue }
            let action = old == nil ? "add" : (new == nil ? "remove" : "replace")
            changes.append(.init(
                section: "preferences",
                identifier: "screenLayouts[\(peer)]",
                action: action,
                detail: "\(old.map(Self.describe) ?? "nil") -> \(new.map(Self.describe) ?? "nil")"
            ))
        }
    }

    private static func describe(_ layout: PeerScreenLayout) -> String {
        "\(layout.localDisplayID)/\(layout.remoteDisplayID)/\(layout.side.rawValue)"
    }

    mutating func planWorkflows(_ review: WorkflowReviewInput?) throws {
        guard let review else { return }
        for item in review.blocked {
            blocked.append(NativeMigrationReviewBlocked(
                reviewPath: review.path,
                source: item.source,
                reason: item.reason,
                severity: item.severity.rawValue
            ))
        }
        let hasWorkflowContent = review.catalog?.records.values.contains(where: {
            $0.definition != nil
        }) == true
        if review.partial, hasWorkflowContent, !options.allowPartial {
            requiresAllowPartial = true
            changes.append(.init(
                section: "workflows",
                identifier: review.path.rawValue,
                action: "blocked",
                detail: "review is partial; pass --allow-partial to import the carried definitions and rules",
                requiredFlag: "--allow-partial"
            ))
        }
        if let reviewDevice = review.localDeviceID,
           reviewDevice.lowercased() != identity {
            conflicts.append(
                "\(review.path.rawValue): review catalog uses a different v2 identity"
            )
            changes.append(.init(
                section: "workflows",
                identifier: review.path.rawValue,
                action: "conflict",
                detail: "review localDeviceID \(reviewDevice) does not match \(identity)"
            ))
        }

        var working = stores.catalog
        if let reviewCatalog = review.catalog {
            if !reviewCatalog.localDeviceID.isEmpty,
               reviewCatalog.localDeviceID.lowercased() != identity {
                conflicts.append(
                    "\(review.path.rawValue): review catalog document uses a different v2 identity"
                )
                changes.append(.init(
                    section: "workflows",
                    identifier: review.path.rawValue,
                    action: "conflict",
                    detail: "catalog document localDeviceID \(reviewCatalog.localDeviceID) does not match \(identity)"
                ))
            }
            for record in reviewCatalog.records.values.sorted(by: { $0.key < $1.key }) {
                guard let definition = record.definition else {
                    changes.append(.init(
                        section: "workflows",
                        identifier: record.key,
                        action: "skip",
                        detail: "v1 tombstone is not applied; existing v2 definitions are never deleted"
                    ))
                    continue
                }
                let incoming = WorkflowDefinition(
                    id: definition.id,
                    name: definition.name,
                    enabled: false,
                    inputType: definition.inputType,
                    steps: definition.steps
                )
                try incoming.validate()
                let identifier = "workflow:\(incoming.id)"
                if working == nil {
                    working = try WorkflowCatalog(localDeviceID: identity)
                }
                guard let existingRecord = working?.record(forWorkflowID: incoming.id) else {
                    try working?.save(incoming)
                    changes.append(.init(
                        section: "workflows",
                        identifier: identifier,
                        action: "add",
                        detail: "add disabled workflow definition"
                    ))
                    continue
                }
                if let existing = existingRecord.definition {
                    let currentlyEnabled = existing.enabled
                    let existingDisabled = WorkflowDefinition(
                        id: existing.id,
                        name: existing.name,
                        enabled: false,
                        inputType: existing.inputType,
                        steps: existing.steps
                    )
                    if existingDisabled == incoming {
                        changes.append(.init(
                            section: "workflows",
                            identifier: identifier,
                            action: "skip",
                            detail: currentlyEnabled
                                ? "definition already exists; its current enabled state is preserved"
                                : "definition already exists"
                        ))
                        continue
                    }
                    guard options.overwriteDefinitions else {
                        requiredFlags.insert("--overwrite-definitions")
                        conflicts.append(
                            "\(identifier): target stores a different definition"
                        )
                        changes.append(.init(
                            section: "workflows",
                            identifier: identifier,
                            action: "conflict",
                            detail: "target stores a different definition",
                            requiredFlag: "--overwrite-definitions"
                        ))
                        continue
                    }
                    try working?.save(incoming)
                    changes.append(.init(
                        section: "workflows",
                        identifier: identifier,
                        action: "replace",
                        detail: "replace with the reviewed definition (disabled)"
                    ))
                } else {
                    guard options.overwriteDefinitions else {
                        requiredFlags.insert("--overwrite-definitions")
                        conflicts.append(
                            "\(identifier): target stores a tombstone for this workflow"
                        )
                        changes.append(.init(
                            section: "workflows",
                            identifier: identifier,
                            action: "conflict",
                            detail: "target stores a tombstone; importing would resurrect it",
                            requiredFlag: "--overwrite-definitions"
                        ))
                        continue
                    }
                    try working?.save(incoming)
                    changes.append(.init(
                        section: "workflows",
                        identifier: identifier,
                        action: "replace",
                        detail: "resurrect the tombstone with the reviewed definition (disabled)"
                    ))
                }
            }
        }

        if let working, working.document != stores.catalog?.document {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            let data = try encoder.encode(working.document)
            guard data.count <= WorkflowLimits.maximumDocumentBytes else {
                throw MigrationError.invalidArgument("merged workflow catalog exceeds 64 MiB")
            }
            writes.append(.make(
                targetPath: "Workflows/Catalog/workflows.json",
                data: data,
                before: stores.catalogData
            ))
        }
    }

    mutating func planAutomation(_ review: WorkflowReviewInput?) throws {
        guard let review else { return }
        if !review.automation.grants.isEmpty {
            conflicts.append(
                "\(review.path.rawValue): review contains remote grants; grants are never imported"
            )
            changes.append(.init(
                section: "automation",
                identifier: review.path.rawValue,
                action: "conflict",
                detail: "review contains remote grants; import them manually after pairing"
            ))
            return
        }
        guard !review.automation.rules.isEmpty || !review.automation.hotKeys.isEmpty else {
            return
        }
        if review.partial, !options.allowPartial {
            if !requiresAllowPartial {
                changes.append(.init(
                    section: "automation",
                    identifier: review.path.rawValue,
                    action: "blocked",
                    detail: "review is partial; pass --allow-partial to import the carried rules",
                    requiredFlag: "--allow-partial"
                ))
            }
            requiresAllowPartial = true
            return
        }

        var working = stores.automation
        var availableWorkflows = Set((stores.catalog?.workflows ?? []).map(\.id))
        if let reviewCatalog = review.catalog {
            for record in reviewCatalog.records.values {
                if let definition = record.definition {
                    availableWorkflows.insert(definition.id)
                }
            }
        }

        for source in review.automation.rules.sorted(by: { $0.id < $1.id }) {
            var incoming = source
            incoming.isEnabled = false
            do {
                try incoming.validate()
            } catch {
                conflicts.append("automation rule \(incoming.id) is invalid")
                changes.append(.init(
                    section: "automation",
                    identifier: "rule:\(incoming.id)",
                    action: "conflict",
                    detail: "reviewed rule failed v2 validation"
                ))
                continue
            }
            guard let workflowID = incoming.actions.first?.workflowID,
                  availableWorkflows.contains(workflowID) else {
                if options.allowPartial {
                    changes.append(.init(
                        section: "automation",
                        identifier: "rule:\(incoming.id)",
                        action: "skip",
                        detail: "referenced workflow is absent; partial import skipped the rule"
                    ))
                    continue
                }
                conflicts.append(
                    "automation rule \(incoming.id) references an absent workflow"
                )
                changes.append(.init(
                    section: "automation",
                    identifier: "rule:\(incoming.id)",
                    action: "conflict",
                    detail: "referenced workflow is absent; import its definition first"
                ))
                continue
            }
            if let index = working.rules.firstIndex(where: { $0.id == incoming.id }) {
                var existingDisabled = working.rules[index]
                let currentlyEnabled = existingDisabled.isEnabled
                existingDisabled.isEnabled = false
                if existingDisabled == incoming {
                    changes.append(.init(
                        section: "automation",
                        identifier: "rule:\(incoming.id)",
                        action: "skip",
                        detail: currentlyEnabled
                            ? "rule already exists; its current enabled state is preserved"
                            : "rule already exists (disabled)"
                    ))
                    continue
                }
                guard options.overwriteAutomation else {
                    requiredFlags.insert("--overwrite-automation")
                    conflicts.append(
                        "automation rule \(incoming.id) differs from the target"
                    )
                    changes.append(.init(
                        section: "automation",
                        identifier: "rule:\(incoming.id)",
                        action: "conflict",
                        detail: "target stores a different rule",
                        requiredFlag: "--overwrite-automation"
                    ))
                    continue
                }
                working.rules[index] = incoming
                changes.append(.init(
                    section: "automation",
                    identifier: "rule:\(incoming.id)",
                    action: "replace",
                    detail: "replace with the reviewed rule (disabled)"
                ))
            } else {
                working.rules.append(incoming)
                changes.append(.init(
                    section: "automation",
                    identifier: "rule:\(incoming.id)",
                    action: "add",
                    detail: "add disabled rule"
                ))
            }
        }

        for source in review.automation.hotKeys.sorted(by: { $0.id < $1.id }) {
            var incoming = source
            incoming.isEnabled = false
            do {
                try incoming.validate()
            } catch {
                conflicts.append("hot-key binding \(incoming.id) is invalid")
                changes.append(.init(
                    section: "automation",
                    identifier: "hotkey:\(incoming.id)",
                    action: "conflict",
                    detail: "reviewed hot-key binding failed v2 validation"
                ))
                continue
            }
            guard working.rules.contains(where: { $0.id == incoming.ruleID }) else {
                if options.allowPartial {
                    changes.append(.init(
                        section: "automation",
                        identifier: "hotkey:\(incoming.id)",
                        action: "skip",
                        detail: "its rule was not imported; partial import skipped the binding"
                    ))
                    continue
                }
                conflicts.append(
                    "hot-key binding \(incoming.id) references an absent rule"
                )
                changes.append(.init(
                    section: "automation",
                    identifier: "hotkey:\(incoming.id)",
                    action: "conflict",
                    detail: "referenced rule is absent"
                ))
                continue
            }
            let combination = "\(incoming.hotKey.keyCode):\(incoming.hotKey.modifiers.rawValue)"
            let incomingKeyCode = incoming.hotKey.keyCode
            let incomingModifiers = incoming.hotKey.modifiers.rawValue
            let colliding = working.hotKeys.first { binding in
                if binding.id == incoming.id { return false }
                return binding.hotKey.keyCode == incomingKeyCode
                    && binding.hotKey.modifiers.rawValue == incomingModifiers
            }
            if colliding != nil {
                if options.allowPartial {
                    changes.append(.init(
                        section: "automation",
                        identifier: "hotkey:\(incoming.id)",
                        action: "skip",
                        detail: "chord \(combination) is already bound; partial import skipped the binding"
                    ))
                    continue
                }
                conflicts.append(
                    "hot-key binding \(incoming.id) collides with existing chord \(combination)"
                )
                changes.append(.init(
                    section: "automation",
                    identifier: "hotkey:\(incoming.id)",
                    action: "conflict",
                    detail: "chord is already bound to an unrelated target rule; it is never overwritten"
                ))
                continue
            }
            if let index = working.hotKeys.firstIndex(where: { $0.id == incoming.id }) {
                var existingDisabled = working.hotKeys[index]
                let currentlyEnabled = existingDisabled.isEnabled
                existingDisabled.isEnabled = false
                if existingDisabled == incoming {
                    changes.append(.init(
                        section: "automation",
                        identifier: "hotkey:\(incoming.id)",
                        action: "skip",
                        detail: currentlyEnabled
                            ? "binding already exists; its current enabled state is preserved"
                            : "binding already exists (disabled)"
                    ))
                    continue
                }
                guard options.overwriteAutomation else {
                    requiredFlags.insert("--overwrite-automation")
                    conflicts.append(
                        "hot-key binding \(incoming.id) differs from the target"
                    )
                    changes.append(.init(
                        section: "automation",
                        identifier: "hotkey:\(incoming.id)",
                        action: "conflict",
                        detail: "target stores a different binding",
                        requiredFlag: "--overwrite-automation"
                    ))
                    continue
                }
                working.hotKeys[index] = incoming
                changes.append(.init(
                    section: "automation",
                    identifier: "hotkey:\(incoming.id)",
                    action: "replace",
                    detail: "replace with the reviewed binding (disabled)"
                ))
            } else {
                working.hotKeys.append(incoming)
                changes.append(.init(
                    section: "automation",
                    identifier: "hotkey:\(incoming.id)",
                    action: "add",
                    detail: "add disabled hot-key binding"
                ))
            }
        }

        do {
            let validated = try WorkflowAutomationDocument(
                rules: working.rules, hotKeys: working.hotKeys, grants: working.grants
            )
            working = validated
        } catch {
            conflicts.append("merged automation document failed v2 validation: \(error)")
            changes.append(.init(
                section: "automation",
                identifier: "automation.json",
                action: "conflict",
                detail: "merged rules, hot keys and existing grants do not form a valid document"
            ))
            return
        }
        guard working != stores.automation else { return }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(working)
        guard data.count <= WorkflowAutomationLimits.maximumDocumentBytes else {
            throw MigrationError.invalidArgument("merged automation exceeds 4 MiB")
        }
        writes.append(.make(
            targetPath: "Workflows/Automation/automation.json",
            data: data,
            before: stores.automationData
        ))
    }

    mutating func planMouse(_ review: MouseReviewInput?) throws {
        guard let review else { return }
        for item in review.blocked {
            blocked.append(NativeMigrationReviewBlocked(
                reviewPath: review.path,
                source: item.source,
                reason: item.reason,
                severity: item.severity.rawValue
            ))
        }
        guard let profile = review.profile else {
            changes.append(.init(
                section: "mouseProfiles",
                identifier: review.path.rawValue,
                action: "skip",
                detail: "review has no mouse profile"
            ))
            return
        }
        try profile.validate()
        var profiles = stores.mouseProfiles
        let identifier = "mouseProfile:\(profile.id.uuidString.lowercased())"
        if let index = profiles.firstIndex(where: { $0.id == profile.id }) {
            if profiles[index] == profile {
                changes.append(.init(
                    section: "mouseProfiles",
                    identifier: identifier,
                    action: "skip",
                    detail: "profile already exists"
                ))
                return
            }
            if review.partial, !options.allowPartial {
                requiresAllowPartial = true
                changes.append(.init(
                    section: "mouseProfiles",
                    identifier: identifier,
                    action: "blocked",
                    detail: "review is partial; pass --allow-partial to import the carried profile",
                    requiredFlag: "--allow-partial"
                ))
                return
            }
            guard options.overwriteMouseProfiles else {
                requiredFlags.insert("--overwrite-mouse-profiles")
                conflicts.append(
                    "mouse profile \(profile.id.uuidString) differs from the target"
                )
                changes.append(.init(
                    section: "mouseProfiles",
                    identifier: identifier,
                    action: "conflict",
                    detail: "target stores a different profile with this id",
                    requiredFlag: "--overwrite-mouse-profiles"
                ))
                return
            }
            guard profiles[index].version < UInt64.max - 1 else {
                conflicts.append(
                    "mouse profile \(profile.id.uuidString) has no remaining version"
                )
                changes.append(.init(
                    section: "mouseProfiles",
                    identifier: identifier,
                    action: "conflict",
                    detail: "target profile version cannot be incremented"
                ))
                return
            }
            let replacement = try MouseProfile(
                id: profile.id,
                version: profiles[index].version + 1,
                name: profile.name,
                global: profile.global,
                applications: profile.applications
            )
            profiles[index] = replacement
            changes.append(.init(
                section: "mouseProfiles",
                identifier: identifier,
                action: "replace",
                detail: "replace content as version \(replacement.version)"
            ))
        } else {
            if review.partial, !options.allowPartial {
                requiresAllowPartial = true
                changes.append(.init(
                    section: "mouseProfiles",
                    identifier: identifier,
                    action: "blocked",
                    detail: "review is partial; pass --allow-partial to import the carried profile",
                    requiredFlag: "--allow-partial"
                ))
                return
            }
            guard profiles.count < MouseProfileExchange.maximumProfiles else {
                conflicts.append("target mouse profile list is at capacity")
                changes.append(.init(
                    section: "mouseProfiles",
                    identifier: identifier,
                    action: "conflict",
                    detail: "target mouse profile list is at capacity"
                ))
                return
            }
            profiles.append(profile)
            changes.append(.init(
                section: "mouseProfiles",
                identifier: identifier,
                action: "add",
                detail: "add profile \"\(profile.name)\" version \(profile.version)"
            ))
        }
        do {
            try Self.validateMouse(profiles)
        } catch {
            conflicts.append("merged mouse profile list failed v2 validation")
            changes.append(.init(
                section: "mouseProfiles",
                identifier: "profiles.json",
                action: "conflict",
                detail: "merged profiles do not form a valid v2 list"
            ))
            return
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
        let data = try encoder.encode(
            profiles.sorted { $0.id.uuidString < $1.id.uuidString }
        )
        guard data.count <= 1024 * 1024 else {
            throw MigrationError.invalidArgument("merged mouse profiles exceed 1 MiB")
        }
        writes.append(.make(
            targetPath: "Peers/MouseProfiles/profiles.json",
            data: data,
            before: stores.mouseProfilesData
        ))
    }

    private static func validateMouse(_ profiles: [MouseProfile]) throws {
        guard profiles.count <= MouseProfileExchange.maximumProfiles,
              Set(profiles.map(\.id)).count == profiles.count else {
            throw MouseProfileError.capacity
        }
        for profile in profiles {
            _ = try MouseProfileWireMessage.sync(profile).encoded()
        }
    }
}
