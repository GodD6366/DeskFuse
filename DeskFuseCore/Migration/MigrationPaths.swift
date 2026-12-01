import Darwin
import Foundation

/// All migration locations are supplied by the caller.  There is deliberately no
/// default path, home-directory lookup or automatic discovery of production data.
///
/// Safety invariants enforced here:
/// - source, workspace, staging and target trees never overlap;
/// - the source root itself is not a symlink and is owned by the current user;
/// - staging and target live on the same device, so publish uses an exclusive
///   atomic rename rather than a copy-over;
/// - created directories are opened with `O_NOFOLLOW` one component at a time.
public struct MigrationPaths: Sendable {
    public let workspaceRoot: URL
    public let sourceRoot: URL
    public let targetRoot: URL
    public let stagingRoot: URL

    public let resolvedWorkspaceRoot: URL
    public let resolvedSourceRoot: URL
    public let resolvedTargetRoot: URL
    public let resolvedStagingRoot: URL

    public init(workspaceRoot: URL, sourceRoot: URL, targetRoot: URL, stagingRoot: URL) throws {
        for (label, url) in [
            ("workspace", workspaceRoot), ("source", sourceRoot),
            ("target", targetRoot), ("staging", stagingRoot),
        ] {
            guard url.isFileURL, url.path.hasPrefix("/") else {
                throw MigrationError.invalidArgument("\(label) root must be an absolute file URL")
            }
        }

        guard let sourceInfo = try MigrationFS.lstat(sourceRoot) else {
            throw MigrationError.sourceMissing(sourceRoot.path)
        }
        guard sourceInfo.st_mode & S_IFMT != S_IFLNK else {
            throw MigrationError.symlinkRejected(sourceRoot.path)
        }
        try MigrationFS.requireDirectory(sourceInfo, path: sourceRoot.path, privateOnly: false)

        self.workspaceRoot = workspaceRoot
        self.sourceRoot = sourceRoot
        self.targetRoot = targetRoot
        self.stagingRoot = stagingRoot
        resolvedSourceRoot = try Self.canonicalExisting(sourceRoot)
        resolvedWorkspaceRoot = try Self.canonicalCandidate(workspaceRoot)
        resolvedTargetRoot = try Self.canonicalCandidate(targetRoot)
        resolvedStagingRoot = try Self.canonicalCandidate(stagingRoot)

        let roots = [
            ("source", resolvedSourceRoot), ("workspace", resolvedWorkspaceRoot),
            ("target", resolvedTargetRoot), ("staging", resolvedStagingRoot),
        ]
        for left in roots.indices {
            for right in roots.indices where right > left {
                if Self.isSameOrAncestor(roots[left].1, of: roots[right].1)
                    || Self.isSameOrAncestor(roots[right].1, of: roots[left].1) {
                    throw MigrationError.pathOverlap(
                        "\(roots[left].0) \(roots[left].1.path) and \(roots[right].0) \(roots[right].1.path)"
                    )
                }
            }
        }

        for (label, root) in [
            ("workspace", resolvedWorkspaceRoot),
            ("staging", resolvedStagingRoot),
            ("target", resolvedTargetRoot),
        ] {
            if let info = try MigrationFS.lstat(root) {
                try MigrationFS.requireDirectory(info, path: root.path, privateOnly: true)
                guard info.st_mode & 0o700 == 0o700 else {
                    throw MigrationError.unsafePermissions(
                        "\(label) root must be owner readable, writable and searchable: \(root.path)"
                    )
                }
            }
        }

        let stagingDevice = try MigrationFS.deviceID(at: resolvedStagingRoot)
        let targetDevice = try MigrationFS.deviceID(at: resolvedTargetRoot)
        guard stagingDevice == targetDevice else {
            throw MigrationError.invalidArgument(
                "staging root must be on the same device as the target so publish is atomic"
            )
        }
    }

    /// `<workspace>/<transaction>` holds the header, journal, precheck report and
    /// the protected backup.  The backup is retained after commit.
    public func transactionRoot(_ transactionID: MigrationTransactionID) -> URL {
        resolvedWorkspaceRoot.appendingPathComponent(transactionID.rawValue, isDirectory: true)
    }

    public func journalDirectory(_ transactionID: MigrationTransactionID) -> URL {
        transactionRoot(transactionID).appendingPathComponent("journal", isDirectory: true)
    }

    public func backupRoot(_ transactionID: MigrationTransactionID) -> URL {
        transactionRoot(transactionID).appendingPathComponent("backup", isDirectory: true)
    }

    public func stagingDirectory(_ transactionID: MigrationTransactionID) -> URL {
        resolvedStagingRoot.appendingPathComponent(transactionID.rawValue, isDirectory: true)
    }

    static func nearestExistingAncestor(_ url: URL) throws -> URL {
        var current = url.standardizedFileURL
        guard current.path.hasPrefix("/") else { throw MigrationError.invalidPath(url.path) }
        while true {
            if let info = try MigrationFS.lstat(current) {
                guard info.st_mode & S_IFMT == S_IFDIR else {
                    throw MigrationError.invalidPath("not a directory: \(current.path)")
                }
                return current
            }
            let parent = current.deletingLastPathComponent()
            guard parent.path != current.path else { throw MigrationError.invalidPath(url.path) }
            current = parent
        }
    }

    static func missingComponents(of url: URL) throws -> [String] {
        var current = url.standardizedFileURL
        guard current.path.hasPrefix("/") else { throw MigrationError.invalidPath(url.path) }
        var missing: [String] = []
        while try MigrationFS.lstat(current) == nil {
            let name = current.lastPathComponent
            guard name != "/", !name.isEmpty else { throw MigrationError.invalidPath(url.path) }
            try validateComponent(name)
            missing.append(name)
            let parent = current.deletingLastPathComponent()
            guard parent.path != current.path else { throw MigrationError.invalidPath(url.path) }
            current = parent
        }
        return missing.reversed()
    }

    static func validateComponent(_ component: String) throws {
        guard !component.isEmpty, component != ".", component != "..",
              !component.contains("/"), !component.contains("\0"),
              component.utf8.count <= 255 else {
            throw MigrationError.invalidPath(component)
        }
    }

    static func canonicalExisting(_ url: URL, rejectFinalSymlink: Bool = true) throws -> URL {
        let standardized = url.standardizedFileURL
        guard standardized.path.hasPrefix("/") else { throw MigrationError.invalidPath(url.path) }
        if rejectFinalSymlink, let info = try MigrationFS.lstat(standardized),
           info.st_mode & S_IFMT == S_IFLNK {
            throw MigrationError.symlinkRejected(standardized.path)
        }
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
        guard realpath(standardized.path, &buffer) != nil else {
            throw MigrationError.io(operation: "realpath", code: errno)
        }
        let bytes = buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
        return URL(
            fileURLWithPath: String(decoding: bytes, as: UTF8.self),
            isDirectory: true
        )
    }

    /// Resolves existing ancestors and rejects a final symlink, for callers
    /// comparing a plan with their explicitly selected target. Source-relative
    /// traversal is checked separately by canonicalSourceEntry.
    public static func canonicalCandidate(_ url: URL) throws -> URL {
        let standardized = url.standardizedFileURL
        guard standardized.path.hasPrefix("/") else { throw MigrationError.invalidPath(url.path) }
        if let info = try MigrationFS.lstat(standardized) {
            guard info.st_mode & S_IFMT != S_IFLNK else {
                throw MigrationError.symlinkRejected(standardized.path)
            }
            return try canonicalExisting(standardized)
        }
        let missing = try missingComponents(of: standardized)
        var result = try canonicalExisting(try nearestExistingAncestor(standardized), rejectFinalSymlink: false)
        for component in missing {
            result.appendPathComponent(component, isDirectory: true)
        }
        return result
    }

    /// Resolves one explicitly listed source entry and proves that its canonical
    /// path is exactly `resolvedSourceRoot` plus the caller's relative
    /// components.  A symlink in any source-relative ancestor therefore fails,
    /// even when it points at another file inside the source tree.
    static func canonicalSourceEntry(
        _ entry: MigrationSourceEntry,
        sourceRoot: URL,
        resolvedSourceRoot: URL
    ) throws -> URL {
        let originalRoot = sourceRoot.standardizedFileURL
        let originalComponents = originalRoot.pathComponents
        let entryComponents = entry.sourceURL.standardizedFileURL.pathComponents
        guard entryComponents.count >= originalComponents.count,
              zip(entryComponents, originalComponents).allSatisfy({
                  $0.caseInsensitiveCompare($1) == .orderedSame
              }) else {
            throw MigrationError.invalidPath(
                "\(entry.sourceURL.path) is not below \(sourceRoot.path)"
            )
        }
        guard let sourceInfo = try MigrationFS.lstat(entry.sourceURL) else {
            throw MigrationError.sourceMissing(entry.sourceURL.path)
        }
        guard sourceInfo.st_mode & S_IFMT != S_IFLNK else {
            throw MigrationError.symlinkRejected(entry.sourceURL.path)
        }
        let canonical = try canonicalExisting(entry.sourceURL)
        var expectedCanonical = resolvedSourceRoot
        for component in entryComponents.dropFirst(originalComponents.count) {
            expectedCanonical.appendPathComponent(component)
        }
        guard canonical.path.caseInsensitiveCompare(expectedCanonical.path) == .orderedSame else {
            throw MigrationError.symlinkRejected(
                "\(entry.sourceURL.path) traverses a symlink inside the source tree"
            )
        }
        guard isSameOrAncestor(resolvedSourceRoot, of: canonical) else {
            throw MigrationError.invalidPath(
                "\(canonical.path) is outside \(resolvedSourceRoot.path)"
            )
        }
        return canonical
    }

    func canonicalSourceEntry(_ entry: MigrationSourceEntry) throws -> URL {
        try Self.canonicalSourceEntry(
            entry,
            sourceRoot: sourceRoot,
            resolvedSourceRoot: resolvedSourceRoot
        )
    }

    func validateSourceManifest(_ manifest: MigrationSourceManifest) throws {
        var canonicalPaths = Set<String>()
        for entry in manifest.entries {
            let canonical = try canonicalSourceEntry(entry)
            guard canonicalPaths.insert(canonical.path.lowercased()).inserted else {
                throw MigrationError.invalidArgument("duplicate canonical source \(canonical.path)")
            }
        }
    }

    /// Opens the parent of one source entry by walking `openat(O_NOFOLLOW)`
    /// from the canonical source root.  Returns nil when the entry is the root
    /// itself.  The caller owns the returned descriptor.
    static func openSourceParent(
        _ entry: MigrationSourceEntry,
        sourceRoot: URL,
        resolvedSourceRoot: URL
    ) throws -> (TransferDirectory, String)? {
        let canonical = try canonicalSourceEntry(
            entry, sourceRoot: sourceRoot, resolvedSourceRoot: resolvedSourceRoot
        )
        let relative = canonical.pathComponents.dropFirst(resolvedSourceRoot.pathComponents.count)
        guard let finalName = relative.last else { return nil }
        var current = try MigrationSourceDirectory.open(resolvedSourceRoot)
        do {
            for component in relative.dropLast() {
                let next = try MigrationSourceDirectory.child(current, name: String(component))
                current.close()
                current = next
            }
            return (current, String(finalName))
        } catch {
            current.close()
            throw error
        }
    }

    static func isSameOrAncestor(_ candidate: URL, of other: URL) -> Bool {
        let left = candidate.pathComponents
        let right = other.pathComponents
        guard left.count <= right.count else { return false }
        return zip(left, right).allSatisfy { $0.caseInsensitiveCompare($1) == .orderedSame }
    }
}
