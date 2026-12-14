#include "protocol/mux.hpp"

#include <algorithm>
#include <cstring>

namespace dfw {
namespace {
bool validChannel(std::uint8_t raw) { return raw >= 1 && raw <= 5; }
bool validOperation(std::uint8_t raw) { return raw >= 1 && raw <= 5; }
}  // namespace

Bytes encodeFrame(const Frame& frame) {
    if (frame.streamId == 0 || frame.payload.size() > Mux::maximumPayload)
        throw WireError("invalid frame");
    Bytes out;
    out.reserve(12 + frame.payload.size());
    out.push_back(static_cast<std::uint8_t>(frame.channel));
    out.push_back(static_cast<std::uint8_t>(frame.operation));
    out.push_back(0);
    out.push_back(0);
    storeLE32(out, frame.streamId);
    storeLE32(out, static_cast<std::uint32_t>(frame.payload.size()));
    append(out, frame.payload);
    return out;
}

std::vector<Frame> FrameDecoder::append(std::span<const std::uint8_t> bytes) {
    if (bytes.size() > 64 * 1024) throw WireError("frame batch too large");
    buffer_.insert(buffer_.end(), bytes.begin(), bytes.end());
    std::vector<Frame> frames;
    while (buffer_.size() - offset_ >= 12) {
        const auto* header = buffer_.data() + offset_;
        if (!validChannel(header[0]) || !validOperation(header[1]) || header[2] != 0 ||
            header[3] != 0)
            throw WireError("malformed frame");
        const auto streamId = loadLE32(header + 4);
        const auto length = loadLE32(header + 8);
        if (streamId == 0) throw WireError("zero stream");
        if (length > Mux::maximumPayload) throw WireError("frame too large");
        if (buffer_.size() - offset_ < 12 + length) break;
        Frame frame;
        frame.channel = static_cast<Channel>(header[0]);
        frame.operation = static_cast<Operation>(header[1]);
        frame.streamId = streamId;
        frame.payload.assign(buffer_.begin() + static_cast<std::ptrdiff_t>(offset_ + 12),
                             buffer_.begin() + static_cast<std::ptrdiff_t>(offset_ + 12 + length));
        frames.push_back(std::move(frame));
        offset_ += 12 + length;
    }
    if (offset_ >= buffer_.size()) {
        buffer_.clear();
        offset_ = 0;
    } else if (offset_ >= 64 * 1024) {
        buffer_.erase(buffer_.begin(), buffer_.begin() + static_cast<std::ptrdiff_t>(offset_));
        offset_ = 0;
    }
    return frames;
}

std::uint32_t Mux::open(Channel channel, std::span<const std::uint8_t> header) {
    if (closed_) throw WireError("mux closed");
    if ((channel != Channel::data && !localInitiator_) || header.size() > 4096 ||
        (channel != Channel::data && !header.empty()))
        throw WireError("cannot open channel");
    if (channel == Channel::data) {
        if (std::count_if(streams_.begin(), streams_.end(), [](const auto& item) {
                return item.second.channel == Channel::data;
            }) >= 8) throw WireError("too many data streams");
    } else {
        for (const auto& [id, stream] : streams_) {
            (void)id;
            if (stream.channel == channel) throw WireError("singleton already open");
        }
    }
    const auto id = localNextId();
    Stream stream;
    stream.channel = channel;
    stream.header.assign(header.begin(), header.end());
    stream.opening = Opening::requestPending;
    streams_[id] = std::move(stream);
    return id;
}

void Mux::enqueue(std::uint32_t streamId, std::span<const std::uint8_t> bytes) {
    if (!canEnqueue(streamId, bytes.size())) throw WireError("stream not writable");
    if (bytes.empty()) return;
    auto it = streams_.find(streamId);
    std::size_t offset = 0;
    while (offset < bytes.size()) {
        const auto count = std::min(maximumPayload, bytes.size() - offset);
        Bytes chunk(bytes.begin() + static_cast<std::ptrdiff_t>(offset),
                    bytes.begin() + static_cast<std::ptrdiff_t>(offset + count));
        it->second.queuedBytes += chunk.size();
        it->second.queue.push_back(std::move(chunk));
        offset += count;
    }
}

bool Mux::canEnqueue(std::uint32_t streamId, std::size_t bytes) const {
    const auto it = streams_.find(streamId);
    if (closed_ || it == streams_.end() || it->second.localFin || it->second.cancelling()) return false;
    const auto limit = it->second.channel == Channel::data ? maximumWindow : bufferLimit;
    return bytes <= limit - it->second.queuedBytes;
}

void Mux::finishData(std::uint32_t streamId) {
    auto it = streams_.find(streamId);
    if (it != streams_.end() && it->second.channel == Channel::data && !it->second.cancelling())
        it->second.localFin = true;
}

void Mux::cancelData(std::uint32_t streamId, ResetReason reason) {
    auto it = streams_.find(streamId);
    if (it == streams_.end() || it->second.channel != Channel::data || it->second.cancelling()) return;
    auto& stream = it->second;
    if (stream.opening == Opening::requestPending) {
        streams_.erase(it);
        return;
    }
    stream.localReset = reason;
    stream.queue.clear();
    stream.queuedBytes = 0;
    stream.received.clear();
    stream.receivedOffset = 0;
}

Bytes Mux::consume(std::uint32_t streamId, std::size_t maximum) {
    auto it = streams_.find(streamId);
    if (it == streams_.end() || maximum == 0 || it->second.cancelling()) return {};
    auto& stream = it->second;
    const auto available = stream.received.size() - stream.receivedOffset;
    if (available == 0) return {};
    const auto count = std::min(maximum, available);
    Bytes out(stream.received.begin() + static_cast<std::ptrdiff_t>(stream.receivedOffset),
              stream.received.begin() + static_cast<std::ptrdiff_t>(stream.receivedOffset + count));
    stream.receivedOffset += count;
    if (stream.receivedOffset >= stream.received.size()) {
        stream.received.clear();
        stream.receivedOffset = 0;
    } else if (stream.receivedOffset >= 64 * 1024) {
        stream.received.erase(stream.received.begin(),
                              stream.received.begin() + static_cast<std::ptrdiff_t>(stream.receivedOffset));
        stream.receivedOffset = 0;
    }
    stream.consumedCredit += static_cast<std::uint32_t>(count);
    return out;
}

bool Mux::contains(std::uint32_t streamId) const { return streams_.contains(streamId); }

std::optional<Frame> Mux::nextFrame(std::uint64_t now) {
    (void)now;
    if (closed_) return std::nullopt;
    if (!pendingFrames_.empty()) {
        auto frame = std::move(pendingFrames_.front());
        pendingFrames_.pop_front();
        return frame;
    }
    for (auto& [id, stream] : streams_) {
        if (stream.opening == Opening::requestPending) {
            stream.opening = Opening::awaitingAccept;
            Frame frame;
            frame.channel = stream.channel;
            frame.operation = Operation::open;
            frame.streamId = id;
            frame.payload.push_back(0);
            storeLE32(frame.payload, stream.receiveWindow);
            append(frame.payload, stream.header);
            stream.header.clear();
            return frame;
        }
        if (stream.opening == Opening::acceptPending) {
            stream.opening = Opening::active;
            Frame frame;
            frame.channel = stream.channel;
            frame.operation = Operation::open;
            frame.streamId = id;
            frame.payload.push_back(1);
            storeLE32(frame.payload, stream.receiveWindow);
            return frame;
        }
        if (stream.cancelling()) {
            Bytes payload;
            if (stream.opening == Opening::active && stream.localReset && !stream.resetSent) {
                stream.resetSent = true;
                payload.push_back(0);
                storeLE32(payload, static_cast<std::uint32_t>(*stream.localReset));
            } else if (stream.remoteReset && !stream.acknowledgementSent) {
                stream.acknowledgementSent = true;
                payload.push_back(1);
                storeLE32(payload, static_cast<std::uint32_t>(*stream.remoteReset));
            }
            if (payload.empty()) continue;
            Frame frame{stream.channel, Operation::reset, id, std::move(payload)};
            if (stream.resetComplete()) streams_.erase(id);
            return frame;
        }
        if (stream.consumedCredit > 0) {
            const bool shouldEmitWindowUpdate =
                stream.channel != Channel::data ||
                stream.consumedCredit >= stream.receiveWindow / 4 ||
                stream.receiveCredit < maximumPayload ||
                stream.remoteFin;
            if (shouldEmitWindowUpdate) {
                const auto credit = stream.consumedCredit;
                stream.consumedCredit = 0;
                stream.receiveCredit += credit;
                Frame frame;
                frame.channel = stream.channel;
                frame.operation = Operation::windowUpdate;
                frame.streamId = id;
                storeLE32(frame.payload, credit);
                return frame;
            }
        }
    }
    const Channel order[] = {Channel::inputControl, Channel::control, Channel::motion, Channel::data};
    for (auto channel : order) {
        auto cursor = channel == Channel::data ? streams_.upper_bound(lastDataId_) : streams_.begin();
        for (std::size_t countStreams = 0; countStreams < streams_.size(); ++countStreams) {
            if (cursor == streams_.end()) cursor = streams_.begin();
            auto& [id, stream] = *cursor++;
            if (stream.channel != channel || stream.opening != Opening::active || stream.cancelling()) continue;
            if (!stream.queue.empty() && stream.sendCredit > 0) {
                auto& chunk = stream.queue.front();
                // A Motion sample maps to one QUIC datagram, including its length.
                if (channel == Channel::motion && chunk.size() > stream.sendCredit) continue;
                const auto count = std::min<std::size_t>(chunk.size(), stream.sendCredit);
                Frame frame;
                frame.channel = stream.channel;
                frame.operation = Operation::data;
                frame.streamId = id;
                stream.sendCredit -= static_cast<std::uint32_t>(count);
                stream.sentOutstanding += static_cast<std::uint32_t>(count);
                stream.queuedBytes -= count;
                if (count == chunk.size()) {
                    frame.payload = std::move(chunk);
                    stream.queue.pop_front();
                } else {
                    frame.payload.assign(chunk.begin(),
                                         chunk.begin() + static_cast<std::ptrdiff_t>(count));
                    chunk.erase(chunk.begin(), chunk.begin() + static_cast<std::ptrdiff_t>(count));
                }
                if (channel == Channel::data) lastDataId_ = id;
                return frame;
            }
            if (stream.queue.empty() && stream.localFin && !stream.finSent) {
                stream.finSent = true;
                Frame frame;
                frame.channel = stream.channel;
                frame.operation = Operation::fin;
                frame.streamId = id;
                return frame;
            }
        }
    }
    return std::nullopt;
}

std::vector<MuxEvent> Mux::receive(const Frame& frame, std::uint64_t now) {
    (void)now;
    if (closed_) throw WireError("mux closed");
    std::vector<MuxEvent> events;
    if (frame.operation == Operation::open) {
        if (frame.payload.size() < 5) throw WireError("open payload");
        const auto kind = frame.payload[0];
        const auto window = loadLE32(frame.payload.data() + 1);
        if (kind == 0) {
            const std::uint32_t expectedRemoteParity = localInitiator_ ? 0u : 1u;
            if (frame.streamId % 2 != expectedRemoteParity || frame.streamId <= highestRemoteId_ ||
                streams_.contains(frame.streamId) || frame.payload.size() > 4101 ||
                (frame.channel != Channel::data && frame.payload.size() != 5) || window < 1 ||
                window > maximumWindow || pendingFrames_.size() >= 128)
                throw WireError("invalid remote open");
            highestRemoteId_ = frame.streamId;

            auto rejectWith = [&](ResetReason reason) {
                Frame reject{frame.channel, Operation::open, frame.streamId, {2}};
                storeLE32(reject.payload, static_cast<std::uint32_t>(reason));
                pendingFrames_.push_back(std::move(reject));
                return events;
            };

            // Client rejects singleton channels opened by server; server accepts client singletons
            // (control, inputControl, motion) and data streams.
            if (frame.channel != Channel::data) {
                if (localInitiator_ || frame.channel == Channel::audio) {
                    return rejectWith(ResetReason::unsupported);
                }
                for (const auto& [existingId, existing] : streams_) {
                    (void)existingId;
                    if (existing.channel == frame.channel) {
                        return rejectWith(ResetReason::protocolViolation);
                    }
                }
            } else {
                const auto dataCount = std::count_if(
                    streams_.begin(), streams_.end(),
                    [](const auto& item) { return item.second.channel == Channel::data; });
                if (dataCount >= 8) return rejectWith(ResetReason::noResources);
            }

            Stream stream;
            stream.channel = frame.channel;
            stream.opening = Opening::acceptPending;
            stream.receiveWindow = defaultWindow;
            stream.receiveCredit = defaultWindow;
            stream.sendWindow = window;
            stream.sendCredit = window;
            Bytes header;
            if (frame.payload.size() > 5) {
                header.assign(frame.payload.begin() + 5, frame.payload.end());
            }
            streams_[frame.streamId] = std::move(stream);
            events.push_back(MuxEvent{MuxEvent::Kind::opened, frame.streamId, frame.channel,
                                      std::move(header), ResetReason::cancelled});
            return events;
        }
        const auto it = streams_.find(frame.streamId);
        if (frame.payload.size() != 5 || it == streams_.end() || it->second.channel != frame.channel ||
            it->second.opening != Opening::awaitingAccept) throw WireError("unknown open reply");
        if (kind == 2) {
            if (window > static_cast<std::uint32_t>(ResetReason::protocolViolation)) throw WireError("invalid rejection");
            events.push_back(MuxEvent{MuxEvent::Kind::rejected, frame.streamId, frame.channel, {}, static_cast<ResetReason>(window)});
            streams_.erase(it);
            return events;
        }
        if (kind != 1 || window < 1 || window > maximumWindow) throw WireError("open accept");
        it->second.opening = Opening::active;
        it->second.sendWindow = window;
        it->second.sendCredit = window;
        events.push_back(MuxEvent{MuxEvent::Kind::accepted, frame.streamId, frame.channel, {}, ResetReason::cancelled});
        return events;
    }
    auto it = streams_.find(frame.streamId);
    if (it == streams_.end() || it->second.channel != frame.channel)
        throw WireError("unknown stream");
    auto& stream = it->second;
    switch (frame.operation) {
        case Operation::data: {
            if (stream.opening != Opening::active || stream.remoteFin || stream.remoteReset || stream.resetAcknowledged)
                throw WireError("data state");
            if (frame.payload.empty() || frame.payload.size() > stream.receiveCredit)
                throw WireError("flow control");
            stream.receiveCredit -= static_cast<std::uint32_t>(frame.payload.size());
            if (stream.cancelling()) break;
            stream.received.insert(stream.received.end(), frame.payload.begin(), frame.payload.end());
            events.push_back(MuxEvent{MuxEvent::Kind::readable, frame.streamId, frame.channel, {}, ResetReason::cancelled});
            break;
        }
        case Operation::windowUpdate: {
            if (frame.payload.size() != 4 || stream.opening != Opening::active)
                throw WireError("window update");
            const auto credit = loadLE32(frame.payload.data());
            if (credit == 0 || credit > stream.sentOutstanding ||
                credit > stream.sendWindow - stream.sendCredit)
                throw WireError("invalid credit");
            stream.sentOutstanding -= credit;
            stream.sendCredit += credit;
            events.push_back(MuxEvent{MuxEvent::Kind::writable, frame.streamId, frame.channel, {}, ResetReason::cancelled});
            break;
        }
        case Operation::fin: {
            if (!frame.payload.empty() || stream.opening != Opening::active || stream.remoteFin)
                throw WireError("fin state");
            stream.remoteFin = true;
            events.push_back(MuxEvent{MuxEvent::Kind::remoteFinished, frame.streamId, frame.channel, {}, ResetReason::cancelled});
            break;
        }
        case Operation::reset: {
            if (frame.payload.size() != 5) throw WireError("reset size");
            const auto kind = frame.payload[0];
            const auto value = loadLE32(frame.payload.data() + 1);
            if (kind > 1 || value > static_cast<std::uint32_t>(ResetReason::protocolViolation))
                throw WireError("reset kind");
            const auto reason = static_cast<ResetReason>(value);
            if (frame.channel != Channel::data) {
                events.push_back(MuxEvent{MuxEvent::Kind::reset, frame.streamId, frame.channel, {}, reason});
                break;
            }
            if (kind == 0) {
                if (stream.remoteReset) throw WireError("duplicate reset");
                stream.remoteReset = reason;
                stream.queue.clear();
                stream.queuedBytes = 0;
                stream.received.clear();
                stream.receivedOffset = 0;
                events.push_back(MuxEvent{MuxEvent::Kind::reset, frame.streamId, frame.channel, {}, reason});
            } else {
                if (!stream.resetSent || stream.resetAcknowledged || stream.localReset != reason)
                    throw WireError("unexpected reset acknowledgement");
                stream.resetAcknowledged = true;
                if (stream.resetComplete()) streams_.erase(it);
            }
            break;
        }
        default:
            throw WireError("unexpected operation");
    }
    return events;
}

void Mux::close() {
    closed_ = true;
    streams_.clear();
    pendingFrames_.clear();
}

}  // namespace dfw
