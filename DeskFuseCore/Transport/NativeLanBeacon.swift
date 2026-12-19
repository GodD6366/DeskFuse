import Darwin
import dnssd
import Foundation
import Network

/// Bounded, unauthenticated LAN discovery packet for environments where mDNS
/// multicast (224.0.0.251:5353) or broadcast is filtered by corporate switches
/// or Wi-Fi AP isolation, while IPv4 unicast works.
///
/// Discovery packets NEVER grant trust or authorize any session; real peer
/// identity is always verified by mTLS certificate pinning and local approval.
public enum LanDiscoveryPacket: Equatable, Sendable {
    public static let magic = Data("DF2DISC1".utf8)
    public static let maximumBytes = 256

    case query(sender: DeviceID, nonce: UInt64)
    case announce(sender: DeviceID, purpose: DiscoveryPurpose, tcpPort: UInt16, intendedPeer: DeviceID?, name: String)
    case pairRequest(sender: DeviceID, nonce: UInt64)

    public func encoded() throws -> Data {
        var data = Self.magic
        switch self {
        case let .query(sender, nonce):
            data.append(1)
            data.append(contentsOf: sender.spkiSHA256)
            appendUInt64LE(nonce, to: &data)
        case let .announce(sender, purpose, tcpPort, intendedPeer, name):
            let safeName = PairingMessage.validDeviceName(name) ? name : "Mac"
            let nameBytes = Data(safeName.utf8)
            guard nameBytes.count <= 128 else { throw PairingWireError.malformed }
            if purpose == .main, intendedPeer == nil { throw PairingWireError.malformed }
            if purpose == .pairing, tcpPort == 0 { throw PairingWireError.malformed }
            if purpose == .main, tcpPort == 0 { throw PairingWireError.malformed }
            let purposeCode: UInt8 = switch purpose {
            case .presence: 0
            case .pairing: 1
            case .main: 2
            }
            data.append(2)
            data.append(contentsOf: sender.spkiSHA256)
            data.append(purposeCode)
            data.append(UInt8(truncatingIfNeeded: tcpPort))
            data.append(UInt8(truncatingIfNeeded: tcpPort >> 8))
            if let intendedPeer {
                data.append(1)
                data.append(contentsOf: intendedPeer.spkiSHA256)
            } else {
                data.append(0)
            }
            data.append(UInt8(nameBytes.count))
            data.append(nameBytes)
        case let .pairRequest(sender, nonce):
            data.append(3)
            data.append(contentsOf: sender.spkiSHA256)
            appendUInt64LE(nonce, to: &data)
        }
        guard data.count <= Self.maximumBytes else { throw PairingWireError.malformed }
        return data
    }

    public static func decode(_ raw: Data) throws -> Self {
        let data = Data(raw)
        guard data.count >= 41, data.count <= maximumBytes,
              Data(data.prefix(8)) == magic else { throw PairingWireError.malformed }
        let kind = data[8]
        let sender = try DeviceID(spkiSHA256: Array(data[9..<41]))
        switch kind {
        case 1:
            guard data.count == 49 else { throw PairingWireError.malformed }
            return .query(sender: sender, nonce: readUInt64LE(data, at: 41))
        case 2:
            guard data.count >= 46 else { throw PairingWireError.malformed }
            let purpose: DiscoveryPurpose
            switch data[41] {
            case 0: purpose = .presence
            case 1: purpose = .pairing
            case 2: purpose = .main
            default: throw PairingWireError.malformed
            }
            let tcpPort = UInt16(data[42]) | (UInt16(data[43]) << 8)
            let hasIntended = data[44]
            guard hasIntended <= 1 else { throw PairingWireError.malformed }
            var cursor = 45
            let intendedPeer: DeviceID?
            if hasIntended == 1 {
                guard data.count >= cursor + 33 else { throw PairingWireError.malformed }
                intendedPeer = try DeviceID(spkiSHA256: Array(data[cursor..<(cursor + 32)]))
                cursor += 32
            } else {
                intendedPeer = nil
            }
            guard data.count >= cursor + 1 else { throw PairingWireError.malformed }
            let nameLen = Int(data[cursor])
            cursor += 1
            guard nameLen > 0, nameLen <= 128, data.count == cursor + nameLen,
                  let name = String(data: data[cursor..<(cursor + nameLen)], encoding: .utf8),
                  PairingMessage.validDeviceName(name) else { throw PairingWireError.malformed }
            if purpose == .main, (intendedPeer == nil || tcpPort == 0) { throw PairingWireError.malformed }
            if purpose == .pairing, tcpPort == 0 { throw PairingWireError.malformed }
            if purpose == .presence, tcpPort != 0 { throw PairingWireError.malformed }
            return .announce(sender: sender, purpose: purpose, tcpPort: tcpPort, intendedPeer: intendedPeer, name: name)
        case 3:
            guard data.count == 49 else { throw PairingWireError.malformed }
            return .pairRequest(sender: sender, nonce: readUInt64LE(data, at: 41))
        default:
            throw PairingWireError.malformed
        }
    }

    private func appendUInt64LE(_ value: UInt64, to data: inout Data) {
        var little = value.littleEndian
        withUnsafeBytes(of: &little) { data.append(contentsOf: $0) }
    }

    private static func readUInt64LE(_ data: Data, at offset: Int) -> UInt64 {
        var value: UInt64 = 0
        for shift in 0..<8 {
            value |= UInt64(data[offset + shift]) << (shift * 8)
        }
        return value
    }
}

public struct LanDiscoveryAdvertisement: Equatable, Sendable {
    public let purpose: DiscoveryPurpose
    public let tcpPort: UInt16
    public let intendedPeer: DeviceID?
    public let name: String

    public init(purpose: DiscoveryPurpose, tcpPort: UInt16, intendedPeer: DeviceID? = nil, name: String) {
        self.purpose = purpose
        self.tcpPort = tcpPort
        self.intendedPeer = intendedPeer
        self.name = PairingMessage.validDeviceName(name) ? name : "Mac"
    }
}

/// Low-level IPv4 UDP helpers used by both the LAN responder and scanner.
public enum LanDiscoveryNetworking {
    /// Returns true for macOS VM/container virtual bridges (`bridge100+`).
    /// Thunderbolt Bridge uses low indices (`bridge0`, `bridge1`, ...).
    public static func isLikelyVMBridge(_ interfaceName: String) -> Bool {
        guard interfaceName.hasPrefix("bridge"),
              let number = Int(interfaceName.dropFirst("bridge".count)) else { return false }
        return number >= 100
    }

    public static func parseIPv4(_ address: String) -> UInt32? {
        var addr = in_addr()
        guard inet_pton(AF_INET, address, &addr) == 1 else { return nil }
        return UInt32(bigEndian: addr.s_addr)
    }

    /// A routing hint in the shared 100.64.0.0/10 range, never a proof of identity.
    public static func isTailscaleIPv4(_ address: String) -> Bool {
        guard !address.utf8.contains(0), let ip = parseIPv4(address) else { return false }
        return ip & 0xFFC0_0000 == 0x6440_0000
    }

    public static func formatIPv4(_ hostOrder: UInt32) -> String {
        var addr = in_addr(s_addr: hostOrder.bigEndian)
        var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        guard inet_ntop(AF_INET, &addr, &buffer, socklen_t(buffer.count)) != nil else { return "" }
        return buffer.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
    }

    public static func subnetBroadcastAddress(ip: String, netmask: String) -> String? {
        guard let ipVal = parseIPv4(ip), let maskVal = parseIPv4(netmask) else { return nil }
        let broadcast = (ipVal & maskVal) | ~maskVal
        guard broadcast != ipVal else { return nil }
        return formatIPv4(broadcast)
    }

    /// Computes bounded IPv4 unicast scan targets for an interface's subnet.
    /// Covers the full subnet when host count <= `maxHosts` (e.g. /24, /23, /22),
    /// or the enclosing window around the local IP for larger enterprise subnets.
    public static func subnetScanTargets(
        ip: String,
        netmask: String,
        excluding localIPs: Set<String> = [],
        maxHosts: Int = 1024
    ) -> [String] {
        guard let ipVal = parseIPv4(ip), let maskVal = parseIPv4(netmask), maxHosts > 0 else { return [] }
        let hostMask = ~maskVal
        guard hostMask >= 3 else { return [] }
        let network = ipVal & maskVal
        let broadcast = network | hostMask
        let totalHosts = UInt64(hostMask) - 1

        let startIP: UInt32
        let endIP: UInt32
        if totalHosts <= UInt64(maxHosts) {
            startIP = network &+ 1
            endIP = broadcast &- 1
        } else {
            let windowMask: UInt32 = ~UInt32(maxHosts - 1)
            let windowBase = ipVal & windowMask
            startIP = max(network &+ 1, windowBase &+ 1)
            endIP = min(broadcast &- 1, (windowBase | UInt32(maxHosts - 1)) &- 1)
        }
        guard startIP <= endIP else { return [] }

        var excluded = Set<UInt32>()
        excluded.insert(ipVal)
        for item in localIPs {
            if let parsed = parseIPv4(item) { excluded.insert(parsed) }
        }

        // Emit targets outward from the local IP so nearby leases respond first.
        var results: [String] = []
        results.reserveCapacity(Int(endIP - startIP) + 1)
        var offset: UInt32 = 1
        let maxOffset = max(ipVal >= startIP ? ipVal - startIP : 0, endIP >= ipVal ? endIP - ipVal : 0)
        while offset <= maxOffset && results.count < maxHosts {
            if ipVal >= startIP + offset {
                let candidate = ipVal - offset
                if candidate >= startIP && candidate <= endIP && !excluded.contains(candidate) {
                    results.append(formatIPv4(candidate))
                }
            }
            if results.count < maxHosts, ipVal <= endIP - offset {
                let candidate = ipVal + offset
                if candidate >= startIP && candidate <= endIP && !excluded.contains(candidate) {
                    results.append(formatIPv4(candidate))
                }
            }
            offset += 1
        }
        return results
    }

    /// Reads IPv4 neighbor addresses from the local kernel ARP cache via `sysctl`.
    /// Zero subprocess spawning; returns an empty list on any error.
    public static func arpNeighborIPv4s() -> [String] {
        var mib: [Int32] = [CTL_NET, PF_ROUTE, 0, AF_INET, NET_RT_FLAGS, RTF_LLINFO]
        var needed = 0
        guard sysctl(&mib, UInt32(mib.count), nil, &needed, nil, 0) == 0, needed > 0 else { return [] }
        var buffer = [UInt8](repeating: 0, count: needed + 512)
        var size = buffer.count
        guard sysctl(&mib, UInt32(mib.count), &buffer, &size, nil, 0) == 0, size > 0 else { return [] }

        var addresses = Set<String>()
        var offset = 0
        let headerSize = MemoryLayout<rt_msghdr>.size
        buffer.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            while offset + headerSize <= size {
                let msg = base.advanced(by: offset).assumingMemoryBound(to: rt_msghdr.self).pointee
                let msgLen = Int(msg.rtm_msglen)
                guard msgLen >= headerSize, offset + msgLen <= size else { break }
                if (msg.rtm_addrs & RTA_DST) != 0 {
                    let saOffset = offset + headerSize
                    if saOffset + MemoryLayout<sockaddr_in>.size <= offset + msgLen {
                        let sa = base.advanced(by: saOffset).assumingMemoryBound(to: sockaddr.self).pointee
                        if sa.sa_family == sa_family_t(AF_INET) {
                            let sin = base.advanced(by: saOffset).assumingMemoryBound(to: sockaddr_in.self).pointee
                            let hostOrder = UInt32(bigEndian: sin.sin_addr.s_addr)
                            let firstOctet = (hostOrder >> 24) & 0xFF
                            // Exclude loopback (127.x), multicast (224-239), broadcast/reserved (240+), and 0.x
                            if firstOctet != 0 && firstOctet != 127 && firstOctet < 224 {
                                let formatted = formatIPv4(hostOrder)
                                if !formatted.isEmpty { addresses.insert(formatted) }
                            }
                        }
                    }
                }
                offset += msgLen
            }
        }
        return Array(addresses).sorted()
    }

    @discardableResult
    static func sendUDP(
        fd: Int32,
        payload: Data,
        toHost host: String,
        port: UInt16,
        boundInterfaceIndex: UInt32? = nil
    ) -> Bool {
        sendUDPStatus(fd: fd, payload: payload, toHost: host, port: port, boundInterfaceIndex: boundInterfaceIndex) == 0
    }

    /// Returns 0 on success or POSIX `errno` on failure (e.g. EHOSTUNREACH/EPERM
    /// when macOS Local Network privacy denies LAN egress).
    @discardableResult
    static func sendUDPStatus(
        fd: Int32,
        payload: Data,
        toHost host: String,
        port: UInt16,
        boundInterfaceIndex: UInt32? = nil
    ) -> Int32 {
        guard fd >= 0, port > 0 else { return EINVAL }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        guard inet_pton(AF_INET, host, &addr.sin_addr) == 1 else { return EINVAL }

        if let boundInterfaceIndex {
            var idx = boundInterfaceIndex
            _ = setsockopt(fd, IPPROTO_IP, IP_BOUND_IF, &idx, socklen_t(MemoryLayout<UInt32>.size))
        } else {
            var zero: UInt32 = 0
            _ = setsockopt(fd, IPPROTO_IP, IP_BOUND_IF, &zero, socklen_t(MemoryLayout<UInt32>.size))
        }

        let sent = payload.withUnsafeBytes { bytes -> ssize_t in
            guard let ptr = bytes.baseAddress else { return -1 }
            return withUnsafePointer(to: &addr) { addrPtr in
                addrPtr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                    Darwin.sendto(fd, ptr, bytes.count, 0, saPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
        return sent == payload.count ? 0 : (errno != 0 ? errno : EIO)
    }

    static func openUDPSocket(bindAddress: String = "0.0.0.0", port: UInt16, reusePort: Bool) -> (fd: Int32, boundPort: UInt16)? {
        let fd = Darwin.socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { return nil }

        var yes: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        if reusePort {
            _ = setsockopt(fd, SOL_SOCKET, SO_REUSEPORT, &yes, socklen_t(MemoryLayout<Int32>.size))
        }
        _ = setsockopt(fd, SOL_SOCKET, SO_BROADCAST, &yes, socklen_t(MemoryLayout<Int32>.size))
        let flags = fcntl(fd, F_GETFL, 0)
        if flags >= 0 { _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK) }

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        guard inet_pton(AF_INET, bindAddress, &addr.sin_addr) == 1 else {
            Darwin.close(fd)
            return nil
        }
        let bindResult = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                Darwin.bind(fd, saPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindResult == 0 else {
            Darwin.close(fd)
            return nil
        }

        var actual = sockaddr_in()
        var actualLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        let nameResult = withUnsafeMutablePointer(to: &actual) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                getsockname(fd, saPtr, &actualLen)
            }
        }
        let boundPort = nameResult == 0 ? UInt16(bigEndian: actual.sin_port) : port
        return (fd, boundPort)
    }

    static func receiveUDP(fd: Int32) -> (data: Data, host: String, port: UInt16)? {
        var buffer = [UInt8](repeating: 0, count: LanDiscoveryPacket.maximumBytes + 16)
        var sender = sockaddr_in()
        var senderLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        let received = withUnsafeMutablePointer(to: &sender) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                Darwin.recvfrom(fd, &buffer, buffer.count, 0, saPtr, &senderLen)
            }
        }
        guard received > 0, sender.sin_family == sa_family_t(AF_INET) else { return nil }
        var hostBuf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        guard inet_ntop(AF_INET, &sender.sin_addr, &hostBuf, socklen_t(hostBuf.count)) != nil else { return nil }
        let host = hostBuf.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
        let port = UInt16(bigEndian: sender.sin_port)
        return (Data(buffer.prefix(Int(received))), host, port)
    }

    static func makeUDPReadSource(
        fd: Int32,
        queue: DispatchQueue,
        onPackets: @escaping @Sendable ([(LanDiscoveryPacket, String, UInt16)]) -> Void
    ) -> DispatchSourceRead {
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler {
            var packets: [(LanDiscoveryPacket, String, UInt16)] = []
            while let item = LanDiscoveryNetworking.receiveUDP(fd: fd) {
                guard let packet = try? LanDiscoveryPacket.decode(item.data) else { continue }
                packets.append((packet, item.host, item.port))
                if packets.count >= 64 { break }
            }
            guard !packets.isEmpty else { return }
            onPackets(packets)
        }
        source.setCancelHandler {
            Darwin.close(fd)
        }
        return source
    }

    static func asyncSend(
        on queue: DispatchQueue,
        _ work: @escaping @Sendable () -> Void
    ) {
        queue.async(execute: work)
    }
}

/// Always-on LAN UDP discovery responder. Answers bounded `query` probes with
/// current local presence / pairing / waiting-main advertisements and forwards
/// `pairRequest` wakeups to the application layer for rate-limited handling.
@MainActor
public final class NativeLanBeacon {
    public nonisolated static let defaultPort: UInt16 = 47652

    public var onPairRequest: @MainActor (DeviceID, String, UInt16, UInt64) -> Void = { _, _, _, _ in }
    public var onPeerSeen: @MainActor (DeviceID, String) -> Void = { _, _ in }
    public private(set) var isRunning = false
    public private(set) var listeningPort: UInt16 = 0

    private let local: DeviceID
    private let bindAddress: String
    private let requestedPort: UInt16
    private let queue = DispatchQueue(label: "cc.godd.deskfuse.v2.lan-beacon")
    private var fd: Int32 = -1
    private var readSource: DispatchSourceRead?
    private var advertisements: [LanDiscoveryAdvertisement] = []

    public init(local: DeviceID, port: UInt16 = NativeLanBeacon.defaultPort, bindAddress: String = "0.0.0.0") {
        self.local = local
        self.requestedPort = port
        self.bindAddress = bindAddress
    }

    @discardableResult
    public func start() -> Bool {
        guard !isRunning else { return true }
        guard let opened = LanDiscoveryNetworking.openUDPSocket(
            bindAddress: bindAddress,
            port: requestedPort,
            reusePort: requestedPort != 0
        ) else {
            return false
        }
        fd = opened.fd
        listeningPort = opened.boundPort
        isRunning = true

        let localID = local
        let socketFD = opened.fd
        let source = LanDiscoveryNetworking.makeUDPReadSource(fd: socketFD, queue: queue) { [weak self] packets in
            Task { @MainActor [weak self] in
                guard let self, self.isRunning, self.fd == socketFD else { return }
                for (packet, host, port) in packets {
                    self.handle(packet, fromHost: host, port: port, localID: localID)
                }
            }
        }
        readSource = source
        source.resume()
        return true
    }

    public func stop() {
        guard isRunning || readSource != nil else { return }
        isRunning = false
        listeningPort = 0
        advertisements.removeAll()
        let source = readSource
        readSource = nil
        fd = -1
        source?.cancel()
    }

    public func updateAdvertisements(_ items: [LanDiscoveryAdvertisement], broadcastUpdate: Bool = true) {
        let changed = items != advertisements
        advertisements = items
        if changed && broadcastUpdate && isRunning {
            broadcastCurrentAdvertisements()
        }
    }

    public func sendAnnounce(_ ad: LanDiscoveryAdvertisement, toHost host: String, port: UInt16) {
        guard isRunning, fd >= 0 else { return }
        guard let payload = try? LanDiscoveryPacket.announce(
            sender: local,
            purpose: ad.purpose,
            tcpPort: ad.tcpPort,
            intendedPeer: ad.intendedPeer,
            name: ad.name
        ).encoded() else { return }
        let socketFD = fd
        LanDiscoveryNetworking.asyncSend(on: queue) {
            LanDiscoveryNetworking.sendUDP(fd: socketFD, payload: payload, toHost: host, port: port)
        }
    }

    public func broadcastCurrentAdvertisements() {
        guard isRunning, fd >= 0, bindAddress == "0.0.0.0" else { return }
        let publicAds = effectivePublicAdvertisements()
        guard !publicAds.isEmpty else { return }
        let payloads = publicAds.compactMap { ad -> Data? in
            try? LanDiscoveryPacket.announce(
                sender: local,
                purpose: ad.purpose,
                tcpPort: ad.tcpPort,
                intendedPeer: ad.intendedPeer,
                name: ad.name
            ).encoded()
        }
        guard !payloads.isEmpty else { return }
        let interfaces = NativeNetworkInterfaces.activeIPv4Interfaces(knownInterfaces: [])
        let socketFD = fd
        let port = listeningPort > 0 ? listeningPort : requestedPort
        LanDiscoveryNetworking.asyncSend(on: queue) {
            for iface in interfaces {
                guard let broadcast = LanDiscoveryNetworking.subnetBroadcastAddress(ip: iface.address, netmask: iface.netmask) else { continue }
                for payload in payloads {
                    LanDiscoveryNetworking.sendUDP(
                        fd: socketFD,
                        payload: payload,
                        toHost: broadcast,
                        port: port,
                        boundInterfaceIndex: UInt32(iface.index)
                    )
                }
            }
        }
    }

    private func effectivePublicAdvertisements() -> [LanDiscoveryAdvertisement] {
        // When a pairing window is active, prefer advertising `pairing` over `presence`.
        let hasPairing = advertisements.contains { $0.purpose == .pairing }
        return advertisements.filter { ad in
            if ad.purpose == .presence && hasPairing { return false }
            return ad.purpose == .presence || ad.purpose == .pairing
        }
    }

    private func handle(_ packet: LanDiscoveryPacket, fromHost host: String, port: UInt16, localID: DeviceID) {
        switch packet {
        case let .query(sender, _):
            guard sender != localID else { return }
            onPeerSeen(sender, host)
            let hasPairing = advertisements.contains { $0.purpose == .pairing }
            for ad in advertisements {
                switch ad.purpose {
                case .presence:
                    if hasPairing { continue }
                    sendAnnounce(ad, toHost: host, port: port)
                case .pairing:
                    sendAnnounce(ad, toHost: host, port: port)
                case .main:
                    if ad.intendedPeer == sender {
                        sendAnnounce(ad, toHost: host, port: port)
                    }
                }
            }
        case let .pairRequest(sender, nonce):
            guard sender != localID else { return }
            onPeerSeen(sender, host)
            onPairRequest(sender, host, port, nonce)
        case let .announce(sender, _, _, _, _):
            guard sender != localID else { return }
            onPeerSeen(sender, host)
        }
    }
}

/// Active LAN UDP scanner that complements Bonjour mDNS with interface-bound
/// broadcast, ARP-cache neighbor probing, and paced bounded unicast subnet sweeps.
@MainActor
public final class NativeLanScanner {
    public var onDevices: @MainActor ([DiscoveredDevice]) -> Void = { _ in }
    public var onReady: @MainActor () -> Void = {}
    public var onFailure: @MainActor (String) -> Void = { _ in }
    public private(set) var isRunning = false

    private struct Entry {
        var device: DiscoveredDevice
        var lastSeenNanos: UInt64
    }

    private let local: DeviceID
    private let beaconPort: UInt16
    private let enableSubnetSweep: Bool
    private let extraTargets: [(host: String, port: UInt16)]
    private let queue = DispatchQueue(label: "cc.godd.deskfuse.v2.lan-scanner")
    private var fd: Int32 = -1
    private var readSource: DispatchSourceRead?
    private var entries: [String: Entry] = [:]
    private var lastDirectProbeByHost: [String: UInt64] = [:]
    private var sweepTask: Task<Void, Never>?
    private var refreshTask: Task<Void, Never>?
    private var generation = 0
    private static let entryTTLNanos: UInt64 = 25_000_000_000
    private static let directProbeCooldownNanos: UInt64 = 5_000_000_000

    public init(
        local: DeviceID,
        beaconPort: UInt16 = NativeLanBeacon.defaultPort,
        enableSubnetSweep: Bool = true,
        extraTargets: [(host: String, port: UInt16)] = []
    ) {
        self.local = local
        self.beaconPort = beaconPort
        self.enableSubnetSweep = enableSubnetSweep
        self.extraTargets = extraTargets
    }

    public func start() {
        start(directedOnly: false)
    }

    private func start(directedOnly: Bool) {
        guard !isRunning else { return }
        guard let opened = LanDiscoveryNetworking.openUDPSocket(bindAddress: "0.0.0.0", port: 0, reusePort: false) else {
            onFailure("lan-scanner-socket-failed")
            return
        }
        fd = opened.fd
        isRunning = true
        generation += 1
        let token = generation
        let socketFD = opened.fd

        let source = LanDiscoveryNetworking.makeUDPReadSource(fd: socketFD, queue: queue) { [weak self] packets in
            Task { @MainActor [weak self] in
                guard let self, self.isRunning, self.generation == token, self.fd == socketFD else { return }
                self.ingest(packets)
            }
        }
        readSource = source
        source.resume()
        onReady()

        guard !directedOnly else { return }
        triggerFullScan(token: token)
        refreshTask = Task { @MainActor [weak self] in
            var cycle = 0
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(5)) } catch { return }
                guard let self, self.isRunning, self.generation == token else { return }
                cycle += 1
                self.pruneExpired()
                if cycle % 2 == 0 {
                    self.triggerFullScan(token: token)
                } else {
                    self.probeKnownAndBroadcast()
                }
            }
        }
    }

    public func probeHost(_ host: String, force: Bool = false) {
        guard isRunning, fd >= 0, let payload = makeQueryPayload() else { return }
        let now = DispatchTime.now().uptimeNanoseconds
        if !force, let last = lastDirectProbeByHost[host], now &- last < Self.directProbeCooldownNanos {
            return
        }
        lastDirectProbeByHost[host] = now
        let socketFD = fd
        let port = beaconPort
        LanDiscoveryNetworking.asyncSend(on: queue) {
            LanDiscoveryNetworking.sendUDP(fd: socketFD, payload: payload, toHost: host, port: port)
        }
    }

    public func stop() {
        guard isRunning || readSource != nil else { return }
        isRunning = false
        generation += 1
        sweepTask?.cancel(); sweepTask = nil
        refreshTask?.cancel(); refreshTask = nil
        entries.removeAll()
        lastDirectProbeByHost.removeAll()
        let source = readSource
        readSource = nil
        fd = -1
        source?.cancel()
        onDevices([])
    }

    /// Keep this lookup separate from LAN/Bonjour deduplication so a lookup of
    /// one peer cannot select an unrelated interface, broadcast or sweep a subnet.
    public static func findTailscaleDevice(local: DeviceID, host: String) async -> DiscoveredDevice? {
        guard LanDiscoveryNetworking.isTailscaleIPv4(host) else { return nil }
        let scanner = NativeLanScanner(local: local, enableSubnetSweep: false)
        var found: DiscoveredDevice?
        scanner.onDevices = { devices in
            let matches = devices.filter { $0.discoveryHost == host }
            found = matches.first { $0.purpose == .main } ?? matches.first
        }
        scanner.start(directedOnly: true)
        defer { scanner.stop() }
        guard scanner.isRunning else { return nil }
        for delay in [450, 850, 1200, 1800] {
            scanner.probeHost(host, force: true)
            do { try await Task.sleep(for: .milliseconds(delay)) } catch { return nil }
            // Waiting peers send two replies, presence followed by their main port.
            if let found { return found }
        }
        return nil
    }

    /// Sends a bounded `pairRequest` wakeup to a discovered `presence` peer and
    /// waits for its `pairing` announcement containing the ephemeral TCP port.
    public static func requestPairingWindow(
        local: DeviceID,
        host: String,
        peer: DeviceID,
        beaconPort: UInt16 = NativeLanBeacon.defaultPort,
        timeout: Duration = .seconds(3)
    ) async -> UInt16? {
        guard let opened = LanDiscoveryNetworking.openUDPSocket(bindAddress: "0.0.0.0", port: 0, reusePort: false) else {
            return nil
        }
        let socketFD = opened.fd
        defer { Darwin.close(socketFD) }
        let nonce = UInt64.random(in: 1...UInt64.max)
        guard let payload = try? LanDiscoveryPacket.pairRequest(sender: local, nonce: nonce).encoded() else {
            return nil
        }

        let deadline = ContinuousClock.now.advanced(by: timeout)
        let retryOffsets: [Duration] = [.zero, .milliseconds(450), .milliseconds(1000), .milliseconds(1700)]
        var nextRetry = 0
        let started = ContinuousClock.now

        while ContinuousClock.now < deadline && !Task.isCancelled {
            if nextRetry < retryOffsets.count, started.duration(to: .now) >= retryOffsets[nextRetry] {
                LanDiscoveryNetworking.sendUDP(fd: socketFD, payload: payload, toHost: host, port: beaconPort)
                nextRetry += 1
            }
            while let item = LanDiscoveryNetworking.receiveUDP(fd: socketFD) {
                guard item.host == host,
                      let packet = try? LanDiscoveryPacket.decode(item.data),
                      case let .announce(sender, purpose, tcpPort, _, _) = packet,
                      sender == peer, purpose == .pairing, tcpPort > 0 else { continue }
                return tcpPort
            }
            try? await Task.sleep(for: .milliseconds(25))
        }
        return nil
    }

    private func makeQueryPayload() -> Data? {
        try? LanDiscoveryPacket.query(sender: local, nonce: UInt64.random(in: 1...UInt64.max)).encoded()
    }

    func probeKnownAndBroadcast() {
        guard isRunning, fd >= 0, let payload = makeQueryPayload() else { return }
        let socketFD = fd
        let port = beaconPort
        let interfaces = NativeNetworkInterfaces.activeIPv4Interfaces(knownInterfaces: [])
        let knownHosts = Array(Set(entries.values.compactMap { $0.device.discoveryHost }))
        let extra = extraTargets
        let arpHosts = enableSubnetSweep ? LanDiscoveryNetworking.arpNeighborIPv4s() : []
        let localIPs = Set(interfaces.map(\.address))
        let token = generation
        LanDiscoveryNetworking.asyncSend(on: queue) { [weak self] in
            var unicastAttempted = 0
            var unicastSucceeded = 0
            var unicastBlockedErrno: Int32 = 0
            func recordUnicast(_ code: Int32) {
                unicastAttempted += 1
                if code == 0 {
                    unicastSucceeded += 1
                } else if code == EPERM || code == EACCES || code == EHOSTUNREACH {
                    unicastBlockedErrno = code
                }
            }
            for target in extra {
                recordUnicast(LanDiscoveryNetworking.sendUDPStatus(fd: socketFD, payload: payload, toHost: target.host, port: target.port))
            }
            for host in knownHosts where !localIPs.contains(host) {
                recordUnicast(LanDiscoveryNetworking.sendUDPStatus(fd: socketFD, payload: payload, toHost: host, port: port))
            }
            for iface in interfaces {
                if let bcast = LanDiscoveryNetworking.subnetBroadcastAddress(ip: iface.address, netmask: iface.netmask) {
                    _ = LanDiscoveryNetworking.sendUDPStatus(
                        fd: socketFD,
                        payload: payload,
                        toHost: bcast,
                        port: port,
                        boundInterfaceIndex: UInt32(iface.index)
                    )
                }
                _ = LanDiscoveryNetworking.sendUDPStatus(
                    fd: socketFD,
                    payload: payload,
                    toHost: "255.255.255.255",
                    port: port,
                    boundInterfaceIndex: UInt32(iface.index)
                )
            }
            for neighbor in arpHosts where !localIPs.contains(neighbor) {
                guard let matched = interfaces.first(where: {
                    NativeNetworkInterfaces.ipv4SubnetMatches($0.address, netmask: $0.netmask, neighbor)
                }) else { continue }
                recordUnicast(LanDiscoveryNetworking.sendUDPStatus(
                    fd: socketFD,
                    payload: payload,
                    toHost: neighbor,
                    port: port,
                    boundInterfaceIndex: UInt32(matched.index)
                ))
            }
            if unicastAttempted > 0 && unicastSucceeded == 0 && unicastBlockedErrno != 0 {
                let err = unicastBlockedErrno
                Task { @MainActor [weak self] in
                    guard let self, self.isRunning, self.generation == token else { return }
                    self.onFailure("lan-egress-blocked:errno=\(err)")
                }
            } else if unicastSucceeded > 0 {
                Task { @MainActor [weak self] in
                    guard let self, self.isRunning, self.generation == token else { return }
                    self.onReady()
                }
            }
        }
    }

    private func triggerFullScan(token: Int) {
        probeKnownAndBroadcast()
        guard enableSubnetSweep, isRunning, fd >= 0, let payload = makeQueryPayload() else { return }
        sweepTask?.cancel()
        let interfaces = NativeNetworkInterfaces.activeIPv4Interfaces(knownInterfaces: [])
        let localIPs = Set(interfaces.map(\.address))
        let port = beaconPort
        let socketFD = fd

        // Deduplicate interfaces sharing the exact same IPv4 subnet (e.g. wired en0 + Wi-Fi en1).
        var seenSubnets = Set<String>()
        var batches: [(interfaceIndex: UInt32, targets: [String])] = []
        for iface in interfaces {
            guard !LanDiscoveryNetworking.isLikelyVMBridge(iface.name) else { continue }
            guard let ipVal = LanDiscoveryNetworking.parseIPv4(iface.address),
                  let maskVal = LanDiscoveryNetworking.parseIPv4(iface.netmask) else { continue }
            let subnetKey = "\(ipVal & maskVal)/\(maskVal)"
            guard seenSubnets.insert(subnetKey).inserted else { continue }
            let targets = LanDiscoveryNetworking.subnetScanTargets(
                ip: iface.address,
                netmask: iface.netmask,
                excluding: localIPs,
                maxHosts: 1024
            )
            if !targets.isEmpty {
                batches.append((UInt32(iface.index), targets))
            }
        }
        guard !batches.isEmpty else { return }

        sweepTask = Task { @MainActor [weak self] in
            // Give broadcast + ARP probes a 80 ms head start before paced unicast sweep.
            try? await Task.sleep(for: .milliseconds(80))
            guard let self, self.isRunning, self.generation == token, self.fd == socketFD else { return }
            let chunkSize = 64
            for batch in batches {
                var index = 0
                while index < batch.targets.count {
                    guard !Task.isCancelled, self.isRunning, self.generation == token, self.fd == socketFD else { return }
                    let end = min(index + chunkSize, batch.targets.count)
                    let slice = Array(batch.targets[index..<end])
                    let ifaceIdx = batch.interfaceIndex
                    LanDiscoveryNetworking.asyncSend(on: self.queue) {
                        for host in slice {
                            LanDiscoveryNetworking.sendUDP(
                                fd: socketFD,
                                payload: payload,
                                toHost: host,
                                port: port,
                                boundInterfaceIndex: ifaceIdx
                            )
                        }
                    }
                    index = end
                    if index < batch.targets.count {
                        try? await Task.sleep(for: .milliseconds(6))
                    }
                }
            }
        }
    }

    private func ingest(_ packets: [(LanDiscoveryPacket, String, UInt16)]) {
        let now = DispatchTime.now().uptimeNanoseconds
        let interfaces = NativeNetworkInterfaces.activeIPv4Interfaces(knownInterfaces: [])
        var changed = false
        for (packet, host, _) in packets {
            guard case let .announce(sender, purpose, tcpPort, intendedPeer, name) = packet,
                  sender != local else { continue }
            if purpose == .main, intendedPeer != local { continue }
            let matchedIfaces = interfaces
                .filter { NativeNetworkInterfaces.ipv4SubnetMatches($0.address, netmask: $0.netmask, host) }
                .map(\.name)
            let endpointPort = NWEndpoint.Port(rawValue: tcpPort > 0 ? tcpPort : beaconPort) ?? NWEndpoint.Port(rawValue: 1)!
            let endpoint = NWEndpoint.hostPort(host: NWEndpoint.Host(host), port: endpointPort)
            let dedupeKey = "\(sender.fingerprint)|\(purpose.rawValue)"
            let id = "lan|\(sender.fingerprint)|\(purpose.rawValue)|\(host)"
            let device = DiscoveredDevice(
                id: id,
                name: name,
                purpose: purpose,
                advertisedIdentity: sender,
                intendedPeer: intendedPeer,
                endpoint: endpoint,
                interfaces: Array(Set(matchedIfaces)).sorted(),
                discoveryHost: host,
                beaconPort: beaconPort
            )
            // When a peer transitions between presence and pairing, clear the superseded state.
            if purpose == .pairing {
                if entries.removeValue(forKey: "\(sender.fingerprint)|\(DiscoveryPurpose.presence.rawValue)") != nil {
                    changed = true
                }
            }
            if let previous = entries[dedupeKey] {
                let sameDevice = previous.device.id == device.id
                    && previous.device.name == device.name
                    && previous.device.purpose == device.purpose
                    && previous.device.interfaces == device.interfaces
                    && previous.device.discoveryHost == device.discoveryHost
                    && previous.device.endpoint == device.endpoint
                entries[dedupeKey] = Entry(device: device, lastSeenNanos: now)
                if !sameDevice { changed = true }
            } else if entries.count < 64 {
                entries[dedupeKey] = Entry(device: device, lastSeenNanos: now)
                changed = true
            }
        }
        if changed { publish() }
    }

    private func pruneExpired() {
        let now = DispatchTime.now().uptimeNanoseconds
        let before = entries.count
        entries = entries.filter { now &- $0.value.lastSeenNanos < Self.entryTTLNanos }
        if entries.count != before { publish() }
    }

    private func publish() {
        let unsorted: [DiscoveredDevice] = entries.values.map(\.device)
        let devices = unsorted.sorted { lhs, rhs in
            lhs.name == rhs.name ? lhs.id < rhs.id : lhs.name < rhs.name
        }
        onDevices(devices)
    }
}

/// Lightweight Bonjour TXT presence registration (zero TCP socket) so macOS
/// devices on mDNS-capable networks also see each other as soon as the app opens.
@MainActor
public final class NativeBonjourPresence {
    public private(set) var isRunning = false
    public var onRegistrationResult: @MainActor (Int32) -> Void = { _ in }

    private final class CallbackContext: @unchecked Sendable {
        weak var owner: NativeBonjourPresence?
        init(owner: NativeBonjourPresence) { self.owner = owner }
    }

    private let identity: DeviceID
    private let name: String
    private let port: UInt16
    private let queue = DispatchQueue(label: "cc.godd.deskfuse.v2.bonjour-presence")
    private var serviceRef: DNSServiceRef?
    private var callbackContext: Unmanaged<CallbackContext>?

    public init(identity: DeviceID, name: String, port: UInt16 = NativeLanBeacon.defaultPort) {
        self.identity = identity
        self.name = PairingMessage.validDeviceName(name) ? name : "Mac"
        self.port = port
    }

    public func start() {
        guard !isRunning else { return }
        let serviceName = "DeskFuse-" + String(identity.fingerprint.prefix(12)) + "-" + DiscoveryPurpose.presence.rawValue
        let txtBytes = Self.encodeTXTRecord([
            "v": "2",
            "id": identity.fingerprint,
            "name": name,
            "purpose": DiscoveryPurpose.presence.rawValue,
        ])

        let box = Unmanaged.passRetained(CallbackContext(owner: self))
        let (status, ref) = Self.registerService(
            serviceName: serviceName,
            port: port,
            txtBytes: txtBytes,
            contextPointer: box.toOpaque()
        )
        guard status == kDNSServiceErr_NoError, let registered = ref else {
            box.release()
            onRegistrationResult(status)
            return
        }
        let queueStatus = DNSServiceSetDispatchQueue(registered, queue)
        guard queueStatus == kDNSServiceErr_NoError else {
            DNSServiceRefDeallocate(registered)
            box.release()
            onRegistrationResult(queueStatus)
            return
        }
        serviceRef = registered
        callbackContext = box
        isRunning = true
    }

    private nonisolated static func registerService(
        serviceName: String,
        port: UInt16,
        txtBytes: Data,
        contextPointer: UnsafeMutableRawPointer
    ) -> (DNSServiceErrorType, DNSServiceRef?) {
        var ref: DNSServiceRef?
        let status: DNSServiceErrorType = txtBytes.withUnsafeBytes { raw in
            DNSServiceRegister(
                &ref,
                DNSServiceFlags(kDNSServiceFlagsIncludeP2P),
                0,
                serviceName,
                NativeDiscovery.serviceType,
                nil,
                nil,
                port.bigEndian,
                UInt16(raw.count),
                raw.baseAddress,
                { _, _, errorCode, _, _, _, ctx in
                    guard let ctx else { return }
                    let box = Unmanaged<CallbackContext>.fromOpaque(ctx).takeUnretainedValue()
                    Task { @MainActor in
                        box.owner?.onRegistrationResult(errorCode)
                    }
                },
                contextPointer
            )
        }
        return (status, ref)
    }

    public func stop() {
        isRunning = false
        let ref = serviceRef
        let box = callbackContext
        serviceRef = nil
        callbackContext = nil
        if let ref {
            Self.deallocateService(ref, on: queue)
        }
        box?.release()
    }

    private nonisolated static func deallocateService(_ ref: DNSServiceRef, on queue: DispatchQueue) {
        queue.sync {
            DNSServiceRefDeallocate(ref)
        }
    }

    static func encodeTXTRecord(_ dictionary: [String: String]) -> Data {
        var result = Data()
        for key in dictionary.keys.sorted() {
            guard let value = dictionary[key] else { continue }
            let entry = Data("\(key)=\(value)".utf8)
            guard entry.count <= 255 else { continue }
            result.append(UInt8(entry.count))
            result.append(entry)
        }
        return result
    }
}
