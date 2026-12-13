#pragma once

#include <algorithm>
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

inline RemotePictureRect remotePictureRect(int width, int height, int videoWidth, int videoHeight, bool fullScreen) {
    if (width <= 0 || height <= 0 || videoWidth <= 0 || videoHeight <= 0) return {};
    if (fullScreen) return {0, 0, width, height};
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
