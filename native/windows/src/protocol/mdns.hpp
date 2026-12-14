#pragma once

#include "protocol/lan_discovery.hpp"
#include "common/crypto.hpp"
#include <algorithm>

namespace dfw::mdns {

constexpr std::string_view service = "_deskfuse2._tcp.local";
constexpr std::uint16_t port = 5353;
constexpr auto group = "224.0.0.251";

inline void word(Bytes& bytes, std::uint16_t number) {
    bytes.push_back(static_cast<std::uint8_t>(number >> 8));
    bytes.push_back(static_cast<std::uint8_t>(number));
}

inline void name(Bytes& bytes, std::string_view value) {
    while (!value.empty()) {
        const auto n = std::min(value.find('.'), value.size());
        if (!n || n > 63) throw WireError("invalid DNS label");
        bytes.push_back(static_cast<std::uint8_t>(n));
        append(bytes, value.substr(0, n));
        value.remove_prefix(std::min(n + 1, value.size()));
    }
    bytes.push_back(0);
}

inline Bytes query() {
    Bytes out(12);
    out[5] = 1;
    name(out, service);
    word(out, 12); word(out, 1);
    return out;
}

inline Bytes announce(const DeviceId& local, const LanAdvertisement& ad,
                      std::uint32_t address, std::uint16_t beaconPort) {
    const auto id = deviceIdFingerprint(local);
    const std::string purpose = discoveryPurposeName(ad.purpose);
    const auto host = "deskfuse-" + id.substr(0, 12) + ".local";
    auto instance = "DeskFuse-" + id.substr(0, 12) + "-" + purpose;
    if (ad.intendedPeer) instance += "-" + deviceIdFingerprint(*ad.intendedPeer).substr(0, 12);
    instance += "." + std::string(service);
    Bytes packet(12);
    packet[2] = 0x84; packet[7] = 4;
    auto record = [&](std::string_view owner, std::uint16_t type, const Bytes& data) {
        name(packet, owner); word(packet, type); word(packet, type == 12 ? 1 : 0x8001);
        word(packet, 0); word(packet, 20);
        word(packet, static_cast<std::uint16_t>(data.size())); append(packet, data);
    };
    Bytes ptr, srv(4), txt, ip;
    name(ptr, instance); record(service, 12, ptr);
    word(srv, ad.tcpPort ? ad.tcpPort : beaconPort); name(srv, host); record(instance, 33, srv);
    auto field = [&](const std::string& value) {
        if (value.size() > 255) throw WireError("oversize TXT field");
        txt.push_back(static_cast<std::uint8_t>(value.size())); append(txt, value);
    };
    field("v=2"); field("id=" + id); field("name=" + ad.name); field("purpose=" + purpose);
    if (ad.intendedPeer) field("for=" + deviceIdFingerprint(*ad.intendedPeer));
    record(instance, 16, txt);
    word(ip, static_cast<std::uint16_t>(address >> 16));
    word(ip, static_cast<std::uint16_t>(address)); record(host, 1, ip);
    return packet;
}

// DNS-SD results supply a candidate endpoint only. Never use a third-party
// address from the additional section or replace the saved certificate pin.
struct Reply {
    bool requested = false;
    std::vector<LanDiscoveryPacket> devices;
};

inline Reply parse(std::span<const std::uint8_t> wire) {
    auto read = [&](std::size_t pos) -> unsigned {
        if (pos + 2 > wire.size()) throw WireError("truncated DNS field");
        return wire[pos] * 256u + wire[pos + 1];
    };
    auto dnsName = [&](std::size_t& pos) {
        std::string text;
        std::size_t i = pos;
        bool jumped = false;
        for (unsigned steps = 0; steps < 64 && i < wire.size(); ++steps) {
            const unsigned len = wire[i++];
            if (!len) {
                if (!jumped) pos = i;
                return text;
            }
            if ((len & 192) == 192) {
                auto target = read(i - 1) & 0x3fff;
                if (target >= i - 1) break;
                if (!jumped) pos = i + 1;
                jumped = true; i = target;
                continue;
            }
            if (len > 63 || i + len > wire.size() || text.size() + len >= 255) break;
            if (!text.empty()) text.push_back('.');
            for (unsigned j = 0; j < len; ++j) {
                unsigned c = wire[i++];
                text.push_back(static_cast<char>(c >= 'A' && c <= 'Z' ? c + 32 : c));
            }
        }
        throw WireError("invalid DNS name");
    };
    Reply result;
    const bool response = (read(2) & 0x8000) != 0;
    const auto questions = read(4), records = read(6) + read(8) + read(10);
    if (questions + records > 128 || (read(2) & 0x780f)) return result;
    std::size_t cursor = 12;
    for (unsigned i = 0; i < questions; ++i) {
        auto q = dnsName(cursor);
        const auto type = read(cursor);
        if (!response && (q == service || q.ends_with("." + std::string(service))) &&
            (type == 12 || type == 255 || type == 16 || type == 33)) result.requested = true;
        cursor += 4;
    }
    if (!response) return result;
    struct Instance {
        std::uint16_t port = 0;
        std::map<std::string, std::string> fields;
    };
    std::map<std::string, Instance> items;
    for (unsigned i = 0; i < records; ++i) {
        const auto owner = dnsName(cursor);
        const auto type = read(cursor), cls = read(cursor + 2);
        const auto ttl = read(cursor + 4) | read(cursor + 6);
        const auto n = read(cursor + 8);
        cursor += 10;
        const auto end = cursor + n;
        if (end > wire.size()) throw WireError("truncated DNS record");
        if (ttl && (cls & 0x7fff) == 1 && owner.ends_with("." + std::string(service))) {
            if (type == 33 && n >= 7) items[owner].port = static_cast<std::uint16_t>(read(cursor + 4));
            if (type == 16) {
                while (cursor < end) {
                    unsigned len = wire[cursor++];
                    if (cursor + len > end) throw WireError("invalid DNS TXT");
                    std::string field(reinterpret_cast<const char*>(wire.data() + cursor), len);
                    auto sep = field.find('=');
                    if (sep != std::string::npos) items[owner].fields.emplace(field.substr(0, sep), field.substr(sep + 1));
                    cursor += len;
                }
            }
        }
        cursor = end;
    }
    auto fingerprint = [](const std::string& value) -> std::optional<DeviceId> {
        if (value.size() != 64) return {};
        auto bytes = unhex(value);
        DeviceId id{};
        if (!bytes || bytes->size() != id.size()) return {};
        std::copy(bytes->begin(), bytes->end(), id.begin());
        return id;
    };
    for (auto& [owner, item] : items) {
        auto& f = item.fields;
        auto id = fingerprint(f["id"]);
        if (!id || !item.port || f["v"] != "2" || !isValidDiscoveryDeviceName(f["name"])) continue;
        LanDiscoveryPacket p;
        p.kind = LanDiscoveryKind::announce; p.sender = *id; p.name = f["name"];
        if (f["purpose"] == "main") {
            p.intendedPeer = fingerprint(f["for"]);
            if (!p.intendedPeer) continue;
            p.purpose = DiscoveryPurpose::main;
        } else if (f["purpose"] == "pairing") p.purpose = DiscoveryPurpose::pairing;
        else if (f["purpose"] != "presence") continue;
        if (p.purpose != DiscoveryPurpose::presence) p.tcpPort = item.port;
        result.devices.push_back(std::move(p));
    }
    return result;
}

}  // namespace dfw::mdns
