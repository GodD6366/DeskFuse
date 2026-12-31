#pragma once

#include <atomic>
#include <filesystem>
#include <functional>
#include <map>
#include <memory>
#include <optional>
#include <string>
#include <vector>

#include "common/bytes.hpp"
#include "protocol/wire.hpp"

namespace dfw {

struct ImageShiftSignature;

struct ClipboardSnapshot {
    std::uint64_t serial = 0;
    std::map<std::string, Bytes> formats;
    bool isOwnPublication = false;
    bool isConcealed = false;
    std::vector<std::filesystem::path> files;
};

enum class ClipboardReadStatus {
    ok,          // Opened clipboard and read at least one supported format
    openFailed,  // Clipboard is currently locked/busy; caller may retry later
    empty,       // Opened clipboard cleanly, but no supported non-empty format was present
};

struct ClipboardReadResult {
    ClipboardReadStatus status = ClipboardReadStatus::empty;
    ClipboardSnapshot snapshot;
    std::string captureSummary;  // Format(s) and byte count(s) actually captured, for diagnostics
    std::string diagnostic;      // Failure, limit, or fallback details for diagnostics

    bool hasSnapshot() const {
        return status == ClipboardReadStatus::ok && !snapshot.formats.empty();
    }
};

struct InjectionEvent {
    enum class Kind {
        anchor,
        move,
        keyDown,
        keyUp,
        keyRepeat,
        buttonDown,
        buttonUp,
        scrollContinuous,
        scrollDiscrete,
    };
    Kind kind = Kind::move;
    InputControl control;
    double x = 0;
    double y = 0;
};

struct InjectionBatch {
    std::string displayId;
    std::vector<InjectionEvent> events;
};

struct CaptureEvent {
    enum class Kind { keyDown, keyUp, buttonDown, buttonUp, move, scroll, emergency };
    Kind kind = Kind::move;
    InputControl control;
    int dx = 0;
    int dy = 0;
    double scrollX = 0;
    double scrollY = 0;
};

struct EdgeSample {
    double prevX = 0;
    double prevY = 0;
    double curX = 0;
    double curY = 0;
    bool localActivation = false;
    bool keyboardActivation = false;
    bool leftButtonHeld = false;
};

// One native drag runs on its own STA. The probe publishes paths before done;
// on a receiving drag the engine publishes verified local paths before ready.
struct FileDragJob {
    std::atomic<bool> cancelled{}, released{}, ready{}, done{};
    std::vector<std::filesystem::path> paths;
    Bytes summary;
    bool dropped = false;
    std::filesystem::path temporary;
    ~FileDragJob() {
        if (!temporary.empty()) {
            std::error_code ignored;
            std::filesystem::remove_all(temporary, ignored);
        }
    }
};

// Platform boundary. All methods are called on the engine thread except
// clipboardSerial(), which must be lock-free/atomic on the platform side.
class Platform {
  public:
    virtual ~Platform() = default;
    virtual std::vector<DisplayDescriptor> displays() = 0;
    virtual std::optional<std::uint16_t> windowsRdpPort() { return std::nullopt; }
    virtual double displayScale() { return 1.0; }
    virtual Bytes localWallpaperJpeg() { return {}; }
    virtual bool startClipboardNotifications() { return false; }
    virtual void stopClipboardNotifications() {}
    // Consume queued notifications. Without a listener, the engine checks the serial.
    virtual bool clipboardMayHaveChanged() { return true; }
    virtual std::uint64_t clipboardSerial() = 0;
    virtual ClipboardReadResult readClipboard() = 0;
    virtual ClipboardReadResult readClipboardWithFiles() { return readClipboard(); }
    virtual bool clipboardContainsFiles() { return false; }
    virtual bool writeClipboardFiles(const std::vector<std::filesystem::path>&, std::uint64_t) { return false; }
    virtual bool writeClipboard(const std::map<std::string, Bytes>& formats) = 0;
    virtual bool writeClipboard(const std::map<std::string, Bytes>& formats, bool concealed) {
        (void)concealed;
        return writeClipboard(formats);
    }
    virtual Bytes imagePixelHash(const Bytes& imageBytes, ImageShiftSignature* = nullptr) {
        (void)imageBytes;
        return {};
    }
    // Call only after peer, role and display validation. Wake is a one-shot
    // request, never a persistent power override or a desktop switch.
    bool prepareIncomingInput() {
        requestDisplayWake();
        return inputDesktopAvailable();
    }
    virtual void requestDisplayWake() {}
    virtual bool inputDesktopAvailable() { return true; }
    virtual void applyInput(const InjectionBatch& batch) = 0;
    virtual void releaseInput() = 0;
    virtual bool foregroundWindowChanged() const { return false; }
    virtual bool pollForegroundGame() { return false; }
    virtual bool foregroundFullscreen() { return false; }
    virtual void setCursorPosition(double x, double y) {
        (void)x;
        (void)y;
    }
    virtual bool startEdgeMonitor(std::function<void(const EdgeSample&)> callback) {
        (void)callback;
        return false;
    }
    virtual void setHandoffOnly(bool) {}
    virtual void setSharedDevices(bool, bool) {}
    virtual void setGroupPauseMonitor(bool) {}
    virtual bool consumeGroupPauseHold() { return false; }
    virtual bool leftButtonHeld() const { return false; }
    virtual bool cancelLocalFileDrag() { return false; }
    virtual bool startFileDrag(const std::shared_ptr<FileDragJob>&, bool /*probe*/) { return false; }
    virtual void wakeFileDrag() {}
    virtual void stopEdgeMonitor() {}
    virtual bool startCapture(std::function<void(const CaptureEvent&)> callback) {
        (void)callback;
        return false;
    }
    virtual void stopCapture() {}
    virtual std::string deviceName() { return "Windows PC"; }
    virtual std::optional<std::string> currentWifiSsid() { return std::nullopt; }
    virtual std::filesystem::path downloadsDirectory() { return {}; }
    virtual std::string dataDirectory() = 0;
    virtual void log(const std::string& line) = 0;
};

std::unique_ptr<Platform> makeWin32Platform(const std::string& directory);

}  // namespace dfw
