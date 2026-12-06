#pragma once

#include <cstddef>
#include <cstdint>
#include <map>
#include <string>
#include <string_view>
#include <vector>

#include "common/bytes.hpp"

namespace dfw {

// Truncates Win32 text/markup clipboard buffers at the first NUL byte to remove
// GlobalSize() heap rounding and C-string terminators.
std::string trimTrailingNuls(std::string_view raw);
Bytes trimTrailingNuls(const Bytes& raw);

// Extracts the HTML fragment from a Windows CF_HTML clipboard payload.
// Prefers <!--StartFragment-->..<!--EndFragment--> markers so third-party tools
// with off-by-one numeric header offsets still round-trip cleanly, falls back to
// validated StartFragment/EndFragment and StartHTML/EndHTML offsets, and peels
// accidentally nested CF_HTML headers iteratively.
std::string stripCfHtmlHeader(std::string_view raw);

// Wraps an HTML fragment in a standard Microsoft CF_HTML 0.9 envelope with
// exact byte offsets and <!--StartFragment-->..<!--EndFragment--> markers.
// Strictly idempotent: any existing CF_HTML envelope is stripped before wrapping.
std::string wrapCfHtml(std::string_view html);

// Format mask bits used in ClipboardFingerprint.
inline constexpr std::uint32_t kClipFormatText = 1u << 0;
inline constexpr std::uint32_t kClipFormatHtml = 1u << 1;
inline constexpr std::uint32_t kClipFormatRtf = 1u << 2;
inline constexpr std::uint32_t kClipFormatImage = 1u << 3;

struct ClipboardFingerprint {
    Bytes rawHash;
    Bytes semanticHash;
    Bytes plainTextHash;
    std::uint32_t formatMask = 0;
    std::size_t totalBytes = 0;

    bool empty() const { return rawHash.empty(); }
};

// Computes raw and semantic fingerprints for a clipboard format map.
// If an image format is present and imagePixelHash is non-empty, semanticHash
// hashes the decoded pixel digest instead of compressed PNG/TIFF bytes so
// lossless cross-OS PNG re-encodings match.
ClipboardFingerprint computeClipboardFingerprint(const std::map<std::string, Bytes>& formats,
                                                 const Bytes& imagePixelHash = {});

struct LocalCaptureDecision {
    bool ignore = false;
    bool loopTripped = false;
};

// Stateful echo suppression & feedback-loop circuit breaker for clipboard sync.
// Pure logic (no Win32 / I/O dependencies) so every real sync and ping-pong
// scenario can be deterministically unit-tested.
class ClipboardEchoGuard {
  public:
    static constexpr std::uint64_t kLoopBurstWindowMs = 8000;
    static constexpr std::uint32_t kLoopBurstThreshold = 4;
    static constexpr std::uint64_t kLoopBlockDurationMs = 30000;

    LocalCaptureDecision evaluateLocalCapture(const ClipboardFingerprint& fp,
                                              bool isOwnPublication, std::uint64_t nowMs);

    bool shouldIgnoreRemoteApply(const ClipboardFingerprint& fp) const;

    void recordLocalCommitted(const ClipboardFingerprint& fp, std::uint64_t nowMs);
    void recordRemoteApplied(const ClipboardFingerprint& remoteFp,
                             const ClipboardFingerprint& readBackFp, std::uint64_t nowMs);
    void recordHistoryCopy(const ClipboardFingerprint& formatsFp,
                           const ClipboardFingerprint& readBackFp, std::uint64_t nowMs);

    const ClipboardFingerprint& active() const { return active_; }

  private:
    bool matchesActiveOrReadBack(const ClipboardFingerprint& fp) const;

    ClipboardFingerprint active_;
    ClipboardFingerprint readBack_;
    std::uint64_t activeUpdatedAtMs_ = 0;

    // Rapid ping-pong loop detector (guards against unknown third-party tools
    // that mutate markup on every round-trip while keeping plain text identical).
    Bytes burstPlainTextHash_;
    std::uint32_t burstFormatMask_ = 0;
    std::uint64_t burstWindowStartMs_ = 0;
    std::uint32_t burstCount_ = 0;

    Bytes loopBlockedPlainTextHash_;
    std::uint32_t loopBlockedFormatMask_ = 0;
    std::uint64_t loopBlockedUntilMs_ = 0;
};

}  // namespace dfw
