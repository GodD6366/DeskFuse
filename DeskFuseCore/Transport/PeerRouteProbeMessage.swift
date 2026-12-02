import Darwin
import Foundation

public struct PeerRouteAdvertisement: Codable, Equatable, Sendable {
    public static let maximumBodyBytes = 2048
    public static let maximumAddresses = 16

    public let probePort: UInt16
    public let addresses: [String]

    public init(probePort: UInt16, addresses: [String]) {
        self.probePort = probePort
        self.addresses = Array(addresses.prefix(Self.maximumAddresses))
    }

    public func encoded() throws -> Data {
        guard probePort > 0 else { throw ControlProtocolError.malformed }
        for address in addresses {
            guard Self.isValidNonLoopbackIPv4(address) || address == "127.0.0.1" else {
                throw ControlProtocolError.malformed
            }
        }
        let data = try JSONEncoder().encode(self)
        guard data.count <= Self.maximumBodyBytes else { throw ControlProtocolError.tooLarge }
        return data
    }

    public static func decode(_ data: Data) throws -> Self {
        guard data.count <= maximumBodyBytes else { throw ControlProtocolError.tooLarge }
        let decoded: Self
        do {
            decoded = try JSONDecoder().decode(Self.self, from: data)
        } catch {
            throw ControlProtocolError.malformed
        }
        guard decoded.probePort > 0, decoded.addresses.count <= maximumAddresses else {
            throw ControlProtocolError.malformed
        }
        for address in decoded.addresses {
            guard isValidNonLoopbackIPv4(address) || address == "127.0.0.1" else {
                throw ControlProtocolError.malformed
            }
        }
        return decoded
    }

    private static func isValidNonLoopbackIPv4(_ address: String) -> Bool {
        guard !address.contains(":"), address != "0.0.0.0", !address.hasPrefix("127.") else { return false }
        var addr = in_addr()
        return inet_pton(AF_INET, address, &addr) == 1
    }
}

public struct PeerRouteProbeResult: Identifiable, Equatable, Sendable {
    public let interfaceName: String
    public let interfaceIndex: Int
    public let kind: String
    public let rank: Int
    public let localAddress: String
    public let remoteAddress: String?
    public let rttMilliseconds: UInt64?
    public let reachable: Bool

    public var id: String { "\(interfaceName):\(localAddress)" }

    public init(
        interfaceName: String,
        interfaceIndex: Int,
        kind: String,
        rank: Int,
        localAddress: String,
        remoteAddress: String?,
        rttMilliseconds: UInt64?,
        reachable: Bool
    ) {
        self.interfaceName = interfaceName
        self.interfaceIndex = interfaceIndex
        self.kind = kind
        self.rank = rank
        self.localAddress = localAddress
        self.remoteAddress = remoteAddress
        self.rttMilliseconds = rttMilliseconds
        self.reachable = reachable
    }
}
