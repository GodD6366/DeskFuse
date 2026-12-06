import Foundation

public enum PeerTrustAdministration {
    @concurrent public static func list(directory: URL) async throws -> [TrustedPeer] {
        try PeerTrustStore(directory: directory).peers.values.filter { $0.status == .trusted }.sorted { $0.deviceID.fingerprint < $1.deviceID.fingerprint }
    }
    /// Explicit LOCAL operation. Owner must close all live peer connections
    /// before calling; the same writer lease excludes active pairing commits.
    @concurrent public static func forgetLocally(_ peer: DeviceID, directory: URL) async throws -> [TrustedPeer] {
        let lease = try PairingDirectoryLease(directory: directory)
        defer { lease.release() }
        var store = try PeerTrustStore(directory: directory)
        try store.forget(peer)
        return store.peers.values.filter { $0.status == .trusted }.sorted { $0.deviceID.fingerprint < $1.deviceID.fingerprint }
    }

    /// Admits peers introduced by an already-trusted network member under the
    /// same directory writer lease used by active pairing sessions.
    @concurrent public static func admitNetworkMembers(
        _ records: [TrustedPeer],
        directory: URL
    ) async throws -> (all: [TrustedPeer], added: [TrustedPeer]) {
        let lease = try PairingDirectoryLease(directory: directory)
        defer { lease.release() }
        var store = try PeerTrustStore(directory: directory)
        let added = try store.trustNetworkMembers(records)
        let all = store.peers.values
            .filter { $0.status == .trusted }
            .sorted { $0.deviceID.fingerprint < $1.deviceID.fingerprint }
        return (all, added)
    }

    /// Explicit LOCAL operation to leave the current network completely.
    @concurrent public static func forgetAllLocally(directory: URL) async throws {
        let lease = try PairingDirectoryLease(directory: directory)
        defer { lease.release() }
        var store = try PeerTrustStore(directory: directory)
        try store.forgetAll()
    }
}
