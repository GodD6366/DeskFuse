#include <cstdio>
#include <cstring>
#include <string>

#include "common/crypto.hpp"
#include "common/json.hpp"
#include "protocol/mux.hpp"
#include "protocol/wire.hpp"

using namespace dfw;

static int failures = 0;
#define CHECK(condition)                                                        \
    do {                                                                        \
        if (!(condition)) {                                                     \
            std::printf("FAIL %s:%d: %s\n", __FILE__, __LINE__, #condition);    \
            ++failures;                                                         \
        }                                                                       \
    } while (0)

static void testSha() {
    auto digest = sha256(std::span<const std::uint8_t>(
        reinterpret_cast<const std::uint8_t*>("abc"), 3));
    CHECK(hex(digest) ==
          "BA7816BF8F01CFEA414140DE5DAE2223B00361A396177A9CB410FF61F20015AD");
}

static void testBase64() {
    const std::string text = "DeskFuse";
    auto encoded = base64Encode(std::span<const std::uint8_t>(
        reinterpret_cast<const std::uint8_t*>(text.data()), text.size()));
    CHECK(encoded == "RGVza0Z1c2U=");
    auto decoded = base64Decode(encoded);
    CHECK(decoded && std::string(decoded->begin(), decoded->end()) == text);
}

static void testControl() {
    ControlHello hello;
    hello.device.fill(7);
    hello.initiator = true;
    hello.binding.session = randomUuid();
    hello.binding.generation = 1;
    hello.capabilities = capHeartbeat | capClipboard | capInput;
    hello.required = capHeartbeat;
    hello.receiveMaximum = 2 * 1024 * 1024;
    const auto encoded = encodeControlHello(hello);
    CHECK(encoded.size() == 82);
    const auto decoded = decodeControl(encoded);
    CHECK(decoded.tag == 1);
    CHECK(decoded.hello.has_value());
    CHECK(decoded.hello->device == hello.device);
    CHECK(decoded.hello->binding == hello.binding);
    CHECK(decoded.hello->capabilities == hello.capabilities);

    const auto ready = encodeControlReady(hello.binding, true);
    CHECK(ready.size() == 26);
    const auto readyDecoded = decodeControl(ready);
    CHECK(readyDecoded.tag == 2 && readyDecoded.readyTrusted == true);
    CHECK(readyDecoded.binding == hello.binding);

    Bytes payload = {0xAB, 0xCD};
    const auto wrapped = encodeControlClipboard(hello.binding, payload);
    const auto unwrapped = decodeControl(wrapped);
    CHECK(unwrapped.tag == 6 && unwrapped.payload == payload);

    std::size_t length = 0;
    Bytes framed;
    storeLE32(framed, static_cast<std::uint32_t>(encoded.size()));
    append(framed, encoded);
    (void)length;
    CHECK(loadLE32(framed.data()) == encoded.size());
}

static void testPairing() {
    PairingMessage hello;
    hello.kind = PairingKind::hello;
    hello.device.fill(3);
    hello.initiator = true;
    hello.nonce = randomBytes(32);
    const auto encoded = encodePairing(hello);
    CHECK(encoded.size() == 76);
    const auto decoded = decodePairing(encoded);
    CHECK(decoded.kind == PairingKind::hello);
    CHECK(decoded.device == hello.device);
    CHECK(decoded.nonce == hello.nonce);

    PairingMessage confirm;
    confirm.kind = PairingKind::confirm;
    confirm.context = randomBytes(32);
    const auto encodedConfirm = encodePairing(confirm);
    CHECK(encodedConfirm.size() == 41);
    const auto decodedConfirm = decodePairing(encodedConfirm);
    CHECK(decodedConfirm.context == confirm.context);

    PairingMessage endpoint;
    endpoint.kind = PairingKind::pinnedEndpoint;
    endpoint.context = confirm.context;
    endpoint.port = 4321;
    const auto encodedEndpoint = encodePairing(endpoint);
    CHECK(encodedEndpoint.size() == 43);
    const auto decodedEndpoint = decodePairing(encodedEndpoint);
    CHECK(decodedEndpoint.port == 4321);

    const auto context = pairingContextId(hello.device, confirm.context.size() == 32
                                                               ? DeviceId{9, 9}
                                                               : DeviceId{},
                                          hello.nonce, randomBytes(32));
    CHECK(context.size() == 32);
}

static void testLease() {
    InputLeaseMessage targets;
    targets.kind = LeaseKind::targets;
    targets.generation = 4;
    targets.displays.push_back({"DISPLAY1", "DISPLAY1", -1920, 0, 1920, 1080});
    targets.displays.push_back({"DISPLAY2", "DISPLAY2", 0, 0, 2560, 1440});
    const auto encoded = encodeInputLease(targets);
    const auto decoded = decodeInputLease(encoded);
    CHECK(decoded.kind == LeaseKind::targets);
    CHECK(decoded.generation == 4);
    CHECK(decoded.displays.size() == 2);
    CHECK(decoded.displays[0].id == "DISPLAY1");

    InputLeaseMessage request;
    request.kind = LeaseKind::request;
    request.requestId = randomUuid();
    request.displayId = "DISPLAY1";
    request.topologyGeneration = 4;
    request.ttl = 1200;
    const auto requestBytes = encodeInputLease(request);
    const auto requestDecoded = decodeInputLease(requestBytes);
    CHECK(requestDecoded.kind == LeaseKind::request);
    CHECK(requestDecoded.requestId == request.requestId);
    CHECK(requestDecoded.ttl == 1200);

    InputLeaseMessage grant = request;
    grant.kind = LeaseKind::grant;
    grant.leaseId = randomUuid();
    const auto grantDecoded = decodeInputLease(encodeInputLease(grant));
    CHECK(grantDecoded.leaseId == grant.leaseId);
}

static void testClipboard() {
    const std::string text = "hello";
    ClipboardOffer offer;
    offer.entryId = randomUuid();
    offer.source.fill(5);
    offer.retentionMilliseconds = 600000;
    ClipboardRepresentation representation;
    representation.type = "public.utf8-plain-text";
    representation.blobId = randomUuid();
    representation.byteCount = static_cast<std::uint32_t>(text.size());
    representation.sha256 = sha256(std::span<const std::uint8_t>(
        reinterpret_cast<const std::uint8_t*>(text.data()), text.size()));
    representation.inlineBytes = Bytes(text.begin(), text.end());
    representation.hasInline = true;
    offer.representations.push_back(representation);
    offer.contentHash = computeClipboardContentHash(offer);
    CHECK(offer.valid());
    const auto json = encodeClipboardOffer(offer);
    std::string error;
    auto decoded = decodeClipboardOffer(json, &error);
    CHECK(decoded.has_value());
    if (!decoded) std::printf("offer error: %s\njson=%s\n", error.c_str(), json.c_str());
    if (decoded) {
        CHECK(decoded->entryId == offer.entryId);
        CHECK(decoded->source == offer.source);
        CHECK(decoded->contentHash == offer.contentHash);
        CHECK(decoded->representations.size() == 1);
        CHECK(decoded->representations[0].inlineBytes == representation.inlineBytes);
    }

    ClipboardMessage message;
    message.kind = ClipboardKind::offer;
    message.offer = offer;
    const auto bytes = encodeClipboardMessage(message);
    const auto messageDecoded = decodeClipboardMessage(bytes);
    CHECK(messageDecoded.kind == ClipboardKind::offer);
    CHECK(messageDecoded.offer.entryId == offer.entryId);
}

static void testMux() {
    Mux mux(true);
    const auto id = mux.open(Channel::control);
    CHECK(id == 1);
    auto open = mux.nextFrame(0);
    CHECK(open.has_value());
    CHECK(open->operation == Operation::open);
    CHECK(open->payload.size() == 5);
    CHECK(open->payload[0] == 0);
    CHECK(loadLE32(open->payload.data() + 1) == Mux::defaultWindow);

    Frame accept;
    accept.channel = Channel::control;
    accept.operation = Operation::open;
    accept.streamId = id;
    accept.payload.push_back(1);
    storeLE32(accept.payload, Mux::defaultWindow);
    mux.receive(accept, 0);

    mux.enqueue(id, std::span<const std::uint8_t>(
                        reinterpret_cast<const std::uint8_t*>("hello"), 5));
    auto data = mux.nextFrame(0);
    CHECK(data.has_value() && data->operation == Operation::data);
    CHECK(std::string(data->payload.begin(), data->payload.end()) == "hello");
    CHECK(std::string(data->payload.begin(), data->payload.end()) == "hello");
    Frame incoming;
    incoming.channel = Channel::control;
    incoming.operation = Operation::data;
    incoming.streamId = id;
    incoming.payload.assign({'h', 'e', 'l', 'l', 'o'});
    mux.receive(incoming, 0);
    auto bytes = mux.consume(id, 32);
    CHECK(std::string(bytes.begin(), bytes.end()) == "hello");
    auto update = mux.nextFrame(0);
    CHECK(update.has_value() && update->operation == Operation::windowUpdate);
}

int main() {
    testSha();
    testBase64();
    testControl();
    testPairing();
    testLease();
    testClipboard();
    testMux();
    if (failures == 0) {
        std::printf("dfw tests: all passed\n");
        return 0;
    }
    std::printf("dfw tests: %d failures\n", failures);
    return 1;
}
