#include "app/clipboard_format.hpp"

#include <algorithm>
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

bool ClipboardEchoGuard::shouldIgnoreRemoteApply(const ClipboardFingerprint& fp) const {
    return matchesActiveOrReadBack(fp);
}

void ClipboardEchoGuard::recordLocalCommitted(const ClipboardFingerprint& fp, std::uint64_t nowMs) {
    active_ = fp;
    readBack_ = {};
    activeUpdatedAtMs_ = nowMs;
}

void ClipboardEchoGuard::recordRemoteApplied(const ClipboardFingerprint& remoteFp,
                                             const ClipboardFingerprint& readBackFp,
                                             std::uint64_t nowMs) {
    active_ = remoteFp;
    readBack_ = readBackFp;
    activeUpdatedAtMs_ = nowMs;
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
    active_ = formatsFp;
    readBack_ = readBackFp;
    activeUpdatedAtMs_ = nowMs;
    burstPlainTextHash_.clear();
    burstFormatMask_ = 0;
    burstCount_ = 0;
    loopBlockedPlainTextHash_.clear();
    loopBlockedUntilMs_ = 0;
}

}  // namespace dfw
