import Foundation

public enum ClipboardWireError: String, Error, Sendable {
    case malformed, tooLarge, sourceMismatch, notAllowed, missingOffer, immutableConflict, invalidRequest, expired, requiresBulk
}
public enum ClipboardWireStatus: UInt8, Codable, Sendable {
    /// Receipt acknowledges the Offer, not OS paste or complete Blob download.
    case accepted = 1, permissionDenied, unavailable, expired, requiresBulk, failed
}

/// Phase0A application dialect. Its outer Control message binds a mutually
/// Ready session; these object IDs are scoped to that one authorized peer owner.
/// No file URL/path or executable instruction belongs to this protocol.
public enum ClipboardWireMessage: Equatable, Sendable {
    public static let maximumBodyBytes = 64 * 1024
    public static let maximumChunkBytes = 16 * 1024
    public static let maximumMainBlobBytes = 1024 * 1024
    private static let magic = Data("DF2CLIP1".utf8)
    case offer(ClipboardOffer)
    case withdraw(offerID: UUID)
    case receipt(offerID: UUID, status: ClipboardWireStatus)
    case pull(offerID: UUID, blobID: UUID, requestID: UUID, offset: UInt32)
    case chunk(requestID: UUID, offset: UInt32, bytes: Data, final: Bool)
    case unavailable(requestID: UUID, status: ClipboardWireStatus)

    public func encoded() throws -> Data {
        var bytes = Self.magic
        switch self {
        case let .offer(offer):
            bytes.append(1)
            bytes.append(try JSONEncoder().encode(OfferDTO(offer)))
        case let .withdraw(offerID): bytes.append(6); bytes.append(offerID.clipboardBytes)
        case let .receipt(offerID, status): bytes.append(2); bytes.append(offerID.clipboardBytes); bytes.append(status.rawValue)
        case let .pull(offerID, blobID, requestID, offset):
            guard offset <= Self.maximumMainBlobBytes else { throw ClipboardWireError.tooLarge }
            bytes.append(3); bytes.append(offerID.clipboardBytes); bytes.append(blobID.clipboardBytes); bytes.append(requestID.clipboardBytes); bytes.append(offset.littleEndianData)
        case let .chunk(requestID, offset, chunk, final):
            guard chunk.count <= Self.maximumChunkBytes, offset <= Self.maximumMainBlobBytes,
                  Int(offset) + chunk.count <= Self.maximumMainBlobBytes, final || !chunk.isEmpty else { throw ClipboardWireError.tooLarge }
            bytes.append(4); bytes.append(requestID.clipboardBytes); bytes.append(offset.littleEndianData); bytes.append(final ? 1 : 0); bytes.append(chunk)
        case let .unavailable(requestID, status):
            guard status != .accepted else { throw ClipboardWireError.malformed }
            bytes.append(5); bytes.append(requestID.clipboardBytes); bytes.append(status.rawValue)
        }
        guard bytes.count <= Self.maximumBodyBytes else { throw ClipboardWireError.tooLarge }
        return bytes
    }
    public static func decode(_ input: Data) throws -> Self {
        let bytes = Data(input)
        guard (9...maximumBodyBytes).contains(bytes.count), Data(bytes.prefix(8)) == magic else { throw ClipboardWireError.malformed }
        switch bytes[8] {
        case 1:
            guard let dto = try? JSONDecoder().decode(OfferDTO.self, from: bytes.dropFirst(9)) else { throw ClipboardWireError.malformed }
            return .offer(try dto.validated())
        case 6:
            guard bytes.count == 25 else { throw ClipboardWireError.malformed }
            return .withdraw(offerID: uuid(bytes, at: 9))
        case 2, 5:
            guard bytes.count == 26, let status = ClipboardWireStatus(rawValue: bytes[25]) else { throw ClipboardWireError.malformed }
            if bytes[8] == 5 {
                guard status != .accepted else { throw ClipboardWireError.malformed }
                return .unavailable(requestID: uuid(bytes, at: 9), status: status)
            }
            return .receipt(offerID: uuid(bytes, at: 9), status: status)
        case 3:
            guard bytes.count == 61 else { throw ClipboardWireError.malformed }
            let offset = bytes.littleEndianUInt32(at: 57)
            guard offset <= maximumMainBlobBytes else { throw ClipboardWireError.tooLarge }
            return .pull(offerID: uuid(bytes, at: 9), blobID: uuid(bytes, at: 25), requestID: uuid(bytes, at: 41), offset: offset)
        case 4:
            guard (30...(30 + maximumChunkBytes)).contains(bytes.count), bytes[29] <= 1 else { throw ClipboardWireError.malformed }
            let offset = bytes.littleEndianUInt32(at: 25)
            let chunk = Data(bytes.dropFirst(30))
            guard offset <= maximumMainBlobBytes, Int(offset) + chunk.count <= maximumMainBlobBytes,
                  bytes[29] == 1 || !chunk.isEmpty else { throw ClipboardWireError.tooLarge }
            return .chunk(requestID: uuid(bytes, at: 9), offset: offset, bytes: chunk, final: bytes[29] == 1)
        default: throw ClipboardWireError.malformed
        }
    }
    private static func uuid(_ bytes: Data, at i: Int) -> UUID {
        UUID(uuid: (bytes[i], bytes[i+1], bytes[i+2], bytes[i+3], bytes[i+4], bytes[i+5], bytes[i+6], bytes[i+7],
                    bytes[i+8], bytes[i+9], bytes[i+10], bytes[i+11], bytes[i+12], bytes[i+13], bytes[i+14], bytes[i+15]))
    }
}

private extension UUID {
    var clipboardBytes: Data { var value = uuid; return withUnsafeBytes(of: &value) { Data($0) } }
}

private struct OfferDTO: Codable {
    struct Representation: Codable {
        let type: String
        let blobID: UUID
        let byteCount: Int
        let sha256: Data
        let inlineBytes: Data?
    }
    let entryID: UUID
    let source: [UInt8]
    let representations: [Representation]
    let retentionMilliseconds: UInt64
    let contentHash: Data
    let concealed: Bool?
    init(_ offer: ClipboardOffer) {
        entryID = offer.entryID; source = offer.source.spkiSHA256; retentionMilliseconds = offer.retentionMilliseconds; contentHash = offer.contentHash
        concealed = offer.concealed ? true : nil
        representations = offer.representations.map { Representation(type: $0.type, blobID: $0.blobID, byteCount: $0.byteCount, sha256: $0.sha256, inlineBytes: $0.inlineBytes) }
    }
    func validated() throws -> ClipboardOffer {
        guard (1...32).contains(representations.count), contentHash.count == 32 else { throw ClipboardWireError.malformed }
        let items = try representations.map { try ClipboardRepresentation(type: $0.type, blobID: $0.blobID, byteCount: $0.byteCount, sha256: $0.sha256, inlineBytes: $0.inlineBytes) }
        let offer = try ClipboardOffer(entryID: entryID, source: DeviceID(spkiSHA256: source), representations: items,
                                       retentionMilliseconds: retentionMilliseconds, concealed: concealed ?? false)
        guard offer.contentHash == contentHash else { throw ClipboardError.hashMismatch }
        return offer
    }
}
