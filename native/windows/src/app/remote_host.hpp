#pragma once

#include <cstdint>
#include <optional>
#include <span>
#include <string>
#include <string_view>
#include <utility>
#include <vector>

#include "common/bytes.hpp"
#include "common/json.hpp"

#ifdef _WIN32
#include "app/native_api.h"
#include "app/remote_apps.hpp"
#include <atomic>
#include <functional>
#include <mutex>
#include <thread>
#endif

namespace dfw {

enum class RemoteControlDirection { host, viewer };

struct EncodedH264Payload {
    bool keyFrame = false;
    Bytes sps;
    Bytes pps;
    Bytes avcc;
};

struct RemotePixelPoint {
    int x = 0;
    int y = 0;
};

struct AbsoluteMousePoint {
    std::int32_t x = 0;
    std::int32_t y = 0;
};

struct WindowsKeyMapping {
    std::uint16_t vk = 0;
    std::uint16_t scan = 0;
    bool extended = false;
    std::uint64_t modifierMask = 0;
};

struct ScrollWheelDelta {
    std::int32_t vertical = 0;
    std::int32_t horizontal = 0;
};

inline constexpr int remoteMaxEdge = 3840;
inline constexpr int remoteMaxPixels = remoteMaxEdge * 2160;

inline bool validRemoteFrameSize(std::uint32_t width, std::uint32_t height) {
    return width && height && width <= remoteMaxEdge && height <= remoteMaxEdge &&
           width % 2 == 0 && height % 2 == 0 && width * height <= remoteMaxPixels;
}

struct RemoteQualityConfig {
    int maxLongEdge = 1920;
    int targetFps = 60;
    int targetBitrate = 9'000'000;
    std::pair<int, int> pixelSize(int width, int height) const;
};

// Pure protocol & input-mapping helpers compiled on all platforms for unit testing.
Bytes makeRemoteViewStreamHeader(const Uuid& session, std::uint64_t generation);
bool isRemoteViewStreamHeader(std::span<const std::uint8_t> header,
                              const Uuid& session, std::uint64_t generation);
RemoteControlDirection classifyRemoteControlPacket(const Json& json,
                                                   std::string_view activeHostSessionId);
Bytes makeRemoteControlPacket(const std::string& type, Json::Object values);
std::optional<EncodedH264Payload> convertAnnexBToAvcc(std::span<const std::uint8_t> bitstream);
Bytes buildRemoteVideoPacket(const Uuid& sessionUuid,
                             std::uint16_t pixelWidth, std::uint16_t pixelHeight,
                             float logicalWidth, float logicalHeight,
                             std::uint64_t sequence, std::int64_t timestampNanos,
                             bool keyFrame,
                             std::span<const std::uint8_t> sps,
                             std::span<const std::uint8_t> pps,
                             std::span<const std::uint8_t> avcc);
RemotePixelPoint mapNormalizedToDisplayPixel(double nx, double ny,
                                             int displayX, int displayY,
                                             int displayWidth, int displayHeight);
AbsoluteMousePoint mapVirtualScreenToSendInputAbsolute(int px, int py,
                                                       int virtualLeft, int virtualTop,
                                                       int virtualWidth, int virtualHeight);
std::optional<WindowsKeyMapping> mapMacKeyCodeToWindows(std::uint16_t macKeyCode);
ScrollWheelDelta computeRemoteScrollDeltas(double deltaX, double deltaY, bool continuous,
                                           double& remainderX, double& remainderY);
RemoteQualityConfig remoteQualityConfig(std::string_view preset);
bool sameRemoteSessionId(std::string_view lhs, std::string_view rhs);
Bytes packBgra32ToBgr24(std::span<const std::uint8_t> bgra, int width, int height,
                        std::size_t srcStrideBytes = 0);

#ifdef _WIN32

class RemoteHost {
  public:
    // Sends a framed DF2VIEW1 packet ([u32 LE len][tag][body]) to the specified peer.
    using Send = std::function<void(const DeviceId&, Bytes, bool)>;
    using InputAllowed = std::function<bool()>;
    using Log = std::function<void(const std::string&, const char*, const char*)>;

    inline static std::atomic<DfwWindowCapture> windowCapture{nullptr};

    RemoteHost(Send send, InputAllowed inputAllowed, Log log);
    ~RemoteHost();

    void receiveControlJson(const DeviceId& peer, const std::string& text);
    void requestKeyFrame();
    void stopForPeer(const DeviceId& peer);
    void stop();
    bool active() const { return active_.load(); }
    std::string activeSessionId() const;

    struct Display {
        std::uint32_t id = 0;
        std::string name;
        std::wstring deviceName;
        int x = 0;
        int y = 0;
        int width = 0;
        int height = 0;
        double scale = 1.0;
        double refreshHz = 60.0;
        bool main = false;
    };

  private:
    void listDisplays(const DeviceId& peer, const std::string& requestID);
    void listApplications(const DeviceId& peer, const std::string& requestID);
    void startApp(const DeviceId& peer, const std::string& sessionID, WindowsApp app,
                  std::uint32_t windowID, const std::string& quality);
    void beginSession(const DeviceId& peer, const std::string& sessionID, const std::string& quality);
    bool resolveInputTarget(RemotePixelPoint* point = nullptr, double x = 0, double y = 0, bool mouseDown = false);
    void startDesktop(const DeviceId& peer, const std::string& sessionID,
                      std::uint32_t displayID, const std::string& quality);
    void switchDisplay(const DeviceId& peer, const std::string& sessionID,
                       std::uint32_t displayID);
    void updateQuality(const DeviceId& peer, const std::string& sessionID,
                       const std::string& quality);
    void stopSession(const DeviceId& peer, const std::string& sessionID, bool notify);
    void sendControl(const DeviceId& peer, const std::string& type, Json::Object values);
    void sendFailure(const DeviceId& peer, const std::string& sessionID,
                     const std::string& message, const std::string& code = "generic");
    void captureLoop(DeviceId peer, Display display, std::string sessionID,
                     std::string quality, int targetWidth, int targetHeight, int targetFPS,
                     int targetBitrate);
    void handleMouse(const Json& request);
    void handleScroll(const Json& request);
    void handleKey(const Json& request);
    void handleText(const Json& request);
    void handleSystemShortcut(const Json& request);
    void suspendAppInput();
    void releaseInput();
    bool matchesActivePeerAndSession(const DeviceId& peer, const std::string& sessionID) const;

    Send send_;
    InputAllowed inputAllowed_;
    Log log_;
    std::atomic<bool> stopRequested_{false};
    std::atomic<bool> active_{false};
    std::atomic<bool> paused_{false};
    std::atomic<bool> keyFrameRequested_{true};
    std::thread captureThread_;
    std::mutex listWorkerMutex_;
    std::thread listWorker_;
    std::thread appListWorker_;

    std::mutex inputMutex_;
    mutable std::mutex stateMutex_;
    DeviceId activePeer_{};
    bool hasActivePeer_ = false;
    std::string sessionID_;
    std::string quality_ = "balanced";
    Display display_;
    std::map<DeviceId, WindowsCatalog> catalogs_;
    std::optional<WindowsApp> app_;
    AppWindow window_;
    bool inputPermitted_ = true;
    double scrollRemainderX_ = 0.0;
    double scrollRemainderY_ = 0.0;
    std::vector<WindowsKeyMapping> heldKeys_;
    std::vector<std::uint8_t> heldButtons_;
};

#endif

}  // namespace dfw
