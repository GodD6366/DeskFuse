import Foundation

/// A session-bound request or receipt. No password, input or account data can be carried.
public struct PeerScreenAction: Equatable, Sendable {
    public enum Kind: UInt8, Sendable {
        case lock = 1
        case wakeForAuthentication = 2
        case lockRequested = 3
        case wakeRequested = 4
        case denied = 5
        case unavailable = 6
        case alreadyActive = 7
        /// The OS reported a locked-to-active transition. This says nothing about the authentication method.
        case unlocked = 8
    }

    static let hello = ControlHelloExtension(type: 0x4C4B, value: Data([1]))
    static let tag: UInt8 = 0x21
    public let kind: Kind
    public let requestID: UUID

    public init(_ kind: Kind, requestID: UUID = UUID()) {
        self.kind = kind
        self.requestID = requestID
    }

    var payload: Data {
        var raw = requestID.uuid
        return Data([kind.rawValue]) + withUnsafeBytes(of: &raw) { Data($0) }
    }

    init?(payload: Data) {
        guard payload.count == 17, let first = payload.first, let kind = Kind(rawValue: first) else { return nil }
        self.kind = kind
        requestID = UUID(uuid: payload.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 1, as: uuid_t.self) })
    }
}
