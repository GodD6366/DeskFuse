#include "common/bytes.hpp"

#include <openssl/rand.h>

#include <chrono>
#include <cstdio>

namespace dfw {

std::string hex(const std::span<const std::uint8_t> bytes) {
    static constexpr char digits[] = "0123456789ABCDEF";
    std::string out;
    out.reserve(bytes.size() * 2);
    for (auto b : bytes) {
        out.push_back(digits[b >> 4]);
        out.push_back(digits[b & 15]);
    }
    return out;
}

std::optional<Bytes> unhex(const std::string& text) {
    if (text.size() % 2 != 0) return std::nullopt;
    auto digit = [](char c) -> int {
        if (c >= '0' && c <= '9') return c - '0';
        if (c >= 'a' && c <= 'f') return c - 'a' + 10;
        if (c >= 'A' && c <= 'F') return c - 'A' + 10;
        return -1;
    };
    Bytes out;
    out.reserve(text.size() / 2);
    for (std::size_t i = 0; i < text.size(); i += 2) {
        int hi = digit(text[i]);
        int lo = digit(text[i + 1]);
        if (hi < 0 || lo < 0) return std::nullopt;
        out.push_back(static_cast<std::uint8_t>((hi << 4) | lo));
    }
    return out;
}

std::string uuidString(const Uuid& uuid) {
    char out[37];
    std::snprintf(out, sizeof(out),
                  "%02X%02X%02X%02X-%02X%02X-%02X%02X-%02X%02X-%02X%02X%02X%02X%02X%02X",
                  uuid[0], uuid[1], uuid[2], uuid[3], uuid[4], uuid[5], uuid[6], uuid[7],
                  uuid[8], uuid[9], uuid[10], uuid[11], uuid[12], uuid[13], uuid[14], uuid[15]);
    return out;
}

std::optional<Uuid> parseUuid(const std::string& text) {
    if (text.size() != 36) return std::nullopt;
    std::string compact;
    compact.reserve(32);
    for (std::size_t i = 0; i < text.size(); ++i) {
        char c = text[i];
        if (i == 8 || i == 13 || i == 18 || i == 23) {
            if (c != '-') return std::nullopt;
            continue;
        }
        if (!((c >= '0' && c <= '9') || (c >= 'a' && c <= 'f') || (c >= 'A' && c <= 'F')))
            return std::nullopt;
        compact.push_back(c);
    }
    auto raw = unhex(compact);
    if (!raw || raw->size() != 16) return std::nullopt;
    Uuid value{};
    std::memcpy(value.data(), raw->data(), 16);
    return value;
}

Uuid randomUuid() {
    Uuid value{};
    if (RAND_bytes(value.data(), static_cast<int>(value.size())) != 1) throw WireError("random source failed");
    // RFC 4122 version/variant bits, matching Foundation's UUID defaults.
    value[6] = static_cast<std::uint8_t>((value[6] & 0x0F) | 0x40);
    value[8] = static_cast<std::uint8_t>((value[8] & 0x3F) | 0x80);
    return value;
}

Bytes randomBytes(std::size_t count) {
    if (count == 0 || count > 1024) throw WireError("invalid random length");
    Bytes out(count);
    if (RAND_bytes(out.data(), static_cast<int>(count)) != 1) throw WireError("random source failed");
    return out;
}

std::uint64_t nowMs() {
    using namespace std::chrono;
    return static_cast<std::uint64_t>(duration_cast<milliseconds>(steady_clock::now().time_since_epoch()).count());
}

}  // namespace dfw
