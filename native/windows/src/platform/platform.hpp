#pragma once

#include <functional>
#include <map>
#include <memory>
#include <string>
#include <vector>

#include "common/bytes.hpp"
#include "protocol/wire.hpp"

namespace dfw {

struct ClipboardSnapshot {
    std::uint64_t serial = 0;
    std::map<std::string, Bytes> formats;
    bool isOwnPublication = false;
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
};

// Platform boundary. All methods are called on the engine thread except
// clipboardSerial(), which must be lock-free/atomic on the platform side.
class Platform {
  public:
    virtual ~Platform() = default;
    virtual std::vector<DisplayDescriptor> displays() = 0;
    virtual double displayScale() { return 1.0; }
    virtual Bytes localWallpaperJpeg() { return {}; }
    virtual std::uint64_t clipboardSerial() = 0;
    virtual std::optional<ClipboardSnapshot> readClipboard() = 0;
    virtual bool writeClipboard(const std::map<std::string, Bytes>& formats) = 0;
    virtual Bytes imagePixelHash(const Bytes& imageBytes) {
        (void)imageBytes;
        return {};
    }
    virtual void applyInput(const InjectionBatch& batch) = 0;
    virtual void releaseInput() = 0;
    virtual void setCursorPosition(double x, double y) {
        (void)x;
        (void)y;
    }
    virtual bool startEdgeMonitor(std::function<void(const EdgeSample&)> callback) {
        (void)callback;
        return false;
    }
    virtual void stopEdgeMonitor() {}
    virtual bool startCapture(std::function<void(const CaptureEvent&)> callback) {
        (void)callback;
        return false;
    }
    virtual void stopCapture() {}
    virtual std::string deviceName() { return "Windows PC"; }
    virtual std::string dataDirectory() = 0;
    virtual void log(const std::string& line) = 0;
};

std::unique_ptr<Platform> makeWin32Platform(const std::string& directory);

}  // namespace dfw
