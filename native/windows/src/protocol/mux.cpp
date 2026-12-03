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
    std::size_t offset = 0;
    while (buffer_.size() - offset >= 12) {
        const auto* header = buffer_.data() + offset;
        if (!validChannel(header[0]) || !validOperation(header[1]) || header[2] != 0 ||
            header[3] != 0)
            throw WireError("malformed frame");
        const auto streamId = loadLE32(header + 4);
        const auto length = loadLE32(header + 8);
        if (streamId == 0) throw WireError("zero stream");
        if (length > Mux::maximumPayload) throw WireError("frame too large");
        if (buffer_.size() - offset < 12 + length) break;
        Frame frame;
        frame.channel = static_cast<Channel>(header[0]);
        frame.operation = static_cast<Operation>(header[1]);
        frame.streamId = streamId;
        frame.payload.assign(buffer_.begin() + static_cast<std::ptrdiff_t>(offset + 12),
                             buffer_.begin() + static_cast<std::ptrdiff_t>(offset + 12 + length));
        frames.push_back(std::move(frame));
        offset += 12 + length;
    }
    if (offset > 0) buffer_.erase(buffer_.begin(), buffer_.begin() + static_cast<std::ptrdiff_t>(offset));
    return frames;
}

std::uint32_t Mux::open(Channel channel) {
    if (closed_) throw WireError("mux closed");
    if (!localInitiator_ || channel == Channel::data) throw WireError("cannot open channel");
    for (const auto& [id, stream] : streams_) {
        (void)id;
        if (stream.channel == channel) throw WireError("singleton already open");
    }
    const auto id = localNextId();
    if (id == 0) throw WireError("stream id exhausted");
    Stream stream;
    stream.channel = channel;
    stream.opening = Opening::requestPending;
    streams_[id] = std::move(stream);
    return id;
}

void Mux::enqueue(std::uint32_t streamId, std::span<const std::uint8_t> bytes) {
    if (closed_) throw WireError("mux closed");
    auto it = streams_.find(streamId);
    if (it == streams_.end() || it->second.localFin) throw WireError("unknown stream");
    if (bytes.empty()) return;
    if (bytes.size() > bufferLimit || it->second.queuedBytes + bytes.size() > bufferLimit)
        throw WireError("mux queue full");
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

Bytes Mux::consume(std::uint32_t streamId, std::size_t maximum) {
    auto it = streams_.find(streamId);
    if (it == streams_.end() || maximum == 0) return {};
    auto& stream = it->second;
    const auto count = std::min(maximum, stream.received.size());
    Bytes out(stream.received.begin(), stream.received.begin() + static_cast<std::ptrdiff_t>(count));
    stream.received.erase(stream.received.begin(),
                          stream.received.begin() + static_cast<std::ptrdiff_t>(count));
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
            return frame;
        }
        if (stream.consumedCredit > 0) {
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
    // Reliable input first, then Control, then Motion; no audio/data are used.
    const Channel order[] = {Channel::inputControl, Channel::control, Channel::motion};
    for (auto channel : order) {
        for (auto& [id, stream] : streams_) {
            if (stream.channel != channel || stream.opening != Opening::active) continue;
            if (!stream.queue.empty() && stream.sendCredit > 0) {
                auto& chunk = stream.queue.front();
                const auto count = std::min<std::size_t>(chunk.size(), stream.sendCredit);
                Frame frame;
                frame.channel = stream.channel;
                frame.operation = Operation::data;
                frame.streamId = id;
                frame.payload.assign(chunk.begin(), chunk.begin() + static_cast<std::ptrdiff_t>(count));
                stream.sendCredit -= static_cast<std::uint32_t>(count);
                stream.sentOutstanding += static_cast<std::uint32_t>(count);
                stream.queuedBytes -= count;
                if (count == chunk.size()) {
                    stream.queue.pop_front();
                } else {
                    chunk.erase(chunk.begin(), chunk.begin() + static_cast<std::ptrdiff_t>(count));
                }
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
        if (window < 1 || window > maximumWindow) throw WireError("open window");
        if (kind == 0) {
            if (frame.channel != Channel::data) {
                Frame reject;
                reject.channel = frame.channel;
                reject.operation = Operation::open;
                reject.streamId = frame.streamId;
                reject.payload.push_back(2);
                storeLE32(reject.payload, static_cast<std::uint32_t>(ResetReason::noResources));
                pendingFrames_.push_back(std::move(reject));
                MuxEvent event;
                event.kind = MuxEvent::Kind::rejected;
                event.streamId = frame.streamId;
                event.channel = frame.channel;
                event.reason = ResetReason::noResources;
                events.push_back(event);
                return events;
            }
            throw WireError("data streams are not negotiated");
        }
        if (kind == 2) {
            auto it = streams_.find(frame.streamId);
            if (it == streams_.end() || it->second.opening != Opening::awaitingAccept)
                throw WireError("rejected unknown stream");
            events.push_back(MuxEvent{MuxEvent::Kind::rejected, frame.streamId, frame.channel, {}, ResetReason::noResources});
            streams_.erase(it);
            return events;
        }
        if (kind != 1 || frame.payload.size() != 5) throw WireError("open accept");
        auto it = streams_.find(frame.streamId);
        if (it == streams_.end() || it->second.opening != Opening::awaitingAccept)
            throw WireError("accept unknown stream");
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
            if (stream.opening != Opening::active || stream.remoteFin) throw WireError("data state");
            if (frame.payload.empty() || frame.payload.size() > stream.receiveCredit)
                throw WireError("flow control");
            stream.receiveCredit -= static_cast<std::uint32_t>(frame.payload.size());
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
            if (kind > 1) throw WireError("reset kind");
            const auto reason = static_cast<ResetReason>(loadLE32(frame.payload.data() + 1));
            events.push_back(MuxEvent{MuxEvent::Kind::reset, frame.streamId, frame.channel, {}, reason});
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
