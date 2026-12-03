#pragma once

#include <cstdint>
#include <deque>
#include <map>
#include <optional>
#include <vector>

#include "common/bytes.hpp"

namespace dfw {

enum class Channel : std::uint8_t {
    control = 1,
    inputControl = 2,
    motion = 3,
    audio = 4,
    data = 5,
};

enum class Operation : std::uint8_t {
    open = 1,
    data = 2,
    fin = 3,
    reset = 4,
    windowUpdate = 5,
};

enum class ResetReason : std::uint32_t {
    cancelled = 0,
    noResources = 1,
    unsupported = 2,
    failed = 3,
    protocolViolation = 4,
};

struct Frame {
    Channel channel = Channel::control;
    Operation operation = Operation::open;
    std::uint32_t streamId = 0;
    Bytes payload;
};

Bytes encodeFrame(const Frame& frame);

class FrameDecoder {
  public:
    std::vector<Frame> append(std::span<const std::uint8_t> bytes);
    std::size_t buffered() const { return buffer_.size(); }

  private:
    Bytes buffer_;
};

struct MuxEvent {
    enum class Kind { opened, accepted, readable, writable, remoteFinished, reset, closed, rejected };
    Kind kind = Kind::readable;
    std::uint32_t streamId = 0;
    Channel channel = Channel::control;
    Bytes header;
    ResetReason reason = ResetReason::cancelled;
};

// Client-role logical multiplexer. The main session initiator opens the
// Control/InputControl/Motion singletons; the peer only sends OPEN for streams
// this client does not use, which are rejected without touching the main.
class Mux {
  public:
    static constexpr std::uint32_t defaultWindow = 128 * 1024;
    static constexpr std::uint32_t maximumWindow = 256 * 1024;
    static constexpr std::size_t bufferLimit = 8 * 1024 * 1024;
    static constexpr std::size_t maximumPayload = 32 * 1024;

    explicit Mux(bool initiator) : localInitiator_(initiator), nextId_(1) {}

    std::uint32_t open(Channel channel);
    void enqueue(std::uint32_t streamId, std::span<const std::uint8_t> bytes);
    Bytes consume(std::uint32_t streamId, std::size_t maximum);
    bool contains(std::uint32_t streamId) const;
    std::optional<Frame> nextFrame(std::uint64_t now);
    std::vector<MuxEvent> receive(const Frame& frame, std::uint64_t now);
    bool closed() const { return closed_; }
    void close();

    std::size_t activeStreams() const { return streams_.size(); }

  private:
    enum class Opening { requestPending, awaitingAccept, active };

    struct Stream {
        Channel channel = Channel::control;
        Opening opening = Opening::requestPending;
        std::uint32_t receiveWindow = defaultWindow;
        std::uint32_t sendWindow = 0;
        std::uint32_t sendCredit = 0;
        std::uint32_t sentOutstanding = 0;
        std::uint32_t receiveCredit = defaultWindow;
        std::uint32_t consumedCredit = 0;
        std::deque<Bytes> queue;
        std::size_t queuedBytes = 0;
        Bytes received;
        bool localFin = false;
        bool finSent = false;
        bool remoteFin = false;
    };

    std::uint32_t localNextId() {
        std::uint32_t id = nextId_;
        nextId_ += 2;
        return id;
    }

    bool localInitiator_;
    bool closed_ = false;
    std::uint64_t nextId_;
    std::uint32_t highestRemoteId_ = 0;
    std::map<std::uint32_t, Stream> streams_;
    std::deque<Frame> pendingFrames_;
};

}  // namespace dfw
