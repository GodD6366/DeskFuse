#pragma once

#include <cstdint>
#include <deque>
#include <functional>
#include <map>
#include <optional>
#include <span>
#include <string>
#include <vector>

#include "common/bytes.hpp"

namespace dfw {

constexpr std::uint16_t kLanDiscoveryDefaultPort = 47652;
constexpr std::size_t kLanDiscoveryMaxBytes = 256;

enum class DiscoveryPurpose : std::uint8_t {
    presence = 0,
    pairing = 1,
    main = 2,
};

inline const char* discoveryPurposeName(DiscoveryPurpose p) {
    switch (p) {
        case DiscoveryPurpose::presence: return "presence";
        case DiscoveryPurpose::pairing: return "pairing";
        case DiscoveryPurpose::main: return "main";
    }
    return "presence";
}

enum class LanDiscoveryKind : std::uint8_t {
    query = 1,
    announce = 2,
    pairRequest = 3,
};

struct LanDiscoveryPacket {
    LanDiscoveryKind kind = LanDiscoveryKind::query;
    DeviceId sender{};
    std::uint64_t nonce = 0;
    DiscoveryPurpose purpose = DiscoveryPurpose::presence;
    std::uint16_t tcpPort = 0;
    std::optional<DeviceId> intendedPeer;
    std::string name;
};

// Exact wire-compatible codec for macOS NativeLanBeacon.swift ("DF2DISC1").
Bytes encodeLanDiscovery(const LanDiscoveryPacket& packet);
LanDiscoveryPacket decodeLanDiscovery(std::span<const std::uint8_t> raw);
bool isValidDiscoveryDeviceName(const std::string& name);

struct LanAdvertisement {
    DiscoveryPurpose purpose = DiscoveryPurpose::presence;
    std::uint16_t tcpPort = 0;
    std::optional<DeviceId> intendedPeer;
    std::string name;
};

struct LocalIPv4Interface {
    std::string label;
    std::string address;
    std::string netmask;
    std::string broadcast;
    bool operator==(const LocalIPv4Interface&) const = default;
};

// IPs are in host byte order. Direct bridge links commonly use 169.254/16.
constexpr bool isTailscaleRange(std::uint32_t ip) {
    return (ip & 0xFFC00000u) == 0x64400000u;
}

constexpr bool isExcludedLanIPv4(std::uint32_t ip) {
    const auto first = ip >> 24;
    return first == 0 || first == 127 || first >= 224 || isTailscaleRange(ip) ||
           (ip & 0xFFFE0000u) == 0xC6120000u;
}

bool sameLanInterfaces(const std::vector<LocalIPv4Interface>& a,
                       const std::vector<LocalIPv4Interface>& b);

struct DiscoveredDevice {
    std::string id;
    std::string fingerprint;
    DeviceId deviceId{};
    std::string name;
    DiscoveryPurpose purpose = DiscoveryPurpose::presence;
    std::optional<DeviceId> intendedPeer;
    std::string host;
    std::uint16_t tcpPort = 0;
    std::uint16_t beaconPort = kLanDiscoveryDefaultPort;
    std::uint64_t lastSeenMs = 0;
};

// Combined always-on UDP beacon (responder on port 47652) + active LAN scanner
// + bounded pairRequest wakeup helper. All methods run on the Engine thread.
class LanDiscoveryService {
  public:
    using PairRequestCallback =
        std::function<void(const DeviceId& sender, const std::string& host,
                           std::uint16_t port, std::uint64_t nonce)>;
    using DevicesCallback = std::function<void(const std::vector<DiscoveredDevice>&)>;
    using PeerSeenCallback = std::function<void(const DeviceId& sender, const std::string& host)>;

    LanDiscoveryService() = default;
    ~LanDiscoveryService();
    LanDiscoveryService(const LanDiscoveryService&) = delete;
    LanDiscoveryService& operator=(const LanDiscoveryService&) = delete;

    bool start(const DeviceId& localId,
               PairRequestCallback onPairRequest,
               DevicesCallback onDevices,
               std::uint16_t beaconPort = kLanDiscoveryDefaultPort,
               PeerSeenCallback onPeerSeen = {});
    void stop();

    bool isRunning() const { return running_; }
    bool beaconBound() const { return beaconSock_ != -1; }
    std::uint16_t beaconPort() const { return beaconPort_; }

    void updateAdvertisements(std::vector<LanAdvertisement> ads);
    void sendDirectAnnounce(const LanAdvertisement& ad, const std::string& host,
                            std::uint16_t port);
    void triggerScan(std::uint64_t nowMs);
    void refreshNetwork(std::uint64_t nowMs, bool invalidateCache);
    void probeHost(const std::string& host, std::uint64_t nowMs, bool force = false);
    void findTailscaleHost(const std::string& host, std::uint64_t nowMs);

    // Non-blocking pairRequest wakeup matching NativeLanScanner.requestPairingWindow.
    void startWakeup(const DeviceId& peerId, const std::string& host,
                     std::uint16_t beaconPort, std::uint64_t nowMs);
    void cancelWakeup();
    bool wakeupActive() const { return wakeup_.active; }

    struct WakeupResult {
        enum class Status { pending, ready, timedOut };
        Status status = Status::pending;
        std::string host;
        std::uint16_t pairingPort = 0;
        DeviceId peerId{};
    };

    std::optional<WakeupResult> poll(std::uint64_t nowMs);

    std::vector<DiscoveredDevice> devices() const;
    std::vector<LocalIPv4Interface> localInterfaces(std::string* tailscaleAddress = nullptr) const;

  private:
    struct WakeupState {
        bool active = false;
        DeviceId peerId{};
        std::string host;
        std::uint16_t beaconPort = kLanDiscoveryDefaultPort;
        std::uint64_t startedAtMs = 0;
        std::uint64_t nonce = 0;
        int nextRetryIndex = 0;
    };

    void pollBeaconSocket(std::uint64_t nowMs);
    void pollScannerSocket(std::uint64_t nowMs);
#ifdef _WIN32
    void refreshMdns();
    void sendMdns(bool query);
    void pollMdns(std::uint64_t nowMs);
    std::intptr_t mdnsSock_ = -1;
    std::vector<LocalIPv4Interface> mdnsInterfaces_;
    std::uint64_t lastMdnsReply_ = 0;
#endif
    void sendBroadcastAdvertisements();
    void sendBroadcastAndArpQueries(std::uint64_t nowMs);
    void enqueueSubnetSweep();
    void pumpSubnetSweep();
    void sendUdp(std::intptr_t sock, const Bytes& payload, const std::string& host,
                 std::uint16_t port);
    void ingestAnnounce(const LanDiscoveryPacket& pkt, const std::string& host,
                        std::uint64_t nowMs);
    void pruneExpired(std::uint64_t nowMs);
    void emitDevices();

    bool running_ = false;
    DeviceId localId_{};
    std::uint16_t beaconPort_ = kLanDiscoveryDefaultPort;
    std::intptr_t beaconSock_ = -1;
    std::intptr_t scannerSock_ = -1;
    std::intptr_t wakeupSock_ = -1;

    PairRequestCallback onPairRequest_;
    DevicesCallback onDevices_;
    PeerSeenCallback onPeerSeen_;

    std::vector<LanAdvertisement> ads_;
    std::map<std::string, DiscoveredDevice> entries_;
    std::string tailscaleTarget_;
    std::map<std::string, std::uint64_t> lastDirectProbeMs_;
    std::deque<std::string> sweepQueue_;
    std::uint64_t lastSweepTickMs_ = 0;
    std::uint64_t lastRefreshMs_ = 0;
    int refreshCycle_ = 0;
    std::uint64_t queryNonce_ = 1;
    WakeupState wakeup_;
};

}  // namespace dfw
