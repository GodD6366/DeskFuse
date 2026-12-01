import Darwin
import Foundation
@preconcurrency import Network
import Synchronization

public enum NetworkInterfaceError: String, Error, Sendable { case unavailable }
public struct NativeNetworkInterface: Identifiable, Equatable, Sendable {
    public let name: String
    public let index: Int
    public let kind: String
    /// Automatic route preference: Thunderbolt bridge, wired, Wi-Fi, then anything else.
    public let rank: Int
    public var id: String { name }
    public var title: String { "\(kind) · \(name)" }
    public init(name: String, index: Int, kind: String, rank: Int) {
        self.name = name; self.index = index; self.kind = kind; self.rank = rank
    }

    public static func ipv4Addresses() -> [(interface: String, address: String)] {
        var interfaces: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&interfaces) == 0 else { return [] }
        defer { freeifaddrs(interfaces) }
        var result: [(interface: String, address: String)] = []
        var cursor = interfaces
        while let item = cursor {
            let value = item.pointee; cursor = value.ifa_next
            let flags = Int32(value.ifa_flags)
            guard flags & IFF_UP != 0, flags & IFF_RUNNING != 0, flags & IFF_LOOPBACK == 0,
                  let address = value.ifa_addr, address.pointee.sa_family == sa_family_t(AF_INET) else { continue }
            var host = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            guard getnameinfo(address, socklen_t(address.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 else { continue }
            let ip = host.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
            guard ip != "0.0.0.0" else { continue }
            result.append((String(cString: value.ifa_name), ip))
        }
        return result.sorted { ($0.interface, $0.address) < ($1.interface, $1.address) }
    }
}

/// An exact, immutable interface constraint, not merely a source address or a
/// Wi-Fi/wired preference. Public Swift and C Network APIs use their own native
/// interface handles; never bridge private overlay objects.
@MainActor
public final class NativeInterfaceBinding {
    public let name: String
    public let index: Int
    private let swiftInterface: NWInterface
    private let rawInterface: nw_interface_t
    fileprivate init(swift: NWInterface, raw: nw_interface_t) {
        name = swift.name; index = swift.index; swiftInterface = swift; rawInterface = raw
    }
    /// For scoping a Bonjour endpoint to the same interface the connection is bound to.
    public var interface: NWInterface { swiftInterface }
    public func validate() throws {
        guard if_nametoindex(name) == UInt32(index) else { throw NetworkInterfaceError.unavailable }
    }
    func apply(to parameters: NWParameters) throws {
        try validate(); parameters.requiredInterface = swiftInterface
    }
    func apply(to parameters: nw_parameters_t) throws {
        try validate(); nw_parameters_require_interface(parameters, rawInterface)
    }
}

/// Monitors live for the lifetime of `DevicesModel` so background automatic
/// reconnection, interface pinning, and route selection keep working after the
/// main window closes. Active connection owners retain immutable bindings.
/// Match both public API inventories by name AND index before offering an exact
/// interface to the UI.
@MainActor
public final class NativeNetworkInterfaces {
    public var onInterfaces: @MainActor ([NativeNetworkInterface]) -> Void = { _ in }
    public private(set) var interfaces: [NativeNetworkInterface] = []
    private var swiftMonitor: NWPathMonitor?
    private var rawMonitor: nw_path_monitor_t?
    private var swiftInterfaces: [NWInterface] = []
    private var rawInterfaces: [nw_interface_t] = []
    private var probedSwift: [String: NWInterface] = [:]
    private var probedRaw: [String: nw_interface_t] = [:]
    private var activeProbes: [NWConnection] = []
    private var activeRawProbes: [nw_connection_t] = []
    private var generation = 0
    private var lastRawUpdate: UInt64 = 0
    private let queue = DispatchQueue(label: "cc.godd.deskfuse.v2.interface-inventory")
    public init() {}
    public func start() {
        guard swiftMonitor == nil else { return }
        generation += 1; let token = generation
        let swift = NWPathMonitor(); swiftMonitor = swift
        swift.pathUpdateHandler = { [weak self, weak swift] _ in
            Task { @MainActor in
                guard let self, self.generation == token, self.swiftMonitor === swift, let swift else { return }
                self.swiftInterfaces = Array(swift.currentPath.availableInterfaces.prefix(64))
                self.probeSupplementalInterfaces()
                self.publish()
            }
        }
        swift.start(queue: queue)
        let raw = nw_path_monitor_create(); rawMonitor = raw
        let sequence = Mutex<UInt64>(0)
        nw_path_monitor_set_update_handler(raw) { @Sendable [weak self] path in
            var found: [nw_interface_t] = []
            nw_path_enumerate_interfaces(path) { interface in
                guard found.count < 64 else { return false }
                found.append(interface); return true
            }
            let values = found
            let number = sequence.withLock { value in value += 1; return value }
            Task { @MainActor in
                guard let self, self.generation == token, self.rawMonitor != nil, number > self.lastRawUpdate else { return }
                self.lastRawUpdate = number; self.rawInterfaces = values
                self.probeSupplementalInterfaces()
                self.publish()
            }
        }
        nw_path_monitor_set_queue(raw, queue); nw_path_monitor_start(raw)
        probeSupplementalInterfaces()
    }
    /// Re-scans local non-default-route interfaces (such as Thunderbolt Bridge `bridge0`)
    /// that `NWPathMonitor` omits because they have no default gateway.
    public func refresh() {
        guard swiftMonitor != nil else { return }
        probeSupplementalInterfaces()
        publish()
    }
    public func stop() {
        generation += 1; swiftMonitor?.cancel(); swiftMonitor = nil
        if let rawMonitor { nw_path_monitor_cancel(rawMonitor); self.rawMonitor = nil }
        cancelProbes()
        swiftInterfaces.removeAll(); rawInterfaces.removeAll()
        probedSwift.removeAll(); probedRaw.removeAll(); lastRawUpdate = 0
        interfaces.removeAll(); onInterfaces([])
    }
    public func binding(named name: String) throws -> NativeInterfaceBinding? {
        if name.isEmpty { return nil }
        let allSwift = swiftInterfaces + Array(probedSwift.values)
        let allRaw = rawInterfaces + Array(probedRaw.values)
        guard let swift = allSwift.first(where: { $0.name == name }),
              let raw = allRaw.first(where: { Self.matches($0, swift) }) else { throw NetworkInterfaceError.unavailable }
        let value = NativeInterfaceBinding(swift: swift, raw: raw)
        try value.validate(); return value
    }
    private static func matches(_ raw: nw_interface_t, _ swift: NWInterface) -> Bool {
        nw_interface_get_index(raw) == UInt32(swift.index) && String(cString: nw_interface_get_name(raw)) == swift.name
    }
    public static func isSystemVirtualInterface(_ name: String) -> Bool {
        let prefixes = ["utun", "awdl", "llw", "anpi", "anri", "ap", "gif", "stf", "ipsec", "ppp", "lo"]
        return prefixes.contains { name.hasPrefix($0) }
    }

    public static func fallbackKind(for name: String) -> String? {
        if name.hasPrefix("bridge") { return "雷电" }
        return nil
    }

    private func cancelProbes() {
        for conn in activeProbes { conn.cancel() }
        activeProbes.removeAll()
        for raw in activeRawProbes { nw_connection_cancel(raw) }
        activeRawProbes.removeAll()
    }

    private struct SupplementalCandidate {
        let name: String
        let index: UInt32
        let probeHost: String
    }

    private static func supplementalCandidates() -> [SupplementalCandidate] {
        var interfaces: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&interfaces) == 0 else { return [] }
        defer { freeifaddrs(interfaces) }

        struct Entry {
            var nonLinkLocalV4Probe: String?
            var anyV4Probe: String?
        }
        var active: [String: Entry] = [:]
        var cursor = interfaces
        while let item = cursor {
            let value = item.pointee; cursor = value.ifa_next
            let flags = Int32(value.ifa_flags)
            guard flags & IFF_UP != 0, flags & IFF_RUNNING != 0, flags & IFF_LOOPBACK == 0,
                  let addr = value.ifa_addr, addr.pointee.sa_family == sa_family_t(AF_INET) else { continue }
            let name = String(cString: value.ifa_name)
            guard !isSystemVirtualInterface(name) else { continue }
            var host = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            guard getnameinfo(addr, socklen_t(addr.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 else { continue }
            let ip = host.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
            guard ip != "0.0.0.0" else { continue }
            let probe = ipv4SubnetPeer(address: addr, netmask: value.ifa_netmask) ?? ip
            var entry = active[name] ?? Entry()
            entry.anyV4Probe = entry.anyV4Probe ?? probe
            if !ip.hasPrefix("169.254.") {
                entry.nonLinkLocalV4Probe = entry.nonLinkLocalV4Probe ?? probe
            }
            active[name] = entry
        }

        var result: [SupplementalCandidate] = []
        for (name, entry) in active.sorted(by: { $0.key < $1.key }) {
            let index = if_nametoindex(name)
            guard index > 0 else { continue }
            // Always include active Thunderbolt Bridge interfaces (bridge*), which rarely
            // have a default gateway and use IPv4 link-local (169.254.x.x) or static IPv4.
            // Also include direct wired interfaces with a non-APIPA static IPv4.
            let isBridge = name.hasPrefix("bridge")
            let probeHost = isBridge ? entry.anyV4Probe : entry.nonLinkLocalV4Probe
            if let probeHost {
                result.append(SupplementalCandidate(name: name, index: index, probeHost: probeHost))
            }
        }
        return result
    }

    private static func ipv4SubnetPeer(address: UnsafePointer<sockaddr>, netmask: UnsafePointer<sockaddr>?) -> String? {
        let localIP = address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { UInt32(bigEndian: $0.pointee.sin_addr.s_addr) }
        let mask: UInt32
        if let netmask, netmask.pointee.sa_family == sa_family_t(AF_INET) {
            mask = netmask.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { UInt32(bigEndian: $0.pointee.sin_addr.s_addr) }
        } else {
            mask = 0xFFFF_FF00
        }
        let hostMask = ~mask
        guard hostMask >= 3 else { return nil }
        let network = localIP & mask
        let hostPart = localIP & hostMask
        let peerHost: UInt32 = hostPart == 1 ? 2 : 1
        var peerAddr = in_addr(s_addr: (network | peerHost).bigEndian)
        var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        guard inet_ntop(AF_INET, &peerAddr, &buffer, socklen_t(buffer.count)) != nil else { return nil }
        return buffer.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
    }

    private func probeSupplementalInterfaces() {
        let candidates = Self.supplementalCandidates()
        let activeByName = Dictionary(uniqueKeysWithValues: candidates.map { ($0.name, $0.index) })
        // Drop stale probed handles when an interface goes down or changes index.
        probedSwift = probedSwift.filter { name, iface in
            activeByName[name] == UInt32(iface.index) && if_nametoindex(name) == UInt32(iface.index)
        }
        probedRaw = probedRaw.filter { name, iface in
            let idx = nw_interface_get_index(iface)
            return activeByName[name] == idx && if_nametoindex(name) == idx
        }

        let monitorSwiftNames = Set(swiftInterfaces.map(\.name))
        let monitorRawNames = Set(rawInterfaces.map { String(cString: nw_interface_get_name($0)) })
        let token = generation

        for candidate in candidates {
            let needSwift = !monitorSwiftNames.contains(candidate.name) && probedSwift[candidate.name] == nil
            let needRaw = !monitorRawNames.contains(candidate.name) && probedRaw[candidate.name] == nil
            if needSwift {
                let udpParameters = NWParameters.udp
                NativeTLS.enforceIPv4(udpParameters)
                let conn = NWConnection(host: NWEndpoint.Host(candidate.probeHost), port: 9, using: udpParameters)
                activeProbes.append(conn)
                conn.pathUpdateHandler = { [weak self, weak conn] path in
                    guard let matched = path.availableInterfaces.first(where: {
                        $0.name == candidate.name && UInt32($0.index) == candidate.index
                    }) else { return }
                    conn?.cancel()
                    Task { @MainActor in
                        guard let self, self.generation == token else { return }
                        if let conn { self.activeProbes.removeAll { $0 === conn } }
                        self.probedSwift[candidate.name] = matched
                        self.publish()
                    }
                }
                conn.start(queue: queue)
                queue.asyncAfter(deadline: .now() + 2) { [weak self, weak conn] in
                    conn?.cancel()
                    Task { @MainActor in
                        guard let self, let conn else { return }
                        self.activeProbes.removeAll { $0 === conn }
                    }
                }
            }
            if needRaw {
                let endpoint = nw_endpoint_create_host(candidate.probeHost, "9")
                let rawParameters = nw_parameters_create()
                NativeTLS.enforceIPv4(rawParameters)
                let rawConn = nw_connection_create(endpoint, rawParameters)
                activeRawProbes.append(rawConn)
                nw_connection_set_path_changed_handler(rawConn) { @Sendable [weak self] path in
                    var matched: nw_interface_t?
                    nw_path_enumerate_interfaces(path) { iface in
                        if String(cString: nw_interface_get_name(iface)) == candidate.name,
                           nw_interface_get_index(iface) == candidate.index {
                            matched = iface
                            return false
                        }
                        return true
                    }
                    guard let matched else { return }
                    nw_connection_cancel(rawConn)
                    Task { @MainActor in
                        guard let self, self.generation == token else { return }
                        self.probedRaw[candidate.name] = matched
                        self.publish()
                    }
                }
                nw_connection_set_queue(rawConn, queue)
                nw_connection_start(rawConn)
                queue.asyncAfter(deadline: .now() + 2) {
                    nw_connection_cancel(rawConn)
                }
            }
        }
    }

    private func publish() {
        var seen = Set<String>()
        let allSwift = swiftInterfaces + Array(probedSwift.values)
        let allRaw = rawInterfaces + Array(probedRaw.values)
        let values = allSwift.compactMap { value -> NativeNetworkInterface? in
            guard value.type != .loopback,
                  !Self.isSystemVirtualInterface(value.name),
                  seen.insert(value.name).inserted,
                  allRaw.contains(where: { Self.matches($0, value) }),
                  if_nametoindex(value.name) == UInt32(value.index) else { return nil }
            let kind: String, rank: Int
            if value.name.hasPrefix("bridge") { kind = "雷电"; rank = 0 } else {
                switch value.type {
                case .wiredEthernet: kind = "有线"; rank = 1
                case .wifi: kind = "Wi-Fi"; rank = 2
                case .cellular: kind = "蜂窝网络"; rank = 4
                default: kind = "其他网络"; rank = 3
                }
            }
            return NativeNetworkInterface(name: value.name, index: value.index, kind: kind, rank: rank)
        }.sorted { $0.name < $1.name }
        if interfaces != values { interfaces = values; onInterfaces(values) }
    }
}
