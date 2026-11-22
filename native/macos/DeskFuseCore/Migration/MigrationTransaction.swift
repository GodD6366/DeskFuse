import Darwin
import Foundation

public struct MigrationResult: Sendable {
    public let transactionID: MigrationTransactionID
    public let backupRoot: URL
    public let targetRoot: URL
    public let publishedOutputs: [MigrationPublishedOutput]
    public let issues: [MigrationConversionIssue]
    public let requiresUserActivation: Bool
}

public struct MigrationRollbackResult: Sendable {
    public let transactionID: MigrationTransactionID
    public let backupRoot: URL
    public let withdrawnOutputs: [MigrationPublishedOutput]
}

public enum MigrationResumeOutcome: Sendable {
    case committed(MigrationResult)
    case rolledBack(MigrationRollbackResult)
}

/// Offline migration transaction.
///
/// Phases are journaled and fsynced in order: planned, prechecked, backup,
/// staging, verification, commit.  A crash leaves the journal as the source of
/// truth; `resume()` continues from the last durable boundary and `rollback()`
/// withdraws only outputs this transaction recorded as published.
public struct MigrationTransaction: Sendable {
    public let paths: MigrationPaths
    public let plan: MigrationPlan
    public let transactionID: MigrationTransactionID
    public let options: MigrationPrecheckOptions

    public init(
        paths: MigrationPaths,
        plan: MigrationPlan,
        transactionID: MigrationTransactionID,
        options: MigrationPrecheckOptions
    ) {
        self.paths = paths
        self.plan = plan
        self.transactionID = transactionID
        self.options = options
    }

    public func run() throws -> MigrationResult {
        let transactionLease = try MigrationTransactionLease(
            transactionRoot: paths.transactionRoot(transactionID), create: true
        )
        defer { transactionLease.close() }
        let quiescenceLease = try acquireQuiescenceLease()
        defer { quiescenceLease?.close() }
        do {
            return try runInternal(allowExistingRecords: false, quiescenceLease: quiescenceLease)
        } catch {
            recordFailure(error)
            throw error
        }
    }

    public func resume() throws -> MigrationResumeOutcome {
        try requireJournalExists()
        let transactionLease = try MigrationTransactionLease(
            transactionRoot: paths.transactionRoot(transactionID), create: false
        )
        defer { transactionLease.close() }
        let quiescenceLease = try acquireQuiescenceLease()
        defer { quiescenceLease?.close() }
        do {
            let journal = try makeJournal()
            let snapshot = try journal.snapshot()
            guard let header = snapshot.header else {
                throw MigrationError.phaseConflict("there is no journal header to resume")
            }
            try validate(header)
            if snapshot.reached(.rollbackStarted) || snapshot.reached(.rollbackCompleted) {
                transactionLease.close()
                quiescenceLease?.close()
                return .rolledBack(try rollback())
            }
            if snapshot.reached(.commitCompleted) {
                let backup = try MigrationBackup().verify(
                    at: paths.backupRoot(transactionID),
                    expected: plan.sourceManifest,
                    transactionID: transactionID
                )
                return .committed(try verifyCommitted(snapshot, backup: backup))
            }
            return .committed(try runInternal(
                allowExistingRecords: true, quiescenceLease: quiescenceLease
            ))
        } catch {
            recordFailure(error)
            throw error
        }
    }

    public func rollback() throws -> MigrationRollbackResult {
        try requireJournalExists()
        let transactionLease = try MigrationTransactionLease(
            transactionRoot: paths.transactionRoot(transactionID), create: false
        )
        defer { transactionLease.close() }
        let quiescenceLease = try acquireQuiescenceLease()
        defer { quiescenceLease?.close() }
        let journal = try makeJournal()
        let header = try journal.readHeader()
        guard let header else {
            throw MigrationError.phaseConflict("there is no journal header to roll back")
        }
        try validate(header)
        var snapshot = try journal.snapshot()
        if snapshot.reached(.rollbackCompleted) {
            for output in latestPublishedOutputs(snapshot) {
                if let (parent, finalName) = try openParentIfPresent(
                    of: output.relativePath, under: paths.resolvedTargetRoot
                ) {
                    defer { parent.close() }
                    guard try !parent.exists(finalName) else {
                        throw MigrationError.verificationFailed(
                            "rollback is complete but an output reappeared: \(output.relativePath.rawValue)"
                        )
                    }
                }
            }
            return rollbackResult(from: snapshot, backupRoot: paths.backupRoot(transactionID))
        }
        if !snapshot.reached(.rollbackStarted) {
            snapshot = try append(
                journal, phase: .rollbackStarted,
                detail: "rollback requested; only outputs proven to match the backup may be withdrawn"
            )
        }

        var withdrawnIDs = Set(
            snapshot.records.filter { $0.phase == .outputWithdrawn }.compactMap { $0.output?.outputID }
        )
        let planOutputs = plan.items.flatMap(\.outputs)
        let planOutputsByID = Dictionary(uniqueKeysWithValues: planOutputs.map { ($0.id, $0) })
        let recorded = latestPublishedOutputs(snapshot)
        var backupManifest: MigrationBackupManifest?
        func verifiedBackup() throws -> MigrationBackupManifest {
            if let backupManifest { return backupManifest }
            let verified = try MigrationBackup().verify(
                at: paths.backupRoot(transactionID),
                expected: plan.sourceManifest,
                transactionID: transactionID
            )
            backupManifest = verified
            return verified
        }
        var pending: [MigrationArtifactID: MigrationPublishedOutput] = [:]
        for record in recorded {
            guard let output = planOutputsByID[record.outputID],
                  record.relativePath == output.relativePath,
                  record.kind == (try plan.outputKind(for: output)) else {
                throw MigrationError.verificationFailed(
                    "journal contains an output outside the supplied plan: \(record.outputID.rawValue)"
                )
            }
            let required = try plan.expectedObject(for: output, backup: try verifiedBackup())
            guard sameDigest(record.digest, required.digest) else {
                throw MigrationError.verificationFailed(
                    "journal output does not match the protected backup: \(record.outputID.rawValue)"
                )
            }
            pending[record.outputID] = record
        }

        // A crash can happen after RENAME_EXCL publishes an output and before
        // its outputPublished record is durable.  Recover only entries whose
        // staged object is gone and whose bytes match the protected backup (or
        // the plan's converted bytes), so a user modification is never removed.
        let unrecorded = planOutputs.filter { pending[$0.id] == nil }
        for output in unrecorded {
            let kind = try plan.outputKind(for: output)
            guard let (parent, finalName) = try openParentIfPresent(
                of: output.relativePath, under: paths.resolvedTargetRoot
            ) else {
                if kind == .directory {
                    try removeQuarantine(
                        outputID: output.id,
                        stagingRoot: paths.stagingDirectory(transactionID)
                    )
                }
                continue
            }
            defer { parent.close() }
            guard try parent.exists(finalName) else {
                if kind == .directory {
                    try removeQuarantine(
                        outputID: output.id,
                        stagingRoot: paths.stagingDirectory(transactionID)
                    )
                }
                continue
            }
            let required = try plan.expectedObject(for: output, backup: try verifiedBackup())
            let actual = try MigrationTree.digest(
                at: parent, name: finalName,
                kind: required.kind.objectKind, privateOnly: true
            )
            guard sameDigest(actual, required.digest) else {
                throw MigrationError.verificationFailed(
                    "refusing to remove an unjournaled output whose bytes changed: \(output.relativePath.rawValue)"
                )
            }
            guard try !stagedObjectExists(
                outputID: output.id, objectName: required.objectName
            ) else {
                throw MigrationError.verificationFailed(
                    "target contains an entry this transaction did not publish: \(output.relativePath.rawValue)"
                )
            }
            let recovered = try MigrationPublishedOutput(
                outputID: output.id,
                relativePath: output.relativePath,
                kind: required.kind,
                digest: actual
            )
            pending[output.id] = recovered
        }

        let published = pending.values.sorted {
            $0.relativePath.rawValue > $1.relativePath.rawValue
        }
        let allowStagedMode = !snapshot.reached(.commitCompleted)
        for output in published where !withdrawnIDs.contains(output.outputID) {
            guard let planOutput = planOutputsByID[output.outputID] else {
                throw MigrationError.verificationFailed(
                    "rollback output is not in the supplied plan: \(output.outputID.rawValue)"
                )
            }
            try withdraw(
                output, targetRoot: paths.resolvedTargetRoot,
                stagingRoot: paths.stagingDirectory(transactionID),
                finalMode: planOutput.finalMode,
                allowStagedMode: allowStagedMode
            )
            snapshot = try append(
                journal, phase: .outputWithdrawn,
                detail: "withdrew \(output.relativePath.rawValue)",
                output: output
            )
            withdrawnIDs.insert(output.outputID)
        }
        snapshot = try append(
            journal, phase: .rollbackCompleted,
            detail: "backup retained at \(paths.backupRoot(transactionID).path)"
        )
        return rollbackResult(from: snapshot, backupRoot: paths.backupRoot(transactionID))
    }

    public func status() throws -> MigrationJournalSnapshot {
        try requireJournalExists()
        let snapshot = try makeJournal().snapshot()
        if let header = snapshot.header {
            try validate(header)
        }
        return snapshot
    }

    // MARK: - Transaction body

    private func runInternal(
        allowExistingRecords: Bool,
        quiescenceLease: MigrationQuiescenceLease?
    ) throws -> MigrationResult {
        try paths.validateSourceManifest(plan.sourceManifest)
        let transactionRoot = try MigrationPrivateDirectory.openOrCreate(
            paths.transactionRoot(transactionID)
        )
        defer { transactionRoot.close() }
        let journalDirectory = try transactionRoot.migrationChild("journal", create: true)
        journalDirectory.close()
        let journal = try makeJournal()
        let expectedHeader = try MigrationJournalHeader(
            transactionID: transactionID,
            planFingerprint: plan.fingerprint,
            sourceManifestDigest: plan.sourceManifest.digest,
            paths: paths
        )

        if let existing = try journal.readHeader() {
            try validate(existing)
        } else {
            let pre = try journal.snapshot()
            guard pre.records.isEmpty else {
                throw MigrationError.journalCorrupt("journal records exist without a header")
            }
            try journal.createHeader(expectedHeader)
        }
        try persistManifest(plan.sourceManifest, in: transactionRoot)

        var snapshot = try journal.snapshot()
        guard snapshot.header != nil else {
            throw MigrationError.journalCorrupt("journal header could not be read")
        }
        if snapshot.reached(.rollbackStarted) || snapshot.reached(.rollbackCompleted) {
            throw MigrationError.phaseConflict("the transaction has been rolled back")
        }
        if snapshot.reached(.commitCompleted) {
            let backupManifest = try MigrationBackup().verify(
                at: paths.backupRoot(transactionID),
                expected: plan.sourceManifest,
                transactionID: transactionID
            )
            return try verifyCommitted(snapshot, backup: backupManifest)
        }
        if !snapshot.records.isEmpty, snapshot.lastPhase != .failed, !allowExistingRecords {
            throw MigrationError.phaseConflict("transaction already started; use resume()")
        }
        if snapshot.records.isEmpty {
            snapshot = try append(
                journal, phase: .planned,
                detail: "plan \(plan.fingerprint) covers \(plan.sourceManifest.entries.count) artifacts"
            )
        }
        return try advance(
            snapshot: snapshot, journal: journal, transactionRoot: transactionRoot,
            quiescenceLease: quiescenceLease
        )
    }

    private func advance(
        snapshot initial: MigrationJournalSnapshot,
        journal: MigrationJournal,
        transactionRoot: TransferDirectory,
        quiescenceLease: MigrationQuiescenceLease?
    ) throws -> MigrationResult {
        var snapshot = initial
        let allowExistingTargetOutputs = snapshot.reached(.commitStarted)
        let checkWorkspaceSpace = !snapshot.reached(.backupVerified)
        let checkStagingSpace = !snapshot.reached(.stagedVerified)

        let report = try MigrationPrecheck().run(
            paths: paths,
            plan: plan,
            options: options,
            allowExistingTargetOutputs: allowExistingTargetOutputs,
            checkWorkspaceSpace: checkWorkspaceSpace,
            checkStagingSpace: checkStagingSpace,
            quiescenceLease: quiescenceLease
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let reportData = try encoder.encode(report)
        try transactionRoot.atomicWrite("precheck.json", data: reportData)
        snapshot = try append(
            journal, phase: .prechecked,
            detail: "precheck \(MigrationHash.sha256Hex(reportData)); source \(report.sourceByteCount) bytes, output \(report.outputByteCount) bytes"
        )

        let backup = MigrationBackup()
        let backupRoot = paths.backupRoot(transactionID)
        var backupManifest: MigrationBackupManifest?
        if !snapshot.reached(.backupVerified) {
            if snapshot.reached(.backupCompleted) {
                backupManifest = try backup.verify(
                    at: backupRoot, expected: plan.sourceManifest, transactionID: transactionID
                )
                snapshot = try append(journal, phase: .backupVerified, detail: "existing backup verified")
            } else {
                if try MigrationFS.lstat(backupRoot) != nil {
                    try backup.remove(at: backupRoot)
                }
                snapshot = try append(journal, phase: .backupStarted, detail: "creating protected backup")
                _ = try backup.create(
                    sourceManifest: plan.sourceManifest,
                    sourceRoot: paths.sourceRoot,
                    resolvedSourceRoot: paths.resolvedSourceRoot,
                    root: backupRoot,
                    transactionID: transactionID
                )
                snapshot = try append(journal, phase: .backupCompleted, detail: "backup written")
                backupManifest = try backup.verify(
                    at: backupRoot, expected: plan.sourceManifest, transactionID: transactionID
                )
                snapshot = try append(journal, phase: .backupVerified, detail: "backup digests verified")
            }
        }

        // Staging must be checked against the protected backup, not just
        // against the digest it wrote into its own manifest.
        if backupManifest == nil {
            backupManifest = try backup.verify(
                at: backupRoot, expected: plan.sourceManifest, transactionID: transactionID
            )
        }
        guard let verifiedBackup = backupManifest else {
            throw MigrationError.verificationFailed("the protected backup was not verified")
        }

        let staging = MigrationStaging()
        let stagingRoot = paths.stagingDirectory(transactionID)
        if !snapshot.reached(.stagedVerified) {
            if snapshot.reached(.stagingCompleted) {
                try staging.verify(
                    at: stagingRoot, expected: plan, backup: verifiedBackup,
                    transactionID: transactionID
                )
                snapshot = try append(journal, phase: .stagedVerified, detail: "existing staging verified")
            } else {
                if try MigrationFS.lstat(stagingRoot) != nil {
                    try staging.remove(at: stagingRoot)
                }
                snapshot = try append(journal, phase: .stagingStarted, detail: "creating staged outputs")
                _ = try staging.create(
                    plan: plan,
                    backup: verifiedBackup,
                    backupRoot: backupRoot,
                    root: stagingRoot,
                    transactionID: transactionID
                )
                snapshot = try append(journal, phase: .stagingCompleted, detail: "staged outputs written")
                try staging.verify(
                    at: stagingRoot, expected: plan, backup: verifiedBackup,
                    transactionID: transactionID
                )
                snapshot = try append(journal, phase: .stagedVerified, detail: "staged digests verified")
            }
        }

        if !snapshot.reached(.commitCompleted) {
            // The backup must still exist and match before any output becomes
            // visible.  On a resumed commit this is the only guarantee that a
            // rollback source is intact.
            let finalBackup = try backup.verify(
                at: backupRoot, expected: plan.sourceManifest, transactionID: transactionID
            )
            backupManifest = finalBackup
            if !snapshot.reached(.commitStarted) {
                snapshot = try append(journal, phase: .commitStarted, detail: "publishing with exclusive rename")
            }
            snapshot = try publishOutputs(
                snapshot: snapshot, journal: journal, backup: finalBackup
            )
            snapshot = try append(journal, phase: .commitCompleted, detail: "all outputs published")
        }
        guard let finalBackup = backupManifest else {
            throw MigrationError.verificationFailed("the protected backup was not verified")
        }
        return try verifyCommitted(snapshot, backup: finalBackup)
    }

    private func publishOutputs(
        snapshot: MigrationJournalSnapshot,
        journal: MigrationJournal,
        backup: MigrationBackupManifest
    ) throws -> MigrationJournalSnapshot {
        let stagedManifest = try MigrationStaging().readManifest(
            at: paths.stagingDirectory(transactionID)
        )
        guard stagedManifest.transactionID == transactionID else {
            throw MigrationError.verificationFailed("staged manifest belongs to another transaction")
        }
        let stagedByID = Dictionary(uniqueKeysWithValues: stagedManifest.outputs.map { ($0.outputID, $0) })
        let outputs = plan.items.flatMap(\.outputs).sorted { $0.relativePath.rawValue < $1.relativePath.rawValue }
        guard outputs.count == stagedManifest.outputs.count else {
            throw MigrationError.verificationFailed("staged output count does not match the plan")
        }
        if outputs.isEmpty { return snapshot }

        let target = try MigrationPrivateDirectory.openOrCreate(paths.resolvedTargetRoot)
        defer { target.close() }
        let stagingRoot = try MigrationPrivateDirectory.openExisting(
            paths.stagingDirectory(transactionID)
        )
        defer { stagingRoot.close() }
        let objects = try stagingRoot.child("objects")
        defer { objects.close() }

        var current = snapshot
        for output in outputs {
            guard let staged = stagedByID[output.id] else {
                throw MigrationError.verificationFailed("missing staged output \(output.id.rawValue)")
            }
            let required = try plan.expectedObject(for: output, backup: backup)
            guard staged.relativePath == output.relativePath,
                  staged.kind == required.kind,
                  staged.objectName == required.objectName,
                  staged.finalMode == output.finalMode,
                  sameDigest(staged.digest, required.digest) else {
                throw MigrationError.verificationFailed(
                    "staged manifest does not match the plan and protected backup for \(output.id.rawValue)"
                )
            }
            if let published = current.publishedOutputs.last(where: { $0.outputID == output.id }) {
                try verify(
                    target: published, root: paths.resolvedTargetRoot,
                    finalMode: output.finalMode
                )
                continue
            }
            let (parent, finalName) = try openParent(
                of: output.relativePath, under: paths.resolvedTargetRoot, create: true
            )
            defer { parent.close() }

            if try parent.exists(finalName) {
                guard try !stagedObjectExists(
                    outputID: output.id, objectName: staged.objectName
                ) else {
                    // RENAME_EXCL removes the staging name atomically.  If the
                    // staged object is still present, this target predates our
                    // publish and must not be claimed or overwritten.
                    throw MigrationError.outputExists(
                        paths.resolvedTargetRoot.appendingPathComponent(output.relativePath.rawValue).path
                    )
                }
                try validateMode(
                    parent: parent, name: finalName, kind: required.kind,
                    finalMode: output.finalMode, allowStagedMode: true
                )
                let actual = try MigrationTree.digest(
                    at: parent, name: finalName,
                    kind: required.kind.objectKind, privateOnly: true
                )
                guard sameDigest(actual, required.digest) else {
                    throw MigrationError.outputExists(
                        paths.resolvedTargetRoot.appendingPathComponent(output.relativePath.rawValue).path
                    )
                }
                try applyFinalMode(
                    parent: parent, name: finalName,
                    kind: required.kind, finalMode: output.finalMode
                )
                let recovered = try MigrationPublishedOutput(
                    outputID: output.id,
                    relativePath: output.relativePath,
                    kind: required.kind,
                    digest: actual
                )
                current = try append(
                    journal, phase: .outputPublished,
                    detail: "recovered an already-published output",
                    output: recovered
                )
                continue
            }

            let objectDirectory = try objects.child(output.id.rawValue)
            defer { objectDirectory.close() }
            let stagedActual = try MigrationTree.digest(
                at: objectDirectory, name: staged.objectName,
                kind: required.kind.objectKind, privateOnly: true
            )
            guard sameDigest(stagedActual, required.digest) else {
                throw MigrationError.verificationFailed(
                    "staged object does not match the protected backup before publish: \(output.relativePath.rawValue)"
                )
            }

            guard try !parent.exists(finalName) else {
                throw MigrationError.outputExists(
                    paths.resolvedTargetRoot.appendingPathComponent(output.relativePath.rawValue).path
                )
            }
            try objectDirectory.moveExclusive(staged.objectName, to: parent, name: finalName)
            try parent.synchronize()
            try objectDirectory.synchronize()
            try applyFinalMode(
                parent: parent, name: finalName,
                kind: required.kind, finalMode: output.finalMode
            )
            let actual = try MigrationTree.digest(
                at: parent, name: finalName,
                kind: required.kind.objectKind, privateOnly: true
            )
            guard sameDigest(actual, required.digest) else {
                throw MigrationError.verificationFailed(
                    "published digest mismatch for \(output.relativePath.rawValue)"
                )
            }
            let published = try MigrationPublishedOutput(
                outputID: output.id,
                relativePath: output.relativePath,
                kind: required.kind,
                digest: actual
            )
            current = try append(
                journal, phase: .outputPublished,
                detail: "published \(output.relativePath.rawValue)",
                output: published
            )
        }
        return current
    }

    private func verifyCommitted(
        _ snapshot: MigrationJournalSnapshot,
        backup: MigrationBackupManifest
    ) throws -> MigrationResult {
        let outputs = plan.items.flatMap(\.outputs)
        var published: [MigrationPublishedOutput] = []
        for output in outputs {
            guard let record = snapshot.publishedOutputs.last(where: { $0.outputID == output.id }) else {
                throw MigrationError.verificationFailed("no published record for \(output.id.rawValue)")
            }
            let required = try plan.expectedObject(for: output, backup: backup)
            guard record.relativePath == output.relativePath,
                  record.kind == required.kind else {
                throw MigrationError.verificationFailed(
                    "journal record path or kind does not match the supplied plan for \(output.id.rawValue)"
                )
            }
            guard sameDigest(record.digest, required.digest) else {
                throw MigrationError.verificationFailed(
                    "journal record does not match the plan and protected backup for \(output.id.rawValue)"
                )
            }
            try verify(
                target: record, root: paths.resolvedTargetRoot,
                finalMode: output.finalMode
            )
            published.append(record)
        }
        let publishedIDs = Set(snapshot.publishedOutputs.map(\.outputID))
        guard publishedIDs == Set(outputs.map(\.id)) else {
            throw MigrationError.verificationFailed("journal contains outputs outside the plan")
        }
        return MigrationResult(
            transactionID: transactionID,
            backupRoot: paths.backupRoot(transactionID),
            targetRoot: paths.resolvedTargetRoot,
            publishedOutputs: published,
            issues: plan.issues,
            requiresUserActivation: plan.requiresUserActivation
        )
    }

    private func withdraw(
        _ output: MigrationPublishedOutput,
        targetRoot: URL,
        stagingRoot: URL,
        finalMode: UInt16,
        allowStagedMode: Bool
    ) throws {
        guard let (parent, finalName) = try openParentIfPresent(
            of: output.relativePath, under: targetRoot
        ) else {
            if output.kind == .directory {
                try removeQuarantine(outputID: output.outputID, stagingRoot: stagingRoot)
            }
            return
        }
        defer { parent.close() }
        guard try parent.exists(finalName) else {
            if output.kind == .directory {
                try removeQuarantine(outputID: output.outputID, stagingRoot: stagingRoot)
            }
            return
        }
        try validateMode(
            parent: parent, name: finalName, kind: output.kind,
            finalMode: finalMode, allowStagedMode: allowStagedMode
        )
        let actual = try MigrationTree.digest(
            at: parent, name: finalName,
            kind: output.kind.objectKind, privateOnly: true
        )
        guard sameDigest(actual, output.digest) else {
            throw MigrationError.verificationFailed(
                "refusing to remove a changed output: \(output.relativePath.rawValue)"
            )
        }
        switch output.kind {
        case .directory:
            let staging = try MigrationPrivateDirectory.openOrCreate(stagingRoot)
            defer { staging.close() }
            let quarantine = quarantineName(output.outputID)
            if try staging.exists(quarantine) {
                var stale = 200_001
                try staging.removeTree(quarantine, remaining: &stale)
            }
            // Rename first: an interrupted recursive delete can never leave a
            // partially removed directory at the published path.
            try parent.moveExclusive(finalName, to: staging, name: quarantine)
            try parent.synchronize()
            try staging.synchronize()
            var remaining = 200_001
            try staging.removeTree(quarantine, remaining: &remaining)
            try staging.synchronize()
        case .file, .sqliteDatabase:
            try parent.removeFile(finalName)
        }
        try parent.synchronize()
    }

    private func removeQuarantine(
        outputID: MigrationArtifactID,
        stagingRoot: URL
    ) throws {
        guard let info = try MigrationFS.lstat(stagingRoot) else { return }
        guard info.st_mode & S_IFMT != S_IFLNK else {
            throw MigrationError.symlinkRejected(stagingRoot.path)
        }
        guard info.st_mode & S_IFMT == S_IFDIR else {
            throw MigrationError.invalidPath("staging root is not a directory: \(stagingRoot.path)")
        }
        let staging = try MigrationPrivateDirectory.openExisting(stagingRoot)
        defer { staging.close() }
        let quarantine = quarantineName(outputID)
        guard try staging.exists(quarantine) else { return }
        var remaining = 200_001
        try staging.removeTree(quarantine, remaining: &remaining)
        try staging.synchronize()
    }

    private func quarantineName(_ outputID: MigrationArtifactID) -> String {
        "withdrawn-\(outputID.rawValue)"
    }

    private func rollbackResult(
        from snapshot: MigrationJournalSnapshot, backupRoot: URL
    ) -> MigrationRollbackResult {
        var seen = Set<MigrationArtifactID>()
        let planOutputIDs = Set(plan.items.flatMap(\.outputs).map(\.id))
        let withdrawn = snapshot.records
            .filter { $0.phase == .outputWithdrawn }
            .compactMap(\.output)
            .filter { planOutputIDs.contains($0.outputID) }
            .filter { seen.insert($0.outputID).inserted }
        return MigrationRollbackResult(
            transactionID: transactionID, backupRoot: backupRoot, withdrawnOutputs: withdrawn
        )
    }

    private func latestPublishedOutputs(
        _ snapshot: MigrationJournalSnapshot
    ) -> [MigrationPublishedOutput] {
        var latest: [MigrationArtifactID: MigrationPublishedOutput] = [:]
        for record in snapshot.publishedOutputs {
            latest[record.outputID] = record
        }
        return Array(latest.values)
    }

    private func verify(
        target: MigrationPublishedOutput,
        root: URL,
        finalMode: UInt16
    ) throws {
        guard let (parent, finalName) = try openParentIfPresent(
            of: target.relativePath, under: root
        ) else {
            throw MigrationError.verificationFailed(
                "published output is missing: \(target.relativePath.rawValue)"
            )
        }
        defer { parent.close() }
        guard try parent.exists(finalName) else {
            throw MigrationError.verificationFailed(
                "published output is missing: \(target.relativePath.rawValue)"
            )
        }
        try validateMode(
            parent: parent, name: finalName, kind: target.kind,
            finalMode: finalMode, allowStagedMode: false
        )
        let actual = try MigrationTree.digest(
            at: parent, name: finalName,
            kind: target.kind.objectKind, privateOnly: true
        )
        guard sameDigest(actual, target.digest) else {
            throw MigrationError.verificationFailed(
                "published output does not match its journal record: \(target.relativePath.rawValue)"
            )
        }
    }

    private func validateMode(
        parent: TransferDirectory,
        name: String,
        kind: MigrationArtifactKind,
        finalMode: UInt16,
        allowStagedMode: Bool
    ) throws {
        var info = stat()
        guard fstatat(parent.descriptor, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
            throw MigrationError.io(operation: "fstatat published output", code: errno)
        }
        guard info.st_uid == getuid() else {
            throw MigrationError.unsafePermissions("published output is not owned by the current user")
        }
        let actualMode = info.st_mode & 0o777
        switch kind {
        case .directory:
            guard info.st_mode & S_IFMT == S_IFDIR,
                  actualMode == mode_t(finalMode) else {
                throw MigrationError.verificationFailed(
                    "published directory mode does not match the plan: \(name)"
                )
            }
        case .file, .sqliteDatabase:
            guard info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1 else {
                throw MigrationError.verificationFailed(
                    "published file type does not match the plan: \(name)"
                )
            }
            let expected = mode_t(finalMode)
            let valid = actualMode == expected || (allowStagedMode && actualMode == 0o400)
            guard valid else {
                throw MigrationError.verificationFailed(
                    "published file mode does not match the plan: \(name)"
                )
            }
        }
    }

    private func applyFinalMode(
        parent: TransferDirectory,
        name: String,
        kind: MigrationArtifactKind,
        finalMode: UInt16
    ) throws {
        switch kind {
        case .file, .sqliteDatabase:
            let handle = try parent.openFile(name)
            if fchmod(handle.fileDescriptor, mode_t(finalMode)) != 0 {
                try? handle.close()
                throw MigrationError.io(operation: "fchmod published file", code: errno)
            }
            if fsync(handle.fileDescriptor) != 0 {
                try? handle.close()
                throw MigrationError.io(operation: "fsync published file", code: errno)
            }
            try handle.close()
        case .directory:
            let directory = try parent.migrationChild(name, create: false)
            defer { directory.close() }
            if fchmod(directory.descriptor, mode_t(finalMode)) != 0 {
                throw MigrationError.io(operation: "fchmod published directory", code: errno)
            }
            if fsync(directory.descriptor) != 0 {
                throw MigrationError.io(operation: "fsync published directory", code: errno)
            }
        }
        try parent.synchronize()
    }

    private func openParent(
        of path: MigrationRelativePath, under rootURL: URL, create: Bool
    ) throws -> (TransferDirectory, String) {
        let components = path.components
        guard let finalName = components.last else {
            throw MigrationError.invalidPath(path.rawValue)
        }
        var current = try MigrationPrivateDirectory.openExisting(rootURL)
        for component in components.dropLast() {
            current = try current.migrationChild(component, create: create)
        }
        return (current, finalName)
    }

    private func openParentIfPresent(
        of path: MigrationRelativePath, under rootURL: URL
    ) throws -> (TransferDirectory, String)? {
        guard let info = try MigrationFS.lstat(rootURL) else { return nil }
        guard info.st_mode & S_IFMT != S_IFLNK else {
            throw MigrationError.symlinkRejected(rootURL.path)
        }
        guard info.st_mode & S_IFMT == S_IFDIR else {
            throw MigrationError.invalidPath("not a directory: \(rootURL.path)")
        }
        let components = path.components
        guard let finalName = components.last else {
            throw MigrationError.invalidPath(path.rawValue)
        }
        var current = try MigrationPrivateDirectory.openExisting(rootURL)
        for component in components.dropLast() {
            guard try current.exists(component) else {
                current.close()
                return nil
            }
            let next: TransferDirectory
            do {
                next = try current.migrationChild(component, create: false)
            } catch {
                current.close()
                throw error
            }
            current.close()
            current = next
        }
        return (current, finalName)
    }

    private func sameDigest(_ left: MigrationDigest, _ right: MigrationDigest) -> Bool {
        left.sha256 == right.sha256
            && left.byteCount == right.byteCount
            && left.fileCount == right.fileCount
            && left.directoryCount == right.directoryCount
    }

    private func stagedObjectExists(
        outputID: MigrationArtifactID,
        objectName: String
    ) throws -> Bool {
        let rootURL = paths.stagingDirectory(transactionID)
        guard let info = try MigrationFS.lstat(rootURL) else { return false }
        guard info.st_mode & S_IFMT != S_IFLNK else {
            throw MigrationError.symlinkRejected(rootURL.path)
        }
        guard info.st_mode & S_IFMT == S_IFDIR else {
            throw MigrationError.invalidPath("staging root is not a directory: \(rootURL.path)")
        }
        let root = try MigrationPrivateDirectory.openExisting(rootURL)
        defer { root.close() }
        guard try root.exists("objects") else { return false }
        let objects = try root.migrationChild("objects", create: false)
        defer { objects.close() }
        guard try objects.exists(outputID.rawValue) else { return false }
        let object = try objects.migrationChild(outputID.rawValue, create: false)
        defer { object.close() }
        return try object.exists(objectName)
    }

    private func acquireQuiescenceLease() throws -> MigrationQuiescenceLease? {
        guard let url = options.quiescenceLockURL else { return nil }
        return try MigrationQuiescenceLease(url: url)
    }

    private func makeJournal() throws -> MigrationJournal {
        try MigrationJournal(
            directoryURL: paths.journalDirectory(transactionID),
            transactionID: transactionID
        )
    }

    private func requireJournalExists() throws {
        guard let info = try MigrationFS.lstat(paths.journalDirectory(transactionID)),
              info.st_mode & S_IFMT == S_IFDIR else {
            throw MigrationError.phaseConflict("there is no migration transaction \(transactionID.rawValue)")
        }
    }

    private func persistManifest(
        _ manifest: MigrationSourceManifest, in transactionRoot: TransferDirectory
    ) throws {
        let data = try manifest.canonicalJSON()
        if try transactionRoot.exists("manifest.json") {
            let existing = try transactionRoot.read("manifest.json", maximum: 16 * 1024 * 1024)
            guard MigrationHash.sha256Hex(existing) == MigrationHash.sha256Hex(data) else {
                throw MigrationError.phaseConflict(
                    "the persisted source manifest does not match this plan"
                )
            }
            return
        }
        try transactionRoot.atomicWrite("manifest.json", data: data)
        try transactionRoot.synchronize()
    }

    private func validate(_ header: MigrationJournalHeader) throws {
        guard header.planFingerprint == plan.fingerprint,
              header.sourceManifestDigest == plan.sourceManifest.digest,
              header.toolVersion == MigrationJournalHeader.toolVersion,
              header.sourceRoot == paths.resolvedSourceRoot,
              header.workspaceRoot == paths.resolvedWorkspaceRoot,
              header.stagingRoot == paths.resolvedStagingRoot,
              header.targetRoot == paths.resolvedTargetRoot else {
            throw MigrationError.phaseConflict("journal header does not match the supplied plan and paths")
        }
    }

    @discardableResult
    private func append(
        _ journal: MigrationJournal,
        phase: MigrationPhase,
        detail: String,
        output: MigrationPublishedOutput? = nil
    ) throws -> MigrationJournalSnapshot {
        _ = try journal.append(
            phase: phase,
            detail: detail,
            artifactIDs: [],
            output: output
        )
        return try journal.snapshot()
    }

    private func recordFailure(_ error: any Error) {
        if case MigrationError.phaseConflict = error { return }
        guard let journal = try? makeJournal(),
              let snapshot = try? journal.snapshot(),
              let header = snapshot.header,
              (try? validate(header)) != nil,
              !snapshot.reached(.commitCompleted),
              !snapshot.reached(.rollbackCompleted) else { return }
        _ = try? journal.append(
            phase: .failed,
            detail: "migration failed",
            artifactIDs: [],
            error: String(describing: error)
        )
    }
}
