import Foundation

/// Control-plane wire messages for trusted peer-to-peer LAN app updates.
/// Chunk bodies use raw binary framing to avoid base64 overhead.
public enum UpdateWireMessage: Equatable, Sendable {
    public static let maximumBodyBytes = Int(UpdateLimits.maximumChunkBytes) + 64
    static let chunkHeaderBytes = 26

    case announce(PeerUpdateOffer)
    case request(releaseID: UUID, offset: UInt64, length: UInt32)
    case chunk(releaseID: UUID, offset: UInt64, data: Data, eof: Bool)
    case cancel(releaseID: UUID, reason: String)
    case trigger(releaseID: UUID)
    case triggerAck(releaseID: UUID, accepted: Bool, message: String)
    case version(PeerUpdateVersion)
    case offerRequest

    private struct CancelBody: Codable {
        let releaseID: String
        let reason: String
    }

    private struct TriggerBody: Codable {
        let releaseID: String
    }

    private struct TriggerAckBody: Codable {
        let releaseID: String
        let accepted: Bool
        let message: String
    }

    public func encoded() throws -> Data {
        switch self {
        case let .announce(offer):
            try offer.validate()
            let json = try JSONEncoder().encode(offer)
            guard json.count <= 8192 else { throw ControlProtocolError.tooLarge }
            return Data([1]) + json
        case let .request(releaseID, offset, length):
            guard length > 0, length <= UpdateLimits.maximumChunkBytes else {
                throw ControlProtocolError.malformed
            }
            var data = Data([2])
            data.append(releaseID.updateWireBytes)
            data.append(offset.updateLittleEndian)
            data.append(length.updateLittleEndian)
            return data
        case let .chunk(releaseID, offset, payload, eof):
            guard payload.count <= Int(UpdateLimits.maximumChunkBytes) else {
                throw ControlProtocolError.tooLarge
            }
            var data = Data([3])
            data.append(releaseID.updateWireBytes)
            data.append(offset.updateLittleEndian)
            data.append(eof ? 1 : 0)
            data.append(payload)
            return data
        case let .cancel(releaseID, reason):
            let clipped = String(reason.prefix(256))
            let json = try JSONEncoder().encode(CancelBody(releaseID: releaseID.uuidString.lowercased(), reason: clipped))
            guard json.count <= 2048 else { throw ControlProtocolError.tooLarge }
            return Data([4]) + json
        case let .trigger(releaseID):
            let json = try JSONEncoder().encode(TriggerBody(releaseID: releaseID.uuidString.lowercased()))
            return Data([5]) + json
        case let .triggerAck(releaseID, accepted, message):
            let clipped = String(message.prefix(256))
            let json = try JSONEncoder().encode(
                TriggerAckBody(releaseID: releaseID.uuidString.lowercased(), accepted: accepted, message: clipped)
            )
            guard json.count <= 2048 else { throw ControlProtocolError.tooLarge }
            return Data([6]) + json
        case let .version(info):
            guard info.release.isValid else { throw ControlProtocolError.malformed }
            let json = try JSONEncoder().encode(info)
            guard json.count <= 1024 else { throw ControlProtocolError.tooLarge }
            return Data([7]) + json
        case .offerRequest:
            return Data([8])
        }
    }

    public static func decode(_ bytes: Data) throws -> Self {
        let data = Data(bytes)
        guard let tag = data.first, data.count <= maximumBodyBytes else {
            throw ControlProtocolError.malformed
        }
        let body = Data(data.dropFirst())
        switch tag {
        case 1:
            guard body.count <= 8192,
                  let offer = try? JSONDecoder().decode(PeerUpdateOffer.self, from: body) else {
                throw ControlProtocolError.malformed
            }
            do { try offer.validate() } catch { throw ControlProtocolError.malformed }
            return .announce(offer)
        case 2:
            guard body.count == 28 else { throw ControlProtocolError.malformed }
            let id = body.updateWireUUID(at: 0)
            let offset = body.updateLittleEndianUInt64(at: 16)
            let length = body.updateLittleEndianUInt32(at: 24)
            guard length > 0, length <= UpdateLimits.maximumChunkBytes else {
                throw ControlProtocolError.malformed
            }
            return .request(releaseID: id, offset: offset, length: length)
        case 3:
            guard body.count >= 25 else { throw ControlProtocolError.malformed }
            let id = body.updateWireUUID(at: 0)
            let offset = body.updateLittleEndianUInt64(at: 16)
            let eofByte = body[24]
            guard eofByte <= 1 else { throw ControlProtocolError.malformed }
            let payload = Data(body.dropFirst(25))
            guard payload.count <= Int(UpdateLimits.maximumChunkBytes) else {
                throw ControlProtocolError.tooLarge
            }
            return .chunk(releaseID: id, offset: offset, data: payload, eof: eofByte == 1)
        case 4:
            guard body.count <= 2048,
                  let decoded = try? JSONDecoder().decode(CancelBody.self, from: body),
                  let id = UUID(uuidString: decoded.releaseID) else {
                throw ControlProtocolError.malformed
            }
            return .cancel(releaseID: id, reason: String(decoded.reason.prefix(256)))
        case 5:
            guard body.count <= 256,
                  let decoded = try? JSONDecoder().decode(TriggerBody.self, from: body),
                  let id = UUID(uuidString: decoded.releaseID) else {
                throw ControlProtocolError.malformed
            }
            return .trigger(releaseID: id)
        case 6:
            guard body.count <= 2048,
                  let decoded = try? JSONDecoder().decode(TriggerAckBody.self, from: body),
                  let id = UUID(uuidString: decoded.releaseID) else {
                throw ControlProtocolError.malformed
            }
            return .triggerAck(releaseID: id, accepted: decoded.accepted, message: String(decoded.message.prefix(256)))
        case 7:
            guard body.count <= 1024, let info = try? JSONDecoder().decode(PeerUpdateVersion.self, from: body),
                  info.release.isValid else { throw ControlProtocolError.malformed }
            return .version(info)
        case 8:
            guard body.isEmpty else { throw ControlProtocolError.malformed }
            return .offerRequest
        default:
            throw ControlProtocolError.malformed
        }
    }
}

private extension UUID {
    var updateWireBytes: Data {
        var raw = uuid
        return withUnsafeBytes(of: &raw) { Data($0) }
    }
}

private extension UInt64 {
    var updateLittleEndian: Data {
        Data((0..<8).map { UInt8(truncatingIfNeeded: self >> ($0 * 8)) })
    }
}

private extension UInt32 {
    var updateLittleEndian: Data {
        Data((0..<4).map { UInt8(truncatingIfNeeded: self >> ($0 * 8)) })
    }
}

private extension Data {
    func updateWireUUID(at i: Int) -> UUID {
        UUID(uuid: (
            self[i], self[i + 1], self[i + 2], self[i + 3],
            self[i + 4], self[i + 5], self[i + 6], self[i + 7],
            self[i + 8], self[i + 9], self[i + 10], self[i + 11],
            self[i + 12], self[i + 13], self[i + 14], self[i + 15]
        ))
    }

    func updateLittleEndianUInt64(at i: Int) -> UInt64 {
        (0..<8).reduce(0) { $0 | UInt64(self[i + $1]) << ($1 * 8) }
    }

    func updateLittleEndianUInt32(at i: Int) -> UInt32 {
        (0..<4).reduce(0) { $0 | UInt32(self[i + $1]) << ($1 * 8) }
    }
}
