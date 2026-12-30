import CryptoKit
import Foundation

/// Fully verified, transient bytes for capture or an eager system publication.
/// This is deliberately separate from the 8MiB long-lived provider cache. The
/// capture/store worker may hold up to 160MiB (aligned with Windows 8K worst-case
/// screenshot ceiling); no network or disk read belongs in a synchronous
/// pasteboard render callback.
public struct MaterializedClipboard: Sendable {
    public static let maximumBytes = 160 * 1024 * 1024
    public let offer: ClipboardOffer
    public let bytes: [String: Data]
    public var byteCount: Int { bytes.values.reduce(0) { $0 + $1.count } }
    public var fitsProviderCache: Bool { byteCount <= PreparedClipboard.maximumCacheBytes }

    public init(source: DeviceID, bytes: [String: Data], concealed: Bool = false) throws {
        try Self.checkSize(bytes)
        let representations = try bytes.map { type, value in
            try ClipboardRepresentation(type: type, blobID: UUID(), byteCount: value.count, sha256: Data(SHA256.hash(data: value)),
                                        inlineBytes: type == "public.utf8-plain-text" && value.count <= 16 * 1024 ? value : nil)
        }
        offer = try ClipboardOffer(entryID: UUID(), source: source, representations: representations,
                                   retentionMilliseconds: concealed ? 60_000 : 600_000, concealed: concealed)
        self.bytes = bytes
    }
    public init(offer: ClipboardOffer, bytes: [String: Data]) throws {
        try Self.checkSize(bytes)
        guard Set(bytes.keys) == Set(offer.representations.map(\.type)) else { throw ClipboardError.noRepresentation }
        for item in offer.representations {
            guard let value = bytes[item.type], value.count == item.byteCount else { throw ClipboardError.lengthMismatch }
            guard Data(SHA256.hash(data: value)) == item.sha256 else { throw ClipboardError.hashMismatch }
        }
        self.offer = offer; self.bytes = bytes
    }
    public func providerCache() throws -> PreparedClipboard {
        try PreparedClipboard(offer: offer, downloaded: fitsProviderCache ? bytes : [:])
    }
    private static func checkSize(_ bytes: [String: Data]) throws {
        guard !bytes.isEmpty, bytes.count <= 32 else { throw ClipboardError.noRepresentation }
        var size = 0
        for value in bytes.values {
            guard value.count <= maximumBytes - size else { throw ClipboardError.cacheLimit }
            size += value.count
        }
    }
}
