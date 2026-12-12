#pragma once

#include <cstddef>
#include <cstdint>
#include <functional>
#include <map>
#include <optional>
#include <span>
#include <string>
#include <string_view>
#include <vector>

#include "common/bytes.hpp"

namespace dfw {

// Unified single-object image/blob ceiling aligned across Windows and macOS
// (MaterializedClipboard.maximumBytes = 160 MiB). Covers 8K (7680x4320) 32-bit
// DIB (~126.6 MiB), worst-case 8K PNG, and high-detail 5K PNG (~48.1 MiB).
inline constexpr std::size_t kClipboardMaxImageBytes = 160 * 1024 * 1024;      // 160 MiB
inline constexpr std::size_t kClipboardMaxRawDibBytes = kClipboardMaxImageBytes;
inline constexpr std::size_t kClipboardMaxRawPngBytes = kClipboardMaxImageBytes;
inline constexpr std::size_t kClipboardMaxMarkupFormatBytes = 8 * 1024 * 1024; // 8 MiB (RTF/HTML)
inline constexpr std::uint32_t kClipboardMaxImageDimension = 32768;
inline constexpr std::uint64_t kClipboardMaxImagePixels = 64ULL * 1024ULL * 1024ULL;  // 64 Mi pixels (8K = 33.18M px, covers ultrawide/multi-monitor)

// Formats a byte count in MiB with one decimal place (e.g. "31.6 MiB") for diagnostics.
std::string formatByteSizeMiB(std::size_t bytes);

struct DecodedImage {
    std::uint32_t width = 0;
    std::uint32_t height = 0;
    Bytes bgra;  // top-down 32bpp BGRA (width * height * 4 bytes)
};

// Validates PNG signature, IHDR geometry/CRC32, and total size against
// kClipboardMaxRawPngBytes / kClipboardMaxImagePixels in O(1) time. `headerData`
// only needs to cover the first 33 bytes of the PNG stream.
bool isValidPngHeader(std::span<const std::uint8_t> headerData, std::size_t totalBytes,
                      std::uint32_t* outWidth = nullptr, std::uint32_t* outHeight = nullptr,
                      std::string* error = nullptr);

// Lightweight O(1) header + total-size check to decide whether a DIB payload can
// be decoded before copying large clipboard buffers. `headerData` only needs to
// cover the leading header/mask bytes (at least 56 bytes when available).
bool isSupportedDibHeader(std::span<const std::uint8_t> headerData, std::size_t totalBytes,
                          std::string* error = nullptr);

// Parses a Windows CF_DIB / CF_DIBV5 payload (BITMAPINFOHEADER / V2 / V3 / V4 / V5,
// 24bpp or 32bpp, BI_RGB / BI_BITFIELDS / BI_ALPHABITFIELDS, bottom-up or top-down)
// into top-down 32bpp BGRA pixels. Enforces kClipboardMaxRawDibBytes and
// kClipboardMaxImagePixels.
std::optional<DecodedImage> decodeDibToBgra(std::span<const std::uint8_t> dib,
                                            std::string* error = nullptr);

// Encodes top-down 32bpp BGRA pixels into a standard RFC-2083 PNG byte stream
// (portable zero-dependency RFC-1950/1951 DEFLATE encoder).
Bytes encodeBgraToPng(std::span<const std::uint8_t> bgra, std::uint32_t width,
                      std::uint32_t height, std::string* error = nullptr);

using BgraPngEncoder =
    std::function<Bytes(std::span<const std::uint8_t>, std::uint32_t, std::uint32_t)>;

// Validates and decodes a DIB buffer, then encodes it as PNG. An optional encoder
// override lets Win32 plug in WIC while sharing exact DIB parsing, size limits,
// and fallback encoding with cross-platform unit tests.
Bytes convertDibToPng(std::span<const std::uint8_t> dib, std::string* error = nullptr,
                      const BgraPngEncoder& encoder = {});

struct ClipboardImageFormatSource {
    bool available = false;
    std::size_t rawSize = 0;
    bool readFailed = false;
    std::string readError;
    std::function<Bytes()> readBytes;
};

struct ResolvedClipboardImage {
    Bytes png;
    std::string sourceFormat;  // "PNG", "CF_DIBV5", or "CF_DIB"
    std::size_t rawBytes = 0;
    bool reencodedFromDib = false;
    std::vector<std::string> diagnostics;
};

// Shared PNG -> CF_DIBV5 -> CF_DIB selection and fallback pipeline.
// Prefers a valid PNG directly (skipping DIB reads/re-encoding); if PNG is absent,
// oversized, unreadable, or invalid, falls back to CF_DIBV5 and then CF_DIB.
ResolvedClipboardImage resolveClipboardImage(
    const ClipboardImageFormatSource& pngSource,
    const ClipboardImageFormatSource& dibV5Source,
    const ClipboardImageFormatSource& dibSource,
    const BgraPngEncoder& encoder = {});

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

struct ImageShiftSignature {
    std::uint32_t width = 0;
    Bytes beforeShift;
    Bytes afterShift;

    bool echoes(const ImageShiftSignature& previous) const {
        return width != 0 && width == previous.width && !afterShift.empty() &&
               previous.beforeShift != previous.afterShift && afterShift == previous.beforeShift;
    }

    bool equals(const ImageShiftSignature& other) const {
        return width != 0 && width == other.width && !beforeShift.empty() && beforeShift == other.beforeShift &&
               afterShift == other.afterShift;
    }
};

ImageShiftSignature dibShiftSignature(Bytes bgra, std::uint32_t width, std::uint32_t height);

struct ClipboardFingerprint {
    ImageShiftSignature imageShift;
    Bytes rawHash;
    Bytes semanticHash;
    Bytes plainTextHash;
    std::uint32_t formatMask = 0;
    std::size_t totalBytes = 0;

    bool empty() const { return rawHash.empty(); }
};

// Remembers content that this device installed from a peer. A clipboard read
// matching that content is the receiving side's echo and must never be stored
// or offered to another peer, even when the OS re-encodes the bitmap.
class RemoteApplyGuard {
  public:
    static constexpr std::uint64_t kWindowMs = 5000;
    static constexpr std::uint64_t kMaximumMs = 10000;

    void note(const ClipboardFingerprint& fingerprint, std::uint64_t nowMs);
    bool shouldSuppress(const ClipboardFingerprint& fingerprint, std::uint64_t nowMs);
    void clear() { entries_.clear(); }

  private:
    struct Entry {
        ClipboardFingerprint fingerprint;
        std::uint64_t firstMs = 0;
        std::uint64_t seenMs = 0;
    };
    std::vector<Entry> entries_;
    std::uint64_t quietFirstMs_ = 0;
    std::uint64_t quietUntilMs_ = 0;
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
    // Images are re-encoded on every cross-device hop, so raw/semantic hashes
    // change even when the visible pixels do not. Count rapid image captures
    // as a burst regardless of payload identity and stop the flood.
    static constexpr std::uint64_t kImageLoopBurstWindowMs = 8000;
    static constexpr std::uint32_t kImageLoopBurstThreshold = 4;
    static constexpr std::uint64_t kImageLoopBlockDurationMs = 30000;

    LocalCaptureDecision evaluateLocalCapture(const ClipboardFingerprint& fp,
                                              bool isOwnPublication, std::uint64_t nowMs);

    // Applies the same burst protection before a remote image is written into
    // history or the local clipboard. Exact echoes are handled by
    // shouldIgnoreRemoteApply().
    LocalCaptureDecision evaluateRemoteApply(const ClipboardFingerprint& fp,
                                             std::uint64_t nowMs);

    bool shouldIgnoreRemoteApply(const ClipboardFingerprint& fp) const;

    void recordLocalCommitted(const ClipboardFingerprint& fp, std::uint64_t nowMs);
    void recordRemoteApplied(const ClipboardFingerprint& remoteFp,
                             const ClipboardFingerprint& readBackFp, std::uint64_t nowMs);
    void recordHistoryCopy(const ClipboardFingerprint& formatsFp,
                           const ClipboardFingerprint& readBackFp, std::uint64_t nowMs);

    const ClipboardFingerprint& active() const { return active_; }

  private:
    bool matchesActiveOrReadBack(const ClipboardFingerprint& fp) const;
    LocalCaptureDecision evaluateImageBurst(const ClipboardFingerprint& fp,
                                            std::uint64_t nowMs);

    ClipboardFingerprint active_;
    ClipboardFingerprint readBack_;
    ImageShiftSignature lastImageEcho_;
    std::uint64_t lastImageEchoAtMs_ = 0;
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

    std::uint64_t imageBurstWindowStartMs_ = 0;
    std::uint32_t imageBurstCount_ = 0;
    bool imageLoopBlocked_ = false;
    std::uint64_t imageLoopBlockedUntilMs_ = 0;
};

}  // namespace dfw
