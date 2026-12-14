#include "protocol/network_membership.hpp"

#include <algorithm>
#include <cstring>

#include "common/crypto.hpp"
#include "common/json.hpp"

namespace dfw {
namespace {

bool decodeUtf8Codepoint(const std::string& s, std::size_t& idx, std::uint32_t& cp) {
    if (idx >= s.size()) return false;
    const unsigned char b0 = static_cast<unsigned char>(s[idx]);
    if (b0 < 0x80) {
        cp = b0;
        idx += 1;
        return true;
    }
    if ((b0 & 0xE0) == 0xC0) {
        if (idx + 1 >= s.size()) return false;
        const unsigned char b1 = static_cast<unsigned char>(s[idx + 1]);
        if ((b1 & 0xC0) != 0x80) return false;
        cp = ((b0 & 0x1Fu) << 6) | (b1 & 0x3Fu);
        if (cp < 0x80) return false;
        idx += 2;
        return true;
    }
    if ((b0 & 0xF0) == 0xE0) {
        if (idx + 2 >= s.size()) return false;
        const unsigned char b1 = static_cast<unsigned char>(s[idx + 1]);
        const unsigned char b2 = static_cast<unsigned char>(s[idx + 2]);
        if ((b1 & 0xC0) != 0x80 || (b2 & 0xC0) != 0x80) return false;
        cp = ((b0 & 0x0Fu) << 12) | ((b1 & 0x3Fu) << 6) | (b2 & 0x3Fu);
        if (cp < 0x800 || (cp >= 0xD800 && cp <= 0xDFFF)) return false;
        idx += 3;
        return true;
    }
    if ((b0 & 0xF8) == 0xF0) {
        if (idx + 3 >= s.size()) return false;
        const unsigned char b1 = static_cast<unsigned char>(s[idx + 1]);
        const unsigned char b2 = static_cast<unsigned char>(s[idx + 2]);
        const unsigned char b3 = static_cast<unsigned char>(s[idx + 3]);
        if ((b1 & 0xC0) != 0x80 || (b2 & 0xC0) != 0x80 || (b3 & 0xC0) != 0x80) return false;
        cp = ((b0 & 0x07u) << 18) | ((b1 & 0x3Fu) << 12) | ((b2 & 0x3Fu) << 6) | (b3 & 0x3Fu);
        if (cp < 0x10000 || cp > 0x10FFFF) return false;
        idx += 4;
        return true;
    }
    return false;
}

bool isWhitespaceCodepoint(std::uint32_t cp) {
    return cp == 0x09 || cp == 0x0A || cp == 0x0B || cp == 0x0C || cp == 0x0D ||
           cp == 0x20 || cp == 0x85 || cp == 0xA0 || cp == 0x1680 ||
           (cp >= 0x2000 && cp <= 0x200A) || cp == 0x2028 || cp == 0x2029 ||
           cp == 0x202F || cp == 0x205F || cp == 0x3000;
}

bool isDisallowedControlCodepoint(std::uint32_t cp) {
    if (cp <= 0x1F || (cp >= 0x7F && cp <= 0x9F)) return true;
    if ((cp >= 0x202A && cp <= 0x202E) || (cp >= 0x2066 && cp <= 0x2069)) return true;
    return false;
}

std::string trimAsciiWhitespace(const std::string& raw) {
    std::size_t start = 0;
    while (start < raw.size() &&
           (raw[start] == ' ' || raw[start] == '\t' || raw[start] == '\r' || raw[start] == '\n')) {
        ++start;
    }
    std::size_t end = raw.size();
    while (end > start &&
           (raw[end - 1] == ' ' || raw[end - 1] == '\t' || raw[end - 1] == '\r' ||
            raw[end - 1] == '\n')) {
        --end;
    }
    return raw.substr(start, end - start);
}

void validateNetworkMembership(const NetworkMembershipMessage& message) {
    if (message.schema != 1 || message.members.size() > kNetworkMembershipMaxMembers) {
        throw WireError("network membership invalid schema or member count");
    }
    std::set<DeviceId> seenDevices;
    for (const auto& member : message.members) {
        if (!seenDevices.insert(member.deviceId).second) {
            throw WireError("network membership duplicate deviceID");
        }
        if (!isValidDeviceName(member.displayName)) {
            throw WireError("network membership invalid displayName");
        }
        if (member.hintAddresses.size() > kNetworkMemberMaxHintAddresses) {
            throw WireError("network membership too many hintAddresses");
        }
        std::set<std::string> seenHints;
        for (const auto& addr : member.hintAddresses) {
            if (!seenHints.insert(addr).second || !isValidHintIPv4(addr)) {
                throw WireError("network membership invalid hintAddress");
            }
        }
    }
}

}  // namespace

bool isValidDeviceName(const std::string& name) {
    if (name.empty() || name.size() > 128) return false;
    std::size_t idx = 0;
    bool first = true;
    std::uint32_t lastCp = 0;
    while (idx < name.size()) {
        std::uint32_t cp = 0;
        if (!decodeUtf8Codepoint(name, idx, cp)) return false;
        if (isDisallowedControlCodepoint(cp)) return false;
        if (first && isWhitespaceCodepoint(cp)) return false;
        first = false;
        lastCp = cp;
    }
    if (first || isWhitespaceCodepoint(lastCp)) return false;
    return true;
}

bool isValidHintIPv4(const std::string& address) {
    if (address.empty() || address.size() > 15 || address.find(':') != std::string::npos ||
        address == "0.0.0.0") {
        return false;
    }
    if (address.starts_with("127.") && address != "127.0.0.1") {
        return false;
    }
    int octets = 0;
    std::size_t i = 0;
    while (i < address.size()) {
        if (octets == 4) return false;
        const std::size_t start = i;
        int value = 0;
        while (i < address.size() && address[i] != '.') {
            if (address[i] < '0' || address[i] > '9') return false;
            value = value * 10 + (address[i] - '0');
            if (value > 255) return false;
            ++i;
        }
        const std::size_t digits = i - start;
        if (digits == 0 || digits > 3) return false;
        if (digits > 1 && address[start] == '0') return false;
        ++octets;
        if (i < address.size()) {
            if (address[i] != '.') return false;
            ++i;
            if (i == address.size()) return false;  // trailing dot
        }
    }
    return octets == 4;
}

std::vector<std::string> sanitizeHintAddresses(const std::vector<std::string>& raw) {
    std::vector<std::string> nonLoopback;
    bool hasLoopback = false;
    std::set<std::string> seen;
    for (const auto& item : raw) {
        const std::string trimmed = trimAsciiWhitespace(item);
        if (!isValidHintIPv4(trimmed) || !seen.insert(trimmed).second) continue;
        if (trimmed == "127.0.0.1") {
            hasLoopback = true;
        } else if (nonLoopback.size() < kNetworkMemberMaxHintAddresses) {
            nonLoopback.push_back(trimmed);
        }
    }
    if (!nonLoopback.empty()) return nonLoopback;
    if (hasLoopback) return {"127.0.0.1"};
    return {};
}

bool shouldDialMeshPeer(const DeviceId& local, const DeviceId& peer) {
    if (local == peer) return false;
    return deviceIdFingerprint(local) < deviceIdFingerprint(peer);
}

Bytes networkPairingContextId(const DeviceId& local, const DeviceId& peer,
                              const DeviceId& introducedBy) {
    const bool localFirst = deviceIdFingerprint(local) < deviceIdFingerprint(peer);
    const DeviceId& first = localFirst ? local : peer;
    const DeviceId& second = localFirst ? peer : local;
    static constexpr char kDomain[] = "DeskFuse/v2/mesh-trust";
    Bytes data;
    data.reserve(sizeof(kDomain) + 32 * 3);
    data.insert(data.end(), reinterpret_cast<const std::uint8_t*>(kDomain),
                reinterpret_cast<const std::uint8_t*>(kDomain) + sizeof(kDomain));  // includes '\0'
    append(data, first);
    append(data, second);
    append(data, introducedBy);
    return sha256(data);
}

Bytes encodeNetworkMembershipMessage(const NetworkMembershipMessage& message) {
    validateNetworkMembership(message);
    Json::Array membersArr;
    membersArr.reserve(message.members.size());
    for (const auto& member : message.members) {
        Json::Array idArr;
        idArr.reserve(32);
        for (std::uint8_t b : member.deviceId) {
            idArr.emplace_back(static_cast<std::int64_t>(b));
        }
        Json::Array hintsArr;
        hintsArr.reserve(member.hintAddresses.size());
        for (const auto& h : member.hintAddresses) {
            hintsArr.emplace_back(h);
        }
        Json::Object obj;
        obj["deviceID"] = Json(std::move(idArr));
        obj["displayName"] = Json(member.displayName);
        obj["hintAddresses"] = Json(std::move(hintsArr));
        obj["trustedAtEpochSeconds"] = Json(member.trustedAtEpochSeconds);
        membersArr.emplace_back(std::move(obj));
    }
    Json::Object root;
    root["members"] = Json(std::move(membersArr));
    root["schema"] = Json(static_cast<std::int64_t>(message.schema));
    const std::string dumped = Json(std::move(root)).dump();
    if (dumped.size() > kNetworkMembershipMaxBodyBytes) {
        throw WireError("network membership message too large");
    }
    return Bytes(dumped.begin(), dumped.end());
}

NetworkMembershipMessage decodeNetworkMembershipMessage(std::span<const std::uint8_t> data) {
    if (data.empty() || data.size() > kNetworkMembershipMaxBodyBytes) {
        throw WireError("network membership body size invalid");
    }
    const std::string text(reinterpret_cast<const char*>(data.data()), data.size());
    auto root = Json::parse(text);
    if (!root || !root->isObject()) {
        throw WireError("network membership invalid json");
    }
    const auto* schemaVal = root->find("schema");
    const auto* membersVal = root->find("members");
    if (!schemaVal || !schemaVal->isInteger() || !membersVal || !membersVal->isArray()) {
        throw WireError("network membership missing required fields");
    }
    NetworkMembershipMessage out;
    out.schema = static_cast<int>(schemaVal->asInt());
    const auto& arr = membersVal->asArray();
    if (arr.size() > kNetworkMembershipMaxMembers) {
        throw WireError("network membership exceeds member limit");
    }
    out.members.reserve(arr.size());
    for (const auto& item : arr) {
        if (!item.isObject()) throw WireError("network membership member not object");
        const auto* idVal = item.find("deviceID");
        const auto* nameVal = item.find("displayName");
        const auto* trustedAtVal = item.find("trustedAtEpochSeconds");
        const auto* hintsVal = item.find("hintAddresses");
        if (!idVal || !idVal->isArray() || idVal->asArray().size() != 32 ||
            !nameVal || !nameVal->isString() ||
            !trustedAtVal || !trustedAtVal->isInteger() ||
            !hintsVal || !hintsVal->isArray()) {
            throw WireError("network membership member fields invalid");
        }
        NetworkMemberDescriptor desc;
        for (std::size_t i = 0; i < 32; ++i) {
            const auto& elem = idVal->asArray()[i];
            if (!elem.isInteger() || elem.asInt() < 0 || elem.asInt() > 255) {
                throw WireError("network membership invalid deviceID byte");
            }
            desc.deviceId[i] = static_cast<std::uint8_t>(elem.asInt());
        }
        desc.displayName = nameVal->asString();
        desc.trustedAtEpochSeconds = trustedAtVal->asInt();
        const auto& hintsArr = hintsVal->asArray();
        if (hintsArr.size() > kNetworkMemberMaxHintAddresses) {
            throw WireError("network membership too many hintAddresses");
        }
        desc.hintAddresses.reserve(hintsArr.size());
        for (const auto& h : hintsArr) {
            if (!h.isString()) throw WireError("network membership hintAddress not string");
            desc.hintAddresses.push_back(h.asString());
        }
        out.members.push_back(std::move(desc));
    }
    validateNetworkMembership(out);
    return out;
}

NetworkMembershipMessage buildOutboundNetworkMembership(
    const std::vector<TrustedPeerRecord>& peers,
    const DeviceId& excludingRecipient,
    const std::map<DeviceId, std::vector<std::string>>& hintsByDevice) {
    std::vector<const TrustedPeerRecord*> eligible;
    eligible.reserve(peers.size());
    for (const auto& peer : peers) {
        if (!peer.isTrusted() || peer.deviceId == excludingRecipient) continue;
        eligible.push_back(&peer);
    }
    std::sort(eligible.begin(), eligible.end(),
              [](const TrustedPeerRecord* a, const TrustedPeerRecord* b) {
                  return deviceIdFingerprint(a->deviceId) < deviceIdFingerprint(b->deviceId);
              });
    if (eligible.size() > kNetworkMembershipMaxMembers) {
        eligible.resize(kNetworkMembershipMaxMembers);
    }
    NetworkMembershipMessage msg;
    msg.schema = 1;
    msg.members.reserve(eligible.size());
    for (const auto* peer : eligible) {
        NetworkMemberDescriptor desc;
        desc.deviceId = peer->deviceId;
        desc.displayName = peer->name();
        desc.trustedAtEpochSeconds = peer->trustedAtEpochSeconds;
        if (auto it = hintsByDevice.find(peer->deviceId); it != hintsByDevice.end()) {
            desc.hintAddresses = sanitizeHintAddresses(it->second);
        }
        msg.members.push_back(std::move(desc));
    }
    return msg;
}

std::vector<TrustedPeerRecord> planMeshTrustRecords(
    const NetworkMembershipMessage& message,
    const DeviceId& local,
    const DeviceId& sender,
    std::int64_t nowEpochSeconds,
    std::optional<DeviceId> pairingPeer) {
    std::vector<TrustedPeerRecord> out;
    out.reserve(message.members.size());
    for (const auto& member : message.members) {
        if (member.deviceId == local || member.deviceId == sender || member.deviceId == pairingPeer) continue;
        TrustedPeerRecord rec;
        rec.deviceId = member.deviceId;
        rec.pairingContext = networkPairingContextId(local, member.deviceId, sender);
        rec.displayName = isValidDeviceName(member.displayName) ? member.displayName : "Mac";
        rec.trustedAtEpochSeconds =
            (member.trustedAtEpochSeconds > 0 && member.trustedAtEpochSeconds <= nowEpochSeconds)
                ? member.trustedAtEpochSeconds
                : nowEpochSeconds;
        rec.introducedBy = sender;
        rec.revoked = false;
        out.push_back(std::move(rec));
    }
    return out;
}

const TrustedPeerRecord* PeerTrustStore::findTrusted(const DeviceId& peer) const {
    auto it = peers_.find(peer);
    if (it == peers_.end() || !it->second.isTrusted()) return nullptr;
    return &it->second;
}

TrustedPeerRecord* PeerTrustStore::findTrustedMutable(const DeviceId& peer) {
    auto it = peers_.find(peer);
    if (it == peers_.end() || !it->second.isTrusted()) return nullptr;
    return &it->second;
}

std::vector<TrustedPeerRecord> PeerTrustStore::trustedPeersSorted() const {
    std::vector<TrustedPeerRecord> out;
    out.reserve(peers_.size());
    for (const auto& [_, rec] : peers_) {
        if (rec.isTrusted()) out.push_back(rec);
    }
    std::sort(out.begin(), out.end(), [](const TrustedPeerRecord& a, const TrustedPeerRecord& b) {
        return deviceIdFingerprint(a.deviceId) < deviceIdFingerprint(b.deviceId);
    });
    return out;
}

bool PeerTrustStore::trustDirect(const TrustedPeerRecord& record, std::string* error) {
    if (!record.isTrusted() || record.pairingContext.size() != 32) {
        if (error) *error = "invalid trust record";
        return false;
    }
    if (auto it = peers_.find(record.deviceId); it != peers_.end()) {
        if (!it->second.isTrusted() || it->second.pairingContext != record.pairingContext) {
            if (error) *error = "trust conflict";
            return false;
        }
        // Idempotent recovery: refresh displayName/host metadata if provided.
        if (isValidDeviceName(record.displayName)) it->second.displayName = record.displayName;
        if (!record.host.empty()) it->second.host = record.host;
        if (record.mainPort > 0) it->second.mainPort = record.mainPort;
        return true;
    }
    if (peers_.size() >= kPeerTrustMaxPeers) {
        if (error) *error = "peer limit reached";
        return false;
    }
    TrustedPeerRecord copy = record;
    copy.introducedBy.reset();
    copy.revoked = false;
    peers_[copy.deviceId] = std::move(copy);
    // Explicit pairing clears any prior local exclusion tombstone for this peer.
    excludedPeers_.erase(record.deviceId);
    return true;
}

std::vector<TrustedPeerRecord> PeerTrustStore::trustNetworkMembers(
    const std::vector<TrustedPeerRecord>& records) {
    std::vector<TrustedPeerRecord> added;
    if (records.empty()) return added;
    for (const auto& record : records) {
        if (!record.isTrusted() || record.pairingContext.size() != 32 ||
            !record.introducedBy.has_value()) {
            continue;
        }
        if (peers_.contains(record.deviceId)) continue;
        if (excludedPeers_.contains(record.deviceId)) continue;
        if (peers_.size() >= kPeerTrustMaxPeers) break;
        peers_[record.deviceId] = record;
        added.push_back(record);
    }
    return added;
}

bool PeerTrustStore::forgetPeer(const DeviceId& peer, std::int64_t nowEpochSeconds) {
    const auto erased = peers_.erase(peer);
    bool hasRemainingTrusted = false;
    for (const auto& [_, rec] : peers_) {
        if (rec.isTrusted()) {
            hasRemainingTrusted = true;
            break;
        }
    }
    if (hasRemainingTrusted) {
        if (erased > 0) {
            excludedPeers_[peer] = ExcludedPeerRecord{peer, nowEpochSeconds};
            if (excludedPeers_.size() > kPeerTrustMaxPeers) {
                auto oldest = std::min_element(
                    excludedPeers_.begin(), excludedPeers_.end(),
                    [](const auto& a, const auto& b) {
                        if (a.second.excludedAtEpochSeconds != b.second.excludedAtEpochSeconds) {
                            return a.second.excludedAtEpochSeconds <
                                   b.second.excludedAtEpochSeconds;
                        }
                        return deviceIdFingerprint(a.first) < deviceIdFingerprint(b.first);
                    });
                if (oldest != excludedPeers_.end()) excludedPeers_.erase(oldest);
            }
        }
    } else {
        // Leaving the network completely clears tombstones so future joins start clean.
        excludedPeers_.clear();
    }
    return erased > 0;
}

void PeerTrustStore::forgetAll() {
    peers_.clear();
    excludedPeers_.clear();
}

void PeerTrustStore::clear() {
    peers_.clear();
    excludedPeers_.clear();
}

void PeerTrustStore::loadEntry(TrustedPeerRecord record) {
    if (record.pairingContext.size() != 32 || peers_.size() >= kPeerTrustMaxPeers) return;
    peers_.emplace(record.deviceId, std::move(record));
}

void PeerTrustStore::loadExcluded(ExcludedPeerRecord record) {
    if (excludedPeers_.size() >= kPeerTrustMaxPeers) return;
    excludedPeers_.emplace(record.deviceId, std::move(record));
}

}  // namespace dfw
