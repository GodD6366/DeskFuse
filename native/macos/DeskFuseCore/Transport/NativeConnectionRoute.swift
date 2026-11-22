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
              case let .hostPort(host, port) = local, port.rawValue > 0 else { return nil }
        let address = String(describing: host)
        guard address != "0.0.0.0", address != "::" else { return nil }
        let candidates: [(NWInterface.InterfaceType, String)] = [(.wifi, "wifi"), (.wiredEthernet, "wired"), (.cellular, "cellular"), (.loopback, "loopback"), (.other, "other")]
        return Self(localEndpoint: String(describing: local), remoteEndpoint: String(describing: remote),
                    interfaceTypes: candidates.filter { path.usesInterfaceType($0.0) }.map(\.1), interfaceNames: names(for: address))
    }
    static func read(_ path: nw_path_t) -> Self? {
        guard let local = nw_path_copy_effective_local_endpoint(path), let remote = nw_path_copy_effective_remote_endpoint(path),
              nw_endpoint_get_type(local) == nw_endpoint_type_host, nw_endpoint_get_type(remote) == nw_endpoint_type_host else { return nil }
        func address(_ endpoint: nw_endpoint_t) -> String { "\(String(cString: nw_endpoint_get_hostname(endpoint)))#\(nw_endpoint_get_port(endpoint))" }
        let host = String(cString: nw_endpoint_get_hostname(local))
        guard host != "0.0.0.0", host != "::", nw_endpoint_get_port(local) > 0 else { return nil }
        let candidates: [(nw_interface_type_t, String)] = [(nw_interface_type_wifi, "wifi"), (nw_interface_type_wired, "wired"), (nw_interface_type_cellular, "cellular"), (nw_interface_type_loopback, "loopback"), (nw_interface_type_other, "other")]
        return Self(localEndpoint: address(local), remoteEndpoint: address(remote),
                    interfaceTypes: candidates.filter { nw_path_uses_interface_type(path, $0.0) }.map(\.1), interfaceNames: names(for: host))
    }
    /// Map the effective numeric source address to its local interface instead
    /// of treating all potential NWPath.availableInterfaces as the active NIC.
    /// AI_NUMERICHOST prevents this observation from starting DNS requests.
    private static func names(for host: String) -> [String] {
        var hints = addrinfo(), resolved: UnsafeMutablePointer<addrinfo>?
        hints.ai_flags = AI_NUMERICHOST; hints.ai_family = AF_UNSPEC
        guard getaddrinfo(host, nil, &hints, &resolved) == 0, let resolved else { return [] }
        defer { freeaddrinfo(resolved) }
        var interfaces: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&interfaces) == 0 else { return [] }
        defer { freeifaddrs(interfaces) }
        var names: Set<String> = [], cursor = interfaces
        while let item = cursor {
            let value = item.pointee; cursor = value.ifa_next
            guard value.ifa_flags & UInt32(IFF_UP) != 0, let candidate = value.ifa_addr,
                  let address = resolved.pointee.ai_addr, address.pointee.sa_family == candidate.pointee.sa_family else { continue }
            let name = String(cString: value.ifa_name), matches: Bool
            if address.pointee.sa_family == sa_family_t(AF_INET) {
                matches = address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { first in
                    candidate.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { second in first.pointee.sin_addr.s_addr == second.pointee.sin_addr.s_addr }
                }
            } else if address.pointee.sa_family == sa_family_t(AF_INET6) {
                matches = address.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { first in
                    candidate.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { second in
                        let first = first.pointee, second = second.pointee
                        return (first.sin6_scope_id == 0 || first.sin6_scope_id == if_nametoindex(name)) &&
                            withUnsafeBytes(of: first.sin6_addr) { lhs in withUnsafeBytes(of: second.sin6_addr) { lhs.elementsEqual($0) } }
                    }
                }
            } else { matches = false }
            if matches { names.insert(name); if names.count == 64 { break } }
        }
        return names.sorted()
    }
}

enum NativePathFailure: String, Error, CustomStringConvertible {
    case changed = "network-path-changed", unavailable = "network-unavailable"
    var description: String { rawValue }
}
