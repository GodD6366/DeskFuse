#pragma once

#ifdef _WIN32

#include <atomic>
#include <functional>
#include <string>
#include <thread>
#include <vector>

#include "common/bytes.hpp"
#include "common/json.hpp"

namespace dfw {

class RemoteHost {
  public:
    using Send = std::function<void(Bytes)>;
    using InputAllowed = std::function<bool()>;
    using Log = std::function<void(const std::string&, const char*, const char*)>;

    RemoteHost(Send send, InputAllowed inputAllowed, Log log);
    ~RemoteHost();

    void receive(Bytes bytes);
    void stop();
    bool active() const { return active_.load(); }

    struct Display {
        std::uint32_t id = 0;
        std::string name;
        int x = 0;
        int y = 0;
        int width = 0;
        int height = 0;
        double scale = 1.0;
        bool main = false;
    };

  private:

    void receivePacket(std::uint8_t tag, std::span<const std::uint8_t> body);
    void receiveControl(const std::string& text);
    void listDisplays(const std::string& requestID);
    void startDesktop(const std::string& sessionID, std::uint32_t displayID,
                      const std::string& quality);
    void stopSession(const std::string& sessionID, bool notify);
    void sendControl(const std::string& type, Json::Object values);
    void sendFailure(const std::string& sessionID, const std::string& message,
                     const std::string& code = "generic");
    void captureLoop(Display display, std::string sessionID, int targetWidth, int targetHeight,
                     int targetFPS, bool inputPermitted);
    void handleMouse(const Json& value);
    void handleScroll(const Json& value);
    void handleKey(const Json& value);
    void handleText(const Json& value);
    void handleShortcut(const Json& value);
    void releaseInput();

    Send send_;
    InputAllowed inputAllowed_;
    Log log_;
    std::atomic<bool> stopRequested_{false};
    std::atomic<bool> active_{false};
    std::atomic<bool> paused_{false};
    std::atomic<bool> keyFrameRequested_{true};
    std::thread captureThread_;
    std::vector<std::uint8_t> inbound_;
    std::string sessionID_;
    Display display_;
    int sourceWidth_ = 0;
    int sourceHeight_ = 0;
    double sourceScale_ = 1.0;
    bool inputPermitted_ = false;
    std::vector<std::uint16_t> heldKeys_;
    std::vector<std::uint8_t> heldButtons_;
};

}  // namespace dfw

#endif
