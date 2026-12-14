#pragma once

#include "common/crypto.hpp"
#include "protocol/mux.hpp"

namespace dfw {

// Outbound, previously paired main connections only. Pairing, listeners and
// the negotiated transfer link retain the existing pinned TCP transport.
class QuicClient {
  public:
    enum class Result { ready, unavailable, identityRejected };
    QuicClient();
    ~QuicClient();
    Result connect(const Identity& identity, const DeviceId& peer,
                   const std::string& host, std::uint16_t port);
    void submit(Frame frame);
    std::optional<Frame> receive();
  private:
    struct State;
    std::unique_ptr<State> state_;
};

} // namespace dfw
