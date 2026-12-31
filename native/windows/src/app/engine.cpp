#ifdef _WIN32
#include <winsock2.h>
#include <ws2tcpip.h>
#include <windows.h>
#include "common/quic_client.hpp"
#else
#include <arpa/inet.h>
#include <netinet/in.h>
#include <sys/socket.h>
#endif

#include "app/engine.hpp"

#include <algorithm>
#include <chrono>
#include <cmath>
#include <cstring>
#include <ctime>
#include <filesystem>
#include <fstream>
#include <random>

#include "app/trackpad_actions.hpp"
#include "common/json.hpp"

namespace dfw {
namespace {

constexpr std::string_view pairingAlpn = "deskfuse/2-pair-tcp";
constexpr std::string_view mainAlpn = "deskfuse/2-tcp";
constexpr std::size_t maximumControlBuffer = 4 * 1024 * 1024 + 4;
constexpr std::size_t maximumInputBuffer = 4096 + 4;
constexpr std::size_t maximumPairingBuffer = 512 + 4;
constexpr std::size_t remoteQueueLimit = 8 * 1024 * 1024;
// 与 macOS BulkMessage.maximumBodyBytes 一致：协商 transferLink 后单条 Bulk 消息最大为一个 1 MiB 分块消息（含 33 字节头）。
constexpr std::size_t bulkBodyLimit = bulkTransferMessageMaximum + 49;
constexpr std::size_t bulkLegacyPayloadLimit = 32 * 1024;
constexpr std::size_t bulkQueueLimit = 4 * 1024 * 1024;
constexpr std::uint32_t transferCapabilities = capTransfer | capBulk | capDataStreams;
constexpr std::uint32_t transferLinkCapabilities = capLargeTransferChunks | capTransferLink;
constexpr std::uint32_t localCapabilities = capHeartbeat | capClipboard | capInput |
                                            transferCapabilities | capRemoteView | capClipboardFiles |
                                            capScreenLayoutSync | capWallpaperPull |
                                            capInputEnvironment | capNetworkMembership |
                                            capClipboardCollections | capInputTrackpad | capInputMacAux |
                                            transferLinkCapabilities | capSharedShelf |
                                            capSharedShelfSync | capClipboardConcealed;

std::string sanitizeWallpaperId(const std::string& id) {
    std::string out;
    out.reserve(std::min<std::size_t>(id.size(), 64));
    for (unsigned char c : id) {
        if ((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') ||
            c == '.' || c == '_' || c == '-') {
            out.push_back(static_cast<char>(c));
        } else {
            out.push_back('_');
        }
        if (out.size() >= 64) break;
    }
    if (out.empty()) return "main";
    return out;
}

Bytes bulkHandshake(std::uint8_t tag, const Binding& binding, const Uuid& ticket) {
    Bytes body{tag};
    append(body, std::string_view{"DF2BULK1"});
    append(body, binding.session);
    storeLE64(body, binding.generation);
    append(body, ticket);
    return body;
}

bool supportedClipboardType(const std::string& type) {
    static const std::set<std::string> supported = {
        "public.utf8-plain-text", "public.rtf", "public.html", "public.png", "public.tiff"};
    return supported.contains(type);
}

std::string joinTypes(const std::map<std::string, Bytes>& formats) {
    std::string out;
    for (const auto& [type, bytes] : formats) {
        if (!out.empty()) out += ", ";
        out += type;
        out += "(" + std::to_string(bytes.size()) + ")";
    }
    return out;
}

const ControlHelloExtension systemAudioHello{0x5341, {1}};
constexpr std::uint8_t systemAudioTag = 0x22;
constexpr int audioOff = 0, audioShare = 1, audioPlay = 2;

Bytes systemAudioFrame(const Binding& binding, std::uint8_t kind, const Bytes& samples = {}) {
    Bytes body{systemAudioTag};
    append(body, binding.session);
    storeLE64(body, binding.generation);
    body.push_back(kind);
    append(body, samples);
    return body;
}

const ControlHelloExtension trendHello{0x4451, {1}};
constexpr std::uint8_t trendTag = 0x23;

struct RoundTripTrend {
    std::deque<std::pair<std::uint64_t, std::uint16_t>> values;
    bool record(std::uint64_t now, std::uint16_t ms) {
        if (!values.empty() && now < values.back().first + 500) return false;
        while (!values.empty() && now >= values.front().first + 300000) values.pop_front();
        values.emplace_back(now, ms);
        return true;
    }
    std::string summary(std::uint64_t now, std::uint64_t window) const {
        std::vector<int> sorted;
        for (const auto& [time, value] : values) if (time + window >= now) sorted.push_back(value);
        if (sorted.empty()) return {};
        const auto last = sorted.back();
        const auto peak = std::max(1, *std::max_element(sorted.begin(), sorted.end()));
        static constexpr const char* marks[] = {"▁","▂","▃","▄","▅","▆","▇","█"};
        std::string graph;
        const auto bars = std::min<std::size_t>(sorted.size(), 24);
        for (std::size_t i = 0; i < bars; ++i) {
            const auto first = sorted.begin() + i * sorted.size() / bars;
            const auto end = sorted.begin() + (i + 1) * sorted.size() / bars;
            graph += marks[*std::max_element(first, end) * 7 / peak];
        }
        std::sort(sorted.begin(), sorted.end());
        const auto p = [&](std::size_t percent) { return std::to_string(sorted[(sorted.size() * percent - 1) / 100]); };
        return std::to_string(last) + " ms · P50 " + p(50) + " · P90 " + p(90) + " · P99 " + p(99) + "\n" + graph;
    }
};

const ControlHelloExtension screenLinkHello{0x4C4B, {1}};
constexpr std::uint8_t screenActionTag = 0x21;
const ControlHelloExtension groupPauseHello{0x4750, {1}};
constexpr std::uint8_t groupPauseTag = 0x24;
enum class ScreenAction : std::uint8_t {
    lock = 1, wakeForAuthentication, lockRequested, wakeRequested, denied, unavailable, alreadyActive, unlocked
};

Bytes screenActionFrame(const Binding& binding, ScreenAction kind, const Uuid& request) {
    Bytes body{screenActionTag};
    append(body, binding.session);
    storeLE64(body, binding.generation);
    body.push_back(static_cast<std::uint8_t>(kind));
    append(body, request);
    return body;
}

const ControlHelloExtension fileDragHello{0x4644, {2}};
const ControlHelloExtension downloadRevealHello{0x5246, {1}};
const ControlHelloExtension layoutPreviewHello{0x4C50, {1}};
constexpr std::uint64_t projectionIntervalMs = 50;
constexpr std::uint64_t projectionTimeoutMs = 1800;
constexpr std::uint64_t projectionLingerMs = 1200;
constexpr std::uint64_t fileDragEntryTimeoutMs = 3000;
const ControlHelloExtension concealedHello{0x4343, {1}};

bool supportsFileDrag(const ControlHello& hello) {
    const auto& extensions = hello.extensions;
    if (std::find(extensions.begin(), extensions.end(), fileDragHello) != extensions.end()) return true;
    // Only these exact pre-merge beta Hellos used bit 31 for the same drag payload.
    if (!(hello.capabilities & capClipboardConcealed)) return false;
    if (extensions == std::vector<ControlHelloExtension>{screenLinkHello, systemAudioHello, trendHello, groupPauseHello}) return true;
    auto count = extensions.size();
    if (count && extensions.back().type == 0x5244 && extensions.back().value.size() == 2) --count;
    return (count == 3 || (count == 4 && extensions[3] == systemAudioHello)) &&
           extensions[0] == trendHello && extensions[1] == screenLinkHello && extensions[2] == groupPauseHello;
}

std::uint32_t negotiatedCapabilities(const ControlHello& hello) {
    auto result = localCapabilities & hello.capabilities;
    // Old beta peers used bit 31 for drag. The original release had only the
    // optional RDP port. Require explicit confirmation for extended peers.
    if ((result & capClipboardConcealed) &&
        std::find(hello.extensions.begin(), hello.extensions.end(), concealedHello) == hello.extensions.end() &&
        !std::all_of(hello.extensions.begin(), hello.extensions.end(), [](const auto& ext) {
            return ext.type == 0x5244 && ext.value.size() == 2;
        })) result &= ~capClipboardConcealed;
    return result;
}

void appendPlatformExtensions(ControlHello& hello, Platform& platform) {
    hello.extensions.push_back(fileDragHello);
    hello.extensions.push_back(downloadRevealHello);
    hello.extensions.push_back(layoutPreviewHello);
    hello.extensions.push_back(concealedHello);
    hello.extensions.push_back(trendHello);
    hello.extensions.push_back(screenLinkHello);
    hello.extensions.push_back(groupPauseHello);
#ifdef _WIN32
    hello.extensions.push_back(systemAudioHello);
#endif
    if (auto port = platform.windowsRdpPort()) {
        Bytes payload;
        storeLE16(payload, *port);
        hello.extensions.push_back({0x5244, std::move(payload)});
    }
}

std::string timestamp(std::chrono::system_clock::time_point at = std::chrono::system_clock::now()) {
    using namespace std::chrono;
    const auto now = floor<milliseconds>(at);
    const auto secondsPart = floor<seconds>(now);
    const auto value = system_clock::to_time_t(secondsPart);
    std::tm utc{};
#ifdef _WIN32
    gmtime_s(&utc, &value);
#else
    gmtime_r(&value, &utc);
#endif
    char date[32]{};
    std::strftime(date, sizeof(date), "%Y-%m-%dT%H:%M:%S", &utc);
    char buffer[48];
    std::snprintf(buffer, sizeof(buffer), "%s.%03dZ", date, static_cast<int>((now - secondsPart).count()));
    return buffer;
}

std::uint64_t epochMs() {
    using namespace std::chrono;
    return static_cast<std::uint64_t>(
        duration_cast<milliseconds>(system_clock::now().time_since_epoch()).count());
}

bool validLayoutRevision(std::uint64_t revision) {
    return revision > 0 && revision <= epochMs() + 24 * 60 * 60 * 1000;
}

constexpr std::size_t previousLayoutScenes = 7;

PeerLayoutRecord readPeerLayout(const Json& item) {
    PeerLayoutRecord layout;
    if (auto scene = item.find("layoutScene"); scene && scene->isString() &&
        scene->asString().size() == 64 && unhex(scene->asString())) layout.scene = scene->asString();
    if (auto ho = item.find("hasPeerLayoutOffset"); ho && ho->isBool()) layout.hasOffset = ho->asBool();
    if (auto ox = item.find("peerLayoutOffsetX"); ox && ox->isNumber()) layout.x = ox->asDouble();
    if (auto oy = item.find("peerLayoutOffsetY"); oy && oy->isNumber()) layout.y = oy->asDouble();
    // A pre-sync saved offset outranks a fresh install's default.
    layout.revision = layout.hasOffset ? 2 : 1;
    if (auto rev = item.find("layoutSyncRevision"); rev && rev->isInteger() && rev->asInt() > 0 &&
        validLayoutRevision(static_cast<std::uint64_t>(rev->asInt()))) {
        layout.revision = static_cast<std::uint64_t>(rev->asInt());
        if (auto data = item.find("layoutSyncPayload"); data && data->isString() &&
            data->asString().size() <= (inputLayoutPayloadMaximum + 2) / 3 * 4) {
            auto payload = base64Decode(data->asString());
            if (payload && payload->size() <= inputLayoutPayloadMaximum) layout.payload = std::move(*payload);
        }
    }
    return layout;
}

void writePeerLayout(Json::Object& obj, const PeerLayoutRecord& layout, std::size_t& budget) {
    if (!layout.scene.empty()) obj["layoutScene"] = Json(layout.scene);
    obj["hasPeerLayoutOffset"] = Json(layout.hasOffset);
    obj["peerLayoutOffsetX"] = Json(layout.x);
    obj["peerLayoutOffsetY"] = Json(layout.y);
    obj["layoutSyncRevision"] = Json(static_cast<std::int64_t>(layout.revision));
    const auto encodedSize = (layout.payload.size() + 2) / 3 * 4;
    if (encodedSize && encodedSize <= budget) {
        obj["layoutSyncPayload"] = Json(base64Encode(layout.payload));
        budget -= encodedSize;
    }
}

std::string pathUtf8(const std::filesystem::path& path) {
#ifdef _WIN32
    auto u8 = path.u8string();
    return std::string(reinterpret_cast<const char*>(u8.data()), u8.size());
#else
    return path.string();
#endif
}

std::filesystem::path toPath(const std::string& value) {
#ifdef _WIN32
    return std::filesystem::path(std::u8string(value.begin(), value.end()));
#else
    return std::filesystem::path(value);
#endif
}

std::string sanitizeLocalDeviceName(const std::string& raw) {
    std::string cleaned;
    cleaned.reserve(raw.size());
    for (unsigned char c : raw) {
        if (c < 0x20 || c == 0x7F) continue;
        cleaned.push_back(static_cast<char>(c));
    }
    const auto first = cleaned.find_first_not_of(" \t\r\n");
    if (first == std::string::npos) return "Windows PC";
    const auto last = cleaned.find_last_not_of(" \t\r\n");
    cleaned = cleaned.substr(first, last - first + 1);
    while (cleaned.size() > 64) {
        cleaned.pop_back();
        while (!cleaned.empty() && (static_cast<unsigned char>(cleaned.back()) & 0xC0) == 0x80) {
            cleaned.pop_back();
        }
    }
    if (!isValidDiscoveryDeviceName(cleaned)) return "Windows PC";
    return cleaned;
}

std::optional<std::uint32_t> parseIPv4LiteralHostOrder(std::string_view text) {
    while (!text.empty() && (text.front() == ' ' || text.front() == '\t')) text.remove_prefix(1);
    while (!text.empty() && (text.back() == ' ' || text.back() == '\t')) text.remove_suffix(1);
    if (text.size() >= 2 && text.front() == '[' && text.back() == ']') {
        text.remove_prefix(1);
        text.remove_suffix(1);
    }
    if (text.size() > 7 && text[0] == ':' && text[1] == ':' &&
        (text[2] == 'f' || text[2] == 'F') && (text[3] == 'f' || text[3] == 'F') &&
        (text[4] == 'f' || text[4] == 'F') && (text[5] == 'f' || text[5] == 'F') &&
        text[6] == ':') {
        text.remove_prefix(7);
    }
    std::uint32_t value = 0;
    std::size_t pos = 0;
    for (int part = 0; part < 4; ++part) {
        if (part > 0) {
            if (pos >= text.size() || text[pos] != '.') return std::nullopt;
            ++pos;
        }
        if (pos >= text.size() || text[pos] < '0' || text[pos] > '9') return std::nullopt;
        std::uint32_t octet = 0;
        std::size_t digits = 0;
        while (pos < text.size() && text[pos] >= '0' && text[pos] <= '9') {
            octet = octet * 10u + static_cast<std::uint32_t>(text[pos] - '0');
            if (octet > 255u) return std::nullopt;
            ++pos;
            ++digits;
            if (digits > 3) return std::nullopt;
        }
        value = (value << 8) | octet;
    }
    if (pos != text.size()) return std::nullopt;
    return value;
}

bool isRfc1918Private(std::uint32_t ip) {
    const auto first = static_cast<std::uint8_t>((ip >> 24) & 0xFFu);
    const auto second = static_cast<std::uint8_t>((ip >> 16) & 0xFFu);
    return first == 10u || (first == 172u && second >= 16u && second <= 31u) ||
           (first == 192u && second == 168u);
}

std::string peerRemoteAddress(const TlsLink& tls, const std::string& fallbackHost) {
    const auto rawSock = tls.nativeSocket();
    if (rawSock != -1) {
        sockaddr_storage ss{};
#ifdef _WIN32
        int len = static_cast<int>(sizeof(ss));
        const int rc =
            ::getpeername(static_cast<SOCKET>(rawSock), reinterpret_cast<sockaddr*>(&ss), &len);
#else
        socklen_t len = sizeof(ss);
        const int rc =
            ::getpeername(static_cast<int>(rawSock), reinterpret_cast<sockaddr*>(&ss), &len);
#endif
        if (rc == 0) {
            char buf[INET6_ADDRSTRLEN]{};
            if (ss.ss_family == AF_INET) {
                const auto* sin = reinterpret_cast<const sockaddr_in*>(&ss);
                if (inet_ntop(AF_INET, &sin->sin_addr, buf, sizeof(buf))) return std::string(buf);
            } else if (ss.ss_family == AF_INET6) {
                const auto* sin6 = reinterpret_cast<const sockaddr_in6*>(&ss);
                if (inet_ntop(AF_INET6, &sin6->sin6_addr, buf, sizeof(buf))) return std::string(buf);
            }
        }
    }
    const std::string host = tls.remoteHost();
    return host.empty() ? fallbackHost : host;
}

}  // namespace

PeerLinkLocality classifyPeerLinkLocality(const std::string& remoteHost,
                                          const std::vector<LocalIPv4Interface>& localInterfaces) {
    const auto ipOpt = parseIPv4LiteralHostOrder(remoteHost);
    if (!ipOpt.has_value()) {
        // Loopback hostnames ("localhost", "::1") or non-IPv4 targets stay unknown (same-desk
        // backward-compatible unless SSIDs explicitly mismatch).
        return PeerLinkLocality::unknown;
    }
    const std::uint32_t peerIp = *ipOpt;
    const auto first = static_cast<std::uint8_t>((peerIp >> 24) & 0xFFu);
    const auto second = static_cast<std::uint8_t>((peerIp >> 16) & 0xFFu);

    // Loopback (127.0.0.0/8) or unspecified (0.0.0.0/8): keep unknown so loopback interop tests
    // are never misclassified as remoteTunnel.
    if (first == 0u || first == 127u) return PeerLinkLocality::unknown;

    // Link-local (169.254.0.0/16): Thunderbolt / USB4 direct IP bridge or direct P2P Ethernet.
    if (first == 169u && second == 254u) return PeerLinkLocality::thunderboltDirect;

    // CGNAT (100.64.0.0/10, e.g. Tailscale) or proxy/VPN fake-IP TUN (198.18.0.0/15).
    if ((peerIp & 0xFFC00000u) == 0x64400000u || (peerIp & 0xFFFE0000u) == 0xC6120000u) {
        return PeerLinkLocality::remoteTunnel;
    }

    bool hadValidLocalInterface = false;
    for (const auto& iface : localInterfaces) {
        const auto localIp = parseIPv4LiteralHostOrder(iface.address);
        const auto mask = parseIPv4LiteralHostOrder(iface.netmask);
        if (!localIp.has_value() || !mask.has_value() || *mask == 0u || *mask == 0xFFFFFFFFu) {
            continue;
        }
        hadValidLocalInterface = true;
        if ((peerIp & *mask) == (*localIp & *mask)) {
            return PeerLinkLocality::sameLan;
        }
    }
    if (!hadValidLocalInterface) {
        return isRfc1918Private(peerIp) ? PeerLinkLocality::unknown : PeerLinkLocality::remoteTunnel;
    }
    return PeerLinkLocality::remoteTunnel;
}

struct Engine::Link {
    struct RemoteOutbox {
        struct ActivePacket {
            Bytes data;
            std::size_t offset = 0;
        };
        std::deque<Bytes> controlQueue;
        std::deque<Bytes> videoQueue;
        std::optional<ActivePacket> active;
        std::uint64_t lastDropKeyFrameRequestMs = 0;
        static constexpr std::size_t maxControlPackets = 256;
        static constexpr std::size_t maxVideoFrames = 4;

        bool empty() const { return !active && controlQueue.empty() && videoQueue.empty(); }
        void clear() {
            controlQueue.clear();
            videoQueue.clear();
            active.reset();
        }
    };

    std::string label;
    std::string host;
    DeviceId peerId{};
    bool isMesh = false;
    TlsLink tls;
#ifdef _WIN32
    std::unique_ptr<QuicClient> quic;
#endif
    Mux mux;
    FrameDecoder decoder;
    Bytes out;
    std::size_t outOffset = 0;
    std::uint32_t controlId = 0;
    std::uint32_t inputId = 0;
    std::uint32_t motionId = 0;
    Binding inputBinding;
    std::set<Uuid> gameCancelledRequests;
    bool layoutPreviewAvailable = false;
    struct LayoutProjection {
        std::optional<Bytes> outbound, inbound;
        std::uint64_t nextSend = 0, nextRead = 0;
        std::uint64_t localUntil = 0, remoteUntil = 0;
        bool lingering = false;
    } projection;
    std::optional<InputLeaseMessage> pendingLayout;
    std::uint64_t sentLayoutRevision = 0;
    std::uint64_t answeredLayoutRevision = 0;
    std::uint64_t nextLayoutAttempt = 0;
    bool layoutOffered = false;
    std::uint64_t repeatInitialLayoutAt = 0;
    void resetLayoutSync(bool newScene = false) {
        pendingLayout.reset();
        sentLayoutRevision = answeredLayoutRevision = nextLayoutAttempt = 0;
        if (newScene) layoutOffered = false;
        repeatInitialLayoutAt = 0;
    }
    void resetLayoutSession(bool newScene = false) {
        projection = {};
        resetLayoutSync(newScene);
    }
    bool receiverAllowsLayout(const Engine& engine) const {
        // Win32 injects into the leased display's native bounds. Updating
        // routing geometry does not move the pointer or change that display.
        const auto& lease = engine.lease_;
        return !lease || (lease->peer == peerId && lease->binding == inputBinding &&
            lease->topology == localTopology && lease->expiresAt > nowMs() && engine.motionGate_ &&
            engine.held_.empty() && !engine.dragButton_ && engine.futureMotion_.empty());
    }
    Bytes deferredNetworkMembership;
    bool systemAudioAvailable = false;
    int systemAudioMode = audioOff;
    int playbackVolume = 75;
    bool systemAudioSubscribed = false;
    std::string systemAudioStatus;
    std::shared_ptr<SystemAudioPort> audioPort;
    std::uint64_t lastAudioFrame = 0;
    bool trendAvailable = false;
    bool shareTrend = false;
    RoundTripTrend localTrend, peerTrend;
    bool groupPauseAvailable = false;
    bool fileDragNegotiated = false;
    bool transferAvailable = false;
    bool revealNegotiated = false;
    void negotiateTransfer(const ControlHello& hello, std::uint32_t capabilities) {
        transferAvailable = (capabilities & transferCapabilities) == transferCapabilities;
        revealNegotiated = transferAvailable &&
            std::find(hello.extensions.begin(), hello.extensions.end(), downloadRevealHello) != hello.extensions.end();
    }
    std::uint64_t lastInputPresenceAt = 0;
    std::optional<std::string> sharedDeskSsid;
    bool screenLinkAvailable = false;
    std::optional<Uuid> screenRequest;
    std::optional<Uuid> unlockReceipt;
    std::uint64_t unlockReceiptDeadline = 0;
    bool waitingForUnlock = false;
    bool requestedLock = false;
    std::uint64_t screenRequestDeadline = 0;
    std::uint64_t nextScreenActionAt = 0;
    std::uint64_t nextEntryWakeAt = 0;
    std::string screenLinkStatus;
    std::uint64_t localTopology = 0;
    std::uint64_t remoteTopology = 0;
    std::vector<DisplayDescriptor> remoteDisplays;
    std::uint32_t remoteViewId = 0;
    std::uint64_t remoteViewReopenAt = 0;
    Bytes remoteInbound;
    std::size_t remoteInboundOffset = 0;
    RemoteOutbox remoteOutbox;
    std::map<std::uint32_t, Bytes> inbound;
    std::map<std::uint32_t, std::uint64_t> inboundSince;
    std::set<std::uint32_t> accepted;
    bool failed = false;

    explicit Link(bool initiator = true) : mux(initiator) {}
};

// ClipboardBulkMessage (DF2BLOB1): little-endian offsets and 16 KiB chunks.
static Bytes blobMessage(std::uint8_t tag, const Uuid& id) {
    Bytes message;
    append(message, std::string_view("DF2BLOB1"));
    message.push_back(tag);
    append(message, id);
    return message;
}

struct Engine::BulkLink {
    struct BlobRead {
        Uuid offer, blob;
        std::size_t next = 0;
    };
    std::map<Uuid, BlobRead> reads;
    std::deque<Bytes> blobQueue;
    Uuid ticket{};
    std::uint64_t lastActivity = 0;
    bool confirmed = false;
    bool readySent = false;
    bool active = false;
    // 本机监听、对端拨入（本机先通知对端 offer）；hello 通过后才在主连接确认 ticket。
    bool accepting = false;
    bool helloSeen = false;
    std::unique_ptr<TlsLink> tls;
    Bytes incoming;
    std::deque<Bytes> outgoing;
    std::size_t queuedBytes = 0;
    std::size_t written = 0;
};

Engine::Engine(Platform& platform, std::string dataDirectory)
    : platform_(platform), directory_(std::move(dataDirectory)), history_(directory_), transferCallbacks_({
          .sendControl = [this](const Bytes& payload) {
              if (!supportsTransfer() || payload.size() + 25 > mainPeerReceiveMaximum_) return false;
              auto body = encodeControlTransfer(mainBinding_, payload);
              Bytes framed;
              storeLE32(framed, static_cast<std::uint32_t>(body.size()));
              append(framed, body);
              mainLink_->mux.enqueue(mainLink_->controlId, framed);
              ++sentControl_;
              return true;
          },
          .openData = [this](const Bytes& header) -> std::optional<std::uint32_t> {
              if (!supportsTransfer()) return std::nullopt;
              return mainLink_->mux.open(Channel::data, header);
          },
          .sendData = [this](std::uint32_t stream, const Bytes& payload) {
              if (!supportsTransfer() || !mainLink_->mux.canEnqueue(stream, payload.size())) return false;
              mainLink_->mux.enqueue(stream, payload);
              return true;
          },
          .finishData = [this](std::uint32_t stream) {
              if (mainLink_) mainLink_->mux.finishData(stream);
          },
          .resetData = [this](std::uint32_t stream) {
              if (mainLink_) mainLink_->mux.cancelData(stream);
          },
          .canWrite = [this](std::uint32_t stream, std::size_t size) {
              return supportsTransfer() && mainLink_->mux.canEnqueue(stream, size);
          },
          .sendBulkSignal = [this](const Bytes& payload) { return sendBulkSignal(payload); },
          .linkNegotiated = [this] { return transferLinkNegotiated(); },
          .largeChunks = [this] { return largeTransferChunksNegotiated(); },
          .bulkReady = [this] { return bulkReady(); },
          .ensureBulk = [this] { ensureBulk(); },
          .sendBulk = [this](const Bytes& payload) { return sendBulkBody(payload); },
          .reserveBulk = [this](std::size_t size) { return reserveBulk(size); },
          .log = [this](const std::string& message, const char* level, const char* category) {
              appendLog(message, level, category);
          },
          .revealDownloads = [this](const Binding& binding, std::vector<std::filesystem::path> paths) {
              if (!supportsTransfer() || !mainLink_->revealNegotiated || mainBinding_ != binding ||
                  !config_.trusted || !trustStore_.findTrusted(config_.peer) || sessionLocked_ ||
                  !platform_.inputDesktopAvailable() || paths.empty()) return;
              const auto downloads = platform_.downloadsDirectory();
              for (const auto& path : paths)
                  if (!path.is_absolute() || path.parent_path() != downloads) return;
              std::lock_guard lock(revealMutex_);
              if (downloadReveals_.size() >= 8) downloadReveals_.pop_front();
              downloadReveals_.emplace_back(nowMs() + 15000, std::move(paths));
          },
      }), transfer_(transferCallbacks_), clipboardFiles_(transferCallbacks_),
      dragFiles_(dragCallbacks()), shelf_(transferCallbacks_, toPath(directory_) / "Shelf") {
    loadConfig();
#ifdef _WIN32
    remoteHost_ = std::make_unique<RemoteHost>(
        [this](const DeviceId& peer, Bytes data, bool isVideo) {
            post(EngineCommand{
                .kind = EngineCommand::Kind::sendRemoteHost,
                .enabled = isVideo,
                .data = std::move(data),
                .peerId = peer,
            });
        },
        [] { return true; },
        [this](const std::string& line, const char* level, const char* category) {
            postDiagnostic(category, line, level);
        });
#endif
    snapshot_.newPairingPaused = config_.newPairingPaused;
    snapshot_.fileShelfEnabled = config_.fileShelfEnabled;
    snapshot_.clipboardFilesEnabled = config_.clipboardFilesEnabled;
    snapshot_.shelf = shelf_.snapshot();
    snapshot_.status = "未连接";
    snapshot_.phase = EnginePhase::idle;
    inputAllowed_ = false;
}

Engine::~Engine() { stop(); }

void Engine::start() {
    if (thread_.joinable()) return;
    stop_ = false;
    thread_ = std::thread([this] { run(); });
}

void Engine::stop() {
    if (!thread_.joinable()) return;
    stop_ = true;
    commandCv_.notify_all();
    thread_.join();
    if (mainLink_) {
        mainLink_->audioPort.reset();
        mainLink_->systemAudioMode = audioOff;
        mainLink_->tls.close();
    }
    if (pinnedLink_) pinnedLink_->tls.close();
    if (initialLink_) initialLink_->tls.close();
    for (auto& [_, s] : meshSessions_) {
        s.listener.close();
        if (s.link) {
            s.link->audioPort.reset();
            s.link->systemAudioMode = audioOff;
            s.link->tls.close();
        }
    }
}

// Keep the log ring and snapshot flags confined to the engine thread.
void Engine::postDiagnostic(const char* category, const std::string& event, const char* level) {
    post(EngineCommand{.kind = EngineCommand::Kind::diagnostic, .itemId = category,
                       .auxText = event, .diagnosticLevel = level});
}

void Engine::post(EngineCommand command) {
    {
        std::unique_lock lock(commandMutex_);
        if (command.kind == EngineCommand::Kind::cleanupHistory && (!historyReady_ || stop_)) {
            lock.unlock();
            if (command.historyCleanupResult) command.historyCleanupResult(-1, 0, 0);
            return;
        }
        if (command.kind == EngineCommand::Kind::sendRemote) {
            const bool isMouseMove =
                command.data.size() > 13 &&
                std::memcmp(command.data.data() + 5, "{\"mouse\":", 9) == 0;
            if (isMouseMove && pendingRemoteBytes_ >= remoteQueueLimit / 2) {
                return;
            }
            if (command.data.size() > remoteQueueLimit - pendingRemoteBytes_) {
                return;
            }
            pendingRemoteBytes_ += command.data.size();
        } else if (command.kind == EngineCommand::Kind::sendRemoteHost && command.enabled) {
            // Bounded video command queue: drop excess frames under pressure instead of closing stream.
            if (pendingRemoteHostVideos_ >= 6) {
#ifdef _WIN32
                if (remoteHost_) remoteHost_->requestKeyFrame();
#endif
                return;
            }
            ++pendingRemoteHostVideos_;
        }
        if (command.kind == EngineCommand::Kind::projectLayout && !commands_.empty() &&
            commands_.back().kind == command.kind && commands_.back().projectionKind == command.projectionKind)
            commands_.back() = std::move(command);
        else
            commands_.push_back(std::move(command));
    }
    commandCv_.notify_one();
}

EngineSnapshot Engine::snapshot() {
    std::lock_guard lock(snapshotMutex_);
    return snapshot_;
}

SnapResult Engine::previewMovePeer(double dx, double dy,
                                   std::optional<double> snapDistance) const {
    std::lock_guard lock(layoutMutex_);
    return screenLayout_.previewMovePeer(dx, dy, snapDistance);
}

Json Engine::previewScaleLayout(const LayoutScaleEdit& edit) const {
    std::lock_guard lock(layoutMutex_);
    const auto preview = screenLayout_.scaled(edit);
    if (!preview) return Json::Object{};
    return preview->toJson({}, {}, true, {});
}

std::string Engine::layoutProjectionJson() const {
    std::lock_guard lock(layoutMutex_);
    return projectionJson_;
}

std::string Engine::historyJson() const {
    Json snapshot;
    {
        std::lock_guard lock(historyMutex_);
        snapshot = history_.toJson();
    }
    return snapshot.dump();
}

std::string Engine::historyItemText(const std::string& itemId) const {
    std::lock_guard lock(historyMutex_);
    return history_.loadText(itemId);
}

std::vector<std::filesystem::path> Engine::takeDownloadReveal() {
    std::lock_guard lock(revealMutex_);
    const auto now = nowMs();
    while (!downloadReveals_.empty() && downloadReveals_.front().first <= now) downloadReveals_.pop_front();
    if (downloadReveals_.empty()) return {};
    auto paths = std::move(downloadReveals_.front().second);
    downloadReveals_.pop_front();
    return paths;
}

std::deque<Bytes> Engine::takeRemoteData(std::uint64_t& disconnects) {
    std::lock_guard lock(remoteMutex_);
    disconnects = remoteDisconnects_;
    std::deque<Bytes> result;
    result.swap(remoteData_);
    remoteDataBytes_ = 0;
    return result;
}

void Engine::stepClipboardPollForTest(std::uint64_t now) { clipboardTick(now); }

void Engine::resetClipboardRetry() {
    clipboardRetrySerial_.reset();
    clipboardRetryAttempts_ = 0;
}

std::string_view Engine::currentHistoryItemId(std::uint64_t serial) const {
    if (serial != 0 && serial == currentHistorySerial_) return currentHistoryId_;
    return {};
}

std::optional<std::string> Engine::recordLocalHistoryWithDiagnostics(
    const std::map<std::string, Bytes>& formats,
    const std::string& imageSemanticKey,
    std::uint64_t clipboardSerial) {
    for (const auto& [type, bytes] : formats) {
        if (bytes.size() > kClipboardHistoryMaxBlobBytes) {
            appendLog("剪贴板格式 " + type + " 超过历史记录 " +
                      formatByteSizeMiB(kClipboardHistoryMaxBlobBytes) + " 上限（" +
                      std::to_string(bytes.size()) + " bytes / " +
                      formatByteSizeMiB(bytes.size()) + "），已跳过入库");
        }
    }
    std::lock_guard lock(historyMutex_);
    return history_.record(formats, "本机", false, epochMs(), imageSemanticKey,
                           currentHistoryItemId(clipboardSerial));
}

void Engine::run() {
    platformNetworkInit();
    appendLog("引擎启动", "INFO", "app");
    std::string error;
    identity_ = Identity::loadOrCreate(directory_ + "/identity", &error);
    if (!identity_) {
        appendLog("本机身份不可用", "ERROR", "app");
        setPhase(EnginePhase::error, "本机身份不可用: " + error);
        updateSnapshot();
        return;
    }
    localDeviceName_ = sanitizeLocalDeviceName(platform_.deviceName());
    {
        std::lock_guard lock(historyMutex_);
        history_.setSyncActorId(clipboardCollectionActorId(identity_->deviceId));
        history_.load();
    }
    config_.screenCrossingEnabled = true;
    screenCrossingEnabled_ = true;
    roleMachine_.configure(
        deviceIdFingerprint(identity_->deviceId),
        config_.trusted ? deviceIdFingerprint(config_.peer) : "",
        config_.localControllerEnabled,
        config_.localClaimedAtMs > 0 ? std::optional<std::uint64_t>(config_.localClaimedAtMs) : std::nullopt);
    refreshWifiSsid(nowMs(), true, false);
    refreshLayoutScene();
    refreshLocalDisplays();
    refreshLocalWallpaper();
    platform_.startClipboardNotifications();
    clipboardSerialSeen_ = platform_.clipboardSerial();
    resetClipboardRetry();
    try {
        auto initialClip = platform_.readClipboard();
        if (initialClip.hasSnapshot()) {
            const auto fp = fingerprintClipboard(initialClip.snapshot.formats);
            echoGuard_.recordLocalCommitted(fp, nowMs());
            if (!initialClip.snapshot.isConcealed) {
                const auto serial = initialClip.snapshot.serial != 0
                    ? initialClip.snapshot.serial : clipboardSerialSeen_;
                currentHistoryId_ = recordLocalHistoryWithDiagnostics(
                    initialClip.snapshot.formats, hex(fp.semanticHash), serial).value_or("");
                currentHistorySerial_ = serial;
            }
        } else if (initialClip.status == ClipboardReadStatus::openFailed) {
            clipboardRetrySerial_ = clipboardSerialSeen_;
            clipboardRetryAttempts_ = 1;
            appendLog("启动时剪贴板暂时被其他程序占用（serial=" +
                      std::to_string(clipboardSerialSeen_) + "，第 1/" +
                      std::to_string(clipboardOpenMaxAttempts) + " 次尝试），将自动补读" +
                      (initialClip.diagnostic.empty() ? "" : "：" + initialClip.diagnostic));
        } else if (!initialClip.diagnostic.empty()) {
            appendLog("启动时剪贴板未入库（serial=" + std::to_string(clipboardSerialSeen_) +
                      "）：" + initialClip.diagnostic);
        }
    } catch (...) {
    }
    historyReady_ = true;
    inputAllowed_ = config_.inputAllowed;
    snapshot_.localDeviceName = localDeviceName_;
    snapshot_.dataDirectory = directory_;
    snapshot_.localFingerprint = deviceIdFingerprint(identity_->deviceId);
    snapshot_.clipboardEnabled = config_.clipboardEnabled;
    snapshot_.inputAllowed = inputAllowed_;
    snapshot_.canControl = !config_.inputEmergencyPaused && mainActive_ && (mainCapabilities_ & capInput) != 0 &&
                           !peerTargets_.empty() && !lease_.has_value();
    snapshot_.controlling = controllerCapturing_ || controllerRequesting_;
    snapshot_.host = config_.host;
    snapshot_.mainPort = config_.mainPort;

    discovery_.start(
        identity_->deviceId,
        [this](const DeviceId& sender, const std::string& remoteHost, std::uint16_t remotePort,
               std::uint64_t /*nonce*/) {
            if (config_.newPairingPaused) return;
            const auto now = nowMs();
            if (pairingAsAcceptor_ && pairingListener_.isOpen() && !initialLink_) {
                discovery_.sendDirectAnnounce(
                    LanAdvertisement{DiscoveryPurpose::pairing, pairingListener_.port(),
                                     std::nullopt, localDeviceName_},
                    remoteHost, remotePort);
                return;
            }
            if (trustStore_.findTrusted(sender) != nullptr) return;
            if (phase_ == EnginePhase::pairing || initialLink_ || pinnedLink_ ||
                pendingPairRequest_.has_value()) {
                return;
            }
            if (auto it = rejectedPairWakeCooldown_.find(sender);
                it != rejectedPairWakeCooldown_.end() && now < it->second) {
                return;
            }
            if (auto it = lastPairWakeBySender_.find(sender);
                it != lastPairWakeBySender_.end() && now - it->second < 8000) {
                return;
            }
            if (lastPairWakeGlobalAt_ != 0 && now - lastPairWakeGlobalAt_ < 4000) return;
            lastPairWakeGlobalAt_ = now;
            lastPairWakeBySender_[sender] = now;
            appendLog("收到局域网配对唤醒请求，临时开启配对窗口", "INFO", "pairing");
            beginAcceptingPairing(60000);
            if (pairingListener_.isOpen()) {
                discovery_.sendDirectAnnounce(
                    LanAdvertisement{DiscoveryPurpose::pairing, pairingListener_.port(),
                                     std::nullopt, localDeviceName_},
                    remoteHost, remotePort);
            }
        },
        [this](const std::vector<DiscoveredDevice>& devices) {
            discoveredDevices_ = devices;
            const auto now = nowMs();
            if (identity_) {
                if (config_.trusted && !manuallyDisconnected_.contains(config_.peer) && !mainActive_ && !mainLink_ &&
                    phase_ != EnginePhase::pairing && !initialLink_ && !pinnedLink_) {
                    for (const auto& d : devices) {
                        if (now > d.lastSeenMs + 1000) continue;
                        if (d.purpose == DiscoveryPurpose::main && d.deviceId == config_.peer &&
                            d.intendedPeer.has_value() && *d.intendedPeer == identity_->deviceId &&
                            !d.host.empty() && d.tcpPort > 0) {
                            const bool shouldDial =
                                !mainListener_.isOpen() ||
                                shouldDialMeshPeer(identity_->deviceId, config_.peer);
                            if (shouldDial && now >= lastAutoConnectDiscoveredAt_ + 1000) {
                                lastAutoConnectDiscoveredAt_ = now;
                                stopMainListener();
                                beginMain(d.host, d.tcpPort, "discovery");
                            }
                            break;
                        }
                    }
                }
                for (const auto& d : devices) {
                    if (d.purpose != DiscoveryPurpose::main || !d.intendedPeer.has_value() ||
                        *d.intendedPeer != identity_->deviceId || d.host.empty() || d.tcpPort == 0) {
                        continue;
                    }
                    if ((config_.trusted && d.deviceId == config_.peer) || d.deviceId == directPairingPeer()) continue;
                    if (now > d.lastSeenMs + 1000 || !trustStore_.findTrusted(d.deviceId) ||
                        manuallyDisconnected_.contains(d.deviceId)) continue;
                    auto& session = meshSessions_[d.deviceId];
                    session.peerId = d.deviceId;
                    if (session.active || session.link) continue;
                    const bool shouldDial =
                        !session.listener.isOpen() ||
                        shouldDialMeshPeer(identity_->deviceId, d.deviceId);
                    if (shouldDial && now >= session.lastDialAttemptAt + 1000) {
                        session.lastDialAttemptAt = now;
                        session.listener.close();
                        syncDiscoveryAdvertisements();
                        beginMeshDial(session, d.host, d.tcpPort);
                    }
                }
            }
            updateSnapshot();
        },
        kLanDiscoveryDefaultPort,
        [this](const DeviceId& sender, const std::string& host) {
            handleKnownPeerSeenOnLan(sender, host);
        });
    localAddresses_ = discovery_.localInterfaces();
    lastInterfacePoll_ = nowMs();
    syncPeerLinkContext();
    syncDiscoveryAdvertisements();
    discovery_.triggerScan(nowMs());

    appendLog("局域网发现服务" +
              std::string(discovery_.beaconBound() ? "已就绪 (UDP 47652)" : "仅扫描模式"));
    if (!config_.trusted) {
        setPhase(EnginePhase::idle, "未配对，点击「添加电脑」自动发现局域网内的 Mac");
    } else {
        setPhase(EnginePhase::idle,
                 "已配对 " + (config_.peerName.empty() ? "Mac" : config_.peerName) +
                     "，正在局域网寻找对端…");
        autoConnectAt_ = nowMs() + 800;
        appendLog("主连接自动发现 delayMs=800", "INFO", "network");
    }
    updateSnapshot();

    std::uint64_t lastTick = 0;
    std::uint64_t nextGamePoll = 0;
    while (!stop_) {
        // Check focus before forwarding queued captures or injecting peer input.
        // A game can also switch display mode without changing its window.
        const auto inputNow = nowMs();
        const bool sharing = controllerCapturing_ || controllerRequesting_ || lease_;
        if (inputNow >= nextGamePoll || (sharing && platform_.foregroundWindowChanged())) {
            nextGamePoll = inputNow + (sharing ? 60 : 120);
            refreshGameActivity();
        }
        bool ioProgress = false;
        {
            std::deque<EngineCommand> pending;
            {
                std::lock_guard lock(commandMutex_);
                pending.swap(commands_);
                pendingRemoteBytes_ = 0;
                pendingRemoteHostVideos_ = 0;
            }
            if (!pending.empty()) ioProgress = true;
            for (const auto& command : pending) {
                if (!stop_) {
                    handleCommand(command);
                } else if (command.historyCleanupResult) {
                    command.historyCleanupResult(-1, 0, 0);
                }
            }
        }
        if (stop_) break;
        const auto loopNow = nowMs();
        if (auto wake = discovery_.poll(loopNow); wake.has_value()) {
            ioProgress = true;
            if (wake->status == LanDiscoveryService::WakeupResult::Status::ready) {
                appendLog("对方已开启配对窗口", "INFO", "pairing");
                beginPairing(wake->host, wake->pairingPort);
            } else if (wake->status == LanDiscoveryService::WakeupResult::Status::timedOut) {
                if (phase_ == EnginePhase::pairing && !initialLink_ && !pairingAsAcceptor_) {
                    setPhase(EnginePhase::error, "对方未响应配对请求，请确认对方已打开 DeskFuse");
                }
            }
        }
        pollListeners(loopNow);
        if (initialLink_ && pollLink(*initialLink_)) ioProgress = true;
        if (pinnedLink_ && pollLink(*pinnedLink_)) ioProgress = true;
        if (mainLink_ && pollLink(*mainLink_)) ioProgress = true;
        if (pollMeshSessions(loopNow)) ioProgress = true;
        // pollLink may have just received a Bulk offer and stamped lastActivity
        // after loopNow. A stale unsigned timestamp would expire the new dial.
        if (pollBulk(nowMs())) {
            ioProgress = true;
            if (mainLink_ && !mainLink_->failed) pumpWrites(*mainLink_);
        }
        if (initialLink_ && initialLink_->failed) closeLink(initialLink_, "连接中断");
        if (pinnedLink_ && pinnedLink_->failed) closeLink(pinnedLink_, "连接中断");
        if (mainLink_ && mainLink_->failed) recoverMainTransport();
        const auto now = nowMs();
        if (now - lastTick >= 20) {
            lastTick = now;
            tick(now);
        } else if (supportsTransfer() && transfer_.phase() == FileTransferPhase::preparing) {
            // 常规 tick 也会推进文件准备，每轮网络轮询只执行一次。
            transfer_.tick(now);
            if (mainLink_ && !mainLink_->failed) pumpWrites(*mainLink_);
            ioProgress = true;
        }
        if (now - lastSnapshot_ >= 150) {
            lastSnapshot_ = now;
            if (snapshotDirty_ || hasSnapshotChanges()) {
                updateSnapshot();
            }
        }
        if (!ioProgress) {
            bool remoteHostStreaming = false;
#ifdef _WIN32
            remoteHostStreaming = remoteHost_ && remoteHost_->active();
#endif
            const bool highPriority =
                (supportsTransfer() && transfer_.isActiveTransfer()) ||
                remoteViewerActive_ || remoteHostStreaming || controllerCapturing_ || lease_.has_value();
            const bool connectedOrPairing =
                mainActive_ || mainLink_ != nullptr || initialLink_ != nullptr ||
                pinnedLink_ != nullptr || !meshSessions_.empty();
            const auto waitMs = highPriority ? std::chrono::milliseconds(1)
                                             : (connectedOrPairing ? std::chrono::milliseconds(4)
                                                                   : std::chrono::milliseconds(15));
            std::unique_lock lock(commandMutex_);
            commandCv_.wait_for(lock, waitMs, [this] { return stop_.load() || !commands_.empty(); });
        }
    }
    {
        std::deque<EngineCommand> pending;
        {
            std::lock_guard lock(commandMutex_);
            historyReady_ = false;
            pending.swap(commands_);
        }
        for (const auto& command : pending) {
            if (command.historyCleanupResult) command.historyCleanupResult(-1, 0, 0);
        }
    }
    platform_.stopClipboardNotifications();
    discovery_.stop();
    pairingListener_.close();
    pinnedListener_.close();
    mainListener_.close();
    bulkListener_.close();
    for (auto& [_, s] : meshSessions_) {
        s.listener.close();
        closeMeshLink(s, "shutdown");
    }
    meshSessions_.clear();
    disconnect(false);
#ifdef _WIN32
    if (remoteHost_) remoteHost_->stop();
#endif
    if (bulkDial_.valid()) {
        try { bulkDial_.get().reset(); }
        catch (const std::exception&) { appendLog("关闭传输连接失败", "ERROR", "transfer"); }
    }
    appendLog("引擎关闭", "INFO", "app");
    platformNetworkShutdown();
}

void Engine::handleCommand(const EngineCommand& command) {
    switch (command.kind) {
        case EngineCommand::Kind::diagnostic:
            appendLog(command.auxText, command.diagnosticLevel.c_str(), command.itemId.c_str());
            return;
        case EngineCommand::Kind::pair:
            beginPairing(command.host, command.port);
            break;
        case EngineCommand::Kind::connect: {
            manuallyDisconnected_.erase(config_.peer);
            if (!config_.trusted) {
                setPhase(EnginePhase::error, "尚未配对，请先完成配对");
                break;
            }
            const DiscoveredDevice* discoveredMain = nullptr;
            if (identity_) {
                for (const auto& d : discoveredDevices_) {
                    if (d.purpose == DiscoveryPurpose::main && d.deviceId == config_.peer &&
                        d.intendedPeer.has_value() && *d.intendedPeer == identity_->deviceId &&
                        !d.host.empty() && d.tcpPort > 0) {
                        discoveredMain = &d;
                        break;
                    }
                }
            }
            if (discoveredMain) {
                beginMain(discoveredMain->host, discoveredMain->tcpPort, "manual-discovery");
            } else if (!config_.host.empty() && config_.mainPort > 0) {
                discovery_.triggerScan(nowMs());
                beginMain(config_.host, config_.mainPort, "manual-cache");
            } else {
                discovery_.triggerScan(nowMs());
                beginWaitForMain();
            }
            break;
        }
        case EngineCommand::Kind::disconnect:
            manuallyDisconnected_.insert(config_.peer);
            disconnect(true);
            setPhase(EnginePhase::idle, "已断开");
            break;
        case EngineCommand::Kind::forgetPairing:
            if (config_.trusted) forgetSinglePeer(config_.peer);
            break;
        case EngineCommand::Kind::setClipboardFiles:
            if (!config_.trusted || command.itemId != deviceIdFingerprint(config_.peer)) break;
            appendLog(command.enabled ? "文件剪贴板已开启" : "文件剪贴板已关闭", "INFO", "clipboard");
            config_.clipboardFilesEnabled = command.enabled;
            announceClipboardFiles();
            saveConfig();
            break;
        case EngineCommand::Kind::setClipboardDirection: {
            const auto peer = parsePeerKey(command.itemId);
            auto* rec = peer ? trustStore_.findTrustedMutable(*peer) : nullptr;
            if (!rec || (rec->clipboardSend == command.clipboardSend && rec->clipboardReceive == command.clipboardReceive)) break;
            rec->clipboardSend = command.clipboardSend;
            rec->clipboardReceive = command.clipboardReceive;
            if (config_.trusted && *peer == config_.peer) {
                cancelClipboardFiles();
                announceClipboardFiles();
                primaryCollectionSync_.reset();
                if (!rec->clipboardReceive) incomingClip_.reset();
                if (!rec->clipboardSend) {
                    outgoingClip_.reset();
                    lastOfferedHash_.clear();
                    if (bulk_) {
                        bulk_->blobQueue.clear();
                        bulk_->reads.clear();
                    }
                }
            } else if (auto it = meshSessions_.find(*peer); it != meshSessions_.end()) {
                auto& session = it->second;
                session.collectionSync.reset();
                if (!rec->clipboardReceive) session.incomingClip.reset();
                if (!rec->clipboardSend) {
                    session.outgoingClip.reset();
                    session.lastOfferedHash.clear();
                }
            }
            saveConfig();
            if (canSyncCollections(*peer)) triggerCollectionSyncNow();
            break;
        }
        case EngineCommand::Kind::setClipboard:
            config_.clipboardEnabled = command.enabled;
            announceClipboardFiles();
            if (!command.enabled) {
                incomingClip_.reset();
                outgoingClip_.reset();
                lastOfferedHash_.clear();
                if (bulk_) {
                    bulk_->blobQueue.clear();
                    bulk_->reads.clear();
                }
            }
            saveConfig();
            appendLog(command.enabled ? "剪贴板同步已开启" : "剪贴板同步已关闭", "INFO", "clipboard");
            if (command.enabled) {
                triggerCollectionSyncNow();
            } else {
                primaryCollectionSync_.reset();
                for (auto& [_, session] : meshSessions_) {
                    session.incomingClip.reset();
                    session.outgoingClip.reset();
                    session.lastOfferedHash.clear();
                    session.collectionSync.reset();
                }
            }
            break;
        case EngineCommand::Kind::setInput:
            config_.inputAllowed = command.enabled;
            inputAllowed_ = command.enabled;
            saveConfig();
            if (!command.enabled) {
                if (lease_) revokeLease(3);
                auto msg = roleMachine_.closeIncomingControl();
                sendEnvironmentLease(msg);
            } else {
                auto msg = roleMachine_.resumeIncomingControl();
                sendEnvironmentLease(msg);
                if (mainActive_ && mainLink_ && (mainCapabilities_ & capInput)) announceTargets(*mainLink_);
                for (auto& [_, session] : meshSessions_) {
                    if (session.active && session.link && (session.capabilities & capInput)) announceTargets(*session.link);
                }
            }
            appendLog(command.enabled ? "已允许远程键鼠控制" : "已停止远程键鼠控制", "INFO", "input");
            break;
        case EngineCommand::Kind::setShareLocalKeyboard:
        case EngineCommand::Kind::setShareLocalMouse: {
            auto& sharing = command.kind == EngineCommand::Kind::setShareLocalKeyboard ?
                config_.shareLocalKeyboard : config_.shareLocalMouse;
            if (sharing == command.enabled || fileDragActive()) break;
            if (controllerCapturing_ || controllerRequesting_) stopControlMac(true, "sharing-changed");
            sharing = command.enabled;
            saveConfig();
            syncEdgeMonitor();
            break;
        }
        case EngineCommand::Kind::setGroupPauseEnabled:
            config_.groupPauseEnabled = command.enabled;
            saveConfig();
            syncEdgeMonitor();
            break;
        case EngineCommand::Kind::resumeInputLocally:
            if (!config_.inputEmergencyPaused || sessionLocked_) break;
            config_.inputEmergencyPaused = false;
            saveConfig();
            broadcastControllerPresence(true);
            syncEdgeMonitor();
            break;
        case EngineCommand::Kind::setFreeHandoff:
            config_.freeHandoff = command.enabled;
            saveConfig();
            syncEdgeMonitor();
            break;
        case EngineCommand::Kind::takeOverController:
        case EngineCommand::Kind::enableLocalController: {
            if (!identity_ || config_.inputEmergencyPaused) break;
            if (lease_) revokeLease(3);
            refreshWifiSsid(nowMs(), true, false);
            syncPeerLinkContext();
            auto msgs = roleMachine_.enableLocalController(identity_->deviceId, epochMs(), nowMs());
            roleMachine_.tick(nowMs(), mainActive_, lease_.has_value());
            if (command.kind == EngineCommand::Kind::takeOverController) {
                for (auto& message : msgs) {
                    if (message.kind == LeaseKind::controllerSelection) message.remember = false;
                }
            }
            config_.localControllerEnabled = true;
            config_.localClaimedAtMs = roleMachine_.localClaimedAtMs().value_or(epochMs());
            saveConfig();
            for (const auto& m : msgs) sendEnvironmentLease(m);
            rebuildScreenLayout();
            syncEdgeMonitor();
            appendLog("已在此 Windows 启用键鼠主控", "INFO", "input");
            break;
        }
        case EngineCommand::Kind::stopLocalController: {
            config_.freeHandoff = false;
            stopControlMac(true, "controller-disabled");
            const auto msgs = roleMachine_.stopLocalController(nowMs());
            config_.localControllerEnabled = false;
            config_.localClaimedAtMs = 0;
            saveConfig();
            for (const auto& m : msgs) sendEnvironmentLease(m);
            syncEdgeMonitor();
            appendLog("已结束本机主控", "INFO", "input");
            break;
        }
        case EngineCommand::Kind::closeIncomingControl: {
            if (lease_) revokeLease(3);
            const auto msg = roleMachine_.closeIncomingControl();
            sendEnvironmentLease(msg);
            appendLog("已关闭远程控制", "INFO", "input");
            break;
        }
        case EngineCommand::Kind::resumeIncomingControl: {
            const auto msg = roleMachine_.resumeIncomingControl();
            sendEnvironmentLease(msg);
            appendLog("已恢复接受远程控制", "INFO", "input");
            break;
        }
        case EngineCommand::Kind::setPointerOption: {
            const int value = command.pointerValue;
            auto& opts = config_.pointer;
            switch (command.pointerOption) {
                case 0: opts.resistance = std::clamp(value, 0, 2); break;
                case 1: opts.corners = std::clamp(value, 0, 20); break;
                case 2: opts.gain = std::clamp(value, 25, 300); break;
                case 3: opts.pollLimit = value == 125 || value == 250 || value == 500 ? value : 0; break;
                case 4: opts.shortcuts = value != 0; break;
                case 5:
                    if (!controllerCapturing_ && !controllerRequesting_) opts.swapModifiers = value != 0;
                    break;
                case 6: pointerLocked_ = value != 0; pointerPassUntil_ = 0; break;
                case 7: pointerAction(value); break;
                case 8: restoreLayoutOffset(value != 0); break;
                case 9: opts.fullScreenGuard = value != 0; saveConfig(); break;
                default: break;
            }
            lastEdgeKey_.clear();
            if (command.pointerOption < 6) saveConfig();
            break;
        }
        case EngineCommand::Kind::setScreenCrossing:
            screenCrossingEnabled_ = command.enabled;
            config_.screenCrossingEnabled = command.enabled;
            saveConfig();
            if (!screenCrossingEnabled_ && (controllerCapturing_ || controllerRequesting_)) {
                stopControlMac(true, "crossing-disabled");
            }
            syncEdgeMonitor();
            appendLog(screenCrossingEnabled_ ? "已开启边缘跨屏" : "已暂停边缘跨屏", "INFO", "input");
            break;
        case EngineCommand::Kind::returnToLocal:
            if (controllerCapturing_ || controllerRequesting_) {
                boundaryCooldownUntil_ = nowMs() + 250;
                stopControlMac(true, "return-to-local");
            }
            syncEdgeMonitor();
            break;
        case EngineCommand::Kind::setPeerInLayout:
            config_.peerIncludedInLayout = command.enabled;
            if (!command.enabled && (controllerCapturing_ || controllerRequesting_)) {
                stopControlMac(true, "layout-excluded");
            }
            syncPeerLinkContext();
            roleMachine_.tick(nowMs(), mainActive_, lease_.has_value());
            saveConfig();
            rebuildScreenLayout();
            syncEdgeMonitor();
            appendLog(command.enabled ? "已将对端屏幕加入排布" : "已将对端屏幕移出排布", "INFO", "input");
            break;
        case EngineCommand::Kind::projectLayout:
            projectLayout(command);
            break;
        case EngineCommand::Kind::scaleLayout:
        case EngineCommand::Kind::movePeerLayout: {
            if (!config_.trusted || !config_.peerIncludedInLayout || controllerCapturing_ ||
                controllerRequesting_ || fileDragActive()) break;
            std::optional<std::pair<double, double>> updated;
            {
                std::lock_guard lock(layoutMutex_);
                if (command.kind == EngineCommand::Kind::scaleLayout) {
                    // A peer or scene can change while the handle is held.
                    if (command.layoutRevision != layoutRevision_ || config_.inputEmergencyPaused ||
                        (lease_ && (!mainLink_ || !mainLink_->receiverAllowsLayout(*this)))) break;
                    auto scaled = screenLayout_.scaled(command.layoutScale);
                    if (!scaled) break;
                    // A resize can keep the same peer offset. Compare sizes instead.
                    const auto& before = screenLayout_.displays();
                    const auto& after = scaled->displays();
                    if (std::equal(before.begin(), before.end(), after.begin(), after.end(),
                                   [](const auto& a, const auto& b) { return a.frame == b.frame; })) break;
                    screenLayout_ = std::move(*scaled);
                    updated = screenLayout_.peerOffset();
                } else {
                    const auto before = screenLayout_.peerOffset();
                    updated = screenLayout_.commitMovePeer(command.dx, command.dy);
                    if (updated == before) break;
                }
            }
            if (updated) {
                if (layoutHistoryPeer_ != config_.peer) layoutUndo_.clear();
                layoutHistoryPeer_ = config_.peer;
                layoutRedo_.clear();
                layoutUndo_.push_back(currentLayoutOffset());
                if (layoutUndo_.size() > 30) layoutUndo_.pop_front();
                config_.hasPeerLayoutOffset = true;
                config_.peerLayoutOffsetX = updated->first;
                config_.peerLayoutOffsetY = updated->second;
                ++layoutRevision_;
                saveLayoutEdit();
                syncEdgeMonitor();
            }
            break;
        }
        case EngineCommand::Kind::requestWallpapers:
            refreshLocalWallpaper();
            requestPeerWallpapers();
            break;
        case EngineCommand::Kind::edgeSample: {
            const bool wasControlling = controllerCapturing_ || controllerRequesting_;
            handleEdgeSample(command.edgeSample);
            if ((controllerCapturing_ || controllerRequesting_) != wasControlling) {
                updateSnapshot();
            }
            return;
        }
        case EngineCommand::Kind::setAddress:
            config_.host = command.host;
            if (command.port > 0) config_.mainPort = command.port;
            saveConfig();
            break;
        case EngineCommand::Kind::controlMac:
            refreshGameActivity();
            if (gameActive_) break;
            if (config_.freeHandoff && !controllerCapturing_ && !controllerRequesting_ &&
                (!config_.peerIncludedInLayout || roleMachine_.peerReceiverPaused() || fileDragActive() ||
                 !claimForCrossing())) break;
            toggleControlMac();
            break;
        case EngineCommand::Kind::capture: {
            const bool wasControlling = controllerCapturing_ || controllerRequesting_;
            handleCapture(command.capture);
            if ((controllerCapturing_ || controllerRequesting_) != wasControlling) {
                updateSnapshot();
            }
            return;
        }
        case EngineCommand::Kind::openRemote:
            if (!supportsRemoteView() || (!command.itemId.empty() && command.itemId != deviceIdFingerprint(config_.peer))) {
                appendLog("远程画面不可用或设备已切换", "WARN", "remote");
                std::lock_guard lock(remoteMutex_);
                ++remoteDisconnects_;
                break;
            }
            if (!remoteViewerActive_) appendLog("远程查看开始", "INFO", "remote");
            remoteViewerActive_ = true;
            if (mainLink_ && mainLink_->remoteViewId == 0 && mainLink_->mux.isInitiator()) {
                openLinkRemoteView(*mainLink_, mainBinding_);
            }
            break;
        case EngineCommand::Kind::sendRemote:
            // A queued viewer command must never follow a change of primary peer.
            if (!command.itemId.empty() && command.itemId != deviceIdFingerprint(config_.peer)) return;
            if (mainLink_ && !mainLink_->failed && supportsRemoteView()) {
                enqueueLinkRemotePacket(*mainLink_, std::move(command.data), false);
            }
            return;
        case EngineCommand::Kind::sendRemoteHost:
            if (auto* link = findActiveLinkForPeer(command.peerId)) {
                if (link->remoteViewId != 0) {
                    enqueueLinkRemotePacket(*link, std::move(command.data), command.enabled);
                }
            }
            return;
        case EngineCommand::Kind::closeRemote:
            if (remoteViewerActive_) appendLog("远程查看结束", "INFO", "remote");
            remoteViewerActive_ = false;
            {
                std::lock_guard lock(remoteMutex_);
                remoteData_.clear();
                remoteDataBytes_ = 0;
            }
            if (mainLink_ && !mainLink_->failed) {
                pumpLinkRemoteOutbox(*mainLink_);
            }
            break;
        case EngineCommand::Kind::setFileShelf:
            if (config_.fileShelfEnabled != command.enabled)
                appendLog(command.enabled ? "启用暂存区" : "关闭暂存区", "INFO", "shelf");
            config_.fileShelfEnabled = command.enabled;
            if (!command.enabled) {
                if (shelfDirectOffer_ && transfer_.snapshot().offerId == *shelfDirectOffer_) transfer_.cancel();
                shelfDirectIds_.clear(); shelfDirectOffer_.reset();
            }
            syncShelfParticipation(); saveConfig(); break;
        case EngineCommand::Kind::shelfReveal: {
            if (!config_.fileShelfEnabled) break;
            syncShelfParticipation();
            std::optional<std::pair<double, double>> anchor;
            if (command.enabled && std::isfinite(command.dx) && std::isfinite(command.dy)) {
                anchor = std::make_pair(std::clamp(command.dx, 0.0, 1.0), std::clamp(command.dy, 0.0, 1.0));
            }
            shelf_.reveal(anchor);
            break;
        }
        case EngineCommand::Kind::shelfHide:
            if (!config_.fileShelfEnabled) break;
            syncShelfParticipation();
            shelf_.hide();
            break;
        case EngineCommand::Kind::shelfAdd:
            if (!config_.fileShelfEnabled) break;
            syncShelfParticipation(); shelf_.add(command.itemIds); break;
        case EngineCommand::Kind::shelfRemove:
            if (!config_.fileShelfEnabled) break;
            syncShelfParticipation(); shelf_.remove(command.itemIds); break;
        case EngineCommand::Kind::shelfSend: {
            if (!config_.fileShelfEnabled) break;
            const auto target = parsePeerKey(command.itemId);
            if (!target || meshOffer_ || transferBusy()) {
                shelf_.error("无法发送，请确认目标设备在线且当前传输已结束"); break;
            }
            if (*target != config_.peer) {
                auto it = meshSessions_.find(*target);
                if (it == meshSessions_.end() || !it->second.active || controllerCapturing_ || lease_ || !switchPrimaryPeer(*target)) {
                    shelf_.error("无法切换发送目标，请检查设备连接和当前控制状态"); break;
                }
            }
            if (!supportsTransfer()) { shelf_.error("对方未连接或不支持文件传输"); break; }
            shelfDirectIds_.assign(command.itemIds.begin(), command.itemIds.end());
            tickShelfDirect(); break;
        }
        case EngineCommand::Kind::removeTransferRecord:
            std::erase_if(transferHistory_, [&](const auto& record) { return record.id == command.itemId; });
            break;
        case EngineCommand::Kind::resendTransfer:
        case EngineCommand::Kind::sendExplorerFiles:
        case EngineCommand::Kind::sendFile:
            if (command.kind == EngineCommand::Kind::sendExplorerFiles) {
                const auto target = parsePeerKey(command.itemId);
                if (!target || command.itemIds.empty() || meshOffer_ || !selectTransferPeer(*target)) {
                    appendLog("未发送文件，请确认目标设备在线、支持此操作且没有进行中的传输。", "WARN", "transfer");
                    break;
                }
            }
            // The active device can change while the picker or the command queue is open.
            if (!command.itemId.empty() && (!config_.trusted || command.itemId != deviceIdFingerprint(config_.peer))) {
                appendLog("发送目标已变化，已取消此次发送。请重新选择设备。", "WARN", "transfer");
                break;
            }
            if (supportsTransfer()) {
                if (!command.itemId.empty()) {
                    std::shared_ptr<const std::vector<std::filesystem::path>> sources;
                    if (command.kind == EngineCommand::Kind::resendTransfer) {
                        const auto record = std::find_if(transferHistory_.begin(), transferHistory_.end(),
                            [&](const auto& item) { return item.id == command.auxText && item.recipient == command.itemId; });
                        if (record == transferHistory_.end() || !record->sources) {
                            appendLog("重发失败 reason=missing-source", "WARN", "transfer");
                            break;
                        }
                        sources = record->sources;
                    } else {
                        auto paths = std::make_shared<std::vector<std::filesystem::path>>();
                        for (const auto& item : command.itemIds) paths->push_back(toPath(item));
                        sources = std::move(paths);
                    }
                    const bool fromExplorer = command.kind == EngineCommand::Kind::sendExplorerFiles;
                    if (transfer_.sendMany(*sources, false, {}, fromExplorer)) {
                        manualOffer_ = transfer_.snapshot().offerId;
                        manualRecipient_ = command.itemId;
                        manualSources_ = std::move(sources);
                    }
                } else if (command.itemIds.empty()) {
                    if (!command.path.empty()) transfer_.send(command.path);
                } else {
                    std::vector<std::filesystem::path> paths;
                    for (const auto& item : command.itemIds) paths.push_back(toPath(item));
                    transfer_.sendMany(paths);
                }
                if (mainLink_ && !mainLink_->failed) pumpWrites(*mainLink_);
            }
            break;
        case EngineCommand::Kind::cancelTransfer:
            if (const auto task = transfer_.snapshot(); task.offerId == command.offerId &&
                command.offerId != Uuid{} && (transfer_.isActiveTransfer() || task.phase == FileTransferPhase::waitingForPeer)) {
                transfer_.cancel();
                if (mainLink_ && !mainLink_->failed) pumpWrites(*mainLink_);
            }
            break;
        case EngineCommand::Kind::acceptToDownloads:
            if (resolveMeshOffer(command.offerId, true)) break;
            if (supportsTransfer() && transfer_.snapshot().offerId == command.offerId) {
                transfer_.acceptToDownloads(platform_.downloadsDirectory());
                if (mainLink_ && !mainLink_->failed) pumpWrites(*mainLink_);
            }
            break;
        case EngineCommand::Kind::acceptFile:
            if (supportsTransfer() && transfer_.snapshot().offerId == command.offerId) {
                transfer_.accept(command.path);
                if (mainLink_ && !mainLink_->failed) pumpWrites(*mainLink_);
            }
            break;
        case EngineCommand::Kind::declineFile:
            if (resolveMeshOffer(command.offerId, false)) break;
            if (supportsTransfer() && (command.offerId == Uuid{} || command.offerId == transfer_.snapshot().offerId)) {
                transfer_.decline();
                if (mainLink_ && !mainLink_->failed) pumpWrites(*mainLink_);
            }
            break;
        case EngineCommand::Kind::copyHistoryItem: {
            std::uint32_t copiedSerial = 0;
            std::optional<std::map<std::string, Bytes>> formats;
            {
                std::lock_guard lock(historyMutex_);
                formats = history_.loadFormats(command.itemId);
            }
            if (formats && !formats->empty()) {
                if (platform_.writeClipboard(*formats)) {
                    currentHistorySerial_ = platform_.clipboardSerial();
                    currentHistoryId_ = command.itemId;
                    const auto formatsFp = fingerprintClipboard(*formats);
                    ClipboardFingerprint readBackFp;
                    if (auto rb = platform_.readClipboard(); rb.hasSnapshot()) {
                        readBackFp = fingerprintClipboard(rb.snapshot.formats);
                    }
                    echoGuard_.recordHistoryCopy(formatsFp, readBackFp, nowMs());
                    clipboardAppliedSerial_ = platform_.clipboardSerial();
                    clipboardSerialSeen_ = clipboardAppliedSerial_;
                    resetClipboardRetry();
                    clipboardSuppressedUntil_ = nowMs() + 800;
                    copiedSerial = static_cast<std::uint32_t>(clipboardAppliedSerial_);
                    if (copiedSerial != 0 && command.clipboardCopyResult) command.clipboardCopyResult(copiedSerial);
                    appendLog("已从历史记录复制到剪贴板", "INFO", "history");
                    if (config_.clipboardEnabled && anyClipboardPeerReady()) {
                        sendLocalClipboard(*formats, formatsFp, true);
                    }
                    std::lock_guard lock(historyMutex_);
                    history_.markListedItemUsed(command.itemId, epochMs());
                } else {
                    appendLog("写入剪贴板失败", "ERROR", "clipboard");
                }
            }
            if (!formats || formats->empty()) appendLog("复制历史记录失败 reason=missing-formats", "WARN", "clipboard");
            if (copiedSerial == 0 && command.clipboardCopyResult) command.clipboardCopyResult(0);
            break;
        }
        case EngineCommand::Kind::markHistoryItemUsed: {
            std::lock_guard lock(historyMutex_);
            history_.markListedItemUsed(command.itemId, epochMs());
            break;
        }
        case EngineCommand::Kind::toggleFavorite: {
            bool changed = false;
            {
                std::lock_guard lock(historyMutex_);
                changed = history_.toggleFavorite(command.itemId, epochMs());
            }
            appendLog(changed ? "切换收藏已完成" : "切换收藏未生效", "INFO", "history");
            if (changed) triggerCollectionSyncNow();
            break;
        }
        case EngineCommand::Kind::deleteHistoryItem: {
            bool changed = false;
            try {
                std::lock_guard lock(historyMutex_);
                changed = history_.deleteItem(command.itemId, epochMs());
            } catch (const std::exception&) {
                appendLog("未能删除剪贴板记录，请检查数据目录后重试", "ERROR", "clipboard");
            }
            appendLog(changed ? "删除记录已完成" : "删除记录未生效", "INFO", "history");
            if (changed) triggerCollectionSyncNow();
            break;
        }
        case EngineCommand::Kind::deleteHistoryItems: {
            std::size_t removed = 0;
            try {
                std::lock_guard lock(historyMutex_);
                removed = history_.deleteItems(command.itemIds, command.enabled, epochMs());
            } catch (const std::exception&) {
                appendLog("未能删除剪贴板记录，请检查数据目录后重试", "ERROR", "clipboard");
            }
            appendLog("批量删除 requested=" + std::to_string(command.itemIds.size()) +
                      " removed=" + std::to_string(removed), "INFO", "history");
            if (removed > 0) triggerCollectionSyncNow();
            break;
        }
        case EngineCommand::Kind::applyHistoryRetention: {
            const auto now = epochMs();
            const auto span = command.days * 86'400'000ULL;
            const auto currentId = currentHistoryItemId(platform_.clipboardSerial());
            try {
                std::lock_guard lock(historyMutex_);
                history_.applyRetention(span && now > span ? now - span : 0,
                                        command.historyCapacityBytes, currentId);
            } catch (const std::exception&) {
                appendLog("未能按保留策略清理剪贴板历史，请检查数据目录", "ERROR", "clipboard");
            }
            break;
        }
        case EngineCommand::Kind::cleanupHistory: {
            const auto now = epochMs();
            const auto span = static_cast<std::uint64_t>(command.days) * 86'400'000ULL;
            const auto since = command.historyCleanupResult
                ? command.historyCutoffMs : (span != 0 && now > span ? now - span : 0);
            const auto serial = platform_.clipboardSerial();
            const auto currentId = currentHistoryItemId(serial);
            int result = -1;
            std::uint64_t revision = 0;
            try {
                std::lock_guard lock(historyMutex_);
                revision = history_.revision();
                if (!command.enabled) {
                    result = static_cast<int>(history_.countRecent(since, currentId));
                } else if (command.historyCleanupResult &&
                           (revision != command.historyRevision || serial != command.clipboardSerial)) {
                    result = -2;
                } else if (since != 0) {
                    result = static_cast<int>(history_.clearRecent(since, now, currentId));
                } else if (command.days == 0) {
                    result = static_cast<int>(history_.clearNonProtected(currentId));
                } else {
                    result = 0;
                }
            } catch (const std::exception&) {
                appendLog("未能清理剪贴板历史，请检查数据目录后重试", "ERROR", "clipboard");
            }
            if (command.historyCleanupResult) command.historyCleanupResult(result, revision, serial);
            if (command.enabled && result >= 0) {
                appendLog("已清理 " + std::to_string(result) + " 条历史记录", "INFO", "history");
            }
            break;
        }
        case EngineCommand::Kind::createList: {
            std::string createdId;
            {
                std::lock_guard lock(historyMutex_);
                createdId = history_.createList(command.auxText, epochMs());
            }
            appendLog(!createdId.empty() ? "创建列表已完成" : "创建列表未生效", "INFO", "history");
            if (!createdId.empty()) triggerCollectionSyncNow();
            break;
        }
        case EngineCommand::Kind::createListWithItem: {
            std::string createdId;
            {
                std::lock_guard lock(historyMutex_);
                createdId = history_.createListWithItem(command.auxText, command.itemId, epochMs());
            }
            appendLog(!createdId.empty() ? "从记录创建列表已完成" : "从记录创建列表未生效", "INFO", "history");
            if (!createdId.empty()) triggerCollectionSyncNow();
            break;
        }
        case EngineCommand::Kind::renameList: {
            bool changed = false;
            {
                std::lock_guard lock(historyMutex_);
                changed = history_.renameList(command.itemId, command.auxText, epochMs());
            }
            appendLog(changed ? "重命名列表已完成" : "重命名列表未生效", "INFO", "history");
            if (changed) triggerCollectionSyncNow();
            break;
        }
        case EngineCommand::Kind::deleteList: {
            bool changed = false;
            {
                std::lock_guard lock(historyMutex_);
                changed = history_.deleteList(command.itemId, epochMs());
            }
            appendLog(changed ? "删除列表已完成" : "删除列表未生效", "INFO", "history");
            if (changed) triggerCollectionSyncNow();
            break;
        }
        case EngineCommand::Kind::toggleItemInList: {
            bool changed = false;
            {
                std::lock_guard lock(historyMutex_);
                changed = history_.toggleItemInList(command.itemId, command.auxText, epochMs());
            }
            appendLog(changed ? "切换列表成员已完成" : "切换列表成员未生效", "INFO", "history");
            if (changed) triggerCollectionSyncNow();
            break;
        }
        case EngineCommand::Kind::refreshDiscovery:
            discovery_.triggerScan(nowMs());
            localAddresses_ = discovery_.localInterfaces();
            lastInterfacePoll_ = nowMs();
            break;
        case EngineCommand::Kind::pairDiscovered:
            pairDiscovered(command.auxText);
            break;
        case EngineCommand::Kind::setNewPairingPaused: {
            if (config_.newPairingPaused == command.enabled) break;
            config_.newPairingPaused = command.enabled;
            saveConfig();
            if (command.enabled) {
                discovery_.cancelWakeup();
                if (!pairCommitted_ && (pairingAsAcceptor_ || initialLink_ || pinnedLink_ ||
                                         phase_ == EnginePhase::pairing)) {
                    stopPairingWindow("new-pairing-paused");
                }
            } else {
                // Replay at most one roster per still-authenticated connection.
                for (const auto& rec : trustStore_.trustedPeersSorted()) {
                    auto* link = findActiveLinkForPeer(rec.deviceId);
                    if (!link || link->deferredNetworkMembership.empty()) continue;
                    Bytes roster;
                    roster.swap(link->deferredNetworkMembership);
                    handleNetworkMembershipMessage(rec.deviceId, rec.name(), roster);
                }
            }
            syncDiscoveryAdvertisements();
            updateSnapshot();
            break;
        }
        case EngineCommand::Kind::startPairingWindow:
            beginAcceptingPairing(120000);
            break;
        case EngineCommand::Kind::stopPairingWindow:
            stopPairingWindow("local-window-closed");
            break;
        case EngineCommand::Kind::approvePairing:
            approvePairing(command.auxText);
            break;
        case EngineCommand::Kind::rejectPairing:
            rejectPairing(command.auxText);
            break;
        case EngineCommand::Kind::waitForConnection:
            manuallyDisconnected_.erase(config_.peer);
            beginWaitForMain();
            break;
        case EngineCommand::Kind::selectPeer: {
            if (auto target = parsePeerKey(command.itemId)) {
                if (*target != config_.peer && transferBusy()) break;
                switchPrimaryPeer(*target);
            }
            break;
        }
        case EngineCommand::Kind::connectPeer: {
            auto target = parsePeerKey(command.itemId);
            if (!target && config_.trusted) target = config_.peer;
            if (!target || !trustStore_.findTrusted(*target)) break;
            if (!config_.trusted || *target != config_.peer) {
                if (transferBusy() || !switchPrimaryPeer(*target)) break;
            }
            manuallyDisconnected_.erase(*target);
            if (!command.host.empty()) config_.host = command.host;
            if (command.port > 0) config_.mainPort = command.port;
            saveConfig();
            const DiscoveredDevice* discoveredMain = nullptr;
            if (identity_) {
                for (const auto& d : discoveredDevices_) {
                    if (d.purpose == DiscoveryPurpose::main && d.deviceId == config_.peer &&
                        d.intendedPeer.has_value() && *d.intendedPeer == identity_->deviceId &&
                        !d.host.empty() && d.tcpPort > 0) {
                        discoveredMain = &d;
                        break;
                    }
                }
            }
            if (!command.host.empty() && command.port > 0) {
                beginMain(command.host, command.port, "manual-endpoint");
            } else if (discoveredMain) {
                beginMain(discoveredMain->host, discoveredMain->tcpPort, "manual-discovery");
            } else if (!config_.host.empty() && config_.mainPort > 0) {
                discovery_.triggerScan(nowMs());
                beginMain(config_.host, config_.mainPort, "manual-cache");
            } else {
                discovery_.triggerScan(nowMs());
                beginWaitForMain();
            }
            break;
        }
        case EngineCommand::Kind::disconnectPeer: {
            auto target = parsePeerKey(command.itemId);
            manuallyDisconnected_.insert(target.value_or(config_.peer));
            if (!target || (config_.trusted && *target == config_.peer)) {
                disconnect(true);
                setPhase(EnginePhase::idle, "已断开");
            } else if (auto it = meshSessions_.find(*target); it != meshSessions_.end()) {
                it->second.listener.close();
                closeMeshLink(it->second, "user-disconnect");
                syncDiscoveryAdvertisements();
            }
            break;
        }
        case EngineCommand::Kind::setPlaybackVolume: {
            if (const auto peer = parsePeerKey(command.itemId); peer && trustStore_.findTrusted(*peer)) {
                if (auto* link = findActiveLinkForPeer(*peer); link && link->systemAudioMode == audioPlay) {
                    link->playbackVolume = std::clamp(command.playbackVolume, 0, 100);
                    snapshotDirty_ = true;
                }
            }
            break;
        }
        case EngineCommand::Kind::setSystemAudio: {
            const auto peer = parsePeerKey(command.itemId);
            if (!peer || !trustStore_.findTrusted(*peer)) break;
            if (auto* link = findActiveLinkForPeer(*peer)) setSystemAudio(*link, command.systemAudioMode);
            break;
        }
        case EngineCommand::Kind::setShareTrend: {
            if (const auto peer = parsePeerKey(command.itemId); peer && trustStore_.findTrusted(*peer)) {
                if (auto* link = findActiveLinkForPeer(*peer); link && link->trendAvailable) {
                    link->shareTrend = command.enabled && !sessionLocked_;
                    snapshotDirty_ = true;
                }
            }
            break;
        }
        case EngineCommand::Kind::setScreenLink: {
            const auto peer = parsePeerKey(command.itemId);
            if (!peer || !trustStore_.findTrusted(*peer)) break;
            if (command.enabled) screenLinkPeers_.insert(*peer);
            else {
                screenLinkPeers_.erase(*peer);
                if (auto* link = findActiveLinkForPeer(*peer)) {
                    link->screenRequest.reset();
                    link->unlockReceipt.reset();
                    link->waitingForUnlock = false;
                    link->screenLinkStatus.clear();
                }
            }
            snapshotDirty_ = true;
            break;
        }
        case EngineCommand::Kind::requestScreenAction: {
            const auto peer = parsePeerKey(command.itemId);
            if (peer && !sessionLocked_) sendScreenAction(*peer, command.enabled);
            break;
        }
        case EngineCommand::Kind::screenSessionChanged: {
            if (sessionLocked_ == command.enabled) break;
            sessionLocked_ = command.enabled;
            if (sessionLocked_) {
                {
                    std::lock_guard lock(revealMutex_);
                    downloadReveals_.clear();
                }
                endFileDrag(1);
                stopControlMac(true, "session-locked");
                if (lease_) revokeLease(3);
                pointerLocked_ = false;
                pointerPassUntil_ = 0;
                lastEdgeKey_.clear();
                for (const auto& rec : trustStore_.trustedPeersSorted()) {
                    if (auto* link = findActiveLinkForPeer(rec.deviceId)) link->shareTrend = false;
                }
                snapshotDirty_ = true;
            }
            syncEdgeMonitor();
            if (sessionLocked_) tickSystemAudio(nowMs());
            else {
                for (const auto& peer : screenLinkPeers_) {
                    auto* link = findActiveLinkForPeer(peer);
                    if (!link || !link->unlockReceipt) continue;
                    const auto request = *link->unlockReceipt;
                    link->unlockReceipt.reset();
                    if (nowMs() >= link->unlockReceiptDeadline || !trustStore_.findTrusted(peer)) continue;
                    try { sendControlOnLink(*link, screenActionFrame(link->inputBinding, ScreenAction::unlocked, request)); }
                    catch (const std::exception&) { appendLog("解锁确认未送达", "WARN", "network"); }
                }
            }
            if (sessionLocked_ ? nowMs() >= suppressScreenLockUntil_ : !suppressNextWake_) {
                for (const auto& peer : screenLinkPeers_) sendScreenAction(peer, sessionLocked_);
            }
            suppressScreenLockUntil_ = 0;
            suppressNextWake_ = false;
            break;
        }
        case EngineCommand::Kind::forgetPeer: {
            auto target = parsePeerKey(command.itemId);
            if (!target && config_.trusted) target = config_.peer;
            if (target) forgetSinglePeer(*target);
            break;
        }
        case EngineCommand::Kind::forgetAllPeers:
            forgetAllTrustedPeers();
            break;
        case EngineCommand::Kind::waitForPeerConnection: {
            auto target = parsePeerKey(command.itemId);
            manuallyDisconnected_.erase(target.value_or(config_.peer));
            if (!target || (config_.trusted && *target == config_.peer)) {
                beginWaitForMain();
            } else if (trustStore_.findTrusted(*target)) {
                auto& s = meshSessions_[*target];
                s.peerId = *target;
                beginMeshListen(s);
            }
            break;
        }
        case EngineCommand::Kind::quit:
            stop_ = true;
            break;
    }
    updateSnapshot();
}

void Engine::beginPairing(const std::string& host, std::uint16_t port) {
    if (config_.newPairingPaused) return;
    appendLog("发起配对", "INFO", "pairing");
    if (!identity_ || host.empty() || port == 0) {
        setPhase(EnginePhase::error, "配对地址或端口无效");
        return;
    }
    discovery_.cancelWakeup();
    pairingListener_.close();
    pinnedListener_.close();
    closeLink(pinnedLink_, "start-pairing");
    closeLink(initialLink_, "start-pairing");
    pairingAsAcceptor_ = false;
    pendingPairRequest_.reset();
    pairLocalApproved_ = false;
    pairInitialHelloSent_ = false;
    pairPinnedCompleteSent_ = false;
    pairPendingMainPort_ = 0;
    pairPendingPeerHost_.clear();
    pairTargetHost_ = host;
    if (!mainActive_) {
        setPhase(EnginePhase::pairing, "正在连接对端配对端口 " + host + ":" + std::to_string(port) + "…");
    }
    pairingPeer_ = DeviceId{};
    pairingInitiatorNonce_ = randomBytes(32);
    pairingAcceptorNonce_.clear();
    pairingContext_.clear();
    pairingPeerName_.clear();
    pairHelloReceived_ = false;
    pairConfirmReceived_ = false;
    pairPinnedEndpointReceived_ = false;
    pairCompleteSent_ = false;
    pairCompleteReceived_ = false;
    pairCommitted_ = false;
    pairPinnedPort_ = 0;
    pairDeadline_ = nowMs() + 120000;
    initialLink_ = makeLink(host, port, std::string(pairingAlpn), std::nullopt, "pair");
    if (!initialLink_) {
        if (!mainActive_) {
            setPhase(EnginePhase::error, "无法连接到对端配对端口；请确认对方已打开 DeskFuse");
        } else {
            appendLog("无法连接到对端配对端口；请确认对方已打开 DeskFuse");
        }
        return;
    }
    phaseStarted_ = nowMs();
    PairingMessage hello;
    hello.kind = PairingKind::hello;
    hello.device = identity_->deviceId;
    hello.initiator = true;
    hello.nonce = pairingInitiatorNonce_;
    sendPairing(*initialLink_, hello);
    PairingMessage name;
    name.kind = PairingKind::deviceName;
    name.name = localDeviceName_;
    sendPairing(*initialLink_, name);
    appendLog("已连接对端配对端口，等待对方在屏幕上允许");
}

void Engine::beginAcceptingPairing(std::uint64_t durationMs) {
    if (!identity_ || config_.newPairingPaused) return;
    discovery_.cancelWakeup();
    closeLink(pinnedLink_, "restart pairing window");
    closeLink(initialLink_, "restart pairing window");
    pairingListener_.close();
    pinnedListener_.close();
    pairingAsAcceptor_ = true;
    pendingPairRequest_.reset();
    pairLocalApproved_ = false;
    pairInitialHelloSent_ = false;
    pairPinnedCompleteSent_ = false;
    pairPendingMainPort_ = 0;
    pairPendingPeerHost_.clear();
    pairingPeer_ = DeviceId{};
    pairingInitiatorNonce_.clear();
    pairingAcceptorNonce_ = randomBytes(32);
    pairingContext_.clear();
    pairingPeerName_.clear();
    pairHelloReceived_ = false;
    pairConfirmReceived_ = false;
    pairPinnedEndpointReceived_ = false;
    pairCompleteSent_ = false;
    pairCompleteReceived_ = false;
    pairCommitted_ = false;
    pairPinnedPort_ = 0;

    std::string err;
    if (!pairingListener_.listen(0, &err)) {
        pairingAsAcceptor_ = false;
        syncDiscoveryAdvertisements();
        appendLog("无法开启配对监听端口", "ERROR", "pairing");
        setPhase(EnginePhase::error, "无法开启本机配对端口: " + err);
        return;
    }
    const auto now = nowMs();
    phaseStarted_ = now;
    pairDeadline_ = now + (durationMs == 0 ? 120000 : durationMs);
    localAddresses_ = discovery_.localInterfaces();
    lastInterfacePoll_ = now;
    syncDiscoveryAdvertisements();
    if (!mainActive_) {
        setPhase(EnginePhase::pairing, "正在等待附近设备发起配对…");
    }
    appendLog("配对窗口已开启 (TCP " + std::to_string(pairingListener_.port()) + ")");
}

void Engine::stopPairingWindow(const std::string& reason) {
    discovery_.cancelWakeup();
    if (pairingAsAcceptor_ && !pairCommitted_ && !pairingContext_.empty()) {
        PairingMessage cancel;
        cancel.kind = PairingKind::cancel;
        cancel.context = pairingContext_;
        if (initialLink_ && initialLink_->controlId != 0 && !initialLink_->failed) {
            try { sendPairing(*initialLink_, cancel); } catch (...) {}
        }
        if (pinnedLink_ && pinnedLink_->controlId != 0 && !pinnedLink_->failed) {
            try { sendPairing(*pinnedLink_, cancel); } catch (...) {}
        }
    }
    pairingListener_.close();
    pinnedListener_.close();
    closeLink(pinnedLink_, reason);
    closeLink(initialLink_, reason);
    pairingAsAcceptor_ = false;
    pendingPairRequest_.reset();
    pairLocalApproved_ = false;
    pairInitialHelloSent_ = false;
    pairPinnedCompleteSent_ = false;
    pairPendingMainPort_ = 0;
    pairDeadline_ = 0;
    syncDiscoveryAdvertisements();
    if (!mainActive_ && !mainLink_ && phase_ == EnginePhase::pairing) {
        if (config_.trusted) {
            setPhase(EnginePhase::idle,
                     "已配对 " + (config_.peerName.empty() ? "Mac" : config_.peerName));
        } else {
            setPhase(EnginePhase::idle, "未配对，点击「添加电脑」自动发现局域网内的 Mac");
        }
    }
    updateSnapshot();
}

void Engine::approvePairing(const std::string& contextHex) {
    if (!pairingAsAcceptor_ || !pendingPairRequest_ || !initialLink_ ||
        !pairHelloReceived_ || !pairConfirmReceived_ || pairLocalApproved_) {
        return;
    }
    if (!contextHex.empty() && pendingPairRequest_->contextHex != contextHex) return;
    pairLocalApproved_ = true;
    pendingPairRequest_.reset();

    try {
        PairingMessage confirm;
        confirm.kind = PairingKind::confirm;
        confirm.context = pairingContext_;
        sendPairing(*initialLink_, confirm);

        std::string err;
        if (!pinnedListener_.listen(0, &err)) {
            failPairing("无法开启配对确认端口: " + err);
            return;
        }
        PairingMessage pinnedEp;
        pinnedEp.kind = PairingKind::pinnedEndpoint;
        pinnedEp.context = pairingContext_;
        pinnedEp.port = pinnedListener_.port();
        sendPairing(*initialLink_, pinnedEp);
        pairPinnedDeadline_ = nowMs() + 15000;
        setPhase(EnginePhase::pairing, "已允许配对，正在确认双向信任…");
        appendLog("已允许配对请求", "INFO", "pairing");
    } catch (const std::exception& e) {
        failPairing(std::string("发送配对允许失败: ") + e.what());
    }
}

void Engine::rejectPairing(const std::string& contextHex) {
    if (!pendingPairRequest_) return;
    if (!contextHex.empty() && pendingPairRequest_->contextHex != contextHex) return;
    if (pairingPeer_ != DeviceId{}) {
        rejectedPairWakeCooldown_[pairingPeer_] = nowMs() + 60000;
    }
    appendLog("已拒绝配对请求", "INFO", "pairing");
    stopPairingWindow("local-rejected");
    if (!mainActive_ && !mainLink_) {
        setPhase(EnginePhase::idle, "已拒绝配对请求");
    }
}

void Engine::pairDiscovered(const std::string& fingerprint) {
    if (!identity_ || config_.newPairingPaused || fingerprint.empty()) return;
    const DiscoveredDevice* target = nullptr;
    for (const auto& d : discoveredDevices_) {
        if (d.fingerprint == fingerprint &&
            (d.purpose == DiscoveryPurpose::pairing || d.purpose == DiscoveryPurpose::presence)) {
            target = &d;
            break;
        }
    }
    if (!target) {
        setPhase(EnginePhase::error, "附近未找到该设备，请刷新后再试");
        return;
    }
    const auto chosen = *target;
    stopPairingWindow("switch-to-initiator");
    if (chosen.purpose == DiscoveryPurpose::pairing && chosen.tcpPort > 0) {
        beginPairing(chosen.host, chosen.tcpPort);
        return;
    }
    pairingAsAcceptor_ = false;
    pendingPairRequest_.reset();
    pairLocalApproved_ = false;
    pairCommitted_ = false;
    pairTargetHost_ = chosen.host;
    phaseStarted_ = nowMs();
    pairDeadline_ = phaseStarted_ + 120000;
    if (!mainActive_) {
        setPhase(EnginePhase::pairing, "正在请求 " + chosen.name + " 开启配对…");
    }
    appendLog("发送局域网配对唤醒", "INFO", "pairing");
    discovery_.startWakeup(chosen.deviceId, chosen.host, chosen.beaconPort, phaseStarted_);
}

void Engine::beginWaitForMain() {
    if (!identity_ || !config_.trusted) {
        setPhase(EnginePhase::error, "尚未配对，无法等待连接");
        return;
    }
    if (mainActive_) return;
    if (mainLink_) closeLink(mainLink_, "switch-to-wait");
    if (!mainListener_.isOpen()) {
        std::string err;
        if (!mainListener_.listen(0, &err)) {
            appendLog("无法开启主会话等待端口: " + err);
            setPhase(EnginePhase::error, "无法开启等待端口: " + err);
            return;
        }
    }
    localAddresses_ = discovery_.localInterfaces();
    lastInterfacePoll_ = nowMs();
    syncDiscoveryAdvertisements();
    setPhase(EnginePhase::idle,
             "正在等待 " + (config_.peerName.empty() ? "Mac" : config_.peerName) + " 连接…");
    appendLog("主会话等待端口已开启 (TCP " + std::to_string(mainListener_.port()) + ")", "INFO", "network");
}

void Engine::stopMainListener() {
    if (!mainListener_.isOpen()) return;
    mainListener_.close();
    syncDiscoveryAdvertisements();
}

void Engine::startAcceptorMainAfterPairing() {
    if (!identity_ || !config_.trusted || !pinnedLink_) return;
    if (!pairPendingPeerHost_.empty()) {
        config_.host = pairPendingPeerHost_;
        saveConfig();
    }
    if (!mainListener_.isOpen()) {
        std::string err;
        if (!mainListener_.listen(0, &err)) {
            appendLog("配对完成后无法开启主会话端口: " + err);
            setPhase(EnginePhase::error, "配对已保存，但无法开启主连接端口: " + err);
            return;
        }
    }
    syncDiscoveryAdvertisements();
    try {
        PairingMessage mainEp;
        mainEp.kind = PairingKind::mainEndpoint;
        mainEp.context = pairingContext_;
        mainEp.port = mainListener_.port();
        sendPairing(*pinnedLink_, mainEp);
        appendLog("已通知对端主会话端口 (TCP " + std::to_string(mainListener_.port()) + ")");
        setPhase(EnginePhase::connecting, "配对已保存，正在等待对端建立主会话…");
    } catch (const std::exception& e) {
        appendLog(std::string("发送主会话端口失败: ") + e.what(), "ERROR", "network");
    }
}

void Engine::syncDiscoveryAdvertisements() {
    if (!discovery_.isRunning()) return;
    std::vector<LanAdvertisement> ads;
    if (!config_.newPairingPaused && pairingAsAcceptor_ && pairingListener_.isOpen() && !initialLink_) {
        ads.push_back(LanAdvertisement{DiscoveryPurpose::pairing, pairingListener_.port(),
                                       std::nullopt, localDeviceName_});
    } else if (!config_.newPairingPaused) {
        ads.push_back(LanAdvertisement{DiscoveryPurpose::presence, 0,
                                       std::nullopt, localDeviceName_});
    }
    if (mainListener_.isOpen() && config_.trusted && config_.peer != DeviceId{}) {
        ads.push_back(LanAdvertisement{DiscoveryPurpose::main, mainListener_.port(),
                                       config_.peer, localDeviceName_});
    }
    for (const auto& [peerId, session] : meshSessions_) {
        if (session.listener.isOpen() && !session.active &&
            trustStore_.findTrusted(peerId) != nullptr) {
            ads.push_back(LanAdvertisement{DiscoveryPurpose::main, session.listener.port(),
                                           peerId, localDeviceName_});
        }
    }
    discovery_.updateAdvertisements(std::move(ads));
}

void Engine::pollListeners(std::uint64_t now) {
    if (!identity_) return;
    if (!config_.newPairingPaused && pairingListener_.isOpen() && !initialLink_) {
        std::string err;
        auto tls = pairingListener_.pollAccept(*identity_, std::string(pairingAlpn),
                                               std::nullopt, &err, 3000);
        if (tls) {
            if (tls->peerPin() == identity_->deviceId) {
                appendLog("忽略本机回环配对连接");
                tls->close();
            } else {
                pairingListener_.close();
                syncDiscoveryAdvertisements();
                pairPendingPeerHost_ = tls->remoteHost();
                initialLink_ = acceptLink(std::move(tls), "pair");
                phaseStarted_ = now;
                appendLog("已接受配对连接", "INFO", "pairing");
            }
        } else if (!err.empty()) {
            appendLog("配对入站 TLS 握手失败", "ERROR", "pairing");
        }
    }
    if (pinnedListener_.isOpen() && !pinnedLink_ && pairingAsAcceptor_ && pairLocalApproved_) {
        std::string err;
        auto tls = pinnedListener_.pollAccept(*identity_, std::string(pairingAlpn),
                                              pairingPeer_, &err, 3000);
        if (tls) {
            pinnedListener_.close();
            pinnedLink_ = acceptLink(std::move(tls), "pinned");
            phaseStarted_ = now;
            appendLog("已接受配对双向证书确认连接");
        } else if (!err.empty()) {
            appendLog("配对确认入站 TLS 失败", "ERROR", "pairing");
        }
    }
    if (mainListener_.isOpen() && !mainLink_ && config_.trusted) {
        std::string err;
        auto tls = mainListener_.pollAccept(*identity_, std::string(mainAlpn),
                                            config_.peer, &err, 3000);
        if (tls) {
            mainListener_.close();
            syncDiscoveryAdvertisements();
            mainLink_ = acceptLink(std::move(tls), "main");
            mainLink_->peerId = config_.peer;
            if (!mainLink_->host.empty()) {
                config_.host = mainLink_->host;
                saveConfig();
            }
            mainHelloReceived_ = false;
            mainReadyReceived_ = false;
            mainReadySent_ = false;
            mainActive_ = false;
            mainCapabilities_ = 0;
            pendingHeartbeat_ = 0;
            phaseStarted_ = now;
            setPhase(EnginePhase::connecting, "已收到主会话连接，正在协商会话…");
            appendLog("已接受主连接 direction=inbound", "INFO", "network");
        } else if (!err.empty()) {
            appendLog("主会话入站 TLS 失败: " + err, "ERROR", "network");
        }
    }
}

void Engine::failPairing(const std::string& statusMessage) {
    appendLog(std::string("配对失败 direction=") + (pairingAsAcceptor_ ? "inbound" : "outbound") +
              " approved=" + std::to_string(pairLocalApproved_) +
              " confirming=" + std::to_string(pinnedLink_ != nullptr), "WARN", "pairing");
    discovery_.cancelWakeup();
    pairingListener_.close();
    pinnedListener_.close();
    closeLink(pinnedLink_, "pairing failed");
    closeLink(initialLink_, "pairing failed");
    pairingAsAcceptor_ = false;
    pendingPairRequest_.reset();
    pairLocalApproved_ = false;
    pairInitialHelloSent_ = false;
    pairPinnedCompleteSent_ = false;
    pairPendingMainPort_ = 0;
    pairDeadline_ = 0;
    syncDiscoveryAdvertisements();
    setPhase(EnginePhase::error, statusMessage);
}

void Engine::beginMain(const std::string& host, std::uint16_t port, const char* trigger) {
    appendLog(std::string("主连接发起 trigger=") + trigger, "INFO", "network");
    if (!identity_ || !config_.trusted || host.empty() || port == 0) {
        setPhase(EnginePhase::error, "主连接参数无效");
        return;
    }
    stopMainListener();
    if (mainLink_) closeLink(mainLink_, "replace");
    setPhase(EnginePhase::connecting, "正在连接主会话 " + host + ":" + std::to_string(port) + "…");
    mainLink_ = makeLink(host, port, std::string(mainAlpn), config_.peer, "main");
    if (!mainLink_) {
        setPhase(EnginePhase::error, "无法建立主连接，请确认对方已打开 DeskFuse");
        return;
    }
    mainLink_->peerId = config_.peer;
    mainHelloReceived_ = false;
    mainReadyReceived_ = false;
    mainReadySent_ = false;
    mainActive_ = false;
    mainCapabilities_ = 0;
    pendingHeartbeat_ = 0;
    phaseStarted_ = nowMs();
    mainBinding_.session = randomUuid();
    mainBinding_.generation = 1;
    ControlHello hello;
    hello.device = identity_->deviceId;
    hello.initiator = true;
    hello.binding = mainBinding_;
    hello.version = 2;
    hello.capabilities = localCapabilities;
    hello.required = capHeartbeat;
    hello.receiveMaximum = 2 * 1024 * 1024;
    appendPlatformExtensions(hello, platform_);
    sendControl(encodeControlHello(hello));
    config_.host = host;
    config_.mainPort = port;
    saveConfig();
    appendLog("主连接已建立，正在协商会话", "INFO", "network");
}

void Engine::disconnect(bool keepTrust) {
    if (mainLink_ || mainListener_.isOpen()) {
        logMainDisconnect(keepTrust ? "user" : (stop_ ? "shutdown" : "unpair"));
    }
    discovery_.cancelWakeup();
    pairingListener_.close();
    pinnedListener_.close();
    mainListener_.close();
    pairingAsAcceptor_ = false;
    pendingPairRequest_.reset();
    pairLocalApproved_ = false;
    pairInitialHelloSent_ = false;
    pairPinnedCompleteSent_ = false;
    pairPendingMainPort_ = 0;
    pairDeadline_ = 0;
    stopControlMac(false, "disconnect");
    if (edgeMonitorRunning_) {
        platform_.stopEdgeMonitor();
        edgeMonitorRunning_ = false;
    }
    if (lease_) {
        platform_.releaseInput();
        appendLog("远程键鼠已释放 role=target reason=disconnect held=" + std::to_string(held_.size()),
                  "INFO", "input");
        lease_.reset();
        held_.clear();
        dragButton_ = false;
        motionGate_ = false;
    }
    roleMachine_.setPeerDisconnected();
    closeLink(mainLink_, "disconnect");
    closeLink(pinnedLink_, "disconnect");
    closeLink(initialLink_, "disconnect");
    mainActive_ = false;
    pingRttMs_ = -1;
    primaryLastSentMembership_.clear();
    peerTargets_.clear();
    mainHelloReceived_ = false;
    mainReadyReceived_ = false;
    mainReadySent_ = false;
    outgoingClip_.reset();
    incomingClip_.reset();
    primaryCollectionSync_.reset();
    pairConfirmReceived_ = false;
    pairPinnedEndpointReceived_ = false;
    pairCompleteSent_ = false;
    pairCompleteReceived_ = false;
    pairCommitted_ = false;
    futureMotion_.clear();
    syncDiscoveryAdvertisements();
    rebuildScreenLayout();
}

void Engine::loadConfig() {
    trustStore_.clear();
    auto path = toPath(directory_ + "/peer.json");
    std::error_code ec;
    if (!std::filesystem::exists(path, ec)) return;
    std::ifstream in(path, std::ios::binary);
    if (!in) return;
    std::string text((std::istreambuf_iterator<char>(in)), std::istreambuf_iterator<char>());
    auto root = Json::parse(text);
    if (!root || !root->isObject()) {
        appendLog("配对配置无法解析，已忽略");
        return;
    }

    auto parseDeviceId = [](const Json* node, DeviceId& out) -> bool {
        if (!node || !node->isArray() || node->asArray().size() != 32) return false;
        for (std::size_t i = 0; i < 32; ++i) {
            const auto& b = node->asArray()[i];
            if (!b.isNumber() || b.asInt() < 0 || b.asInt() > 255) return false;
            out[i] = static_cast<std::uint8_t>(b.asInt());
        }
        return true;
    };
    auto parseDisplays = [](const Json* node) -> std::vector<DisplayDescriptor> {
        std::vector<DisplayDescriptor> result;
        if (!node || !node->isArray()) return result;
        for (const auto& item : node->asArray()) {
            if (!item.isObject()) continue;
            auto id = item.find("id");
            auto name = item.find("name");
            auto x = item.find("x");
            auto y = item.find("y");
            auto w = item.find("width");
            auto h = item.find("height");
            if (!id || !id->isString() || !w || !w->isNumber() || !h || !h->isNumber()) continue;
            DisplayDescriptor d;
            d.id = id->asString();
            d.name = (name && name->isString() && !name->asString().empty()) ? name->asString() : d.id;
            d.x = (x && x->isNumber()) ? x->asDouble() : 0.0;
            d.y = (y && y->isNumber()) ? y->asDouble() : 0.0;
            d.width = w->asDouble();
            d.height = h->asDouble();
            if (d.width >= 1 && d.height >= 1) result.push_back(std::move(d));
        }
        return result;
    };

    if (auto paused = root->find("newPairingPaused"); paused && paused->isBool())
        config_.newPairingPaused = paused->asBool();
    if (auto enabled = root->find("fileShelfEnabled"); enabled && enabled->isBool())
        config_.fileShelfEnabled = enabled->asBool();
    auto pointerNumber = [&](const char* key, int fallback, int hi) {
        const auto* n = root->find(key);
        if (!n || !n->isInteger() || n->asInt() < 0 || n->asInt() > hi) return fallback;
        return static_cast<int>(n->asInt());
    };
    config_.pointer.resistance = pointerNumber("pointerResistance", 0, 2);
    config_.pointer.corners = pointerNumber("pointerCorners", 0, 20);
    config_.pointer.gain = std::max(25, pointerNumber("pointerGain", 100, 300));
    const auto rate = pointerNumber("pointerPollLimit", 0, 500);
    config_.pointer.pollLimit = rate == 125 || rate == 250 || rate == 500 ? rate : 0;
    if (auto flags = root->find("pointerFullScreenGuard"); flags && flags->isBool()) config_.pointer.fullScreenGuard = flags->asBool();
    if (auto flags = root->find("pointerShortcuts"); flags && flags->isBool()) config_.pointer.shortcuts = flags->asBool();
    if (auto flags = root->find("pointerSwapModifiers"); flags && flags->isBool()) config_.pointer.swapModifiers = flags->asBool();
    if (auto monitor = root->find("groupPauseEnabled"); monitor && monitor->isBool())
        config_.groupPauseEnabled = monitor->asBool();
    if (auto paused = root->find("inputEmergencyPaused"); paused && paused->isBool())
        config_.inputEmergencyPaused = paused->asBool();
    if (auto handoff = root->find("freeHandoff"); handoff && handoff->isBool())
        config_.freeHandoff = handoff->asBool();
    if (auto keyboard = root->find("shareLocalKeyboard"); keyboard && keyboard->isBool())
        config_.shareLocalKeyboard = keyboard->asBool();
    if (auto mouse = root->find("shareLocalMouse"); mouse && mouse->isBool())
        config_.shareLocalMouse = mouse->asBool();
    if (auto lc = root->find("localControllerEnabled"); lc && lc->isBool())
        config_.localControllerEnabled = lc->asBool();
    if (auto lcm = root->find("localClaimedAtMs"); lcm && lcm->isNumber() && lcm->asInt() >= 0)
        config_.localClaimedAtMs = static_cast<std::uint64_t>(lcm->asInt());
    // The "暂停跨屏" UI toggle was removed; always keep edge crossing enabled so legacy configs
    // saved with screenCrossingEnabled=false cannot strand the user.
    config_.screenCrossingEnabled = true;

    const auto nowSec = static_cast<std::int64_t>(epochMs() / 1000);
    if (auto peersArr = root->find("peers"); peersArr && peersArr->isArray()) {
        for (const auto& item : peersArr->asArray()) {
            if (!item.isObject()) continue;
            TrustedPeerRecord rec;
            if (!parseDeviceId(item.find("device"), rec.deviceId)) continue;
            auto ctx = item.find("context");
            if (!ctx || !ctx->isString()) continue;
            auto decoded = base64Decode(ctx->asString());
            if (!decoded || decoded->size() != 32) continue;
            rec.pairingContext = std::move(*decoded);
            if (auto n = item.find("name"); n && n->isString()) rec.displayName = n->asString();
            if (auto ts = item.find("trustedAtEpochSeconds"); ts && ts->isNumber())
                rec.trustedAtEpochSeconds = ts->asInt();
            else
                rec.trustedAtEpochSeconds = nowSec;
            DeviceId intro{};
            if (parseDeviceId(item.find("introducedBy"), intro)) rec.introducedBy = intro;
            if (auto rev = item.find("revoked"); rev && rev->isBool()) rec.revoked = rev->asBool();
            if (auto h = item.find("host"); h && h->isString()) rec.host = h->asString();
            if (auto p = item.find("mainPort"); p && p->isNumber() && p->asInt() > 0 && p->asInt() <= 65535)
                rec.mainPort = static_cast<std::uint16_t>(p->asInt());
            if (auto cb = item.find("clipboardEnabled"); cb && cb->isBool())
                rec.clipboardEnabled = cb->asBool();
            if (auto send = item.find("clipboardSend"); send && send->isBool())
                rec.clipboardSend = send->asBool();
            if (auto receive = item.find("clipboardReceive"); receive && receive->isBool())
                rec.clipboardReceive = receive->asBool();
            if (auto files = item.find("clipboardFilesEnabled"); files && files->isBool())
                rec.clipboardFilesEnabled = files->asBool();
            if (auto in = item.find("inputAllowed"); in && in->isBool())
                rec.inputAllowed = in->asBool();
            if (auto pi = item.find("peerIncludedInLayout"); pi && pi->isBool())
                rec.peerIncludedInLayout = pi->asBool();
            rec.layout = readPeerLayout(item);
            if (auto scenes = item.find("otherLayouts"); scenes && scenes->isArray()) {
                std::set<std::string> seen{rec.layout.scene};
                for (const auto& entry : scenes->asArray()) {
                    if (rec.otherLayouts.size() >= previousLayoutScenes) break;
                    auto layout = readPeerLayout(entry);
                    if (!layout.scene.empty() && seen.insert(layout.scene).second)
                        rec.otherLayouts.push_back(std::move(layout));
                }
            }
            rec.cachedPeerDisplays = parseDisplays(item.find("cachedPeerDisplays"));
            trustStore_.loadEntry(std::move(rec));
        }
        if (auto exclArr = root->find("excludedPeers"); exclArr && exclArr->isArray()) {
            for (const auto& item : exclArr->asArray()) {
                if (!item.isObject()) continue;
                ExcludedPeerRecord excl;
                if (!parseDeviceId(item.find("device"), excl.deviceId)) continue;
                if (auto ts = item.find("excludedAtEpochSeconds"); ts && ts->isNumber())
                    excl.excludedAtEpochSeconds = ts->asInt();
                trustStore_.loadExcluded(std::move(excl));
            }
        }
    } else {
        auto trusted = root->find("trusted");
        if (trusted && trusted->isBool() && trusted->asBool()) {
            TrustedPeerRecord rec;
            auto ctx = root->find("context");
            if (parseDeviceId(root->find("device"), rec.deviceId) && ctx && ctx->isString()) {
                auto decoded = base64Decode(ctx->asString());
                if (decoded && decoded->size() == 32) {
                    rec.pairingContext = std::move(*decoded);
                    rec.trustedAtEpochSeconds = nowSec;
                    if (auto n = root->find("name"); n && n->isString()) rec.displayName = n->asString();
                    if (auto h = root->find("host"); h && h->isString()) rec.host = h->asString();
                    if (auto p = root->find("mainPort"); p && p->isNumber() && p->asInt() > 0 && p->asInt() <= 65535)
                        rec.mainPort = static_cast<std::uint16_t>(p->asInt());
                    if (auto cb = root->find("clipboardEnabled"); cb && cb->isBool())
                        rec.clipboardEnabled = cb->asBool();
                    if (auto in = root->find("inputAllowed"); in && in->isBool())
                        rec.inputAllowed = in->asBool();
                    if (auto pi = root->find("peerIncludedInLayout"); pi && pi->isBool())
                        rec.peerIncludedInLayout = pi->asBool();
                    rec.layout = readPeerLayout(*root);
                    rec.cachedPeerDisplays = parseDisplays(root->find("cachedPeerDisplays"));
                    trustStore_.loadEntry(std::move(rec));
                }
            }
        }
    }

    std::optional<DeviceId> preferredPrimary;
    if (auto ap = root->find("activePeer"); ap && ap->isString()) {
        preferredPrimary = parsePeerKey(ap->asString());
    }
    if (preferredPrimary && trustStore_.findTrusted(*preferredPrimary)) {
        loadPrimaryFromTrustStore(*preferredPrimary);
    } else {
        auto all = trustStore_.trustedPeersSorted();
        if (!all.empty()) {
            loadPrimaryFromTrustStore(all.front().deviceId);
        } else {
            config_.trusted = false;
            config_.peer = DeviceId{};
            config_.pairingContext.clear();
        }
    }
}

void Engine::saveConfig() {
    try {
        syncPrimaryToTrustStore();
        std::error_code ec;
        std::filesystem::create_directories(toPath(directory_), ec);

        auto encodeDeviceId = [](const DeviceId& id) -> Json {
            Json::Array arr;
            arr.reserve(32);
            for (auto b : id) arr.emplace_back(static_cast<int>(b));
            return Json(std::move(arr));
        };
        auto encodeDisplays = [](const std::vector<DisplayDescriptor>& list) -> Json {
            Json::Array arr;
            for (const auto& d : list) {
                Json::Object obj;
                obj["id"] = Json(d.id);
                obj["name"] = Json(d.name);
                obj["x"] = Json(d.x);
                obj["y"] = Json(d.y);
                obj["width"] = Json(d.width);
                obj["height"] = Json(d.height);
                arr.emplace_back(std::move(obj));
            }
            return Json(std::move(arr));
        };

        Json::Object root;
        root["schema"] = Json(1);
        root["newPairingPaused"] = Json(config_.newPairingPaused);
        root["fileShelfEnabled"] = Json(config_.fileShelfEnabled);
        root["trusted"] = Json(config_.trusted);
        root["device"] = encodeDeviceId(config_.peer);
        root["context"] = Json(base64Encode(config_.pairingContext));
        root["name"] = Json(config_.peerName);
        root["host"] = Json(config_.host);
        root["mainPort"] = Json(static_cast<std::int64_t>(config_.mainPort));
        root["clipboardEnabled"] = Json(config_.clipboardEnabled);
        root["inputAllowed"] = Json(config_.inputAllowed);
        root["groupPauseEnabled"] = Json(config_.groupPauseEnabled);
        root["inputEmergencyPaused"] = Json(config_.inputEmergencyPaused);
        root["freeHandoff"] = Json(config_.freeHandoff);
        root["shareLocalKeyboard"] = Json(config_.shareLocalKeyboard);
        root["shareLocalMouse"] = Json(config_.shareLocalMouse);
        root["localControllerEnabled"] = Json(config_.localControllerEnabled);
        root["localClaimedAtMs"] = Json(static_cast<std::int64_t>(config_.localClaimedAtMs));
        root["pointerResistance"] = Json(config_.pointer.resistance);
        root["pointerCorners"] = Json(config_.pointer.corners);
        root["pointerGain"] = Json(config_.pointer.gain);
        root["pointerPollLimit"] = Json(config_.pointer.pollLimit);
        root["pointerFullScreenGuard"] = Json(config_.pointer.fullScreenGuard);
        root["pointerShortcuts"] = Json(config_.pointer.shortcuts);
        root["pointerSwapModifiers"] = Json(config_.pointer.swapModifiers);
        root["screenCrossingEnabled"] = Json(config_.screenCrossingEnabled);
        root["peerIncludedInLayout"] = Json(config_.peerIncludedInLayout);
        root["hasPeerLayoutOffset"] = Json(config_.hasPeerLayoutOffset);
        root["peerLayoutOffsetX"] = Json(config_.peerLayoutOffsetX);
        root["peerLayoutOffsetY"] = Json(config_.peerLayoutOffsetY);
        root["cachedPeerDisplays"] = encodeDisplays(config_.cachedPeerDisplays);
        if (config_.trusted && config_.peer != DeviceId{}) {
            root["activePeer"] = Json(deviceIdFingerprint(config_.peer));
        }

        Json::Array peersArr;
        // Leave headroom for pairing data in the 8 MiB configuration document.
        // The per-device revision and offset survive even if the cache is full.
        std::size_t layoutBudget = 4 * 1024 * 1024;
        for (const auto& [_, rec] : trustStore_.peers()) {
            Json::Object obj;
            obj["device"] = encodeDeviceId(rec.deviceId);
            obj["context"] = Json(base64Encode(rec.pairingContext));
            obj["name"] = Json(rec.displayName);
            obj["trustedAtEpochSeconds"] = Json(rec.trustedAtEpochSeconds);
            if (rec.introducedBy.has_value()) {
                obj["introducedBy"] = encodeDeviceId(*rec.introducedBy);
            }
            if (rec.revoked) obj["revoked"] = Json(true);
            obj["host"] = Json(rec.host);
            obj["mainPort"] = Json(static_cast<std::int64_t>(rec.mainPort));
            obj["clipboardEnabled"] = Json(rec.clipboardEnabled);
            obj["clipboardSend"] = Json(rec.clipboardSend);
            obj["clipboardReceive"] = Json(rec.clipboardReceive);
            obj["clipboardFilesEnabled"] = Json(rec.clipboardFilesEnabled);
            obj["inputAllowed"] = Json(rec.inputAllowed);
            obj["peerIncludedInLayout"] = Json(rec.peerIncludedInLayout);
            writePeerLayout(obj, rec.layout, layoutBudget);
            if (!rec.otherLayouts.empty()) {
                Json::Array scenes;
                for (const auto& layout : rec.otherLayouts) {
                    Json::Object entry;
                    writePeerLayout(entry, layout, layoutBudget);
                    scenes.emplace_back(std::move(entry));
                }
                obj["otherLayouts"] = Json(std::move(scenes));
            }
            obj["cachedPeerDisplays"] = encodeDisplays(rec.cachedPeerDisplays);
            peersArr.emplace_back(std::move(obj));
        }
        root["peers"] = Json(std::move(peersArr));

        Json::Array excludedArr;
        for (const auto& [_, excl] : trustStore_.excludedPeers()) {
            Json::Object obj;
            obj["device"] = encodeDeviceId(excl.deviceId);
            obj["excludedAtEpochSeconds"] = Json(excl.excludedAtEpochSeconds);
            excludedArr.emplace_back(std::move(obj));
        }
        root["excludedPeers"] = Json(std::move(excludedArr));

        auto text = Json(std::move(root)).dump();
        const auto path = toPath(directory_ + "/peer.json");
        const auto temporary = toPath(directory_ + "/peer.json.tmp");
        {
            std::ofstream out(temporary, std::ios::binary | std::ios::trunc);
            if (!out) return;
            out.write(text.data(), static_cast<std::streamsize>(text.size()));
            out.flush();
        }
        std::filesystem::rename(temporary, path, ec);
        if (ec) {
            std::filesystem::remove(path, ec);
            std::filesystem::rename(temporary, path, ec);
        }
    } catch (...) {
    }
}

bool Engine::loadTrustedConfig() {
    return config_.trusted && config_.peer != DeviceId{} && config_.pairingContext.size() == 32;
}

std::unique_ptr<Engine::Link> Engine::makeLink(const std::string& host, std::uint16_t port,
                                               const std::string& alpn,
                                               std::optional<DeviceId> expectedPin,
                                               const std::string& label) {
    auto link = std::make_unique<Link>(true);
    link->label = label;
    link->host = host;
    std::string error;
#ifdef _WIN32
    if (alpn == mainAlpn && expectedPin) {
        auto quic = std::make_unique<QuicClient>();
        switch (quic->connect(*identity_, *expectedPin, host, port)) {
            case QuicClient::Result::ready:
                link->quic = std::move(quic);
                link->controlId = link->mux.open(Channel::control);
                appendLog(label + " QUIC 已连接", "INFO", "network");
                return link;
            case QuicClient::Result::identityRejected:
                appendLog(label + " QUIC 身份校验失败，已拒绝连接", "ERROR", "network");
                return nullptr;
            case QuicClient::Result::unavailable:
                appendLog(label + " QUIC 不可用，尝试 TLS over TCP", "INFO", "network");
                break;
        }
    }
#endif
    if (!link->tls.connect(host, port, *identity_, alpn, expectedPin, &error, 6000)) {
        appendLog(label + " TLS 失败: " + error, "ERROR", "network");
        return nullptr;
    }
    link->controlId = link->mux.open(Channel::control);
    appendLog(label + " TLS 已连接", "INFO", "network");
    return link;
}

std::unique_ptr<Engine::Link> Engine::acceptLink(std::unique_ptr<TlsLink> tls,
                                                 const std::string& label) {
    auto link = std::make_unique<Link>(false);
    link->label = label;
    link->host = tls->remoteHost();
    link->tls = std::move(*tls);
    appendLog(label + " TLS 已接受", "INFO", "network");
    return link;
}

void Engine::closeLink(std::unique_ptr<Link>& link, const std::string& reason) {
    if (!link) return;
    if (link.get() == mainLink_.get()) closeMainFeatures();
    appendLog(link->label + " 关闭: " + reason, "INFO", "network");
    link->mux.close();
    link->tls.close();
    link.reset();
}

bool Engine::pollLink(Link& link) {
    if (link.failed) return false;
    bool anyProgress = false;
    bool progress = true;
    for (int batches = 0; progress && !link.failed && batches < 16; ++batches) {
        progress = false;
        if (link.remoteViewId != 0 && !link.remoteOutbox.empty()) {
            if (pumpLinkRemoteOutbox(link)) {
                progress = true;
                anyProgress = true;
            }
        }
        if (pumpWrites(link)) {
            progress = true;
            anyProgress = true;
        }
        if (link.failed) return anyProgress;
#ifdef _WIN32
        if (link.quic) {
            try {
                for (int reads = 0; reads < 16; ++reads) {
                    auto frame = link.quic->receive();
                    if (!frame) break;
                    progress = anyProgress = true;
                    if (!link.mux.contains(frame->streamId)) continue;
                    for (const auto& event : link.mux.receive(*frame, nowMs())) handleFrame(link, event);
                    if (link.failed) return anyProgress;
                }
            } catch (const std::exception& error) {
                appendLog(link.label + " QUIC 接收失败: " + error.what(), "ERROR", "network");
                onLinkFailure(link);
                return anyProgress;
            }
            continue;
        }
#endif
        if (!link.tls.hasBufferedInput() && !link.tls.wait(false, 0)) break;
        std::uint8_t buffer[64 * 1024];
        for (int reads = 0; reads < 16; ++reads) {
            std::size_t produced = 0;
            const auto status = link.tls.readSome(buffer, sizeof(buffer), &produced);
            if (status == IoStatus::ok && produced > 0) {
                progress = true;
                anyProgress = true;
                try {
                    auto frames = link.decoder.append(std::span<const std::uint8_t>(buffer, produced));
                    for (const auto& frame : frames) {
                        auto events = link.mux.receive(frame, nowMs());
                        for (const auto& event : events) handleFrame(link, event);
                        if (link.failed) return anyProgress;
                    }
                } catch (const std::exception& e) {
                    appendLog(link.label + " 协议错误: " + e.what(), "ERROR", "network");
                    link.failed = true;
                    onLinkFailure(link);
                    return anyProgress;
                }
                continue;
            }
            if (status == IoStatus::wantWrite) break;
            if (status == IoStatus::wantRead) break;
            link.failed = true;
            onLinkFailure(link);
            return anyProgress;
        }
    }
    if (!link.failed && pumpWrites(link)) anyProgress = true;
    return anyProgress;
}

bool Engine::pumpWrites(Link& link) {
    if (link.failed) return false;
    bool wroteAny = false;
#ifdef _WIN32
    if (link.quic) {
        try {
            for (int count = 0; count < 64; ++count) {
                auto frame = link.mux.nextFrame(nowMs());
                if (!frame) break;
                link.quic->submit(std::move(*frame));
                wroteAny = true;
            }
        } catch (const std::exception& error) {
            appendLog(link.label + " QUIC 发送失败: " + error.what(), "ERROR", "network");
            onLinkFailure(link);
        }
        return wroteAny;
    }
#endif
    constexpr std::size_t kCoalesceWriteTarget = 128 * 1024;
    while (true) {
        if (link.outOffset >= link.out.size()) {
            link.out.clear();
            link.outOffset = 0;
            const auto now = nowMs();
            while (link.out.size() < kCoalesceWriteTarget) {
                auto frame = link.mux.nextFrame(now);
                if (!frame) break;
                try {
                    auto encoded = encodeFrame(*frame);
                    if (link.out.empty()) {
                        link.out = std::move(encoded);
                    } else {
                        link.out.insert(link.out.end(), encoded.begin(), encoded.end());
                    }
                } catch (const std::exception& e) {
                    appendLog(link.label + " 编码失败: " + e.what(), "ERROR", "network");
                    link.failed = true;
                    onLinkFailure(link);
                    return wroteAny;
                }
            }
            if (link.out.empty()) break;
        }
        std::size_t consumed = 0;
        const auto status = link.tls.writeSome(link.out.data() + link.outOffset,
                                               link.out.size() - link.outOffset, &consumed);
        link.outOffset += consumed;
        if (consumed > 0) wroteAny = true;
        if (status == IoStatus::ok) continue;
        if (status == IoStatus::wantWrite || status == IoStatus::wantRead) break;
        link.failed = true;
        onLinkFailure(link);
        return wroteAny;
    }
    return wroteAny;
}

void Engine::onLinkFailure(Link& link) {
    if (!link.tls.lastError().empty()) appendLog(link.label + " 传输错误: " + link.tls.lastError(), "ERROR", "network");
    link.failed = true;
    if (link.isMesh) {
        roleMachine_.removeMeshController(deviceIdFingerprint(link.peerId));
        if (lease_ && lease_->peer == link.peerId) revokeLease(2);
        if (auto it = meshSessions_.find(link.peerId); it != meshSessions_.end()) {
            it->second.active = false;
            it->second.pingRttMs = -1;
            it->second.lastSentNetworkMembershipPayload.clear();
            it->second.lastError = "连接已断开";
        }
        updateSnapshot();
        return;
    }
    const bool wasMain = mainLink_.get() == &link;
    const bool wasInitial = initialLink_.get() == &link;
    const bool wasPinned = pinnedLink_.get() == &link;
    if (wasMain) {
        logMainDisconnect(link.tls.lastError().empty() ? "link-failed" : "tls-error");
        closeMainFeatures();
        stopControlMac(false, "link-failed");
        mainActive_ = false;
        pingRttMs_ = -1;
        primaryLastSentMembership_.clear();
        peerTargets_.clear();
        if (phase_ != EnginePhase::error) setPhase(EnginePhase::error, "主连接中断，可点击连接重试");
    } else if (wasInitial) {
        // Once pinned handoff started or trust committed, closing the initial stream is expected.
        if (!pairCommitted_ && !pinnedLink_ && !pinnedListener_.isOpen() &&
            phase_ == EnginePhase::pairing) {
            pendingPairRequest_.reset();
            pairingAsAcceptor_ = false;
            pairingListener_.close();
            syncDiscoveryAdvertisements();
            setPhase(EnginePhase::error, "配对连接中断，请重试");
        }
    } else if (wasPinned) {
        if (!pairCommitted_ && phase_ == EnginePhase::pairing) {
            pendingPairRequest_.reset();
            pairingAsAcceptor_ = false;
            pinnedListener_.close();
            syncDiscoveryAdvertisements();
            setPhase(EnginePhase::error, "配对确认连接中断，请重试");
        }
    }
    updateSnapshot();
}

void Engine::handleFrame(Link& link, const MuxEvent& event) {
    if (event.channel == Channel::data) {
        handleDataFrame(link, event);
        return;
    }
    switch (event.kind) {
        case MuxEvent::Kind::accepted: {
            link.accepted.insert(event.streamId);
            if (event.streamId == link.controlId) {
                // A queued Hello/Complete can now flow.
            }
            break;
        }
        case MuxEvent::Kind::readable: {
            const auto channel = event.channel;
            try {
                while (true) {
                    auto bytes = link.mux.consume(event.streamId, 32 * 1024);
                    if (bytes.empty()) break;
                    const std::size_t limit = channel == Channel::control
                                                  ? maximumControlBuffer
                                                  : (channel == Channel::inputControl ||
                                                             channel == Channel::motion
                                                         ? maximumInputBuffer
                                                         : maximumPairingBuffer);
                    auto& inbound = link.inbound[event.streamId];
                    inbound.insert(inbound.end(), bytes.begin(), bytes.end());
                    if (inbound.size() > limit) throw WireError("reassembly limit");
                    std::size_t offset = 0;
                    while (inbound.size() - offset >= 4) {
                        const auto length = loadLE32(inbound.data() + offset);
                        if (length == 0 || length > limit - 4) throw WireError("message length");
                        if (inbound.size() - offset < 4 + length) break;
                        Bytes body(inbound.begin() + static_cast<std::ptrdiff_t>(offset + 4),
                                   inbound.begin() + static_cast<std::ptrdiff_t>(offset + 4 + length));
                        offset += 4 + length;
                        handleBody(link, channel, body);
                        if (link.failed) return;
                    }
                    if (offset > 0)
                        inbound.erase(inbound.begin(),
                                      inbound.begin() + static_cast<std::ptrdiff_t>(offset));
                }
            } catch (const std::exception& e) {
                appendLog(link.label + " 消息错误: " + e.what(), "ERROR", "network");
                link.failed = true;
                onLinkFailure(link);
            }
            break;
        }
        case MuxEvent::Kind::writable:
            break;
        case MuxEvent::Kind::remoteFinished:
        case MuxEvent::Kind::reset:
        case MuxEvent::Kind::rejected:
        case MuxEvent::Kind::closed:
            appendLog(link.label + " 流关闭");
            link.failed = true;
            onLinkFailure(link);
            break;
        case MuxEvent::Kind::opened: {
            if (event.channel == Channel::control) {
                if (link.controlId != 0) {
                    link.failed = true;
                    onLinkFailure(link);
                    return;
                }
                link.controlId = event.streamId;
                if (link.label == "pair" && pairingAsAcceptor_ && !pairInitialHelloSent_) {
                    pairInitialHelloSent_ = true;
                    try {
                        PairingMessage hello;
                        hello.kind = PairingKind::hello;
                        hello.device = identity_->deviceId;
                        hello.initiator = false;
                        hello.nonce = pairingAcceptorNonce_;
                        sendPairing(link, hello);
                        PairingMessage name;
                        name.kind = PairingKind::deviceName;
                        name.name = localDeviceName_;
                        sendPairing(link, name);
                        appendLog("配对控制流已建立，等待对方设备信息");
                    } catch (const std::exception&) {
                        appendLog("发送配对握手失败", "ERROR", "pairing");
                        link.failed = true;
                        onLinkFailure(link);
                    }
                } else if (link.label == "pinned" && pairingAsAcceptor_ && !pairPinnedCompleteSent_) {
                    pairPinnedCompleteSent_ = true;
                    pairCompleteSent_ = true;
                    try {
                        PairingMessage complete;
                        complete.kind = PairingKind::complete;
                        complete.context = pairingContext_;
                        sendPairing(link, complete);
                        if (pairCompleteReceived_ && !pairCommitted_) {
                            commitPairing();
                            startAcceptorMainAfterPairing();
                        }
                    } catch (const std::exception&) {
                        appendLog("发送配对完成失败", "ERROR", "pairing");
                        link.failed = true;
                        onLinkFailure(link);
                    }
                }
            } else if (event.channel == Channel::inputControl && (link.label == "main" || link.isMesh)) {
                link.inputId = event.streamId;
            } else if (event.channel == Channel::motion && (link.label == "main" || link.isMesh)) {
                link.motionId = event.streamId;
            }
            break;
        }
    }
}

void Engine::handleBody(Link& link, Channel channel, const Bytes& body) {
    if (channel == Channel::control) {
        if (link.label == "pair" || link.label == "pinned") {
            handlePairingBody(link, body);
        } else if (link.isMesh) {
            if (auto it = meshSessions_.find(link.peerId); it != meshSessions_.end()) {
                handleMeshControlBody(it->second, link, body);
            }
        } else {
            handleControlBody(link, body);
        }
    } else if (channel == Channel::inputControl || channel == Channel::motion) {
        handleInputBody(link, channel, body);
    }
}

void Engine::openLinkRemoteView(Link& link, const Binding& binding) {
    if (link.failed || link.remoteViewId != 0 || !link.mux.isInitiator()) return;
    try {
        link.remoteViewId = link.mux.open(Channel::data, makeRemoteViewStreamHeader(binding.session, binding.generation));
        link.remoteViewReopenAt = 0;
        link.remoteInbound.clear();
        link.remoteInboundOffset = 0;
        pumpLinkRemoteOutbox(link);
        pumpWrites(link);
    } catch (const std::exception&) {
        appendLog("打开远程画面通道失败", "WARN", "remote");
        link.remoteViewId = 0;
    }
}

void Engine::closeLinkRemoteView(Link& link, bool notifyViewer, bool scheduleReopen) {
    const DeviceId peerId = link.isMesh ? link.peerId : config_.peer;
#ifdef _WIN32
    if (remoteHost_) remoteHost_->stopForPeer(peerId);
#endif
    if (link.remoteViewId != 0) {
        if (!link.failed) {
            link.mux.cancelData(link.remoteViewId);
        }
        link.remoteViewId = 0;
    }
    link.remoteInbound.clear();
    link.remoteInboundOffset = 0;
    link.remoteOutbox.clear();
    if (scheduleReopen && !link.failed && link.mux.isInitiator()) {
        link.remoteViewReopenAt = nowMs() + 250;
    } else {
        link.remoteViewReopenAt = 0;
    }
    if (notifyViewer && !link.isMesh) {
        std::lock_guard lock(remoteMutex_);
        remoteData_.clear();
        remoteDataBytes_ = 0;
        if (remoteViewerActive_) ++remoteDisconnects_;
    }
}

Engine::Link* Engine::findActiveLinkForPeer(const DeviceId& peer) {
    if (mainActive_ && mainLink_ && !mainLink_->failed && config_.trusted && config_.peer == peer) {
        return mainLink_.get();
    }
    if (auto it = meshSessions_.find(peer);
        it != meshSessions_.end() && it->second.active && it->second.link && !it->second.link->failed) {
        return it->second.link.get();
    }
    return nullptr;
}

void Engine::enqueueLinkRemotePacket(Link& link, Bytes packet, bool isVideo) {
    if (link.failed || packet.empty()) return;
    auto& outbox = link.remoteOutbox;
    if (isVideo) {
        if (outbox.videoQueue.size() >= Link::RemoteOutbox::maxVideoFrames) {
            outbox.videoQueue.clear();
            const auto now = nowMs();
            if (now - outbox.lastDropKeyFrameRequestMs >= 650) {
                outbox.lastDropKeyFrameRequestMs = now;
#ifdef _WIN32
                if (remoteHost_) remoteHost_->requestKeyFrame();
#endif
            }
        }
        outbox.videoQueue.push_back(std::move(packet));
    } else {
        const bool isMouseMove =
            packet.size() > 13 && std::memcmp(packet.data() + 5, "{\"mouse\":", 9) == 0;
        if (isMouseMove && !outbox.controlQueue.empty()) {
            const auto& back = outbox.controlQueue.back();
            if (back.size() > 13 && std::memcmp(back.data() + 5, "{\"mouse\":", 9) == 0) {
                outbox.controlQueue.back() = std::move(packet);
                pumpLinkRemoteOutbox(link);
                return;
            }
        }
        if (outbox.controlQueue.size() >= Link::RemoteOutbox::maxControlPackets) {
            auto moveIt = std::find_if(outbox.controlQueue.begin(), outbox.controlQueue.end(), [](const Bytes& item) {
                return item.size() > 13 && std::memcmp(item.data() + 5, "{\"mouse\":", 9) == 0;
            });
            if (moveIt != outbox.controlQueue.end()) outbox.controlQueue.erase(moveIt);
            else outbox.controlQueue.pop_front();
        }
        outbox.controlQueue.push_back(std::move(packet));
    }
    pumpLinkRemoteOutbox(link);
}

bool Engine::pumpLinkRemoteOutbox(Link& link) {
    if (link.failed || link.remoteViewId == 0) return false;
    auto& outbox = link.remoteOutbox;
    bool enqueuedAny = false;
    while (link.remoteViewId != 0 && !link.failed) {
        if (!outbox.active) {
            if (!outbox.controlQueue.empty()) {
                outbox.active = Link::RemoteOutbox::ActivePacket{std::move(outbox.controlQueue.front()), 0};
                outbox.controlQueue.pop_front();
            } else if (!outbox.videoQueue.empty()) {
                outbox.active = Link::RemoteOutbox::ActivePacket{std::move(outbox.videoQueue.front()), 0};
                outbox.videoQueue.pop_front();
            } else {
                break;
            }
        }
        auto& active = *outbox.active;
        bool blocked = false;
        while (active.offset < active.data.size()) {
            const std::size_t chunk = std::min(Mux::maximumPayload, active.data.size() - active.offset);
            if (!link.mux.canEnqueue(link.remoteViewId, chunk)) {
                pumpWrites(link);
                if (link.failed || !link.mux.canEnqueue(link.remoteViewId, chunk)) {
                    blocked = true;
                    break;
                }
            }
            link.mux.enqueue(
                link.remoteViewId,
                std::span<const std::uint8_t>(active.data.data() + active.offset, chunk));
            active.offset += chunk;
            enqueuedAny = true;
        }
        if (blocked) break;
        outbox.active.reset();
    }
    if (enqueuedAny) pumpWrites(link);
    return enqueuedAny;
}

void Engine::receiveLinkRemoteBytes(Link& link, Bytes bytes) {
    constexpr std::size_t kMaxRemotePacket = 4 * 1024 * 1024;
    append(link.remoteInbound, bytes);
    const DeviceId peerId = link.isMesh ? link.peerId : config_.peer;
    while (link.remoteInbound.size() - link.remoteInboundOffset >= 4) {
        const auto* base = link.remoteInbound.data() + link.remoteInboundOffset;
        const auto length = loadLE32(base);
        if (length < 2 || length > kMaxRemotePacket) {
            appendLog("远程画面通道消息长度无效，仅重置当前远程流", "WARN", "remote");
            closeLinkRemoteView(link, !link.isMesh, true);
            return;
        }
        if (link.remoteInbound.size() - link.remoteInboundOffset < 4 + length) break;
        const std::uint8_t tag = base[4];
        const auto bodySpan = std::span<const std::uint8_t>(base + 5, length - 1);
        const auto framedSpan = std::span<const std::uint8_t>(base, 4 + length);

        bool deliverToViewer = false;
        if (tag == 2) {
            deliverToViewer = !link.isMesh && remoteViewerActive_;
        } else if (tag == 1) {
            std::string jsonText(reinterpret_cast<const char*>(bodySpan.data()), bodySpan.size());
            const auto parsed = Json::parse(jsonText);
            if (!parsed || !parsed->isObject()) {
                appendLog("远程画面控制包 JSON 无效，仅重置当前远程流", "WARN", "remote");
                closeLinkRemoteView(link, !link.isMesh, true);
                return;
            }
            std::string activeSession;
#ifdef _WIN32
            if (remoteHost_) activeSession = remoteHost_->activeSessionId();
#endif
            const auto dir = classifyRemoteControlPacket(*parsed, activeSession);
            if (dir == RemoteControlDirection::host) {
#ifdef _WIN32
                if (remoteHost_) {
                    try {
                        remoteHost_->receiveControlJson(peerId, jsonText);
                    } catch (const std::exception&) {
                        appendLog("Windows 远程桌面控制包错误", "ERROR", "remote-host");
                        closeLinkRemoteView(link, !link.isMesh, true);
                        return;
                    }
                }
#else
                (void)peerId;
#endif
            } else {
                deliverToViewer = !link.isMesh && remoteViewerActive_;
            }
        } else {
            appendLog("收到未知远程画面消息类型，仅重置当前远程流", "WARN", "remote");
            closeLinkRemoteView(link, !link.isMesh, true);
            return;
        }

        if (deliverToViewer) {
            bool accepted = false;
            {
                std::lock_guard lock(remoteMutex_);
                if (framedSpan.size() <= remoteQueueLimit - remoteDataBytes_) {
                    remoteDataBytes_ += framedSpan.size();
                    remoteData_.emplace_back(framedSpan.begin(), framedSpan.end());
                    accepted = true;
                }
            }
            if (!accepted) {
                closeLinkRemoteView(link, true, true);
                return;
            }
        }
        link.remoteInboundOffset += 4 + length;
    }

    if (link.remoteInboundOffset >= link.remoteInbound.size()) {
        link.remoteInbound.clear();
        link.remoteInboundOffset = 0;
    } else if (link.remoteInboundOffset >= 256 * 1024) {
        link.remoteInbound.erase(
            link.remoteInbound.begin(),
            link.remoteInbound.begin() + static_cast<std::ptrdiff_t>(link.remoteInboundOffset));
        link.remoteInboundOffset = 0;
    }
    if (link.remoteInbound.size() - link.remoteInboundOffset > kMaxRemotePacket + 64) {
        closeLinkRemoteView(link, !link.isMesh, true);
    }
}

void Engine::handleDataFrame(Link& link, const MuxEvent& event) {
    if (link.label != "main" && !link.isMesh) return;

    if (event.kind == MuxEvent::Kind::opened) {
        const bool looksRemote = event.header.size() >= 8 &&
                                 std::memcmp(event.header.data(), "DF2VIEW1", 8) == 0;
        if (looksRemote) {
            bool eligible = false;
            Binding expectedBinding{};
            if (!link.isMesh) {
                eligible = mainActive_ && !link.mux.isInitiator() &&
                           (mainCapabilities_ & capRemoteView) != 0;
                expectedBinding = mainBinding_;
            } else if (auto it = meshSessions_.find(link.peerId); it != meshSessions_.end()) {
                eligible = it->second.active && !link.mux.isInitiator() &&
                           (it->second.capabilities & capRemoteView) != 0;
                expectedBinding = it->second.binding;
            }
            if (eligible && link.remoteViewId == 0 &&
                isRemoteViewStreamHeader(event.header, expectedBinding.session, expectedBinding.generation)) {
                link.remoteViewId = event.streamId;
                link.remoteViewReopenAt = 0;
                link.remoteInbound.clear();
                link.remoteInboundOffset = 0;
                pumpLinkRemoteOutbox(link);
            } else {
                link.mux.cancelData(event.streamId, ResetReason::noResources);
            }
        }
        return;
    }

    if (event.kind == MuxEvent::Kind::accepted) {
        if (event.streamId == link.remoteViewId) {
            pumpLinkRemoteOutbox(link);
        }
        return;
    }

    if (event.kind == MuxEvent::Kind::readable) {
        while (true) {
            auto bytes = link.mux.consume(event.streamId, Mux::maximumPayload);
            if (bytes.empty()) break;
            if (event.streamId == link.remoteViewId) {
                receiveLinkRemoteBytes(link, std::move(bytes));
                if (link.remoteViewId == 0 || link.failed) break;
            } else if (!link.isMesh && supportsTransfer()) {
                if (!shelf_.onData(event.streamId, bytes)) transfer_.onData(event.streamId, std::move(bytes));
            }
        }
        return;
    }

    if (event.kind == MuxEvent::Kind::writable) {
        if (event.streamId == link.remoteViewId) {
            pumpLinkRemoteOutbox(link);
        } else if (!link.isMesh && supportsTransfer()) {
            shelf_.onWritable(event.streamId);
            transfer_.onWritable(event.streamId);
        }
        return;
    }

    if (event.kind == MuxEvent::Kind::remoteFinished || event.kind == MuxEvent::Kind::reset ||
        event.kind == MuxEvent::Kind::rejected || event.kind == MuxEvent::Kind::closed) {
        if (event.streamId == link.remoteViewId) {
            if (event.kind == MuxEvent::Kind::remoteFinished) link.mux.cancelData(event.streamId);
            closeLinkRemoteView(link, !link.isMesh, true);
        } else if (!link.isMesh && supportsTransfer()) {
            shelf_.onClosed(event.streamId);
            transfer_.onClosed(event.streamId);
            if (event.kind == MuxEvent::Kind::remoteFinished) link.mux.cancelData(event.streamId);
        } else if (event.kind == MuxEvent::Kind::remoteFinished) {
            link.mux.cancelData(event.streamId);
        }
    }
}

bool Engine::supportsTransfer() const {
    return mainActive_ && mainLink_ && !mainLink_->failed &&
           (mainCapabilities_ & transferCapabilities) == transferCapabilities;
}

bool Engine::transferBusy() const {
    return transfer_.isActiveTransfer() || transfer_.phase() == FileTransferPhase::offered ||
           transfer_.phase() == FileTransferPhase::waitingForPeer || !shelfDirectIds_.empty();
}

bool Engine::selectTransferPeer(const DeviceId& peer) {
    auto* link = findActiveLinkForPeer(peer);
    if (!link || !link->transferAvailable ||
        !trustStore_.findTrusted(peer) || sessionLocked_ || transferBusy()) return false;
    if (link != mainLink_.get()) {
        // The transfer engine owns a single active stream. Only an explicit
        // local action may promote a connected peer, never an incoming packet.
        if (controllerCapturing_ || controllerRequesting_ || lease_ || fileDragActive() || remoteViewerActive_ ||
            clipboardFiles_.isActiveTransfer() || shelf_.hasActiveTransfers()) return false;
#ifdef _WIN32
        if (remoteHost_ && remoteHost_->active()) return false;
#endif
        if (!switchPrimaryPeer(peer)) return false;
    }
    return config_.trusted && config_.peer == peer && mainLink_.get() == link && supportsTransfer();
}

FileTransferSnapshot Engine::displayedTransfer() const {
    return meshOffer_ && !transferBusy() ? meshOffer_->offer.display : transfer_.snapshot();
}

void Engine::receiveMeshOffer(MeshPeerSession& session, Link& link, Bytes payload) {
    if (!session.active || !link.transferAvailable || link.failed || session.link.get() != &link) return;
    if (meshOffer_ && meshOffer_->peer == session.peerId && meshOffer_->binding == session.binding &&
        meshOffer_->offer.withdraw == payload) {
        meshOffer_.reset();
        snapshotDirty_ = true;
        return;
    }
    const auto* sender = trustStore_.findTrusted(session.peerId);
    if (!sender) return;
    try {
        auto offer = FileTransfer::inspectOffer(std::move(payload), link.revealNegotiated);
        if (!offer) return;
        if (meshOffer_ && meshOffer_->peer == session.peerId && meshOffer_->binding == session.binding &&
            meshOffer_->offer.withdraw == offer->withdraw) return;
        if (meshOffer_ || transferBusy()) {
            sendControlOnLink(link, encodeControlTransfer(session.binding, offer->decline));
            return;
        }
        // Use a local confirmation id, so two peers cannot compete for the
        // same accept button by supplying the same wire transfer id.
        offer->display.offerId = randomUuid();
        offer->display.senderName = sender->name();
        meshOffer_ = MeshOffer{session.peerId, session.binding, std::move(*offer), nowMs() + 300000};
        snapshotDirty_ = true;
    } catch (const std::exception&) {
        appendLog("忽略无效的网内文件请求", "WARN", "transfer");
    }
}

Engine::Link* Engine::pendingOfferLink() {
    if (!meshOffer_ || nowMs() >= meshOffer_->expires || !trustStore_.findTrusted(meshOffer_->peer)) return nullptr;
    auto* link = findActiveLinkForPeer(meshOffer_->peer);
    if (!link || (link == mainLink_.get() ? mainBinding_ : meshSessions_.at(meshOffer_->peer).binding) != meshOffer_->binding)
        return nullptr;
    return link;
}

bool Engine::resolveMeshOffer(const Uuid& offerId, bool accept) {
    if (!meshOffer_ || meshOffer_->offer.display.offerId != offerId) return false;
    auto& pending = *meshOffer_;
    auto* link = pendingOfferLink();
    snapshotDirty_ = true;
    if (!link) {
        meshOffer_.reset();
        return true;
    }
    if (!accept) {
        try { sendControlOnLink(*link, encodeControlTransfer(pending.binding, pending.offer.decline)); }
        catch (const std::exception&) {}
    } else {
        if (!selectTransferPeer(pending.peer)) {
            pending.offer.display.error = "请先结束键鼠控制、远程窗口和其他传输，再接收文件。";
            return true;
        }
        if (mainBinding_ == pending.binding) {
            transfer_.onControl(std::move(pending.offer.payload));
            transfer_.acceptToDownloads(platform_.downloadsDirectory());
            if (mainLink_ && !mainLink_->failed) pumpWrites(*mainLink_);
        }
    }
    meshOffer_.reset();
    return true;
}

bool Engine::supportsRemoteView() const {
    return mainActive_ && mainLink_ && !mainLink_->failed && (mainCapabilities_ & capRemoteView);
}

void Engine::stopRemoteView(bool flush) {
    (void)flush;
    if (mainLink_) {
        closeLinkRemoteView(*mainLink_, true, false);
    } else {
#ifdef _WIN32
        if (remoteHost_) remoteHost_->stopForPeer(config_.peer);
#endif
        std::lock_guard lock(remoteMutex_);
        remoteData_.clear();
        remoteDataBytes_ = 0;
        if (remoteViewerActive_) ++remoteDisconnects_;
    }
    remoteViewerActive_ = false;
}

void Engine::closeMainFeatures() {
    if (lease_ && mainLink_ && lease_->peer == mainLink_->peerId) revokeLease(2);
    stopRemoteView();
    resetBulk(false);
    shelf_.configure({}, false);
    if (!shelfDirectIds_.empty()) shelf_.error("连接已断开，未发送的文件仍在暂存区");
    shelfDirectIds_.clear(); shelfDirectOffer_.reset();
    transfer_.disconnect();
    endFileDrag(1, false);
    dragFiles_.disconnect();
    clipboardFiles_.disconnect();
    cancelClipboardFiles();
    peerClipboardFiles_ = false;
    incomingClip_.reset();
    outgoingClip_.reset();
    lastOfferedHash_.clear();
    primaryCollectionSync_.reset();
    stopControlMac(false, "main-closed");
    roleMachine_.setPeerDisconnected();
    syncEdgeMonitor();
    rebuildScreenLayout();
}

bool Engine::transferLinkNegotiated() const {
    return supportsTransfer() && (mainCapabilities_ & capTransferLink) != 0;
}

bool Engine::largeTransferChunksNegotiated() const {
    return transferLinkNegotiated() && (mainCapabilities_ & capLargeTransferChunks) != 0;
}

bool Engine::bulkReady() const {
    return bulk_ && bulk_->active && bulk_->tls && supportsTransfer();
}

void Engine::resetBulk(bool notifyTransfer) {
    const bool had = bulk_ != nullptr;
    bulk_.reset();
    bulkListener_.close();
    if (had && notifyTransfer) {
        shelf_.onBulkClosed();
        transfer_.onBulkClosed();
        dragFiles_.onBulkClosed();
        clipboardFiles_.onBulkClosed();
        if (incomingClip_ && incomingClip_->bulk) {
            incomingClip_->requested = 0;
            incomingClip_->currentBytes.clear();
            incomingClip_->requestId = randomUuid();
            incomingClip_->bulkReceipts.clear();
        }
    }
}

// 本机监听并向对端发出 offer，对端拨入后完成 hello/confirmed/ready 握手（与 macOS ClipboardBulkTransport.ensureActive 对称）。
void Engine::ensureBulk() {
    if (!transferLinkNegotiated() || bulk_ || bulkDial_.valid()) return;
    const auto now = nowMs();
    if (bulkEnsureAt_ != 0 && now - bulkEnsureAt_ < 1000) return;
    bulkEnsureAt_ = now;
    std::string error;
    if (!bulkListener_.isOpen() && !bulkListener_.listen(0, &error)) {
        appendLog("无法开启传输连接监听", "ERROR", "transfer");
        return;
    }
    bulk_ = std::make_unique<BulkLink>();
    bulk_->ticket = randomUuid();
    bulk_->accepting = true;
    bulk_->lastActivity = now;
    Bytes offer{1};
    append(offer, bulk_->ticket);
    const auto port = bulkListener_.port();
    offer.push_back(static_cast<std::uint8_t>(port & 0xff));
    offer.push_back(static_cast<std::uint8_t>(port >> 8));
    try {
        sendControl(encodeControlBulk(mainBinding_, offer));
    } catch (const std::exception&) {
        appendLog("发送传输连接请求失败", "ERROR", "transfer");
        resetBulk(false);
    }
}

void Engine::handleBulkControl(Link& link, const Bytes& bytes) {
    const auto kind = bytes.front();
    Uuid ticket{};
    std::copy_n(bytes.begin() + 1, ticket.size(), ticket.begin());
    if (kind == 2 && bytes.size() == 17) {
        if (bulk_ && !bulk_->accepting && bulk_->ticket == ticket) bulk_->confirmed = true;
        return;
    }
    if (kind != 1 || bytes.size() != 19 || bulkDial_.valid()) return;
    const auto port = static_cast<std::uint16_t>(bytes[17] | (bytes[18] << 8));
    if (!port) return;
    if (bulk_) {
        if (bulk_->accepting && !bulk_->tls) {
            // 双方同时发 offer：两端都保留 DeviceID 较小一方的监听，只会剩一条连接。
            if (identity_->deviceId < config_.peer) return;
            resetBulk(false);
        } else {
            // 对端已关掉旧连接并开了新监听：干净替换旧连接。
            resetBulk(true);
        }
    }
    bulk_ = std::make_unique<BulkLink>();
    bulk_->ticket = ticket;
    bulk_->lastActivity = nowMs();
    try {
        bulkDial_ = std::async(std::launch::async, [host = link.host, port, pin = config_.peer,
                                                  identity = &*identity_]() -> std::unique_ptr<TlsLink> {
            auto tls = std::make_unique<TlsLink>();
            if (!tls->connect(host, port, *identity, std::string(mainAlpn), pin, nullptr, 3000)) return {};
            return tls;
        });
    } catch (const std::exception&) {
        bulk_.reset();
        appendLog("传输通道连接失败", "ERROR", "transfer");
    }
}

void Engine::queueBulk(Bytes body) {
    if (!bulk_ || bulk_->queuedBytes > bulkQueueLimit || body.size() + 4 > bulkQueueLimit - bulk_->queuedBytes)
        throw WireError("bulk queue full");
    Bytes framed;
    storeLE32(framed, static_cast<std::uint32_t>(body.size()));
    append(framed, body);
    bulk_->queuedBytes += framed.size();
    bulk_->outgoing.push_back(std::move(framed));
}

bool Engine::sendBulkSignal(const Bytes& payload) {
    if (!bulk_ || !bulk_->active || payload.empty() || payload.size() > bulkLegacyPayloadLimit) return false;
    Bytes body{3};
    append(body, payload);
    queueBulk(std::move(body));
    return true;
}

// 文件消息（Pull/Chunk/Done/Cancel/Unavailable）入队；协商 transferLink 后单条上限为一个 1 MiB 分块消息。
bool Engine::sendBulkBody(const Bytes& payload) {
    if (!bulkReady() || payload.empty() || payload.size() > bulkTransferMessageMaximum) return false;
    if (bulk_->queuedBytes + payload.size() + 5 > bulkQueueLimit) return false;
    Bytes body{3};
    append(body, payload);
    queueBulk(std::move(body));
    return true;
}

void Engine::noteRealtime() { lastRealtimeMs_ = nowMs(); }

// 预留一条分块消息的队列空间与限速额度（成功即扣费）。键鼠活跃时按主连接 ping RTT 自适应限速，空闲不限速。
bool Engine::reserveBulk(std::size_t payloadBytes) {
    if (!bulkReady() || bulk_->queuedBytes + payloadBytes + 5 > bulkQueueLimit) return false;
    const auto now = nowMs();
    const bool realtime = lastRealtimeMs_ != 0 && now - lastRealtimeMs_ < 500;
    if (realtime) fastProbeUntil_ = now + 1000;
    std::optional<std::uint64_t> rtt;
    if (pingRttMs_ >= 0) rtt = static_cast<std::uint64_t>(pingRttMs_);
    bulkRate_.observe(rtt, pingSamples_, realtime);
    return bulkBudget_.admit(payloadBytes + 5, now, bulkRate_.rate(rtt, realtime)) == 0;
}

bool Engine::pollBulk(std::uint64_t now) {
    bool progress = false;
    bool becameActive = false;
    try {
        if (bulkDial_.valid() && bulkDial_.wait_for(std::chrono::milliseconds(0)) == std::future_status::ready) {
            auto tls = bulkDial_.get();
            if (bulk_) {
                if (!tls) throw WireError("bulk TLS failed");
                bulk_->tls = std::move(tls);
                queueBulk(bulkHandshake(1, mainBinding_, bulk_->ticket));
                progress = true;
            }
        }
        if (!bulk_) return progress;
        if (now - bulk_->lastActivity > (bulk_->active ? 30000u : 8000u)) {
            resetBulk(true);
            return progress;
        }
        if (bulk_->accepting && !bulk_->tls) {
            std::string error;
            auto tls = bulkListener_.pollAccept(*identity_, std::string(mainAlpn), config_.peer, &error);
            if (!tls) return progress;
            bulkListener_.close();
            bulk_->tls = std::move(tls);
            bulk_->lastActivity = now;
            progress = true;
        }
        if (!bulk_->tls) return progress;
        auto& bulk = *bulk_;
        if (bulk.confirmed && !bulk.readySent && !bulk.accepting) {
            queueBulk(bulkHandshake(2, mainBinding_, bulk.ticket));
            bulk.readySent = true;
        }
        bool wrote = false;
        while (!bulk.outgoing.empty()) {
            const auto& frame = bulk.outgoing.front();
            std::size_t sent = 0;
            const auto status = bulk.tls->writeSome(frame.data() + bulk.written,
                                                  frame.size() - bulk.written, &sent);
            if (status == IoStatus::closed || status == IoStatus::failed) throw WireError("bulk write failed");
            if (status == IoStatus::ok && sent > 0) {
                bulk.written += sent;
                bulk.lastActivity = now;
                progress = wrote = true;
            } else {
                break;
            }
            if (bulk.written == frame.size()) {
                bulk.queuedBytes -= frame.size();
                bulk.written = 0;
                bulk.outgoing.pop_front();
            }
        }
        // 每次循环一轮最多读 64 × 256 KiB：1 MiB 分块消息不再被 16 KiB 一读的节奏限制吞吐。
        static thread_local std::vector<std::uint8_t> buffer(256 * 1024);
        for (int round = 0; round < 64; ++round) {
            if (!bulk.tls->hasBufferedInput() && !bulk.tls->wait(false, 0)) break;
            std::size_t read = 0;
            const auto status = bulk.tls->readSome(buffer.data(), buffer.size(), &read);
            if (status == IoStatus::closed) { resetBulk(true); return progress; }
            if (status == IoStatus::failed) throw WireError("bulk read failed");
            if (status != IoStatus::ok) break;
            progress = true;
            bulk.incoming.insert(bulk.incoming.end(), buffer.data(), buffer.data() + read);
            std::size_t offset = 0;
            while (bulk.incoming.size() - offset >= 4) {
                const auto length = loadLE32(bulk.incoming.data() + offset);
                if (length == 0 || length > bulkBodyLimit) throw WireError("invalid bulk frame length");
                if (bulk.incoming.size() - offset < 4 + length) break;
                const auto start = bulk.incoming.begin() + static_cast<std::ptrdiff_t>(offset + 4);
                const auto payloadLimit = 1 + (transferLinkNegotiated() ? bulkTransferMessageMaximum : bulkLegacyPayloadLimit);
                if (bulk.accepting && !bulk.helloSeen && !bulk.active && *start == 1) {
                    const auto hello = bulkHandshake(1, mainBinding_, bulk.ticket);
                    if (length != hello.size() || !std::equal(hello.begin(), hello.end(), start))
                        throw WireError("bulk binding mismatch");
                    bulk.helloSeen = true;
                    Bytes confirmed{2};
                    append(confirmed, bulk.ticket);
                    sendControl(encodeControlBulk(mainBinding_, confirmed));
                    bulk.confirmed = true;
                } else if (bulk.accepting && bulk.helloSeen && bulk.confirmed && !bulk.readySent && *start == 2) {
                    const auto ready = bulkHandshake(2, mainBinding_, bulk.ticket);
                    if (length != ready.size() || !std::equal(ready.begin(), ready.end(), start))
                        throw WireError("bulk binding mismatch");
                    queueBulk(ready);
                    bulk.readySent = true;
                    bulk.active = true;
                    becameActive = true;
                } else if (!bulk.accepting && !bulk.active && bulk.readySent && *start == 2) {
                    const auto ready = bulkHandshake(2, mainBinding_, bulk.ticket);
                    if (length != ready.size() || !std::equal(ready.begin(), ready.end(), start))
                        throw WireError("bulk binding mismatch");
                    bulk.active = true;
                    becameActive = true;
                } else if (bulk.active && *start == 3 && length >= 2 && length <= payloadLimit) {
                    if (length >= 9 && std::memcmp(&*(start + 1), "DF2BLOB1", 8) == 0) {
                        receiveClipboardBulk(std::span<const std::uint8_t>(&*(start + 1), length - 1));
                    } else if (length >= 9 && std::memcmp(&*(start + 1), "DF2FILE1", 8) == 0) {
                        Bytes payload(start + 1, start + length);
                        if (dragFiles_.ownsBulk(payload)) dragFiles_.onBulk(payload);
                        else if (clipboardFiles_.ownsBulk(payload)) clipboardFiles_.onBulk(payload);
                        else if (!shelf_.onBulk(payload)) transfer_.onBulk(payload);
                    }
                } else {
                    throw WireError("unexpected bulk message");
                }
                bulk.lastActivity = now;
                offset += 4 + length;
            }
            bulk.incoming.erase(bulk.incoming.begin(), bulk.incoming.begin() + static_cast<std::ptrdiff_t>(offset));
        }
        if (becameActive) appendLog(std::string("传输连接已建立（") + (bulk.accepting ? "本机监听" : "本机拨出") + "，TLS over TCP）");
        if (bulk.active) pumpClipboardBulk();
        if (becameActive || wrote) {
            // 握手完成立即拉取，发送队列腾出空间继续泵出分块，不必等 20 ms 的 tick。
            dragFiles_.onBulkWritable();
            clipboardFiles_.onBulkWritable();
            transfer_.onBulkWritable(); shelf_.onBulkWritable();
        }
    } catch (const std::exception&) {
        resetBulk(true);
        appendLog("传输通道中断", "ERROR", "transfer");
    }
    return progress;
}

void Engine::sendPairing(Link& link, const PairingMessage& message) {
    auto encoded = encodePairing(message);
    Bytes framed;
    storeLE32(framed, static_cast<std::uint32_t>(encoded.size()));
    append(framed, encoded);
    link.mux.enqueue(link.controlId, framed);
    pumpWrites(link);
}

void Engine::sendControl(const Bytes& body) {
    if (!mainLink_) return;
    Bytes framed;
    storeLE32(framed, static_cast<std::uint32_t>(body.size()));
    append(framed, body);
    mainLink_->mux.enqueue(mainLink_->controlId, framed);
    ++sentControl_;
    pumpWrites(*mainLink_);
}

void Engine::sendLease(const InputLeaseMessage& message) {
    if (!mainActive_ || !mainLink_) return;
    try {
        auto encoded = encodeInputLease(message);
        sendControl(encodeControlInputLease(mainBinding_, encoded));
    } catch (const std::exception& e) {
        appendLog(std::string("发送租约失败: ") + e.what(), "ERROR", "input");
    }
}

void Engine::sendInputPacket(const InputPacket& packet) {
    if (!mainActive_ || !mainLink_) return;
    try {
        const auto framed = encodeInputPacket(packet);
        const auto stream = packet.isMotion ? mainLink_->motionId : mainLink_->inputId;
        if (stream == 0) return;
        mainLink_->mux.enqueue(stream, framed);
        pumpWrites(*mainLink_);
    } catch (const std::exception& e) {
        appendLog(std::string("发送输入失败: ") + e.what(), "ERROR", "input");
    }
}

void Engine::handlePairingBody(Link& link, const Bytes& body) {
    PairingMessage message;
    try {
        message = decodePairing(body);
    } catch (const std::exception&) {
        appendLog("配对消息无效", "ERROR", "pairing");
        link.failed = true;
        onLinkFailure(link);
        return;
    }
    const bool pinned = link.label == "pinned";
    if (!pairingAsAcceptor_) {
        // ---- Initiator role (Windows dialed Mac) ----
        if (!pinned) {
            switch (message.kind) {
                case PairingKind::hello: {
                    if (pairHelloReceived_) throw WireError("duplicate pairing hello");
                    if (message.initiator || message.device == identity_->deviceId ||
                        message.device != link.tls.peerPin() || message.nonce.size() != 32)
                        throw WireError("invalid pairing hello");
                    pairingPeer_ = message.device;
                    pairingAcceptorNonce_ = message.nonce;
                    pairingContext_ = pairingContextId(identity_->deviceId, pairingPeer_,
                                                       pairingInitiatorNonce_, pairingAcceptorNonce_);
                    pairHelloReceived_ = true;
                    appendLog("已收到对端配对握手，等待对方在屏幕上允许");
                    // Initiator's explicit click is its local consent (PairingApproval.receiverConfirmation).
                    {
                        PairingMessage confirm;
                        confirm.kind = PairingKind::confirm;
                        confirm.context = pairingContext_;
                        sendPairing(link, confirm);
                    }
                    break;
                }
                case PairingKind::deviceName:
                    if (!pairHelloReceived_ || !isValidDiscoveryDeviceName(message.name))
                        throw WireError("invalid pairing device name");
                    pairingPeerName_ = message.name;
                    setPhase(EnginePhase::pairing, "正在等待「" + pairingPeerName_ + "」允许配对…");
                    break;
                case PairingKind::confirm:
                    if (!pairHelloReceived_ || message.context != pairingContext_)
                        throw WireError("pairing context mismatch");
                    pairConfirmReceived_ = true;
                    appendLog("对端已允许配对");
                    break;
                case PairingKind::pinnedEndpoint: {
                    if (!pairHelloReceived_ || message.context != pairingContext_ || message.port == 0)
                        throw WireError("pairing context mismatch");
                    pairPinnedPort_ = message.port;
                    pairPinnedEndpointReceived_ = true;
                    break;
                }
                case PairingKind::cancel:
                    failPairing("对端拒绝了配对请求");
                    return;
                default:
                    throw WireError("unexpected pairing message");
            }
            if (pairConfirmReceived_ && pairPinnedEndpointReceived_ && !pinnedLink_) {
                if (!mainActive_) setPhase(EnginePhase::pairing, "正在确认双向信任…");
                const std::string targetHost = !pairTargetHost_.empty() ? pairTargetHost_ : config_.host;
                pinnedLink_ = makeLink(targetHost, pairPinnedPort_, std::string(pairingAlpn),
                                       pairingPeer_, "pinned");
                if (!pinnedLink_) {
                    failPairing("无法连接对端的配对确认端口");
                    return;
                }
                phaseStarted_ = nowMs();
                PairingMessage complete;
                complete.kind = PairingKind::complete;
                complete.context = pairingContext_;
                sendPairing(*pinnedLink_, complete);
                pairCompleteSent_ = true;
            }
            return;
        }

        switch (message.kind) {
            case PairingKind::complete:
                if (message.context != pairingContext_)
                    throw WireError("complete context mismatch");
                pairCompleteReceived_ = true;
                if (pairCompleteSent_ && !pairCommitted_) {
                    commitPairing();
                    if (pairPendingMainPort_ > 0) {
                        config_.mainPort = pairPendingMainPort_;
                        pairPendingMainPort_ = 0;
                        saveConfig();
                        setPhase(EnginePhase::connecting, "正在建立主会话…");
                        beginMain(config_.host, config_.mainPort, "pairing");
                    }
                }
                break;
            case PairingKind::mainEndpoint: {
                if (message.context != pairingContext_ || message.port == 0)
                    throw WireError("main endpoint context mismatch");
                pairPendingMainPort_ = message.port;
                appendLog("已获得对端主连接端口 " + std::to_string(message.port));
                if (pairCommitted_) {
                    config_.mainPort = pairPendingMainPort_;
                    pairPendingMainPort_ = 0;
                    saveConfig();
                    setPhase(EnginePhase::connecting, "正在建立主会话…");
                    beginMain(config_.host, config_.mainPort, "pairing");
                }
                break;
            }
            case PairingKind::cancel:
                if (!pairCommitted_) failPairing("对端取消了配对");
                break;
            default:
                throw WireError("unexpected pinned pairing message");
        }
        return;
    }

    // ---- Acceptor role (Mac dialed Windows) ----
    if (!pinned) {
        switch (message.kind) {
            case PairingKind::hello: {
                if (pairHelloReceived_) throw WireError("duplicate pairing hello");
                if (!message.initiator || message.device == identity_->deviceId ||
                    message.device != link.tls.peerPin() || message.nonce.size() != 32)
                    throw WireError("invalid initiator pairing hello");
                pairingPeer_ = message.device;
                pairingInitiatorNonce_ = message.nonce;
                pairingContext_ = pairingContextId(pairingPeer_, identity_->deviceId,
                                                   pairingInitiatorNonce_, pairingAcceptorNonce_);
                pairHelloReceived_ = true;
                break;
            }
            case PairingKind::deviceName: {
                if (!pairHelloReceived_ || !pairingPeerName_.empty() ||
                    !isValidDiscoveryDeviceName(message.name))
                    throw WireError("invalid pairing device name");
                pairingPeerName_ = message.name;
                if (pairConfirmReceived_ && !pendingPairRequest_ && !pairLocalApproved_) {
                    pendingPairRequest_ = PendingPairRequest{
                        .contextHex = hex(pairingContext_),
                        .peerName = pairingPeerName_,
                        .peerFingerprint = deviceIdFingerprint(pairingPeer_),
                    };
                    setPhase(EnginePhase::pairing, "「" + pairingPeerName_ + "」请求配对");
                    appendLog("收到配对请求，等待本机允许", "INFO", "pairing");
                }
                break;
            }
            case PairingKind::confirm: {
                if (!pairHelloReceived_ || message.context != pairingContext_)
                    throw WireError("pairing context mismatch");
                pairConfirmReceived_ = true;
                if (!pairingPeerName_.empty() && !pendingPairRequest_ && !pairLocalApproved_) {
                    pendingPairRequest_ = PendingPairRequest{
                        .contextHex = hex(pairingContext_),
                        .peerName = pairingPeerName_,
                        .peerFingerprint = deviceIdFingerprint(pairingPeer_),
                    };
                    setPhase(EnginePhase::pairing, "「" + pairingPeerName_ + "」请求配对");
                    appendLog("收到配对请求，等待本机允许", "INFO", "pairing");
                }
                break;
            }
            case PairingKind::cancel:
                if (!pairCommitted_) {
                    stopPairingWindow("peer-cancelled");
                    if (!mainActive_ && !mainLink_) setPhase(EnginePhase::idle, "对方取消了配对");
                }
                break;
            default:
                throw WireError("unexpected acceptor pairing message");
        }
        return;
    }

    switch (message.kind) {
        case PairingKind::complete:
            if (message.context != pairingContext_)
                throw WireError("complete context mismatch");
            pairCompleteReceived_ = true;
            if (pairCompleteSent_ && !pairCommitted_) {
                commitPairing();
                startAcceptorMainAfterPairing();
            }
            break;
        case PairingKind::cancel:
            if (!pairCommitted_) {
                stopPairingWindow("peer-cancelled");
                if (!mainActive_ && !mainLink_) setPhase(EnginePhase::idle, "对方取消了配对");
            }
            break;
        default:
            throw WireError("unexpected acceptor pinned message");
    }
}

void Engine::commitPairing() {
    if (pairCommitted_) return;
    pairCommitted_ = true;
    pendingPairRequest_.reset();

    // Keep an existing peer connected when the newly paired device becomes primary.
    if (config_.trusted && config_.peer != DeviceId{} && config_.peer != pairingPeer_) {
        demotePrimaryPeer();
        resetPrimarySessionState();
    }

    // Remove any stale mesh entry for the newly paired peer before making it primary.
    if (auto it = meshSessions_.find(pairingPeer_); it != meshSessions_.end()) {
        it->second.listener.close();
        closeMeshLink(it->second, "re-paired-direct");
        meshSessions_.erase(it);
    }

    const std::string resolvedHost =
        !pairPendingPeerHost_.empty() ? pairPendingPeerHost_ : pairTargetHost_;
    TrustedPeerRecord rec;
    rec.deviceId = pairingPeer_;
    rec.pairingContext = pairingContext_;
    rec.displayName = !pairingPeerName_.empty() ? pairingPeerName_ : "Mac";
    rec.trustedAtEpochSeconds = static_cast<std::int64_t>(epochMs() / 1000);
    rec.host = resolvedHost;
    rec.clipboardEnabled = config_.clipboardEnabled;
    rec.inputAllowed = config_.inputAllowed;
    std::string trustErr;
    if (!trustStore_.trustDirect(rec, &trustErr)) {
        appendLog("保存配对信任冲突", "ERROR", "pairing");
    }
    loadPrimaryFromTrustStore(pairingPeer_);
    if (!resolvedHost.empty()) {
        config_.host = resolvedHost;
        primaryHintAddresses_ = sanitizeHintAddresses({resolvedHost});
    }
    saveConfig();
    syncDiscoveryAdvertisements();
    appendLog("配对已保存", "INFO", "pairing");
    broadcastNetworkMembership();
    updateSnapshot();
}

void Engine::handleControlBody(Link& link, const Bytes& body) {
    if (link.label != "main") return;
    ControlEnvelope envelope;
    try {
        envelope = decodeControl(body);
    } catch (const std::exception& e) {
        appendLog(std::string("控制消息无效: ") + e.what(), "ERROR", "network");
        link.failed = true;
        onLinkFailure(link);
        return;
    }
    if (envelope.tag == 1) {
        if (!envelope.hello || mainHelloReceived_) {
            link.failed = true;
            onLinkFailure(link);
            return;
        }
        const auto& hello = *envelope.hello;
#ifdef _WIN32
        link.systemAudioAvailable = (hello.capabilities & capInput) && hello.receiveMaximum >= 1946 &&
            std::find(hello.extensions.begin(), hello.extensions.end(), systemAudioHello) != hello.extensions.end();
#endif
        link.trendAvailable = (hello.capabilities & capInput) &&
            std::find(hello.extensions.begin(), hello.extensions.end(), trendHello) != hello.extensions.end();
        const auto capabilities = negotiatedCapabilities(hello);
        link.fileDragNegotiated = supportsFileDrag(hello);
        link.negotiateTransfer(hello, capabilities);
        link.layoutPreviewAvailable =
            std::find(hello.extensions.begin(), hello.extensions.end(), layoutPreviewHello) != hello.extensions.end();
        link.groupPauseAvailable = (hello.capabilities & capInput) && (hello.capabilities & capInputEnvironment) &&
            std::find(hello.extensions.begin(), hello.extensions.end(), groupPauseHello) != hello.extensions.end();
        link.screenLinkAvailable = (hello.capabilities & capInput) &&
            std::find(hello.extensions.begin(), hello.extensions.end(), screenLinkHello) != hello.extensions.end();
        if (link.mux.isInitiator()) {
            if (hello.initiator || hello.device != config_.peer || hello.version != 2 ||
                hello.binding != mainBinding_ || (hello.required & ~hello.capabilities) != 0 ||
                (hello.required & capHeartbeat) == 0 || (hello.required & ~capabilities) != 0) {
                appendLog("主会话握手不匹配", "WARN", "network");
                link.failed = true;
                onLinkFailure(link);
                return;
            }
            mainHelloReceived_ = true;
            mainCapabilities_ = capabilities;
            mainPeerReceiveMaximum_ = hello.receiveMaximum;
            if (!mainReadySent_) {
                sendControl(encodeControlReady(mainBinding_, true));
                mainReadySent_ = true;
            }
        } else {
            if (!hello.initiator || hello.device != config_.peer || hello.version != 2 ||
                (hello.required & ~hello.capabilities) != 0 ||
                (hello.required & capHeartbeat) == 0 || (hello.required & ~capabilities) != 0) {
                appendLog("入站主会话握手不匹配", "WARN", "network");
                link.failed = true;
                onLinkFailure(link);
                return;
            }
            mainBinding_ = hello.binding;
            mainHelloReceived_ = true;
            mainCapabilities_ = capabilities;
            mainPeerReceiveMaximum_ = hello.receiveMaximum;
            ControlHello reply;
            reply.device = identity_->deviceId;
            reply.initiator = false;
            reply.binding = mainBinding_;
            reply.version = 2;
            reply.capabilities = localCapabilities;
            reply.required = capHeartbeat;
            reply.receiveMaximum = 2 * 1024 * 1024;
            appendPlatformExtensions(reply, platform_);
            sendControl(encodeControlHello(reply));
            if (!mainReadySent_) {
                sendControl(encodeControlReady(mainBinding_, true));
                mainReadySent_ = true;
            }
        }
        appendLog("主会话能力: " + std::to_string(mainCapabilities_));
        if (mainReadyReceived_) activateMain();
        return;
    }
    if (envelope.binding != mainBinding_) {
        appendLog("控制消息绑定不匹配", "WARN", "network");
        link.failed = true;
        onLinkFailure(link);
        return;
    }
    switch (envelope.tag) {
        case 2:
            if (!envelope.readyTrusted || !*envelope.readyTrusted) {
                appendLog("对端未确认可信", "WARN", "network");
                link.failed = true;
                onLinkFailure(link);
                return;
            }
            mainReadyReceived_ = true;
            if (mainHelloReceived_) activateMain();
            break;
        case 3:
            try {
                sendControl(encodeControlPong(mainBinding_, envelope.nonce));
            } catch (...) {
            }
            break;
        case 4:
            if (pendingHeartbeat_ != 0 && envelope.nonce == pendingHeartbeat_) {
                pingRttMs_ = static_cast<std::int64_t>(nowMs() - pendingHeartbeatAt_);
                ++pingSamples_;
                recordTrend(link, pingRttMs_, false);
                pendingHeartbeat_ = 0;
            }
            break;
        case 6: {
            if (!mainActive_ || (mainCapabilities_ & capClipboard) == 0) {
                appendLog("忽略未协商的剪贴板消息");
                return;
            }
            try {
                auto message = decodeClipboardMessage(envelope.payload);
                receiveClipboard(message);
            } catch (const std::exception&) {
                appendLog("忽略无法解析的剪贴板消息（前向兼容）", "WARN", "clipboard");
            }
            break;
        }
        case 7: {
            if (!mainActive_ || (mainCapabilities_ & capInput) == 0) {
                appendLog("忽略未协商的输入租约消息", "WARN", "input");
                return;
            }
            try {
                auto message = decodeInputLease(envelope.payload);
                handleLease(link, message);
            } catch (const std::exception& e) {
                appendLog(std::string("忽略无法解析的租约消息（前向兼容）: ") + e.what(), "WARN", "input");
            }
            break;
        }
        case 8:
            if (supportsTransfer()) handleBulkControl(link, envelope.payload);
            break;
        case 9:
            if (supportsTransfer()) {
                if (meshOffer_ && config_.peer == meshOffer_->peer && mainBinding_ == meshOffer_->binding &&
                    meshOffer_->offer.withdraw == envelope.payload) {
                    meshOffer_.reset();
                    snapshotDirty_ = true;
                    break;
                }
                syncShelfParticipation();
                if (!handleFileDrag(envelope.payload) && !handleClipboardFiles(envelope.payload) &&
                    !shelf_.onControl(envelope.payload))
                    transfer_.onControl(std::move(envelope.payload));
            }
            break;
        case 16: {
            if (!mainActive_ || (mainCapabilities_ & capNetworkMembership) == 0) {
                appendLog("忽略未协商的网络成员消息");
                return;
            }
            handleNetworkMembershipMessage(
                config_.peer, config_.peerName.empty() ? "Mac" : config_.peerName, envelope.payload);
            break;
        }
        case systemAudioTag:
            if (mainActive_) receiveSystemAudio(link, envelope);
            break;
        case trendTag:
            if (mainActive_ && link.trendAvailable && envelope.binding == link.inputBinding && envelope.payload.size() == 2) {
                recordTrend(link, envelope.payload[0] | (envelope.payload[1] << 8), true);
            }
            break;
        case groupPauseTag:
            if (mainActive_ && link.groupPauseAvailable && envelope.binding == link.inputBinding &&
                envelope.payload.size() == 1 && envelope.payload.front() == 1) pauseInputGroup(&link);
            break;
        case screenActionTag:
            if (mainActive_) receiveScreenAction(link, envelope);
            break;
        case 17: {
            if (!mainActive_ || (mainCapabilities_ & capClipboardCollections) == 0 ||
                !canSyncCollections(config_.peer)) {
                break;
            }
            handleCollectionSyncMessage(
                link, mainBinding_, mainPeerReceiveMaximum_, primaryCollectionSync_, config_.peer,
                config_.peerName.empty() ? "Mac" : config_.peerName, envelope.payload, nowMs());
            break;
        }
        default:
            if (!mainActive_) {
                appendLog("未激活主会话收到业务帧，关闭连接", "WARN", "network");
                link.failed = true;
                onLinkFailure(link);
                return;
            }
            break;
    }
}

void Engine::activateMain() {
    if (mainActive_ || !mainHelloReceived_ || !mainReadyReceived_ || !mainReadySent_) return;
    mainActive_ = true;
    manuallyDisconnected_.erase(config_.peer);
    primaryLastSentMembership_.clear();
    if (mainLink_ && !mainLink_->host.empty()) {
        config_.host = mainLink_->host;
        std::vector<std::string> hints = {mainLink_->host};
        hints.insert(hints.end(), primaryHintAddresses_.begin(), primaryHintAddresses_.end());
        primaryHintAddresses_ = sanitizeHintAddresses(hints);
        saveConfig();
    }
    if (supportsTransfer()) {
        transfer_.connect(mainBinding_, mainLink_->revealNegotiated);
        clipboardFiles_.connect(mainBinding_);
        dragFiles_.connect(mainBinding_);
        announceClipboardFiles();
    }
    setPhase(EnginePhase::active,
             "已连接 " + (config_.peerName.empty() ? "Mac" : config_.peerName));
    appendLog("主会话激活 handshakeMs=" + std::to_string(nowMs() - phaseStarted_) +
              " capabilities=" + std::to_string(mainCapabilities_), "INFO", "network");
    phaseStarted_ = nowMs();
    lastHeartbeat_ = nowMs();
    roleMachine_.configure(
        deviceIdFingerprint(identity_->deviceId),
        deviceIdFingerprint(config_.peer),
        config_.localControllerEnabled,
        config_.localClaimedAtMs > 0 ? std::optional<std::uint64_t>(config_.localClaimedAtMs) : std::nullopt);
    if (localAddresses_.empty()) {
        localAddresses_ = discovery_.localInterfaces();
        lastInterfacePoll_ = nowMs();
    }
    refreshWifiSsid(nowMs(), true, false);
    syncPeerLinkContext();
    if (mainCapabilities_ & capInput) {
        startInputLink(*mainLink_, mainBinding_);
        broadcastControllerPresence(true);
        requestPeerWallpapers();
    }
    if (mainLink_ && mainLink_->mux.isInitiator() && (mainCapabilities_ & capRemoteView) != 0) {
        openLinkRemoteView(*mainLink_, mainBinding_);
    }
    clipboardSerialSeen_ = platform_.clipboardSerial();
    resetClipboardRetry();
    clipboardSuppressedUntil_ = 0;
    lastOfferedHash_.clear();
    peerTargets_.clear();
    // A reconnect to another peer must not cancel an ongoing pairing.
    if (pairCommitted_ && config_.peer == pairingPeer_) {
        pairingAsAcceptor_ = false;
        pendingPairRequest_.reset();
        pairingListener_.close();
        pinnedListener_.close();
        closeLink(pinnedLink_, "main active");
        closeLink(initialLink_, "main active");
    }
    mainListener_.close();
    syncDiscoveryAdvertisements();
    peerTopology_ = 0;
    controllerLeaseId_ = Uuid{};
    controllerRequesting_ = false;
    controllerCapturing_ = false;
    pendingCrossEntry_.reset();
    broadcastNetworkMembership();
    primaryCollectionSync_.reset();
    if (canSyncCollections(config_.peer) && (mainCapabilities_ & capClipboardCollections) != 0 && mainLink_) {
        pollCollectionSyncPeer(*mainLink_, mainBinding_, mainPeerReceiveMaximum_,
                               primaryCollectionSync_, nowMs(), true);
    }
    rebuildScreenLayout();
    syncEdgeMonitor();
}

void Engine::startInputLink(Link& link, const Binding& binding) {
    link.inputBinding = binding;
    if (link.mux.isInitiator()) {
        try {
            if (!link.inputId) link.inputId = link.mux.open(Channel::inputControl);
            if (!link.motionId) link.motionId = link.mux.open(Channel::motion);
        } catch (const std::exception& error) {
            appendLog(std::string("打开输入通道失败: ") + error.what(), "ERROR", "input");
            return;
        }
    }
    announceTargets(link);
}

void Engine::announceTargets(Link& link) {
    std::vector<DisplayDescriptor> displays;
    try {
        displays = platform_.displays();
    } catch (...) {
    }
    if (displays.empty()) {
        appendLog("没有可用显示器，无法声明输入目标", "WARN", "input");
        return;
    }
    const double fallbackScale = platform_.displayScale();
    if (std::isfinite(fallbackScale) && fallbackScale >= 0.5 && fallbackScale <= 6.0) {
        localDisplayScale_ = fallbackScale;
    }
    std::vector<DisplayDescriptor> logicalDisplays;
    logicalDisplays.reserve(displays.size());
    std::string summary;
    for (const auto& d : displays) {
        auto ld = toLogicalDisplay(d, localDisplayScale_);
        if (!summary.empty()) summary += ", ";
        summary += std::to_string(static_cast<int>(std::lround(ld.width))) + "×" +
                   std::to_string(static_cast<int>(std::lround(ld.height))) + " pt";
        logicalDisplays.push_back(std::move(ld));
    }
    InputLeaseMessage message;
    message.kind = LeaseKind::targets;
    if (link.localTopology) link.resetLayoutSession();
    message.generation = ++link.localTopology;
    message.displays = std::move(logicalDisplays);
    try {
        sendControlOnLink(link, encodeControlInputLease(link.inputBinding, encodeInputLease(message)));
        appendLog("已声明本机显示器（" + std::to_string(message.displays.size()) + " 台 · " +
                  summary + "） topology=" + std::to_string(message.generation), "INFO", "input");
    } catch (const std::exception& e) {
        appendLog(std::string("声明显示器失败: ") + e.what(), "ERROR", "input");
    }
}

void Engine::handleLease(Link& link, const InputLeaseMessage& message) {
    const auto respond = [&](const InputLeaseMessage& reply) {
        sendControlOnLink(link, encodeControlInputLease(link.inputBinding, encodeInputLease(reply)));
    };
    const bool ownsLease = lease_ && lease_->peer == link.peerId && lease_->binding == link.inputBinding;
    switch (message.kind) {
        case LeaseKind::request: {
            refreshGameActivity();
            if (lease_ && nowMs() >= lease_->expiresAt) revokeLease(1);
            if (gameActive_ || (lease_ && nowMs() < lease_->expiresAt)) {
                InputLeaseMessage denied = message;
                denied.kind = LeaseKind::denied;
                denied.reason = 2;  // busy
                respond(denied);
                appendLog("拒绝远程控制请求 reason=target-busy", "WARN", "input");
                return;
            }
            if (controllerCapturing_ || controllerRequesting_) {
                InputLeaseMessage denied = message;
                denied.kind = LeaseKind::denied;
                denied.reason = 2;  // busy (this side is currently controlling the peer)
                respond(denied);
                appendLog("拒绝远程控制请求 reason=controller-busy", "WARN", "input");
                return;
            }
            roleMachine_.tick(nowMs(), mainActive_, false);
            const bool allowed = link.isMesh
                ? roleMachine_.allowsMeshController(deviceIdFingerprint(link.peerId))
                : roleMachine_.shouldAllowIncomingControl(mainActive_, (mainCapabilities_ & capInputEnvironment) != 0);
            if (sessionLocked_ || config_.inputEmergencyPaused || !allowed) {
                InputLeaseMessage denied = message;
                denied.kind = LeaseKind::denied;
                denied.reason = 1;  // permissionDenied
                respond(denied);
                appendLog("拒绝远程控制请求：当前角色不允许被控", "WARN", "input");
                return;
            }
            const auto displays = platform_.displays();
            const auto found = std::find_if(displays.begin(), displays.end(),
                                            [&](const DisplayDescriptor& d) {
                                                return d.id == message.displayId;
                                            });
            if (found == displays.end() || !link.localTopology || message.topologyGeneration != link.localTopology) {
                InputLeaseMessage denied = message;
                denied.kind = LeaseKind::denied;
                denied.reason = 3;  // wrongTarget
                respond(denied);
                appendLog("拒绝远程控制请求 reason=wrong-target requestedTopology=" +
                          std::to_string(message.topologyGeneration) + " localTopology=" +
                          std::to_string(link.localTopology), "WARN", "input");
                return;
            }
            if (!platform_.prepareIncomingInput()) {
                InputLeaseMessage denied = message;
                denied.kind = LeaseKind::denied;
                denied.reason = 1;
                respond(denied);
                appendLog("当前桌面无法接收共享键鼠，已请求亮屏", "WARN", "input");
                return;
            }
            LeaseState lease;
            lease.peer = link.peerId;
            lease.binding = link.inputBinding;
            if (link.isMesh) {
                const auto peer = meshSessions_.find(link.peerId);
                lease.macAux = peer != meshSessions_.end() && (peer->second.capabilities & capInputMacAux);
            } else {
                lease.macAux = (mainCapabilities_ & capInputMacAux) != 0;
            }
            lease.leaseId = randomUuid();
            lease.displayId = message.displayId;
            lease.topology = message.topologyGeneration;
            lease.ttl = message.ttl;
            lease.expiresAt = nowMs() + message.ttl;
            lease_ = lease;
            controlSequence_ = 0;
            motionSequence_ = 0;
            epoch_ = 0;
            motionGate_ = false;
            appliedDx_ = appliedDy_ = appliedScrollX_ = appliedScrollY_ = 0;
            held_.clear();
            futureMotion_.clear();
            InputLeaseMessage granted = message;
            granted.kind = LeaseKind::grant;
            granted.leaseId = lease.leaseId;
            respond(granted);
            appendLog("已进入被控屏幕 role=target ttlMs=" + std::to_string(lease.ttl) +
                      " topology=" + std::to_string(lease.topology) + " mesh=" + std::to_string(link.isMesh) +
                      " size=" + std::to_string(found->width) + "×" + std::to_string(found->height) +
                      " scale=" + std::to_string(found->scale), "INFO", "input");
            break;
        }
        case LeaseKind::renew: {
            if (!ownsLease || message.leaseId != lease_->leaseId) return;
            if (nowMs() >= lease_->expiresAt) {
                revokeLease(1);
                return;
            }
            if (sessionLocked_ || !platform_.inputDesktopAvailable()) {
                appendLog("被控桌面不可用，无法续租", "WARN", "input");
                revokeLease(3);
                return;
            }
            lease_->ttl = message.ttl;
            lease_->expiresAt = nowMs() + message.ttl;
            InputLeaseMessage renewed;
            renewed.kind = LeaseKind::renewed;
            renewed.leaseId = lease_->leaseId;
            renewed.ttl = message.ttl;
            respond(renewed);
            break;
        }
        case LeaseKind::release:
            if (ownsLease && message.leaseId == lease_->leaseId) revokeLease(11);
            break;
        case LeaseKind::targets:
            if (message.generation > link.remoteTopology) {
                if (link.remoteTopology) link.resetLayoutSession();
                link.remoteTopology = message.generation;
                link.remoteDisplays = message.displays;
                if (link.isMesh) {
                    if (auto* record = trustStore_.findTrustedMutable(link.peerId)) {
                        record->cachedPeerDisplays = message.displays;
                        saveConfig();
                    }
                    return;
                }
                peerTopology_ = message.generation;
                peerTargets_ = message.displays;
                config_.cachedPeerDisplays = peerTargets_;
                saveConfig();
                appendLog("Mac 可控制显示器: " +
                          std::to_string(peerTargets_.size()) + " 台 topology=" +
                          std::to_string(peerTopology_), "INFO", "input");
                if (controllerCapturing_) stopControlMac(true, "topology-changed");
                rebuildScreenLayout();
                requestPeerWallpapers();
                syncEdgeMonitor();
            }
            break;
        case LeaseKind::grant:
            if (mainLink_.get() != &link) break;
            refreshGameActivity();
            if (link.gameCancelledRequests.erase(message.requestId) ||
                (!controllerCapturing_ && message.requestId == controllerRequestId_))
                beginControllerGrant(message);
            break;
        case LeaseKind::denied:
            link.gameCancelledRequests.erase(message.requestId);
            if (controllerRequesting_ && message.requestId == controllerRequestId_) {
                controllerRequesting_ = false;
                pendingCrossEntry_.reset();
                appendLog("Mac 拒绝了键鼠控制请求（原因 " +
                          std::to_string(message.reason) + "）", "WARN", "input");
                syncEdgeMonitor();
            }
            break;
        case LeaseKind::renewed:
            if (controllerCapturing_ && message.leaseId == controllerLeaseId_) {
                controllerTtl_ = message.ttl;
                controllerExpiry_ = nowMs() + message.ttl;
                controllerRenewAt_ = nowMs() + std::max<std::uint64_t>(1, message.ttl / 3);
            }
            break;
        case LeaseKind::revoked:
            if (controllerCapturing_ && message.leaseId == controllerLeaseId_) {
                appendLog("Mac 撤回了键鼠控制（原因 " + std::to_string(message.reason) + "）", "WARN", "input");
                stopControlMac(false, "peer-revoked");
            }
            break;
        case LeaseKind::layoutPreview:
            // Bind each preview to the receiving screen topology. A new gesture
            // can replace a released preview, but cannot interrupt a local drag.
            if (&link == mainLink_.get() && canProjectLayout(true) && message.generation == link.localTopology &&
                (!link.projection.localUntil || link.projection.lingering))
                link.projection.inbound = message.payload;
            break;
        case LeaseKind::layoutSync:
            // Keep at most one bounded update per authenticated primary session.
            // The target list and current input operation can still be in flight.
            if (&link == mainLink_.get() && canSyncLayout() && validLayoutRevision(message.generation) &&
                (!link.pendingLayout || message.generation >= link.pendingLayout->generation))
                link.pendingLayout = message;
            break;
        case LeaseKind::displayWallpaper: {
            if (message.displayId.empty()) break;
            std::error_code ec;
            const auto dirPath = toPath(directory_ + "/wallpapers");
            std::filesystem::create_directories(dirPath, ec);
            const std::string safeName = "peer-" + sanitizeWallpaperId(message.displayId) + ".jpg";
            const auto filePath = dirPath / safeName;
            if (message.payload.empty()) {
                std::filesystem::remove(filePath, ec);
                remoteWallpapers_.erase(message.displayId);
            } else {
                const auto tmpPath = dirPath / (safeName + ".tmp");
                std::ofstream out(tmpPath, std::ios::binary | std::ios::trunc);
                if (out) {
                    out.write(reinterpret_cast<const char*>(message.payload.data()),
                              static_cast<std::streamsize>(message.payload.size()));
                    out.flush();
                    out.close();
                    std::filesystem::rename(tmpPath, filePath, ec);
                    if (ec) {
                        std::filesystem::remove(filePath, ec);
                        std::filesystem::rename(tmpPath, filePath, ec);
                    }
                    remoteWallpapers_[message.displayId] = pathUtf8(filePath);
                }
            }
            ++wallpaperRevision_;
            break;
        }
        case LeaseKind::requestWallpapers:
            sendLocalWallpapers();
            break;
        case LeaseKind::controllerPresence:
            link.lastInputPresenceAt = nowMs();
            if (!link.isMesh && link.sharedDeskSsid != message.ssid)
                refreshWifiSsid(link.lastInputPresenceAt, true, true);
            link.sharedDeskSsid = message.ssid;
            if (link.isMesh) {
                const auto* record = trustStore_.findTrusted(link.peerId);
                if (!record) return;
                const auto locality = classifyPeerLinkLocality(peerRemoteAddress(link.tls, link.host), localAddresses_);
                roleMachine_.updateMeshController(deviceIdFingerprint(link.peerId), message, locality,
                                                  record->peerIncludedInLayout, nowMs());
            } else {
                syncPeerLinkContext();
                roleMachine_.onPeerPresence(message.isController, message.claimedAtMs,
                                            message.receiverPaused, nowMs(), message.ssid);
            }
            roleMachine_.tick(nowMs(), mainActive_, lease_.has_value());
            if ((controllerCapturing_ || controllerRequesting_) &&
                roleMachine_.roleState(mainActive_, lease_.has_value()) !=
                    InputRoleState::activeController) {
                stopControlMac(true, "peer-presence");
            }
            syncEdgeMonitor();
            break;
        case LeaseKind::controllerSelection:
            syncPeerLinkContext();
            roleMachine_.onPeerSelection(deviceIdFingerprint(message.selectedController), epochMs(),
                                         message.ssid);
            roleMachine_.tick(nowMs(), mainActive_, lease_.has_value());
            if ((controllerCapturing_ || controllerRequesting_) &&
                roleMachine_.roleState(mainActive_, lease_.has_value()) !=
                    InputRoleState::activeController) {
                stopControlMac(true, "controller-selection");
            }
            broadcastControllerPresence(true);
            syncEdgeMonitor();
            break;
        case LeaseKind::forgetControllerEnvironment:
            break;
        default:
            break;
    }
}

void Engine::handleInputBody(Link& link, Channel channel, const Bytes& body) {
    if (!lease_ || link.failed || lease_->peer != link.peerId || lease_->binding != link.inputBinding) return;
    noteRealtime();
    auto packet = decodeInputPacket(body, channel == Channel::motion, lease_->binding, lease_->leaseId);
    if (!packet) return;  // late packet for a retired lease
    if (nowMs() >= lease_->expiresAt) {
        revokeLease(1);
        return;
    }
    handleIncomingPacket(*packet);
}

void Engine::handleIncomingPacket(const InputPacket& packet) {
    // A cancelled OLE operation must not leave a live stream of cursor moves
    // or a trailing button-up aimed at the window underneath it.
    if (dragButton_ && (!fileDrag_ || fileDrag_->job->done || platform_.leftButtonHeld()))
        return revokeLease(10);

    auto settle = [&](const MotionSample& sample, InjectionBatch& batch, bool anchored = false) {
        // The final sample and absolute anchor describe one endpoint. Position
        // once before any pending scroll or button, even if motion was lost.
        if (anchored) {
            InjectionEvent anchor;
            anchor.kind = InjectionEvent::Kind::anchor;
            anchor.x = packet.anchorX;
            anchor.y = packet.anchorY;
            batch.events.push_back(anchor);
        }
        if (sample.sequence == 0 || sample.sequence <= motionSequence_) return;
        const double dx = sample.dx - appliedDx_;
        const double dy = sample.dy - appliedDy_;
        const double sx = sample.scrollX - appliedScrollX_;
        const double sy = sample.scrollY - appliedScrollY_;
        if (!anchored && (dx != 0 || dy != 0)) {
            InjectionEvent event;
            event.kind = InjectionEvent::Kind::move;
            event.x = dx;
            event.y = dy;
            batch.events.push_back(event);
        }
        if (sx != 0 || sy != 0) {
            InjectionEvent event;
            event.kind = InjectionEvent::Kind::scrollContinuous;
            event.x = sx;
            event.y = sy;
            batch.events.push_back(event);
        }
        appliedDx_ = sample.dx;
        appliedDy_ = sample.dy;
        appliedScrollX_ = sample.scrollX;
        appliedScrollY_ = sample.scrollY;
        motionSequence_ = sample.sequence;
    };
    auto flushFuture = [&](InjectionBatch& batch) {
        auto future = futureMotion_.find(epoch_);
        if (future == futureMotion_.end()) return;
        auto sample = future->second.first;
        futureMotion_.erase(future);
        settle(sample, batch);
    };
    auto commit = [&](InjectionBatch& batch) {
        if (!lease_ || !lease_->macAux) {
            std::erase_if(batch.events, [](const InjectionEvent& event) {
                return event.control.type == InputControl::Type::key && event.control.page == macAuxPage;
            });
        }
        if (batch.events.empty()) return;
        try {
            platform_.applyInput(batch);
        } catch (const std::exception& e) {
            appendLog(std::string("本地输入注入失败: ") + e.what(), "ERROR", "input");
            revokeLease(4);  // agentDied
        }
    };

    if (packet.isMotion) {
        if (packet.motion.epoch < epoch_ || packet.motion.sequence <= motionSequence_) return;
        if (packet.motion.epoch == epoch_ && motionGate_) {
            InjectionBatch batch;
            batch.displayId = lease_ ? lease_->displayId : "";
            settle(packet.motion, batch);
            commit(batch);
            return;
        }
        if (packet.motion.epoch > epoch_) {
            auto existing = futureMotion_.find(packet.motion.epoch);
            if (existing == futureMotion_.end() ||
                packet.motion.sequence > existing->second.first.sequence) {
                futureMotion_[packet.motion.epoch] = {packet.motion, nowMs()};
            }
            if (futureMotion_.size() > 64) revokeLease(9);
        }
        return;
    }

    if (packet.controlSequence <= controlSequence_) {
        revokeLease(9);
        return;
    }
    switch (packet.reliableKind) {
        case ReliableKind::enter: {
            // Both senders reserve a held left button at entry for a file drag.
            // Reject an unmatched entry before its anchor or buffered motion
            // reaches the desktop. Ordinary clicks arrive later as transitions.
            const auto left = InputControl::mouseButton(0);
            const bool carriesLeft = std::find(packet.held.begin(), packet.held.end(), left) != packet.held.end();
            const bool dragEntry = carriesLeft && packet.held.size() == 1 && !motionGate_ &&
                packet.controlSequence == 1 && packet.epoch == 1 &&
                fileDrag_ && fileDrag_->role == FileDrag::Role::target && !fileDrag_->entered &&
                nowMs() - fileDrag_->activity <= fileDragEntryTimeoutMs && mainLink_ && lease_ &&
                lease_->peer == mainLink_->peerId && lease_->binding == mainBinding_ &&
                fileDragAllowed() && !platform_.leftButtonHeld();
            if (dragButton_ || (carriesLeft && !dragEntry)) {
                appendLog("文件拖拽未就绪，已取消跨屏", "WARN", "input");
                return revokeLease(10);
            }
            controlSequence_ = packet.controlSequence;
            epoch_ = packet.epoch;
            motionGate_ = true;
            appliedDx_ = appliedDy_ = appliedScrollX_ = appliedScrollY_ = 0;
            InjectionBatch batch;
            batch.displayId = lease_ ? lease_->displayId : "";
            InjectionEvent anchor;
            anchor.kind = InjectionEvent::Kind::anchor;
            anchor.x = packet.anchorX;
            anchor.y = packet.anchorY;
            batch.events.push_back(anchor);
            std::vector<InputControl> held = packet.held;
            std::sort(held.begin(), held.end(), [](const auto& a, const auto& b) {
                if (a.modifier() != b.modifier()) return a.modifier();
                return a.sortKey() < b.sortKey();
            });
            held_.clear();
            for (const auto& control : held) {
                InjectionEvent event;
                event.kind = control.type == InputControl::Type::key
                                 ? InjectionEvent::Kind::keyDown
                                 : InjectionEvent::Kind::buttonDown;
                event.control = control;
                // OLE owns the button until release, so do not click through
                // to a random window at the entry point.
                if (!dragEntry) batch.events.push_back(event);
                held_.insert(control);
            }
            flushFuture(batch);
            commit(batch);
            if (dragEntry && lease_ && fileDrag_) {
                dragButton_ = true;
                fileDrag_->entered = true;
                if (!platform_.startFileDrag(fileDrag_->job, false)) {
                    endFileDrag(3);
                    revokeLease(4);
                }
            }
            break;
        }
        case ReliableKind::transition: {
            controlSequence_ = packet.controlSequence;
            InjectionBatch batch;
            batch.displayId = lease_ ? lease_->displayId : "";
            settle(packet.finalSample, batch, true);
            InjectionEvent semantic;
            semantic.control = packet.semantic.control;
            switch (packet.semantic.kind) {
                case SemanticKind::press:
                    semantic.kind = packet.semantic.control.type == InputControl::Type::key
                                        ? InjectionEvent::Kind::keyDown
                                        : InjectionEvent::Kind::buttonDown;
                    break;
                case SemanticKind::release:
                    semantic.kind = packet.semantic.control.type == InputControl::Type::key
                                        ? InjectionEvent::Kind::keyUp
                                        : InjectionEvent::Kind::buttonUp;
                    break;
                case SemanticKind::repeat:
                    semantic.kind = InjectionEvent::Kind::keyRepeat;
                    break;
                case SemanticKind::discreteScroll:
                    semantic.kind = InjectionEvent::Kind::scrollDiscrete;
                    semantic.x = packet.semantic.x;
                    semantic.y = packet.semantic.y;
                    break;
                default:
                    break;
            }
            const bool dragControl = dragButton_ && semantic.control == InputControl::mouseButton(0);
            const bool dragRelease = dragControl && packet.semantic.kind == SemanticKind::release;
            if (dragControl) {
                // OLE owns this button, including duplicate presses.
                if (dragRelease) dragButton_ = false;
            } else if (packet.semantic.kind == SemanticKind::trackpad) {
                for (const auto& event : trackpadInjections(packet.semantic.trackpad, held_, trackpadZoom_))
                    batch.events.push_back(event);
            } else {
                batch.events.push_back(semantic);
            }
            if (packet.semantic.kind == SemanticKind::press)
                held_.insert(packet.semantic.control);
            else if (packet.semantic.kind == SemanticKind::release)
                held_.erase(packet.semantic.control);
            epoch_ = packet.nextEpoch;
            appliedDx_ = appliedDy_ = appliedScrollX_ = appliedScrollY_ = 0;
            flushFuture(batch);
            commit(batch);
            if (dragRelease && fileDrag_ && fileDrag_->role == FileDrag::Role::target) {
                fileDrag_->released = true;
                fileDrag_->job->released = true;
                platform_.wakeFileDrag();
            }
            break;
        }
        case ReliableKind::snapshot:
            controlSequence_ = packet.controlSequence;
            if (packet.finalSample.sequence > motionSequence_) {
                InjectionBatch batch;
                batch.displayId = lease_ ? lease_->displayId : "";
                settle(packet.finalSample, batch);
                commit(batch);
            }
            break;
        case ReliableKind::leave: {
            controlSequence_ = packet.controlSequence;
            InjectionBatch batch;
            batch.displayId = lease_ ? lease_->displayId : "";
            settle(packet.finalSample, batch, true);
            commit(batch);
            revokeLease(11);
            break;
        }
        case ReliableKind::reset:
            controlSequence_ = packet.controlSequence;
            revokeLease(10);
            break;
    }
}

void Engine::revokeLease(std::uint8_t reason) {
    if (!lease_) return;
    if (fileDrag_ && fileDrag_->role == FileDrag::Role::target && !fileDrag_->released) endFileDrag(1);
    dragButton_ = false;
    const auto owner = *lease_;
    const auto heldCount = held_.size();
    const auto buffered = futureMotion_.size();
    lease_.reset();
    held_.clear();
    motionGate_ = false;
    futureMotion_.clear();
    platform_.releaseInput();
    InputLeaseMessage revoked;
    revoked.kind = LeaseKind::revoked;
    revoked.leaseId = owner.leaseId;
    revoked.reason = reason;
    try {
        auto* link = mainLink_.get();
        if (auto found = meshSessions_.find(owner.peer); found != meshSessions_.end()) link = found->second.link.get();
        if (link && !link->failed && link->peerId == owner.peer && link->inputBinding == owner.binding) {
            sendControlOnLink(*link, encodeControlInputLease(owner.binding, encodeInputLease(revoked)));
        }
    } catch (...) {
    }
    static constexpr const char* reasons[]{"未知", "租约到期", "连接断开", "权限撤销", "输入代理异常", "紧急停止",
        "路径变化", "屏幕布局变化", "队列溢出", "协议异常", "重置", "移回本机", "时钟回退", "安全输入"};
    appendLog(std::string("远程键鼠已释放：") + (reason < std::size(reasons) ? reasons[reason] : "未知") +
              " role=target reason=" + std::to_string(reason) + " ttlMs=" + std::to_string(owner.ttl) +
              " held=" + std::to_string(heldCount) + " bufferedMotion=" + std::to_string(buffered),
              reason == 11 ? "INFO" : "WARN", "input");
}

ClipboardFingerprint Engine::fingerprintClipboard(const std::map<std::string, Bytes>& formats) {
    Bytes pixelHash;
    ImageShiftSignature shift;
    if (auto png = formats.find("public.png"); png != formats.end() && !png->second.empty()) {
        pixelHash = platform_.imagePixelHash(png->second, &shift);
    } else if (auto tiff = formats.find("public.tiff");
               tiff != formats.end() && !tiff->second.empty()) {
        pixelHash = platform_.imagePixelHash(tiff->second, &shift);
    }
    auto fingerprint = computeClipboardFingerprint(formats, pixelHash);
    fingerprint.imageShift = std::move(shift);
    return fingerprint;
}

bool Engine::canSendClipboard(const DeviceId& peer) const {
    const auto* rec = trustStore_.findTrusted(peer);
    return config_.clipboardEnabled && rec && rec->clipboardSend;
}

bool Engine::canReceiveClipboard(const DeviceId& peer) const {
    const auto* rec = trustStore_.findTrusted(peer);
    return config_.clipboardEnabled && rec && rec->clipboardReceive;
}

// The collection protocol exchanges and merges both peers' digests and entries.
bool Engine::canSyncCollections(const DeviceId& peer) const {
    return canSendClipboard(peer) && canReceiveClipboard(peer);
}

bool Engine::anyClipboardPeerReady() const {
    if (mainActive_ && mainLink_ && (mainCapabilities_ & capClipboard) != 0 && canSendClipboard(config_.peer)) return true;
    for (const auto& [_, s] : meshSessions_) {
        if (s.active && s.link && (s.capabilities & capClipboard) != 0 && canSendClipboard(s.peerId)) return true;
    }
    return false;
}

void Engine::clipboardNotice(std::string message) {
    appendLog(message, "INFO", "clipboard");
    std::lock_guard lock(snapshotMutex_);
    snapshot_.clipboardNotice = std::move(message);
    ++snapshot_.clipboardNoticeRevision;
}

bool Engine::clipboardFilesAllowed() const {
    return config_.clipboardEnabled && config_.clipboardFilesEnabled && peerClipboardFiles_ &&
           transferLinkNegotiated() && (mainCapabilities_ & capClipboardFiles) && (mainCapabilities_ & capClipboard);
}

void Engine::cancelClipboardFiles() {
    clipboardFiles_.cancel();
    if (!clipboardFilesPending_.empty()) {
        std::error_code ignored;
        std::filesystem::remove_all(clipboardFilesPending_, ignored);
        clipboardFilesPending_.clear();
    }
}

void Engine::announceClipboardFiles() {
    const bool enabled = config_.clipboardFilesEnabled && (canSendClipboard(config_.peer) || canReceiveClipboard(config_.peer));
    if (!enabled) cancelClipboardFiles();
    if (!transferLinkNegotiated() || !(mainCapabilities_ & capClipboardFiles) || !(mainCapabilities_ & capClipboard)) return;
    Bytes announcement;
    append(announcement, std::string_view("DF2XFER1"));
    announcement.push_back(5);
    announcement.push_back(enabled ? 1 : 0);
    try { transferCallbacks_.sendControl(announcement); }
    catch (const std::exception&) { appendLog("无法发送文件剪贴板状态", "WARN", "clipboard"); }
}

bool Engine::fileDragAllowed() const {
    return !sessionLocked_ && !config_.inputEmergencyPaused && transferLinkNegotiated() && mainLink_ && mainLink_->fileDragNegotiated &&
           (mainCapabilities_ & capInput) && roleMachine_.peerIsSameDesk() &&
           roleMachine_.peerLocality() != PeerLinkLocality::remoteTunnel;
}

FileTransferCallbacks Engine::dragCallbacks() {
    auto callbacks = transferCallbacks_;
    callbacks.sendControl = [this](const Bytes& payload) {
        if (payload.size() <= 9 || payload[8] != 1) return transferCallbacks_.sendControl(payload);
        if (!fileDrag_ || fileDrag_->role != FileDrag::Role::source || !fileDrag_->entered) return false;
        auto offer = payload;
        offer[8] = 13;
        offer.insert(offer.begin() + 9, fileDrag_->id.begin(), fileDrag_->id.end());
        return transferCallbacks_.sendControl(offer);
    };
    return callbacks;
}

void Engine::sendDragEnd(const Uuid& id, std::uint8_t reason) {
    Bytes packet;
    append(packet, std::string_view{"DF2XFER1"});
    packet.push_back(14);
    append(packet, id);
    packet.push_back(reason);
    transferCallbacks_.sendControl(packet);
}

void Engine::endFileDrag(std::uint8_t reason, bool notify) {
    if (!fileDrag_) return;
    auto drag = std::move(*fileDrag_);
    fileDrag_.reset();
    if (!drag.job->done) {
        drag.job->cancelled = true;
        if (drag.entered && drag.role == FileDrag::Role::target) platform_.wakeFileDrag();
    }
    if (drag.role == FileDrag::Role::probe) return;
    if (notify && supportsTransfer()) sendDragEnd(drag.id, reason);
    dragFiles_.cancel();
    if (!drag.stage.empty() && reason != 2) {
        std::error_code ignored;
        std::filesystem::remove_all(drag.stage, ignored);
    }
    if (drag.role == FileDrag::Role::source && !drag.entered && controllerRequesting_)
        stopControlMac(false, "drag-cancelled");
}

bool Engine::handleFileDrag(const Bytes& payload) {
    if (payload.size() < 9 || std::memcmp(payload.data(), "DF2XFER1", 8)) return false;
    const auto tag = payload[8];
    if (tag == 2 || tag == 3) {
        const auto id = dragFiles_.snapshot().offerId;
        if (!fileDrag_ || payload.size() < 25 || id == Uuid{} ||
            !std::equal(id.begin(), id.end(), payload.begin() + 9)) return false;
        dragFiles_.onControl(payload);
        return true;
    }
    if (tag < 12 || tag > 14) return false;
    if (!fileDragAllowed() || payload.size() < 26) return true;
    Reader reader(std::span<const std::uint8_t>(payload).subspan(9));
    const auto id = reader.uuid();
    if (tag == 12) {
        if (gameActive_ || fileDragActive() || lease_ || controllerCapturing_ || controllerRequesting_ ||
            !roleMachine_.shouldAllowIncomingControl(mainActive_, (mainCapabilities_ & capInputEnvironment) != 0)) {
            sendDragEnd(id, 1);
            return true;
        }
        try {
            FileDrag drag;
            drag.role = FileDrag::Role::target;
            drag.id = id;
            drag.activity = nowMs();
            const auto count = reader.byte();
            if (!count || count > 16) throw WireError("invalid drag count");
            for (unsigned i = 0; i < count; ++i) {
                const auto kind = reader.byte();
                reader.u64(); // Advisory size. Only the authenticated manifest is authoritative.
                const auto name = reader.text(reader.byte());
                if (kind > 1 || name.empty() || !drag.roots.emplace(name, kind != 0).second)
                    throw WireError("invalid drag item");
            }
            reader.end();
            fileDrag_ = std::move(drag);
        } catch (const WireError&) { sendDragEnd(id, 3); }
    } else if (fileDrag_ && fileDrag_->id == id) {
        if (tag == 14) {
            if (reader.remaining() == 1) endFileDrag(1, false);
        } else if (fileDrag_->role == FileDrag::Role::target && !fileDrag_->offered) {
            // A manifest may race the lease grant. Keep it inert until the
            // authenticated Enter for this main peer carries the held button.
            auto offer = payload;
            offer.erase(offer.begin() + 9, offer.begin() + 25);
            offer[8] = 1;
            dragFiles_.onControl(std::move(offer), false, &fileDrag_->roots);
            if (dragFiles_.phase() != FileTransferPhase::offered) endFileDrag(3);
            else fileDrag_->offered = true;
        }
    }
    return true;
}

void Engine::tickFileDrag(std::uint64_t now) {
    if (!fileDrag_) return;
    auto& drag = *fileDrag_;
    auto& job = *drag.job;
    if (!fileDragAllowed()) return endFileDrag(1);
    if (drag.role == FileDrag::Role::probe) {
        if (now - drag.activity > 600 || !config_.shareLocalMouse || !screenCrossingEnabled_ || !config_.peerIncludedInLayout ||
            controllerRequesting_ || controllerCapturing_ || lease_ || !platform_.leftButtonHeld() ||
            roleMachine_.peerReceiverPaused()) return endFileDrag(1);
        if (!job.done) return;
        // A window move or text selection must never take the desk away from a peer.
        if (job.paths.empty() || job.summary.empty() || !claimForCrossing() || !fileDrag_) return endFileDrag(1);
        drag.id = randomUuid();
        Bytes begin;
        append(begin, std::string_view{"DF2XFER1"});
        begin.push_back(12);
        append(begin, drag.id);
        append(begin, job.summary);
        if (!transferCallbacks_.sendControl(begin)) return endFileDrag(3);
        drag.role = FileDrag::Role::source;
        startControlMac(drag.edge.targetDisplayId, std::make_pair(drag.edge.entryX, drag.edge.entryY));
        if (!controllerRequesting_) endFileDrag(1);
        return;
    }
    if (!drag.entered) {
        if (now - drag.activity > fileDragEntryTimeoutMs ||
            (drag.role == FileDrag::Role::source && (!controllerRequesting_ || !platform_.leftButtonHeld())))
            endFileDrag(1);
        return;
    }
    if (drag.role == FileDrag::Role::target && drag.offered && drag.stage.empty()) {
        try {
            const auto cache = toPath(directory_) / "FileDrags";
            std::filesystem::create_directories(cache);
            // Shell applications can read paths asynchronously after returning
            // from Drop. Keep successful copies briefly, separate from the shelf.
            const auto expired = std::filesystem::file_time_type::clock::now() - std::chrono::hours(24);
            for (const auto& entry : std::filesystem::directory_iterator(cache)) {
                if (!entry.is_symlink() && entry.is_directory() && parseUuid(pathUtf8(entry.path().filename())) &&
                    entry.last_write_time() < expired) {
                    std::error_code ignored;
                    std::filesystem::remove_all(entry.path(), ignored);
                }
            }
            const auto directory = cache / uuidString(randomUuid());
            if (!std::filesystem::create_directory(directory)) return endFileDrag(3);
            drag.stage = directory;
            if (!dragFiles_.acceptToDownloads(directory)) return endFileDrag(3);
        } catch (const std::exception&) { return endFileDrag(3); }
    }
    dragFiles_.tick(now);
    const auto state = dragFiles_.snapshot();
    if (state.phase == FileTransferPhase::failed || state.phase == FileTransferPhase::declined) {
        if (drag.offered || drag.role == FileDrag::Role::source) return endFileDrag(3);
    }
    if (state.transferredBytes != drag.progress) {
        drag.progress = state.transferredBytes;
        drag.activity = now;
    }
    if (now - drag.activity > 60000) return endFileDrag(4);
    if (drag.role != FileDrag::Role::target) return;
    if (!drag.stage.empty() && state.phase == FileTransferPhase::completed && !job.ready) {
        try {
            for (const auto& item : std::filesystem::directory_iterator(drag.stage))
                job.paths.push_back(item.path());
            if (job.paths.size() != drag.roots.size()) return endFileDrag(3);
            job.ready = true;
            platform_.wakeFileDrag();
        } catch (const std::exception&) { return endFileDrag(3); }
    }
    if (job.done) endFileDrag(job.dropped && job.ready ? 2 : 1);
}

bool Engine::handleClipboardFiles(const Bytes& payload) {
    if (payload.size() < 9 || std::memcmp(payload.data(), "DF2XFER1", 8) != 0) return false;
    const auto tag = payload[8];
    if (tag == 5) {
        if (payload.size() != 10 || payload[9] > 1 || !(mainCapabilities_ & capClipboardFiles)) return true;
        peerClipboardFiles_ = payload[9] != 0;
        if (!peerClipboardFiles_) cancelClipboardFiles();
        return true;
    }
    if (tag == 2 || tag == 3) {
        const auto id = clipboardFiles_.snapshot().offerId;
        if (payload.size() < 25 || id == Uuid{} || !std::equal(id.begin(), id.end(), payload.begin() + 9)) return false;
        clipboardFiles_.onControl(payload);
        return true;
    }
    if (tag != 4) return false;
    if (!clipboardFilesAllowed() || !canReceiveClipboard(config_.peer)) return true;
    // Do not let a previous, unrequested copy block the other direction for five minutes.
    if (clipboardFiles_.snapshot().phase == FileTransferPhase::waitingForPeer) cancelClipboardFiles();
    // Reuse the transfer manifest validator, never publish remote paths directly.
    auto offer = payload;
    offer[8] = 1;
    clipboardFiles_.onControl(std::move(offer));
    const auto state = clipboardFiles_.snapshot();
    if (state.phase != FileTransferPhase::offered) return true;
    try {
        clipboardFilesSerial_ = platform_.clipboardSerial();
        const auto cache = toPath(directory_) / "ClipboardFiles";
        std::filesystem::create_directories(cache);
        constexpr std::uintmax_t limit = 1024ULL * 1024 * 1024;
        auto bytes = state.totalBytes;
        std::size_t count = 0;
        const auto expired = std::filesystem::file_time_type::clock::now() - std::chrono::hours(24);
        const bool canPrune = !platform_.clipboardContainsFiles();
        for (const auto& entry : std::filesystem::directory_iterator(cache)) {
            if (!entry.is_directory() || entry.is_symlink() || !parseUuid(pathUtf8(entry.path().filename()))) continue;
            if (canPrune && entry.last_write_time() < expired && platform_.clipboardSerial() == clipboardFilesSerial_) {
                std::error_code error;
                std::filesystem::remove_all(entry.path(), error);
                if (!error) continue;
            }
            if (++count >= 128) throw WireError("文件剪贴板缓存项目过多");
            for (const auto& item : std::filesystem::recursive_directory_iterator(entry.path())) {
                if (!item.is_symlink() && item.is_regular_file()) {
                    const auto size = item.file_size();
                    if (size > limit || bytes > limit - size) throw WireError("文件剪贴板缓存已满");
                    bytes += size;
                }
            }
        }
        if (bytes > limit) throw WireError("文件剪贴板缓存已满");
        const auto directory = cache / uuidString(randomUuid());
        if (!std::filesystem::create_directory(directory)) throw WireError("无法建立文件剪贴板缓存");
        clipboardFilesPending_ = directory;
        if (!clipboardFiles_.acceptToDownloads(directory)) throw WireError("无法接收剪贴板文件");
    } catch (const std::exception&) {
        clipboardFiles_.decline();
        clipboardNotice("未能接收复制的文件，请检查文件大小及缓存空间，或改用文件传输。");
    }
    return true;
}

void Engine::tickClipboardFiles(std::uint64_t now) {
    const bool preparing = clipboardFiles_.phase() == FileTransferPhase::preparing;
    clipboardFiles_.tick(now);
    if (preparing && clipboardFiles_.phase() == FileTransferPhase::failed)
        clipboardNotice("无法共享复制的文件，请检查文件位置和大小");
    if (clipboardFilesPending_.empty()) return;
    const auto state = clipboardFiles_.snapshot();
    if (state.phase == FileTransferPhase::receiving) return;
    auto directory = std::move(clipboardFilesPending_);
    clipboardFilesPending_.clear();
    if (clipboardFilesAllowed() && canReceiveClipboard(config_.peer) && state.phase == FileTransferPhase::completed) {
        std::vector<std::filesystem::path> roots;
        std::error_code error;
        for (std::filesystem::directory_iterator it(directory, error), end; !error && it != end; it.increment(error))
            roots.push_back(it->path());
        if (!error && platform_.writeClipboardFiles(roots, clipboardFilesSerial_)) {
            clipboardSerialSeen_ = clipboardAppliedSerial_ = platform_.clipboardSerial();
            clipboardNotice("文件已下载，可以粘贴到本机");
            return;
        }
        clipboardNotice("剪贴板已变化或被占用，未覆盖本机内容");
    } else if (state.phase == FileTransferPhase::failed) {
        clipboardNotice("剪贴板文件接收失败，请重新复制。");
    }
    std::error_code ignored;
    std::filesystem::remove_all(directory, ignored);
}

void Engine::clipboardTick(std::uint64_t now) {
    if (clipboardPollAt_ != 0 && now >= clipboardPollAt_ && now - clipboardPollAt_ < 200) return;
    clipboardPollAt_ = now;
    const bool clipboardChanged = platform_.clipboardMayHaveChanged();
    if (now < clipboardSuppressedUntil_) {
        if (clipboardChanged) clipboardSerialSeen_ = platform_.clipboardSerial();
        resetClipboardRetry();
        return;
    }
    const auto serial = clipboardChanged || clipboardRetrySerial_
                            ? platform_.clipboardSerial()
                            : clipboardSerialSeen_;
    const bool retryingSameSerial =
        clipboardRetrySerial_.has_value() && *clipboardRetrySerial_ == serial;
    if (serial != clipboardSerialSeen_ || retryingSameSerial) {
        if (clipboardRetrySerial_.has_value() && *clipboardRetrySerial_ != serial) {
            resetClipboardRetry();
        }
        if (serial == clipboardAppliedSerial_) {
            clipboardSerialSeen_ = serial;
            resetClipboardRetry();
        } else {
            auto readResult = clipboardFilesAllowed() && canSendClipboard(config_.peer) ? platform_.readClipboardWithFiles() : platform_.readClipboard();
            if (readResult.status == ClipboardReadStatus::openFailed) {
                clipboardRetrySerial_ = serial;
                ++clipboardRetryAttempts_;
                const std::string detail =
                    readResult.diagnostic.empty() ? "" : ("：" + readResult.diagnostic);
                if (clipboardRetryAttempts_ == 1) {
                    appendLog("剪贴板暂时被其他程序占用（serial=" + std::to_string(serial) +
                              "，第 1/" + std::to_string(clipboardOpenMaxAttempts) +
                              " 次尝试），将自动补读" + detail);
                }
                if (clipboardRetryAttempts_ >= clipboardOpenMaxAttempts) {
                    appendLog("剪贴板持续被占用，已连续 " +
                              std::to_string(clipboardRetryAttempts_) +
                              " 次无法打开（serial=" + std::to_string(serial) +
                              "），放弃本次变更" + detail);
                    clipboardSerialSeen_ = serial;
                    resetClipboardRetry();
                }
            } else {
                const auto previousAttempts = retryingSameSerial ? clipboardRetryAttempts_ : 0;
                const auto effectiveSerial =
                    (readResult.hasSnapshot() && readResult.snapshot.serial != 0)
                        ? readResult.snapshot.serial
                        : serial;
                clipboardSerialSeen_ = effectiveSerial;
                resetClipboardRetry();
                if (!readResult.snapshot.files.empty()) {
                    if (!readResult.snapshot.isOwnPublication && clipboardFilesAllowed() && canSendClipboard(config_.peer)) {
                        cancelClipboardFiles();
                        if (!clipboardFiles_.sendMany(readResult.snapshot.files, true))
                            clipboardNotice("无法共享复制的文件，请检查文件位置和大小");
                    }
                } else if (readResult.hasSnapshot()) {
                    if (previousAttempts > 0) {
                        appendLog("剪贴板占用已解除，第 " + std::to_string(previousAttempts) +
                                  " 次补读成功（serial=" + std::to_string(effectiveSerial) + "）");
                    }
                    if (!readResult.diagnostic.empty()) {
                        appendLog("剪贴板读取提示（serial=" + std::to_string(effectiveSerial) +
                                  "）：" + readResult.diagnostic);
                    }
                    if (effectiveSerial != clipboardAppliedSerial_) {
                        const auto fp = fingerprintClipboard(readResult.snapshot.formats);
                        if (remoteApplyGuard_.shouldSuppress(fp, now)) {
                            appendLog("已抑制远端剪贴板回写，不再重复入库或广播", "INFO", "clipboard");
                        } else {
                            const auto decision = echoGuard_.evaluateLocalCapture(
                            fp, readResult.snapshot.isOwnPublication, now);
                        if (decision.loopTripped) {
                            appendLog("检测到外部剪贴板工具循环回写，已自动阻断重复同步");
                        } else if (!decision.ignore) {
                            echoGuard_.recordLocalCommitted(fp, now);
                            if (readResult.snapshot.isConcealed) {
                                currentHistorySerial_ = 0;
                                currentHistoryId_.clear();
                                appendLog("检测到敏感剪贴板内容，已跳过历史记录", "INFO", "clipboard");
                                if (config_.clipboardEnabled && anyClipboardPeerReady()) {
                                    sendLocalClipboard(readResult.snapshot.formats, fp, false, true);
                                }
                            } else {
                                const auto recordedId =
                                    recordLocalHistoryWithDiagnostics(readResult.snapshot.formats,
                                                                      hex(fp.semanticHash),
                                                                      effectiveSerial);
                                currentHistorySerial_ = effectiveSerial;
                                currentHistoryId_ = recordedId.value_or("");
                                if (recordedId) {
                                    std::string summary = readResult.captureSummary;
                                    if (summary.empty()) {
                                        std::size_t totalBytes = 0;
                                        for (const auto& [_, bytes] : readResult.snapshot.formats) {
                                            totalBytes += bytes.size();
                                        }
                                        summary = "格式=" + joinTypes(readResult.snapshot.formats) +
                                                  " (" + std::to_string(totalBytes) + " bytes)";
                                    }
                                    appendLog("剪贴板已入库（serial=" +
                                              std::to_string(effectiveSerial) + "，" + summary + "）");
                                }
                                if (config_.clipboardEnabled && anyClipboardPeerReady()) {
                                    sendLocalClipboard(readResult.snapshot.formats, fp, false, false);
                                }
                            }
                            }
                        }
                    }
                } else if (!readResult.diagnostic.empty()) {
                    appendLog("剪贴板读取未产生可入库内容（serial=" + std::to_string(serial) +
                              "）：" + readResult.diagnostic);
                }
            }
        }
    }
    if (mainActive_ && mainLink_ && (mainCapabilities_ & capClipboard) != 0) {
        if (outgoingClip_ && now >= outgoingClip_->deadline) {
            if (bulk_) bulk_->reads.clear();
            ClipboardMessage withdraw;
            withdraw.kind = ClipboardKind::withdraw;
            withdraw.offerId = outgoingClip_->offer.entryId;
            sendControl(encodeControlClipboard(mainBinding_, encodeClipboardMessage(withdraw)));
            outgoingClip_.reset();
            lastOfferedHash_.clear();
        }
        if (incomingClip_ && now >= incomingClip_->deadline) incomingClip_.reset();
        if (incomingClip_ && incomingClip_->bulk && !bulkReady()) ensureBulk();
    }
    for (auto& [_, s] : meshSessions_) {
        if (!s.active || !s.link || (s.capabilities & capClipboard) == 0) continue;
        if (s.outgoingClip && now >= s.outgoingClip->deadline) {
            try {
                ClipboardMessage withdraw;
                withdraw.kind = ClipboardKind::withdraw;
                withdraw.offerId = s.outgoingClip->offer.entryId;
                sendControlOnLink(*s.link,
                                  encodeControlClipboard(s.binding, encodeClipboardMessage(withdraw)));
            } catch (...) {
            }
            s.outgoingClip.reset();
            s.lastOfferedHash.clear();
        }
        if (s.incomingClip && now >= s.incomingClip->deadline) s.incomingClip.reset();
    }
}

void Engine::sendLocalClipboard(const std::map<std::string, Bytes>& formats,
                                const ClipboardFingerprint& fingerprint, bool force,
                                bool concealed) {
    if (!config_.clipboardEnabled || !identity_) return;
    // Automatic broadcasts only originate from a genuine local copy. A
    // receiver's clipboard echo must never be forwarded to another peer.
    if (!force && remoteApplyGuard_.shouldSuppress(fingerprint, nowMs())) {
        appendLog("跳过远端剪贴板回写广播", "INFO", "clipboard");
        return;
    }
    const bool primaryReady =
        mainActive_ && mainLink_ && (mainCapabilities_ & capClipboard) != 0 && canSendClipboard(config_.peer) &&
        (!concealed || (mainCapabilities_ & capClipboardConcealed) != 0);
    bool meshReady = false;
    for (const auto& [_, s] : meshSessions_) {
        if (s.active && s.link && (s.capabilities & capClipboard) != 0 && canSendClipboard(s.peerId) &&
            (!concealed || (s.capabilities & capClipboardConcealed) != 0)) {
            meshReady = true;
            break;
        }
    }
    if (!primaryReady && !meshReady) return;
    std::map<std::string, Bytes> usable;
    std::size_t total = 0;
    for (const auto& [type, bytes] : formats) {
        if (!supportedClipboardType(type)) continue;
        if (type == "public.tiff" && usable.contains("public.png")) continue;
        Bytes cleanBytes = bytes;
        if (type == "public.html") {
            const std::string stripped = stripCfHtmlHeader(
                std::string_view(reinterpret_cast<const char*>(bytes.data()), bytes.size()));
            cleanBytes.assign(stripped.begin(), stripped.end());
            if (cleanBytes.empty()) continue;
        } else if (type == "public.rtf") {
            cleanBytes = trimTrailingNuls(bytes);
            if (cleanBytes.empty()) continue;
        }
        usable[type] = std::move(cleanBytes);
        total += usable[type].size();
    }
    if (usable.empty()) return;
    const bool large = total > clipboardMainBlobMaximum;
    if (concealed && large) {
        appendLog("敏感剪贴板超过内存同步上限，已跳过同步", "WARN", "clipboard");
        return;
    }
    if (total > kClipboardHistoryMaxBlobBytes || (large && (!primaryReady || !transferLinkNegotiated()))) {
        clipboardNotice("剪贴板超过同步上限或当前连接不支持大内容（" + formatByteSizeMiB(total) + "）");
        return;
    }
    try {
        ClipboardOffer offer;
        offer.entryId = randomUuid();
        offer.source = identity_->deviceId;
        offer.retentionMilliseconds = concealed ? 60000 : 600000;
        offer.concealed = concealed;
        std::map<Uuid, Bytes> blobs;
        for (auto& [type, bytes] : usable) {
            ClipboardRepresentation representation;
            representation.type = type;
            representation.blobId = randomUuid();
            representation.byteCount = static_cast<std::uint32_t>(bytes.size());
            representation.sha256 = sha256(bytes);
            if (type == "public.utf8-plain-text" && bytes.size() <= 16 * 1024) {
                representation.inlineBytes = bytes;
                representation.hasInline = true;
            }
            if (large) blobs[representation.blobId] = std::move(bytes);
            else blobs[representation.blobId] = bytes;
            offer.representations.push_back(std::move(representation));
        }
        offer.contentHash = computeClipboardContentHash(offer);
        bool sentAny = false;
        if (primaryReady && (force || lastOfferedHash_.empty() || offer.contentHash != lastOfferedHash_)) {
            if (outgoingClip_) {
                if (bulk_) bulk_->reads.clear();
                ClipboardMessage withdraw;
                withdraw.kind = ClipboardKind::withdraw;
                withdraw.offerId = outgoingClip_->offer.entryId;
                sendControl(encodeControlClipboard(mainBinding_, encodeClipboardMessage(withdraw)));
            }
            OutgoingClip outgoing;
            outgoing.offer = offer;
            if (large) outgoing.blobs = std::move(blobs);
            else outgoing.blobs = blobs;
            outgoing.deadline = nowMs() + offer.retentionMilliseconds;
            outgoingClip_ = std::move(outgoing);
            lastOfferedHash_ = offer.contentHash;
            ClipboardMessage message;
            message.kind = ClipboardKind::offer;
            message.offer = offer;
            sendControl(encodeControlClipboard(mainBinding_, encodeClipboardMessage(message)));
            sentAny = true;
        }
        for (auto& [_, s] : meshSessions_) {
            if (!s.active || !s.link || (s.capabilities & capClipboard) == 0) continue;
            if (concealed && (s.capabilities & capClipboardConcealed) == 0) continue;
            if (!large && sendMeshClipboardOffer(s, usable, offer, blobs, force)) {
                sentAny = true;
            }
        }
        if (sentAny) {
            appendLog(concealed ? "已发送敏感剪贴板" : ("已发送剪贴板: " + joinTypes(usable)));
        }
    } catch (const std::exception&) {
        appendLog("发送剪贴板失败", "ERROR", "clipboard");
    }
}

void Engine::pumpClipboardBulk() {
    if (!config_.clipboardEnabled) return;
    if (!bulkReady()) {
        if (incomingClip_ && incomingClip_->bulk) ensureBulk();
        return;
    }
    while (!bulk_->blobQueue.empty()) {
        const auto& frame = bulk_->blobQueue.front();
        if (!reserveBulk(frame.size()) || !sendBulkBody(frame)) return;
        bulk_->blobQueue.pop_front();
    }
    if (!incomingClip_ || !incomingClip_->bulk) return;
    auto& job = *incomingClip_;
    const auto& representations = job.offer.representations;
    const auto rep = std::find_if(representations.begin(), representations.end(),
                                  [&](const auto& r) { return job.currentType == r.type; });
    if (rep == representations.end() || nowMs() >= job.deadline) return;
    constexpr auto window = 8 * clipboardChunkMaximum;
    while ((job.requested < rep->byteCount || (!rep->byteCount && !job.requested)) &&
           job.requested < job.currentBytes.size() + window) {
        auto pull = blobMessage(1, job.offer.entryId);
        append(pull, rep->blobId);
        append(pull, job.requestId);
        storeLE64(pull, job.requested);
        if (!sendBulkBody(pull)) return;
        job.requested += clipboardChunkMaximum;
    }
}

void Engine::receiveClipboardBulk(std::span<const std::uint8_t> payload) {
    if (!config_.clipboardEnabled || !(mainCapabilities_ & capClipboard) || !transferLinkNegotiated()) return;
    Reader reader(payload.subspan(8));
    const auto kind = reader.byte();
    if (kind == 1) {
        const auto offer = reader.uuid();
        const auto blob = reader.uuid();
        const auto request = reader.uuid();
        const auto offset = reader.u64();
        reader.end();
        if (bulk_->blobQueue.size() >= 32) throw WireError("剪贴板分块队列已满");
        if (!canSendClipboard(config_.peer) || !outgoingClip_ || outgoingClip_->offer.entryId != offer || !outgoingClip_->blobs.contains(blob) ||
            nowMs() >= outgoingClip_->deadline) {
            auto rejected = blobMessage(5, request);
            rejected.push_back(static_cast<std::uint8_t>(ClipboardStatus::unavailable));
            bulk_->blobQueue.push_back(std::move(rejected));
            return;
        }
        const auto& source = outgoingClip_->blobs.at(blob);
        auto& reads = bulk_->reads;
        if (!reads.contains(request) && reads.size() >= 4) throw WireError("剪贴板请求数超限");
        auto& read = reads.try_emplace(request, BulkLink::BlobRead{offer, blob}).first->second;
        if (read.offer != offer || read.blob != blob || offset != read.next || offset > source.size() ||
            (offset && offset == source.size())) throw WireError("剪贴板请求位置无效");
        const auto length = std::min<std::size_t>(clipboardChunkMaximum, source.size() - read.next);
        auto chunk = blobMessage(2, request);
        storeLE64(chunk, offset);
        chunk.push_back(read.next + length == source.size() ? 1 : 0);
        append(chunk, std::span<const std::uint8_t>(source).subspan(read.next, length));
        read.next += length;
        bulk_->blobQueue.push_back(std::move(chunk));
        return;
    }
    const auto request = reader.uuid();
    if (kind == 3 || kind == 4) {
        reader.end();
        bulk_->reads.erase(request);
        return;
    }
    if (!canReceiveClipboard(config_.peer) || !incomingClip_ || !incomingClip_->bulk || request != incomingClip_->requestId) return;
    auto& job = *incomingClip_;
    if (kind == 5 || nowMs() >= job.deadline) {
        incomingClip_.reset();
        clipboardNotice("对端剪贴板内容已不可用");
        return;
    }
    if (kind != 2) throw WireError("剪贴板分块类型无效");
    const auto offset = reader.u64();
    const auto final = reader.byte();
    const auto bytes = reader.take(reader.remaining());
    const auto& representations = job.offer.representations;
    const auto rep = std::find_if(representations.begin(), representations.end(),
                                  [&](const auto& r) { return r.type == job.currentType; });
    if (rep == representations.end() || final > 1 || offset != job.currentBytes.size() || offset >= job.requested ||
        offset > rep->byteCount || bytes.size() != std::min<std::uint64_t>(clipboardChunkMaximum, rep->byteCount - offset) ||
        (final != 0) != (offset + bytes.size() == rep->byteCount)) {
        incomingClip_.reset();
        throw WireError("剪贴板分块长度或位置无效");
    }
    append(job.currentBytes, bytes);
    if (!final) return;
    if (sha256(job.currentBytes) != rep->sha256) {
        incomingClip_.reset();
        throw WireError("剪贴板分块校验失败");
    }
    job.bulkReceipts.push_back(request);
    job.downloaded[job.currentType] = std::move(job.currentBytes);
    startClipboardDownload(job);
}

void Engine::receiveClipboard(const ClipboardMessage& message) {
    switch (message.kind) {
        case ClipboardKind::offer: {
            const auto& offer = message.offer;
            if (offer.source != config_.peer) {
                appendLog("剪贴板来源身份不匹配");
                return;
            }
            if (!canReceiveClipboard(config_.peer)) {
                ClipboardMessage receipt;
                receipt.kind = ClipboardKind::receipt;
                receipt.offerId = offer.entryId;
                receipt.status = ClipboardStatus::permissionDenied;
                sendControl(encodeControlClipboard(mainBinding_, encodeClipboardMessage(receipt)));
                return;
            }
            std::size_t total = 0;
            bool supported = true;
            for (const auto& representation : offer.representations) {
                if (!supportedClipboardType(representation.type)) supported = false;
                total += representation.byteCount;
            }
            const bool large = total > clipboardMainBlobMaximum;
            const auto bulkCount = std::count_if(offer.representations.begin(), offer.representations.end(),
                                                 [](const auto& r) { return !r.hasInline; });
            const bool concealedDisallowed =
                offer.concealed && ((mainCapabilities_ & capClipboardConcealed) == 0 || large);
            if (!supported || concealedDisallowed || total > kClipboardHistoryMaxBlobBytes ||
                (large && (!transferLinkNegotiated() || bulkCount > 4))) {
                ClipboardMessage receipt;
                receipt.kind = ClipboardKind::receipt;
                receipt.offerId = offer.entryId;
                receipt.status = ClipboardStatus::unavailable;
                sendControl(encodeControlClipboard(mainBinding_, encodeClipboardMessage(receipt)));
                if (!offer.concealed) clipboardNotice("对端剪贴板格式或大小不受支持");
                return;
            }
            ClipboardMessage receipt;
            receipt.kind = ClipboardKind::receipt;
            receipt.offerId = offer.entryId;
            receipt.status = ClipboardStatus::accepted;
            sendControl(encodeControlClipboard(mainBinding_, encodeClipboardMessage(receipt)));
            IncomingClip job;
            job.offer = offer;
            job.bulk = large;
            job.deadline = nowMs() + offer.retentionMilliseconds;
            job.baseLocalSerial = platform_.clipboardSerial();
            job.sourceName = config_.peerName.empty() ? std::string("Mac") : config_.peerName;
            for (const auto& representation : offer.representations) {
                if (representation.hasInline) job.downloaded[representation.type] = representation.inlineBytes;
            }
            incomingClip_ = std::move(job);
            appendLog("收到对端剪贴板，开始下载");
            startClipboardDownload(*incomingClip_);
            break;
        }
        case ClipboardKind::pull: {
            if (!canSendClipboard(config_.peer) || !outgoingClip_ || message.offerId != outgoingClip_->offer.entryId) {
                ClipboardMessage unavailable;
                unavailable.kind = ClipboardKind::unavailable;
                unavailable.requestId = message.requestId;
                unavailable.status = ClipboardStatus::unavailable;
                sendControl(encodeControlClipboard(mainBinding_, encodeClipboardMessage(unavailable)));
                return;
            }
            const auto it = outgoingClip_->blobs.find(message.blobId);
            const auto representation = std::find_if(
                outgoingClip_->offer.representations.begin(),
                outgoingClip_->offer.representations.end(),
                [&](const ClipboardRepresentation& r) { return r.blobId == message.blobId; });
            if (it == outgoingClip_->blobs.end() || representation == outgoingClip_->offer.representations.end()) {
                ClipboardMessage unavailable;
                unavailable.kind = ClipboardKind::unavailable;
                unavailable.requestId = message.requestId;
                unavailable.status = ClipboardStatus::unavailable;
                sendControl(encodeControlClipboard(mainBinding_, encodeClipboardMessage(unavailable)));
                return;
            }
            if (message.offset > it->second.size() || it->second.size() > clipboardMainBlobMaximum) return;
            const auto end = std::min<std::size_t>(message.offset + clipboardChunkMaximum, it->second.size());
            ClipboardMessage chunk;
            chunk.kind = ClipboardKind::chunk;
            chunk.requestId = message.requestId;
            chunk.offset = message.offset;
            chunk.chunk.assign(it->second.begin() + static_cast<std::ptrdiff_t>(message.offset),
                               it->second.begin() + static_cast<std::ptrdiff_t>(end));
            chunk.final = end == it->second.size();
            sendControl(encodeControlClipboard(mainBinding_, encodeClipboardMessage(chunk)));
            break;
        }
        case ClipboardKind::chunk: {
            if (!canReceiveClipboard(config_.peer) || !incomingClip_ || incomingClip_->bulk || message.requestId != incomingClip_->requestId) return;
            if (message.offset != incomingClip_->currentBytes.size()) {
                appendLog("剪贴板分块偏移不连续");
                incomingClip_.reset();
                return;
            }
            incomingClip_->currentBytes.insert(incomingClip_->currentBytes.end(),
                                                message.chunk.begin(), message.chunk.end());
            if (!message.final) {
                ClipboardMessage pull;
                pull.kind = ClipboardKind::pull;
                pull.offerId = incomingClip_->offer.entryId;
                pull.blobId = incomingClip_->offer.representations.empty()
                                  ? Uuid{}
                                  : [&] {
                                        const auto it = std::find_if(
                                            incomingClip_->offer.representations.begin(),
                                            incomingClip_->offer.representations.end(),
                                            [&](const ClipboardRepresentation& r) {
                                                return r.type == incomingClip_->currentType;
                                            });
                                        return it == incomingClip_->offer.representations.end()
                                                   ? Uuid{}
                                                   : it->blobId;
                                    }();
                pull.requestId = incomingClip_->requestId;
                pull.offset = static_cast<std::uint32_t>(incomingClip_->currentBytes.size());
                sendControl(encodeControlClipboard(mainBinding_, encodeClipboardMessage(pull)));
                return;
            }
            const auto representation = std::find_if(
                incomingClip_->offer.representations.begin(),
                incomingClip_->offer.representations.end(),
                [&](const ClipboardRepresentation& r) {
                    return r.type == incomingClip_->currentType;
                });
            if (representation == incomingClip_->offer.representations.end() ||
                incomingClip_->currentBytes.size() != representation->byteCount ||
                sha256(incomingClip_->currentBytes) != representation->sha256) {
                appendLog("剪贴板分块校验失败", "ERROR", "clipboard");
                incomingClip_.reset();
                return;
            }
            incomingClip_->downloaded[incomingClip_->currentType] =
                incomingClip_->currentBytes;
            incomingClip_->currentBytes.clear();
            incomingClip_->currentType.clear();
            startClipboardDownload(*incomingClip_);
            break;
        }
        case ClipboardKind::receipt:
            if (message.status != ClipboardStatus::accepted)
                appendLog("对端未接受剪贴板: " + std::to_string(static_cast<int>(message.status)));
            break;
        case ClipboardKind::unavailable:
            appendLog("对端剪贴板不可用");
            if (incomingClip_ && message.requestId == incomingClip_->requestId) incomingClip_.reset();
            break;
        case ClipboardKind::withdraw:
            if (incomingClip_ && incomingClip_->offer.entryId == message.offerId) incomingClip_.reset();
            if (outgoingClip_ && outgoingClip_->offer.entryId == message.offerId) {
                outgoingClip_.reset();
                lastOfferedHash_.clear();
            }
            break;
    }
}

void Engine::startClipboardDownload(IncomingClip& job) {
    for (const auto& representation : job.offer.representations) {
        if (job.downloaded.contains(representation.type)) continue;
        job.currentType = representation.type;
        job.requestId = randomUuid();
        job.currentBytes.clear();
        if (job.bulk) {
            job.requested = 0;
            pumpClipboardBulk();
            return;
        }
        ClipboardMessage pull;
        pull.kind = ClipboardKind::pull;
        pull.offerId = job.offer.entryId;
        pull.blobId = representation.blobId;
        pull.requestId = job.requestId;
        pull.offset = 0;
        try {
            sendControl(encodeControlClipboard(mainBinding_, encodeClipboardMessage(pull)));
        } catch (const std::exception&) {
            appendLog("请求剪贴板内容失败", "ERROR", "clipboard");
            incomingClip_.reset();
        }
        return;
    }
    applyIncomingClipboard(job);
    if (job.bulk && bulkReady()) {
        for (const auto& request : job.bulkReceipts)
            bulk_->blobQueue.push_back(blobMessage(job.persisted ? 3 : 4, request));
    }
    if (incomingClip_ && incomingClip_->offer.entryId == job.offer.entryId) {
        incomingClip_.reset();
    }
}

void Engine::applyIncomingClipboard(IncomingClip& job) {
    if (job.applied) return;
    job.applied = true;
    const auto sourceName =
        !job.sourceName.empty() ? job.sourceName : (config_.peerName.empty() ? std::string("Mac") : config_.peerName);
    try {
        const auto incomingFp = fingerprintClipboard(job.downloaded);
        const auto echoDecision = echoGuard_.evaluateRemoteApply(incomingFp, nowMs());
        if (echoDecision.ignore) {
            if (echoDecision.loopTripped) {
                appendLog("检测到远端图片剪贴板循环，已自动阻断重复同步");
            }
            if (!job.offer.contentHash.empty()) {
                lastOfferedHash_ = job.offer.contentHash;
                for (auto& [_, s] : meshSessions_) {
                    s.lastOfferedHash = job.offer.contentHash;
                }
            }
            return;
        }
        // Always persist a completed non-concealed remote transfer into history
        // even if the local clipboard changed meanwhile (aligned with macOS commit 6cbd3bf).
        // Concealed payloads (e.g. password managers) must never enter history.
        std::optional<std::string> recordedId;
        if (!job.offer.concealed) {
            std::lock_guard lock(historyMutex_);
            recordedId = history_.record(job.downloaded, sourceName, true, epochMs(),
                                         hex(incomingFp.semanticHash),
                                         currentHistoryItemId(platform_.clipboardSerial()));
        }
        job.persisted = recordedId.has_value();
        const auto currentSerial = platform_.clipboardSerial();
        if (job.baseLocalSerial != 0 && currentSerial != job.baseLocalSerial &&
            currentSerial != clipboardAppliedSerial_) {
            if (job.offer.concealed) {
                appendLog("远端敏感剪贴板传输完成，但本机已有新复制，已保留当前剪贴板且未记录历史",
                          "INFO", "clipboard");
            } else {
                appendLog(std::string("远端剪贴板传输完成。你刚复制的内容已保留。") +
                          (recordedId ? "这份内容可在剪贴板历史中取用。"
                                      : "无法保存到剪贴板历史，请让对方重新复制。"),
                          recordedId ? "INFO" : "ERROR", "clipboard");
            }
            return;
        }
        if (platform_.writeClipboard(job.downloaded, job.offer.concealed)) {
            if (job.offer.concealed) {
                currentHistorySerial_ = 0;
                currentHistoryId_.clear();
            } else {
                currentHistorySerial_ = platform_.clipboardSerial();
                currentHistoryId_ = recordedId.value_or("");
            }
            ClipboardFingerprint readBackFp;
            if (auto rb = platform_.readClipboard(); rb.hasSnapshot()) {
                readBackFp = fingerprintClipboard(rb.snapshot.formats);
            }
            echoGuard_.recordRemoteApplied(incomingFp, readBackFp, nowMs());
            remoteApplyGuard_.note(incomingFp, nowMs());
            if (!job.offer.contentHash.empty()) {
                lastOfferedHash_ = job.offer.contentHash;
                for (auto& [_, s] : meshSessions_) {
                    s.lastOfferedHash = job.offer.contentHash;
                }
            }
            clipboardAppliedSerial_ = platform_.clipboardSerial();
            clipboardSerialSeen_ = clipboardAppliedSerial_;
            resetClipboardRetry();
            clipboardSuppressedUntil_ = nowMs() + 1000;
            if (job.offer.concealed) {
                appendLog("已应用敏感剪贴板到本机（未记录历史）", "INFO", "clipboard");
            } else {
                appendLog("已应用到本机剪贴板: " + joinTypes(job.downloaded) +
                          (recordedId ? "" : "（无法保存到剪贴板历史）"),
                          recordedId ? "INFO" : "ERROR", "clipboard");
            }
        } else {
            if (job.offer.concealed) {
                appendLog("写入敏感剪贴板失败", "ERROR", "clipboard");
            } else {
                appendLog(recordedId ? "写入本机剪贴板失败，内容可在剪贴板历史中取用"
                                     : "写入本机剪贴板失败，内容也无法保存到历史，请让对方重新复制",
                          "ERROR", "clipboard");
            }
        }
    } catch (const std::exception&) {
        appendLog("应用剪贴板失败", "ERROR", "clipboard");
    }
}

void Engine::logMainDisconnect(const char* reason) {
    appendLog(std::string("主连接断开 reason=") + reason + " active=" + std::to_string(mainActive_) +
              " rttMs=" + std::to_string(pingRttMs_) +
              " requesting=" + std::to_string(controllerRequesting_) +
              " capturing=" + std::to_string(controllerCapturing_) +
              " targetLease=" + std::to_string(lease_.has_value()), "INFO", "network");
}

void Engine::recoverMainTransport() {
    const bool listener = !mainLink_->mux.isInitiator();
    closeLink(mainLink_, "连接中断");
    mainActive_ = false;
    pendingHeartbeat_ = 0;
    pingRttMs_ = -1;
    primaryLastSentMembership_.clear();
    peerTargets_.clear();
    if (!config_.trusted || manuallyDisconnected_.contains(config_.peer) ||
        phase_ == EnginePhase::pairing || stop_) {
        appendLog("跳过重连 trusted=" + std::to_string(config_.trusted) +
                  " manual=" + std::to_string(manuallyDisconnected_.contains(config_.peer)) +
                  " pairing=" + std::to_string(phase_ == EnginePhase::pairing) +
                  " stopping=" + std::to_string(stop_.load()), "INFO", "network");
        return;
    }
    appendLog(std::string("主连接重连 mode=") + (listener ? "listen" : "discover") +
              " refreshMs=700", "INFO", "network");
    // Preserve the negotiated direction. Paired sessions need not follow mesh election.
    if (listener) beginWaitForMain();
    const auto now = nowMs();
    discovery_.refreshNetwork(now, false);
    networkRefreshAt_ = now + 700;
}

void Engine::tick(std::uint64_t now) {
    if (meshOffer_ && !pendingOfferLink()) {
        meshOffer_.reset();
        snapshotDirty_ = true;
    }
    tickSystemAudio(now);
    tickFileDrag(now);
    if (now >= nextLogPrune_ && !log_.empty()) {
        nextLogPrune_ = now + 60000;
        // UTC headers have fixed width, so even an idle client's in-memory
        // history can expire without parsing payloads or waiting for new writes.
        const auto cutoff = timestamp(std::chrono::system_clock::now() - std::chrono::days(7));
        if (std::erase_if(log_, [&](const auto& entry) { return entry < cutoff; })) snapshotDirty_ = true;
    }
    if (mainActive_ && mainLink_ && !mainLink_->failed &&
        mainLink_->remoteViewId == 0 && mainLink_->remoteViewReopenAt != 0 &&
        now >= mainLink_->remoteViewReopenAt && mainLink_->mux.isInitiator() &&
        (mainCapabilities_ & capRemoteView) != 0) {
        openLinkRemoteView(*mainLink_, mainBinding_);
    }
    if (supportsTransfer()) {
        transfer_.tick(now);
        tickClipboardFiles(now);
    }
    observeTransferHistory();
    syncShelfParticipation(); shelf_.tick(now); tickShelfDirect();
    clipboardTick(now);
    pollAllCollectionSync(now);
    if (now - lastDisplayPoll_ >= 10000) {
        lastDisplayPoll_ = now;
        refreshLocalDisplays();
    }
    if (now >= lastInterfacePoll_ + 800) {
        lastInterfacePoll_ = now;
        auto current = discovery_.localInterfaces();
        if (!sameLanInterfaces(localAddresses_, current)) {
            appendLog("网络接口变化，刷新发现并重置重试计时", "INFO", "network");
            localAddresses_ = std::move(current);
            lastAutoConnectDiscoveredAt_ = primaryLastDialWakeAt_ = 0;
            for (auto& [id, session] : meshSessions_) {
                session.lastDialAttemptAt = session.lastDialWakeAt = 0;
            }
            discovery_.refreshNetwork(now, true);
            networkRefreshAt_ = now + 700;
        }
    }
    if (networkRefreshAt_ && now >= networkRefreshAt_) {
        networkRefreshAt_ = 0;
        discovery_.refreshNetwork(now, false);
    }
    if (!autoConnectAttempted_ && config_.trusted && !manuallyDisconnected_.contains(config_.peer) && now >= autoConnectAt_) {
        autoConnectAttempted_ = true;
        if (phase_ == EnginePhase::idle && !mainLink_ && !mainActive_) {
            if (identity_ && !shouldDialMeshPeer(identity_->deviceId, config_.peer) &&
                (config_.host.empty() || config_.mainPort == 0)) {
                beginWaitForMain();
            } else if (!config_.host.empty() && config_.mainPort != 0) {
                discovery_.probeHost(config_.host, now, true);
                beginMain(config_.host, config_.mainPort, "startup-cache");
            } else {
                if (!config_.host.empty()) discovery_.probeHost(config_.host, now, true);
                if (identity_ && !shouldDialMeshPeer(identity_->deviceId, config_.peer)) {
                    beginWaitForMain();
                } else {
                    discovery_.triggerScan(now);
                }
            }
        }
        ensureAllMeshSessions();
    }
    tickMeshSessions(now);
    if ((pairingListener_.isOpen() || pinnedListener_.isOpen() || initialLink_ || pinnedLink_) &&
        !pairCommitted_ && pairDeadline_ > 0 && now >= pairDeadline_) {
        stopPairingWindow("expired");
        if (!mainActive_ && !mainLink_) setPhase(EnginePhase::idle, "配对窗口已到期");
    }
    if (initialLink_ && phase_ == EnginePhase::pairing && !pairHelloReceived_ &&
        now - phaseStarted_ > 6000) {
        failPairing("对端未响应配对握手");
    }
    if (pinnedListener_.isOpen() && !pinnedLink_ && pairingAsAcceptor_ && pairLocalApproved_ &&
        pairPinnedDeadline_ > 0 && now >= pairPinnedDeadline_) {
        failPairing("等待对端双向信任确认超时");
    }
    if (mainLink_) {
        if (!mainActive_ && now - phaseStarted_ > 6000) {
            logMainDisconnect("handshake-timeout");
            setPhase(EnginePhase::error, "主会话握手超时");
            recoverMainTransport();
        }
        if (mainActive_) {
            if (pendingHeartbeat_ != 0 && now - pendingHeartbeatAt_ > 3000) {
                logMainDisconnect("heartbeat-timeout");
                setPhase(EnginePhase::error, "与 Mac 的心跳中断");
                recoverMainTransport();
            } else if (pendingHeartbeat_ == 0 &&
                       now - lastHeartbeat_ >= (now < fastProbeUntil_ ? BulkRateController::probeMs : 1000)) {
                lastHeartbeat_ = now;
                pendingHeartbeat_ = ++heartbeatNonce_;
                pendingHeartbeatAt_ = now;
                try {
                    sendControl(encodeControlPing(mainBinding_, pendingHeartbeat_));
                } catch (...) {
                }
            }
        }
    }
    if (controllerRequesting_ && !controllerRequestDelayLogged_ && now >= controllerExpiry_) {
        controllerRequestDelayLogged_ = true;
        appendLog("仍在等待键鼠授权 ttlMs=" + std::to_string(controllerTtl_), "WARN", "input");
    }
    if (controllerCapturing_) {
        if (now >= controllerExpiry_) {
            appendLog("Mac 键鼠租约已到期", "WARN", "input");
            stopControlMac(false, "lease-expired");
        } else {
            if (now - controllerLastMotionAt_ >= motionInterval()) {
                controllerLastMotionAt_ = now;
                sendControllerMotion();
            }
            if (now >= controllerRenewAt_) {
                controllerRenewAt_ = now + std::max<std::uint64_t>(1, controllerTtl_ / 3);
                InputLeaseMessage renew;
                renew.kind = LeaseKind::renew;
                renew.leaseId = controllerLeaseId_;
                renew.ttl = controllerTtl_;
                sendLease(renew);
            }
        }
    }
    if (lease_ && now >= lease_->expiresAt) revokeLease(1);
    if (lease_) {
        // Retire future motion that never received its reliable barrier.
        for (auto it = futureMotion_.begin(); it != futureMotion_.end();) {
            if (now - it->second.second >= 100) {
                it = futureMotion_.erase(it);
            } else {
                ++it;
            }
        }
    }
    refreshWifiSsid(now, false, true);
    syncPeerLinkContext();
    roleMachine_.tick(now, mainActive_, lease_.has_value());
    // Macs drop a presence after 12s, mesh Macs included.
    if (now - lastPresenceSent_ >= 2000) {
        broadcastControllerPresence(false);
    }
    tickLayoutProjection(now);
    syncLayout(now);
    if ((controllerCapturing_ || controllerRequesting_) &&
        roleMachine_.roleState(mainActive_, lease_.has_value()) !=
            InputRoleState::activeController) {
        stopControlMac(true, "role-lost");
    }
    syncEdgeMonitor();
}

void Engine::toggleControlMac() {
    if (controllerCapturing_ || controllerRequesting_) {
        stopControlMac(true, "toggle");
    } else {
        startControlMac();
    }
}

void Engine::startControlMac(const std::string& displayId,
                             std::optional<std::pair<double, double>> entryPoint) {
    if (gameActive_ || sessionLocked_ || config_.inputEmergencyPaused ||
        (!config_.shareLocalMouse && (!config_.shareLocalKeyboard || entryPoint))) return;
    if (!mainActive_ || !mainLink_ || (mainCapabilities_ & capInput) == 0) {
        appendLog("主会话尚未支持键鼠输入", "WARN", "input");
        return;
    }
    if (lease_) {
        appendLog("本机正在被 Mac 控制，暂不能反向控制", "WARN", "input");
        return;
    }
    if (peerTargets_.empty()) {
        appendLog("尚未收到 Mac 的显示器信息", "WARN", "input");
        return;
    }
    if (controllerRequesting_ || controllerCapturing_) return;
    const DisplayDescriptor* target = &peerTargets_.front();
    if (!displayId.empty()) {
        for (const auto& item : peerTargets_) {
            if (item.id == displayId) {
                target = &item;
                break;
            }
        }
    }
    controllerRequestId_ = randomUuid();
    controllerDisplayId_ = target->id;
    controllerTtl_ = 1200;
    controllerExpiry_ = nowMs() + controllerTtl_;
    controllerRequesting_ = true;
    controllerRequestDelayLogged_ = false;
    pendingCrossEntry_ = entryPoint;
    syncEdgeMonitor();
    InputLeaseMessage request;
    request.kind = LeaseKind::request;
    request.requestId = controllerRequestId_;
    request.displayId = target->id;
    request.topologyGeneration = peerTopology_;
    request.ttl = controllerTtl_;
    // Entry is a wake hint, not an input grant. Keep the lease path independent.
    if (entryPoint && !fileDragActive() && !sessionLocked_ &&
        mainLink_->screenLinkAvailable && screenLinkPeers_.contains(config_.peer) &&
        !mainLink_->screenRequest && nowMs() >= mainLink_->nextEntryWakeAt) {
        mainLink_->nextEntryWakeAt = nowMs() + 8000;
        sendScreenAction(config_.peer, false);
    }
    sendLease(request);
    appendLog("请求控制 Mac 显示器 role=source topology=" + std::to_string(peerTopology_) +
              " crossing=" + std::to_string(entryPoint.has_value()) + " ttlMs=" +
              std::to_string(controllerTtl_), "INFO", "input");
}

void Engine::beginControllerGrant(const InputLeaseMessage& grant) {
    // Before Enter there is no input epoch for a Leave, even if capture has started.
    const auto releaseGrant = [&] {
        InputLeaseMessage release;
        release.kind = LeaseKind::release;
        release.leaseId = grant.leaseId;
        sendLease(release);
    };
    // A game may have cancelled this request before a new crossing replaced it.
    if (!controllerRequesting_ || grant.requestId != controllerRequestId_) {
        if (grant.leaseId != controllerLeaseId_) releaseGrant();
        return;
    }
    controllerRequesting_ = false;
    const bool carrying = fileDrag_ && fileDrag_->role == FileDrag::Role::source;
    const bool dragChanged = pendingCrossEntry_ && platform_.leftButtonHeld() != carrying;
    if (grant.topologyGeneration != peerTopology_ || dragChanged) {
        pendingCrossEntry_.reset();
        appendLog(dragChanged ? "本机拖动状态已变化，已取消跨屏" : "Mac 的显示器布局已变化，请重新跨屏", "WARN", "input");
        releaseGrant();
        syncEdgeMonitor();
        return;
    }
    const auto display = std::find_if(peerTargets_.begin(), peerTargets_.end(),
                                      [&](const DisplayDescriptor& item) {
                                          return item.id == grant.displayId;
                                      });
    if (display == peerTargets_.end()) {
        pendingCrossEntry_.reset();
        appendLog("Mac 授予了未知显示器的控制权", "WARN", "input");
        releaseGrant();
        syncEdgeMonitor();
        return;
    }
    controllerLeaseId_ = grant.leaseId;
    controllerDisplayId_ = grant.displayId;
    controllerTtl_ = grant.ttl;
    controllerExpiry_ = nowMs() + grant.ttl;
    controllerRenewAt_ = nowMs() + std::max<std::uint64_t>(1, grant.ttl / 3);
    controllerBoundsX_ = display->x;
    controllerBoundsY_ = display->y;
    controllerBoundsW_ = display->width;
    controllerBoundsH_ = display->height;
    if (pendingCrossEntry_.has_value()) {
        controllerAnchorX_ = std::clamp(pendingCrossEntry_->first,
                                        controllerBoundsX_,
                                        controllerBoundsX_ + std::max(0.0, controllerBoundsW_ - 1.0));
        controllerAnchorY_ = std::clamp(pendingCrossEntry_->second,
                                        controllerBoundsY_,
                                        controllerBoundsY_ + std::max(0.0, controllerBoundsH_ - 1.0));
        pendingCrossEntry_.reset();
    } else {
        controllerAnchorX_ = display->x + display->width / 2;
        controllerAnchorY_ = display->y + display->height / 2;
    }
    controllerEpoch_ = 0;
    controllerControlSeq_ = 0;
    controllerMotionSeq_ = 0;
    controllerDx_ = controllerDy_ = controllerScrollX_ = controllerScrollY_ = 0;
    controllerLastSentDx_ = controllerLastSentDy_ = 0;
    controllerLastSentScrollX_ = controllerLastSentScrollY_ = 0;
    controllerHeld_.clear();
    controllerLastMotionAt_ = nowMs();
    platform_.setSharedDevices(config_.shareLocalKeyboard, config_.shareLocalMouse);
    if (!platform_.startCapture([this](const CaptureEvent& event) {
            EngineCommand command;
            command.kind = EngineCommand::Kind::capture;
            command.capture = event;
            post(std::move(command));
        })) {
        appendLog("本机键鼠捕获不可用", "WARN", "input");
        releaseGrant();
        controllerLeaseId_ = Uuid{};
        syncEdgeMonitor();
        return;
    }
    controllerCapturing_ = true;
    if (fileDrag_ && fileDrag_->role == FileDrag::Role::source && !fileDrag_->entered) {
        if (!fileDragAllowed() || !platform_.cancelLocalFileDrag() || !dragFiles_.sendMany(fileDrag_->job->paths)) {
            stopControlMac(false, "drag-cancelled");
            releaseGrant();
            return;
        }
        fileDrag_->entered = true;
    }
    syncEdgeMonitor();
    sendControllerEnter();
    appendLog("已进入 Mac 屏幕（边缘移回或 Ctrl+Alt+Esc 返回本机） role=source ttlMs=" +
              std::to_string(grant.ttl) + " topology=" + std::to_string(grant.topologyGeneration), "INFO", "input");
}

void Engine::sendControllerEnter() {
    if (!controllerCapturing_ || !mainLink_) return;
    controllerEpoch_ = 1;
    controllerControlSeq_ = 0;
    controllerMotionSeq_ = 0;
    controllerDx_ = controllerDy_ = controllerScrollX_ = controllerScrollY_ = 0;
    controllerLastSentDx_ = controllerLastSentDy_ = 0;
    controllerLastSentScrollX_ = controllerLastSentScrollY_ = 0;
    controllerHeld_.clear();
    InputPacket packet;
    packet.binding = mainBinding_;
    packet.leaseId = controllerLeaseId_;
    packet.isMotion = false;
    packet.reliableKind = ReliableKind::enter;
    packet.controlSequence = ++controllerControlSeq_;
    packet.epoch = controllerEpoch_;
    packet.anchorX = controllerAnchorX_;
    packet.anchorY = controllerAnchorY_;
    if (fileDrag_ && fileDrag_->role == FileDrag::Role::source && fileDrag_->entered && !fileDrag_->released) {
        packet.held.push_back(InputControl::mouseButton(0));
        controllerHeld_.insert(packet.held.front());
    }
    sendInputPacket(packet);
}

void Engine::sendControllerMotion() {
    if (!controllerCapturing_) return;
    const bool changed = controllerDx_ != controllerLastSentDx_ ||
                         controllerDy_ != controllerLastSentDy_ ||
                         controllerScrollX_ != controllerLastSentScrollX_ ||
                         controllerScrollY_ != controllerLastSentScrollY_;
    if (!changed) return;
    noteRealtime();
    controllerMotionSeq_ += 1;
    InputPacket packet;
    packet.binding = mainBinding_;
    packet.leaseId = controllerLeaseId_;
    packet.isMotion = true;
    packet.motion.epoch = controllerEpoch_;
    packet.motion.sequence = controllerMotionSeq_;
    packet.motion.dx = controllerDx_;
    packet.motion.dy = controllerDy_;
    packet.motion.scrollX = controllerScrollX_;
    packet.motion.scrollY = controllerScrollY_;
    sendInputPacket(packet);
    controllerLastSentDx_ = controllerDx_;
    controllerLastSentDy_ = controllerDy_;
    controllerLastSentScrollX_ = controllerScrollX_;
    controllerLastSentScrollY_ = controllerScrollY_;
    controllerMotionDirty_ = false;
}

void Engine::sendControllerTransition(std::optional<SemanticInput> semantic, bool leave) {
    if (!controllerCapturing_ || !mainLink_) return;
    noteRealtime();
    const bool changed = controllerDx_ != controllerLastSentDx_ ||
                         controllerDy_ != controllerLastSentDy_ ||
                         controllerScrollX_ != controllerLastSentScrollX_ ||
                         controllerScrollY_ != controllerLastSentScrollY_;
    if (changed) controllerMotionSeq_ += 1;
    MotionSample finalSample;
    finalSample.epoch = controllerEpoch_;
    finalSample.sequence = controllerMotionSeq_;
    finalSample.dx = controllerDx_;
    finalSample.dy = controllerDy_;
    finalSample.scrollX = controllerScrollX_;
    finalSample.scrollY = controllerScrollY_;
    InputPacket packet;
    packet.binding = mainBinding_;
    packet.leaseId = controllerLeaseId_;
    packet.controlSequence = ++controllerControlSeq_;
    packet.anchorX = controllerAnchorX_;
    packet.anchorY = controllerAnchorY_;
    if (leave) {
        packet.reliableKind = ReliableKind::leave;
        packet.finalSample = finalSample;
    } else if (semantic) {
        packet.reliableKind = ReliableKind::transition;
        packet.finalSample = finalSample;
        packet.nextEpoch = controllerEpoch_ + 1;
        packet.semantic = *semantic;
        controllerEpoch_ += 1;
        controllerDx_ = controllerDy_ = controllerScrollX_ = controllerScrollY_ = 0;
        controllerLastSentDx_ = controllerLastSentDy_ = 0;
        controllerLastSentScrollX_ = controllerLastSentScrollY_ = 0;
        controllerMotionDirty_ = false;
    } else {
        return;
    }
    sendInputPacket(packet);
}

void Engine::stopControlMac(bool notifyPeer, const char* reason) {
    if (!controllerCapturing_ && !controllerRequesting_) return;
    if (fileDrag_ && fileDrag_->role == FileDrag::Role::source && !fileDrag_->released) {
        controllerRequesting_ = false;
        endFileDrag(1);
    }
    const bool wasCapturing = controllerCapturing_;
    consumedKeys_.clear();
    const auto heldCount = controllerHeld_.size();
    if (wasCapturing && notifyPeer) sendControllerTransition(std::nullopt, true);
    controllerCapturing_ = false;
    controllerRequesting_ = false;
    pendingCrossEntry_.reset();
    platform_.stopCapture();
    controllerLeaseId_ = Uuid{};
    controllerDisplayId_.clear();
    controllerHeld_.clear();
    controllerDx_ = controllerDy_ = controllerScrollX_ = controllerScrollY_ = 0;
    controllerLastSentDx_ = controllerLastSentDy_ = 0;
    controllerLastSentScrollX_ = controllerLastSentScrollY_ = 0;
    controllerMotionDirty_ = false;
    syncEdgeMonitor();
    appendLog(std::string("已返回本机 role=source reason=") + reason +
              " previous=" + (wasCapturing ? "capturing" : "requesting") +
              " held=" + std::to_string(heldCount) + " notify=" + std::to_string(wasCapturing && notifyPeer),
              "INFO", "input");
}

void Engine::refreshGameActivity() {
    const bool active = platform_.pollForegroundGame();
    if (active == gameActive_) return;
    gameActive_ = active;
    // Recreate the monitor with only the emergency key during play. On return
    // it samples a new local position instead of crossing from the pre-game one.
    if (edgeMonitorRunning_) {
        platform_.stopEdgeMonitor();
        edgeMonitorRunning_ = false;
    }
    lastEdgeKey_.clear();
    pointerPassUntil_ = 0;
    if (active) {
        if (controllerRequesting_ && mainLink_) mainLink_->gameCancelledRequests.insert(controllerRequestId_);
        stopControlMac(true, "foreground-game");
        if (lease_) revokeLease(11);  // leave, not a permission change
        if (fileDrag_ && !fileDrag_->released) endFileDrag(1);
    } else {
        boundaryCooldownUntil_ = nowMs() + 250;
    }
    broadcastControllerPresence(true);
    syncEdgeMonitor();
}

bool Engine::permitCrossing(const CrossingDecision& edge) {
    if (edge.sourceDevice == edge.targetDevice) return true;
    const auto now = nowMs();
    if (now < pointerPassUntil_) return true;
    if (pointerLocked_) return false;
    if (config_.pointer.fullScreenGuard && !controllerCapturing_ && platform_.foregroundFullscreen()) return false;
    const auto& opts = config_.pointer;
    if (opts.corners && edge.cornerFraction < std::min(opts.corners / 100.0, edge.seamFraction * .35)) {
        lastEdgeKey_.clear();
        return false;
    }
    if (!opts.resistance) return true;
    const auto key = edge.sourceDevice + "/" + edge.sourceDisplayId + "/" +
        edge.targetDevice + "/" + edge.targetDisplayId + "/" + std::to_string(static_cast<int>(edge.sourceEdge));
    if (lastEdgeKey_ != key || now - lastEdgeTime_ > 400) {
        edgePressure_ = 0;
    } else if (now - lastEdgeTime_ >= 85) {
        lastEdgeKey_.clear();
        return true;
    }
    lastEdgeKey_ = key;
    lastEdgeTime_ = now;
    edgePressure_ += std::min(8., edge.outward);
    if (edgePressure_ < (opts.resistance == 1 ? 16 : 36)) return false;
    lastEdgeKey_.clear();
    return true;
}

void Engine::pointerAction(int action) {
    refreshGameActivity();
    if (gameActive_ || sessionLocked_ || config_.inputEmergencyPaused || !config_.pointer.shortcuts || !screenCrossingEnabled_ || !mainActive_ ||
        roleMachine_.roleState(mainActive_, lease_.has_value()) != InputRoleState::activeController) return;
    if (action == 0) {
        pointerLocked_ = !pointerLocked_;
        pointerPassUntil_ = 0;
    } else if (action == 1) {
        pointerPassUntil_ = nowMs() + 5000;
    } else if (!fileDragActive() && std::none_of(controllerHeld_.begin(), controllerHeld_.end(),
                   [](const InputControl& c) { return !c.modifier(); })) {
        if (action == 3 && !localDisplays_.empty()) {
            pointerLocked_ = false;
            boundaryCooldownUntil_ = nowMs() + 250;
            stopControlMac(true, "home");
            const auto& local = localDisplays_.front();
            platform_.setCursorPosition(local.x + local.width / 2, local.y + local.height / 2);
        } else if (action == 2 && config_.peerIncludedInLayout && !roleMachine_.peerReceiverPaused()) {
            toggleControlMac();
        } else if (action >= 4 && action <= 12) {
            auto peers = trustStore_.trustedPeersSorted();
            std::sort(peers.begin(), peers.end(), [](const auto& a, const auto& b) {
                return deviceIdFingerprint(a.deviceId) < deviceIdFingerprint(b.deviceId);
            });
            const auto index = static_cast<std::size_t>(action - 4);
            if (index >= peers.size()) return;
            const auto& target = peers[index];
            if (target.deviceId != config_.peer) {
                auto* link = findActiveLinkForPeer(target.deviceId);
                if (!link || !target.peerIncludedInLayout || link->remoteDisplays.empty() ||
                    transferBusy() || clipboardFiles_.isActiveTransfer() ||
                    remoteViewerActive_ || bulk_ || controllerRequesting_) return;
#ifdef _WIN32
                if (remoteHost_ && remoteHost_->active()) return;
#endif
                stopControlMac(true, "shortcut");
                if (!switchPrimaryPeer(target.deviceId)) return;
            }
            if (config_.peerIncludedInLayout && !roleMachine_.peerReceiverPaused() &&
                roleMachine_.roleState(mainActive_, lease_.has_value()) == InputRoleState::activeController) startControlMac();
        }
    }
}

void Engine::handleCapture(const CaptureEvent& raw) {
    auto event = raw;
    if (!controllerCapturing_ || !mainLink_) return;
    if (event.control.type == InputControl::Type::key && event.control.page == 7 &&
        (event.kind == CaptureEvent::Kind::keyDown || event.kind == CaptureEvent::Kind::keyUp)) {
        auto& usage = event.control.usage;
        if (consumedKeys_.contains(usage)) {
            if (event.kind == CaptureEvent::Kind::keyUp) consumedKeys_.erase(usage);
            return;
        }
        auto held = [&](std::uint16_t u) {
            return controllerHeld_.contains(InputControl::key(7, u)) || controllerHeld_.contains(InputControl::key(7, u + 4));
        };
        if (config_.pointer.shortcuts && event.kind == CaptureEvent::Kind::keyDown &&
            (usage == 11 || usage == 15 || usage == 19 || (usage >= 30 && usage <= 39)) && held(225) && held(226) &&
            held(config_.pointer.swapModifiers ? 227 : 224) && !controllerHeld_.contains(event.control)) {
            consumedKeys_.insert(usage);
            pointerAction(usage == 15 ? 0 : usage == 19 ? 1 : usage == 39 ? 2 : usage == 11 ? 3 : usage - 26);
            return;
        }
        if (config_.pointer.swapModifiers && (usage == 224 || usage == 227 || usage == 228 || usage == 231))
            usage ^= 3;
    }
    if (event.kind == CaptureEvent::Kind::emergency) {
        boundaryCooldownUntil_ = nowMs() + 250;
        stopControlMac(true, "emergency");
        return;
    }
    switch (event.kind) {
        case CaptureEvent::Kind::keyDown:
        case CaptureEvent::Kind::buttonDown: {
            if (!event.control.valid()) return;
            const bool alreadyHeld = controllerHeld_.contains(event.control);
            if (!alreadyHeld) controllerHeld_.insert(event.control);
            sendControllerTransition(SemanticInput{alreadyHeld ? SemanticKind::repeat
                                                                : SemanticKind::press,
                                                   event.control, 0, 0},
                                     false);
            break;
        }
        case CaptureEvent::Kind::keyUp:
        case CaptureEvent::Kind::buttonUp: {
            if (!event.control.valid()) return;
            if (!controllerHeld_.contains(event.control)) return;
            controllerHeld_.erase(event.control);
            if (fileDrag_ && fileDrag_->role == FileDrag::Role::source && event.control == InputControl::mouseButton(0))
                fileDrag_->released = true;
            sendControllerTransition(SemanticInput{SemanticKind::release, event.control, 0, 0}, false);
            break;
        }
        case CaptureEvent::Kind::move: {
            const double scale = std::max(1.0, localDisplayScale_) * 100.0 / config_.pointer.gain;
            const double dx = static_cast<double>(event.dx) / scale;
            const double dy = static_cast<double>(event.dy) / scale;
            const double prevX = controllerAnchorX_;
            const double prevY = controllerAnchorY_;
            const double rawNextX = prevX + dx;
            const double rawNextY = prevY + dy;

            CrossingDecision cross;
            if (nowMs() >= boundaryCooldownUntil_ && config_.peerIncludedInLayout &&
                config_.trusted) {
                std::lock_guard lock(layoutMutex_);
                cross = screenLayout_.decideCrossing(deviceIdFingerprint(config_.peer),
                                                     controllerDisplayId_, prevX, prevY, rawNextX,
                                                     rawNextY, false);
            }
            if (cross.crossed && ((fileDrag_ && !fileDrag_->released) || permitCrossing(cross))) {
                refreshGameActivity();
                if (gameActive_) return;
                if (cross.targetIsLocal) {
                    boundaryCooldownUntil_ = nowMs() + 100;
                    stopControlMac(true, "crossed-back");
                    platform_.setCursorPosition(cross.entryX, cross.entryY);
                    syncEdgeMonitor();
                    return;
                }
                if ((!fileDrag_ || fileDrag_->released) && cross.targetDisplayId != controllerDisplayId_) {
                    boundaryCooldownUntil_ = nowMs() + 100;
                    stopControlMac(true, "display-switch");
                    startControlMac(cross.targetDisplayId,
                                    std::make_pair(cross.entryX, cross.entryY));
                    return;
                }
            }

            controllerAnchorX_ = std::clamp(rawNextX,
                                            controllerBoundsX_,
                                            controllerBoundsX_ + std::max(0.0, controllerBoundsW_ - 1.0));
            controllerAnchorY_ = std::clamp(rawNextY,
                                            controllerBoundsY_,
                                            controllerBoundsY_ + std::max(0.0, controllerBoundsH_ - 1.0));
            // The motion stream and the next button anchor must describe the
            // same displacement, including reversals within one send interval.
            controllerDx_ += controllerAnchorX_ - prevX;
            controllerDy_ += controllerAnchorY_ - prevY;
            controllerMotionDirty_ = true;
            if (nowMs() - controllerLastMotionAt_ >= motionInterval()) {
                controllerLastMotionAt_ = nowMs();
                sendControllerMotion();
            }
            break;
        }
        case CaptureEvent::Kind::scroll: {
            SemanticInput semantic;
            semantic.kind = SemanticKind::discreteScroll;
            semantic.x = event.scrollX;
            semantic.y = event.scrollY;
            sendControllerTransition(semantic, false);
            break;
        }
        default:
            break;
    }
}

bool Engine::acceptsFreeHandoff() const {
    return !gameActive_ && !config_.inputEmergencyPaused && !sessionLocked_ && config_.freeHandoff &&
           (config_.shareLocalKeyboard || config_.shareLocalMouse) && mainActive_ && mainLink_ && identity_ &&
           (mainCapabilities_ & capInput) && (mainCapabilities_ & capInputEnvironment) &&
           screenCrossingEnabled_ && config_.peerIncludedInLayout && !peerTargets_.empty() &&
           !controllerCapturing_ && !controllerRequesting_ &&
           roleMachine_.peerLocality() != PeerLinkLocality::remoteTunnel && roleMachine_.peerIsSameDesk() &&
           !roleMachine_.receiverPausedByUser() && !roleMachine_.peerReceiverPaused() &&
           roleMachine_.roleState(mainActive_, lease_.has_value()) != InputRoleState::activeController;
}

// Claim only after a physical seam crossing, a validated OLE drag or an explicit
// keyboard switch. The normal lease request still authorizes all outgoing input.
bool Engine::claimForCrossing() {
    if (config_.freeHandoff && (sessionLocked_ || config_.inputEmergencyPaused ||
        !roleMachine_.peerIsSameDesk() || roleMachine_.peerLocality() == PeerLinkLocality::remoteTunnel ||
        roleMachine_.receiverPausedByUser() || roleMachine_.peerReceiverPaused())) return false;
    if (roleMachine_.roleState(mainActive_, lease_.has_value()) == InputRoleState::activeController) return true;
    if (!acceptsFreeHandoff() || !held_.empty()) return false;
    handleCommand(EngineCommand{.kind = EngineCommand::Kind::takeOverController});
    return roleMachine_.roleState(mainActive_, lease_.has_value()) == InputRoleState::activeController;
}

void Engine::handleEdgeSample(const EdgeSample& sample) {
    if (gameActive_ || config_.inputEmergencyPaused || sessionLocked_) return;
    if (sample.localActivation) {
        refreshGameActivity();
        if (!acceptsFreeHandoff() || !held_.empty() || fileDragActive() ||
            !(sample.keyboardActivation ? config_.shareLocalKeyboard : config_.shareLocalMouse)) return;
        // All role changes, including revocation, stay serialized on the engine
        // thread. Do not retain or resend the click/key that selected this PC.
        handleCommand(EngineCommand{.kind = EngineCommand::Kind::takeOverController});
        return;
    }
    if (!config_.shareLocalMouse || !mainActive_ || !mainLink_ || !identity_ || !screenCrossingEnabled_ ||
        !config_.peerIncludedInLayout || peerTargets_.empty() || controllerCapturing_ ||
        controllerRequesting_ || roleMachine_.peerReceiverPaused()) {
        return;
    }
    if (roleMachine_.roleState(mainActive_, lease_.has_value()) != InputRoleState::activeController &&
        (!acceptsFreeHandoff() || !held_.empty() || fileDragActive())) return;
    if (nowMs() < boundaryCooldownUntil_) return;

    CrossingDecision decision;
    {
        std::lock_guard lock(layoutMutex_);
        const auto* localDisp = screenLayout_.localDisplayAt(sample.prevX, sample.prevY);
        if (!localDisp) localDisp = screenLayout_.localDisplayAt(sample.curX, sample.curY);
        if (!localDisp) return;
        decision = screenLayout_.decideCrossing(deviceIdFingerprint(identity_->deviceId),
                                                localDisp->displayId, sample.prevX, sample.prevY,
                                                sample.curX, sample.curY, true);
    }
    if (decision.crossed && !decision.targetIsLocal && (sample.leftButtonHeld || permitCrossing(decision))) {
        refreshGameActivity();
        if (gameActive_) return;
        boundaryCooldownUntil_ = nowMs() + 100;
        if (sample.leftButtonHeld) {
            // An active file drag, a text selection and a moved window all
            // arrive with the left button held. Require an actual OLE object.
            if (!lease_ && !fileDragActive() && fileDragAllowed()) {
                FileDrag drag;
                drag.edge = decision;
                drag.activity = nowMs();
                if (platform_.startFileDrag(drag.job, true)) fileDrag_ = std::move(drag);
            }
            return;
        }
        if (fileDrag_ && fileDrag_->role == FileDrag::Role::probe) endFileDrag(1);
        if (fileDragActive() || !claimForCrossing()) return;
        startControlMac(decision.targetDisplayId, std::make_pair(decision.entryX, decision.entryY));
    }
}

void Engine::syncEdgeMonitor() {
    const auto role = roleMachine_.roleState(mainActive_, lease_.has_value());
    if (role != loggedInputRole_) {
        appendLog(std::string("键鼠角色 ") + roleStateName(loggedInputRole_) + " -> " + roleStateName(role) +
                  " active=" + std::to_string(mainActive_) + " peerPaused=" +
                  std::to_string(roleMachine_.peerReceiverPaused()) + " targets=" +
                  std::to_string(peerTargets_.size()), "INFO", "input");
        loggedInputRole_ = role;
    }
    const bool monitorEscape = config_.groupPauseEnabled && !config_.inputEmergencyPaused && !sessionLocked_ &&
        (mainActive_ || lease_) && (role != InputRoleState::waitingForController || lease_);
    platform_.setGroupPauseMonitor(monitorEscape);
    if (monitorEscape && platform_.consumeGroupPauseHold()) {
        pauseInputGroup(nullptr);
        return;
    }
    const bool handoffOnly = acceptsFreeHandoff();
    platform_.setSharedDevices(config_.shareLocalKeyboard, config_.shareLocalMouse);
    platform_.setHandoffOnly(handoffOnly);
    const bool shouldRun = handoffOnly || (monitorEscape && !controllerCapturing_) ||
        (!gameActive_ && !config_.inputEmergencyPaused && !sessionLocked_ && config_.shareLocalMouse &&
        mainActive_ && (mainCapabilities_ & capInput) != 0 && role == InputRoleState::activeController &&
        screenCrossingEnabled_ && config_.peerIncludedInLayout && !peerTargets_.empty() &&
        !controllerCapturing_ && !controllerRequesting_ && !lease_.has_value());
    if (shouldRun && !edgeMonitorRunning_) {
        edgeMonitorRunning_ = platform_.startEdgeMonitor([this](const EdgeSample& s) {
            EngineCommand cmd;
            cmd.kind = EngineCommand::Kind::edgeSample;
            cmd.edgeSample = s;
            post(std::move(cmd));
        });
        if (!edgeMonitorRunning_ && !edgeStartFailureLogged_) {
            appendLog("跨屏边缘监听启动失败", "WARN", "input");
        } else if (edgeMonitorRunning_ && edgeStartFailureLogged_) {
            appendLog("跨屏边缘监听已恢复", "INFO", "input");
        }
        edgeStartFailureLogged_ = !edgeMonitorRunning_;
    } else if (!shouldRun && edgeMonitorRunning_) {
        platform_.stopEdgeMonitor();
        edgeMonitorRunning_ = false;
    }
}

Engine::SavedOffset Engine::currentLayoutOffset() const {
    SavedOffset saved;
    if (config_.hasPeerLayoutOffset)
        saved.offset = std::make_pair(config_.peerLayoutOffsetX, config_.peerLayoutOffsetY);
    if (const auto* peer = trustStore_.findTrusted(config_.peer)) saved.layout = peer->layout.payload;
    return saved;
}

void Engine::restoreLayoutOffset(bool redo) {
    if (!config_.trusted || layoutHistoryPeer_ != config_.peer || !config_.peerIncludedInLayout ||
        controllerCapturing_ || controllerRequesting_ || fileDragActive() ||
        (!config_.freeHandoff && roleMachine_.roleState(mainActive_, lease_.has_value()) != InputRoleState::activeController)) return;
    auto& source = redo ? layoutRedo_ : layoutUndo_;
    auto& destination = redo ? layoutUndo_ : layoutRedo_;
    if (source.empty()) return;
    destination.push_back(currentLayoutOffset());
    auto saved = std::move(source.back());
    source.pop_back();
    config_.hasPeerLayoutOffset = saved.offset.has_value();
    config_.peerLayoutOffsetX = saved.offset ? saved.offset->first : 0;
    config_.peerLayoutOffsetY = saved.offset ? saved.offset->second : 0;
    if (auto* peer = trustStore_.findTrustedMutable(config_.peer))
        peer->layout.payload = std::move(saved.layout);
    rebuildScreenLayout();
    saveLayoutEdit();
    syncEdgeMonitor();
}

void Engine::saveLayoutEdit() {
    // Only deliberate edits, undo and redo advance the shared version. The
    // UI's layoutRevision_ also changes on display and role changes.
    if (auto* peer = trustStore_.findTrustedMutable(config_.peer)) {
        peer->layout.revision = std::max(epochMs(), peer->layout.revision + 1);
        std::lock_guard lock(layoutMutex_);
        peer->layout.payload = screenLayout_.encodeLayoutSync(peer->layout.revision).value_or(Bytes{});
    }
    saveConfig();
}

void Engine::refreshLayoutScene() {
    if (!identity_ || !config_.trusted) return;
    const bool primary = mainActive_ && mainLink_ && !mainLink_->failed && mainLink_->peerId == config_.peer &&
                         roleMachine_.peerLocality() != PeerLinkLocality::remoteTunnel;
    // On a wired desk, wait for the paired peer's presence before selecting
    // its Wi-Fi scene or a direct-link fallback. Do not switch on disconnect.
    if (!localSsid_ && (!primary || ((mainCapabilities_ & capInputEnvironment) &&
        (!mainLink_->lastInputPresenceAt || nowMs() - mainLink_->lastInputPresenceAt > 12000)))) return;
    const auto& ssid = localSsid_ ? localSsid_ : mainLink_->sharedDeskSsid;
    const std::string source = ssid ? "wifi:" + *ssid :
        roleMachine_.peerLocality() == PeerLinkLocality::thunderboltDirect ? "thunderbolt" : "default";
    if (source != layoutSceneSource_) {
        Bytes seed;
        append(seed, identity_->deviceId);
        append(seed, source);
        layoutSceneKey_ = hex(sha256(seed));
        layoutSceneSource_ = source;
        if (mainLink_) mainLink_->resetLayoutSession(true);
        layoutHistoryPeer_.reset();
        layoutUndo_.clear();
        layoutRedo_.clear();
        lastEdgeKey_.clear();
    }
    auto* peer = trustStore_.findTrustedMutable(config_.peer);
    if (!peer || peer->layout.scene == layoutSceneKey_) return;
    if (peer->layout.scene.empty()) {
        // Migrate the old, unscoped offset exactly once.
        peer->layout.scene = layoutSceneKey_;
        if (peer->layout.hasOffset || peer->layout.revision > 1) saveConfig();
        return;
    }
    if (controllerRequesting_ || controllerCapturing_ || fileDragActive() || platform_.leftButtonHeld() ||
        (lease_ && (!canSyncLayout() || !mainLink_->receiverAllowsLayout(*this)))) return;
    auto& scenes = peer->otherLayouts;
    auto found = std::find_if(scenes.begin(), scenes.end(), [&](const auto& item) {
        return item.scene == layoutSceneKey_;
    });
    PeerLayoutRecord next;
    if (found != scenes.end()) {
        next = std::move(*found);
        scenes.erase(found);
    } else next.scene = layoutSceneKey_;
    if (peer->layout.hasOffset || peer->layout.revision > 1) scenes.push_back(std::move(peer->layout));
    if (scenes.size() > previousLayoutScenes) scenes.erase(scenes.begin());
    peer->layout = std::move(next);
    config_.hasPeerLayoutOffset = peer->layout.hasOffset;
    config_.peerLayoutOffsetX = peer->layout.x;
    config_.peerLayoutOffsetY = peer->layout.y;
    rebuildScreenLayout();
    saveConfig();
}

bool Engine::layoutPeerReady() const {
    return !config_.inputEmergencyPaused && !sessionLocked_ &&
           config_.trusted && config_.peerIncludedInLayout && identity_ && mainActive_ &&
           mainLink_ && !mainLink_->failed && !mainLink_->isMesh && mainLink_->peerId == config_.peer &&
           mainLink_->inputBinding == mainBinding_ && (mainCapabilities_ & capInput) &&
           (mainCapabilities_ & capScreenLayoutSync) && roleMachine_.peerIsSameDesk() &&
           !roleMachine_.receiverPausedByUser() && !roleMachine_.peerReceiverPaused() &&
           (!(mainCapabilities_ & capInputEnvironment) ||
            (mainLink_->lastInputPresenceAt && nowMs() - mainLink_->lastInputPresenceAt <= 12000)) &&
           roleMachine_.peerLocality() != PeerLinkLocality::remoteTunnel;
}

bool Engine::canSyncLayout() const {
    return config_.freeHandoff && layoutPeerReady();
}

bool Engine::canProjectLayout(bool receiving) const {
    if (!layoutPeerReady() || !mainLink_->localTopology || !mainLink_->remoteTopology ||
        peerTargets_.empty() || localDisplays_.empty() || (receiving && !mainLink_->layoutPreviewAvailable))
        return false;
    if (config_.freeHandoff) return true;
    const auto role = roleMachine_.roleState(mainActive_, lease_.has_value());
    if (!receiving) return role == InputRoleState::activeController;
    return role == InputRoleState::controlled && roleMachine_.peerIsController() &&
           roleMachine_.electedMeshController().empty() && (!lease_ || lease_->peer == mainLink_->peerId);
}

void Engine::publishLayoutProjection(const ScreenLayoutEngine* preview) {
    // Use only this machine's native monitor bounds. Each directed seam is
    // normalized against its own scaled frame, including negative desktops.
    Json::Array segments;
    if (preview) {
        for (const auto& seam : preview->seams()) {
            if (!seam.crossDevice) continue;
            const auto* display = preview->findDisplay(seam.sourceDevice, seam.sourceDisplayId);
            if (!display || !display->isLocal) continue;
            const auto& frame = display->frame;
            const auto& bounds = display->nativeBounds;
            const bool vertical = isVerticalEdge(seam.sourceEdge);
            const double origin = vertical ? frame.y : frame.x;
            const double length = vertical ? frame.height : frame.width;
            if (length <= 0) continue;
            const double from = std::clamp((seam.overlapLow - origin) / length, 0.0, 1.0);
            const double to = std::clamp((seam.overlapHigh - origin) / length, 0.0, 1.0);
            if (to <= from) continue;
            segments.emplace_back(Json::Object{
                {"edge", edgeName(seam.sourceEdge)}, {"x", bounds.x}, {"y", bounds.y},
                {"width", bounds.width}, {"height", bounds.height}, {"from", from}, {"to", to}});
        }
    }
    std::string json = "{}";
    if (!segments.empty())
        json = Json(Json::Object{{"name", config_.peerName}, {"segments", std::move(segments)}}).dump();
    std::lock_guard lock(layoutMutex_);
    if (projectionJson_ == json) return;
    projectionJson_ = std::move(json);
    projectionRevision_.fetch_add(1, std::memory_order_release);
}

void Engine::projectLayout(const EngineCommand& command) {
    if (!mainLink_) return;
    auto& link = *mainLink_;
    auto& projection = link.projection;
    const auto now = nowMs();
    if (command.projectionKind == 3) {
        if (projection.localUntil) {
            projection.lingering = true;
            projection.localUntil = now + projectionLingerMs;
        }
        return;
    }
    std::optional<ScreenLayoutEngine> preview;
    if (command.projectionKind && command.layoutRevision == layoutRevision_ && canProjectLayout(false) &&
        !controllerRequesting_ && !controllerCapturing_ && link.receiverAllowsLayout(*this) && !fileDragActive()) {
        if (command.projectionKind == 1) {
            preview = screenLayout_.scaled(command.layoutScale);
        } else if (command.projectionKind == 2 && std::isfinite(command.dx) && std::isfinite(command.dy)) {
            preview = screenLayout_;
            if (!preview->commitMovePeer(command.dx, command.dy)) preview.reset();
        }
    }
    // Never turn a preview into a saved edit, even when the pointer stops.
    auto payload = preview ? preview->encodeLayoutSync(std::max<std::uint64_t>(1, layoutRevision_)) : std::nullopt;
    if (!payload) {
        if (projection.localUntil) {
            projection.localUntil = 0;
            if (link.layoutPreviewAvailable) projection.outbound = Bytes{};
            publishLayoutProjection(nullptr);
        }
        return;
    }
    projection.lingering = false;
    projection.localUntil = now + projectionTimeoutMs;
    projection.remoteUntil = 0;
    projection.inbound.reset();
    publishLayoutProjection(&*preview);
    if (link.layoutPreviewAvailable) projection.outbound = std::move(payload);
}

void Engine::tickLayoutProjection(std::uint64_t now) {
    if (!mainLink_) {
        if (projectionJson_ != "{}") publishLayoutProjection(nullptr);
        return;
    }
    auto& link = *mainLink_;
    auto& projection = link.projection;
    if (projectionJson_ == "{}" && !projection.inbound && !projection.outbound) return;
    const bool receiving = !projection.localUntil && !projection.outbound;
    if (!canProjectLayout(receiving)) {
        projection = {};
        publishLayoutProjection(nullptr);
        return;
    }
    if (projection.localUntil && now >= projection.localUntil) {
        projection.localUntil = 0;
        if (link.layoutPreviewAvailable) projection.outbound = Bytes{};
    }
    if (projection.inbound && (projection.inbound->empty() || now >= projection.nextRead)) {
        auto payload = std::move(*projection.inbound);
        projection.inbound.reset();
        if (payload.empty()) {
            projection.remoteUntil = 0;
        } else {
            projection.nextRead = now + projectionIntervalMs;
            // Validate the peer identity, display IDs, bounds and seam geometry
            // on a scratch copy. Never update the active layout or its sync state.
            auto preview = screenLayout_;
            if (canProjectLayout(true) && preview.applyLayoutSync(payload)) {
                if (projection.localUntil) {
                    projection.localUntil = 0;
                    projection.outbound = Bytes{};
                }
                projection.remoteUntil = now + projectionTimeoutMs;
                publishLayoutProjection(&preview);
            }
        }
    }
    if (!projection.localUntil && now >= projection.remoteUntil && projectionJson_ != "{}")
        publishLayoutProjection(nullptr);

    if (!projection.outbound || (!projection.outbound->empty() && now < projection.nextSend)) return;
    InputLeaseMessage message;
    message.kind = LeaseKind::layoutPreview;
    message.generation = link.remoteTopology;
    message.payload = std::move(*projection.outbound);
    projection.outbound.reset();
    projection.nextSend = now + projectionIntervalMs;
    try {
        auto body = encodeControlInputLease(mainBinding_, encodeInputLease(message));
        if (body.size() > mainPeerReceiveMaximum_) return;
        // Keep just the latest intermediate frame while reliable input is backed up.
        if (!message.payload.empty() && (link.outOffset < link.out.size() ||
            !link.mux.canSendImmediately(link.controlId, 4 + body.size()))) {
            projection.outbound = std::move(message.payload);
            return;
        }
        sendControl(body);
    } catch (const std::exception&) {
        // A later frame refreshes the projection. Expiry covers a lost end.
    }
}

void Engine::syncLayout(std::uint64_t now) {
    if (!mainLink_) return;
    auto& link = *mainLink_;
    if (!canSyncLayout()) {
        link.resetLayoutSync();
        return;
    }
    // A wired peer may still be debouncing its borrowed Wi-Fi scene when
    // the first announcement arrives. Retry once, without creating an edit.
    if (link.repeatInitialLayoutAt && now >= link.repeatInitialLayoutAt) {
        link.repeatInitialLayoutAt = 0;
        link.sentLayoutRevision = 0;
    }
    auto* peer = trustStore_.findTrustedMutable(config_.peer);
    if (!peer || peer->layout.scene != layoutSceneKey_ ||
        (!link.pendingLayout && link.sentLayoutRevision == peer->layout.revision)) return;
    // Keep an update queued through outbound control, held inputs and drags.
    if (peerTargets_.empty() || localDisplays_.empty() || controllerRequesting_ || controllerCapturing_ ||
        !link.receiverAllowsLayout(*this) || fileDragActive() || platform_.leftButtonHeld()) return;

    if (link.pendingLayout) {
        auto incoming = std::move(*link.pendingLayout);
        link.pendingLayout.reset();
        const auto revision = incoming.generation;
        bool reply = revision < peer->layout.revision;
        if (!reply) {
            ScreenLayoutEngine candidate;
            {
                std::lock_guard lock(layoutMutex_);
                candidate = screenLayout_;
            }
            if (candidate.applyLayoutSync(incoming.payload) && candidate.peerOffset()) {
                const auto& displays = candidate.displays();
                const bool same = std::all_of(displays.begin(), displays.end(), [&](const LayoutDisplay& d) {
                    const auto* current = screenLayout_.findDisplay(d.deviceFingerprint, d.displayId);
                    return current && std::abs(current->frame.x - d.frame.x) < 0.001 &&
                        std::abs(current->frame.y - d.frame.y) < 0.001 &&
                        std::abs(current->frame.width - d.frame.width) < 0.001 &&
                        std::abs(current->frame.height - d.frame.height) < 0.001;
                });
                const bool newer = revision > peer->layout.revision;
                // Device IDs sort in the same order as their uppercase hex fingerprints.
                reply = !newer && !same && identity_->deviceId > config_.peer;
                if (!reply && (newer || !same)) {
                    // Persist only this pair, retargeted to the local coordinate system.
                    auto local = candidate.encodeLayoutSync(revision);
                    if (!local) return;
                    peer->layout.revision = revision;
                    peer->layout.payload = std::move(*local);
                    config_.hasPeerLayoutOffset = true;
                    config_.peerLayoutOffsetX = candidate.peerOffset()->first;
                    config_.peerLayoutOffsetY = candidate.peerOffset()->second;
                    if (!same) {
                        layoutUndo_.clear();
                        layoutRedo_.clear();
                        lastEdgeKey_.clear();
                        std::lock_guard lock(layoutMutex_);
                        screenLayout_ = std::move(candidate);
                        ++layoutRevision_;
                    }
                    saveConfig();
                }
                if (!reply) {
                    link.sentLayoutRevision = revision;
                    link.layoutOffered = true;
                    link.repeatInitialLayoutAt = 0;
                }
            }
        }
        // A peer may have just re-enabled sharing. Answer a stale announcement
        // once per version, never echo a version we accepted.
        if (reply && link.answeredLayoutRevision != peer->layout.revision) {
            link.answeredLayoutRevision = peer->layout.revision;
            if (!link.repeatInitialLayoutAt) link.sentLayoutRevision = 0;
        }
    }
    if (link.sentLayoutRevision == peer->layout.revision || now < link.nextLayoutAttempt) return;
    link.nextLayoutAttempt = now + 1000;
    try {
        InputLeaseMessage message;
        message.kind = LeaseKind::layoutSync;
        message.generation = peer->layout.revision;
        {
            std::lock_guard lock(layoutMutex_);
            auto layout = screenLayout_.encodeLayoutSync(message.generation);
            if (!layout) return;
            message.payload = std::move(*layout);
        }
        auto body = encodeControlInputLease(mainBinding_, encodeInputLease(message));
        if (body.size() > mainPeerReceiveMaximum_) return;
        sendControl(body);
        if (!link.layoutOffered) link.repeatInitialLayoutAt = now + 5000;
        link.layoutOffered = true;
        link.sentLayoutRevision = message.generation;
        link.nextLayoutAttempt = 0;
    } catch (const std::exception&) {
        appendLog("屏幕排布暂未同步，将自动重试", "WARN", "input");
    }
}

void Engine::rebuildScreenLayout() {
    if (!config_.trusted || layoutHistoryPeer_ != config_.peer || !config_.peerIncludedInLayout) {
        layoutUndo_.clear();
        layoutRedo_.clear();
        layoutHistoryPeer_.reset();
    }
    const std::string localFp = identity_ ? deviceIdFingerprint(identity_->deviceId) : "local";
    const std::string peerFp = config_.trusted ? deviceIdFingerprint(config_.peer) : "";
    const auto& peerDisplays = !peerTargets_.empty() ? peerTargets_ : config_.cachedPeerDisplays;
    std::optional<std::pair<double, double>> savedOffset;
    if (config_.hasPeerLayoutOffset) {
        savedOffset = std::make_pair(config_.peerLayoutOffsetX, config_.peerLayoutOffsetY);
    }
    std::lock_guard lock(layoutMutex_);
    screenLayout_.rebuild(localFp, localDisplays_, localDisplayScale_, peerFp, peerDisplays,
                          config_.peerIncludedInLayout && !peerDisplays.empty(), savedOffset);
    if (config_.trusted && config_.peerIncludedInLayout) {
        const auto* peer = trustStore_.findTrusted(config_.peer);
        if (peer && !peer->layout.payload.empty()) screenLayout_.applyLayoutSync(peer->layout.payload, true);
    }
    ++layoutRevision_;
}

void Engine::refreshWifiSsid(std::uint64_t now, bool force, bool broadcastOnChange) {
    if (!force && lastWifiSsidPoll_ != 0 && now >= lastWifiSsidPoll_ &&
        now - lastWifiSsidPoll_ < 5000) {
        return;
    }
    lastWifiSsidPoll_ = now;
    std::optional<std::string> fresh;
    try {
        fresh = sanitizeWifiSsid(platform_.currentWifiSsid());
    } catch (...) {
        fresh.reset();
    }
    const bool changed = (fresh != localSsid_);
    if (changed) {
        localSsid_ = std::move(fresh);
    }
    if (changed || force) {
        roleMachine_.setLocalSsid(localSsid_);
    }
    if (changed && broadcastOnChange && identity_) {
        bool anyPeer = mainActive_;
        if (!anyPeer) {
            for (const auto& [_, session] : meshSessions_) {
                if (session.active) {
                    anyPeer = true;
                    break;
                }
            }
        }
        if (anyPeer) broadcastControllerPresence(true);
    }
}

void Engine::syncPeerLinkContext() {
    PeerLinkLocality locality = PeerLinkLocality::unknown;
    if (mainLink_) {
        const std::string remoteAddr = peerRemoteAddress(mainLink_->tls, mainLink_->host);
        locality = classifyPeerLinkLocality(remoteAddr, localAddresses_);
    }
    roleMachine_.setPeerLinkContext(locality, config_.peerIncludedInLayout);
    refreshLayoutScene();
}

void Engine::broadcastControllerPresence(bool force) {
    if (!identity_) return;
    (void)force;
    lastPresenceSent_ = nowMs();
    try {
        sendEnvironmentLease(roleMachine_.presenceMessage(identity_->deviceId));
    } catch (...) {
    }
}

// Every Mac elects the controller from all peers' presence. A mesh link that advertises
// capInputEnvironment but stays silent splits the election: one Mac elects us, another never sees us.
void Engine::sendEnvironmentLease(const InputLeaseMessage& requested) {
    auto message = requested;
    if (message.kind == LeaseKind::controllerPresence && (gameActive_ || config_.inputEmergencyPaused))
        message.receiverPaused = true;
    const bool isSelection = (message.kind == LeaseKind::controllerSelection);
    if (mainActive_ && (mainCapabilities_ & capInputEnvironment) != 0) {
        if (!isSelection || roleMachine_.peerIsSameDesk()) {
            sendLease(message);
        }
    }
    try {
        const auto encoded = encodeInputLease(message);
        for (auto& [_, session] : meshSessions_) {
            if (!session.active || !session.link || (session.capabilities & capInputEnvironment) == 0) continue;
            if (isSelection) {
                const auto locality = classifyPeerLinkLocality(
                    peerRemoteAddress(session.link->tls, session.link->host), localAddresses_);
                if (locality == PeerLinkLocality::remoteTunnel) continue;
            }
            sendControlOnLink(*session.link, encodeControlInputLease(session.binding, encoded));
        }
    } catch (const std::exception& e) {
        appendLog(std::string("发送网内设备主控状态失败: ") + e.what(), "ERROR", "network");
    }
}

void Engine::sendLocalWallpapers() {
    if (!mainActive_ || !mainLink_ || (mainCapabilities_ & capWallpaperPull) == 0) return;
    if (localWallpaperBytes_.empty()) refreshLocalWallpaper();
    if (localWallpaperBytes_.empty() || localWallpaperBytes_.size() > inputWallpaperMaximum) return;
    for (const auto& d : localDisplays_) {
        InputLeaseMessage msg;
        msg.kind = LeaseKind::displayWallpaper;
        msg.displayId = d.id;
        msg.payload = localWallpaperBytes_;
        try {
            sendLease(msg);
        } catch (...) {
        }
    }
}

void Engine::requestPeerWallpapers() {
    if (!mainActive_ || !mainLink_ || (mainCapabilities_ & capWallpaperPull) == 0) return;
    InputLeaseMessage req;
    req.kind = LeaseKind::requestWallpapers;
    try {
        sendLease(req);
    } catch (...) {
    }
}

void Engine::refreshLocalWallpaper() {
    try {
        auto jpeg = platform_.localWallpaperJpeg();
        if (jpeg.empty() || jpeg.size() > inputWallpaperMaximum) return;
        if (jpeg == localWallpaperBytes_ && !localWallpaperPath_.empty()) return;
        localWallpaperBytes_ = std::move(jpeg);
        std::error_code ec;
        const auto dirPath = toPath(directory_ + "/wallpapers");
        std::filesystem::create_directories(dirPath, ec);
        const auto filePath = dirPath / "local.jpg";
        const auto tmpPath = dirPath / "local.jpg.tmp";
        std::ofstream out(tmpPath, std::ios::binary | std::ios::trunc);
        if (out) {
            out.write(reinterpret_cast<const char*>(localWallpaperBytes_.data()),
                      static_cast<std::streamsize>(localWallpaperBytes_.size()));
            out.flush();
            out.close();
            std::filesystem::rename(tmpPath, filePath, ec);
            if (ec) {
                std::filesystem::remove(filePath, ec);
                std::filesystem::rename(tmpPath, filePath, ec);
            }
            localWallpaperPath_ = pathUtf8(filePath);
            ++wallpaperRevision_;
        }
    } catch (...) {
    }
}

void Engine::appendLog(const std::string& line, const char* level, const char* category) {
    auto entry = timestamp() + " " + level + " app [" + category + "] " + line;
    log_.push_back(entry);
    while (log_.size() > 200) log_.pop_front();
    platform_.log(entry);
    snapshotDirty_ = true;
}

void Engine::setPhase(EnginePhase phase, const std::string& status) {
    phase_ = phase;
    status_ = status;
    updateSnapshot();
}

void Engine::refreshLocalDisplays() {
    try {
        auto displays = platform_.displays();
        const double scale = platform_.displayScale();
        const bool validScale = std::isfinite(scale) && scale >= 0.5 && scale <= 6.0;
        const bool changed = (validScale && localDisplayScale_ != scale) ||
            !std::is_permutation(localDisplays_.begin(), localDisplays_.end(), displays.begin(), displays.end(),
            [](const DisplayDescriptor& a, const DisplayDescriptor& b) {
                return a.id == b.id && a.name == b.name && a.x == b.x && a.y == b.y && a.width == b.width && a.height == b.height &&
                       a.scale == b.scale;
            });
        // Polling an unchanged desktop must not invalidate a live resize gesture.
        if (!changed) return;
        localDisplays_ = std::move(displays);
        if (validScale) localDisplayScale_ = scale;
        rebuildScreenLayout();
        if (mainActive_ && mainLink_ && (mainCapabilities_ & capInput)) announceTargets(*mainLink_);
    } catch (...) {
    }
}

void Engine::syncShelfParticipation() {
    const bool supported = supportsTransfer() && (mainCapabilities_ & capSharedShelf);
    const bool syncSupported = supported && (mainCapabilities_ & capSharedShelfSync);
    const auto role = roleMachine_.roleState(mainActive_, lease_.has_value());
    const bool controller = (mainCapabilities_ & capInput) && role == InputRoleState::activeController && config_.peerIncludedInLayout && !roleMachine_.peerReceiverPaused();
    const bool controlled = (mainCapabilities_ & capInput) && role == InputRoleState::controlled && roleMachine_.peerIsController() && !roleMachine_.receiverPausedByUser();
    shelf_.configure(supported ? std::optional(mainBinding_) : std::nullopt,
        config_.fileShelfEnabled && supported && roleMachine_.peerIsSameDesk() && (controller || controlled),
        syncSupported);
}

void Engine::tickShelfDirect() {
    if (shelfDirectIds_.empty()) return;
    if (shelfDirectOffer_) {
        const auto state = transfer_.snapshot();
        if (state.offerId != *shelfDirectOffer_ || state.phase == FileTransferPhase::failed || state.phase == FileTransferPhase::declined) {
            shelf_.error(state.error.empty() ? "发送未完成，文件仍在暂存区" : state.error);
            shelfDirectIds_.clear(); shelfDirectOffer_.reset(); return;
        }
        if (state.phase != FileTransferPhase::completed) return;
        shelfDirectIds_.pop_front(); shelfDirectOffer_.reset(); shelf_.error({});
    }
    if (shelfDirectIds_.empty()) return;
    const auto path = shelf_.path(shelfDirectIds_.front());
    if (path && supportsTransfer() && transfer_.send(*path)) { shelfDirectOffer_ = transfer_.snapshot().offerId; return; }
    shelf_.error("无法发送此项目，请检查源文件和设备连接"); shelfDirectIds_.clear();
}

void Engine::observeTransferHistory() {
    const auto snap = transfer_.snapshot();
    const bool terminal = snap.phase == FileTransferPhase::completed ||
                          snap.phase == FileTransferPhase::declined ||
                          snap.phase == FileTransferPhase::failed;
    if (terminal && (snap.phase != lastTransferPhase_ || snap.offerId != lastTransferOfferId_)) {
        if (!snap.filename.empty() || !snap.error.empty()) {
            TransferRecord rec;
            rec.id = uuidString(randomUuid());
            rec.filename = snap.filename.empty() ? "文件传输" : snap.filename;
            rec.outgoing = snap.outgoing;
            rec.phase = snap.phase;
            rec.totalBytes = snap.totalBytes;
            rec.savedPath = pathUtf8(snap.savedPath);
            rec.error = snap.error;
            rec.completedAtMs = epochMs();
            if (snap.outgoing && manualSources_ && snap.offerId == manualOffer_) {
                rec.recipient = std::move(manualRecipient_);
                rec.sources = std::move(manualSources_);
            }
            transferHistory_.push_front(std::move(rec));
            while (transferHistory_.size() > 30) transferHistory_.pop_back();
        }
    }
    if (manualSources_ && (terminal || snap.offerId != manualOffer_)) manualSources_.reset();
    lastTransferPhase_ = snap.phase;
    lastTransferOfferId_ = snap.offerId;
}

bool Engine::hasSnapshotChanges() {
    std::uint64_t histRev = 0;
    {
        std::lock_guard lock(historyMutex_);
        histRev = history_.revision();
    }
    const auto xfer = displayedTransfer();
    const auto roleState = roleMachine_.roleState(mainActive_, lease_.has_value());
    const bool pairingOpen =
        pairingListener_.isOpen() ||
        (pairingAsAcceptor_ && (initialLink_ != nullptr || pinnedListener_.isOpen() ||
                                pinnedLink_ != nullptr) &&
         !pairCommitted_);
    const std::int64_t currentPing = mainActive_ ? pingRttMs_ : -1;
    std::lock_guard lock(snapshotMutex_);
    if (snapshot_.phase != phase_ || snapshot_.connected != mainActive_ ||
        snapshot_.newPairingPaused != config_.newPairingPaused ||
        snapshot_.fileShelfEnabled != config_.fileShelfEnabled ||
        snapshot_.clipboardFilesEnabled != config_.clipboardFilesEnabled ||
        snapshot_.shelfRevision != shelf_.revision() ||
        snapshot_.historyRevision != histRev || snapshot_.pingRttMs != currentPing ||
        snapshot_.wallpaperRevision != wallpaperRevision_ ||
        snapshot_.layoutRevision != layoutRevision_ ||
        snapshot_.pairingWindowOpen != pairingOpen ||
        snapshot_.waitingForPeerConnection != (mainListener_.isOpen() && !mainActive_) ||
        snapshot_.pendingPairRequest.has_value() != pendingPairRequest_.has_value() ||
        snapshot_.controlling != (controllerCapturing_ || controllerRequesting_) ||
        snapshot_.controlledByMac != lease_.has_value() ||
        snapshot_.gameActive != gameActive_ ||
        snapshot_.inputRoleState != roleState ||
        snapshot_.pointer != config_.pointer || snapshot_.pointerLocked != pointerLocked_ ||
        snapshot_.groupPauseEnabled != config_.groupPauseEnabled ||
        snapshot_.inputEmergencyPaused != config_.inputEmergencyPaused ||
        snapshot_.freeHandoff != config_.freeHandoff ||
        snapshot_.handoffReady != acceptsFreeHandoff() ||
        snapshot_.fileDragAvailable != (!gameActive_ && fileDragAllowed()) ||
        snapshot_.shareLocalKeyboard != config_.shareLocalKeyboard ||
        snapshot_.shareLocalMouse != config_.shareLocalMouse ||
        snapshotMeshController_ != roleMachine_.electedMeshController() ||
        snapshot_.remoteViewAvailable != supportsRemoteView() ||
        snapshot_.transferAvailable != supportsTransfer() ||
        snapshot_.transfer.phase != xfer.phase ||
        snapshot_.transfer.offerId != xfer.offerId ||
        snapshot_.transfer.transferredBytes != xfer.transferredBytes ||
        snapshot_.transfer.totalBytes != xfer.totalBytes ||
        snapshot_.transferHistory.size() != transferHistory_.size() ||
        snapshot_.localDisplays.size() != localDisplays_.size() ||
        snapshot_.localAddresses.size() != localAddresses_.size() ||
        snapshot_.log.size() != log_.size()) {
        return true;
    }
    return false;
}

void Engine::updateSnapshot() {
    std::uint64_t histRev = 0;
    std::string toggledFavoriteId;
    {
        std::lock_guard lock(historyMutex_);
        histRev = history_.revision();
        toggledFavoriteId = history_.toggledFavoriteId();
    }
    const auto roleState = roleMachine_.roleState(mainActive_, lease_.has_value());
    const bool sharingEnabled = !gameActive_ && !config_.inputEmergencyPaused;
    const bool inputAllowed = sharingEnabled && roleMachine_.shouldAllowIncomingControl(
        mainActive_, (mainCapabilities_ & capInputEnvironment) != 0);
    const std::string peerLabel = config_.peerName.empty() ? "Mac" : config_.peerName;
    const std::string activeRemote = controllerCapturing_ ? controllerDisplayId_ : std::string();
    Json layoutJson;
    {
        std::lock_guard lock(layoutMutex_);
        layoutJson = screenLayout_.toJson(localDeviceName_, peerLabel,
                                          mainActive_ && !peerTargets_.empty(), activeRemote);
    }
    std::vector<DiscoveredDevice> nearby;
    for (const auto& d : discoveredDevices_) {
        if (d.purpose != DiscoveryPurpose::pairing && d.purpose != DiscoveryPurpose::presence) continue;
        if (trustStore_.findTrusted(d.deviceId) != nullptr) continue;
        nearby.push_back(d);
    }

    // Build full multi-peer snapshot list aligned with PeerTrustStore
    const auto sortedTrusted = trustStore_.trustedPeersSorted();
    std::map<DeviceId, std::string> nameByDevice;
    for (const auto& rec : sortedTrusted) nameByDevice[rec.deviceId] = rec.name();
    std::vector<PeerStateSnapshot> peerSnapshots;
    peerSnapshots.reserve(sortedTrusted.size());
    std::size_t onlineCount = 0;
    for (const auto& rec : sortedTrusted) {
        PeerStateSnapshot ps;
        ps.deviceKey = deviceIdFingerprint(rec.deviceId);
        ps.name = rec.name();
        ps.screenLinkEnabled = screenLinkPeers_.contains(rec.deviceId);
        if (auto* link = findActiveLinkForPeer(rec.deviceId)) {
            ps.transferAvailable = link->transferAvailable;
            ps.systemAudioAvailable = link->systemAudioAvailable;
            ps.systemAudioMode = link->systemAudioMode;
            ps.playbackVolume = link->playbackVolume;
            ps.systemAudioStatus = link->systemAudioStatus;
            ps.trendAvailable = link->trendAvailable && !sessionLocked_;
            ps.shareTrend = link->shareTrend;
            const auto now = nowMs();
            auto describe = [&](std::uint64_t window) {
                const auto local = link->localTrend.summary(now, window);
                const auto remote = link->peerTrend.summary(now, window);
                return (local.empty() ? std::string("本机 · 暂无样本") : "本机 " + local)
                    + (remote.empty() ? std::string{} : "\n对方 " + remote);
            };
            ps.shortTrend = describe(60000);
            ps.longTrend = describe(300000);
            ps.screenLinkAvailable = link->screenLinkAvailable;
            ps.screenLinkStatus = link->screenLinkStatus;
        }
        ps.trustedAtEpochSeconds = rec.trustedAtEpochSeconds;
        ps.isNetworkIntroduced = rec.isNetworkIntroduced();
        if (rec.introducedBy.has_value()) {
            ps.introducedByKey = deviceIdFingerprint(*rec.introducedBy);
            if (auto nit = nameByDevice.find(*rec.introducedBy); nit != nameByDevice.end()) {
                ps.introducedByName = nit->second;
            }
        }
        ps.clipboardSend = rec.clipboardSend;
        ps.clipboardReceive = rec.clipboardReceive;
        ps.isPrimary = config_.trusted && rec.deviceId == config_.peer;
        if (ps.isPrimary) {
            ps.connected = mainActive_;
            ps.connecting = !mainActive_ && mainLink_ != nullptr;
            ps.waitingForConnection = mainListener_.isOpen() && !mainActive_;
            ps.pingRttMs = mainActive_ ? pingRttMs_ : -1;
            ps.mainCapabilities = mainActive_ ? mainCapabilities_ : 0;
            ps.host = config_.host;
            ps.mainPort = config_.mainPort;
            ps.listenPort = mainListener_.isOpen() ? mainListener_.port() : 0;
            ps.clipboardEnabled = config_.clipboardEnabled;
            ps.inputAllowed = inputAllowed;
            ps.status = status_;
        } else if (auto it = meshSessions_.find(rec.deviceId); it != meshSessions_.end()) {
            const auto& s = it->second;
            ps.connected = s.active;
            ps.connecting = !s.active && s.link != nullptr;
            ps.waitingForConnection = s.listener.isOpen() && !s.active;
            ps.pingRttMs = s.active ? s.pingRttMs : -1;
            ps.mainCapabilities = s.active ? s.capabilities : 0;
            ps.host = (s.link && !s.link->host.empty()) ? s.link->host : rec.host;
            ps.mainPort = rec.mainPort;
            ps.listenPort = s.listener.isOpen() ? s.listener.port() : 0;
            ps.clipboardEnabled = config_.clipboardEnabled;
            ps.inputAllowed = sharingEnabled && s.active && roleMachine_.allowsMeshController(ps.deviceKey);
            if (s.active) {
                ps.status = "已连接 " + ps.name;
            } else if (s.link) {
                ps.status = "正在连接 " + ps.name + "…";
            } else if (s.listener.isOpen()) {
                ps.status = "正在等待 " + ps.name + " 连接…";
            } else if (!s.lastError.empty()) {
                ps.status = s.lastError;
            } else {
                ps.status = "离线";
            }
        } else {
            ps.host = rec.host;
            ps.mainPort = rec.mainPort;
            ps.clipboardEnabled = config_.clipboardEnabled;
            ps.inputAllowed = rec.inputAllowed;
            ps.status = "离线";
        }
        if (ps.connected) ++onlineCount;
        peerSnapshots.push_back(std::move(ps));
    }

    std::lock_guard lock(snapshotMutex_);
    snapshot_.phase = phase_;
    snapshot_.status = status_;
    snapshot_.localDeviceName = localDeviceName_;
    snapshot_.dataDirectory = directory_;
    snapshot_.trusted = !sortedTrusted.empty();
    snapshot_.connected = mainActive_;
    snapshot_.discoveryReady = discovery_.isRunning();
    snapshot_.pairingWindowOpen =
        pairingListener_.isOpen() ||
        (pairingAsAcceptor_ && (initialLink_ != nullptr || pinnedListener_.isOpen() ||
                                pinnedLink_ != nullptr) &&
         !pairCommitted_);
    snapshot_.pairingListenPort = pairingListener_.isOpen() ? pairingListener_.port() : 0;
    snapshot_.mainListenPort = mainListener_.isOpen() ? mainListener_.port() : 0;
    snapshot_.waitingForPeerConnection = mainListener_.isOpen() && !mainActive_;
    snapshot_.pendingPairRequest = pendingPairRequest_;
    snapshot_.nearbyDevices = std::move(nearby);
    snapshot_.localAddresses = localAddresses_;
    snapshot_.remoteViewAvailable = supportsRemoteView();
    snapshot_.transferAvailable = supportsTransfer();
    snapshot_.pingRttMs = mainActive_ ? pingRttMs_ : -1;
    snapshot_.mainCapabilities = mainActive_ ? mainCapabilities_ : 0;
    snapshot_.historyRevision = histRev;
    snapshot_.toggledFavoriteId = std::move(toggledFavoriteId);
    snapshot_.localDisplays = localDisplays_;
    snapshot_.peerDisplays = !peerTargets_.empty() ? peerTargets_ : config_.cachedPeerDisplays;
    snapshot_.newPairingPaused = config_.newPairingPaused;
    snapshot_.fileShelfEnabled = config_.fileShelfEnabled;
    snapshot_.clipboardFilesEnabled = config_.clipboardFilesEnabled;
    snapshot_.shelf = shelf_.snapshot(); snapshot_.shelfRevision = shelf_.revision();
    snapshot_.transfer = displayedTransfer();
    snapshot_.transferHistory.assign(transferHistory_.begin(), transferHistory_.end());
    snapshot_.peerName = config_.peerName;
    snapshot_.peerFingerprint = config_.trusted ? deviceIdFingerprint(config_.peer) : "";
    snapshot_.clipboardEnabled = config_.clipboardEnabled;
    snapshot_.gameActive = gameActive_;
    snapshot_.inputAllowed = inputAllowed;
    snapshot_.canControl = sharingEnabled && mainActive_ && (mainCapabilities_ & capInput) != 0 &&
                           !peerTargets_.empty() && !lease_.has_value() &&
                           roleState == InputRoleState::activeController;
    snapshot_.controlling = controllerCapturing_ || controllerRequesting_;
    snapshot_.controlledByMac = lease_.has_value();
    snapshotMeshController_ = roleMachine_.electedMeshController();
    const auto controllerKey = lease_ ? deviceIdFingerprint(lease_->peer) : snapshotMeshController_;
    const auto controller = std::find_if(peerSnapshots.begin(), peerSnapshots.end(), [&](const auto& peer) {
        return peer.deviceKey == controllerKey;
    });
    snapshot_.inputControllerName = controller != peerSnapshots.end() ? controller->name : config_.peerName;
    snapshot_.inputRoleState = roleState;
    snapshot_.groupPauseEnabled = config_.groupPauseEnabled;
    snapshot_.inputEmergencyPaused = config_.inputEmergencyPaused;
    snapshot_.freeHandoff = config_.freeHandoff;
    snapshot_.handoffReady = acceptsFreeHandoff();
    snapshot_.fileDragAvailable = !gameActive_ && fileDragAllowed();
    snapshot_.shareLocalKeyboard = config_.shareLocalKeyboard;
    snapshot_.shareLocalMouse = config_.shareLocalMouse;
    snapshot_.localControllerEnabled = roleMachine_.localControllerEnabled();
    snapshot_.pointer = config_.pointer;
    snapshot_.pointerLocked = pointerLocked_;
    snapshot_.canUndoLayout = !layoutUndo_.empty() && layoutHistoryPeer_ == config_.peer;
    snapshot_.canRedoLayout = !layoutRedo_.empty() && layoutHistoryPeer_ == config_.peer;
    snapshot_.screenCrossingEnabled = screenCrossingEnabled_;
    snapshot_.peerIncludedInLayout = config_.peerIncludedInLayout;
    snapshot_.peerReceiverPaused = roleMachine_.peerReceiverPaused();
    snapshot_.activeRemoteDisplayId = activeRemote;
    snapshot_.localWallpaperPath = localWallpaperPath_;
    snapshot_.remoteWallpapers = remoteWallpapers_;
    snapshot_.wallpaperRevision = wallpaperRevision_;
    snapshot_.layoutRevision = layoutRevision_;
    snapshot_.screenLayout = std::move(layoutJson);
    snapshot_.host = config_.host;
    snapshot_.mainPort = config_.mainPort;
    snapshot_.sentControl = sentControl_;
    snapshot_.receivedControl = receivedControl_;
    snapshot_.peers = std::move(peerSnapshots);
    snapshot_.activePeerKey = config_.trusted ? deviceIdFingerprint(config_.peer) : "";
    snapshot_.onlinePeerCount = onlineCount;
    snapshot_.totalPeerCount = sortedTrusted.size();
    snapshot_.log.assign(log_.begin(), log_.end());
    snapshotDirty_ = false;
    snapshotRevision_.fetch_add(1, std::memory_order_release);
}

void Engine::setSystemAudio(Link& link, int mode) {
    if (!link.systemAudioAvailable || mode < audioOff || mode > audioPlay) return;
    snapshotDirty_ = true;
    if (mode != audioOff) {
        if (sessionLocked_ || !platform_.inputDesktopAvailable()) return;
        const auto conflicts = [&](const Link* other) {
            return other && other != &link && !other->failed &&
                other->systemAudioMode != audioOff && other->systemAudioMode != mode;
        };
        if ((mainActive_ && conflicts(mainLink_.get())) ||
            std::any_of(meshSessions_.begin(), meshSessions_.end(), [&](const auto& entry) {
                return entry.second.active && conflicts(entry.second.link.get());
            })) {
            link.systemAudioStatus = "请先关闭其他设备上相反方向的声音共享，以免回音";
            return;
        }
    }
    const auto previous = link.systemAudioMode;
    link.systemAudioMode = mode;
    link.audioPort.reset();
    link.lastAudioFrame = 0;
    link.systemAudioStatus.clear();
    if ((previous == audioPlay) != (mode == audioPlay)) {
        try {
            sendControlOnLink(link, systemAudioFrame(link.inputBinding, mode == audioPlay ? 1 : 0));
        } catch (const std::exception&) {
            link.systemAudioMode = audioOff;
            link.systemAudioStatus = "声音订阅未送达，请重新连接";
        }
    }
}

void Engine::receiveSystemAudio(Link& link, const ControlEnvelope& envelope) {
    if (!link.systemAudioAvailable || sessionLocked_ || envelope.binding != link.inputBinding ||
        findActiveLinkForPeer(link.peerId) != &link || !trustStore_.findTrusted(link.peerId)) return;
    const auto& data = envelope.payload;
    if (data.size() == 1 && data.front() <= 1) {
        link.systemAudioSubscribed = data.front() == 1;
        if (!link.systemAudioSubscribed && link.systemAudioMode == audioShare) link.audioPort.reset();
    } else if (data.size() == 1 + SystemAudioPort::frameBytes && data.front() == 2 &&
               link.systemAudioMode == audioPlay && link.audioPort) {
        link.lastAudioFrame = nowMs();
        noteRealtime();
        Bytes samples(data.begin() + 1, data.end());
        for (std::size_t i = 0; i < samples.size(); i += 2) {
            const auto value = static_cast<std::int16_t>(samples[i] | (samples[i + 1] << 8));
            const auto scaled = static_cast<std::uint16_t>(value * link.playbackVolume / 100);
            samples[i] = static_cast<std::uint8_t>(scaled);
            samples[i + 1] = static_cast<std::uint8_t>(scaled >> 8);
        }
        link.audioPort->push(std::move(samples));
    }
}

void Engine::tickSystemAudio(std::uint64_t now) {
    const auto advance = [&](Link& link, bool active) {
        if (link.screenRequest && now >= link.screenRequestDeadline) {
            link.screenRequest.reset();
            link.screenLinkStatus = "未收到回执，请在对方设备确认状态";
            snapshotDirty_ = true;
        }
        if (!link.systemAudioAvailable) return;
        if (sessionLocked_ || !active || link.failed) link.systemAudioSubscribed = false;
        if (link.systemAudioMode == audioOff) return;
        if (sessionLocked_ || !active || link.failed || !trustStore_.findTrusted(link.peerId) ||
            !platform_.inputDesktopAvailable()) {
            setSystemAudio(link, audioOff);
            return;
        }
        auto status = [&](const char* message) {
            if (link.systemAudioStatus == message) return;
            link.systemAudioStatus = message;
            snapshotDirty_ = true;
        };
        const bool sharing = link.systemAudioMode == audioShare;
        if (sharing && !link.systemAudioSubscribed) {
            link.audioPort.reset();
            status("等待对方选择播放本机声音");
            return;
        }
        if (!link.audioPort) {
            try { link.audioPort = systemAudio_.attach(sharing); }
            catch (const std::exception&) {
                setSystemAudio(link, audioOff);
                status("无法启动音频线程，请重试");
                return;
            }
        }
        if (link.audioPort->failed) {
            setSystemAudio(link, audioOff);
            status("系统音频设备不可用，请检查默认输出设备后重试");
            return;
        }
        if (!link.audioPort->ready) {
            status("正在启动音频设备…");
            return;
        }
        if (!sharing) {
            status(link.lastAudioFrame && now - link.lastAudioFrame < 1500
                ? "正在接收对方的系统声音" : "已订阅，等待对方分享并播放声音");
            return;
        }
        status("正在共享本机系统声音");
        for (const auto& frame : link.audioPort->drain()) {
            noteRealtime();
            if (link.outOffset < link.out.size() ||
                !link.mux.canSendImmediately(link.controlId, 4 + 26 + frame.size())) break;
            try { sendControlOnLink(link, systemAudioFrame(link.inputBinding, 2, frame)); }
            catch (const std::exception&) { break; }
        }
    };
    if (mainLink_) advance(*mainLink_, mainActive_);
    for (auto& [_, session] : meshSessions_) {
        if (session.link) advance(*session.link, session.active);
    }
}

bool Engine::isSharingInput(Link& link) {
    auto* rec = trustStore_.findTrusted(link.peerId);
    if (!rec || !link.inputBinding.generation || findActiveLinkForPeer(link.peerId) != &link ||
        !link.lastInputPresenceAt || nowMs() - link.lastInputPresenceAt > 12000) return false;
    const bool included = link.isMesh ? rec->peerIncludedInLayout : config_.peerIncludedInLayout;
    const auto locality = classifyPeerLinkLocality(peerRemoteAddress(link.tls, link.host), localAddresses_);
    if (locality == PeerLinkLocality::remoteTunnel ||
        !isPeerOnSameDesk(roleMachine_.localSsid(), link.sharedDeskSsid, locality, included)) return false;
    if (lease_ && lease_->peer == link.peerId && lease_->binding == link.inputBinding) return true;
    const auto role = roleMachine_.roleState(mainActive_, lease_.has_value());
    return included && role != InputRoleState::waitingForController && role != InputRoleState::controlledPaused;
}

void Engine::pauseInputGroup(Link* sender) {
    if (!config_.groupPauseEnabled || config_.inputEmergencyPaused || sessionLocked_) return;
    if (sender) {
        if (!sender->groupPauseAvailable || !isSharingInput(*sender)) return;
    } else {
        // Only a physical Escape hold may originate a broadcast. Received commands are never forwarded.
        bool participating = false;
        for (const auto& [peer, _] : trustStore_.peers()) {
            auto* link = findActiveLinkForPeer(peer);
            if (!link || !isSharingInput(*link)) continue;
            participating = true;
            if (!link->groupPauseAvailable) continue;
            Bytes body{groupPauseTag};
            append(body, link->inputBinding.session);
            storeLE64(body, link->inputBinding.generation);
            body.push_back(1);
            try { sendControlOnLink(*link, body); } catch (...) { }
        }
        if (!participating) return;
    }
    config_.inputEmergencyPaused = true;
    platform_.setGroupPauseMonitor(false);
    endFileDrag(1);
    stopControlMac(true, "group-pause");
    if (lease_) revokeLease(3);
    saveConfig();
    broadcastControllerPresence(true);
    syncEdgeMonitor();
    appendLog("键鼠共享已紧急暂停，只能在本机恢复", "WARN", "input");
}

void Engine::sendScreenAction(const DeviceId& peer, bool lock) {
    auto* link = findActiveLinkForPeer(peer);
    if (!link || !link->screenLinkAvailable || !screenLinkPeers_.contains(peer) ||
        !trustStore_.findTrusted(peer) || !link->inputBinding.generation) return;
    try {
        snapshotDirty_ = true;
        link->screenRequest = randomUuid();
        link->waitingForUnlock = false;
        link->requestedLock = lock;
        link->screenRequestDeadline = nowMs() + 4000;
        link->screenLinkStatus = "正在等待对方回应…";
        sendControlOnLink(*link, screenActionFrame(link->inputBinding,
            lock ? ScreenAction::lock : ScreenAction::wakeForAuthentication, *link->screenRequest));
    } catch (const std::exception&) {
        link->screenRequest.reset();
        link->screenLinkStatus = "发送失败，请检查连接";
    }
}

void Engine::recordTrend(Link& link, std::int64_t ms, bool remote) {
    const auto value = static_cast<std::uint16_t>(std::clamp<std::int64_t>(ms, 0, 65535));
    auto& series = remote ? link.peerTrend : link.localTrend;
    if (sessionLocked_ || !series.record(nowMs(), value)) return;
    snapshotDirty_ = true;
    if (remote || !link.trendAvailable || !link.shareTrend || link.outOffset < link.out.size()) return;
    Bytes body{trendTag};
    append(body, link.inputBinding.session);
    storeLE64(body, link.inputBinding.generation);
    storeLE16(body, value);
    try { sendControlOnLink(link, body); } catch (...) { }
}

void Engine::receiveScreenAction(Link& link, const ControlEnvelope& envelope) {
    if (!link.screenLinkAvailable || envelope.payload.size() != 17 || envelope.binding != link.inputBinding ||
        !trustStore_.findTrusted(link.peerId) || findActiveLinkForPeer(link.peerId) != &link) return;
    const auto kind = static_cast<ScreenAction>(envelope.payload.front());
    Uuid request{};
    std::copy_n(envelope.payload.begin() + 1, request.size(), request.begin());
    const auto now = nowMs();
    if (kind == ScreenAction::lock || kind == ScreenAction::wakeForAuthentication) {
        auto response = ScreenAction::unavailable;
        if (!screenLinkPeers_.contains(link.peerId)) {
            response = ScreenAction::denied;
        } else if (now >= link.nextScreenActionAt) {
            link.nextScreenActionAt = now + 1000;
#ifdef _WIN32
            if (kind == ScreenAction::lock) {
                if (!sessionLocked_ && platform_.inputDesktopAvailable() && LockWorkStation()) {
                    suppressScreenLockUntil_ = now + 5000;
                    response = ScreenAction::lockRequested;
                }
            } else if (sessionLocked_) {
                if (SetThreadExecutionState(ES_DISPLAY_REQUIRED)) {
                    link.unlockReceipt = request;
                    link.unlockReceiptDeadline = now + 30000;
                    suppressNextWake_ = true;
                    response = ScreenAction::wakeRequested;
                }
            } else if (platform_.inputDesktopAvailable()) {
                response = ScreenAction::alreadyActive;
            }
#endif
        }
        try { sendControlOnLink(link, screenActionFrame(envelope.binding, response, request)); }
        catch (const std::exception&) { appendLog("锁屏联动回执未送达", "WARN", "network"); }
        return;
    }
    if (!link.screenRequest || request != *link.screenRequest || now >= link.screenRequestDeadline) return;
    switch (kind) {
        case ScreenAction::lockRequested:
            if (!link.requestedLock) return;
            link.screenLinkStatus = "对方已请求系统锁屏，结果以设备为准"; break;
        case ScreenAction::wakeRequested:
            if (link.requestedLock) return;
            if (link.waitingForUnlock) return;
            link.screenLinkStatus = "已请求唤醒，等待对方系统验证身份";
            link.waitingForUnlock = true;
            link.screenRequestDeadline = now + 30000;
            snapshotDirty_ = true;
            return;
        case ScreenAction::unlocked:
            if (!link.waitingForUnlock || link.requestedLock) return;
            link.screenLinkStatus = "对方系统已确认会话解锁";
            break;
        case ScreenAction::alreadyActive:
            if (link.requestedLock) return;
            link.screenLinkStatus = "对方已处于活动会话"; break;
        case ScreenAction::denied: link.screenLinkStatus = "对方未允许联动，请在对方设备页开启"; break;
        case ScreenAction::unavailable: link.screenLinkStatus = "对方系统不可用或请求过于频繁"; break;
        default: return;
    }
    link.screenRequest.reset();
    snapshotDirty_ = true;
}

void Engine::sendControlOnLink(Link& link, const Bytes& body) {
    if (link.controlId == 0 || link.failed) return;
    Bytes framed;
    storeLE32(framed, static_cast<std::uint32_t>(body.size()));
    append(framed, body);
    link.mux.enqueue(link.controlId, framed);
    ++sentControl_;
    pumpWrites(link);
}

bool Engine::sendMeshClipboardOffer(MeshPeerSession& session,
                                    const std::map<std::string, Bytes>& /*usable*/,
                                    const ClipboardOffer& baseOffer,
                                    const std::map<Uuid, Bytes>& blobs, bool force) {
    if (!session.active || !session.link || (session.capabilities & capClipboard) == 0 || !canSendClipboard(session.peerId)) return false;
    if (baseOffer.concealed && (session.capabilities & capClipboardConcealed) == 0) return false;
    if (!force && !session.lastOfferedHash.empty() &&
        baseOffer.contentHash == session.lastOfferedHash) {
        return false;
    }
    try {
        if (session.outgoingClip) {
            ClipboardMessage withdraw;
            withdraw.kind = ClipboardKind::withdraw;
            withdraw.offerId = session.outgoingClip->offer.entryId;
            sendControlOnLink(
                *session.link,
                encodeControlClipboard(session.binding, encodeClipboardMessage(withdraw)));
        }
        OutgoingClip out;
        out.offer = baseOffer;
        out.blobs = blobs;
        out.deadline = nowMs() + baseOffer.retentionMilliseconds;
        session.outgoingClip = std::move(out);
        session.lastOfferedHash = baseOffer.contentHash;
        ClipboardMessage msg;
        msg.kind = ClipboardKind::offer;
        msg.offer = baseOffer;
        sendControlOnLink(*session.link,
                          encodeControlClipboard(session.binding, encodeClipboardMessage(msg)));
        return true;
    } catch (const std::exception&) {
        appendLog("发送网内设备剪贴板失败", "ERROR", "clipboard");
        return false;
    }
}

void Engine::receiveMeshClipboard(MeshPeerSession& session, const ClipboardMessage& message) {
    if (!session.link) return;
    const auto* trustedRec = trustStore_.findTrusted(session.peerId);
    const std::string peerLabel = trustedRec ? trustedRec->name() : std::string("Mac");
    switch (message.kind) {
        case ClipboardKind::offer: {
            const auto& offer = message.offer;
            if (offer.source != session.peerId) return;
            if (!canReceiveClipboard(session.peerId)) {
                ClipboardMessage receipt;
                receipt.kind = ClipboardKind::receipt;
                receipt.offerId = offer.entryId;
                receipt.status = ClipboardStatus::permissionDenied;
                sendControlOnLink(
                    *session.link,
                    encodeControlClipboard(session.binding, encodeClipboardMessage(receipt)));
                return;
            }
            std::size_t total = 0;
            bool supported = true;
            for (const auto& r : offer.representations) {
                if (!supportedClipboardType(r.type)) supported = false;
                total += r.byteCount;
            }
            const bool concealedDisallowed =
                offer.concealed && (session.capabilities & capClipboardConcealed) == 0;
            if (!supported || concealedDisallowed || total > clipboardMainBlobMaximum) {
                ClipboardMessage receipt;
                receipt.kind = ClipboardKind::receipt;
                receipt.offerId = offer.entryId;
                receipt.status = ClipboardStatus::unavailable;
                sendControlOnLink(
                    *session.link,
                    encodeControlClipboard(session.binding, encodeClipboardMessage(receipt)));
                return;
            }
            ClipboardMessage receipt;
            receipt.kind = ClipboardKind::receipt;
            receipt.offerId = offer.entryId;
            receipt.status = ClipboardStatus::accepted;
            sendControlOnLink(*session.link,
                              encodeControlClipboard(session.binding, encodeClipboardMessage(receipt)));
            IncomingClip job;
            job.offer = offer;
            job.deadline = nowMs() + offer.retentionMilliseconds;
            job.baseLocalSerial = platform_.clipboardSerial();
            job.sourceName = peerLabel;
            for (const auto& r : offer.representations) {
                if (r.hasInline) job.downloaded[r.type] = r.inlineBytes;
            }
            session.incomingClip = std::move(job);
            startMeshClipboardDownload(session, *session.incomingClip);
            break;
        }
        case ClipboardKind::pull: {
            if (!canSendClipboard(session.peerId) || !session.outgoingClip || message.offerId != session.outgoingClip->offer.entryId) {
                ClipboardMessage unavail;
                unavail.kind = ClipboardKind::unavailable;
                unavail.requestId = message.requestId;
                unavail.status = ClipboardStatus::unavailable;
                sendControlOnLink(
                    *session.link,
                    encodeControlClipboard(session.binding, encodeClipboardMessage(unavail)));
                return;
            }
            const auto it = session.outgoingClip->blobs.find(message.blobId);
            if (it == session.outgoingClip->blobs.end() || message.offset > it->second.size()) {
                ClipboardMessage unavail;
                unavail.kind = ClipboardKind::unavailable;
                unavail.requestId = message.requestId;
                unavail.status = ClipboardStatus::unavailable;
                sendControlOnLink(
                    *session.link,
                    encodeControlClipboard(session.binding, encodeClipboardMessage(unavail)));
                return;
            }
            const auto end =
                std::min<std::size_t>(message.offset + clipboardChunkMaximum, it->second.size());
            ClipboardMessage chunk;
            chunk.kind = ClipboardKind::chunk;
            chunk.requestId = message.requestId;
            chunk.offset = message.offset;
            chunk.chunk.assign(it->second.begin() + static_cast<std::ptrdiff_t>(message.offset),
                               it->second.begin() + static_cast<std::ptrdiff_t>(end));
            chunk.final = end == it->second.size();
            sendControlOnLink(*session.link,
                              encodeControlClipboard(session.binding, encodeClipboardMessage(chunk)));
            break;
        }
        case ClipboardKind::chunk: {
            if (!canReceiveClipboard(session.peerId) || !session.incomingClip || message.requestId != session.incomingClip->requestId) return;
            if (message.offset != session.incomingClip->currentBytes.size()) {
                session.incomingClip.reset();
                return;
            }
            session.incomingClip->currentBytes.insert(session.incomingClip->currentBytes.end(),
                                                      message.chunk.begin(), message.chunk.end());
            if (!message.final) {
                ClipboardMessage pull;
                pull.kind = ClipboardKind::pull;
                pull.offerId = session.incomingClip->offer.entryId;
                const auto rep = std::find_if(
                    session.incomingClip->offer.representations.begin(),
                    session.incomingClip->offer.representations.end(),
                    [&](const ClipboardRepresentation& r) {
                        return r.type == session.incomingClip->currentType;
                    });
                if (rep == session.incomingClip->offer.representations.end()) {
                    session.incomingClip.reset();
                    return;
                }
                pull.blobId = rep->blobId;
                pull.requestId = session.incomingClip->requestId;
                pull.offset = static_cast<std::uint32_t>(session.incomingClip->currentBytes.size());
                sendControlOnLink(
                    *session.link,
                    encodeControlClipboard(session.binding, encodeClipboardMessage(pull)));
                return;
            }
            const auto rep = std::find_if(
                session.incomingClip->offer.representations.begin(),
                session.incomingClip->offer.representations.end(),
                [&](const ClipboardRepresentation& r) {
                    return r.type == session.incomingClip->currentType;
                });
            if (rep == session.incomingClip->offer.representations.end() ||
                session.incomingClip->currentBytes.size() != rep->byteCount ||
                sha256(session.incomingClip->currentBytes) != rep->sha256) {
                session.incomingClip.reset();
                return;
            }
            session.incomingClip->downloaded[session.incomingClip->currentType] =
                session.incomingClip->currentBytes;
            session.incomingClip->currentBytes.clear();
            session.incomingClip->currentType.clear();
            startMeshClipboardDownload(session, *session.incomingClip);
            break;
        }
        case ClipboardKind::unavailable:
            if (session.incomingClip && message.requestId == session.incomingClip->requestId)
                session.incomingClip.reset();
            break;
        case ClipboardKind::withdraw:
            if (session.incomingClip && session.incomingClip->offer.entryId == message.offerId)
                session.incomingClip.reset();
            if (session.outgoingClip && session.outgoingClip->offer.entryId == message.offerId) {
                session.outgoingClip.reset();
                session.lastOfferedHash.clear();
            }
            break;
        case ClipboardKind::receipt:
            break;
    }
}

void Engine::startMeshClipboardDownload(MeshPeerSession& session, IncomingClip& job) {
    if (!session.link) return;
    for (const auto& r : job.offer.representations) {
        if (job.downloaded.contains(r.type)) continue;
        job.currentType = r.type;
        job.requestId = randomUuid();
        job.currentBytes.clear();
        ClipboardMessage pull;
        pull.kind = ClipboardKind::pull;
        pull.offerId = job.offer.entryId;
        pull.blobId = r.blobId;
        pull.requestId = job.requestId;
        pull.offset = 0;
        try {
            sendControlOnLink(*session.link,
                              encodeControlClipboard(session.binding, encodeClipboardMessage(pull)));
        } catch (...) {
            session.incomingClip.reset();
        }
        return;
    }
    applyIncomingClipboard(job);
    session.incomingClip.reset();
}

bool Engine::sendCollectionSyncOnLink(Link& link, const Binding& binding,
                                      std::uint32_t peerReceiveMaximum,
                                      const ClipboardCollectionSyncMessage& message) {
    if (link.failed || link.controlId == 0) return false;
    try {
        const auto payload = encodeClipboardCollectionSyncMessage(message);
        const auto body = encodeControlClipboardCollections(binding, payload);
        if (peerReceiveMaximum > 0 && body.size() > peerReceiveMaximum) {
            appendLog("收藏与列表同步消息超出对端接收上限");
            return false;
        }
        sendControlOnLink(link, body);
        return true;
    } catch (const std::exception&) {
        appendLog("发送收藏与列表同步消息失败", "ERROR", "clipboard");
        return false;
    }
}

void Engine::handleCollectionSyncMessage(Link& link, const Binding& binding,
                                         std::uint32_t peerReceiveMaximum,
                                         CollectionSyncPeerState& state, const DeviceId& peerId,
                                         const std::string& peerName, const Bytes& payload,
                                         std::uint64_t now) {
    ClipboardCollectionSyncMessage msg;
    try {
        msg = decodeClipboardCollectionSyncMessage(payload);
    } catch (const std::exception&) {
        appendLog("忽略无效的收藏与列表同步消息", "WARN", "clipboard");
        state.inbound.reset();
        state.activeBlobFetch.reset();
        return;
    }

    auto blobKey = [](const std::string& contentHash, const std::string& type) {
        return contentHash + "|" + type;
    };

    try {
        switch (msg.kind) {
            case ClipboardCollectionMessageKind::summary: {
                std::string localDigest;
                {
                    std::lock_guard lock(historyMutex_);
                    localDigest = history_.collectionSyncDigest();
                }
                if (msg.digest == localDigest) {
                    ClipboardCollectionSyncMessage ack;
                    ack.kind = ClipboardCollectionMessageKind::ack;
                    ack.digest = localDigest;
                    sendCollectionSyncOnLink(link, binding, peerReceiveMaximum, ack);
                    enqueueMissingCollectionBlobs(link, binding, peerReceiveMaximum, state,
                                                  std::nullopt, now);
                } else {
                    state.peerAcknowledged.clear();
                    if (!state.inbound) {
                        const auto round = uuidString(randomUuid());
                        state.inbound = CollectionSyncInboundRound{
                            .round = round,
                            .expectedCursor = 0,
                            .digest = std::nullopt,
                            .count = 0,
                            .expiresMs = now + 30000,
                        };
                        ClipboardCollectionSyncMessage req;
                        req.kind = ClipboardCollectionMessageKind::request;
                        req.round = round;
                        req.cursor = 0;
                        sendCollectionSyncOnLink(link, binding, peerReceiveMaximum, req);
                    }
                }
                break;
            }
            case ClipboardCollectionMessageKind::request: {
                if (msg.cursor == 0) {
                    if (state.outbound && state.outbound->round != msg.round &&
                        now < state.outbound->expiresMs) {
                        ClipboardCollectionSyncMessage unavail;
                        unavail.kind = ClipboardCollectionMessageKind::unavailable;
                        unavail.round = msg.round;
                        sendCollectionSyncOnLink(link, binding, peerReceiveMaximum, unavail);
                        return;
                    }
                    if (!state.outbound || state.outbound->round != msg.round) {
                        ClipboardCollectionSnapshot snap;
                        {
                            std::lock_guard lock(historyMutex_);
                            snap = history_.exportCollectionSyncSnapshot(true);
                        }
                        state.outbound = CollectionSyncOutboundRound{
                            .round = msg.round,
                            .snapshot = std::move(snap),
                            .nextCursor = 0,
                            .expiresMs = now + 30000,
                        };
                    }
                }
                if (!state.outbound || state.outbound->round != msg.round ||
                    state.outbound->nextCursor != msg.cursor || now >= state.outbound->expiresMs) {
                    ClipboardCollectionSyncMessage unavail;
                    unavail.kind = ClipboardCollectionMessageKind::unavailable;
                    unavail.round = msg.round;
                    sendCollectionSyncOnLink(link, binding, peerReceiveMaximum, unavail);
                    return;
                }
                auto page = ClipboardHistoryStore::buildCollectionSyncPage(
                    state.outbound->snapshot, msg.round, msg.cursor);
                if (page.more) {
                    state.outbound->nextCursor = page.nextCursor;
                    state.outbound->expiresMs = now + 30000;
                } else {
                    state.outbound.reset();
                }
                sendCollectionSyncOnLink(link, binding, peerReceiveMaximum, page);
                break;
            }
            case ClipboardCollectionMessageKind::page: {
                if (state.abandonedRounds.contains(msg.round)) return;
                if (!state.inbound || state.inbound->round != msg.round ||
                    state.inbound->expectedCursor != msg.cursor ||
                    (state.inbound->digest && *state.inbound->digest != msg.digest) ||
                    state.inbound->count + msg.entries.size() > kClipboardCollectionsMaxEntries ||
                    now >= state.inbound->expiresMs) {
                    appendLog("收藏列表同步中断 reason=stale-or-invalid-page", "WARN", "collection");
                    state.inbound.reset();
                    return;
                }
                ClipboardCollectionMergeOutcome outcome;
                {
                    std::lock_guard lock(historyMutex_);
                    outcome = history_.mergeCollectionSync(msg.lists, msg.entries, peerName,
                                                           epochMs());
                }
                if (outcome.changed) {
                    appendLog("合并收藏列表变更 lists=" + std::to_string(msg.lists.size()) +
                              " entries=" + std::to_string(msg.entries.size()), "INFO", "collection");
                    updateSnapshot();
                    triggerCollectionSyncNow(peerId);
                }
                if (msg.more) {
                    state.inbound->expectedCursor = msg.nextCursor;
                    state.inbound->digest = msg.digest;
                    state.inbound->count += msg.entries.size();
                    state.inbound->expiresMs = now + 30000;
                    ClipboardCollectionSyncMessage req;
                    req.kind = ClipboardCollectionMessageKind::request;
                    req.round = msg.round;
                    req.cursor = msg.nextCursor;
                    sendCollectionSyncOnLink(link, binding, peerReceiveMaximum, req);
                } else {
                    state.inbound.reset();
                    std::string currentDigest;
                    {
                        std::lock_guard lock(historyMutex_);
                        currentDigest = history_.collectionSyncDigest();
                    }
                    if (currentDigest == msg.digest) {
                        ClipboardCollectionSyncMessage ack;
                        ack.kind = ClipboardCollectionMessageKind::ack;
                        ack.digest = currentDigest;
                        sendCollectionSyncOnLink(link, binding, peerReceiveMaximum, ack);
                    }
                    if (state.lastSentDigest != currentDigest || currentDigest != msg.digest) {
                        ClipboardCollectionSyncMessage summary;
                        summary.kind = ClipboardCollectionMessageKind::summary;
                        summary.digest = currentDigest;
                        if (sendCollectionSyncOnLink(link, binding, peerReceiveMaximum, summary)) {
                            state.lastSentDigest = currentDigest;
                        }
                    }
                    enqueueMissingCollectionBlobs(link, binding, peerReceiveMaximum, state,
                                                  std::move(outcome.missingBlobs), now);
                }
                break;
            }
            case ClipboardCollectionMessageKind::ack: {
                std::string localDigest;
                {
                    std::lock_guard lock(historyMutex_);
                    localDigest = history_.collectionSyncDigest();
                }
                if (localDigest == msg.digest) {
                    state.peerAcknowledged = msg.digest;
                }
                enqueueMissingCollectionBlobs(link, binding, peerReceiveMaximum, state,
                                              std::nullopt, now);
                break;
            }
            case ClipboardCollectionMessageKind::unavailable: {
                if (state.inbound && state.inbound->round == msg.round) {
                    if (state.abandonedRounds.size() < 1024) {
                        state.abandonedRounds.insert(msg.round);
                    }
                    state.inbound.reset();
                }
                break;
            }
            case ClipboardCollectionMessageKind::blobRequest: {
                std::optional<ClipboardCollectionSyncMessage> chunk;
                {
                    std::lock_guard lock(historyMutex_);
                    chunk = history_.readCollectionBlobChunk(msg.contentHash, msg.type, msg.offset,
                                                             kClipboardCollectionsMaxChunkBytes);
                }
                if (chunk) {
                    sendCollectionSyncOnLink(link, binding, peerReceiveMaximum, *chunk);
                } else {
                    ClipboardCollectionSyncMessage unavail;
                    unavail.kind = ClipboardCollectionMessageKind::blobUnavailable;
                    unavail.contentHash = msg.contentHash;
                    unavail.type = msg.type;
                    sendCollectionSyncOnLink(link, binding, peerReceiveMaximum, unavail);
                }
                break;
            }
            case ClipboardCollectionMessageKind::blobChunk: {
                if (!state.activeBlobFetch) return;
                auto& fetch = *state.activeBlobFetch;
                if (fetch.target.contentHash != msg.contentHash ||
                    fetch.target.type != msg.type ||
                    fetch.target.sha256 != msg.sha256 ||
                    fetch.target.byteCount != msg.totalBytes ||
                    static_cast<std::size_t>(msg.offset) != fetch.buffer.size()) {
                    return;
                }
                if (fetch.buffer.size() + msg.data.size() > kClipboardCollectionsMaxBlobBytes) {
                    state.unavailableBlobs[blobKey(fetch.target.contentHash, fetch.target.type)] =
                        now + 30000;
                    state.activeBlobFetch.reset();
                    pumpNextCollectionBlob(link, binding, peerReceiveMaximum, state, now);
                    return;
                }
                append(fetch.buffer, msg.data);
                fetch.expiresMs = now + 20000;
                if (msg.finalChunk) {
                    auto completed = std::move(*state.activeBlobFetch);
                    state.activeBlobFetch.reset();
                    bool committed = false;
                    if (completed.buffer.size() ==
                        static_cast<std::size_t>(completed.target.byteCount)) {
                        std::lock_guard lock(historyMutex_);
                        committed = history_.commitCollectionBlob(
                            completed.target.contentHash, completed.target.type,
                            completed.target.sha256, completed.buffer);
                    }
                    if (committed) {
                        updateSnapshot();
                    } else {
                        state.unavailableBlobs[blobKey(completed.target.contentHash,
                                                       completed.target.type)] = now + 30000;
                    }
                    pumpNextCollectionBlob(link, binding, peerReceiveMaximum, state, now);
                } else {
                    ClipboardCollectionSyncMessage nextReq;
                    nextReq.kind = ClipboardCollectionMessageKind::blobRequest;
                    nextReq.contentHash = fetch.target.contentHash;
                    nextReq.type = fetch.target.type;
                    nextReq.offset = static_cast<std::uint32_t>(fetch.buffer.size());
                    sendCollectionSyncOnLink(link, binding, peerReceiveMaximum, nextReq);
                }
                break;
            }
            case ClipboardCollectionMessageKind::blobUnavailable: {
                if (state.activeBlobFetch &&
                    state.activeBlobFetch->target.contentHash == msg.contentHash &&
                    state.activeBlobFetch->target.type == msg.type) {
                    state.unavailableBlobs[blobKey(msg.contentHash, msg.type)] = now + 30000;
                    state.activeBlobFetch.reset();
                    pumpNextCollectionBlob(link, binding, peerReceiveMaximum, state, now);
                }
                break;
            }
        }
    } catch (const std::exception&) {
        appendLog("收藏与列表同步处理失败", "ERROR", "clipboard");
        state.inbound.reset();
        state.activeBlobFetch.reset();
    }
}

void Engine::pollCollectionSyncPeer(Link& link, const Binding& binding,
                                    std::uint32_t peerReceiveMaximum,
                                    CollectionSyncPeerState& state, std::uint64_t now, bool force) {
    if (!force && state.lastPollMs != 0 && now >= state.lastPollMs &&
        now - state.lastPollMs < 2000) {
        return;
    }
    std::uint64_t colRev = 0;
    std::uint64_t histRev = 0;
    {
        std::lock_guard lock(historyMutex_);
        colRev = history_.collectionRevision();
        histRev = history_.revision();
    }
    const bool idleSynchronized =
        !force && !state.inbound && !state.outbound && !state.activeBlobFetch &&
        state.pendingBlobs.empty() && !state.peerAcknowledged.empty() &&
        state.lastSentDigest == state.peerAcknowledged &&
        state.lastCheckedCollectionRevision == colRev &&
        state.lastCheckedHistoryRevision == histRev;
    if (idleSynchronized && state.lastPollMs != 0 && now >= state.lastPollMs &&
        now - state.lastPollMs < 30000) {
        return;
    }
    state.lastPollMs = now;
    state.lastCheckedCollectionRevision = colRev;
    state.lastCheckedHistoryRevision = histRev;
    if (state.inbound && now >= state.inbound->expiresMs) {
        if (state.abandonedRounds.size() < 1024) {
            state.abandonedRounds.insert(state.inbound->round);
        }
        state.inbound.reset();
    }
    if (state.outbound && now >= state.outbound->expiresMs) {
        state.outbound.reset();
    }
    if (state.activeBlobFetch && now >= state.activeBlobFetch->expiresMs) {
        const auto key =
            state.activeBlobFetch->target.contentHash + "|" + state.activeBlobFetch->target.type;
        state.unavailableBlobs[key] = now + 30000;
        state.activeBlobFetch.reset();
    }
    std::string digest;
    {
        std::lock_guard lock(historyMutex_);
        digest = history_.collectionSyncDigest();
    }
    if (state.lastSentDigest != digest || state.peerAcknowledged != digest) {
        ClipboardCollectionSyncMessage summary;
        summary.kind = ClipboardCollectionMessageKind::summary;
        summary.digest = digest;
        if (sendCollectionSyncOnLink(link, binding, peerReceiveMaximum, summary)) {
            state.lastSentDigest = digest;
        }
    }
    enqueueMissingCollectionBlobs(link, binding, peerReceiveMaximum, state, std::nullopt, now);
}

void Engine::pollAllCollectionSync(std::uint64_t now) {
    if (!config_.clipboardEnabled) return;
    if (mainActive_ && mainLink_ && !mainLink_->failed && canSyncCollections(config_.peer) &&
        (mainCapabilities_ & capClipboardCollections) != 0) {
        pollCollectionSyncPeer(*mainLink_, mainBinding_, mainPeerReceiveMaximum_,
                               primaryCollectionSync_, now, false);
    }
    for (auto& [peerId, session] : meshSessions_) {
        if (!session.active || !session.link || session.link->failed) continue;
        if ((session.capabilities & capClipboardCollections) == 0) continue;
        const auto* rec = trustStore_.findTrusted(peerId);
        if (!canSyncCollections(peerId) || !rec || !rec->clipboardEnabled) continue;
        pollCollectionSyncPeer(*session.link, session.binding, session.peerReceiveMaximum,
                               session.collectionSync, now, false);
    }
}

void Engine::triggerCollectionSyncNow(std::optional<DeviceId> excludePeer) {
    if (!config_.clipboardEnabled) return;
    const auto now = nowMs();
    if (mainActive_ && mainLink_ && !mainLink_->failed && canSyncCollections(config_.peer) &&
        (mainCapabilities_ & capClipboardCollections) != 0 &&
        (!excludePeer || !config_.trusted || *excludePeer != config_.peer)) {
        pollCollectionSyncPeer(*mainLink_, mainBinding_, mainPeerReceiveMaximum_,
                               primaryCollectionSync_, now, true);
    }
    for (auto& [peerId, session] : meshSessions_) {
        if (excludePeer && peerId == *excludePeer) continue;
        if (!session.active || !session.link || session.link->failed) continue;
        if ((session.capabilities & capClipboardCollections) == 0) continue;
        const auto* rec = trustStore_.findTrusted(peerId);
        if (!canSyncCollections(peerId) || !rec || !rec->clipboardEnabled) continue;
        pollCollectionSyncPeer(*session.link, session.binding, session.peerReceiveMaximum,
                               session.collectionSync, now, true);
    }
}

void Engine::enqueueMissingCollectionBlobs(
    Link& link, const Binding& binding, std::uint32_t peerReceiveMaximum,
    CollectionSyncPeerState& state, std::optional<std::vector<CollectionBlobTarget>> precomputed,
    std::uint64_t now) {
    for (auto it = state.unavailableBlobs.begin(); it != state.unavailableBlobs.end();) {
        if (it->second <= now) {
            it = state.unavailableBlobs.erase(it);
        } else {
            ++it;
        }
    }
    std::vector<CollectionBlobTarget> missing;
    if (precomputed) {
        missing = std::move(*precomputed);
    } else {
        std::lock_guard lock(historyMutex_);
        missing = history_.missingCollectionBlobs();
    }
    std::set<std::string> existingKeys;
    for (const auto& t : state.pendingBlobs) {
        existingKeys.insert(t.contentHash + "|" + t.type);
    }
    if (state.activeBlobFetch) {
        existingKeys.insert(state.activeBlobFetch->target.contentHash + "|" +
                            state.activeBlobFetch->target.type);
    }
    for (const auto& target : missing) {
        const auto key = target.contentHash + "|" + target.type;
        if (existingKeys.contains(key) || state.unavailableBlobs.contains(key)) continue;
        existingKeys.insert(key);
        state.pendingBlobs.push_back(target);
    }
    pumpNextCollectionBlob(link, binding, peerReceiveMaximum, state, now);
}

void Engine::pumpNextCollectionBlob(Link& link, const Binding& binding,
                                    std::uint32_t peerReceiveMaximum,
                                    CollectionSyncPeerState& state, std::uint64_t now) {
    if (state.activeBlobFetch) return;
    while (!state.pendingBlobs.empty()) {
        auto next = std::move(state.pendingBlobs.front());
        state.pendingBlobs.pop_front();
        const auto key = next.contentHash + "|" + next.type;
        if (auto it = state.unavailableBlobs.find(key);
            it != state.unavailableBlobs.end() && it->second > now) {
            continue;
        }
        CollectionSyncActiveBlobFetch fetch;
        fetch.target = next;
        fetch.buffer.reserve(
            std::min<std::size_t>(static_cast<std::size_t>(std::max<std::int64_t>(0, next.byteCount)),
                                  kClipboardCollectionsMaxBlobBytes));
        fetch.expiresMs = now + 20000;
        state.activeBlobFetch = std::move(fetch);
        ClipboardCollectionSyncMessage req;
        req.kind = ClipboardCollectionMessageKind::blobRequest;
        req.contentHash = next.contentHash;
        req.type = next.type;
        req.offset = 0;
        if (!sendCollectionSyncOnLink(link, binding, peerReceiveMaximum, req)) {
            state.activeBlobFetch.reset();
            state.unavailableBlobs[key] = now + 30000;
        }
        return;
    }
}

std::vector<std::string> Engine::knownHintsForPeer(const DeviceId& peerId) const {
    std::vector<std::string> raw;
    if (config_.trusted && peerId == config_.peer) {
        if (mainLink_ && !mainLink_->host.empty()) raw.push_back(mainLink_->host);
        if (!config_.host.empty()) raw.push_back(config_.host);
        raw.insert(raw.end(), primaryHintAddresses_.begin(), primaryHintAddresses_.end());
    } else if (auto it = meshSessions_.find(peerId); it != meshSessions_.end()) {
        if (it->second.link && !it->second.link->host.empty())
            raw.push_back(it->second.link->host);
        raw.insert(raw.end(), it->second.hintAddresses.begin(), it->second.hintAddresses.end());
    }
    if (const auto* rec = trustStore_.findTrusted(peerId); rec && !rec->host.empty()) {
        raw.push_back(rec->host);
    }
    for (const auto& d : discoveredDevices_) {
        if (d.deviceId == peerId && !d.host.empty()) raw.push_back(d.host);
    }
    return sanitizeHintAddresses(raw);
}

void Engine::broadcastNetworkMembership() {
    if (!identity_) return;
    const auto peers = trustStore_.trustedPeersSorted();
    if (peers.size() < 2) return;

    std::map<DeviceId, std::vector<std::string>> hintsByDevice;
    for (const auto& peer : peers) {
        auto hints = knownHintsForPeer(peer.deviceId);
        if (!hints.empty()) hintsByDevice[peer.deviceId] = std::move(hints);
    }

    // 1. Primary peer
    if (config_.trusted && mainActive_ && mainLink_ &&
        (mainCapabilities_ & capNetworkMembership) != 0) {
        auto msg = buildOutboundNetworkMembership(peers, config_.peer, hintsByDevice);
        if (!msg.members.empty()) {
            try {
                auto payload = encodeNetworkMembershipMessage(msg);
                if (payload.size() + 25 <= mainPeerReceiveMaximum_ &&
                    payload != primaryLastSentMembership_) {
                    sendControl(encodeControlNetworkMembership(mainBinding_, payload));
                    primaryLastSentMembership_ = std::move(payload);
                }
            } catch (const std::exception& e) {
                appendLog(std::string("发送网络成员列表失败: ") + e.what(), "ERROR", "network");
            }
        }
    }

    // 2. Mesh peers
    for (auto& [peerId, session] : meshSessions_) {
        if (!session.active || !session.link ||
            (session.capabilities & capNetworkMembership) == 0) {
            continue;
        }
        auto msg = buildOutboundNetworkMembership(peers, peerId, hintsByDevice);
        if (msg.members.empty()) continue;
        try {
            auto payload = encodeNetworkMembershipMessage(msg);
            if (payload.size() + 25 <= session.peerReceiveMaximum &&
                payload != session.lastSentNetworkMembershipPayload) {
                sendControlOnLink(*session.link,
                                  encodeControlNetworkMembership(session.binding, payload));
                session.lastSentNetworkMembershipPayload = std::move(payload);
            }
        } catch (const std::exception& e) {
            appendLog(std::string("发送网内设备成员列表失败: ") + e.what(), "ERROR", "network");
        }
    }
}

void Engine::handleNetworkMembershipMessage(const DeviceId& sender,
                                            const std::string& /*senderName*/,
                                            const Bytes& payload) {
    if (!identity_ || !trustStore_.findTrusted(sender)) return;
    NetworkMembershipMessage msg;
    try {
        msg = decodeNetworkMembershipMessage(payload);
    } catch (const std::exception& e) {
        appendLog(std::string("收到无效网络成员消息: ") + e.what(), "ERROR", "network");
        return;
    }

    const auto nowSec = static_cast<std::int64_t>(epochMs() / 1000);
    auto candidates = planMeshTrustRecords(msg, identity_->deviceId, sender, nowSec, directPairingPeer());
    if (config_.newPairingPaused) {
        if (auto* link = findActiveLinkForPeer(sender)) link->deferredNetworkMembership = payload;
        candidates.clear();
    }
    const auto added = trustStore_.trustNetworkMembers(candidates);

    // Record hint addresses for any currently trusted peer mentioned in roster.
    std::map<DeviceId, std::vector<std::string>> hintsByPeer;
    const auto now = nowMs();
    for (const auto& member : msg.members) {
        if (!trustStore_.findTrusted(member.deviceId)) continue;
        auto sanitized = sanitizeHintAddresses(member.hintAddresses);
        if (!sanitized.empty()) {
            hintsByPeer[member.deviceId] = sanitized;
            for (const auto& host : sanitized) {
                discovery_.probeHost(host, now, true);
            }
            if (auto* rec = trustStore_.findTrustedMutable(member.deviceId);
                rec && rec->host.empty()) {
                rec->host = sanitized.front();
            }
        }
    }

    if (!added.empty()) {
        appendLog("自动加入网络设备 count=" + std::to_string(added.size()), "INFO", "network");
        saveConfig();
        broadcastNetworkMembership();
    }

    std::set<DeviceId> addedIds;
    for (const auto& rec : added) {
        addedIds.insert(rec.deviceId);
        ensureMeshSession(rec.deviceId, hintsByPeer[rec.deviceId]);
    }
    for (const auto& member : msg.members) {
        if (member.deviceId == identity_->deviceId || member.deviceId == sender) continue;
        if (addedIds.contains(member.deviceId)) continue;
        if (!trustStore_.findTrusted(member.deviceId)) continue;
        ensureMeshSession(member.deviceId, hintsByPeer[member.deviceId]);
    }
    updateSnapshot();
}

// A direct pairing has already chosen who listens. Mesh election must not
// replace that listener between the endpoint announcement and mutual Ready.
std::optional<DeviceId> Engine::directPairingPeer() const {
    if (initialLink_) return initialLink_->tls.peerPin();
    if (pinnedLink_) return pinnedLink_->tls.peerPin();
    return std::nullopt;
}

void Engine::ensureMeshSession(const DeviceId& peerId,
                               const std::vector<std::string>& hintAddresses) {
    if (!identity_ || !trustStore_.findTrusted(peerId) || manuallyDisconnected_.contains(peerId) ||
        peerId == directPairingPeer()) return;
    const auto now = nowMs();
    const auto sanitizedHints = sanitizeHintAddresses(hintAddresses);
    for (const auto& h : sanitizedHints) discovery_.probeHost(h, now, true);

    if (config_.trusted && peerId == config_.peer) {
        if (!sanitizedHints.empty()) {
            std::vector<std::string> merged = sanitizedHints;
            merged.insert(merged.end(), primaryHintAddresses_.begin(), primaryHintAddresses_.end());
            primaryHintAddresses_ = sanitizeHintAddresses(merged);
        }
        if (mainActive_ || mainLink_) return;
        if (!shouldDialMeshPeer(identity_->deviceId, peerId)) {
            if (!mainListener_.isOpen()) beginWaitForMain();
            if (mainListener_.isOpen()) {
                LanAdvertisement ad{DiscoveryPurpose::main, mainListener_.port(), peerId,
                                    localDeviceName_};
                for (const auto& h : primaryHintAddresses_) {
                    discovery_.sendDirectAnnounce(ad, h, kLanDiscoveryDefaultPort);
                }
            }
        } else {
            for (const auto& d : discoveredDevices_) {
                if (d.purpose == DiscoveryPurpose::main && d.deviceId == peerId &&
                    d.intendedPeer.has_value() && *d.intendedPeer == identity_->deviceId &&
                    !d.host.empty() && d.tcpPort > 0) {
                    if (now >= lastAutoConnectDiscoveredAt_ + 1000) {
                        lastAutoConnectDiscoveredAt_ = now;
                        beginMain(d.host, d.tcpPort, "mesh-discovery");
                    }
                    break;
                }
            }
        }
        return;
    }

    auto& session = meshSessions_[peerId];
    session.peerId = peerId;
    if (!sanitizedHints.empty()) {
        std::vector<std::string> merged = sanitizedHints;
        merged.insert(merged.end(), session.hintAddresses.begin(), session.hintAddresses.end());
        session.hintAddresses = sanitizeHintAddresses(merged);
    }
    if (session.active || session.link) return;

    if (!shouldDialMeshPeer(identity_->deviceId, peerId)) {
        if (!session.listener.isOpen()) {
            appendLog("网络设备自动建连（本机监听等待）", "INFO", "network");
            beginMeshListen(session);
        }
        if (session.listener.isOpen()) {
            LanAdvertisement ad{DiscoveryPurpose::main, session.listener.port(), peerId,
                                localDeviceName_};
            for (const auto& h : knownHintsForPeer(peerId)) {
                discovery_.sendDirectAnnounce(ad, h, kLanDiscoveryDefaultPort);
            }
        }
        return;
    }

    // Dialer role: connect immediately if discovered, otherwise probe known hints.
    for (const auto& d : discoveredDevices_) {
        if (d.purpose == DiscoveryPurpose::main && d.deviceId == peerId &&
            d.intendedPeer.has_value() && *d.intendedPeer == identity_->deviceId &&
            !d.host.empty() && d.tcpPort > 0) {
            if (now >= session.lastDialAttemptAt + 1000) {
                session.lastDialAttemptAt = now;
                beginMeshDial(session, d.host, d.tcpPort);
            }
            return;
        }
    }
    for (const auto& h : knownHintsForPeer(peerId)) {
        discovery_.probeHost(h, now, true);
    }
    session.lastHintProbeAt = now;
}

void Engine::ensureAllMeshSessions() {
    if (!identity_) return;
    for (const auto& rec : trustStore_.trustedPeersSorted()) {
        if (config_.trusted && rec.deviceId == config_.peer) continue;
        std::vector<std::string> hints;
        if (!rec.host.empty()) hints.push_back(rec.host);
        ensureMeshSession(rec.deviceId, hints);
    }
}

void Engine::beginMeshDial(MeshPeerSession& session, const std::string& host,
                           std::uint16_t port) {
    if (!identity_ || host.empty() || port == 0) return;
    session.listener.close();
    closeMeshLink(session, "replace");
    session.helloReceived = false;
    session.readyReceived = false;
    session.readySent = false;
    session.active = false;
    session.capabilities = 0;
    session.peerShelfParticipant = session.peerClipboardFiles = false;
    session.pendingHeartbeat = 0;
    session.lastError.clear();
    session.startedAt = nowMs();

    auto link = makeLink(host, port, std::string(mainAlpn), session.peerId, "mesh");
    if (!link) {
        session.lastError = "无法连接到对端主会话";
        return;
    }
    link->peerId = session.peerId;
    link->isMesh = true;
    session.link = std::move(link);

    session.binding.session = randomUuid();
    session.binding.generation = 1;
    ControlHello hello;
    hello.device = identity_->deviceId;
    hello.initiator = true;
    hello.binding = session.binding;
    hello.version = 2;
    hello.capabilities = localCapabilities;
    hello.required = capHeartbeat;
    hello.receiveMaximum = 2 * 1024 * 1024;
    appendPlatformExtensions(hello, platform_);
    sendControlOnLink(*session.link, encodeControlHello(hello));
    if (auto* rec = trustStore_.findTrustedMutable(session.peerId)) {
        rec->host = host;
        rec->mainPort = port;
        saveConfig();
    }
    appendLog("网内设备直连发起 direction=outbound", "INFO", "network");
}

void Engine::beginMeshListen(MeshPeerSession& session) {
    if (!identity_ || session.active) return;
    if (session.link) closeMeshLink(session, "switch-to-listen");
    if (!session.listener.isOpen()) {
        std::string err;
        if (!session.listener.listen(0, &err)) {
            session.lastError = "无法开启监听端口: " + err;
            appendLog("网内设备监听失败: " + err, "ERROR", "network");
            return;
        }
    }
    session.lastError.clear();
    syncDiscoveryAdvertisements();
}

void Engine::closeMeshLink(MeshPeerSession& session, const std::string& reason) {
    if (meshOffer_ && meshOffer_->peer == session.peerId && meshOffer_->binding == session.binding) {
        meshOffer_.reset();
        snapshotDirty_ = true;
    }
    roleMachine_.removeMeshController(deviceIdFingerprint(session.peerId));
    if (lease_ && lease_->peer == session.peerId) revokeLease(2);
#ifdef _WIN32
    if (remoteHost_) remoteHost_->stopForPeer(session.peerId);
#endif
    if (session.link) {
        appendLog("网内设备直连断开 reason=" + reason + " rttMs=" + std::to_string(session.pingRttMs),
                  "INFO", "network");
        session.link->mux.close();
        session.link->tls.close();
        session.link.reset();
    }
    session.active = false;
    session.helloReceived = false;
    session.readyReceived = false;
    session.readySent = false;
    session.capabilities = 0;
    session.peerShelfParticipant = session.peerClipboardFiles = false;
    session.pendingHeartbeat = 0;
    session.pingRttMs = -1;
    session.lastSentNetworkMembershipPayload.clear();
    session.outgoingClip.reset();
    session.incomingClip.reset();
    session.collectionSync.reset();
}

void Engine::handleMeshControlBody(MeshPeerSession& session, Link& link, const Bytes& body) {
    ControlEnvelope envelope;
    try {
        envelope = decodeControl(body);
    } catch (const std::exception& e) {
        appendLog(std::string("网内设备控制消息无效: ") + e.what(), "ERROR", "network");
        link.failed = true;
        onLinkFailure(link);
        return;
    }
    if (envelope.tag == 1) {
        if (!envelope.hello || session.helloReceived) {
            link.failed = true;
            onLinkFailure(link);
            return;
        }
        const auto& hello = *envelope.hello;
#ifdef _WIN32
        link.systemAudioAvailable = (hello.capabilities & capInput) && hello.receiveMaximum >= 1946 &&
            std::find(hello.extensions.begin(), hello.extensions.end(), systemAudioHello) != hello.extensions.end();
#endif
        link.trendAvailable = (hello.capabilities & capInput) &&
            std::find(hello.extensions.begin(), hello.extensions.end(), trendHello) != hello.extensions.end();
        const auto capabilities = negotiatedCapabilities(hello);
        link.fileDragNegotiated = supportsFileDrag(hello);
        link.negotiateTransfer(hello, capabilities);
        link.layoutPreviewAvailable =
            std::find(hello.extensions.begin(), hello.extensions.end(), layoutPreviewHello) != hello.extensions.end();
        link.groupPauseAvailable = (hello.capabilities & capInput) && (hello.capabilities & capInputEnvironment) &&
            std::find(hello.extensions.begin(), hello.extensions.end(), groupPauseHello) != hello.extensions.end();
        link.screenLinkAvailable = (hello.capabilities & capInput) &&
            std::find(hello.extensions.begin(), hello.extensions.end(), screenLinkHello) != hello.extensions.end();
        if (link.mux.isInitiator()) {
            if (hello.initiator || hello.device != session.peerId || hello.version != 2 ||
                hello.binding != session.binding || (hello.required & ~hello.capabilities) != 0 ||
                (hello.required & capHeartbeat) == 0 || (hello.required & ~capabilities) != 0) {
                link.failed = true;
                onLinkFailure(link);
                return;
            }
            session.helloReceived = true;
            session.capabilities = capabilities;
            session.peerReceiveMaximum = hello.receiveMaximum;
            if (!session.readySent) {
                sendControlOnLink(link, encodeControlReady(session.binding, true));
                session.readySent = true;
            }
        } else {
            if (!hello.initiator || hello.device != session.peerId || hello.version != 2 ||
                (hello.required & ~hello.capabilities) != 0 ||
                (hello.required & capHeartbeat) == 0 || (hello.required & ~capabilities) != 0) {
                link.failed = true;
                onLinkFailure(link);
                return;
            }
            session.binding = hello.binding;
            session.helloReceived = true;
            session.capabilities = capabilities;
            session.peerReceiveMaximum = hello.receiveMaximum;
            ControlHello reply;
            reply.device = identity_->deviceId;
            reply.initiator = false;
            reply.binding = session.binding;
            reply.version = 2;
            reply.capabilities = localCapabilities;
            reply.required = capHeartbeat;
            reply.receiveMaximum = 2 * 1024 * 1024;
            appendPlatformExtensions(reply, platform_);
            sendControlOnLink(link, encodeControlHello(reply));
            if (!session.readySent) {
                sendControlOnLink(link, encodeControlReady(session.binding, true));
                session.readySent = true;
            }
        }
        if (session.readyReceived) activateMeshSession(session);
        return;
    }
    if (envelope.binding != session.binding) {
        link.failed = true;
        onLinkFailure(link);
        return;
    }
    switch (envelope.tag) {
        case 2:
            if (!envelope.readyTrusted || !*envelope.readyTrusted) {
                link.failed = true;
                onLinkFailure(link);
                return;
            }
            session.readyReceived = true;
            if (session.helloReceived) activateMeshSession(session);
            break;
        case 3:
            try {
                sendControlOnLink(link, encodeControlPong(session.binding, envelope.nonce));
            } catch (...) {
            }
            break;
        case 4:
            if (session.pendingHeartbeat != 0 && envelope.nonce == session.pendingHeartbeat) {
                session.pingRttMs = static_cast<std::int64_t>(nowMs() - session.pendingHeartbeatAt);
                recordTrend(link, session.pingRttMs, false);
                session.pendingHeartbeat = 0;
            }
            break;
        case 6: {
            if (!session.active || (session.capabilities & capClipboard) == 0) return;
            try {
                auto message = decodeClipboardMessage(envelope.payload);
                receiveMeshClipboard(session, message);
            } catch (const std::exception&) {
                appendLog("忽略无法解析的网内剪贴板消息（前向兼容）", "WARN", "clipboard");
            }
            break;
        }
        case 7: {
            if (!session.active || (session.capabilities & capInput) == 0) return;
            try {
                auto msg = decodeInputLease(envelope.payload);
                if (msg.kind == LeaseKind::targets || msg.kind == LeaseKind::request ||
                    msg.kind == LeaseKind::renew || msg.kind == LeaseKind::release ||
                    (msg.kind == LeaseKind::controllerPresence && (session.capabilities & capInputEnvironment))) {
                    handleLease(link, msg);
                }
            } catch (const std::exception& error) {
                appendLog(std::string("忽略无法解析的网内租约消息: ") + error.what(), "WARN", "input");
            }
            break;
        }
        case 9:
            if (session.active && (session.capabilities & capSharedShelf) && envelope.payload.size() == 10 &&
                std::memcmp(envelope.payload.data(), "DF2XFER1", 8) == 0 && envelope.payload[8] == 10 && envelope.payload[9] <= 1)
                session.peerShelfParticipant = envelope.payload[9] != 0;
            if (session.active && (session.capabilities & capClipboardFiles) && envelope.payload.size() == 10 &&
                std::memcmp(envelope.payload.data(), "DF2XFER1", 8) == 0 && envelope.payload[8] == 5 && envelope.payload[9] <= 1)
                session.peerClipboardFiles = envelope.payload[9] != 0;
            if (envelope.payload.size() >= 9 &&
                (FileTransfer::isOfferTag(envelope.payload[8], link.revealNegotiated) || envelope.payload[8] == 3))
                receiveMeshOffer(session, link, std::move(envelope.payload));
            break;
        case 16: {
            if (!session.active || (session.capabilities & capNetworkMembership) == 0) {
                appendLog("忽略未协商的网内网络成员消息");
                return;
            }
            const auto* rec = trustStore_.findTrusted(session.peerId);
            handleNetworkMembershipMessage(
                session.peerId, rec ? rec->name() : std::string("Mac"), envelope.payload);
            break;
        }
        case systemAudioTag:
            if (session.active) receiveSystemAudio(link, envelope);
            break;
        case trendTag:
            if (session.active && link.trendAvailable && envelope.binding == link.inputBinding && envelope.payload.size() == 2) {
                recordTrend(link, envelope.payload[0] | (envelope.payload[1] << 8), true);
            }
            break;
        case groupPauseTag:
            if (session.active && link.groupPauseAvailable && envelope.binding == link.inputBinding &&
                envelope.payload.size() == 1 && envelope.payload.front() == 1) pauseInputGroup(&link);
            break;
        case screenActionTag:
            if (session.active) receiveScreenAction(link, envelope);
            break;
        case 17: {
            if (!session.active || (session.capabilities & capClipboardCollections) == 0 ||
                !canSyncCollections(session.peerId)) {
                break;
            }
            const auto* rec = trustStore_.findTrusted(session.peerId);
            if (rec && !rec->clipboardEnabled) break;
            handleCollectionSyncMessage(link, session.binding, session.peerReceiveMaximum,
                                        session.collectionSync, session.peerId,
                                        rec ? rec->name() : std::string("Mac"), envelope.payload,
                                        nowMs());
            break;
        }
        default:
            if (!session.active) {
                link.failed = true;
                onLinkFailure(link);
                return;
            }
            break;
    }
}

void Engine::activateMeshSession(MeshPeerSession& session) {
    if (session.active || !session.helloReceived || !session.readyReceived || !session.readySent) {
        return;
    }
    session.active = true;
    if ((session.capabilities & (transferCapabilities | capSharedShelf)) == (transferCapabilities | capSharedShelf) && session.link) {
        Bytes participation; append(participation, std::string_view("DF2XFER1")); participation.push_back(10); participation.push_back(0);
        sendControlOnLink(*session.link, encodeControlTransfer(session.binding, participation));
    }
    session.lastError.clear();
    session.lastSentNetworkMembershipPayload.clear();
    session.startedAt = nowMs();
    session.lastHeartbeat = session.startedAt;
    session.listener.close();
    if (session.link && !session.link->host.empty()) {
        std::vector<std::string> merged = {session.link->host};
        merged.insert(merged.end(), session.hintAddresses.begin(), session.hintAddresses.end());
        session.hintAddresses = sanitizeHintAddresses(merged);
        if (auto* rec = trustStore_.findTrustedMutable(session.peerId)) {
            rec->host = session.link->host;
            saveConfig();
        }
    }
    syncDiscoveryAdvertisements();
    const auto* rec = trustStore_.findTrusted(session.peerId);
    appendLog("网内设备直连主会话已激活", "INFO", "network");
    if (session.link && (session.capabilities & capInput)) startInputLink(*session.link, session.binding);
    broadcastNetworkMembership();
    broadcastControllerPresence(true);
    session.collectionSync.reset();
    if (canSyncCollections(session.peerId) && rec && rec->clipboardEnabled &&
        (session.capabilities & capClipboardCollections) != 0 && session.link) {
        pollCollectionSyncPeer(*session.link, session.binding, session.peerReceiveMaximum,
                               session.collectionSync, nowMs(), true);
    }
    if (session.link && session.link->mux.isInitiator() && (session.capabilities & capRemoteView) != 0) {
        openLinkRemoteView(*session.link, session.binding);
    }
    updateSnapshot();
}

bool Engine::pollMeshSessions(std::uint64_t now) {
    if (!identity_) return false;
    bool progress = false;
    for (auto& [peerId, session] : meshSessions_) {
        if (session.listener.isOpen() && !session.link && trustStore_.findTrusted(peerId)) {
            std::string err;
            auto tls = session.listener.pollAccept(*identity_, std::string(mainAlpn), peerId, &err,
                                                   3000);
            if (tls) {
                progress = true;
                session.listener.close();
                syncDiscoveryAdvertisements();
                session.helloReceived = false;
                session.readyReceived = false;
                session.readySent = false;
                session.active = false;
                session.capabilities = 0;
                session.peerShelfParticipant = session.peerClipboardFiles = false;
                session.pendingHeartbeat = 0;
                session.lastError.clear();
                session.startedAt = now;
                auto link = acceptLink(std::move(tls), "mesh");
                link->peerId = peerId;
                link->isMesh = true;
                session.link = std::move(link);
                appendLog("已接受网内设备直连 direction=inbound", "INFO", "network");
            }
        }
        if (session.link) {
            if (pollLink(*session.link)) progress = true;
            if (session.link && session.link->failed) {
                closeMeshLink(session, "link-failed");
            }
        }
    }
    return progress;
}

void Engine::tickMeshSessions(std::uint64_t now) {
    if (!identity_) return;
    for (auto& [peerId, session] : meshSessions_) {
        if (!trustStore_.findTrusted(peerId) || manuallyDisconnected_.contains(peerId)) continue;
        if (session.link) {
            if (!session.active && now - session.startedAt > 6000) {
                session.lastError = "主会话握手超时";
                closeMeshLink(session, "handshake-timeout");
            } else if (session.active) {
                if (session.link->remoteViewId == 0 && session.link->remoteViewReopenAt != 0 &&
                    now >= session.link->remoteViewReopenAt && session.link->mux.isInitiator() &&
                    (session.capabilities & capRemoteView) != 0) {
                    openLinkRemoteView(*session.link, session.binding);
                }
                if (session.pendingHeartbeat != 0 && now - session.pendingHeartbeatAt > 3000) {
                    session.lastError = "心跳中断";
                    closeMeshLink(session, "heartbeat-timeout");
                } else if (session.pendingHeartbeat == 0 && now - session.lastHeartbeat >= 1000) {
                    session.lastHeartbeat = now;
                    session.pendingHeartbeat = ++heartbeatNonce_;
                    session.pendingHeartbeatAt = now;
                    try {
                        sendControlOnLink(*session.link,
                                          encodeControlPing(session.binding,
                                                            session.pendingHeartbeat));
                    } catch (...) {
                    }
                }
            }
        } else {
            if (peerId == directPairingPeer()) continue;
            // Re-arm mesh connection according to deterministic role election.
            if (!shouldDialMeshPeer(identity_->deviceId, peerId)) {
                if (!session.listener.isOpen()) beginMeshListen(session);
            } else {
                if (now - session.lastHintProbeAt >= 5000) {
                    session.lastHintProbeAt = now;
                    for (const auto& h : knownHintsForPeer(peerId)) {
                        discovery_.probeHost(h, now, true);
                    }
                }
            }
        }
    }
}

void Engine::handleKnownPeerSeenOnLan(const DeviceId& sender, const std::string& host) {
    if (!identity_ || !trustStore_.findTrusted(sender) || manuallyDisconnected_.contains(sender) ||
        !isValidHintIPv4(host)) return;
    const auto now = nowMs();
    if (config_.trusted && sender == config_.peer) {
        std::vector<std::string> merged = {host};
        merged.insert(merged.end(), primaryHintAddresses_.begin(), primaryHintAddresses_.end());
        primaryHintAddresses_ = sanitizeHintAddresses(merged);
        if (!mainActive_ && !mainLink_ && now >= primaryLastDialWakeAt_ + 1000) {
            primaryLastDialWakeAt_ = now;
            discovery_.probeHost(host, now, true);
        }
        return;
    }
    auto& session = meshSessions_[sender];
    session.peerId = sender;
    std::vector<std::string> merged = {host};
    merged.insert(merged.end(), session.hintAddresses.begin(), session.hintAddresses.end());
    session.hintAddresses = sanitizeHintAddresses(merged);
    if (!session.active && !session.link && now >= session.lastDialWakeAt + 1000) {
        session.lastDialWakeAt = now;
        discovery_.probeHost(host, now, true);
        if (!shouldDialMeshPeer(identity_->deviceId, sender) && session.listener.isOpen()) {
            LanAdvertisement ad{DiscoveryPurpose::main, session.listener.port(), sender,
                                localDeviceName_};
            discovery_.sendDirectAnnounce(ad, host, kLanDiscoveryDefaultPort);
        }
    }
}

void Engine::syncPrimaryToTrustStore() {
    if (!config_.trusted || config_.peer == DeviceId{}) return;
    if (auto* rec = trustStore_.findTrustedMutable(config_.peer)) {
        if (isValidDeviceName(config_.peerName)) rec->displayName = config_.peerName;
        rec->host = config_.host;
        rec->mainPort = config_.mainPort;
        rec->clipboardEnabled = config_.clipboardEnabled;
        rec->clipboardFilesEnabled = config_.clipboardFilesEnabled;
        rec->inputAllowed = config_.inputAllowed;
        rec->peerIncludedInLayout = config_.peerIncludedInLayout;
        rec->layout.hasOffset = config_.hasPeerLayoutOffset;
        rec->layout.x = config_.peerLayoutOffsetX;
        rec->layout.y = config_.peerLayoutOffsetY;
        rec->cachedPeerDisplays = config_.cachedPeerDisplays;
    }
}

void Engine::loadPrimaryFromTrustStore(const DeviceId& peerId) {
    const auto* rec = trustStore_.findTrusted(peerId);
    if (!rec) {
        config_.trusted = false;
        config_.peer = DeviceId{};
        config_.pairingContext.clear();
        config_.peerName.clear();
        config_.host.clear();
        config_.mainPort = 0;
        config_.clipboardFilesEnabled = false;
        config_.cachedPeerDisplays.clear();
        return;
    }
    config_.trusted = true;
    config_.peer = rec->deviceId;
    config_.pairingContext = rec->pairingContext;
    config_.peerName = rec->name();
    config_.host = rec->host;
    config_.mainPort = rec->mainPort;
    config_.clipboardEnabled = rec->clipboardEnabled;
    config_.clipboardFilesEnabled = rec->clipboardFilesEnabled;
    config_.inputAllowed = rec->inputAllowed;
    config_.peerIncludedInLayout = rec->peerIncludedInLayout;
    config_.hasPeerLayoutOffset = rec->layout.hasOffset;
    config_.peerLayoutOffsetX = rec->layout.x;
    config_.peerLayoutOffsetY = rec->layout.y;
    config_.cachedPeerDisplays = rec->cachedPeerDisplays;
}

void Engine::demotePrimaryPeer() {
    if (!config_.trusted || config_.peer == DeviceId{}) return;
    syncPrimaryToTrustStore();
    const DeviceId oldPrimary = config_.peer;
    const bool shelfParticipant = shelf_.peerParticipates();
    const bool clipboardParticipant = peerClipboardFiles_;
    if (config_.clipboardFilesEnabled && config_.clipboardEnabled && transferLinkNegotiated() &&
        (mainCapabilities_ & capClipboardFiles) && (mainCapabilities_ & capClipboard)) {
        Bytes unavailable;
        append(unavailable, std::string_view("DF2XFER1"));
        unavailable.insert(unavailable.end(), {5, 0});
        try { transferCallbacks_.sendControl(unavailable); }
        catch (const std::exception&) { appendLog("无法暂停对端文件剪贴板", "WARN", "clipboard"); }
    }
    closeMainFeatures();
    auto& demoted = meshSessions_[oldPrimary];
    demoted.peerId = oldPrimary;
    demoted.peerShelfParticipant = shelfParticipant;
    demoted.peerClipboardFiles = clipboardParticipant;
    if (mainLink_) {
        mainLink_->resetLayoutSession(true);
        demoted.link = std::move(mainLink_);
        demoted.link->label = "mesh";
        demoted.link->peerId = oldPrimary;
        demoted.link->isMesh = true;
    }
    demoted.helloReceived = mainHelloReceived_;
    demoted.readyReceived = mainReadyReceived_;
    demoted.readySent = mainReadySent_;
    demoted.active = mainActive_;
    demoted.binding = mainBinding_;
    demoted.capabilities = mainCapabilities_;
    demoted.peerReceiveMaximum = mainPeerReceiveMaximum_;
    demoted.lastHeartbeat = lastHeartbeat_;
    demoted.pendingHeartbeat = pendingHeartbeat_;
    demoted.pendingHeartbeatAt = pendingHeartbeatAt_;
    demoted.pingRttMs = pingRttMs_;
    demoted.lastSentNetworkMembershipPayload = std::move(primaryLastSentMembership_);
    demoted.collectionSync.reset();
    demoted.hintAddresses = sanitizeHintAddresses(knownHintsForPeer(oldPrimary));
    if (mainListener_.isOpen()) {
        mainListener_.close();
        if (!demoted.active && !demoted.link && identity_ &&
            !shouldDialMeshPeer(identity_->deviceId, oldPrimary)) {
            beginMeshListen(demoted);
        }
    }
}

void Engine::resetPrimarySessionState() {
    mainActive_ = false;
    mainHelloReceived_ = false;
    mainReadyReceived_ = false;
    mainReadySent_ = false;
    mainCapabilities_ = 0;
    pingRttMs_ = -1;
    peerTargets_.clear();
    outgoingClip_.reset();
    incomingClip_.reset();
    primaryLastSentMembership_.clear();
}

bool Engine::switchPrimaryPeer(const DeviceId& targetPeer) {
    if (!identity_ || !trustStore_.findTrusted(targetPeer)) return false;
    if (config_.trusted && config_.peer == targetPeer) return true;

    demotePrimaryPeer();
    resetPrimarySessionState();
    remoteWallpapers_.clear();
    ++wallpaperRevision_;

    bool peerShelfParticipant = false;
    loadPrimaryFromTrustStore(targetPeer);
    peerTopology_ = 0;
    roleMachine_.removeMeshController(deviceIdFingerprint(targetPeer));
    if (auto it = meshSessions_.find(targetPeer); it != meshSessions_.end()) {
        auto& promoted = it->second;
        peerShelfParticipant = promoted.peerShelfParticipant;
        peerClipboardFiles_ = promoted.peerClipboardFiles;
        promoted.listener.close();
        if (promoted.link) {
            mainLink_ = std::move(promoted.link);
            mainLink_->label = "main";
            mainLink_->peerId = targetPeer;
            mainLink_->isMesh = false;
        }
        mainHelloReceived_ = promoted.helloReceived;
        mainReadyReceived_ = promoted.readyReceived;
        mainReadySent_ = promoted.readySent;
        mainActive_ = promoted.active;
        mainBinding_ = promoted.binding;
        mainCapabilities_ = promoted.capabilities;
        mainPeerReceiveMaximum_ = promoted.peerReceiveMaximum;
        lastHeartbeat_ = promoted.lastHeartbeat;
        pendingHeartbeat_ = promoted.pendingHeartbeat;
        pendingHeartbeatAt_ = promoted.pendingHeartbeatAt;
        pingRttMs_ = promoted.pingRttMs;
        primaryLastSentMembership_ = std::move(promoted.lastSentNetworkMembershipPayload);
        primaryCollectionSync_ = std::move(promoted.collectionSync);
        primaryHintAddresses_ = std::move(promoted.hintAddresses);
        meshSessions_.erase(it);
        if (mainActive_) {
            if (supportsTransfer()) {
                transfer_.connect(mainBinding_, mainLink_->revealNegotiated);
                clipboardFiles_.connect(mainBinding_);
                dragFiles_.connect(mainBinding_);
                announceClipboardFiles();
            }
            setPhase(EnginePhase::active,
                     "已连接 " + (config_.peerName.empty() ? "Mac" : config_.peerName));
            if (mainCapabilities_ & capInput) {
                peerTopology_ = mainLink_->remoteTopology;
                peerTargets_ = mainLink_->remoteDisplays;
                startInputLink(*mainLink_, mainBinding_);
                broadcastControllerPresence(true);
                requestPeerWallpapers();
            }
            if (mainLink_ && mainLink_->mux.isInitiator() && (mainCapabilities_ & capRemoteView) != 0 &&
                mainLink_->remoteViewId == 0) {
                openLinkRemoteView(*mainLink_, mainBinding_);
            }
        } else if (mainLink_) {
            setPhase(EnginePhase::connecting, "正在连接 " + config_.peerName + "…");
        } else {
            setPhase(EnginePhase::idle, "已选择 " + config_.peerName);
        }
    } else {
        setPhase(EnginePhase::idle, "已选择 " + config_.peerName);
    }

    roleMachine_.configure(
        deviceIdFingerprint(identity_->deviceId), deviceIdFingerprint(config_.peer),
        config_.localControllerEnabled,
        config_.localClaimedAtMs > 0 ? std::optional<std::uint64_t>(config_.localClaimedAtMs)
                                     : std::nullopt);
    syncPeerLinkContext();
    syncShelfParticipation(); shelf_.setPeerParticipation(peerShelfParticipant);
    saveConfig();
    syncDiscoveryAdvertisements();
    rebuildScreenLayout();
    syncEdgeMonitor();
    updateSnapshot();
    return true;
}

void Engine::forgetSinglePeer(const DeviceId& targetPeer) {
    screenLinkPeers_.erase(targetPeer);
    if (!identity_) return;
    const bool wasPrimary = config_.trusted && config_.peer == targetPeer;

    if (wasPrimary) {
        disconnect(false);
    } else if (auto it = meshSessions_.find(targetPeer); it != meshSessions_.end()) {
        it->second.listener.close();
        closeMeshLink(it->second, "local-unpaired");
        meshSessions_.erase(it);
    }

    trustStore_.forgetPeer(targetPeer, static_cast<std::int64_t>(epochMs() / 1000));
    appendLog("已解除设备配对", "INFO", "pairing");

    if (wasPrimary) {
        config_.trusted = false;
        config_.peer = DeviceId{};
        config_.pairingContext.clear();
        config_.peerName.clear();
        config_.host.clear();
        config_.mainPort = 0;
        config_.clipboardFilesEnabled = false;
        config_.cachedPeerDisplays.clear();
        remoteWallpapers_.clear();
        ++wallpaperRevision_;

        // Promote next remaining trusted peer (prefer online) if any remain.
        const auto remaining = trustStore_.trustedPeersSorted();
        if (!remaining.empty()) {
            DeviceId nextPrimary = remaining.front().deviceId;
            for (const auto& r : remaining) {
                if (auto it = meshSessions_.find(r.deviceId);
                    it != meshSessions_.end() && it->second.active) {
                    nextPrimary = r.deviceId;
                    break;
                }
            }
            switchPrimaryPeer(nextPrimary);
        } else {
            config_.localControllerEnabled = false;
            config_.localClaimedAtMs = 0;
            roleMachine_.configure(deviceIdFingerprint(identity_->deviceId), "", false,
                                   std::nullopt);
            rebuildScreenLayout();
            syncEdgeMonitor();
            saveConfig();
            syncDiscoveryAdvertisements();
            setPhase(EnginePhase::idle, "未配对，点击「添加电脑」自动发现局域网内的 Mac");
        }
    } else {
        saveConfig();
        syncDiscoveryAdvertisements();
    }
    updateSnapshot();
}

void Engine::forgetAllTrustedPeers() {
    screenLinkPeers_.clear();
    if (!identity_) return;
    disconnect(false);
#ifdef _WIN32
    if (remoteHost_) remoteHost_->stop();
#endif
    for (auto& [_, s] : meshSessions_) {
        s.listener.close();
        closeMeshLink(s, "leave-network");
    }
    meshSessions_.clear();
    trustStore_.forgetAll();
    config_.trusted = false;
    config_.clipboardFilesEnabled = false;
    config_.peer = DeviceId{};
    config_.pairingContext.clear();
    config_.peerName.clear();
    config_.host.clear();
    config_.mainPort = 0;
    config_.localControllerEnabled = false;
    config_.localClaimedAtMs = 0;
    config_.peerIncludedInLayout = true;
    config_.hasPeerLayoutOffset = false;
    config_.peerLayoutOffsetX = 0;
    config_.peerLayoutOffsetY = 0;
    config_.cachedPeerDisplays.clear();
    primaryHintAddresses_.clear();
    primaryLastSentMembership_.clear();
    remoteWallpapers_.clear();
    ++wallpaperRevision_;
    roleMachine_.configure(deviceIdFingerprint(identity_->deviceId), "", false, std::nullopt);
    rebuildScreenLayout();
    syncEdgeMonitor();
    saveConfig();
    syncDiscoveryAdvertisements();
    appendLog("已退出设备网络并清除全部信任记录");
    setPhase(EnginePhase::idle, "未配对，点击「添加电脑」自动发现局域网内的 Mac");
    updateSnapshot();
}

std::optional<DeviceId> Engine::parsePeerKey(const std::string& key) const {
    if (key.size() != 64) return std::nullopt;
    DeviceId id{};
    auto hexNibble = [](char c) -> int {
        if (c >= '0' && c <= '9') return c - '0';
        if (c >= 'A' && c <= 'F') return c - 'A' + 10;
        if (c >= 'a' && c <= 'f') return c - 'a' + 10;
        return -1;
    };
    for (std::size_t i = 0; i < 32; ++i) {
        const int hi = hexNibble(key[i * 2]);
        const int lo = hexNibble(key[i * 2 + 1]);
        if (hi < 0 || lo < 0) return std::nullopt;
        id[i] = static_cast<std::uint8_t>((hi << 4) | lo);
    }
    return id;
}

}  // namespace dfw
