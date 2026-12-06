// Small, allocation-bounded byte plumbing shared by the portable core.
#pragma once

#include <array>
#include <cmath>
#include <string_view>
#include <cstdint>
#include <cstring>
#include <limits>
#include <optional>
#include <span>
#include <stdexcept>
#include <string>
#include <vector>

namespace dfw {

using Bytes = std::vector<std::uint8_t>;
using Uuid = std::array<std::uint8_t, 16>;
using DeviceId = std::array<std::uint8_t, 32>;

struct WireError : std::runtime_error {
    explicit WireError(const std::string& what) : std::runtime_error(what) {}
};

inline std::uint16_t loadLE16(const std::uint8_t* p) {
    return static_cast<std::uint16_t>(p[0]) | (static_cast<std::uint16_t>(p[1]) << 8);
}
inline std::uint32_t loadLE32(const std::uint8_t* p) {
    return static_cast<std::uint32_t>(p[0]) | (static_cast<std::uint32_t>(p[1]) << 8) |
           (static_cast<std::uint32_t>(p[2]) << 16) | (static_cast<std::uint32_t>(p[3]) << 24);
}
inline std::uint64_t loadLE64(const std::uint8_t* p) {
    return static_cast<std::uint64_t>(loadLE32(p)) | (static_cast<std::uint64_t>(loadLE32(p + 4)) << 32);
}
inline void storeLE16(Bytes& out, std::uint16_t v) {
    out.push_back(static_cast<std::uint8_t>(v));
    out.push_back(static_cast<std::uint8_t>(v >> 8));
}
inline void storeLE32(Bytes& out, std::uint32_t v) {
    for (unsigned i = 0; i < 4; ++i) out.push_back(static_cast<std::uint8_t>(v >> (i * 8)));
}
inline void storeLE64(Bytes& out, std::uint64_t v) {
    for (unsigned i = 0; i < 8; ++i) out.push_back(static_cast<std::uint8_t>(v >> (i * 8)));
}
inline void storeDouble(Bytes& out, double v) {
    std::uint64_t bits = 0;
    static_assert(sizeof(bits) == sizeof(v));
    std::memcpy(&bits, &v, sizeof(bits));
    storeLE64(out, bits);
}
inline void append(Bytes& out, std::span<const std::uint8_t> value) {
    out.insert(out.end(), value.begin(), value.end());
}
inline void append(Bytes& out, const std::string& value) {
    out.insert(out.end(), value.begin(), value.end());
}
inline void append(Bytes& out, std::string_view value) {
    out.insert(out.end(), value.begin(), value.end());
}

class Reader {
  public:
    explicit Reader(std::span<const std::uint8_t> bytes) : bytes_(bytes) {}
    std::size_t remaining() const { return bytes_.size() - offset_; }
    std::size_t offset() const { return offset_; }
    std::uint8_t byte() {
        require(1);
        return bytes_[offset_++];
    }
    std::uint16_t u16() {
        require(2);
        const auto v = loadLE16(bytes_.data() + offset_);
        offset_ += 2;
        return v;
    }
    std::uint32_t u32() {
        require(4);
        const auto v = loadLE32(bytes_.data() + offset_);
        offset_ += 4;
        return v;
    }
    std::uint64_t u64() {
        require(8);
        const auto v = loadLE64(bytes_.data() + offset_);
        offset_ += 8;
        return v;
    }
    double f64() {
        std::uint64_t bits = u64();
        double value = 0;
        std::memcpy(&value, &bits, sizeof(value));
        return value;
    }
    std::span<const std::uint8_t> take(std::size_t n) {
        require(n);
        auto value = bytes_.subspan(offset_, n);
        offset_ += n;
        return value;
    }
    std::string text(std::size_t n) {
        auto raw = take(n);
        return std::string(reinterpret_cast<const char*>(raw.data()), raw.size());
    }
    Uuid uuid() {
        Uuid value{};
        auto raw = take(16);
        std::memcpy(value.data(), raw.data(), 16);
        return value;
    }
    DeviceId device() {
        DeviceId value{};
        auto raw = take(32);
        std::memcpy(value.data(), raw.data(), 32);
        return value;
    }
    void end() const {
        if (remaining() != 0) throw WireError("trailing bytes");
    }
    void require(std::size_t n) const {
        if (n > remaining()) throw WireError("truncated message");
    }

  private:
    std::span<const std::uint8_t> bytes_;
    std::size_t offset_ = 0;
};

inline void requireSequence(std::uint64_t value) {
    if (value == 0 || value == std::numeric_limits<std::uint64_t>::max())
        throw WireError("invalid sequence");
}
inline bool finiteInRange(double value, double limit) {
    return std::isfinite(value) && value >= -limit && value <= limit;
}

std::string hex(const std::span<const std::uint8_t> bytes);
std::optional<Bytes> unhex(const std::string& text);
std::string uuidString(const Uuid& uuid);
std::optional<Uuid> parseUuid(const std::string& text);
Uuid randomUuid();
Bytes randomBytes(std::size_t count);
std::uint64_t nowMs();

}  // namespace dfw
