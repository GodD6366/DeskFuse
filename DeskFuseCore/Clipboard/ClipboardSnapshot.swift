import CryptoKit
import Foundation

public enum ClipboardError: String, Error, Sendable {
    case unsupportedFormat, duplicateFormat, invalidMetadata, hashMismatch, lengthMismatch
    case cacheLimit, noRepresentation, publicationFailed, ownershipChanged, expired, invalidated
}

public struct ClipboardRepresentation: Equatable, Sendable {
    public let type: String
    public let blobID: UUID
    public let byteCount: Int
    public let sha256: Data
    public let inlineBytes: Data?

    public init(type: String, blobID: UUID, byteCount: Int, sha256: Data, inlineBytes: Data? = nil) throws {
        guard Self.allowedType(type), byteCount >= 0, byteCount <= 1_073_741_824,
              sha256.count == 32 else { throw ClipboardError.invalidMetadata }
        if let inlineBytes {
            guard type == "public.utf8-plain-text", inlineBytes.count <= 16 * 1024,
                  String(data: inlineBytes, encoding: .utf8) != nil else { throw ClipboardError.invalidMetadata }
            guard inlineBytes.count == byteCount else { throw ClipboardError.lengthMismatch }
            guard Data(SHA256.hash(data: inlineBytes)) == sha256 else { throw ClipboardError.hashMismatch }
        }
        self.type = type
        self.blobID = blobID
        self.byteCount = byteCount
        self.sha256 = sha256
        self.inlineBytes = inlineBytes
    }

    public static func allowedType(_ type: String) -> Bool {
        guard !type.isEmpty, type.utf8.count <= 256,
              type.unicodeScalars.allSatisfy({ $0.isASCII && !CharacterSet.controlCharacters.contains($0) }) else { return false }
        // Files must go through a verified local Transfer materialization path.
        return !["public.file-url", "nsfilenamespboardtype", "nsfilespromisepboardtype",
                 "com.apple.pasteboard.promised-file-url", "com.apple.pasteboard.promised-file-content-type",
                 "cc.godd.deskfuse.origin"].contains(type.lowercased())
    }
}

public struct ClipboardOffer: Equatable, Sendable {
    public let entryID: UUID
    public let source: DeviceID
    public let representations: [ClipboardRepresentation]
    public let retentionMilliseconds: UInt64
    public let contentHash: Data
    public let concealed: Bool

    public init(entryID: UUID, source: DeviceID, representations: [ClipboardRepresentation],
                retentionMilliseconds: UInt64, concealed: Bool = false) throws {
        guard !representations.isEmpty, representations.count <= 32,
              retentionMilliseconds > 0, retentionMilliseconds <= 600_000 else { throw ClipboardError.invalidMetadata }
        let sorted = representations.sorted { $0.type < $1.type }
        guard Set(sorted.map(\.type)).count == sorted.count, Set(sorted.map(\.blobID)).count == sorted.count else {
            throw ClipboardError.duplicateFormat
        }
        self.entryID = entryID
        self.source = source
        self.representations = sorted
        self.retentionMilliseconds = retentionMilliseconds
        self.concealed = concealed
        // Candidate canonical content hash binds formats/length/hash, not mutable
        // IDs or timestamps. Must be frozen with cross-stack vectors in Phase 0B.
        var canonical = Data("DeskFuse/v2/clipboard-content\0".utf8)
        for item in sorted {
            canonical.append(UInt32(item.type.utf8.count).littleEndianData)
            canonical.append(Data(item.type.utf8))
            canonical.append(UInt32(item.byteCount).littleEndianData)
            canonical.append(item.sha256)
        }
        contentHash = Data(SHA256.hash(data: canonical))
    }
}

/// Materialize source bytes BEFORE publishing an Offer. Later copies produce new
/// Blob IDs and cannot mutate already announced representations.
public struct LocalClipboardSnapshot: Sendable {
    public let offer: ClipboardOffer
    public let bytes: [String: Data]

    public init(source: DeviceID, bytes: [String: Data], retentionMilliseconds: UInt64 = 600_000, concealed: Bool = false) throws {
        guard !bytes.isEmpty, bytes.count <= 32 else { throw ClipboardError.noRepresentation }
        // This in-memory PoC is intentionally bounded. Large sources need the
        // later streaming disk/Blob store and are not silently brought into RAM.
        guard bytes.values.reduce(0, { $0 + $1.count }) <= PreparedClipboard.maximumCacheBytes else { throw ClipboardError.cacheLimit }
        let representations = try bytes.map { type, payload in
            try ClipboardRepresentation(type: type, blobID: UUID(), byteCount: payload.count,
                                        sha256: Data(SHA256.hash(data: payload)),
                                        inlineBytes: type == "public.utf8-plain-text" && payload.count <= 16 * 1024 ? payload : nil)
        }
        offer = try ClipboardOffer(entryID: UUID(), source: source, representations: representations,
                                   retentionMilliseconds: retentionMilliseconds, concealed: concealed)
        self.bytes = bytes
    }
}

/// Cache entries are hash/length checked OUTSIDE the synchronous system provider.
/// Missing representations stay missing; an empty Data is not a substitute.
public struct PreparedClipboard: Sendable {
    public static let maximumCacheBytes = 8 * 1024 * 1024
    public let offer: ClipboardOffer
    public let cachedBytes: [String: Data]

    public init(offer: ClipboardOffer, downloaded: [String: Data] = [:]) throws {
        var cached: [String: Data] = [:]
        let formats = Dictionary(uniqueKeysWithValues: offer.representations.map { ($0.type, $0) })
        for (type, bytes) in downloaded {
            guard let metadata = formats[type] else { throw ClipboardError.unsupportedFormat }
            guard bytes.count == metadata.byteCount else { throw ClipboardError.lengthMismatch }
            guard Data(SHA256.hash(data: bytes)) == metadata.sha256 else { throw ClipboardError.hashMismatch }
            cached[type] = bytes
        }
        for representation in offer.representations {
            if let bytes = representation.inlineBytes { cached[representation.type] = bytes }
        }
        guard cached.values.reduce(0, { $0 + $1.count }) <= Self.maximumCacheBytes else { throw ClipboardError.cacheLimit }
        self.offer = offer
        cachedBytes = cached
    }
}
