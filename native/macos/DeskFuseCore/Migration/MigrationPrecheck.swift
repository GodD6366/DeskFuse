import Darwin
import Foundation

public struct MigrationPrecheckOptions: Sendable {
    /// The caller must attest that no v1 process is writing the sources.  This
    /// tool cannot prove quiescence by itself.
    public var sourceIsQuiescent: Bool
    /// Optional v1 instance-lock file.  When supplied, an exclusive non-blocking
    /// flock is acquired before precheck and held until the transaction ends.
    /// The path is explicit; nothing is discovered.
    public var quiescenceLockURL: URL?
    public var freeSpaceReserveBytes: UInt64
    public var maximumEntries: Int
    public var maximumDepth: Int

    public init(
        sourceIsQuiescent: Bool,
        quiescenceLockURL: URL? = nil,
        freeSpaceReserveBytes: UInt64 = 64 * 1024 * 1024,
        maximumEntries: Int = 200_000,
        maximumDepth: Int = 64
    ) {
        self.sourceIsQuiescent = sourceIsQuiescent
        self.quiescenceLockURL = quiescenceLockURL
        self.freeSpaceReserveBytes = freeSpaceReserveBytes
        self.maximumEntries = maximumEntries
        self.maximumDepth = maximumDepth
    }

    var treeLimits: MigrationTree.Limits {
        MigrationTree.Limits(
            maximumEntries: maximumEntries, maximumDepth: maximumDepth
        )
    }
}

public struct MigrationPrecheckItem: Codable, Sendable {
    public let artifactID: MigrationArtifactID
    public let kind: MigrationArtifactKind
    public let byteCount: UInt64
    public let fileCount: UInt64
    public let directoryCount: UInt64
    public let pinnedDigestVerified: Bool
}

public struct MigrationPrecheckReport: Codable, Sendable {
    public static let currentSchema = 1
    public let schema: Int
    public let sourceRoot: URL
    public let targetRoot: URL
    public let workspaceRoot: URL
    public let stagingRoot: URL
    public let items: [MigrationPrecheckItem]
    public let sourceByteCount: UInt64
    public let outputByteCount: UInt64
    public let workspaceRequiredBytes: UInt64
    public let stagingRequiredBytes: UInt64
    public let workspaceAvailableBytes: UInt64
    public let stagingAvailableBytes: UInt64
    public let freeSpaceReserveBytes: UInt64
    public let sourceIsQuiescent: Bool
    public let quiescenceLockChecked: Bool
}

/// Offline preflight: metadata, pinned hashes, target emptiness and disk space.
/// It never creates the target, never writes to the source and never inspects a
/// default user directory.
public struct MigrationPrecheck: Sendable {
    public init() {}

    public func run(
        paths: MigrationPaths,
        plan: MigrationPlan,
        options: MigrationPrecheckOptions,
        allowExistingTargetOutputs: Bool = false,
        checkWorkspaceSpace: Bool = true,
        checkStagingSpace: Bool = true,
        quiescenceLease: MigrationQuiescenceLease? = nil
    ) throws -> MigrationPrecheckReport {
        guard options.sourceIsQuiescent else {
            throw MigrationError.sourceNotQuiescent("the caller did not attest that v1 is stopped")
        }

        var canonicalPaths = Set<String>()
        var items: [MigrationPrecheckItem] = []
        var sourceBytes: UInt64 = 0
        var sourceBytesByID: [MigrationArtifactID: UInt64] = [:]

        for entry in plan.sourceManifest.entries {
            let canonical = try paths.canonicalSourceEntry(entry)
            guard canonicalPaths.insert(canonical.path.lowercased()).inserted else {
                throw MigrationError.invalidArgument("duplicate canonical source \(canonical.path)")
            }

            guard let info = try MigrationFS.lstat(canonical) else {
                throw MigrationError.sourceMissing(canonical.path)
            }
            guard info.st_mode & S_IFMT != S_IFLNK else {
                throw MigrationError.symlinkRejected(canonical.path)
            }
            let objectKind = entry.kind.objectKind
            if objectKind == .directory {
                try MigrationFS.requireDirectory(info, path: canonical.path, privateOnly: false)
            } else {
                try MigrationFS.requireRegularFile(info, path: canonical.path, privateOnly: false)
            }

            let summary = try MigrationTree.inspect(
                url: canonical, kind: objectKind, limits: options.treeLimits
            )
            if let expected = entry.expectedByteCount, expected != summary.byteCount {
                throw MigrationError.sizeMismatch(
                    "\(canonical.path) expected \(expected) bytes, found \(summary.byteCount)"
                )
            }
            var pinnedVerified = false
            if let expected = entry.expectedSHA256 {
                let digest = try MigrationTree.digest(
                    url: canonical, kind: objectKind, privateOnly: false, limits: options.treeLimits
                )
                guard digest.sha256.caseInsensitiveCompare(expected) == .orderedSame else {
                    throw MigrationError.hashMismatch(canonical.path)
                }
                pinnedVerified = true
            }
            if entry.kind == .sqliteDatabase {
                try requireSQLiteConsistency(entry: entry, plan: plan)
            }
            let (nextSourceBytes, sourceOverflow) = sourceBytes.addingReportingOverflow(summary.byteCount)
            guard !sourceOverflow else {
                throw MigrationError.insufficientSpace(required: UInt64.max, available: 0)
            }
            sourceBytes = nextSourceBytes
            sourceBytesByID[entry.id] = summary.byteCount
            items.append(MigrationPrecheckItem(
                artifactID: entry.id,
                kind: entry.kind,
                byteCount: summary.byteCount,
                fileCount: summary.fileCount,
                directoryCount: summary.directoryCount,
                pinnedDigestVerified: pinnedVerified
            ))
        }

        if !allowExistingTargetOutputs {
            try requireEmptyTarget(paths.resolvedTargetRoot)
            for item in plan.items {
                for output in item.outputs {
                    try requireAbsentOutput(output.relativePath, targetRoot: paths.resolvedTargetRoot)
                }
            }
        } else {
            try requireTargetContainsOnlyOutputs(paths.resolvedTargetRoot, plan: plan)
        }

        let quiescenceChecked = try checkQuiescenceLock(
            options.quiescenceLockURL, lease: quiescenceLease
        )
        var outputBytes: UInt64 = 0
        for item in plan.items {
            for output in item.outputs {
                switch output.content {
                case .convertedData(let data):
                    let (next, overflow) = outputBytes.addingReportingOverflow(UInt64(data.count))
                    guard !overflow else {
                        throw MigrationError.insufficientSpace(required: UInt64.max, available: 0)
                    }
                    outputBytes = next
                case .convertedFile(let file):
                    try file.verify()
                    let (next, overflow) = outputBytes.addingReportingOverflow(file.byteCount)
                    guard !overflow else {
                        throw MigrationError.insufficientSpace(required: UInt64.max, available: 0)
                    }
                    outputBytes = next
                case .sourceObject(let id):
                    guard let bytes = sourceBytesByID[id] else {
                        throw MigrationError.invalidArgument("output references unknown artifact \(id.rawValue)")
                    }
                    let (next, overflow) = outputBytes.addingReportingOverflow(bytes)
                    guard !overflow else {
                        throw MigrationError.insufficientSpace(required: UInt64.max, available: 0)
                    }
                    outputBytes = next
                }
            }
        }

        let flatOverhead: UInt64 = 8 * 1024 * 1024
        let (workspaceRequired, workspaceRequiredOverflow) =
            sourceBytes.addingReportingOverflow(flatOverhead)
        let (stagingRequired, stagingRequiredOverflow) =
            outputBytes.addingReportingOverflow(flatOverhead)
        guard !workspaceRequiredOverflow, !stagingRequiredOverflow else {
            throw MigrationError.insufficientSpace(required: UInt64.max, available: 0)
        }
        let workspaceAvailable = try MigrationFS.availableBytes(at: paths.resolvedWorkspaceRoot)
        let stagingAvailable = try MigrationFS.availableBytes(at: paths.resolvedStagingRoot)
        let workspaceDevice = try MigrationFS.deviceID(at: paths.resolvedWorkspaceRoot)
        let stagingDevice = try MigrationFS.deviceID(at: paths.resolvedStagingRoot)
        let reserve = options.freeSpaceReserveBytes

        if workspaceDevice == stagingDevice {
            let workspacePortion = checkWorkspaceSpace ? workspaceRequired : 0
            let stagingPortion = checkStagingSpace ? stagingRequired : 0
            let (required, overflow) = workspacePortion.addingReportingOverflow(stagingPortion)
            let available = min(workspaceAvailable, stagingAvailable)
            let (withReserve, reserveOverflow) = required.addingReportingOverflow(reserve)
            let mustCheck = checkWorkspaceSpace || checkStagingSpace
            guard !mustCheck || (!overflow && !reserveOverflow && available >= withReserve) else {
                throw MigrationError.insufficientSpace(
                    required: withReserve, available: available
                )
            }
        } else {
            let (workspaceWithReserve, workspaceOverflow) = workspaceRequired.addingReportingOverflow(reserve)
            guard !checkWorkspaceSpace || (!workspaceOverflow && workspaceAvailable >= workspaceWithReserve) else {
                throw MigrationError.insufficientSpace(
                    required: workspaceWithReserve, available: workspaceAvailable
                )
            }
            let (stagingWithReserve, stagingOverflow) = stagingRequired.addingReportingOverflow(reserve)
            guard !checkStagingSpace || (!stagingOverflow && stagingAvailable >= stagingWithReserve) else {
                throw MigrationError.insufficientSpace(
                    required: stagingWithReserve, available: stagingAvailable
                )
            }
        }

        return MigrationPrecheckReport(
            schema: MigrationPrecheckReport.currentSchema,
            sourceRoot: paths.resolvedSourceRoot,
            targetRoot: paths.resolvedTargetRoot,
            workspaceRoot: paths.resolvedWorkspaceRoot,
            stagingRoot: paths.resolvedStagingRoot,
            items: items,
            sourceByteCount: sourceBytes,
            outputByteCount: outputBytes,
            workspaceRequiredBytes: workspaceRequired,
            stagingRequiredBytes: stagingRequired,
            workspaceAvailableBytes: workspaceAvailable,
            stagingAvailableBytes: stagingAvailable,
            freeSpaceReserveBytes: reserve,
            sourceIsQuiescent: options.sourceIsQuiescent,
            quiescenceLockChecked: quiescenceChecked
        )
    }

    private func requireSQLiteConsistency(
        entry: MigrationSourceEntry,
        plan: MigrationPlan
    ) throws {
        let listed = Set(
            plan.sourceManifest.entries.map { $0.sourceURL.standardizedFileURL.path.lowercased() }
        )
        let item = plan.items.first(where: { $0.sourceID == entry.id })
        let publishedDatabase: MigrationRelativePath?
        if item?.disposition == .copyToV2 {
            guard item?.outputs.count == 1, let path = item?.outputs.first?.relativePath else {
                throw MigrationError.invalidArgument(
                    "a copied SQLite database must have exactly one target path"
                )
            }
            publishedDatabase = path
        } else {
            publishedDatabase = nil
        }
        for suffix in ["-wal", "-shm"] {
            let sidecar = URL(fileURLWithPath: entry.sourceURL.path + suffix)
            guard let info = try MigrationFS.lstat(sidecar) else { continue }
            guard info.st_mode & S_IFMT != S_IFLNK else {
                throw MigrationError.symlinkRejected(sidecar.path)
            }
            guard info.st_mode & S_IFMT == S_IFREG else {
                throw MigrationError.invalidArgument(
                    "SQLite sidecar \(sidecar.path) is not a regular file"
                )
            }
            guard listed.contains(sidecar.standardizedFileURL.path.lowercased()) else {
                throw MigrationError.invalidArgument(
                    "SQLite sidecar \(sidecar.path) exists but is not listed; a consistent backup needs it"
                )
            }
            guard let publishedDatabase else { continue }
            guard let sidecarEntry = plan.sourceManifest.entries.first(where: {
                $0.sourceURL.standardizedFileURL.path.lowercased()
                    == sidecar.standardizedFileURL.path.lowercased()
            }), let sidecarItem = plan.items.first(where: { $0.sourceID == sidecarEntry.id }),
                sidecarItem.disposition == .copyToV2,
                sidecarItem.outputs.count == 1,
                let sidecarOutput = sidecarItem.outputs.first,
                sidecarOutput.relativePath.rawValue.caseInsensitiveCompare(
                    publishedDatabase.rawValue + suffix
                ) == .orderedSame else {
                throw MigrationError.invalidArgument(
                    "\(sidecar.path) must be copied next to the database output \(publishedDatabase.rawValue)"
                )
            }
        }
    }

    private func requireEmptyTarget(_ target: URL) throws {
        guard let info = try MigrationFS.lstat(target) else { return }
        try MigrationFS.requireDirectory(info, path: target.path, privateOnly: true)
        let directory = try MigrationPrivateDirectory.openExisting(target)
        defer { directory.close() }
        try MigrationFS.requireEmptyDirectory(directory, path: target.path)
    }

    private func requireAbsentOutput(_ path: MigrationRelativePath, targetRoot: URL) throws {
        var current = targetRoot
        let components = path.components
        for (index, component) in components.enumerated() {
            current.appendPathComponent(component, isDirectory: index < components.count - 1)
            guard let info = try MigrationFS.lstat(current) else { return }
            guard info.st_mode & S_IFMT != S_IFLNK else {
                throw MigrationError.symlinkRejected(current.path)
            }
            if index == components.count - 1 {
                throw MigrationError.outputExists(current.path)
            }
            guard info.st_mode & S_IFMT == S_IFDIR else {
                throw MigrationError.invalidPath("output parent is not a directory: \(current.path)")
            }
        }
    }

    /// On a resumed commit the target already contains this transaction's
    /// published paths.  Refuse unrelated entries instead of silently accepting
    /// a target that stopped being empty after the crash.
    private func requireTargetContainsOnlyOutputs(_ target: URL, plan: MigrationPlan) throws {
        guard let info = try MigrationFS.lstat(target) else { return }
        try MigrationFS.requireDirectory(info, path: target.path, privateOnly: true)
        var ancestors = Set<String>()
        var outputFiles = Set<String>()
        var outputDirectories = Set<String>()
        for item in plan.items {
            for output in item.outputs {
                let components = output.relativePath.components
                for count in 1..<components.count {
                    ancestors.insert(components[0..<count].joined(separator: "/").lowercased())
                }
                let key = components.joined(separator: "/").lowercased()
                switch output.content {
                case .sourceObject(let id):
                    let kind = plan.sourceManifest.entries.first(where: { $0.id == id })?.kind
                    if kind == .directory { outputDirectories.insert(key) } else { outputFiles.insert(key) }
                case .convertedData, .convertedFile:
                    outputFiles.insert(key)
                }
            }
        }
        let directory = try MigrationPrivateDirectory.openExisting(target)
        defer { directory.close() }
        try scanTargetDirectory(
            directory, prefix: "", depth: 1, ancestors: ancestors,
            outputFiles: outputFiles, outputDirectories: outputDirectories
        )
    }

    private func scanTargetDirectory(
        _ directory: TransferDirectory,
        prefix: String,
        depth: Int,
        ancestors: Set<String>,
        outputFiles: Set<String>,
        outputDirectories: Set<String>
    ) throws {
        guard depth <= 64 else {
            throw MigrationError.invalidArgument("target tree is deeper than 64")
        }
        for name in try directory.names(limit: 200_000) {
            let relative = prefix.isEmpty ? name : prefix + "/" + name
            let key = relative.lowercased()
            if outputDirectories.contains(key) || outputFiles.contains(key) {
                continue
            }
            guard ancestors.contains(key) else {
                throw MigrationError.targetNotEmpty(
                    "target contains an entry outside this transaction: \(relative)"
                )
            }
            let child = try directory.migrationChild(name, create: false)
            try scanTargetDirectory(
                child, prefix: relative, depth: depth + 1, ancestors: ancestors,
                outputFiles: outputFiles, outputDirectories: outputDirectories
            )
        }
    }

    private func checkQuiescenceLock(
        _ url: URL?, lease: MigrationQuiescenceLease?
    ) throws -> Bool {
        guard let url else {
            guard lease == nil else {
                throw MigrationError.invalidArgument(
                    "a quiescence lease was supplied without a lock path"
                )
            }
            return false
        }
        if let lease {
            guard lease.isHeld, lease.url == url.standardizedFileURL else {
                throw MigrationError.invalidArgument(
                    "the held quiescence lease is closed or belongs to another lock"
                )
            }
            return true
        }
        // Standalone preflight cannot hold the lease beyond this call.  The
        // transaction always supplies a held lease so run/resume/rollback keep
        // the flock for the entire copy and publish sequence.
        let acquired = try MigrationQuiescenceLease(url: url)
        acquired.close()
        return true
    }
}
