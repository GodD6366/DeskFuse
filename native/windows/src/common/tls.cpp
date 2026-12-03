#include "common/tls.hpp"

#include <openssl/err.h>
#include <openssl/ssl.h>
#include <openssl/x509.h>

#include <algorithm>
#include <cstring>
#include <vector>

#ifdef _WIN32
#include <winsock2.h>
#include <ws2tcpip.h>
#else
#include <arpa/inet.h>
#include <fcntl.h>
#include <netdb.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <poll.h>
#include <sys/socket.h>
#include <unistd.h>
#endif

namespace dfw {
namespace {

#ifdef _WIN32
using RawSocket = SOCKET;
constexpr RawSocket kInvalidSocket = INVALID_SOCKET;
int socketError() { return WSAGetLastError(); }
bool wouldBlock(int code) { return code == WSAEWOULDBLOCK || code == WSAEINPROGRESS; }
void closeSocket(RawSocket s) { closesocket(s); }
bool setNonBlocking(RawSocket s) {
    u_long mode = 1;
    return ioctlsocket(s, FIONBIO, &mode) == 0;
}
#else
using RawSocket = int;
constexpr RawSocket kInvalidSocket = -1;
int socketError() { return errno; }
bool wouldBlock(int code) { return code == EAGAIN || code == EWOULDBLOCK || code == EINPROGRESS; }
void closeSocket(RawSocket s) { ::close(s); }
bool setNonBlocking(RawSocket s) {
    const int flags = fcntl(s, F_GETFL, 0);
    return flags >= 0 && fcntl(s, F_SETFL, flags | O_NONBLOCK) == 0;
}
#endif

struct VerifyState {
    std::optional<DeviceId> expected;
    DeviceId actual{};
    bool valid = false;
    std::string error;
};

VerifyState* verifyState(SSL* ssl) {
    return static_cast<VerifyState*>(SSL_get_app_data(ssl));
}

int verifyCallback(int preverified, X509_STORE_CTX* store) {
    (void)preverified;  // Self-signed DeskFuse certificates are not CA chained.
    SSL* ssl = static_cast<SSL*>(X509_STORE_CTX_get_ex_data(
        store, SSL_get_ex_data_X509_STORE_CTX_idx()));
    auto* state = ssl ? verifyState(ssl) : nullptr;
    if (!state) return 0;
    if (X509_STORE_CTX_get_error_depth(store) != 0) {
        state->error = "peer sent a certificate chain";
        return 0;
    }
    X509* cert = X509_STORE_CTX_get_current_cert(store);
    if (!cert) {
        state->error = "peer certificate missing";
        return 0;
    }
    unsigned char* raw = nullptr;
    const int size = i2d_X509(cert, &raw);
    if (size <= 0 || !raw) {
        state->error = "peer certificate encode";
        return 0;
    }
    Bytes der(raw, raw + size);
    OPENSSL_free(raw);
    std::string error;
    auto check = verifyDeskFuseCertificate(der, state->expected, &error);
    if (!check) {
        state->error = error;
        return 0;
    }
    state->actual = check->deviceId;
    state->valid = true;
    return 1;
}

std::string errorString() {
    const unsigned long code = ERR_get_error();
    if (code == 0) return "operation failed";
    char buffer[256];
    ERR_error_string_n(code, buffer, sizeof(buffer));
    ERR_clear_error();
    return buffer;
}

bool waitRaw(RawSocket socket, bool forWrite, int timeoutMs) {
#ifdef _WIN32
    WSAPOLLFD fd{};
    fd.fd = socket;
    fd.events = forWrite ? POLLOUT : POLLIN;
    const int result = WSAPoll(&fd, 1, timeoutMs);
    if (result <= 0) return false;
    return (fd.revents & (POLLIN | POLLOUT | POLLERR | POLLHUP)) != 0;
#else
    pollfd fd{};
    fd.fd = socket;
    fd.events = forWrite ? POLLOUT : POLLIN;
    const int result = ::poll(&fd, 1, timeoutMs);
    if (result <= 0) return false;
    return (fd.revents & (POLLIN | POLLOUT | POLLERR | POLLHUP)) != 0;
#endif
}

}  // namespace

void platformNetworkInit() {
#ifdef _WIN32
    static bool started = false;
    if (!started) {
        WSADATA data{};
        if (WSAStartup(MAKEWORD(2, 2), &data) == 0) started = true;
    }
#endif
}

void platformNetworkShutdown() {
#ifdef _WIN32
    WSACleanup();
#endif
}

TlsLink::TlsLink() = default;

TlsLink::~TlsLink() { close(); }

bool TlsLink::connect(const std::string& host, std::uint16_t port, const Identity& identity,
                      const std::string& alpn, std::optional<DeviceId> expectedPin,
                      std::string* error, int timeoutMs) {
    close();
    auto fail = [&](const std::string& message) {
        error_ = message;
        if (error) *error = message;
        close();
        return false;
    };
    if (!identity.valid()) return fail("identity unavailable");

    addrinfo hints{};
    hints.ai_family = AF_INET;
    hints.ai_socktype = SOCK_STREAM;
    hints.ai_protocol = IPPROTO_TCP;
    addrinfo* results = nullptr;
    const auto service = std::to_string(port);
    const int resolved = getaddrinfo(host.c_str(), service.c_str(), &hints, &results);
    if (resolved != 0 || !results) return fail("cannot resolve " + host);
    RawSocket raw = kInvalidSocket;
    for (auto* candidate = results; candidate; candidate = candidate->ai_next) {
        raw = ::socket(candidate->ai_family, candidate->ai_socktype, candidate->ai_protocol);
        if (raw == kInvalidSocket) continue;
        if (!setNonBlocking(raw)) {
            closeSocket(raw);
            raw = kInvalidSocket;
            continue;
        }
#ifdef _WIN32
        const int noDelay = 1;
        setsockopt(raw, IPPROTO_TCP, TCP_NODELAY, reinterpret_cast<const char*>(&noDelay), sizeof(noDelay));
#else
        const int noDelay = 1;
        setsockopt(raw, IPPROTO_TCP, TCP_NODELAY, &noDelay, sizeof(noDelay));
#endif
        const int rc = ::connect(raw, candidate->ai_addr, static_cast<socklen_t>(candidate->ai_addrlen));
        if (rc == 0) break;
        if (wouldBlock(socketError()) && waitRaw(raw, true, timeoutMs)) {
            int soError = 0;
            socklen_t length = sizeof(soError);
            if (getsockopt(raw, SOL_SOCKET, SO_ERROR, reinterpret_cast<char*>(&soError), &length) == 0 &&
                soError == 0)
                break;
        }
        closeSocket(raw);
        raw = kInvalidSocket;
    }
    freeaddrinfo(results);
    if (raw == kInvalidSocket) return fail("cannot connect to " + host + ":" + service);
    socket_ = static_cast<std::intptr_t>(raw);
    closed_ = false;

    SSL_CTX* ctx = SSL_CTX_new(TLS_client_method());
    if (!ctx) return fail("TLS context: " + errorString());
    SSL_CTX_set_min_proto_version(ctx, TLS1_3_VERSION);
    SSL_CTX_set_max_proto_version(ctx, TLS1_3_VERSION);
    SSL_CTX_set_verify(ctx, SSL_VERIFY_PEER, verifyCallback);
    SSL_CTX_set_session_cache_mode(ctx, SSL_SESS_CACHE_OFF);
    SSL_CTX_set_options(ctx, SSL_OP_NO_TICKET);
    if (SSL_CTX_use_certificate(ctx, identity.certificate) != 1 ||
        SSL_CTX_use_PrivateKey(ctx, identity.key) != 1) {
        SSL_CTX_free(ctx);
        return fail("TLS client certificate: " + errorString());
    }
    if (!alpn.empty()) {
        std::vector<unsigned char> wire;
        wire.push_back(static_cast<unsigned char>(alpn.size()));
        wire.insert(wire.end(), alpn.begin(), alpn.end());
        if (SSL_CTX_set_alpn_protos(ctx, wire.data(), static_cast<unsigned int>(wire.size())) != 0) {
            SSL_CTX_free(ctx);
            return fail("TLS ALPN configuration");
        }
    }
    SSL* handle = SSL_new(ctx);
    SSL_CTX_free(ctx);
    if (!handle) return fail("TLS connection: " + errorString());
    ssl = handle;
    VerifyState state;
    state.expected = expectedPin;
    SSL_set_app_data(handle, &state);
    SSL_set_fd(handle, static_cast<int>(raw));
    SSL_set_connect_state(handle);
    SSL_set_tlsext_host_name(handle, host.c_str());

    const auto deadline = nowMs() + static_cast<std::uint64_t>(timeoutMs);
    while (true) {
        ERR_clear_error();
        const int rc = SSL_connect(handle);
        if (rc == 1) break;
        const int code = SSL_get_error(handle, rc);
        if (code != SSL_ERROR_WANT_READ && code != SSL_ERROR_WANT_WRITE)
            return fail("TLS handshake: " + (state.error.empty() ? errorString() : state.error));
        const auto remaining = deadline > nowMs() ? static_cast<int>(deadline - nowMs()) : 0;
        if (remaining <= 0 || !wait(code == SSL_ERROR_WANT_WRITE, remaining))
            return fail("TLS handshake timeout");
    }
    if (!state.valid) return fail(state.error.empty() ? "peer certificate rejected" : state.error);
    if (SSL_version(handle) != TLS1_3_VERSION) return fail("peer did not negotiate TLS 1.3");
    const unsigned char* selected = nullptr;
    unsigned int selectedLength = 0;
    SSL_get0_alpn_selected(handle, &selected, &selectedLength);
    if (alpn.empty() || selectedLength != alpn.size() ||
        std::memcmp(selected, alpn.data(), alpn.size()) != 0)
        return fail("peer selected an unexpected ALPN");

    X509* peer = SSL_get1_peer_certificate(handle);
    if (!peer) return fail("peer certificate missing");
    unsigned char* rawCert = nullptr;
    const int derSize = i2d_X509(peer, &rawCert);
    X509_free(peer);
    if (derSize <= 0 || !rawCert) return fail("peer certificate encode");
    Bytes der(rawCert, rawCert + derSize);
    OPENSSL_free(rawCert);
    std::string checkError;
    auto check = verifyDeskFuseCertificate(der, expectedPin, &checkError);
    if (!check) return fail(checkError);
    peerPin_ = check->deviceId;
    peerName_ = check->subject;
    ERR_clear_error();
    return true;
}

IoStatus TlsLink::readSome(std::uint8_t* buffer, std::size_t capacity, std::size_t* produced) {
    *produced = 0;
    if (closed_ || !ssl) return IoStatus::closed;
    ERR_clear_error();
    const int rc = SSL_read(static_cast<SSL*>(ssl), buffer, static_cast<int>(std::min<std::size_t>(capacity, 64 * 1024)));
    if (rc > 0) {
        *produced = static_cast<std::size_t>(rc);
        return IoStatus::ok;
    }
    const int code = SSL_get_error(static_cast<SSL*>(ssl), rc);
    if (code == SSL_ERROR_WANT_READ) return IoStatus::wantRead;
    if (code == SSL_ERROR_WANT_WRITE) return IoStatus::wantWrite;
    if (code == SSL_ERROR_ZERO_RETURN) {
        close();
        return IoStatus::closed;
    }
    error_ = errorString();
    close();
    return IoStatus::failed;
}

IoStatus TlsLink::writeSome(const std::uint8_t* buffer, std::size_t length, std::size_t* consumed) {
    *consumed = 0;
    if (closed_ || !ssl) return IoStatus::closed;
    ERR_clear_error();
    const int rc = SSL_write(static_cast<SSL*>(ssl), buffer, static_cast<int>(std::min<std::size_t>(length, 64 * 1024)));
    if (rc > 0) {
        *consumed = static_cast<std::size_t>(rc);
        return IoStatus::ok;
    }
    const int code = SSL_get_error(static_cast<SSL*>(ssl), rc);
    if (code == SSL_ERROR_WANT_READ) return IoStatus::wantRead;
    if (code == SSL_ERROR_WANT_WRITE) return IoStatus::wantWrite;
    error_ = errorString();
    close();
    return IoStatus::failed;
}

bool TlsLink::wait(bool forWrite, int timeoutMs) {
    if (closed_ || socket_ == -1) return false;
    return waitRaw(static_cast<RawSocket>(socket_), forWrite, timeoutMs);
}

bool TlsLink::hasBufferedInput() const {
    return ssl && SSL_pending(static_cast<SSL*>(ssl)) > 0;
}

void TlsLink::close() {
    if (ssl) {
        SSL_free(static_cast<SSL*>(ssl));
        ssl = nullptr;
    }
    if (socket_ != -1) {
        closeSocket(static_cast<RawSocket>(socket_));
        socket_ = -1;
    }
    closed_ = true;
}

}  // namespace dfw
