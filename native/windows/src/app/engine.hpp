#pragma once

#include <atomic>
#include <deque>
#include <map>
#include <memory>
#include <mutex>
#include <optional>
#include <set>
#include <string>
#include <thread>
#include <vector>

#include "common/tls.hpp"
#include "platform/platform.hpp"
#include "protocol/mux.hpp"
#include "protocol/wire.hpp"

namespace dfw {

enum class EnginePhase {
    stopped,
    idle,
    pairing,
    connecting,
    active,
    error,
};

struct EngineSnapshot {
    EnginePhase phase = EnginePhase::idle;
    std::string status;
    std::string peerName;
    std::string peerFingerprint;
    std::string localFingerprint;
    bool trusted = false;
    bool connected = false;
    bool clipboardEnabled = true;
    bool inputAllowed = false;
    bool canControl = false;
    bool controlling = false;
    std::string host;
    std::uint16_t mainPort = 0;
    std::uint64_t receivedControl = 0;
    std::uint64_t sentControl = 0;
    std::vector<std::string> log;
};

struct EngineCommand {
    enum class Kind {
        pair,
        connect,
        disconnect,
        setClipboard,
        setInput,
        setAddress,
        controlMac,
        capture,
        quit,
    };
    Kind kind = Kind::disconnect;
    std::string host;
    std::uint16_t port = 0;
    bool enabled = false;
    CaptureEvent capture;
};

struct StoredConfig {
    bool trusted = false;
    DeviceId peer{};
    Bytes pairingContext;
    std::string peerName;
    std::string host;
    std::uint16_t mainPort = 0;
    bool clipboardEnabled = true;
    bool inputAllowed = false;
};

class Engine {
  public:
    Engine(Platform& platform, std::string dataDirectory);
    ~Engine();
    void start();
    void stop();
    void post(EngineCommand command);
    EngineSnapshot snapshot();

  private:
    struct Link;
    struct OutgoingClip {
        ClipboardOffer offer;
        std::map<Uuid, Bytes> blobs;
        std::uint64_t deadline = 0;
    };
    struct IncomingClip {
        ClipboardOffer offer;
        std::map<std::string, Bytes> downloaded;
        std::string currentType;
        Uuid requestId{};
        Bytes currentBytes;
        std::uint64_t deadline = 0;
        bool applied = false;
    };
    struct LeaseState {
        Uuid leaseId{};
        std::string displayId;
        std::uint64_t topology = 0;
        std::uint64_t expiresAt = 0;
        std::uint64_t ttl = 0;
    };

    void run();
    void step();
    void handleCommand(const EngineCommand& command);
    void beginPairing(const std::string& host, std::uint16_t port);
    void beginMain(const std::string& host, std::uint16_t port);
    void commitPairing();
    void disconnect(bool keepTrust);
    void loadConfig();
    void saveConfig();
    bool loadTrustedConfig();
    void setPhase(EnginePhase phase, const std::string& status);

    std::unique_ptr<Link> makeLink(const std::string& host, std::uint16_t port,
                                   const std::string& alpn,
                                   std::optional<DeviceId> expectedPin,
                                   const std::string& label);
    void closeLink(std::unique_ptr<Link>& link, const std::string& reason);
    void pollLink(Link& link);
    void pumpWrites(Link& link);
    void handleFrame(Link& link, const MuxEvent& event);
    void onLinkFailure(Link& link);
    void handleBody(Link& link, Channel channel, const Bytes& body);
    void handlePairingBody(Link& link, const Bytes& body);
    void handleControlBody(Link& link, const Bytes& body);
    void handleInputBody(Link& link, Channel channel, const Bytes& body);
    void sendPairing(Link& link, const PairingMessage& message);
    void sendControl(const Bytes& body);
    void sendLease(const InputLeaseMessage& message);
    void sendInputPacket(const InputPacket& packet);
    void activateMain();
    void tick(std::uint64_t now);
    void announceTargets(bool force = false);
    void handleLease(const InputLeaseMessage& message);
    void handleIncomingPacket(const InputPacket& packet);
    void revokeLease(std::uint8_t reason);
    void toggleControlMac();
    void startControlMac();
    void stopControlMac(bool notifyPeer);
    void beginControllerGrant(const InputLeaseMessage& grant);
    void handleCapture(const CaptureEvent& event);
    void sendControllerTransition(std::optional<SemanticInput> semantic, bool leave);
    void sendControllerMotion();
    void sendControllerEnter();
    void clipboardTick(std::uint64_t now);
    void sendLocalClipboard(bool force = false);
    void receiveClipboard(const ClipboardMessage& message);
    void startClipboardDownload(IncomingClip& job);
    void applyIncomingClipboard(IncomingClip& job);
    void appendLog(const std::string& line);
    void updateSnapshot();

    Platform& platform_;
    std::string directory_;
    StoredConfig config_;
    std::optional<Identity> identity_;

    std::thread thread_;
    std::mutex commandMutex_;
    std::deque<EngineCommand> commands_;
    std::mutex snapshotMutex_;
    EngineSnapshot snapshot_;
    std::atomic<bool> stop_{false};

    std::unique_ptr<Link> initialLink_;
    std::unique_ptr<Link> pinnedLink_;
    std::unique_ptr<Link> mainLink_;
    EnginePhase phase_ = EnginePhase::idle;
    std::string status_;
    std::uint64_t phaseStarted_ = 0;
    std::uint64_t pairDeadline_ = 0;
    std::uint64_t lastClipboardPoll_ = 0;
    std::uint64_t lastHeartbeat_ = 0;
    std::uint64_t lastLeaseCheck_ = 0;
    std::uint64_t lastSnapshot_ = 0;
    std::uint64_t autoConnectAt_ = 0;
    bool autoConnectAttempted_ = false;

    // Pairing progress
    DeviceId pairingPeer_{};
    Bytes pairingInitiatorNonce_;
    Bytes pairingAcceptorNonce_;
    Bytes pairingContext_;
    std::string pairingPeerName_;
    bool pairHelloReceived_ = false;
    bool pairConfirmReceived_ = false;
    bool pairPinnedEndpointReceived_ = false;
    bool pairCompleteSent_ = false;
    bool pairCompleteReceived_ = false;
    bool pairCommitted_ = false;
    std::uint64_t pairPinnedDeadline_ = 0;
    std::uint16_t pairPinnedPort_ = 0;

    // Main session
    bool mainHelloReceived_ = false;
    bool mainReadyReceived_ = false;
    bool mainReadySent_ = false;
    bool mainActive_ = false;
    Binding mainBinding_;
    std::uint32_t mainCapabilities_ = 0;
    std::uint32_t mainPeerReceiveMaximum_ = 0;
    std::uint64_t heartbeatNonce_ = 0;
    std::uint64_t pendingHeartbeat_ = 0;
    std::uint64_t pendingHeartbeatAt_ = 0;
    std::uint64_t receivedControl_ = 0;
    std::uint64_t sentControl_ = 0;

    // Clipboard
    std::uint64_t clipboardSerialSeen_ = 0;
    std::uint64_t clipboardAppliedSerial_ = 0;
    std::uint64_t clipboardSuppressedUntil_ = 0;
    Bytes lastOfferedHash_;
    Bytes lastAppliedHash_;
    std::optional<OutgoingClip> outgoingClip_;
    std::optional<IncomingClip> incomingClip_;
    std::uint64_t clipboardPollAt_ = 0;

    // Input target
    bool inputAllowed_ = false;
    std::uint64_t topologyGeneration_ = 0;
    std::optional<LeaseState> lease_;
    std::uint64_t controlSequence_ = 0;
    std::uint64_t motionSequence_ = 0;
    std::uint64_t epoch_ = 0;
    double appliedDx_ = 0;
    double appliedDy_ = 0;
    double appliedScrollX_ = 0;
    double appliedScrollY_ = 0;
    bool motionGate_ = false;
    std::set<InputControl> held_;
    std::map<std::uint64_t, std::pair<MotionSample, std::uint64_t>> futureMotion_;

    // Windows controller state (Windows -> Mac).
    std::vector<DisplayDescriptor> peerTargets_;
    std::uint64_t peerTopology_ = 0;
    Uuid controllerRequestId_{};
    Uuid controllerLeaseId_{};
    std::string controllerDisplayId_;
    std::uint64_t controllerTtl_ = 0;
    std::uint64_t controllerExpiry_ = 0;
    std::uint64_t controllerRenewAt_ = 0;
    double controllerAnchorX_ = 0;
    double controllerAnchorY_ = 0;
    double controllerBoundsX_ = 0;
    double controllerBoundsY_ = 0;
    double controllerBoundsW_ = 1920;
    double controllerBoundsH_ = 1080;
    std::uint64_t controllerEpoch_ = 0;
    std::uint64_t controllerControlSeq_ = 0;
    std::uint64_t controllerMotionSeq_ = 0;
    double controllerDx_ = 0;
    double controllerDy_ = 0;
    double controllerScrollX_ = 0;
    double controllerScrollY_ = 0;
    double controllerLastSentDx_ = 0;
    double controllerLastSentDy_ = 0;
    double controllerLastSentScrollX_ = 0;
    double controllerLastSentScrollY_ = 0;
    std::set<InputControl> controllerHeld_;
    bool controllerRequesting_ = false;
    bool controllerCapturing_ = false;
    bool controllerMotionDirty_ = false;
    std::uint64_t controllerLastMotionAt_ = 0;

    std::deque<std::string> log_;
    std::string lastSnapshotSignature_;
};

}  // namespace dfw
