#include "protocol/lan_discovery.hpp"
#include "protocol/mdns.hpp"

#include <algorithm>
#include <cstring>
#include <set>

#include "common/crypto.hpp"

#ifdef _WIN32
#include <winsock2.h>
#include <ws2tcpip.h>
#include <iphlpapi.h>
#endif

namespace dfw {
namespace {

constexpr std::string_view kDiscoveryMagic = "DF2DISC1";
constexpr char kTailscaleLookup[] = "tailscale";
constexpr std::uint64_t kEntryTtlMs = 25000;
constexpr std::uint64_t kDirectProbeCooldownMs = 5000;
constexpr std::uint64_t kRefreshIntervalMs = 5000;
constexpr std::uint64_t kWakeupTimeoutMs = 3500;
constexpr std::uint64_t kWakeupRetryOffsetsMs[4] = {0, 450, 1000, 1700};

std::string sanitizeName(const std::string& raw) {
    if (isValidDiscoveryDeviceName(raw)) return raw;
    return "Windows PC";
}

#ifdef _WIN32

std::string wideToUtf8(const wchar_t* wstr) {
    if (!wstr || !*wstr) return {};
    const int len = WideCharToMultiByte(CP_UTF8, 0, wstr, -1, nullptr, 0, nullptr, nullptr);
    if (len <= 1) return {};
    std::string out(static_cast<std::size_t>(len), '\0');
    WideCharToMultiByte(CP_UTF8, 0, wstr, -1, out.data(), len, nullptr, nullptr);
    out.pop_back();
    return out;
}

std::optional<std::uint32_t> parseIPv4HostOrder(const std::string& ip) {
    in_addr addr{};
    if (inet_pton(AF_INET, ip.c_str(), &addr) != 1) return std::nullopt;
    return ntohl(addr.s_addr);
}

std::string formatIPv4HostOrder(std::uint32_t hostOrder) {
    in_addr addr{};
    addr.s_addr = htonl(hostOrder);
    char buf[INET_ADDRSTRLEN]{};
    if (!inet_ntop(AF_INET, &addr, buf, sizeof(buf))) return {};
    return std::string(buf);
}

std::string lowerAdapterName(const std::string& label) {
    std::string lower;
    lower.reserve(label.size());
    for (unsigned char c : label) {
        lower.push_back(static_cast<char>(c >= 'A' && c <= 'Z' ? c + ('a' - 'A') : c));
    }
    return lower;
}

bool isVirtualAdapterName(const std::string& lower) {
    return lower.find("vethernet") != std::string::npos ||
           lower.find("wsl") != std::string::npos ||
           lower.find("vmware") != std::string::npos ||
           lower.find("virtualbox") != std::string::npos ||
           lower.find("hyper-v") != std::string::npos ||
           lower.find("loopback") != std::string::npos ||
           lower.find("wintun") != std::string::npos ||
           lower.find("mihomo") != std::string::npos ||
           lower.find("clash") != std::string::npos ||
           lower.find("sing-box") != std::string::npos ||
           lower.find("meta") != std::string::npos && lower.find("tun") != std::string::npos ||
           lower.find("zerotier") != std::string::npos ||
           lower.find("wireguard") != std::string::npos;
}

std::vector<LocalIPv4Interface> enumerateWin32IPv4Interfaces(std::string* tailscaleAddress = nullptr) {
    std::vector<LocalIPv4Interface> out;
    ULONG bufSize = 16 * 1024;
    std::vector<std::uint8_t> buffer(bufSize);
    auto* adapters = reinterpret_cast<PIP_ADAPTER_ADDRESSES>(buffer.data());
    ULONG rc = GetAdaptersAddresses(AF_INET,
                                    GAA_FLAG_SKIP_ANYCAST | GAA_FLAG_SKIP_MULTICAST |
                                        GAA_FLAG_SKIP_DNS_SERVER,
                                    nullptr, adapters, &bufSize);
    if (rc == ERROR_BUFFER_OVERFLOW) {
        buffer.resize(bufSize);
        adapters = reinterpret_cast<PIP_ADAPTER_ADDRESSES>(buffer.data());
        rc = GetAdaptersAddresses(AF_INET,
                                  GAA_FLAG_SKIP_ANYCAST | GAA_FLAG_SKIP_MULTICAST |
                                      GAA_FLAG_SKIP_DNS_SERVER,
                                  nullptr, adapters, &bufSize);
    }
    if (rc != NO_ERROR) return out;

    for (auto* a = adapters; a != nullptr; a = a->Next) {
        if (a->OperStatus != IfOperStatusUp) continue;
        const std::string friendly = wideToUtf8(a->FriendlyName);
        const auto name = lowerAdapterName(friendly);
        const auto desc = lowerAdapterName(wideToUtf8(a->Description));
        // Keep the tunnel separate from LAN scans, mDNS and mobile sharing.
        const bool tailscale = name.find("tailscale") != std::string::npos || desc.find("tailscale") != std::string::npos;
        if (tailscale && !tailscaleAddress) continue;
        if (!tailscale && (a->IfType == IF_TYPE_SOFTWARE_LOOPBACK || a->IfType == IF_TYPE_TUNNEL ||
            a->IfType == IF_TYPE_PROP_VIRTUAL || isVirtualAdapterName(name) || isVirtualAdapterName(desc))) continue;

        for (auto* u = a->FirstUnicastAddress; u != nullptr; u = u->Next) {
            if (!u->Address.lpSockaddr || u->Address.lpSockaddr->sa_family != AF_INET) continue;
            const auto* sin = reinterpret_cast<const sockaddr_in*>(u->Address.lpSockaddr);
            const std::uint32_t ip = ntohl(sin->sin_addr.s_addr);
            if (tailscale) {
                if (isTailscaleRange(ip)) *tailscaleAddress = formatIPv4HostOrder(ip);
                continue;
            }
            if (isExcludedLanIPv4(ip)) {
                continue;
            }
            const UINT8 prefix = u->OnLinkPrefixLength;
            const std::uint32_t mask =
                (prefix == 0) ? 0u : (prefix >= 32 ? 0xFFFFFFFFu : (~0u << (32 - prefix)));
            const std::uint32_t bcast = (ip & mask) | ~mask;

            LocalIPv4Interface item;
            item.label = friendly.empty() ? "局域网" : friendly;
            item.address = formatIPv4HostOrder(ip);
            item.netmask = formatIPv4HostOrder(mask);
            item.broadcast = (bcast != ip) ? formatIPv4HostOrder(bcast) : std::string();
            if (!item.address.empty()) out.push_back(std::move(item));
        }
    }
    return out;
}

std::vector<std::string> enumerateWin32ArpNeighbors() {
    std::vector<std::string> out;
    ULONG size = 0;
    if (GetIpNetTable(nullptr, &size, FALSE) != ERROR_INSUFFICIENT_BUFFER || size == 0) return out;
    std::vector<std::uint8_t> buf(size + 512);
    auto* table = reinterpret_cast<PMIB_IPNETTABLE>(buf.data());
    ULONG actual = static_cast<ULONG>(buf.size());
    if (GetIpNetTable(table, &actual, FALSE) != NO_ERROR) return out;

    std::set<std::string> seen;
    for (DWORD i = 0; i < table->dwNumEntries; ++i) {
        const auto& row = table->table[i];
        if (row.dwType != MIB_IPNET_TYPE_DYNAMIC && row.dwType != MIB_IPNET_TYPE_STATIC) continue;
        const std::uint32_t ip = ntohl(row.dwAddr);
        if (isExcludedLanIPv4(ip)) continue;
        auto formatted = formatIPv4HostOrder(ip);
        if (!formatted.empty() && seen.insert(formatted).second) out.push_back(std::move(formatted));
    }
    return out;
}

std::intptr_t openUdpSocket(std::uint16_t port, bool reuseAddr) {
    SOCKET s = ::socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP);
    if (s == INVALID_SOCKET) return -1;
    if (reuseAddr) {
        const int yes = 1;
        setsockopt(s, SOL_SOCKET, SO_REUSEADDR, reinterpret_cast<const char*>(&yes), sizeof(yes));
    }
    const int bcast = 1;
    setsockopt(s, SOL_SOCKET, SO_BROADCAST, reinterpret_cast<const char*>(&bcast), sizeof(bcast));
    u_long nonBlocking = 1;
    if (ioctlsocket(s, FIONBIO, &nonBlocking) != 0) {
        closesocket(s);
        return -1;
    }
    sockaddr_in addr{};
    addr.sin_family = AF_INET;
    addr.sin_addr.s_addr = htonl(INADDR_ANY);
    addr.sin_port = htons(port);
    if (::bind(s, reinterpret_cast<const sockaddr*>(&addr), sizeof(addr)) != 0) {
        closesocket(s);
        return -1;
    }
    return static_cast<std::intptr_t>(s);
}

void closeUdpSocket(std::intptr_t& sock) {
    if (sock != -1) {
        closesocket(static_cast<SOCKET>(sock));
        sock = -1;
    }
}

bool recvUdpPacket(std::intptr_t sock, Bytes& data, std::string& host, std::uint16_t& port) {
    if (sock == -1) return false;
    std::uint8_t buf[kLanDiscoveryMaxBytes + 16];
    sockaddr_in from{};
    int fromLen = sizeof(from);
    const int n = ::recvfrom(static_cast<SOCKET>(sock), reinterpret_cast<char*>(buf),
                             static_cast<int>(sizeof(buf)), 0,
                             reinterpret_cast<sockaddr*>(&from), &fromLen);
    if (n <= 0 || from.sin_family != AF_INET) return false;
    char hostBuf[INET_ADDRSTRLEN]{};
    if (!inet_ntop(AF_INET, &from.sin_addr, hostBuf, sizeof(hostBuf))) return false;
    data.assign(buf, buf + n);
    host = hostBuf;
    port = ntohs(from.sin_port);
    return true;
}

std::vector<std::string> subnetScanTargets(const std::string& ip, const std::string& netmask,
                                           const std::set<std::string>& localIps,
                                           std::size_t maxHosts = 512) {
    auto ipOpt = parseIPv4HostOrder(ip);
    auto maskOpt = parseIPv4HostOrder(netmask);
    if (!ipOpt || !maskOpt) return {};
    const std::uint32_t ipVal = *ipOpt;
    const std::uint32_t maskVal = *maskOpt;
    const std::uint32_t hostMask = ~maskVal;
    if (hostMask < 3) return {};
    const std::uint32_t network = ipVal & maskVal;
    const std::uint32_t broadcast = network | hostMask;
    const std::uint64_t totalHosts = static_cast<std::uint64_t>(hostMask) - 1;

    std::uint32_t startIp = network + 1;
    std::uint32_t endIp = broadcast - 1;
    if (totalHosts > maxHosts) {
        const std::uint32_t windowMask = ~static_cast<std::uint32_t>(maxHosts - 1);
        const std::uint32_t windowBase = ipVal & windowMask;
        startIp = std::max(network + 1, windowBase + 1);
        endIp = std::min(broadcast - 1, (windowBase | static_cast<std::uint32_t>(maxHosts - 1)) - 1);
    }
    if (startIp > endIp) return {};

    std::set<std::uint32_t> excluded;
    excluded.insert(ipVal);
    for (const auto& s : localIps) {
        if (auto p = parseIPv4HostOrder(s)) excluded.insert(*p);
    }

    // Emit outward from local IP so nearby DHCP leases answer first (matches NativeLanBeacon.swift).
    std::vector<std::string> results;
    const std::uint32_t maxOffset =
        std::max(ipVal > startIp ? ipVal - startIp : 0u, endIp > ipVal ? endIp - ipVal : 0u);
    for (std::uint32_t offset = 1; offset <= maxOffset && results.size() < maxHosts; ++offset) {
        if (ipVal + offset <= endIp && ipVal + offset >= startIp) {
            const std::uint32_t cand = ipVal + offset;
            if (!excluded.contains(cand)) results.push_back(formatIPv4HostOrder(cand));
        }
        if (ipVal >= startIp + offset) {
            const std::uint32_t cand = ipVal - offset;
            if (cand >= startIp && cand <= endIp && !excluded.contains(cand))
                results.push_back(formatIPv4HostOrder(cand));
        }
    }
    return results;
}

#endif

}  // namespace

bool isValidDiscoveryDeviceName(const std::string& name) {
    if (name.empty() || name.size() > 128) return false;
    if (name.front() == ' ' || name.back() == ' ' || name.front() == '\t' || name.back() == '\t')
        return false;
    for (unsigned char c : name) {
        if (c < 0x20 || c == 0x7F) return false;
    }
    return true;
}

Bytes encodeLanDiscovery(const LanDiscoveryPacket& packet) {
    Bytes out;
    append(out, kDiscoveryMagic);
    switch (packet.kind) {
        case LanDiscoveryKind::query:
            out.push_back(1);
            append(out, packet.sender);
            storeLE64(out, packet.nonce);
            break;
        case LanDiscoveryKind::announce: {
            const std::string safeName = sanitizeName(packet.name);
            if (safeName.size() > 128) throw WireError("lan discovery name too long");
            if (packet.purpose == DiscoveryPurpose::main &&
                (!packet.intendedPeer.has_value() || packet.tcpPort == 0)) {
                throw WireError("lan discovery main requires intendedPeer and tcpPort");
            }
            if (packet.purpose == DiscoveryPurpose::pairing && packet.tcpPort == 0) {
                throw WireError("lan discovery pairing requires tcpPort");
            }
            if (packet.purpose == DiscoveryPurpose::presence && packet.tcpPort != 0) {
                throw WireError("lan discovery presence requires zero tcpPort");
            }
            out.push_back(2);
            append(out, packet.sender);
            out.push_back(static_cast<std::uint8_t>(packet.purpose));
            storeLE16(out, packet.tcpPort);
            if (packet.intendedPeer.has_value()) {
                out.push_back(1);
                append(out, *packet.intendedPeer);
            } else {
                out.push_back(0);
            }
            out.push_back(static_cast<std::uint8_t>(safeName.size()));
            append(out, safeName);
            break;
        }
        case LanDiscoveryKind::pairRequest:
            out.push_back(3);
            append(out, packet.sender);
            storeLE64(out, packet.nonce);
            break;
    }
    if (out.size() > kLanDiscoveryMaxBytes) throw WireError("lan discovery packet too large");
    return out;
}

LanDiscoveryPacket decodeLanDiscovery(std::span<const std::uint8_t> raw) {
    if (raw.size() < 41 || raw.size() > kLanDiscoveryMaxBytes) {
        throw WireError("lan discovery invalid size");
    }
    if (std::memcmp(raw.data(), kDiscoveryMagic.data(), kDiscoveryMagic.size()) != 0) {
        throw WireError("lan discovery magic mismatch");
    }
    LanDiscoveryPacket pkt;
    const std::uint8_t kind = raw[8];
    std::copy_n(raw.begin() + 9, pkt.sender.size(), pkt.sender.begin());
    switch (kind) {
        case 1:
            if (raw.size() != 49) throw WireError("lan discovery query size");
            pkt.kind = LanDiscoveryKind::query;
            pkt.nonce = loadLE64(raw.data() + 41);
            return pkt;
        case 2: {
            if (raw.size() < 46) throw WireError("lan discovery announce size");
            pkt.kind = LanDiscoveryKind::announce;
            if (raw[41] > 2) throw WireError("lan discovery unknown purpose");
            pkt.purpose = static_cast<DiscoveryPurpose>(raw[41]);
            pkt.tcpPort = loadLE16(raw.data() + 42);
            const std::uint8_t hasIntended = raw[44];
            if (hasIntended > 1) throw WireError("lan discovery invalid intended flag");
            std::size_t cursor = 45;
            if (hasIntended == 1) {
                if (raw.size() < cursor + 33) throw WireError("lan discovery truncated intended");
                DeviceId intended{};
                std::copy_n(raw.begin() + static_cast<std::ptrdiff_t>(cursor), intended.size(),
                            intended.begin());
                pkt.intendedPeer = intended;
                cursor += 32;
            }
            if (raw.size() < cursor + 1) throw WireError("lan discovery missing nameLen");
            const std::size_t nameLen = raw[cursor++];
            if (nameLen == 0 || nameLen > 128 || raw.size() != cursor + nameLen) {
                throw WireError("lan discovery invalid nameLen");
            }
            pkt.name.assign(reinterpret_cast<const char*>(raw.data() + cursor), nameLen);
            if (!isValidDiscoveryDeviceName(pkt.name)) throw WireError("lan discovery invalid name");
            if (pkt.purpose == DiscoveryPurpose::main &&
                (!pkt.intendedPeer.has_value() || pkt.tcpPort == 0)) {
                throw WireError("lan discovery invalid main announce");
            }
            if (pkt.purpose == DiscoveryPurpose::pairing && pkt.tcpPort == 0) {
                throw WireError("lan discovery invalid pairing announce");
            }
            if (pkt.purpose == DiscoveryPurpose::presence && pkt.tcpPort != 0) {
                throw WireError("lan discovery invalid presence announce");
            }
            return pkt;
        }
        case 3:
            if (raw.size() != 49) throw WireError("lan discovery pairRequest size");
            pkt.kind = LanDiscoveryKind::pairRequest;
            pkt.nonce = loadLE64(raw.data() + 41);
            return pkt;
        default:
            throw WireError("lan discovery unknown kind");
    }
}

LanDiscoveryService::~LanDiscoveryService() { stop(); }

bool LanDiscoveryService::start(const DeviceId& localId,
                                PairRequestCallback onPairRequest,
                                DevicesCallback onDevices,
                                std::uint16_t beaconPort,
                                PeerSeenCallback onPeerSeen) {
    stop();
    localId_ = localId;
    beaconPort_ = beaconPort;
    onPairRequest_ = std::move(onPairRequest);
    onDevices_ = std::move(onDevices);
    onPeerSeen_ = std::move(onPeerSeen);
#ifdef _WIN32
    beaconSock_ = openUdpSocket(beaconPort_, true);
    scannerSock_ = openUdpSocket(0, false);
    if (beaconSock_ == -1 && scannerSock_ == -1) return false;
    refreshMdns();
#endif
    running_ = true;
    lastRefreshMs_ = 0;
    refreshCycle_ = 0;
    return true;
}

void LanDiscoveryService::stop() {
    running_ = false;
    cancelWakeup();
#ifdef _WIN32
    closeUdpSocket(beaconSock_);
    closeUdpSocket(mdnsSock_);
    mdnsInterfaces_.clear();
    lastMdnsReply_ = 0;
    closeUdpSocket(scannerSock_);
    closeUdpSocket(wakeupSock_);
#endif
    entries_.clear();
    tailscaleTarget_.clear();
    sweepQueue_.clear();
    ads_.clear();
}

void LanDiscoveryService::updateAdvertisements(std::vector<LanAdvertisement> ads) {
    ads_ = std::move(ads);
    if (running_) sendBroadcastAdvertisements();
}

void LanDiscoveryService::sendDirectAnnounce(const LanAdvertisement& ad, const std::string& host,
                                             std::uint16_t port) {
    if (!running_ || beaconSock_ == -1 || host.empty() || port == 0) return;
    try {
        LanDiscoveryPacket pkt;
        pkt.kind = LanDiscoveryKind::announce;
        pkt.sender = localId_;
        pkt.purpose = ad.purpose;
        pkt.tcpPort = ad.tcpPort;
        pkt.intendedPeer = ad.intendedPeer;
        pkt.name = ad.name;
        sendUdp(beaconSock_, encodeLanDiscovery(pkt), host, port);
    } catch (...) {
    }
}

bool sameLanInterfaces(const std::vector<LocalIPv4Interface>& a,
                       const std::vector<LocalIPv4Interface>& b) {
    return std::is_permutation(a.begin(), a.end(), b.begin(), b.end());
}

void LanDiscoveryService::refreshNetwork(std::uint64_t nowMs, bool invalidateCache) {
    if (!running_) return;
    if (invalidateCache) {
        entries_.clear();
        sweepQueue_.clear();
        emitDevices();
    }
    // Wake the peer even when it is the dialer. Never repeat a full subnet sweep here.
    sendBroadcastAdvertisements();
    sendBroadcastAndArpQueries(nowMs);
}

void LanDiscoveryService::triggerScan(std::uint64_t nowMs) {
    if (!running_ || scannerSock_ == -1) return;
    lastRefreshMs_ = nowMs;
    sendBroadcastAndArpQueries(nowMs);
    enqueueSubnetSweep();
}

void LanDiscoveryService::findTailscaleHost(const std::string& host, std::uint64_t nowMs) {
    tailscaleTarget_ = host;
    if (entries_.erase(kTailscaleLookup)) emitDevices();
    if (!host.empty()) probeHost(host, nowMs, true);
}

void LanDiscoveryService::probeHost(const std::string& host, std::uint64_t nowMs, bool force) {
    if (!running_ || scannerSock_ == -1 || host.empty()) return;
    if (!force) {
        if (auto it = lastDirectProbeMs_.find(host);
            it != lastDirectProbeMs_.end() && nowMs >= it->second &&
            nowMs - it->second < kDirectProbeCooldownMs) {
            return;
        }
    }
    lastDirectProbeMs_[host] = nowMs;
    try {
        LanDiscoveryPacket q;
        q.kind = LanDiscoveryKind::query;
        q.sender = localId_;
        q.nonce = ++queryNonce_;
        sendUdp(scannerSock_, encodeLanDiscovery(q), host, beaconPort_);
    } catch (...) {
    }
}

void LanDiscoveryService::startWakeup(const DeviceId& peerId, const std::string& host,
                                      std::uint16_t beaconPort, std::uint64_t nowMs) {
    cancelWakeup();
#ifdef _WIN32
    wakeupSock_ = openUdpSocket(0, false);
#endif
    wakeup_.active = true;
    wakeup_.peerId = peerId;
    wakeup_.host = host;
    wakeup_.beaconPort = beaconPort > 0 ? beaconPort : kLanDiscoveryDefaultPort;
    wakeup_.startedAtMs = nowMs;
    wakeup_.nonce = ++queryNonce_;
    wakeup_.nextRetryIndex = 0;
}

void LanDiscoveryService::cancelWakeup() {
    wakeup_.active = false;
#ifdef _WIN32
    closeUdpSocket(wakeupSock_);
#endif
}

std::optional<LanDiscoveryService::WakeupResult> LanDiscoveryService::poll(std::uint64_t nowMs) {
    if (!running_) return std::nullopt;
    pollBeaconSocket(nowMs);
    pollScannerSocket(nowMs);
#ifdef _WIN32
    pollMdns(nowMs);
#endif

    // Handle active pairRequest wakeup
    std::optional<WakeupResult> wakeupOutcome;
    if (wakeup_.active) {
        const std::uint64_t elapsed = nowMs >= wakeup_.startedAtMs ? nowMs - wakeup_.startedAtMs : 0;
        if (wakeup_.nextRetryIndex < 4 && elapsed >= kWakeupRetryOffsetsMs[wakeup_.nextRetryIndex]) {
            try {
                LanDiscoveryPacket req;
                req.kind = LanDiscoveryKind::pairRequest;
                req.sender = localId_;
                req.nonce = wakeup_.nonce;
                const auto sock = wakeupSock_ != -1 ? wakeupSock_ : scannerSock_;
                sendUdp(sock, encodeLanDiscovery(req), wakeup_.host, wakeup_.beaconPort);
            } catch (...) {
            }
            ++wakeup_.nextRetryIndex;
        }
#ifdef _WIN32
        Bytes raw;
        std::string fromHost;
        std::uint16_t fromPort = 0;
        while (wakeupSock_ != -1 && recvUdpPacket(wakeupSock_, raw, fromHost, fromPort)) {
            try {
                auto pkt = decodeLanDiscovery(raw);
                if (pkt.kind == LanDiscoveryKind::announce &&
                    pkt.sender == wakeup_.peerId &&
                    pkt.purpose == DiscoveryPurpose::pairing &&
                    pkt.tcpPort > 0 &&
                    fromHost == wakeup_.host) {
                    ingestAnnounce(pkt, fromHost, nowMs);
                    WakeupResult res;
                    res.status = WakeupResult::Status::ready;
                    res.host = fromHost;
                    res.pairingPort = pkt.tcpPort;
                    res.peerId = pkt.sender;
                    cancelWakeup();
                    wakeupOutcome = res;
                    break;
                }
            } catch (...) {
            }
        }
#endif
        if (wakeup_.active && elapsed >= kWakeupTimeoutMs) {
            WakeupResult res;
            res.status = WakeupResult::Status::timedOut;
            res.host = wakeup_.host;
            res.peerId = wakeup_.peerId;
            cancelWakeup();
            wakeupOutcome = res;
        }
    }

    // Periodic refresh & paced unicast sweep
    if (lastRefreshMs_ == 0 || (nowMs >= lastRefreshMs_ && nowMs - lastRefreshMs_ >= kRefreshIntervalMs)) {
        lastRefreshMs_ = nowMs;
        ++refreshCycle_;
        pruneExpired(nowMs);
        sendBroadcastAndArpQueries(nowMs);
        if (refreshCycle_ == 1 || refreshCycle_ % 2 == 0) {
            enqueueSubnetSweep();
        }
    }
    if (!sweepQueue_.empty() && nowMs >= lastSweepTickMs_ + 10) {
        lastSweepTickMs_ = nowMs;
        pumpSubnetSweep();
    }

    return wakeupOutcome;
}

std::vector<DiscoveredDevice> LanDiscoveryService::devices() const {
    // Prefer pairing over presence on LAN. The user-selected tunnel has its own result.
    std::set<std::string> pairingFps;
    for (const auto& [key, d] : entries_) {
        if (key != kTailscaleLookup && d.purpose == DiscoveryPurpose::pairing) pairingFps.insert(d.fingerprint);
    }
    std::vector<DiscoveredDevice> out;
    for (const auto& [key, d] : entries_) {
        if (key != kTailscaleLookup && d.purpose == DiscoveryPurpose::presence && pairingFps.contains(d.fingerprint)) continue;
        out.push_back(d);
    }
    std::sort(out.begin(), out.end(), [](const DiscoveredDevice& a, const DiscoveredDevice& b) {
        if (a.name != b.name) return a.name < b.name;
        return a.id < b.id;
    });
    return out;
}

std::vector<LocalIPv4Interface> LanDiscoveryService::localInterfaces(std::string* tailscaleAddress) const {
    if (tailscaleAddress) tailscaleAddress->clear();
#ifdef _WIN32
    return enumerateWin32IPv4Interfaces(tailscaleAddress);
#else
    return {};
#endif
}

void LanDiscoveryService::pollBeaconSocket(std::uint64_t nowMs) {
#ifdef _WIN32
    if (beaconSock_ == -1) return;
    Bytes raw;
    std::string host;
    std::uint16_t port = 0;
    int budget = 64;
    while (budget-- > 0 && recvUdpPacket(beaconSock_, raw, host, port)) {
        LanDiscoveryPacket pkt;
        try {
            pkt = decodeLanDiscovery(raw);
        } catch (...) {
            continue;
        }
        if (pkt.sender == localId_) continue;

        const bool tunnel = isTailscaleRange(parseIPv4HostOrder(host).value_or(0));
        if (pkt.kind == LanDiscoveryKind::query) {
            if (!tunnel) probeHost(host, nowMs);
            if (onPeerSeen_) onPeerSeen_(pkt.sender, host);
            bool hasPairing = false;
            for (const auto& ad : ads_) {
                if (ad.purpose == DiscoveryPurpose::pairing) hasPairing = true;
            }
            for (const auto& ad : ads_) {
                if (ad.purpose == DiscoveryPurpose::presence && hasPairing) continue;
                if (ad.purpose == DiscoveryPurpose::main &&
                    (!ad.intendedPeer.has_value() || *ad.intendedPeer != pkt.sender)) {
                    continue;
                }
                sendDirectAnnounce(ad, host, port);
            }
        } else if (pkt.kind == LanDiscoveryKind::pairRequest) {
            if (!tunnel) probeHost(host, nowMs);
            if (onPeerSeen_) onPeerSeen_(pkt.sender, host);
            if (onPairRequest_) onPairRequest_(pkt.sender, host, port, pkt.nonce);
        } else if (pkt.kind == LanDiscoveryKind::announce) {
            // Also ingest unsolicited broadcast announces received on 47652!
            ingestAnnounce(pkt, host, nowMs);
            if (onPeerSeen_) onPeerSeen_(pkt.sender, host);
        }
    }
#else
    (void)nowMs;
#endif
}

void LanDiscoveryService::pollScannerSocket(std::uint64_t nowMs) {
#ifdef _WIN32
    if (scannerSock_ == -1) return;
    Bytes raw;
    std::string host;
    std::uint16_t port = 0;
    int budget = 64;
    while (budget-- > 0 && recvUdpPacket(scannerSock_, raw, host, port)) {
        LanDiscoveryPacket pkt;
        try {
            pkt = decodeLanDiscovery(raw);
        } catch (...) {
            continue;
        }
        if (pkt.sender == localId_) continue;
        if (pkt.kind == LanDiscoveryKind::announce) {
            ingestAnnounce(pkt, host, nowMs);
            if (onPeerSeen_) onPeerSeen_(pkt.sender, host);
        }
    }
#else
    (void)nowMs;
#endif
}

void LanDiscoveryService::sendBroadcastAdvertisements() {
#ifdef _WIN32
    sendMdns(false);
    if (beaconSock_ == -1) return;
    bool hasPairing = false;
    for (const auto& ad : ads_) {
        if (ad.purpose == DiscoveryPurpose::pairing) hasPairing = true;
    }
    const auto ifaces = enumerateWin32IPv4Interfaces();
    for (const auto& ad : ads_) {
        if (ad.purpose == DiscoveryPurpose::main) continue;
        if (ad.purpose == DiscoveryPurpose::presence && hasPairing) continue;
        Bytes payload;
        try {
            LanDiscoveryPacket pkt;
            pkt.kind = LanDiscoveryKind::announce;
            pkt.sender = localId_;
            pkt.purpose = ad.purpose;
            pkt.tcpPort = ad.tcpPort;
            pkt.name = ad.name;
            payload = encodeLanDiscovery(pkt);
        } catch (...) {
            continue;
        }
        for (const auto& iface : ifaces) {
            if (!iface.broadcast.empty()) {
                sendUdp(beaconSock_, payload, iface.broadcast, beaconPort_);
            }
        }
    }
#endif
}

void LanDiscoveryService::sendBroadcastAndArpQueries(std::uint64_t nowMs) {
    (void)nowMs;
#ifdef _WIN32
    refreshMdns();
    sendMdns(true);
    if (scannerSock_ == -1) return;
    Bytes payload;
    try {
        LanDiscoveryPacket q;
        q.kind = LanDiscoveryKind::query;
        q.sender = localId_;
        q.nonce = ++queryNonce_;
        payload = encodeLanDiscovery(q);
    } catch (...) {
        return;
    }
    const auto ifaces = enumerateWin32IPv4Interfaces();
    std::set<std::string> localIps;
    for (const auto& iface : ifaces) {
        localIps.insert(iface.address);
        if (!iface.broadcast.empty()) {
            sendUdp(scannerSock_, payload, iface.broadcast, beaconPort_);
        }
    }
    sendUdp(scannerSock_, payload, "255.255.255.255", beaconPort_);
    for (const auto& neighbor : enumerateWin32ArpNeighbors()) {
        if (!localIps.contains(neighbor)) {
            sendUdp(scannerSock_, payload, neighbor, beaconPort_);
        }
    }
#endif
}

void LanDiscoveryService::enqueueSubnetSweep() {
#ifdef _WIN32
    if (scannerSock_ == -1) return;
    sweepQueue_.clear();
    const auto ifaces = enumerateWin32IPv4Interfaces();
    std::set<std::string> localIps;
    for (const auto& iface : ifaces) localIps.insert(iface.address);
    std::set<std::string> seenSubnets;
    for (const auto& iface : ifaces) {
        auto ipVal = parseIPv4HostOrder(iface.address);
        auto maskVal = parseIPv4HostOrder(iface.netmask);
        if (!ipVal || !maskVal || (*ipVal >> 16) == 0xA9FEu) continue;
        const std::string key = std::to_string(*ipVal & *maskVal) + "/" + std::to_string(*maskVal);
        if (!seenSubnets.insert(key).second) continue;
        auto targets = subnetScanTargets(iface.address, iface.netmask, localIps, 512);
        for (auto& host : targets) sweepQueue_.push_back(std::move(host));
    }
#endif
}

void LanDiscoveryService::pumpSubnetSweep() {
#ifdef _WIN32
    if (scannerSock_ == -1 || sweepQueue_.empty()) return;
    Bytes payload;
    try {
        LanDiscoveryPacket q;
        q.kind = LanDiscoveryKind::query;
        q.sender = localId_;
        q.nonce = ++queryNonce_;
        payload = encodeLanDiscovery(q);
    } catch (...) {
        sweepQueue_.clear();
        return;
    }
    int count = 0;
    while (!sweepQueue_.empty() && count < 48) {
        sendUdp(scannerSock_, payload, sweepQueue_.front(), beaconPort_);
        sweepQueue_.pop_front();
        ++count;
    }
#endif
}

void LanDiscoveryService::sendUdp(std::intptr_t sock, const Bytes& payload,
                                  const std::string& host, std::uint16_t port) {
#ifdef _WIN32
    if (sock == -1 || payload.empty() || host.empty() || port == 0) return;
    sockaddr_in addr{};
    addr.sin_family = AF_INET;
    addr.sin_port = htons(port);
    if (inet_pton(AF_INET, host.c_str(), &addr.sin_addr) != 1) return;
    ::sendto(static_cast<SOCKET>(sock), reinterpret_cast<const char*>(payload.data()),
             static_cast<int>(payload.size()), 0, reinterpret_cast<const sockaddr*>(&addr),
             sizeof(addr));
#else
    (void)sock;
    (void)payload;
    (void)host;
    (void)port;
#endif
}

#ifdef _WIN32
void LanDiscoveryService::refreshMdns() {
    auto interfaces = enumerateWin32IPv4Interfaces();
    if (mdnsSock_ != -1 && sameLanInterfaces(mdnsInterfaces_, interfaces)) return;
    closeUdpSocket(mdnsSock_);
    mdnsInterfaces_.clear();
    mdnsSock_ = openUdpSocket(mdns::port, true);
    if (mdnsSock_ == -1) return; // UDP beacon discovery remains independent.
    const SOCKET sock = static_cast<SOCKET>(mdnsSock_);
    const DWORD ttl = 255;
    setsockopt(sock, IPPROTO_IP, IP_MULTICAST_TTL, reinterpret_cast<const char*>(&ttl), sizeof(ttl));
    for (const auto& iface : interfaces) {
        ip_mreq membership{};
        inet_pton(AF_INET, mdns::group, &membership.imr_multiaddr);
        if (inet_pton(AF_INET, iface.address.c_str(), &membership.imr_interface) == 1 &&
            setsockopt(sock, IPPROTO_IP, IP_ADD_MEMBERSHIP,
                       reinterpret_cast<const char*>(&membership), sizeof(membership)) == 0)
            mdnsInterfaces_.push_back(iface);
    }
}

void LanDiscoveryService::sendMdns(bool query) {
    if (mdnsSock_ == -1) return;
    for (const auto& iface : mdnsInterfaces_) {
        in_addr local{};
        if (inet_pton(AF_INET, iface.address.c_str(), &local) != 1 ||
            setsockopt(static_cast<SOCKET>(mdnsSock_), IPPROTO_IP, IP_MULTICAST_IF,
                       reinterpret_cast<const char*>(&local), sizeof(local)) != 0) continue;
        if (query) {
            sendUdp(mdnsSock_, mdns::query(), mdns::group, mdns::port);
            continue;
        }
        for (const auto& ad : ads_) {
            if (!isValidDiscoveryDeviceName(ad.name)) continue;
            sendUdp(mdnsSock_, mdns::announce(localId_, ad, ntohl(local.s_addr), beaconPort_),
                    mdns::group, mdns::port);
        }
    }
}

void LanDiscoveryService::pollMdns(std::uint64_t nowMs) {
    if (mdnsSock_ == -1) return;
    std::uint8_t buffer[9000];
    for (int count = 0; count < 8; ++count) {
        sockaddr_in src{};
        int size = sizeof(src);
        const int n = ::recvfrom(static_cast<SOCKET>(mdnsSock_), reinterpret_cast<char*>(buffer),
            sizeof(buffer), 0, reinterpret_cast<sockaddr*>(&src), &size);
        if (n <= 0) break;
        const auto ip = ntohl(src.sin_addr.s_addr);
        if (ntohs(src.sin_port) != mdns::port || isExcludedLanIPv4(ip)) continue;
        const auto host = formatIPv4HostOrder(ip);
        if (std::none_of(mdnsInterfaces_.begin(), mdnsInterfaces_.end(), [&](const auto& iface) {
            auto addr = parseIPv4HostOrder(iface.address), mask = parseIPv4HostOrder(iface.netmask);
            return addr && mask && *mask && ip != *addr && (ip & *mask) == (*addr & *mask);
        })) continue;
        try {
            auto reply = mdns::parse({buffer, static_cast<std::size_t>(n)});
            if (reply.requested && nowMs >= lastMdnsReply_ + 1000) {
                lastMdnsReply_ = nowMs;
                sendMdns(false);
            }
            for (const auto& p : reply.devices) {
                if (p.sender == localId_ || p.sender == DeviceId{} ||
                    MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, p.name.c_str(), -1, nullptr, 0) <= 0) continue;
                const auto key = deviceIdFingerprint(p.sender) + "|" + discoveryPurposeName(p.purpose);
                if (entries_.size() < 256 || entries_.contains(key)) ingestAnnounce(p, host, nowMs);
            }
        } catch (const WireError&) { /* Ignore malformed multicast packets. */ }
    }
}
#endif

void LanDiscoveryService::ingestAnnounce(const LanDiscoveryPacket& pkt, const std::string& host,
                                         std::uint64_t nowMs) {
    if (pkt.purpose == DiscoveryPurpose::main &&
        (!pkt.intendedPeer.has_value() || *pkt.intendedPeer != localId_)) {
        return;
    }
    const std::string fp = deviceIdFingerprint(pkt.sender);
    std::string key = fp + "|" + discoveryPurposeName(pkt.purpose);
#ifdef _WIN32
    // Keep an explicit lookup distinct from LAN advertisements for the same peer.
    if (isTailscaleRange(parseIPv4HostOrder(host).value_or(0))) {
        if (pkt.purpose != DiscoveryPurpose::main) {
            if (host != tailscaleTarget_) return;
            key = kTailscaleLookup;
        } else {
            key += "|tailscale";
        }
    }
#endif
    // Clear superseded presence/pairing state when transitioning (exact NativeLanScanner rule).
    if (key != kTailscaleLookup && pkt.purpose == DiscoveryPurpose::pairing) {
        entries_.erase(fp + "|presence");
    } else if (key != kTailscaleLookup && pkt.purpose == DiscoveryPurpose::presence) {
        entries_.erase(fp + "|pairing");
    }
    DiscoveredDevice dev;
    dev.id = "lan|" + fp + "|" + discoveryPurposeName(pkt.purpose) + "|" + host;
    dev.fingerprint = fp;
    dev.deviceId = pkt.sender;
    dev.name = pkt.name;
    dev.purpose = pkt.purpose;
    dev.intendedPeer = pkt.intendedPeer;
    dev.host = host;
    dev.tcpPort = pkt.tcpPort;
    dev.beaconPort = beaconPort_;
    dev.lastSeenMs = nowMs;

    const auto it = entries_.find(key);
    const bool changed = it == entries_.end() || it->second.deviceId != dev.deviceId || it->second.name != dev.name ||
                         it->second.host != dev.host || it->second.tcpPort != dev.tcpPort ||
                         it->second.purpose != dev.purpose;
    entries_[key] = std::move(dev);
    // A listener can reappear at exactly the same address before the cache expires.
    // The engine rate-limits dials per trusted peer.
    if (changed || pkt.purpose == DiscoveryPurpose::main) emitDevices();
}

void LanDiscoveryService::pruneExpired(std::uint64_t nowMs) {
    bool removed = false;
    for (auto it = entries_.begin(); it != entries_.end();) {
        if (nowMs >= it->second.lastSeenMs && nowMs - it->second.lastSeenMs >= kEntryTtlMs) {
            it = entries_.erase(it);
            removed = true;
        } else {
            ++it;
        }
    }
    if (removed) emitDevices();
}

void LanDiscoveryService::emitDevices() {
    if (onDevices_) onDevices_(devices());
}

}  // namespace dfw
