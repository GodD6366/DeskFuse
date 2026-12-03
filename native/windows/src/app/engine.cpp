#include "app/engine.hpp"

#include <algorithm>
#include <chrono>
#include <cmath>
#include <cstring>
#include <filesystem>
#include <fstream>
#include <random>

#include "common/json.hpp"

namespace dfw {
namespace {

constexpr std::string_view pairingAlpn = "deskfuse/2-pair-tcp";
constexpr std::string_view mainAlpn = "deskfuse/2-tcp";
constexpr std::size_t maximumControlBuffer = 4 * 1024 * 1024 + 4;
constexpr std::size_t maximumInputBuffer = 4096 + 4;
constexpr std::size_t maximumPairingBuffer = 512 + 4;

bool supportedClipboardType(const std::string& type) {
    static const std::set<std::string> supported = {
        "public.utf8-plain-text", "public.rtf", "public.html", "public.png", "public.tiff"};
    return supported.contains(type);
}

Bytes hashClipboardFormats(const std::map<std::string, Bytes>& formats) {
    Bytes canonical;
    for (const auto& [type, bytes] : formats) {
        storeLE32(canonical, static_cast<std::uint32_t>(type.size()));
        append(canonical, type);
        storeLE32(canonical, static_cast<std::uint32_t>(bytes.size()));
        auto digest = sha256(bytes);
        append(canonical, digest);
    }
    return sha256(canonical);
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

std::string timestamp() {
    using namespace std::chrono;
    const auto now = system_clock::now().time_since_epoch();
    const auto totalSeconds = duration_cast<seconds>(now).count() % 86400;
    char buffer[16];
    std::snprintf(buffer, sizeof(buffer), "%02lld:%02lld:%02lld",
                  static_cast<long long>(totalSeconds / 3600),
                  static_cast<long long>((totalSeconds / 60) % 60),
                  static_cast<long long>(totalSeconds % 60));
    return buffer;
}

std::filesystem::path toPath(const std::string& value) {
#ifdef _WIN32
    return std::filesystem::path(std::u8string(value.begin(), value.end()));
#else
    return std::filesystem::path(value);
#endif
}

}  // namespace

struct Engine::Link {
    std::string label;
    TlsLink tls;
    Mux mux{true};
    FrameDecoder decoder;
    Bytes out;
    std::size_t outOffset = 0;
    std::uint32_t controlId = 0;
    std::uint32_t inputId = 0;
    std::uint32_t motionId = 0;
    std::map<std::uint32_t, Bytes> inbound;
    std::map<std::uint32_t, std::uint64_t> inboundSince;
    std::set<std::uint32_t> accepted;
    bool failed = false;

    Link() = default;
};

Engine::Engine(Platform& platform, std::string dataDirectory)
    : platform_(platform), directory_(std::move(dataDirectory)) {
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
    thread_.join();
    if (mainLink_) mainLink_->tls.close();
    if (pinnedLink_) pinnedLink_->tls.close();
    if (initialLink_) initialLink_->tls.close();
}

void Engine::post(EngineCommand command) {
    {
        std::lock_guard lock(commandMutex_);
        commands_.push_back(std::move(command));
    }
}

EngineSnapshot Engine::snapshot() {
    std::lock_guard lock(snapshotMutex_);
    return snapshot_;
}

void Engine::run() {
    platformNetworkInit();
    std::string error;
    identity_ = Identity::loadOrCreate(directory_ + "/identity", &error);
    if (!identity_) {
        setPhase(EnginePhase::error, "本机身份不可用: " + error);
        updateSnapshot();
        return;
    }
    loadConfig();
    inputAllowed_ = config_.inputAllowed;
    snapshot_.localFingerprint = deviceIdFingerprint(identity_->deviceId);
    snapshot_.clipboardEnabled = config_.clipboardEnabled;
    snapshot_.inputAllowed = inputAllowed_;
    snapshot_.canControl = mainActive_ && (mainCapabilities_ & capInput) != 0 &&
                           !peerTargets_.empty() && !lease_.has_value();
    snapshot_.controlling = controllerCapturing_ || controllerRequesting_;
    snapshot_.host = config_.host;
    snapshot_.mainPort = config_.mainPort;
    appendLog("本机身份 " + deviceIdFingerprint(identity_->deviceId).substr(0, 16) + "…");
    if (!config_.trusted) {
        setPhase(EnginePhase::idle, "未配对，请输入 Mac 上显示的配对地址");
    } else {
        setPhase(EnginePhase::idle,
                 "已配对 " + (config_.peerName.empty() ? "Mac" : config_.peerName) +
                     "，正在尝试上次的主连接…");
        autoConnectAt_ = nowMs() + 800;
    }
    updateSnapshot();

    std::uint64_t lastTick = 0;
    while (!stop_) {
        {
            std::deque<EngineCommand> pending;
            {
                std::lock_guard lock(commandMutex_);
                pending.swap(commands_);
            }
            for (const auto& command : pending) {
                handleCommand(command);
                if (stop_) break;
            }
        }
        if (stop_) break;
        if (initialLink_) pollLink(*initialLink_);
        if (pinnedLink_) pollLink(*pinnedLink_);
        if (mainLink_) pollLink(*mainLink_);
        if (initialLink_ && initialLink_->failed) closeLink(initialLink_, "连接中断");
        if (pinnedLink_ && pinnedLink_->failed) closeLink(pinnedLink_, "连接中断");
        if (mainLink_ && mainLink_->failed) closeLink(mainLink_, "连接中断");
        const auto now = nowMs();
        if (now - lastTick >= 20) {
            lastTick = now;
            tick(now);
        }
        if (now - lastSnapshot_ >= 150) {
            lastSnapshot_ = now;
            updateSnapshot();
        }
        std::this_thread::sleep_for(std::chrono::milliseconds(2));
    }
    disconnect(false);
    platformNetworkShutdown();
}

void Engine::handleCommand(const EngineCommand& command) {
    switch (command.kind) {
        case EngineCommand::Kind::pair:
            beginPairing(command.host, command.port);
            break;
        case EngineCommand::Kind::connect:
            if (!config_.trusted) {
                setPhase(EnginePhase::error, "尚未配对，请先完成配对");
                break;
            }
            if (config_.host.empty() || config_.mainPort == 0) {
                setPhase(EnginePhase::error, "没有可用的主连接端口，请在 Mac 上确认等待端口");
                break;
            }
            beginMain(config_.host, config_.mainPort);
            break;
        case EngineCommand::Kind::disconnect:
            disconnect(true);
            setPhase(EnginePhase::idle, "已断开");
            break;
        case EngineCommand::Kind::setClipboard:
            config_.clipboardEnabled = command.enabled;
            saveConfig();
            appendLog(command.enabled ? "剪贴板同步已开启" : "剪贴板同步已关闭");
            break;
        case EngineCommand::Kind::setInput:
            config_.inputAllowed = command.enabled;
            inputAllowed_ = command.enabled;
            saveConfig();
            if (!command.enabled && lease_) revokeLease(3);  // permissionRevoked
            if (command.enabled && mainActive_) announceTargets(true);
            appendLog(command.enabled ? "已允许远程键鼠控制" : "已停止远程键鼠控制");
            break;
        case EngineCommand::Kind::setAddress:
            config_.host = command.host;
            if (command.port > 0) config_.mainPort = command.port;
            saveConfig();
            break;
        case EngineCommand::Kind::controlMac:
            toggleControlMac();
            break;
        case EngineCommand::Kind::capture:
            handleCapture(command.capture);
            break;
        case EngineCommand::Kind::quit:
            stop_ = true;
            break;
    }
    updateSnapshot();
}

void Engine::beginPairing(const std::string& host, std::uint16_t port) {
    if (!identity_ || host.empty() || port == 0) {
        setPhase(EnginePhase::error, "配对地址或端口无效");
        return;
    }
    disconnect(false);
    config_.host = host;
    saveConfig();
    setPhase(EnginePhase::pairing, "正在连接 Mac 配对端口 " + host + ":" + std::to_string(port) + "…");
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
        setPhase(EnginePhase::error, "无法连接到 Mac 配对端口；请确认地址、端口和 Mac 的配对窗口");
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
    name.name = "Windows PC";
    sendPairing(*initialLink_, name);
    appendLog("已连接配对端口，等待 Mac 允许");
}

void Engine::beginMain(const std::string& host, std::uint16_t port) {
    if (!identity_ || !config_.trusted || host.empty() || port == 0) {
        setPhase(EnginePhase::error, "主连接参数无效");
        return;
    }
    if (mainLink_) closeLink(mainLink_, "replace");
    setPhase(EnginePhase::connecting, "正在连接主会话 " + host + ":" + std::to_string(port) + "…");
    mainLink_ = makeLink(host, port, std::string(mainAlpn), config_.peer, "main");
    if (!mainLink_) {
        setPhase(EnginePhase::error, "无法建立主连接；请在 Mac 上确认该设备的等待端口已开启");
        return;
    }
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
    hello.capabilities = capHeartbeat | capClipboard | capInput;
    hello.required = capHeartbeat;
    hello.receiveMaximum = 2 * 1024 * 1024;
    sendControl(encodeControlHello(hello));
    config_.host = host;
    config_.mainPort = port;
    saveConfig();
    appendLog("主连接 TLS 已建立，正在协商会话");
}

void Engine::disconnect(bool keepTrust) {
    (void)keepTrust;
    stopControlMac(false);
    if (lease_) {
        platform_.releaseInput();
        lease_.reset();
        held_.clear();
        motionGate_ = false;
    }
    closeLink(mainLink_, "disconnect");
    closeLink(pinnedLink_, "disconnect");
    closeLink(initialLink_, "disconnect");
    mainActive_ = false;
    mainHelloReceived_ = false;
    mainReadyReceived_ = false;
    mainReadySent_ = false;
    outgoingClip_.reset();
    incomingClip_.reset();
    pairConfirmReceived_ = false;
    pairPinnedEndpointReceived_ = false;
    pairCompleteSent_ = false;
    pairCompleteReceived_ = false;
    pairCommitted_ = false;
    futureMotion_.clear();
}

void Engine::loadConfig() {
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
    auto trusted = root->find("trusted");
    auto device = root->find("device");
    auto context = root->find("context");
    auto name = root->find("name");
    auto host = root->find("host");
    auto port = root->find("mainPort");
    auto clipboard = root->find("clipboardEnabled");
    auto input = root->find("inputAllowed");
    if (!trusted || !trusted->isBool()) return;
    config_.trusted = trusted->asBool();
    if (device && device->isArray() && device->asArray().size() == 32) {
        for (std::size_t i = 0; i < 32; ++i) {
            const auto& b = device->asArray()[i];
            if (!b.isNumber() || b.asInt() < 0 || b.asInt() > 255) return;
            config_.peer[i] = static_cast<std::uint8_t>(b.asInt());
        }
    } else if (config_.trusted) {
        config_.trusted = false;
    }
    if (context && context->isString()) {
        auto decoded = base64Decode(context->asString());
        if (decoded && decoded->size() == 32) config_.pairingContext = *decoded;
    }
    if (name && name->isString()) config_.peerName = name->asString();
    if (host && host->isString()) config_.host = host->asString();
    if (port && port->isNumber() && port->asInt() > 0 && port->asInt() <= 65535)
        config_.mainPort = static_cast<std::uint16_t>(port->asInt());
    if (clipboard && clipboard->isBool()) config_.clipboardEnabled = clipboard->asBool();
    if (input && input->isBool()) config_.inputAllowed = input->asBool();
    if (config_.trusted && (config_.peer == DeviceId{} || config_.pairingContext.size() != 32)) {
        config_.trusted = false;
        appendLog("本机配对记录不完整，已忽略");
    }
}

void Engine::saveConfig() {
    try {
        std::error_code ec;
        std::filesystem::create_directories(toPath(directory_), ec);
        Json::Object root;
        root["schema"] = Json(1);
        root["trusted"] = Json(config_.trusted);
        Json::Array device;
        for (auto b : config_.peer) device.emplace_back(static_cast<int>(b));
        root["device"] = Json(std::move(device));
        root["context"] = Json(base64Encode(config_.pairingContext));
        root["name"] = Json(config_.peerName);
        root["host"] = Json(config_.host);
        root["mainPort"] = Json(static_cast<std::int64_t>(config_.mainPort));
        root["clipboardEnabled"] = Json(config_.clipboardEnabled);
        root["inputAllowed"] = Json(config_.inputAllowed);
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
    auto link = std::make_unique<Link>();
    link->label = label;
    std::string error;
    if (!link->tls.connect(host, port, *identity_, alpn, expectedPin, &error, 6000)) {
        appendLog(label + " TLS 失败: " + error);
        return nullptr;
    }
    link->controlId = link->mux.open(Channel::control);
    appendLog(label + " TLS 已连接: " + link->tls.peerName());
    return link;
}

void Engine::closeLink(std::unique_ptr<Link>& link, const std::string& reason) {
    if (!link) return;
    appendLog(link->label + " 关闭: " + reason);
    link->mux.close();
    link->tls.close();
    link.reset();
}

void Engine::pollLink(Link& link) {
    if (link.failed) return;
    bool progress = true;
    while (progress && !link.failed) {
        progress = false;
        pumpWrites(link);
        if (link.failed) return;
        if (!link.tls.hasBufferedInput() && !link.tls.wait(false, 0)) break;
        std::uint8_t buffer[64 * 1024];
        for (int reads = 0; reads < 8; ++reads) {
            std::size_t produced = 0;
            const auto status = link.tls.readSome(buffer, sizeof(buffer), &produced);
            if (status == IoStatus::ok && produced > 0) {
                progress = true;
                try {
                    auto frames = link.decoder.append(std::span<const std::uint8_t>(buffer, produced));
                    for (const auto& frame : frames) {
                        auto events = link.mux.receive(frame, nowMs());
                        for (const auto& event : events) handleFrame(link, event);
                        if (link.failed) return;
                    }
                } catch (const std::exception& e) {
                    appendLog(link.label + " 协议错误: " + e.what());
                    link.failed = true;
                    onLinkFailure(link);
                    return;
                }
                continue;
            }
            if (status == IoStatus::wantWrite) break;
            if (status == IoStatus::wantRead) break;
            link.failed = true;
            onLinkFailure(link);
            return;
        }
    }
    if (!link.failed) pumpWrites(link);
}

void Engine::pumpWrites(Link& link) {
    if (link.failed) return;
    while (true) {
        if (link.outOffset >= link.out.size()) {
            link.out.clear();
            link.outOffset = 0;
            auto frame = link.mux.nextFrame(nowMs());
            if (!frame) break;
            try {
                link.out = encodeFrame(*frame);
            } catch (const std::exception& e) {
                appendLog(link.label + " 编码失败: " + e.what());
                link.failed = true;
                onLinkFailure(link);
                return;
            }
        }
        if (link.out.empty()) break;
        std::size_t consumed = 0;
        const auto status = link.tls.writeSome(link.out.data() + link.outOffset,
                                               link.out.size() - link.outOffset, &consumed);
        link.outOffset += consumed;
        if (status == IoStatus::ok) continue;
        if (status == IoStatus::wantWrite || status == IoStatus::wantRead) break;
        link.failed = true;
        onLinkFailure(link);
        return;
    }
}

void Engine::onLinkFailure(Link& link) {
    if (!link.tls.lastError().empty()) appendLog(link.label + " 传输错误: " + link.tls.lastError());
    link.failed = true;
    const bool wasMain = mainLink_.get() == &link;
    const bool wasPairing = pinnedLink_.get() == &link || initialLink_.get() == &link;
    if (wasMain) {
        stopControlMac(false);
        if (lease_) {
            platform_.releaseInput();
            lease_.reset();
            held_.clear();
            motionGate_ = false;
        }
        mainActive_ = false;
        if (phase_ != EnginePhase::error) setPhase(EnginePhase::error, "主连接中断，可点击连接重试");
    } else if (wasPairing && !pairCommitted_ && phase_ == EnginePhase::pairing) {
        setPhase(EnginePhase::error, "配对连接中断，请重试");
    }
    updateSnapshot();
}

void Engine::handleFrame(Link& link, const MuxEvent& event) {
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
                appendLog(link.label + " 消息错误: " + e.what());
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
        case MuxEvent::Kind::opened:
            break;
    }
}

void Engine::handleBody(Link& link, Channel channel, const Bytes& body) {
    if (channel == Channel::control) {
        if (link.label == "pair" || link.label == "pinned") {
            handlePairingBody(link, body);
        } else {
            handleControlBody(link, body);
        }
    } else if (channel == Channel::inputControl || channel == Channel::motion) {
        handleInputBody(link, channel, body);
    }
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
        appendLog(std::string("发送租约失败: ") + e.what());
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
        appendLog(std::string("发送输入失败: ") + e.what());
    }
}

void Engine::handlePairingBody(Link& link, const Bytes& body) {
    PairingMessage message;
    try {
        message = decodePairing(body);
    } catch (const std::exception& e) {
        appendLog(std::string("配对消息无效: ") + e.what());
        link.failed = true;
        onLinkFailure(link);
        return;
    }
    const bool pinned = link.label == "pinned";
    if (!pinned) {
        switch (message.kind) {
            case PairingKind::hello: {
                if (pairHelloReceived_) throw WireError("duplicate pairing hello");
                if (message.initiator || message.device == identity_->deviceId ||
                    message.nonce.size() != 32)
                    throw WireError("invalid pairing hello");
                pairingPeer_ = message.device;
                pairingAcceptorNonce_ = message.nonce;
                pairingContext_ = pairingContextId(identity_->deviceId, pairingPeer_,
                                                   pairingInitiatorNonce_, pairingAcceptorNonce_);
                pairHelloReceived_ = true;
                appendLog("已收到 Mac 配对握手 " + deviceIdFingerprint(pairingPeer_).substr(0, 16) + "…");
                // The initiating side's local consent is the explicit user
                // action that started this flow; confirm the observed context.
                {
                    PairingMessage confirm;
                    confirm.kind = PairingKind::confirm;
                    confirm.context = pairingContext_;
                    sendPairing(link, confirm);
                }
                break;
            }
            case PairingKind::deviceName:
                pairingPeerName_ = message.name;
                break;
            case PairingKind::confirm:
                if (!pairHelloReceived_ || message.context != pairingContext_)
                    throw WireError("pairing context mismatch");
                pairConfirmReceived_ = true;
                appendLog("Mac 已允许配对");
                break;
            case PairingKind::pinnedEndpoint: {
                if (!pairHelloReceived_ || message.context != pairingContext_)
                    throw WireError("pairing context mismatch");
                pairPinnedPort_ = message.port;
                pairPinnedEndpointReceived_ = true;
                break;
            }
            case PairingKind::cancel:
                closeLink(initialLink_, "peer cancelled");
                closeLink(pinnedLink_, "peer cancelled");
                setPhase(EnginePhase::error, "Mac 拒绝了配对请求");
                break;
            default:
                throw WireError("unexpected pairing message");
        }
        if (pairConfirmReceived_ && pairPinnedEndpointReceived_ && !pinnedLink_) {
            if (!pairingPeerName_.empty()) config_.peerName = pairingPeerName_;
            setPhase(EnginePhase::pairing, "正在确认双向信任…");
            pinnedLink_ = makeLink(config_.host, pairPinnedPort_, std::string(pairingAlpn),
                                   pairingPeer_, "pinned");
            if (!pinnedLink_) {
                setPhase(EnginePhase::error, "无法连接 Mac 的配对确认端口");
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
            if (pairCompleteSent_ && !pairCommitted_) commitPairing();
            break;
        case PairingKind::mainEndpoint: {
            if (message.context != pairingContext_)
                throw WireError("main endpoint context mismatch");
            if (!pairCommitted_) commitPairing();
            config_.mainPort = message.port;
            saveConfig();
            appendLog("已获得 Mac 主连接端口 " + std::to_string(message.port));
            setPhase(EnginePhase::connecting, "正在建立主会话…");
            beginMain(config_.host, config_.mainPort);
            break;
        }
        case PairingKind::cancel:
            closeLink(initialLink_, "peer cancelled");
            closeLink(pinnedLink_, "peer cancelled");
            setPhase(EnginePhase::error, "Mac 取消了配对");
            break;
        default:
            throw WireError("unexpected pinned pairing message");
    }
}

void Engine::commitPairing() {
    if (pairCommitted_) return;
    pairCommitted_ = true;
    config_.trusted = true;
    config_.peer = pairingPeer_;
    config_.pairingContext = pairingContext_;
    if (!pairingPeerName_.empty()) config_.peerName = pairingPeerName_;
    saveConfig();
    appendLog("配对已保存: " + (config_.peerName.empty() ? "Mac" : config_.peerName) +
              " · " + deviceIdFingerprint(config_.peer).substr(0, 16) + "…");
    updateSnapshot();
}

void Engine::handleControlBody(Link& link, const Bytes& body) {
    if (link.label != "main") return;
    ControlEnvelope envelope;
    try {
        envelope = decodeControl(body);
    } catch (const std::exception& e) {
        appendLog(std::string("控制消息无效: ") + e.what());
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
        if (hello.initiator || hello.device != config_.peer || hello.version != 2 ||
            hello.binding != mainBinding_ || (hello.required & ~hello.capabilities) != 0 ||
            (hello.required & capHeartbeat) == 0) {
            appendLog("主会话握手不匹配");
            link.failed = true;
            onLinkFailure(link);
            return;
        }
        mainHelloReceived_ = true;
        mainCapabilities_ = (capHeartbeat | capClipboard | capInput) & hello.capabilities;
        mainPeerReceiveMaximum_ = hello.receiveMaximum;
        if (!mainReadySent_) {
            sendControl(encodeControlReady(mainBinding_, true));
            mainReadySent_ = true;
        }
        appendLog("主会话能力: " + std::to_string(mainCapabilities_));
        if (mainReadyReceived_) activateMain();
        return;
    }
    if (envelope.binding != mainBinding_) {
        appendLog("控制消息绑定不匹配");
        link.failed = true;
        onLinkFailure(link);
        return;
    }
    switch (envelope.tag) {
        case 2:
            if (!envelope.readyTrusted || !*envelope.readyTrusted) {
                appendLog("对端未确认可信");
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
            if (pendingHeartbeat_ != 0 && envelope.nonce == pendingHeartbeat_) pendingHeartbeat_ = 0;
            break;
        case 6: {
            if (!mainActive_ || (mainCapabilities_ & capClipboard) == 0) {
                appendLog("对端在未协商剪贴板时发送了剪贴板消息");
                return;
            }
            try {
                auto message = decodeClipboardMessage(envelope.payload);
                receiveClipboard(message);
            } catch (const std::exception& e) {
                appendLog(std::string("剪贴板消息无效: ") + e.what());
                link.failed = true;
                onLinkFailure(link);
            }
            break;
        }
        case 7: {
            if (!mainActive_ || (mainCapabilities_ & capInput) == 0) {
                appendLog("对端在未协商输入时发送了租约消息");
                return;
            }
            try {
                auto message = decodeInputLease(envelope.payload);
                handleLease(message);
            } catch (const std::exception& e) {
                appendLog(std::string("租约消息无效: ") + e.what());
                link.failed = true;
                onLinkFailure(link);
            }
            break;
        }
        default:
            break;
    }
}

void Engine::activateMain() {
    if (mainActive_ || !mainHelloReceived_ || !mainReadyReceived_ || !mainReadySent_) return;
    mainActive_ = true;
    setPhase(EnginePhase::active,
             "已连接 " + (config_.peerName.empty() ? "Mac" : config_.peerName));
    appendLog("主会话激活");
    phaseStarted_ = nowMs();
    lastHeartbeat_ = nowMs();
    if (mainCapabilities_ & capInput) {
        try {
            mainLink_->inputId = mainLink_->mux.open(Channel::inputControl);
            mainLink_->motionId = mainLink_->mux.open(Channel::motion);
        } catch (const std::exception& e) {
            appendLog(std::string("打开输入通道失败: ") + e.what());
        }
        announceTargets(true);
    }
    clipboardSerialSeen_ = platform_.clipboardSerial();
    clipboardSuppressedUntil_ = 0;
    lastOfferedHash_.clear();
    lastAppliedHash_.clear();
    peerTargets_.clear();
    // Pairing sockets have no further purpose once the main is mutually ready.
    closeLink(pinnedLink_, "main active");
    closeLink(initialLink_, "main active");
    peerTopology_ = 0;
    controllerLeaseId_ = Uuid{};
    controllerRequesting_ = false;
    controllerCapturing_ = false;
}

void Engine::announceTargets(bool force) {
    if (!mainActive_ || !mainLink_ || (mainCapabilities_ & capInput) == 0) return;
    std::vector<DisplayDescriptor> displays;
    try {
        displays = platform_.displays();
    } catch (...) {
    }
    if (displays.empty()) {
        appendLog("没有可用显示器，无法声明输入目标");
        return;
    }
    topologyGeneration_ += 1;
    InputLeaseMessage message;
    message.kind = LeaseKind::targets;
    message.generation = topologyGeneration_;
    message.displays = std::move(displays);
    (void)force;
    try {
        sendLease(message);
        appendLog("已声明本机显示器（" + std::to_string(message.displays.size()) + " 台）");
    } catch (const std::exception& e) {
        appendLog(std::string("声明显示器失败: ") + e.what());
    }
}

void Engine::handleLease(const InputLeaseMessage& message) {
    switch (message.kind) {
        case LeaseKind::request: {
            if (lease_ && nowMs() >= lease_->expiresAt) revokeLease(1);
            if (lease_ && nowMs() < lease_->expiresAt) {
                InputLeaseMessage denied = message;
                denied.kind = LeaseKind::denied;
                denied.reason = 2;  // busy
                sendLease(denied);
                return;
            }
            if (controllerCapturing_ || controllerRequesting_) {
                InputLeaseMessage denied = message;
                denied.kind = LeaseKind::denied;
                denied.reason = 2;  // busy (this side is currently controlling the peer)
                sendLease(denied);
                return;
            }
            if (!inputAllowed_) {
                InputLeaseMessage denied = message;
                denied.kind = LeaseKind::denied;
                denied.reason = 1;  // permissionDenied
                sendLease(denied);
                appendLog("拒绝远程控制请求：本机未允许");
                return;
            }
            const auto displays = platform_.displays();
            const auto found = std::find_if(displays.begin(), displays.end(),
                                            [&](const DisplayDescriptor& d) {
                                                return d.id == message.displayId;
                                            });
            if (found == displays.end() || message.topologyGeneration != topologyGeneration_) {
                InputLeaseMessage denied = message;
                denied.kind = LeaseKind::denied;
                denied.reason = 3;  // wrongTarget
                sendLease(denied);
                return;
            }
            LeaseState lease;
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
            sendLease(granted);
            appendLog("已允许远程键鼠控制");
            break;
        }
        case LeaseKind::renew: {
            if (!lease_ || message.leaseId != lease_->leaseId) return;
            if (nowMs() >= lease_->expiresAt) {
                revokeLease(1);
                return;
            }
            lease_->ttl = message.ttl;
            lease_->expiresAt = nowMs() + message.ttl;
            InputLeaseMessage renewed;
            renewed.kind = LeaseKind::renewed;
            renewed.leaseId = lease_->leaseId;
            renewed.ttl = message.ttl;
            sendLease(renewed);
            break;
        }
        case LeaseKind::release:
            if (lease_ && message.leaseId == lease_->leaseId) revokeLease(11);  // leave
            break;
        case LeaseKind::targets:
            if (message.generation > peerTopology_) {
                peerTopology_ = message.generation;
                peerTargets_ = message.displays;
                appendLog("Mac 可控制显示器: " +
                          std::to_string(peerTargets_.size()) + " 台");
                if (controllerCapturing_) stopControlMac(true);
            }
            break;
        case LeaseKind::grant:
            if (controllerRequesting_ && message.requestId == controllerRequestId_)
                beginControllerGrant(message);
            break;
        case LeaseKind::denied:
            if (controllerRequesting_ && message.requestId == controllerRequestId_) {
                controllerRequesting_ = false;
                appendLog("Mac 拒绝了键鼠控制请求（原因 " +
                          std::to_string(message.reason) + "）");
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
                appendLog("Mac 撤回了键鼠控制（原因 " + std::to_string(message.reason) + "）");
                stopControlMac(false);
            }
            break;
        default:
            break;
    }
}

void Engine::handleInputBody(Link& link, Channel channel, const Bytes& body) {
    if (!mainActive_ || !lease_) return;
    auto packet = decodeInputPacket(body, channel == Channel::motion, mainBinding_, lease_->leaseId);
    if (!packet) return;  // late packet for a retired lease
    if (nowMs() >= lease_->expiresAt) {
        revokeLease(1);
        return;
    }
    handleIncomingPacket(*packet);
}

void Engine::handleIncomingPacket(const InputPacket& packet) {
    auto settle = [&](const MotionSample& sample, InjectionBatch& batch) {
        if (sample.sequence == 0 || sample.sequence <= motionSequence_) return;
        const double dx = sample.dx - appliedDx_;
        const double dy = sample.dy - appliedDy_;
        const double sx = sample.scrollX - appliedScrollX_;
        const double sy = sample.scrollY - appliedScrollY_;
        if (dx != 0 || dy != 0) {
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
        if (batch.events.empty()) return;
        try {
            platform_.applyInput(batch);
        } catch (const std::exception& e) {
            appendLog(std::string("本地输入注入失败: ") + e.what());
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
                batch.events.push_back(event);
                held_.insert(control);
            }
            flushFuture(batch);
            commit(batch);
            break;
        }
        case ReliableKind::transition: {
            controlSequence_ = packet.controlSequence;
            InjectionBatch batch;
            batch.displayId = lease_ ? lease_->displayId : "";
            settle(packet.finalSample, batch);
            InjectionEvent anchor;
            anchor.kind = InjectionEvent::Kind::anchor;
            anchor.x = packet.anchorX;
            anchor.y = packet.anchorY;
            batch.events.push_back(anchor);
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
            batch.events.push_back(semantic);
            if (packet.semantic.kind == SemanticKind::press)
                held_.insert(packet.semantic.control);
            else if (packet.semantic.kind == SemanticKind::release)
                held_.erase(packet.semantic.control);
            epoch_ = packet.nextEpoch;
            appliedDx_ = appliedDy_ = appliedScrollX_ = appliedScrollY_ = 0;
            flushFuture(batch);
            commit(batch);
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
            settle(packet.finalSample, batch);
            InjectionEvent anchor;
            anchor.kind = InjectionEvent::Kind::anchor;
            anchor.x = packet.anchorX;
            anchor.y = packet.anchorY;
            batch.events.push_back(anchor);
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
    const auto leaseId = lease_->leaseId;
    lease_.reset();
    held_.clear();
    motionGate_ = false;
    futureMotion_.clear();
    platform_.releaseInput();
    InputLeaseMessage revoked;
    revoked.kind = LeaseKind::revoked;
    revoked.leaseId = leaseId;
    revoked.reason = reason;
    try {
        sendLease(revoked);
    } catch (...) {
    }
    appendLog("远程键鼠已释放");
}

void Engine::clipboardTick(std::uint64_t now) {
    if (!mainActive_ || !mainLink_ || (mainCapabilities_ & capClipboard) == 0) return;
    if (now - clipboardPollAt_ < 200) return;
    clipboardPollAt_ = now;
    if (!config_.clipboardEnabled) return;
    if (now < clipboardSuppressedUntil_) {
        clipboardSerialSeen_ = platform_.clipboardSerial();
        return;
    }
    const auto serial = platform_.clipboardSerial();
    if (serial != clipboardSerialSeen_) {
        clipboardSerialSeen_ = serial;
        if (serial == clipboardAppliedSerial_) return;
        auto snapshot = platform_.readClipboard();
        if (!snapshot || snapshot->formats.empty()) return;
        auto hash = hashClipboardFormats(snapshot->formats);
        if (!lastAppliedHash_.empty() && hash == lastAppliedHash_) return;
        sendLocalClipboard(false);
    }
    if (outgoingClip_ && now >= outgoingClip_->deadline) {
        ClipboardMessage withdraw;
        withdraw.kind = ClipboardKind::withdraw;
        withdraw.offerId = outgoingClip_->offer.entryId;
        sendControl(encodeControlClipboard(mainBinding_, encodeClipboardMessage(withdraw)));
        outgoingClip_.reset();
        lastOfferedHash_.clear();
    }
    if (incomingClip_ && now >= incomingClip_->deadline) incomingClip_.reset();
}

void Engine::sendLocalClipboard(bool force) {
    if (!config_.clipboardEnabled || !mainActive_ || !mainLink_) return;
    auto snapshot = platform_.readClipboard();
    if (!snapshot || snapshot->formats.empty()) return;
    std::map<std::string, Bytes> usable;
    std::size_t total = 0;
    for (const auto& [type, bytes] : snapshot->formats) {
        if (!supportedClipboardType(type)) continue;
        if (type == "public.tiff" && usable.contains("public.png")) continue;
        usable[type] = bytes;
        total += bytes.size();
    }
    if (usable.empty()) return;
    if (total > clipboardMainBlobMaximum) {
        appendLog("剪贴板内容超过 1 MiB，本版本未发送");
        return;
    }
    try {
        ClipboardOffer offer;
        offer.entryId = randomUuid();
        offer.source = identity_->deviceId;
        offer.retentionMilliseconds = 600000;
        std::map<Uuid, Bytes> blobs;
        for (const auto& [type, bytes] : usable) {
            ClipboardRepresentation representation;
            representation.type = type;
            representation.blobId = randomUuid();
            representation.byteCount = static_cast<std::uint32_t>(bytes.size());
            representation.sha256 = sha256(bytes);
            if (type == "public.utf8-plain-text" && bytes.size() <= 16 * 1024) {
                representation.inlineBytes = bytes;
                representation.hasInline = true;
            }
            blobs[representation.blobId] = bytes;
            offer.representations.push_back(std::move(representation));
        }
        offer.contentHash = computeClipboardContentHash(offer);
        if (!force && !lastOfferedHash_.empty() && offer.contentHash == lastOfferedHash_) return;
        if (outgoingClip_) {
            ClipboardMessage withdraw;
            withdraw.kind = ClipboardKind::withdraw;
            withdraw.offerId = outgoingClip_->offer.entryId;
            sendControl(encodeControlClipboard(mainBinding_, encodeClipboardMessage(withdraw)));
        }
        OutgoingClip outgoing;
        outgoing.offer = offer;
        outgoing.blobs = std::move(blobs);
        outgoing.deadline = nowMs() + offer.retentionMilliseconds;
        outgoingClip_ = std::move(outgoing);
        lastOfferedHash_ = offer.contentHash;
        ClipboardMessage message;
        message.kind = ClipboardKind::offer;
        message.offer = offer;
        sendControl(encodeControlClipboard(mainBinding_, encodeClipboardMessage(message)));
        appendLog("已发送剪贴板: " + joinTypes(usable));
    } catch (const std::exception& e) {
        appendLog(std::string("发送剪贴板失败: ") + e.what());
    }
}

void Engine::receiveClipboard(const ClipboardMessage& message) {
    switch (message.kind) {
        case ClipboardKind::offer: {
            const auto& offer = message.offer;
            if (offer.source != config_.peer) {
                appendLog("剪贴板来源身份不匹配");
                return;
            }
            if (!config_.clipboardEnabled) {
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
            if (!supported || total > clipboardMainBlobMaximum) {
                ClipboardMessage receipt;
                receipt.kind = ClipboardKind::receipt;
                receipt.offerId = offer.entryId;
                receipt.status = ClipboardStatus::unavailable;
                sendControl(encodeControlClipboard(mainBinding_, encodeClipboardMessage(receipt)));
                appendLog("对端剪贴板格式或大小不受支持");
                return;
            }
            ClipboardMessage receipt;
            receipt.kind = ClipboardKind::receipt;
            receipt.offerId = offer.entryId;
            receipt.status = ClipboardStatus::accepted;
            sendControl(encodeControlClipboard(mainBinding_, encodeClipboardMessage(receipt)));
            IncomingClip job;
            job.offer = offer;
            job.deadline = nowMs() + offer.retentionMilliseconds;
            for (const auto& representation : offer.representations) {
                if (representation.hasInline) job.downloaded[representation.type] = representation.inlineBytes;
            }
            incomingClip_ = std::move(job);
            appendLog("收到对端剪贴板，开始下载");
            startClipboardDownload(*incomingClip_);
            break;
        }
        case ClipboardKind::pull: {
            if (!outgoingClip_ || message.offerId != outgoingClip_->offer.entryId) {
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
            if (message.offset > it->second.size()) return;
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
            if (!incomingClip_ || message.requestId != incomingClip_->requestId) return;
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
                appendLog("剪贴板分块校验失败");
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
        ClipboardMessage pull;
        pull.kind = ClipboardKind::pull;
        pull.offerId = job.offer.entryId;
        pull.blobId = representation.blobId;
        pull.requestId = job.requestId;
        pull.offset = 0;
        try {
            sendControl(encodeControlClipboard(mainBinding_, encodeClipboardMessage(pull)));
        } catch (const std::exception& e) {
            appendLog(std::string("请求剪贴板内容失败: ") + e.what());
            incomingClip_.reset();
        }
        return;
    }
    applyIncomingClipboard(job);
}

void Engine::applyIncomingClipboard(IncomingClip& job) {
    if (job.applied) return;
    try {
        if (platform_.writeClipboard(job.downloaded)) {
            job.applied = true;
            {
                std::map<std::string, Bytes> writable;
                for (const auto& type : {"public.utf8-plain-text", "public.png",
                                         "public.html", "public.rtf"}) {
                    if (auto it = job.downloaded.find(type); it != job.downloaded.end())
                        writable[type] = it->second;
                }
                lastAppliedHash_ = hashClipboardFormats(writable);
            }
            clipboardAppliedSerial_ = platform_.clipboardSerial();
            clipboardSerialSeen_ = clipboardAppliedSerial_;
            clipboardSuppressedUntil_ = nowMs() + 1000;
            appendLog("已应用到本机剪贴板: " + joinTypes(job.downloaded));
        } else {
            appendLog("写入本机剪贴板失败");
        }
    } catch (const std::exception& e) {
        appendLog(std::string("应用剪贴板失败: ") + e.what());
    }
    incomingClip_.reset();
}

void Engine::tick(std::uint64_t now) {
    if (!autoConnectAttempted_ && phase_ == EnginePhase::idle && config_.trusted &&
        !config_.host.empty() && config_.mainPort != 0 && now >= autoConnectAt_) {
        autoConnectAttempted_ = true;
        beginMain(config_.host, config_.mainPort);
    }
    if (initialLink_ && phase_ == EnginePhase::pairing) {
        if (now - phaseStarted_ > 6000 && !pairHelloReceived_) {
            closeLink(initialLink_, "配对握手超时");
            setPhase(EnginePhase::error, "Mac 未响应配对握手");
        }
        if (now >= pairDeadline_) {
            closeLink(initialLink_, "配对窗口到期");
            closeLink(pinnedLink_, "配对窗口到期");
            setPhase(EnginePhase::error, "配对窗口已到期");
        }
    }
    if (mainLink_) {
        if (!mainActive_ && now - phaseStarted_ > 6000) {
            closeLink(mainLink_, "主会话握手超时");
            setPhase(EnginePhase::error, "主会话握手超时");
        }
        if (mainActive_) {
            if (pendingHeartbeat_ != 0 && now - pendingHeartbeatAt_ > 3000) {
                closeLink(mainLink_, "心跳超时");
                setPhase(EnginePhase::error, "与 Mac 的心跳中断");
            } else if (pendingHeartbeat_ == 0 && now - lastHeartbeat_ >= 1000) {
                lastHeartbeat_ = now;
                pendingHeartbeat_ = ++heartbeatNonce_;
                pendingHeartbeatAt_ = now;
                try {
                    sendControl(encodeControlPing(mainBinding_, pendingHeartbeat_));
                } catch (...) {
                }
            }
            clipboardTick(now);
        }
    }
    if (controllerCapturing_) {
        if (now >= controllerExpiry_) {
            appendLog("Mac 键鼠租约已到期");
            stopControlMac(false);
        } else {
            if (now - controllerLastMotionAt_ >= 16) {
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
}

void Engine::toggleControlMac() {
    if (controllerCapturing_ || controllerRequesting_) {
        stopControlMac(true);
    } else {
        startControlMac();
    }
}

void Engine::startControlMac() {
    if (!mainActive_ || !mainLink_ || (mainCapabilities_ & capInput) == 0) {
        appendLog("主会话尚未支持键鼠输入");
        return;
    }
    if (lease_) {
        appendLog("本机正在被 Mac 控制，暂不能反向控制");
        return;
    }
    if (peerTargets_.empty()) {
        appendLog("尚未收到 Mac 的显示器信息");
        return;
    }
    if (controllerRequesting_ || controllerCapturing_) return;
    const auto& display = peerTargets_.front();
    controllerRequestId_ = randomUuid();
    controllerDisplayId_ = display.id;
    controllerTtl_ = 1200;
    controllerExpiry_ = nowMs() + controllerTtl_;
    controllerRequesting_ = true;
    InputLeaseMessage request;
    request.kind = LeaseKind::request;
    request.requestId = controllerRequestId_;
    request.displayId = display.id;
    request.topologyGeneration = peerTopology_;
    request.ttl = controllerTtl_;
    sendLease(request);
    appendLog("请求控制 Mac 显示器 " + display.id);
}

void Engine::beginControllerGrant(const InputLeaseMessage& grant) {
    controllerRequesting_ = false;
    if (grant.topologyGeneration != peerTopology_) {
        appendLog("Mac 的显示器布局已变化，请重新点击控制");
        InputLeaseMessage release;
        release.kind = LeaseKind::release;
        release.leaseId = grant.leaseId;
        sendLease(release);
        return;
    }
    const auto display = std::find_if(peerTargets_.begin(), peerTargets_.end(),
                                      [&](const DisplayDescriptor& item) {
                                          return item.id == grant.displayId;
                                      });
    if (display == peerTargets_.end()) {
        appendLog("Mac 授予了未知显示器的控制权");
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
    controllerAnchorX_ = display->x + display->width / 2;
    controllerAnchorY_ = display->y + display->height / 2;
    controllerEpoch_ = 0;
    controllerControlSeq_ = 0;
    controllerMotionSeq_ = 0;
    controllerDx_ = controllerDy_ = controllerScrollX_ = controllerScrollY_ = 0;
    controllerLastSentDx_ = controllerLastSentDy_ = 0;
    controllerLastSentScrollX_ = controllerLastSentScrollY_ = 0;
    controllerHeld_.clear();
    controllerLastMotionAt_ = nowMs();
    if (!platform_.startCapture([this](const CaptureEvent& event) {
            EngineCommand command;
            command.kind = EngineCommand::Kind::capture;
            command.capture = event;
            post(std::move(command));
        })) {
        appendLog("本机键鼠捕获不可用");
        InputLeaseMessage release;
        release.kind = LeaseKind::release;
        release.leaseId = grant.leaseId;
        sendLease(release);
        controllerLeaseId_ = Uuid{};
        return;
    }
    controllerCapturing_ = true;
    sendControllerEnter();
    appendLog("已开始控制 Mac（Ctrl+Alt+Esc 退出）");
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
    sendInputPacket(packet);
}

void Engine::sendControllerMotion() {
    if (!controllerCapturing_) return;
    const bool changed = controllerDx_ != controllerLastSentDx_ ||
                         controllerDy_ != controllerLastSentDy_ ||
                         controllerScrollX_ != controllerLastSentScrollX_ ||
                         controllerScrollY_ != controllerLastSentScrollY_;
    if (!changed) return;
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

void Engine::stopControlMac(bool notifyPeer) {
    if (!controllerCapturing_ && !controllerRequesting_) return;
    const bool wasCapturing = controllerCapturing_;
    if (wasCapturing && notifyPeer) sendControllerTransition(std::nullopt, true);
    controllerCapturing_ = false;
    controllerRequesting_ = false;
    platform_.stopCapture();
    controllerLeaseId_ = Uuid{};
    controllerHeld_.clear();
    controllerDx_ = controllerDy_ = controllerScrollX_ = controllerScrollY_ = 0;
    controllerLastSentDx_ = controllerLastSentDy_ = 0;
    controllerLastSentScrollX_ = controllerLastSentScrollY_ = 0;
    controllerMotionDirty_ = false;
    appendLog("已停止控制 Mac");
}

void Engine::handleCapture(const CaptureEvent& event) {
    if (!controllerCapturing_ || !mainLink_) return;
    if (event.kind == CaptureEvent::Kind::emergency) {
        stopControlMac(true);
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
            sendControllerTransition(SemanticInput{SemanticKind::release, event.control, 0, 0}, false);
            break;
        }
        case CaptureEvent::Kind::move:
            controllerDx_ += event.dx;
            controllerDy_ += event.dy;
            controllerAnchorX_ = std::clamp(controllerAnchorX_ + event.dx,
                                             controllerBoundsX_,
                                             controllerBoundsX_ + controllerBoundsW_ - 1);
            controllerAnchorY_ = std::clamp(controllerAnchorY_ + event.dy,
                                             controllerBoundsY_,
                                             controllerBoundsY_ + controllerBoundsH_ - 1);
            controllerMotionDirty_ = true;
            if (nowMs() - controllerLastMotionAt_ >= 16) {
                controllerLastMotionAt_ = nowMs();
                sendControllerMotion();
            }
            break;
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

void Engine::appendLog(const std::string& line) {
    auto entry = timestamp() + "  " + line;
    log_.push_back(entry);
    while (log_.size() > 200) log_.pop_front();
    platform_.log(entry);
    updateSnapshot();
}

void Engine::setPhase(EnginePhase phase, const std::string& status) {
    phase_ = phase;
    status_ = status;
    updateSnapshot();
}

void Engine::updateSnapshot() {
    std::lock_guard lock(snapshotMutex_);
    snapshot_.phase = phase_;
    snapshot_.status = status_;
    snapshot_.trusted = config_.trusted;
    snapshot_.connected = mainActive_;
    snapshot_.peerName = config_.peerName;
    snapshot_.peerFingerprint = config_.trusted ? deviceIdFingerprint(config_.peer) : "";
    snapshot_.clipboardEnabled = config_.clipboardEnabled;
    snapshot_.inputAllowed = inputAllowed_;
    snapshot_.canControl = mainActive_ && (mainCapabilities_ & capInput) != 0 &&
                           !peerTargets_.empty() && !lease_.has_value();
    snapshot_.controlling = controllerCapturing_ || controllerRequesting_;
    snapshot_.host = config_.host;
    snapshot_.mainPort = config_.mainPort;
    snapshot_.sentControl = sentControl_;
    snapshot_.receivedControl = receivedControl_;
    snapshot_.log.assign(log_.begin(), log_.end());
}

}  // namespace dfw
