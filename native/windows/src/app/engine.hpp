#pragma once

#include <atomic>
#include <condition_variable>
#include <deque>
#include <filesystem>
#include <future>
#include <functional>
#include <map>
#include <memory>
#include <mutex>
#include <optional>
#include <set>
#include <span>
#include <string>
#include <string_view>
#include <thread>
#include <vector>

#include "app/bulk_rate.hpp"
#include "app/clipboard_format.hpp"
#include "app/clipboard_history.hpp"
#include "app/file_shelf.hpp"
#include "app/screen_layout.hpp"
#include "app/system_audio.hpp"
#include "common/json.hpp"
#include "common/tls.hpp"
#include "platform/platform.hpp"
#include "protocol/lan_discovery.hpp"
#include "protocol/mux.hpp"
#include "protocol/network_membership.hpp"
#include "app/remote_host.hpp"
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

struct TransferRecord {
    std::string id;
    std::string filename;
    bool outgoing = false;
    FileTransferPhase phase = FileTransferPhase::completed;
    std::uint64_t totalBytes = 0;
    std::string savedPath;
    std::string error;
    std::uint64_t completedAtMs = 0;
    // Only manual sends can be repeated. Source paths never leave the in-memory history.
    std::string recipient;
    std::shared_ptr<const std::vector<std::filesystem::path>> sources;
};

struct PendingPairRequest {
    std::string contextHex;
    std::string peerName;
    std::string peerFingerprint;
};

struct PeerStateSnapshot {
    bool transferAvailable = false;
    bool systemAudioAvailable = false;
    int systemAudioMode = 0;
    int playbackVolume = 75;
    std::string systemAudioStatus;
    bool trendAvailable = false;
    bool shareTrend = false;
    std::string shortTrend;
    std::string longTrend;
    bool screenLinkAvailable = false;
    bool screenLinkEnabled = false;
    std::string screenLinkStatus;
    std::string deviceKey;
    std::string name;
    bool connected = false;
    bool connecting = false;
    bool waitingForConnection = false;
    bool isPrimary = false;
    bool isNetworkIntroduced = false;
    std::string introducedByKey;
    std::string introducedByName;
    std::int64_t trustedAtEpochSeconds = 0;
    std::int64_t pingRttMs = -1;
    std::uint32_t mainCapabilities = 0;
    std::string host;
    std::uint16_t mainPort = 0;
    std::uint16_t listenPort = 0;
    bool clipboardEnabled = true;
    bool clipboardSend = true;
    bool clipboardReceive = true;
    bool inputAllowed = false;
    std::string status;
};

struct PointerOptions {
    int resistance = 0;
    int corners = 0;
    int gain = 100;
    int pollLimit = 0;
    bool shortcuts = false;
    bool fullScreenGuard = false;
    bool swapModifiers = false;

    bool operator==(const PointerOptions&) const = default;
};

struct EngineSnapshot {
    PointerOptions pointer;
    bool pointerLocked = false;
    bool canUndoLayout = false;
    bool canRedoLayout = false;
    EnginePhase phase = EnginePhase::idle;
    std::string status;
    std::string localDeviceName;
    std::string dataDirectory;
    std::string peerName;
    std::string peerFingerprint;
    std::string localFingerprint;
    bool trusted = false;
    bool connected = false;
    bool discoveryReady = false;
    bool pairingWindowOpen = false;
    std::uint16_t pairingListenPort = 0;
    std::uint16_t mainListenPort = 0;
    bool waitingForPeerConnection = false;
    std::optional<PendingPairRequest> pendingPairRequest;
    std::vector<DiscoveredDevice> nearbyDevices;
    std::vector<LocalIPv4Interface> localAddresses;
    bool clipboardEnabled = true;
    bool newPairingPaused = false;
    bool fileShelfEnabled = false;
    bool clipboardFilesEnabled = false;
    std::uint64_t clipboardNoticeRevision = 0;
    std::string clipboardNotice;
    bool inputAllowed = false;
    bool canControl = false;
    bool handoffReady = false;
    bool fileDragAvailable = false;
    bool controlling = false;
    bool controlledByMac = false;
    bool gameActive = false;
    InputRoleState inputRoleState = InputRoleState::waitingForController;
    std::string inputControllerName;
    bool groupPauseEnabled = false;
    bool inputEmergencyPaused = false;
    bool freeHandoff = true;
    bool shareLocalKeyboard = true;
    bool shareLocalMouse = true;
    bool localControllerEnabled = false;
    bool screenCrossingEnabled = true;
    bool peerIncludedInLayout = true;
    bool peerReceiverPaused = false;
    std::string activeRemoteDisplayId;
    std::string localWallpaperPath;
    std::map<std::string, std::string> remoteWallpapers;
    std::uint64_t wallpaperRevision = 0;
    std::uint64_t layoutRevision = 0;
    Json screenLayout;
    bool remoteViewAvailable = false;
    bool transferAvailable = false;
    std::int64_t pingRttMs = -1;
    std::uint32_t mainCapabilities = 0;
    std::uint64_t historyRevision = 0;
    std::string toggledFavoriteId;
    std::vector<DisplayDescriptor> localDisplays;
    std::vector<DisplayDescriptor> peerDisplays;
    Json shelf;
    std::uint64_t shelfRevision = 0;
    FileTransferSnapshot transfer;
    std::vector<TransferRecord> transferHistory;
    std::string host;
    std::uint16_t mainPort = 0;
    std::uint64_t receivedControl = 0;
    std::uint64_t sentControl = 0;
    std::vector<PeerStateSnapshot> peers;
    std::string activePeerKey;
    std::size_t onlinePeerCount = 0;
    std::size_t totalPeerCount = 0;
    std::vector<std::string> log;
};

struct EngineCommand {
    enum class Kind {
        pair,
        connect,
        disconnect,
        forgetPairing,
        setClipboard,
        setClipboardDirection,
        setInput,
        setAddress,
        controlMac,
        capture,
        quit,
        openRemote,
        sendRemote,
        sendRemoteHost,
        closeRemote,
        setClipboardFiles, setFileShelf, shelfReveal, shelfHide, shelfAdd, shelfRemove, shelfSend,
        sendFile,
        sendExplorerFiles,
        acceptFile,
        acceptToDownloads,
        cancelTransfer,
        resendTransfer,
        removeTransferRecord,
        declineFile,
        copyHistoryItem,
        markHistoryItemUsed,
        toggleFavorite,
        deleteHistoryItem,
        deleteHistoryItems,
        applyHistoryRetention,
        cleanupHistory,
        createList,
        renameList,
        deleteList,
        toggleItemInList,
        setGroupPauseEnabled,
        resumeInputLocally,
        setFreeHandoff,
        setShareLocalKeyboard,
        setShareLocalMouse,
        takeOverController,
        enableLocalController,
        stopLocalController,
        closeIncomingControl,
        resumeIncomingControl,
        setPointerOption,
        setScreenCrossing,
        returnToLocal,
        setPeerInLayout,
        movePeerLayout,
        scaleLayout,
        projectLayout,
        requestWallpapers,
        edgeSample,
        refreshDiscovery,
        pairDiscovered,
        setNewPairingPaused,
        startPairingWindow,
        stopPairingWindow,
        approvePairing,
        rejectPairing,
        waitForConnection,
        selectPeer,
        connectPeer,
        disconnectPeer,
        forgetPeer,
        forgetAllPeers,
        setPlaybackVolume,
        setSystemAudio,
        setShareTrend,
        setScreenLink,
        requestScreenAction,
        screenSessionChanged,
        waitForPeerConnection,
        createListWithItem,
        diagnostic,
    };
    Kind kind = Kind::disconnect;
    std::string host;
    std::uint16_t port = 0;
    bool enabled = false;
    bool clipboardSend = true;
    bool clipboardReceive = true;
    std::uint64_t historyCapacityBytes = 0;
    std::uint32_t days = 0;
    int systemAudioMode = 0;
    int playbackVolume = 75;
    int pointerOption = 0;
    int pointerValue = 0;
    CaptureEvent capture;
    EdgeSample edgeSample;
    double dx = 0;
    double dy = 0;
    LayoutScaleEdit layoutScale;
    std::uint64_t layoutRevision = 0;
    int projectionKind = 0;
    Bytes data;
    std::filesystem::path path;
    Uuid offerId{};
    DeviceId peerId{};
    std::string itemId;
    std::vector<std::string> itemIds;
    std::string auxText;
    std::string diagnosticLevel;
    std::function<void(std::uint32_t)> clipboardCopyResult;
    std::uint64_t historyCutoffMs = 0;
    std::uint64_t historyRevision = 0;
    std::uint64_t clipboardSerial = 0;
    std::function<void(int, std::uint64_t, std::uint64_t)> historyCleanupResult;
};

struct StoredConfig {
    PointerOptions pointer;
    bool trusted = false;
    DeviceId peer{};
    Bytes pairingContext;
    std::string peerName;
    std::string host;
    std::uint16_t mainPort = 0;
    bool clipboardEnabled = true;
    bool newPairingPaused = false;
    bool fileShelfEnabled = false;
    bool clipboardFilesEnabled = false;
    bool inputAllowed = false;
    bool groupPauseEnabled = false;
    bool inputEmergencyPaused = false;
    bool freeHandoff = true;
    bool shareLocalKeyboard = true;
    bool shareLocalMouse = true;
    bool localControllerEnabled = false;
    std::uint64_t localClaimedAtMs = 0;
    bool screenCrossingEnabled = true;
    bool peerIncludedInLayout = true;
    bool hasPeerLayoutOffset = false;
    double peerLayoutOffsetX = 0;
    double peerLayoutOffsetY = 0;
    std::vector<DisplayDescriptor> cachedPeerDisplays;
};

PeerLinkLocality classifyPeerLinkLocality(const std::string& remoteHost,
                                          const std::vector<LocalIPv4Interface>& localInterfaces);

class Engine {
  public:
    static constexpr std::uint32_t clipboardOpenMaxAttempts = 15;  // 15 * 200ms poll ~= 3.0s

    Engine(Platform& platform, std::string dataDirectory);
    ~Engine();
    void start();
    void stop();
    void post(EngineCommand command);
    void postDiagnostic(const char* category, const std::string& event, const char* level);
    EngineSnapshot snapshot();
    std::uint64_t snapshotRevision() const {
        return snapshotRevision_.load(std::memory_order_acquire);
    }
    SnapResult previewMovePeer(double dx, double dy, std::optional<double> snapDistance) const;
    Json previewScaleLayout(const LayoutScaleEdit& edit) const;
    std::string layoutProjectionJson() const;
    std::uint64_t layoutProjectionRevision() const {
        return projectionRevision_.load(std::memory_order_acquire);
    }
    std::string historyJson() const;
    std::string historyItemText(const std::string& itemId) const;
    std::vector<std::filesystem::path> takeDownloadReveal();
    std::deque<Bytes> takeRemoteData(std::uint64_t& disconnects);
    // Deterministic single-step clipboard poll entry point for unit tests.
    void stepClipboardPollForTest(std::uint64_t now);

  private:
    struct Link;
    struct BulkLink;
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
        std::uint64_t baseLocalSerial = 0;
        std::string sourceName;
        bool applied = false;
        bool bulk = false;
        bool persisted = false;
        std::size_t requested = 0;
        std::vector<Uuid> bulkReceipts;
    };
    struct CollectionSyncOutboundRound {
        std::string round;
        ClipboardCollectionSnapshot snapshot;
        std::int64_t nextCursor = 0;
        std::uint64_t expiresMs = 0;
    };
    struct CollectionSyncInboundRound {
        std::string round;
        std::int64_t expectedCursor = 0;
        std::optional<std::string> digest;
        std::size_t count = 0;
        std::uint64_t expiresMs = 0;
    };
    struct CollectionSyncActiveBlobFetch {
        CollectionBlobTarget target;
        Bytes buffer;
        std::uint64_t expiresMs = 0;
    };
    struct CollectionSyncPeerState {
        std::optional<CollectionSyncOutboundRound> outbound;
        std::optional<CollectionSyncInboundRound> inbound;
        std::set<std::string> abandonedRounds;
        std::string lastSentDigest;
        std::string peerAcknowledged;
        std::uint64_t lastPollMs = 0;
        std::uint64_t lastCheckedCollectionRevision = UINT64_MAX;
        std::uint64_t lastCheckedHistoryRevision = UINT64_MAX;
        std::deque<CollectionBlobTarget> pendingBlobs;
        std::map<std::string, std::uint64_t> unavailableBlobs;
        std::optional<CollectionSyncActiveBlobFetch> activeBlobFetch;

        void reset() {
            outbound.reset();
            inbound.reset();
            abandonedRounds.clear();
            lastSentDigest.clear();
            peerAcknowledged.clear();
            lastPollMs = 0;
            lastCheckedCollectionRevision = UINT64_MAX;
            lastCheckedHistoryRevision = UINT64_MAX;
            pendingBlobs.clear();
            unavailableBlobs.clear();
            activeBlobFetch.reset();
        }
    };
    struct MeshPeerSession {
        bool peerShelfParticipant = false;
        bool peerClipboardFiles = false;
        DeviceId peerId{};
        std::unique_ptr<Link> link;
        TlsListener listener;
        bool helloReceived = false;
        bool readyReceived = false;
        bool readySent = false;
        bool active = false;
        Binding binding;
        std::uint32_t capabilities = 0;
        std::uint32_t peerReceiveMaximum = 0;
        std::uint64_t startedAt = 0;
        std::uint64_t lastHeartbeat = 0;
        std::uint64_t pendingHeartbeat = 0;
        std::uint64_t pendingHeartbeatAt = 0;
        std::int64_t pingRttMs = -1;
        Bytes lastSentNetworkMembershipPayload;
        std::vector<std::string> hintAddresses;
        std::uint64_t lastDialAttemptAt = 0;
        std::uint64_t lastDialWakeAt = 0;
        std::uint64_t lastHintProbeAt = 0;
        std::string lastError;
        std::optional<OutgoingClip> outgoingClip;
        std::optional<IncomingClip> incomingClip;
        Bytes lastOfferedHash;
        CollectionSyncPeerState collectionSync;
    };
    struct LeaseState {
        DeviceId peer{};
        Binding binding;
        bool macAux = false;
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
    void beginAcceptingPairing(std::uint64_t durationMs = 120000);
    void stopPairingWindow(const std::string& reason = "local-window-closed");
    void approvePairing(const std::string& contextHex);
    void rejectPairing(const std::string& contextHex);
    void pairDiscovered(const std::string& fingerprint);
    void beginMain(const std::string& host, std::uint16_t port, const char* trigger);
    void beginWaitForMain();
    void stopMainListener();
    void startAcceptorMainAfterPairing();
    void syncDiscoveryAdvertisements();
    void pollListeners(std::uint64_t now);
    void failPairing(const std::string& statusMessage);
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
    std::unique_ptr<Link> acceptLink(std::unique_ptr<TlsLink> tls, const std::string& label);
    void closeLink(std::unique_ptr<Link>& link, const std::string& reason);
    bool pollLink(Link& link);
    bool pumpWrites(Link& link);
    void handleFrame(Link& link, const MuxEvent& event);
    void handleDataFrame(Link& link, const MuxEvent& event);
    void openLinkRemoteView(Link& link, const Binding& binding);
    void closeLinkRemoteView(Link& link, bool notifyViewer, bool scheduleReopen);
    void enqueueLinkRemotePacket(Link& link, Bytes packet, bool isVideo);
    bool pumpLinkRemoteOutbox(Link& link);
    void receiveLinkRemoteBytes(Link& link, Bytes bytes);
    Link* findActiveLinkForPeer(const DeviceId& peer);
    void onLinkFailure(Link& link);
    void logMainDisconnect(const char* reason);
    void recoverMainTransport();
    void handleBody(Link& link, Channel channel, const Bytes& body);
    void handlePairingBody(Link& link, const Bytes& body);
    void handleControlBody(Link& link, const Bytes& body);
    void handleInputBody(Link& link, Channel channel, const Bytes& body);
    void sendPairing(Link& link, const PairingMessage& message);
    void sendControl(const Bytes& body);
    void sendLease(const InputLeaseMessage& message);
    void sendEnvironmentLease(const InputLeaseMessage& message);
    void sendInputPacket(const InputPacket& packet);
    void activateMain();
    bool supportsTransfer() const;
    bool transferBusy() const;
    bool selectTransferPeer(const DeviceId& peer);
    void receiveMeshOffer(MeshPeerSession& session, Link& link, Bytes payload);
    Link* pendingOfferLink();
    bool resolveMeshOffer(const Uuid& offerId, bool accept);
    FileTransferSnapshot displayedTransfer() const;
    bool supportsRemoteView() const;
    void stopRemoteView(bool flush = false);
    void closeMainFeatures();
    void handleBulkControl(Link& link, const Bytes& bytes);
    bool pollBulk(std::uint64_t now);
    void queueBulk(Bytes body);
    bool sendBulkSignal(const Bytes& payload);
    // transferLink：文件 Pull/Chunk/Done 走独立 Bulk 连接。
    bool transferLinkNegotiated() const;
    bool largeTransferChunksNegotiated() const;
    bool bulkReady() const;
    void ensureBulk();
    void resetBulk(bool notifyTransfer);
    bool sendBulkBody(const Bytes& payload);
    bool reserveBulk(std::size_t payloadBytes);
    void noteRealtime();
    void tick(std::uint64_t now);
    void startInputLink(Link& link, const Binding& binding);
    void announceTargets(Link& link);
    void handleLease(Link& link, const InputLeaseMessage& message);
    void handleIncomingPacket(const InputPacket& packet);
    void revokeLease(std::uint8_t reason);
    void toggleControlMac();
    void startControlMac(const std::string& displayId = {},
                         std::optional<std::pair<double, double>> entryPoint = std::nullopt);
    void stopControlMac(bool notifyPeer, const char* reason);
    void beginControllerGrant(const InputLeaseMessage& grant);
    void handleCapture(const CaptureEvent& event);
    void refreshGameActivity();
    bool permitCrossing(const CrossingDecision& edge);
    void pointerAction(int action);
    bool acceptsFreeHandoff() const;
    bool claimForCrossing();
    void handleEdgeSample(const EdgeSample& sample);
    void syncEdgeMonitor();
    void rebuildScreenLayout();
    void broadcastControllerPresence(bool force = false);
    void refreshWifiSsid(std::uint64_t now, bool force = false, bool broadcastOnChange = true);
    void syncPeerLinkContext();
    void sendLocalWallpapers();
    void requestPeerWallpapers();
    void refreshLocalWallpaper();
    void sendControllerTransition(std::optional<SemanticInput> semantic, bool leave);
    void sendControllerMotion();
    void sendControllerEnter();
    void clipboardTick(std::uint64_t now);
    void resetClipboardRetry();
    std::string_view currentHistoryItemId(std::uint64_t serial) const;
    std::optional<std::string> recordLocalHistoryWithDiagnostics(
        const std::map<std::string, Bytes>& formats,
        const std::string& imageSemanticKey,
        std::uint64_t clipboardSerial);
    ClipboardFingerprint fingerprintClipboard(const std::map<std::string, Bytes>& formats);
    bool anyClipboardPeerReady() const;
    void sendLocalClipboard(const std::map<std::string, Bytes>& formats,
                            const ClipboardFingerprint& fingerprint, bool force,
                            bool concealed = false);
    void receiveClipboard(const ClipboardMessage& message);
    void pumpClipboardBulk();
    void receiveClipboardBulk(std::span<const std::uint8_t> payload);
    void startClipboardDownload(IncomingClip& job);
    void applyIncomingClipboard(IncomingClip& job);
    void sendControlOnLink(Link& link, const Bytes& body);
    void setSystemAudio(Link& link, int mode);
    void receiveSystemAudio(Link& link, const ControlEnvelope& envelope);
    void tickSystemAudio(std::uint64_t now);
    void recordTrend(Link& link, std::int64_t ms, bool remote);
    bool isSharingInput(Link& link);
    void pauseInputGroup(Link* sender);
    void sendScreenAction(const DeviceId& peer, bool lock);
    void receiveScreenAction(Link& link, const ControlEnvelope& envelope);
    bool sendMeshClipboardOffer(MeshPeerSession& session,
                                const std::map<std::string, Bytes>& usable,
                                const ClipboardOffer& baseOffer,
                                const std::map<Uuid, Bytes>& blobs, bool force);
    void receiveMeshClipboard(MeshPeerSession& session, const ClipboardMessage& message);
    void startMeshClipboardDownload(MeshPeerSession& session, IncomingClip& job);
    bool sendCollectionSyncOnLink(Link& link, const Binding& binding,
                                  std::uint32_t peerReceiveMaximum,
                                  const ClipboardCollectionSyncMessage& message);
    void handleCollectionSyncMessage(Link& link, const Binding& binding,
                                     std::uint32_t peerReceiveMaximum,
                                     CollectionSyncPeerState& state, const DeviceId& peerId,
                                     const std::string& peerName, const Bytes& payload,
                                     std::uint64_t now);
    void pollCollectionSyncPeer(Link& link, const Binding& binding,
                                std::uint32_t peerReceiveMaximum,
                                CollectionSyncPeerState& state, std::uint64_t now,
                                bool force = false);
    void pollAllCollectionSync(std::uint64_t now);
    void triggerCollectionSyncNow(std::optional<DeviceId> excludePeer = std::nullopt);
    void enqueueMissingCollectionBlobs(Link& link, const Binding& binding,
                                       std::uint32_t peerReceiveMaximum,
                                       CollectionSyncPeerState& state,
                                       std::optional<std::vector<CollectionBlobTarget>> precomputed,
                                       std::uint64_t now);
    void pumpNextCollectionBlob(Link& link, const Binding& binding,
                                std::uint32_t peerReceiveMaximum,
                                CollectionSyncPeerState& state, std::uint64_t now);
    void broadcastNetworkMembership();
    void handleNetworkMembershipMessage(const DeviceId& sender, const std::string& senderName,
                                        const Bytes& payload);
    std::optional<DeviceId> directPairingPeer() const;
    void ensureMeshSession(const DeviceId& peerId, const std::vector<std::string>& hintAddresses = {});
    void ensureAllMeshSessions();
    void beginMeshDial(MeshPeerSession& session, const std::string& host, std::uint16_t port);
    void beginMeshListen(MeshPeerSession& session);
    void closeMeshLink(MeshPeerSession& session, const std::string& reason);
    void handleMeshControlBody(MeshPeerSession& session, Link& link, const Bytes& body);
    void activateMeshSession(MeshPeerSession& session);
    bool pollMeshSessions(std::uint64_t now);
    void tickMeshSessions(std::uint64_t now);
    void handleKnownPeerSeenOnLan(const DeviceId& sender, const std::string& host);
    void syncPrimaryToTrustStore();
    void loadPrimaryFromTrustStore(const DeviceId& peerId);
    void demotePrimaryPeer();
    void resetPrimarySessionState();
    bool switchPrimaryPeer(const DeviceId& targetPeer);
    void forgetSinglePeer(const DeviceId& targetPeer);
    void forgetAllTrustedPeers();
    std::optional<DeviceId> parsePeerKey(const std::string& key) const;
    std::vector<std::string> knownHintsForPeer(const DeviceId& peerId) const;
    void appendLog(const std::string& line, const char* level = "INFO", const char* category = "engine");
    void updateSnapshot();
    bool hasSnapshotChanges();
    void observeTransferHistory();
    void refreshLocalDisplays();

    Platform& platform_;
    std::string directory_;
    std::string localDeviceName_;
    StoredConfig config_;
    PeerTrustStore trustStore_;
    std::map<DeviceId, MeshPeerSession> meshSessions_;
    Bytes primaryLastSentMembership_;
    std::vector<std::string> primaryHintAddresses_;
    std::uint64_t primaryLastDialWakeAt_ = 0;
    std::string pairTargetHost_;
    std::optional<Identity> identity_;
    mutable std::mutex historyMutex_;
    ClipboardHistoryStore history_;

    std::thread thread_;
    std::mutex commandMutex_;
    std::condition_variable commandCv_;
    std::deque<EngineCommand> commands_;
    std::mutex snapshotMutex_;
    EngineSnapshot snapshot_;
    std::atomic<std::uint64_t> snapshotRevision_{1};
    bool snapshotDirty_ = true;
    std::string snapshotMeshController_;
    std::atomic<bool> stop_{false};
    std::atomic<bool> historyReady_{false};
    std::size_t pendingRemoteBytes_ = 0;
    std::size_t pendingRemoteHostVideos_ = 0;
    std::mutex remoteMutex_;
    std::deque<Bytes> remoteData_;
    std::size_t remoteDataBytes_ = 0;
    std::uint64_t remoteDisconnects_ = 0;
    bool remoteViewerActive_ = false;
#ifdef _WIN32
    std::unique_ptr<RemoteHost> remoteHost_;
#endif
    void syncShelfParticipation();
    void tickShelfDirect();
    FileTransferCallbacks transferCallbacks_;
    FileTransfer transfer_;
    struct MeshOffer {
        DeviceId peer;
        Binding binding;
        PendingFileOffer offer;
        std::uint64_t expires;
    };
    std::optional<MeshOffer> meshOffer_;
    std::mutex revealMutex_;
    std::deque<std::pair<std::uint64_t, std::vector<std::filesystem::path>>> downloadReveals_;
    FileTransfer clipboardFiles_;
    struct FileDrag {
        enum class Role { probe, source, target } role = Role::probe;
        std::shared_ptr<FileDragJob> job = std::make_shared<FileDragJob>();
        Uuid id{};
        CrossingDecision edge;
        std::map<std::string, bool> roots;
        std::filesystem::path stage;
        std::uint64_t activity = 0, progress = 0;
        bool entered = false, offered = false, released = false;
    };
    std::optional<FileDrag> fileDrag_;
    FileTransfer dragFiles_;
    FileTransferCallbacks dragCallbacks();
    bool fileDragActive() const { return fileDrag_.has_value(); }
    bool fileDragAllowed() const;
    bool handleFileDrag(const Bytes& payload);
    void tickFileDrag(std::uint64_t now);
    void endFileDrag(std::uint8_t reason, bool notify = true);
    void sendDragEnd(const Uuid& id, std::uint8_t reason);
    bool dragButton_ = false;
    bool peerClipboardFiles_ = false;
    std::uint64_t clipboardFilesSerial_ = 0;
    std::filesystem::path clipboardFilesPending_;
    void clipboardNotice(std::string message);
    bool canSendClipboard(const DeviceId& peer) const;
    bool canReceiveClipboard(const DeviceId& peer) const;
    bool canSyncCollections(const DeviceId& peer) const;
    bool clipboardFilesAllowed() const;
    void cancelClipboardFiles();
    void announceClipboardFiles();
    bool handleClipboardFiles(const Bytes& payload);
    void tickClipboardFiles(std::uint64_t now);
    FileShelf shelf_;
    std::deque<std::string> shelfDirectIds_;
    std::optional<Uuid> shelfDirectOffer_;
    FileTransferPhase lastTransferPhase_ = FileTransferPhase::disconnected;
    Uuid lastTransferOfferId_{};
    std::deque<TransferRecord> transferHistory_;
    Uuid manualOffer_{};
    std::string manualRecipient_;
    std::shared_ptr<const std::vector<std::filesystem::path>> manualSources_;
    std::vector<DisplayDescriptor> localDisplays_;
    std::uint64_t lastDisplayPoll_ = 0;
    std::int64_t pingRttMs_ = -1;
    std::unique_ptr<BulkLink> bulk_;
    std::future<std::unique_ptr<TlsLink>> bulkDial_;
    TlsListener bulkListener_;
    std::uint64_t bulkEnsureAt_ = 0;
    BulkRateController bulkRate_;
    BulkSendBudget bulkBudget_;
    std::uint64_t lastRealtimeMs_ = 0;
    std::uint64_t fastProbeUntil_ = 0;
    std::uint64_t pingSamples_ = 0;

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

    // LAN discovery & local listeners (strict DF2DISC1 + bidirectional TLS 1.3)
    LanDiscoveryService discovery_;
    std::vector<DiscoveredDevice> discoveredDevices_;
    std::vector<LocalIPv4Interface> localAddresses_;
    std::uint64_t lastInterfacePoll_ = 0;
    std::uint64_t networkRefreshAt_ = 0;
    std::set<DeviceId> manuallyDisconnected_;
    // Per explicitly selected paired device. Does not survive unpair or process restart.
    SystemAudioBus systemAudio_;
    std::set<DeviceId> screenLinkPeers_;
    std::uint64_t suppressScreenLockUntil_ = 0;
    bool suppressNextWake_ = false;
    bool sessionLocked_ = false;
    bool pairingAsAcceptor_ = false;
    TlsListener pairingListener_;
    TlsListener pinnedListener_;
    TlsListener mainListener_;
    std::optional<PendingPairRequest> pendingPairRequest_;
    bool pairLocalApproved_ = false;
    bool pairInitialHelloSent_ = false;
    bool pairPinnedCompleteSent_ = false;
    std::uint16_t pairPendingMainPort_ = 0;
    std::string pairPendingPeerHost_;
    std::map<DeviceId, std::uint64_t> rejectedPairWakeCooldown_;
    std::map<DeviceId, std::uint64_t> lastPairWakeBySender_;
    std::uint64_t lastPairWakeGlobalAt_ = 0;
    std::uint64_t lastAutoConnectDiscoveredAt_ = 0;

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
    std::uint64_t currentHistorySerial_ = 0;
    std::string currentHistoryId_;
    std::uint64_t clipboardSuppressedUntil_ = 0;
    std::optional<std::uint64_t> clipboardRetrySerial_;
    std::uint32_t clipboardRetryAttempts_ = 0;
    Bytes lastOfferedHash_;
    ClipboardEchoGuard echoGuard_;
    RemoteApplyGuard remoteApplyGuard_;
    std::optional<OutgoingClip> outgoingClip_;
    std::optional<IncomingClip> incomingClip_;
    std::uint64_t clipboardPollAt_ = 0;
    CollectionSyncPeerState primaryCollectionSync_;

    // Input target
    bool inputAllowed_ = false;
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
    double trackpadZoom_ = 0;  // pinch not yet worth a Ctrl+wheel notch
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
    bool controllerRequestDelayLogged_ = false;
    bool controllerCapturing_ = false;
    bool gameActive_ = false;
    bool controllerMotionDirty_ = false;
    std::uint64_t controllerLastMotionAt_ = 0;
    std::optional<std::pair<double, double>> pendingCrossEntry_;
    std::uint64_t boundaryCooldownUntil_ = 0;
    std::uint64_t lastEdgeTime_ = 0, pointerPassUntil_ = 0;
    double edgePressure_ = 0;
    bool pointerLocked_ = false;
    std::string lastEdgeKey_;
    std::set<std::uint16_t> consumedKeys_;
    std::uint64_t motionInterval() const { return config_.pointer.pollLimit ? 1000 / config_.pointer.pollLimit : 16; }

    // Input role machine, 2D screen layout, edge monitor, and wallpaper thumbnails
    mutable std::mutex layoutMutex_;
    ScreenLayoutEngine screenLayout_;
    InputRoleMachine roleMachine_;
    double localDisplayScale_ = 1.0;
    std::uint64_t layoutRevision_ = 0;
    struct SavedOffset {
        std::optional<std::pair<double, double>> offset;
        Bytes layout;
    };
    std::deque<SavedOffset> layoutUndo_, layoutRedo_;
    std::optional<DeviceId> layoutHistoryPeer_;
    SavedOffset currentLayoutOffset() const;
    void restoreLayoutOffset(bool redo);
    void saveLayoutEdit();
    void refreshLayoutScene();
    std::string layoutSceneSource_, layoutSceneKey_;
    bool layoutPeerReady() const;
    bool canSyncLayout() const;
    bool canProjectLayout(bool receiving) const;
    void syncLayout(std::uint64_t now);
    void projectLayout(const EngineCommand& command);
    void tickLayoutProjection(std::uint64_t now);
    void publishLayoutProjection(const ScreenLayoutEngine* preview);
    std::string projectionJson_ = "{}";
    std::atomic<std::uint64_t> projectionRevision_{0};
    std::uint64_t lastPresenceSent_ = 0;
    std::optional<std::string> localSsid_;
    std::uint64_t lastWifiSsidPoll_ = 0;
    bool edgeMonitorRunning_ = false;
    bool edgeStartFailureLogged_ = false;
    InputRoleState loggedInputRole_ = InputRoleState::waitingForController;
    bool screenCrossingEnabled_ = true;
    std::string localWallpaperPath_;
    Bytes localWallpaperBytes_;
    std::map<std::string, std::string> remoteWallpapers_;
    std::uint64_t wallpaperRevision_ = 0;

    std::deque<std::string> log_;
    std::uint64_t nextLogPrune_ = 0;
    std::string lastSnapshotSignature_;
};

}  // namespace dfw
