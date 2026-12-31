#include <algorithm>
#include <atomic>
#include <chrono>
#include <cctype>
#include <cmath>
#include <cstdio>
#include <cstring>
#include <filesystem>
#include <fstream>
#include <memory>
#include <stdexcept>
#include <future>
#include <string>
#include <thread>
#include <tuple>
#include <utility>

#include <sqlite3.h>

#include "app/bulk_rate.hpp"
#include "app/clipboard_format.hpp"
#include "app/clipboard_history.hpp"
#include "app/engine.hpp"
#include "app/remote_host.hpp"
#include "app/remote_view.hpp"
#include "app/trackpad_actions.hpp"
#include "app/file_transfer.hpp"
#include "app/screen_layout.hpp"
#include "platform/platform.hpp"
#include "common/crypto.hpp"
#include "common/json.hpp"
#include "common/tls.hpp"
#include "protocol/clipboard_collections.hpp"
#include "protocol/lan_discovery.hpp"
#include "protocol/mux.hpp"
#include "protocol/network_membership.hpp"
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

    const auto transfer = decodeControl(encodeControlTransfer(hello.binding, payload));
    CHECK(transfer.tag == 9 && transfer.binding == hello.binding && transfer.payload == payload);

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
    CHECK(json.find("\"concealed\"") == std::string::npos);
    std::string error;
    auto decoded = decodeClipboardOffer(json, &error);
    CHECK(decoded.has_value());
    if (!decoded) std::printf("offer error: %s\njson=%s\n", error.c_str(), json.c_str());
    if (decoded) {
        CHECK(decoded->entryId == offer.entryId);
        CHECK(decoded->source == offer.source);
        CHECK(decoded->contentHash == offer.contentHash);
        CHECK(!decoded->concealed);
        CHECK(decoded->representations.size() == 1);
        CHECK(decoded->representations[0].inlineBytes == representation.inlineBytes);
    }

    ClipboardOffer concealedOffer = offer;
    concealedOffer.concealed = true;
    concealedOffer.retentionMilliseconds = 60000;
    const auto concealedJson = encodeClipboardOffer(concealedOffer);
    CHECK(concealedJson.find("\"concealed\":true") != std::string::npos);
    auto decodedConcealed = decodeClipboardOffer(concealedJson, &error);
    CHECK(decodedConcealed.has_value());
    if (decodedConcealed) {
        CHECK(decodedConcealed->concealed);
        CHECK(decodedConcealed->contentHash == offer.contentHash);
    }
    auto malformedJson = concealedJson;
    const auto pos = malformedJson.find("\"concealed\":true");
    CHECK(pos != std::string::npos);
    if (pos != std::string::npos) {
        malformedJson.replace(pos, std::string("\"concealed\":true").size(), "\"concealed\":\"yes\"");
        CHECK(!decodeClipboardOffer(malformedJson, &error).has_value());
    }

    ClipboardMessage message;
    message.kind = ClipboardKind::offer;
    message.offer = concealedOffer;
    const auto bytes = encodeClipboardMessage(message);
    const auto messageDecoded = decodeClipboardMessage(bytes);
    CHECK(messageDecoded.kind == ClipboardKind::offer);
    CHECK(messageDecoded.offer.entryId == offer.entryId);
    CHECK(messageDecoded.offer.concealed);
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

static void testDataStreamsDoNotCloseControl() {
    Mux mux(true);
    const auto control = mux.open(Channel::control);
    CHECK(mux.nextFrame(0)->streamId == control);
    const auto accept = [&](Channel channel, std::uint32_t id) {
        Frame reply{channel, Operation::open, id, {1}};
        storeLE32(reply.payload, Mux::defaultWindow);
        auto events = mux.receive(reply, 1);
        CHECK(events.size() == 1 && events[0].kind == MuxEvent::Kind::accepted);
    };
    accept(Channel::control, control);
    const Bytes remoteHeader{0x44, 0x46, 0x32, 0x56, 0x49, 0x45, 0x57, 0x31};
    const auto view = mux.open(Channel::data, remoteHeader);
    const auto file = mux.open(Channel::data, Bytes{0x46});
    const auto viewOpen = mux.nextFrame(1);
    CHECK(viewOpen && viewOpen->channel == Channel::data && viewOpen->streamId == view);
    CHECK(viewOpen && Bytes(viewOpen->payload.begin() + 5, viewOpen->payload.end()) == remoteHeader);
    CHECK(mux.nextFrame(1)->streamId == file);
    accept(Channel::data, view);
    accept(Channel::data, file);
    mux.enqueue(view, Bytes{1, 2});
    mux.enqueue(file, Bytes{3});
    mux.enqueue(view, Bytes{4});
    CHECK(mux.nextFrame(1)->streamId == view);
    CHECK(mux.nextFrame(1)->streamId == file);
    CHECK(mux.nextFrame(1)->streamId == view);

    mux.cancelData(view);
    const auto cancel = mux.nextFrame(2);
    CHECK(cancel && cancel->streamId == view && cancel->operation == Operation::reset);
    const Frame lateViewData{Channel::data, Operation::data, view, {7, 8}};
    CHECK(mux.receive(lateViewData, 2).empty());
    Bytes acknowledgement{1};
    storeLE32(acknowledgement, 0);
    mux.receive({Channel::data, Operation::reset, view, acknowledgement}, 2);
    CHECK(!mux.contains(view) && mux.contains(file) && mux.contains(control));

    Bytes rejection{2};
    storeLE32(rejection, static_cast<std::uint32_t>(ResetReason::cancelled));
    const auto retryView = mux.open(Channel::data, remoteHeader);
    CHECK(mux.nextFrame(2)->streamId == retryView);
    const auto events = mux.receive({Channel::data, Operation::open, retryView, rejection}, 2);
    CHECK(events.size() == 1 && events[0].kind == MuxEvent::Kind::rejected);
    mux.enqueue(control, Bytes{9});
    CHECK(mux.nextFrame(2)->streamId == control);
    CHECK(!mux.closed());
}

static Bytes testFileRecord(std::uint8_t tag, const Uuid& request, std::uint64_t index,
                            std::span<const std::uint8_t> bytes) {
    Bytes body;
    append(body, std::string_view{"DF2FILE1"});
    body.push_back(tag);
    append(body, request);
    storeLE64(body, index);
    append(body, bytes);
    Bytes framed;
    storeLE32(framed, static_cast<std::uint32_t>(body.size()));
    append(framed, body);
    return framed;
}

static void testFileTransfer() {
    const auto directory = std::filesystem::temp_directory_path() / ("dfw-tests-" + uuidString(randomUuid()));
    std::filesystem::create_directory(directory);
    struct RemoveDirectory {
        std::filesystem::path path;
        ~RemoveDirectory() { std::error_code ignored; std::filesystem::remove_all(path, ignored); }
    } cleanup{directory};
    const auto source = directory / "source.bin";
    const auto destination = directory / "saved.bin";
    const auto corrupted = directory / "corrupted.bin";
    const Bytes contents(16385, 0x3f);
    {
        std::ofstream output(source, std::ios::binary);
        output.write(reinterpret_cast<const char*>(contents.data()), static_cast<std::streamsize>(contents.size()));
    }
    Bytes control, header, output;
    bool finished = false;
    FileTransfer transfer({
        .sendControl = [&](const Bytes& bytes) { control = bytes; return true; },
        .openData = [&](const Bytes& bytes) -> std::optional<std::uint32_t> { header = bytes; return 7; },
        .sendData = [&](std::uint32_t stream, const Bytes& bytes) { CHECK(stream == 7); output = bytes; return true; },
        .finishData = [&](std::uint32_t stream) { CHECK(stream == 7); finished = true; },
        .resetData = [&](std::uint32_t stream) { CHECK(stream == 7); },
        .canWrite = [](std::uint32_t, std::size_t) { return true; },
        .sendBulkSignal = [](const Bytes&) { return true; },
    });
    const Binding binding{randomUuid(), 1};
    transfer.connect(binding);
    CHECK(transfer.send(source));
    transfer.tick(nowMs());
    CHECK(transfer.snapshot().phase == FileTransferPhase::waitingForPeer);
    const auto offer = control;
    CHECK(offer.size() > 9);
    if (offer.size() <= 9) return;
    const auto manifest = Json::parse(std::string(offer.begin() + 9, offer.end()));
    CHECK(manifest.has_value());
    if (!manifest) return;
    const auto transferID = parseUuid(manifest->find("transferID")->asString()).value();
    const auto manifestHash = base64Decode(manifest->find("sha256")->asString()).value();
    const auto remoteRequest = randomUuid();
    Bytes priming;
    append(priming, std::string_view{"DF2FILE1"});
    priming.push_back(1);
    append(priming, transferID);
    append(priming, manifestHash);
    append(priming, remoteRequest);
    storeLE32(priming, 0);
    storeLE64(priming, 0);
    transfer.onBulk(priming);
    CHECK(header.size() == 102 && header[9] == 1);
    transfer.tick(nowMs());
    CHECK(output == testFileRecord(2, remoteRequest, 0, std::span(contents).first(16384)));

    transfer.connect(binding);
    transfer.onControl(offer);
    CHECK(transfer.snapshot().offerId == transferID);
    CHECK(!transfer.accept(source) && transfer.snapshot().phase == FileTransferPhase::offered);
    CHECK(transfer.accept(destination));
    CHECK(header.size() == 102 && header[9] == 2);
    if (header.size() != 102) return;
    Reader receivingHeader(std::span<const std::uint8_t>(header).subspan(82));
    const auto receivingRequest = receivingHeader.uuid();
    auto first = testFileRecord(2, receivingRequest, 0, std::span(contents).first(16384));
    transfer.onData(7, Bytes(first.begin(), first.begin() + 5));
    transfer.onData(7, Bytes(first.begin() + 5, first.end()));
    transfer.onData(7, testFileRecord(2, receivingRequest, 1, std::span(contents).last(1)));
    CHECK(finished && transfer.snapshot().phase == FileTransferPhase::completed);
    CHECK(control.size() == 58 && control.back() == 4);
    {
        std::ifstream saved(destination, std::ios::binary);
        const Bytes readBack(std::istreambuf_iterator<char>(saved), {});
        CHECK(readBack == contents);
    }

    transfer.onControl(offer);
    CHECK(transfer.accept(corrupted));
    Reader corruptedHeader(std::span<const std::uint8_t>(header).subspan(82));
    const auto corruptedRequest = corruptedHeader.uuid();
    transfer.onData(7, testFileRecord(2, corruptedRequest, 0, std::span(contents).first(16384)));
    transfer.onData(7, testFileRecord(2, corruptedRequest, 1, Bytes{0xff}));
    CHECK(transfer.snapshot().phase == FileTransferPhase::failed && !std::filesystem::exists(corrupted));
    for (const auto& child : std::filesystem::directory_iterator(directory)) CHECK(child.path().extension() != ".part");
    transfer.onControl(offer);
    CHECK(transfer.decline() && control.size() == 58 && control.back() == 2);
}

static void testClipboardHistory() {
    auto dir = std::filesystem::temp_directory_path() / "dfw-history-test";
    std::error_code ec;
    std::filesystem::remove_all(dir, ec);
    struct Cleanup {
        std::filesystem::path p;
        ~Cleanup() {
            std::error_code e;
            std::filesystem::remove_all(p, e);
        }
    } cleanup{dir};

    auto toBytes = [](std::string_view s) {
        return Bytes(reinterpret_cast<const std::uint8_t*>(s.data()),
                     reinterpret_cast<const std::uint8_t*>(s.data()) + s.size());
    };

    ClipboardHistoryStore store(dir.string());
    store.load();
    CHECK(store.items().empty());
    CHECK(std::filesystem::exists(dir / "history" / "history.sqlite"));
    CHECK(!std::filesystem::exists(dir / "history" / "index.json"));

    // Text item
    auto id1 = store.record({{"public.utf8-plain-text", toBytes("Hello DeskFuse 中文测试")}}, "本机", false, 1000);
    CHECK(id1.has_value());
    CHECK(store.items().size() == 1);
    CHECK(store.items()[0].kind == "text");
    CHECK(store.loadText(*id1) == "Hello DeskFuse 中文测试");

    // Link item
    auto id2 = store.record({{"public.utf8-plain-text", toBytes("https://deskfuse.godd.cc/docs")}}, "MacBook Pro", true, 2000);
    CHECK(id2.has_value());
    CHECK(store.items().size() == 2);
    CHECK(store.items()[0].kind == "link");
    CHECK(store.items()[0].isRemote);

    // Minimal PNG header (320x240)
    Bytes fakePng = {
        0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A,
        0x00, 0x00, 0x00, 0x0D, 'I', 'H', 'D', 'R',
        0x00, 0x00, 0x01, 0x40,  // 320
        0x00, 0x00, 0x00, 0xF0,  // 240
        0x08, 0x06, 0x00, 0x00, 0x00
    };
    auto id3 = store.record({{"public.png", fakePng}}, "本机", false, 3000);
    CHECK(id3.has_value());
    CHECK(store.items()[0].kind == "image");
    CHECK(store.items()[0].imageWidth == 320 && store.items()[0].imageHeight == 240);

    // Dedup bumps existing item to top
    auto id1Again = store.record({{"public.utf8-plain-text", toBytes("Hello DeskFuse 中文测试")}}, "本机", false, 4000);
    CHECK(id1Again == id1);
    CHECK(store.items().size() == 3);
    CHECK(store.items()[0].id == *id1);

    // Favorites & custom lists survive reload and clearNonProtected
    CHECK(store.toggleFavorite(*id1));
    auto listId = store.createList("常用", 5000);
    CHECK(!listId.empty());
    CHECK(store.toggleItemInList(*id2, listId));

    ClipboardHistoryStore reloaded(dir.string());
    reloaded.load();
    CHECK(reloaded.items().size() == 3);
    CHECK(reloaded.lists().size() == 1);
    CHECK(reloaded.items()[0].favorite);
    auto formats = reloaded.loadFormats(*id3);
    CHECK(formats.has_value() && formats->at("public.png") == fakePng);

    // Clear removes unprotected id3, keeps favorite id1 and listed id2
    CHECK(reloaded.clearNonProtected() == 1);
    CHECK(reloaded.items().size() == 2);
    CHECK(reloaded.deleteList(listId));
    CHECK(reloaded.lists().empty());
    CHECK(reloaded.deleteItem(*id1));
    CHECK(reloaded.items().size() == 1);
}

static void testClipboardRecentCleanup() {
    const auto dir = std::filesystem::temp_directory_path() / ("dfw-recent-cleanup-" + std::to_string(std::chrono::steady_clock::now().time_since_epoch().count()));
    std::error_code cleanupError;
    std::filesystem::remove_all(dir, cleanupError);
    struct Cleanup {
        std::filesystem::path path;
        ~Cleanup() {
            std::error_code e;
            std::filesystem::remove_all(path, e);
        }
    } cleanup{dir};

    auto toBytes = [](std::string_view s) {
        return Bytes(reinterpret_cast<const std::uint8_t*>(s.data()),
                     reinterpret_cast<const std::uint8_t*>(s.data()) + s.size());
    };
    ClipboardHistoryStore store(dir.string());
    store.load();
    const auto old = store.record({{"public.utf8-plain-text", toBytes("old")}}, "本机", false, 1000);
    const auto plain = store.record({{"public.utf8-plain-text", toBytes("recent plain")}}, "本机", false, 10000);
    const auto favorite = store.record({{"public.utf8-plain-text", toBytes("recent favorite")}}, "本机", false, 11000);
    const auto listed = store.record({{"public.utf8-plain-text", toBytes("recent listed")}}, "本机", false, 12000);
    const auto synced = store.record({{"public.utf8-plain-text", toBytes("recent synced")}}, "本机", false, 13000);
    const auto current = store.record({{"public.utf8-plain-text", toBytes("current clipboard")}}, "本机", false, 13500);
    const auto named = store.record({{"public.utf8-plain-text", toBytes("recent named")}}, "本机", false, 13700);
    CHECK(old && plain && favorite && listed && synced && current && named);
    if (!old || !plain || !favorite || !listed || !synced || !current || !named) return;
    CHECK(store.toggleFavorite(*favorite, 11100));
    const auto listId = store.createList("保留", 12100);
    CHECK(!listId.empty());
    CHECK(store.toggleItemInList(*listed, listId, 12200));
    CHECK(store.toggleFavorite(*synced, 13100));
    CHECK(store.toggleFavorite(*synced, 13200));
    const auto namedItem = std::find_if(store.items().begin(), store.items().end(),
                                       [&](const ClipboardHistoryItem& item) { return item.id == *named; });
    CHECK(namedItem != store.items().end());
    if (namedItem == store.items().end()) return;
    SyncedClipboardEntry remoteTitle;
    remoteTitle.contentHash = namedItem->contentHashHex;
    remoteTitle.title = "保留标题";
    remoteTitle.titleUpdatedAtMs = 13800;
    remoteTitle.titleUpdatedBy = std::string(64, 'b');
    CHECK(store.mergeCollectionSync({}, {remoteTitle}, "peer", 13900).changed);

    CHECK(store.countRecent(9000, *current) == 1);
    CHECK(store.countRecent(0, *current) == 2);
    CHECK(!store.deleteItem(*current, 14000, *current));
    CHECK(store.clearRecent(9000, 14000, *current) == 1);
    const auto remaining = store.items();
    CHECK(remaining.size() == 6);
    const auto has = [&](const std::string& id) {
        return std::any_of(remaining.begin(), remaining.end(),
                           [&](const ClipboardHistoryItem& item) { return item.id == id; });
    };
    CHECK(has(*old) && has(*favorite) && has(*listed) && has(*synced) && has(*current) && has(*named));
    CHECK(!has(*plain));
    CHECK(store.deleteItems({*named}, false, 14000) == 0);
    CHECK(store.clearNonProtected(*current) == 1);
    CHECK(store.loadText(*current) == "current clipboard");
    CHECK(store.loadText(*synced) == "recent synced");
}

static void testClipboardHistorySaveFailure() {
    namespace fs = std::filesystem;
    const auto dir = fs::temp_directory_path() / ("dfw-history-rollback-" + uuidString(randomUuid()));
    struct Cleanup {
        fs::path dir;
        ~Cleanup() {
            std::error_code error;
            fs::remove_all(dir, error);
        }
    } cleanup{dir};

    ClipboardHistoryStore store(dir.string());
    store.load();
    const auto formats = [](std::string_view value) {
        return std::map<std::string, Bytes>{{"public.utf8-plain-text", Bytes(value.begin(), value.end())}};
    };
    const auto item = store.record(formats("committed text"), "local", false, 1000);
    CHECK(item);
    if (!item) return;
    CHECK(store.toggleFavorite(*item, 1500));
    const auto revision = store.revision();
    const auto collectionRevision = store.collectionRevision();
    const auto digest = store.collectionSyncDigest();
    const auto contentHash = store.items().front().contentHashHex;
    const auto originalBlob = dir / "history" / "blobs" / store.items().front().textBlobFile;

    sqlite3* database = nullptr;
    const auto path = (dir / "history" / "history.sqlite").string();
    const auto openResult = sqlite3_open_v2(path.c_str(), &database, SQLITE_OPEN_READWRITE, nullptr);
    const std::unique_ptr<sqlite3, decltype(&sqlite3_close)> handle(database, sqlite3_close);
    CHECK(openResult == SQLITE_OK);
    if (openResult != SQLITE_OK) return;
    const auto exec = [&](const char* sql) { return sqlite3_exec(database, sql, nullptr, nullptr, nullptr); };
    CHECK(exec("CREATE TRIGGER fail_history_delete BEFORE DELETE ON items "
               "BEGIN SELECT RAISE(ABORT, 'injected history delete failure'); END;") == SQLITE_OK);
    bool rejectedDelete = false;
    try {
        store.deleteItem(*item, 2000);
    } catch (const std::runtime_error&) {
        rejectedDelete = true;
    }
    CHECK(rejectedDelete);
    CHECK(store.loadText(*item) == "committed text");
    CHECK(store.revision() == revision && store.collectionRevision() == collectionRevision);
    CHECK(store.collectionSyncDigest() == digest);
    CHECK(fs::exists(originalBlob));

    CHECK(exec("DROP TRIGGER fail_history_delete;"
               "CREATE TRIGGER fail_history_insert BEFORE INSERT ON items "
               "BEGIN SELECT RAISE(ABORT, 'injected history insert failure'); END;") == SQLITE_OK);
    CHECK(!store.record(formats("uncommitted text"), "local", false, 3000));
    const auto newFormats = formats("replacement text");
    const auto& newBytes = newFormats.begin()->second;
    auto newHash = hex(sha256(newBytes));
    std::transform(newHash.begin(), newHash.end(), newHash.begin(),
                   [](unsigned char character) { return static_cast<char>(std::tolower(character)); });
    CHECK(!store.commitCollectionBlob(contentHash, "public.utf8-plain-text", newHash, newBytes));
    CHECK(store.loadText(*item) == "committed text");
    CHECK(store.items().size() == 1);
    CHECK(std::distance(fs::directory_iterator(originalBlob.parent_path()), fs::directory_iterator()) == 1);
    {
        ClipboardHistoryStore reopened(dir.string());
        reopened.load();
        CHECK(reopened.loadText(*item) == "committed text");
        CHECK(reopened.collectionSyncDigest() == digest);
    }

    CHECK(exec("DROP TRIGGER fail_history_insert;") == SQLITE_OK);
    CHECK(store.deleteItem(*item, 4000));
    CHECK(!fs::exists(originalBlob));
    ClipboardHistoryStore reopened(dir.string());
    reopened.load();
    CHECK(reopened.items().empty());
}

static void testClipboardHistoryIncrementalWrite() {
    namespace fs = std::filesystem;
    const auto dir = fs::temp_directory_path() / ("dfw-history-incremental-" + uuidString(randomUuid()));
    struct Cleanup {
        fs::path dir;
        ~Cleanup() {
            std::error_code error;
            fs::remove_all(dir, error);
        }
    } cleanup{dir};

    ClipboardHistoryStore store(dir.string());
    store.load();
    const auto formats = [](std::string_view value) {
        return std::map<std::string, Bytes>{{"public.utf8-plain-text", Bytes(value.begin(), value.end())}};
    };
    const auto target = store.record(formats("target"), "local", false, 1000);
    const auto other = store.record(formats("other"), "local", false, 1100);
    CHECK(target && other);
    if (!target || !other) return;
    const auto list = store.createListWithItem("测试列表", *target, 1200);
    CHECK(!list.empty() && store.toggleItemInList(*other, list, 1250));
    const auto unrelatedHash = store.items().front().contentHashHex;

    sqlite3* database = nullptr;
    const auto path = (dir / "history" / "history.sqlite").string();
    const auto openResult = sqlite3_open_v2(path.c_str(), &database, SQLITE_OPEN_READWRITE, nullptr);
    const std::unique_ptr<sqlite3, decltype(&sqlite3_close)> handle(database, sqlite3_close);
    CHECK(openResult == SQLITE_OK);
    if (openResult != SQLITE_OK) return;
    const auto guards = "CREATE TRIGGER forbid_unrelated_item_delete BEFORE DELETE ON items "
                        "WHEN old.id<>'" + *target + "' BEGIN SELECT RAISE(ABORT, 'unrelated history item'); END;"
                        "CREATE TRIGGER forbid_unrelated_sync_delete BEFORE DELETE ON entry_syncs "
                        "WHEN old.content_hash='" + unrelatedHash + "' BEGIN SELECT RAISE(ABORT, 'unrelated sync entry'); END;"
                        "CREATE TRIGGER forbid_list_delete BEFORE DELETE ON lists "
                        "BEGIN SELECT RAISE(ABORT, 'unrelated list'); END;";
    CHECK(sqlite3_exec(database, guards.c_str(), nullptr, nullptr, nullptr) == SQLITE_OK);

    CHECK(store.toggleFavorite(*target, 1300));
    {
        ClipboardHistoryStore reopened(dir.string());
        reopened.load();
        const auto& items = reopened.items();
        CHECK(items.size() == 2);
        if (items.size() != 2) return;
        CHECK(items[0].id == *other && !items[0].favorite);
        CHECK(items[1].id == *target && items[1].favorite);
    }

    CHECK(store.record(formats("target"), "local", false, 1400) == target);
    const auto newItem = store.record(formats("new capture"), "local", false, 1500);
    CHECK(newItem);
    if (!newItem) return;
    ClipboardHistoryStore reopened(dir.string());
    reopened.load();
    const auto& items = reopened.items();
    CHECK(items.size() == 3);
    if (items.size() != 3) return;
    CHECK(items[0].id == *newItem && reopened.loadText(*newItem) == "new capture");
    CHECK(items[1].id == *target && items[1].favorite && items[1].createdAtMs == 1400);
    CHECK(items[2].id == *other && items[2].createdAtMs == 1100);
    CHECK(items[1].listIds == std::vector<std::string>{list});
    CHECK(items[2].listIds == std::vector<std::string>{list});
    CHECK(reopened.lists().size() == 1 && reopened.lists().front().name == "测试列表");
    CHECK(reopened.collectionSyncDigest() == store.collectionSyncDigest());

    // At capacity the next capture must evict just the oldest ordinary item.
    // Seed rows in one transaction so this test doesn't require 500 disk flushes.
    CHECK(sqlite3_exec(database, R"sql(
        DROP TRIGGER forbid_unrelated_item_delete;
        WITH RECURSIVE seq(n) AS (VALUES(1) UNION ALL SELECT n+1 FROM seq WHERE n<499)
        INSERT INTO items
        SELECT 'old-'||n,'text','old','','','text','local',0,0,1000-n,0,
               printf('%064x',n),'','','','',0,0,100+n FROM seq;
        CREATE TRIGGER protect_unrelated BEFORE DELETE ON items WHEN old.id <> 'old-499'
        BEGIN SELECT RAISE(ABORT,'unexpected eviction'); END;
    )sql", nullptr, nullptr, nullptr) == SQLITE_OK);
    ClipboardHistoryStore full(dir.string());
    full.load();
    CHECK(full.items().size() == 502);
    const auto newest = full.record(formats("at capacity"), "local", false, 1600);
    CHECK(newest);
    ClipboardHistoryStore restored(dir.string());
    restored.load();
    CHECK(restored.items().size() == 502);
    if (newest && restored.items().size() == 502) {
        CHECK(restored.items().front().id == *newest);
        CHECK(restored.items().back().id == "old-498");
        CHECK(restored.loadText(*target) == "target");
    }
}

static void testInputEnvironmentLeaseWire() {
    DeviceId devA{};
    DeviceId devB{};
    for (std::size_t i = 0; i < devA.size(); ++i) {
        devA[i] = static_cast<std::uint8_t>(i + 1);
        devB[i] = static_cast<std::uint8_t>(0xA0 + i);
    }

    // Tag 10: layoutSync
    {
        InputLeaseMessage msg;
        msg.kind = LeaseKind::layoutSync;
        msg.generation = 42;
        const std::string payload = R"({"devices":[]})";
        msg.payload.assign(payload.begin(), payload.end());
        auto bytes = encodeInputLease(msg);
        auto dec = decodeInputLease(bytes);
        CHECK(dec.kind == LeaseKind::layoutSync);
        CHECK(dec.generation == 42);
        CHECK(dec.payload == msg.payload);
    }

    // Tag 11: displayWallpaper (non-empty and empty clear)
    {
        InputLeaseMessage msg;
        msg.kind = LeaseKind::displayWallpaper;
        msg.displayId = "DISPLAY1";
        msg.payload = {0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10};
        auto dec = decodeInputLease(encodeInputLease(msg));
        CHECK(dec.kind == LeaseKind::displayWallpaper);
        CHECK(dec.displayId == "DISPLAY1");
        CHECK(dec.payload == msg.payload);

        InputLeaseMessage clr;
        clr.kind = LeaseKind::displayWallpaper;
        clr.displayId = "DISPLAY1";
        auto decClr = decodeInputLease(encodeInputLease(clr));
        CHECK(decClr.kind == LeaseKind::displayWallpaper);
        CHECK(decClr.payload.empty());
    }

    // Tag 12: requestWallpapers
    {
        InputLeaseMessage req;
        req.kind = LeaseKind::requestWallpapers;
        auto bytes = encodeInputLease(req);
        CHECK(bytes.size() == 9);
        auto dec = decodeInputLease(bytes);
        CHECK(dec.kind == LeaseKind::requestWallpapers);
    }

    // Tag 13: controllerPresence (all flags & minimal flags)
    {
        InputLeaseMessage pres;
        pres.kind = LeaseKind::controllerPresence;
        pres.isController = true;
        pres.receiverPaused = true;
        pres.ssid = "Studio-5G";
        pres.preferredController = devA;
        pres.claimedAtMs = 1735000000123ULL;
        auto bytes = encodeInputLease(pres);
        CHECK(bytes[8] == 13);
        CHECK(bytes[9] == 0x1F);  // all 5 flag bits set
        auto dec = decodeInputLease(bytes);
        CHECK(dec.kind == LeaseKind::controllerPresence);
        CHECK(dec.isController);
        CHECK(dec.receiverPaused);
        CHECK(dec.ssid.has_value() && *dec.ssid == "Studio-5G");
        CHECK(dec.preferredController.has_value() && *dec.preferredController == devA);
        CHECK(dec.claimedAtMs.has_value() && *dec.claimedAtMs == 1735000000123ULL);
    }

    // Tag 14: controllerSelection
    {
        InputLeaseMessage sel;
        sel.kind = LeaseKind::controllerSelection;
        sel.selectedController = devB;
        sel.remember = true;
        sel.ssid = "OfficeWiFi";
        auto dec = decodeInputLease(encodeInputLease(sel));
        CHECK(dec.kind == LeaseKind::controllerSelection);
        CHECK(dec.selectedController == devB);
        CHECK(dec.remember);
        CHECK(dec.ssid.has_value() && *dec.ssid == "OfficeWiFi");
    }

    // Tag 15: forgetControllerEnvironment
    {
        InputLeaseMessage forget;
        forget.kind = LeaseKind::forgetControllerEnvironment;
        forget.ssid = "CafeWiFi";
        auto dec = decodeInputLease(encodeInputLease(forget));
        CHECK(dec.kind == LeaseKind::forgetControllerEnvironment);
        CHECK(dec.ssid.has_value() && *dec.ssid == "CafeWiFi");
    }
}

static void testScreenLayoutAndCrossing() {
    ScreenLayoutEngine layout;
    // Windows 5K @ 200% scale -> 2560x1440 logical pt; MacBook Pro 1512x982 logical pt
    std::vector<DisplayDescriptor> local = {{"DISPLAY1", "DISPLAY1", 0, 0, 5120, 2880}};
    std::vector<DisplayDescriptor> peer = {{"mac-main", "Built-in Retina Display", 0, 0, 1512, 982}};

    layout.rebuild("win-fp", local, 2.0, "mac-fp", peer, true, std::nullopt);
    CHECK(layout.displays().size() == 2);
    const auto* winDisp = layout.findDisplay("win-fp", "DISPLAY1");
    const auto* macDisp = layout.findDisplay("mac-fp", "mac-main");
    CHECK(winDisp && macDisp);
    // Default flush-right, bottom-aligned
    CHECK(std::abs(winDisp->frame.width - 2560.0) < 0.01);
    CHECK(std::abs(winDisp->frame.height - 1440.0) < 0.01);
    CHECK(std::abs(macDisp->frame.x - 2560.0) < 0.01);
    CHECK(std::abs(macDisp->frame.y - (1440.0 - 982.0)) < 0.01);
    CHECK(!layout.seams().empty());

    // Local Windows -> Mac crossing at bottom half of right edge (y=2880/2 + ... = 1898px -> 949pt, midpoint of Mac)
    const double midMacLogicalY = (1440.0 - 982.0) + 982.0 * 0.5;
    const double winPhysicalY = midMacLogicalY * 2.0;
    auto enterMac = layout.decideCrossing("win-fp", "DISPLAY1", 5110, winPhysicalY, 5125, winPhysicalY, true);
    CHECK(enterMac.crossed);
    CHECK(!enterMac.targetIsLocal);
    CHECK(enterMac.targetDisplayId == "mac-main");
    CHECK(std::abs(enterMac.entryX - 2.0) < 0.1);
    CHECK(std::abs(enterMac.entryY - 982.0 * 0.5) < 0.001);

    // Pushing right above Mac's top (top half of Windows where Mac isn't touching) must NOT cross
    auto missTop = layout.decideCrossing("win-fp", "DISPLAY1", 5110, 100.0, 5125, 100.0, true);
    CHECK(!missTop.crossed);

    // Remote Mac -> Local Windows return crossing when overshooting Mac's left edge
    auto backWin = layout.decideCrossing("mac-fp", "mac-main", 4.0, enterMac.entryY, -5.0, enterMac.entryY, false);
    CHECK(backWin.crossed);
    CHECK(backWin.targetIsLocal);
    CHECK(backWin.targetDisplayId == "DISPLAY1");
    CHECK(std::abs(backWin.entryX - (5119.0 - 7.0)) < 0.1);
    CHECK(std::abs(backWin.entryY - winPhysicalY) < 0.001);

    // Drag peer to the LEFT side of Windows and commit -> magnetic snap flush left, zero overlap
    auto moved = layout.commitMovePeer(-(2560.0 + 1512.0), 0.0);
    CHECK(moved.has_value());
    macDisp = layout.findDisplay("mac-fp", "mac-main");
    CHECK(macDisp && std::abs(macDisp->frame.maxX() - 0.0) < 0.5);

    // Now pushing Windows LEFT edge crosses into Mac RIGHT edge!
    auto enterLeft = layout.decideCrossing("win-fp", "DISPLAY1", 8.0, winPhysicalY, -4.0, winPhysicalY, true);
    CHECK(enterLeft.crossed);
    CHECK(!enterLeft.targetIsLocal);
    CHECK(std::abs(enterLeft.entryX - (1511.0 - 2.0)) < 0.1);

    // External display to the right of a higher peer, with a laptop below the peer.
    ScreenLayoutEngine staggered;
    staggered.rebuild("win-fp", {{"builtin", "Laptop", 0, 0, 1512, 982},
                                 {"external", "External", 1512, -996, 1920, 1080}},
                      1.0, "mac-fp", {{"remote", "Remote", 0, 0, 2048, 1152}},
                      true, std::make_pair(-536.0, -156.0));
    for (double y : {-920.0, -456.0, -96.0}) {
        auto enter = staggered.decideCrossing("win-fp", "external", 1518, y, 1512, y, true);
        CHECK(enter.crossed && enter.targetDisplayId == "remote");
        CHECK(std::abs(enter.entryY - (y + 1152)) < 0.001);
        auto back = staggered.decideCrossing("mac-fp", "remote", 2045, enter.entryY, 2050, enter.entryY, false);
        CHECK(back.crossed && back.targetDisplayId == "external");
        CHECK(std::abs(back.entryY - y) < 0.001);
    }
    auto up = staggered.decideCrossing("win-fp", "builtin", 1200, 6, 1200, 0, true);
    CHECK(up.crossed && up.targetDisplayId == "remote");
    CHECK(std::abs(up.entryX - 1736) < 0.001);

    // Per-monitor DPI logical-pt target conversion: 5120x2880 @ 250% (2.5x) -> 2048x1152 pt
    DisplayDescriptor win5k{"DISPLAY26", "DISPLAY26", 0, 0, 5120, 2880, 2.5};
    auto logical5k = toLogicalDisplay(win5k, 1.0);
    CHECK(std::abs(logical5k.width - 2048.0) < 0.01);
    CHECK(std::abs(logical5k.height - 1152.0) < 0.01);
    CHECK(std::abs(logical5k.x - 0.0) < 0.01);
    CHECK(std::abs(logical5k.y - 0.0) < 0.01);

    // Mixed-DPI layout: primary 5120x2880 @ 2.5x + secondary 1920x1080 @ 1.0x
    ScreenLayoutEngine mixedLayout;
    DisplayDescriptor sec1080{"DISPLAY2", "DISPLAY2", 5120, 0, 1920, 1080, 1.0};
    mixedLayout.rebuild("win-fp", {win5k, sec1080}, 2.5, "mac-fp", peer, true, std::nullopt);
    const auto* primaryFrame = mixedLayout.findDisplay("win-fp", "DISPLAY26");
    const auto* secFrame = mixedLayout.findDisplay("win-fp", "DISPLAY2");
    CHECK(primaryFrame && std::abs(primaryFrame->frame.width - 2048.0) < 0.01 &&
          std::abs(primaryFrame->frame.height - 1152.0) < 0.01);
    CHECK(secFrame && std::abs(secFrame->frame.width - 1920.0) < 0.01 &&
          std::abs(secFrame->frame.height - 1080.0) < 0.01);
}

static void testInputRoleMachine() {
    DeviceId winId{};
    winId[0] = 0x11;
    const std::string winFp = deviceIdFingerprint(winId);
    const std::string macFp = "ffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff";

    InputRoleMachine rm;
    rm.configure(winFp, macFp, false, std::nullopt);
    CHECK(rm.roleState(true, false) == InputRoleState::waitingForController);
    CHECK(rm.shouldAllowIncomingControl(true, true));

    // Mac announces as controller -> Windows becomes controlled
    rm.onPeerPresence(true, 1000, false, 100);
    rm.tick(100, true, false);
    CHECK(rm.roleState(true, false) == InputRoleState::controlled);
    CHECK(rm.shouldAllowIncomingControl(true, true));

    // User clicks "关闭控制" -> controlledPaused, incoming leases rejected
    auto pauseMsg = rm.closeIncomingControl();
    CHECK(pauseMsg.receiverPaused);
    CHECK(rm.roleState(true, false) == InputRoleState::controlledPaused);
    CHECK(!rm.shouldAllowIncomingControl(true, true));

    // User clicks "恢复被控" -> controlled again
    auto resumeMsg = rm.resumeIncomingControl();
    CHECK(!resumeMsg.receiverPaused);
    CHECK(rm.roleState(true, false) == InputRoleState::controlled);
    CHECK(rm.shouldAllowIncomingControl(true, true));

    // Windows claims local controller with newer timestamp (2000 > 1000) -> activeController
    auto claimMsgs = rm.enableLocalController(winId, 2000, 200);
    CHECK(claimMsgs.size() == 2);
    CHECK(claimMsgs[0].kind == LeaseKind::controllerSelection);
    CHECK(claimMsgs[1].kind == LeaseKind::controllerPresence && claimMsgs[1].isController);
    rm.tick(200, true, false);
    CHECK(rm.roleState(true, false) == InputRoleState::activeController);
    CHECK(!rm.shouldAllowIncomingControl(true, true));

    // Mac claims later with 3000 > 2000 -> Windows yields automatically to controlled
    rm.onPeerPresence(true, 3000, false, 300);
    rm.tick(300, true, false);
    CHECK(rm.roleState(true, false) == InputRoleState::controlled);
    CHECK(rm.shouldAllowIncomingControl(true, true));

    // Stop local controller -> waiting/controlled
    rm.stopLocalController(400);
    rm.onPeerPresence(false, std::nullopt, false, 400);
    rm.tick(400, true, false);
    CHECK(rm.roleState(true, false) == InputRoleState::waitingForController);
}

static void testMeshInputElection() {
    InputRoleMachine roles;
    roles.configure("win", "primary", true, 100);
    roles.setLocalSsid("Home");
    roles.onPeerPresence(true, 200, false, 1, "Home");
    InputLeaseMessage presence;
    presence.kind = LeaseKind::controllerPresence;
    presence.isController = true;
    presence.claimedAtMs = 300;
    presence.ssid = "Office";
    roles.updateMeshController("other", presence, PeerLinkLocality::remoteTunnel, true, 10);
    roles.tick(10, true, false);
    CHECK(roles.shouldAllowIncomingControl(true, true));
    CHECK(!roles.allowsMeshController("other"));
    presence.ssid = "Home";
    roles.updateMeshController("mesh", presence, PeerLinkLocality::sameLan, true, 20);
    roles.tick(20, true, false);
    CHECK(roles.allowsMeshController("mesh"));
    CHECK(!roles.shouldAllowIncomingControl(true, true));
    roles.closeIncomingControl();
    roles.onPeerPresence(false, std::nullopt, false, 30, "Home");
    roles.tick(30, false, false);
    CHECK(!roles.allowsMeshController("mesh"));
    CHECK(roles.roleState(false, false) == InputRoleState::controlledPaused);
    roles.resumeIncomingControl();
    CHECK(roles.allowsMeshController("mesh"));
    roles.tick(20 + InputRoleMachine::kPeerPresenceTimeoutMs, false, false);
    CHECK(!roles.allowsMeshController("mesh"));
    CHECK(roles.roleState(false, false) == InputRoleState::activeController);
}

static void testInputRoleMachineSceneProximityAndSsid() {
    // 0. SSID validation matches macOS InputSharingEnvironmentRules.isValidSSID
    CHECK(isValidWifiSsid("Studio-5G"));
    CHECK(isValidWifiSsid("工作室-5G"));
    CHECK(isValidWifiSsid(std::string(32, 'a')));
    CHECK(!isValidWifiSsid(""));
    CHECK(!isValidWifiSsid(std::string(33, 'a')));
    CHECK(!isValidWifiSsid(std::string("bad\nssid")));
    CHECK(!isValidWifiSsid(std::string("bad\x1f" "ssid")));
    CHECK(!isValidWifiSsid(std::string("bad\x7f" "ssid")));
    CHECK(!isValidWifiSsid(std::string("c1\xC2\x80" "ctrl")));   // U+0080 C1 control
    CHECK(!isValidWifiSsid(std::string("\xFF\xFE" "invalid")));  // Invalid UTF-8

    // Pure isPeerOnSameDesk truth table
    CHECK(isPeerOnSameDesk("Home-5G", "Office-WiFi", PeerLinkLocality::thunderboltDirect, false));
    CHECK(isPeerOnSameDesk(std::nullopt, "Office-WiFi", PeerLinkLocality::thunderboltDirect, false));
    CHECK(isPeerOnSameDesk("Home-5G", "Home-5G", PeerLinkLocality::sameLan, false));
    CHECK(!isPeerOnSameDesk("Home-5G", "Home-2.4G", PeerLinkLocality::sameLan, false));
    CHECK(isPeerOnSameDesk("Home-5G", "Home-2.4G", PeerLinkLocality::sameLan, true));
    CHECK(isPeerOnSameDesk(std::nullopt, "Home-5G", PeerLinkLocality::sameLan, false));
    CHECK(isPeerOnSameDesk("Home-5G", std::nullopt, PeerLinkLocality::sameLan, false));
    CHECK(isPeerOnSameDesk("Home-5G", "Home-5G", PeerLinkLocality::remoteTunnel, false));
    CHECK(!isPeerOnSameDesk("Home-5G", "Office-WiFi", PeerLinkLocality::remoteTunnel, true));
    CHECK(!isPeerOnSameDesk("Home-5G", std::nullopt, PeerLinkLocality::remoteTunnel, true));
    CHECK(!isPeerOnSameDesk(std::nullopt, "Office-WiFi", PeerLinkLocality::remoteTunnel, true));
    CHECK(!isPeerOnSameDesk(std::nullopt, std::nullopt, PeerLinkLocality::remoteTunnel, true));
    CHECK(isPeerOnSameDesk("Home-5G", "Home-5G", PeerLinkLocality::unknown, false));
    CHECK(!isPeerOnSameDesk("Home-5G", "Office-WiFi", PeerLinkLocality::unknown, true));
    CHECK(isPeerOnSameDesk(std::nullopt, std::nullopt, PeerLinkLocality::unknown, false));

    DeviceId winId{};
    winId[0] = 0x22;
    const std::string winFp = deviceIdFingerprint(winId);
    const std::string macFp = "eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee";

    // 1. Same-SSID / same-LAN dual-controller arbitration + presenceMessage carries valid localSsid
    {
        InputRoleMachine rm;
        rm.configure(winFp, macFp, false, std::nullopt);
        rm.setLocalSsid("Studio-5G");
        rm.setPeerLinkContext(PeerLinkLocality::sameLan, true);

        const auto pres = rm.presenceMessage(winId);
        CHECK(pres.kind == LeaseKind::controllerPresence);
        CHECK(pres.ssid.has_value() && *pres.ssid == "Studio-5G");
        const auto wireRoundTrip = decodeInputLease(encodeInputLease(pres));
        CHECK(wireRoundTrip.ssid.has_value() && *wireRoundTrip.ssid == "Studio-5G");

        auto claimMsgs = rm.enableLocalController(winId, 1000, 100);
        CHECK(claimMsgs.size() == 2);
        CHECK(claimMsgs[0].kind == LeaseKind::controllerSelection);
        CHECK(claimMsgs[0].remember);
        CHECK(claimMsgs[0].ssid.has_value() && *claimMsgs[0].ssid == "Studio-5G");
        CHECK(claimMsgs[1].kind == LeaseKind::controllerPresence);
        CHECK(claimMsgs[1].ssid.has_value() && *claimMsgs[1].ssid == "Studio-5G");

        // Same-SSID peer with newer claim arbitrates and takes over cleanly
        rm.onPeerPresence(true, 2000, false, 200, "Studio-5G");
        rm.tick(200, true, false);
        CHECK(rm.peerIsSameDesk());
        CHECK(rm.roleState(true, false) == InputRoleState::controlled);
        CHECK(rm.shouldAllowIncomingControl(true, true));

        // Invalid localSsid is rejected/sanitized out of presenceMessage
        rm.setLocalSsid("bad\nssid");
        CHECK(!rm.presenceMessage(winId).ssid.has_value());
    }

    // 2. Remote-tunnel peer with different SSID (otherLocation) does NOT suspend local controller,
    //    does NOT become controlled, ignores selection, and rejects incoming control.
    {
        InputRoleMachine rm;
        rm.configure(winFp, macFp, true, 1000);
        rm.setLocalSsid("Home-5G");
        rm.setPeerLinkContext(PeerLinkLocality::remoteTunnel, true);

        rm.onPeerPresence(true, 999999, false, 100, "Office-5G");
        rm.tick(100, true, false);
        CHECK(!rm.peerIsSameDesk());
        CHECK(rm.roleState(true, false) == InputRoleState::activeController);
        CHECK(!rm.shouldAllowIncomingControl(true, true));
        CHECK(!rm.shouldAllowIncomingControl(true, false));

        // Even when local controller is disabled, remote-location peer must NOT make local controlled
        rm.stopLocalController(200);
        rm.onPeerSelection(macFp, 1000000, "Office-5G");
        rm.tick(200, true, false);
        CHECK(!rm.peerIsSameDesk());
        CHECK(rm.roleState(true, false) == InputRoleState::waitingForController);
        CHECK(!rm.shouldAllowIncomingControl(true, true));
        CHECK(!rm.shouldAllowIncomingControl(true, false));
    }

    // 3. Thunderbolt-direct peer with different SSID stays same-desk and arbitrates/accepts selection
    {
        InputRoleMachine rm;
        rm.configure(winFp, macFp, true, 1000);
        rm.setLocalSsid("Home-5G");
        rm.setPeerLinkContext(PeerLinkLocality::thunderboltDirect, false);

        rm.onPeerPresence(true, 2000, false, 100, "Office-Guest");
        rm.tick(100, true, false);
        CHECK(rm.peerIsSameDesk());
        CHECK(rm.roleState(true, false) == InputRoleState::controlled);
        CHECK(rm.shouldAllowIncomingControl(true, true));

        // Also accepts controllerSelection on thunderboltDirect even before presence with mismatched SSID
        InputRoleMachine rm2;
        rm2.configure(winFp, macFp, false, std::nullopt);
        rm2.setLocalSsid("Home-5G");
        rm2.setPeerLinkContext(PeerLinkLocality::thunderboltDirect, false);
        rm2.onPeerSelection(macFp, 3000, "Office-Guest");
        CHECK(rm2.peerIsSameDesk());
        CHECK(rm2.roleState(true, false) == InputRoleState::controlled);
        CHECK(rm2.shouldAllowIncomingControl(true, true));
    }

    // 4. Same-LAN different SSID (2.4G vs 5G) is isolated until includedInLayout == true, then participates
    {
        InputRoleMachine rm;
        rm.configure(winFp, macFp, true, 1000);
        rm.setLocalSsid("Home-5G");
        rm.setPeerLinkContext(PeerLinkLocality::sameLan, false);

        rm.onPeerPresence(true, 5000, false, 100, "Home-2.4G");
        rm.tick(100, true, false);
        CHECK(!rm.peerIsSameDesk());
        CHECK(rm.roleState(true, false) == InputRoleState::activeController);
        CHECK(!rm.shouldAllowIncomingControl(true, true));

        // User explicitly adds peer to screen layout -> now same-desk and participates
        rm.setPeerLinkContext(PeerLinkLocality::sameLan, true);
        rm.tick(150, true, false);
        CHECK(rm.peerIsSameDesk());
        CHECK(rm.roleState(true, false) == InputRoleState::controlled);
        CHECK(rm.shouldAllowIncomingControl(true, true));
    }

    // 5. classifyPeerLinkLocality: loopback stays unknown, link-local is thunderboltDirect,
    //    same subnet is sameLan, CGNAT/cross-subnet/WAN is remoteTunnel.
    {
        const std::vector<LocalIPv4Interface> lanIfaces = {
            {"Wi-Fi", "192.168.1.20", "255.255.255.0", "192.168.1.255"},
        };
        CHECK(classifyPeerLinkLocality("127.0.0.1", lanIfaces) == PeerLinkLocality::unknown);
        CHECK(classifyPeerLinkLocality("::ffff:127.0.0.1", lanIfaces) == PeerLinkLocality::unknown);
        CHECK(classifyPeerLinkLocality("localhost", lanIfaces) == PeerLinkLocality::unknown);
        CHECK(classifyPeerLinkLocality("::1", lanIfaces) == PeerLinkLocality::unknown);
        CHECK(classifyPeerLinkLocality("169.254.12.34", lanIfaces) ==
              PeerLinkLocality::thunderboltDirect);
        CHECK(classifyPeerLinkLocality("192.168.1.88", lanIfaces) == PeerLinkLocality::sameLan);
        CHECK(classifyPeerLinkLocality("::ffff:192.168.1.88", lanIfaces) ==
              PeerLinkLocality::sameLan);
        CHECK(classifyPeerLinkLocality("100.64.10.2", lanIfaces) == PeerLinkLocality::remoteTunnel);
        CHECK(classifyPeerLinkLocality("198.18.0.5", lanIfaces) == PeerLinkLocality::remoteTunnel);
        CHECK(classifyPeerLinkLocality("10.8.0.5", lanIfaces) == PeerLinkLocality::remoteTunnel);
        CHECK(classifyPeerLinkLocality("203.0.113.9", lanIfaces) == PeerLinkLocality::remoteTunnel);

        // Empty local interfaces (e.g. non-Windows devhost): RFC1918 stays unknown, CGNAT/public is remoteTunnel
        const std::vector<LocalIPv4Interface> emptyIfaces;
        CHECK(classifyPeerLinkLocality("127.0.0.1", emptyIfaces) == PeerLinkLocality::unknown);
        CHECK(classifyPeerLinkLocality("192.168.1.88", emptyIfaces) == PeerLinkLocality::unknown);
        CHECK(classifyPeerLinkLocality("169.254.5.6", emptyIfaces) ==
              PeerLinkLocality::thunderboltDirect);
        CHECK(classifyPeerLinkLocality("100.90.1.2", emptyIfaces) == PeerLinkLocality::remoteTunnel);
        CHECK(classifyPeerLinkLocality("203.0.113.9", emptyIfaces) == PeerLinkLocality::remoteTunnel);
    }
}

static void testLanDiscoveryWire() {
    CHECK(!isExcludedLanIPv4(0xA9FE1234u));
    CHECK(isExcludedLanIPv4(0x7F000001u));
    CHECK(isExcludedLanIPv4(0xC6120001u));
    CHECK(isExcludedLanIPv4(0xE0000001u));
    const LocalIPv4Interface wifi{"Wi-Fi", "192.168.1.2", "255.255.255.0", "192.168.1.255"};
    const LocalIPv4Interface bridge{"USB4", "169.254.12.3", "255.255.0.0", "169.254.255.255"};
    CHECK(sameLanInterfaces({wifi, bridge}, {bridge, wifi}));
    CHECK(!sameLanInterfaces({wifi}, {wifi, bridge}));
    auto roamed = wifi;
    roamed.address = "10.1.1.8";
    CHECK(!sameLanInterfaces({wifi}, {roamed}));
    DeviceId sender{};
    DeviceId peer{};
    for (std::size_t i = 0; i < 32; ++i) {
        sender[i] = static_cast<std::uint8_t>(0x10 + i);
        peer[i] = static_cast<std::uint8_t>(0x80 + i);
    }

    // Query (49B exact DF2DISC1 layout)
    {
        LanDiscoveryPacket q;
        q.kind = LanDiscoveryKind::query;
        q.sender = sender;
        q.nonce = 0x1122334455667788ULL;
        const auto raw = encodeLanDiscovery(q);
        CHECK(raw.size() == 49);
        CHECK(std::memcmp(raw.data(), "DF2DISC1", 8) == 0);
        CHECK(raw[8] == 1);
        const auto dec = decodeLanDiscovery(raw);
        CHECK(dec.kind == LanDiscoveryKind::query);
        CHECK(dec.sender == sender);
        CHECK(dec.nonce == 0x1122334455667788ULL);
    }

    // PairRequest (49B exact DF2DISC1 layout)
    {
        LanDiscoveryPacket pr;
        pr.kind = LanDiscoveryKind::pairRequest;
        pr.sender = sender;
        pr.nonce = 0xCAFEBABE01020304ULL;
        const auto raw = encodeLanDiscovery(pr);
        CHECK(raw.size() == 49);
        CHECK(raw[8] == 3);
        const auto dec = decodeLanDiscovery(raw);
        CHECK(dec.kind == LanDiscoveryKind::pairRequest);
        CHECK(dec.sender == sender);
        CHECK(dec.nonce == 0xCAFEBABE01020304ULL);
    }

    // Announce: presence (port=0, no intendedPeer)
    {
        LanDiscoveryPacket a;
        a.kind = LanDiscoveryKind::announce;
        a.sender = sender;
        a.purpose = DiscoveryPurpose::presence;
        a.tcpPort = 0;
        a.name = "MacBook Pro";
        const auto raw = encodeLanDiscovery(a);
        const auto dec = decodeLanDiscovery(raw);
        CHECK(dec.kind == LanDiscoveryKind::announce);
        CHECK(dec.sender == sender);
        CHECK(dec.purpose == DiscoveryPurpose::presence);
        CHECK(dec.tcpPort == 0);
        CHECK(!dec.intendedPeer.has_value());
        CHECK(dec.name == "MacBook Pro");
    }

    // Announce: pairing (port>0, no intendedPeer)
    {
        LanDiscoveryPacket a;
        a.kind = LanDiscoveryKind::announce;
        a.sender = sender;
        a.purpose = DiscoveryPurpose::pairing;
        a.tcpPort = 51234;
        a.name = "工作室 PC";
        const auto raw = encodeLanDiscovery(a);
        const auto dec = decodeLanDiscovery(raw);
        CHECK(dec.kind == LanDiscoveryKind::announce);
        CHECK(dec.purpose == DiscoveryPurpose::pairing);
        CHECK(dec.tcpPort == 51234);
        CHECK(!dec.intendedPeer.has_value());
        CHECK(dec.name == "工作室 PC");
    }

    // Announce: main (port>0, intendedPeer required)
    {
        LanDiscoveryPacket a;
        a.kind = LanDiscoveryKind::announce;
        a.sender = sender;
        a.purpose = DiscoveryPurpose::main;
        a.tcpPort = 60123;
        a.intendedPeer = peer;
        a.name = "Mac Studio";
        const auto raw = encodeLanDiscovery(a);
        const auto dec = decodeLanDiscovery(raw);
        CHECK(dec.kind == LanDiscoveryKind::announce);
        CHECK(dec.purpose == DiscoveryPurpose::main);
        CHECK(dec.tcpPort == 60123);
        CHECK(dec.intendedPeer.has_value() && *dec.intendedPeer == peer);
        CHECK(dec.name == "Mac Studio");
    }

    // Invalid frames MUST throw
    auto expectThrow = [](const Bytes& bad) {
        bool threw = false;
        try {
            (void)decodeLanDiscovery(bad);
        } catch (...) {
            threw = true;
        }
        CHECK(threw);
    };
    {
        LanDiscoveryPacket a;
        a.kind = LanDiscoveryKind::announce;
        a.sender = sender;
        a.purpose = DiscoveryPurpose::presence;
        a.tcpPort = 0;
        a.name = "Mac";
        auto badMagic = encodeLanDiscovery(a);
        badMagic[0] = 'X';
        expectThrow(badMagic);

        // presence with non-zero port -> invalid
        auto badPresencePort = encodeLanDiscovery(a);
        badPresencePort[42] = 0x34;
        badPresencePort[43] = 0x12;
        expectThrow(badPresencePort);

        // main without intendedPeer -> invalid
        auto badMain = encodeLanDiscovery(a);
        badMain[41] = static_cast<std::uint8_t>(DiscoveryPurpose::main);
        badMain[42] = 0x34;
        badMain[43] = 0x12;
        expectThrow(badMain);
    }
}

static void testServerMuxRoundTrip() {
    Mux client(true);
    Mux server(false);

    auto pump = [](Mux& from, Mux& to, std::vector<MuxEvent>& outEvents) {
        while (auto f = from.nextFrame(100)) {
            auto wire = encodeFrame(*f);
            FrameDecoder dec;
            auto decoded = dec.append(wire);
            CHECK(decoded.size() == 1);
            auto evs = to.receive(decoded[0], 100);
            outEvents.insert(outEvents.end(), evs.begin(), evs.end());
        }
    };

    const auto cCtrl = client.open(Channel::control);
    const auto cIn = client.open(Channel::inputControl);
    const auto cMot = client.open(Channel::motion);
    CHECK(cCtrl == 1 && cIn == 3 && cMot == 5);

    // Server receives OPEN for all three singletons -> emits opened + queues OPEN accept
    std::vector<MuxEvent> srvEvents;
    pump(client, server, srvEvents);
    CHECK(srvEvents.size() == 3);
    CHECK(srvEvents[0].kind == MuxEvent::Kind::opened && srvEvents[0].channel == Channel::control);
    CHECK(srvEvents[1].kind == MuxEvent::Kind::opened && srvEvents[1].channel == Channel::inputControl);
    CHECK(srvEvents[2].kind == MuxEvent::Kind::opened && srvEvents[2].channel == Channel::motion);

    // Server immediately enqueues control message BEFORE OPEN accept is flushed
    const Bytes srvHello{'H', 'I', '!', '2'};
    server.enqueue(cCtrl, srvHello);

    // Client receives OPEN(accept) FIRST and DATA right behind it
    std::vector<MuxEvent> cliEvents;
    pump(server, client, cliEvents);
    bool sawAccepted = false;
    bool sawReadable = false;
    for (const auto& ev : cliEvents) {
        if (ev.streamId == cCtrl && ev.kind == MuxEvent::Kind::accepted) sawAccepted = true;
        if (ev.streamId == cCtrl && ev.kind == MuxEvent::Kind::readable) sawReadable = true;
    }
    CHECK(sawAccepted && sawReadable);
    CHECK(client.consume(cCtrl, 64) == srvHello);

    // Client sends data back on control
    const Bytes cliReply{'O', 'K', '!'};
    client.enqueue(cCtrl, cliReply);
    srvEvents.clear();
    pump(client, server, srvEvents);
    CHECK(server.consume(cCtrl, 64) == cliReply);

    // Server cannot open singleton channels, only data (even stream ID)
    bool threwSingleton = false;
    try {
        (void)server.open(Channel::control);
    } catch (...) {
        threwSingleton = true;
    }
    CHECK(threwSingleton);
    const auto sData = server.open(Channel::data, Bytes{0xAA, 0xBB});
    CHECK(sData == 2);
}

static void testTlsListenerLoopback() {
    platformNetworkInit();
    auto dir = std::filesystem::temp_directory_path() / "dfw-tls-loopback-test";
    std::error_code ec;
    std::filesystem::remove_all(dir, ec);
    struct Cleanup {
        std::filesystem::path p;
        ~Cleanup() {
            std::error_code e;
            std::filesystem::remove_all(p, e);
            platformNetworkShutdown();
        }
    } cleanup{dir};

    std::string errA, errB;
    auto idA = Identity::loadOrCreate((dir / "a").string(), &errA);
    auto idB = Identity::loadOrCreate((dir / "b").string(), &errB);
    CHECK(idA.has_value() && idB.has_value());
    if (!idA || !idB) return;

    auto readExact = [](TlsLink& link, std::uint8_t* dst, std::size_t n) {
        std::size_t done = 0;
        const auto dl = nowMs() + 3000;
        while (done < n && nowMs() < dl) {
            if (!link.hasBufferedInput() && !link.wait(false, 200)) continue;
            std::size_t got = 0;
            const auto st = link.readSome(dst + done, n - done, &got);
            if (st == IoStatus::ok) {
                done += got;
            } else if (st == IoStatus::wantRead || st == IoStatus::wantWrite) {
                continue;
            } else {
                return false;
            }
        }
        return done == n;
    };
    auto writeExact = [](TlsLink& link, const std::uint8_t* src, std::size_t n) {
        std::size_t done = 0;
        const auto dl = nowMs() + 3000;
        while (done < n && nowMs() < dl) {
            std::size_t put = 0;
            const auto st = link.writeSome(src + done, n - done, &put);
            if (st == IoStatus::ok) {
                done += put;
            } else if (st == IoStatus::wantRead || st == IoStatus::wantWrite) {
                link.wait(st == IoStatus::wantWrite, 200);
            } else {
                return false;
            }
        }
        return done == n;
    };

    // 1. Unpinned pairing accept + bidirectional read/write
    {
        TlsListener listener;
        std::string lerr;
        CHECK(listener.listen(0, &lerr));
        const auto port = listener.port();
        CHECK(port > 0);

        bool clientOk = false;
        DeviceId clientSawPeer{};
        std::thread clientThread([&] {
            TlsLink cli;
            std::string cerr;
            if (cli.connect("127.0.0.1", port, *idA, "deskfuse/2-pair-tcp", std::nullopt, &cerr, 4000)) {
                clientSawPeer = cli.peerPin();
                const std::uint8_t msg[4] = {'P', 'I', 'N', 'G'};
                std::uint8_t buf[4]{};
                if (writeExact(cli, msg, 4) && readExact(cli, buf, 4) &&
                    std::memcmp(buf, "PONG", 4) == 0) {
                    clientOk = true;
                }
            }
        });

        std::unique_ptr<TlsLink> accepted;
        const auto deadline = nowMs() + 4000;
        while (!accepted && nowMs() < deadline) {
            accepted = listener.pollAccept(*idB, "deskfuse/2-pair-tcp", std::nullopt, nullptr, 3000);
            if (!accepted) std::this_thread::sleep_for(std::chrono::milliseconds(10));
        }
        CHECK(accepted != nullptr);
        if (accepted) {
            CHECK(accepted->peerPin() == idA->deviceId);
            CHECK(accepted->remoteHost() == "127.0.0.1");
            std::uint8_t buf[4]{};
            const std::uint8_t reply[4] = {'P', 'O', 'N', 'G'};
            CHECK(readExact(*accepted, buf, 4) && std::memcmp(buf, "PING", 4) == 0);
            CHECK(writeExact(*accepted, reply, 4));
        }
        clientThread.join();
        CHECK(clientOk);
        CHECK(clientSawPeer == idB->deviceId);
    }

    // 2. Pinned accept rejects mismatched peer pin
    {
        TlsListener listener;
        CHECK(listener.listen(0, nullptr));
        const auto port = listener.port();
        DeviceId wrongPin{};
        wrongPin[0] = 0xFF;

        std::thread clientThread([&] {
            TlsLink cli;
            (void)cli.connect("127.0.0.1", port, *idA, "deskfuse/2-tcp", idB->deviceId, nullptr, 2000);
        });

        std::unique_ptr<TlsLink> accepted;
        std::string aerr;
        const auto deadline = nowMs() + 3000;
        while (!accepted && aerr.empty() && nowMs() < deadline) {
            accepted = listener.pollAccept(*idB, "deskfuse/2-tcp", wrongPin, &aerr, 2000);
            if (!accepted && aerr.empty()) std::this_thread::sleep_for(std::chrono::milliseconds(10));
        }
        clientThread.join();
        CHECK(accepted == nullptr);
        CHECK(!aerr.empty());
    }
}

static void testNetworkMembershipWireAndControlTag16() {
    CHECK(capNetworkMembership == 8388608u);

    DeviceId devA{};
    devA.fill(0x11);
    DeviceId devB{};
    devB.fill(0x22);
    DeviceId devC{};
    devC.fill(0x33);

    // Hint address sanitization matches Swift NetworkMeshPlanner exactly.
    auto hints = sanitizeHintAddresses(
        {"10.0.0.144", "10.0.0.144", "169.254.1.2", "::1", "0.0.0.0", "127.0.0.2", "127.0.0.1"});
    CHECK(hints.size() == 2);
    CHECK(hints[0] == "10.0.0.144");
    CHECK(hints[1] == "169.254.1.2");

    auto loopbackOnly = sanitizeHintAddresses({"127.0.0.1", "0.0.0.0", "::1"});
    CHECK(loopbackOnly.size() == 1 && loopbackOnly[0] == "127.0.0.1");

    CHECK(!isValidHintIPv4("01.2.3.4"));
    CHECK(!isValidHintIPv4("256.0.0.1"));
    CHECK(!isValidHintIPv4("127.0.0.2"));
    CHECK(isValidHintIPv4("127.0.0.1"));

    // Valid device name rejects BiDi controls and untrimmed strings.
    CHECK(isValidDeviceName("godd的Mac Mini (M4)"));
    CHECK(!isValidDeviceName(" leading"));
    CHECK(!isValidDeviceName("trailing "));
    CHECK(!isValidDeviceName("bad\xE2\x80\xAEname"));  // U+202E RLO

    NetworkMemberDescriptor memberB;
    memberB.deviceId = devB;
    memberB.displayName = "Work MBP";
    memberB.trustedAtEpochSeconds = 1760000000;
    memberB.hintAddresses = hints;

    NetworkMembershipMessage msg;
    msg.schema = 1;
    msg.members = {memberB};

    auto encoded = encodeNetworkMembershipMessage(msg);
    const std::string jsonStr(reinterpret_cast<const char*>(encoded.data()), encoded.size());
    // Must match Swift JSONEncoder(.sortedKeys) with 32-element unsigned integer deviceID array.
    CHECK(jsonStr.find("\"deviceID\":[34,34,34,") != std::string::npos);
    CHECK(jsonStr.find("\"displayName\":\"Work MBP\"") != std::string::npos);
    CHECK(jsonStr.find("\"schema\":1") != std::string::npos);

    auto decoded = decodeNetworkMembershipMessage(encoded);
    CHECK(decoded == msg);

    // Control tag 16 round-trip.
    Binding binding;
    binding.session = {0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77, 0x88,
                       0x99, 0xAA, 0xBB, 0xCC, 0xDD, 0xEE, 0xFF, 0x00};
    binding.generation = 1;
    auto controlBody = encodeControlNetworkMembership(binding, encoded);
    CHECK(controlBody[0] == 16);
    auto envelope = decodeControl(controlBody);
    CHECK(envelope.tag == 16);
    CHECK(envelope.binding == binding);
    CHECK(decodeNetworkMembershipMessage(envelope.payload) == msg);

    // Reject duplicate members.
    NetworkMembershipMessage dup;
    dup.schema = 1;
    dup.members = {memberB, memberB};
    bool threw = false;
    try {
        (void)encodeNetworkMembershipMessage(dup);
    } catch (const WireError&) {
        threw = true;
    }
    CHECK(threw);

    // Reject bad schema.
    threw = false;
    try {
        std::string bad = R"({"members":[],"schema":2})";
        (void)decodeNetworkMembershipMessage(
            Bytes(bad.begin(), bad.end()));
    } catch (const WireError&) {
        threw = true;
    }
    CHECK(threw);

    // Reject > 64 members.
    NetworkMembershipMessage tooMany;
    tooMany.schema = 1;
    for (int i = 0; i <= static_cast<int>(kNetworkMembershipMaxMembers); ++i) {
        NetworkMemberDescriptor m;
        m.deviceId[0] = static_cast<std::uint8_t>(i & 0xFF);
        m.deviceId[1] = static_cast<std::uint8_t>((i >> 8) & 0xFF);
        m.displayName = "Mac-" + std::to_string(i);
        m.trustedAtEpochSeconds = 100;
        tooMany.members.push_back(std::move(m));
    }
    threw = false;
    try {
        (void)encodeNetworkMembershipMessage(tooMany);
    } catch (const WireError&) {
        threw = true;
    }
    CHECK(threw);

    // Deterministic anti-symmetric role election and symmetric mesh context digest.
    CHECK(!shouldDialMeshPeer(devA, devA));
    CHECK(shouldDialMeshPeer(devA, devB));
    CHECK(!shouldDialMeshPeer(devB, devA));
    CHECK(shouldDialMeshPeer(devB, devC) != shouldDialMeshPeer(devC, devB));

    auto ctxBC = networkPairingContextId(devB, devC, devA);
    auto ctxCB = networkPairingContextId(devC, devB, devA);
    auto ctxOther = networkPairingContextId(devB, devC, devB);
    CHECK(ctxBC.size() == 32);
    CHECK(ctxBC == ctxCB);
    CHECK(ctxBC != ctxOther);
}

static void testPeerTrustStoreMeshAndTombstones() {
    DeviceId devA{};
    devA.fill(0x11);
    DeviceId devB{};
    devB.fill(0x22);
    DeviceId devC{};
    devC.fill(0x33);

    PeerTrustStore store;

    // Direct pairing with A.
    TrustedPeerRecord directA;
    directA.deviceId = devA;
    directA.pairingContext = Bytes(32, 0xAA);
    directA.displayName = "Mac mini";
    directA.trustedAtEpochSeconds = 1760000000;
    CHECK(store.trustDirect(directA));
    CHECK(store.findTrusted(devA) != nullptr);

    // A introduces C to B (roster also includes A and B which must be filtered out).
    NetworkMembershipMessage roster;
    roster.schema = 1;
    roster.members = {
        NetworkMemberDescriptor{devA, "SelfSender", 1760000000, {}},
        NetworkMemberDescriptor{devB, "SelfLocal", 1760000000, {}},
        NetworkMemberDescriptor{devC, "MacBook Pro", 1760000100, {"10.0.0.55"}},
    };
    CHECK(planMeshTrustRecords(roster, devB, devA, 1760000200, devC).empty());
    CHECK(planMeshTrustRecords(roster, devB, devA, 1760000200, devA).size() == 1);
    auto candidates = planMeshTrustRecords(roster, devB, devA, 1760000200);
    CHECK(candidates.size() == 1);
    CHECK(candidates[0].deviceId == devC);
    CHECK(candidates[0].introducedBy.has_value() && *candidates[0].introducedBy == devA);
    CHECK(candidates[0].trustedAtEpochSeconds == 1760000100);

    auto added = store.trustNetworkMembers(candidates);
    CHECK(added.size() == 1);
    CHECK(store.findTrusted(devC) != nullptr);
    CHECK(store.findTrusted(devC)->name() == "MacBook Pro");
    CHECK(store.findTrusted(devC)->isNetworkIntroduced());

    // Re-admitting C or trying to overwrite direct A is a no-op.
    TrustedPeerRecord fakeOverwriteA;
    fakeOverwriteA.deviceId = devA;
    fakeOverwriteA.pairingContext = Bytes(32, 0xFF);
    fakeOverwriteA.displayName = "Spoofed";
    fakeOverwriteA.trustedAtEpochSeconds = 1760000300;
    fakeOverwriteA.introducedBy = devC;
    auto secondPass = store.trustNetworkMembers({candidates[0], fakeOverwriteA});
    CHECK(secondPass.empty());
    CHECK(store.findTrusted(devA)->name() == "Mac mini");
    CHECK(!store.findTrusted(devA)->isNetworkIntroduced());

    // Outbound membership for C excludes C itself and includes A with sanitized hints.
    auto outboundForC = buildOutboundNetworkMembership(
        store.trustedPeersSorted(), devC, {{devA, {"10.0.0.44", "::1"}}});
    CHECK(outboundForC.members.size() == 1);
    CHECK(outboundForC.members[0].deviceId == devA);
    CHECK(outboundForC.members[0].hintAddresses.size() == 1 &&
          outboundForC.members[0].hintAddresses[0] == "10.0.0.44");

    // Unpairing C while A remains records tombstone and blocks zombie resurrection.
    CHECK(store.forgetPeer(devC, 1760000400));
    CHECK(store.findTrusted(devC) == nullptr);
    CHECK(store.excludedPeers().contains(devC));
    CHECK(store.trustNetworkMembers(candidates).empty());
    CHECK(store.findTrusted(devC) == nullptr);

    // Explicit manual re-pair clears tombstone for C.
    TrustedPeerRecord manualC;
    manualC.deviceId = devC;
    manualC.pairingContext = Bytes(32, 0xCC);
    manualC.displayName = "MacBook Pro";
    manualC.trustedAtEpochSeconds = 1760000500;
    CHECK(store.trustDirect(manualC));
    CHECK(store.findTrusted(devC) != nullptr);
    CHECK(!store.excludedPeers().contains(devC));
    CHECK(!store.findTrusted(devC)->isNetworkIntroduced());

    // Forgetting C again adds tombstone; then forgetting last peer A (leaving network) clears all tombstones.
    CHECK(store.forgetPeer(devC, 1760000600));
    CHECK(store.excludedPeers().contains(devC));
    CHECK(store.forgetPeer(devA, 1760000700));
    CHECK(store.peers().empty());
    CHECK(store.excludedPeers().empty());

    // Re-joining via A can now admit C again cleanly.
    CHECK(store.trustDirect(directA));
    CHECK(store.trustNetworkMembers(candidates).size() == 1);
    store.forgetAll();
    CHECK(store.peers().empty());
    CHECK(store.excludedPeers().empty());
}

static void testClipboardHistoryCreateListWithItem() {
    namespace fs = std::filesystem;
    const auto dir = fs::temp_directory_path() /
                     ("dfw-test-list-item-" + std::to_string(nowMs()));
    fs::remove_all(dir);
    fs::create_directories(dir);
    {
        ClipboardHistoryStore store(dir.string());
        std::map<std::string, Bytes> formats;
        const std::string text = "echo hello mesh";
        formats["public.utf8-plain-text"] = Bytes(text.begin(), text.end());
        auto itemId = store.record(formats, "本机", false, 1760000000000ULL);
        CHECK(itemId.has_value());
        auto listId = store.createListWithItem("常用命令", *itemId, 1760000001000ULL);
        CHECK(!listId.empty());
        CHECK(store.lists().size() == 1);
        CHECK(store.lists()[0].name == "常用命令");
        CHECK(store.items().size() == 1);
        CHECK(store.items()[0].listIds.size() == 1 && store.items()[0].listIds[0] == listId);
    }
    {
        ClipboardHistoryStore reloaded(dir.string());
        reloaded.load();
        CHECK(reloaded.lists().size() == 1);
        CHECK(reloaded.items().size() == 1);
        CHECK(reloaded.items()[0].listIds.size() == 1 &&
              reloaded.items()[0].listIds[0] == reloaded.lists()[0].id);
    }
    fs::remove_all(dir);
}

static void testCfHtmlStripAndWrapRoundTrip() {
    const std::string fragment =
        R"(<code class="font-mono">bash -n scripts/build.sh</code>)";

    // 1. Standard Chrome/Electron CF_HTML 0.9 with CRLF and trailing NUL padding.
    std::string standard =
        "Version:0.9\r\n"
        "StartHTML:0000000105\r\n"
        "EndHTML:0000000235\r\n"
        "StartFragment:0000000141\r\n"
        "EndFragment:0000000199\r\n"
        "<html>\r\n<body>\r\n<!--StartFragment-->" +
        fragment + "<!--EndFragment-->\r\n</body>\r\n</html>";
    std::string withNuls = standard;
    withNuls.push_back('\0');
    withNuls.push_back('\0');
    CHECK(stripCfHtmlHeader(withNuls) == fragment);

    // 2. wrapCfHtml <-> stripCfHtmlHeader exact lossless round-trip & strict idempotency.
    std::string current = fragment;
    const std::string wrappedOnce = wrapCfHtml(fragment);
    CHECK(wrapCfHtml(wrappedOnce) == wrappedOnce);
    for (int i = 0; i < 10; ++i) {
        const std::string wrapped = wrapCfHtml(current);
        CHECK(wrapped == wrappedOnce);
        current = stripCfHtmlHeader(wrapped);
        CHECK(current == fragment);
    }

    // 3. Third-party off-by-one CF_HTML (GameViewer / UU remote format: 100-byte LF header
    //    claiming StartHTML:0000000099, StartFragment:0000000131, EndFragment shifted left by 1).
    auto wrapWithOffByOneBug = [](const std::string& inner) {
        const std::size_t startHtml = 99;
        const std::size_t startFrag = 131;
        const std::size_t endFrag = startFrag + inner.size();
        const std::size_t endHtml = endFrag + 32;
        char hdr[256];
        std::snprintf(hdr, sizeof(hdr),
                      "Version:1.0\nStartHTML:%010llu\nEndHTML:%010llu\n"
                      "StartFragment:%010llu\nEndFragment:%010llu\n",
                      static_cast<unsigned long long>(startHtml),
                      static_cast<unsigned long long>(endHtml),
                      static_cast<unsigned long long>(startFrag),
                      static_cast<unsigned long long>(endFrag));
        return std::string(hdr) + "<html><body><!--StartFragment-->" + inner +
               "<!--EndFragment--></body></html>";
    };
    current = fragment;
    for (int i = 0; i < 10; ++i) {
        const std::string buggy = wrapWithOffByOneBug(current);
        current = stripCfHtmlHeader(buggy);
        CHECK(current == fragment);
    }

    // 4. Nested corrupted CF_HTML (truncated without <!--EndFragment-->) peels completely.
    const std::string nestedTruncated =
        "Version:1.0\nStartHTML:0000000099\nEndHTML:0000000462\n"
        "StartFragment:0000000131\nEndFragment:0000000430\n"
        "<html><body><!--StartFragment-->Version:0.9\r\n"
        "StartHTML:0000000105\r\nEndHTML:0000000335\r\n"
        "StartFragment:0000000141\r\nEndFragment:0000000299\r\n"
        "<html>\r\n<body>\r\n<!--StartFragment-->" +
        fragment;
    CHECK(stripCfHtmlHeader(nestedTruncated) == fragment);

    // 5. Numeric-only CF_HTML with SourceURL and NO <!--StartFragment--> markers.
    const std::string innerNoMarker = "<p>hello 世界</p>";
    const std::string bodyPrefix = "<html><body>";
    const std::string bodySuffix = "</body></html>";
    const std::size_t hdrLen = 105 + std::string("SourceURL:https://example.com/\r\n").size();
    char hdrBuf[256];
    std::snprintf(hdrBuf, sizeof(hdrBuf),
                  "Version:0.9\r\n"
                  "StartHTML:%010llu\r\n"
                  "EndHTML:%010llu\r\n"
                  "StartFragment:%010llu\r\n"
                  "EndFragment:%010llu\r\n"
                  "SourceURL:https://example.com/\r\n",
                  static_cast<unsigned long long>(hdrLen),
                  static_cast<unsigned long long>(hdrLen + bodyPrefix.size() + innerNoMarker.size() +
                                                  bodySuffix.size()),
                  static_cast<unsigned long long>(hdrLen + bodyPrefix.size()),
                  static_cast<unsigned long long>(hdrLen + bodyPrefix.size() + innerNoMarker.size()));
    const std::string hdrPrefix(hdrBuf);
    CHECK(hdrPrefix.size() == hdrLen);
    const std::string noMarker = hdrPrefix + bodyPrefix + innerNoMarker + bodySuffix;
    CHECK(stripCfHtmlHeader(noMarker) == innerNoMarker);

    // 6. Plain HTML and plain text mentioning Version: are left untouched.
    CHECK(stripCfHtmlHeader("<meta charset='utf-8'><p>ok</p>") ==
          "<meta charset='utf-8'><p>ok</p>");
    CHECK(stripCfHtmlHeader("Version:1.0\nnot cf html") == "Version:1.0\nnot cf html");

    // 7. trimTrailingNuls cleans GlobalSize NUL padding on RTF buffers.
    Bytes rtf{'{', '\\', 'r', 't', 'f', '1', '}', 0, 0, 0};
    Bytes rtfClean = trimTrailingNuls(rtf);
    CHECK(rtfClean.size() == 7);
}

static void testClipboardEchoGuardAndLoopBreaker() {
    auto makeTextHtml = [](const std::string& text, const std::string& html) {
        std::map<std::string, Bytes> m;
        m["public.utf8-plain-text"] = Bytes(text.begin(), text.end());
        if (!html.empty()) m["public.html"] = Bytes(html.begin(), html.end());
        return m;
    };

    ClipboardEchoGuard guard;

    // 1. Own publication marker is always ignored.
    const auto fp1 = computeClipboardFingerprint(makeTextHtml("hello", "<b>hello</b>"));
    auto d = guard.evaluateLocalCapture(fp1, /*isOwnPublication=*/true, 1000);
    CHECK(d.ignore && !d.loopTripped);

    // 2. Genuine local copy is accepted; re-reading exact or CRLF-normalized copy is ignored.
    d = guard.evaluateLocalCapture(fp1, false, 1000);
    CHECK(!d.ignore && !d.loopTripped);
    guard.recordLocalCommitted(fp1, 1000);

    const auto fp1Crlf = computeClipboardFingerprint(makeTextHtml("hello\r\n", "<b>hello\r\n</b>"));
    const auto fp1Lf = computeClipboardFingerprint(makeTextHtml("hello\n", "<b>hello\n</b>"));
    CHECK(fp1Crlf.semanticHash == fp1Lf.semanticHash);
    CHECK(fp1Crlf.rawHash != fp1Lf.rawHash);

    d = guard.evaluateLocalCapture(fp1, false, 1250);
    CHECK(d.ignore && !d.loopTripped);

    // 3. Re-encoded PNG bounce (different PNG bytes, identical decoded pixel hash) is ignored
    //    on BOTH incoming remote apply AND local echo.
    std::map<std::string, Bytes> pngWin;
    pngWin["public.png"] = Bytes{0x89, 'P', 'N', 'G', 1, 2, 3, 4};
    std::map<std::string, Bytes> pngMacReencoded;
    pngMacReencoded["public.png"] = Bytes{0x89, 'P', 'N', 'G', 9, 8, 7, 6, 5};
    const Bytes sharedPixels(32, 0x42);

    const auto fpPngWin = computeClipboardFingerprint(pngWin, sharedPixels);
    const auto fpPngMac = computeClipboardFingerprint(pngMacReencoded, sharedPixels);
    CHECK(fpPngWin.rawHash != fpPngMac.rawHash);
    CHECK(fpPngWin.semanticHash == fpPngMac.semanticHash);

    d = guard.evaluateLocalCapture(fpPngWin, false, 2000);
    CHECK(!d.ignore);
    guard.recordLocalCommitted(fpPngWin, 2000);
    CHECK(guard.shouldIgnoreRemoteApply(fpPngMac));

    // Remote TIFF applied -> Windows read-back PNG with same pixel hash is ignored locally.
    std::map<std::string, Bytes> tiffMac;
    tiffMac["public.tiff"] = Bytes{'I', 'I', 42, 0, 1, 2};
    const Bytes otherPixels(32, 0x77);
    const auto fpTiffMac = computeClipboardFingerprint(tiffMac, otherPixels);
    const auto fpPngReadBack = computeClipboardFingerprint(pngWin, otherPixels);
    CHECK(!guard.shouldIgnoreRemoteApply(fpTiffMac));
    guard.recordRemoteApplied(fpTiffMac, fpPngReadBack, 3000);
    d = guard.evaluateLocalCapture(fpPngReadBack, false, 3200);
    CHECK(d.ignore && !d.loopTripped);

    // 4. Intentional A -> B -> A copy works normally (not blocked by A's earlier history).
    const auto fpA = computeClipboardFingerprint(makeTextHtml("alpha", ""));
    const auto fpB = computeClipboardFingerprint(makeTextHtml("beta", ""));
    d = guard.evaluateLocalCapture(fpA, false, 4000);
    CHECK(!d.ignore);
    guard.recordLocalCommitted(fpA, 4000);
    d = guard.evaluateLocalCapture(fpB, false, 4500);
    CHECK(!d.ignore);
    guard.recordLocalCommitted(fpB, 4500);
    d = guard.evaluateLocalCapture(fpA, false, 5000);
    CHECK(!d.ignore);
    guard.recordLocalCommitted(fpA, 5000);

    // 5. Plain-text -> Rich-text upgrade with same plain text is allowed (not falsely blocked).
    const auto fpARich = computeClipboardFingerprint(makeTextHtml("alpha", "<em>alpha</em>"));
    d = guard.evaluateLocalCapture(fpARich, false, 5500);
    CHECK(!d.ignore);
    guard.recordLocalCommitted(fpARich, 5500);

    // 6. Unknown external tool mutating HTML on every hop while plain text stays identical
    //    trips the loop circuit breaker on the 4th rapid capture and stays blocked until new copy.
    ClipboardEchoGuard loopGuard;
    for (int i = 0; i < 3; ++i) {
        const auto fpMut = computeClipboardFingerprint(
            makeTextHtml("bash -n scripts/build.sh",
                         "<div data-hop=\"" + std::to_string(i) + "\">bash -n scripts/build.sh</div>"));
        auto dec = loopGuard.evaluateLocalCapture(fpMut, false, 10000 + static_cast<std::uint64_t>(i) * 250);
        CHECK(!dec.ignore && !dec.loopTripped);
        loopGuard.recordLocalCommitted(fpMut, 10000 + static_cast<std::uint64_t>(i) * 250);
    }
    {
        const auto fpMut4 = computeClipboardFingerprint(
            makeTextHtml("bash -n scripts/build.sh",
                         "<div data-hop=\"3\">bash -n scripts/build.sh</div>"));
        auto dec4 = loopGuard.evaluateLocalCapture(fpMut4, false, 10750);
        CHECK(dec4.ignore && dec4.loopTripped);
    }
    {
        const auto fpMut5 = computeClipboardFingerprint(
            makeTextHtml("bash -n scripts/build.sh",
                         "<div data-hop=\"4\">bash -n scripts/build.sh</div>"));
        auto dec5 = loopGuard.evaluateLocalCapture(fpMut5, false, 11000);
        CHECK(dec5.ignore && !dec5.loopTripped);
    }
    // Copying genuinely different plain text immediately clears the circuit breaker.
    {
        const auto fpFresh = computeClipboardFingerprint(
            makeTextHtml("git status", "<code>git status</code>"));
        auto decFresh = loopGuard.evaluateLocalCapture(fpFresh, false, 11500);
        CHECK(!decFresh.ignore && !decFresh.loopTripped);
    }
}

static void testRemoteApplyGuard() {
    Bytes sequence;
    for (std::uint8_t value = 1; value <= 12; ++value) sequence.push_back(value);
    ImageShiftSignature base;
    base.width = 16;
    base.beforeShift = sha256(Bytes(sequence.begin(), sequence.end() - 3));
    base.afterShift = sha256(Bytes(sequence.begin(), sequence.end() - 6));
    auto image = [](const ImageShiftSignature& shift, std::uint8_t tag) {
        auto fingerprint = computeClipboardFingerprint({{"public.png", Bytes{0x89, 'P', 'N', 'G', tag}}});
        fingerprint.imageShift = shift;
        return fingerprint;
    };
    RemoteApplyGuard guard;
    guard.note(image(base, 1), 1000);
    CHECK(guard.shouldSuppress(image(base, 2), 1100));
    ImageShiftSignature next;
    next.width = 16;
    next.beforeShift = sha256(Bytes(sequence.begin() + 3, sequence.end() - 3));
    next.afterShift = base.beforeShift;
    CHECK(guard.shouldSuppress(image(next, 3), 1300));
    ImageShiftSignature unrelated;
    unrelated.width = 16;
    unrelated.beforeShift = sha256(Bytes{99, 98, 97, 96});
    unrelated.afterShift = sha256(Bytes{95, 94, 93, 92});
    CHECK(!guard.shouldSuppress(image(unrelated, 4), 5000));
    CHECK(guard.shouldSuppress(image(next, 5), 5000));
    ImageShiftSignature nextNext;
    nextNext.width = 16;
    nextNext.beforeShift = sha256(Bytes(sequence.begin() + 6, sequence.end() - 3));
    nextNext.afterShift = next.beforeShift;
    CHECK(guard.shouldSuppress(image(nextNext, 7), 5100));
    // A late re-encode is still the same remote item and must stay suppressed.
    CHECK(guard.shouldSuppress(image(next, 6), 12000));
    CHECK(guard.shouldSuppress(image(nextNext, 8), 60000));

    auto text = [](const std::string& value) {
        return computeClipboardFingerprint(
            {{"public.utf8-plain-text", Bytes(value.begin(), value.end())}});
    };
    guard.clear();
    guard.note(text("remote"), 1000);
    CHECK(guard.shouldSuppress(text("remote"), 1200));
    CHECK(!guard.shouldSuppress(text("local"), 1300));
    CHECK(guard.shouldSuppress(text("remote"), 12000));
}

static void testClipboardImageLoopBreakerAndSemanticDedupe() {
    auto imageFormats = [](std::uint8_t tag) {
        std::map<std::string, Bytes> m;
        m["public.png"] = Bytes{0x89, 'P', 'N', 'G', tag};
        return m;
    };

    {
        auto image = [&](int offset, bool edited) {
            Bytes bgra(16 * 8 * 4);
            for (int index = 0; index < 128; ++index) {
                const auto pixel = (7 - index / 16) * 16 + index % 16;
                bgra[pixel * 4] = static_cast<std::uint8_t>(index + offset);
                bgra[pixel * 4 + 3] = 255;
            }
            if (edited) bgra[50 * 4] = 250;
            auto fingerprint = computeClipboardFingerprint(imageFormats(offset + edited));
            fingerprint.imageShift = dibShiftSignature(bgra, 16, 8);
            return fingerprint;
        };
        ClipboardEchoGuard guard;
        const auto original = image(0, false);
        const auto shifted = image(3, false);
        guard.recordRemoteApplied(original, {}, 100);
        CHECK(guard.evaluateRemoteApply(shifted, 1300).ignore);
        CHECK(guard.evaluateLocalCapture(shifted, false, 1300).ignore);
        CHECK(guard.evaluateRemoteApply(image(6, false), 2400).ignore);
        CHECK(guard.evaluateRemoteApply(image(9, false), 3500).ignore);
        CHECK(!guard.evaluateRemoteApply(image(12, true), 3600).ignore);
        CHECK(!guard.evaluateRemoteApply(shifted, 9000).ignore);
    }

    // Screenshot tools and cross-device re-encoding change image bytes on every
    // hop while the visible content stays the same. Four image captures in the
    // burst window must trip the breaker even when every semantic hash differs.
    ClipboardEchoGuard guard;
    for (int i = 0; i < 3; ++i) {
        const auto fp = computeClipboardFingerprint(
            imageFormats(static_cast<std::uint8_t>(i)), Bytes{static_cast<std::uint8_t>(i)});
        const auto decision = guard.evaluateLocalCapture(fp, false, 10'000 + i * 250);
        CHECK(!decision.ignore && !decision.loopTripped);
        guard.recordLocalCommitted(fp, 10'000 + i * 250);
    }
    const auto fourth = computeClipboardFingerprint(imageFormats(4), Bytes{4});
    auto decision = guard.evaluateLocalCapture(fourth, false, 10'750);
    CHECK(decision.ignore && decision.loopTripped);
    const auto fifth = computeClipboardFingerprint(imageFormats(5), Bytes{5});
    decision = guard.evaluateLocalCapture(fifth, false, 11'000);
    CHECK(decision.ignore && !decision.loopTripped);

    // Remote applies run through the same guard before they are recorded.
    ClipboardEchoGuard remoteGuard;
    for (int i = 0; i < 3; ++i) {
        const auto fp = computeClipboardFingerprint(
            imageFormats(10 + i), Bytes{static_cast<std::uint8_t>(10 + i)});
        const auto remote = remoteGuard.evaluateRemoteApply(fp, 20'000 + i * 250);
        CHECK(!remote.ignore && !remote.loopTripped);
        remoteGuard.recordRemoteApplied(fp, {}, 20'000 + i * 250);
    }
    const auto remoteFourth =
        computeClipboardFingerprint(imageFormats(20), Bytes{20});
    const auto remoteDecision = remoteGuard.evaluateRemoteApply(remoteFourth, 20'750);
    CHECK(remoteDecision.ignore && remoteDecision.loopTripped);

    // A re-encoded PNG with the same decoded pixels reuses the recent history
    // item instead of adding another card; a later capture is a new item.
    const auto base = std::filesystem::temp_directory_path() /
                      ("dfw_clip_image_dedupe_" + uuidString(randomUuid()));
    std::filesystem::create_directories(base);
    {
        ClipboardHistoryStore store(base.string());
        const std::map<std::string, Bytes> pngA{{"public.png", Bytes{0x89, 'P', 'N', 'G', 1}}};
        const std::map<std::string, Bytes> pngB{{"public.png", Bytes{0x89, 'P', 'N', 'G', 2}}};
        const auto first = store.record(pngA, "本机", false, 30'000, "pixel-key");
        const auto second = store.record(pngB, "本机", false, 30'500, "pixel-key");
        CHECK(first && second && *first == *second);
        CHECK(store.items().size() == 1);
        const auto later = store.record(pngB, "本机", false, 41'000, "pixel-key");
        CHECK(later && *later != *second);
        CHECK(store.items().size() == 2);
    }
    std::error_code ec;
    std::filesystem::remove_all(base, ec);
}

static std::string lowerHex(std::span<const std::uint8_t> bytes) {
    static constexpr char digits[] = "0123456789abcdef";
    std::string out;
    out.reserve(bytes.size() * 2);
    for (auto b : bytes) {
        out.push_back(digits[b >> 4]);
        out.push_back(digits[b & 15]);
    }
    return out;
}

static void testClipboardCollectionSyncWireAndDigestVector() {
    std::string actorA(64, 'a');
    std::string actorB(64, 'b');
    std::string hash1(64, '1');
    std::string hash2(64, '2');

    SyncedClipboardList listBeta;
    listBeta.id = "list-beta";
    listBeta.name = "已删除";
    listBeta.position = 1;
    listBeta.createdAtMs = 1700000000000LL;
    listBeta.updatedAtMs = 1700000002000LL;
    listBeta.updatedBy = actorB;
    listBeta.deleted = true;

    SyncedClipboardList listAlpha;
    listAlpha.id = "list-alpha";
    listAlpha.name = "常用命令";
    listAlpha.position = 0;
    listAlpha.createdAtMs = 1700000000000LL;
    listAlpha.updatedAtMs = 1700000001000LL;
    listAlpha.updatedBy = actorA;
    listAlpha.deleted = false;

    SyncedClipboardEntry entry2;
    entry2.contentHash = hash2;
    entry2.favorite = false;
    entry2.favoriteUpdatedAtMs = 1700000006000LL;
    entry2.favoriteUpdatedBy = actorB;
    entry2.deletedAtMs = 1700000007000LL;
    entry2.deletedBy = actorB;
    entry2.lastUsedMs = 1700000005000LL;

    SyncedClipboardEntry entry1;
    entry1.contentHash = hash1;
    entry1.title = "构建脚本";
    entry1.titleUpdatedAtMs = 1700000004000LL;
    entry1.titleUpdatedBy = actorB;
    entry1.favorite = true;
    entry1.favoriteUpdatedAtMs = 1700000003000LL;
    entry1.favoriteUpdatedBy = actorA;
    entry1.lastUsedMs = 1700000003000LL;
    entry1.sourceAppID = "com.apple.Terminal";
    entry1.memberships.push_back(SyncedClipboardMembership{
        .listID = "list-alpha",
        .present = true,
        .position = 0,
        .updatedAtMs = 1700000005000LL,
        .updatedBy = actorA,
    });
    const Bytes helloBytes = {'h', 'e', 'l', 'l', 'o'};
    entry1.formats.push_back(SyncedClipboardFormat{
        .type = "public.utf8-plain-text",
        .byteCount = 5,
        .sha256 = lowerHex(sha256(helloBytes)),
    });
    entry1.inlinePayloads["public.utf8-plain-text"] = base64Encode(helloBytes);

    // Must match Swift ClipboardCollectionSyncCodec.digest byte-for-byte!
    const auto digest = computeClipboardCollectionsDigest({listBeta, listAlpha}, {entry2, entry1});
    CHECK(digest == "cd009f48dbc482596cb478f5e5afa2bae3864bc80c526730c8264483410f1126");

    std::vector<ClipboardCollectionSyncMessage> messages;
    {
        ClipboardCollectionSyncMessage m;
        m.kind = ClipboardCollectionMessageKind::summary;
        m.digest = digest;
        messages.push_back(m);
    }
    {
        ClipboardCollectionSyncMessage m;
        m.kind = ClipboardCollectionMessageKind::ack;
        m.digest = digest;
        messages.push_back(m);
    }
    {
        ClipboardCollectionSyncMessage m;
        m.kind = ClipboardCollectionMessageKind::request;
        m.round = "round-01";
        m.cursor = 0;
        messages.push_back(m);
    }
    {
        ClipboardCollectionSyncMessage m;
        m.kind = ClipboardCollectionMessageKind::page;
        m.round = "round-01";
        m.cursor = 0;
        m.nextCursor = 2;
        m.digest = digest;
        m.more = false;
        m.lists = {listAlpha, listBeta};
        m.entries = {entry1, entry2};
        messages.push_back(m);
    }
    {
        ClipboardCollectionSyncMessage m;
        m.kind = ClipboardCollectionMessageKind::unavailable;
        m.round = "round-01";
        messages.push_back(m);
    }
    {
        ClipboardCollectionSyncMessage m;
        m.kind = ClipboardCollectionMessageKind::blobRequest;
        m.contentHash = hash1;
        m.type = "public.png";
        m.offset = 65536;
        messages.push_back(m);
    }
    {
        const Bytes chunkBytes = {1, 2, 3, 4};
        ClipboardCollectionSyncMessage m;
        m.kind = ClipboardCollectionMessageKind::blobChunk;
        m.contentHash = hash1;
        m.type = "public.png";
        m.offset = 0;
        m.totalBytes = 4;
        m.sha256 = lowerHex(sha256(chunkBytes));
        m.data = chunkBytes;
        m.finalChunk = true;
        messages.push_back(m);
    }
    {
        ClipboardCollectionSyncMessage m;
        m.kind = ClipboardCollectionMessageKind::blobUnavailable;
        m.contentHash = hash1;
        m.type = "public.png";
        messages.push_back(m);
    }

    Binding binding;
    binding.session = randomUuid();
    binding.generation = 7;
    for (const auto& msg : messages) {
        const auto encoded = encodeClipboardCollectionSyncMessage(msg);
        const auto decoded = decodeClipboardCollectionSyncMessage(encoded);
        CHECK(decoded == msg);

        const auto controlBody = encodeControlClipboardCollections(binding, encoded);
        const auto env = decodeControl(controlBody);
        CHECK(env.tag == 17);
        CHECK(env.binding.session == binding.session);
        CHECK(env.binding.generation == binding.generation);
        CHECK(decodeClipboardCollectionSyncMessage(env.payload) == msg);
    }
}

static void testClipboardHistoryIgnoresOldIndex() {
    const auto dir = std::filesystem::temp_directory_path() / ("dfw_sqlite_only_" + uuidString(randomUuid()));
    const auto history = dir / "history";
    const auto index = history / "index.json";
    const auto blob = history / "blobs" / "old.txt";
    std::filesystem::create_directories(blob.parent_path());
    const std::string oldIndex = R"json({"schema":1,"lists":[{"id":"work","name":"work"}],
        "items":[{"id":"old","kind":"text","favorite":true,"textBlobFile":"old.txt"}]})json";
    std::ofstream(index, std::ios::binary) << oldIndex;
    std::ofstream(blob, std::ios::binary) << "old";

    const Bytes payload = {'n', 'e', 'w'};
    const std::map<std::string, Bytes> formats{{"public.utf8-plain-text", payload}};
    // An unavailable SQLite store must not fall back to a JSON index.
    std::filesystem::create_directory(history / "history.sqlite");
    {
        ClipboardHistoryStore blocked(dir.string());
        blocked.load();
        CHECK(blocked.items().empty() && blocked.lists().empty());
        CHECK(!blocked.record(formats, "local", false, 1000));
    }
    std::filesystem::remove(history / "history.sqlite");
    {
        ClipboardHistoryStore fresh(dir.string());
        fresh.load();
        CHECK(std::filesystem::is_regular_file(history / "history.sqlite"));
        CHECK(fresh.items().empty() && fresh.lists().empty());
        CHECK(fresh.record(formats, "local", false, 1000));
    }
    {
        ClipboardHistoryStore reopened(dir.string());
        reopened.load();
        CHECK(reopened.items().size() == 1 && reopened.lists().empty());
        if (reopened.items().size() == 1) {
            const auto& item = reopened.items().front();
            CHECK(reopened.loadText(item.id) == "new");
            ClipboardOffer expectedOffer;
            expectedOffer.representations.push_back(ClipboardRepresentation{
                .type = "public.utf8-plain-text",
                .byteCount = static_cast<std::uint32_t>(payload.size()),
                .sha256 = sha256(payload),
            });
            CHECK(item.contentHashHex == lowerHex(computeClipboardContentHash(expectedOffer)));
        }
    }
    const auto read = [](const auto& path) {
        std::ifstream input(path, std::ios::binary);
        return std::string(std::istreambuf_iterator<char>(input), {});
    };
    CHECK(read(index) == oldIndex);
    CHECK(read(blob) == "old");
    std::error_code ec;
    std::filesystem::remove_all(dir, ec);
}

static void testClipboardHistoryCollectionSyncBatchDelete() {
    const auto base = std::filesystem::temp_directory_path() / ("dfw_col_sync_" + uuidString(randomUuid()));
    const auto dirA = (base / "winA").string();
    const auto dirB = (base / "winB").string();
    std::filesystem::create_directories(base);

    auto makeText = [](const std::string& s) {
        return std::map<std::string, Bytes>{
            {"public.utf8-plain-text", Bytes(s.begin(), s.end())},
        };
    };

    // Test batch delete (unprotected vs protected) + renameList + offline LWW collection sync + large blob chunks.
    {
        ClipboardHistoryStore winA(dirA);
        ClipboardHistoryStore winB(dirB);
        winA.setSyncActorId(std::string(64, 'a'));
        winB.setSyncActorId(std::string(64, 'b'));
        winA.load();
        winB.load();

        const auto idRegular1 = winA.record(makeText("plain-1"), "本机", false, 1700000001000ULL);
        const auto idRegular2 = winA.record(makeText("plain-2"), "本机", false, 1700000002000ULL);
        const auto idFav = winA.record(makeText("favorite-note"), "本机", false, 1700000003000ULL);
        CHECK(idRegular1 && idRegular2 && idFav);
        CHECK(winA.toggleFavorite(*idFav, 1700000004000ULL));

        // Batch delete without includeProtected deletes unprotected items only and preserves favorite.
        CHECK(winA.deleteItems({*idRegular1, *idFav}, false, 1700000005000ULL) == 1);
        CHECK(winA.items().size() == 2);  // idRegular2 + idFav

        // Create list, rename it, and add a 150 KiB PNG blob (> 64 KiB inline threshold).
        const auto listA = winA.createList("草稿列表", 1700000006000ULL);
        CHECK(winA.renameList(listA, "设计图片", 1700000007000ULL));

        Bytes bigPng(150 * 1024);
        for (std::size_t i = 0; i < bigPng.size(); ++i) {
            bigPng[i] = static_cast<std::uint8_t>((i * 29 + 11) & 0xFF);
        }
        const auto idBigImg = winA.record({{"public.png", bigPng}}, "本机", false, 1700000008000ULL);
        CHECK(idBigImg.has_value());
        CHECK(winA.toggleItemInList(*idBigImg, listA, 1700000009000ULL));

        // Offline side B has its own list and favorite item.
        const auto idWorkB = winB.record(makeText("work-item"), "本机", false, 1700000010000ULL);
        CHECK(idWorkB.has_value());
        const auto listB = winB.createListWithItem("工作", *idWorkB, 1700000011000ULL);
        CHECK(!listB.empty());

        // Exchange snapshots via paginated messages.
        const auto snapA = winA.exportCollectionSyncSnapshot(true);
        const auto snapB = winB.exportCollectionSyncSnapshot(true);
        CHECK(snapA.entries.size() == 2);  // idRegular2 excluded!
        CHECK(snapB.entries.size() == 1);

        const auto pageA = ClipboardHistoryStore::buildCollectionSyncPage(snapA, "r1", 0);
        const auto pageB = ClipboardHistoryStore::buildCollectionSyncPage(snapB, "r2", 0);
        CHECK(!pageA.more && !pageB.more);

        const auto outB = winB.mergeCollectionSync(pageA.lists, pageA.entries, "WinA", 1700000012000ULL);
        const auto outA = winA.mergeCollectionSync(pageB.lists, pageB.entries, "WinB", 1700000012000ULL);
        CHECK(outB.changed && outA.changed);
        CHECK(winA.collectionSyncDigest() == winB.collectionSyncDigest());
        CHECK(winB.items().size() == 3);  // work-item + favorite-note + bigImg (plain-2 excluded)
        CHECK(winB.lists().size() == 2);
        CHECK(outB.missingBlobs.size() == 1);
        CHECK(outB.missingBlobs[0].type == "public.png");
        CHECK(outB.missingBlobs[0].byteCount == static_cast<std::int64_t>(bigPng.size()));

        // Chunked pull of the 150 KiB PNG blob from winA -> winB.
        const auto& target = outB.missingBlobs[0];
        Bytes assembled;
        std::uint32_t offset = 0;
        int chunks = 0;
        while (true) {
            auto chunk = winA.readCollectionBlobChunk(target.contentHash, target.type, offset);
            CHECK(chunk.has_value());
            if (!chunk) break;
            append(assembled, chunk->data);
            ++chunks;
            if (chunk->finalChunk) break;
            offset = static_cast<std::uint32_t>(assembled.size());
        }
        CHECK(chunks == 3);
        CHECK(assembled == bigPng);

        // Tampered blob must fail commit.
        Bytes tampered = assembled;
        tampered[0] ^= 0xFF;
        CHECK(!winB.commitCollectionBlob(target.contentHash, target.type, target.sha256, tampered));
        CHECK(winB.commitCollectionBlob(target.contentHash, target.type, target.sha256, assembled));
        CHECK(winB.missingCollectionBlobs().empty());

        // Verify winB can load the exact 150 KiB PNG from local store.
        std::string syncedImgIdB;
        for (const auto& item : winB.items()) {
            if (item.contentHashHex == target.contentHash) syncedImgIdB = item.id;
        }
        CHECK(!syncedImgIdB.empty());
        auto loaded = winB.loadFormats(syncedImgIdB);
        CHECK(loaded.has_value() && loaded->contains("public.png") && (*loaded)["public.png"] == bigPng);

        // Confirmed deletion of protected item + list deletion on winB syncs back to winA.
        CHECK(winB.deleteItems({syncedImgIdB}, true, 1700000020000ULL) == 1);
        CHECK(winB.deleteList(listA, 1700000021000ULL));
        const auto snapB2 = winB.exportCollectionSyncSnapshot(true);
        const auto outA2 = winA.mergeCollectionSync(snapB2.lists, snapB2.entries, "WinB", 1700000022000ULL);
        CHECK(outA2.changed);
        CHECK(winA.collectionSyncDigest() == winB.collectionSyncDigest());
        CHECK(winA.lists().size() == 1 && winA.lists()[0].id == listB);
    }

    std::error_code ec;
    std::filesystem::remove_all(base, ec);
}

namespace {

std::uint32_t testCrc32(const std::uint8_t* data, std::size_t len) {
    std::uint32_t crc = 0xFFFFFFFFu;
    for (std::size_t i = 0; i < len; ++i) {
        crc ^= data[i];
        for (int b = 0; b < 8; ++b) {
            crc = (crc & 1u) ? (0xEDB88320u ^ (crc >> 1)) : (crc >> 1);
        }
    }
    return crc ^ 0xFFFFFFFFu;
}

std::uint32_t testLoadBE32(const std::uint8_t* p) {
    return (static_cast<std::uint32_t>(p[0]) << 24) |
           (static_cast<std::uint32_t>(p[1]) << 16) |
           (static_cast<std::uint32_t>(p[2]) << 8) | static_cast<std::uint32_t>(p[3]);
}

void testAppendBE32(Bytes& out, std::uint32_t v) {
    out.push_back(static_cast<std::uint8_t>((v >> 24) & 0xFFu));
    out.push_back(static_cast<std::uint8_t>((v >> 16) & 0xFFu));
    out.push_back(static_cast<std::uint8_t>((v >> 8) & 0xFFu));
    out.push_back(static_cast<std::uint8_t>(v & 0xFFu));
}

bool verifyPngChunksAndGeometry(const Bytes& png, std::uint32_t expectedWidth,
                                std::uint32_t expectedHeight) {
    std::uint32_t w = 0, h = 0;
    if (!isValidPngHeader(png, png.size(), &w, &h)) return false;
    if (w != expectedWidth || h != expectedHeight) return false;
    std::size_t pos = 8;
    bool sawIhdr = false;
    bool sawIdat = false;
    bool sawIend = false;
    while (pos + 12 <= png.size()) {
        const std::uint32_t len = testLoadBE32(png.data() + pos);
        if (pos + 12u + len > png.size()) return false;
        const std::uint8_t* typePtr = png.data() + pos + 4;
        const std::uint32_t expectedCrc = testLoadBE32(png.data() + pos + 8u + len);
        const std::uint32_t actualCrc = testCrc32(typePtr, 4u + len);
        if (expectedCrc != actualCrc) return false;
        if (std::memcmp(typePtr, "IHDR", 4) == 0) sawIhdr = true;
        else if (std::memcmp(typePtr, "IDAT", 4) == 0) sawIdat = true;
        else if (std::memcmp(typePtr, "IEND", 4) == 0) {
            sawIend = true;
            pos += 12u + len;
            break;
        }
        pos += 12u + len;
    }
    return sawIhdr && sawIdat && sawIend && pos == png.size();
}

// Builds a structurally valid PNG with exact dimensions and exact total byte size
// (using an ancillary tEXt chunk to pad up to targetSize when targetSize > minimal PNG).
Bytes buildSizedValidPng(std::uint32_t width, std::uint32_t height, std::size_t targetSize) {
    Bytes out;
    out.reserve(targetSize);
    static constexpr std::uint8_t kSig[8] = {0x89, 'P', 'N', 'G', 0x0D, 0x0A, 0x1A, 0x0A};
    out.insert(out.end(), kSig, kSig + 8);
    auto appendChunk = [&](const char type[4], const std::uint8_t* data, std::size_t len) {
        testAppendBE32(out, static_cast<std::uint32_t>(len));
        const std::size_t typePos = out.size();
        out.insert(out.end(), type, type + 4);
        if (len > 0 && data) out.insert(out.end(), data, data + len);
        testAppendBE32(out, testCrc32(out.data() + typePos, 4u + len));
    };

    Bytes ihdr;
    testAppendBE32(ihdr, width);
    testAppendBE32(ihdr, height);
    ihdr.push_back(8);  // bit depth
    ihdr.push_back(6);  // RGBA
    ihdr.push_back(0);
    ihdr.push_back(0);
    ihdr.push_back(0);
    appendChunk("IHDR", ihdr.data(), ihdr.size());

    // Minimal IDAT placeholder + optional tEXt padding so total length equals targetSize exactly.
    const std::size_t iendSize = 12;
    const std::size_t idatOverhead = 12;
    const Bytes idatPayload = {0x78, 0x01, 0x03, 0x00, 0x00, 0x00, 0x00, 0x01};
    const std::size_t baseSize = out.size() + idatOverhead + idatPayload.size() + iendSize;
    if (targetSize >= baseSize + 12u) {
        const std::size_t textDataLen = targetSize - baseSize - 12u;
        Bytes textData(textDataLen, static_cast<std::uint8_t>('A'));
        if (textDataLen >= 5) {
            textData[0] = 'P';
            textData[1] = 'a';
            textData[2] = 'd';
            textData[3] = 0;
        }
        appendChunk("tEXt", textData.data(), textData.size());
    }
    appendChunk("IDAT", idatPayload.data(), idatPayload.size());
    appendChunk("IEND", nullptr, 0);
    return out;
}

// Builds a Windows DIB (BITMAPINFOHEADER=40 or BITMAPV5HEADER=124) with BI_RGB (0)
// or BI_BITFIELDS (3), 24bpp or 32bpp, bottom-up or top-down.
Bytes buildTestDib(std::uint32_t width, std::uint32_t height, std::uint32_t headerSize,
                   std::uint32_t compression, bool topDown, std::uint16_t bpp,
                   std::uint32_t aMask = 0xFF000000u, std::uint8_t alphaValue = 255u) {
    const bool append12ByteMasks = (headerSize == 40u && compression == 3u);
    const std::size_t pixelOffset = headerSize + (append12ByteMasks ? 12u : 0u);
    const std::size_t stride = ((static_cast<std::size_t>(width) * bpp + 31u) / 32u) * 4u;
    const std::size_t pixelBytes = stride * height;
    Bytes dib(pixelOffset + pixelBytes, 0);

    auto writeLE16 = [&](std::size_t off, std::uint16_t v) {
        dib[off + 0] = static_cast<std::uint8_t>(v & 0xFFu);
        dib[off + 1] = static_cast<std::uint8_t>((v >> 8) & 0xFFu);
    };
    auto writeLE32 = [&](std::size_t off, std::uint32_t v) {
        dib[off + 0] = static_cast<std::uint8_t>(v & 0xFFu);
        dib[off + 1] = static_cast<std::uint8_t>((v >> 8) & 0xFFu);
        dib[off + 2] = static_cast<std::uint8_t>((v >> 16) & 0xFFu);
        dib[off + 3] = static_cast<std::uint8_t>((v >> 24) & 0xFFu);
    };

    writeLE32(0, headerSize);
    writeLE32(4, width);
    const std::int32_t signedHeight =
        topDown ? -static_cast<std::int32_t>(height) : static_cast<std::int32_t>(height);
    writeLE32(8, static_cast<std::uint32_t>(signedHeight));
    writeLE16(12, 1);
    writeLE16(14, bpp);
    writeLE32(16, compression);
    writeLE32(20, static_cast<std::uint32_t>(pixelBytes));
    if (compression == 3u) {
        writeLE32(40, 0x00FF0000u);  // R mask
        writeLE32(44, 0x0000FF00u);  // G mask
        writeLE32(48, 0x000000FFu);  // B mask
        if (headerSize >= 56u) {
            writeLE32(52, aMask);
        }
    }

    // Fill with a horizontal gradient + flat spans so encoding stays compact while
    // exercising row flip, channel ordering, and alpha handling.
    std::uint8_t* pixels = dib.data() + pixelOffset;
    for (std::uint32_t y = 0; y < height; ++y) {
        std::uint8_t* row = pixels + static_cast<std::size_t>(y) * stride;
        const std::uint8_t gVal = static_cast<std::uint8_t>(y & 0xFFu);
        const std::uint8_t bVal = static_cast<std::uint8_t>((y >> 3) & 0xFFu);
        if (bpp == 32) {
            for (std::uint32_t x = 0; x < width; ++x) {
                row[x * 4u + 0] = bVal;
                row[x * 4u + 1] = gVal;
                row[x * 4u + 2] = static_cast<std::uint8_t>((x >> 4) & 0xFFu);
                row[x * 4u + 3] = alphaValue;
            }
        } else {
            for (std::uint32_t x = 0; x < width; ++x) {
                row[x * 3u + 0] = bVal;
                row[x * 3u + 1] = gVal;
                row[x * 3u + 2] = static_cast<std::uint8_t>((x >> 4) & 0xFFu);
            }
        }
    }
    return dib;
}

class MockClipboardPlatform final : public Platform {
  public:
    explicit MockClipboardPlatform(std::string dir) : dir_(std::move(dir)) {}
    int wakeRequests = 0;
    bool desktopAvailable = true;
    void requestDisplayWake() override { ++wakeRequests; }
    bool inputDesktopAvailable() override { return desktopAvailable; }

    std::vector<DisplayDescriptor> displays() override { return {}; }
    bool clipboardMayHaveChanged() override {
        if (!useNotifications) return true;
        return std::exchange(pendingNotification, false);
    }
    std::uint64_t clipboardSerial() override {
        ++serialReads;
        return serial;
    }
    ClipboardReadResult readClipboard() override {
        ++readCalls;
        if (onRead) return onRead();
        return {};
    }
    bool writeClipboard(const std::map<std::string, Bytes>& formats) override {
        return writeClipboard(formats, false);
    }
    bool writeClipboard(const std::map<std::string, Bytes>& formats, bool concealed) override {
        if (onWriteConcealed) onWriteConcealed(formats, concealed);
        if (onWrite) onWrite(formats);
        return true;
    }
    Bytes imagePixelHash(const Bytes& imageBytes, ImageShiftSignature*) override {
        ++imageFingerprintCalls;
        return sha256(imageBytes);
    }
    void applyInput(const InjectionBatch&) override {}
    void releaseInput() override {}
    std::string dataDirectory() override { return dir_; }
    void log(const std::string& line) override { logs.push_back(line); }

    std::atomic_uint64_t serial = 1;
    bool useNotifications = false;
    bool pendingNotification = false;
    int serialReads = 0;
    int readCalls = 0;
    std::atomic_int imageFingerprintCalls = 0;
    std::function<ClipboardReadResult()> onRead;
    std::function<void(const std::map<std::string, Bytes>&)> onWrite;
    std::function<void(const std::map<std::string, Bytes>&, bool)> onWriteConcealed;
    std::vector<std::string> logs;

  private:
    std::string dir_;
};

}  // namespace

static void testEngineConcealedClipboardSyncWithoutHistory() {
    using namespace std::chrono_literals;
    const auto base =
        std::filesystem::temp_directory_path() / ("dfw_clip_concealed_" + uuidString(randomUuid()));
    std::filesystem::create_directories(base);
    const std::string inlineSecret = "1password-inline-secret";
    const std::string largeSecret(24 * 1024, 'S');
    const std::string normalText = "regular-public-clipboard";

    struct ReceivedWrite {
        std::string text;
        bool concealed = false;
    };
    std::mutex writesMutex;
    std::vector<ReceivedWrite> writes;

    MockClipboardPlatform sender((base / "sender").string());
    MockClipboardPlatform receiver((base / "receiver").string());

    sender.onRead = [&]() {
        const auto current = sender.serial.load();
        if (current == 2) {
            return ClipboardReadResult{
                .status = ClipboardReadStatus::ok,
                .snapshot = {.serial = 2,
                             .formats = {{"public.utf8-plain-text", Bytes(inlineSecret.begin(), inlineSecret.end())}},
                             .isConcealed = true},
            };
        }
        if (current == 3) {
            return ClipboardReadResult{
                .status = ClipboardReadStatus::ok,
                .snapshot = {.serial = 3,
                             .formats = {{"public.utf8-plain-text", Bytes(largeSecret.begin(), largeSecret.end())}},
                             .isConcealed = true},
            };
        }
        if (current == 4) {
            return ClipboardReadResult{
                .status = ClipboardReadStatus::ok,
                .snapshot = {.serial = 4,
                             .formats = {{"public.utf8-plain-text", Bytes(normalText.begin(), normalText.end())}},
                             .isConcealed = false},
            };
        }
        return ClipboardReadResult{};
    };
    receiver.onWriteConcealed = [&](const std::map<std::string, Bytes>& formats, bool concealed) {
        const auto it = formats.find("public.utf8-plain-text");
        if (it == formats.end()) return;
        std::lock_guard lock(writesMutex);
        writes.push_back({std::string(it->second.begin(), it->second.end()), concealed});
    };

    const auto waitFor = [](const auto& predicate) {
        const auto deadline = std::chrono::steady_clock::now() + 5s;
        while (!predicate()) {
            if (std::chrono::steady_clock::now() >= deadline) return false;
            std::this_thread::sleep_for(10ms);
        }
        return true;
    };
    const auto historyCount = [](const Engine& engine) -> std::size_t {
        auto parsed = Json::parse(engine.historyJson());
        if (!parsed || !parsed->find("items")) return 999;
        return parsed->find("items")->asArray().size();
    };

    const auto run = [&] {
        Engine outgoing(sender, sender.dataDirectory());
        Engine incoming(receiver, receiver.dataDirectory());
        outgoing.start();
        incoming.start();
        incoming.post({.kind = EngineCommand::Kind::startPairingWindow});
        std::uint16_t pairingPort = 0;
        const bool pairingOpened = waitFor([&] {
            pairingPort = incoming.snapshot().pairingListenPort;
            return pairingPort != 0;
        });
        CHECK(pairingOpened);
        if (!pairingOpened) return;
        outgoing.post({.kind = EngineCommand::Kind::pair, .host = "127.0.0.1", .port = pairingPort});
        std::optional<PendingPairRequest> request;
        const bool pairingRequested = waitFor([&] {
            request = incoming.snapshot().pendingPairRequest;
            return request.has_value();
        });
        CHECK(pairingRequested);
        if (!pairingRequested) return;
        incoming.post({.kind = EngineCommand::Kind::approvePairing, .auxText = request->contextHex});
        const bool connected =
            waitFor([&] { return outgoing.snapshot().connected && incoming.snapshot().connected; });
        CHECK(connected);
        if (!connected) return;

        // 1. Inline concealed password transfers with concealed=true and zero history on both peers.
        sender.serial = 2;
        CHECK(waitFor([&] {
            std::lock_guard lock(writesMutex);
            return writes.size() == 1;
        }));
        {
            std::lock_guard lock(writesMutex);
            CHECK(writes.size() == 1);
            if (writes.size() == 1) {
                CHECK(writes[0].text == inlineSecret);
                CHECK(writes[0].concealed);
            }
        }
        CHECK(historyCount(outgoing) == 0);
        CHECK(historyCount(incoming) == 0);

        // 2. Non-inline (>16 KiB) concealed payload transfers over main pull/chunk with zero history.
        sender.serial = 3;
        CHECK(waitFor([&] {
            std::lock_guard lock(writesMutex);
            return writes.size() == 2;
        }));
        {
            std::lock_guard lock(writesMutex);
            CHECK(writes.size() == 2);
            if (writes.size() == 2) {
                CHECK(writes[1].text == largeSecret);
                CHECK(writes[1].concealed);
            }
        }
        CHECK(historyCount(outgoing) == 0);
        CHECK(historyCount(incoming) == 0);

        // 3. Regular clipboard item still records history on both peers and writes with concealed=false.
        sender.serial = 4;
        CHECK(waitFor([&] {
            std::lock_guard lock(writesMutex);
            return writes.size() == 3;
        }));
        {
            std::lock_guard lock(writesMutex);
            CHECK(writes.size() == 3);
            if (writes.size() == 3) {
                CHECK(writes[2].text == normalText);
                CHECK(!writes[2].concealed);
            }
        }
        CHECK(historyCount(outgoing) == 1);
        CHECK(historyCount(incoming) == 1);
    };
    run();
    std::filesystem::remove_all(base);
}

static void testEngineReusesAutomaticClipboardFingerprint() {
    using namespace std::chrono_literals;
    const auto base =
        std::filesystem::temp_directory_path() / ("dfw_clip_send_" + uuidString(randomUuid()));
    const Bytes image = buildSizedValidPng(1280, 720, 4096);
    std::atomic_bool receivedImage = false;
    MockClipboardPlatform sender((base / "sender").string());
    MockClipboardPlatform receiver((base / "receiver").string());
    sender.onRead = [&]() {
        if (sender.serial.load() != 2) return ClipboardReadResult{};
        return ClipboardReadResult{
            .status = ClipboardReadStatus::ok,
            .snapshot = {.serial = 2, .formats = {{"public.png", image}}},
        };
    };
    receiver.onWrite = [&](const auto& formats) {
        const auto found = formats.find("public.png");
        if (found != formats.end() && found->second == image) receivedImage = true;
    };
    const auto waitFor = [](const auto& predicate) {
        const auto deadline = std::chrono::steady_clock::now() + 5s;
        while (!predicate()) {
            if (std::chrono::steady_clock::now() >= deadline) return false;
            std::this_thread::sleep_for(10ms);
        }
        return true;
    };
    const auto run = [&] {
        Engine outgoing(sender, sender.dataDirectory());
        Engine incoming(receiver, receiver.dataDirectory());
        outgoing.start();
        incoming.start();
        incoming.post({.kind = EngineCommand::Kind::startPairingWindow});
        std::uint16_t pairingPort = 0;
        const bool pairingOpened = waitFor([&] {
            pairingPort = incoming.snapshot().pairingListenPort;
            return pairingPort != 0;
        });
        CHECK(pairingOpened);
        if (!pairingOpened) return;
        outgoing.post({.kind = EngineCommand::Kind::pair, .host = "127.0.0.1", .port = pairingPort});
        std::optional<PendingPairRequest> request;
        const bool pairingRequested = waitFor([&] {
            request = incoming.snapshot().pendingPairRequest;
            return request.has_value();
        });
        CHECK(pairingRequested);
        if (!pairingRequested) return;
        incoming.post({.kind = EngineCommand::Kind::approvePairing, .auxText = request->contextHex});
        const bool connected = waitFor([&] { return outgoing.snapshot().connected && incoming.snapshot().connected; });
        CHECK(connected);
        if (!connected) return;

        sender.serial = 2;
        CHECK(waitFor([&] { return receivedImage.load(); }));
        std::printf("automatic clipboard image fingerprints: %d\n", sender.imageFingerprintCalls.load());
        CHECK(sender.imageFingerprintCalls == 1);
    };
    run();
    std::filesystem::remove_all(base);
}

static void testEngineClipboardBusyRetryAndLimits() {
    const auto base =
        std::filesystem::temp_directory_path() / ("dfw_clip_retry_" + uuidString(randomUuid()));
    std::filesystem::create_directories(base);

    MockClipboardPlatform platform(base.string());
    Engine engine(platform, base.string());

    // Initial serial = 1 (empty), establishes baseline.
    platform.serial = 1;
    platform.onRead = []() {
        ClipboardReadResult r;
        r.status = ClipboardReadStatus::empty;
        return r;
    };
    engine.stepClipboardPollForTest(1000);
    CHECK(platform.readCalls == 1);

    // With a native listener active, idle ticks never query the system clipboard.
    platform.useNotifications = true;
    engine.stepClipboardPollForTest(1200);
    CHECK(platform.serialReads == 1 && platform.readCalls == 1);

    // A single notification starts capture. A busy clipboard retries without a second notification.
    platform.pendingNotification = true;
    const Bytes smallShot = buildSizedValidPng(1280, 720, 4096);
    platform.serial = 2;
    int serial2Attempts = 0;
    platform.onRead = [&]() {
        ++serial2Attempts;
        ClipboardReadResult r;
        if (serial2Attempts == 1) {
            r.status = ClipboardReadStatus::openFailed;
            r.diagnostic = "OpenClipboard 失败 (err=5)";
            return r;
        }
        r.status = ClipboardReadStatus::ok;
        r.snapshot.serial = 2;
        r.snapshot.formats["public.png"] = smallShot;
        r.captureSummary = "格式=PNG (" + std::to_string(smallShot.size()) + " bytes)";
        return r;
    };

    engine.stepClipboardPollForTest(1400);
    CHECK(serial2Attempts == 1);
    auto jsonAfterBusy = Json::parse(engine.historyJson());
    CHECK(jsonAfterBusy && jsonAfterBusy->find("items")->asArray().empty());

    // The next tick retries the same serial even though no new notification arrived.
    engine.stepClipboardPollForTest(1600);
    CHECK(serial2Attempts == 2);
    auto jsonAfterRetry = Json::parse(engine.historyJson());
    CHECK(jsonAfterRetry && jsonAfterRetry->find("items")->asArray().size() == 1);
    if (jsonAfterRetry && jsonAfterRetry->find("items")->asArray().size() == 1) {
        const auto& item = jsonAfterRetry->find("items")->asArray()[0];
        CHECK(item.find("kind")->asString() == "image");
        CHECK(item.find("imageWidth")->asInt() == 1280);
        CHECK(item.find("imageHeight")->asInt() == 720);
    }

    // A duplicate notification for the same serial must not read the contents again.
    platform.pendingNotification = true;
    engine.stepClipboardPollForTest(1800);
    CHECK(platform.serialReads == 4 && serial2Attempts == 2);
    platform.useNotifications = false;

    bool sawBusyLog = false;
    bool sawRecoveredLog = false;
    bool sawCapturedSummary = false;
    for (const auto& line : platform.logs) {
        if (line.find("暂时被其他程序占用") != std::string::npos &&
            line.find("serial=2") != std::string::npos)
            sawBusyLog = true;
        if (line.find("补读成功") != std::string::npos &&
            line.find("serial=2") != std::string::npos)
            sawRecoveredLog = true;
        if (line.find("剪贴板已入库") != std::string::npos &&
            line.find("PNG (4096 bytes)") != std::string::npos)
            sawCapturedSummary = true;
    }
    CHECK(sawBusyLog && sawRecoveredLog && sawCapturedSummary);

    // 2. Retry ceiling boundary: persistently locked clipboard (serial=3) stops at max attempts
    //    without spamming logs or wedging subsequent clipboard changes.
    platform.logs.clear();
    platform.serial = 3;
    int serial3Attempts = 0;
    platform.onRead = [&]() {
        ++serial3Attempts;
        ClipboardReadResult r;
        r.status = ClipboardReadStatus::openFailed;
        r.diagnostic = "OpenClipboard 失败 (err=5)";
        return r;
    };
    std::uint64_t t = 2000;
    for (std::uint32_t i = 0; i < Engine::clipboardOpenMaxAttempts + 5; ++i) {
        engine.stepClipboardPollForTest(t);
        t += 200;
    }
    CHECK(serial3Attempts == static_cast<int>(Engine::clipboardOpenMaxAttempts));
    int firstBusyLogs = 0;
    int abandonLogs = 0;
    for (const auto& line : platform.logs) {
        if (line.find("暂时被其他程序占用") != std::string::npos) ++firstBusyLogs;
        if (line.find("放弃本次变更") != std::string::npos &&
            line.find("serial=3") != std::string::npos)
            ++abandonLogs;
    }
    CHECK(firstBusyLogs == 1);
    CHECK(abandonLogs == 1);

    // New serial=4 still captures normally after serial=3 hit the ceiling.
    platform.serial = 4;
    platform.onRead = []() {
        ClipboardReadResult r;
        r.status = ClipboardReadStatus::ok;
        r.snapshot.serial = 4;
        const std::string text = "recovered-after-busy-cap";
        r.snapshot.formats["public.utf8-plain-text"] = Bytes(text.begin(), text.end());
        r.captureSummary = "格式=public.utf8-plain-text (24 bytes)";
        return r;
    };
    engine.stepClipboardPollForTest(t);
    t += 200;
    auto jsonAfter4 = Json::parse(engine.historyJson());
    CHECK(jsonAfter4 && jsonAfter4->find("items")->asArray().size() == 2);

    // 3. Clean empty clipboard (serial=5) is NOT retried as busy, and logs diagnostic.
    platform.logs.clear();
    platform.serial = 5;
    int serial5Calls = 0;
    platform.onRead = [&]() {
        ++serial5Calls;
        ClipboardReadResult r;
        r.status = ClipboardReadStatus::empty;
        r.diagnostic = "CF_DIBV5 解码不支持 (1024 bytes): test";
        return r;
    };
    engine.stepClipboardPollForTest(t);
    t += 200;
    engine.stepClipboardPollForTest(t);
    t += 200;
    CHECK(serial5Calls == 1);
    bool sawEmptyDiag = false;
    for (const auto& line : platform.logs) {
        if (line.find("CF_DIBV5 解码不支持") != std::string::npos) sawEmptyDiag = true;
    }
    CHECK(sawEmptyDiag);

    // 4. Encoded PNG exceeding unified 160 MiB cap is skipped by history store with clear log.
    platform.logs.clear();
    platform.serial = 6;
    platform.onRead = []() {
        ClipboardReadResult r;
        r.status = ClipboardReadStatus::ok;
        r.snapshot.serial = 6;
        r.snapshot.formats["public.png"] = Bytes(kClipboardHistoryMaxBlobBytes + 1u, 0x5Au);
        return r;
    };
    engine.stepClipboardPollForTest(t);
    auto jsonAfterOversize = Json::parse(engine.historyJson());
    CHECK(jsonAfterOversize && jsonAfterOversize->find("items")->asArray().size() == 2);
    bool sawHistoryCapLog = false;
    for (const auto& line : platform.logs) {
        if (line.find("public.png") != std::string::npos &&
            line.find("超过历史记录") != std::string::npos &&
            line.find("160.0 MiB") != std::string::npos) {
            sawHistoryCapLog = true;
        }
    }
    CHECK(sawHistoryCapLog);

    std::error_code ec;
    std::filesystem::remove_all(base, ec);
}

static void testClipboard5KRealWorldScenariosAndDibToPng() {
    CHECK(kClipboardMaxImageBytes == 160u * 1024u * 1024u);
    CHECK(kClipboardMaxRawDibBytes == 160u * 1024u * 1024u);
    CHECK(kClipboardMaxRawPngBytes == 160u * 1024u * 1024u);
    CHECK(kClipboardHistoryMaxBlobBytes == 160u * 1024u * 1024u);
    CHECK(kClipboardMaxImagePixels == 64ULL * 1024ULL * 1024ULL);

    const auto base =
        std::filesystem::temp_directory_path() / ("dfw_clip_5k_" + uuidString(randomUuid()));
    std::filesystem::create_directories(base);

    // Scenario 1 (Windows 5K real-world measurement): High-detail 5K full-screen screenshot
    // PNG = 50,425,259 B (~48.1 MiB) + DIBV5 = 58,982,536 B (~56.25 MiB).
    // Must use PNG path directly (never re-encoding DIB) and persist cleanly into history.
    {
        constexpr std::size_t kMeasured5KHighDetailPngBytes = 50425259u;
        constexpr std::size_t kMeasured5KDibV5Bytes = 58982536u;
        const Bytes highDetailPng = buildSizedValidPng(5120, 2880, kMeasured5KHighDetailPngBytes);
        CHECK(highDetailPng.size() == kMeasured5KHighDetailPngBytes);
        CHECK(verifyPngChunksAndGeometry(highDetailPng, 5120, 2880));

        int dibV5Reads = 0;
        int dibReads = 0;
        ClipboardImageFormatSource pngSrc{
            .available = true,
            .rawSize = highDetailPng.size(),
            .readBytes = [&]() { return highDetailPng; },
        };
        ClipboardImageFormatSource dibV5Src{
            .available = true,
            .rawSize = kMeasured5KDibV5Bytes,
            .readBytes = [&]() {
                ++dibV5Reads;
                return Bytes{};
            },
        };
        ClipboardImageFormatSource dibSrc{
            .available = true,
            .rawSize = kMeasured5KDibV5Bytes,
            .readBytes = [&]() {
                ++dibReads;
                return Bytes{};
            },
        };
        auto resolved = resolveClipboardImage(pngSrc, dibV5Src, dibSrc);
        CHECK(resolved.sourceFormat == "PNG");
        CHECK(!resolved.reencodedFromDib);
        CHECK(resolved.rawBytes == kMeasured5KHighDetailPngBytes);
        CHECK(resolved.png.size() == kMeasured5KHighDetailPngBytes);
        CHECK(dibV5Reads == 0 && dibReads == 0);

        MockClipboardPlatform platform((base / "s1").string());
        Engine engine(platform, (base / "s1").string());
        platform.serial = 10;
        platform.onRead = [&]() {
            ClipboardReadResult r;
            r.status = ClipboardReadStatus::ok;
            r.snapshot.serial = 10;
            r.snapshot.formats["public.png"] = resolved.png;
            r.captureSummary = "格式=PNG (" + std::to_string(resolved.png.size()) + " bytes / " +
                               formatByteSizeMiB(resolved.png.size()) + ")";
            return r;
        };
        engine.stepClipboardPollForTest(1000);

        auto parsed = Json::parse(engine.historyJson());
        CHECK(parsed && parsed->find("items")->asArray().size() == 1);
        if (parsed && parsed->find("items")->asArray().size() == 1) {
            const auto& item = parsed->find("items")->asArray()[0];
            CHECK(item.find("kind")->asString() == "image");
            CHECK(item.find("imageWidth")->asInt() == 5120);
            CHECK(item.find("imageHeight")->asInt() == 2880);
            CHECK(item.find("byteCount")->asInt() ==
                  static_cast<std::int64_t>(kMeasured5KHighDetailPngBytes));
        }
        ClipboardHistoryStore reload((base / "s1").string());
        reload.load();
        CHECK(reload.items().size() == 1);
        if (reload.items().size() == 1) {
            auto loaded = reload.loadFormats(reload.items()[0].id);
            CHECK(loaded.has_value() && loaded->contains("public.png") &&
                  (*loaded)["public.png"].size() == kMeasured5KHighDetailPngBytes);
        }
    }

    // Scenario 2 (Windows 5K real-world measurement): Solid-color 5K full-screen screenshot
    // Small PNG (~64 KiB) + 56 MiB DIB -> MUST take PNG path (zero DIB reads/re-encodes) and persist.
    {
        constexpr std::size_t kSolid5KPngBytes = 65536u;
        constexpr std::size_t kMeasured5KDibV5Bytes = 58982536u;
        const Bytes solidPng = buildSizedValidPng(5120, 2880, kSolid5KPngBytes);
        CHECK(solidPng.size() == kSolid5KPngBytes);

        int dibV5Reads = 0;
        int dibReads = 0;
        auto resolved = resolveClipboardImage(
            ClipboardImageFormatSource{
                .available = true,
                .rawSize = solidPng.size(),
                .readBytes = [&]() { return solidPng; },
            },
            ClipboardImageFormatSource{
                .available = true,
                .rawSize = kMeasured5KDibV5Bytes,
                .readBytes = [&]() {
                    ++dibV5Reads;
                    return Bytes{};
                },
            },
            ClipboardImageFormatSource{
                .available = true,
                .rawSize = kMeasured5KDibV5Bytes,
                .readBytes = [&]() {
                    ++dibReads;
                    return Bytes{};
                },
            });
        CHECK(resolved.sourceFormat == "PNG");
        CHECK(!resolved.reencodedFromDib);
        CHECK(resolved.png.size() == kSolid5KPngBytes);
        CHECK(dibV5Reads == 0 && dibReads == 0);

        ClipboardHistoryStore store((base / "s2").string());
        store.load();
        auto id = store.record({{"public.png", resolved.png}}, "本机", false, 1700000001000ULL);
        CHECK(id.has_value());
        CHECK(store.items().size() == 1);
        if (store.items().size() == 1) {
            CHECK(store.items()[0].imageWidth == 5120);
            CHECK(store.items()[0].imageHeight == 2880);
            CHECK(store.items()[0].byteCount == kSolid5KPngBytes);
        }
    }

    // Scenario 3a: 4K 33 MB+ BI_BITFIELDS BITMAPV5HEADER DIB (3840x2160x4 = 33,177,600 B + 124B)
    // with oversized PNG (>160 MiB) -> falls back to CF_DIBV5, decodes BI_BITFIELDS, encodes valid PNG, persists.
    {
        const Bytes dib4k = buildTestDib(3840, 2160, /*headerSize=*/124, /*BI_BITFIELDS=*/3,
                                         /*topDown=*/false, /*bpp=*/32, /*aMask=*/0xFF000000u,
                                         /*alphaValue=*/0u);
        CHECK(dib4k.size() == 124u + 3840u * 2160u * 4u);  // 33,177,724 B (> old 16 MiB cap)

        auto resolved = resolveClipboardImage(
            ClipboardImageFormatSource{
                .available = true,
                .rawSize = kClipboardMaxRawPngBytes + 1024u,  // oversized PNG forces fallback
            },
            ClipboardImageFormatSource{
                .available = true,
                .rawSize = dib4k.size(),
                .readBytes = [&]() { return dib4k; },
            },
            ClipboardImageFormatSource{.available = false});
        CHECK(resolved.sourceFormat == "CF_DIBV5");
        CHECK(resolved.reencodedFromDib);
        CHECK(!resolved.png.empty());
        CHECK(resolved.png.size() < 16u * 1024u * 1024u);
        CHECK(verifyPngChunksAndGeometry(resolved.png, 3840, 2160));
        CHECK(!resolved.diagnostics.empty());

        ClipboardHistoryStore store((base / "s3a").string());
        store.load();
        auto id = store.record({{"public.png", resolved.png}}, "本机", false, 1700000002000ULL);
        CHECK(id.has_value());
        CHECK(store.items().size() == 1);
        if (store.items().size() == 1) {
            CHECK(store.items()[0].imageWidth == 3840);
            CHECK(store.items()[0].imageHeight == 2160);
        }
    }

    // Scenario 3b: Corrupted PNG + unsupported CF_DIBV5 (BI_JPEG=4) -> falls back to CF_DIB
    // with BITMAPINFOHEADER (40B) + 12B BI_BITFIELDS masks (partial screenshot 1280x720, top-down).
    {
        const Bytes badPng = {'N', 'O', 'T', '_', 'A', '_', 'P', 'N', 'G'};
        Bytes unsupportedV5 = buildTestDib(16, 16, 124, /*BI_RGB=*/0, false, 32);
        // Patch biCompression to BI_JPEG (4).
        unsupportedV5[16] = 4;

        const Bytes partialBitfieldsDib =
            buildTestDib(1280, 720, /*headerSize=*/40, /*BI_BITFIELDS=*/3, /*topDown=*/true,
                         /*bpp=*/32, /*aMask=*/0u, /*alphaValue=*/0u);
        CHECK(partialBitfieldsDib.size() == 40u + 12u + 1280u * 720u * 4u);

        auto resolved = resolveClipboardImage(
            ClipboardImageFormatSource{
                .available = true,
                .rawSize = badPng.size(),
                .readBytes = [&]() { return badPng; },
            },
            ClipboardImageFormatSource{
                .available = true,
                .rawSize = unsupportedV5.size(),
                .readBytes = [&]() { return unsupportedV5; },
            },
            ClipboardImageFormatSource{
                .available = true,
                .rawSize = partialBitfieldsDib.size(),
                .readBytes = [&]() { return partialBitfieldsDib; },
            });
        CHECK(resolved.sourceFormat == "CF_DIB");
        CHECK(resolved.reencodedFromDib);
        CHECK(verifyPngChunksAndGeometry(resolved.png, 1280, 720));
        bool sawPngFail = false;
        bool sawV5Fail = false;
        bool sawFallbackOk = false;
        for (const auto& d : resolved.diagnostics) {
            if (d.find("PNG 校验失败") != std::string::npos) sawPngFail = true;
            if (d.find("CF_DIBV5") != std::string::npos) sawV5Fail = true;
            if (d.find("已回退使用 CF_DIB") != std::string::npos) sawFallbackOk = true;
        }
        CHECK(sawPngFail && sawV5Fail && sawFallbackOk);

        // Verify odd-width 24bpp BI_RGB stride padding and opaque alpha normalization.
        const Bytes dib24 = buildTestDib(13, 9, 40, /*BI_RGB=*/0, false, 24);
        auto decoded24 = decodeDibToBgra(dib24);
        CHECK(decoded24.has_value() && decoded24->width == 13 && decoded24->height == 9);
        if (decoded24) {
            CHECK(decoded24->bgra.size() == 13u * 9u * 4u);
            CHECK(decoded24->bgra[3] == 255u);
        }
        // Verify all-zero 32bpp alpha becomes opaque 255, while real non-zero alpha is preserved.
        const Bytes dibZeroAlpha = buildTestDib(4, 4, 124, 3, true, 32, 0xFF000000u, 0u);
        auto decOpaque = decodeDibToBgra(dibZeroAlpha);
        CHECK(decOpaque.has_value() && decOpaque->bgra[3] == 255u);
        Bytes dibSemiAlpha = buildTestDib(4, 4, 124, 3, true, 32, 0xFF000000u, 0u);
        dibSemiAlpha[124u + 3u] = 128u;  // pixel (0,0) has alpha=128, pixel (1,0) stays 0
        auto decSemi = decodeDibToBgra(dibSemiAlpha);
        CHECK(decSemi.has_value() && decSemi->bgra[3] == 128u && decSemi->bgra[7] == 0u);
    }

    // Scenario 3c: 8K full-screen DIB (7680x4320x4 = 132,710,400 B ~126.6 MiB) succeeds under 160 MiB,
    // while > 160 MiB DIB is cleanly rejected.
    {
        const Bytes dib8k = buildTestDib(7680, 4320, 124, /*BI_BITFIELDS=*/3, false, 32);
        CHECK(dib8k.size() == 124u + 7680u * 4320u * 4u);
        std::string err8k;
        const Bytes png8k = convertDibToPng(dib8k, &err8k);
        CHECK(!png8k.empty());
        CHECK(verifyPngChunksAndGeometry(png8k, 7680, 4320));

        std::string overErr;
        CHECK(!isSupportedDibHeader(
            std::span<const std::uint8_t>(dib8k.data(), 128u), kClipboardMaxRawDibBytes + 1u,
            &overErr));
        CHECK(overErr.find("160.0 MiB") != std::string::npos);
    }

    std::error_code ec;
    std::filesystem::remove_all(base, ec);
}

static void testPhase5PerfRegressions() {
    // 1. Mux Channel::data low-watermark windowUpdate coalescing + cursor consume
    {
        Mux mux(true);
        const auto dataId = mux.open(Channel::data, Bytes{'D', 'F', '2'});
        CHECK(mux.nextFrame(0)->operation == Operation::open);
        Frame accept{Channel::data, Operation::open, dataId, {1}};
        storeLE32(accept.payload, Mux::defaultWindow);
        mux.receive(accept, 0);

        // Deliver two 8 KiB chunks (16 KiB < defaultWindow / 4 = 32 KiB): should coalesce!
        const Bytes block8k(8 * 1024, 0x5a);
        mux.receive(Frame{Channel::data, Operation::data, dataId, block8k}, 1);
        mux.receive(Frame{Channel::data, Operation::data, dataId, block8k}, 2);
        auto c1 = mux.consume(dataId, 4 * 1024);
        CHECK(c1.size() == 4 * 1024);
        CHECK(!mux.nextFrame(2).has_value());
        auto c2 = mux.consume(dataId, 12 * 1024);
        CHECK(c2.size() == 12 * 1024);
        CHECK(!mux.nextFrame(2).has_value());

        // Deliver another 16 KiB -> total consumed reaches 32 KiB (25%): emits single coalesced update.
        const Bytes block16k(16 * 1024, 0x7b);
        mux.receive(Frame{Channel::data, Operation::data, dataId, block16k}, 3);
        auto c3 = mux.consume(dataId, 16 * 1024);
        CHECK(c3.size() == 16 * 1024);
        auto wu = mux.nextFrame(3);
        CHECK(wu.has_value() && wu->operation == Operation::windowUpdate);
        if (wu && wu->payload.size() == 4) {
            CHECK(loadLE32(wu->payload.data()) == 32 * 1024);
        }
        CHECK(!mux.nextFrame(3).has_value());
    }

    // 2. FileTransfer sliding window receiver (out-of-order delivery) & immediate sender pump
    {
        const auto dir = std::filesystem::temp_directory_path() /
                         ("dfw-p5-xfer-" + uuidString(randomUuid()));
        std::filesystem::create_directories(dir);
        struct Cleanup {
            std::filesystem::path p;
            ~Cleanup() { std::error_code ec; std::filesystem::remove_all(p, ec); }
        } cleanup{dir};

        const auto srcPath = dir / "payload.bin";
        const auto dstPath = dir / "received.bin";
        Bytes payload(100 * 1024);  // 7 chunks (6 * 16 KiB + 4 KiB)
        for (std::size_t i = 0; i < payload.size(); ++i) {
            payload[i] = static_cast<std::uint8_t>((i * 37u + 13u) & 0xFFu);
        }
        {
            std::ofstream out(srcPath, std::ios::binary);
            out.write(reinterpret_cast<const char*>(payload.data()),
                      static_cast<std::streamsize>(payload.size()));
        }

        Bytes offerControl;
        std::vector<Bytes> senderOutputs;
        FileTransfer sender({
            .sendControl = [&](const Bytes& b) { offerControl = b; return true; },
            .openData = [&](const Bytes&) -> std::optional<std::uint32_t> { return 9; },
            .sendData = [&](std::uint32_t, const Bytes& b) { senderOutputs.push_back(b); return true; },
            .finishData = [](std::uint32_t) {},
            .resetData = [](std::uint32_t) {},
            .canWrite = [](std::uint32_t, std::size_t) { return true; },
            .sendBulkSignal = [](const Bytes&) { return true; },
        });
        const Binding binding{randomUuid(), 42};
        sender.connect(binding);
        CHECK(sender.send(srcPath));
        sender.tick(nowMs());
        CHECK(sender.snapshot().phase == FileTransferPhase::waitingForPeer);

        // Verify immediate sender pump on onBulk (without waiting for tick)
        const auto manifest = Json::parse(std::string(offerControl.begin() + 9, offerControl.end()));
        CHECK(manifest.has_value());
        if (manifest) {
            const auto tid = parseUuid(manifest->find("transferID")->asString()).value();
            const auto mhash = base64Decode(manifest->find("sha256")->asString()).value();
            const auto req = randomUuid();
            Bytes priming;
            append(priming, std::string_view{"DF2FILE1"});
            priming.push_back(1);
            append(priming, tid);
            append(priming, mhash);
            append(priming, req);
            storeLE32(priming, 0);
            storeLE64(priming, 0);
            sender.onBulk(priming);
            CHECK(senderOutputs.size() == 1);
            CHECK(senderOutputs[0] == testFileRecord(2, req, 0, std::span(payload).first(16384)));
        }

        // Verify sliding window receiver issues multiple pulls on accept() and handles out-of-order chunks
        Bytes recvHeader;
        std::vector<Bytes> recvPulls;
        bool recvFinished = false;
        FileTransfer receiver({
            .sendControl = [](const Bytes&) { return true; },
            .openData = [&](const Bytes& h) -> std::optional<std::uint32_t> { recvHeader = h; return 11; },
            .sendData = [&](std::uint32_t, const Bytes& b) { recvPulls.push_back(b); return true; },
            .finishData = [&](std::uint32_t) { recvFinished = true; },
            .resetData = [](std::uint32_t) {},
            .canWrite = [](std::uint32_t, std::size_t) { return true; },
            .sendBulkSignal = [](const Bytes&) { return true; },
        });
        receiver.connect(binding);
        receiver.onControl(offerControl);
        CHECK(receiver.accept(dstPath));
        // 7 chunks total < window(24), so all 7 pulls should be issued immediately!
        CHECK(recvPulls.size() == 7);
        Reader hdrReader(std::span<const std::uint8_t>(recvHeader).subspan(82));
        const auto recvReq = hdrReader.uuid();

        // Deliver chunks out of order: 2, 1, 0, 4, 3, 6, 5
        const std::uint64_t order[] = {2, 1, 0, 4, 3, 6, 5};
        for (auto idx : order) {
            const std::size_t off = static_cast<std::size_t>(idx * 16384);
            const std::size_t len = std::min<std::size_t>(16384, payload.size() - off);
            receiver.onData(11, testFileRecord(2, recvReq, idx, std::span(payload).subspan(off, len)));
        }
        CHECK(recvFinished && receiver.snapshot().phase == FileTransferPhase::completed);
        std::ifstream saved(dstPath, std::ios::binary);
        const Bytes readBack(std::istreambuf_iterator<char>(saved), {});
        CHECK(readBack == payload);
    }

    // 3. ClipboardHistoryStore cached collectionSyncDigest, streaming blob chunk, and single-format commit
    {
        const auto base = std::filesystem::temp_directory_path() /
                          ("dfw-p5-col-" + uuidString(randomUuid()));
        std::filesystem::create_directories(base);
        struct Cleanup {
            std::filesystem::path p;
            ~Cleanup() { std::error_code ec; std::filesystem::remove_all(p, ec); }
        } cleanup{base};

        ClipboardHistoryStore storeA((base / "a").string());
        ClipboardHistoryStore storeB((base / "b").string());
        storeA.setSyncActorId("actor-a");
        storeB.setSyncActorId("actor-b");
        storeA.load();
        storeB.load();

        Bytes bigBlob(300 * 1024);  // 5 chunks at 64 KiB
        for (std::size_t i = 0; i < bigBlob.size(); ++i) {
            bigBlob[i] = static_cast<std::uint8_t>((i * 17u + 5u) & 0xFFu);
        }
        const Bytes textBytes{'h', 'e', 'l', 'l', 'o', ' ', 'w', 'o', 'r', 'l', 'd'};
        auto itemId = storeA.record(
            {{"public.png", bigBlob}, {"public.utf8-plain-text", textBytes}},
            "local", false, 10000);
        CHECK(itemId.has_value());
        CHECK(storeA.toggleFavorite(*itemId, 10001));

        const auto d1 = storeA.collectionSyncDigest();
        const auto d2 = storeA.collectionSyncDigest();
        const auto snap = storeA.exportCollectionSyncSnapshot(true);
        CHECK(!d1.empty() && d1 == d2 && d1 == snap.digest);

        const auto page = ClipboardHistoryStore::buildCollectionSyncPage(snap, "r-p5", 0);
        CHECK(page.entries.size() == 1);
        const auto mergeRes = storeB.mergeCollectionSync(page.lists, page.entries, "PeerA", 10002);
        CHECK(mergeRes.changed);
        CHECK(mergeRes.missingBlobs.size() == 2);
        CHECK(storeB.collectionSyncDigest() == d1);

        // Stream every missing blob chunk-by-chunk and commit individually without clobbering siblings.
        for (const auto& target : mergeRes.missingBlobs) {
            Bytes assembled;
            std::uint32_t offset = 0;
            int chunks = 0;
            while (true) {
                auto chunk = storeA.readCollectionBlobChunk(target.contentHash, target.type, offset);
                CHECK(chunk.has_value());
                if (!chunk) break;
                CHECK(chunk->sha256 == target.sha256);
                assembled.insert(assembled.end(), chunk->data.begin(), chunk->data.end());
                offset += static_cast<std::uint32_t>(chunk->data.size());
                ++chunks;
                if (chunk->finalChunk) break;
            }
            if (target.type == "public.png") CHECK(chunks == 5);
            CHECK(storeB.commitCollectionBlob(target.contentHash, target.type, target.sha256, assembled));
        }
        CHECK(storeB.missingCollectionBlobs().empty());
        CHECK(!storeB.items().empty());
        auto loaded = storeB.loadFormats(storeB.items().front().id);
        CHECK(loaded.has_value());
        if (loaded) {
            CHECK(loaded->at("public.png") == bigBlob);
            CHECK(loaded->at("public.utf8-plain-text") == textBytes);
        }
    }
}

static InputPacket trackpadTransition(TrackpadEvent event) {
    InputPacket packet;
    packet.binding.session.fill(7);
    packet.binding.generation = 1;
    packet.leaseId.fill(9);
    packet.reliableKind = ReliableKind::transition;
    packet.controlSequence = 2;
    packet.finalSample.epoch = 1;
    packet.nextEpoch = 2;
    packet.semantic.kind = SemanticKind::trackpad;
    packet.semantic.trackpad = event;
    return packet;
}

static std::vector<std::uint16_t> keyDowns(const std::vector<InjectionEvent>& events) {
    std::vector<std::uint16_t> usages;
    for (const auto& event : events)
        if (event.kind == InjectionEvent::Kind::keyDown) usages.push_back(event.control.usage);
    return usages;
}

static void testTrackpadGestureWireAndWindowsActions() {
    // Same tail bytes as InputWireTests.trackpadSemanticBytesMatchTheWindowsVector.
    const auto magnify = trackpadTransition({TrackpadKind::magnify, 2, 0.5});
    const auto encoded = encodeInputPacket(magnify);
    const Bytes tail{0x06, 0x07, 0x02, 0, 0, 0, 0, 0, 0, 0xE0, 0x3F};
    CHECK(encoded.size() > tail.size() &&
          std::equal(tail.begin(), tail.end(), encoded.end() - static_cast<std::ptrdiff_t>(tail.size())));
    // encodeInputPacket adds the 4-byte stream length prefix; decode takes the body.
    const auto decoded = decodeInputPacket(std::span(encoded).subspan(4), false, magnify.binding, magnify.leaseId);
    CHECK(decoded && decoded->semantic.kind == SemanticKind::trackpad &&
          decoded->semantic.trackpad.kind == TrackpadKind::magnify && decoded->semantic.trackpad.value == 0.5);

    for (TrackpadEvent bad : {TrackpadEvent{TrackpadKind::swipe, 5, 0}, TrackpadEvent{TrackpadKind::spread, 1, 0},
                              TrackpadEvent{TrackpadKind::magnify, 2, 11}, TrackpadEvent{TrackpadKind::scrollPhase, 1, 1},
                              TrackpadEvent{static_cast<TrackpadKind>(9), 0, 0}}) {
        bool threw = false;
        try { encodeInputPacket(trackpadTransition(bad)); } catch (const WireError&) { threw = true; }
        CHECK(threw);
        // A forged packet with the same bytes is rejected on decode too.
        auto forged = encodeInputPacket(magnify);
        forged[forged.size() - 10] = static_cast<std::uint8_t>(bad.kind);
        forged[forged.size() - 9] = bad.argument;
        std::memcpy(forged.data() + forged.size() - 8, &bad.value, 8);
        bool rejected = false;
        try { rejected = !decodeInputPacket(std::span(forged).subspan(4), false, magnify.binding, magnify.leaseId); }
        catch (const WireError&) { rejected = true; }
        CHECK(rejected);
    }

    std::set<InputControl> held;
    double zoom = 0;
    CHECK((keyDowns(trackpadInjections({TrackpadKind::swipe, 1, 0}, held, zoom)) ==
           std::vector<std::uint16_t>{227, 224, 79}));
    CHECK((keyDowns(trackpadInjections({TrackpadKind::swipe, 3, 0}, held, zoom)) == std::vector<std::uint16_t>{227, 43}));
    CHECK((keyDowns(trackpadInjections({TrackpadKind::pinch, 0, 0}, held, zoom)) == std::vector<std::uint16_t>{227}));
    CHECK(trackpadInjections({TrackpadKind::threeFingerTap, 0, 0}, held, zoom).empty());
    CHECK(trackpadInjections({TrackpadKind::scrollPhase, 1, 0}, held, zoom).empty());
    const auto chord = trackpadInjections({TrackpadKind::swipeFromRightEdge, 0, 0}, held, zoom);
    CHECK(chord.size() == 4 && chord[2].kind == InjectionEvent::Kind::keyUp && chord[2].control.usage == 17 &&
          chord[3].control.usage == 227);

    // Pinch: below one notch nothing, then Ctrl+wheel; a held Ctrl is left alone.
    CHECK(trackpadInjections({TrackpadKind::magnify, 1, 0.1}, held, zoom).empty());
    const auto zoomIn = trackpadInjections({TrackpadKind::magnify, 2, 0.45}, held, zoom);
    CHECK(zoomIn.size() == 3 && zoomIn[1].kind == InjectionEvent::Kind::scrollDiscrete && zoomIn[1].y == 2);
    held.insert(InputControl::key(7, 224));
    const auto zoomOut = trackpadInjections({TrackpadKind::magnify, 1, -0.3}, held, zoom);
    CHECK(zoomOut.size() == 1 && zoomOut[0].y == -1);
    CHECK(keyDowns(trackpadInjections({TrackpadKind::swipe, 1, 0}, held, zoom)) == (std::vector<std::uint16_t>{227, 79}));
}

static void testBulkRateAndBudget() {
    using Rate = BulkRateController;
    Rate controller;
    CHECK(controller.rate(std::nullopt, false) == Rate::unlimited);
    CHECK(controller.rate(std::nullopt, true) == Rate::initialRealtime);
    CHECK(controller.rate(200, true) == Rate::slowLinkRate);
    // RTT 不涨：每个新样本 ×1.5，直到 2 GiB/s 上限。
    controller.observe(5, 1, true);
    CHECK(controller.realtimeRate == Rate::initialRealtime + Rate::initialRealtime / 2);
    controller.observe(5, 1, true);  // 同一样本重复读取不叠加
    CHECK(controller.realtimeRate == Rate::initialRealtime + Rate::initialRealtime / 2);
    for (std::uint64_t sample = 2; sample < 40; ++sample) controller.observe(5, sample, true);
    CHECK(controller.realtimeRate == Rate::realtimeCeiling);
    // RTT 比基线高 12 ms 以上：减半，直到下限。
    std::uint64_t sample = 100;
    controller.observe(40, ++sample, true);
    CHECK(controller.realtimeRate == Rate::realtimeCeiling / 2);
    for (int i = 0; i < 20; ++i) controller.observe(40, ++sample, true);
    CHECK(controller.realtimeRate == Rate::minimumRealtime);
    // 介于两者之间（基线 +3..+12 ms）保持不动；非实时流量只记基线不调速。
    const auto held = controller.realtimeRate;
    controller.observe(5 + 8, ++sample, true);
    CHECK(controller.realtimeRate == held);
    controller.observe(5 + 40, ++sample, false);
    CHECK(controller.realtimeRate == held);

    BulkSendBudget budget;
    constexpr std::uint64_t rate = 64ULL * 1024 * 1024;
    CHECK(budget.admit(1024 * 1024, 0, rate) == 0);  // 初始突发额度 2 MiB
    CHECK(budget.admit(1024 * 1024, 0, rate) == 0);
    const auto wait = budget.admit(1024 * 1024, 0, rate);
    CHECK(wait >= 15 && wait <= 17);                 // 1 MiB / 64 MiB/s ≈ 16 ms
    CHECK(budget.admit(1024 * 1024, wait, rate) == 0);
    // 不限速时一个 1 MiB 分块始终能发（额度上限 ≥ 2 MiB）。
    BulkSendBudget unlimited;
    for (std::uint64_t now = 0; now < 50; ++now)
        CHECK(unlimited.admit(1024 * 1024 + 38, now, Rate::unlimited) == 0);
}

namespace {
struct LinkSide {
    std::deque<Bytes> bulkOut;
    std::vector<Bytes> controlOut;
    bool ready = true;
    bool large = true;
    int ensureCalls = 0;
};

FileTransferCallbacks linkCallbacks(LinkSide& side) {
    return FileTransferCallbacks{
        .sendControl = [&](const Bytes& bytes) { side.controlOut.push_back(bytes); return true; },
        .openData = [](const Bytes&) -> std::optional<std::uint32_t> { CHECK(false); return std::nullopt; },
        .sendData = [](std::uint32_t, const Bytes&) { CHECK(false); return false; },
        .finishData = [](std::uint32_t) { CHECK(false); },
        .resetData = [](std::uint32_t) {},
        .canWrite = [](std::uint32_t, std::size_t) { return true; },
        .sendBulkSignal = [](const Bytes&) { return true; },
        .linkNegotiated = [] { return true; },
        .largeChunks = [&] { return side.large; },
        .bulkReady = [&] { return side.ready; },
        .ensureBulk = [&] { ++side.ensureCalls; },
        .sendBulk = [&](const Bytes& payload) {
            if (!side.ready) return false;
            side.bulkOut.push_back(payload);
            return true;
        },
        .reserveBulk = [&](std::size_t) { return side.ready; },
    };
}

// 把双方排队的 Bulk 消息和主连接控制消息互相投递，直到都没有新消息。返回投递的 Bulk 消息数。
int pumpLink(FileTransfer& a, LinkSide& sa, FileTransfer& b, LinkSide& sb, std::size_t& controlA, std::size_t& controlB,
             std::size_t stopAfterChunks = 0, int* chunkCount = nullptr) {
    int delivered = 0;
    for (int round = 0; round < 10000; ++round) {
        bool progress = false;
        while (controlA < sa.controlOut.size()) { b.onControl(sa.controlOut[controlA++]); progress = true; }
        while (controlB < sb.controlOut.size()) { a.onControl(sb.controlOut[controlB++]); progress = true; }
        while (!sa.bulkOut.empty()) {
            auto message = std::move(sa.bulkOut.front());
            sa.bulkOut.pop_front();
            if (message.size() > 8 && message[8] == 2 && chunkCount) {
                ++*chunkCount;
                if (stopAfterChunks && static_cast<std::size_t>(*chunkCount) > stopAfterChunks) return delivered;
            }
            b.onBulk(message); ++delivered; progress = true;
        }
        while (!sb.bulkOut.empty()) {
            auto message = std::move(sb.bulkOut.front());
            sb.bulkOut.pop_front();
            a.onBulk(message); ++delivered; progress = true;
        }
        a.tick(nowMs()); b.tick(nowMs());
        if (!progress) break;
    }
    return delivered;
}
}  // namespace

static void testTransferBatchDownloads() {
    const auto dir = std::filesystem::temp_directory_path() / ("dfw-batch-" + uuidString(randomUuid()));
    std::filesystem::create_directory(dir);
    struct Cleanup { std::filesystem::path path; ~Cleanup() { std::error_code ec; std::filesystem::remove_all(path, ec); } } cleanup{dir};
    std::ofstream(dir / "a.txt") << "existing";
    const Binding binding{randomUuid(), 1};
    const Uuid id = randomUuid();
    Bytes canonical; append(canonical, std::string_view{"DF2FILES1\0", 10}); append(canonical, id);
    storeLE64(canonical, transferChunkLarge); storeLE64(canonical, 4);
    Json::Array entries;
    auto entry = [&](std::string name, bool folder, std::string text) {
        canonical.push_back(folder ? 1 : 2); storeLE64(canonical, name.size()); append(canonical, name); storeLE64(canonical, text.size());
        Json::Object item{{"kind", folder ? 1 : 2}, {"path", name}, {"byteCount", static_cast<int>(text.size())}};
        if (!folder) { auto hash = sha256(Bytes(text.begin(), text.end())); append(canonical, hash); item["sha256"] = base64Encode(hash); }
        entries.emplace_back(std::move(item));
    };
    entry("a.txt", false, "first"); entry("b", true, ""); entry("b/empty", true, ""); entry("b/file", false, "second");
    Bytes offer; append(offer, std::string_view("DF2XFER1")); offer.push_back(1);
    append(offer, Json(Json::Object{{"version",2}, {"transferID", uuidString(id)}, {"chunkBytes", static_cast<int>(transferChunkLarge)},
        {"sha256",base64Encode(sha256(canonical))}, {"entries", std::move(entries)}}).dump());
    LinkSide side; FileTransfer transfer(linkCallbacks(side)); transfer.connect(binding);
    transfer.onControl(offer, true);
    CHECK(transfer.snapshot().phase == FileTransferPhase::idle && side.controlOut.back().back() == 2);
    transfer.onControl(offer);
    CHECK(transfer.snapshot().phase == FileTransferPhase::offered && transfer.acceptToDownloads(dir));
    for (auto [index, text] : {std::pair{0u, "first"}, std::pair{3u, "second"}}) {
        CHECK(!side.bulkOut.empty()); if (side.bulkOut.empty()) return;
        auto pull = side.bulkOut.back(); side.bulkOut.clear(); CHECK(pull.size() == 85); if (pull.size() != 85) return;
        CHECK(loadLE32(pull.data() + 73) == index);
        Bytes chunk(pull.begin(), pull.begin()+9); chunk[8] = 2;
        append(chunk, std::span(pull).subspan(57,16)); storeLE64(chunk, 0); append(chunk, std::string_view(text)); transfer.onBulk(chunk);
    }
    auto read = [](const auto& path) { std::ifstream input(path); return std::string(std::istreambuf_iterator<char>(input), {}); };
    CHECK(transfer.snapshot().phase == FileTransferPhase::completed && side.controlOut.back().back() == 4);
    CHECK(read(dir / "a.txt") == "existing" && read(dir / "a (2).txt") == "first");
    CHECK(read(dir / "b" / "file") == "second" && std::filesystem::is_empty(dir / "b" / "empty"));
}

static void testEngineHistoryCleanupPreviewAndResult() {
    using namespace std::chrono_literals;
    const auto base = std::filesystem::temp_directory_path() /
        ("dfw-history-cleanup-" + uuidString(randomUuid()));
    struct Cleanup {
        std::filesystem::path path;
        ~Cleanup() { std::error_code ec; std::filesystem::remove_all(path, ec); }
    } cleanup{base};

    const auto text = [](std::string_view value) {
        return std::map<std::string, Bytes>{{"public.utf8-plain-text", Bytes(value.begin(), value.end())}};
    };
    std::optional<std::string> ordinaryId;
    std::optional<std::string> favoriteId;
    {
        ClipboardHistoryStore store(base.string());
        store.load();
        ordinaryId = store.record(text("old ordinary"), "local", false, 1000);
        favoriteId = store.record(text("will be favorited"), "local", false, 2000);
    }
    CHECK(ordinaryId && favoriteId);
    if (!ordinaryId || !favoriteId) return;

    MockClipboardPlatform platform(base.string());
    platform.onRead = [&] {
        if (platform.serial.load() != 1) return ClipboardReadResult{};
        return ClipboardReadResult{
            .status = ClipboardReadStatus::ok,
            .snapshot = {.serial = 1, .formats = text("current clipboard")},
        };
    };
    Engine engine(platform, base.string());
    engine.start();
    for (int attempt = 0; attempt < 300 && engine.snapshot().localFingerprint.empty(); ++attempt) {
        std::this_thread::sleep_for(10ms);
    }
    CHECK(!engine.snapshot().localFingerprint.empty());

    using Result = std::tuple<int, std::uint64_t, std::uint64_t>;
    const auto queueRequest = [&](std::uint64_t cutoff, bool execute, Result preview) {
        auto result = std::make_shared<std::promise<Result>>();
        auto ready = result->get_future();
        engine.post(EngineCommand{
            .kind = EngineCommand::Kind::cleanupHistory,
            .enabled = execute,
            .historyCutoffMs = cutoff,
            .historyRevision = std::get<1>(preview),
            .clipboardSerial = std::get<2>(preview),
            .historyCleanupResult = [result](int count, std::uint64_t revision, std::uint64_t serial) {
                result->set_value({count, revision, serial});
            },
        });
        return ready;
    };
    const auto awaitResult = [](std::future<Result> ready) {
        if (ready.wait_for(3s) != std::future_status::ready) {
            CHECK(false && "cleanup command has not completed");
            return Result{-99, 0, 0};
        }
        return ready.get();
    };
    const auto request = [&](std::uint64_t cutoff, bool execute = false, Result preview = {}) {
        return awaitResult(queueRequest(cutoff, execute, preview));
    };

    const auto preview = request(1);
    CHECK(std::get<0>(preview) == 2);
    engine.post(EngineCommand{.kind = EngineCommand::Kind::toggleFavorite, .itemId = *favoriteId});
    CHECK(std::get<0>(request(1, true, preview)) == -2);
    CHECK(engine.historyItemText(*ordinaryId) == "old ordinary");

    const auto fresh = request(0);
    CHECK(std::get<0>(fresh) == 1);
    sqlite3* connection = nullptr;
    const auto dbPath = (base / "history" / "history.sqlite").string();
    const int openResult = sqlite3_open_v2(dbPath.c_str(), &connection, SQLITE_OPEN_READWRITE, nullptr);
    CHECK(openResult == SQLITE_OK);
    if (openResult == SQLITE_OK) {
        const int triggerResult = sqlite3_exec(connection,
            "CREATE TRIGGER fail_cleanup BEFORE DELETE ON items BEGIN SELECT RAISE(ABORT,'test'); END",
            nullptr, nullptr, nullptr);
        CHECK(triggerResult == SQLITE_OK);
        if (triggerResult == SQLITE_OK) {
            CHECK(std::get<0>(request(0, true, fresh)) == -1);
            CHECK(engine.historyItemText(*ordinaryId) == "old ordinary");
            CHECK(sqlite3_exec(connection, "DROP TRIGGER fail_cleanup", nullptr, nullptr, nullptr) == SQLITE_OK);
        }
    }
    sqlite3_close(connection);

    CHECK(std::get<0>(request(0, true, fresh)) == 1);
    CHECK(engine.historyItemText(*ordinaryId).empty());
    CHECK(engine.historyItemText(*favoriteId) == "will be favorited");
    CHECK(engine.historyJson().find("current clipboard") != std::string::npos);
    const auto empty = request(1);
    CHECK(std::get<0>(empty) == 0);
    CHECK(std::get<0>(request(1, true, empty)) == 0);

    platform.serial.store(2);
    CHECK(std::get<0>(request(1, true, empty)) == -2);

    std::promise<void> started;
    auto startSignal = started.get_future();
    std::promise<void> release;
    auto releaseSignal = release.get_future();
    engine.post(EngineCommand{
        .kind = EngineCommand::Kind::cleanupHistory,
        .historyCleanupResult = [&](int, std::uint64_t, std::uint64_t) {
            started.set_value();
            releaseSignal.wait();
        },
    });
    CHECK(startSignal.wait_for(3s) == std::future_status::ready);
    engine.post(EngineCommand{.kind = EngineCommand::Kind::quit});
    auto abandoned = queueRequest(1, false, {});
    release.set_value();
    CHECK(std::get<0>(awaitResult(std::move(abandoned))) == -1);
    engine.stop();
    CHECK(std::get<0>(request(1)) == -1);
}

static void testInputDesktopTransition() {
    MockClipboardPlatform platform("");
    platform.desktopAvailable = false;
    CHECK(!platform.prepareIncomingInput());
    CHECK(platform.wakeRequests == 1);
    platform.desktopAvailable = true;
    CHECK(platform.prepareIncomingInput());
    platform.desktopAvailable = false;
    CHECK(!platform.inputDesktopAvailable());
    CHECK(platform.wakeRequests == 2);
}

static void testEngineFileShelfSetting() {
    const auto directory = std::filesystem::temp_directory_path() / ("dfw-shelf-setting-" + uuidString(randomUuid()));
    struct Cleanup { std::filesystem::path path; ~Cleanup() { std::error_code error; std::filesystem::remove_all(path, error); } } cleanup{directory};
    std::filesystem::create_directories(directory);
    std::ofstream(directory / "peer.json") << "{\"schema\":1}";
    const auto source = directory / "local.txt";
    std::ofstream(source) << "local";
    MockClipboardPlatform platform(directory.string());
    auto wait = [](auto condition) {
        for (int attempt = 0; attempt < 300; ++attempt) {
            if (condition()) return true;
            std::this_thread::sleep_for(std::chrono::milliseconds(10));
        }
        return false;
    };
    {
        Engine engine(platform, directory.string());
        CHECK(!engine.snapshot().fileShelfEnabled);
        engine.start();
        engine.post(EngineCommand{.kind = EngineCommand::Kind::setFileShelf, .enabled = true});
        CHECK(wait([&] { return engine.snapshot().fileShelfEnabled; }));
        CHECK(wait([&] { return !engine.snapshot().localFingerprint.empty(); }));
        engine.post(EngineCommand{.kind = EngineCommand::Kind::shelfAdd, .itemIds = {source.string()}});
        CHECK(wait([&] { return engine.snapshot().shelf.find("entries")->asArray().size() == 1; }));
        engine.post(EngineCommand{.kind = EngineCommand::Kind::setFileShelf, .enabled = false});
        CHECK(wait([&] { return !engine.snapshot().fileShelfEnabled; }));
        auto saved = engine.snapshot().shelf;
        const auto id = saved.find("entries")->asArray().front().find("id")->asString();
        engine.post(EngineCommand{.kind = EngineCommand::Kind::shelfRemove, .itemIds = {id}});
        engine.post(EngineCommand{.kind = EngineCommand::Kind::shelfAdd, .itemIds = {(directory / "missing").string()}});
        engine.post(EngineCommand{.kind = EngineCommand::Kind::shelfReveal});
        engine.post(EngineCommand{.kind = EngineCommand::Kind::shelfSend, .itemIds = {id}});
        engine.post(EngineCommand{.kind = EngineCommand::Kind::setFileShelf, .enabled = true});
        CHECK(wait([&] { return engine.snapshot().fileShelfEnabled; }));
        saved = engine.snapshot().shelf;
        CHECK(saved.find("entries")->asArray().size() == 1);
        CHECK(saved.find("error")->asString().empty());
        engine.post(EngineCommand{.kind = EngineCommand::Kind::setFileShelf, .enabled = false});
        CHECK(wait([&] { return !engine.snapshot().fileShelfEnabled; }));
        engine.stop();
    }
    Engine reloaded(platform, directory.string());
    CHECK(!reloaded.snapshot().fileShelfEnabled);
    CHECK(std::filesystem::exists(source));
}

static void testSharedShelf() {
    const auto directory = std::filesystem::temp_directory_path() / ("dfw-shelf-" + uuidString(randomUuid()));
    struct Cleanup { std::filesystem::path path; ~Cleanup() { std::error_code ec; std::filesystem::remove_all(path, ec); } } cleanup{directory};
    const auto source = directory / "source";
    std::filesystem::create_directories(source / "nested" / "empty");
    std::ofstream(source / "nested" / "payload") << "shared";
    std::ofstream(source / "empty-file");
    const auto other = directory / "empty-tree";
    std::filesystem::create_directories(other);
    std::filesystem::create_directories(directory / "Downloads");
    LinkSide left, right;
    FileShelf sender(linkCallbacks(left), directory / "cache-A"), receiver(linkCallbacks(right), directory / "cache-B");
    const Binding binding{randomUuid(), 1};
    sender.configure(binding, true, true); receiver.configure(binding, false, true);
    sender.add({source.string()}); sender.reveal(std::make_pair(0.25, 0.75)); sender.tick(nowMs());
    CHECK(left.controlOut.size() == 1 && left.controlOut.front().size() == 10 && left.controlOut.front()[8] == 10);
    receiver.onControl(left.controlOut.front()); sender.onControl(right.controlOut.front());
    receiver.configure(binding, true, true);
    std::size_t leftOffset = 1, rightOffset = 1;
    bool sawReceiving = false;
    auto pump = [&] {
        for (int turn = 0; turn < 64; ++turn) {
            sender.tick(nowMs()); receiver.tick(nowMs());
            while (leftOffset < left.controlOut.size()) CHECK(receiver.onControl(left.controlOut[leftOffset++]));
            while (rightOffset < right.controlOut.size()) CHECK(sender.onControl(right.controlOut[rightOffset++]));
            if (receiver.snapshot().find("receivingCount")->asInt() > 0) sawReceiving = true;
            while (!left.bulkOut.empty()) { CHECK(receiver.onBulk(left.bulkOut.front())); left.bulkOut.pop_front(); }
            while (!right.bulkOut.empty()) { CHECK(sender.onBulk(right.bulkOut.front())); right.bulkOut.pop_front(); }
        }
    };
    receiver.add({other.string()}); pump();
    CHECK(sawReceiving && receiver.snapshot().find("receivingCount")->asInt() == 0);
    auto idFor = [](FileShelf& shelf, const std::string& name) {
        const auto snapshot = shelf.snapshot();
        for (const auto& entry : snapshot.find("entries")->asArray())
            if (entry.find("name")->asString() == name) return entry.find("id")->asString();
        return std::string();
    };
    const auto id = idFor(sender, "source"), otherId = idFor(receiver, "empty-tree");
    const auto saved = receiver.path(id), savedOther = sender.path(otherId);
    CHECK(saved.has_value() && savedOther.has_value());
    if (!saved || !savedOther) return;
    CHECK(std::filesystem::is_directory(*savedOther) && std::filesystem::is_empty(*savedOther));
    CHECK(!saved->lexically_relative(directory / "cache-B").string().starts_with(".."));
    CHECK(std::filesystem::is_directory(*saved / "nested" / "empty"));
    CHECK(std::filesystem::file_size(*saved / "empty-file") == 0);
    std::string received; { std::ifstream input(*saved / "nested" / "payload"); input >> received; }
    CHECK(received == "shared" && std::filesystem::is_empty(directory / "Downloads"));
    CHECK(receiver.snapshot().find("revealSerial")->asInt() == 1);
    CHECK(receiver.snapshot().find("hasAnchor")->asBool() == true);
    CHECK(std::abs(receiver.snapshot().find("anchorX")->asDouble() - 0.25) < 1e-6);
    CHECK(std::abs(receiver.snapshot().find("anchorY")->asDouble() - 0.75) < 1e-6);
    sender.hide(); pump();
    CHECK(receiver.snapshot().find("hideSerial")->asInt() == 1);
    receiver.remove({id}); pump();
    CHECK(!sender.path(id) && !receiver.path(id) && std::filesystem::exists(source / "nested" / "payload"));
    sender.configure(binding, false, true); pump();
    CHECK(!sender.path(otherId) && receiver.path(otherId) == other && !std::filesystem::exists(*savedOther));
    // 对不支持 capSharedShelfSync 的旧端（如 build 613）降级为 9 字节 reveal，不发 hide（tag 11）。
    sender.configure(binding, true, false); receiver.configure(binding, true, false); pump();
    const auto beforeLegacy = left.controlOut.size();
    sender.reveal(std::make_pair(0.2, 0.8));
    sender.hide();
    CHECK(left.controlOut.size() == beforeLegacy + 1);
    CHECK(left.controlOut.back().size() == 9 && left.controlOut.back()[8] == 6);
    sender.configure({}, false, false); receiver.configure({}, false, false);
    CHECK(capReservedLegacyBit28 == (1u << 28));
    CHECK(capSharedShelf == (1u << 29));
    CHECK(capSharedShelfSync == (1u << 30));

    // 前向兼容：ControlHello 尾随 TLV 扩展 & 未知顶层控制 tag 必须成功解码不断连。
    {
        ControlHello hello;
        hello.device.fill(0x55);
        hello.initiator = true;
        hello.binding = binding;
        hello.capabilities = capHeartbeat | capSharedShelf | capSharedShelfSync;
        hello.required = capHeartbeat;
        hello.receiveMaximum = 4096;
        const auto legacyWire = encodeControlHello(hello);
        CHECK(legacyWire.size() == 82);
        hello.extensions.push_back(ControlHelloExtension{0x0001, Bytes{1, 2, 3, 4}});
        const auto extWire = encodeControlHello(hello);
        CHECK(extWire.size() == 82 + 8);
        const auto decodedHello = decodeControl(extWire);
        CHECK(decodedHello.hello.has_value() && decodedHello.hello->extensions.size() == 1);
        CHECK(decodedHello.hello->extensions[0].type == 0x0001);

        Bytes unknownTag;
        unknownTag.push_back(200);
        append(unknownTag, binding.session);
        storeLE64(unknownTag, binding.generation);
        append(unknownTag, std::string_view("future-payload"));
        const auto unknownEnv = decodeControl(unknownTag);
        CHECK(unknownEnv.tag == 200 && unknownEnv.binding == binding && unknownEnv.payload.size() == 14);
    }
}

static void testFileTransferOverTransferLink() {
    const auto directory = std::filesystem::temp_directory_path() / ("dfw-link-" + uuidString(randomUuid()));
    std::filesystem::create_directory(directory);
    struct RemoveDirectory {
        std::filesystem::path path;
        ~RemoveDirectory() { std::error_code ignored; std::filesystem::remove_all(path, ignored); }
    } cleanup{directory};
    Bytes contents(4 * 1024 * 1024 + 7 + 512 * 1024);  // 5 个 1 MiB 分块（最后一块不满）
    for (std::size_t i = 0; i < contents.size(); ++i) contents[i] = static_cast<std::uint8_t>((i * 31 + (i >> 11)) & 0xff);
    const auto source = directory / "big.bin";
    {
        std::ofstream output(source, std::ios::binary);
        output.write(reinterpret_cast<const char*>(contents.data()), static_cast<std::streamsize>(contents.size()));
    }
    const Binding binding{randomUuid(), 1};
    auto readBack = [](const std::filesystem::path& path) {
        std::ifstream saved(path, std::ios::binary);
        return Bytes(std::istreambuf_iterator<char>(saved), {});
    };

    // 1. 整条链路走 Bulk：清单 v2（1 MiB 分块）、接收端 4 块窗口、完成后发送端收到回执。
    {
        LinkSide sender, receiver;
        FileTransfer a(linkCallbacks(sender)), b(linkCallbacks(receiver));
        a.connect(binding); b.connect(binding);
        CHECK(a.send(source));
        for (int i = 0; i < 8 && a.snapshot().phase == FileTransferPhase::preparing; ++i) a.tick(nowMs());
        CHECK(a.snapshot().phase == FileTransferPhase::waitingForPeer);
        const auto offer = sender.controlOut.back();
        const auto manifest = Json::parse(std::string(offer.begin() + 9, offer.end()));
        CHECK(manifest.has_value());
        if (!manifest) return;
        CHECK(manifest->find("chunkBytes")->asInt() == 1024 * 1024);
        CHECK(manifest->find("version")->asInt() == 2);  // 清单 v2 = 1 MiB 分块
        b.onControl(offer);
        CHECK(b.snapshot().phase == FileTransferPhase::offered);
        const auto destination = directory / "received.bin";
        CHECK(b.accept(destination));
        CHECK(receiver.bulkOut.size() == 4);  // 窗口 4 块在途
        for (const auto& pull : receiver.bulkOut) CHECK(pull.size() == 85 && pull[8] == 1);
        std::size_t controlA = 0, controlB = 0;
        pumpLink(a, sender, b, receiver, controlA, controlB);
        CHECK(b.snapshot().phase == FileTransferPhase::completed);
        CHECK(a.snapshot().phase == FileTransferPhase::completed);
        CHECK(readBack(destination) == contents);
    }

    // 2. Bulk 在传输中途断开：接收端保留已落盘进度，换新请求 ID 从下一块续传。
    {
        LinkSide sender, receiver;
        FileTransfer a(linkCallbacks(sender)), b(linkCallbacks(receiver));
        a.connect(binding); b.connect(binding);
        CHECK(a.send(source));
        for (int i = 0; i < 8 && a.snapshot().phase == FileTransferPhase::preparing; ++i) a.tick(nowMs());
        b.onControl(sender.controlOut.back());
        const auto destination = directory / "resumed.bin";
        CHECK(b.accept(destination));
        const auto firstRequest = Bytes(receiver.bulkOut.front().begin() + 57, receiver.bulkOut.front().begin() + 73);
        std::size_t controlA = 0, controlB = 0;
        int chunks = 0;
        pumpLink(a, sender, b, receiver, controlA, controlB, 2, &chunks);
        // 此时恰好有 2 块已落盘（第 3 块在发送端出队时被拦下，视作随连接丢失）。
        CHECK(b.snapshot().transferredBytes == 2 * 1024 * 1024);
        sender.bulkOut.clear(); receiver.bulkOut.clear();
        sender.ready = receiver.ready = false;
        a.onBulkClosed(); b.onBulkClosed();
        b.onBulkWritable();
        CHECK(receiver.bulkOut.empty());          // 未就绪：不拉取
        b.tick(nowMs());
        CHECK(receiver.ensureCalls > 0);          // 请求重新建立 Bulk
        sender.ready = receiver.ready = true;
        b.onBulkWritable();
        CHECK(!receiver.bulkOut.empty());
        const auto& resumedPull = receiver.bulkOut.front();
        CHECK(resumedPull.size() == 85 && resumedPull[8] == 1);
        CHECK(Bytes(resumedPull.begin() + 57, resumedPull.begin() + 73) != firstRequest);  // 新请求 ID
        std::uint64_t chunkIndex = 0;
        for (int i = 7; i >= 0; --i) chunkIndex = (chunkIndex << 8) | resumedPull[77 + i];
        CHECK(chunkIndex == 2);                   // 从已落盘进度之后继续
        pumpLink(a, sender, b, receiver, controlA, controlB);
        CHECK(b.snapshot().phase == FileTransferPhase::completed);
        CHECK(a.snapshot().phase == FileTransferPhase::completed);
        CHECK(readBack(destination) == contents);
    }

    // 3. 对不上号的 Pull 回复 Unavailable（不拖垮发送端）；Bulk 未就绪时接收端不拉取并请求建链。
    {
        LinkSide sender, receiver;
        FileTransfer a(linkCallbacks(sender)), b(linkCallbacks(receiver));
        a.connect(binding); b.connect(binding);
        CHECK(a.send(source));
        for (int i = 0; i < 8 && a.snapshot().phase == FileTransferPhase::preparing; ++i) a.tick(nowMs());
        Bytes stray;
        append(stray, std::string_view{"DF2FILE1"});
        stray.push_back(1);
        append(stray, randomUuid());                 // 未知 transferID
        append(stray, Bytes(32, 0x42));
        const auto strayRequest = randomUuid();
        append(stray, strayRequest);
        storeLE32(stray, 0); storeLE64(stray, 0);
        a.onBulk(stray);
        CHECK(sender.bulkOut.size() == 1 && sender.bulkOut.front().size() == 25 && sender.bulkOut.front()[8] == 5);
        CHECK(a.snapshot().phase == FileTransferPhase::waitingForPeer);
        receiver.ready = false;
        b.onControl(sender.controlOut.back());
        CHECK(b.accept(directory / "never.bin"));
        CHECK(receiver.bulkOut.empty() && receiver.ensureCalls > 0);
        CHECK(b.snapshot().phase == FileTransferPhase::receiving);
    }

    // 4. 未协商大分块时仍使用 v1 的 16 KiB 清单。
    {
        LinkSide sender;
        sender.large = false;
        FileTransfer a(linkCallbacks(sender));
        a.connect(binding);
        CHECK(a.send(source));
        for (int i = 0; i < 8 && a.snapshot().phase == FileTransferPhase::preparing; ++i) a.tick(nowMs());
        const auto offer = sender.controlOut.back();
        const auto manifest = Json::parse(std::string(offer.begin() + 9, offer.end()));
        CHECK(manifest.has_value() && manifest->find("chunkBytes")->asInt() == 16384 &&
              manifest->find("version")->asInt() == 1);
    }
}

static void testControlBulkEncoding() {
    const Binding binding{randomUuid(), 7};
    Bytes confirmed{2};
    append(confirmed, randomUuid());
    const auto decoded = decodeControl(encodeControlBulk(binding, confirmed));
    CHECK(decoded.tag == 8 && decoded.binding == binding && decoded.payload == confirmed);
    Bytes offer{1};
    append(offer, randomUuid());
    offer.push_back(0x34); offer.push_back(0x12);
    CHECK(decodeControl(encodeControlBulk(binding, offer)).payload == offer);
    bool rejected = false;
    try { (void)encodeControlBulk(binding, Bytes(20, 1)); } catch (const WireError&) { rejected = true; }
    CHECK(rejected);
    CHECK(capLargeTransferChunks == (1u << 26) && capTransferLink == (1u << 27));
}


static void testRemoteDesktopFullScreen() {
    const auto wide = remotePictureRect(1512, 982, 1920, 1080, RemoteViewScale::adaptive);
    CHECK(wide.left == 0 && wide.right == 1512 && wide.top == 65 && wide.bottom == 916);
    const auto tall = remotePictureRect(1512, 982, 1080, 1920, RemoteViewScale::adaptive);
    CHECK(tall.top == 0 && tall.bottom == 982 && tall.left == 480 && tall.right == 1032);
    const auto cropped = remotePictureRect(1512, 982, 800, 600, RemoteViewScale::adaptive);
    CHECK(cropped.left == 0 && cropped.right == 1512 && cropped.top == -76 && cropped.bottom == 1058);
    CHECK(remotePictureRect(1512, 982, 800, 600, RemoteViewScale::adaptive, 0, 500).top == 0);
    CHECK(remotePictureRect(1512, 982, 800, 600, RemoteViewScale::adaptive, 0, -500).bottom == 982);
    CHECK(remotePictureRect(900, 1600, 900, 1200, RemoteViewScale::adaptive, -500).right == 900);
    const auto actual = remotePictureRect(1280, 800, 1920, 1080, RemoteViewScale::actualSize);
    CHECK(actual.left == -320 && actual.top == -140 && actual.right == 1600 && actual.bottom == 940);
    const auto panned = remotePictureRect(1280, 800, 1920, 1080, RemoteViewScale::actualSize, -900, 500);
    CHECK(panned.right == 1280 && panned.top == 0);
    const auto complete = remotePictureRect(2560, 1080, 1920, 1080, RemoteViewScale::fit);
    CHECK(complete.left == 320 && complete.right == 2240 && complete.top == 0 && complete.bottom == 1080);
    const auto fit = remotePictureRect(1280, 800, 1920, 1080, RemoteViewScale::fit);
    CHECK(fit.left == 0 && fit.top == 40 && fit.right == 1280 && fit.bottom == 760);
    CHECK(remotePictureRect(1280, 800, 0, 0, RemoteViewScale::adaptive).right == 0);
}

static void testWindowsRemoteHostProtocolCodecAndInput() {
    const auto uhd = remoteQualityConfig("uhd");
    CHECK(uhd.maxLongEdge == 3840 && uhd.targetFps == 60 && uhd.targetBitrate == 36'000'000);
    CHECK(uhd.pixelSize(5120, 2880) == std::make_pair(3840, 2160));
    CHECK(uhd.pixelSize(2160, 3840) == std::make_pair(2160, 3840));
    CHECK(uhd.pixelSize(1920, 1080) == std::make_pair(1920, 1080));
    CHECK(uhd.pixelSize(3840, 3840) == std::make_pair(2880, 2880));
    CHECK(remoteQualityConfig("ultra").pixelSize(3840, 2160) == std::make_pair(2560, 1440));
    CHECK(remoteQualityConfig("balanced").pixelSize(3840, 2160) == std::make_pair(1920, 1080));
    CHECK(remoteQualityConfig("smooth").pixelSize(3840, 2160) == std::make_pair(1440, 810));
    CHECK(validRemoteFrameSize(3840, 2160) && validRemoteFrameSize(2160, 3840));
    CHECK(!validRemoteFrameSize(3840, 3840) && !validRemoteFrameSize(3842, 1080));
    CHECK(!validRemoteFrameSize(3839, 2160) && !validRemoteFrameSize(0, 2160));

    // 1. DF2VIEW1 header binding verification (102 bytes exact)
    const Uuid session = randomUuid();
    const Bytes header = makeRemoteViewStreamHeader(session, 42);
    CHECK(header.size() == 102);
    CHECK(std::memcmp(header.data(), "DF2VIEW1", 8) == 0);
    CHECK(isRemoteViewStreamHeader(header, session, 42));
    CHECK(!isRemoteViewStreamHeader(header, session, 43));
    Bytes truncated(header.begin(), header.begin() + 32);
    CHECK(!isRemoteViewStreamHeader(truncated, session, 42));

    // 2. Annex B -> 4-byte BIG-ENDIAN AVCC conversion (VideoToolbox wire contract)
    const Bytes annexB = {
        0x00, 0x00, 0x00, 0x01, 0x09, 0x10,                         // AUD (skipped)
        0x00, 0x00, 0x00, 0x01, 0x67, 0x4D, 0x00, 0x28,             // SPS (NAL 7, 4 bytes)
        0x00, 0x00, 0x01, 0x68, 0xEE, 0x3C,                         // PPS (NAL 8, 3 bytes, 3-byte start code)
        0x00, 0x00, 0x00, 0x01, 0x65, 0x88, 0x84, 0x21, 0xA0,       // IDR (NAL 5, 5 bytes)
    };
    const auto parsed = convertAnnexBToAvcc(annexB);
    CHECK(parsed.has_value());
    CHECK(parsed->keyFrame);
    CHECK(parsed->sps == Bytes({0x67, 0x4D, 0x00, 0x28}));
    CHECK(parsed->pps == Bytes({0x68, 0xEE, 0x3C}));
    // Must be 4-byte BIG-ENDIAN length (0x00, 0x00, 0x00, 0x05) followed by IDR payload
    CHECK(parsed->avcc == Bytes({0x00, 0x00, 0x00, 0x05, 0x65, 0x88, 0x84, 0x21, 0xA0}));

    // 3. Binary RemoteStreamFrame packet framing (keyframe includes SPS/PPS, delta omits them)
    const Bytes keyPacket = buildRemoteVideoPacket(
        session, 2560, 1440, 2560.0f, 1440.0f, 1, 16'666'667,
        true, parsed->sps, parsed->pps, parsed->avcc);
    CHECK(keyPacket.size() == 5 + 56 + parsed->sps.size() + parsed->pps.size() + parsed->avcc.size());
    CHECK(loadLE32(keyPacket.data()) == keyPacket.size() - 4);
    CHECK(keyPacket[4] == 2);
    CHECK(keyPacket[5 + 16] == 1);  // H.264
    CHECK(keyPacket[5 + 17] == 1);  // keyframe
    CHECK(loadLE16(keyPacket.data() + 5 + 18) == 2560);
    CHECK(loadLE16(keyPacket.data() + 5 + 20) == 1440);
    CHECK(loadLE16(keyPacket.data() + 5 + 48) == parsed->sps.size());
    CHECK(loadLE16(keyPacket.data() + 5 + 50) == parsed->pps.size());
    CHECK(loadLE32(keyPacket.data() + 5 + 52) == parsed->avcc.size());

    const Bytes deltaPacket = buildRemoteVideoPacket(
        session, 2560, 1440, 2560.0f, 1440.0f, 2, 33'333'333,
        false, parsed->sps, parsed->pps, parsed->avcc);
    CHECK(deltaPacket.size() == 5 + 56 + parsed->avcc.size());
    CHECK(deltaPacket[5 + 17] == 0);
    CHECK(loadLE16(deltaPacket.data() + 5 + 48) == 0);
    CHECK(loadLE16(deltaPacket.data() + 5 + 50) == 0);

    // 4. Bidirectional control packet classification (Host vs Viewer, case-insensitive UUID stop)
    const std::string activeUpper = "A1B2C3D4-E5F6-4789-ABCD-0123456789EF";
    const std::string activeLower = "a1b2c3d4-e5f6-4789-abcd-0123456789ef";
    CHECK(sameRemoteSessionId(activeUpper, activeLower));
    CHECK(classifyRemoteControlPacket(*Json::parse(R"({"listDisplays":{"requestID":"1"}})"), activeUpper) ==
          RemoteControlDirection::host);
    CHECK(classifyRemoteControlPacket(*Json::parse(R"({"mouse":{"sessionID":"1","event":{"x":0.5,"y":0.5,"action":1}}})"), activeUpper) ==
          RemoteControlDirection::host);
    CHECK(classifyRemoteControlPacket(*Json::parse(R"({"displays":{"requestID":"1","items":[]}})"), activeUpper) ==
          RemoteControlDirection::viewer);
    CHECK(classifyRemoteControlPacket(*Json::parse(R"({"surface":{"_0":{"sessionID":"1"}}})"), activeUpper) ==
          RemoteControlDirection::viewer);
    CHECK(classifyRemoteControlPacket(
              *Json::parse(R"({"stop":{"sessionID":"a1b2c3d4-e5f6-4789-abcd-0123456789ef"}})"), activeUpper) ==
          RemoteControlDirection::host);
    CHECK(classifyRemoteControlPacket(
              *Json::parse(R"({"stop":{"sessionID":"00000000-0000-4000-8000-000000000001"}})"), activeUpper) ==
          RemoteControlDirection::viewer);

    // 5. Normalized [0..1] coordinate mapping on 5K & negative-origin multi-monitor desktop
    const auto center5k = mapNormalizedToDisplayPixel(0.5, 0.5, 0, 0, 5120, 2880);
    CHECK(center5k.x == 2560 && center5k.y == 1440);
    const auto leftMon = mapNormalizedToDisplayPixel(0.0, 1.0, -1920, 0, 1920, 1080);
    CHECK(leftMon.x == -1920 && leftMon.y == 1079);
    const auto absLeft = mapVirtualScreenToSendInputAbsolute(-1920, 1079, -1920, 0, 7040, 2880);
    CHECK(absLeft.x == 0 && absLeft.y > 24000 && absLeft.y < 25000);

    // 6. Complete macOS CGKeyCode -> Windows VK/scancode mapping (including Return=36 regression)
    const auto retKey = mapMacKeyCodeToWindows(36);
    CHECK(retKey && retKey->vk == 0x0D && retKey->scan == 0x1C && !retKey->extended);
    const auto bKey = mapMacKeyCodeToWindows(11);
    CHECK(bKey && bKey->vk == 'B');
    const auto oneKey = mapMacKeyCodeToWindows(18);
    CHECK(oneKey && oneKey->vk == '1');
    const auto zeroKey = mapMacKeyCodeToWindows(29);
    CHECK(zeroKey && zeroKey->vk == '0');
    const auto delKey = mapMacKeyCodeToWindows(117);
    CHECK(delKey && delKey->vk == 0x2E && delKey->extended);
    const auto cmdKey = mapMacKeyCodeToWindows(55);
    CHECK(cmdKey && cmdKey->vk == 0x5B && cmdKey->extended && cmdKey->modifierMask == (1ULL << 20));
    const auto ctrlKey = mapMacKeyCodeToWindows(59);
    CHECK(ctrlKey && ctrlKey->vk == 0xA2 && !ctrlKey->extended && ctrlKey->modifierMask == (1ULL << 18));

    // 7. Safe signed scroll delta math (continuous remainder + discrete + negative clamping)
    double remX = 0.0, remY = 0.0;
    const auto cont = computeRemoteScrollDeltas(1.5, -2.5, true, remX, remY);
    CHECK(cont.vertical == -30 && cont.horizontal == -18);
    const auto disc = computeRemoteScrollDeltas(-1.0, 2.0, false, remX, remY);
    CHECK(disc.vertical == 240 && disc.horizontal == 120);

    // 8. Preview BGRA32 -> BGR24 packing (regression: WIC JPEG 24bppBGR vertical-stripe garbling)
    const Bytes bgra2x2 = {
        0x11, 0x22, 0x33, 0x00,  0x44, 0x55, 0x66, 0xFF,  // row 0: 2 pixels (alpha=0x00/0xFF)
        0x77, 0x88, 0x99, 0x00,  0xAA, 0xBB, 0xCC, 0x7F,  // row 1: 2 pixels
    };
    const Bytes bgr2x2 = packBgra32ToBgr24(bgra2x2, 2, 2);
    CHECK(bgr2x2 == Bytes({
        0x11, 0x22, 0x33,  0x44, 0x55, 0x66,
        0x77, 0x88, 0x99,  0xAA, 0xBB, 0xCC,
    }));
    // Stride-padded BGRA rows (e.g. 12-byte stride for 2-pixel rows) and invalid/truncated inputs
    const Bytes paddedBgra = {
        0x01, 0x02, 0x03, 0x00,  0x04, 0x05, 0x06, 0x00,  0xDE, 0xAD, 0xBE, 0xEF,
        0x07, 0x08, 0x09, 0x00,  0x0A, 0x0B, 0x0C, 0x00,
    };
    CHECK(packBgra32ToBgr24(paddedBgra, 2, 2, 12) == Bytes({
        0x01, 0x02, 0x03,  0x04, 0x05, 0x06,
        0x07, 0x08, 0x09,  0x0A, 0x0B, 0x0C,
    }));
    CHECK(packBgra32ToBgr24(bgra2x2, 0, 2).empty());
    CHECK(packBgra32ToBgr24(bgra2x2, 3, 2).empty());
    CHECK(packBgra32ToBgr24(bgra2x2, 2, 2, 4).empty());
}

static void testClickMatchesMotionOnScaledSecondaryMonitor() {
    RemotePointerAxis motion{-1240};
    for (int index = 0; index < 71; ++index) motion.position += 0.25;
    RemotePointerAxis click{-1222.25};
    const auto absolute = motion.absolute(-1280, 1.5, -1920, 0, -1920, 4480);
    CHECK(absolute == click.absolute(-1280, 1.5, -1920, 0, -1920, 4480));
    CHECK(absolute * 4480 / 65536 == 87);
}

int main(int argc, char** argv) {
    if (argc == 2 && std::string_view(argv[1]) == "--file-shelf-setting") {
        testEngineFileShelfSetting();
        if (!failures) std::puts("file shelf setting: passed");
        return failures == 0 ? 0 : 1;
    }
    if (argc == 2 && std::string_view(argv[1]) == "--clipboard-fingerprint") {
        testEngineReusesAutomaticClipboardFingerprint();
        return failures == 0 ? 0 : 1;
    }
    testInputDesktopTransition();
    testRemoteDesktopFullScreen();
    testWindowsRemoteHostProtocolCodecAndInput();
    testClickMatchesMotionOnScaledSecondaryMonitor();
    testTrackpadGestureWireAndWindowsActions();
    testSha();
    testBase64();
    testControl();
    testPairing();
    testLease();
    testClipboard();
    testMux();
    testDataStreamsDoNotCloseControl();
    testFileTransfer();
    testBulkRateAndBudget();
    testFileTransferOverTransferLink();
    testSharedShelf();
    testTransferBatchDownloads();
    testControlBulkEncoding();
    testClipboardHistory();
    testInputEnvironmentLeaseWire();
    testScreenLayoutAndCrossing();
    testInputRoleMachine();
    testMeshInputElection();
    testRemoteApplyGuard();
    testClipboardRecentCleanup();
    testEngineHistoryCleanupPreviewAndResult();
    testClipboardHistorySaveFailure();
    testClipboardHistoryIncrementalWrite();
    testInputRoleMachineSceneProximityAndSsid();
    testLanDiscoveryWire();
    testServerMuxRoundTrip();
    testTlsListenerLoopback();
    testNetworkMembershipWireAndControlTag16();
    testPeerTrustStoreMeshAndTombstones();
    testClipboardHistoryCreateListWithItem();
    testCfHtmlStripAndWrapRoundTrip();
    testClipboardEchoGuardAndLoopBreaker();
    testClipboardImageLoopBreakerAndSemanticDedupe();
    testClipboardCollectionSyncWireAndDigestVector();
    testClipboardHistoryIgnoresOldIndex();
    testClipboardHistoryCollectionSyncBatchDelete();
    testEngineClipboardBusyRetryAndLimits();
    testEngineConcealedClipboardSyncWithoutHistory();
    testEngineReusesAutomaticClipboardFingerprint();
    testClipboard5KRealWorldScenariosAndDibToPng();
    testPhase5PerfRegressions();
    if (failures == 0) {
        std::printf("dfw tests: all passed\n");
        return 0;
    }
    std::printf("dfw tests: %d failures\n", failures);
    return 1;
}
