#pragma once

#include <cstdint>
#include <map>
#include <optional>
#include <set>
#include <span>
#include <string>
#include <vector>

#include "common/bytes.hpp"
#include "protocol/wire.hpp"

namespace dfw {

constexpr std::size_t kNetworkMembershipMaxBodyBytes = 32 * 1024;
constexpr std::size_t kNetworkMembershipMaxMembers = 64;
constexpr std::size_t kNetworkMemberMaxHintAddresses = 4;
constexpr std::size_t kPeerTrustMaxPeers = 256;

// Matches Swift PairingMessage.validDeviceName: non-empty, <=128 UTF-8 bytes,
// trimmed, no ASCII/C1 control chars, no Unicode BiDi formatting controls.
bool isValidDeviceName(const std::string& name);

// Matches Swift NetworkMeshPlanner.isValidHintIPv4 & sanitizeHintAddresses.
bool isValidHintIPv4(const std::string& address);
std::vector<std::string> sanitizeHintAddresses(const std::vector<std::string>& raw);

// Matches Swift NetworkMeshPlanner.shouldDial: deterministic anti-symmetric
// role election (lexicographically smaller DeviceID fingerprint dials).
bool shouldDialMeshPeer(const DeviceId& local, const DeviceId& peer);

// Matches Swift TrustedPeer.networkPairingContextID:
// SHA-256("DeskFuse/v2/mesh-trust\0" || min(local, peer) || max(local, peer) || introducedBy)
Bytes networkPairingContextId(const DeviceId& local, const DeviceId& peer,
                              const DeviceId& introducedBy);

struct NetworkMemberDescriptor {
    DeviceId deviceId{};
    std::string displayName;
    std::int64_t trustedAtEpochSeconds = 0;
    std::vector<std::string> hintAddresses;

    bool operator==(const NetworkMemberDescriptor&) const = default;
};

struct NetworkMembershipMessage {
    int schema = 1;
    std::vector<NetworkMemberDescriptor> members;

    bool operator==(const NetworkMembershipMessage&) const = default;
};

// Wire-compatible JSON codec for Swift NetworkMembershipMessage (sorted keys,
// deviceID encoded as 32-element unsigned integer JSON array).
Bytes encodeNetworkMembershipMessage(const NetworkMembershipMessage& message);
NetworkMembershipMessage decodeNetworkMembershipMessage(std::span<const std::uint8_t> data);

// Local-only layout state. Scene keys are digests, never network names.
struct PeerLayoutRecord {
    std::string scene;
    bool hasOffset = false;
    double x = 0;
    double y = 0;
    std::uint64_t revision = 1;
    Bytes payload;
};

struct TrustedPeerRecord {
    DeviceId deviceId{};
    Bytes pairingContext;
    std::string displayName;
    std::int64_t trustedAtEpochSeconds = 0;
    std::optional<DeviceId> introducedBy;
    bool revoked = false;

    // Local per-peer connection & feature preferences (not synced on wire).
    std::string host;
    std::uint16_t mainPort = 0;
    bool clipboardEnabled = true;
    bool clipboardSend = true;
    bool clipboardReceive = true;
    bool clipboardFilesEnabled = false;
    bool inputAllowed = false;
    bool peerIncludedInLayout = true;
    PeerLayoutRecord layout;
    std::vector<PeerLayoutRecord> otherLayouts;
    std::vector<DisplayDescriptor> cachedPeerDisplays;

    bool isNetworkIntroduced() const { return introducedBy.has_value(); }
    bool isTrusted() const { return !revoked; }
    std::string name() const {
        return isValidDeviceName(displayName) ? displayName : std::string("Mac");
    }
};

struct ExcludedPeerRecord {
    DeviceId deviceId{};
    std::int64_t excludedAtEpochSeconds = 0;
};

// Matches Swift NetworkMeshPlanner.outboundMessage & trustRecords.
NetworkMembershipMessage buildOutboundNetworkMembership(
    const std::vector<TrustedPeerRecord>& peers,
    const DeviceId& excludingRecipient,
    const std::map<DeviceId, std::vector<std::string>>& hintsByDevice = {});

std::vector<TrustedPeerRecord> planMeshTrustRecords(
    const NetworkMembershipMessage& message,
    const DeviceId& local,
    const DeviceId& sender,
    std::int64_t nowEpochSeconds,
    std::optional<DeviceId> pairingPeer = std::nullopt);

// Multi-peer trust store with introducedBy provenance and excludedPeers
// tombstones (prevents single-peer unpair resurrection; clears tombstones on
// explicit re-pair or when leaving the network completely).
class PeerTrustStore {
  public:
    const std::map<DeviceId, TrustedPeerRecord>& peers() const { return peers_; }
    const std::map<DeviceId, ExcludedPeerRecord>& excludedPeers() const { return excludedPeers_; }

    const TrustedPeerRecord* findTrusted(const DeviceId& peer) const;
    TrustedPeerRecord* findTrustedMutable(const DeviceId& peer);
    std::vector<TrustedPeerRecord> trustedPeersSorted() const;

    // Explicit direct pairing: persists peer and clears any prior tombstone.
    // Returns false if a trust conflict exists (different context or revoked).
    bool trustDirect(const TrustedPeerRecord& record, std::string* error = nullptr);

    // Transitive mesh admission: admits only records with introducedBy set,
    // never overwriting existing trusted/revoked records or excluded tombstones.
    // Returns only newly added records.
    std::vector<TrustedPeerRecord> trustNetworkMembers(
        const std::vector<TrustedPeerRecord>& records);

    // Explicit local unpair of a single peer. Records an exclusion tombstone
    // while other trusted peers remain; clears all tombstones when leaving the
    // network (no remaining trusted peers).
    bool forgetPeer(const DeviceId& peer, std::int64_t nowEpochSeconds);

    // Explicit local leave-network action removing all peers and tombstones.
    void forgetAll();

    // Direct setters for loading persisted state.
    void clear();
    void loadEntry(TrustedPeerRecord record);
    void loadExcluded(ExcludedPeerRecord record);

  private:
    std::map<DeviceId, TrustedPeerRecord> peers_;
    std::map<DeviceId, ExcludedPeerRecord> excludedPeers_;
};

}  // namespace dfw
