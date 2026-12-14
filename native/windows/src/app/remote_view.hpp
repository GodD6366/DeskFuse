#pragma once

#include <algorithm>
#include <cmath>
#include <functional>
#include <memory>

#include "common/bytes.hpp"

#ifdef _WIN32
#include <windows.h>
#endif

namespace dfw {

// The same rectangle drives the blit and pointer normalization.
struct RemotePictureRect {
    int left, top, right, bottom;
};

enum class RemoteViewScale { adaptive, actualSize, fit };

inline RemotePictureRect remotePictureRect(int width, int height, int videoWidth, int videoHeight,
                                           RemoteViewScale scale, int panX = 0, int panY = 0) {
    if (width <= 0 || height <= 0 || videoWidth <= 0 || videoHeight <= 0) return {};
    int w = videoWidth, h = videoHeight;
    if (scale != RemoteViewScale::actualSize) {
        const bool byWidth = scale == RemoteViewScale::adaptive
            ? videoWidth >= videoHeight : double(width) / videoWidth <= double(height) / videoHeight;
        if (byWidth) {
            w = width;
            h = std::max(1, static_cast<int>(std::lround(double(width) * videoHeight / videoWidth)));
        } else {
            w = std::max(1, static_cast<int>(std::lround(double(height) * videoWidth / videoHeight)));
            h = height;
        }
    }
    const auto offset = [](int space, int pan) {
        return space >= 0 ? space / 2 : std::clamp(space / 2 + pan, space, 0);
    };
    const int left = offset(width - w, panX), top = offset(height - h, panY);
    return {left, top, left + w, top + h};
}

#ifdef _WIN32
struct RemoteTarget {
    enum class Kind { desktop, virtualDesktop, application };
    Kind kind = Kind::desktop;
    std::optional<std::uint32_t> display;
    std::string appID, bundleIdentifier, name, peerName;

    bool matches(const RemoteTarget& other) const {
        if (kind != other.kind) return false;
        if (kind == Kind::application && !bundleIdentifier.empty()) return bundleIdentifier == other.bundleIdentifier;
        return display == other.display && appID == other.appID;
    }
};

class RemoteViewWindow {
  public:
    RemoteViewWindow(HWND owner, RemoteTarget target, std::function<void(Bytes)> sendFramed);
    ~RemoteViewWindow();

    RemoteViewWindow(const RemoteViewWindow&) = delete;
    RemoteViewWindow& operator=(const RemoteViewWindow&) = delete;

    void show(bool enterFullScreen = false);
    bool alive() const;
    const std::string& appID() const;
    std::optional<std::uint32_t> displayID() const;
    bool matches(const RemoteTarget& target) const;
    void receive(const Bytes& framed);
    void disconnected();

  private:
    struct Impl;
    std::unique_ptr<Impl> impl_;
};
#endif

}  // namespace dfw
