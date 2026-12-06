#pragma once

#include <cstddef>
#include <cstdint>
#include <memory>
#include <optional>
#include <string>

#include "common/bytes.hpp"
#include "common/crypto.hpp"

namespace dfw {

enum class IoStatus { ok, wantRead, wantWrite, closed, failed };

class TlsLink {
  public:
    TlsLink();
    ~TlsLink();
    TlsLink(const TlsLink&) = delete;
    TlsLink& operator=(const TlsLink&) = delete;
    TlsLink(TlsLink&& other) noexcept;
    TlsLink& operator=(TlsLink&& other) noexcept;

    bool connect(const std::string& host, std::uint16_t port, const Identity& identity,
                 const std::string& alpn, std::optional<DeviceId> expectedPin,
                 std::string* error, int timeoutMs = 6000);
    bool acceptSocket(std::intptr_t acceptedSocket, const std::string& remoteHost,
                      const Identity& identity, const std::string& alpn,
                      std::optional<DeviceId> expectedPin, std::string* error,
                      int timeoutMs = 3000);
    IoStatus readSome(std::uint8_t* buffer, std::size_t capacity, std::size_t* produced);
    IoStatus writeSome(const std::uint8_t* buffer, std::size_t length, std::size_t* consumed);
    // Waits for socket readiness; returns false on timeout or closed socket.
    bool wait(bool forWrite, int timeoutMs);
    bool hasBufferedInput() const;
    bool closed() const { return closed_; }
    const DeviceId& peerPin() const { return peerPin_; }
    std::string peerName() const { return peerName_; }
    std::string remoteHost() const { return remoteHost_; }
    std::string lastError() const { return error_; }
    std::intptr_t nativeSocket() const { return socket_; }

    void close();

  private:
    std::intptr_t socket_ = -1;
    void* ssl = nullptr;
    bool closed_ = true;
    DeviceId peerPin_{};
    std::string peerName_;
    std::string remoteHost_;
    std::string error_;
};

class TlsListener {
  public:
    TlsListener() = default;
    ~TlsListener();
    TlsListener(const TlsListener&) = delete;
    TlsListener& operator=(const TlsListener&) = delete;

    bool listen(std::uint16_t port = 0, std::string* error = nullptr);
    void close();
    bool isOpen() const { return socket_ != -1; }
    std::uint16_t port() const { return port_; }

    // Non-blocking poll: returns nullptr if no incoming client is queued.
    std::unique_ptr<TlsLink> pollAccept(const Identity& identity, const std::string& alpn,
                                        std::optional<DeviceId> expectedPin,
                                        std::string* error = nullptr,
                                        int handshakeTimeoutMs = 3000);

  private:
    std::intptr_t socket_ = -1;
    std::uint16_t port_ = 0;
};

void platformNetworkInit();
void platformNetworkShutdown();

}  // namespace dfw
