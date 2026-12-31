#include "protocol/wire.hpp"

#include <algorithm>
#include <cmath>
#include <set>

#include "common/crypto.hpp"
#include "common/json.hpp"

namespace dfw {
namespace {

constexpr std::string_view controlMagic = "DF2POC01";
constexpr std::string_view pairingMagic = "DF2PAIR1";
constexpr std::string_view leaseMagic = "DF2LEAS1";
constexpr std::string_view inputMagic = "DF2INP01";
constexpr std::string_view clipboardMagic = "DF2CLIP1";

Bytes withMagic(std::string_view magic) { return Bytes(magic.begin(), magic.end()); }

bool standardDisplayBounds(const DisplayDescriptor& display) {
    if (!finiteInRange(display.x, 1e6) || !finiteInRange(display.y, 1e6) ||
        !std::isfinite(display.width) || !std::isfinite(display.height) ||
        display.width < 1 || display.height < 1 ||
        display.width > 1e6 || display.height > 1e6)
        return false;
    return std::abs(display.x + display.width) <= 1e6 &&
           std::abs(display.y + display.height) <= 1e6;
}

bool validText(const std::string& text) {
    if (text.empty() || text.size() > 128) return false;
    for (unsigned char c : text) {
        if (c < 0x20 || c == 0x7F) return false;
    }
    return true;
}

void appendText(Bytes& out, const std::string& text) {
    if (!validText(text)) throw WireError("invalid text");
    storeLE16(out, static_cast<std::uint16_t>(text.size()));
    append(out, text);
}

std::string readText(Reader& reader) {
    const auto length = reader.u16();
    if (length == 0 || length > 128) throw WireError("invalid text length");
    auto text = reader.text(length);
    if (!validText(text)) throw WireError("invalid text");
    return text;
}

void appendBinding(Bytes& out, const Binding& binding) {
    append(out, std::span<const std::uint8_t>(binding.session.data(), 16));
    storeLE64(out, binding.generation);
}

Binding readBinding(Reader& reader) {
    Binding binding;
    binding.session = reader.uuid();
    binding.generation = reader.u64();
    if (binding.generation == 0 || binding.generation == UINT64_MAX)
        throw WireError("invalid binding generation");
    return binding;
}

bool validStatus(std::uint8_t raw) {
    return raw >= 1 && raw <= 6;
}

}  // namespace

Bytes encodeControlHello(const ControlHello& hello) {
    if (hello.receiveMaximum < controlMinimumReceive || hello.receiveMaximum > controlMaximumBody)
        throw WireError("invalid receive maximum");
    if (hello.required & ~hello.capabilities) throw WireError("required capability missing");
    Bytes out;
    out.reserve(82);
    out.push_back(1);
    append(out, controlMagic);
    storeLE32(out, hello.version);
    append(out, std::span<const std::uint8_t>(hello.device.data(), 32));
    out.push_back(hello.initiator ? 1 : 0);
    appendBinding(out, hello.binding);
    storeLE32(out, hello.capabilities);
    storeLE32(out, hello.required);
    storeLE32(out, hello.receiveMaximum);
    if (out.size() != ControlHello::fixedBodyBytes) throw WireError("hello encoding");
    for (const auto& ext : hello.extensions) {
        if (ext.value.size() > 0xFFFFu) throw WireError("hello extension too large");
        storeLE16(out, ext.type);
        storeLE16(out, static_cast<std::uint16_t>(ext.value.size()));
        append(out, ext.value);
    }
    if (out.size() > ControlHello::maximumBodyBytes) throw WireError("hello too large");
    return out;
}

Bytes encodeControlReady(const Binding& binding, bool trusted) {
    Bytes out;
    out.push_back(2);
    appendBinding(out, binding);
    out.push_back(trusted ? 1 : 0);
    if (out.size() != 26) throw WireError("ready encoding");
    return out;
}

Bytes encodeControlPing(const Binding& binding, std::uint64_t nonce) {
    if (nonce == 0) throw WireError("zero nonce");
    Bytes out;
    out.push_back(3);
    appendBinding(out, binding);
    storeLE64(out, nonce);
    return out;
}

Bytes encodeControlPong(const Binding& binding, std::uint64_t nonce) {
    if (nonce == 0) throw WireError("zero nonce");
    Bytes out;
    out.push_back(4);
    appendBinding(out, binding);
    storeLE64(out, nonce);
    return out;
}

Bytes encodeControlClipboard(const Binding& binding, std::span<const std::uint8_t> message) {
    if (message.empty() || message.size() > clipboardMaximumBody) throw WireError("clipboard too large");
    Bytes out;
    out.push_back(6);
    appendBinding(out, binding);
    append(out, message);
    return out;
}

Bytes encodeControlInputLease(const Binding& binding, std::span<const std::uint8_t> message) {
    if (message.empty() || message.size() > inputLeaseMaximumBody) throw WireError("lease too large");
    Bytes out;
    out.push_back(7);
    appendBinding(out, binding);
    append(out, message);
    return out;
}

Bytes encodeControlBulk(const Binding& binding, std::span<const std::uint8_t> message) {
    if (message.size() != 17 && message.size() != 19) throw WireError("bulk control size");
    Bytes out{8};
    appendBinding(out, binding);
    append(out, message);
    return out;
}

Bytes encodeControlTransfer(const Binding& binding, std::span<const std::uint8_t> message) {
    if (message.empty() || message.size() > transferMaximumBody) throw WireError("transfer size");
    Bytes out{9};
    appendBinding(out, binding);
    append(out, message);
    return out;
}

Bytes encodeControlNetworkMembership(const Binding& binding, std::span<const std::uint8_t> message) {
    if (message.empty() || message.size() > networkMembershipMaximumBody)
        throw WireError("network membership size");
    Bytes out{16};
    appendBinding(out, binding);
    append(out, message);
    return out;
}

Bytes encodeControlClipboardCollections(const Binding& binding, std::span<const std::uint8_t> message) {
    if (message.empty() || message.size() > clipboardCollectionsMaximumBody)
        throw WireError("clipboard collections size");
    Bytes out{17};
    appendBinding(out, binding);
    append(out, message);
    return out;
}

ControlEnvelope decodeControl(std::span<const std::uint8_t> body) {
    Reader reader(body);
    ControlEnvelope envelope;
    envelope.tag = reader.byte();
    if (envelope.tag == 1) {
        if (body.size() < ControlHello::fixedBodyBytes || body.size() > ControlHello::maximumBodyBytes)
            throw WireError("hello size");
        auto magic = reader.take(8);
        if (std::memcmp(magic.data(), controlMagic.data(), 8) != 0) throw WireError("hello magic");
        ControlHello hello;
        hello.version = reader.u32();
        hello.device = reader.device();
        const auto initiator = reader.byte();
        if (initiator > 1) throw WireError("hello initiator");
        hello.initiator = initiator == 1;
        hello.binding = readBinding(reader);
        hello.capabilities = reader.u32();
        hello.required = reader.u32();
        hello.receiveMaximum = reader.u32();
        if (hello.receiveMaximum < controlMinimumReceive || hello.receiveMaximum > controlMaximumBody)
            throw WireError("hello receive maximum");
        if (hello.required & ~hello.capabilities) throw WireError("hello required");
        while (reader.remaining() > 0) {
            if (reader.remaining() < 4) throw WireError("hello extension truncated");
            ControlHelloExtension ext;
            ext.type = reader.u16();
            const auto length = reader.u16();
            auto value = reader.take(length);
            ext.value.assign(value.begin(), value.end());
            hello.extensions.push_back(std::move(ext));
        }
        reader.end();
        envelope.binding = hello.binding;
        envelope.hello = hello;
        return envelope;
    }
    if (body.size() < 25) throw WireError("control message too short");
    const auto binding = readBinding(reader);
    envelope.binding = binding;
    switch (envelope.tag) {
        case 2: {
            if (reader.remaining() != 1) throw WireError("ready size");
            const auto trusted = reader.byte();
            if (trusted > 1) throw WireError("ready trusted");
            reader.end();
            envelope.readyTrusted = trusted == 1;
            return envelope;
        }
        case 3:
        case 4: {
            if (reader.remaining() != 8) throw WireError("ping size");
            envelope.nonce = reader.u64();
            if (envelope.nonce == 0) throw WireError("zero nonce");
            reader.end();
            return envelope;
        }
        case 6:
        case 7:
        case 8:
        case 9:
        case 16:
        case 17: {
            if (reader.remaining() == 0) throw WireError("empty payload");
            auto payload = reader.take(reader.remaining());
            envelope.payload.assign(payload.begin(), payload.end());
            if (envelope.tag == 6 && envelope.payload.size() > clipboardMaximumBody)
                throw WireError("clipboard too large");
            if (envelope.tag == 7 && envelope.payload.size() > inputLeaseMaximumBody)
                throw WireError("lease too large");
            if (envelope.tag == 8 && envelope.payload.size() != 17 && envelope.payload.size() != 19)
                throw WireError("bulk control size");
            if (envelope.tag == 9 && envelope.payload.size() > transferMaximumBody)
                throw WireError("transfer size");
            if (envelope.tag == 16 && envelope.payload.size() > networkMembershipMaximumBody)
                throw WireError("network membership too large");
            if (envelope.tag == 17 && envelope.payload.size() > clipboardCollectionsMaximumBody)
                throw WireError("clipboard collections too large");
            return envelope;
        }
        default: {
            // 前向兼容：tag >= 5 均为带 25 字节固定 binding 头的可选业务帧。
            // 未知顶层 tag 保留原始 payload 交给上层校验会话状态后忽略，绝不撕毁主连接。
            if (envelope.tag < 5) throw WireError("unknown control tag");
            if (body.size() > controlMaximumBody) throw WireError("control payload too large");
            auto payload = reader.take(reader.remaining());
            envelope.payload.assign(payload.begin(), payload.end());
            return envelope;
        }
    }
}

Bytes encodePairing(const PairingMessage& message) {
    Bytes out = withMagic(pairingMagic);
    switch (message.kind) {
        case PairingKind::hello:
            if (message.nonce.size() != 32) throw WireError("pairing nonce");
            out.insert(out.end(), {1, 2, 0, static_cast<std::uint8_t>(message.initiator ? 0 : 1)});
            append(out, std::span<const std::uint8_t>(message.device.data(), 32));
            append(out, message.nonce);
            break;
        case PairingKind::deviceName:
            if (!validText(message.name)) throw WireError("pairing name");
            out.push_back(6);
            append(out, message.name);
            break;
        case PairingKind::confirm:
        case PairingKind::cancel:
        case PairingKind::complete: {
            const auto tag = static_cast<std::uint8_t>(message.kind);
            if (message.context.size() != 32) throw WireError("pairing context");
            out.push_back(tag);
            append(out, message.context);
            break;
        }
        case PairingKind::pinnedEndpoint:
        case PairingKind::mainEndpoint:
            if (message.port == 0 || message.context.size() != 32)
                throw WireError("pairing endpoint");
            out.push_back(static_cast<std::uint8_t>(message.kind));
            append(out, message.context);
            storeLE16(out, message.port);
            break;
    }
    if (out.size() > 512) throw WireError("pairing message too large");
    return out;
}

PairingMessage decodePairing(std::span<const std::uint8_t> body) {
    if (body.size() < 9 || body.size() > 512) throw WireError("pairing size");
    if (std::memcmp(body.data(), pairingMagic.data(), 8) != 0) throw WireError("pairing magic");
    Reader reader(body.subspan(8));
    PairingMessage message;
    const auto tag = reader.byte();
    if (tag == 1) {
        if (body.size() != 76) throw WireError("pairing hello size");
        const auto version = reader.byte();
        const auto zero = reader.byte();
        if (version != 2 || zero != 0) throw WireError("pairing version");
        const auto role = reader.byte();
        if (role > 1) throw WireError("pairing role");
        message.kind = PairingKind::hello;
        message.initiator = role == 0;
        message.device = reader.device();
        auto nonce = reader.take(32);
        message.nonce.assign(nonce.begin(), nonce.end());
        reader.end();
        return message;
    }
    if (tag == 6) {
        message.kind = PairingKind::deviceName;
        message.name = reader.text(reader.remaining());
        if (!validText(message.name)) throw WireError("pairing name");
        return message;
    }
    if (tag < 2 || tag > 7) throw WireError("pairing tag");
    const bool hasPort = tag == 4 || tag == 7;
    if (body.size() != (hasPort ? 43u : 41u)) throw WireError("pairing body size");
    message.kind = static_cast<PairingKind>(tag);
    auto context = reader.take(32);
    message.context.assign(context.begin(), context.end());
    if (hasPort) message.port = reader.u16();
    if (hasPort && message.port == 0) throw WireError("pairing port");
    reader.end();
    return message;
}

Bytes pairingContextId(const DeviceId& initiator, const DeviceId& acceptor,
                       std::span<const std::uint8_t> initiatorNonce,
                       std::span<const std::uint8_t> acceptorNonce) {
    if (initiatorNonce.size() != 32 || acceptorNonce.size() != 32 ||
        std::memcmp(initiatorNonce.data(), acceptorNonce.data(), 32) == 0)
        throw WireError("pairing nonce");
    Bytes canonical = withMagic("DeskFuse/v2/pair-context");
    canonical.push_back(0);
    storeLE16(canonical, 2);
    append(canonical, std::span<const std::uint8_t>(initiator.data(), 32));
    append(canonical, std::span<const std::uint8_t>(acceptor.data(), 32));
    append(canonical, initiatorNonce);
    append(canonical, acceptorNonce);
    return sha256(canonical);
}

InputControl InputControl::key(std::uint16_t page, std::uint16_t usage) {
    InputControl control;
    control.type = Type::key;
    control.page = page;
    control.usage = usage;
    return control;
}

InputControl InputControl::mouseButton(std::uint8_t index) {
    InputControl control;
    control.type = Type::button;
    control.button = index;
    return control;
}

bool InputControl::valid() const {
    if (type == Type::key) {
        if (page == 0xFF && usage == 3) return true;
        if (page == macAuxPage && usage <= 23) return true;
        return page == 7 && usage >= 0x04 && usage <= 0xE7;
    }
    return button < 32;
}

bool InputControl::modifier() const {
    if (type == Type::key && page == 0xFF && usage == 3) return true;
    return type == Type::key && page == 7 && usage >= 0xE0 && usage <= 0xE7;
}

std::uint32_t InputControl::sortKey() const {
    if (type == Type::key) return (static_cast<std::uint32_t>(page) << 16) | usage;
    return 0xFFFF0000u | button;
}

bool MotionSample::valid(bool allowZero) const {
    if (epoch == 0 || epoch == UINT64_MAX || sequence == UINT64_MAX) return false;
    if (sequence == 0 && !(allowZero && dx == 0 && dy == 0 && scrollX == 0 && scrollY == 0))
        return false;
    return finiteInRange(dx, 1e9) && finiteInRange(dy, 1e9) &&
           finiteInRange(scrollX, 1e9) && finiteInRange(scrollY, 1e9);
}

bool TrackpadEvent::valid() const {
    switch (kind) {
        case TrackpadKind::swipe:
        case TrackpadKind::scrollPhase:
            return argument >= 1 && argument <= 4 && value == 0;
        case TrackpadKind::spread:
        case TrackpadKind::pinch:
        case TrackpadKind::swipeFromRightEdge:
        case TrackpadKind::threeFingerTap:
        case TrackpadKind::smartMagnify:
            return argument == 0 && value == 0;
        case TrackpadKind::magnify:
            return argument >= 1 && argument <= 3 && finiteInRange(value, 10);
    }
    return false;
}

namespace {
void appendSample(Bytes& out, const MotionSample& sample, bool allowZero) {
    if (!sample.valid(allowZero)) throw WireError("invalid motion sample");
    storeLE64(out, sample.epoch);
    storeLE64(out, sample.sequence);
    storeDouble(out, sample.dx);
    storeDouble(out, sample.dy);
    storeDouble(out, sample.scrollX);
    storeDouble(out, sample.scrollY);
}

MotionSample readSample(Reader& reader, bool allowZero) {
    MotionSample sample;
    sample.epoch = reader.u64();
    sample.sequence = reader.u64();
    sample.dx = reader.f64();
    sample.dy = reader.f64();
    sample.scrollX = reader.f64();
    sample.scrollY = reader.f64();
    if (!sample.valid(allowZero)) throw WireError("invalid motion sample");
    return sample;
}

void appendAnchor(Bytes& out, double x, double y) {
    if (!finiteInRange(x, 1e6) || !finiteInRange(y, 1e6)) throw WireError("invalid anchor");
    storeDouble(out, x);
    storeDouble(out, y);
}

void readAnchor(Reader& reader, double& x, double& y) {
    x = reader.f64();
    y = reader.f64();
    if (!finiteInRange(x, 1e6) || !finiteInRange(y, 1e6)) throw WireError("invalid anchor");
}

void appendControl(Bytes& out, const InputControl& control) {
    if (!control.valid()) throw WireError("invalid control");
    if (control.type == InputControl::Type::key) {
        out.push_back(1);
        storeLE16(out, control.page);
        storeLE16(out, control.usage);
    } else {
        out.push_back(2);
        out.push_back(control.button);
    }
}

InputControl readControl(Reader& reader) {
    const auto tag = reader.byte();
    InputControl control;
    if (tag == 1) {
        control.type = InputControl::Type::key;
        control.page = reader.u16();
        control.usage = reader.u16();
    } else if (tag == 2) {
        control.type = InputControl::Type::button;
        control.button = reader.byte();
    } else {
        throw WireError("invalid control tag");
    }
    if (!control.valid()) throw WireError("invalid control");
    return control;
}

void appendSemantic(Bytes& out, const SemanticInput& semantic) {
    out.push_back(static_cast<std::uint8_t>(semantic.kind));
    switch (semantic.kind) {
        case SemanticKind::press:
        case SemanticKind::release:
        case SemanticKind::repeat:
            if (semantic.kind == SemanticKind::repeat &&
                semantic.control == InputControl::key(0xFF, 3))
                throw WireError("cannot repeat Apple Fn");
            appendControl(out, semantic.control);
            return;
        case SemanticKind::discreteScroll:
            if (!finiteInRange(semantic.x, 1e6) || !finiteInRange(semantic.y, 1e6))
                throw WireError("invalid scroll");
            storeDouble(out, semantic.x);
            storeDouble(out, semantic.y);
            return;
        case SemanticKind::mouseIntent:
            throw WireError("mouse intent is not negotiated by this client");
        case SemanticKind::trackpad:
            if (!semantic.trackpad.valid()) throw WireError("invalid trackpad event");
            out.push_back(static_cast<std::uint8_t>(semantic.trackpad.kind));
            out.push_back(semantic.trackpad.argument);
            storeDouble(out, semantic.trackpad.value);
            return;
    }
}

SemanticInput readSemantic(Reader& reader) {
    SemanticInput semantic;
    const auto tag = reader.byte();
    if ((tag < 1 || tag > 4) && tag != 6) throw WireError("unsupported semantic input");
    semantic.kind = static_cast<SemanticKind>(tag);
    if (tag == 6) {
        semantic.trackpad.kind = static_cast<TrackpadKind>(reader.byte());
        semantic.trackpad.argument = reader.byte();
        semantic.trackpad.value = reader.f64();
        if (!semantic.trackpad.valid()) throw WireError("invalid trackpad event");
    } else if (tag <= 3) {
        semantic.control = readControl(reader);
        if (tag == 3 && semantic.control == InputControl::key(0xFF, 3))
            throw WireError("cannot repeat Apple Fn");
    } else {
        semantic.x = reader.f64();
        semantic.y = reader.f64();
        if (!finiteInRange(semantic.x, 1e6) || !finiteInRange(semantic.y, 1e6))
            throw WireError("invalid scroll");
    }
    return semantic;
}
}  // namespace

Bytes encodeInputLease(const InputLeaseMessage& message) {
    Bytes out = withMagic(leaseMagic);
    out.push_back(static_cast<std::uint8_t>(message.kind));
    auto appendTarget = [&](const Uuid& request, const std::optional<Uuid>& lease) {
        append(out, std::span<const std::uint8_t>(request.data(), 16));
        if (lease) append(out, std::span<const std::uint8_t>(lease->data(), 16));
        if (message.topologyGeneration == 0 || message.topologyGeneration == UINT64_MAX)
            throw WireError("invalid topology generation");
        if (message.ttl == 0 || message.ttl > inputMaximumTTL) throw WireError("invalid ttl");
        storeLE64(out, message.topologyGeneration);
        storeLE64(out, message.ttl);
        appendText(out, message.displayId);
    };
    switch (message.kind) {
        case LeaseKind::request:
            appendTarget(message.requestId, std::nullopt);
            break;
        case LeaseKind::grant:
            appendTarget(message.requestId, message.leaseId);
            break;
        case LeaseKind::renew:
        case LeaseKind::renewed:
            if (message.ttl == 0 || message.ttl > inputMaximumTTL) throw WireError("invalid ttl");
            append(out, std::span<const std::uint8_t>(message.leaseId.data(), 16));
            storeLE64(out, message.ttl);
            break;
        case LeaseKind::release:
            append(out, std::span<const std::uint8_t>(message.leaseId.data(), 16));
            break;
        case LeaseKind::revoked:
            if (message.reason < 1 || message.reason > 13) throw WireError("invalid revocation");
            append(out, std::span<const std::uint8_t>(message.leaseId.data(), 16));
            out.push_back(message.reason);
            break;
        case LeaseKind::denied:
            if (message.reason < 1 || message.reason > 5) throw WireError("invalid denial");
            append(out, std::span<const std::uint8_t>(message.requestId.data(), 16));
            out.push_back(message.reason);
            break;
        case LeaseKind::targets: {
            if (message.generation == 0 || message.generation == UINT64_MAX)
                throw WireError("invalid topology generation");
            if (message.displays.empty() || message.displays.size() > 16)
                throw WireError("invalid display count");
            storeLE64(out, message.generation);
            out.push_back(static_cast<std::uint8_t>(message.displays.size()));
            std::set<std::string> ids;
            for (const auto& display : message.displays) {
                if (!validText(display.id) || !validText(display.name) ||
                    !standardDisplayBounds(display))
                    throw WireError("invalid display");
                if (!ids.insert(display.id).second) throw WireError("duplicate display");
                appendText(out, display.id);
                appendText(out, display.name);
                storeDouble(out, display.x);
                storeDouble(out, display.y);
                storeDouble(out, display.width);
                storeDouble(out, display.height);
            }
            break;
        }
        case LeaseKind::applied:
            append(out, std::span<const std::uint8_t>(message.leaseId.data(), 16));
            requireSequence(message.generation);
            storeLE64(out, message.generation);
            break;
        case LeaseKind::layoutPreview:
        case LeaseKind::layoutSync:
            requireSequence(message.generation);
            if ((message.kind == LeaseKind::layoutSync && message.payload.empty()) ||
                message.payload.size() > inputLayoutPayloadMaximum)
                throw WireError("invalid layout payload");
            storeLE64(out, message.generation);
            storeLE32(out, static_cast<std::uint32_t>(message.payload.size()));
            append(out, message.payload);
            break;
        case LeaseKind::displayWallpaper:
            if (!validText(message.displayId) || message.payload.size() > inputWallpaperMaximum)
                throw WireError("invalid wallpaper payload");
            appendText(out, message.displayId);
            storeLE32(out, static_cast<std::uint32_t>(message.payload.size()));
            append(out, message.payload);
            break;
        case LeaseKind::requestWallpapers:
            break;
        case LeaseKind::controllerPresence: {
            auto appendSsid = [&](const std::string& value) {
                if (value.empty() || value.size() > inputSsidMaximum || !validText(value))
                    throw WireError("invalid ssid");
                out.push_back(static_cast<std::uint8_t>(value.size()));
                append(out, value);
            };
            std::uint8_t flags = 0;
            if (message.isController) flags |= 0x01;
            if (message.ssid.has_value()) flags |= 0x02;
            if (message.preferredController.has_value()) flags |= 0x04;
            if (message.claimedAtMs.has_value()) flags |= 0x08;
            if (message.receiverPaused) flags |= 0x10;
            out.push_back(flags);
            if (message.ssid.has_value()) appendSsid(*message.ssid);
            if (message.preferredController.has_value())
                append(out, std::span<const std::uint8_t>(message.preferredController->data(), 32));
            if (message.claimedAtMs.has_value()) storeLE64(out, *message.claimedAtMs);
            break;
        }
        case LeaseKind::controllerSelection: {
            std::uint8_t flags = 0;
            if (message.remember) flags |= 0x01;
            if (message.ssid.has_value()) flags |= 0x02;
            out.push_back(flags);
            append(out, std::span<const std::uint8_t>(message.selectedController.data(), 32));
            if (message.ssid.has_value()) {
                const auto& value = *message.ssid;
                if (value.empty() || value.size() > inputSsidMaximum || !validText(value))
                    throw WireError("invalid ssid");
                out.push_back(static_cast<std::uint8_t>(value.size()));
                append(out, value);
            }
            break;
        }
        case LeaseKind::forgetControllerEnvironment: {
            if (!message.ssid.has_value()) throw WireError("missing ssid");
            const auto& value = *message.ssid;
            if (value.empty() || value.size() > inputSsidMaximum || !validText(value))
                throw WireError("invalid ssid");
            out.push_back(static_cast<std::uint8_t>(value.size()));
            append(out, value);
            break;
        }
    }
    if (out.size() > inputLeaseMaximumBody) throw WireError("lease too large");
    return out;
}

InputLeaseMessage decodeInputLease(std::span<const std::uint8_t> body) {
    if (body.size() < 9 || body.size() > inputLeaseMaximumBody) throw WireError("lease size");
    if (std::memcmp(body.data(), leaseMagic.data(), 8) != 0) throw WireError("lease magic");
    Reader reader(body.subspan(8));
    InputLeaseMessage message;
    message.kind = static_cast<LeaseKind>(reader.byte());
    auto readUuid = [&]() { return reader.uuid(); };
    auto readTarget = [&](bool grant) {
        message.requestId = readUuid();
        if (grant) message.leaseId = readUuid();
        message.topologyGeneration = reader.u64();
        message.ttl = reader.u64();
        if (message.topologyGeneration == 0 || message.topologyGeneration == UINT64_MAX ||
            message.ttl == 0 || message.ttl > inputMaximumTTL)
            throw WireError("invalid target");
        message.displayId = readText(reader);
    };
    switch (message.kind) {
        case LeaseKind::request:
            readTarget(false);
            break;
        case LeaseKind::grant:
            readTarget(true);
            break;
        case LeaseKind::renew:
        case LeaseKind::renewed:
            message.leaseId = readUuid();
            message.ttl = reader.u64();
            if (message.ttl == 0 || message.ttl > inputMaximumTTL) throw WireError("invalid ttl");
            break;
        case LeaseKind::release:
            message.leaseId = readUuid();
            break;
        case LeaseKind::revoked:
            message.leaseId = readUuid();
            message.reason = reader.byte();
            if (message.reason < 1 || message.reason > 13) throw WireError("invalid revocation");
            break;
        case LeaseKind::denied:
            message.requestId = readUuid();
            message.reason = reader.byte();
            if (message.reason < 1 || message.reason > 5) throw WireError("invalid denial");
            break;
        case LeaseKind::targets: {
            message.generation = reader.u64();
            const auto count = reader.byte();
            if (message.generation == 0 || message.generation == UINT64_MAX ||
                count == 0 || count > 16)
                throw WireError("invalid targets");
            std::set<std::string> ids;
            for (std::uint8_t i = 0; i < count; ++i) {
                DisplayDescriptor display;
                display.id = readText(reader);
                display.name = readText(reader);
                display.x = reader.f64();
                display.y = reader.f64();
                display.width = reader.f64();
                display.height = reader.f64();
                if (!validText(display.id) || !validText(display.name) ||
                    !standardDisplayBounds(display) || !ids.insert(display.id).second)
                    throw WireError("invalid display");
                message.displays.push_back(std::move(display));
            }
            break;
        }
        case LeaseKind::applied:
            message.leaseId = readUuid();
            message.generation = reader.u64();
            if (message.generation == 0 || message.generation == UINT64_MAX)
                throw WireError("invalid applied sequence");
            break;
        case LeaseKind::layoutPreview:
        case LeaseKind::layoutSync: {
            message.generation = reader.u64();
            if (message.generation == 0 || message.generation == UINT64_MAX)
                throw WireError("invalid layout generation");
            const auto count = reader.u32();
            if ((message.kind == LeaseKind::layoutSync && count == 0) || count > inputLayoutPayloadMaximum)
                throw WireError("invalid layout payload size");
            auto span = reader.take(count);
            message.payload.assign(span.begin(), span.end());
            break;
        }
        case LeaseKind::displayWallpaper: {
            message.displayId = readText(reader);
            const auto count = reader.u32();
            if (count > inputWallpaperMaximum) throw WireError("invalid wallpaper size");
            auto span = reader.take(count);
            message.payload.assign(span.begin(), span.end());
            break;
        }
        case LeaseKind::requestWallpapers:
            break;
        case LeaseKind::controllerPresence: {
            auto readSsid = [&]() -> std::string {
                const auto len = reader.byte();
                if (len == 0 || len > inputSsidMaximum) throw WireError("invalid ssid length");
                auto text = reader.text(len);
                if (!validText(text)) throw WireError("invalid ssid text");
                return text;
            };
            const auto flags = reader.byte();
            if ((flags & 0xE0u) != 0) throw WireError("invalid controllerPresence flags");
            message.isController = (flags & 0x01u) != 0;
            if ((flags & 0x02u) != 0) message.ssid = readSsid();
            if ((flags & 0x04u) != 0) message.preferredController = reader.device();
            if ((flags & 0x08u) != 0) message.claimedAtMs = reader.u64();
            message.receiverPaused = (flags & 0x10u) != 0;
            break;
        }
        case LeaseKind::controllerSelection: {
            const auto flags = reader.byte();
            if ((flags & 0xFCu) != 0) throw WireError("invalid controllerSelection flags");
            message.remember = (flags & 0x01u) != 0;
            message.selectedController = reader.device();
            if ((flags & 0x02u) != 0) {
                const auto len = reader.byte();
                if (len == 0 || len > inputSsidMaximum) throw WireError("invalid ssid length");
                auto text = reader.text(len);
                if (!validText(text)) throw WireError("invalid ssid text");
                message.ssid = std::move(text);
            }
            break;
        }
        case LeaseKind::forgetControllerEnvironment: {
            const auto len = reader.byte();
            if (len == 0 || len > inputSsidMaximum) throw WireError("invalid ssid length");
            auto text = reader.text(len);
            if (!validText(text)) throw WireError("invalid ssid text");
            message.ssid = std::move(text);
            break;
        }
        default:
            throw WireError("unknown lease tag");
    }
    reader.end();
    return message;
}

std::optional<InputPacket> decodeInputPacket(std::span<const std::uint8_t> body,
                                             bool motionChannel, const Binding& expectedBinding,
                                             const Uuid& expectedLease) {
    if (body.size() < 49 || body.size() > 48 + inputMaximumBody) return std::nullopt;
    if (std::memcmp(body.data(), inputMagic.data(), 8) != 0) return std::nullopt;
    Reader reader(body.subspan(8));
    const auto session = reader.uuid();
    const auto generation = reader.u64();
    if (generation != expectedBinding.generation || session != expectedBinding.session)
        return std::nullopt;
    const auto lease = reader.uuid();
    if (lease != expectedLease) return std::nullopt;
    if (reader.remaining() == 0) return std::nullopt;
    InputPacket packet;
    packet.binding = expectedBinding;
    packet.leaseId = lease;
    const auto kind = reader.byte();
    if (kind == 6) {
        if (!motionChannel) return std::nullopt;
        packet.isMotion = true;
        packet.motion = readSample(reader, false);
        reader.end();
        return packet;
    }
    if (motionChannel) return std::nullopt;
    packet.reliableKind = static_cast<ReliableKind>(kind);
    packet.controlSequence = reader.u64();
    if (packet.controlSequence == 0 || packet.controlSequence == UINT64_MAX)
        return std::nullopt;
    switch (packet.reliableKind) {
        case ReliableKind::enter: {
            packet.epoch = reader.u64();
            if (packet.epoch == 0 || packet.epoch == UINT64_MAX) return std::nullopt;
            readAnchor(reader, packet.anchorX, packet.anchorY);
            const auto count = reader.u16();
            if (count > 256) return std::nullopt;
            std::set<std::uint32_t> seen;
            for (std::uint16_t i = 0; i < count; ++i) {
                auto control = readControl(reader);
                if (!seen.insert(control.sortKey()).second) return std::nullopt;
                packet.held.push_back(control);
            }
            break;
        }
        case ReliableKind::transition:
            packet.finalSample = readSample(reader, true);
            packet.nextEpoch = reader.u64();
            if (packet.nextEpoch == 0 || packet.nextEpoch == UINT64_MAX) return std::nullopt;
            readAnchor(reader, packet.anchorX, packet.anchorY);
            packet.semantic = readSemantic(reader);
            break;
        case ReliableKind::snapshot:
            packet.finalSample = readSample(reader, true);
            break;
        case ReliableKind::leave:
            packet.finalSample = readSample(reader, true);
            readAnchor(reader, packet.anchorX, packet.anchorY);
            break;
        case ReliableKind::reset:
            break;
        default:
            return std::nullopt;
    }
    reader.end();
    return packet;
}

Bytes encodeInputPacket(const InputPacket& packet) {
    Bytes out = withMagic(inputMagic);
    append(out, std::span<const std::uint8_t>(packet.binding.session.data(), 16));
    storeLE64(out, packet.binding.generation);
    append(out, std::span<const std::uint8_t>(packet.leaseId.data(), 16));
    if (packet.isMotion) {
        out.push_back(6);
        appendSample(out, packet.motion, false);
    } else {
        out.push_back(static_cast<std::uint8_t>(packet.reliableKind));
        if (packet.controlSequence == 0 || packet.controlSequence == UINT64_MAX)
            throw WireError("invalid control sequence");
        storeLE64(out, packet.controlSequence);
        switch (packet.reliableKind) {
            case ReliableKind::enter:
                if (packet.epoch == 0 || packet.epoch == UINT64_MAX ||
                    packet.held.size() > 256)
                    throw WireError("invalid enter");
                storeLE64(out, packet.epoch);
                appendAnchor(out, packet.anchorX, packet.anchorY);
                storeLE16(out, static_cast<std::uint16_t>(packet.held.size()));
                for (const auto& control : packet.held) appendControl(out, control);
                break;
            case ReliableKind::transition:
                appendSample(out, packet.finalSample, true);
                if (packet.nextEpoch == 0 || packet.nextEpoch == UINT64_MAX)
                    throw WireError("invalid epoch");
                storeLE64(out, packet.nextEpoch);
                appendAnchor(out, packet.anchorX, packet.anchorY);
                appendSemantic(out, packet.semantic);
                break;
            case ReliableKind::snapshot:
                appendSample(out, packet.finalSample, true);
                break;
            case ReliableKind::leave:
                appendSample(out, packet.finalSample, true);
                appendAnchor(out, packet.anchorX, packet.anchorY);
                break;
            case ReliableKind::reset:
                break;
        }
    }
    if (out.size() > 48 + inputMaximumBody) throw WireError("input packet too large");
    Bytes framed;
    storeLE32(framed, static_cast<std::uint32_t>(out.size()));
    append(framed, out);
    return framed;
}

bool ClipboardRepresentation::valid() const {
    if (type.empty() || type.size() > 256) return false;
    for (unsigned char c : type) {
        if (c < 0x20 || c >= 0x7F) return false;
    }
    static const std::set<std::string> forbidden = {
        "public.file-url", "nsfilenamespboardtype", "nsfilespromisepboardtype",
        "com.apple.pasteboard.promised-file-url",
        "com.apple.pasteboard.promised-file-content-type", "cc.godd.deskfuse.origin"};
    if (forbidden.count(type)) return false;
    if (byteCount > 1024u * 1024u * 1024u) return false;
    if (sha256.size() != 32) return false;
    if (hasInline) {
        if (type != "public.utf8-plain-text" || inlineBytes.size() > 16 * 1024 ||
            inlineBytes.size() != byteCount)
            return false;
        if (sha256 != dfw::sha256(std::span<const std::uint8_t>(inlineBytes))) return false;
    }
    return true;
}

namespace {
bool validClipboardOffer(const ClipboardOffer& offer) {
    if (offer.representations.empty() || offer.representations.size() > 32) return false;
    if (offer.retentionMilliseconds == 0 || offer.retentionMilliseconds > 600000) return false;
    if (offer.contentHash.size() != 32) return false;
    std::set<std::string> types;
    std::set<Uuid> blobs;
    for (const auto& representation : offer.representations) {
        if (!representation.valid()) return false;
        if (!types.insert(representation.type).second) return false;
        if (!blobs.insert(representation.blobId).second) return false;
    }
    return offer.contentHash == computeClipboardContentHash(offer);
}
}  // namespace

bool ClipboardOffer::valid() const { return validClipboardOffer(*this); }

Bytes computeClipboardContentHash(const ClipboardOffer& offer) {
    Bytes canonical = withMagic("DeskFuse/v2/clipboard-content");
    canonical.push_back(0);
    auto sorted = offer.representations;
    std::sort(sorted.begin(), sorted.end(), [](const auto& a, const auto& b) {
        return a.type < b.type;
    });
    for (const auto& representation : sorted) {
        storeLE32(canonical, static_cast<std::uint32_t>(representation.type.size()));
        append(canonical, representation.type);
        storeLE32(canonical, representation.byteCount);
        append(canonical, representation.sha256);
    }
    return sha256(canonical);
}

std::string encodeClipboardOffer(const ClipboardOffer& offer) {
    if (!validClipboardOffer(offer)) throw WireError("invalid clipboard offer");
    Json::Object root;
    root["entryID"] = Json(uuidString(offer.entryId));
    Json::Array source;
    source.reserve(32);
    for (auto b : offer.source) source.emplace_back(static_cast<int>(b));
    root["source"] = Json(std::move(source));
    Json::Array representations;
    auto sorted = offer.representations;
    std::sort(sorted.begin(), sorted.end(), [](const auto& a, const auto& b) {
        return a.type < b.type;
    });
    for (const auto& representation : sorted) {
        Json::Object item;
        item["type"] = Json(representation.type);
        item["blobID"] = Json(uuidString(representation.blobId));
        item["byteCount"] = Json(static_cast<std::int64_t>(representation.byteCount));
        item["sha256"] = Json(base64Encode(representation.sha256));
        if (representation.hasInline)
            item["inlineBytes"] = Json(base64Encode(representation.inlineBytes));
        representations.emplace_back(std::move(item));
    }
    root["representations"] = Json(std::move(representations));
    root["retentionMilliseconds"] =
        Json(static_cast<std::int64_t>(offer.retentionMilliseconds));
    root["contentHash"] = Json(base64Encode(offer.contentHash));
    if (offer.concealed) root["concealed"] = Json(true);
    return Json(std::move(root)).dump();
}

std::optional<ClipboardOffer> decodeClipboardOffer(const std::string& json, std::string* error) {
    auto fail = [&](const std::string& message) -> std::optional<ClipboardOffer> {
        if (error) *error = message;
        return std::nullopt;
    };
    auto root = Json::parse(json, error);
    if (!root || !root->isObject()) return fail("offer json");
    auto entry = root->find("entryID");
    auto source = root->find("source");
    auto reps = root->find("representations");
    auto retention = root->find("retentionMilliseconds");
    auto contentHash = root->find("contentHash");
    if (!entry || !entry->isString() || !source || !source->isArray() || !reps ||
        !reps->isArray() || !retention || !retention->isNumber() || !contentHash ||
        !contentHash->isString())
        return fail("offer fields");
    ClipboardOffer offer;
    auto entryId = parseUuid(entry->asString());
    if (!entryId) return fail("entry id");
    offer.entryId = *entryId;
    if (source->asArray().size() != 32) return fail("source");
    for (std::size_t i = 0; i < 32; ++i) {
        const auto& value = source->asArray()[i];
        if (!value.isNumber() || value.asInt() < 0 || value.asInt() > 255) return fail("source byte");
        offer.source[i] = static_cast<std::uint8_t>(value.asInt());
    }
    if (retention->asInt() <= 0) return fail("retention");
    offer.retentionMilliseconds = static_cast<std::uint64_t>(retention->asInt());
    auto hash = base64Decode(contentHash->asString());
    if (!hash) return fail("content hash");
    offer.contentHash = *hash;
    if (auto concealed = root->find("concealed")) {
        if (!concealed->isBool()) return fail("concealed");
        offer.concealed = concealed->asBool();
    }
    if (reps->asArray().empty() || reps->asArray().size() > 32) return fail("representation count");
    for (const auto& item : reps->asArray()) {
        if (!item.isObject()) return fail("representation");
        auto type = item.find("type");
        auto blob = item.find("blobID");
        auto count = item.find("byteCount");
        auto sha = item.find("sha256");
        if (!type || !type->isString() || !blob || !blob->isString() || !count ||
            !count->isNumber() || !sha || !sha->isString())
            return fail("representation fields");
        ClipboardRepresentation representation;
        representation.type = type->asString();
        auto blobId = parseUuid(blob->asString());
        if (!blobId) return fail("blob id");
        representation.blobId = *blobId;
        if (count->asInt() < 0 || count->asInt() > 1024LL * 1024 * 1024) return fail("byte count");
        representation.byteCount = static_cast<std::uint32_t>(count->asInt());
        auto digest = base64Decode(sha->asString());
        if (!digest) return fail("sha256");
        representation.sha256 = *digest;
        if (auto inlineBytes = item.find("inlineBytes")) {
            if (!inlineBytes->isString()) return fail("inline bytes");
            auto decoded = base64Decode(inlineBytes->asString());
            if (!decoded) return fail("inline bytes base64");
            representation.inlineBytes = *decoded;
            representation.hasInline = true;
        }
        if (!representation.valid()) return fail("invalid representation");
        offer.representations.push_back(std::move(representation));
    }
    if (!validClipboardOffer(offer)) return fail("offer integrity");
    return offer;
}

Bytes encodeClipboardMessage(const ClipboardMessage& message) {
    Bytes out = withMagic(clipboardMagic);
    switch (message.kind) {
        case ClipboardKind::offer: {
            auto json = encodeClipboardOffer(message.offer);
            if (json.size() + 9 > clipboardMaximumBody) throw WireError("offer too large");
            out.push_back(1);
            append(out, json);
            return out;
        }
        case ClipboardKind::receipt:
            if (!validStatus(static_cast<std::uint8_t>(message.status))) throw WireError("status");
            out.push_back(2);
            append(out, std::span<const std::uint8_t>(message.offerId.data(), 16));
            out.push_back(static_cast<std::uint8_t>(message.status));
            return out;
        case ClipboardKind::pull:
            if (message.offset > clipboardMainBlobMaximum) throw WireError("pull offset");
            out.push_back(3);
            append(out, std::span<const std::uint8_t>(message.offerId.data(), 16));
            append(out, std::span<const std::uint8_t>(message.blobId.data(), 16));
            append(out, std::span<const std::uint8_t>(message.requestId.data(), 16));
            storeLE32(out, message.offset);
            return out;
        case ClipboardKind::chunk:
            if (message.chunk.size() > clipboardChunkMaximum ||
                message.offset > clipboardMainBlobMaximum ||
                message.offset + message.chunk.size() > clipboardMainBlobMaximum ||
                (!message.final && message.chunk.empty()))
                throw WireError("chunk");
            out.push_back(4);
            append(out, std::span<const std::uint8_t>(message.requestId.data(), 16));
            storeLE32(out, message.offset);
            out.push_back(message.final ? 1 : 0);
            append(out, message.chunk);
            return out;
        case ClipboardKind::unavailable:
            if (!validStatus(static_cast<std::uint8_t>(message.status)) ||
                message.status == ClipboardStatus::accepted)
                throw WireError("status");
            out.push_back(5);
            append(out, std::span<const std::uint8_t>(message.requestId.data(), 16));
            out.push_back(static_cast<std::uint8_t>(message.status));
            return out;
        case ClipboardKind::withdraw:
            out.push_back(6);
            append(out, std::span<const std::uint8_t>(message.offerId.data(), 16));
            return out;
    }
    throw WireError("clipboard kind");
}

ClipboardMessage decodeClipboardMessage(std::span<const std::uint8_t> body) {
    if (body.size() < 9 || body.size() > clipboardMaximumBody) throw WireError("clipboard size");
    if (std::memcmp(body.data(), clipboardMagic.data(), 8) != 0) throw WireError("clipboard magic");
    Reader reader(body.subspan(8));
    ClipboardMessage message;
    const auto tag = reader.byte();
    if (tag < 1 || tag > 6) throw WireError("clipboard tag");
    message.kind = static_cast<ClipboardKind>(tag);
    switch (message.kind) {
        case ClipboardKind::offer: {
            std::string error;
            auto offer = decodeClipboardOffer(reader.text(reader.remaining()), &error);
            if (!offer) throw WireError(error);
            message.offer = std::move(*offer);
            break;
        }
        case ClipboardKind::withdraw:
            if (reader.remaining() != 16) throw WireError("withdraw size");
            message.offerId = reader.uuid();
            break;
        case ClipboardKind::receipt: {
            if (reader.remaining() != 17) throw WireError("receipt size");
            message.offerId = reader.uuid();
            const auto status = reader.byte();
            if (!validStatus(status)) throw WireError("status");
            message.status = static_cast<ClipboardStatus>(status);
            break;
        }
        case ClipboardKind::pull:
            if (reader.remaining() != 16 + 16 + 16 + 4) throw WireError("pull size");
            message.offerId = reader.uuid();
            message.blobId = reader.uuid();
            message.requestId = reader.uuid();
            message.offset = reader.u32();
            if (message.offset > clipboardMainBlobMaximum) throw WireError("pull offset");
            break;
        case ClipboardKind::chunk: {
            if (reader.remaining() < 16 + 4 + 1) throw WireError("chunk size");
            message.requestId = reader.uuid();
            message.offset = reader.u32();
            const auto final = reader.byte();
            if (final > 1) throw WireError("chunk final");
            message.final = final == 1;
            auto bytes = reader.take(reader.remaining());
            message.chunk.assign(bytes.begin(), bytes.end());
            if (message.chunk.size() > clipboardChunkMaximum ||
                message.offset > clipboardMainBlobMaximum ||
                message.offset + message.chunk.size() > clipboardMainBlobMaximum ||
                (!message.final && message.chunk.empty()))
                throw WireError("chunk bounds");
            break;
        }
        case ClipboardKind::unavailable: {
            if (reader.remaining() != 17) throw WireError("unavailable size");
            message.requestId = reader.uuid();
            const auto status = reader.byte();
            if (!validStatus(status) || status == 1) throw WireError("status");
            message.status = static_cast<ClipboardStatus>(status);
            break;
        }
    }
    reader.end();
    return message;
}

}  // namespace dfw
