#pragma once

#include <functional>
#include <memory>

#include "common/bytes.hpp"

#include <windows.h>

namespace dfw {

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

}  // namespace dfw
