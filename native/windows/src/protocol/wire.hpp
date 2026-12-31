#pragma once

#include <cstdint>
#include <optional>
#include <string>
#include <vector>

#include "common/bytes.hpp"

namespace dfw {

// Control capabilities used by this client. Only the negotiated subset may be
// used; every other bit remains unsupported.
constexpr std::uint32_t capHeartbeat = 1u << 0;
constexpr std::uint32_t capClipboard = 1u << 2;
constexpr std::uint32_t capInput = 1u << 3;
constexpr std::uint32_t capBulk = 1u << 4;
constexpr std::uint32_t capTransfer = 1u << 5;
constexpr std::uint32_t capInputReceipts = 1u << 6;
constexpr std::uint32_t capDataStreams = 1u << 11;
constexpr std::uint32_t capClipboardFiles = 1u << 14;
constexpr std::uint32_t capScreenLayoutSync = 1u << 15;
constexpr std::uint32_t capWallpaperPull = 1u << 17;
constexpr std::uint32_t capInputAppleFn = 1u << 18;
constexpr std::uint32_t capInputEnvironment = 1u << 19;
constexpr std::uint32_t capInputMacAux = 1u << 20;
constexpr std::uint32_t capRemoteView = 1u << 22;
constexpr std::uint32_t capNetworkMembership = 1u << 23;
constexpr std::uint32_t capClipboardCollections = 1u << 24;
constexpr std::uint32_t capInputTrackpad = 1u << 25;
// 文件清单 v2（1 MiB 分块）；与 transferLink 一起协商后文件 Pull/Chunk 走独立 Bulk 连接（TLS over TCP）。
constexpr std::uint32_t capLargeTransferChunks = 1u << 26;
constexpr std::uint32_t capTransferLink = 1u << 27;
// bit 28 永久保留：旧版跨屏拖拽与早期抽屉使用过不兼容编码，严禁复用或声明。
constexpr std::uint32_t capReservedLegacyBit28 = 1u << 28;
constexpr std::uint32_t capSharedShelf = 1u << 29;
// 暂存抽屉扩展同步：支持 shelfShow 携带归一化相对坐标 + shelfHide 跨端关闭抽屉。
constexpr std::uint32_t capSharedShelfSync = 1u << 30;
// 密码管理器等敏感剪贴板跨设备同步（不记录到两端剪贴板历史）。
constexpr std::uint32_t capClipboardConcealed = 1u << 31;

constexpr std::uint32_t inputLayoutPayloadMaximum = 32 * 1024;
constexpr std::uint32_t networkMembershipMaximumBody = 32 * 1024;
constexpr std::uint32_t clipboardCollectionsMaximumBody = 512 * 1024;
constexpr std::uint32_t inputWallpaperMaximum = 96 * 1024;
constexpr std::size_t inputSsidMaximum = 32;

constexpr std::uint32_t controlMaximumBody = 4u * 1024u * 1024u;
constexpr std::uint32_t controlMinimumReceive = 256;
constexpr std::uint32_t inputMaximumBody = 4096;
constexpr std::uint32_t inputLeaseMaximumBody = 128 * 1024;
constexpr std::uint32_t clipboardMaximumBody = 64 * 1024;
constexpr std::uint32_t clipboardChunkMaximum = 16 * 1024;
constexpr std::uint32_t clipboardMainBlobMaximum = 1024 * 1024;
constexpr std::uint32_t transferMaximumBody = 1024 * 1024 + 64;
constexpr std::uint32_t transferChunkSmall = 16 * 1024;
constexpr std::uint32_t transferChunkLarge = 1024 * 1024;
// 一条 Bulk 文件消息：8 字节魔数 + 1 标签 + 16 请求 + 8 序号 = 33 字节头 + 最大分块。
constexpr std::uint32_t bulkTransferMessageMaximum = 33 + transferChunkLarge;
constexpr std::uint64_t inputMaximumTTL = 2000;

struct Binding {
    Uuid session{};
    std::uint64_t generation = 0;
    bool operator==(const Binding&) const = default;
};

struct ControlHelloExtension {
    std::uint16_t type = 0;
    Bytes value;
    bool operator==(const ControlHelloExtension&) const = default;
};

struct ControlHello {
    static constexpr std::size_t fixedBodyBytes = 82;
    static constexpr std::size_t maximumBodyBytes = 4096;
    DeviceId device{};
    bool initiator = false;
    Binding binding;
    std::uint32_t version = 2;
    std::uint32_t capabilities = 0;
    std::uint32_t required = 0;
    std::uint32_t receiveMaximum = 2 * 1024 * 1024;
    // 可选尾随 TLV 扩展（空时保持精确 82 字节，向后兼容所有旧版本）。
    std::vector<ControlHelloExtension> extensions;
};

struct ControlEnvelope {
    std::uint8_t tag = 0;
    Binding binding;
    std::optional<ControlHello> hello;
    std::optional<bool> readyTrusted;
    std::uint64_t nonce = 0;
    Bytes payload;
};

Bytes encodeControlHello(const ControlHello& hello);
Bytes encodeControlReady(const Binding& binding, bool trusted);
Bytes encodeControlPing(const Binding& binding, std::uint64_t nonce);
Bytes encodeControlPong(const Binding& binding, std::uint64_t nonce);
Bytes encodeControlClipboard(const Binding& binding, std::span<const std::uint8_t> message);
Bytes encodeControlInputLease(const Binding& binding, std::span<const std::uint8_t> message);
Bytes encodeControlBulk(const Binding& binding, std::span<const std::uint8_t> message);
Bytes encodeControlTransfer(const Binding& binding, std::span<const std::uint8_t> message);
Bytes encodeControlNetworkMembership(const Binding& binding, std::span<const std::uint8_t> message);
Bytes encodeControlClipboardCollections(const Binding& binding, std::span<const std::uint8_t> message);
ControlEnvelope decodeControl(std::span<const std::uint8_t> body);

// Pairing messages, restricted to the single Control stream of a pairing link.
enum class PairingKind : std::uint8_t {
    hello = 1,
    confirm = 2,
    cancel = 3,
    pinnedEndpoint = 4,
    complete = 5,
    deviceName = 6,
    mainEndpoint = 7,
};

struct PairingMessage {
    PairingKind kind = PairingKind::hello;
    DeviceId device{};
    bool initiator = false;
    Bytes nonce;
    std::string name;
    Bytes context;
    std::uint16_t port = 0;
};

Bytes encodePairing(const PairingMessage& message);
PairingMessage decodePairing(std::span<const std::uint8_t> body);
Bytes pairingContextId(const DeviceId& initiator, const DeviceId& acceptor,
                       std::span<const std::uint8_t> initiatorNonce,
                       std::span<const std::uint8_t> acceptorNonce);

enum class LeaseKind : std::uint8_t {
    request = 1,
    grant = 2,
    renew = 3,
    renewed = 4,
    release = 5,
    revoked = 6,
    denied = 7,
    targets = 8,
    applied = 9,
    layoutSync = 10,
    displayWallpaper = 11,
    requestWallpapers = 12,
    controllerPresence = 13,
    controllerSelection = 14,
    forgetControllerEnvironment = 15,
    layoutPreview = 16,
};

struct DisplayDescriptor {
    std::string id;
    std::string name;
    double x = 0;
    double y = 0;
    double width = 0;
    double height = 0;
    // In-memory per-monitor DPI scale factor (0 = unspecified; not serialized on wire).
    double scale = 0;
};

struct InputLeaseMessage {
    LeaseKind kind = LeaseKind::request;
    Uuid requestId{};
    Uuid leaseId{};
    std::string displayId;
    std::uint64_t topologyGeneration = 0;
    std::uint64_t ttl = 0;
    std::uint8_t reason = 0;
    std::uint64_t generation = 0;
    std::vector<DisplayDescriptor> displays;
    // Layout JSON (10/16, empty ends preview on 16) or displayWallpaper JPEG (11).
    Bytes payload;
    // Tag 13/14/15 input sharing environment fields
    bool isController = false;
    bool receiverPaused = false;
    bool remember = false;
    std::optional<std::string> ssid;
    std::optional<DeviceId> preferredController;
    std::optional<std::uint64_t> claimedAtMs;
    DeviceId selectedController{};
};

Bytes encodeInputLease(const InputLeaseMessage& message);
InputLeaseMessage decodeInputLease(std::span<const std::uint8_t> body);

constexpr std::uint16_t macAuxPage = 0xFF01;

struct InputControl {
    enum class Type : std::uint8_t { key = 1, button = 2 };
    Type type = Type::key;
    std::uint16_t page = 7;
    std::uint16_t usage = 0;
    std::uint8_t button = 0;
    bool operator==(const InputControl&) const = default;
    bool operator<(const InputControl& other) const { return sortKey() < other.sortKey(); }
    static InputControl key(std::uint16_t page, std::uint16_t usage);
    static InputControl mouseButton(std::uint8_t index);
    bool valid() const;
    bool modifier() const;
    std::uint32_t sortKey() const;
};

struct MotionSample {
    std::uint64_t epoch = 0;
    std::uint64_t sequence = 0;
    double dx = 0;
    double dy = 0;
    double scrollX = 0;
    double scrollY = 0;
    bool valid(bool allowZero) const;
};

enum class SemanticKind : std::uint8_t {
    press = 1,
    release = 2,
    repeat = 3,
    discreteScroll = 4,
    mouseIntent = 5,
    trackpad = 6,
};

// What a Mac trackpad did; the receiver decides how its OS performs it.
enum class TrackpadKind : std::uint8_t {
    swipe = 1,               // argument: TrackpadDirection of the fingers' travel
    spread = 2,              // thumb and three fingers apart
    pinch = 3,               // thumb and three fingers together
    swipeFromRightEdge = 4,
    threeFingerTap = 5,
    smartMagnify = 6,        // two-finger double tap
    magnify = 7,             // argument: TrackpadPhase; value: magnification change
    scrollPhase = 8,         // argument: TrackpadScrollPhase
};
enum class TrackpadDirection : std::uint8_t { left = 1, right = 2, up = 3, down = 4 };
enum class TrackpadPhase : std::uint8_t { began = 1, changed = 2, ended = 3 };
enum class TrackpadScrollPhase : std::uint8_t { began = 1, ended = 2, momentumBegan = 3, momentumEnded = 4 };

struct TrackpadEvent {
    TrackpadKind kind = TrackpadKind::swipe;
    std::uint8_t argument = 0;
    double value = 0;
    bool valid() const;
};

struct SemanticInput {
    SemanticKind kind = SemanticKind::press;
    InputControl control;
    double x = 0;
    double y = 0;
    TrackpadEvent trackpad;
};

enum class ReliableKind : std::uint8_t {
    enter = 1,
    transition = 2,
    snapshot = 3,
    leave = 4,
    reset = 5,
};

struct InputPacket {
    Binding binding;
    Uuid leaseId{};
    bool isMotion = false;
    MotionSample motion;
    ReliableKind reliableKind = ReliableKind::enter;
    std::uint64_t controlSequence = 0;
    std::uint64_t epoch = 0;
    std::uint64_t nextEpoch = 0;
    double anchorX = 0;
    double anchorY = 0;
    std::vector<InputControl> held;
    MotionSample finalSample;
    SemanticInput semantic;
};

// Returns nullopt if the envelope binding/channel/lease does not match.
std::optional<InputPacket> decodeInputPacket(std::span<const std::uint8_t> body,
                                             bool motionChannel, const Binding& expectedBinding,
                                             const Uuid& expectedLease);
Bytes encodeInputPacket(const InputPacket& packet);

enum class ClipboardKind : std::uint8_t {
    offer = 1,
    receipt = 2,
    pull = 3,
    chunk = 4,
    unavailable = 5,
    withdraw = 6,
};

enum class ClipboardStatus : std::uint8_t {
    accepted = 1,
    permissionDenied = 2,
    unavailable = 3,
    expired = 4,
    requiresBulk = 5,
    failed = 6,
};

struct ClipboardRepresentation {
    std::string type;
    Uuid blobId{};
    std::uint32_t byteCount = 0;
    Bytes sha256;
    Bytes inlineBytes;
    bool hasInline = false;
    bool valid() const;
};

struct ClipboardOffer {
    Uuid entryId{};
    DeviceId source{};
    std::vector<ClipboardRepresentation> representations;
    std::uint64_t retentionMilliseconds = 0;
    Bytes contentHash;
    bool concealed = false;
    bool valid() const;
};

Bytes computeClipboardContentHash(const ClipboardOffer& offer);
std::string encodeClipboardOffer(const ClipboardOffer& offer);
std::optional<ClipboardOffer> decodeClipboardOffer(const std::string& json, std::string* error);

struct ClipboardMessage {
    ClipboardKind kind = ClipboardKind::offer;
    ClipboardOffer offer;
    Uuid offerId{};
    Uuid blobId{};
    Uuid requestId{};
    std::uint32_t offset = 0;
    Bytes chunk;
    bool final = false;
    ClipboardStatus status = ClipboardStatus::accepted;
};

Bytes encodeClipboardMessage(const ClipboardMessage& message);
ClipboardMessage decodeClipboardMessage(std::span<const std::uint8_t> body);

}  // namespace dfw
