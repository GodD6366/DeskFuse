import Foundation

public enum PairingWireError: String, Error, Sendable {
    case malformed, unsupportedVersion, unexpectedMessage, unexpectedStream, messageLimit, backpressure, closed
}

/// Phase 0A exploratory dialect, not the frozen Protobuf/schema. Even an
/// authenticated pairing connection can only carry these bounded messages.
public enum PairingMessage: Equatable, Sendable {
    public static let maximumBodyBytes = 512
    private static let magic = Data("DF2PAIR1".utf8)
    case hello(device: DeviceID, role: PairingRole, nonce: Data)
    case deviceName(String)
    case confirm(Data)
    case cancel(Data)
    /// Same manually selected host, new pinned listener port. Never an arbitrary
    /// address supplied by the peer; the context and complete pin remain required.
    case pinnedEndpoint(contextID: Data, port: UInt16)
    case complete(Data)
    case mainEndpoint(contextID: Data, port: UInt16)

    public func framed() throws -> Data {
        var body = Self.magic
        switch self {
        case let .hello(device, role, nonce):
            guard nonce.count == 32 else { throw PairingWireError.malformed }
            body.append(contentsOf: [1, 2, 0, role == .initiator ? 0 : 1])
            body.append(contentsOf: device.spkiSHA256)
            body.append(nonce)
        case let .deviceName(name):
            guard Self.validDeviceName(name) else { throw PairingWireError.malformed }
            body.append(6); body.append(Data(name.utf8))
        case let .confirm(context): try appendContext(context, tag: 2, to: &body)
        case let .cancel(context): try appendContext(context, tag: 3, to: &body)
        case let .pinnedEndpoint(context, port):
            guard port > 0 else { throw PairingWireError.malformed }
            try appendContext(context, tag: 4, to: &body)
            body.append(contentsOf: [UInt8(truncatingIfNeeded: port), UInt8(port >> 8)])
        case let .complete(context): try appendContext(context, tag: 5, to: &body)
        case let .mainEndpoint(context, port):
            guard port > 0 else { throw PairingWireError.malformed }
            try appendContext(context, tag: 7, to: &body)
            body.append(contentsOf: [UInt8(truncatingIfNeeded: port), UInt8(port >> 8)])
        }
        guard body.count <= Self.maximumBodyBytes else { throw PairingWireError.malformed }
        return UInt32(body.count).littleEndianData + body
    }
    public static func decode(_ bytes: Data) throws -> Self {
        let data = Data(bytes)
        guard (9...maximumBodyBytes).contains(data.count), Data(data.prefix(8)) == magic else { throw PairingWireError.malformed }
        let tag = data[8]
        if tag == 1 {
            guard data.count == 76, data[11] <= 1 else { throw PairingWireError.malformed }
            guard data[9] == 2, data[10] == 0 else { throw PairingWireError.unsupportedVersion }
            return .hello(device: try DeviceID(spkiSHA256: Array(data[12..<44])), role: data[11] == 0 ? .initiator : .acceptor, nonce: data.subdata(in: 44..<76))
        }
        if tag == 6 {
            guard let name = String(data: data.dropFirst(9), encoding: .utf8), validDeviceName(name) else { throw PairingWireError.malformed }
            return .deviceName(name)
        }
        guard data.count == ((tag == 4 || tag == 7) ? 43 : 41) else { throw PairingWireError.malformed }
        let context = data.subdata(in: 9..<41)
        switch tag {
        case 2: return .confirm(context)
        case 3: return .cancel(context)
        case 4, 7:
            let port = UInt16(data[41]) | UInt16(data[42]) << 8
            guard port > 0 else { throw PairingWireError.malformed }
            return tag == 4 ? .pinnedEndpoint(contextID: context, port: port) : .mainEndpoint(contextID: context, port: port)
        case 5: return .complete(context)
        default: throw PairingWireError.malformed
        }
    }
    public static func validDeviceName(_ name: String) -> Bool {
        !name.isEmpty && name.utf8.count <= 128 && name == name.trimmingCharacters(in: .whitespacesAndNewlines) &&
        !name.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) || CharacterSet(charactersIn: "\u{202A}\u{202B}\u{202C}\u{202D}\u{202E}\u{2066}\u{2067}\u{2068}\u{2069}").contains($0) }
    }
    private func appendContext(_ context: Data, tag: UInt8, to body: inout Data) throws {
        guard context.count == 32 else { throw PairingWireError.malformed }
        body.append(tag); body.append(context)
    }
}

/// One process-local monotonic clock shared by the network owner and actor.
/// ContinuousClock includes system sleep; remote timestamps never enter it.
public enum NativePairingClock {
    private static let origin = ContinuousClock.now
    public static var milliseconds: UInt64 {
        let elapsed = origin.duration(to: .now).components
        return UInt64(elapsed.seconds) * 1000 + UInt64(elapsed.attoseconds / 1_000_000_000_000_000)
    }
}
