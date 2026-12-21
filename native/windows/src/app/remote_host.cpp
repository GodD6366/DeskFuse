#include "app/remote_host.hpp"

#include <algorithm>
#include <array>
#include <bit>
#include <cctype>
#include <cmath>
#include <cstring>

#ifdef _WIN32
#include <windows.h>
#include <objbase.h>
#include <chrono>
#include <d3d11.h>
#include <dxgi1_2.h>
#include <map>
#include <mfapi.h>
#include <mferror.h>
#include <mfidl.h>
#include <mftransform.h>
#include <codecapi.h>
#include <shellapi.h>
#include <wincodec.h>
#include <wmcodecdsp.h>
#endif

namespace dfw {
namespace {

constexpr std::string_view kRemoteViewMagic = "DF2VIEW1";
constexpr std::size_t kRemoteViewHeaderBytes = 102;
constexpr double kContinuousScrollScale = 12.0;

void storeBE32(Bytes& out, std::uint32_t v) {
    out.push_back(static_cast<std::uint8_t>((v >> 24) & 0xFFu));
    out.push_back(static_cast<std::uint8_t>((v >> 16) & 0xFFu));
    out.push_back(static_cast<std::uint8_t>((v >> 8) & 0xFFu));
    out.push_back(static_cast<std::uint8_t>(v & 0xFFu));
}

std::uint32_t loadBE32(const std::uint8_t* p) {
    return (static_cast<std::uint32_t>(p[0]) << 24) |
           (static_cast<std::uint32_t>(p[1]) << 16) |
           (static_cast<std::uint32_t>(p[2]) << 8) |
           static_cast<std::uint32_t>(p[3]);
}

std::optional<std::string> stringField(const Json& value, const char* key) {
    const auto* item = value.find(key);
    if (!item || !item->isString()) return std::nullopt;
    return item->asString();
}

std::optional<double> numberField(const Json& value, const char* key) {
    const auto* item = value.find(key);
    if (!item || !item->isNumber()) return std::nullopt;
    const auto result = item->asDouble();
    return std::isfinite(result) ? std::optional<double>(result) : std::nullopt;
}

std::optional<std::uint32_t> uintField(const Json& value, const char* key) {
    const auto* item = value.find(key);
    if (!item || !item->isInteger() || item->asInt() < 0 || item->asInt() > 0xFFFFFFFFLL) {
        return std::nullopt;
    }
    return static_cast<std::uint32_t>(item->asInt());
}

std::optional<std::uint64_t> uint64Field(const Json& value, const char* key) {
    const auto* item = value.find(key);
    if (!item || !item->isInteger() || item->asInt() < 0) return std::nullopt;
    return static_cast<std::uint64_t>(item->asInt());
}

std::optional<bool> boolField(const Json& value, const char* key) {
    const auto* item = value.find(key);
    if (!item || !item->isBool()) return std::nullopt;
    return item->asBool();
}

}  // namespace

Bytes makeRemoteViewStreamHeader(const Uuid& session, std::uint64_t generation) {
    Bytes header;
    header.reserve(kRemoteViewHeaderBytes);
    append(header, kRemoteViewMagic);
    append(header, session);
    storeLE64(header, generation);
    header.resize(kRemoteViewHeaderBytes, 0);
    return header;
}

bool isRemoteViewStreamHeader(std::span<const std::uint8_t> header,
                              const Uuid& session, std::uint64_t generation) {
    if (header.size() != kRemoteViewHeaderBytes) return false;
    const auto expected = makeRemoteViewStreamHeader(session, generation);
    return std::memcmp(header.data(), expected.data(), expected.size()) == 0;
}

bool sameRemoteSessionId(std::string_view lhs, std::string_view rhs) {
    if (lhs.empty() || rhs.empty()) return false;
    if (const auto a = parseUuid(std::string(lhs)), b = parseUuid(std::string(rhs)); a && b) {
        return *a == *b;
    }
    if (lhs.size() != rhs.size()) return false;
    for (std::size_t i = 0; i < lhs.size(); ++i) {
        if (std::tolower(static_cast<unsigned char>(lhs[i])) !=
            std::tolower(static_cast<unsigned char>(rhs[i]))) {
            return false;
        }
    }
    return true;
}

RemoteControlDirection classifyRemoteControlPacket(const Json& json,
                                                   std::string_view activeHostSessionId) {
    if (!json.isObject()) return RemoteControlDirection::viewer;
    static constexpr std::array<const char*, 20> kHostKeys = {
        "listDisplays", "listApplications", "startDesktop", "startVirtualDesktop",
        "startApplication", "switchDisplay", "focusAppWindow", "activateOrNewWindow",
        "resizeVirtualDisplay", "setMenuBarVisible", "setStreamPaused", "updateQuality",
        "requestKeyFrame", "focusWindow", "mouse", "scroll", "key", "textCommit",
        "systemShortcut", "releaseInput",
    };
    for (const char* key : kHostKeys) {
        if (json.find(key) != nullptr) return RemoteControlDirection::host;
    }
    if (const auto* stop = json.find("stop")) {
        if (const auto sid = stringField(*stop, "sessionID");
            sid && !activeHostSessionId.empty() && sameRemoteSessionId(*sid, activeHostSessionId)) {
            return RemoteControlDirection::host;
        }
    }
    return RemoteControlDirection::viewer;
}

Bytes makeRemoteControlPacket(const std::string& type, Json::Object values) {
    const auto json = Json(Json::Object{{type, Json(std::move(values))}}).dump();
    Bytes packet;
    packet.reserve(5 + json.size());
    storeLE32(packet, static_cast<std::uint32_t>(json.size() + 1));
    packet.push_back(1);
    append(packet, json);
    return packet;
}

std::optional<EncodedH264Payload> convertAnnexBToAvcc(std::span<const std::uint8_t> bitstream) {
    if (bitstream.empty()) return std::nullopt;
    EncodedH264Payload payload;

    auto appendNal = [&](std::span<const std::uint8_t> nal) {
        if (nal.empty()) return;
        const std::uint8_t nalType = nal[0] & 0x1Fu;
        if (nalType == 7) {
            payload.sps.assign(nal.begin(), nal.end());
            return;
        }
        if (nalType == 8) {
            payload.pps.assign(nal.begin(), nal.end());
            return;
        }
        if (nalType == 9 || nalType == 12) {
            // Skip AUD / filler NALs not needed by VideoToolbox AVCC input.
            return;
        }
        if (nalType == 5) {
            payload.keyFrame = true;
        }
        storeBE32(payload.avcc, static_cast<std::uint32_t>(nal.size()));
        append(payload.avcc, nal);
    };

    auto startCodeLength = [&](std::size_t index) -> std::size_t {
        if (index + 4 <= bitstream.size() &&
            bitstream[index] == 0 && bitstream[index + 1] == 0 &&
            bitstream[index + 2] == 0 && bitstream[index + 3] == 1) {
            return 4;
        }
        if (index + 3 <= bitstream.size() &&
            bitstream[index] == 0 && bitstream[index + 1] == 0 &&
            bitstream[index + 2] == 1) {
            return 3;
        }
        return 0;
    };

    std::size_t pos = 0;
    while (pos < bitstream.size() && startCodeLength(pos) == 0) ++pos;
    if (pos < bitstream.size()) {
        while (pos < bitstream.size()) {
            const std::size_t prefix = startCodeLength(pos);
            if (prefix == 0) break;
            const std::size_t nalStart = pos + prefix;
            std::size_t next = nalStart;
            while (next < bitstream.size() && startCodeLength(next) == 0) ++next;
            if (next > nalStart) {
                appendNal(bitstream.subspan(nalStart, next - nalStart));
            }
            pos = next;
        }
    } else {
        // Fallback: already 4-byte big-endian AVCC length-prefixed NALs.
        std::size_t offset = 0;
        while (offset + 4 <= bitstream.size()) {
            const std::uint32_t size = loadBE32(bitstream.data() + offset);
            offset += 4;
            if (size == 0 || offset + size > bitstream.size()) break;
            appendNal(bitstream.subspan(offset, size));
            offset += size;
        }
    }

    if (payload.avcc.empty() && payload.sps.empty() && payload.pps.empty()) {
        return std::nullopt;
    }
    return payload;
}

Bytes buildRemoteVideoPacket(const Uuid& sessionUuid,
                             std::uint16_t pixelWidth, std::uint16_t pixelHeight,
                             float logicalWidth, float logicalHeight,
                             std::uint64_t sequence, std::int64_t timestampNanos,
                             bool keyFrame,
                             std::span<const std::uint8_t> sps,
                             std::span<const std::uint8_t> pps,
                             std::span<const std::uint8_t> avcc) {
    const std::size_t spsLen = keyFrame ? sps.size() : 0;
    const std::size_t ppsLen = keyFrame ? pps.size() : 0;
    const std::size_t bodySize = 56 + spsLen + ppsLen + avcc.size();

    Bytes packet;
    packet.reserve(5 + bodySize);
    storeLE32(packet, static_cast<std::uint32_t>(bodySize + 1));
    packet.push_back(2);

    append(packet, sessionUuid);
    packet.push_back(1);  // RemoteVideoCodec.h264
    packet.push_back(keyFrame ? 1 : 0);
    storeLE16(packet, pixelWidth);
    storeLE16(packet, pixelHeight);
    storeLE64(packet, sequence);
    storeLE64(packet, static_cast<std::uint64_t>(timestampNanos));
    storeLE32(packet, std::bit_cast<std::uint32_t>(logicalWidth));
    storeLE32(packet, std::bit_cast<std::uint32_t>(logicalHeight));
    storeLE16(packet, 0);  // vpsLen
    storeLE16(packet, static_cast<std::uint16_t>(spsLen));
    storeLE16(packet, static_cast<std::uint16_t>(ppsLen));
    storeLE32(packet, static_cast<std::uint32_t>(avcc.size()));
    if (keyFrame) {
        append(packet, sps);
        append(packet, pps);
    }
    append(packet, avcc);
    return packet;
}

RemotePixelPoint mapNormalizedToDisplayPixel(double nx, double ny,
                                             int displayX, int displayY,
                                             int displayWidth, int displayHeight) {
    const double cx = std::isfinite(nx) ? std::clamp(nx, 0.0, 1.0) : 0.0;
    const double cy = std::isfinite(ny) ? std::clamp(ny, 0.0, 1.0) : 0.0;
    const int maxOffsetX = std::max(0, displayWidth - 1);
    const int maxOffsetY = std::max(0, displayHeight - 1);
    return RemotePixelPoint{
        .x = displayX + static_cast<int>(std::lround(cx * maxOffsetX)),
        .y = displayY + static_cast<int>(std::lround(cy * maxOffsetY)),
    };
}

AbsoluteMousePoint mapVirtualScreenToSendInputAbsolute(int px, int py,
                                                       int virtualLeft, int virtualTop,
                                                       int virtualWidth, int virtualHeight) {
    const double denomX = static_cast<double>(std::max(1, virtualWidth - 1));
    const double denomY = static_cast<double>(std::max(1, virtualHeight - 1));
    const double normX = std::clamp(static_cast<double>(px - virtualLeft) / denomX, 0.0, 1.0);
    const double normY = std::clamp(static_cast<double>(py - virtualTop) / denomY, 0.0, 1.0);
    return AbsoluteMousePoint{
        .x = static_cast<std::int32_t>(std::lround(normX * 65535.0)),
        .y = static_cast<std::int32_t>(std::lround(normY * 65535.0)),
    };
}

std::optional<WindowsKeyMapping> mapMacKeyCodeToWindows(std::uint16_t macKeyCode) {
    // Exact macOS virtual key code (Carbon HIToolbox kVK_*) -> Windows VK + Set-1 scancode.
    // Modifiers carry their CGEventFlags mask for accurate .flags state sync.
    constexpr std::uint64_t kMaskAlphaShift = 1ULL << 16;
    constexpr std::uint64_t kMaskShift = 1ULL << 17;
    constexpr std::uint64_t kMaskControl = 1ULL << 18;
    constexpr std::uint64_t kMaskAlternate = 1ULL << 19;
    constexpr std::uint64_t kMaskCommand = 1ULL << 20;

    switch (macKeyCode) {
        // Letters (ANSI layout)
        case 0:  return WindowsKeyMapping{'A', 0x1E, false, 0};
        case 11: return WindowsKeyMapping{'B', 0x30, false, 0};
        case 8:  return WindowsKeyMapping{'C', 0x2E, false, 0};
        case 2:  return WindowsKeyMapping{'D', 0x20, false, 0};
        case 14: return WindowsKeyMapping{'E', 0x12, false, 0};
        case 3:  return WindowsKeyMapping{'F', 0x21, false, 0};
        case 5:  return WindowsKeyMapping{'G', 0x22, false, 0};
        case 4:  return WindowsKeyMapping{'H', 0x23, false, 0};
        case 34: return WindowsKeyMapping{'I', 0x17, false, 0};
        case 38: return WindowsKeyMapping{'J', 0x24, false, 0};
        case 40: return WindowsKeyMapping{'K', 0x25, false, 0};
        case 37: return WindowsKeyMapping{'L', 0x26, false, 0};
        case 46: return WindowsKeyMapping{'M', 0x32, false, 0};
        case 45: return WindowsKeyMapping{'N', 0x31, false, 0};
        case 31: return WindowsKeyMapping{'O', 0x18, false, 0};
        case 35: return WindowsKeyMapping{'P', 0x19, false, 0};
        case 12: return WindowsKeyMapping{'Q', 0x10, false, 0};
        case 15: return WindowsKeyMapping{'R', 0x13, false, 0};
        case 1:  return WindowsKeyMapping{'S', 0x1F, false, 0};
        case 17: return WindowsKeyMapping{'T', 0x14, false, 0};
        case 32: return WindowsKeyMapping{'U', 0x16, false, 0};
        case 9:  return WindowsKeyMapping{'V', 0x2F, false, 0};
        case 13: return WindowsKeyMapping{'W', 0x11, false, 0};
        case 7:  return WindowsKeyMapping{'X', 0x2D, false, 0};
        case 16: return WindowsKeyMapping{'Y', 0x15, false, 0};
        case 6:  return WindowsKeyMapping{'Z', 0x2C, false, 0};

        // Top-row digits
        case 18: return WindowsKeyMapping{'1', 0x02, false, 0};
        case 19: return WindowsKeyMapping{'2', 0x03, false, 0};
        case 20: return WindowsKeyMapping{'3', 0x04, false, 0};
        case 21: return WindowsKeyMapping{'4', 0x05, false, 0};
        case 23: return WindowsKeyMapping{'5', 0x06, false, 0};
        case 22: return WindowsKeyMapping{'6', 0x07, false, 0};
        case 26: return WindowsKeyMapping{'7', 0x08, false, 0};
        case 28: return WindowsKeyMapping{'8', 0x09, false, 0};
        case 25: return WindowsKeyMapping{'9', 0x0A, false, 0};
        case 29: return WindowsKeyMapping{'0', 0x0B, false, 0};

        // Punctuation
        case 27: return WindowsKeyMapping{0xBD /*VK_OEM_MINUS*/, 0x0C, false, 0};
        case 24: return WindowsKeyMapping{0xBB /*VK_OEM_PLUS*/, 0x0D, false, 0};
        case 33: return WindowsKeyMapping{0xDB /*VK_OEM_4*/, 0x1A, false, 0};
        case 30: return WindowsKeyMapping{0xDD /*VK_OEM_6*/, 0x1B, false, 0};
        case 42: return WindowsKeyMapping{0xDC /*VK_OEM_5*/, 0x2B, false, 0};
        case 41: return WindowsKeyMapping{0xBA /*VK_OEM_1*/, 0x27, false, 0};
        case 39: return WindowsKeyMapping{0xDE /*VK_OEM_7*/, 0x28, false, 0};
        case 50: return WindowsKeyMapping{0xC0 /*VK_OEM_3*/, 0x29, false, 0};
        case 43: return WindowsKeyMapping{0xBC /*VK_OEM_COMMA*/, 0x33, false, 0};
        case 47: return WindowsKeyMapping{0xBE /*VK_OEM_PERIOD*/, 0x34, false, 0};
        case 44: return WindowsKeyMapping{0xBF /*VK_OEM_2*/, 0x35, false, 0};
        case 10: return WindowsKeyMapping{0xE2 /*VK_OEM_102*/, 0x56, false, 0};

        // Control & navigation
        case 36:  return WindowsKeyMapping{0x0D /*VK_RETURN*/, 0x1C, false, 0};
        case 76:  return WindowsKeyMapping{0x0D /*VK_RETURN*/, 0x1C, true, 0};
        case 48:  return WindowsKeyMapping{0x09 /*VK_TAB*/, 0x0F, false, 0};
        case 49:  return WindowsKeyMapping{0x20 /*VK_SPACE*/, 0x39, false, 0};
        case 51:  return WindowsKeyMapping{0x08 /*VK_BACK*/, 0x0E, false, 0};
        case 53:  return WindowsKeyMapping{0x1B /*VK_ESCAPE*/, 0x01, false, 0};
        case 117: return WindowsKeyMapping{0x2E /*VK_DELETE*/, 0x53, true, 0};
        case 114: return WindowsKeyMapping{0x2D /*VK_INSERT*/, 0x52, true, 0};
        case 115: return WindowsKeyMapping{0x24 /*VK_HOME*/, 0x47, true, 0};
        case 119: return WindowsKeyMapping{0x23 /*VK_END*/, 0x4F, true, 0};
        case 116: return WindowsKeyMapping{0x21 /*VK_PRIOR*/, 0x49, true, 0};
        case 121: return WindowsKeyMapping{0x22 /*VK_NEXT*/, 0x51, true, 0};
        case 123: return WindowsKeyMapping{0x25 /*VK_LEFT*/, 0x4B, true, 0};
        case 124: return WindowsKeyMapping{0x27 /*VK_RIGHT*/, 0x4D, true, 0};
        case 125: return WindowsKeyMapping{0x28 /*VK_DOWN*/, 0x50, true, 0};
        case 126: return WindowsKeyMapping{0x26 /*VK_UP*/, 0x48, true, 0};

        // Function keys
        case 122: return WindowsKeyMapping{0x70 /*VK_F1*/, 0x3B, false, 0};
        case 120: return WindowsKeyMapping{0x71 /*VK_F2*/, 0x3C, false, 0};
        case 99:  return WindowsKeyMapping{0x72 /*VK_F3*/, 0x3D, false, 0};
        case 118: return WindowsKeyMapping{0x73 /*VK_F4*/, 0x3E, false, 0};
        case 96:  return WindowsKeyMapping{0x74 /*VK_F5*/, 0x3F, false, 0};
        case 97:  return WindowsKeyMapping{0x75 /*VK_F6*/, 0x40, false, 0};
        case 98:  return WindowsKeyMapping{0x76 /*VK_F7*/, 0x41, false, 0};
        case 100: return WindowsKeyMapping{0x77 /*VK_F8*/, 0x42, false, 0};
        case 101: return WindowsKeyMapping{0x78 /*VK_F9*/, 0x43, false, 0};
        case 109: return WindowsKeyMapping{0x79 /*VK_F10*/, 0x44, false, 0};
        case 103: return WindowsKeyMapping{0x7A /*VK_F11*/, 0x57, false, 0};
        case 111: return WindowsKeyMapping{0x7B /*VK_F12*/, 0x58, false, 0};

        // Numpad
        case 71: return WindowsKeyMapping{0x90 /*VK_NUMLOCK*/, 0x45, false, 0};
        case 82: return WindowsKeyMapping{0x60 /*VK_NUMPAD0*/, 0x52, false, 0};
        case 83: return WindowsKeyMapping{0x61 /*VK_NUMPAD1*/, 0x4F, false, 0};
        case 84: return WindowsKeyMapping{0x62 /*VK_NUMPAD2*/, 0x50, false, 0};
        case 85: return WindowsKeyMapping{0x63 /*VK_NUMPAD3*/, 0x51, false, 0};
        case 86: return WindowsKeyMapping{0x64 /*VK_NUMPAD4*/, 0x4B, false, 0};
        case 87: return WindowsKeyMapping{0x65 /*VK_NUMPAD5*/, 0x4C, false, 0};
        case 88: return WindowsKeyMapping{0x66 /*VK_NUMPAD6*/, 0x4D, false, 0};
        case 89: return WindowsKeyMapping{0x67 /*VK_NUMPAD7*/, 0x47, false, 0};
        case 91: return WindowsKeyMapping{0x68 /*VK_NUMPAD8*/, 0x48, false, 0};
        case 92: return WindowsKeyMapping{0x69 /*VK_NUMPAD9*/, 0x49, false, 0};
        case 65: return WindowsKeyMapping{0x6E /*VK_DECIMAL*/, 0x53, false, 0};
        case 67: return WindowsKeyMapping{0x6A /*VK_MULTIPLY*/, 0x37, false, 0};
        case 69: return WindowsKeyMapping{0x6B /*VK_ADD*/, 0x4E, false, 0};
        case 75: return WindowsKeyMapping{0x6F /*VK_DIVIDE*/, 0x35, true, 0};
        case 78: return WindowsKeyMapping{0x6D /*VK_SUBTRACT*/, 0x4A, false, 0};

        // Modifiers
        case 56: return WindowsKeyMapping{0xA0 /*VK_LSHIFT*/, 0x2A, false, kMaskShift};
        case 60: return WindowsKeyMapping{0xA1 /*VK_RSHIFT*/, 0x36, false, kMaskShift};
        case 59: return WindowsKeyMapping{0xA2 /*VK_LCONTROL*/, 0x1D, false, kMaskControl};
        case 62: return WindowsKeyMapping{0xA3 /*VK_RCONTROL*/, 0x1D, true, kMaskControl};
        case 58: return WindowsKeyMapping{0xA4 /*VK_LMENU*/, 0x38, false, kMaskAlternate};
        case 61: return WindowsKeyMapping{0xA5 /*VK_RMENU*/, 0x38, true, kMaskAlternate};
        case 55: return WindowsKeyMapping{0x5B /*VK_LWIN*/, 0x5B, true, kMaskCommand};
        case 54: return WindowsKeyMapping{0x5C /*VK_RWIN*/, 0x5C, true, kMaskCommand};
        case 57: return WindowsKeyMapping{0x14 /*VK_CAPITAL*/, 0x3A, false, kMaskAlphaShift};

        default: return std::nullopt;
    }
}

ScrollWheelDelta computeRemoteScrollDeltas(double deltaX, double deltaY, bool continuous,
                                           double& remainderX, double& remainderY) {
    ScrollWheelDelta out{};
    if (!std::isfinite(deltaX)) deltaX = 0.0;
    if (!std::isfinite(deltaY)) deltaY = 0.0;
    if (continuous) {
        const double scaledY = deltaY * kContinuousScrollScale + remainderY;
        const auto roundedY = static_cast<std::int32_t>(std::clamp(std::lround(scaledY), -2400L, 2400L));
        remainderY = scaledY - static_cast<double>(roundedY);

        // macOS scrollingDeltaX positive pans content right (wheel left); Windows HWHEEL positive tilts right.
        const double scaledX = -deltaX * kContinuousScrollScale + remainderX;
        const auto roundedX = static_cast<std::int32_t>(std::clamp(std::lround(scaledX), -2400L, 2400L));
        remainderX = scaledX - static_cast<double>(roundedX);

        out.vertical = roundedY;
        out.horizontal = roundedX;
    } else {
        remainderX = 0.0;
        remainderY = 0.0;
        out.vertical = static_cast<std::int32_t>(std::clamp(std::lround(deltaY * 120.0), -2400L, 2400L));
        out.horizontal = static_cast<std::int32_t>(std::clamp(std::lround(-deltaX * 120.0), -2400L, 2400L));
    }
    return out;
}

std::pair<int, int> RemoteQualityConfig::pixelSize(int width, int height) const {
    const double edgeFactor = std::min(1.0, static_cast<double>(maxLongEdge) / std::max({1, width, height}));
    const double areaFactor = std::sqrt(remoteMaxPixels / (static_cast<double>(std::max(1, width)) * std::max(1, height)));
    const auto even = [&](int length) {
        const auto scaled = areaFactor < edgeFactor ? length * areaFactor : std::round(length * edgeFactor);
        return std::max(2, static_cast<int>(scaled) & ~1);
    };
    return {even(width), even(height)};
}

RemoteQualityConfig remoteQualityConfig(std::string_view preset) {
    if (preset == "uhd") return RemoteQualityConfig{remoteMaxEdge, 60, 36'000'000};
    if (preset == "ultra") return RemoteQualityConfig{2560, 60, 16'000'000};
    if (preset == "smooth") return RemoteQualityConfig{1440, 30, 4'000'000};
    return RemoteQualityConfig{1920, 60, 9'000'000};
}

Bytes packBgra32ToBgr24(std::span<const std::uint8_t> bgra, int width, int height,
                        std::size_t srcStrideBytes) {
    if (width <= 0 || height <= 0) return {};
    const auto w = static_cast<std::size_t>(width);
    const auto h = static_cast<std::size_t>(height);
    constexpr std::size_t kMaxDim = 16384;
    if (w > kMaxDim || h > kMaxDim) return {};
    const std::size_t minRowBytes = w * 4;
    const std::size_t rowStride = srcStrideBytes == 0 ? minRowBytes : srcStrideBytes;
    if (rowStride < minRowBytes) return {};
    const std::size_t requiredBytes = (h - 1) * rowStride + minRowBytes;
    if (bgra.size() < requiredBytes) return {};

    Bytes out(w * h * 3);
    const std::size_t dstStride = w * 3;
    for (std::size_t row = 0; row < h; ++row) {
        const std::uint8_t* src = bgra.data() + row * rowStride;
        std::uint8_t* dst = out.data() + row * dstStride;
        for (std::size_t col = 0; col < w; ++col) {
            dst[0] = src[0];  // B
            dst[1] = src[1];  // G
            dst[2] = src[2];  // R
            src += 4;
            dst += 3;
        }
    }
    return out;
}

#ifdef _WIN32
namespace {

template <class Interface>
struct Com {
    Interface* ptr = nullptr;
    ~Com() { reset(); }
    Com() = default;
    Com(const Com&) = delete;
    Com& operator=(const Com&) = delete;
    Interface* operator->() const { return ptr; }
    explicit operator bool() const { return ptr != nullptr; }
    Interface** put() { reset(); return &ptr; }
    void reset() {
        if (ptr) ptr->Release();
        ptr = nullptr;
    }
};

// Reuse the catalog's iconPNG field and keep a slow icon provider or a large
// Start menu from exhausting the viewer's request deadline or packet budget.
void addAppIcons(Json::Array& items, const WindowsCatalog& catalog) {
    Com<IWICImagingFactory> factory;
    if (FAILED(CoCreateInstance(CLSID_WICImagingFactory, nullptr, CLSCTX_INPROC_SERVER,
                                IID_PPV_ARGS(factory.put())))) return;
    const auto deadline = std::chrono::steady_clock::now() + std::chrono::seconds(2);
    std::size_t budget = 1024 * 1024;
    for (auto& item : items) {
        if (budget < 4096 || std::chrono::steady_clock::now() >= deadline) break;
        const auto& path = catalog.at(item.asObject().at("id").asString()).executable;
        if (path.size() < 3 || path[1] != L':' || GetDriveTypeW(path.substr(0, 3).c_str()) != DRIVE_FIXED) continue;
        HICON icon = nullptr;
        if (ExtractIconExW(path.c_str(), 0, &icon, nullptr, 1) != 1 || !icon) continue;
        Com<IWICBitmap> bitmap;
        const HRESULT result = factory->CreateBitmapFromHICON(icon, bitmap.put());
        DestroyIcon(icon);
        if (FAILED(result)) continue;

        std::array<BYTE, 16384> data{};
        Com<IWICStream> stream;
        Com<IWICBitmapEncoder> encoder;
        Com<IWICBitmapFrameEncode> frame;
        ULARGE_INTEGER length{};
        if (FAILED(factory->CreateStream(stream.put())) ||
            FAILED(stream->InitializeFromMemory(data.data(), static_cast<DWORD>(data.size()))) ||
            FAILED(factory->CreateEncoder(GUID_ContainerFormatPng, nullptr, encoder.put())) ||
            FAILED(encoder->Initialize(stream.ptr, WICBitmapEncoderNoCache)) ||
            FAILED(encoder->CreateNewFrame(frame.put(), nullptr)) || FAILED(frame->Initialize(nullptr)) ||
            FAILED(frame->WriteSource(bitmap.ptr, nullptr)) || FAILED(frame->Commit()) || FAILED(encoder->Commit()) ||
            FAILED(stream->Seek({}, STREAM_SEEK_CUR, &length)) || !length.QuadPart || length.QuadPart > data.size()) continue;
        auto png = base64Encode({data.data(), static_cast<std::size_t>(length.QuadPart)});
        if (png.size() > budget) continue;
        budget -= png.size();
        auto fields = item.asObject();
        fields.emplace("iconPNG", std::move(png));
        item = Json(std::move(fields));
    }
}

void checked(HRESULT result, const char* message) {
    if (FAILED(result)) {
        char buf[32]{};
        std::snprintf(buf, sizeof(buf), " (0x%08lX)", static_cast<unsigned long>(result));
        throw WireError(std::string(message) + buf);
    }
}

std::string utf8(std::wstring_view text) {
    if (text.empty()) return {};
    const int size = WideCharToMultiByte(CP_UTF8, WC_ERR_INVALID_CHARS, text.data(),
                                         static_cast<int>(text.size()), nullptr, 0, nullptr, nullptr);
    if (size <= 0) return {};
    std::string result(static_cast<std::size_t>(size), '\0');
    WideCharToMultiByte(CP_UTF8, WC_ERR_INVALID_CHARS, text.data(), static_cast<int>(text.size()),
                        result.data(), size, nullptr, nullptr);
    return result;
}

double monitorDpiScale(HMONITOR monitor) {
    using GetDpiForMonitorFn = HRESULT(WINAPI*)(HMONITOR, int, UINT*, UINT*);
    static const GetDpiForMonitorFn getDpiForMonitor = []() -> GetDpiForMonitorFn {
        HMODULE shcore = LoadLibraryW(L"shcore.dll");
        return shcore ? reinterpret_cast<GetDpiForMonitorFn>(
                            GetProcAddress(shcore, "GetDpiForMonitor"))
                      : nullptr;
    }();
    if (monitor && getDpiForMonitor) {
        UINT dpiX = 0, dpiY = 0;
        if (SUCCEEDED(getDpiForMonitor(monitor, 0 /*MDT_EFFECTIVE_DPI*/, &dpiX, &dpiY)) &&
            dpiX >= 48 && dpiX <= 576) {
            return static_cast<double>(dpiX) / 96.0;
        }
    }
    if (HDC dc = GetDC(nullptr)) {
        const int dpi = GetDeviceCaps(dc, LOGPIXELSX);
        ReleaseDC(nullptr, dc);
        if (dpi >= 48 && dpi <= 576) return static_cast<double>(dpi) / 96.0;
    }
    return 1.0;
}

std::map<std::wstring, std::string> queryFriendlyMonitorNames() {
    std::map<std::wstring, std::string> names;
    UINT32 pathCount = 0, modeCount = 0;
    if (GetDisplayConfigBufferSizes(QDC_ONLY_ACTIVE_PATHS, &pathCount, &modeCount) != ERROR_SUCCESS ||
        pathCount == 0) {
        return names;
    }
    std::vector<DISPLAYCONFIG_PATH_INFO> paths(pathCount);
    std::vector<DISPLAYCONFIG_MODE_INFO> modes(modeCount);
    if (QueryDisplayConfig(QDC_ONLY_ACTIVE_PATHS, &pathCount, paths.data(),
                           &modeCount, modes.data(), nullptr) != ERROR_SUCCESS) {
        return names;
    }
    for (UINT32 i = 0; i < pathCount; ++i) {
        DISPLAYCONFIG_SOURCE_DEVICE_NAME src{};
        src.header.type = DISPLAYCONFIG_DEVICE_INFO_GET_SOURCE_NAME;
        src.header.size = sizeof(src);
        src.header.adapterId = paths[i].sourceInfo.adapterId;
        src.header.id = paths[i].sourceInfo.id;
        if (DisplayConfigGetDeviceInfo(&src.header) != ERROR_SUCCESS) continue;

        DISPLAYCONFIG_TARGET_DEVICE_NAME target{};
        target.header.type = DISPLAYCONFIG_DEVICE_INFO_GET_TARGET_NAME;
        target.header.size = sizeof(target);
        target.header.adapterId = paths[i].targetInfo.adapterId;
        target.header.id = paths[i].targetInfo.id;
        if (DisplayConfigGetDeviceInfo(&target.header) != ERROR_SUCCESS) continue;

        std::wstring gdiName(src.viewGdiDeviceName);
        std::wstring friendly(target.monitorFriendlyDeviceName);
        if (!gdiName.empty() && !friendly.empty()) {
            const std::string utf8Name = utf8(friendly);
            if (!utf8Name.empty()) names[gdiName] = utf8Name;
        }
    }
    return names;
}

std::vector<RemoteHost::Display> enumerateDisplays() {
    const auto friendlyNames = queryFriendlyMonitorNames();
    struct Search {
        std::vector<RemoteHost::Display> values;
        const std::map<std::wstring, std::string>* names;
    } search{{}, &friendlyNames};

    EnumDisplayMonitors(nullptr, nullptr, [](HMONITOR monitor, HDC, LPRECT, LPARAM raw) -> BOOL {
        auto& state = *reinterpret_cast<Search*>(raw);
        MONITORINFOEXW info{};
        info.cbSize = sizeof(info);
        if (!GetMonitorInfoW(monitor, &info)) return TRUE;

        RemoteHost::Display display;
        display.deviceName = info.szDevice;
        display.x = info.rcMonitor.left;
        display.y = info.rcMonitor.top;
        display.width = info.rcMonitor.right - info.rcMonitor.left;
        display.height = info.rcMonitor.bottom - info.rcMonitor.top;
        if (display.width < 2 || display.height < 2) return TRUE;
        display.main = (info.dwFlags & MONITORINFOF_PRIMARY) != 0;
        display.scale = monitorDpiScale(monitor);

        DEVMODEW mode{};
        mode.dmSize = sizeof(mode);
        if (EnumDisplaySettingsW(info.szDevice, ENUM_CURRENT_SETTINGS, &mode) &&
            mode.dmDisplayFrequency > 1 && mode.dmDisplayFrequency <= 1000) {
            display.refreshHz = static_cast<double>(mode.dmDisplayFrequency);
        } else {
            display.refreshHz = 60.0;
        }

        if (auto it = state.names->find(display.deviceName); it != state.names->end() && !it->second.empty()) {
            display.name = it->second;
        }
        state.values.push_back(std::move(display));
        return TRUE;
    }, reinterpret_cast<LPARAM>(&search));

    std::sort(search.values.begin(), search.values.end(), [](const auto& lhs, const auto& rhs) {
        if (lhs.main != rhs.main) return lhs.main > rhs.main;
        if (lhs.y != rhs.y) return lhs.y < rhs.y;
        return lhs.x < rhs.x;
    });

    for (std::size_t index = 0; index < search.values.size(); ++index) {
        auto& d = search.values[index];
        // A layout change must not turn a previously selected monitor into another one.
        // Use the GDI device path, independent of the main/left/top presentation order.
        d.id = 2166136261u;
        for (wchar_t c : d.deviceName) d.id = (d.id ^ static_cast<std::uint32_t>(c)) * 16777619u;
        if (d.name.empty()) {
            d.name = d.main ? "主显示器" : ("显示器 " + std::to_string(index + 1));
        }
    }
    return search.values;
}

Json displayToJson(const RemoteHost::Display& display, const Bytes& previewJpeg = {}) {
    const double scale = (std::isfinite(display.scale) && display.scale >= 0.5) ? display.scale : 1.0;
    Json::Object obj{
        {"displayID", Json(display.id)},
        {"name", Json(display.name)},
        {"width", Json(static_cast<std::int64_t>(std::max(1L, std::lround(display.width / scale))))},
        {"height", Json(static_cast<std::int64_t>(std::max(1L, std::lround(display.height / scale))))},
        {"pixelWidth", Json(display.width)},
        {"pixelHeight", Json(display.height)},
        {"scaleFactor", Json(scale)},
        {"refreshHz", Json(display.refreshHz > 1.0 ? display.refreshHz : 60.0)},
        {"isMain", Json(display.main)},
        {"isVirtual", Json(false)},
        {"originX", Json(static_cast<double>(std::lround(display.x / scale)))},
        {"originY", Json(static_cast<double>(std::lround(display.y / scale)))},
    };
    if (!previewJpeg.empty()) {
        obj["previewJPEG"] = Json(base64Encode(previewJpeg));
    }
    return Json(std::move(obj));
}

Bytes captureDisplayPreviewJpeg(const RemoteHost::Display& display) {
    if (display.width < 2 || display.height < 2) return {};
    constexpr int kMaxPreviewWidth = 480;
    const double scale = std::min(1.0, static_cast<double>(kMaxPreviewWidth) / display.width);
    const int pw = std::max(2, static_cast<int>(std::lround(display.width * scale)) & ~1);
    const int ph = std::max(2, static_cast<int>(std::lround(display.height * scale)) & ~1);

    HDC screen = GetDC(nullptr);
    if (!screen) return {};
    HDC memory = CreateCompatibleDC(screen);
    if (!memory) {
        ReleaseDC(nullptr, screen);
        return {};
    }
    BITMAPINFO info{};
    info.bmiHeader.biSize = sizeof(BITMAPINFOHEADER);
    info.bmiHeader.biWidth = pw;
    info.bmiHeader.biHeight = -ph;
    info.bmiHeader.biPlanes = 1;
    info.bmiHeader.biBitCount = 32;
    info.bmiHeader.biCompression = BI_RGB;
    void* bits = nullptr;
    HBITMAP bitmap = CreateDIBSection(screen, &info, DIB_RGB_COLORS, &bits, nullptr, 0);
    if (!bitmap || !bits) {
        DeleteDC(memory);
        ReleaseDC(nullptr, screen);
        return {};
    }
    HGDIOBJ previous = SelectObject(memory, bitmap);
    SetStretchBltMode(memory, HALFTONE);
    SetBrushOrgEx(memory, 0, 0, nullptr);
    const bool ok = StretchBlt(memory, 0, 0, pw, ph, screen,
                               display.x, display.y, display.width, display.height,
                               SRCCOPY) != FALSE;
    if (ok) GdiFlush();
    SelectObject(memory, previous);

    Bytes jpeg;
    if (ok) {
        const auto rawBgra = std::span<const std::uint8_t>(
            static_cast<const std::uint8_t*>(bits),
            static_cast<std::size_t>(pw) * static_cast<std::size_t>(ph) * 4);
        // WIC's JPEG encoder negotiates 24bppBGR (3 bytes/pixel); pack BGRA32 -> BGR24 explicitly
        // so alpha bytes never shift into color channels or crop the right quarter of each row.
        Bytes bgr24 = packBgra32ToBgr24(rawBgra, pw, ph);
        Com<IWICImagingFactory> factory;
        if (!bgr24.empty() &&
            SUCCEEDED(CoCreateInstance(CLSID_WICImagingFactory, nullptr, CLSCTX_INPROC_SERVER,
                                       IID_PPV_ARGS(factory.put())))) {
            Com<IStream> stream;
            if (SUCCEEDED(CreateStreamOnHGlobal(nullptr, TRUE, stream.put()))) {
                Com<IWICBitmapEncoder> encoder;
                if (SUCCEEDED(factory->CreateEncoder(GUID_ContainerFormatJpeg, nullptr, encoder.put())) &&
                    SUCCEEDED(encoder->Initialize(stream.ptr, WICBitmapEncoderNoCache))) {
                    Com<IWICBitmapFrameEncode> frame;
                    Com<IPropertyBag2> props;
                    if (SUCCEEDED(encoder->CreateNewFrame(frame.put(), props.put()))) {
                        PROPBAG2 opt{};
                        opt.pstrName = const_cast<LPOLESTR>(L"ImageQuality");
                        VARIANT var{};
                        VariantInit(&var);
                        var.vt = VT_R4;
                        var.fltVal = 0.74f;
                        if (props) props->Write(1, &opt, &var);
                        if (SUCCEEDED(frame->Initialize(props.ptr)) &&
                            SUCCEEDED(frame->SetSize(static_cast<UINT>(pw), static_cast<UINT>(ph)))) {
                            WICPixelFormatGUID fmt = GUID_WICPixelFormat24bppBGR;
                            const UINT bgrStride = static_cast<UINT>(pw) * 3u;
                            if (SUCCEEDED(frame->SetPixelFormat(&fmt)) &&
                                IsEqualGUID(fmt, GUID_WICPixelFormat24bppBGR) &&
                                SUCCEEDED(frame->WritePixels(static_cast<UINT>(ph),
                                                             bgrStride,
                                                             static_cast<UINT>(bgr24.size()),
                                                             bgr24.data())) &&
                                SUCCEEDED(frame->Commit()) &&
                                SUCCEEDED(encoder->Commit())) {
                                HGLOBAL hGlobal = nullptr;
                                if (SUCCEEDED(GetHGlobalFromStream(stream.ptr, &hGlobal)) && hGlobal) {
                                    STATSTG stg{};
                                    if (SUCCEEDED(stream->Stat(&stg, STATFLAG_NONAME)) &&
                                        stg.cbSize.QuadPart > 0 && stg.cbSize.QuadPart <= 512 * 1024) {
                                        if (const void* locked = GlobalLock(hGlobal)) {
                                            const auto* raw = static_cast<const std::uint8_t*>(locked);
                                            jpeg.assign(raw, raw + static_cast<std::size_t>(stg.cbSize.QuadPart));
                                            GlobalUnlock(hGlobal);
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
    }
    DeleteObject(bitmap);
    DeleteDC(memory);
    ReleaseDC(nullptr, screen);
    return jpeg;
}

// Fast single-pass BT.709 studio-range BGRA32 -> NV12 conversion (no per-pixel division).
void convertBgraToNv12BT709(const std::uint32_t* bgra, int width, int height,
                            std::vector<std::uint8_t>& nv12) {
    const std::size_t ySize = static_cast<std::size_t>(width) * height;
    nv12.resize(ySize + ySize / 2);
    auto* yPlane = nv12.data();
    auto* uvPlane = yPlane + ySize;

    for (int y = 0; y < height; y += 2) {
        const auto* row0 = bgra + static_cast<std::size_t>(y) * width;
        const auto* row1 = row0 + width;
        auto* yRow0 = yPlane + static_cast<std::size_t>(y) * width;
        auto* yRow1 = yRow0 + width;
        auto* uvRow = uvPlane + static_cast<std::size_t>(y >> 1) * width;

        for (int x = 0; x < width; x += 2) {
            const std::uint32_t p00 = row0[x];
            const std::uint32_t p01 = row0[x + 1];
            const std::uint32_t p10 = row1[x];
            const std::uint32_t p11 = row1[x + 1];

            auto calcY = [](std::uint32_t p) -> std::uint8_t {
                const int b = static_cast<int>(p & 0xFFu);
                const int g = static_cast<int>((p >> 8) & 0xFFu);
                const int r = static_cast<int>((p >> 16) & 0xFFu);
                // BT.709 studio range: Y = (47*R + 157*G + 16*B + 128) >> 8 + 16
                return static_cast<std::uint8_t>(
                    std::clamp(((47 * r + 157 * g + 16 * b + 128) >> 8) + 16, 16, 235));
            };

            yRow0[x] = calcY(p00);
            yRow0[x + 1] = calcY(p01);
            yRow1[x] = calcY(p10);
            yRow1[x + 1] = calcY(p11);

            const int bSum = static_cast<int>((p00 & 0xFFu) + (p01 & 0xFFu) + (p10 & 0xFFu) + (p11 & 0xFFu));
            const int gSum = static_cast<int>(((p00 >> 8) & 0xFFu) + ((p01 >> 8) & 0xFFu) +
                                              ((p10 >> 8) & 0xFFu) + ((p11 >> 8) & 0xFFu));
            const int rSum = static_cast<int>(((p00 >> 16) & 0xFFu) + ((p01 >> 16) & 0xFFu) +
                                              ((p10 >> 16) & 0xFFu) + ((p11 >> 16) & 0xFFu));
            const int r = (rSum + 2) >> 2;
            const int g = (gSum + 2) >> 2;
            const int b = (bSum + 2) >> 2;
            // BT.709 studio range chroma
            const int u = std::clamp(((-26 * r - 86 * g + 112 * b + 128) >> 8) + 128, 16, 240);
            const int v = std::clamp(((112 * r - 102 * g - 10 * b + 128) >> 8) + 128, 16, 240);
            uvRow[x] = static_cast<std::uint8_t>(u);
            uvRow[x + 1] = static_cast<std::uint8_t>(v);
        }
    }
}

enum class CaptureStatus { updated, unchanged, resized, failed };

// Persistent GDI StretchBlt fallback (single reused target-size DIB, zero per-frame allocation).
class GdiDisplayCapturer {
  public:
    ~GdiDisplayCapturer() { reset(); }

    void configure(const RemoteHost::Display& display, int targetWidth, int targetHeight) {
        reset();
        display_ = display;
        width_ = targetWidth;
        height_ = targetHeight;
        screenDc_ = GetDC(nullptr);
        if (!screenDc_) throw WireError("无法获取 Windows 桌面上下文");
        memDc_ = CreateCompatibleDC(screenDc_);
        if (!memDc_) throw WireError("无法创建桌面缓冲上下文");

        BITMAPINFO info{};
        info.bmiHeader.biSize = sizeof(BITMAPINFOHEADER);
        info.bmiHeader.biWidth = width_;
        info.bmiHeader.biHeight = -height_;
        info.bmiHeader.biPlanes = 1;
        info.bmiHeader.biBitCount = 32;
        info.bmiHeader.biCompression = BI_RGB;
        bitmap_ = CreateDIBSection(screenDc_, &info, DIB_RGB_COLORS, &bits_, nullptr, 0);
        if (!bitmap_ || !bits_) throw WireError("无法分配桌面画面缓冲");
        oldBitmap_ = SelectObject(memDc_, bitmap_);
        SetStretchBltMode(memDc_, COLORONCOLOR);
    }

    CaptureStatus capture(std::vector<std::uint8_t>& nv12Out, bool forceKey) {
        if (!screenDc_ || !memDc_ || !bits_) return CaptureStatus::failed;
        const bool copied = (width_ == display_.width && height_ == display_.height)
            ? (BitBlt(memDc_, 0, 0, width_, height_, screenDc_, display_.x, display_.y, SRCCOPY) != FALSE)
            : (StretchBlt(memDc_, 0, 0, width_, height_, screenDc_,
                          display_.x, display_.y, display_.width, display_.height, SRCCOPY) != FALSE);
        if (!copied || !GdiFlush()) return CaptureStatus::failed;
        const auto* pixels = static_cast<const std::uint32_t*>(bits_);
        const auto count = static_cast<std::size_t>(width_) * height_;
        if (!forceKey && previous_.size() == count &&
            std::memcmp(previous_.data(), pixels, count * sizeof(*pixels)) == 0) {
            return CaptureStatus::unchanged;
        }
        convertBgraToNv12BT709(pixels, width_, height_, nv12Out);
        previous_.assign(pixels, pixels + count);
        return CaptureStatus::updated;
    }

    void reset() {
        if (memDc_ && oldBitmap_) {
            SelectObject(memDc_, oldBitmap_);
            oldBitmap_ = nullptr;
        }
        if (bitmap_) {
            DeleteObject(bitmap_);
            bitmap_ = nullptr;
        }
        if (memDc_) {
            DeleteDC(memDc_);
            memDc_ = nullptr;
        }
        if (screenDc_) {
            ReleaseDC(nullptr, screenDc_);
            screenDc_ = nullptr;
        }
        bits_ = nullptr;
        std::vector<std::uint32_t>().swap(previous_);
    }

  private:
    RemoteHost::Display display_{};
    int width_ = 0;
    int height_ = 0;
    HDC screenDc_ = nullptr;
    HDC memDc_ = nullptr;
    HBITMAP bitmap_ = nullptr;
    HGDIOBJ oldBitmap_ = nullptr;
    void* bits_ = nullptr;
    std::vector<std::uint32_t> previous_;
};

// GPU-accelerated DXGI Desktop Duplication + D3D11 VideoProcessor BGRA -> NV12 downscale.
class DxgiDisplayCapturer {
  public:
    ~DxgiDisplayCapturer() { reset(); }

    bool configure(const RemoteHost::Display& display, int targetWidth, int targetHeight) {
        reset();
        srcWidth_ = display.width;
        srcHeight_ = display.height;
        dstWidth_ = targetWidth;
        dstHeight_ = targetHeight;

        Com<IDXGIFactory1> factory;
        if (FAILED(CreateDXGIFactory1(IID_PPV_ARGS(factory.put())))) return false;

        Com<IDXGIAdapter1> matchedAdapter;
        Com<IDXGIOutput> matchedOutput;
        for (UINT a = 0; ; ++a) {
            Com<IDXGIAdapter1> adapter;
            if (factory->EnumAdapters1(a, adapter.put()) == DXGI_ERROR_NOT_FOUND) break;
            for (UINT o = 0; ; ++o) {
                Com<IDXGIOutput> output;
                if (adapter->EnumOutputs(o, output.put()) == DXGI_ERROR_NOT_FOUND) break;
                DXGI_OUTPUT_DESC desc{};
                if (FAILED(output->GetDesc(&desc))) continue;
                const bool sameDevice = !display.deviceName.empty() &&
                                        std::wstring_view(desc.DeviceName) == display.deviceName;
                const bool sameRect = desc.DesktopCoordinates.left == display.x &&
                                      desc.DesktopCoordinates.top == display.y &&
                                      (desc.DesktopCoordinates.right - desc.DesktopCoordinates.left) == display.width &&
                                      (desc.DesktopCoordinates.bottom - desc.DesktopCoordinates.top) == display.height;
                if (sameDevice || sameRect) {
                    if (desc.Rotation != DXGI_MODE_ROTATION_IDENTITY &&
                        desc.Rotation != DXGI_MODE_ROTATION_UNSPECIFIED) {
                        return false;
                    }
                    matchedAdapter.ptr = adapter.ptr;
                    adapter.ptr = nullptr;
                    matchedOutput.ptr = output.ptr;
                    output.ptr = nullptr;
                    break;
                }
            }
            if (matchedOutput) break;
        }
        if (!matchedAdapter || !matchedOutput) return false;

        const D3D_FEATURE_LEVEL levels[] = {
            D3D_FEATURE_LEVEL_11_1, D3D_FEATURE_LEVEL_11_0,
            D3D_FEATURE_LEVEL_10_1, D3D_FEATURE_LEVEL_10_0,
        };
        const UINT flags = D3D11_CREATE_DEVICE_BGRA_SUPPORT | D3D11_CREATE_DEVICE_VIDEO_SUPPORT;
        if (FAILED(D3D11CreateDevice(matchedAdapter.ptr, D3D_DRIVER_TYPE_UNKNOWN, nullptr, flags,
                                     levels, static_cast<UINT>(std::size(levels)), D3D11_SDK_VERSION,
                                     device_.put(), nullptr, context_.put()))) {
            reset();
            return false;
        }
        Com<ID3D10Multithread> mt;
        if (SUCCEEDED(device_->QueryInterface(IID_PPV_ARGS(mt.put())))) {
            mt->SetMultithreadProtected(TRUE);
        }

        Com<IDXGIOutput1> output1;
        if (FAILED(matchedOutput->QueryInterface(IID_PPV_ARGS(output1.put()))) ||
            FAILED(output1->DuplicateOutput(device_.ptr, duplication_.put()))) {
            reset();
            return false;
        }

        return configureProcessor();
    }

    bool openWindow(std::uint32_t id, const RemoteQualityConfig& quality,
                    int& width, int& height, int& targetWidth, int& targetHeight) {
        reset();
        callback_ = RemoteHost::windowCapture.load();
        if (!callback_) return false;
        const UINT flags = D3D11_CREATE_DEVICE_BGRA_SUPPORT | D3D11_CREATE_DEVICE_VIDEO_SUPPORT;
        if (FAILED(D3D11CreateDevice(nullptr, D3D_DRIVER_TYPE_HARDWARE, nullptr, flags, nullptr, 0,
                                     D3D11_SDK_VERSION, device_.put(), nullptr, context_.put()))) return false;
        Com<ID3D10Multithread> mt;
        if (SUCCEEDED(device_->QueryInterface(IID_PPV_ARGS(mt.put())))) mt->SetMultithreadProtected(TRUE);
        Com<IDXGIDevice> dxgi;
        if (FAILED(device_->QueryInterface(IID_PPV_ARGS(dxgi.put())))) return false;
        void* unused = nullptr;
        if (callback_(0, reinterpret_cast<void*>(static_cast<std::uintptr_t>(id)), dxgi.ptr,
                      &capture_, &unused, &width, &height) != 1 || !capture_ ||
            width < 2 || height < 2 || width > 16384 || height > 16384) return false;
        srcWidth_ = width;
        srcHeight_ = height;
        const auto size = quality.pixelSize(width, height);
        dstWidth_ = targetWidth = size.first;
        dstHeight_ = targetHeight = size.second;
        return configureProcessor();
    }

    bool configureProcessor() {
        if (FAILED(device_->QueryInterface(IID_PPV_ARGS(videoDevice_.put()))) ||
            FAILED(context_->QueryInterface(IID_PPV_ARGS(videoContext_.put())))) {
            reset();
            return false;
        }

        D3D11_VIDEO_PROCESSOR_CONTENT_DESC vpDesc{};
        vpDesc.InputFrameFormat = D3D11_VIDEO_FRAME_FORMAT_PROGRESSIVE;
        vpDesc.InputWidth = static_cast<UINT>(srcWidth_);
        vpDesc.InputHeight = static_cast<UINT>(srcHeight_);
        vpDesc.OutputWidth = static_cast<UINT>(dstWidth_);
        vpDesc.OutputHeight = static_cast<UINT>(dstHeight_);
        vpDesc.Usage = D3D11_VIDEO_USAGE_PLAYBACK_NORMAL;
        if (FAILED(videoDevice_->CreateVideoProcessorEnumerator(&vpDesc, vpEnum_.put())) ||
            FAILED(videoDevice_->CreateVideoProcessor(vpEnum_.ptr, 0, videoProcessor_.put()))) {
            reset();
            return false;
        }

        D3D11_VIDEO_PROCESSOR_COLOR_SPACE inCs{};
        inCs.Usage = 0;
        inCs.RGB_Range = 0;      // Full range RGB (0-255)
        inCs.YCbCr_Matrix = 1;   // BT.709
        inCs.Nominal_Range = 2;  // 0-255
        videoContext_->VideoProcessorSetStreamColorSpace(videoProcessor_.ptr, 0, &inCs);

        D3D11_VIDEO_PROCESSOR_COLOR_SPACE outCs{};
        outCs.Usage = 0;
        outCs.RGB_Range = 0;
        outCs.YCbCr_Matrix = 1;  // BT.709
        outCs.Nominal_Range = 1; // Studio 16-235
        videoContext_->VideoProcessorSetOutputColorSpace(videoProcessor_.ptr, &outCs);

        D3D11_TEXTURE2D_DESC bgraDesc{};
        bgraDesc.Width = static_cast<UINT>(srcWidth_);
        bgraDesc.Height = static_cast<UINT>(srcHeight_);
        bgraDesc.MipLevels = 1;
        bgraDesc.ArraySize = 1;
        bgraDesc.Format = DXGI_FORMAT_B8G8R8A8_UNORM;
        bgraDesc.SampleDesc.Count = 1;
        bgraDesc.Usage = D3D11_USAGE_DEFAULT;
        bgraDesc.BindFlags = D3D11_BIND_RENDER_TARGET;
        if (FAILED(device_->CreateTexture2D(&bgraDesc, nullptr, inputCopy_.put()))) {
            reset();
            return false;
        }

        D3D11_VIDEO_PROCESSOR_INPUT_VIEW_DESC inViewDesc{};
        inViewDesc.FourCC = 0;
        inViewDesc.ViewDimension = D3D11_VPIV_DIMENSION_TEXTURE2D;
        inViewDesc.Texture2D.MipSlice = 0;
        inViewDesc.Texture2D.ArraySlice = 0;
        if (FAILED(videoDevice_->CreateVideoProcessorInputView(
                inputCopy_.ptr, vpEnum_.ptr, &inViewDesc, inputView_.put()))) {
            reset();
            return false;
        }

        D3D11_TEXTURE2D_DESC nv12Desc{};
        nv12Desc.Width = static_cast<UINT>(dstWidth_);
        nv12Desc.Height = static_cast<UINT>(dstHeight_);
        nv12Desc.MipLevels = 1;
        nv12Desc.ArraySize = 1;
        nv12Desc.Format = DXGI_FORMAT_NV12;
        nv12Desc.SampleDesc.Count = 1;
        nv12Desc.Usage = D3D11_USAGE_DEFAULT;
        nv12Desc.BindFlags = D3D11_BIND_RENDER_TARGET;
        if (FAILED(device_->CreateTexture2D(&nv12Desc, nullptr, nv12Output_.put()))) {
            reset();
            return false;
        }

        D3D11_VIDEO_PROCESSOR_OUTPUT_VIEW_DESC outViewDesc{};
        outViewDesc.ViewDimension = D3D11_VPOV_DIMENSION_TEXTURE2D;
        outViewDesc.Texture2D.MipSlice = 0;
        if (FAILED(videoDevice_->CreateVideoProcessorOutputView(
                nv12Output_.ptr, vpEnum_.ptr, &outViewDesc, outputView_.put()))) {
            reset();
            return false;
        }

        nv12Desc.Usage = D3D11_USAGE_STAGING;
        nv12Desc.BindFlags = 0;
        nv12Desc.CPUAccessFlags = D3D11_CPU_ACCESS_READ;
        if (FAILED(device_->CreateTexture2D(&nv12Desc, nullptr, nv12Staging_.put()))) {
            reset();
            return false;
        }

        RECT srcRect{0, 0, srcWidth_, srcHeight_};
        RECT dstRect{0, 0, dstWidth_, dstHeight_};
        videoContext_->VideoProcessorSetStreamSourceRect(videoProcessor_.ptr, 0, TRUE, &srcRect);
        videoContext_->VideoProcessorSetStreamDestRect(videoProcessor_.ptr, 0, TRUE, &dstRect);
        videoContext_->VideoProcessorSetOutputTargetRect(videoProcessor_.ptr, TRUE, &dstRect);
        return true;
    }

    CaptureStatus acquire(UINT timeoutMs, std::vector<std::uint8_t>& nv12Out) {
        if (!duplication_) return CaptureStatus::failed;
        DXGI_OUTDUPL_FRAME_INFO frameInfo{};
        Com<IDXGIResource> resource;
        const HRESULT hr = duplication_->AcquireNextFrame(timeoutMs, &frameInfo, resource.put());
        if (hr == DXGI_ERROR_WAIT_TIMEOUT) return CaptureStatus::unchanged;
        if (FAILED(hr)) return CaptureStatus::failed;

        Com<ID3D11Texture2D> desktopTex;
        const bool gotTex = SUCCEEDED(resource->QueryInterface(IID_PPV_ARGS(desktopTex.put())));
        if (gotTex) {
            D3D11_TEXTURE2D_DESC desc{};
            desktopTex->GetDesc(&desc);
            if (static_cast<int>(desc.Width) != srcWidth_ ||
                static_cast<int>(desc.Height) != srcHeight_ ||
                desc.Format != DXGI_FORMAT_B8G8R8A8_UNORM) {
                duplication_->ReleaseFrame();
                return CaptureStatus::failed;
            }
            context_->CopyResource(inputCopy_.ptr, desktopTex.ptr);
        }
        duplication_->ReleaseFrame();
        if (!gotTex) return CaptureStatus::failed;

        return convertFrame(nv12Out);
    }

    CaptureStatus acquireWindow(Bytes& nv12Out) {
        void* raw = nullptr;
        int width = 0, height = 0;
        const int result = callback_(1, nullptr, nullptr, &capture_, &raw, &width, &height);
        Com<ID3D11Texture2D> texture;
        texture.ptr = static_cast<ID3D11Texture2D*>(raw);
        if (result == 0) return CaptureStatus::unchanged;
        if (result < 0 || !texture) return CaptureStatus::failed;
        if (width != srcWidth_ || height != srcHeight_) return CaptureStatus::resized;
        D3D11_TEXTURE2D_DESC desc{};
        texture->GetDesc(&desc);
        if (desc.Width != static_cast<UINT>(width) || desc.Height != static_cast<UINT>(height) ||
            desc.Format != DXGI_FORMAT_B8G8R8A8_UNORM) return CaptureStatus::failed;
        context_->CopyResource(inputCopy_.ptr, texture.ptr);
        return convertFrame(nv12Out);
    }

    CaptureStatus convertFrame(Bytes& nv12Out) {
        D3D11_VIDEO_PROCESSOR_STREAM stream{};
        stream.Enable = TRUE;
        stream.pInputSurface = inputView_.ptr;
        if (FAILED(videoContext_->VideoProcessorBlt(videoProcessor_.ptr, outputView_.ptr, 0, 1, &stream))) {
            return CaptureStatus::failed;
        }
        context_->CopyResource(nv12Staging_.ptr, nv12Output_.ptr);

        D3D11_MAPPED_SUBRESOURCE mapped{};
        if (FAILED(context_->Map(nv12Staging_.ptr, 0, D3D11_MAP_READ, 0, &mapped))) {
            return CaptureStatus::failed;
        }
        const std::size_t ySize = static_cast<std::size_t>(dstWidth_) * dstHeight_;
        nv12Out.resize(ySize + ySize / 2);
        const auto* srcBytes = static_cast<const std::uint8_t*>(mapped.pData);
        for (int row = 0; row < dstHeight_; ++row) {
            std::memcpy(nv12Out.data() + static_cast<std::size_t>(row) * dstWidth_,
                        srcBytes + static_cast<std::size_t>(row) * mapped.RowPitch,
                        static_cast<std::size_t>(dstWidth_));
        }
        const auto* srcUv = srcBytes + static_cast<std::size_t>(dstHeight_) * mapped.RowPitch;
        auto* dstUv = nv12Out.data() + ySize;
        for (int row = 0; row < dstHeight_ / 2; ++row) {
            std::memcpy(dstUv + static_cast<std::size_t>(row) * dstWidth_,
                        srcUv + static_cast<std::size_t>(row) * mapped.RowPitch,
                        static_cast<std::size_t>(dstWidth_));
        }
        context_->Unmap(nv12Staging_.ptr, 0);
        return CaptureStatus::updated;
    }

    void reset() {
        if (capture_) {
            void* unused = nullptr;
            int width = 0, height = 0;
            callback_(2, nullptr, nullptr, &capture_, &unused, &width, &height);
            capture_ = nullptr;
        }
        nv12Staging_.reset();
        outputView_.reset();
        nv12Output_.reset();
        inputView_.reset();
        inputCopy_.reset();
        videoProcessor_.reset();
        vpEnum_.reset();
        duplication_.reset();
        videoContext_.reset();
        videoDevice_.reset();
        context_.reset();
        device_.reset();
    }

    bool ready() const { return static_cast<bool>(duplication_); }

  private:
    DfwWindowCapture callback_ = nullptr;
    void* capture_ = nullptr;
    int srcWidth_ = 0;
    int srcHeight_ = 0;
    int dstWidth_ = 0;
    int dstHeight_ = 0;
    Com<ID3D11Device> device_;
    Com<ID3D11DeviceContext> context_;
    Com<ID3D11VideoDevice> videoDevice_;
    Com<ID3D11VideoContext> videoContext_;
    Com<IDXGIOutputDuplication> duplication_;
    Com<ID3D11VideoProcessorEnumerator> vpEnum_;
    Com<ID3D11VideoProcessor> videoProcessor_;
    Com<ID3D11Texture2D> inputCopy_;
    Com<ID3D11VideoProcessorInputView> inputView_;
    Com<ID3D11Texture2D> nv12Output_;
    Com<ID3D11VideoProcessorOutputView> outputView_;
    Com<ID3D11Texture2D> nv12Staging_;
};

class H264Encoder {
  public:
    ~H264Encoder() { reset(); }

    void reset() {
        if (transform_) {
            transform_->ProcessMessage(MFT_MESSAGE_NOTIFY_END_OF_STREAM, 0);
            transform_->ProcessMessage(MFT_MESSAGE_COMMAND_FLUSH, 0);
        }
        eventGen_.reset();
        codecApi_.reset();
        transform_.reset();
        inputType_.reset();
        outputType_.reset();
        fallbackSps_.clear();
        fallbackPps_.clear();
        async_ = false;
        hardware_ = false;
        pendingInputRequests_ = 0;
        width_ = height_ = fps_ = 0;
        inputStreamId_ = outputStreamId_ = 0;
    }

    bool isHardware() const { return hardware_; }

    void configure(int width, int height, int fps, int bitrate, bool preferHardware = true) {
        reset();
        width_ = width;
        height_ = height;
        fps_ = std::max(1, fps);

        // Prefer Hardware H.264 MFT (NVENC / QuickSync / AMF); fall back to inbox CMSH264EncoderMFT.
        if (preferHardware && tryConfigureHardware(width, height, fps_, bitrate)) {
            hardware_ = true;
            return;
        }
        reset();
        width_ = width;
        height_ = height;
        fps_ = std::max(1, fps);
        configureTransform(nullptr, width, height, fps_, bitrate, false);
        hardware_ = false;
    }

    std::optional<EncodedH264Payload> encode(const std::vector<std::uint8_t>& nv12,
                                             std::int64_t sampleTime100ns,
                                             bool forceKeyFrame,
                                             const std::atomic<bool>& stopRequested) {
        if (!transform_) return std::nullopt;
        if (forceKeyFrame && codecApi_) {
            VARIANT var{};
            VariantInit(&var);
            var.vt = VT_UI4;
            var.ulVal = 1;
            codecApi_->SetValue(&CODECAPI_AVEncVideoForceKeyFrame, &var);
        }

        Com<IMFSample> input;
        Com<IMFMediaBuffer> inputBuffer;
        checked(MFCreateSample(input.put()), "无法创建 H.264 输入帧");
        checked(MFCreateMemoryBuffer(static_cast<DWORD>(nv12.size()), inputBuffer.put()), "无法创建 H.264 输入缓冲");
        BYTE* bytes = nullptr;
        checked(inputBuffer->Lock(&bytes, nullptr, nullptr), "无法写入 H.264 输入缓冲");
        std::memcpy(bytes, nv12.data(), nv12.size());
        inputBuffer->Unlock();
        checked(inputBuffer->SetCurrentLength(static_cast<DWORD>(nv12.size())), "无法设置 H.264 输入长度");
        checked(input->AddBuffer(inputBuffer.ptr), "无法绑定 H.264 输入缓冲");
        checked(input->SetSampleTime(sampleTime100ns), "无法设置 H.264 时间戳");
        checked(input->SetSampleDuration(10'000'000LL / std::max(1, fps_)), "无法设置 H.264 帧时长");

        if (async_) {
            return encodeAsync(input.ptr, stopRequested);
        }
        return encodeSync(input.ptr);
    }

  private:
    bool tryConfigureHardware(int width, int height, int fps, int bitrate) {
        MFT_REGISTER_TYPE_INFO inInfo{MFMediaType_Video, MFVideoFormat_NV12};
        MFT_REGISTER_TYPE_INFO outInfo{MFMediaType_Video, MFVideoFormat_H264};
        IMFActivate** activates = nullptr;
        UINT32 count = 0;
        const HRESULT hr = MFTEnumEx(
            MFT_CATEGORY_VIDEO_ENCODER,
            MFT_ENUM_FLAG_HARDWARE | MFT_ENUM_FLAG_SORTANDFILTER,
            &inInfo, &outInfo, &activates, &count);
        if (FAILED(hr) || count == 0 || !activates) return false;

        bool configured = false;
        for (UINT32 i = 0; i < count && !configured; ++i) {
            if (!activates[i]) continue;
            Com<IMFTransform> candidate;
            if (SUCCEEDED(activates[i]->ActivateObject(IID_PPV_ARGS(candidate.put())))) {
                try {
                    configureTransform(candidate.ptr, width, height, fps, bitrate, true);
                    configured = true;
                } catch (...) {
                    reset();
                    width_ = width;
                    height_ = height;
                    fps_ = fps;
                }
            }
        }
        for (UINT32 i = 0; i < count; ++i) {
            if (activates[i]) activates[i]->Release();
        }
        CoTaskMemFree(activates);
        return configured;
    }

    void configureTransform(IMFTransform* existing, int width, int height, int fps, int bitrate,
                            bool allowAsync) {
        if (existing) {
            existing->AddRef();
            transform_.ptr = existing;
        } else {
            checked(CoCreateInstance(CLSID_CMSH264EncoderMFT, nullptr, CLSCTX_INPROC_SERVER,
                                     IID_PPV_ARGS(transform_.put())),
                    "无法创建 Windows H.264 编码器");
        }

        Com<IMFAttributes> attrs;
        if (SUCCEEDED(transform_->GetAttributes(attrs.put()))) {
            UINT32 isAsync = 0;
            if (SUCCEEDED(attrs->GetUINT32(MF_TRANSFORM_ASYNC, &isAsync)) && isAsync) {
                if (!allowAsync) throw WireError("不支持异步编码器");
                checked(attrs->SetUINT32(MF_TRANSFORM_ASYNC_UNLOCK, TRUE), "无法解锁硬件编码器");
                checked(transform_->QueryInterface(IID_PPV_ARGS(eventGen_.put())), "无法获取硬件编码器事件通道");
                async_ = true;
            }
            attrs->SetUINT32(MF_LOW_LATENCY, TRUE);
        }

        DWORD inId = 0, outId = 0;
        if (SUCCEEDED(transform_->GetStreamIDs(1, &inId, 1, &outId))) {
            inputStreamId_ = inId;
            outputStreamId_ = outId;
        } else {
            inputStreamId_ = 0;
            outputStreamId_ = 0;
        }

        // Media Foundation H.264 MFTs require SetOutputType BEFORE SetInputType.
        checked(MFCreateMediaType(outputType_.put()), "无法创建 H.264 输出类型");
        checked(outputType_->SetGUID(MF_MT_MAJOR_TYPE, MFMediaType_Video), "无法设置视频输出类型");
        checked(outputType_->SetGUID(MF_MT_SUBTYPE, MFVideoFormat_H264), "无法设置 H.264 输出格式");
        checked(MFSetAttributeSize(outputType_.ptr, MF_MT_FRAME_SIZE,
                                   static_cast<UINT32>(width), static_cast<UINT32>(height)),
                "无法设置输出尺寸");
        checked(MFSetAttributeRatio(outputType_.ptr, MF_MT_FRAME_RATE, static_cast<UINT32>(fps), 1),
                "无法设置输出帧率");
        checked(MFSetAttributeRatio(outputType_.ptr, MF_MT_PIXEL_ASPECT_RATIO, 1, 1),
                "无法设置输出像素比");
        checked(outputType_->SetUINT32(MF_MT_AVG_BITRATE, static_cast<UINT32>(bitrate)),
                "无法设置 H.264 码率");
        checked(outputType_->SetUINT32(MF_MT_INTERLACE_MODE, MFVideoInterlace_Progressive),
                "无法设置输出隔行模式");
        outputType_->SetUINT32(MF_MT_MPEG2_PROFILE, eAVEncH264VProfile_Main);
        checked(transform_->SetOutputType(outputStreamId_, outputType_.ptr, 0),
                "无法设置 H.264 输出类型");

        checked(MFCreateMediaType(inputType_.put()), "无法创建 H.264 输入类型");
        checked(inputType_->SetGUID(MF_MT_MAJOR_TYPE, MFMediaType_Video), "无法设置视频输入类型");
        checked(inputType_->SetGUID(MF_MT_SUBTYPE, MFVideoFormat_NV12), "无法设置 H.264 输入格式");
        checked(MFSetAttributeSize(inputType_.ptr, MF_MT_FRAME_SIZE,
                                   static_cast<UINT32>(width), static_cast<UINT32>(height)),
                "无法设置输入尺寸");
        checked(MFSetAttributeRatio(inputType_.ptr, MF_MT_FRAME_RATE, static_cast<UINT32>(fps), 1),
                "无法设置输入帧率");
        checked(MFSetAttributeRatio(inputType_.ptr, MF_MT_PIXEL_ASPECT_RATIO, 1, 1),
                "无法设置输入像素比");
        checked(inputType_->SetUINT32(MF_MT_INTERLACE_MODE, MFVideoInterlace_Progressive),
                "无法设置输入隔行模式");
        inputType_->SetUINT32(MF_MT_DEFAULT_STRIDE, static_cast<UINT32>(width));
        checked(transform_->SetInputType(inputStreamId_, inputType_.ptr, 0),
                "无法设置 H.264 输入类型");

        static constexpr IID kIidICodecAPI = {
            0x901db4c7, 0x31ce, 0x41a2, {0x85, 0xdc, 0x8f, 0xa0, 0xbf, 0x41, 0xb8, 0xda}};
        if (SUCCEEDED(transform_->QueryInterface(kIidICodecAPI, reinterpret_cast<void**>(codecApi_.put())))) {
            auto setBool = [&](const GUID& key, bool val) {
                VARIANT v{};
                VariantInit(&v);
                v.vt = VT_BOOL;
                v.boolVal = val ? VARIANT_TRUE : VARIANT_FALSE;
                codecApi_->SetValue(&key, &v);
            };
            auto setU32 = [&](const GUID& key, UINT32 val) {
                VARIANT v{};
                VariantInit(&v);
                v.vt = VT_UI4;
                v.ulVal = val;
                codecApi_->SetValue(&key, &v);
            };
            setBool(CODECAPI_AVEncCommonLowLatency, true);
            setU32(CODECAPI_AVEncMPVDefaultBPictureCount, 0);
            setU32(CODECAPI_AVEncMPVGOPSize, static_cast<UINT32>(fps * 4));
            setU32(CODECAPI_AVEncCommonMeanBitRate, static_cast<UINT32>(bitrate));
        }

        extractSequenceHeaderFromOutputType();
        checked(transform_->ProcessMessage(MFT_MESSAGE_NOTIFY_BEGIN_STREAMING, 0), "无法启动 H.264 编码器");
        checked(transform_->ProcessMessage(MFT_MESSAGE_NOTIFY_START_OF_STREAM, 0), "无法开始 H.264 编码流");
    }

    void extractSequenceHeaderFromOutputType() {
        Com<IMFMediaType> current;
        if (FAILED(transform_->GetOutputCurrentType(outputStreamId_, current.put())) || !current) return;
        UINT32 blobLen = 0;
        if (FAILED(current->GetBlobSize(MF_MT_MPEG_SEQUENCE_HEADER, &blobLen)) ||
            blobLen == 0 || blobLen > 65536) {
            return;
        }
        Bytes blob(blobLen);
        if (FAILED(current->GetBlob(MF_MT_MPEG_SEQUENCE_HEADER, blob.data(), blobLen, &blobLen))) return;
        if (const auto parsed = convertAnnexBToAvcc(blob)) {
            if (!parsed->sps.empty()) fallbackSps_ = parsed->sps;
            if (!parsed->pps.empty()) fallbackPps_ = parsed->pps;
        }
    }

    std::optional<EncodedH264Payload> drainOneOutput() {
        MFT_OUTPUT_STREAM_INFO info{};
        checked(transform_->GetOutputStreamInfo(outputStreamId_, &info), "无法读取 H.264 输出信息");
        const bool providesSamples = (info.dwFlags &
            (MFT_OUTPUT_STREAM_PROVIDES_SAMPLES | MFT_OUTPUT_STREAM_CAN_PROVIDE_SAMPLES)) != 0;
        Com<IMFSample> output;
        Com<IMFMediaBuffer> outputBuffer;
        if (!providesSamples) {
            checked(MFCreateSample(output.put()), "无法创建 H.264 输出帧");
            const DWORD allocSize = std::max<DWORD>(
                info.cbSize, static_cast<DWORD>(std::max(width_ * height_, 256 * 1024)));
            checked(MFCreateMemoryBuffer(allocSize, outputBuffer.put()), "无法创建 H.264 输出缓冲");
            checked(output->AddBuffer(outputBuffer.ptr), "无法绑定 H.264 输出缓冲");
        }
        MFT_OUTPUT_DATA_BUFFER data{};
        data.dwStreamID = outputStreamId_;
        data.pSample = output.ptr;
        DWORD status = 0;
        const HRESULT result = transform_->ProcessOutput(0, 1, &data, &status);
        if (data.pEvents) data.pEvents->Release();
        if (result == MF_E_TRANSFORM_NEED_MORE_INPUT) return std::nullopt;
        if (result == MF_E_TRANSFORM_STREAM_CHANGE) {
            Com<IMFMediaType> nextOut;
            if (SUCCEEDED(transform_->GetOutputAvailableType(outputStreamId_, 0, nextOut.put())) && nextOut) {
                (void)transform_->SetOutputType(outputStreamId_, nextOut.ptr, 0);
            }
            extractSequenceHeaderFromOutputType();
            return std::nullopt;
        }
        checked(result, "H.264 编码输出失败");
        if (!data.pSample) return std::nullopt;

        Com<IMFMediaBuffer> buffer;
        const HRESULT bufHr = data.pSample->ConvertToContiguousBuffer(buffer.put());
        if (providesSamples) data.pSample->Release();
        checked(bufHr, "无法读取 H.264 输出缓冲");

        BYTE* encoded = nullptr;
        DWORD length = 0;
        checked(buffer->Lock(&encoded, nullptr, &length), "无法锁定 H.264 输出缓冲");
        Bytes bytesOut(encoded, encoded + length);
        buffer->Unlock();

        auto parsed = convertAnnexBToAvcc(bytesOut);
        if (!parsed) return std::nullopt;
        if (!parsed->sps.empty()) fallbackSps_ = parsed->sps;
        if (!parsed->pps.empty()) fallbackPps_ = parsed->pps;
        if (parsed->keyFrame) {
            if (parsed->sps.empty()) parsed->sps = fallbackSps_;
            if (parsed->pps.empty()) parsed->pps = fallbackPps_;
        }
        if (parsed->avcc.empty()) return std::nullopt;
        return parsed;
    }

    std::optional<EncodedH264Payload> encodeSync(IMFSample* input) {
        HRESULT hr = transform_->ProcessInput(inputStreamId_, input, 0);
        if (hr == MF_E_NOTACCEPTING) {
            (void)drainOneOutput();
            hr = transform_->ProcessInput(inputStreamId_, input, 0);
        }
        checked(hr, "H.264 编码输入失败");
        std::optional<EncodedH264Payload> latest;
        for (int pass = 0; pass < 4; ++pass) {
            auto out = drainOneOutput();
            if (!out) break;
            latest = std::move(out);
        }
        return latest;
    }

    std::optional<EncodedH264Payload> encodeAsync(IMFSample* input,
                                                  const std::atomic<bool>& stopRequested) {
        const auto deadline = std::chrono::steady_clock::now() + std::chrono::milliseconds(500);
        bool inputFed = false;
        if (pendingInputRequests_ > 0) {
            checked(transform_->ProcessInput(inputStreamId_, input, 0), "硬件 H.264 编码输入失败");
            --pendingInputRequests_;
            inputFed = true;
        }
        while (!stopRequested.load() && std::chrono::steady_clock::now() < deadline) {
            Com<IMFMediaEvent> event;
            const HRESULT hr = eventGen_->GetEvent(MF_EVENT_FLAG_NO_WAIT, event.put());
            if (hr == MF_E_NO_EVENTS_AVAILABLE) {
                std::this_thread::sleep_for(std::chrono::milliseconds(1));
                continue;
            }
            checked(hr, "硬件 H.264 编码器事件失败");
            MediaEventType type = MEUnknown;
            checked(event->GetType(&type), "无法读取硬件编码器事件类型");
            if (type == METransformNeedInput) {
                if (!inputFed) {
                    checked(transform_->ProcessInput(inputStreamId_, input, 0), "硬件 H.264 编码输入失败");
                    inputFed = true;
                } else {
                    ++pendingInputRequests_;
                }
            } else if (type == METransformHaveOutput) {
                auto out = drainOneOutput();
                if (out) return out;
            } else if (type == MEError) {
                HRESULT status = E_FAIL;
                event->GetStatus(&status);
                checked(FAILED(status) ? status : E_FAIL, "硬件 H.264 编码器错误");
            }
        }
        return std::nullopt;
    }

    Com<IMFTransform> transform_;
    Com<IMFMediaType> inputType_;
    Com<IMFMediaType> outputType_;
    Com<ICodecAPI> codecApi_;
    Com<IMFMediaEventGenerator> eventGen_;
    Bytes fallbackSps_;
    Bytes fallbackPps_;
    bool async_ = false;
    bool hardware_ = false;
    int pendingInputRequests_ = 0;
    int width_ = 0;
    int height_ = 0;
    int fps_ = 60;
    DWORD inputStreamId_ = 0;
    DWORD outputStreamId_ = 0;
};

const char* currentWindowsCursorKind() {
    auto sysCursor = [](const void* id) -> HCURSOR {
        return LoadCursorW(nullptr, reinterpret_cast<LPCWSTR>(id));
    };
    static const HCURSOR kArrow = sysCursor(IDC_ARROW);
    static const HCURSOR kIBeam = sysCursor(IDC_IBEAM);
    static const HCURSOR kHand = sysCursor(IDC_HAND);
    static const HCURSOR kSizeWE = sysCursor(IDC_SIZEWE);
    static const HCURSOR kSizeNS = sysCursor(IDC_SIZENS);
    static const HCURSOR kCross = sysCursor(IDC_CROSS);

    CURSORINFO ci{};
    ci.cbSize = sizeof(ci);
    if (!GetCursorInfo(&ci) || (ci.flags & CURSOR_SHOWING) == 0) return "arrow";
    if (ci.hCursor == kIBeam) return "iBeam";
    if (ci.hCursor == kHand) return "pointingHand";
    if (ci.hCursor == kSizeWE) return "resizeLeftRight";
    if (ci.hCursor == kSizeNS) return "resizeUpDown";
    if (ci.hCursor == kCross) return "crosshair";
    (void)kArrow;
    return "arrow";
}

INPUT makeAbsoluteMouseMove(int px, int py) {
    const int vLeft = GetSystemMetrics(SM_XVIRTUALSCREEN);
    const int vTop = GetSystemMetrics(SM_YVIRTUALSCREEN);
    const int vWidth = std::max(1, GetSystemMetrics(SM_CXVIRTUALSCREEN));
    const int vHeight = std::max(1, GetSystemMetrics(SM_CYVIRTUALSCREEN));
    const auto abs = mapVirtualScreenToSendInputAbsolute(px, py, vLeft, vTop, vWidth, vHeight);
    INPUT move{};
    move.type = INPUT_MOUSE;
    move.mi.dx = abs.x;
    move.mi.dy = abs.y;
    move.mi.dwFlags = MOUSEEVENTF_MOVE | MOUSEEVENTF_ABSOLUTE | MOUSEEVENTF_VIRTUALDESK;
    return move;
}

INPUT makeScanKeyInput(const WindowsKeyMapping& mapping, bool down) {
    INPUT input{};
    input.type = INPUT_KEYBOARD;
    input.ki.wVk = 0;
    input.ki.wScan = mapping.scan;
    input.ki.dwFlags = KEYEVENTF_SCANCODE;
    if (mapping.extended) input.ki.dwFlags |= KEYEVENTF_EXTENDEDKEY;
    if (!down) input.ki.dwFlags |= KEYEVENTF_KEYUP;
    return input;
}

void tapShortcutKeys(std::initializer_list<WORD> vks) {
    std::vector<INPUT> inputs;
    inputs.reserve(vks.size() * 2);
    for (WORD vk : vks) {
        INPUT down{};
        down.type = INPUT_KEYBOARD;
        down.ki.wVk = vk;
        inputs.push_back(down);
    }
    for (auto it = std::rbegin(vks); it != std::rend(vks); ++it) {
        INPUT up{};
        up.type = INPUT_KEYBOARD;
        up.ki.wVk = *it;
        up.ki.dwFlags = KEYEVENTF_KEYUP;
        inputs.push_back(up);
    }
    if (!inputs.empty()) {
        SendInput(static_cast<UINT>(inputs.size()), inputs.data(), sizeof(INPUT));
    }
}

}  // namespace

RemoteHost::RemoteHost(Send send, InputAllowed inputAllowed, Log log)
    : send_(std::move(send)), inputAllowed_(std::move(inputAllowed)), log_(std::move(log)) {}

RemoteHost::~RemoteHost() {
    stop();
    std::lock_guard lock(listWorkerMutex_);
    if (listWorker_.joinable()) listWorker_.join();
    if (appListWorker_.joinable()) appListWorker_.join();
}

std::string RemoteHost::activeSessionId() const {
    std::lock_guard lock(stateMutex_);
    return sessionID_;
}

void RemoteHost::requestKeyFrame() {
    keyFrameRequested_.store(true);
}

void RemoteHost::stopForPeer(const DeviceId& peer) {
    {
        std::lock_guard lock(stateMutex_);
        catalogs_.erase(peer);
        if (!hasActivePeer_ || activePeer_ != peer) return;
    }
    stop();
}

void RemoteHost::stop() {
    stopRequested_ = true;
    if (captureThread_.joinable()) captureThread_.join();
    releaseInput();
    active_ = false;
    paused_ = false;
    keyFrameRequested_ = true;
    std::lock_guard lock(stateMutex_);
    sessionID_.clear();
    app_.reset();
    window_ = {};
    hasActivePeer_ = false;
    scrollRemainderX_ = 0.0;
    scrollRemainderY_ = 0.0;
}

void RemoteHost::sendControl(const DeviceId& peer, const std::string& type, Json::Object values) {
    if (!send_) return;
    send_(peer, makeRemoteControlPacket(type, std::move(values)), false);
}

void RemoteHost::sendFailure(const DeviceId& peer, const std::string& sessionID,
                             const std::string& message, const std::string& code) {
    sendControl(peer, "failure", {{"sessionID", sessionID}, {"message", message}, {"code", code}});
}

bool RemoteHost::matchesActivePeerAndSession(const DeviceId& peer, const std::string& sessionID) const {
    std::lock_guard lock(stateMutex_);
    return hasActivePeer_ && activePeer_ == peer &&
           !sessionID_.empty() && sameRemoteSessionId(sessionID, sessionID_);
}

void RemoteHost::receiveControlJson(const DeviceId& peer, const std::string& text) {
    const auto json = Json::parse(text);
    if (!json || !json->isObject()) throw WireError("无法读取远程桌面控制包");

    if (const auto* request = json->find("listDisplays")) {
        if (const auto id = stringField(*request, "requestID")) listDisplays(peer, *id);
    } else if (const auto* request = json->find("listApplications")) {
        if (const auto id = stringField(*request, "requestID")) {
            listApplications(peer, *id);
        }
    } else if (const auto* request = json->find("startDesktop")) {
        const auto session = stringField(*request, "sessionID");
        const auto display = uintField(*request, "displayID");
        if (session && display) {
            startDesktop(peer, *session, *display, stringField(*request, "quality").value_or("balanced"));
        }
    } else if (const auto* request = json->find("startVirtualDesktop")) {
        if (const auto session = stringField(*request, "sessionID")) {
            sendFailure(peer, *session, "Windows 端暂不支持新建虚拟显示器，请直接打开物理显示器。",
                        "virtualDisplayUnavailable");
        }
    } else if (const auto* request = json->find("startApplication")) {
        const auto session = stringField(*request, "sessionID");
        const auto id = parseUuid(stringField(*request, "appID").value_or(""));
        if (!session || !parseUuid(*session)) return;
        std::optional<WindowsApp> app;
        {
            std::lock_guard lock(stateMutex_);
            const auto catalog = catalogs_.find(peer);
            if (id && catalog != catalogs_.end()) {
                auto it = catalog->second.find(uuidString(*id));
                if (it != catalog->second.end()) app = it->second;
            }
        }
        if (!app) {
            sendFailure(peer, *session, "应用不在当前 Windows 目录中，请刷新应用列表。");
            return;
        }
        startApp(peer, *session, *app, 0, stringField(*request, "quality").value_or("balanced"));
    } else if (const auto* request = json->find("focusAppWindow")) {
        const auto session = stringField(*request, "sessionID");
        const auto id = uintField(*request, "windowID");
        if (!session || !id || !*id || !matchesActivePeerAndSession(peer, *session)) return;
        std::optional<WindowsApp> app;
        std::string quality;
        {
            std::lock_guard lock(stateMutex_);
            app = app_;
            quality = quality_;
        }
        if (app) startApp(peer, *session, *app, *id, quality);
    } else if (json->find("focusWindow") || json->find("activateOrNewWindow")) {
        const Json* request = json->find("focusWindow");
        if (!request) request = json->find("activateOrNewWindow");
        const auto session = stringField(*request, "sessionID");
        if (!session || !matchesActivePeerAndSession(peer, *session)) return;
        AppWindow window;
        {
            std::lock_guard lock(stateMutex_);
            window = window_;
        }
        if (window.id) activateAppWindow(window);
    } else if (const auto* request = json->find("switchDisplay")) {
        const auto session = stringField(*request, "sessionID");
        const auto display = uintField(*request, "displayID");
        if (session && display) switchDisplay(peer, *session, *display);
    } else if (const auto* request = json->find("updateQuality")) {
        const auto session = stringField(*request, "sessionID");
        const auto quality = stringField(*request, "quality");
        if (session && quality) updateQuality(peer, *session, *quality);
        else keyFrameRequested_ = true;
    } else if (const auto* request = json->find("stop")) {
        if (const auto session = stringField(*request, "sessionID")) stopSession(peer, *session, true);
    } else if (const auto* request = json->find("releaseInput")) {
        const auto session = stringField(*request, "sessionID");
        if (session && matchesActivePeerAndSession(peer, *session)) releaseInput();
    } else if (const auto* request = json->find("setStreamPaused")) {
        const auto session = stringField(*request, "sessionID");
        if (session && matchesActivePeerAndSession(peer, *session)) {
            if (const auto paused = boolField(*request, "paused")) {
                paused_ = *paused;
                if (!*paused) keyFrameRequested_ = true;
            }
        }
    } else if (const auto* request = json->find("requestKeyFrame")) {
        const auto session = stringField(*request, "sessionID");
        if (session && matchesActivePeerAndSession(peer, *session)) keyFrameRequested_ = true;
    } else if (const auto* request = json->find("mouse")) {
        const auto session = stringField(*request, "sessionID");
        if (session && matchesActivePeerAndSession(peer, *session)) handleMouse(*request);
    } else if (const auto* request = json->find("scroll")) {
        const auto session = stringField(*request, "sessionID");
        if (session && matchesActivePeerAndSession(peer, *session)) handleScroll(*request);
    } else if (const auto* request = json->find("key")) {
        const auto session = stringField(*request, "sessionID");
        if (session && matchesActivePeerAndSession(peer, *session)) handleKey(*request);
    } else if (const auto* request = json->find("textCommit")) {
        const auto session = stringField(*request, "sessionID");
        if (session && matchesActivePeerAndSession(peer, *session)) handleText(*request);
    } else if (const auto* request = json->find("systemShortcut")) {
        const auto session = stringField(*request, "sessionID");
        if (session && matchesActivePeerAndSession(peer, *session)) handleSystemShortcut(*request);
    }
}

void RemoteHost::listDisplays(const DeviceId& peer, const std::string& requestID) {
    // Capture display list + preview JPEGs off the Engine thread so network heartbeats never stall.
    std::lock_guard lock(listWorkerMutex_);
    if (listWorker_.joinable()) listWorker_.join();
    listWorker_ = std::thread([this, peer, requestID] {
        const HRESULT com = CoInitializeEx(nullptr, COINIT_MULTITHREADED);
        const bool comInit = SUCCEEDED(com);
        Json::Array items;
        for (const auto& display : enumerateDisplays()) {
            const Bytes preview = captureDisplayPreviewJpeg(display);
            items.emplace_back(displayToJson(display, preview));
        }
        if (comInit) CoUninitialize();
        sendControl(peer, "displays", {{"requestID", requestID}, {"items", Json(std::move(items))}});
    });
}

void RemoteHost::listApplications(const DeviceId& peer, const std::string& requestID) {
    if (!windowCapture.load()) {
        sendFailure(peer, requestID, "这台 Windows 电脑不支持独立窗口采集。");
        return;
    }
    std::lock_guard lock(listWorkerMutex_);
    if (appListWorker_.joinable()) appListWorker_.join();
    {
        std::lock_guard state(stateMutex_);
        catalogs_.try_emplace(peer);
    }
    appListWorker_ = std::thread([this, peer, requestID] {
        const HRESULT com = CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED);
        try {
            WindowsCatalog catalog;
            auto items = listWindowsApps(catalog);
            addAppIcons(items, catalog);
            bool connected = false;
            {
                std::lock_guard lock(stateMutex_);
                if (auto it = catalogs_.find(peer); it != catalogs_.end()) {
                    it->second = std::move(catalog);
                    connected = true;
                }
            }
            if (connected) sendControl(peer, "applications", {{"requestID", requestID}, {"items", std::move(items)}});
        } catch (...) {
            sendFailure(peer, requestID, "无法读取 Windows 应用列表，请刷新后重试。");
        }
        if (SUCCEEDED(com)) CoUninitialize();
    });
}

void RemoteHost::beginSession(const DeviceId& peer, const std::string& sessionID, const std::string& quality) {
    // Cleanly stop any previous stream (notify prior peer if a different peer took over).
    {
        DeviceId prevPeer{};
        std::string prevSession;
        bool hadPrev = false;
        {
            std::lock_guard lock(stateMutex_);
            if (hasActivePeer_ && !sessionID_.empty()) {
                prevPeer = activePeer_;
                prevSession = sessionID_;
                hadPrev = true;
            }
        }
        stop();
        if (hadPrev && (prevPeer != peer || !sameRemoteSessionId(prevSession, sessionID))) {
            sendControl(prevPeer, "stop", {{"sessionID", prevSession}});
        }
    }

    std::lock_guard lock(stateMutex_);
    activePeer_ = peer;
    hasActivePeer_ = true;
    sessionID_ = sessionID;
    quality_ = quality;
}

void RemoteHost::startApp(const DeviceId& peer, const std::string& sessionID, WindowsApp app,
                          std::uint32_t windowID, const std::string& quality) {
    if (!windowCapture.load()) {
        sendFailure(peer, sessionID, "Windows 窗口采集不可用。");
        return;
    }
    beginSession(peer, sessionID, quality);
    {
        std::lock_guard lock(stateMutex_);
        app_ = app;
        window_.id = windowID;
        inputPermitted_ = false;
    }
    stopRequested_ = false;
    active_ = true;
    captureThread_ = std::thread([this, peer, sessionID, quality] {
        const auto q = remoteQualityConfig(quality);
        captureLoop(peer, {}, sessionID, quality, 0, 0, q.targetFps, q.targetBitrate);
    });
}

void RemoteHost::startDesktop(const DeviceId& peer, const std::string& sessionID,
                              std::uint32_t displayID, const std::string& quality) {
    const auto all = enumerateDisplays();
    const auto matches = [displayID](const auto& item) { return item.id == displayID; };
    if (std::count_if(all.begin(), all.end(), matches) != 1) {
        stopSession(peer, sessionID, false);
        sendFailure(peer, sessionID, "所选 Windows 显示器已不可用，请刷新后重新选择。");
        return;
    }
    const Display selected = *std::find_if(all.begin(), all.end(), matches);

    beginSession(peer, sessionID, quality);
    const auto q = remoteQualityConfig(quality);
    const auto [targetWidth, targetHeight] = q.pixelSize(selected.width, selected.height);
    const double scale = (std::isfinite(selected.scale) && selected.scale >= 0.5) ? selected.scale : 1.0;
    const bool permitted = !inputAllowed_ || inputAllowed_();

    {
        std::lock_guard lock(stateMutex_);
        display_ = selected;
        inputPermitted_ = permitted;
        scrollRemainderX_ = 0.0;
        scrollRemainderY_ = 0.0;
    }

    Json::Array availableDisplays;
    for (const auto& d : all) availableDisplays.emplace_back(displayToJson(d));

    sendControl(peer, "surface", {{"_0", Json(Json::Object{
        {"sessionID", sessionID},
        {"kind", "desktop"},
        {"title", selected.name},
        {"displayID", Json(selected.id)},
        {"logicalWidth", Json(std::max(1.0, std::round(selected.width / scale)))},
        {"logicalHeight", Json(std::max(1.0, std::round(selected.height / scale)))},
        {"supports4K", Json(true)},
        {"pixelWidth", Json(targetWidth)},
        {"pixelHeight", Json(targetHeight)},
        {"scaleFactor", Json(scale)},
        {"availableDisplays", Json(std::move(availableDisplays))},
        {"inputPermitted", Json(permitted)},
        {"isVirtualDisplay", Json(false)},
        {"showsMenuBar", Json(false)},
        {"hasMenuBar", Json(false)},
        {"applicationState", "active"},
    })}});

    stopRequested_ = false;
    paused_ = false;
    keyFrameRequested_ = true;
    active_ = true;
    captureThread_ = std::thread([this, peer, selected, sessionID, quality, targetWidth, targetHeight, q] {
        captureLoop(peer, selected, sessionID, quality, targetWidth, targetHeight, q.targetFps, q.targetBitrate);
    });
}

void RemoteHost::switchDisplay(const DeviceId& peer, const std::string& sessionID,
                               std::uint32_t displayID) {
    if (!matchesActivePeerAndSession(peer, sessionID)) return;
    std::string currentQuality;
    {
        std::lock_guard lock(stateMutex_);
        if (app_) return;
        currentQuality = quality_;
    }
    startDesktop(peer, sessionID, displayID, currentQuality);
}

void RemoteHost::updateQuality(const DeviceId& peer, const std::string& sessionID,
                               const std::string& quality) {
    if (!matchesActivePeerAndSession(peer, sessionID)) return;
    std::uint32_t currentDisplayId = 0;
    std::string prevQuality;
    std::optional<WindowsApp> app;
    std::uint32_t windowID = 0;
    {
        std::lock_guard lock(stateMutex_);
        currentDisplayId = display_.id;
        prevQuality = quality_;
        app = app_;
        windowID = window_.id;
    }
    if (prevQuality == quality) {
        keyFrameRequested_ = true;
        return;
    }
    if (app) startApp(peer, sessionID, *app, windowID, quality);
    else startDesktop(peer, sessionID, currentDisplayId, quality);
}

void RemoteHost::stopSession(const DeviceId& peer, const std::string& sessionID, bool notify) {
    if (!matchesActivePeerAndSession(peer, sessionID)) return;
    stop();
    if (notify) sendControl(peer, "stop", {{"sessionID", sessionID}});
}

void RemoteHost::captureLoop(DeviceId peer, Display display, std::string sessionID,
                             std::string quality, int targetWidth, int targetHeight,
                             int targetFPS, int targetBitrate) {
    std::optional<WindowsApp> app;
    AppWindow window;
    {
        std::lock_guard lock(stateMutex_);
        app = app_;
        window = window_;
    }
    const auto sessionUuidOpt = parseUuid(sessionID);
    if (!sessionUuidOpt) {
        sendFailure(peer, sessionID, "无效的远程会话 ID。");
        active_ = false;
        return;
    }
    const Uuid sessionUuid = *sessionUuidOpt;
    const double scale = (std::isfinite(display.scale) && display.scale >= 0.5) ? display.scale : 1.0;
    float logicalWidth = static_cast<float>(std::max(1.0, std::round(display.width / scale)));
    float logicalHeight = static_cast<float>(std::max(1.0, std::round(display.height / scale)));

    const HRESULT com = CoInitializeEx(nullptr, COINIT_MULTITHREADED);
    const bool comInit = SUCCEEDED(com);
    if (FAILED(MFStartup(MF_VERSION))) {
        sendFailure(peer, sessionID, "Windows Media Foundation 不可用。", "generic");
        active_ = false;
        if (comInit) CoUninitialize();
        return;
    }

    try {
        DxgiDisplayCapturer dxgi;
        GdiDisplayCapturer gdi;
        const auto openWindow = [&] {
            if (!refreshAppWindow(window) ||
                !dxgi.openWindow(window.id, remoteQualityConfig(quality), display.width, display.height,
                                 targetWidth, targetHeight)) {
                throw WireError("无法采集所选窗口，请确认窗口可见且支持 Windows 图形捕获。");
            }
            logicalWidth = static_cast<float>(std::max(1.0, std::round(display.width / window.scale)));
            logicalHeight = static_cast<float>(std::max(1.0, std::round(display.height / window.scale)));
            Json::Array choices;
            for (const auto& item : windowsForApp(*app)) {
                choices.emplace_back(Json::Object{{"windowID", item.id}, {"title", item.title},
                    {"width", item.width / item.scale}, {"height", item.height / item.scale}});
            }
            const bool permitted = !inputAllowed_ || inputAllowed_();
            {
                std::lock_guard lock(stateMutex_);
                window_ = window;
                inputPermitted_ = permitted;
            }
            sendControl(peer, "surface", {{"_0", Json::Object{
                {"sessionID", sessionID}, {"kind", "application"}, {"title", window.title},
                {"appName", app->name}, {"bundleIdentifier", "windows." + app->id},
                {"windowID", window.id}, {"availableWindows", std::move(choices)},
                {"logicalWidth", static_cast<double>(logicalWidth)}, {"logicalHeight", static_cast<double>(logicalHeight)},
                {"pixelWidth", targetWidth}, {"pixelHeight", targetHeight}, {"scaleFactor", window.scale},
                {"inputPermitted", permitted}, {"supports4K", true}, {"isVirtualDisplay", false},
                {"showsMenuBar", false}, {"hasMenuBar", false}, {"applicationState", "active"}
            }}});
        };
        // Never route an application through desktop duplication, even on
        // first-frame timeout or device loss. Only WGC owns its pixels.
        bool useDxgi = !app && dxgi.configure(display, targetWidth, targetHeight);
        if (app) {
            auto choices = windowsForApp(*app);
            if (choices.empty() && !window.id && !stopRequested_ && launchWindowsApp(*app)) {
                for (int n = 0; n < 100 && choices.empty() && !stopRequested_; ++n) {
                    std::this_thread::sleep_for(std::chrono::milliseconds(100));
                    choices = windowsForApp(*app);
                }
            }
            auto selected = std::find_if(choices.begin(), choices.end(), [&](const auto& w) {
                return !window.id || w.id == window.id;
            });
            if (selected == choices.end() || stopRequested_) throw WireError("未找到应用窗口，请在 Windows 打开应用后刷新。");
            window = *selected;
            activateAppWindow(window);
            for (int n = 0; n < 20 && !stopRequested_ && !refreshAppWindow(window); ++n)
                std::this_thread::sleep_for(std::chrono::milliseconds(50));
            if (stopRequested_) throw WireError("会话已结束");
            openWindow();
        } else if (!useDxgi) {
            gdi.configure(display, targetWidth, targetHeight);
        }
        if (log_) {
            log_(std::string("Windows 远程桌面采集启动: ") +
                     (app ? "WGC" : useDxgi ? "DXGI+D3D11" : "GDI") + " " +
                     std::to_string(display.width) + "x" + std::to_string(display.height) +
                     " -> " + std::to_string(targetWidth) + "x" + std::to_string(targetHeight) +
                     " @" + std::to_string(targetFPS) + "fps",
                 "INFO", "remote-host");
        }

        H264Encoder encoder;
        encoder.configure(targetWidth, targetHeight, targetFPS, targetBitrate);
        if (log_) {
            log_(std::string("Windows 远程桌面编码器: ") +
                     (encoder.isHardware() ? "硬件 H.264 MFT" : "Media Foundation H.264 MFT"),
                 "INFO", "remote-host");
        }

        Bytes sps;
        Bytes pps;
        std::vector<std::uint8_t> nv12;
        bool hasCachedFrame = false;
        std::uint64_t sequence = 0;
        const auto streamStart = std::chrono::steady_clock::now();
        const auto frameInterval = std::chrono::microseconds(1'000'000 / std::max(1, targetFPS));
        auto nextFrame = streamStart;
        auto lastCursorCheck = streamStart;
        auto windowOpened = streamStart;
        std::string lastCursor = "arrow";
        bool triedSoftwareFallback = !encoder.isHardware();

        while (!stopRequested_.load()) {
            const auto now = std::chrono::steady_clock::now();
            if (now - lastCursorCheck >= std::chrono::milliseconds(120)) {
                lastCursorCheck = now;
                const char* cur = currentWindowsCursorKind();
                if (lastCursor != cur) {
                    lastCursor = cur;
                    sendControl(peer, "cursor", {{"sessionID", sessionID}, {"kind", lastCursor}});
                }
            }

            if (paused_.load()) {
                std::this_thread::sleep_for(std::chrono::milliseconds(25));
                nextFrame = std::chrono::steady_clock::now();
                continue;
            }

            const bool forceKey = keyFrameRequested_.exchange(false) || sequence == 0;
            bool shouldEncode = false;

            if (app) {
                if (!refreshAppWindow(window)) throw WireError("窗口已关闭、隐藏或最小化。");
                const auto status = dxgi.acquireWindow(nv12);
                if (status == CaptureStatus::failed) throw WireError("窗口采集已中断，请重新打开。");
                if (status == CaptureStatus::resized) {
                    suspendAppInput();
                    openWindow();
                    encoder.configure(targetWidth, targetHeight, targetFPS, targetBitrate);
                    sps.clear();
                    pps.clear();
                    hasCachedFrame = false;
                    triedSoftwareFallback = !encoder.isHardware();
                    keyFrameRequested_ = true;
                    windowOpened = now;
                    continue;
                }
                if (status == CaptureStatus::updated) hasCachedFrame = true;
                if (!hasCachedFrame && now - windowOpened > std::chrono::seconds(8))
                    throw WireError("未收到应用画面，请检查 Windows 窗口状态。");
                shouldEncode = hasCachedFrame && (status == CaptureStatus::updated || forceKey);
            } else if (useDxgi) {
                const UINT waitMs = static_cast<UINT>(std::clamp<int>(1000 / std::max(1, targetFPS), 8, 33));
                const CaptureStatus st = dxgi.acquire(waitMs, nv12);
                if (st == CaptureStatus::updated) {
                    hasCachedFrame = true;
                    shouldEncode = true;
                } else if (st == CaptureStatus::unchanged) {
                    if (forceKey) {
                        if (!hasCachedFrame) {
                            // Seed first frame immediately even on a completely static desktop.
                            try {
                                gdi.configure(display, targetWidth, targetHeight);
                                if (gdi.capture(nv12, true) == CaptureStatus::updated) {
                                    hasCachedFrame = true;
                                    shouldEncode = true;
                                }
                                gdi.reset();
                            } catch (...) {
                                gdi.reset();
                            }
                        } else {
                            shouldEncode = true;
                        }
                    }
                } else {
                    // DXGI access lost (UAC, mode switch, lock): fall back cleanly to GDI.
                    dxgi.reset();
                    useDxgi = false;
                    gdi.configure(display, targetWidth, targetHeight);
                    if (log_) log_("DXGI 采集切换到 GDI 回退路径", "WARN", "remote-host");
                }
            }
            if (!app && !useDxgi) {
                const auto status = gdi.capture(nv12, forceKey);
                if (status == CaptureStatus::updated) {
                    hasCachedFrame = true;
                    shouldEncode = true;
                } else if (forceKey) {
                    keyFrameRequested_ = true;
                }
            }

            if (shouldEncode && hasCachedFrame) {
                const auto elapsedNs = std::chrono::duration_cast<std::chrono::nanoseconds>(
                    std::chrono::steady_clock::now() - streamStart).count();
                std::optional<EncodedH264Payload> encoded;
                try {
                    encoded = encoder.encode(nv12, elapsedNs / 100, forceKey, stopRequested_);
                } catch (const std::exception&) {
                    if (!triedSoftwareFallback) {
                        triedSoftwareFallback = true;
                        if (log_) {
                            log_("硬件编码器异常，回退到软件 H.264", "WARN", "remote-host");
                        }
                        encoder.reset();
                        encoder.configure(targetWidth, targetHeight, targetFPS, targetBitrate, false);
                        keyFrameRequested_ = true;
                        continue;
                    }
                    throw;
                }

                if (encoded) {
                    if (!encoded->sps.empty()) sps = encoded->sps;
                    if (!encoded->pps.empty()) pps = encoded->pps;
                    if (encoded->keyFrame && (sps.empty() || pps.empty())) {
                        keyFrameRequested_ = true;
                    } else if (encoded->keyFrame || sequence > 0) {
                        auto packet = buildRemoteVideoPacket(
                            sessionUuid,
                            static_cast<std::uint16_t>(targetWidth),
                            static_cast<std::uint16_t>(targetHeight),
                            logicalWidth,
                            logicalHeight,
                            ++sequence,
                            elapsedNs,
                            encoded->keyFrame,
                            sps,
                            pps,
                            encoded->avcc);
                        if (send_) send_(peer, std::move(packet), true);
                    } else {
                        // Never send a non-keyframe as frame #1; request IDR immediately.
                        keyFrameRequested_ = true;
                    }
                } else if (forceKey || (!app && !useDxgi)) {
                    // GDI may suppress all subsequent duplicates. Retry an unproduced frame.
                    keyFrameRequested_ = true;
                }
            }

            const auto after = std::chrono::steady_clock::now();
            nextFrame = std::max(nextFrame + frameInterval, after);
            if (!useDxgi) {
                std::this_thread::sleep_until(nextFrame);
            } else if (shouldEncode) {
                const auto capWait = std::chrono::steady_clock::now();
                if (nextFrame > capWait) std::this_thread::sleep_until(nextFrame);
            }
        }
    } catch (const std::exception& error) {
        if (!stopRequested_.load()) {
            if (log_) log_(app ? "远程应用采集或编码失败" : "远程桌面采集或编码失败", "ERROR", "remote-host");
            sendFailure(peer, sessionID, std::string(app ? "Windows 远程应用：" : "Windows 桌面采集或编码失败：") + error.what());
        }
    }
    if (log_) log_(app ? "远程应用会话结束" : "远程桌面会话结束", "INFO", "remote-host");
    if (app) suspendAppInput();
    MFShutdown();
    if (comInit) CoUninitialize();
    active_ = false;
}

// Do not release held buttons between a successful target check and SendInput.
void RemoteHost::suspendAppInput() {
    std::lock_guard input(inputMutex_);
    {
        std::lock_guard lock(stateMutex_);
        inputPermitted_ = false;
    }
    releaseInput();
}

bool RemoteHost::resolveInputTarget(RemotePixelPoint* point, double x, double y, bool mouseDown) {
    AppWindow window;
    {
        std::lock_guard lock(stateMutex_);
        if (!active_ || !inputPermitted_) return false;
        if (!app_) {
            const auto& display = display_;
            if (point) *point = mapNormalizedToDisplayPixel(x, y, display.x, display.y, display.width, display.height);
            return true;
        }
        window = window_;
    }
    const auto previous = window;
    if (refreshAppWindow(window) && window.width == previous.width && window.height == previous.height) {
        if (point) *point = mapNormalizedToDisplayPixel(x, y, window.x, window.y, window.width, window.height);
        if (appOwnsInput(window, point ? point->x : 0, point ? point->y : 0, point != nullptr, mouseDown)) return true;
    }
    // A covered or unfocused application must never type into another window.
    releaseInput();
    return false;
}

void RemoteHost::handleMouse(const Json& request) {
    const Json& value = request.find("event") ? *request.find("event") : request;
    const auto x = numberField(value, "x");
    const auto y = numberField(value, "y");
    const auto action = uintField(value, "action");
    const auto button = uintField(value, "button").value_or(0);
    if (!x || !y || !action || button >= 3) return;

    std::lock_guard inputLock(inputMutex_);
    RemotePixelPoint pt;
    if (!resolveInputTarget(&pt, *x, *y, *action == 1)) return;
    std::vector<INPUT> inputs;
    inputs.reserve(2);
    inputs.push_back(makeAbsoluteMouseMove(pt.x, pt.y));

    if (*action == 1 || *action == 2) {
        const DWORD downFlags[] = {MOUSEEVENTF_LEFTDOWN, MOUSEEVENTF_RIGHTDOWN, MOUSEEVENTF_MIDDLEDOWN};
        const DWORD upFlags[] = {MOUSEEVENTF_LEFTUP, MOUSEEVENTF_RIGHTUP, MOUSEEVENTF_MIDDLEUP};
        INPUT btn{};
        btn.type = INPUT_MOUSE;
        btn.mi.dwFlags = (*action == 1) ? downFlags[button] : upFlags[button];
        inputs.push_back(btn);

        std::lock_guard lock(stateMutex_);
        const auto b = static_cast<std::uint8_t>(button);
        if (*action == 1) {
            if (std::find(heldButtons_.begin(), heldButtons_.end(), b) == heldButtons_.end()) {
                heldButtons_.push_back(b);
            }
        } else {
            heldButtons_.erase(std::remove(heldButtons_.begin(), heldButtons_.end(), b), heldButtons_.end());
        }
    }
    SendInput(static_cast<UINT>(inputs.size()), inputs.data(), sizeof(INPUT));
}

void RemoteHost::handleScroll(const Json& request) {
    const Json& value = request.find("event") ? *request.find("event") : request;
    const auto x = numberField(value, "x");
    const auto y = numberField(value, "y");
    const auto dx = numberField(value, "deltaX");
    const auto dy = numberField(value, "deltaY");
    if (!x || !y || !dx || !dy) return;
    const bool continuous = boolField(value, "continuous").value_or(false);

    std::lock_guard inputLock(inputMutex_);
    RemotePixelPoint pt;
    if (!resolveInputTarget(&pt, *x, *y)) return;
    ScrollWheelDelta wheel{};
    {
        std::lock_guard lock(stateMutex_);
        wheel = computeRemoteScrollDeltas(*dx, *dy, continuous, scrollRemainderX_, scrollRemainderY_);
    }

    std::vector<INPUT> inputs;
    inputs.reserve(3);
    inputs.push_back(makeAbsoluteMouseMove(pt.x, pt.y));
    if (wheel.vertical != 0) {
        INPUT v{};
        v.type = INPUT_MOUSE;
        v.mi.dwFlags = MOUSEEVENTF_WHEEL;
        v.mi.mouseData = static_cast<DWORD>(static_cast<LONG>(wheel.vertical));
        inputs.push_back(v);
    }
    if (wheel.horizontal != 0) {
        INPUT h{};
        h.type = INPUT_MOUSE;
        h.mi.dwFlags = MOUSEEVENTF_HWHEEL;
        h.mi.mouseData = static_cast<DWORD>(static_cast<LONG>(wheel.horizontal));
        inputs.push_back(h);
    }
    SendInput(static_cast<UINT>(inputs.size()), inputs.data(), sizeof(INPUT));
}

void RemoteHost::handleKey(const Json& request) {
    std::lock_guard inputLock(inputMutex_);
    if (!resolveInputTarget()) return;

    const Json& value = request.find("event") ? *request.find("event") : request;
    const auto code = uintField(value, "keyCode");
    const auto action = uintField(value, "action");
    const auto modifiers = uint64Field(value, "modifiers").value_or(0);
    if (!code || !action || *code > 0xFFFFu) return;

    const auto mapping = mapMacKeyCodeToWindows(static_cast<std::uint16_t>(*code));
    if (!mapping) return;

    if (mapping->vk == VK_CAPITAL) {
        const bool targetOn = (modifiers & mapping->modifierMask) != 0;
        const bool currentOn = (GetKeyState(VK_CAPITAL) & 1) != 0;
        if (*action == 2 && targetOn == currentOn) return;
        if (*action == 1) return;
        INPUT seq[2]{makeScanKeyInput(*mapping, true), makeScanKeyInput(*mapping, false)};
        SendInput(2, seq, sizeof(INPUT));
        return;
    }

    bool down = (*action == 0);
    if (*action == 2) {
        if (mapping->modifierMask != 0) {
            down = (modifiers & mapping->modifierMask) != 0;
        } else {
            return;
        }
    }

    INPUT input = makeScanKeyInput(*mapping, down);
    SendInput(1, &input, sizeof(INPUT));

    std::lock_guard lock(stateMutex_);
    auto sameKey = [&](const WindowsKeyMapping& k) {
        return k.scan == mapping->scan && k.extended == mapping->extended;
    };
    if (down) {
        if (std::find_if(heldKeys_.begin(), heldKeys_.end(), sameKey) == heldKeys_.end()) {
            heldKeys_.push_back(*mapping);
        }
    } else {
        heldKeys_.erase(std::remove_if(heldKeys_.begin(), heldKeys_.end(), sameKey), heldKeys_.end());
    }
}

void RemoteHost::handleText(const Json& request) {
    std::lock_guard inputLock(inputMutex_);
    if (!resolveInputTarget()) return;
    const auto text = stringField(request, "text");
    if (!text || text->empty()) return;
    const int size = MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, text->data(),
                                         static_cast<int>(text->size()), nullptr, 0);
    if (size <= 0) return;
    std::wstring wide(static_cast<std::size_t>(size), L'\0');
    MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, text->data(),
                        static_cast<int>(text->size()), wide.data(), size);
    std::vector<INPUT> inputs;
    inputs.reserve(wide.size() * 2);
    for (const auto unit : wide) {
        INPUT down{};
        down.type = INPUT_KEYBOARD;
        down.ki.wScan = unit;
        down.ki.dwFlags = KEYEVENTF_UNICODE;
        INPUT up = down;
        up.ki.dwFlags = KEYEVENTF_UNICODE | KEYEVENTF_KEYUP;
        inputs.push_back(down);
        inputs.push_back(up);
    }
    if (!inputs.empty()) {
        SendInput(static_cast<UINT>(inputs.size()), inputs.data(), sizeof(INPUT));
    }
}

void RemoteHost::handleSystemShortcut(const Json& request) {
    if (!active_.load()) return;
    {
        std::lock_guard lock(stateMutex_);
        if (!inputPermitted_ || app_) return;
    }
    const auto shortcut = stringField(request, "shortcut");
    if (!shortcut) return;
    if (*shortcut == "spotlight") {
        tapShortcutKeys({VK_LWIN});
    } else if (*shortcut == "appSwitcher") {
        tapShortcutKeys({VK_LMENU, VK_TAB});
    } else if (*shortcut == "missionControl") {
        tapShortcutKeys({VK_LWIN, VK_TAB});
    } else if (*shortcut == "hideApp") {
        tapShortcutKeys({VK_LWIN, 'D'});
    } else if (*shortcut == "forceQuit") {
        tapShortcutKeys({VK_LCONTROL, VK_LSHIFT, VK_ESCAPE});
    } else if (*shortcut == "lockScreen") {
        LockWorkStation();
    }
}

void RemoteHost::releaseInput() {
    std::vector<WindowsKeyMapping> keys;
    std::vector<std::uint8_t> buttons;
    {
        std::lock_guard lock(stateMutex_);
        keys.swap(heldKeys_);
        buttons.swap(heldButtons_);
    }
    std::vector<INPUT> inputs;
    inputs.reserve(keys.size() + buttons.size());
    for (const auto& key : keys) {
        inputs.push_back(makeScanKeyInput(key, false));
    }
    const DWORD upFlags[] = {MOUSEEVENTF_LEFTUP, MOUSEEVENTF_RIGHTUP, MOUSEEVENTF_MIDDLEUP};
    for (const auto button : buttons) {
        if (button >= 3) continue;
        INPUT input{};
        input.type = INPUT_MOUSE;
        input.mi.dwFlags = upFlags[button];
        inputs.push_back(input);
    }
    if (!inputs.empty()) {
        SendInput(static_cast<UINT>(inputs.size()), inputs.data(), sizeof(INPUT));
    }
}

#endif

}  // namespace dfw
