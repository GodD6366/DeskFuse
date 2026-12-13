#include "common/tls.hpp"

#include <openssl/err.h>
#include <openssl/ssl.h>
#include <openssl/x509.h>

#include <algorithm>
#include <atomic>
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

#ifdef _WIN32
namespace {
std::atomic<int> wsaRefs{0};
}
#endif

void platformNetworkInit() {
#ifdef _WIN32
    // WSAStartup/WSACleanup 基于进程引用计数：每次 shutdown 必须与一次 startup
    // 配对，否则首个 Engine 析构会清掉整个进程的 Winsock，之后 socket() 全部失败
    // （WSANOTINITIALISED）。
    if (wsaRefs.fetch_add(1) == 0) {
        WSADATA data{};
        if (WSAStartup(MAKEWORD(2, 2), &data) != 0) wsaRefs.store(0);
    }
#endif
}

void platformNetworkShutdown() {
#ifdef _WIN32
    int previous = wsaRefs.load();
    while (previous > 0) {
        if (wsaRefs.compare_exchange_weak(previous, previous - 1)) {
            if (previous == 1) WSACleanup();
            return;
        }
    }
#endif
}

TlsLink::TlsLink() = default;

TlsLink::~TlsLink() { close(); }

TlsLink::TlsLink(TlsLink&& other) noexcept
    : socket_(other.socket_),
      ssl(other.ssl),
      closed_(other.closed_),
      peerPin_(other.peerPin_),
      peerName_(std::move(other.peerName_)),
      remoteHost_(std::move(other.remoteHost_)),
      error_(std::move(other.error_)) {
    other.socket_ = -1;
    other.ssl = nullptr;
    other.closed_ = true;
}

TlsLink& TlsLink::operator=(TlsLink&& other) noexcept {
    if (this != &other) {
        close();
        socket_ = other.socket_;
        ssl = other.ssl;
        closed_ = other.closed_;
        peerPin_ = other.peerPin_;
        peerName_ = std::move(other.peerName_);
        remoteHost_ = std::move(other.remoteHost_);
        error_ = std::move(other.error_);
        other.socket_ = -1;
        other.ssl = nullptr;
        other.closed_ = true;
    }
    return *this;
}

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
    SSL_CTX_set_num_tickets(ctx, 0);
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
    if (!state.valid) {
        SSL_set_app_data(handle, nullptr);
        return fail(state.error.empty() ? "peer certificate rejected" : state.error);
    }
    SSL_set_app_data(handle, nullptr);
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
    remoteHost_ = host;
    ERR_clear_error();
    return true;
}

namespace {

int alpnSelectCallback(SSL*, const unsigned char** out, unsigned char* outlen,
                       const unsigned char* in, unsigned int inlen, void* arg) {
    const auto* expected = static_cast<const std::string*>(arg);
    if (!expected || expected->empty()) return SSL_TLSEXT_ERR_NOACK;
    unsigned int pos = 0;
    while (pos < inlen) {
        const unsigned char len = in[pos++];
        if (pos + len > inlen) break;
        if (len == expected->size() && std::memcmp(in + pos, expected->data(), len) == 0) {
            *out = in + pos;
            *outlen = len;
            return SSL_TLSEXT_ERR_OK;
        }
        pos += len;
    }
    return SSL_TLSEXT_ERR_ALERT_FATAL;
}

}  // namespace

bool TlsLink::acceptSocket(std::intptr_t acceptedSocket, const std::string& remoteHost,
                           const Identity& identity, const std::string& alpn,
                           std::optional<DeviceId> expectedPin, std::string* error,
                           int timeoutMs) {
    close();
    auto fail = [&](const std::string& message) {
        error_ = message;
        if (error) *error = message;
        close();
        return false;
    };
    const auto raw = static_cast<RawSocket>(acceptedSocket);
    if (raw == kInvalidSocket) return fail("invalid accepted socket");
    socket_ = acceptedSocket;
    remoteHost_ = remoteHost;
    closed_ = false;
    if (!identity.valid()) return fail("identity unavailable");
    if (!setNonBlocking(raw)) return fail("failed to configure accepted socket");
#ifdef _WIN32
    const int noDelay = 1;
    setsockopt(raw, IPPROTO_TCP, TCP_NODELAY, reinterpret_cast<const char*>(&noDelay), sizeof(noDelay));
#else
    const int noDelay = 1;
    setsockopt(raw, IPPROTO_TCP, TCP_NODELAY, &noDelay, sizeof(noDelay));
#endif

    SSL_CTX* ctx = SSL_CTX_new(TLS_server_method());
    if (!ctx) return fail("TLS server context: " + errorString());
    SSL_CTX_set_min_proto_version(ctx, TLS1_3_VERSION);
    SSL_CTX_set_max_proto_version(ctx, TLS1_3_VERSION);
    SSL_CTX_set_verify(ctx, SSL_VERIFY_PEER | SSL_VERIFY_FAIL_IF_NO_PEER_CERT, verifyCallback);
    SSL_CTX_set_session_cache_mode(ctx, SSL_SESS_CACHE_OFF);
    SSL_CTX_set_options(ctx, SSL_OP_NO_TICKET);
    SSL_CTX_set_num_tickets(ctx, 0);
    if (SSL_CTX_use_certificate(ctx, identity.certificate) != 1 ||
        SSL_CTX_use_PrivateKey(ctx, identity.key) != 1) {
        SSL_CTX_free(ctx);
        return fail("TLS server certificate: " + errorString());
    }
    std::string expectedAlpn = alpn;
    if (!expectedAlpn.empty()) {
        SSL_CTX_set_alpn_select_cb(ctx, alpnSelectCallback, &expectedAlpn);
    }

    SSL* handle = SSL_new(ctx);
    SSL_CTX_free(ctx);
    if (!handle) return fail("TLS server connection: " + errorString());
    ssl = handle;
    VerifyState state;
    state.expected = expectedPin;
    SSL_set_app_data(handle, &state);
    SSL_set_fd(handle, static_cast<int>(raw));
    SSL_set_accept_state(handle);

    const auto deadline = nowMs() + static_cast<std::uint64_t>(timeoutMs);
    while (true) {
        ERR_clear_error();
        const int rc = SSL_accept(handle);
        if (rc == 1) break;
        const int code = SSL_get_error(handle, rc);
        if (code != SSL_ERROR_WANT_READ && code != SSL_ERROR_WANT_WRITE) {
            SSL_set_app_data(handle, nullptr);
            return fail("TLS accept: " + (state.error.empty() ? errorString() : state.error));
        }
        const auto remaining = deadline > nowMs() ? static_cast<int>(deadline - nowMs()) : 0;
        if (remaining <= 0 || !wait(code == SSL_ERROR_WANT_WRITE, remaining)) {
            SSL_set_app_data(handle, nullptr);
            return fail("TLS accept timeout");
        }
    }
    SSL_set_app_data(handle, nullptr);
    if (!state.valid) return fail(state.error.empty() ? "peer certificate rejected" : state.error);
    if (SSL_version(handle) != TLS1_3_VERSION) return fail("peer did not negotiate TLS 1.3");
    const unsigned char* selected = nullptr;
    unsigned int selectedLength = 0;
    SSL_get0_alpn_selected(handle, &selected, &selectedLength);
    if (alpn.empty() || selectedLength != alpn.size() ||
        std::memcmp(selected, alpn.data(), alpn.size()) != 0) {
        return fail("peer selected an unexpected ALPN");
    }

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

TlsListener::~TlsListener() { close(); }

bool TlsListener::listen(std::uint16_t port, std::string* error) {
    close();
    RawSocket s = ::socket(AF_INET, SOCK_STREAM, IPPROTO_TCP);
    if (s == kInvalidSocket) {
        if (error) *error = "cannot open listener socket";
        return false;
    }
    const int yes = 1;
#ifdef _WIN32
    setsockopt(s, SOL_SOCKET, SO_REUSEADDR, reinterpret_cast<const char*>(&yes), sizeof(yes));
#else
    setsockopt(s, SOL_SOCKET, SO_REUSEADDR, &yes, sizeof(yes));
#endif
    if (!setNonBlocking(s)) {
        closeSocket(s);
        if (error) *error = "cannot set non-blocking listener";
        return false;
    }
    sockaddr_in addr{};
    addr.sin_family = AF_INET;
    addr.sin_addr.s_addr = htonl(INADDR_ANY);
    addr.sin_port = htons(port);
    if (::bind(s, reinterpret_cast<const sockaddr*>(&addr), sizeof(addr)) != 0 ||
        ::listen(s, 8) != 0) {
        closeSocket(s);
        if (error) *error = "cannot bind/listen on port " + std::to_string(port);
        return false;
    }
    sockaddr_in actual{};
    socklen_t len = sizeof(actual);
    if (getsockname(s, reinterpret_cast<sockaddr*>(&actual), &len) != 0) {
        closeSocket(s);
        if (error) *error = "getsockname failed";
        return false;
    }
    socket_ = static_cast<std::intptr_t>(s);
    port_ = ntohs(actual.sin_port);
    return port_ > 0;
}

void TlsListener::close() {
    if (socket_ != -1) {
        closeSocket(static_cast<RawSocket>(socket_));
        socket_ = -1;
    }
    port_ = 0;
}

std::unique_ptr<TlsLink> TlsListener::pollAccept(const Identity& identity, const std::string& alpn,
                                                 std::optional<DeviceId> expectedPin,
                                                 std::string* error, int handshakeTimeoutMs) {
    if (socket_ == -1) return nullptr;
    sockaddr_in peerAddr{};
    socklen_t peerLen = sizeof(peerAddr);
    RawSocket client = ::accept(static_cast<RawSocket>(socket_),
                                reinterpret_cast<sockaddr*>(&peerAddr), &peerLen);
    if (client == kInvalidSocket) return nullptr;

    char hostBuf[INET_ADDRSTRLEN]{};
    std::string host;
    if (peerAddr.sin_family == AF_INET &&
        inet_ntop(AF_INET, &peerAddr.sin_addr, hostBuf, sizeof(hostBuf))) {
        host = hostBuf;
    }
    auto link = std::make_unique<TlsLink>();
    if (!link->acceptSocket(static_cast<std::intptr_t>(client), host, identity, alpn,
                            expectedPin, error, handshakeTimeoutMs)) {
        return nullptr;
    }
    return link;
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
