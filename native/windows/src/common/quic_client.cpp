#include "common/quic_client.hpp"
#include <openssl/pkcs12.h>
#include <winsock2.h>
#include <ws2tcpip.h>
#include <windows.h>
#ifdef __MINGW32__
// The MinGW SDK lacks the driver annotations used by the public MsQuic header.
#ifndef _Pre_defensive_
#define _Pre_defensive_
#endif
#ifndef __drv_freesMem
#define __drv_freesMem(x)
#endif
#ifndef _IRQL_requires_max_
#define _IRQL_requires_max_(x)
#endif
#ifndef _IRQL_requires_same_
#define _IRQL_requires_same_
#endif
#ifndef _IRQL_requires_
#define _IRQL_requires_(x)
#endif
#ifndef _IRQL_requires_min_
#define _IRQL_requires_min_(x)
#endif
#ifndef _IRQL_saves_
#define _IRQL_saves_
#endif
// Suppress unused Rtl* address conversion helpers absent from some SDKs.
#pragma push_macro("WINAPI_FAMILY_GAMES")
#undef WINAPI_FAMILY_GAMES
#define WINAPI_FAMILY_GAMES WINAPI_FAMILY
#endif
#include <msquic.h>
#ifdef __MINGW32__
#pragma pop_macro("WINAPI_FAMILY_GAMES")
#endif
#include <algorithm>
#include <atomic>
#include <condition_variable>
#include <mutex>
#include <chrono>

namespace dfw {
namespace {

constexpr std::string_view protocol = "deskfuse/2";
constexpr std::string_view magic = "DF2QCH01";

struct Packet {
    Bytes bytes;
    QUIC_BUFFER buffer;
    std::uint32_t credit;
    Packet(Bytes payload, bool preface)
        : bytes(std::move(payload)), buffer{static_cast<uint32_t>(bytes.size()), bytes.data()},
          credit(preface ? 0 : buffer.Length) {}
};

} // namespace

struct QuicClient::State {
    struct Stream {
        State* owner;
        Channel channel;
        std::uint32_t id;
        HQUIC handle = nullptr;
        std::uint32_t available = Mux::defaultWindow;
        std::atomic<bool> ended{false};
    };
    HMODULE library = nullptr;
    MsQuicCloseFn closeApi = nullptr;
    const QUIC_API_TABLE* api = nullptr;
    HQUIC registration = nullptr, configuration = nullptr, connection = nullptr;
    DeviceId expected{};
    std::mutex mutex;
    std::condition_variable changed;
    bool verified = false, ready = false, rejected = false, failed = false;
    std::atomic<uint32_t> motionId{0};
    std::map<std::uint32_t, Stream> streams;
    std::deque<Frame> incoming;
    std::size_t buffered = 0;

    ~State() {
        // Handles close synchronously on the engine thread, never inside callbacks.
        if (connection) api->ConnectionShutdown(connection, QUIC_CONNECTION_SHUTDOWN_FLAG_SILENT, 0);
        for (auto& [id, stream] : streams) if (stream.handle) api->StreamClose(stream.handle);
        if (connection) api->ConnectionClose(connection);
        if (configuration) api->ConfigurationClose(configuration);
        if (registration) api->RegistrationClose(registration);
        if (api) closeApi(api);
        if (library) FreeLibrary(library);
    }

    void fail(bool authentication = false) {
        std::lock_guard lock(mutex);
        failed = true;
        rejected |= authentication;
        changed.notify_all();
    }

    void push(Frame frame, Stream* source = nullptr) {
        std::lock_guard lock(mutex);
        if (failed) return;
        // Preserve room for control/input if a video or transfer stream outruns
        // the engine. Reset only that stream and discard its queued payloads.
        if (source && source->channel == Channel::data) {
            if (source->ended) return;
            if (incoming.size() >= 2048 || buffered + frame.payload.size() > Mux::bufferLimit / 2) {
                source->ended = true;
                std::erase_if(incoming, [&](const Frame& pending) {
                    if (pending.streamId != source->id || pending.operation != Operation::data) return false;
                    buffered -= pending.payload.size();
                    return true;
                });
                frame = {Channel::data, Operation::reset, source->id, {0, 1, 0, 0, 0}};
            }
        }
        if (incoming.size() >= 4096 || buffered + frame.payload.size() > Mux::bufferLimit) {
            failed = true;
            return;
        }
        buffered += frame.payload.size();
        incoming.push_back(std::move(frame));
    }

    void credit(Channel channel, uint32_t id, uint32_t amount) {
        if (!amount) return;
        Frame f{channel, Operation::windowUpdate, id, {}};
        storeLE32(f.payload, amount);
        push(std::move(f));
    }

    static QUIC_STATUS QUIC_API onConnection(HQUIC, void* context, QUIC_CONNECTION_EVENT* e) noexcept {
        auto& self = *static_cast<State*>(context);
        try {
            switch (e->Type) {
                case QUIC_CONNECTION_EVENT_PEER_CERTIFICATE_RECEIVED: {
                    // Portable certs are DER buffers. Use exactly the TCP pin,
                    // curve, validity and self-signature checks for this peer.
                    auto* cert = static_cast<const QUIC_BUFFER*>(e->PEER_CERTIFICATE_RECEIVED.Certificate);
                    if (!cert || !cert->Buffer || !cert->Length || cert->Length > 65536 ||
                        !verifyDeskFuseCertificate(Bytes(cert->Buffer, cert->Buffer + cert->Length),
                                                   self.expected, nullptr)) {
                        self.fail(true);
                        return QUIC_STATUS_BAD_CERTIFICATE;
                    }
                    std::lock_guard lock(self.mutex);
                    self.verified = true;
                    break;
                }
                case QUIC_CONNECTION_EVENT_CONNECTED: {
                    std::lock_guard lock(self.mutex);
                    const auto& c = e->CONNECTED;
                    self.ready = self.verified && c.NegotiatedAlpnLength == protocol.size() &&
                        std::memcmp(c.NegotiatedAlpn, protocol.data(), protocol.size()) == 0;
                    if (!self.ready) self.failed = self.rejected = true;
                    self.changed.notify_all();
                    break;
                }
                case QUIC_CONNECTION_EVENT_DATAGRAM_RECEIVED: {
                    const auto* b = e->DATAGRAM_RECEIVED.Buffer;
                    auto id = self.motionId.load();
                    if (id && b->Length >= 4 && b->Length <= 1100 && loadLE32(b->Buffer) == b->Length - 4)
                        self.push({Channel::motion, Operation::data, id, Bytes(b->Buffer, b->Buffer + b->Length)});
                    break;
                }
                case QUIC_CONNECTION_EVENT_DATAGRAM_SEND_STATE_CHANGED: {
                    auto& event = e->DATAGRAM_SEND_STATE_CHANGED;
                    if (QUIC_DATAGRAM_SEND_STATE_IS_FINAL(event.State)) {
                        std::unique_ptr<Packet> sent(static_cast<Packet*>(event.ClientContext));
                        if (sent) self.credit(Channel::motion, self.motionId.load(), sent->credit);
                    }
                    break;
                }
                case QUIC_CONNECTION_EVENT_SHUTDOWN_INITIATED_BY_PEER:
                case QUIC_CONNECTION_EVENT_SHUTDOWN_INITIATED_BY_TRANSPORT:
                case QUIC_CONNECTION_EVENT_SHUTDOWN_COMPLETE:
                    self.fail(); break;
                default: break;
            }
        } catch (...) {
            self.fail(e->Type == QUIC_CONNECTION_EVENT_PEER_CERTIFICATE_RECEIVED);
            return QUIC_STATUS_ABORTED;
        }
        return QUIC_STATUS_SUCCESS;
    }

    static QUIC_STATUS QUIC_API onStream(HQUIC, void* context, QUIC_STREAM_EVENT* e) noexcept {
        auto& stream = *static_cast<Stream*>(context);
        auto& self = *stream.owner;
        try {
            switch (e->Type) {
                case QUIC_STREAM_EVENT_RECEIVE:
                    for (uint32_t i = 0; i < e->RECEIVE.BufferCount; ++i) {
                        auto& b = e->RECEIVE.Buffers[i];
                        for (size_t offset = 0; offset < b.Length;) {
                            const auto count = std::min<size_t>(Mux::maximumPayload, b.Length - offset);
                            self.push({stream.channel, Operation::data, stream.id,
                                       Bytes(b.Buffer + offset, b.Buffer + offset + count)}, &stream);
                            offset += count;
                        }
                    }
                    break;
                case QUIC_STREAM_EVENT_SEND_COMPLETE: {
                    std::unique_ptr<Packet> sent(static_cast<Packet*>(e->SEND_COMPLETE.ClientContext));
                    if (sent && !e->SEND_COMPLETE.Canceled) self.credit(stream.channel, stream.id, sent->credit);
                    break;
                }
                case QUIC_STREAM_EVENT_PEER_SEND_SHUTDOWN:
                case QUIC_STREAM_EVENT_PEER_SEND_ABORTED:
                case QUIC_STREAM_EVENT_PEER_RECEIVE_ABORTED:
                case QUIC_STREAM_EVENT_SHUTDOWN_COMPLETE:
                    if (!stream.ended.exchange(true)) {
                        if (stream.channel != Channel::data) self.fail();
                        else self.push({Channel::data, Operation::reset, stream.id, {0, 0, 0, 0, 0}});
                    }
                    break;
                default: break;
            }
        } catch (...) { self.fail(); return QUIC_STATUS_ABORTED; }
        return QUIC_STATUS_SUCCESS;
    }

    bool configure(const Identity& identity) {
        library = LoadLibraryExW(L"dfw_msquic.dll", nullptr, LOAD_LIBRARY_SEARCH_APPLICATION_DIR | LOAD_LIBRARY_SEARCH_SYSTEM32);
        if (!library) return false;
        auto openApi = reinterpret_cast<MsQuicOpenVersionFn>(GetProcAddress(library, "MsQuicOpenVersion"));
        closeApi = reinterpret_cast<MsQuicCloseFn>(GetProcAddress(library, "MsQuicClose"));
        const void* table = nullptr;
        if (!openApi || !closeApi || QUIC_FAILED(openApi(QUIC_API_VERSION_2, &table))) return false;
        api = static_cast<const QUIC_API_TABLE*>(table);
        QUIC_REGISTRATION_CONFIG config{"DeskFuse", QUIC_EXECUTION_PROFILE_LOW_LATENCY};
        if (QUIC_FAILED(api->RegistrationOpen(&config, &registration))) return false;
        QUIC_SETTINGS settings{};
        settings.IsSet.HandshakeIdleTimeoutMs = TRUE;
        settings.HandshakeIdleTimeoutMs = 1500;
        settings.IsSet.DatagramReceiveEnabled = TRUE;
        settings.DatagramReceiveEnabled = TRUE;
        settings.IsSet.SendBufferingEnabled = TRUE;
        settings.SendBufferingEnabled = FALSE;
        QUIC_BUFFER alpn{static_cast<uint32_t>(protocol.size()),
                         reinterpret_cast<uint8_t*>(const_cast<char*>(protocol.data()))};
        if (QUIC_FAILED(api->ConfigurationOpen(registration, &alpn, 1, &settings,
                                                sizeof(settings), nullptr, &configuration))) return false;
        // Never write a PFX or export the identity through the UI bridge.
        std::unique_ptr<PKCS12, decltype(&PKCS12_free)> pfx(
            PKCS12_create("", "DeskFuse", identity.key, identity.certificate, nullptr, 0, 0, 0, 0, 0), PKCS12_free);
        unsigned char* der = nullptr;
        int size = pfx ? i2d_PKCS12(pfx.get(), &der) : 0;
        if (size <= 0) return false;
        QUIC_CERTIFICATE_PKCS12 blob{der, static_cast<uint32_t>(size), ""};
        QUIC_CREDENTIAL_CONFIG credentials{};
        credentials.Type = QUIC_CREDENTIAL_TYPE_CERTIFICATE_PKCS12;
        credentials.CertificatePkcs12 = &blob;
        credentials.Flags = static_cast<QUIC_CREDENTIAL_FLAGS>(QUIC_CREDENTIAL_FLAG_CLIENT |
            QUIC_CREDENTIAL_FLAG_INDICATE_CERTIFICATE_RECEIVED |
            QUIC_CREDENTIAL_FLAG_USE_PORTABLE_CERTIFICATES | QUIC_CREDENTIAL_FLAG_NO_CERTIFICATE_VALIDATION);
        auto status = api->ConfigurationLoadCredential(configuration, &credentials);
        OPENSSL_clear_free(der, size);
        return QUIC_SUCCEEDED(status);
    }
};

QuicClient::QuicClient() : state_(std::make_unique<State>()) {}
QuicClient::~QuicClient() = default;

QuicClient::Result QuicClient::connect(const Identity& identity, const DeviceId& peer,
                                       const std::string& host, std::uint16_t port) {
    auto& s = *state_;
    s.expected = peer;
    if (!s.configure(identity) ||
        QUIC_FAILED(s.api->ConnectionOpen(s.registration, State::onConnection, &s, &s.connection)) ||
        QUIC_FAILED(s.api->ConnectionStart(s.connection, s.configuration, QUIC_ADDRESS_FAMILY_INET, host.c_str(), port)))
        return Result::unavailable;
    std::unique_lock lock(s.mutex);
    s.changed.wait_for(lock, std::chrono::milliseconds(1500), [&] { return s.ready || s.failed; });
    if (s.rejected) return Result::identityRejected;
    return s.ready && !s.failed ? Result::ready : Result::unavailable;
}

// Only DF2QCH01 prefaces, native payloads and Motion datagrams go on the
// wire. Local mux open/credit events model StreamStart and send completion.
void QuicClient::submit(Frame f) {
    auto& s = *state_;
    const auto id = f.streamId;
    const bool opening = f.operation == Operation::open;
    if (opening) {
        auto& stream = s.streams[id];
        stream.owner = &s;
        stream.channel = f.channel;
        stream.id = id;
        if (f.channel == Channel::motion) s.motionId = id;
        else if (QUIC_FAILED(s.api->StreamOpen(s.connection, QUIC_STREAM_OPEN_FLAG_NONE,
                                               State::onStream, &stream, &stream.handle)) ||
                 QUIC_FAILED(s.api->StreamStart(stream.handle, QUIC_STREAM_START_FLAG_NONE))) {
            if (f.channel != Channel::data) throw WireError("QUIC stream start");
            if (stream.handle) s.api->StreamClose(stream.handle);
            s.streams.erase(id);
            s.push({f.channel, Operation::open, id, {2, 1, 0, 0, 0}});
            return;
        }
        Frame accepted{f.channel, Operation::open, id, {1}};
        storeLE32(accepted.payload, Mux::defaultWindow);
        s.push(std::move(accepted));
        Bytes preface;
        append(preface, magic);
        preface.push_back(static_cast<uint8_t>(f.channel));
        if (f.payload.size() > 5) append(preface, std::span(f.payload).subspan(5));
        f.payload = std::move(preface);
    }
    auto it = s.streams.find(id);
    if (it == s.streams.end()) return;
    auto& stream = it->second;
    if (f.operation == Operation::windowUpdate) {
        stream.available += loadLE32(f.payload.data());
        return;
    }
    if (f.operation == Operation::reset) {
        stream.ended = true;
        if (stream.handle) s.api->StreamClose(stream.handle);
        s.streams.erase(it);
        if (f.payload[0] == 0) {
            f.payload[0] = 1;
            s.push(std::move(f));
        }
        return;
    }
    if (stream.ended) return;
    if (f.operation == Operation::fin) {
        s.api->StreamShutdown(stream.handle, QUIC_STREAM_SHUTDOWN_FLAG_GRACEFUL, 0);
        return;
    }
    auto* packet = new Packet(std::move(f.payload), opening);
    const auto status = f.channel == Channel::motion
        ? s.api->DatagramSend(s.connection, &packet->buffer, 1, QUIC_SEND_FLAG_NONE, packet)
        : s.api->StreamSend(stream.handle, &packet->buffer, 1, QUIC_SEND_FLAG_NONE, packet);
    if (QUIC_FAILED(status)) {
        delete packet;
        if (f.channel != Channel::data) throw WireError("QUIC send");
        if (!stream.ended.exchange(true)) s.push({f.channel, Operation::reset, id, {0, 3, 0, 0, 0}});
    }
}

std::optional<Frame> QuicClient::receive() {
    auto& s = *state_;
    std::lock_guard lock(s.mutex);
    if (s.failed) throw WireError("QUIC connection closed");
    while (!s.incoming.empty()) {
        auto& next = s.incoming.front();
        auto it = s.streams.find(next.streamId);
        if (it != s.streams.end() && next.operation == Operation::data) {
            if (next.payload.size() > it->second.available) return {};
            it->second.available -= static_cast<uint32_t>(next.payload.size());
        }
        s.buffered -= next.payload.size();
        auto f = std::move(next);
        s.incoming.pop_front();
        if (it != s.streams.end() || f.operation == Operation::open ||
            (f.operation == Operation::reset && f.payload[0] == 1)) return f;
    }
    return {};
}

} // namespace dfw
