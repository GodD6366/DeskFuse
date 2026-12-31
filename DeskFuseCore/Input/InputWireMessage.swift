import Foundation

public enum InputWireError: String, Error, Sendable {
    case malformed, tooLarge, wrongChannel, bindingMismatch, leaseMismatch, invalidPayload
}
public struct InputDisplayBounds: Equatable, Sendable {
    public let x: Double
    public let y: Double
    public let width: Double
    public let height: Double
    public init(x: Double, y: Double, width: Double, height: Double) throws {
        guard [x, y, width, height].allSatisfy({ $0.isFinite && abs($0) <= 1_000_000 }), width >= 1, height >= 1,
              abs(x + width) <= 1_000_000, abs(y + height) <= 1_000_000 else { throw InputWireError.invalidPayload }
        self.x = x; self.y = y; self.width = width; self.height = height
    }
    public var center: InputAnchor { .init(x: x + width / 2, y: y + height / 2) }
    public func clamped(_ anchor: InputAnchor) -> InputAnchor {
        .init(x: min(max(anchor.x, x), x + width - 1), y: min(max(anchor.y, y), y + height - 1))
    }
}
public struct InputDisplayDescriptor: Equatable, Sendable {
    public let id: String
    public let name: String
    public let bounds: InputDisplayBounds
    public init(id: String, name: String, bounds: InputDisplayBounds) throws {
        guard !id.isEmpty, !name.isEmpty, id.utf8.count <= 128, name.utf8.count <= 128,
              !id.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }),
              !name.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else { throw InputWireError.invalidPayload }
        self.id = id; self.name = name; self.bounds = bounds
    }

    public static func controlTarget(in displays: [Self], requestedID: String?, preferredID: String) -> Self? {
        if let requestedID { return displays.first { $0.id == requestedID } }
        return displays.first { $0.id == preferredID } ?? displays.first
    }
}
public enum InputLeaseDenial: UInt8, Error, Sendable { case permissionDenied = 1, busy, wrongTarget, unavailable, secureInput }

/// Control-only lease negotiation. Device identities come from the authenticated
/// main owner, never from fields supplied by a requesting peer.
public enum InputLeaseWireMessage: Equatable, Sendable {
    public static let maximumBodyBytes = 128 * 1024
    public static let maximumLayoutPayloadBytes = 32 * 1024
    public static let maximumWallpaperBytes = 96 * 1024
    private static let magic = Data("DF2LEAS1".utf8)
    case request(requestID: UUID, displayID: String, topologyGeneration: UInt64, ttl: UInt64)
    case grant(requestID: UUID, leaseID: UUID, displayID: String, topologyGeneration: UInt64, ttl: UInt64)
    case renew(leaseID: UUID, ttl: UInt64)
    case renewed(leaseID: UUID, ttl: UInt64)
    case release(leaseID: UUID)
    case revoked(leaseID: UUID, reason: InputRevocation)
    case denied(requestID: UUID, reason: InputLeaseDenial)
    case targets(topologyGeneration: UInt64, displays: [InputDisplayDescriptor])
    /// Diagnostic acknowledgement after the execution thread's sink returned.
    /// It never renews/grants a lease and does not prove application delivery.
    case applied(leaseID: UUID, sequence: UInt64)
    /// Synchronized 2D screen layout JSON payload with monotonic timestamp revision.
    case layoutSync(revision: UInt64, payload: Data)
    /// Synchronized display wallpaper JPEG thumbnail (empty clears remote cache).
    case displayWallpaper(displayID: String, jpeg: Data)
    /// Requests the peer to capture and send its current display wallpaper thumbnails.
    case requestWallpapers
    /// Announces local controller role, observed Wi-Fi SSID, preferred scene controller,
    /// controller claim timestamp, and whether local receiving is paused by the user.
    case controllerPresence(isController: Bool, ssid: String?, preferredController: String?, claimedAtMs: UInt64?, receiverPaused: Bool)
    /// Explicit local controller selection / handover for the current Wi-Fi scene.
    case controllerSelection(controller: String, ssid: String?, remember: Bool)
    /// Forgets the saved controller rule for a Wi-Fi SSID.
    case forgetControllerEnvironment(ssid: String)
    /// Ephemeral layout for the receiver's advertised topology. An empty payload clears the overlay.
    case layoutPreview(topologyGeneration: UInt64, payload: Data)

    public func encoded() throws -> Data {
        var writer = InputWriter(bytes: Self.magic)
        switch self {
        case let .request(request, display, topology, ttl):
            writer.byte(1); writer.uuid(request); try writer.target(display, topology: topology, ttl: ttl)
        case let .grant(request, lease, display, topology, ttl):
            writer.byte(2); writer.uuid(request); writer.uuid(lease); try writer.target(display, topology: topology, ttl: ttl)
        case let .renew(lease, ttl): writer.byte(3); writer.uuid(lease); try writer.ttl(ttl)
        case let .renewed(lease, ttl): writer.byte(4); writer.uuid(lease); try writer.ttl(ttl)
        case let .release(lease): writer.byte(5); writer.uuid(lease)
        case let .revoked(lease, reason): writer.byte(6); writer.uuid(lease); writer.byte(try revocationByte(reason))
        case let .denied(request, reason): writer.byte(7); writer.uuid(request); writer.byte(reason.rawValue)
        case let .applied(lease, sequence): writer.byte(9); writer.uuid(lease); try writer.sequence(sequence)
        case let .targets(generation, displays):
            guard (1...16).contains(displays.count), Set(displays.map(\.id)).count == displays.count else { throw InputWireError.invalidPayload }
            writer.byte(8); try writer.sequence(generation); writer.byte(UInt8(displays.count))
            for display in displays {
                try writer.text(display.id); try writer.text(display.name)
                writer.number(display.bounds.x); writer.number(display.bounds.y); writer.number(display.bounds.width); writer.number(display.bounds.height)
            }
        case let .layoutSync(revision, payload):
            guard !payload.isEmpty, payload.count <= Self.maximumLayoutPayloadBytes else { throw InputWireError.tooLarge }
            writer.byte(10); try writer.sequence(revision); writer.u32(UInt32(payload.count)); writer.bytes.append(payload)
        case let .displayWallpaper(displayID, jpeg):
            guard jpeg.count <= Self.maximumWallpaperBytes else { throw InputWireError.tooLarge }
            writer.byte(11); try writer.text(displayID); writer.u32(UInt32(jpeg.count)); writer.bytes.append(jpeg)
        case .requestWallpapers:
            writer.byte(12)
        case let .controllerPresence(isController, ssid, preferredController, claimedAtMs, receiverPaused):
            writer.byte(13)
            var flags: UInt8 = 0
            if isController { flags |= 0x01 }
            if ssid != nil { flags |= 0x02 }
            if preferredController != nil { flags |= 0x04 }
            if claimedAtMs != nil { flags |= 0x08 }
            if receiverPaused { flags |= 0x10 }
            writer.byte(flags)
            if let ssid { try writer.ssid(ssid) }
            if let preferredController { try writer.fingerprint(preferredController) }
            if let claimedAtMs { writer.u64(claimedAtMs) }
        case let .controllerSelection(controller, ssid, remember):
            writer.byte(14)
            var flags: UInt8 = 0
            if remember { flags |= 0x01 }
            if ssid != nil { flags |= 0x02 }
            writer.byte(flags)
            try writer.fingerprint(controller)
            if let ssid { try writer.ssid(ssid) }
        case let .forgetControllerEnvironment(ssid):
            writer.byte(15)
            try writer.ssid(ssid)
        case let .layoutPreview(generation, payload):
            guard payload.count <= Self.maximumLayoutPayloadBytes else { throw InputWireError.tooLarge }
            writer.byte(16); try writer.sequence(generation); writer.u32(UInt32(payload.count)); writer.bytes.append(payload)
        }
        guard writer.bytes.count <= Self.maximumBodyBytes else { throw InputWireError.tooLarge }
        return writer.bytes
    }
    public static func decode(_ bytes: Data) throws -> Self {
        guard bytes.count <= maximumBodyBytes else { throw InputWireError.tooLarge }
        var reader = InputReader(bytes)
        guard try reader.data(8) == magic else { throw InputWireError.malformed }
        let tag = try reader.byte()
        if tag == 8 {
            let generation = try reader.sequence(), count = try reader.byte()
            guard (1...16).contains(count) else { throw InputWireError.invalidPayload }
            var displays: [InputDisplayDescriptor] = []
            for _ in 0..<count {
                let id = try reader.text(), name = try reader.text()
                let bounds = try InputDisplayBounds(x: reader.number(), y: reader.number(), width: reader.number(), height: reader.number())
                displays.append(try InputDisplayDescriptor(id: id, name: name, bounds: bounds))
            }
            guard Set(displays.map(\.id)).count == displays.count else { throw InputWireError.invalidPayload }
            try reader.end()
            return .targets(topologyGeneration: generation, displays: displays)
        }
        if tag == 10 {
            let revision = try reader.sequence()
            let count = Int(try reader.u32())
            guard count > 0, count <= maximumLayoutPayloadBytes else { throw InputWireError.tooLarge }
            let payload = try reader.data(count)
            try reader.end()
            return .layoutSync(revision: revision, payload: payload)
        }
        if tag == 11 {
            let displayID = try reader.text()
            let count = Int(try reader.u32())
            guard count <= maximumWallpaperBytes else { throw InputWireError.tooLarge }
            let jpeg = try reader.data(count)
            try reader.end()
            return .displayWallpaper(displayID: displayID, jpeg: jpeg)
        }
        if tag == 12 {
            try reader.end()
            return .requestWallpapers
        }
        if tag == 13 {
            let flags = try reader.byte()
            guard flags & 0xE0 == 0 else { throw InputWireError.malformed }
            let isController = (flags & 0x01) != 0
            let ssid = (flags & 0x02) != 0 ? try reader.ssid() : nil
            let preferred = (flags & 0x04) != 0 ? try reader.fingerprint() : nil
            let claimedAtMs = (flags & 0x08) != 0 ? try reader.u64() : nil
            let receiverPaused = (flags & 0x10) != 0
            try reader.end()
            return .controllerPresence(
                isController: isController,
                ssid: ssid,
                preferredController: preferred,
                claimedAtMs: claimedAtMs,
                receiverPaused: receiverPaused
            )
        }
        if tag == 14 {
            let flags = try reader.byte()
            guard flags & 0xFC == 0 else { throw InputWireError.malformed }
            let remember = (flags & 0x01) != 0
            let controller = try reader.fingerprint()
            let ssid = (flags & 0x02) != 0 ? try reader.ssid() : nil
            try reader.end()
            return .controllerSelection(controller: controller, ssid: ssid, remember: remember)
        }
        if tag == 15 {
            let ssid = try reader.ssid()
            try reader.end()
            return .forgetControllerEnvironment(ssid: ssid)
        }
        if tag == 16 {
            let generation = try reader.sequence()
            let count = Int(try reader.u32())
            guard count <= maximumLayoutPayloadBytes else { throw InputWireError.tooLarge }
            let payload = try reader.data(count)
            try reader.end()
            return .layoutPreview(topologyGeneration: generation, payload: payload)
        }
        let id = try reader.uuid()
        let message: Self
        switch tag {
        case 1:
            let target = try reader.target()
            message = .request(requestID: id, displayID: target.display, topologyGeneration: target.topology, ttl: target.ttl)
        case 2:
            let lease = try reader.uuid(), target = try reader.target()
            message = .grant(requestID: id, leaseID: lease, displayID: target.display, topologyGeneration: target.topology, ttl: target.ttl)
        case 3: message = .renew(leaseID: id, ttl: try reader.ttl())
        case 4: message = .renewed(leaseID: id, ttl: try reader.ttl())
        case 5: message = .release(leaseID: id)
        case 6: message = .revoked(leaseID: id, reason: try revocation(try reader.byte()))
        case 7:
            guard let reason = InputLeaseDenial(rawValue: try reader.byte()) else { throw InputWireError.malformed }
            message = .denied(requestID: id, reason: reason)
        case 9: message = .applied(leaseID: id, sequence: try reader.sequence())
        default: throw InputWireError.malformed
        }
        try reader.end()
        return message
    }
}

public enum InputWirePayload: Equatable, Sendable {
    case reliable(ReliableInput, sequence: UInt64)
    case motion(MotionSample)
    public var channel: TCPChannel { if case .motion = self { .motion } else { .inputControl } }
}
public struct InputWirePacket: Equatable, Sendable {
    public let lease: InputLease
    public let payload: InputWirePayload
    public init(lease: InputLease, payload: InputWirePayload) { self.lease = lease; self.payload = payload }
    public func framed() throws -> Data {
        var writer = InputWriter(bytes: InputWireEnvelope.magic)
        writer.uuid(lease.session.id); try writer.sequence(lease.session.generation); writer.uuid(lease.id)
        switch payload {
        case let .motion(sample): writer.byte(6); try writer.sample(sample)
        case let .reliable(input, sequence):
            switch input {
            case let .enter(epoch, anchor, held):
                guard held.count <= 256, held.allSatisfy(\.isValid) else { throw InputWireError.invalidPayload }
                writer.byte(1); try writer.sequence(sequence); try writer.sequence(epoch); try writer.anchor(anchor)
                writer.u16(UInt16(held.count))
                for control in held.sorted(by: { $0.sortKey < $1.sortKey }) { try writer.control(control) }
            case let .transition(final, epoch, anchor, event):
                writer.byte(2); try writer.sequence(sequence); try writer.sample(final, allowZero: true); try writer.sequence(epoch)
                try writer.anchor(anchor); try writer.semantic(event)
            case let .snapshot(sample): writer.byte(3); try writer.sequence(sequence); try writer.sample(sample, allowZero: true)
            case let .leave(final, anchor): writer.byte(4); try writer.sequence(sequence); try writer.sample(final, allowZero: true); try writer.anchor(anchor)
            case .reset: writer.byte(5); try writer.sequence(sequence)
            }
        }
        guard writer.bytes.count <= InputWireEnvelope.maximumBodyBytes else { throw InputWireError.tooLarge }
        return UInt32(writer.bytes.count).littleEndianData + writer.bytes
    }
}

/// Only fixed header fields are read at transport admission. The application
/// checks its active locally authorized lease BEFORE decoding the event payload.
/// An untrusted envelope cannot grant a lease or provide controller/target IDs.
public struct InputWireEnvelope: Equatable, Sendable {
    public static let maximumBodyBytes = 4096
    fileprivate static let magic = Data("DF2INP01".utf8)
    public let binding: ControlBinding
    public let leaseID: UUID
    public let channel: TCPChannel
    private let payload: Data
    public var byteCount: Int { 48 + payload.count }

    public init(body: Data, channel: TCPChannel, expectedBinding: ControlBinding) throws {
        guard body.count <= Self.maximumBodyBytes else { throw InputWireError.tooLarge }
        guard channel == .inputControl || channel == .motion else { throw InputWireError.wrongChannel }
        var reader = InputReader(body)
        guard try reader.data(8) == Self.magic else { throw InputWireError.malformed }
        let binding = try ControlBinding(sessionID: reader.uuid(), generation: reader.sequence())
        guard binding == expectedBinding else { throw InputWireError.bindingMismatch }
        let leaseID = try reader.uuid()
        let payload = try reader.data(body.count - 48)
        guard let kind = payload.first else { throw InputWireError.malformed }
        guard channel == .motion ? kind == 6 : (1...5).contains(kind) else { throw InputWireError.wrongChannel }
        self.binding = binding; self.leaseID = leaseID; self.channel = channel; self.payload = payload
    }
    public func decode(authorized lease: InputLease) throws -> InputWirePacket {
        guard lease.id == leaseID, lease.session.id == binding.sessionID, lease.session.generation == binding.generation else { throw InputWireError.leaseMismatch }
        var reader = InputReader(payload)
        let kind = try reader.byte()
        let event: InputWirePayload
        if kind == 6 { event = .motion(try reader.sample()) }
        else {
            let sequence = try reader.sequence()
            let reliable: ReliableInput
            switch kind {
            case 1:
                let epoch = try reader.sequence(), anchor = try reader.anchor(), count = try reader.u16()
                guard count <= 256 else { throw InputWireError.tooLarge }
                var held: Set<InputControl> = []
                for _ in 0..<count { guard held.insert(try reader.control()).inserted else { throw InputWireError.invalidPayload } }
                reliable = .enter(epoch: epoch, anchor: anchor, held: held)
            case 2:
                let final = try reader.sample(allowZero: true), epoch = try reader.sequence(), anchor = try reader.anchor()
                reliable = .transition(final: final, nextEpoch: epoch, anchor: anchor, event: try reader.semantic())
            case 3: reliable = .snapshot(try reader.sample(allowZero: true))
            case 4: let final = try reader.sample(allowZero: true); reliable = .leave(final: final, anchor: try reader.anchor())
            case 5: reliable = .reset
            default: throw InputWireError.malformed
            }
            event = .reliable(reliable, sequence: sequence)
        }
        try reader.end()
        return InputWirePacket(lease: lease, payload: event)
    }
}

private struct InputWriter {
    var bytes: Data = {
        var d = Data()
        d.reserveCapacity(96)
        return d
    }()
    mutating func byte(_ value: UInt8) { bytes.append(value) }
    mutating func u16(_ value: UInt16) {
        var le = value.littleEndian
        withUnsafeBytes(of: &le) { bytes.append(contentsOf: $0) }
    }
    mutating func u32(_ value: UInt32) {
        var le = value.littleEndian
        withUnsafeBytes(of: &le) { bytes.append(contentsOf: $0) }
    }
    mutating func u64(_ value: UInt64) {
        var le = value.littleEndian
        withUnsafeBytes(of: &le) { bytes.append(contentsOf: $0) }
    }
    mutating func uuid(_ value: UUID) {
        var raw = value.uuid
        withUnsafeBytes(of: &raw) { bytes.append(contentsOf: $0) }
    }
    mutating func sequence(_ value: UInt64) throws { guard value > 0, value < .max else { throw InputWireError.invalidPayload }; u64(value) }
    mutating func ttl(_ value: UInt64) throws { guard (1...InputReceiver.maximumLeaseTTL).contains(value) else { throw InputWireError.invalidPayload }; u64(value) }
    mutating func target(_ display: String, topology: UInt64, ttl: UInt64) throws {
        guard !display.isEmpty, display.utf8.count <= 128, !display.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else { throw InputWireError.invalidPayload }
        try sequence(topology); try self.ttl(ttl); u16(UInt16(display.utf8.count)); bytes.append(Data(display.utf8))
    }
    mutating func text(_ value: String) throws {
        guard !value.isEmpty, value.utf8.count <= 128, !value.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else { throw InputWireError.invalidPayload }
        u16(UInt16(value.utf8.count)); bytes.append(Data(value.utf8))
    }
    mutating func ssid(_ value: String) throws {
        guard InputSharingEnvironmentRules.isValidSSID(value) else { throw InputWireError.invalidPayload }
        let encoded = Data(value.utf8)
        byte(UInt8(encoded.count)); bytes.append(encoded)
    }
    mutating func fingerprint(_ value: String) throws {
        guard let device = try? DeviceID(fullFingerprint: value) else { throw InputWireError.invalidPayload }
        bytes.append(contentsOf: device.spkiSHA256)
    }
    mutating func number(_ value: Double) { u64(value.bitPattern) }
    mutating func anchor(_ anchor: InputAnchor) throws {
        guard anchor.isValid else { throw InputWireError.invalidPayload }; number(anchor.x); number(anchor.y)
    }
    mutating func sample(_ sample: MotionSample, allowZero: Bool = false) throws {
        try sequence(sample.epoch)
        guard sample.sequence < .max, (sample.sequence > 0 || allowZero && sample.totals == .zero), sample.totals.isValid else { throw InputWireError.invalidPayload }
        u64(sample.sequence); number(sample.totals.dx); number(sample.totals.dy); number(sample.totals.scrollX); number(sample.totals.scrollY)
    }
    mutating func control(_ value: InputControl) throws {
        guard value.isValid else { throw InputWireError.invalidPayload }
        switch value { case let .key(page, usage): byte(1); u16(page); u16(usage); case let .button(index): byte(2); byte(index) }
    }
    mutating func semantic(_ value: SemanticInput) throws {
        guard value.isValid else { throw InputWireError.invalidPayload }
        switch value {
        case let .press(control): byte(1); try self.control(control)
        case let .release(control): byte(2); try self.control(control)
        case let .keyRepeat(control): byte(3); try self.control(control)
        case let .discreteScroll(x, y): byte(4); number(x); number(y)
        case let .mouseIntent(event):
            byte(5); uuid(event.profileID); u64(event.profileVersion); u16(event.controlID)
            byte(event.phase.rawValue); number(event.deltaX); number(event.deltaY)
        case let .trackpad(event):
            byte(6)
            let (kind, argument, value): (UInt8, UInt8, Double) = switch event {
            case let .swipe(direction): (1, direction.rawValue, 0)
            case .spread: (2, 0, 0)
            case .pinch: (3, 0, 0)
            case .swipeFromRightEdge: (4, 0, 0)
            case .threeFingerTap: (5, 0, 0)
            case .smartMagnify: (6, 0, 0)
            case let .magnify(phase, delta): (7, phase.rawValue, delta)
            case let .scrollPhase(phase): (8, phase.rawValue, 0)
            }
            byte(kind); byte(argument); number(value)
        }
    }
}
private struct InputReader {
    private let bytes: Data
    private var offset: Int
    init(_ bytes: Data) {
        self.bytes = bytes
        self.offset = bytes.startIndex
    }
    mutating func data(_ count: Int) throws -> Data {
        guard count >= 0, count <= bytes.endIndex - offset else { throw InputWireError.malformed }
        let slice = bytes[offset..<(offset + count)]
        offset += count
        return Data(slice)
    }
    mutating func byte() throws -> UInt8 {
        guard offset < bytes.endIndex else { throw InputWireError.malformed }
        let value = bytes[offset]
        offset += 1
        return value
    }
    mutating func u16() throws -> UInt16 {
        guard bytes.endIndex - offset >= 2 else { throw InputWireError.malformed }
        let value = UInt16(bytes[offset]) | (UInt16(bytes[offset + 1]) << 8)
        offset += 2
        return value
    }
    mutating func u32() throws -> UInt32 {
        guard bytes.endIndex - offset >= 4 else { throw InputWireError.malformed }
        let value = UInt32(bytes[offset])
            | (UInt32(bytes[offset + 1]) << 8)
            | (UInt32(bytes[offset + 2]) << 16)
            | (UInt32(bytes[offset + 3]) << 24)
        offset += 4
        return value
    }
    mutating func u64() throws -> UInt64 {
        guard bytes.endIndex - offset >= 8 else { throw InputWireError.malformed }
        let lo = UInt64(bytes[offset])
            | (UInt64(bytes[offset + 1]) << 8)
            | (UInt64(bytes[offset + 2]) << 16)
            | (UInt64(bytes[offset + 3]) << 24)
        let hi = UInt64(bytes[offset + 4])
            | (UInt64(bytes[offset + 5]) << 8)
            | (UInt64(bytes[offset + 6]) << 16)
            | (UInt64(bytes[offset + 7]) << 24)
        offset += 8
        return lo | (hi << 32)
    }
    mutating func uuid() throws -> UUID {
        guard bytes.endIndex - offset >= 16 else { throw InputWireError.malformed }
        let i = offset
        offset += 16
        return UUID(uuid: (
            bytes[i], bytes[i+1], bytes[i+2], bytes[i+3],
            bytes[i+4], bytes[i+5], bytes[i+6], bytes[i+7],
            bytes[i+8], bytes[i+9], bytes[i+10], bytes[i+11],
            bytes[i+12], bytes[i+13], bytes[i+14], bytes[i+15]
        ))
    }
    mutating func sequence() throws -> UInt64 { let value = try u64(); guard value > 0, value < .max else { throw InputWireError.invalidPayload }; return value }
    mutating func ttl() throws -> UInt64 { let value = try u64(); guard (1...InputReceiver.maximumLeaseTTL).contains(value) else { throw InputWireError.invalidPayload }; return value }
    mutating func target() throws -> (display: String, topology: UInt64, ttl: UInt64) {
        let topology = try sequence(), ttl = try self.ttl(), count = try u16()
        guard (1...128).contains(count), let display = String(data: try data(Int(count)), encoding: .utf8),
              !display.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else { throw InputWireError.invalidPayload }
        return (display, topology, ttl)
    }
    mutating func text() throws -> String {
        let count = try u16()
        guard (1...128).contains(count), let value = String(data: try data(Int(count)), encoding: .utf8),
              !value.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else { throw InputWireError.invalidPayload }
        return value
    }
    mutating func ssid() throws -> String {
        let count = Int(try byte())
        guard (1...InputSharingEnvironmentRules.maximumSSIDBytes).contains(count),
              let value = String(data: try data(count), encoding: .utf8),
              InputSharingEnvironmentRules.isValidSSID(value) else { throw InputWireError.invalidPayload }
        return value
    }
    mutating func fingerprint() throws -> String {
        let raw = try data(32)
        guard let device = try? DeviceID(spkiSHA256: Array(raw)) else { throw InputWireError.invalidPayload }
        return device.fingerprint
    }
    mutating func number() throws -> Double { Double(bitPattern: try u64()) }
    mutating func anchor() throws -> InputAnchor {
        let anchor = try InputAnchor(x: number(), y: number()); guard anchor.isValid else { throw InputWireError.invalidPayload }; return anchor
    }
    mutating func sample(allowZero: Bool = false) throws -> MotionSample {
        let epoch = try sequence(), sequence = try u64()
        let totals = try MotionTotals(dx: number(), dy: number(), scrollX: number(), scrollY: number())
        guard sequence < .max, (sequence > 0 || allowZero && totals == .zero), totals.isValid else { throw InputWireError.invalidPayload }
        return MotionSample(epoch: epoch, sequence: sequence, totals: totals)
    }
    mutating func control() throws -> InputControl {
        let tag = try byte(), value: InputControl
        switch tag { case 1: value = try .key(page: u16(), usage: u16()); case 2: value = try .button(byte()); default: throw InputWireError.malformed }
        guard value.isValid else { throw InputWireError.invalidPayload }; return value
    }
    mutating func semantic() throws -> SemanticInput {
        let tag = try byte(), value: SemanticInput
        switch tag {
        case 1: value = try .press(control())
        case 2: value = try .release(control())
        case 3: value = try .keyRepeat(control())
        case 4: value = try .discreteScroll(x: number(), y: number())
        case 5:
            let id = try uuid(), version = try u64(), control = try u16()
            guard let phase = MouseIntentPhase(rawValue: try byte()) else { throw InputWireError.invalidPayload }
            value = .mouseIntent(try MouseIntentEvent(profileID: id, profileVersion: version, controlID: control, phase: phase, deltaX: number(), deltaY: number()))
        case 6:
            let kind = try byte(), argument = try byte(), amount = try number()
            guard kind == 7 || (amount == 0 && (kind == 1 || kind == 8 || argument == 0)) else { throw InputWireError.invalidPayload }
            let event: TrackpadEvent? = switch kind {
            case 1: TrackpadEvent.Direction(rawValue: argument).map { .swipe($0) }
            case 2: .spread
            case 3: .pinch
            case 4: .swipeFromRightEdge
            case 5: .threeFingerTap
            case 6: .smartMagnify
            case 7: TrackpadEvent.Phase(rawValue: argument).map { .magnify($0, amount) }
            case 8: TrackpadEvent.ScrollPhase(rawValue: argument).map { .scrollPhase($0) }
            default: nil
            }
            guard let event else { throw InputWireError.invalidPayload }
            value = .trackpad(event)
        default: throw InputWireError.malformed
        }
        guard value.isValid else { throw InputWireError.invalidPayload }; return value
    }
    func end() throws { guard offset == bytes.count else { throw InputWireError.malformed } }
}
private let revocations: [InputRevocation] = [.expired, .disconnected, .permissionRevoked, .agentDied, .emergency, .pathChanged, .topologyChanged, .queueOverflow, .protocolViolation, .reset, .leave, .clockRegression, .secureInput]
private func revocationByte(_ reason: InputRevocation) throws -> UInt8 {
    guard let index = revocations.firstIndex(of: reason) else { throw InputWireError.invalidPayload }; return UInt8(index + 1)
}
private func revocation(_ byte: UInt8) throws -> InputRevocation {
    guard byte > 0, Int(byte) <= revocations.count else { throw InputWireError.invalidPayload }; return revocations[Int(byte) - 1]
}
