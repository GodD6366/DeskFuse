import CryptoKit
import Foundation

public enum ScreenLayoutStoreError: Error, Equatable, Sendable {
    case tooLarge(Int)
    case corrupt
    case unsafeLocation
    case invalidLayout(ScreenLayoutError)
    case io
}

/// Owns one private JSON layout file.
///
/// The actor only reads and writes geometry. It never opens an input lease,
/// starts capture, moves the cursor, or touches CGEvent. A malformed or
/// oversized file is reported instead of being silently reset.
public actor ScreenLayoutStore {
    public static let fileName = "screen-layout.json"

    public nonisolated let fileURL: URL

    public nonisolated static func fileName(forWifiSSID ssid: String?) -> String {
        guard let clean = InputSharingEnvironmentRules.sanitizedSSID(ssid) else {
            return fileName
        }
        let digest = SHA256.hash(data: Data(clean.utf8))
        let hex = digest.prefix(16).map { String(format: "%02x", $0) }.joined()
        return "screen-layout-wifi-\(hex).json"
    }

    public nonisolated static func fileName(forSceneKey key: InputSceneKey) -> String {
        switch key {
        case let .wifi(ssid):
            return fileName(forWifiSSID: ssid)
        case let .thunderbolt(peers):
            guard let hex = InputSceneKey.thunderboltDigestHex(for: peers) else {
                return fileName
            }
            return "screen-layout-tb-\(hex).json"
        case .defaultScene:
            return fileName
        }
    }

    public init(directory: URL, wifiSSID: String? = nil) {
        let key: InputSceneKey = InputSharingEnvironmentRules.sanitizedSSID(wifiSSID).map { .wifi($0) } ?? .defaultScene
        self.init(directory: directory, sceneKey: key)
    }

    public init(directory: URL, sceneKey: InputSceneKey) {
        fileURL = directory.appendingPathComponent(Self.fileName(forSceneKey: sceneKey), isDirectory: false)
    }

    public init(fileURL: URL) {
        self.fileURL = fileURL
    }

    public func load() throws -> ScreenLayout? {
        let fd = Darwin.open(fileURL.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        if fd < 0 {
            if errno == ENOENT { return nil }
            throw ScreenLayoutStoreError.unsafeLocation
        }
        defer { Darwin.close(fd) }
        var before = stat()
        guard fstat(fd, &before) == 0, before.st_mode & S_IFMT == S_IFREG,
              before.st_uid == getuid(), before.st_nlink == 1,
              before.st_mode & 0o077 == 0 else { throw ScreenLayoutStoreError.unsafeLocation }
        guard before.st_size > 0 else { throw ScreenLayoutStoreError.corrupt }
        guard before.st_size <= ScreenLayoutLimits.maximumPersistedBytes else {
            throw ScreenLayoutStoreError.tooLarge(Int(clamping: before.st_size))
        }
        var data = Data(count: Int(before.st_size))
        try data.withUnsafeMutableBytes { bytes in
            var offset = 0
            while offset < bytes.count {
                let count = Darwin.read(fd, bytes.baseAddress!.advanced(by: offset), bytes.count - offset)
                if count < 0, errno == EINTR { continue }
                guard count > 0 else { throw ScreenLayoutStoreError.io }
                offset += count
            }
        }
        var after = stat()
        guard fstat(fd, &after) == 0, before.st_size == after.st_size,
              before.st_mtimespec.tv_sec == after.st_mtimespec.tv_sec,
              before.st_mtimespec.tv_nsec == after.st_mtimespec.tv_nsec,
              before.st_ctimespec.tv_sec == after.st_ctimespec.tv_sec,
              before.st_ctimespec.tv_nsec == after.st_ctimespec.tv_nsec else {
            throw ScreenLayoutStoreError.io
        }
        return try Self.decode(data)
    }

    public func save(_ layout: ScreenLayout) throws {
        // Preserve a malformed existing file until it is explicitly removed.
        _ = try load()
        let validated: ScreenLayout
        do {
            validated = try layout.validated()
        } catch let error as ScreenLayoutError {
            throw ScreenLayoutStoreError.invalidLayout(error)
        }
        let data = try Self.encode(validated)
        guard data.count <= ScreenLayoutLimits.maximumPersistedBytes else {
            throw ScreenLayoutStoreError.tooLarge(data.count)
        }
        try write(data)
    }

    public func remove() throws {
        let manager = FileManager.default
        guard manager.fileExists(atPath: fileURL.path) else {
            if (try? manager.destinationOfSymbolicLink(atPath: fileURL.path)) != nil {
                throw ScreenLayoutStoreError.unsafeLocation
            }
            return
        }
        guard let attributes = try? manager.attributesOfItem(atPath: fileURL.path) else {
            throw ScreenLayoutStoreError.io
        }
        guard attributes[.type] as? FileAttributeType == .typeRegular else {
            throw ScreenLayoutStoreError.unsafeLocation
        }
        do {
            try manager.removeItem(at: fileURL)
        } catch {
            throw ScreenLayoutStoreError.io
        }
    }

    public nonisolated static func encode(_ layout: ScreenLayout) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(layout)
    }

    public nonisolated static func decode(_ data: Data) throws -> ScreenLayout {
        guard data.count <= ScreenLayoutLimits.maximumPersistedBytes else {
            throw ScreenLayoutStoreError.tooLarge(data.count)
        }
        do {
            return try JSONDecoder().decode(ScreenLayout.self, from: data)
        } catch let error as ScreenLayoutError {
            throw ScreenLayoutStoreError.invalidLayout(error)
        } catch {
            throw ScreenLayoutStoreError.corrupt
        }
    }

    private func write(_ data: Data) throws {
        let manager = FileManager.default
        let directory = fileURL.deletingLastPathComponent()
        do {
            try manager.createDirectory(
                at: directory,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
        } catch {
            throw ScreenLayoutStoreError.io
        }
        var directoryInfo = stat()
        guard lstat(directory.path, &directoryInfo) == 0,
              directoryInfo.st_mode & S_IFMT == S_IFDIR,
              directoryInfo.st_uid == getuid(), directoryInfo.st_mode & 0o077 == 0 else {
            throw ScreenLayoutStoreError.unsafeLocation
        }
        if let attributes = try? manager.attributesOfItem(atPath: fileURL.path),
           attributes[.type] as? FileAttributeType != .typeRegular {
            throw ScreenLayoutStoreError.unsafeLocation
        }
        do {
            try data.write(to: fileURL, options: [.atomic])
            try manager.setAttributes(
                [.posixPermissions: ScreenLayoutLimits.filePermissions],
                ofItemAtPath: fileURL.path
            )
        } catch {
            throw ScreenLayoutStoreError.io
        }
    }
}
