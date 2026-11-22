import Foundation

public enum TCPResetReason: UInt32, Sendable { case cancelled, noResources, unsupported, failed, protocolViolation }
public enum TCPMuxRole: Sendable { case client, server }
public enum TCPMuxEvent: Equatable, Sendable {
    case opened(UInt32, TCPChannel, Data)
    case accepted(UInt32)
    case rejected(UInt32, TCPResetReason)
    case readable(UInt32)
    case writable(UInt32)
    case remoteFinished(UInt32)
    case reset(UInt32, TCPResetReason)
    case closed(UInt32)
}

/// Single-executor deterministic transport state. Authenticate/Ready BEFORE using
/// business streams. nextFrame transfers exactly ONE frame to the socket owner;
/// that owner must wait for write completion before taking another frame.
public struct TCPMultiplexer: Sendable {
    public static let defaultWindow = 128 * 1024
    public static let maximumWindow = 256 * 1024
    public static let bufferLimit = 8 * 1024 * 1024
    public static let maximumStreams = 64
    public static let dataReservationLimit = bufferLimit - 4 * defaultWindow
    public static let resetDeadline: UInt64 = 1_000
    public static let openDeadline: UInt64 = 5_000
    public static let maximumQueuedFrames = 1024

    private enum Opening: Sendable { case requestPending, awaitingAccept, acceptPending, active }
    private struct QueuedWrite: Sendable {
        var data: Data
        let enqueuedAt: UInt64
        var partiallySent: Bool

        init(_ data: Data, at now: UInt64) {
            self.data = data
            enqueuedAt = now
            partiallySent = false
        }
    }
    private struct Stream: Sendable {
        let channel: TCPChannel
        let receiveWindow: Int
        var opening: Opening
        var openingSince: UInt64?
        var header: Data
        var sendWindow = 0
        var sendCredit = 0
        var sentOutstanding = 0
        var receiveCredit: Int
        var received = Data()
        var consumedCredit = 0
        var queue: [QueuedWrite] = []
        var queuedBytes = 0
        var localFINRequested = false
        var localFINSent = false
        var remoteFIN = false
        var resetAt: UInt64?
        var localReset: TCPResetReason?
        var resetSent = false
        var resetAcknowledged = false
        var remoteReset: TCPResetReason?
        var acknowledgementSent = false
        var cancelling: Bool { resetAt != nil }
    }

    private let role: TCPMuxRole
    private let localSessionInitiator: Bool
    private var nextID: UInt64
    private var highestRemoteID: UInt32 = 0
    private var singletonChannels: Set<TCPChannel> = []
    private var streams: [UInt32: Stream] = [:]
    private var rejections: [TCPFrame] = []
    private var lastNow: UInt64 = 0
    private var controlPeriod: UInt64 = 0
    private var controlCount = 0
    private var scheduleIndex = 0
    private var roundRobin: [TCPChannel: UInt32] = [:]
    /// Events produced outside `receive` (for example a stream reset timeout)
    /// are drained by the socket owner after `tick`. They never include a
    /// Control/Input failure: those still close the whole mux.
    private var pendingEvents: [TCPMuxEvent] = []
    /// Highest audio stream ID that has ever existed on this mux. Audio is a
    /// singleton channel, so any unknown frame on an older audio ID can only
    /// be a late frame from a retired stream. Keeping one high-water mark is
    /// unbounded in time but O(1) in memory, unlike a 5 s ID set that both
    /// forgets the ID and then tears down the whole mux on the next late frame.
    private var highestAudioStreamID: UInt32 = 0
    private var highestDataStreamID: UInt32 = 0
    private let schedule: [TCPChannel] = [.inputControl, .audio, .control, .motion, .inputControl, .audio, .data]
    public private(set) var isClosed = false
    public var activeStreamCount: Int { streams.count }
    public func contains(_ id: UInt32) -> Bool { streams[id] != nil }
    public var reservedReceiveBytes: Int { streams.values.reduce(0) { $0 + $1.receiveWindow } }
    public var queuedSendBytes: Int { streams.values.reduce(0) { $0 + $1.queuedBytes } }
    public var receivedBytes: Int { streams.values.reduce(0) { $0 + $1.received.count } }

    public init(role: TCPMuxRole, localSessionInitiator: Bool) {
        self.role = role
        self.localSessionInitiator = localSessionInitiator
        nextID = role == .client ? 1 : 2
    }

    public mutating func open(_ channel: TCPChannel, header: Data = Data(), window: Int = Self.defaultWindow) throws -> UInt32 {
        try requireOpen()
        guard channel == .data || localSessionInitiator else { throw TCPMuxError.invalidState }
        guard channel == .data || !singletonChannels.contains(channel) else { throw TCPMuxError.invalidState }
        guard validWindow(window), header.count <= 4096, channel == .data || header.isEmpty else { throw TCPMuxError.malformedFrame }
        guard canReserve(channel, window: window) else { throw TCPMuxError.resourceLimit }
        guard nextID <= UInt32.max else { throw TCPMuxError.identifierExhausted }
        let id = UInt32(nextID)
        nextID += 2
        streams[id] = Stream(channel: channel, receiveWindow: window, opening: .requestPending,
                             header: header, receiveCredit: window)
        if channel != .data { singletonChannels.insert(channel) }
        if channel == .audio { highestAudioStreamID = max(highestAudioStreamID, id) }
        if channel == .data { highestDataStreamID = max(highestDataStreamID, id) }
        return id
    }

    /// Bounded enqueue. Caller chunks large objects and waits on returned credit;
    /// a backpressure error is retryable and does not discard existing queued data.
    public mutating func enqueue(_ data: Data, on id: UInt32) throws {
        try enqueue(data, on: id, now: lastNow)
    }

    /// `now` uses the same millisecond clock as `tick`/`nextFrame`. Audio
    /// frames carry this timestamp so the scheduler can drop stale speech at
    /// the moment a frame would actually enter the socket.
    public mutating func enqueue(_ data: Data, on id: UInt32, now: UInt64) throws {
        try requireOpen()
        guard var stream = streams[id], !stream.cancelling, !stream.localFINRequested else { throw TCPMuxError.invalidState }
        guard data.count > 0, data.count <= TCPFrame.maximumPayload else { throw TCPMuxError.frameTooLarge }
        guard stream.queuedBytes + data.count <= Self.maximumWindow,
              queuedSendBytes + data.count <= Self.bufferLimit, stream.queue.count < 64,
              streams.values.reduce(0, { $0 + $1.queue.count }) < Self.maximumQueuedFrames else { throw TCPMuxError.backpressure }
        if stream.channel == .data {
            let queuedData = streams.values.filter { $0.channel == .data }.reduce(0) { $0 + $1.queuedBytes }
            guard queuedData + data.count <= Self.dataReservationLimit else { throw TCPMuxError.backpressure }
            guard streams.values.filter({ $0.channel == .data }).reduce(0, { $0 + $1.queue.count }) < Self.maximumQueuedFrames - 64 else {
                throw TCPMuxError.backpressure
            }
        }
        stream.queue.append(QueuedWrite(data, at: now))
        stream.queuedBytes += data.count
        streams[id] = stream
    }

    public mutating func finish(_ id: UInt32) throws {
        try requireOpen()
        guard var stream = streams[id], !stream.cancelling, !stream.localFINRequested else { throw TCPMuxError.invalidState }
        stream.localFINRequested = true
        streams[id] = stream
    }

    public mutating func cancel(_ id: UInt32, reason: TCPResetReason = .cancelled, now: UInt64) throws {
        try tick(now: now)
        guard var stream = streams[id], !stream.cancelling else { throw TCPMuxError.invalidState }
        if stream.channel == .control || stream.channel == .inputControl { close(); throw TCPMuxError.criticalStreamClosed }
        // A request not yet submitted can be reclaimed locally; its ID stays spent.
        if stream.opening == .requestPending {
            if stream.channel == .audio { singletonChannels.remove(.audio) }
            streams.removeValue(forKey: id)
            return
        }
        stream.localReset = reason
        stream.resetAt = now
        discardBuffers(&stream)
        streams[id] = stream
    }

    public mutating func consume(_ id: UInt32, maximum: Int) throws -> Data {
        try requireOpen()
        guard maximum > 0, var stream = streams[id], !stream.cancelling else { throw TCPMuxError.invalidState }
        let count = min(maximum, stream.received.count)
        let bytes = Data(stream.received.prefix(count))
        stream.received = Data(stream.received.dropFirst(count))
        stream.consumedCredit += count
        streams[id] = stream
        return bytes
    }

    public mutating func receive(_ frame: TCPFrame, now: UInt64) throws -> [TCPMuxEvent] {
        try tick(now: now)
        var events = drainEvents()
        do {
            if frame.operation != .data {
                if now - controlPeriod >= 1_000 { controlPeriod = now; controlCount = 0 }
                controlCount += 1
                guard controlCount <= 16_384 else { throw TCPMuxError.controlFlood }
            }
            if streams[frame.streamID] == nil, frame.channel == .audio,
               frame.streamID <= highestAudioStreamID {
                return events
            }
            if streams[frame.streamID] == nil, frame.channel == .data,
               frame.streamID <= highestDataStreamID {
                return events
            }
            if frame.operation == .open {
                events.append(contentsOf: try receiveOpen(frame))
                return events
            }
            guard var stream = streams[frame.streamID], stream.channel == frame.channel else { throw TCPMuxError.invalidStream }
            switch frame.operation {
            case .data:
                guard stream.opening == .active, !stream.remoteFIN, stream.remoteReset == nil, !stream.resetAcknowledged,
                      !frame.payload.isEmpty, frame.payload.count <= stream.receiveCredit else { throw TCPMuxError.invalidCredit }
                stream.receiveCredit -= frame.payload.count
                if !stream.cancelling {
                    stream.received.append(frame.payload)
                    events = [.readable(frame.streamID)]
                }
            case .windowUpdate:
                guard frame.payload.count == 4, stream.opening == .active else { throw TCPMuxError.invalidCredit }
                let count = Int(frame.payload.littleEndianUInt32(at: 0))
                guard count > 0, count <= stream.sentOutstanding, count <= stream.sendWindow - stream.sendCredit else {
                    throw TCPMuxError.invalidCredit
                }
                stream.sentOutstanding -= count
                stream.sendCredit += count
                if !stream.cancelling { events = [.writable(frame.streamID)] }
            case .fin:
                guard frame.payload.isEmpty, stream.opening == .active, !stream.remoteFIN, stream.remoteReset == nil else {
                    throw TCPMuxError.invalidState
                }
                if stream.channel == .control || stream.channel == .inputControl { throw TCPMuxError.criticalStreamClosed }
                stream.remoteFIN = true
                events = [.remoteFinished(frame.streamID)]
            case .reset:
                guard frame.payload.count == 5, let kind = frame.payload.first, kind <= 1,
                      let reason = TCPResetReason(rawValue: frame.payload.littleEndianUInt32(at: 1)) else { throw TCPMuxError.malformedFrame }
                if stream.channel == .control || stream.channel == .inputControl { throw TCPMuxError.criticalStreamClosed }
                if kind == 0 {
                    guard stream.remoteReset == nil else { throw TCPMuxError.invalidState }
                    stream.remoteReset = reason
                    stream.resetAt = stream.resetAt ?? now
                    discardBuffers(&stream)
                    events = [.reset(frame.streamID, reason)]
                } else {
                    guard stream.resetSent, !stream.resetAcknowledged, reason == stream.localReset else { throw TCPMuxError.invalidState }
                    stream.resetAcknowledged = true
                }
            case .open: break
            }
            streams[frame.streamID] = stream
            if reclaim(frame.streamID) { events.append(.closed(frame.streamID)) }
            return events
        } catch {
            // A bad `.data` frame is isolated to that stream. Control, Input,
            // Motion and socket decoding failures still close the mux.
            guard frame.channel == .data else { close(); throw error }
            isolateDataStream(frame.streamID, at: now)
            events.append(contentsOf: drainEvents())
            return events
        }
    }

    /// Events from `tick` or an isolated stream, consumed by the socket owner.
    public mutating func drainEvents() -> [TCPMuxEvent] {
        let result = pendingEvents
        pendingEvents.removeAll()
        return result
    }

    /// Returns one serialized frame, preserving per-stream byte/FIN order. Metadata
    /// has bounded work (<=64 streams); weighted channel rotation reserves Control
    /// and Data turns while preferring reliable input/audio over Bulk.
    public mutating func nextFrame(now: UInt64) throws -> TCPFrame? {
        try tick(now: now)
        if !rejections.isEmpty { return rejections.removeFirst() }
        for id in streams.keys.sorted() {
            guard var stream = streams[id] else { continue }
            let frame: TCPFrame?
            if stream.opening == .requestPending {
                stream.opening = .awaitingAccept
                stream.openingSince = now
                frame = try make(stream, id, .open, Data([0]) + UInt32(stream.receiveWindow).littleEndianData + stream.header)
                stream.header = Data()
            } else if stream.opening == .acceptPending {
                stream.opening = .active
                frame = try make(stream, id, .open, Data([1]) + UInt32(stream.receiveWindow).littleEndianData)
            } else if let reason = stream.localReset, !stream.resetSent {
                stream.resetSent = true
                frame = try make(stream, id, .reset, Data([0]) + reason.rawValue.littleEndianData)
            } else if let reason = stream.remoteReset, !stream.acknowledgementSent {
                stream.acknowledgementSent = true
                frame = try make(stream, id, .reset, Data([1]) + reason.rawValue.littleEndianData)
            } else if !stream.cancelling && stream.consumedCredit > 0 {
                let credit = stream.consumedCredit
                stream.receiveCredit += credit
                stream.consumedCredit = 0
                frame = try make(stream, id, .windowUpdate, UInt32(credit).littleEndianData)
            } else { frame = nil }
            streams[id] = stream
            if let frame { _ = reclaim(id); return frame }
        }
        for _ in 0..<schedule.count {
            let channel = schedule[scheduleIndex]
            scheduleIndex = (scheduleIndex + 1) % schedule.count
            let ids = streams.keys.filter { streams[$0]?.channel == channel }.sorted()
            let last = roundRobin[channel] ?? 0
            let ordered = ids.filter { $0 > last } + ids.filter { $0 <= last }
            for id in ordered {
                guard var stream = streams[id], stream.opening == .active, !stream.cancelling else { continue }
                expireQueuedAudio(&stream, now: now)
                let frame: TCPFrame?
                if let first = stream.queue.first, stream.sendCredit > 0 {
                    let count = min(first.data.count, stream.sendCredit)
                    let payload = Data(first.data.prefix(count))
                    if count == first.data.count {
                        stream.queue.removeFirst()
                    } else {
                        stream.queue[0].data = Data(first.data.dropFirst(count))
                        stream.queue[0].partiallySent = true
                    }
                    stream.queuedBytes -= count
                    stream.sendCredit -= count
                    stream.sentOutstanding += count
                    frame = try make(stream, id, .data, payload)
                } else if stream.queue.isEmpty, stream.localFINRequested, !stream.localFINSent {
                    if channel == .control || channel == .inputControl { close(); throw TCPMuxError.criticalStreamClosed }
                    stream.localFINSent = true
                    frame = try make(stream, id, .fin)
                } else { frame = nil }
                streams[id] = stream
                if let frame { roundRobin[channel] = id; _ = reclaim(id); return frame }
            }
        }
        return nil
    }

    public mutating func tick(now: UInt64) throws {
        try requireOpen()
        guard now >= lastNow else { close(); throw TCPMuxError.clockRegression }
        lastNow = now
        var abandoned: [UInt32] = []
        var criticalFailure: TCPMuxError?
        for (id, stream) in streams {
            let resetExpired = stream.resetAt.map { now - $0 >= Self.resetDeadline } ?? false
            let openExpired = stream.openingSince.map { now - $0 >= Self.openDeadline } ?? false
            guard resetExpired || openExpired else { continue }
            switch stream.channel {
            case .control, .inputControl, .motion:
                criticalFailure = resetExpired ? .resetTimeout : .streamOpenTimeout
            case .data, .audio:
                abandoned.append(id)
            }
        }
        if let criticalFailure {
            close()
            throw criticalFailure
        }
        for id in abandoned {
            abandon(id)
        }
    }

    public mutating func close() {
        isClosed = true
        streams.removeAll()
        rejections.removeAll()
        pendingEvents.removeAll()
        singletonChannels.removeAll()
        highestAudioStreamID = 0
        highestDataStreamID = 0
    }

    private mutating func receiveOpen(_ frame: TCPFrame) throws -> [TCPMuxEvent] {
        guard frame.payload.count >= 5, let kind = frame.payload.first, kind <= 2 else { throw TCPMuxError.malformedFrame }
        let value = Int(frame.payload.littleEndianUInt32(at: 1))
        if kind == 0 {
            let remoteParity: UInt32 = role == .client ? 0 : 1
            guard frame.streamID % 2 == remoteParity, frame.streamID > highestRemoteID, streams[frame.streamID] == nil,
                  validWindow(value), frame.payload.count <= 4101,
                  frame.channel == .data || frame.payload.count == 5 else { throw TCPMuxError.invalidStream }
            highestRemoteID = frame.streamID
            if frame.channel != .data {
                guard !localSessionInitiator, !singletonChannels.contains(frame.channel) else { throw TCPMuxError.invalidStream }
                singletonChannels.insert(frame.channel)
            }
            guard canReserve(frame.channel, window: Self.defaultWindow) else {
                if frame.channel == .audio { singletonChannels.remove(.audio) }
                guard rejections.count < 128 else { throw TCPMuxError.controlFlood }
                rejections.append(try TCPFrame(channel: frame.channel, operation: .open, streamID: frame.streamID,
                                               payload: Data([2]) + TCPResetReason.noResources.rawValue.littleEndianData))
                return [.rejected(frame.streamID, .noResources)]
            }
            var stream = Stream(channel: frame.channel, receiveWindow: Self.defaultWindow, opening: .acceptPending,
                                header: Data(), receiveCredit: Self.defaultWindow)
            stream.sendWindow = value
            stream.sendCredit = value
            streams[frame.streamID] = stream
            if frame.channel == .audio {
                highestAudioStreamID = max(highestAudioStreamID, frame.streamID)
            }
            if frame.channel == .data {
                highestDataStreamID = max(highestDataStreamID, frame.streamID)
            }
            return [.opened(frame.streamID, frame.channel, Data(frame.payload.dropFirst(5)))]
        }
        guard frame.payload.count == 5, var stream = streams[frame.streamID], stream.channel == frame.channel,
              stream.opening == .awaitingAccept else { throw TCPMuxError.invalidState }
        if kind == 2 {
            guard let reason = TCPResetReason(rawValue: UInt32(value)) else { throw TCPMuxError.malformedFrame }
            if stream.channel == .audio { singletonChannels.remove(.audio) }
            streams.removeValue(forKey: frame.streamID)
            return [.rejected(frame.streamID, reason)]
        }
        guard validWindow(value) else { throw TCPMuxError.invalidCredit }
        stream.opening = .active
        stream.openingSince = nil
        stream.sendWindow = value
        stream.sendCredit = value
        streams[frame.streamID] = stream
        return [.accepted(frame.streamID)]
    }

    private func canReserve(_ channel: TCPChannel, window: Int) -> Bool {
        guard streams.count < Self.maximumStreams, reservedReceiveBytes + window <= Self.bufferLimit else { return false }
        if channel == .data {
            let data = streams.values.filter { $0.channel == .data }
            return data.count < 60 && data.reduce(0, { $0 + $1.receiveWindow }) + window <= Self.dataReservationLimit
        }
        return true
    }

    private mutating func reclaim(_ id: UInt32) -> Bool {
        guard let stream = streams[id] else { return false }
        let complete: Bool
        if stream.cancelling {
            complete = (stream.localReset == nil || stream.resetAcknowledged) &&
                (stream.remoteReset == nil || stream.acknowledgementSent)
        } else {
            complete = stream.localFINSent && stream.remoteFIN && stream.received.isEmpty &&
                stream.consumedCredit == 0 && stream.sentOutstanding == 0
        }
        if complete {
            // Only Audio is renegotiable on the same main connection. Motion,
            // Control and Input keep their original singleton lifetime.
            if stream.channel == .audio { singletonChannels.remove(.audio) }
            streams.removeValue(forKey: id)
        }
        return complete
    }

    /// Audio isolation: release the singleton slot without closing
    /// Control/Input. `highestAudioStreamID` permanently fences late frames for
    /// this retired ID, so no per-ID tombstone set is needed.
    private mutating func abandon(_ id: UInt32) {
        guard let stream = streams.removeValue(forKey: id) else { return }
        if stream.channel == .audio { singletonChannels.remove(.audio) }
        if stream.channel == .data {
            highestDataStreamID = max(highestDataStreamID, id)
        }
        pendingEvents.append(.closed(id))
    }

    /// A stream-scoped fault is answered with a reset and a closed event. The
    /// mux and every other stream keep running; a stale data ID is ignored.
    private mutating func isolateDataStream(_ id: UInt32, at now: UInt64) {
        guard var stream = streams[id], stream.channel == .data else { return }
        highestDataStreamID = max(highestDataStreamID, id)
        if stream.opening == .requestPending {
            streams.removeValue(forKey: id)
            pendingEvents.append(.closed(id))
            return
        }
        if stream.remoteReset == nil {
            stream.remoteReset = .protocolViolation
            stream.resetAt = stream.resetAt ?? now
            discardBuffers(&stream)
            streams[id] = stream
            pendingEvents.append(.reset(id, .protocolViolation))
        }
    }

    /// Drop whole, never-started Audio frames that are already past the TCP
    /// media budget. A frame whose first bytes have already entered the socket
    /// must keep its remainder: truncating it would desynchronise the peer's
    /// length-prefixed stream. Such a partially sent frame is completed as-is.
    private func expireQueuedAudio(_ stream: inout Stream, now: UInt64) {
        guard stream.channel == .audio else { return }
        let ttl = AudioTransportBudget.tcp.maximumDelayNanos / 1_000_000
        while let first = stream.queue.first, !first.partiallySent,
              now >= first.enqueuedAt, now - first.enqueuedAt > ttl {
            stream.queue.removeFirst()
            stream.queuedBytes -= first.data.count
        }
    }

    private func discardBuffers(_ stream: inout Stream) {
        stream.queue.removeAll()
        stream.queuedBytes = 0
        stream.received = Data()
        // Credits already sent remain accounted until cancellation's fence ACK.
        stream.consumedCredit = 0
    }

    private func validWindow(_ value: Int) -> Bool { value > 0 && value <= Self.maximumWindow }
    private func requireOpen() throws { if isClosed { throw TCPMuxError.closed } }
    private func make(_ stream: Stream, _ id: UInt32, _ op: TCPOperation, _ payload: Data = Data()) throws -> TCPFrame {
        try TCPFrame(channel: stream.channel, operation: op, streamID: id, payload: payload)
    }
}
