import CryptoKit
import Foundation

public enum TransferError: Error, Equatable, Sendable {
    case invalidManifest, invalidPath, missingParent, tooLarge, unsafeFile, sourceChanged
    case missingTransfer, missingFile, bindingMismatch, invalidChunk, readerLimit, inUse, alreadyOpen, closed
    case integrityFailure, paused, insufficientDiskSpace
    case announcementLimit, receiveCacheFull, receiveQuotaExceeded
    case nameConflict(first: String, second: String)
}
public enum TransferEntryKind: UInt8, Codable, Sendable { case directory = 1, file = 2 }
public struct TransferEntry: Equatable, Sendable {
    public let path: String
    public let kind: TransferEntryKind
    public let byteCount: UInt64
    public let sha256: Data?
    public init(path: String, kind: TransferEntryKind, byteCount: UInt64 = 0, sha256: Data? = nil) throws {
        try TransferPath.validate(path)
        switch kind {
        case .directory: guard byteCount == 0, sha256 == nil else { throw TransferError.invalidManifest }
        case .file: guard byteCount <= TransferManifest.maximumTotalBytes, sha256?.count == 32 else { throw TransferError.invalidManifest }
        }
        self.path = path; self.kind = kind; self.byteCount = byteCount; self.sha256 = sha256
    }
}
/// Portable path syntax, before any receiver filesystem operation. The source
/// keeps user paths local; only normalized relative names enter a manifest.
public enum TransferPath {
    public static func validate(_ path: String) throws {
        guard !path.isEmpty, path.utf8.count <= 4096, path.utf8.elementsEqual(path.precomposedStringWithCanonicalMapping.utf8),
              !path.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) || CharacterSet(charactersIn: "\\:*?\"<>|").contains($0) }) else { throw TransferError.invalidPath }
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        guard (1...64).contains(parts.count) else { throw TransferError.invalidPath }
        for part in parts {
            guard !part.isEmpty, part != ".", part != "..", part.utf8.count <= 255, part.last != ".", part.last != " " else { throw TransferError.invalidPath }
            let base = part.split(separator: ".", omittingEmptySubsequences: false)[0].trimmingCharacters(in: .whitespaces).uppercased()
            let numbered = ["1","2","3","4","5","6","7","8","9","¹","²","³"]
            guard !["CON","PRN","AUX","NUL"].contains(base),
                  !numbered.contains(where: { base == "COM" + $0 || base == "LPT" + $0 }) else { throw TransferError.invalidPath }
        }
    }
    static func collisionKey(_ path: String) -> String {
        path.folding(options: .caseInsensitive, locale: Locale(identifier: "en_US_POSIX")).precomposedStringWithCanonicalMapping
    }
}
/// Phase0A fixed-chunk immutable file/folder manifest. The content hash binds
/// the job, relative tree, type, lengths, hashes and chunk size. This is not yet
/// the frozen cross-stack Transfer schema.
public struct TransferManifest: Equatable, Sendable {
    /// v1 固定分块，所有版本与 Windows 端都支持。
    public static let chunkBytes = 16 * 1024
    /// v2 大分块：每块都要在传输工作队列与文件存储之间往返数次，块越小越被往返延迟卡住；
    /// 实测 256 KiB 在雷电直连上只到 ~160 MB/s。双方协商 `.largeTransferChunks` 后才使用。
    public static let largeChunkBytes = 1024 * 1024
    public static let maximumChunkBytes = largeChunkBytes
    public static let maximumEntries = 4096
    public static let maximumEncodedBytes = 1024 * 1024
    public static let maximumTotalBytes: UInt64 = 8 * 1024 * 1024 * 1024
    public let transferID: UUID
    public let entries: [TransferEntry]
    public let totalBytes: UInt64
    public let sha256: Data
    public let chunkBytes: Int
    public init(transferID: UUID = UUID(), entries: [TransferEntry], chunkBytes: Int = Self.chunkBytes) throws {
        guard chunkBytes == Self.chunkBytes || chunkBytes == Self.largeChunkBytes else { throw TransferError.invalidManifest }
        guard !entries.isEmpty, entries.count <= Self.maximumEntries else { throw TransferError.tooLarge }
        let sorted = entries.sorted { $0.path.utf8.lexicographicallyPrecedes($1.path.utf8) }
        var keys: [String: String] = [:], tree: [String: TransferEntryKind] = [:], total: UInt64 = 0
        var canonical = Data("DF2FILES1\0".utf8)
        var uuid = transferID.uuid
        canonical.append(withUnsafeBytes(of: &uuid) { Data($0) })
        canonical.append(UInt64(chunkBytes).transferBytes); canonical.append(UInt64(sorted.count).transferBytes)
        for entry in sorted {
            // Revalidate even if a future caller constructs entries differently.
            _ = try TransferEntry(path: entry.path, kind: entry.kind, byteCount: entry.byteCount, sha256: entry.sha256)
            if let first = keys.updateValue(entry.path, forKey: TransferPath.collisionKey(entry.path)) {
                throw TransferError.nameConflict(first: first, second: entry.path)
            }
            let parts = entry.path.split(separator: "/")
            if parts.count > 1 {
                let parent = parts.dropLast().joined(separator: "/")
                guard tree[parent] == .directory else { throw TransferError.missingParent }
            }
            guard entry.byteCount <= Self.maximumTotalBytes - total else { throw TransferError.tooLarge }
            total += entry.byteCount; tree[entry.path] = entry.kind
            canonical.append(entry.kind.rawValue); canonical.append(UInt64(entry.path.utf8.count).transferBytes)
            canonical.append(Data(entry.path.utf8)); canonical.append(entry.byteCount.transferBytes)
            if let hash = entry.sha256 { canonical.append(hash) }
            guard canonical.count <= Self.maximumEncodedBytes else { throw TransferError.tooLarge }
        }
        self.transferID = transferID; self.entries = sorted; totalBytes = total; self.chunkBytes = chunkBytes
        sha256 = Data(SHA256.hash(data: canonical))
        _ = try encoded()
    }
    public func encoded() throws -> Data {
        let dto = ManifestDTO(version: chunkBytes == Self.chunkBytes ? 1 : 2, transferID: transferID, chunkBytes: chunkBytes,
                              entries: entries.map { .init(path: $0.path, kind: $0.kind, byteCount: $0.byteCount, sha256: $0.sha256) }, sha256: sha256)
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        let bytes = try encoder.encode(dto)
        guard bytes.count <= Self.maximumEncodedBytes else { throw TransferError.tooLarge }
        return bytes
    }
    public static func decode(_ bytes: Data) throws -> Self {
        guard bytes.count <= maximumEncodedBytes else { throw TransferError.tooLarge }
        guard let dto = try? JSONDecoder().decode(ManifestDTO.self, from: bytes),
              (dto.version == 1 && dto.chunkBytes == chunkBytes) || (dto.version == 2 && dto.chunkBytes == largeChunkBytes),
              dto.entries.count <= maximumEntries else { throw TransferError.invalidManifest }
        let manifest = try Self(transferID: dto.transferID, entries: dto.entries.map {
            try TransferEntry(path: $0.path, kind: $0.kind, byteCount: $0.byteCount, sha256: $0.sha256)
        }, chunkBytes: dto.chunkBytes)
        guard manifest.sha256 == dto.sha256 else { throw TransferError.invalidManifest }
        return manifest
    }
    public func chunkLength(fileIndex: Int, chunkIndex: UInt64) throws -> Int {
        guard entries.indices.contains(fileIndex), entries[fileIndex].kind == .file else { throw TransferError.missingFile }
        let size = entries[fileIndex].byteCount
        // Empty files have one explicit, empty terminal chunk.
        if size == 0 { guard chunkIndex == 0 else { throw TransferError.invalidChunk }; return 0 }
        let count = (size - 1) / UInt64(chunkBytes) + 1
        guard chunkIndex < count else { throw TransferError.invalidChunk }
        return Int(min(UInt64(chunkBytes), size - chunkIndex * UInt64(chunkBytes)))
    }
    public func chunkCount(fileIndex: Int) -> UInt64 {
        guard entries.indices.contains(fileIndex), entries[fileIndex].kind == .file else { return 0 }
        let size = entries[fileIndex].byteCount
        return size == 0 ? 1 : (size - 1) / UInt64(chunkBytes) + 1
    }
}
private struct ManifestDTO: Codable {
    struct Entry: Codable { let path: String; let kind: TransferEntryKind; let byteCount: UInt64; let sha256: Data? }
    let version: Int
    let transferID: UUID
    let chunkBytes: Int
    let entries: [Entry]
    let sha256: Data
}
private extension UInt64 { var transferBytes: Data { Data((0..<8).map { UInt8(truncatingIfNeeded: self >> ($0 * 8)) }) } }
