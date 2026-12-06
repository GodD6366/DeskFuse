import CryptoKit
import Darwin
import Foundation

public enum PeerTrustStatus: String, Codable, Sendable { case trusted, revoked }

public struct ExcludedPeer: Codable, Equatable, Sendable {
    public let deviceID: DeviceID
    public let excludedAt: Date

    public init(deviceID: DeviceID, excludedAt: Date) {
        self.deviceID = deviceID
        self.excludedAt = excludedAt
    }
}

public struct TrustedPeer: Codable, Equatable, Sendable {
    public let deviceID: DeviceID
    public let pairingContextID: Data
    public let trustedAt: Date
    public let displayName: String?
    /// Non-nil when this peer was automatically admitted through trusted network
    /// membership sync from another already-trusted peer.
    public let introducedBy: DeviceID?
    public var isNetworkIntroduced: Bool { introducedBy != nil }
    public var name: String { displayName.flatMap { PairingMessage.validDeviceName($0) ? $0 : nil } ?? "Mac" }
    public fileprivate(set) var status: PeerTrustStatus

    public init(
        deviceID: DeviceID,
        pairingContextID: Data,
        trustedAt: Date,
        displayName: String? = nil,
        introducedBy: DeviceID? = nil
    ) {
        self.deviceID = deviceID
        self.pairingContextID = pairingContextID
        self.trustedAt = trustedAt
        self.displayName = displayName.flatMap { PairingMessage.validDeviceName($0) ? $0 : nil }
        self.introducedBy = introducedBy
        status = .trusted
    }

    /// Deterministic domain-separated 32-byte context digest for network-introduced
    /// peers, symmetric across `(local, peer)` and separate from direct pairing.
    public static func networkPairingContextID(local: DeviceID, peer: DeviceID, introducedBy: DeviceID) -> Data {
        let ordered = local.fingerprint < peer.fingerprint ? (local, peer) : (peer, local)
        var data = Data("DeskFuse/v2/mesh-trust\0".utf8)
        data.append(contentsOf: ordered.0.spkiSHA256)
        data.append(contentsOf: ordered.1.spkiSHA256)
        data.append(contentsOf: introducedBy.spkiSHA256)
        return Data(SHA256.hash(data: data))
    }
}

/// Dedicated v2 data directory only. PendingPin/nonce/connection state is NEVER
/// persisted. All mutations write a replacement snapshot before publishing memory.
public struct PeerTrustStore {
    public static let maximumPeers = 256
    private let fileURL: URL
    public private(set) var peers: [DeviceID: TrustedPeer]
    public private(set) var excludedPeers: [DeviceID: ExcludedPeer]

    private struct Snapshot: Codable {
        var schema = 1
        let peers: [TrustedPeer]
        var excludedPeers: [ExcludedPeer]?
    }

    private struct FileStamp: Equatable {
        let dev: dev_t
        let ino: ino_t
        let size: off_t
        let mtimeSec: Int
        let mtimeNsec: Int
    }

    private final class FileCache: @unchecked Sendable {
        static let shared = FileCache()
        private let lock = NSLock()
        private var entries: [String: (stamp: FileStamp, peers: [DeviceID: TrustedPeer], excluded: [DeviceID: ExcludedPeer])] = [:]

        static func stamp(forPath path: String) -> FileStamp? {
            var st = stat()
            guard stat(path, &st) == 0 else { return nil }
            return FileStamp(
                dev: st.st_dev,
                ino: st.st_ino,
                size: st.st_size,
                mtimeSec: st.st_mtimespec.tv_sec,
                mtimeNsec: st.st_mtimespec.tv_nsec
            )
        }

        func lookup(path: String, stamp: FileStamp) -> (peers: [DeviceID: TrustedPeer], excluded: [DeviceID: ExcludedPeer])? {
            lock.lock()
            defer { lock.unlock() }
            guard let entry = entries[path], entry.stamp == stamp else { return nil }
            return (entry.peers, entry.excluded)
        }

        func store(path: String, stamp: FileStamp, peers: [DeviceID: TrustedPeer], excluded: [DeviceID: ExcludedPeer]) {
            lock.lock()
            defer { lock.unlock() }
            if entries.count > 64 { entries.removeAll() }
            entries[path] = (stamp, peers, excluded)
        }

        func invalidate(path: String) {
            lock.lock()
            defer { lock.unlock() }
            entries.removeValue(forKey: path)
        }
    }

    public init(directory: URL) throws {
        fileURL = directory.appendingPathComponent("trusted-peers.json")
        if let stamp = FileCache.stamp(forPath: fileURL.path) {
            if let cached = FileCache.shared.lookup(path: fileURL.path, stamp: stamp) {
                peers = cached.peers
                excludedPeers = cached.excluded
                return
            }
            guard stamp.size <= 256 * 1024 else {
                throw PairingError.invalidTrustStore
            }
            let snapshot = try JSONDecoder().decode(Snapshot.self, from: Data(contentsOf: fileURL))
            guard snapshot.schema == 1, snapshot.peers.count <= Self.maximumPeers else { throw PairingError.invalidTrustStore }
            var loaded: [DeviceID: TrustedPeer] = [:]
            for peer in snapshot.peers {
                guard peer.pairingContextID.count == 32, peer.trustedAt.timeIntervalSince1970.isFinite,
                      loaded.updateValue(peer, forKey: peer.deviceID) == nil else { throw PairingError.invalidTrustStore }
            }
            let rawExcluded = snapshot.excludedPeers ?? []
            guard rawExcluded.count <= Self.maximumPeers else { throw PairingError.invalidTrustStore }
            var loadedExcluded: [DeviceID: ExcludedPeer] = [:]
            for entry in rawExcluded {
                guard entry.excludedAt.timeIntervalSince1970.isFinite,
                      loadedExcluded.updateValue(entry, forKey: entry.deviceID) == nil else {
                    throw PairingError.invalidTrustStore
                }
            }
            peers = loaded
            excludedPeers = loadedExcluded
            FileCache.shared.store(path: fileURL.path, stamp: stamp, peers: loaded, excluded: loadedExcluded)
        } else {
            FileCache.shared.invalidate(path: fileURL.path)
            peers = [:]
            excludedPeers = [:]
        }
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
        var nextExcluded = excludedPeers
        next[record.deviceID] = record
        // Explicit pairing clears any prior local exclusion tombstone for this peer.
        nextExcluded.removeValue(forKey: record.deviceID)
        try save(next, excluded: nextExcluded)
        peers = next
        excludedPeers = nextExcluded
    }

    /// Admits peers introduced via an already-trusted network member.
    /// Existing trusted/revoked records and locally excluded tombstones are never
    /// overwritten or resurrected. Returns only the newly persisted records.
    @discardableResult
    public mutating func trustNetworkMembers(_ records: [TrustedPeer]) throws -> [TrustedPeer] {
        guard !records.isEmpty else { return [] }
        var next = peers
        var added: [TrustedPeer] = []
        for record in records {
            guard record.status == .trusted,
                  record.pairingContextID.count == 32,
                  record.trustedAt.timeIntervalSince1970.isFinite,
                  record.introducedBy != nil else { continue }
            if next[record.deviceID] != nil { continue }
            if excludedPeers[record.deviceID] != nil { continue }
            guard next.count < Self.maximumPeers else { break }
            next[record.deviceID] = record
            added.append(record)
        }
        guard !added.isEmpty else { return [] }
        try save(next, excluded: excludedPeers)
        peers = next
        return added
    }

    /// The runtime must ALSO close connections and revoke leases/Blob access.
    public mutating func revoke(_ peer: DeviceID) throws {
        guard var record = peers[peer] else { return }
        record.status = .revoked
        var next = peers
        next[peer] = record
        try save(next, excluded: excludedPeers)
        peers = next
    }

    /// Explicit local unpair action, never triggered by a remote pin mismatch.
    /// When other trusted peers remain in the network, records a local exclusion
    /// tombstone so mesh sync does not resurrect the unpaired peer. When the last
    /// trusted peer is removed (leaving the network), clears tombstones so future
    /// network joins start clean.
    public mutating func forget(_ peer: DeviceID, now: Date = Date()) throws {
        var next = peers
        let removed = next.removeValue(forKey: peer)
        var nextExcluded = excludedPeers
        let hasRemainingTrusted = next.values.contains { $0.status == .trusted }
        if hasRemainingTrusted {
            if removed != nil, now.timeIntervalSince1970.isFinite {
                nextExcluded[peer] = ExcludedPeer(deviceID: peer, excludedAt: now)
                if nextExcluded.count > Self.maximumPeers,
                   let oldest = nextExcluded.values.min(by: {
                       ($0.excludedAt, $0.deviceID.fingerprint) < ($1.excludedAt, $1.deviceID.fingerprint)
                   }) {
                    nextExcluded.removeValue(forKey: oldest.deviceID)
                }
            }
        } else {
            nextExcluded.removeAll()
        }
        try save(next, excluded: nextExcluded)
        peers = next
        excludedPeers = nextExcluded
    }

    /// Explicit local leave-network action removing all trusted peers and tombstones.
    public mutating func forgetAll() throws {
        try save([:], excluded: [:])
        peers = [:]
        excludedPeers = [:]
    }

    private func save(_ next: [DeviceID: TrustedPeer], excluded: [DeviceID: ExcludedPeer]) throws {
        let directory = fileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                               attributes: [.posixPermissions: 0o700])
        let attrs = try FileManager.default.attributesOfItem(atPath: directory.path)
        guard let mode = attrs[.posixPermissions] as? NSNumber, mode.intValue & 0o077 == 0,
              attrs[.type] as? FileAttributeType == .typeDirectory else { throw PairingError.insecureDirectory }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let sortedExcluded = excluded.values.sorted { $0.deviceID.fingerprint < $1.deviceID.fingerprint }
        let snapshot = Snapshot(
            peers: next.values.sorted { $0.deviceID.fingerprint < $1.deviceID.fingerprint },
            excludedPeers: sortedExcluded.isEmpty ? nil : sortedExcluded
        )
        let data = try encoder.encode(snapshot)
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
        if let stamp = FileCache.stamp(forPath: fileURL.path) {
            FileCache.shared.store(path: fileURL.path, stamp: stamp, peers: next, excluded: excluded)
        } else {
            FileCache.shared.invalidate(path: fileURL.path)
        }
    }
}
