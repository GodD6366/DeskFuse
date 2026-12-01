import Darwin
import Foundation
@preconcurrency import Network

/// Observed from this exact connected flow, not the system's preferred route or
/// every available NIC. Costs/quality changes alone do not change this identity.
public struct NativeConnectionRoute: Equatable, Sendable {
    public let localEndpoint: String
    public let remoteEndpoint: String
    public let interfaceTypes: [String]
    public let interfaceNames: [String]
    static func read(_ path: NWPath) -> Self? {
        guard let local = path.localEndpoint, let remote = path.remoteEndpoint,
              case let .hostPort(host, port) = local, port.rawValue > 0,
              case let .hostPort(remoteHost, _) = remote else { return nil }
        guard !isIPv6Host(host), !isIPv6Host(remoteHost) else { return nil }
        let address = String(describing: host)
        guard address != "0.0.0.0" else { return nil }
        let candidates: [(NWInterface.InterfaceType, String)] = [(.wifi, "wifi"), (.wiredEthernet, "wired"), (.cellular, "cellular"), (.loopback, "loopback"), (.other, "other")]
        let types = candidates.filter { path.usesInterfaceType($0.0) }.map(\.1)
        var resolved = names(for: address)
        if resolved.isEmpty {
            resolved = Array(Set(path.availableInterfaces.filter { $0.type != .loopback && path.usesInterfaceType($0.type) }.map(\.name))).sorted()
        }
        return Self(localEndpoint: String(describing: local), remoteEndpoint: String(describing: remote),
                    interfaceTypes: types, interfaceNames: resolved)
    }
    static func hostString(_ endpoint: nw_endpoint_t) -> String? {
        switch nw_endpoint_get_type(endpoint) {
        case nw_endpoint_type_address:
            let address = nw_endpoint_get_address(endpoint)
            guard address.pointee.sa_family == sa_family_t(AF_INET) else { return nil }
            let raw = nw_endpoint_copy_address_string(endpoint)
            defer { free(raw) }
            let value = String(cString: raw)
            guard !value.isEmpty, !isIPv6Address(value) else { return nil }
            return value
        case nw_endpoint_type_host:
            let value = String(cString: nw_endpoint_get_hostname(endpoint))
            guard !value.isEmpty, !isIPv6Address(value) else { return nil }
            return value
        default:
            return nil
        }
    }

    public static func isIPv6Address(_ address: String) -> Bool {
        var candidate = address.trimmingCharacters(in: .whitespacesAndNewlines)
        if candidate.hasPrefix("["), let end = candidate.firstIndex(of: "]") {
            candidate = String(candidate[candidate.index(after: candidate.startIndex)..<end])
        } else if let hash = candidate.lastIndex(of: "#") {
            candidate = String(candidate[..<hash])
        }
        if let scope = candidate.firstIndex(of: "%") {
            candidate = String(candidate[..<scope])
        }
        guard candidate.contains(":") else { return false }
        var addr = in6_addr()
        return inet_pton(AF_INET6, candidate, &addr) == 1
    }

    public static func isIPv6Host(_ host: NWEndpoint.Host) -> Bool {
        switch host {
        case .ipv6:
            return true
        case let .name(name, _):
            return isIPv6Address(name)
        case .ipv4:
            return false
        @unknown default:
            return isIPv6Address(String(describing: host))
        }
    }

    /// Formats an IPv4 or hostname `NWEndpoint.Host` for C `nw_endpoint_create_host`.
    public static func nwEndpointHostString(_ host: NWEndpoint.Host) -> String {
        switch host {
        case let .name(name, _):
            return name
        case let .ipv4(address):
            return "\(address)"
        case let .ipv6(address):
            return "\(address)"
        @unknown default:
            return String(describing: host)
        }
    }
    static func read(_ path: nw_path_t) -> Self? {
        let candidates: [(nw_interface_type_t, String)] = [(nw_interface_type_wifi, "wifi"), (nw_interface_type_wired, "wired"), (nw_interface_type_cellular, "cellular"), (nw_interface_type_loopback, "loopback"), (nw_interface_type_other, "other")]
        let types = candidates.filter { nw_path_uses_interface_type(path, $0.0) }.map(\.1)
        if let local = nw_path_copy_effective_local_endpoint(path),
           let remote = nw_path_copy_effective_remote_endpoint(path),
           let localHost = hostString(local),
           let remoteHost = hostString(remote) {
            let localPort = nw_endpoint_get_port(local)
            let remotePort = nw_endpoint_get_port(remote)
            if localHost != "0.0.0.0", !isIPv6Address(localHost), !isIPv6Address(remoteHost), localPort > 0 {
                let resolved = names(for: localHost)
                return Self(localEndpoint: "\(localHost)#\(localPort)", remoteEndpoint: "\(remoteHost)#\(remotePort)",
                            interfaceTypes: types,
                            interfaceNames: resolved.isEmpty ? enumeratedInterfaces(path) : resolved)
            }
        }
        let fallback = enumeratedInterfaces(path)
        guard !fallback.isEmpty else { return nil }
        return Self(localEndpoint: "", remoteEndpoint: "", interfaceTypes: types, interfaceNames: fallback)
    }
    private static func enumeratedInterfaces(_ path: nw_path_t) -> [String] {
        var found = Set<String>()
        nw_path_enumerate_interfaces(path) { interface in
            let type = nw_interface_get_type(interface)
            if type != nw_interface_type_loopback, nw_path_uses_interface_type(path, type) {
                found.insert(String(cString: nw_interface_get_name(interface)))
            }
            return found.count < 64
        }
        return found.sorted()
    }
    /// Map the effective numeric IPv4 source address to its local interface instead
    /// of treating all potential NWPath.availableInterfaces as the active NIC.
    /// AI_NUMERICHOST prevents this observation from starting DNS requests.
    private static func names(for host: String) -> [String] {
        var hints = addrinfo(), resolved: UnsafeMutablePointer<addrinfo>?
        hints.ai_flags = AI_NUMERICHOST; hints.ai_family = AF_INET
        guard getaddrinfo(host, nil, &hints, &resolved) == 0, let resolved else { return [] }
        defer { freeaddrinfo(resolved) }
        var interfaces: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&interfaces) == 0 else { return [] }
        defer { freeifaddrs(interfaces) }
        var names: Set<String> = [], cursor = interfaces
        while let item = cursor {
            let value = item.pointee; cursor = value.ifa_next
            guard value.ifa_flags & UInt32(IFF_UP) != 0, let candidate = value.ifa_addr,
                  let address = resolved.pointee.ai_addr,
                  address.pointee.sa_family == sa_family_t(AF_INET),
                  candidate.pointee.sa_family == sa_family_t(AF_INET) else { continue }
            let name = String(cString: value.ifa_name)
            let matches = address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { first in
                candidate.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { second in first.pointee.sin_addr.s_addr == second.pointee.sin_addr.s_addr }
            }
            if matches { names.insert(name); if names.count == 64 { break } }
        }
        return names.sorted()
    }
}

enum NativePathFailure: String, Error, CustomStringConvertible {
    case changed = "network-path-changed", unavailable = "network-unavailable"
    var description: String { rawValue }
}
