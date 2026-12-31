#pragma once

#include <algorithm>
#include <cmath>
#include <cstdint>
#include <map>
#include <optional>
#include <string>
#include <string_view>
#include <vector>

#include "common/json.hpp"
#include "protocol/wire.hpp"

namespace dfw {

enum class ScreenEdge : std::uint8_t {
    left = 0,
    right = 1,
    above = 2,
    below = 3,
};

inline ScreenEdge oppositeEdge(ScreenEdge e) {
    switch (e) {
        case ScreenEdge::left: return ScreenEdge::right;
        case ScreenEdge::right: return ScreenEdge::left;
        case ScreenEdge::above: return ScreenEdge::below;
        case ScreenEdge::below: return ScreenEdge::above;
    }
    return ScreenEdge::left;
}

inline bool isVerticalEdge(ScreenEdge e) {
    return e == ScreenEdge::left || e == ScreenEdge::right;
}

inline const char* edgeName(ScreenEdge e) {
    switch (e) {
        case ScreenEdge::left: return "left";
        case ScreenEdge::right: return "right";
        case ScreenEdge::above: return "above";
        case ScreenEdge::below: return "below";
    }
    return "right";
}

struct LayoutRect {
    double x = 0;
    double y = 0;
    double width = 0;
    double height = 0;

    bool operator==(const LayoutRect&) const = default;

    double minX() const { return x; }
    double maxX() const { return x + width; }
    double minY() const { return y; }
    double maxY() const { return y + height; }
    double midX() const { return x + width * 0.5; }
    double midY() const { return y + height * 0.5; }
    bool contains(double px, double py) const {
        return px >= x && px < x + width && py >= y && py < y + height;
    }
};

inline double effectiveDisplayScale(const DisplayDescriptor& d, double fallbackScale = 1.0) {
    if (std::isfinite(d.scale) && d.scale >= 0.5 && d.scale <= 6.0) return d.scale;
    if (std::isfinite(fallbackScale) && fallbackScale >= 0.5 && fallbackScale <= 6.0) return fallbackScale;
    return 1.0;
}

inline DisplayDescriptor toLogicalDisplay(const DisplayDescriptor& d, double fallbackScale = 1.0) {
    const double s = effectiveDisplayScale(d, fallbackScale);
    DisplayDescriptor out = d;
    out.x = std::round(d.x / s);
    out.y = std::round(d.y / s);
    out.width = std::max(1.0, std::round(d.width / s));
    out.height = std::max(1.0, std::round(d.height / s));
    out.scale = s;
    return out;
}

struct RemotePointerAxis {
    double position = 0;
    long absolute(double logicalOrigin, double scale, long start, long end, int desktopStart, int desktopSize) const {
        const auto pixel = std::clamp(std::round(start + (position - logicalOrigin) * scale),
                                      static_cast<double>(start), static_cast<double>(end - 1));
        return static_cast<long>(std::floor((pixel - desktopStart + 0.5) * 65536.0 / std::max(1, desktopSize)));
    }
};

struct LayoutDisplay {
    std::string deviceFingerprint;
    std::string displayId;
    std::string name;
    bool isLocal = false;
    LayoutRect frame;         // 2D logical layout space (pt)
    LayoutRect nativeBounds;  // OS coordinate space (Win32 px or Mac CG pt)
    LayoutRect advertisedBounds;  // InputLease targets, always in logical points

    double layoutScale() const {
        const double x = frame.width / advertisedBounds.width;
        const double y = frame.height / advertisedBounds.height;
        const double scale = std::round(x * 100.0) / 100.0;
        // Ignore legacy non-uniform frames, matching the macOS editor.
        return scale >= 0.5 && scale <= 2.0 && std::abs(x - scale) < 1e-8 &&
               std::abs(y - scale) < 1e-8 ? scale : 1.0;
    }
};

struct LayoutScaleEdit {
    bool local = false;
    double scale = 1.0;  // Absolute layout units per advertised logical point.
    int corner = 4;      // Top left, top right, bottom left, bottom right, or centre.
};

struct LayoutSeam {
    std::string sourceDevice;
    std::string sourceDisplayId;
    ScreenEdge sourceEdge = ScreenEdge::right;
    std::string targetDevice;
    std::string targetDisplayId;
    ScreenEdge targetEdge = ScreenEdge::left;
    double overlapLow = 0;
    double overlapHigh = 0;
    double seamCoord = 0;
    bool crossDevice = true;
};

struct SnapResult {
    double dx = 0;
    double dy = 0;
    bool snapped = false;
    std::optional<double> guideX;
    std::optional<double> guideY;
    std::optional<ScreenEdge> attachedEdge;
};

struct CrossingDecision {
    bool crossed = false;
    std::string sourceDevice;
    std::string sourceDisplayId;
    std::string targetDevice;
    std::string targetDisplayId;
    bool targetIsLocal = false;
    double entryX = 0;
    double entryY = 0;
    ScreenEdge sourceEdge = ScreenEdge::left;
    double outward = 0;
    double cornerFraction = 1;
    double seamFraction = 1;
};

class ScreenLayoutEngine {
  public:
    static constexpr double kContactTolerance = 0.5;
    static constexpr double kMinSeamLength = 1.0;
    static constexpr double kLocalEdgeInset = 2.0;

    void rebuild(const std::string& localFp,
                 const std::vector<DisplayDescriptor>& localDisplays,
                 double localScale,
                 const std::string& peerFp,
                 const std::vector<DisplayDescriptor>& peerDisplays,
                 bool peerIncluded,
                 std::optional<std::pair<double, double>> savedPeerOffset);

    SnapResult previewMovePeer(double dx, double dy, std::optional<double> snapDistance) const;
    std::optional<std::pair<double, double>> commitMovePeer(double dx, double dy);
    std::optional<ScreenLayoutEngine> scaled(const LayoutScaleEdit& edit) const;

    // ScreenLayoutStore schema 1. Apply only to the current topology, keeping
    // native injection bounds and device identities under local ownership.
    std::optional<Bytes> encodeLayoutSync(std::uint64_t revision) const;
    bool applyLayoutSync(const Bytes& payload, bool savedLocally = false);

    const std::vector<LayoutDisplay>& displays() const { return displays_; }
    const std::vector<LayoutSeam>& seams() const { return seams_; }
    std::optional<std::pair<double, double>> peerOffset() const { return peerOffset_; }

    const LayoutDisplay* findDisplay(const std::string& deviceFp,
                                     const std::string& displayId) const;
    const LayoutDisplay* localDisplayAt(double nativeX, double nativeY) const;

    CrossingDecision decideCrossing(const std::string& activeDeviceFp,
                                    const std::string& activeDisplayId,
                                    double prevX, double prevY,
                                    double curX, double curY,
                                    bool pointerIsClamped) const;

    Json toJson(const std::string& localDeviceName, const std::string& peerName,
                bool peerOnline, const std::string& activeRemoteDisplayId) const;

  private:
    void recomputeSeams();
    bool hasPeerSeam() const;
    static bool groupsOverlap(const std::vector<LayoutRect>& moving,
                              const std::vector<LayoutRect>& stationary,
                              double dx, double dy);

    std::string localFp_;
    std::string peerFp_;
    std::vector<LayoutDisplay> displays_;
    std::vector<LayoutSeam> seams_;
    std::optional<std::pair<double, double>> peerOffset_;
};

// Matches macOS PeerLinkLocality in DeskFuseCore/Input/InputSharingEnvironment.swift.
enum class PeerLinkLocality : std::uint8_t {
    unknown = 0,
    thunderboltDirect = 1,
    sameLan = 2,
    remoteTunnel = 3,
};

bool isValidWifiSsid(std::string_view value);
std::optional<std::string> sanitizeWifiSsid(const std::optional<std::string>& ssid);
bool isPeerOnSameDesk(const std::optional<std::string>& localSsid,
                      const std::optional<std::string>& peerSsid,
                      PeerLinkLocality locality,
                      bool includedInLayout);

// Matches macOS InputLocalRoleState in DeskFuseCore/Input/InputSharingEnvironment.swift.
enum class InputRoleState : std::uint8_t {
    waitingForController = 0,
    activeController = 1,
    controlled = 2,
    controlledPaused = 3,
    controllerSuspended = 4,
};

inline const char* roleStateName(InputRoleState state) {
    switch (state) {
        case InputRoleState::waitingForController: return "waitingForController";
        case InputRoleState::activeController: return "activeController";
        case InputRoleState::controlled: return "controlled";
        case InputRoleState::controlledPaused: return "controlledPaused";
        case InputRoleState::controllerSuspended: return "controllerSuspended";
    }
    return "waitingForController";
}

class InputRoleMachine {
  public:
    static constexpr std::uint64_t kPeerPresenceTimeoutMs = 12000;

    void configure(const std::string& localFp, const std::string& peerFp,
                   bool localControllerEnabled, std::optional<std::uint64_t> localClaimedAtMs);

    void setLocalSsid(std::optional<std::string> ssid);
    void setPeerLinkContext(PeerLinkLocality locality, bool includedInLayout);
    void setPeerDisconnected();
    void updateMeshController(const std::string& peer, const InputLeaseMessage& presence,
                              PeerLinkLocality locality, bool included, std::uint64_t nowMs);
    void removeMeshController(const std::string& peer);
    bool allowsMeshController(const std::string& peer) const;
    const std::string& electedMeshController() const { return electedMeshController_; }

    std::vector<InputLeaseMessage> enableLocalController(const DeviceId& localId,
                                                         std::uint64_t wallMs,
                                                         std::uint64_t nowMs);
    std::vector<InputLeaseMessage> stopLocalController(std::uint64_t nowMs);
    InputLeaseMessage closeIncomingControl();
    InputLeaseMessage resumeIncomingControl();

    void onPeerPresence(bool isController, std::optional<std::uint64_t> claimedAtMs,
                        bool receiverPaused, std::uint64_t nowMs,
                        std::optional<std::string> peerSsid = std::nullopt);
    void onPeerSelection(const std::string& selectedFp, std::uint64_t wallMs,
                         std::optional<std::string> peerSsid = std::nullopt);

    void tick(std::uint64_t nowMs, bool peerConnected, bool hasActiveIncomingLease);

    InputLeaseMessage presenceMessage(const DeviceId& localId) const;

    InputRoleState roleState(bool peerConnected, bool hasActiveIncomingLease) const;
    bool localControllerEnabled() const { return localControllerEnabled_; }
    std::optional<std::uint64_t> localClaimedAtMs() const { return localClaimedAtMs_; }
    const std::optional<std::string>& localSsid() const { return localSsid_; }
    const std::optional<std::string>& peerSsid() const { return peerSsid_; }
    PeerLinkLocality peerLocality() const { return peerLocality_; }
    bool peerIsSameDesk() const;
    bool peerIsController() const { return peerPresent_ && peerIsController_; }
    bool peerReceiverPaused() const { return peerPresent_ && peerReceiverPaused_; }
    bool receiverPausedByUser() const { return receiverPaused_; }
    bool shouldAllowIncomingControl(bool peerConnected, bool peerSupportsEnv) const;

  private:
    struct MeshClaim {
        std::uint64_t claim;
        std::uint64_t seen;
        std::optional<std::string> ssid;
        PeerLinkLocality locality;
        bool included;
    };
    std::map<std::string, MeshClaim> meshClaims_;
    std::string electedMeshController_;
    std::string localFp_;
    std::string peerFp_;
    bool localControllerEnabled_ = false;
    std::optional<std::uint64_t> localClaimedAtMs_;
    bool localSuspended_ = false;
    bool receiverPaused_ = false;
    std::optional<std::uint64_t> pausedPeerClaimedAtMs_;

    std::optional<std::string> localSsid_;
    std::optional<std::string> peerSsid_;
    PeerLinkLocality peerLocality_ = PeerLinkLocality::unknown;
    bool peerIncludedInLayout_ = true;

    bool peerPresent_ = false;
    bool peerIsController_ = false;
    bool peerReceiverPaused_ = false;
    std::optional<std::uint64_t> peerClaimedAtMs_;
    std::uint64_t peerSeenAtMs_ = 0;
};

}  // namespace dfw
