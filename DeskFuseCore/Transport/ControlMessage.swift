import Foundation

public enum ControlProtocolError: String, Error, Sendable {
    case malformed, tooLarge, truncated, closed, assemblyTimeout, clockRegression, messageFlood
    case incompatible, identityChanged, bindingMismatch, unexpectedMessage, unexpectedStream
    case handshakeTimeout, heartbeatTimeout, notReady, unsupportedCapability, backpressure
}

public struct ControlCapabilities: OptionSet, Equatable, Sendable {
    public let rawValue: UInt32
    public init(rawValue: UInt32) { self.rawValue = rawValue }
    public static let heartbeat = Self(rawValue: 1 << 0)
    /// Phase 0A arbitrary-byte delivery probe, NOT clipboard/input authorization.
    public static let deliveryProbe = Self(rawValue: 1 << 1)
    public static let clipboard = Self(rawValue: 1 << 2)
    public static let input = Self(rawValue: 1 << 3)
    public static let bulk = Self(rawValue: 1 << 4)
    public static let transfer = Self(rawValue: 1 << 5)
    public static let inputReceipts = Self(rawValue: 1 << 6)
    public static let mouseProfiles = Self(rawValue: 1 << 7)
    public static let workflows = Self(rawValue: 1 << 8)
    /// Audio Control negotiation only. Media never travels on this stream, and
    /// enabling the capability does not grant any local audio access.
    public static let audio = Self(rawValue: 1 << 9)
    /// Remote workflow trigger/result. Negotiation only: running anything still
    /// requires an explicit, session-bound local grant on the receiver.
    public static let workflowRemote = Self(rawValue: 1 << 10)
    /// Independent, bounded main `.data` streams for file bodies. This is a
    /// transport capability, never file authorization: every stream header is
    /// still bound to the authenticated main binding and one transfer request.
    public static let dataStreams = Self(rawValue: 1 << 11)
    /// Trusted peer-to-peer LAN app updates over the authenticated Control stream.
    public static let updates = Self(rawValue: 1 << 12)
    public static let updateVersion = Self(rawValue: 1 << 13)
    public static let clipboardFiles = Self(rawValue: 1 << 14)
    /// Synchronized 2D screen layout positions and display wallpaper thumbnails.
    public static let screenLayoutSync = Self(rawValue: 1 << 15)
    /// Lets a peer on an older build ask a newer peer to announce its package.
    public static let updatePull = Self(rawValue: 1 << 16)
    /// Lets a peer request fresh display wallpaper thumbnails on demand (e.g. when opening InputPage).
    public static let wallpaperPull = Self(rawValue: 1 << 17)
    public static let inputAppleFn = Self(rawValue: 1 << 18)
    /// Exchanges controller role presence, Wi-Fi scene SSID, and handover selections.
    public static let inputEnvironment = Self(rawValue: 1 << 19)
    public static let inputMacAux = Self(rawValue: 1 << 20)
    /// Exchanges peer IPv4 addresses and UDP echo probe port for lowest-latency link selection.
    public static let routeProbe = Self(rawValue: 1 << 21)
    public static let remoteView = Self(rawValue: 1 << 22)
    /// Exchanges trusted network membership roster so peers sharing a member auto-pair and mesh.
    public static let networkMembership = Self(rawValue: 1 << 23)
    /// Replicates favorited entries, custom lists, memberships, and their payloads across reconnects.
    public static let clipboardCollections = Self(rawValue: 1 << 24)
    /// Semantic trackpad gestures and scroll phases; the receiver performs them natively.
    public static let inputTrackpad = Self(rawValue: 1 << 25)
    /// File bodies may use 256 KiB manifest chunks (manifest v2) on main data streams.
    public static let largeTransferChunks = Self(rawValue: 1 << 26)
    /// File bodies use the dedicated Bulk connection (ADR-002) instead of main `.data` streams,
    /// so bulk traffic never shares the main connection's congestion window or send queue.
    public static let transferLink = Self(rawValue: 1 << 27)
    /// Permanently reserved: legacy cross-screen drag / early shelf used bit 28 with incompatible wire payloads.
    /// NEVER reuse or advertise bit 28.
    public static let reservedLegacyBit28RawValue: UInt32 = 1 << 28
    public static let sharedShelf = Self(rawValue: 1 << 29)
    /// Synchronizes shelf hide events and normalized relative display anchors across participating peers.
    public static let sharedShelfSync = Self(rawValue: 1 << 30)
    /// Allows concealed/password-manager clipboard offers that sync to the peer's system clipboard without recording in history.
    public static let clipboardConcealed = Self(rawValue: 1 << 31)
    /// File drag also requires its own Hello extension. No bit remains in the 32-bit mask.
    public static let fileDragRequirements: Self = [.input, .transfer, .bulk, .transferLink]
}

public struct ControlBinding: Equatable, Sendable {
    public let sessionID: UUID
    public let generation: UInt64
    public init(sessionID: UUID, generation: UInt64) { self.sessionID = sessionID; self.generation = generation }
    public static func fresh() throws -> Self {
        let bytes = Array(try SecureRandom.bytes(count: 16))
        return Self(sessionID: uuid(bytes), generation: 1)
    }
}

public struct ControlHelloExtension: Equatable, Sendable {
    public let type: UInt16
    public let value: Data
    public init(type: UInt16, value: Data) { self.type = type; self.value = value }
}

public struct ControlHello: Equatable, Sendable {
    public static let fixedBodyBytes = 82
    public static let maximumBodyBytes = 4096
    public let device: DeviceID
    public let initiator: Bool
    public let binding: ControlBinding
    public let version: UInt32
    public let capabilities: ControlCapabilities
    public let required: ControlCapabilities
    public let receiveMaximum: Int
    /// Optional trailing TLV extensions (`[type:u16 LE][len:u16 LE][value]`).
    /// When empty, Hello encodes to the exact legacy 82 bytes for full backwards compatibility.
    var windowsRdpPort: UInt16? {
        extensions.first { $0.type == 0x5244 && $0.value.count == 2 }?.value.littleEndianUInt16(at: 0)
    }
    public let extensions: [ControlHelloExtension]

    public init(device: DeviceID, initiator: Bool, binding: ControlBinding, version: UInt32 = 2,
                capabilities: ControlCapabilities, required: ControlCapabilities, receiveMaximum: Int,
                extensions: [ControlHelloExtension] = []) {
        self.device = device; self.initiator = initiator; self.binding = binding; self.version = version
        self.capabilities = capabilities; self.required = required; self.receiveMaximum = receiveMaximum
        self.extensions = extensions
    }
}

/// Exploratory fixed-field dialect, deliberately domain separated from a future
/// generated Protobuf contract. No spec/ or cross-stack compatibility is claimed.
public enum ControlMessage: Equatable, Sendable {
    static let updateEnvelopeBytes = 25
    public static let maximumBodyBytes = 4 * 1024 * 1024
    public static let minimumReceiveMaximum = 256
    private static let magic = Data("DF2POC01".utf8)
    case hello(ControlHello)
    case ready(ControlBinding, trusted: Bool)
    case ping(ControlBinding, UInt64)
    case pong(ControlBinding, UInt64)
    case deliveryProbe(ControlBinding, Data)
    case clipboard(ControlBinding, ClipboardWireMessage)
    case inputLease(ControlBinding, InputLeaseWireMessage)
    case bulk(ControlBinding, BulkControlMessage)
    case transfer(ControlBinding, TransferControlMessage)
    case mouseProfile(ControlBinding, MouseProfileWireMessage)
    case workflow(ControlBinding, WorkflowSyncMessage)
    case audio(ControlBinding, AudioControlMessage)
    case workflowRemote(ControlBinding, WorkflowRemoteMessage)
    case update(ControlBinding, UpdateWireMessage)
    case routeEndpoints(ControlBinding, PeerRouteAdvertisement)
    case networkMembership(ControlBinding, NetworkMembershipMessage)
    case clipboardCollections(ControlBinding, ClipboardCollectionSyncMessage)
    /// Forward-compatible container for unknown business control tags (or unknown sub-payloads
    /// decoded via `decodeForwardCompatible`), preserving the session binding for validation.
    case unknown(tag: UInt8, binding: ControlBinding, payload: Data)

    var businessBinding: ControlBinding? {
        switch self {
        case .hello, .ready, .ping, .pong: nil
        case let .deliveryProbe(b, _), let .clipboard(b, _), let .inputLease(b, _),
             let .bulk(b, _), let .transfer(b, _), let .mouseProfile(b, _),
             let .workflow(b, _), let .audio(b, _), let .workflowRemote(b, _),
             let .update(b, _), let .routeEndpoints(b, _), let .networkMembership(b, _),
             let .clipboardCollections(b, _), let .unknown(_, b, _):
            b
        }
    }

    public func framed(maximum: Int = Self.maximumBodyBytes) throws -> Data {
        var body: Data
        switch self {
        case let .hello(hello):
            guard (Self.minimumReceiveMaximum...Self.maximumBodyBytes).contains(hello.receiveMaximum) else { throw ControlProtocolError.malformed }
            body = Data([1]) + Self.magic + hello.version.littleEndianData + Data(hello.device.spkiSHA256)
            body.append(hello.initiator ? 1 : 0)
            body.append(hello.binding.encoded)
            body.append(hello.capabilities.rawValue.littleEndianData)
            body.append(hello.required.rawValue.littleEndianData)
            body.append(UInt32(hello.receiveMaximum).littleEndianData)
            for ext in hello.extensions {
                guard ext.value.count <= Int(UInt16.max) else { throw ControlProtocolError.tooLarge }
                body.append(ext.type.littleEndianData)
                body.append(UInt16(ext.value.count).littleEndianData)
                body.append(ext.value)
            }
            guard body.count <= ControlHello.maximumBodyBytes else { throw ControlProtocolError.tooLarge }
        case let .ready(binding, trusted): body = Data([2]) + binding.encoded + Data([trusted ? 1 : 0])
        case let .ping(binding, nonce): body = Data([3]) + binding.encoded + nonce.controlBytes
        case let .pong(binding, nonce): body = Data([4]) + binding.encoded + nonce.controlBytes
        case let .deliveryProbe(binding, bytes):
            guard bytes.count <= Self.maximumBodyBytes - 25 else { throw ControlProtocolError.tooLarge }
            body = Data([5]) + binding.encoded + bytes
        case let .clipboard(binding, message): body = Data([6]) + binding.encoded + (try message.encoded())
        case let .inputLease(binding, message): body = Data([7]) + binding.encoded + (try message.encoded())
        case let .transfer(binding, message): body = Data([9]) + binding.encoded + (try message.encoded())
        case let .bulk(binding, message): body = Data([8]) + binding.encoded + (try message.encoded())
        case let .mouseProfile(binding, message): body = Data([10]) + binding.encoded + (try message.encoded())
        case let .workflow(binding, message): body = Data([11]) + binding.encoded + (try message.encoded())
        case let .audio(binding, message): body = Data([12]) + binding.encoded + (try message.encoded())
        case let .workflowRemote(binding, message): body = Data([13]) + binding.encoded + (try message.encoded())
        case let .update(binding, message): body = Data([14]) + binding.encoded + (try message.encoded())
        case let .routeEndpoints(binding, ad): body = Data([15]) + binding.encoded + (try ad.encoded())
        case let .networkMembership(binding, message): body = Data([16]) + binding.encoded + (try message.encoded())
        case let .clipboardCollections(binding, message): body = Data([17]) + binding.encoded + (try message.encoded())
        case let .unknown(tag, binding, payload):
            guard tag >= 5, payload.count <= Self.maximumBodyBytes - 25 else { throw ControlProtocolError.malformed }
            body = Data([tag]) + binding.encoded + payload
        }
        guard body.count <= maximum, body.count <= Self.maximumBodyBytes else { throw ControlProtocolError.tooLarge }
        return UInt32(body.count).littleEndianData + body
    }

    public static func decode(_ body: Data) throws -> Self {
        guard let tag = body.first, body.count <= maximumBodyBytes else { throw ControlProtocolError.malformed }
        let data = Data(body) // All offsets below are relative to a zero-based value.
        if tag == 1 {
            guard data.count >= ControlHello.fixedBodyBytes, data.count <= ControlHello.maximumBodyBytes,
                  data.subdata(in: 1..<9) == magic, data[45] <= 1 else { throw ControlProtocolError.malformed }
            let maximum = Int(data.littleEndianUInt32(at: 78))
            guard (minimumReceiveMaximum...maximumBodyBytes).contains(maximum) else { throw ControlProtocolError.malformed }
            var extensions: [ControlHelloExtension] = []
            var cursor = ControlHello.fixedBodyBytes
            while cursor < data.count {
                guard data.count - cursor >= 4 else { throw ControlProtocolError.malformed }
                let extType = data.littleEndianUInt16(at: cursor)
                let extLength = Int(data.littleEndianUInt16(at: cursor + 2))
                cursor += 4
                guard data.count - cursor >= extLength else { throw ControlProtocolError.malformed }
                extensions.append(ControlHelloExtension(type: extType, value: Data(data[cursor..<(cursor + extLength)])))
                cursor += extLength
            }
            return .hello(ControlHello(device: try DeviceID(spkiSHA256: Array(data[13..<45])), initiator: data[45] == 1,
                                       binding: binding(data, at: 46), version: data.littleEndianUInt32(at: 9),
                                       capabilities: .init(rawValue: data.littleEndianUInt32(at: 70)),
                                       required: .init(rawValue: data.littleEndianUInt32(at: 74)),
                                       receiveMaximum: maximum, extensions: extensions))
        }
        guard data.count >= 25 else { throw ControlProtocolError.malformed }
        let binding = binding(data, at: 1)
        switch tag {
        case 2:
            guard data.count == 26, data[25] <= 1 else { throw ControlProtocolError.malformed }
            return .ready(binding, trusted: data[25] == 1)
        case 3, 4:
            guard data.count == 33, data.controlUInt64(at: 25) > 0 else { throw ControlProtocolError.malformed }
            return tag == 3 ? .ping(binding, data.controlUInt64(at: 25)) : .pong(binding, data.controlUInt64(at: 25))
        case 5: return .deliveryProbe(binding, Data(data.dropFirst(25)))
        case 6:
            guard data.count <= 25 + ClipboardWireMessage.maximumBodyBytes else { throw ControlProtocolError.tooLarge }
            return .clipboard(binding, try ClipboardWireMessage.decode(Data(data.dropFirst(25))))
        case 7:
            guard data.count <= 25 + InputLeaseWireMessage.maximumBodyBytes else { throw ControlProtocolError.tooLarge }
            return .inputLease(binding, try InputLeaseWireMessage.decode(Data(data.dropFirst(25))))
        case 9: return .transfer(binding, try TransferControlMessage.decode(Data(data.dropFirst(25))))
        case 8: return .bulk(binding, try BulkControlMessage.decode(Data(data.dropFirst(25))))
        case 10: return .mouseProfile(binding, try MouseProfileWireMessage.decode(Data(data.dropFirst(25))))
        case 11: return .workflow(binding, try WorkflowSyncMessage.decode(Data(data.dropFirst(25))))
        case 12:
            guard data.count == 25 + AudioControlMessage.encodedBytes else { throw ControlProtocolError.malformed }
            return .audio(binding, try AudioControlMessage.decode(Data(data.dropFirst(25))))
        case 13:
            guard data.count <= 25 + WorkflowRemoteLimits.maximumBodyBytes else { throw ControlProtocolError.tooLarge }
            return .workflowRemote(binding, try WorkflowRemoteMessage.decode(Data(data.dropFirst(25))))
        case 14:
            guard data.count <= 25 + UpdateWireMessage.maximumBodyBytes else { throw ControlProtocolError.tooLarge }
            return .update(binding, try UpdateWireMessage.decode(Data(data.dropFirst(25))))
        case 15:
            guard data.count <= 25 + PeerRouteAdvertisement.maximumBodyBytes else { throw ControlProtocolError.tooLarge }
            return .routeEndpoints(binding, try PeerRouteAdvertisement.decode(Data(data.dropFirst(25))))
        case 16:
            guard data.count <= 25 + NetworkMembershipMessage.maximumBodyBytes else { throw ControlProtocolError.tooLarge }
            return .networkMembership(binding, try NetworkMembershipMessage.decode(Data(data.dropFirst(25))))
        case 17:
            guard data.count <= 25 + ClipboardCollectionSyncMessage.maximumBodyBytes else { throw ControlProtocolError.tooLarge }
            return .clipboardCollections(binding, try ClipboardCollectionSyncMessage.decode(Data(data.dropFirst(25))))
        default:
            guard tag >= 18, binding.generation > 0, binding.generation < .max else { throw ControlProtocolError.malformed }
            return .unknown(tag: tag, binding: binding, payload: Data(data.dropFirst(25)))
        }
    }

    /// Forward-compatible decoder for live main connections:
    /// Core session frames (Hello/Ready/Ping/Pong, tags 1...4) stay strictly decoded so
    /// framing, auth and liveness violations close the link immediately. Optional business
    /// frames (tags >= 5) whose sub-protocol payload is unrecognized fall back to `.unknown`
    /// while preserving the 25-byte envelope and session binding for validation.
    public static func decodeForwardCompatible(_ body: Data) throws -> Self {
        guard let tag = body.first, body.count <= maximumBodyBytes else { throw ControlProtocolError.malformed }
        if tag <= 4 { return try decode(body) }
        let data = Data(body)
        guard data.count >= 25 else { throw ControlProtocolError.malformed }
        let envelopeBinding = binding(data, at: 1)
        guard envelopeBinding.generation > 0, envelopeBinding.generation < .max else { throw ControlProtocolError.malformed }
        do {
            return try decode(data)
        } catch {
            return .unknown(tag: tag, binding: envelopeBinding, payload: Data(data.dropFirst(25)))
        }
    }

    private static func binding(_ bytes: Data, at offset: Int) -> ControlBinding {
        ControlBinding(sessionID: uuid(Array(bytes[offset..<(offset + 16)])), generation: bytes.controlUInt64(at: offset + 16))
    }
}

private func uuid(_ bytes: [UInt8]) -> UUID {
    UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
                bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]))
}

private extension ControlBinding {
    var encoded: Data { var value = sessionID.uuid; return withUnsafeBytes(of: &value) { Data($0) } + generation.controlBytes }
}
private extension UInt16 {
    var littleEndianData: Data { Data([UInt8(self & 255), UInt8((self >> 8) & 255)]) }
}
private extension UInt64 {
    var controlBytes: Data { Data((0..<8).map { UInt8(truncatingIfNeeded: self >> ($0 * 8)) }) }
}
private extension Data {
    func littleEndianUInt16(at offset: Int) -> UInt16 {
        UInt16(self[offset]) | UInt16(self[offset + 1]) << 8
    }
    func controlUInt64(at offset: Int) -> UInt64 { (0..<8).reduce(0) { $0 | UInt64(self[offset + $1]) << ($1 * 8) } }
}

/// One partial body, <=64KiB per feed, <=256 completions per feed. Header length
/// is checked BEFORE retaining body bytes. Partial progress never extends TTL.
/// The owner must deliver/drop returned bodies before its next socket consume.
public struct ControlMessageDecoder: Sendable {
    public static let assemblyMilliseconds: UInt64 = 5_000
    private let maximum: Int
    private var buffer = Data()
    private var started: UInt64?
    private var lastNow: UInt64 = 0
    public private(set) var isClosed = false
    public var bufferedBytes: Int { buffer.count }

    public init(maximum: Int) throws {
        guard (ControlMessage.minimumReceiveMaximum...ControlMessage.maximumBodyBytes).contains(maximum) else { throw ControlProtocolError.tooLarge }
        self.maximum = maximum
    }
    public mutating func append(_ bytes: Data, now: UInt64) throws -> [Data] {
        try tick(now: now)
        do {
            guard bytes.count <= 64 * 1024 else { throw ControlProtocolError.tooLarge }
            var cursor = bytes.startIndex
            var bodies: [Data] = []
            while cursor < bytes.endIndex {
                if started == nil { started = now }
                let needed = buffer.count < 4 ? 4 - buffer.count : 4 + Int(buffer.littleEndianUInt32(at: 0)) - buffer.count
                let count = min(needed, bytes.endIndex - cursor)
                buffer.append(bytes[cursor..<(cursor + count)])
                cursor += count
                if buffer.count >= 4 {
                    let length = Int(buffer.littleEndianUInt32(at: 0))
                    guard length > 0, length <= maximum else { throw ControlProtocolError.tooLarge }
                    if buffer.count == 4 + length {
                        guard bodies.count < 256 else { throw ControlProtocolError.messageFlood }
                        bodies.append(Data(buffer.dropFirst(4)))
                        buffer = Data()
                        started = nil
                    }
                }
            }
            return bodies
        } catch { close(); throw error }
    }
    public mutating func tick(now: UInt64) throws {
        guard !isClosed else { throw ControlProtocolError.closed }
        guard now >= lastNow else { close(); throw ControlProtocolError.clockRegression }
        lastNow = now
        if let started, now - started >= Self.assemblyMilliseconds { close(); throw ControlProtocolError.assemblyTimeout }
    }
    public mutating func endOfStream() throws {
        guard !isClosed else { throw ControlProtocolError.closed }
        let incomplete = !buffer.isEmpty
        close()
        if incomplete { throw ControlProtocolError.truncated }
    }
    public mutating func close() { isClosed = true; buffer = Data(); started = nil }
}
