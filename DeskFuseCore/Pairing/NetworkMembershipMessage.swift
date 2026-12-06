import Darwin
import Foundation

/// Bounded member summary exchanged over an already-authenticated mTLS Control
/// stream so peers in the same trusted network automatically pair and mesh.
/// `hintAddresses` are untrusted LAN location hints only; real connections
/// always require full 32-byte SPKI certificate pinning against `deviceID`.
public struct NetworkMemberDescriptor: Codable, Equatable, Sendable {
    public static let maximumHintAddresses = 4

    public let deviceID: DeviceID
    public let displayName: String
    public let trustedAtEpochSeconds: Int64
    public let hintAddresses: [String]

    public init(
        deviceID: DeviceID,
        displayName: String,
        trustedAtEpochSeconds: Int64,
        hintAddresses: [String] = []
    ) {
        self.deviceID = deviceID
        self.displayName = PairingMessage.validDeviceName(displayName) ? displayName : "Mac"
        self.trustedAtEpochSeconds = trustedAtEpochSeconds
        self.hintAddresses = NetworkMeshPlanner.sanitizeHintAddresses(hintAddresses)
    }
}

public struct NetworkMembershipMessage: Codable, Equatable, Sendable {
    public static let maximumBodyBytes = 32 * 1024
    public static let maximumMembers = 64

    public let schema: Int
    public let members: [NetworkMemberDescriptor]

    public init(members: [NetworkMemberDescriptor]) {
        schema = 1
        self.members = members
    }

    public func encoded() throws -> Data {
        try validate()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(self)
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
        try decoded.validate()
        return decoded
    }

    private func validate() throws {
        guard schema == 1, members.count <= Self.maximumMembers else {
            throw ControlProtocolError.malformed
        }
        var seen = Set<DeviceID>()
        for member in members {
            guard seen.insert(member.deviceID).inserted,
                  PairingMessage.validDeviceName(member.displayName),
                  member.hintAddresses.count <= NetworkMemberDescriptor.maximumHintAddresses else {
                throw ControlProtocolError.malformed
            }
            var seenHints = Set<String>()
            for address in member.hintAddresses {
                guard seenHints.insert(address).inserted,
                      NetworkMeshPlanner.isValidHintIPv4(address) else {
                    throw ControlProtocolError.malformed
                }
            }
        }
    }
}

/// Pure, deterministic planning logic for mesh trust admission and connection
/// role election (without side effects or IO).
public enum NetworkMeshPlanner {
    /// Deterministic role election between two distinct peers:
    /// lexicographically smaller `DeviceID.fingerprint` dials (`accepting == false`),
    /// larger listens (`accepting == true`). Strictly anti-symmetric for `local != peer`.
    public static func shouldDial(local: DeviceID, peer: DeviceID) -> Bool {
        guard local != peer else { return false }
        return local.fingerprint < peer.fingerprint
    }

    public static func isValidHintIPv4(_ address: String) -> Bool {
        guard !address.isEmpty,
              address.utf8.count <= 15,
              !address.contains(":"),
              address != "0.0.0.0" else {
            return false
        }
        if address.hasPrefix("127.") && address != "127.0.0.1" {
            return false
        }
        var addr = in_addr()
        return inet_pton(AF_INET, address, &addr) == 1
    }

    /// Deduplicates and bounds IPv4 hint addresses, preferring non-loopback LAN
    /// addresses and keeping `127.0.0.1` only when no non-loopback hint exists.
    public static func sanitizeHintAddresses(_ raw: [String]) -> [String] {
        var nonLoopback: [String] = []
        var hasLoopback = false
        var seen = Set<String>()
        for item in raw {
            let trimmed = item.trimmingCharacters(in: .whitespacesAndNewlines)
            guard isValidHintIPv4(trimmed), seen.insert(trimmed).inserted else { continue }
            if trimmed == "127.0.0.1" {
                hasLoopback = true
            } else if nonLoopback.count < NetworkMemberDescriptor.maximumHintAddresses {
                nonLoopback.append(trimmed)
            }
        }
        if !nonLoopback.isEmpty { return nonLoopback }
        return hasLoopback ? ["127.0.0.1"] : []
    }

    /// Builds the deterministic outbound roster for `recipient`, excluding
    /// `recipient` itself and any non-trusted records.
    public static func outboundMessage(
        from peers: [TrustedPeer],
        excluding recipient: DeviceID,
        hintsByDevice: [DeviceID: [String]] = [:]
    ) -> NetworkMembershipMessage {
        let sorted = peers
            .filter { $0.status == .trusted && $0.deviceID != recipient }
            .sorted { $0.deviceID.fingerprint < $1.deviceID.fingerprint }
            .prefix(NetworkMembershipMessage.maximumMembers)
        let descriptors = sorted.map { peer in
            let epochSeconds = peer.trustedAt.timeIntervalSince1970.isFinite
                ? Int64(peer.trustedAt.timeIntervalSince1970)
                : 0
            return NetworkMemberDescriptor(
                deviceID: peer.deviceID,
                displayName: peer.name,
                trustedAtEpochSeconds: epochSeconds,
                hintAddresses: hintsByDevice[peer.deviceID] ?? []
            )
        }
        return NetworkMembershipMessage(members: descriptors)
    }

    /// Converts an authenticated sender's roster into candidate `TrustedPeer`
    /// records for local admission, filtering out `local` and `sender`.
    public static func trustRecords(
        from message: NetworkMembershipMessage,
        local: DeviceID,
        sender: DeviceID,
        now: Date = Date()
    ) -> [TrustedPeer] {
        message.members.compactMap { member -> TrustedPeer? in
            guard member.deviceID != local, member.deviceID != sender else { return nil }
            let rawDate = Date(timeIntervalSince1970: TimeInterval(member.trustedAtEpochSeconds))
            let trustedAt: Date
            if member.trustedAtEpochSeconds > 0,
               rawDate.timeIntervalSince1970.isFinite,
               rawDate <= now {
                trustedAt = rawDate
            } else {
                trustedAt = now
            }
            let contextID = TrustedPeer.networkPairingContextID(
                local: local,
                peer: member.deviceID,
                introducedBy: sender
            )
            return TrustedPeer(
                deviceID: member.deviceID,
                pairingContextID: contextID,
                trustedAt: trustedAt,
                displayName: member.displayName,
                introducedBy: sender
            )
        }
    }
}
