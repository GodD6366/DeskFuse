import Darwin
import Foundation

public enum PeerTrustStatus: String, Codable, Sendable { case trusted, revoked }

public struct TrustedPeer: Codable, Equatable, Sendable {
    public let deviceID: DeviceID
    public let pairingContextID: Data
    public let trustedAt: Date
    public let displayName: String?
    public var name: String { displayName.flatMap { PairingMessage.validDeviceName($0) ? $0 : nil } ?? "Mac" }
    public fileprivate(set) var status: PeerTrustStatus

    public init(deviceID: DeviceID, pairingContextID: Data, trustedAt: Date, displayName: String? = nil) {
        self.deviceID = deviceID
        self.pairingContextID = pairingContextID
        self.trustedAt = trustedAt
        self.displayName = displayName.flatMap { PairingMessage.validDeviceName($0) ? $0 : nil }
        status = .trusted
    }
}

/// Dedicated v2 data directory only. PendingPin/nonce/connection state is NEVER
/// persisted. All mutations write a replacement snapshot before publishing memory.
public struct PeerTrustStore {
    public static let maximumPeers = 256
    private let fileURL: URL
    public private(set) var peers: [DeviceID: TrustedPeer]

    private struct Snapshot: Codable {
        var schema = 1
        let peers: [TrustedPeer]
    }

    public init(directory: URL) throws {
        fileURL = directory.appendingPathComponent("trusted-peers.json")
        if FileManager.default.fileExists(atPath: fileURL.path) {
            let attributes = try FileManager.default.attributesOfItem(atPath: fileURL.path)
            guard ((attributes[.size] as? NSNumber)?.intValue ?? Int.max) <= 256 * 1024 else {
                throw PairingError.invalidTrustStore
            }
            let snapshot = try JSONDecoder().decode(Snapshot.self, from: Data(contentsOf: fileURL))
            guard snapshot.schema == 1, snapshot.peers.count <= Self.maximumPeers else { throw PairingError.invalidTrustStore }
            var loaded: [DeviceID: TrustedPeer] = [:]
            for peer in snapshot.peers {
                guard peer.pairingContextID.count == 32, peer.trustedAt.timeIntervalSince1970.isFinite,
                      loaded.updateValue(peer, forKey: peer.deviceID) == nil else { throw PairingError.invalidTrustStore }
            }
            peers = loaded
        } else { peers = [:] }
    }

    public func trusted(_ peer: DeviceID) -> TrustedPeer? {
        guard let record = peers[peer], record.status == .trusted else { return nil }
        return record
    }

    public mutating func trust(_ record: TrustedPeer) throws {
        guard record.status == .trusted, record.pairingContextID.count == 32, record.trustedAt.timeIntervalSince1970.isFinite else {
            throw PairingError.invalidTrustStore
        }
        if let old = peers[record.deviceID] {
            guard old.status == .trusted, old.pairingContextID == record.pairingContextID else { throw PairingError.trustConflict }
            return // Idempotent recovery for a locally committed pairing window.
        }
        guard peers.count < Self.maximumPeers else { throw PairingError.peerLimit }
        var next = peers
        next[record.deviceID] = record
        try save(next)
        peers = next
    }

    /// The runtime must ALSO close connections and revoke leases/Blob access.
    public mutating func revoke(_ peer: DeviceID) throws {
        guard var record = peers[peer] else { return }
        record.status = .revoked
        var next = peers
        next[peer] = record
        try save(next)
        peers = next
    }

    /// Explicit local unpair action, never triggered by a remote pin mismatch.
    public mutating func forget(_ peer: DeviceID) throws {
        var next = peers
        next.removeValue(forKey: peer)
        try save(next)
        peers = next
    }

    private func save(_ next: [DeviceID: TrustedPeer]) throws {
        let directory = fileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                               attributes: [.posixPermissions: 0o700])
        let attrs = try FileManager.default.attributesOfItem(atPath: directory.path)
        guard let mode = attrs[.posixPermissions] as? NSNumber, mode.intValue & 0o077 == 0,
              attrs[.type] as? FileAttributeType == .typeDirectory else { throw PairingError.insecureDirectory }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(Snapshot(peers: next.values.sorted { $0.deviceID.fingerprint < $1.deviceID.fingerprint }))
        let temporary = directory.appendingPathComponent(".trusted-peers-\(UUID().uuidString).tmp")
        let descriptor = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { try? FileManager.default.removeItem(at: temporary) }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        do {
            try handle.write(contentsOf: data)
            try handle.synchronize()
            try handle.close()
        } catch { try? handle.close(); throw error }
        guard rename(temporary.path, fileURL.path) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let directoryFD = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard directoryFD >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { Darwin.close(directoryFD) }
        guard fsync(directoryFD) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }
}
