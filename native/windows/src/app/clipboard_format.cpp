#include "app/clipboard_format.hpp"

#include <algorithm>
#include <array>
#include <bit>
#include <cctype>
#include <cstdio>
#include <cstdlib>
#include <limits>
#include <optional>

#include "common/crypto.hpp"

namespace dfw {
namespace {

constexpr std::string_view kStartFragmentTag = "<!--StartFragment-->";
constexpr std::string_view kEndFragmentTag = "<!--EndFragment-->";
constexpr std::size_t kMaxCfHtmlPeelDepth = 16;
constexpr std::size_t kMaxMarkerOffsetDrift = 64;

bool asciiEqualsIgnoreCase(std::string_view a, std::string_view b) {
    if (a.size() != b.size()) return false;
    for (std::size_t i = 0; i < a.size(); ++i) {
        if (std::tolower(static_cast<unsigned char>(a[i])) !=
            std::tolower(static_cast<unsigned char>(b[i]))) {
            return false;
        }
    }
    return true;
}

std::size_t absDiff(std::size_t a, std::size_t b) { return a >= b ? (a - b) : (b - a); }

std::optional<std::size_t> parseDecimalOffset(std::string_view value) {
    std::size_t pos = 0;
    while (pos < value.size() && (value[pos] == ' ' || value[pos] == '\t')) ++pos;
    if (pos >= value.size() || value[pos] == '-') return std::nullopt;
    std::size_t end = pos;
    while (end < value.size() && value[end] >= '0' && value[end] <= '9') ++end;
    if (end == pos) return std::nullopt;
    std::uint64_t parsed = 0;
    for (std::size_t i = pos; i < end; ++i) {
        const auto digit = static_cast<std::uint64_t>(value[i] - '0');
        if (parsed > (std::numeric_limits<std::size_t>::max() - digit) / 10) return std::nullopt;
        parsed = parsed * 10 + digit;
    }
    return static_cast<std::size_t>(parsed);
}

struct CfHtmlHeaderInfo {
    bool hasVersion = false;
    bool hasHtmlOffset = false;
    std::size_t headerEnd = 0;
    std::optional<std::size_t> startHtml;
    std::optional<std::size_t> endHtml;
    std::optional<std::size_t> startFragment;
    std::optional<std::size_t> endFragment;
};

CfHtmlHeaderInfo parseCfHtmlHeader(std::string_view s) {
    CfHtmlHeaderInfo info;
    std::size_t pos = 0;
    while (pos < s.size() && (s[pos] == ' ' || s[pos] == '\t' || s[pos] == '\r' || s[pos] == '\n')) {
        ++pos;
    }
    if (pos >= s.size()) return info;

    std::size_t lineStart = pos;
    bool firstLine = true;
    while (lineStart < s.size()) {
        std::size_t lineEnd = s.find('\n', lineStart);
        const std::size_t nextLine = (lineEnd == std::string_view::npos) ? s.size() : (lineEnd + 1);
        std::string_view line = s.substr(lineStart, (lineEnd == std::string_view::npos ? s.size() : lineEnd) - lineStart);
        if (!line.empty() && line.back() == '\r') line.remove_suffix(1);

        const auto colon = line.find(':');
        if (colon == std::string_view::npos || colon == 0) break;

        std::string_view key = line.substr(0, colon);
        bool validKey = std::isalpha(static_cast<unsigned char>(key[0])) != 0;
        for (char c : key) {
            if (!std::isalnum(static_cast<unsigned char>(c)) && c != '_' && c != '-') {
                validKey = false;
                break;
            }
        }
        if (!validKey) break;

        if (firstLine) {
            if (!asciiEqualsIgnoreCase(key, "Version")) return info;
            info.hasVersion = true;
            firstLine = false;
        }

        std::string_view value = line.substr(colon + 1);
        if (asciiEqualsIgnoreCase(key, "StartHTML")) {
            info.startHtml = parseDecimalOffset(value);
            info.hasHtmlOffset = true;
        } else if (asciiEqualsIgnoreCase(key, "EndHTML")) {
            info.endHtml = parseDecimalOffset(value);
            info.hasHtmlOffset = true;
        } else if (asciiEqualsIgnoreCase(key, "StartFragment")) {
            info.startFragment = parseDecimalOffset(value);
            info.hasHtmlOffset = true;
        } else if (asciiEqualsIgnoreCase(key, "EndFragment")) {
            info.endFragment = parseDecimalOffset(value);
            info.hasHtmlOffset = true;
        }

        info.headerEnd = nextLine;
        lineStart = nextLine;
    }
    return info;
}

std::string stripOneCfHtmlEnvelope(std::string_view s, bool& stripped) {
    stripped = false;
    const auto info = parseCfHtmlHeader(s);
    if (!info.hasVersion || !info.hasHtmlOffset) return std::string(s);

    // Priority 1: explicit <!--StartFragment--> .. <!--EndFragment--> comment markers.
    // This avoids corruption when third-party tools (e.g. remote desktop clipboard bridges)
    // emit slightly off-by-one StartFragment/EndFragment byte offsets.
    const auto startMarkerPos = s.find(kStartFragmentTag, info.headerEnd);
    if (startMarkerPos != std::string_view::npos) {
        const std::size_t contentStart = startMarkerPos + kStartFragmentTag.size();
        const bool startMatchesEnvelope =
            !info.startFragment.has_value() ||
            absDiff(contentStart, *info.startFragment) <= kMaxMarkerOffsetDrift;
        if (startMatchesEnvelope) {
            const auto endMarkerPos = s.rfind(kEndFragmentTag);
            if (endMarkerPos != std::string_view::npos && endMarkerPos >= contentStart) {
                const bool endMatchesEnvelope =
                    !info.endFragment.has_value() ||
                    absDiff(endMarkerPos, *info.endFragment) <= kMaxMarkerOffsetDrift;
                if (endMatchesEnvelope) {
                    stripped = true;
                    return std::string(s.substr(contentStart, endMarkerPos - contentStart));
                }
            } else {
                // Truncated envelope without <!--EndFragment-->: peel through the start marker.
                stripped = true;
                return std::string(s.substr(contentStart));
            }
        }
    }

    // Priority 2: validated numeric StartFragment..EndFragment range.
    if (info.startFragment && info.endFragment && *info.startFragment >= info.headerEnd &&
        *info.startFragment < *info.endFragment && *info.endFragment <= s.size()) {
        stripped = true;
        return std::string(s.substr(*info.startFragment, *info.endFragment - *info.startFragment));
    }

    // Priority 3: validated numeric StartHTML..EndHTML range.
    if (info.startHtml && info.endHtml && *info.startHtml >= info.headerEnd &&
        *info.startHtml < *info.endHtml && *info.endHtml <= s.size()) {
        stripped = true;
        return std::string(s.substr(*info.startHtml, *info.endHtml - *info.startHtml));
    }

    // Priority 4: single start offset fallback.
    if (info.startFragment && *info.startFragment >= info.headerEnd && *info.startFragment < s.size()) {
        stripped = true;
        return std::string(s.substr(*info.startFragment));
    }
    if (info.startHtml && *info.startHtml >= info.headerEnd && *info.startHtml < s.size()) {
        stripped = true;
        return std::string(s.substr(*info.startHtml));
    }

    // Priority 5: strip the header key-value lines prefix.
    if (info.headerEnd > 0 && info.headerEnd <= s.size()) {
        stripped = true;
        return std::string(s.substr(info.headerEnd));
    }
    return std::string(s);
}

Bytes normalizeLineEndings(std::span<const std::uint8_t> raw) {
    Bytes out;
    out.reserve(raw.size());
    for (std::size_t i = 0; i < raw.size(); ++i) {
        if (raw[i] == '\r') {
            if (i + 1 < raw.size() && raw[i + 1] == '\n') ++i;
            out.push_back('\n');
        } else {
            out.push_back(raw[i]);
        }
    }
    return out;
}

Bytes hashOrderedEntries(const std::map<std::string, Bytes>& entries) {
    Bytes canonical;
    for (const auto& [key, value] : entries) {
        storeLE32(canonical, static_cast<std::uint32_t>(key.size()));
        append(canonical, key);
        storeLE32(canonical, static_cast<std::uint32_t>(value.size()));
        auto digest = sha256(value);
        append(canonical, digest);
    }
    return sha256(canonical);
}

}  // namespace

std::string trimTrailingNuls(std::string_view raw) {
    const auto nul = raw.find('\0');
    if (nul != std::string_view::npos) raw = raw.substr(0, nul);
    return std::string(raw);
}

Bytes trimTrailingNuls(const Bytes& raw) {
    auto it = std::find(raw.begin(), raw.end(), static_cast<std::uint8_t>(0));
    return Bytes(raw.begin(), it);
}

std::string stripCfHtmlHeader(std::string_view raw) {
    std::string current = trimTrailingNuls(raw);
    for (std::size_t depth = 0; depth < kMaxCfHtmlPeelDepth; ++depth) {
        bool stripped = false;
        std::string next = stripOneCfHtmlEnvelope(current, stripped);
        if (!stripped || next.size() >= current.size()) break;
        current = std::move(next);
    }
    return current;
}

std::string wrapCfHtml(std::string_view html) {
    const std::string clean = stripCfHtmlHeader(html);
    static constexpr std::string_view kPrefix = "<html>\r\n<body>\r\n<!--StartFragment-->";
    static constexpr std::string_view kSuffix = "<!--EndFragment-->\r\n</body>\r\n</html>";
    static constexpr std::string_view kHeaderTemplate =
        "Version:0.9\r\n"
        "StartHTML:0000000000\r\n"
        "EndHTML:0000000000\r\n"
        "StartFragment:0000000000\r\n"
        "EndFragment:0000000000\r\n";

    const std::size_t headerSize = kHeaderTemplate.size();
    const std::size_t startHtml = headerSize;
    const std::size_t startFragment = startHtml + kPrefix.size();
    const std::size_t endFragment = startFragment + clean.size();
    const std::size_t endHtml = endFragment + kSuffix.size();

    char buffer[256];
    const int n = std::snprintf(
        buffer, sizeof(buffer),
        "Version:0.9\r\nStartHTML:%010llu\r\nEndHTML:%010llu\r\n"
        "StartFragment:%010llu\r\nEndFragment:%010llu\r\n",
        static_cast<unsigned long long>(startHtml), static_cast<unsigned long long>(endHtml),
        static_cast<unsigned long long>(startFragment),
        static_cast<unsigned long long>(endFragment));

    std::string out;
    out.reserve(headerSize + kPrefix.size() + clean.size() + kSuffix.size());
    if (n > 0) out.append(buffer, static_cast<std::size_t>(n));
    out.append(kPrefix);
    out.append(clean);
    out.append(kSuffix);
    return out;
}

ClipboardFingerprint computeClipboardFingerprint(const std::map<std::string, Bytes>& formats,
                                                 const Bytes& imagePixelHash) {
    ClipboardFingerprint fp;
    if (formats.empty()) return fp;

    std::map<std::string, Bytes> rawFiltered;
    std::map<std::string, Bytes> semanticEntries;

    bool hasImage = false;
    const Bytes* rawImageBytes = nullptr;

    for (const auto& [type, bytes] : formats) {
        if (bytes.empty()) continue;
        if (type == "public.utf8-plain-text") {
            fp.formatMask |= kClipFormatText;
            fp.totalBytes += bytes.size();
            rawFiltered[type] = bytes;
            auto normalized = normalizeLineEndings(bytes);
            fp.plainTextHash = sha256(normalized);
            semanticEntries[type] = std::move(normalized);
        } else if (type == "public.html") {
            fp.formatMask |= kClipFormatHtml;
            fp.totalBytes += bytes.size();
            rawFiltered[type] = bytes;
            const std::string stripped = stripCfHtmlHeader(
                std::string_view(reinterpret_cast<const char*>(bytes.data()), bytes.size()));
            Bytes strippedBytes(stripped.begin(), stripped.end());
            semanticEntries[type] = normalizeLineEndings(strippedBytes);
        } else if (type == "public.rtf") {
            fp.formatMask |= kClipFormatRtf;
            fp.totalBytes += bytes.size();
            rawFiltered[type] = bytes;
            semanticEntries[type] = trimTrailingNuls(bytes);
        } else if (type == "public.png" || type == "public.tiff") {
            fp.formatMask |= kClipFormatImage;
            fp.totalBytes += bytes.size();
            rawFiltered[type] = bytes;
            if (!hasImage || type == "public.png") {
                hasImage = true;
                rawImageBytes = &bytes;
            }
        }
    }

    if (rawFiltered.empty()) return fp;

    if (hasImage) {
        if (!imagePixelHash.empty()) {
            semanticEntries["image.pixels"] = imagePixelHash;
        } else if (rawImageBytes) {
            semanticEntries["image.raw"] = *rawImageBytes;
        }
    }

    fp.rawHash = hashOrderedEntries(rawFiltered);
    fp.semanticHash = hashOrderedEntries(semanticEntries);
    return fp;
}

ImageShiftSignature dibShiftSignature(Bytes bgra, std::uint32_t width, std::uint32_t height) {
    std::span<std::uint8_t> topDownBgra(bgra);
    if (width < 8 || height < 2 || width > 4'194'304 / height) return {};
    const std::size_t stride = width * 4;
    if (topDownBgra.size() != stride * height) return {};
    for (std::size_t row = 0; row < height / 2; ++row) {
        auto first = topDownBgra.subspan(row * stride, stride);
        auto last = topDownBgra.subspan((height - row - 1) * stride, stride);
        std::swap_ranges(first.begin(), first.end(), last.begin());
    }
    constexpr auto maskBytes = 3 * sizeof(std::uint32_t);
    return {width, sha256(topDownBgra.subspan(maskBytes)), sha256(topDownBgra.first(topDownBgra.size() - maskBytes))};
}

namespace {
bool sameClipboardContent(const ClipboardFingerprint& left, const ClipboardFingerprint& right) {
    if (!left.rawHash.empty() && left.rawHash == right.rawHash) return true;
    if (!left.semanticHash.empty() && left.semanticHash == right.semanticHash) return true;
    if (left.imageShift.equals(right.imageShift)) return true;
    return left.imageShift.echoes(right.imageShift) || right.imageShift.echoes(left.imageShift);
}
}  // namespace

void RemoteApplyGuard::note(const ClipboardFingerprint& fingerprint, std::uint64_t nowMs) {
    if ((fingerprint.formatMask & kClipFormatImage) != 0) {
        quietFirstMs_ = nowMs;
        quietUntilMs_ = nowMs + 3000;
    }
    std::erase_if(entries_, [nowMs](const Entry& entry) {
        return nowMs >= entry.firstMs && nowMs - entry.firstMs > kMaximumMs;
    });
    for (auto& entry : entries_) {
        if (sameClipboardContent(entry.fingerprint, fingerprint)) {
            entry.fingerprint = fingerprint;
            entry.seenMs = nowMs;
            return;
        }
    }
    entries_.push_back({fingerprint, nowMs, nowMs});
    if (entries_.size() > 8) {
        entries_.erase(entries_.begin(), entries_.begin() + (entries_.size() - 8));
    }
}

bool RemoteApplyGuard::shouldSuppress(const ClipboardFingerprint& fingerprint, std::uint64_t nowMs) {
    if ((fingerprint.formatMask & kClipFormatImage) != 0 && nowMs < quietUntilMs_) {
        quietUntilMs_ = std::max(quietUntilMs_,
                                 std::min(nowMs + 1500, quietFirstMs_ + 8000));
        return true;
    }
    std::erase_if(entries_, [nowMs](const Entry& entry) {
        return nowMs >= entry.firstMs && nowMs - entry.firstMs > kMaximumMs;
    });
    for (auto& entry : entries_) {
        if (nowMs >= entry.seenMs && nowMs - entry.seenMs <= kWindowMs &&
            sameClipboardContent(entry.fingerprint, fingerprint)) {
            entry.fingerprint = fingerprint;
            entry.seenMs = nowMs;
            return true;
        }
    }
    return false;
}

bool ClipboardEchoGuard::matchesActiveOrReadBack(const ClipboardFingerprint& fp) const {
    if (fp.empty()) return false;
    auto matches = [&](const ClipboardFingerprint& ref) {
        if (ref.empty()) return false;
        if (!fp.rawHash.empty() && fp.rawHash == ref.rawHash) return true;
        if (!fp.semanticHash.empty() && fp.semanticHash == ref.semanticHash) return true;
        return false;
    };
    return matches(active_) || matches(readBack_);
}

LocalCaptureDecision ClipboardEchoGuard::evaluateLocalCapture(const ClipboardFingerprint& fp,
                                                              bool isOwnPublication,
                                                              std::uint64_t nowMs) {
    LocalCaptureDecision decision;
    if (isOwnPublication || fp.empty()) {
        decision.ignore = true;
        return decision;
    }
    if (matchesActiveOrReadBack(fp)) {
        decision.ignore = true;
        return decision;
    }

    // A cross-device image can be re-encoded into different bytes on every hop.
    // Treat a rapid sequence of image captures as a loop even when the payload
    // hash changes, so third-party screenshot tools cannot flood the history.
    if ((fp.formatMask & kClipFormatImage) != 0) {
        return evaluateImageBurst(fp, nowMs);
    }

    // Check active loop-block cooldown for the same plain-text/format signature.
    if (!loopBlockedPlainTextHash_.empty() && nowMs < loopBlockedUntilMs_ &&
        fp.plainTextHash == loopBlockedPlainTextHash_ &&
        fp.formatMask == loopBlockedFormatMask_) {
        decision.ignore = true;
        return decision;
    }

    // Track rapid repeated captures with identical plain text & format set but mutating markup.
    if (!fp.plainTextHash.empty()) {
        if (fp.plainTextHash == burstPlainTextHash_ && fp.formatMask == burstFormatMask_ &&
            nowMs >= burstWindowStartMs_ && (nowMs - burstWindowStartMs_) <= kLoopBurstWindowMs) {
            ++burstCount_;
            if (burstCount_ >= kLoopBurstThreshold) {
                loopBlockedPlainTextHash_ = fp.plainTextHash;
                loopBlockedFormatMask_ = fp.formatMask;
                loopBlockedUntilMs_ = nowMs + kLoopBlockDurationMs;
                decision.ignore = true;
                decision.loopTripped = true;
                return decision;
            }
        } else {
            burstPlainTextHash_ = fp.plainTextHash;
            burstFormatMask_ = fp.formatMask;
            burstWindowStartMs_ = nowMs;
            burstCount_ = 1;
            loopBlockedPlainTextHash_.clear();
            loopBlockedUntilMs_ = 0;
        }
    } else {
        burstPlainTextHash_.clear();
        burstFormatMask_ = 0;
        burstCount_ = 0;
        loopBlockedPlainTextHash_.clear();
        loopBlockedUntilMs_ = 0;
    }

    return decision;
}

LocalCaptureDecision ClipboardEchoGuard::evaluateRemoteApply(const ClipboardFingerprint& fp,
                                                             std::uint64_t nowMs) {
    LocalCaptureDecision decision;
    if (fp.empty() || matchesActiveOrReadBack(fp)) {
        decision.ignore = true;
        return decision;
    }
    if ((fp.formatMask & kClipFormatImage) != 0) {
        return evaluateImageBurst(fp, nowMs);
    }
    return decision;
}

LocalCaptureDecision ClipboardEchoGuard::evaluateImageBurst(const ClipboardFingerprint& fp,
                                                             std::uint64_t nowMs) {
    LocalCaptureDecision decision;
    if ((fp.formatMask & kClipFormatImage) == 0) return decision;
    const auto recent = [&](std::uint64_t time) {
        return nowMs >= time && nowMs - time <= kImageLoopBurstWindowMs;
    };
    if (fp.formatMask == kClipFormatImage &&
        ((recent(activeUpdatedAtMs_) && (fp.imageShift.echoes(active_.imageShift) || fp.imageShift.echoes(readBack_.imageShift))) ||
         (recent(lastImageEchoAtMs_) && fp.imageShift.echoes(lastImageEcho_)))) {
        lastImageEcho_ = fp.imageShift;
        lastImageEchoAtMs_ = nowMs;
        decision.ignore = true;
        decision.loopTripped = true;
        return decision;
    }
    if (imageLoopBlocked_) {
        if (nowMs < imageLoopBlockedUntilMs_) {
            decision.ignore = true;
            return decision;
        }
        imageLoopBlocked_ = false;
        imageLoopBlockedUntilMs_ = 0;
        imageBurstCount_ = 0;
        imageBurstWindowStartMs_ = 0;
    }
    if (imageBurstCount_ > 0 && nowMs >= imageBurstWindowStartMs_ &&
        (nowMs - imageBurstWindowStartMs_) <= kImageLoopBurstWindowMs) {
        ++imageBurstCount_;
        if (imageBurstCount_ >= kImageLoopBurstThreshold) {
            imageLoopBlocked_ = true;
            imageLoopBlockedUntilMs_ = nowMs + kImageLoopBlockDurationMs;
            decision.ignore = true;
            decision.loopTripped = true;
            return decision;
        }
    } else {
        imageBurstWindowStartMs_ = nowMs;
        imageBurstCount_ = 1;
    }
    return decision;
}

bool ClipboardEchoGuard::shouldIgnoreRemoteApply(const ClipboardFingerprint& fp) const {
    return matchesActiveOrReadBack(fp);
}

void ClipboardEchoGuard::recordLocalCommitted(const ClipboardFingerprint& fp, std::uint64_t nowMs) {
    lastImageEcho_ = {};
    active_ = fp;
    readBack_ = {};
    activeUpdatedAtMs_ = nowMs;
    if ((fp.formatMask & kClipFormatImage) == 0) {
        imageBurstWindowStartMs_ = 0;
        imageBurstCount_ = 0;
        imageLoopBlocked_ = false;
        imageLoopBlockedUntilMs_ = 0;
    }
}

void ClipboardEchoGuard::recordRemoteApplied(const ClipboardFingerprint& remoteFp,
                                             const ClipboardFingerprint& readBackFp,
                                             std::uint64_t nowMs) {
    lastImageEcho_ = {};
    active_ = remoteFp;
    readBack_ = readBackFp;
    activeUpdatedAtMs_ = nowMs;
    if ((remoteFp.formatMask & kClipFormatImage) == 0) {
        imageBurstWindowStartMs_ = 0;
        imageBurstCount_ = 0;
        imageLoopBlocked_ = false;
        imageLoopBlockedUntilMs_ = 0;
    }
    // Only reset burst tracking when genuinely different content arrives from remote,
    // so a remote-in-the-loop mutating echo cannot continually reset the circuit breaker.
    if (remoteFp.plainTextHash != burstPlainTextHash_) {
        burstPlainTextHash_.clear();
        burstFormatMask_ = 0;
        burstCount_ = 0;
        loopBlockedPlainTextHash_.clear();
        loopBlockedUntilMs_ = 0;
    }
}

void ClipboardEchoGuard::recordHistoryCopy(const ClipboardFingerprint& formatsFp,
                                           const ClipboardFingerprint& readBackFp,
                                           std::uint64_t nowMs) {
    lastImageEcho_ = {};
    active_ = formatsFp;
    readBack_ = readBackFp;
    activeUpdatedAtMs_ = nowMs;
    burstPlainTextHash_.clear();
    burstFormatMask_ = 0;
    burstCount_ = 0;
    loopBlockedPlainTextHash_.clear();
    loopBlockedUntilMs_ = 0;
    imageBurstWindowStartMs_ = 0;
    imageBurstCount_ = 0;
    imageLoopBlocked_ = false;
    imageLoopBlockedUntilMs_ = 0;
}

namespace {

constexpr std::uint32_t kDibHeaderSizeV1 = 40;
constexpr std::uint32_t kDibHeaderSizeV2 = 52;
constexpr std::uint32_t kDibHeaderSizeV3 = 56;
constexpr std::uint32_t kDibBiRgb = 0;
constexpr std::uint32_t kDibBiBitfields = 3;
constexpr std::uint32_t kDibBiAlphaBitfields = 6;
constexpr std::uint32_t kMaxDibClrUsed = 65536;

struct ParsedDibHeader {
    std::uint32_t width = 0;
    std::uint32_t height = 0;
    bool topDown = false;
    std::uint16_t bpp = 0;
    std::uint32_t compression = 0;
    std::uint32_t rMask = 0x00FF0000u;
    std::uint32_t gMask = 0x0000FF00u;
    std::uint32_t bMask = 0x000000FFu;
    std::uint32_t aMask = 0;
    std::size_t pixelOffset = 0;
    std::size_t stride = 0;
    std::size_t pixelBytes = 0;
};

bool parseDibHeaderInfo(std::span<const std::uint8_t> headerData, std::size_t totalBytes,
                        ParsedDibHeader& out, std::string* error) {
    auto fail = [&](const std::string& msg) {
        if (error) *error = msg;
        return false;
    };
    if (totalBytes == 0 || headerData.empty()) return fail("DIB 数据为空");
    if (totalBytes > kClipboardMaxRawDibBytes) {
        return fail("DIB 体积超过 " + formatByteSizeMiB(kClipboardMaxRawDibBytes) + " 上限（当前 " +
                    std::to_string(totalBytes) + " bytes / " + formatByteSizeMiB(totalBytes) + "）");
    }
    if (totalBytes < kDibHeaderSizeV1 || headerData.size() < kDibHeaderSizeV1) {
        return fail("DIB 头部长度不足");
    }

    const std::uint32_t biSize = loadLE32(headerData.data() + 0);
    if (biSize < kDibHeaderSizeV1 || biSize > totalBytes) {
        return fail("DIB 头部大小无效 (biSize=" + std::to_string(biSize) + ")");
    }
    const auto rawWidth = static_cast<std::int32_t>(loadLE32(headerData.data() + 4));
    const auto rawHeight = static_cast<std::int32_t>(loadLE32(headerData.data() + 8));
    if (rawWidth <= 0 || rawHeight == 0 ||
        rawHeight == std::numeric_limits<std::int32_t>::min()) {
        return fail("DIB 分辨率无效");
    }
    const std::uint32_t width = static_cast<std::uint32_t>(rawWidth);
    const bool topDown = rawHeight < 0;
    const std::uint32_t height =
        static_cast<std::uint32_t>(topDown ? -static_cast<std::int64_t>(rawHeight)
                                           : static_cast<std::int64_t>(rawHeight));
    if (width > kClipboardMaxImageDimension || height > kClipboardMaxImageDimension) {
        return fail("DIB 单边尺寸超过 " + std::to_string(kClipboardMaxImageDimension) + " 像素");
    }
    if (static_cast<std::uint64_t>(width) * height > kClipboardMaxImagePixels) {
        return fail("DIB 总像素超过 " + std::to_string(kClipboardMaxImagePixels) + " 上限（" +
                    std::to_string(width) + "x" + std::to_string(height) + "）");
    }

    const std::uint16_t planes = loadLE16(headerData.data() + 12);
    const std::uint16_t bpp = loadLE16(headerData.data() + 14);
    const std::uint32_t compression = loadLE32(headerData.data() + 16);
    const std::uint32_t clrUsed = loadLE32(headerData.data() + 32);
    if (planes != 1 || (bpp != 24 && bpp != 32)) {
        return fail("不支持的 DIB 位深/平面 (planes=" + std::to_string(planes) +
                    ", bpp=" + std::to_string(bpp) + ")");
    }
    if (clrUsed > kMaxDibClrUsed) return fail("DIB 调色板表项异常");

    std::size_t extraMaskBytes = 0;
    std::uint32_t rMask = 0x00FF0000u;
    std::uint32_t gMask = 0x0000FF00u;
    std::uint32_t bMask = 0x000000FFu;
    std::uint32_t aMask = 0;

    if (compression == kDibBiRgb) {
        // Standard 24bpp BGR or 32bpp BGRA/BGRX.
    } else if (compression == kDibBiBitfields || compression == kDibBiAlphaBitfields) {
        if (bpp != 32) {
            return fail("仅支持 32bpp 的 BI_BITFIELDS DIB (bpp=" + std::to_string(bpp) + ")");
        }
        if (biSize == kDibHeaderSizeV1) {
            extraMaskBytes = (compression == kDibBiAlphaBitfields) ? 16 : 12;
            const std::size_t requiredMaskEnd = static_cast<std::size_t>(biSize) + extraMaskBytes;
            if (totalBytes < requiredMaskEnd || headerData.size() < requiredMaskEnd) {
                return fail("DIB 颜色掩码数据不完整");
            }
            rMask = loadLE32(headerData.data() + 40);
            gMask = loadLE32(headerData.data() + 44);
            bMask = loadLE32(headerData.data() + 48);
            if (extraMaskBytes == 16) aMask = loadLE32(headerData.data() + 52);
        } else if (biSize >= kDibHeaderSizeV2) {
            const std::size_t requiredMaskEnd =
                biSize >= kDibHeaderSizeV3 ? kDibHeaderSizeV3 : kDibHeaderSizeV2;
            if (headerData.size() < requiredMaskEnd) {
                return fail("DIB 颜色掩码数据不完整");
            }
            rMask = loadLE32(headerData.data() + 40);
            gMask = loadLE32(headerData.data() + 44);
            bMask = loadLE32(headerData.data() + 48);
            if (biSize >= kDibHeaderSizeV3) aMask = loadLE32(headerData.data() + 52);
        } else {
            return fail("BI_BITFIELDS DIB 头部长度不支持 (biSize=" + std::to_string(biSize) + ")");
        }
        if (rMask == 0 || gMask == 0 || bMask == 0) {
            return fail("BI_BITFIELDS DIB 颜色掩码为零");
        }
    } else {
        return fail("不支持的 DIB 压缩格式 (compression=" + std::to_string(compression) + ")");
    }

    const std::size_t paletteBytes = static_cast<std::size_t>(clrUsed) * 4u;
    const std::size_t pixelOffset =
        static_cast<std::size_t>(biSize) + extraMaskBytes + paletteBytes;
    const std::size_t stride =
        ((static_cast<std::size_t>(width) * static_cast<std::size_t>(bpp) + 31u) / 32u) * 4u;
    if (stride == 0 || height > std::numeric_limits<std::size_t>::max() / stride) {
        return fail("DIB 行跨度溢出");
    }
    const std::size_t pixelBytes = stride * static_cast<std::size_t>(height);
    if (pixelOffset > totalBytes || totalBytes - pixelOffset < pixelBytes) {
        return fail("DIB 像素数据不完整 (expected>=" + std::to_string(pixelOffset + pixelBytes) +
                    " bytes, actual=" + std::to_string(totalBytes) + " bytes)");
    }

    out.width = width;
    out.height = height;
    out.topDown = topDown;
    out.bpp = bpp;
    out.compression = compression;
    out.rMask = rMask;
    out.gMask = gMask;
    out.bMask = bMask;
    out.aMask = aMask;
    out.pixelOffset = pixelOffset;
    out.stride = stride;
    out.pixelBytes = pixelBytes;
    return true;
}

std::uint8_t extractMaskedChannel(std::uint32_t pixel, std::uint32_t mask, int shift,
                                  std::uint32_t maxValue) {
    if (mask == 0 || maxValue == 0) return 0;
    const std::uint32_t value = (pixel & mask) >> shift;
    if (maxValue == 255u) return static_cast<std::uint8_t>(value);
    return static_cast<std::uint8_t>((static_cast<std::uint64_t>(value) * 255u + maxValue / 2u) /
                                     maxValue);
}

std::uint32_t crc32Update(std::uint32_t crc, const std::uint8_t* data, std::size_t size) {
    static const std::array<std::uint32_t, 256> table = [] {
        std::array<std::uint32_t, 256> t{};
        for (std::uint32_t i = 0; i < 256; ++i) {
            std::uint32_t c = i;
            for (int k = 0; k < 8; ++k) {
                c = (c & 1u) ? (0xEDB88320u ^ (c >> 1)) : (c >> 1);
            }
            t[i] = c;
        }
        return t;
    }();
    for (std::size_t i = 0; i < size; ++i) {
        crc = table[(crc ^ data[i]) & 0xFFu] ^ (crc >> 8);
    }
    return crc;
}

struct Adler32 {
    std::uint32_t s1 = 1;
    std::uint32_t s2 = 0;

    void update(const std::uint8_t* data, std::size_t len) {
        constexpr std::uint32_t kMod = 65521u;
        std::size_t i = 0;
        while (i < len) {
            const std::size_t block = std::min<std::size_t>(len - i, 5552u);
            for (std::size_t j = 0; j < block; ++j) {
                s1 += data[i + j];
                s2 += s1;
            }
            s1 %= kMod;
            s2 %= kMod;
            i += block;
        }
    }

    std::uint32_t value() const { return (s2 << 16) | s1; }
};

void storeBE32(Bytes& out, std::uint32_t v) {
    out.push_back(static_cast<std::uint8_t>((v >> 24) & 0xFFu));
    out.push_back(static_cast<std::uint8_t>((v >> 16) & 0xFFu));
    out.push_back(static_cast<std::uint8_t>((v >> 8) & 0xFFu));
    out.push_back(static_cast<std::uint8_t>(v & 0xFFu));
}

void appendPngChunk(Bytes& out, const char type[4], const std::uint8_t* data, std::size_t length) {
    storeBE32(out, static_cast<std::uint32_t>(length));
    const auto* typeBytes = reinterpret_cast<const std::uint8_t*>(type);
    out.insert(out.end(), typeBytes, typeBytes + 4);
    if (length > 0 && data) {
        out.insert(out.end(), data, data + length);
    }
    std::uint32_t crc = crc32Update(0xFFFFFFFFu, typeBytes, 4);
    if (length > 0 && data) {
        crc = crc32Update(crc, data, length);
    }
    storeBE32(out, crc ^ 0xFFFFFFFFu);
}

struct FixedDeflateTables {
    std::array<std::uint16_t, 286> litCode{};
    std::array<std::uint8_t, 286> litBits{};
    std::array<std::uint16_t, 259> lenSym{};
    std::array<std::uint8_t, 259> lenExtraBits{};
    std::array<std::uint8_t, 259> lenExtraVal{};
    std::array<std::uint8_t, 30> distCode{};

    static std::uint16_t reverseBits(std::uint32_t code, int bits) {
        std::uint32_t rev = 0;
        for (int i = 0; i < bits; ++i) {
            rev = (rev << 1) | ((code >> i) & 1u);
        }
        return static_cast<std::uint16_t>(rev);
    }

    FixedDeflateTables() {
        for (std::uint32_t s = 0; s <= 143; ++s) {
            litCode[s] = reverseBits(0x30u + s, 8);
            litBits[s] = 8;
        }
        for (std::uint32_t s = 144; s <= 255; ++s) {
            litCode[s] = reverseBits(0x190u + (s - 144u), 9);
            litBits[s] = 9;
        }
        for (std::uint32_t s = 256; s <= 279; ++s) {
            litCode[s] = reverseBits(s - 256u, 7);
            litBits[s] = 7;
        }
        for (std::uint32_t s = 280; s <= 285; ++s) {
            litCode[s] = reverseBits(0xC0u + (s - 280u), 8);
            litBits[s] = 8;
        }
        for (std::uint32_t d = 0; d < 30; ++d) {
            distCode[d] = static_cast<std::uint8_t>(reverseBits(d, 5));
        }
        static constexpr std::uint16_t kLenBase[29] = {
            3,  4,  5,  6,  7,  8,  9,  10, 11,  13,  15,  17,  19,  23,  27,
            31, 35, 43, 51, 59, 67, 83, 99, 115, 131, 163, 195, 227, 258};
        static constexpr std::uint8_t kLenExtra[29] = {
            0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 2,
            2, 3, 3, 3, 3, 4, 4, 4, 4, 5, 5, 5, 5, 0};
        for (int idx = 0; idx < 29; ++idx) {
            const int base = kLenBase[idx];
            const int maxLen =
                (idx == 28) ? 258 : std::min<int>(257, static_cast<int>(kLenBase[idx + 1]) - 1);
            for (int len = base; len <= maxLen; ++len) {
                lenSym[len] = static_cast<std::uint16_t>(257 + idx);
                lenExtraBits[len] = kLenExtra[idx];
                lenExtraVal[len] = static_cast<std::uint8_t>(len - base);
            }
        }
    }
};

const FixedDeflateTables& deflateTables() {
    static const FixedDeflateTables tables;
    return tables;
}

struct DeflateBitWriter {
    Bytes& out;
    std::uint64_t bitBuf = 0;
    int bitCount = 0;

    void writeBits(std::uint32_t value, int bits) {
        bitBuf |= (static_cast<std::uint64_t>(value) << bitCount);
        bitCount += bits;
        while (bitCount >= 8) {
            out.push_back(static_cast<std::uint8_t>(bitBuf & 0xFFu));
            bitBuf >>= 8;
            bitCount -= 8;
        }
    }

    void flushByte() {
        if (bitCount > 0) {
            out.push_back(static_cast<std::uint8_t>(bitBuf & 0xFFu));
            bitBuf = 0;
            bitCount = 0;
        }
    }
};

}  // namespace

std::string formatByteSizeMiB(std::size_t bytes) {
    char buf[64];
    const double mib = static_cast<double>(bytes) / (1024.0 * 1024.0);
    std::snprintf(buf, sizeof(buf), "%.1f MiB", mib);
    return std::string(buf);
}

bool isValidPngHeader(std::span<const std::uint8_t> headerData, std::size_t totalBytes,
                      std::uint32_t* outWidth, std::uint32_t* outHeight, std::string* error) {
    auto fail = [&](const std::string& msg) {
        if (error) *error = msg;
        return false;
    };
    if (totalBytes == 0 || headerData.empty()) return fail("PNG 数据为空");
    if (totalBytes > kClipboardMaxRawPngBytes) {
        return fail("PNG 体积超过 " + formatByteSizeMiB(kClipboardMaxRawPngBytes) + " 上限（当前 " +
                    std::to_string(totalBytes) + " bytes / " + formatByteSizeMiB(totalBytes) + "）");
    }
    if (totalBytes < 33u || headerData.size() < 33u) return fail("PNG 头部长度不足");

    static constexpr std::array<std::uint8_t, 8> kPngSig = {
        0x89u, 0x50u, 0x4Eu, 0x47u, 0x0Du, 0x0Au, 0x1Au, 0x0Au};
    if (std::memcmp(headerData.data(), kPngSig.data(), kPngSig.size()) != 0) {
        return fail("PNG 签名无效");
    }
    auto loadBE32 = [&](std::size_t offset) -> std::uint32_t {
        return (static_cast<std::uint32_t>(headerData[offset]) << 24) |
               (static_cast<std::uint32_t>(headerData[offset + 1]) << 16) |
               (static_cast<std::uint32_t>(headerData[offset + 2]) << 8) |
               static_cast<std::uint32_t>(headerData[offset + 3]);
    };
    if (loadBE32(8) != 13u || std::memcmp(headerData.data() + 12, "IHDR", 4) != 0) {
        return fail("PNG 缺少合法 IHDR 块");
    }
    const std::uint32_t expectedCrc = loadBE32(29);
    const std::uint32_t actualCrc = crc32Update(0xFFFFFFFFu, headerData.data() + 12, 17u) ^ 0xFFFFFFFFu;
    if (expectedCrc != actualCrc) {
        return fail("PNG IHDR CRC 校验失败");
    }
    const std::uint32_t width = loadBE32(16);
    const std::uint32_t height = loadBE32(20);
    if (width == 0 || height == 0 || width > kClipboardMaxImageDimension ||
        height > kClipboardMaxImageDimension) {
        return fail("PNG 尺寸无效或超过单边上限（" + std::to_string(width) + "x" +
                    std::to_string(height) + "）");
    }
    if (static_cast<std::uint64_t>(width) * height > kClipboardMaxImagePixels) {
        return fail("PNG 总像素超过上限（" + std::to_string(width) + "x" +
                    std::to_string(height) + "）");
    }
    const std::uint8_t bitDepth = headerData[24];
    const std::uint8_t colorType = headerData[25];
    const std::uint8_t compression = headerData[26];
    const std::uint8_t filter = headerData[27];
    const std::uint8_t interlace = headerData[28];
    const bool validDepth =
        bitDepth == 1 || bitDepth == 2 || bitDepth == 4 || bitDepth == 8 || bitDepth == 16;
    const bool validColor =
        colorType == 0 || colorType == 2 || colorType == 3 || colorType == 4 || colorType == 6;
    if (!validDepth || !validColor || compression != 0 || filter != 0 || interlace > 1) {
        return fail("PNG IHDR 参数非法");
    }
    if (outWidth) *outWidth = width;
    if (outHeight) *outHeight = height;
    return true;
}

bool isSupportedDibHeader(std::span<const std::uint8_t> headerData, std::size_t totalBytes,
                          std::string* error) {
    ParsedDibHeader parsed;
    return parseDibHeaderInfo(headerData, totalBytes, parsed, error);
}

std::optional<DecodedImage> decodeDibToBgra(std::span<const std::uint8_t> dib, std::string* error) {
    ParsedDibHeader header;
    if (!parseDibHeaderInfo(dib, dib.size(), header, error)) {
        return std::nullopt;
    }

    DecodedImage image;
    image.width = header.width;
    image.height = header.height;
    const std::size_t pixelCount =
        static_cast<std::size_t>(header.width) * static_cast<std::size_t>(header.height);
    image.bgra.resize(pixelCount * 4u);

    const std::uint8_t* pixels = dib.data() + header.pixelOffset;
    const std::size_t dstStride = static_cast<std::size_t>(header.width) * 4u;

    if (header.bpp == 24) {
        for (std::uint32_t y = 0; y < header.height; ++y) {
            const std::uint32_t srcRow = header.topDown ? y : (header.height - 1u - y);
            const std::uint8_t* src = pixels + static_cast<std::size_t>(srcRow) * header.stride;
            std::uint8_t* dst = image.bgra.data() + static_cast<std::size_t>(y) * dstStride;
            for (std::uint32_t x = 0; x < header.width; ++x) {
                dst[x * 4u + 0] = src[x * 3u + 0];
                dst[x * 4u + 1] = src[x * 3u + 1];
                dst[x * 4u + 2] = src[x * 3u + 2];
                dst[x * 4u + 3] = 255u;
            }
        }
        return image;
    }

    const bool standardBgraLayout =
        header.compression == kDibBiRgb ||
        (header.rMask == 0x00FF0000u && header.gMask == 0x0000FF00u &&
         header.bMask == 0x000000FFu && (header.aMask == 0u || header.aMask == 0xFF000000u));

    if (standardBgraLayout) {
        const bool forceOpaque = (header.compression != kDibBiRgb && header.aMask == 0u);
        std::uint8_t anyAlpha = 0;
        for (std::uint32_t y = 0; y < header.height; ++y) {
            const std::uint32_t srcRow = header.topDown ? y : (header.height - 1u - y);
            const std::uint8_t* src = pixels + static_cast<std::size_t>(srcRow) * header.stride;
            std::uint8_t* dst = image.bgra.data() + static_cast<std::size_t>(y) * dstStride;
            std::memcpy(dst, src, dstStride);
            if (forceOpaque) {
                for (std::uint32_t x = 0; x < header.width; ++x) {
                    dst[x * 4u + 3] = 255u;
                }
            } else {
                for (std::uint32_t x = 0; x < header.width; ++x) {
                    anyAlpha |= dst[x * 4u + 3];
                }
            }
        }
        // Opaque GDI 32bpp DIBs typically leave the 4th byte at 0 for every pixel.
        if (!forceOpaque && anyAlpha == 0u) {
            for (std::size_t i = 3; i < image.bgra.size(); i += 4u) {
                image.bgra[i] = 255u;
            }
        }
        return image;
    }

    const int rShift = std::countr_zero(header.rMask);
    const int gShift = std::countr_zero(header.gMask);
    const int bShift = std::countr_zero(header.bMask);
    const int aShift = header.aMask ? std::countr_zero(header.aMask) : 0;
    const std::uint32_t rMax = header.rMask >> rShift;
    const std::uint32_t gMax = header.gMask >> gShift;
    const std::uint32_t bMax = header.bMask >> bShift;
    const std::uint32_t aMax = header.aMask ? (header.aMask >> aShift) : 0u;
    std::uint8_t anyAlpha = 0;

    for (std::uint32_t y = 0; y < header.height; ++y) {
        const std::uint32_t srcRow = header.topDown ? y : (header.height - 1u - y);
        const std::uint8_t* src = pixels + static_cast<std::size_t>(srcRow) * header.stride;
        std::uint8_t* dst = image.bgra.data() + static_cast<std::size_t>(y) * dstStride;
        for (std::uint32_t x = 0; x < header.width; ++x) {
            const std::uint32_t pixel = loadLE32(src + static_cast<std::size_t>(x) * 4u);
            dst[x * 4u + 0] = extractMaskedChannel(pixel, header.bMask, bShift, bMax);
            dst[x * 4u + 1] = extractMaskedChannel(pixel, header.gMask, gShift, gMax);
            dst[x * 4u + 2] = extractMaskedChannel(pixel, header.rMask, rShift, rMax);
            const std::uint8_t a =
                header.aMask ? extractMaskedChannel(pixel, header.aMask, aShift, aMax) : 255u;
            dst[x * 4u + 3] = a;
            anyAlpha |= a;
        }
    }
    if (header.aMask != 0u && anyAlpha == 0u) {
        for (std::size_t i = 3; i < image.bgra.size(); i += 4u) {
            image.bgra[i] = 255u;
        }
    }
    return image;
}

Bytes encodeBgraToPng(std::span<const std::uint8_t> bgra, std::uint32_t width,
                      std::uint32_t height, std::string* error) {
    auto fail = [&](const std::string& msg) -> Bytes {
        if (error) *error = msg;
        return {};
    };
    if (width == 0 || height == 0 || width > kClipboardMaxImageDimension ||
        height > kClipboardMaxImageDimension ||
        static_cast<std::uint64_t>(width) * height > kClipboardMaxImagePixels) {
        return fail("PNG 编码尺寸超出上限");
    }
    const std::size_t rowBytes = static_cast<std::size_t>(width) * 4u;
    const std::size_t expectedBytes = rowBytes * static_cast<std::size_t>(height);
    if (bgra.size() < expectedBytes) {
        return fail("BGRA 像素缓冲区长度不足");
    }

    const auto& tables = deflateTables();
    Bytes zlibStream;
    zlibStream.reserve(std::min<std::size_t>(expectedBytes / 8u + 4096u, 4u * 1024u * 1024u));
    // RFC 1950 zlib header: CMF=0x78 (deflate, 32K window), FLG=0x01 (FCHECK valid).
    zlibStream.push_back(0x78u);
    zlibStream.push_back(0x01u);

    DeflateBitWriter writer{zlibStream};
    // Single final fixed-Huffman DEFLATE block: BFINAL=1, BTYPE=01 -> LSB-first bits 0b011.
    writer.writeBits(0b011u, 3);

    Adler32 adler;
    Bytes filteredRow(1u + rowBytes);
    const std::size_t rowLen = filteredRow.size();

    for (std::uint32_t y = 0; y < height; ++y) {
        const std::uint8_t* src = bgra.data() + static_cast<std::size_t>(y) * rowBytes;
        // PNG Sub filter (type 1) over RGBA scanlines turns flat runs into 0s (dist=1)
        // and linear gradients into constant 4-byte steps (dist=4).
        filteredRow[0] = 1u;
        std::uint8_t prevR = 0, prevG = 0, prevB = 0, prevA = 0;
        std::uint8_t* dst = filteredRow.data() + 1u;
        for (std::uint32_t x = 0; x < width; ++x) {
            const std::uint8_t b = src[x * 4u + 0];
            const std::uint8_t g = src[x * 4u + 1];
            const std::uint8_t r = src[x * 4u + 2];
            const std::uint8_t a = src[x * 4u + 3];
            dst[x * 4u + 0] = static_cast<std::uint8_t>(r - prevR);
            dst[x * 4u + 1] = static_cast<std::uint8_t>(g - prevG);
            dst[x * 4u + 2] = static_cast<std::uint8_t>(b - prevB);
            dst[x * 4u + 3] = static_cast<std::uint8_t>(a - prevA);
            prevR = r;
            prevG = g;
            prevB = b;
            prevA = a;
        }
        adler.update(filteredRow.data(), rowLen);

        const std::uint8_t* row = filteredRow.data();
        std::size_t i = 0;
        while (i < rowLen) {
            std::size_t bestLen = 0;
            std::uint8_t bestDistCode = 0;

            if (i >= 1u && row[i] == row[i - 1u]) {
                const std::uint8_t val = row[i];
                const std::size_t limit = std::min<std::size_t>(258u, rowLen - i);
                std::size_t len = 1u;
                while (len < limit && row[i + len] == val) ++len;
                if (len >= 3u) {
                    bestLen = len;
                    bestDistCode = 0u;  // distance = 1
                }
            }
            if (bestLen < 258u && i >= 4u && row[i] == row[i - 4u]) {
                const std::size_t limit = std::min<std::size_t>(258u, rowLen - i);
                std::size_t len = 1u;
                while (len < limit && row[i + len] == row[i + len - 4u]) ++len;
                if (len >= 3u && len > bestLen) {
                    bestLen = len;
                    bestDistCode = 3u;  // distance = 4
                }
            }

            if (bestLen >= 3u) {
                const std::uint16_t sym = tables.lenSym[bestLen];
                writer.writeBits(tables.litCode[sym], tables.litBits[sym]);
                if (tables.lenExtraBits[bestLen] > 0) {
                    writer.writeBits(tables.lenExtraVal[bestLen], tables.lenExtraBits[bestLen]);
                }
                writer.writeBits(tables.distCode[bestDistCode], 5);
                i += bestLen;
            } else {
                const std::uint8_t lit = row[i++];
                writer.writeBits(tables.litCode[lit], tables.litBits[lit]);
            }
        }
    }

    // End-of-block symbol 256 (7 bits).
    writer.writeBits(tables.litCode[256], tables.litBits[256]);
    writer.flushByte();
    storeBE32(zlibStream, adler.value());

    Bytes png;
    png.reserve(8u + 25u + 12u + zlibStream.size() + 12u);
    static constexpr std::array<std::uint8_t, 8> kPngSig = {
        0x89u, 0x50u, 0x4Eu, 0x47u, 0x0Du, 0x0Au, 0x1Au, 0x0Au};
    png.insert(png.end(), kPngSig.begin(), kPngSig.end());

    Bytes ihdr;
    ihdr.reserve(13u);
    storeBE32(ihdr, width);
    storeBE32(ihdr, height);
    ihdr.push_back(8u);  // bit depth
    ihdr.push_back(6u);  // RGBA
    ihdr.push_back(0u);  // compression method
    ihdr.push_back(0u);  // filter method
    ihdr.push_back(0u);  // interlace method
    appendPngChunk(png, "IHDR", ihdr.data(), ihdr.size());
    appendPngChunk(png, "IDAT", zlibStream.data(), zlibStream.size());
    appendPngChunk(png, "IEND", nullptr, 0);
    return png;
}

Bytes convertDibToPng(std::span<const std::uint8_t> dib, std::string* error,
                      const BgraPngEncoder& encoder) {
    auto decoded = decodeDibToBgra(dib, error);
    if (!decoded) return {};
    if (encoder) {
        auto encoded = encoder(decoded->bgra, decoded->width, decoded->height);
        if (!encoded.empty()) return encoded;
    }
    return encodeBgraToPng(decoded->bgra, decoded->width, decoded->height, error);
}

ResolvedClipboardImage resolveClipboardImage(
    const ClipboardImageFormatSource& pngSource,
    const ClipboardImageFormatSource& dibV5Source,
    const ClipboardImageFormatSource& dibSource,
    const BgraPngEncoder& encoder) {
    ResolvedClipboardImage out;

    if (pngSource.available) {
        if (pngSource.readFailed) {
            out.diagnostics.push_back("PNG 读取失败" +
                                      (pngSource.readError.empty() ? "" : ": " + pngSource.readError));
        } else if (pngSource.rawSize > kClipboardMaxRawPngBytes) {
            out.diagnostics.push_back("PNG 超过读取上限 (" + std::to_string(pngSource.rawSize) +
                                      " bytes / " + formatByteSizeMiB(pngSource.rawSize) + " > " +
                                      formatByteSizeMiB(kClipboardMaxRawPngBytes) + ")");
        } else if (pngSource.readBytes) {
            Bytes png = pngSource.readBytes();
            if (png.empty()) {
                out.diagnostics.push_back("PNG 数据为空");
            } else if (png.size() > kClipboardMaxRawPngBytes) {
                out.diagnostics.push_back("PNG 超过读取上限 (" + std::to_string(png.size()) +
                                          " bytes / " + formatByteSizeMiB(png.size()) + " > " +
                                          formatByteSizeMiB(kClipboardMaxRawPngBytes) + ")");
            } else {
                std::string pngErr;
                if (isValidPngHeader(png, png.size(), nullptr, nullptr, &pngErr)) {
                    out.rawBytes = png.size();
                    out.sourceFormat = "PNG";
                    out.reencodedFromDib = false;
                    out.png = std::move(png);
                    return out;
                }
                out.diagnostics.push_back("PNG 校验失败 (" + std::to_string(png.size()) +
                                          " bytes / " + formatByteSizeMiB(png.size()) + "): " + pngErr);
            }
        }
    }

    const std::pair<const char*, const ClipboardImageFormatSource*> dibCandidates[] = {
        {"CF_DIBV5", &dibV5Source},
        {"CF_DIB", &dibSource},
    };
    for (const auto& [name, src] : dibCandidates) {
        if (!src || !src->available) continue;
        if (src->readFailed) {
            out.diagnostics.push_back(std::string(name) + " 读取失败" +
                                      (src->readError.empty() ? "" : ": " + src->readError));
            continue;
        }
        if (src->rawSize > kClipboardMaxRawDibBytes) {
            out.diagnostics.push_back(std::string(name) + " 超过读取上限 (" +
                                      std::to_string(src->rawSize) + " bytes / " +
                                      formatByteSizeMiB(src->rawSize) + " > " +
                                      formatByteSizeMiB(kClipboardMaxRawDibBytes) + ")");
            continue;
        }
        if (!src->readBytes) continue;
        Bytes dib = src->readBytes();
        if (dib.empty()) {
            out.diagnostics.push_back(std::string(name) + " 数据为空");
            continue;
        }
        if (dib.size() > kClipboardMaxRawDibBytes) {
            out.diagnostics.push_back(std::string(name) + " 超过读取上限 (" +
                                      std::to_string(dib.size()) + " bytes / " +
                                      formatByteSizeMiB(dib.size()) + " > " +
                                      formatByteSizeMiB(kClipboardMaxRawDibBytes) + ")");
            continue;
        }
        std::string dibErr;
        Bytes png = convertDibToPng(dib, &dibErr, encoder);
        if (png.empty()) {
            out.diagnostics.push_back(std::string(name) + " 解码/转 PNG 失败 (" +
                                      std::to_string(dib.size()) + " bytes / " +
                                      formatByteSizeMiB(dib.size()) +
                                      (dibErr.empty() ? ")" : "): " + dibErr));
            continue;
        }
        if (png.size() > kClipboardMaxImageBytes) {
            out.diagnostics.push_back(std::string(name) + " 转 PNG 后超过上限 (" +
                                      std::to_string(png.size()) + " bytes / " +
                                      formatByteSizeMiB(png.size()) + " > " +
                                      formatByteSizeMiB(kClipboardMaxImageBytes) + ")");
            continue;
        }
        if (!out.diagnostics.empty()) {
            out.diagnostics.push_back("已回退使用 " + std::string(name) + " 转 PNG 成功");
        }
        out.rawBytes = dib.size();
        out.sourceFormat = name;
        out.reencodedFromDib = true;
        out.png = std::move(png);
        return out;
    }

    return out;
}

}  // namespace dfw
