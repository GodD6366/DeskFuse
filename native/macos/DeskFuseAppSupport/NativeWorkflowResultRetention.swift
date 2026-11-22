import AppKit
import DeskFuseCore
import Darwin
import Foundation

public struct NativeWorkflowRetainedResult: Equatable, Sendable {
    public let id: UUID
    public let url: URL
    public let byteCount: UInt64
    public let modifiedAt: Date?
    public let isProtected: Bool

    public init(
        id: UUID,
        url: URL,
        byteCount: UInt64,
        modifiedAt: Date?,
        isProtected: Bool
    ) {
        self.id = id
        self.url = url
        self.byteCount = byteCount
        self.modifiedAt = modifiedAt
        self.isProtected = isProtected
    }
}

public struct NativeWorkflowRetentionReport: Equatable, Sendable {
    public let removed: [UUID]
    public let protected: [UUID]
    public let skipped: [UUID]

    public init(removed: [UUID], protected: [UUID], skipped: [UUID]) {
        self.removed = removed
        self.protected = protected
        self.skipped = skipped
    }
}

/// Explicit, non-sweeping retention control for detached workflow results.
///
/// There is deliberately no age-based automatic deletion: a file URL can be
/// held by another process after it disappears from our pasteboard. Callers
/// choose concrete result IDs, and removal refuses any directory referenced by
/// the current clipboard, by an extra protected URL, or by a still-open run.
public enum NativeWorkflowResultRetention {
    public static let directoryName = "WorkflowResults"
    private static let maximumEntries = 4096

    public static func directory(under baseDirectory: URL) -> URL {
        baseDirectory.appendingPathComponent(directoryName, isDirectory: true)
    }

    /// Reads the current file URL list through the disposable clipboard
    /// worker. Failures are propagated: an unread clipboard must never be
    /// mistaken for "no protected URL" during inventory or removal.
    public static func pasteboardFileURLs(
        pasteboardName: String,
        client: ClipboardCaptureWorkerClient
    ) async throws -> [URL] {
        let snapshot = try await client.readFileReferences(name: pasteboardName)
        let generation = await MainActor.run {
            NSPasteboard(name: .init(pasteboardName)).changeCount
        }
        guard snapshot.generation == generation else {
            throw ClipboardCaptureError.changedDuringRead
        }
        return snapshot.fileURLs
    }

    @concurrent
    public static func inventory(
        baseDirectory: URL,
        protectedURLs: [URL]
    ) async throws -> [NativeWorkflowRetainedResult] {
        let base = baseDirectory.standardizedFileURL
        guard try directoryExists(base) else { return [] }
        let protected = protectedChildNames(
            basePath: base.path,
            urls: protectedURLs
        )
        guard let names = try? FileManager.default.contentsOfDirectory(
            atPath: base.path
        ) else {
            throw WorkflowError.unsafeWorkspace
        }
        var results: [NativeWorkflowRetainedResult] = []
        for name in names {
            guard let id = resultID(from: name) else { continue }
            let url = base.appendingPathComponent(name, isDirectory: true)
            guard privateDirectory(url.path) else { continue }
            let activeRun = (try? runDirectoryExists(base: base, id: id)) ?? true
            let isProtected = protected.contains(name.lowercased())
                || protected.contains("*")
                || activeRun
            results.append(
                NativeWorkflowRetainedResult(
                    id: id,
                    url: url,
                    byteCount: byteCount(of: url.path),
                    modifiedAt: modificationDate(of: url.path),
                    isProtected: isProtected
                )
            )
        }
        return results.sorted { $0.id.uuidString < $1.id.uuidString }
    }

    @concurrent
    public static func remove(
        ids: [UUID],
        baseDirectory: URL,
        protectedURLs: [URL]
    ) async throws -> NativeWorkflowRetentionReport {
        let base = baseDirectory.standardizedFileURL
        guard try directoryExists(base) else {
            return NativeWorkflowRetentionReport(
                removed: [],
                protected: [],
                skipped: ids
            )
        }
        let protected = protectedChildNames(
            basePath: base.path,
            urls: protectedURLs
        )
        var removed: [UUID] = []
        var retained: [UUID] = []
        var skipped: [UUID] = []
        for id in ids {
            let candidates = [
                "result-\(id.uuidString)",
                "result-\(id.uuidString.lowercased())"
            ]
            let name = candidates.first {
                privateDirectory(
                    base.appendingPathComponent($0, isDirectory: true).path
                )
            } ?? candidates[0]
            let activeRun = (try? runDirectoryExists(base: base, id: id)) ?? true
            if protected.contains(name.lowercased())
                || protected.contains("*") || activeRun {
                retained.append(id)
                continue
            }
            let url = base.appendingPathComponent(name, isDirectory: true)
            guard privateDirectory(url.path) else {
                skipped.append(id)
                continue
            }
            do {
                try FileManager.default.removeItem(at: url)
                removed.append(id)
            } catch {
                skipped.append(id)
            }
        }
        return NativeWorkflowRetentionReport(
            removed: removed,
            protected: retained,
            skipped: skipped
        )
    }

    private static func resultID(from name: String) -> UUID? {
        guard name.lowercased().hasPrefix("result-") else { return nil }
        let value = String(name.dropFirst("result-".count))
        guard let id = UUID(uuidString: value),
              name.lowercased() == "result-\(id.uuidString.lowercased())" else {
            return nil
        }
        return id
    }

    private static func protectedChildNames(
        basePath: String,
        urls: [URL]
    ) -> Set<String> {
        var names = Set<String>()
        let baseKey = basePath.lowercased()
        for url in urls where url.isFileURL {
            let paths = [
                url.standardizedFileURL.path,
                url.resolvingSymlinksInPath().standardizedFileURL.path
            ]
            for path in paths {
                let key = path.lowercased()
                if key == baseKey {
                    names.insert("*")
                } else if key.hasPrefix(baseKey + "/") {
                    let relative = path.dropFirst(basePath.count + 1)
                    if let first = relative.split(separator: "/").first {
                        names.insert(String(first).lowercased())
                    }
                } else if baseKey.hasPrefix(key + "/") {
                    names.insert("*")
                }
            }
        }
        return names
    }

    private static func directoryExists(_ url: URL) throws -> Bool {
        var info = stat()
        if lstat(url.path, &info) == 0 {
            guard info.st_mode & S_IFMT == S_IFDIR,
                  info.st_uid == getuid(),
                  info.st_mode & 0o077 == 0 else {
                throw WorkflowError.unsafeWorkspace
            }
            return true
        }
        guard errno == ENOENT else { throw WorkflowError.unsafeWorkspace }
        return false
    }

    private static func runDirectoryExists(base: URL, id: UUID) throws -> Bool {
        let path = base.appendingPathComponent(
            id.uuidString,
            isDirectory: true
        ).path
        var info = stat()
        if lstat(path, &info) == 0 {
            return info.st_mode & S_IFMT == S_IFDIR
        }
        guard errno == ENOENT else { throw WorkflowError.unsafeWorkspace }
        return false
    }

    private static func privateDirectory(_ path: String) -> Bool {
        var info = stat()
        guard lstat(path, &info) == 0 else { return false }
        return info.st_mode & S_IFMT == S_IFDIR
            && info.st_uid == getuid()
            && info.st_mode & 0o077 == 0
    }

    private static func byteCount(of path: String) -> UInt64 {
        var total: UInt64 = 0
        var remaining = maximumEntries
        var stack = [path]
        while let current = stack.popLast(), remaining > 0 {
            remaining -= 1
            var info = stat()
            guard lstat(current, &info) == 0 else { continue }
            switch info.st_mode & S_IFMT {
            case S_IFREG:
                guard info.st_size > 0 else { continue }
                let (sum, overflow) = total.addingReportingOverflow(
                    UInt64(info.st_size)
                )
                total = overflow ? UInt64.max : sum
            case S_IFDIR:
                guard let names = try? FileManager.default.contentsOfDirectory(
                    atPath: current
                ) else {
                    continue
                }
                for name in names {
                    guard remaining > 0 else { break }
                    stack.append(
                        (current as NSString).appendingPathComponent(name)
                    )
                }
            default:
                continue
            }
        }
        return total
    }

    private static func modificationDate(of path: String) -> Date? {
        var info = stat()
        guard lstat(path, &info) == 0 else { return nil }
        return Date(
            timeIntervalSince1970: TimeInterval(info.st_mtimespec.tv_sec)
                + TimeInterval(info.st_mtimespec.tv_nsec) / 1_000_000_000
        )
    }
}
