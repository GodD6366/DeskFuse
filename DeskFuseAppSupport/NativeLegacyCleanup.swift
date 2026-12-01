import Darwin
import DeskFuseCore
import Foundation

public enum NativeLegacyCleanupItem: CaseIterable, Identifiable, Sendable {
    case logs, backups, data

    public var id: Self { self }

    fileprivate var components: [String] {
        switch self {
        case .logs: ["Library", "Logs", "DeskFuse"]
        case .backups: ["Library", "Application Support", "DeskFuse", "history-import-backups"]
        case .data: ["Library", "Application Support", "DeskFuse"]
        }
    }
}

public enum NativeLegacyCleanupError: LocalizedError, Equatable, Sendable {
    case migrationInProgress, migrationIncomplete, legacyRunning, inputActive, unsafePath
    case activeDataUnverified, activeDataUsesLegacy, missing, io(Int32)

    public var errorDescription: String? {
        switch self {
        case .migrationInProgress: "正在迁移旧版数据，请等迁移结束后再试。"
        case .migrationIncomplete: "旧版数据还没有迁移完成，暂时不能清理。"
        case .legacyRunning: "请先退出旧版 DeskFuse。"
        case .inputActive: "请先停止当前版本的键鼠共享和鼠标按键功能。"
        case .unsafePath: "旧版文件夹的位置异常，为避免误删，已停止清理。"
        case .activeDataUnverified: "无法确认当前版本正在使用哪份数据，已停止清理。"
        case .activeDataUsesLegacy: "当前版本仍在使用旧版文件，暂时不能清理。"
        case .missing: "这些文件已不存在。"
        case .io(let code) where code == EACCES || code == EPERM || code == EROFS:
            "没有权限访问部分文件。请检查文件夹权限，再试一次。"
        case .io(let code) where code == EBUSY || code == ENOTEMPTY || code == ENOENT:
            "文件正在使用或已发生变化，请稍后重试。"
        case .io: "无法访问部分旧版文件，请稍后重试。"
        }
    }
}

public struct NativeLegacyCleanup: Sendable {
    public struct Context: Sendable {
        let activeDirectory: URL?
        let migrationInProgress: Bool
        let inputActive: Bool

        public init(activeDirectory: URL?, migrationInProgress: Bool, inputActive: Bool = false) {
            self.activeDirectory = activeDirectory
            self.migrationInProgress = migrationInProgress
            self.inputActive = inputActive
        }
    }

    private let home: URL
    private let baseName: String
    private let isLegacyRunning: @Sendable () -> Bool

    public init() {
        self.init(home: FileManager.default.homeDirectoryForCurrentUser,
                  baseName: NativeAppIdentity.baseDataDirectoryName,
                  isLegacyRunning: NativeMigrationAppService.isOtherDeskFuseRunning)
    }

    init(home: URL, baseName: String = "DeskFuse-v2", isLegacyRunning: @escaping @Sendable () -> Bool = { false }) {
        self.home = home.standardizedFileURL
        self.baseName = baseName
        self.isLegacyRunning = isLegacyRunning
    }

    private var base: URL { home.appendingPathComponent("Library/Application Support").appendingPathComponent(baseName) }

    private func url(for item: NativeLegacyCleanupItem, under home: URL) -> URL {
        item.components.reduce(home) { $0.appendingPathComponent($1) }
    }

    public func hasLegacyFolders() -> Bool {
        [.data, .logs].contains { (item: NativeLegacyCleanupItem) in
            var info = stat()
            return lstat(url(for: item, under: home).path, &info) == 0 || errno == EACCES || errno == EPERM
        }
    }

    @concurrent public func sizes() async -> [NativeLegacyCleanupItem: Result<Int64, NativeLegacyCleanupError>] {
        var results: [NativeLegacyCleanupItem: Result<Int64, NativeLegacyCleanupError>] = [:]
        for item in NativeLegacyCleanupItem.allCases {
            do {
                let target = try validatedTarget(at: url(for: item, under: home))
                results[item] = .success(try target.directory.visit(remove: false, last: nil))
            } catch NativeLegacyCleanupError.missing {
                continue
            } catch {
                results[item] = .failure(Self.cleanupError(error))
            }
        }
        return results
    }

    @concurrent public func blockages(context: Context) async -> [NativeLegacyCleanupItem: NativeLegacyCleanupError] {
        do {
            let record = try requireCompletedMigration(context)
            let lock = try lockLegacyDirectory(create: false)
            defer { lock?.release() }
            var paths: [NativeLegacyCleanupItem: URL] = [:]
            var blocked: [NativeLegacyCleanupItem: NativeLegacyCleanupError] = [:]
            for item in NativeLegacyCleanupItem.allCases {
                do { paths[item] = try validatedTarget(at: url(for: item, under: home)).url }
                catch { blocked[item] = Self.cleanupError(error) }
            }
            return blocked.merging(activeDataBlockages(context: context, record: record, targets: paths)) { first, _ in first }
        } catch {
            let failure = Self.cleanupError(error)
            return Dictionary(uniqueKeysWithValues: NativeLegacyCleanupItem.allCases.map { ($0, failure) })
        }
    }

    @concurrent public func remove(_ item: NativeLegacyCleanupItem, context: Context) async throws -> Int64 {
        do {
            let record = try requireCompletedMigration(context)
            let target = try validatedTarget(at: url(for: item, under: home))
            let lock = try lockLegacyDirectory(create: true)
            defer { lock?.release() }
            guard try requireCompletedMigration(context) == record else {
                throw NativeLegacyCleanupError.migrationInProgress
            }
            let current = try validatedTarget(at: url(for: item, under: home))
            guard target.directory.isSameDirectory(as: current.directory), target.parent.isSameDirectory(as: current.parent) else {
                throw NativeLegacyCleanupError.unsafePath
            }
            if let blockage = activeDataBlockages(context: context, record: record, targets: [item: current.url])[item] {
                throw blockage
            }
            let bytes = try target.directory.visit(remove: true, last: item == .data ? NativeLegacyInstanceLock.name : nil)
            try target.parent.remove(target.directory, name: target.url.lastPathComponent)
            return bytes
        } catch { throw Self.cleanupError(error) }
    }

    @discardableResult private func requireCompletedMigration(_ context: Context) throws -> NativeAutoMigrationRecord {
        if isLegacyRunning() { throw NativeLegacyCleanupError.legacyRunning }
        if context.migrationInProgress { throw NativeLegacyCleanupError.migrationInProgress }
        guard let record = NativeAutoMigrationStore.loadRecord(base: base), record.status == .completed else {
            throw NativeLegacyCleanupError.migrationIncomplete
        }
        if context.inputActive { throw NativeLegacyCleanupError.inputActive }
        return record
    }

    private struct CleanupLock {
        let fd: Int32
        let createdIn: CleanupDirectory?

        func release() {
            defer { Darwin.close(fd) }
            guard let directory = createdIn else { return }
            var held = stat(), named = stat()
            let name = NativeLegacyInstanceLock.name
            if fstat(fd, &held) == 0,
               fstatat(directory.fd, name, &named, AT_SYMLINK_NOFOLLOW) == 0,
               held.st_dev == named.st_dev, held.st_ino == named.st_ino {
                _ = unlinkat(directory.fd, name, 0)
            }
        }
    }

    private func lockLegacyDirectory(create: Bool) throws -> CleanupLock? {
        let target: Target
        do { target = try validatedTarget(at: url(for: .data, under: home)) }
        catch NativeLegacyCleanupError.missing { return nil }
        let parent = target.directory.fd
        if create {
            let fd = openat(parent, NativeLegacyInstanceLock.name, O_CREAT | O_EXCL | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
            if fd >= 0 {
                guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
                    let code = errno
                    Darwin.close(fd)
                    if code == EWOULDBLOCK { throw NativeLegacyCleanupError.legacyRunning }
                    throw NativeLegacyCleanupError.io(code)
                }
                return CleanupLock(fd: fd, createdIn: target.directory)
            }
            if errno != EEXIST { throw NativeLegacyCleanupError.io(errno) }
        }
        let fd = try NativeLegacyInstanceLock.acquire(in: parent, create: false)
        if fd >= 0 { return CleanupLock(fd: fd, createdIn: nil) }
        if create { throw NativeLegacyCleanupError.io(ENOENT) }
        return nil
    }

    private func selectedRuntime(_ context: Context) throws -> URL {
        guard let runtime = context.activeDirectory,
              let selected = try? NativeRuntimeLocationStore.load(base: base),
              selected.standardizedFileURL.path == runtime.standardizedFileURL.path else {
            throw NativeLegacyCleanupError.activeDataUnverified
        }
        return runtime
    }

    private func activeDataBlockages(context: Context, record: NativeAutoMigrationRecord,
                                     targets: [NativeLegacyCleanupItem: URL]) -> [NativeLegacyCleanupItem: NativeLegacyCleanupError] {
        var blocked: [NativeLegacyCleanupItem: NativeLegacyCleanupError] = [:]
        do {
            let runtime = try selectedRuntime(context)
            let resolvedRuntime = try Self.canonical(runtime)
            let resolvedBase = try Self.canonical(base)
            for (item, target) in targets {
                if Self.isWithin(resolvedRuntime, target) || Self.isWithin(resolvedBase, target) {
                    blocked[item] = .activeDataUsesLegacy
                } else if !Self.isWithin(resolvedRuntime, resolvedBase) || (item == .data &&
                    (record.targetID.flatMap(UUID.init(uuidString:)) == nil || runtime.lastPathComponent != record.targetID)) {
                    blocked[item] = .activeDataUnverified
                }
            }
            guard blocked.count < targets.count else { return blocked }
            var failed = false
            let keys: Set<URLResourceKey> = [.isSymbolicLinkKey]
            guard let files = FileManager.default.enumerator(at: resolvedBase, includingPropertiesForKeys: Array(keys),
                                                             errorHandler: { _, _ in failed = true; return false }) else {
                throw NativeLegacyCleanupError.activeDataUnverified
            }
            for case let file as URL in files where try file.resourceValues(forKeys: keys).isSymbolicLink == true {
                guard let resolved = try? Self.canonical(file) else { throw NativeLegacyCleanupError.activeDataUnverified }
                for (item, target) in targets where blocked[item] == nil {
                    if Self.isWithin(resolved, target) { blocked[item] = .activeDataUsesLegacy }
                    else if !Self.isWithin(resolved, resolvedBase) { blocked[item] = .activeDataUnverified }
                }
                if blocked.count == targets.count { break }
            }
            if failed { throw NativeLegacyCleanupError.activeDataUnverified }
        } catch {
            let failure = Self.cleanupError(error)
            for item in targets.keys where blocked[item] == nil { blocked[item] = failure }
        }
        return blocked
    }

    struct Target {
        let url: URL
        fileprivate let parent: CleanupDirectory
        fileprivate let directory: CleanupDirectory
    }

    func validatedTarget(at candidate: URL) throws -> Target {
        guard candidate.isFileURL,
              let item = NativeLegacyCleanupItem.allCases.first(where: { url(for: $0, under: home).path == candidate.path }) else {
            throw NativeLegacyCleanupError.unsafePath
        }
        let resolvedHome = try Self.canonical(home)
        let expected = url(for: item, under: resolvedHome)
        var parent = try CleanupDirectory(absolute: resolvedHome)
        for name in item.components.dropLast() {
            parent = try parent.child(name)
        }
        let directory = try parent.child(expected.lastPathComponent)
        let resolved = try Self.canonical(expected)
        guard resolved.path == expected.path else { throw NativeLegacyCleanupError.unsafePath }
        for name in ["DeskFuse-v2", "DeskFuse-v2-Development"] {
            let protected = resolvedHome.appendingPathComponent("Library/Application Support").appendingPathComponent(name)
            for root in [protected, try? Self.canonical(protected)].compactMap({ $0 }) {
                guard !Self.isWithin(resolved, root), !Self.isWithin(root, resolved) else {
                    throw NativeLegacyCleanupError.activeDataUsesLegacy
                }
            }
        }
        try parent.validateChild(directory, named: expected.lastPathComponent)
        return Target(url: resolved, parent: parent, directory: directory)
    }

    private static func canonical(_ url: URL) throws -> URL {
        guard let path = realpath(url.path, nil) else { throw pathError(errno) }
        defer { free(path) }
        return URL(fileURLWithFileSystemRepresentation: path, isDirectory: false, relativeTo: nil)
    }

    private static func isWithin(_ candidate: URL, _ parent: URL) -> Bool {
        let path = candidate.path.lowercased(), root = parent.path.lowercased()
        return path == root || path.hasPrefix(root + "/")
    }

    private static func cleanupError(_ error: Error) -> NativeLegacyCleanupError {
        if let failure = error as? NativeLegacyCleanupError { return failure }
        if let failure = error as? NativeInputStackError {
            switch failure {
            case .legacyRunning: return .legacyRunning
            case .unsafeLock: return .unsafePath
            case .io(let code): return pathError(code)
            }
        }
        let underlying = (error as NSError).userInfo[NSUnderlyingErrorKey] as? NSError
        if let underlying, underlying.domain == NSPOSIXErrorDomain { return pathError(Int32(underlying.code)) }
        return .activeDataUnverified
    }

    fileprivate static func pathError(_ code: Int32) -> NativeLegacyCleanupError {
        switch code {
        case ENOENT: .missing
        case ENOTDIR, ELOOP: .unsafePath
        default: .io(code)
        }
    }
}

private final class CleanupDirectory {
    let fd: Int32
    private let info: stat

    convenience init(absolute url: URL) throws {
        try self.init(fd: open(url.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC))
    }

    private init(fd: Int32) throws {
        guard fd >= 0 else { throw NativeLegacyCleanup.pathError(errno) }
        var info = stat()
        guard fstat(fd, &info) == 0 else {
            let error = NativeLegacyCleanup.pathError(errno)
            Darwin.close(fd)
            throw error
        }
        self.fd = fd
        self.info = info
    }

    deinit { Darwin.close(fd) }

    func isSameDirectory(as other: CleanupDirectory) -> Bool {
        info.st_dev == other.info.st_dev && info.st_ino == other.info.st_ino
    }

    func child(_ name: String) throws -> CleanupDirectory {
        let directory = try CleanupDirectory(fd: openat(fd, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC))
        try validateChild(directory, named: name)
        return directory
    }

    func validateChild(_ directory: CleanupDirectory, named name: String) throws {
        let current = try metadata(name)
        guard current.st_dev == info.st_dev, current.st_dev == directory.info.st_dev,
              current.st_ino == directory.info.st_ino, current.st_mode & S_IFMT == S_IFDIR else {
            throw NativeLegacyCleanupError.unsafePath
        }
    }

    func remove(_ directory: CleanupDirectory, name: String) throws {
        try validateChild(directory, named: name)
        guard unlinkat(fd, name, AT_REMOVEDIR) == 0 else { throw NativeLegacyCleanup.pathError(errno) }
    }

    private func metadata(_ name: String) throws -> stat {
        var entry = stat()
        guard fstatat(fd, name, &entry, AT_SYMLINK_NOFOLLOW) == 0 else { throw NativeLegacyCleanup.pathError(errno) }
        return entry
    }

    private func names() throws -> [String] {
        let descriptor = openat(fd, ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard descriptor >= 0 else { throw NativeLegacyCleanup.pathError(errno) }
        guard let stream = fdopendir(descriptor) else {
            let error = NativeLegacyCleanup.pathError(errno)
            Darwin.close(descriptor)
            throw error
        }
        defer { closedir(stream) }
        var names: [String] = []
        while true {
            errno = 0
            guard let entry = readdir(stream) else {
                guard errno == 0 else { throw NativeLegacyCleanup.pathError(errno) }
                return names
            }
            let length = Int(entry.pointee.d_namlen)
            guard let name = withUnsafeBytes(of: entry.pointee.d_name, { String(bytes: $0.prefix(length), encoding: .utf8) }) else {
                throw NativeLegacyCleanupError.unsafePath
            }
            if name != ".", name != ".." { names.append(name) }
        }
    }

    func visit(remove: Bool, last: String?, depth: Int = 0) throws -> Int64 {
        guard depth < 256 else { throw NativeLegacyCleanupError.unsafePath }
        var bytes: Int64 = 0
        var children = try names()
        if let last, let index = children.firstIndex(of: last) { children.append(children.remove(at: index)) }
        for name in children {
            let entry = try metadata(name)
            if entry.st_mode & S_IFMT == S_IFDIR {
                let directory = try child(name)
                bytes += try directory.visit(remove: remove, last: nil, depth: depth + 1)
                if remove { try self.remove(directory, name: name) }
            } else {
                if remove, unlinkat(fd, name, 0) != 0 { throw NativeLegacyCleanup.pathError(errno) }
                if entry.st_mode & S_IFMT == S_IFREG, entry.st_nlink == 1 { bytes += entry.st_blocks * 512 }
            }
        }
        return bytes
    }
}
