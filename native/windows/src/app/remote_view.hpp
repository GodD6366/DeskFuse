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

inline RemotePictureRect remotePictureRect(int width, int height, int videoWidth, int videoHeight,
                                           bool fullScreen, int pan = 0) {
    if (width <= 0 || height <= 0 || videoWidth <= 0 || videoHeight <= 0) return {};
    if (fullScreen) {
        // Scale the source's long edge to the matching monitor dimension.
        const auto offset = [pan](int space) {
            return space >= 0 ? space / 2 : std::clamp(space / 2 + pan, space, 0);
        };
        if (videoWidth >= videoHeight) {
            const int h = std::max(1, static_cast<int>(std::lround(double(width) * videoHeight / videoWidth)));
            const int top = offset(height - h);
            return {0, top, width, top + h};
        }
        const int w = std::max(1, static_cast<int>(std::lround(double(height) * videoWidth / videoHeight)));
        const int left = offset(width - w);
        return {left, 0, left + w, height};
    }
    const auto ratio = std::min(double(width) / videoWidth, double(height) / videoHeight);
    const int w = static_cast<int>(videoWidth * ratio), h = static_cast<int>(videoHeight * ratio);
    const int left = (width - w) / 2, top = (height - h) / 2;
    return {left, top, left + w, top + h};
}

#ifdef _WIN32
class RemoteViewWindow {
  public:
    RemoteViewWindow(HWND owner, std::function<void(Bytes)> sendFramed, std::function<void()> stop);
    ~RemoteViewWindow();

    RemoteViewWindow(const RemoteViewWindow&) = delete;
    RemoteViewWindow& operator=(const RemoteViewWindow&) = delete;

    void show();
    void receive(Bytes framedOrChunk);
    void disconnected();

  private:
    struct Impl;
    std::unique_ptr<Impl> impl_;
};
#endif

}  // namespace dfw
