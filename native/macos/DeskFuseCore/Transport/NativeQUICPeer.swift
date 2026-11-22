import Foundation
// Public Network C handles are thread-safe but lack SDK Sendable annotations.
// Keep that compatibility boundary here; all mutable state is MainActor-owned.
@preconcurrency import Network

/// One authenticated QUIC connection group: Control and reliable input use
/// different bidirectional streams; cumulative Motion uses native Datagram.
/// Only the session initiator creates these singleton channels. No Bulk data
/// is ever placed on this group.
@MainActor
final class NativeQUICPeer: MainBusinessTransport {
    var onTransportReady: @MainActor () throws -> Void = {}
    var onEvent: @MainActor (TCPMuxEvent) throws -> Void = { _ in }
    var onWriteProgress: @MainActor () throws -> Void = {}
    var onFailure: @MainActor (String) -> Void = { _ in }
    let usesDatagrams = true
    var supportsDataStreams: Bool { true }
    private(set) var remoteHost: NWEndpoint.Host?
    private(set) var connectionRoute: NativeConnectionRoute?
    private(set) var isReady = false
    private(set) var isStopped = false
    var isInitiator: Bool { initiator }
    private let group: nw_connection_group_t
    private let initiator: Bool
    private let expected: DeviceID
    private let queue = DispatchQueue(label: "cc.godd.deskfuse.v2.quic-main")
    private var flows: [UUID: Flow] = [:]
    private var channels: [UInt32: UUID] = [:]
    private var nextDataStreamID: UInt32 = 256
    private var peer: DeviceID?
    private var started = false
    private var startedAt: UInt64 = 0
    private var timer: Task<Void, Never>?
    private static let magic = Data("DF2QCH01".utf8)
    private static let queueLimit = 256 * 1024
    private static let datagramLimit = AudioControlMessage.quicMaximumDatagramBytes
    private static let audioQueuePackets = 8
    private static let audioQueueBytes = 16 * 1024
    private static let maximumDataStreams = 8
    private static let maximumFlows = 4 + maximumDataStreams + 4
    private static let dataReceiveLimit = 256 * 1024
    private let streamContext = nw_content_context_create("deskfuse-main-stream")
    private let datagramContext = nw_content_context_create("deskfuse-main-motion")

    private struct QueuedWrite: Sendable {
        let bytes: Data
        /// Absolute monotonic deadline. Audio is valid only while it can still
        /// fit the 40 ms QUIC budget; it is dropped when `pump` is about to
        /// hand it to the socket, not merely when the upper queue overflows.
        let expiresAtNanos: UInt64?
    }

    @MainActor private final class Flow {
        let connection: nw_connection_t
        var channel: TCPChannel?
        var ready = false
        let createdAt = DispatchTime.now().uptimeNanoseconds
        var pending: [QueuedWrite] = []
        var pendingBytes = 0
        var writing = false
        var received = Data()
        var preface = Data()
        var header = Data()
        var streamID: UInt32?
        var paused = false
        var maximumDatagram = NativeQUICPeer.datagramLimit
        init(_ connection: nw_connection_t, channel: TCPChannel?) { self.connection = connection; self.channel = channel }
    }

    init(group: nw_connection_group_t, initiator: Bool, expected: DeviceID) {
        self.group = group; self.initiator = initiator; self.expected = expected
    }
    func authenticatedPeer(expected: DeviceID) throws -> DeviceID {
        guard isReady, !isStopped, peer == expected else { throw ControlProtocolError.identityChanged }
        return expected
    }
    func start() {
        guard !started, !isStopped else { return }; started = true
        startedAt = DispatchTime.now().uptimeNanoseconds
        nw_connection_group_set_queue(group, queue)
        nw_connection_group_set_new_connection_handler(group) { @Sendable [weak self] connection in
            Task { @MainActor in
                guard let self, !self.isStopped else { nw_connection_cancel(connection); return }
                do {
                    guard !self.initiator else { throw ControlProtocolError.unexpectedStream }
                    try self.install(connection, channel: nil)
                } catch {
                    // An unexpected or over-limit inbound stream is isolated to
                    // that stream. It is never proof that the authenticated
                    // Control/Input group failed.
                    nw_connection_cancel(connection)
                }
            }
        }
        nw_connection_group_set_state_changed_handler(group) { @Sendable [weak self] state, error in
            let failure = error.map { String(describing: $0) }
            Task { @MainActor in
                guard let self, !self.isStopped else { return }
                if state == nw_connection_group_state_ready, self.initiator {
                    do { _ = try self.extract(.control) } catch { self.fail(error) }
                } else if state == nw_connection_group_state_failed { self.failText("quic-group:\(failure ?? "unknown")") }
                else if state == nw_connection_group_state_cancelled { self.fail(ControlProtocolError.closed) }
            }
        }
        nw_connection_group_start(group)
        timer = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                guard let self, !self.isStopped else { return }
                let now = DispatchTime.now().uptimeNanoseconds
                if !self.isReady {
                    guard now - self.startedAt >= 5_000_000_000 else { continue }
                    self.fail(ControlProtocolError.handshakeTimeout)
                    return
                }
                self.pruneUnidentifiedFlows(now: now)
            }
        }
    }
    func open(_ channel: TCPChannel, header: Data) throws -> UInt32 {
        guard isReady, !isStopped, initiator, header.isEmpty,
              [.control, .inputControl, .motion, .audio].contains(channel) else { throw TCPMuxError.invalidState }
        let id = UInt32(channel.rawValue)
        // The first Control flow bootstraps group authentication before the
        // common ControlSession asks to open its channel.
        if channel == .control, channels[id] != nil { return id }
        guard channels[id] == nil else { throw TCPMuxError.invalidState }
        return try extract(channel)
    }
    func openDataStream(header: Data) throws -> UInt32 {
        guard isReady, !isStopped, initiator, header.count == MainDataStreamHeader.encodedBytes else {
            throw TCPMuxError.invalidState
        }
        guard dataStreamCount < Self.maximumDataStreams else { throw TCPMuxError.resourceLimit }
        guard nextDataStreamID < .max else { throw TCPMuxError.identifierExhausted }
        let id = nextDataStreamID
        nextDataStreamID += 1
        let options = nw_quic_create_options()
        nw_quic_set_stream_is_unidirectional(options, false)
        guard let connection = nw_connection_group_extract_connection(group, nil, options) else {
            throw TCPMuxError.invalidState
        }
        try install(connection, channel: .data, streamID: id, initial: Self.magic + Data([TCPChannel.data.rawValue]) + header)
        return id
    }
    func enqueueDataStream(_ bytes: Data, on id: UInt32) throws {
        guard let key = channels[id], let flow = flows[key], flow.channel == .data else { throw TCPMuxError.closed }
        guard bytes.count > 0, bytes.count <= TCPFrame.maximumPayload else { throw TCPMuxError.frameTooLarge }
        guard flow.pending.count < 64, bytes.count <= Self.queueLimit - flow.pendingBytes else {
            throw TCPMuxError.backpressure
        }
        flow.pending.append(QueuedWrite(bytes: bytes, expiresAtNanos: nil))
        flow.pendingBytes += bytes.count
        pump(key)
    }
    func consumeDataStream(_ id: UInt32, maximum: Int) throws -> Data {
        guard !isStopped, let key = channels[id], let flow = flows[key],
              flow.channel == .data, maximum > 0 else { throw TCPMuxError.invalidStream }
        let count = min(maximum, flow.received.count)
        let bytes = Data(flow.received.prefix(count))
        flow.received.removeFirst(count)
        if flow.paused, flow.received.count < Self.dataReceiveLimit / 2 {
            flow.paused = false
            readStream(key)
        }
        return bytes
    }
    func closeDataStream(_ id: UInt32) throws {
        guard let key = channels[id], let flow = flows[key], flow.channel == .data else { return }
        dropFlow(key, reason: "data-local-close")
    }
    func containsDataStream(_ id: UInt32) -> Bool {
        guard let key = channels[id], let flow = flows[key] else { return false }
        return flow.channel == .data && !isStopped
    }
    private var dataStreamCount: Int {
        flows.values.filter { $0.channel == .data }.count
    }
    func enqueue(_ bytes: Data, on id: UInt32) throws {
        guard isReady, !isStopped, let key = channels[id], let flow = flows[key] else { throw TCPMuxError.closed }
        guard bytes.count <= TCPFrame.maximumPayload else { throw TCPMuxError.frameTooLarge }
        let now = DispatchTime.now().uptimeNanoseconds
        if flow.channel == .audio {
            guard let inspection = AudioMediaWire.inspect(bytes, maximum: flow.maximumDatagram),
                  inspection.byteCount == bytes.count else { throw TCPMuxError.frameTooLarge }
            // Audio keeps a short, latest-wins ring. A stalled scheduler drops
            // old speech instead of bursting it once the socket is writable.
            // Every packet also carries an absolute deadline checked again by
            // `pump`, so 8 × 5 ms can never become an 80 ms in-socket burst.
            let prefaceCount = flow.pending.first?.bytes.count == 9
                && flow.pending.first?.bytes.prefix(8) == Self.magic ? 1 : 0
            while flow.pending.count - prefaceCount >= Self.audioQueuePackets
                || flow.pendingBytes + bytes.count > Self.audioQueueBytes {
                guard flow.pending.count > prefaceCount else { break }
                let dropped = flow.pending.remove(at: prefaceCount)
                flow.pendingBytes -= dropped.bytes.count
            }
            flow.pending.append(QueuedWrite(
                bytes: bytes,
                expiresAtNanos: now + AudioTransportBudget.quic.maximumDelayNanos
            ))
            flow.pendingBytes += bytes.count
        } else if flow.channel == .motion {
            guard bytes.count <= flow.maximumDatagram, bytes.count >= 4,
                  Int(bytes.littleEndianUInt32(at: 0)) == bytes.count - 4 else { throw InputWireError.tooLarge }
            // Motion is cumulative. Keep at most one latest unsent sample behind
            // the one write already in progress; never queue obsolete positions.
            flow.pending = [QueuedWrite(bytes: bytes, expiresAtNanos: nil)]
            flow.pendingBytes = bytes.count
        } else {
            guard flow.pending.count < 64, bytes.count <= Self.queueLimit - flow.pendingBytes else { throw TCPMuxError.backpressure }
            flow.pending.append(QueuedWrite(bytes: bytes, expiresAtNanos: nil))
            flow.pendingBytes += bytes.count
        }
        pump(key)
    }
    func consume(_ id: UInt32, maximum: Int) throws -> Data {
        guard !isStopped, let key = channels[id], let flow = flows[key], maximum > 0 else { throw TCPMuxError.invalidStream }
        let count = min(maximum, flow.received.count)
        let bytes = Data(flow.received.prefix(count)); flow.received.removeFirst(count)
        return bytes
    }
    func stop() {
        guard !isStopped else { return }; isStopped = true; isReady = false
        timer?.cancel(); timer = nil
        nw_connection_group_set_new_connection_handler(group, nil)
        nw_connection_group_set_state_changed_handler(group, nil)
        for flow in flows.values {
            nw_connection_set_state_changed_handler(flow.connection, nil)
            nw_connection_set_path_changed_handler(flow.connection, nil)
            nw_connection_set_viability_changed_handler(flow.connection, nil)
            nw_connection_cancel(flow.connection)
        }
        flows.removeAll(); channels.removeAll(); nw_connection_group_cancel(group)
    }
    func closeChannel(_ id: UInt32) throws {
        guard let key = channels.removeValue(forKey: id) else { return }
        guard let flow = flows.removeValue(forKey: key) else { return }
        nw_connection_set_state_changed_handler(flow.connection, nil)
        nw_connection_set_path_changed_handler(flow.connection, nil)
        nw_connection_set_viability_changed_handler(flow.connection, nil)
        nw_connection_cancel(flow.connection)
    }
    func containsChannel(_ id: UInt32) -> Bool { channels[id] != nil }
    private func extract(_ channel: TCPChannel) throws -> UInt32 {
        let options = nw_quic_create_options()
        if channel == .motion || channel == .audio { nw_quic_set_stream_is_datagram(options, true) }
        else { nw_quic_set_stream_is_unidirectional(options, false) }
        guard let connection = nw_connection_group_extract_connection(group, nil, options) else { throw ControlProtocolError.unexpectedStream }
        try install(connection, channel: channel, streamID: UInt32(channel.rawValue))
        return UInt32(channel.rawValue)
    }
    private func install(_ connection: nw_connection_t, channel: TCPChannel?, streamID: UInt32? = nil,
                         initial: Data? = nil) throws {
        guard !isStopped, flows.count < Self.maximumFlows else { throw ControlProtocolError.unexpectedStream }
        let key = UUID(), flow = Flow(connection, channel: channel)
        if let channel {
            let id = streamID ?? UInt32(channel.rawValue)
            guard channels[id] == nil else { throw ControlProtocolError.unexpectedStream }
            channels[id] = key
            flow.streamID = id
            if channel != .motion {
                let preface = initial ?? Self.magic + Data([channel.rawValue])
                flow.pending = [QueuedWrite(bytes: preface, expiresAtNanos: nil)]
                flow.pendingBytes = preface.count
            }
        }
        flows[key] = flow
        nw_connection_set_queue(connection, queue)
        nw_connection_set_path_changed_handler(connection) { @Sendable [weak self] _ in
            Task { @MainActor in
                guard let self, !self.isStopped, let flow = self.flows[key], flow.ready else { return }
                do { try self.observeRoute(flow) }
                catch {
                    if flow.channel == .audio || flow.channel == .data { self.dropFlow(key, reason: "media-route", notify: true) }
                    else { self.fail(error) }
                }
            }
        }
        nw_connection_set_viability_changed_handler(connection) { @Sendable [weak self] viable in
            guard !viable else { return }
            Task { @MainActor in
                guard let self, !self.isStopped, self.flows[key]?.ready == true else { return }
                if self.flows[key]?.channel == .audio || self.flows[key]?.channel == .data {
                    self.dropFlow(key, reason: "media-unavailable", notify: true)
                    return
                }
                self.fail(NativePathFailure.unavailable)
            }
        }
        nw_connection_set_state_changed_handler(connection) { @Sendable [weak self] state, error in
            let failure = error.map { String(describing: $0) }
            Task { @MainActor in
                guard let self, !self.isStopped, let flow = self.flows[key] else { return }
                do {
                    if state == nw_connection_state_ready { try self.ready(key, flow: flow) }
                    else if state == nw_connection_state_failed {
                        if flow.channel == nil || flow.channel == .audio || flow.channel == .data {
                            self.dropFlow(key, reason: "stream-flow", notify: flow.channel != nil)
                        }
                        else { self.failText("quic-flow:\(failure ?? "unknown")") }
                    }
                    else if state == nw_connection_state_cancelled {
                        if flow.channel == nil || flow.channel == .audio || flow.channel == .data {
                            self.dropFlow(key, reason: "stream-cancelled", notify: flow.channel != nil)
                        }
                        else { throw ControlProtocolError.closed }
                    }
                } catch {
                    if flow.channel == nil || flow.channel == .audio || flow.channel == .data {
                        self.dropFlow(key, reason: "stream-ready", notify: flow.channel != nil)
                    }
                    else { self.fail(error) }
                }
            }
        }
        nw_connection_start(connection)
    }
    private func ready(_ key: UUID, flow: Flow) throws {
        guard !flow.ready else { throw ControlProtocolError.unexpectedStream }
        let pin = try NativeTLS.authenticatedQUICPeer(flow.connection, expected: expected)
        guard let metadata = nw_connection_copy_protocol_metadata(flow.connection, nw_protocol_copy_quic_definition()) else { throw ControlProtocolError.incompatible }
        let kind = nw_quic_get_stream_type(metadata)
        let datagram = kind == UInt8(nw_quic_stream_type_datagram.rawValue)
        guard datagram || kind == UInt8(nw_quic_stream_type_bidirectional.rawValue) else { throw ControlProtocolError.unexpectedStream }
        if datagram {
            guard flow.channel == nil || flow.channel == .motion || flow.channel == .audio else { throw InputWireError.wrongChannel }
            flow.maximumDatagram = min(Self.datagramLimit, Int(nw_quic_get_stream_usable_datagram_frame_size(metadata)))
            guard flow.maximumDatagram >= 256 else { throw ControlProtocolError.incompatible }
        } else {
            guard flow.channel != .motion, flow.channel != .audio else { throw InputWireError.wrongChannel }
        }
        peer = pin; flow.ready = true
        try observeRoute(flow)
        if let path = nw_connection_copy_current_path(flow.connection), let endpoint = nw_path_copy_effective_remote_endpoint(path),
           nw_endpoint_get_type(endpoint) == nw_endpoint_type_host {
            remoteHost = NWEndpoint.Host(String(cString: nw_endpoint_get_hostname(endpoint)))
        }
        if !isReady {
            isReady = true
            try onTransportReady()
        }
        if datagram { readDatagram(key) } else { readStream(key) }
        pump(key)
    }
    private func observeRoute(_ flow: Flow) throws {
        guard let path = nw_connection_copy_current_path(flow.connection) else { return }
        guard nw_path_get_status(path) == nw_path_status_satisfied else { throw NativePathFailure.unavailable }
        guard let route = NativeConnectionRoute.read(path) else { return }
        if let connectionRoute, connectionRoute != route { throw NativePathFailure.changed }
        connectionRoute = route
    }
    private func identify(_ key: UUID, flow: Flow, channel: TCPChannel) throws {
        guard !initiator, [.control, .inputControl, .motion, .audio].contains(channel), channels[UInt32(channel.rawValue)] == nil else { throw ControlProtocolError.unexpectedStream }
        flow.channel = channel; channels[UInt32(channel.rawValue)] = key
        flow.streamID = UInt32(channel.rawValue)
        try onEvent(.opened(UInt32(channel.rawValue), channel, Data()))
    }
    /// The initiator is the only side allowed to create file streams. A data
    /// stream arriving at the initiator is therefore a protocol violation and
    /// is dropped without touching Control or Input.
    private func identifyData(_ key: UUID, flow: Flow, header: Data) throws {
        guard !initiator, header.count == MainDataStreamHeader.encodedBytes else {
            throw ControlProtocolError.unexpectedStream
        }
        guard dataStreamCount < Self.maximumDataStreams, nextDataStreamID < .max else {
            throw TCPMuxError.resourceLimit
        }
        let id = nextDataStreamID
        nextDataStreamID += 1
        flow.channel = .data
        flow.streamID = id
        flow.header = header
        channels[id] = key
        try onEvent(.opened(id, .data, header))
    }
    private func readStream(_ key: UUID) {
        guard !isStopped, let flow = flows[key] else { return }
        guard !flow.paused else { return }
        let maximum: Int
        if flow.channel == nil {
            maximum = 9 - flow.preface.count
        } else if flow.channel == .data, flow.streamID == nil {
            maximum = MainDataStreamHeader.encodedBytes - flow.header.count
        } else {
            maximum = TCPFrame.maximumPayload
        }
        nw_connection_receive(flow.connection, 1, UInt32(maximum)) { @Sendable [weak self] data, context, complete, error in
            let bytes = data.map { Data($0 as DispatchData) }
            let failure = error.map { String(describing: $0) }
            let final = context.map { nw_content_context_get_is_final($0) } ?? false
            Task { @MainActor in
                guard let self, !self.isStopped, let flow = self.flows[key] else { return }
                do {
                    if let failure {
                        if flow.channel == .audio || flow.channel == .data { self.dropFlow(key, reason: "media-read", notify: true) }
                        else { self.failText("quic-read:\(failure)") }
                        return
                    }
                    if let bytes, !bytes.isEmpty {
                        if flow.channel == nil {
                            flow.preface.append(bytes)
                            if flow.preface.count == 9 {
                                guard flow.preface.prefix(8) == Self.magic,
                                      let channel = TCPChannel(rawValue: flow.preface[8]) else {
                                    throw ControlProtocolError.unexpectedStream
                                }
                                flow.preface.removeAll()
                                if channel == .data {
                                    flow.channel = .data
                                } else {
                                    guard channel != .motion, channel != .audio else {
                                        throw ControlProtocolError.unexpectedStream
                                    }
                                    try self.identify(key, flow: flow, channel: channel)
                                }
                            }
                        } else if flow.channel == .data, flow.streamID == nil {
                            flow.header.append(bytes)
                            if flow.header.count == MainDataStreamHeader.encodedBytes {
                                try self.identifyData(key, flow: flow, header: flow.header)
                            }
                        } else {
                            try self.deliver(bytes, flow: flow)
                        }
                    }
                    if complete && final { throw ControlProtocolError.closed }
                    self.readStream(key)
                } catch {
                    if flow.channel == .audio || flow.channel == .data { self.dropFlow(key, reason: "media-stream", notify: true) }
                    else if flow.channel == nil { self.dropFlow(key, reason: "quic-stream-unidentified") }
                    else { self.fail(error) }
                }
            }
        }
    }
    private func readDatagram(_ key: UUID) {
        guard !isStopped, let flow = flows[key] else { return }
        nw_connection_receive_message(flow.connection) { @Sendable [weak self] data, _, complete, error in
            let bytes = data.map { Data($0 as DispatchData) }
            let failure = error.map { String(describing: $0) }
            Task { @MainActor in
                guard let self, !self.isStopped, let flow = self.flows[key] else { return }
                do {
                    if let failure {
                        if flow.channel == .audio { self.dropFlow(key, reason: "audio-datagram", notify: true) }
                        else { self.failText("quic-datagram:\(failure)") }
                        return
                    }
                    guard complete, let bytes, !bytes.isEmpty else { throw InputWireError.malformed }
                    if flow.channel == nil {
                        try self.identifyDatagram(key, flow: flow, bytes: bytes)
                    } else {
                        guard self.datagramIsValid(bytes, flow: flow) else {
                            // Audio is best-effort: one bad datagram must not
                            // tear down Control or Input on the same group.
                            guard flow.channel == .audio else { throw InputWireError.malformed }
                            self.readDatagram(key)
                            return
                        }
                        do { try self.deliver(bytes, flow: flow) }
                        catch {
                            guard flow.channel == .audio else { throw error }
                            // Best-effort media: the newest packet replaces an
                            // unconsumed older one instead of backpressuring
                            // the whole QUIC group.
                            flow.received = Data()
                        }
                    }
                    self.readDatagram(key)
                } catch {
                    // Identification and media-flow failures are isolated to
                    // this flow. A stray or malformed datagram is never proof
                    // that the authenticated Control/Input group failed.
                    if flow.channel == .audio {
                        self.dropFlow(key, reason: "audio-datagram", notify: true)
                    } else if flow.channel == nil {
                        self.dropFlow(key, reason: "quic-datagram-unidentified")
                    } else {
                        self.fail(error)
                    }
                }
            }
        }
    }
    /// Server-side datagram flows have no operation header. An Audio flow sends
    /// one 9-byte preface (the same magic as a stream preface); a legacy Motion
    /// flow starts directly with a 4-byte length-prefixed sample. Anything else
    /// closes only this flow, never the authenticated group.
    private func identifyDatagram(_ key: UUID, flow: Flow, bytes: Data) throws {
        if bytes.count == 9, bytes.prefix(8) == Self.magic,
           let channel = TCPChannel(rawValue: bytes[bytes.startIndex + 8]),
           channel == .audio || channel == .motion {
            try identify(key, flow: flow, channel: channel)
            return
        }
        guard bytes.count >= 4, bytes.count <= flow.maximumDatagram,
              Int(bytes.littleEndianUInt32(at: 0)) == bytes.count - 4 else {
            dropFlow(key, reason: "quic-datagram-unidentified")
            return
        }
        try identify(key, flow: flow, channel: .motion)
        guard datagramIsValid(bytes, flow: flow) else { throw InputWireError.malformed }
        try deliver(bytes, flow: flow)
    }
    private func datagramIsValid(_ bytes: Data, flow: Flow) -> Bool {
        guard bytes.count <= flow.maximumDatagram else { return false }
        switch flow.channel {
        case .audio:
            guard let inspection = AudioMediaWire.inspect(bytes, maximum: flow.maximumDatagram),
                  inspection.byteCount == bytes.count else { return false }
            return true
        case .motion:
            guard bytes.count >= 4, Int(bytes.littleEndianUInt32(at: 0)) == bytes.count - 4 else { return false }
            return true
        default:
            return false
        }
    }
    private func pruneUnidentifiedFlows(now: UInt64) {
        let expired = flows.compactMap { key, flow in
            let unidentified = flow.channel == nil || (flow.channel == .data && flow.streamID == nil)
            return unidentified && flow.ready && now - flow.createdAt >= 5_000_000_000 ? key : nil
        }
        for key in expired {
            guard let flow = flows.removeValue(forKey: key) else { continue }
            nw_connection_set_state_changed_handler(flow.connection, nil)
            nw_connection_set_path_changed_handler(flow.connection, nil)
            nw_connection_set_viability_changed_handler(flow.connection, nil)
            nw_connection_cancel(flow.connection)
        }
    }
    private func dropFlow(_ key: UUID, reason: String, notify: Bool = false) {
        guard let flow = flows.removeValue(forKey: key) else { return }
        let id = flow.streamID ?? flow.channel.map { UInt32($0.rawValue) }
        if let id { channels.removeValue(forKey: id) }
        nw_connection_set_state_changed_handler(flow.connection, nil)
        nw_connection_set_path_changed_handler(flow.connection, nil)
        nw_connection_set_viability_changed_handler(flow.connection, nil)
        nw_connection_cancel(flow.connection)
        _ = reason
        if notify, let id { try? onEvent(.closed(id)) }
    }
    private func deliver(_ bytes: Data, flow: Flow) throws {
        guard let channel = flow.channel else { throw ControlProtocolError.unexpectedStream }
        if channel == .audio {
            // A datagram flow carries one complete packet. If the owner did not
            // consume the previous packet, replace it with the latest one.
            flow.received = bytes
            try onEvent(.readable(UInt32(channel.rawValue)))
            if !flow.received.isEmpty { flow.received = Data() }
            return
        }
        if channel == .data {
            guard flow.received.count + bytes.count <= Self.dataReceiveLimit else {
                throw TCPMuxError.backpressure
            }
            flow.received.append(bytes)
            guard let id = flow.streamID else { throw ControlProtocolError.unexpectedStream }
            try onEvent(.readable(id))
            if flow.received.count >= Self.dataReceiveLimit { flow.paused = true }
            return
        }
        guard flow.received.isEmpty else { throw ControlProtocolError.backpressure }
        flow.received = bytes
        try onEvent(.readable(UInt32(channel.rawValue)))
        guard flow.received.isEmpty else { throw ControlProtocolError.backpressure }
    }
    private func pump(_ key: UUID) {
        guard !isStopped, let flow = flows[key], flow.ready, !flow.writing else { return }
        let now = DispatchTime.now().uptimeNanoseconds
        while let first = flow.pending.first, let deadline = first.expiresAtNanos, now >= deadline {
            flow.pending.removeFirst()
            flow.pendingBytes -= first.bytes.count
        }
        guard !flow.pending.isEmpty else { return }
        let write = flow.pending.removeFirst(); flow.pendingBytes -= write.bytes.count; flow.writing = true
        let bytes = write.bytes
        let data = bytes.withUnsafeBytes { DispatchData(bytes: $0) }
        let datagram = flow.channel == .motion || flow.channel == .audio
        nw_connection_send(flow.connection, data as dispatch_data_t, datagram ? datagramContext : streamContext, datagram) { @Sendable [weak self] error in
            let failure = error.map { String(describing: $0) }
            Task { @MainActor in
                guard let self, !self.isStopped, let flow = self.flows[key] else { return }
                flow.writing = false
                if let failure {
                    if flow.channel == .audio || flow.channel == .data {
                        self.dropFlow(key, reason: "media-write", notify: true)
                    } else {
                        self.failText("quic-write:\(failure)")
                    }
                    return
                }
                do { try self.onWriteProgress(); self.pump(key) } catch { self.fail(error) }
            }
        }
    }
    private func fail(_ error: any Error) { failText(String(describing: error)) }
    private func failText(_ reason: String) {
        guard !isStopped else { return }; stop(); onFailure(String(reason.prefix(1024)))
    }
}
