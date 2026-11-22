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
    private(set) var remoteHost: NWEndpoint.Host?
    private(set) var connectionRoute: NativeConnectionRoute?
    private(set) var isReady = false
    private(set) var isStopped = false
    private let group: nw_connection_group_t
    private let initiator: Bool
    private let expected: DeviceID
    private let queue = DispatchQueue(label: "cc.godd.deskfuse.v2.quic-main")
    private var flows: [UUID: Flow] = [:]
    private var channels: [UInt32: UUID] = [:]
    private var peer: DeviceID?
    private var started = false
    private var timer: Task<Void, Never>?
    private static let magic = Data("DF2QCH01".utf8)
    private static let queueLimit = 256 * 1024
    private static let datagramLimit = 1100
    private let streamContext = nw_content_context_create("deskfuse-main-stream")
    private let datagramContext = nw_content_context_create("deskfuse-main-motion")

    @MainActor private final class Flow {
        let connection: nw_connection_t
        var channel: TCPChannel?
        var ready = false
        var pending: [Data] = []
        var pendingBytes = 0
        var writing = false
        var received = Data()
        var preface = Data()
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
        nw_connection_group_set_queue(group, queue)
        nw_connection_group_set_new_connection_handler(group) { @Sendable [weak self] connection in
            Task { @MainActor in
                guard let self, !self.isStopped else { nw_connection_cancel(connection); return }
                do {
                    guard !self.initiator else { throw ControlProtocolError.unexpectedStream }
                    try self.install(connection, channel: nil)
                } catch { nw_connection_cancel(connection); self.fail(error) }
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
            do { try await Task.sleep(for: .seconds(5)) } catch { return }
            guard let self, !self.isStopped, !self.isReady else { return }
            self.fail(ControlProtocolError.handshakeTimeout)
        }
    }
    func open(_ channel: TCPChannel, header: Data) throws -> UInt32 {
        guard isReady, !isStopped, initiator, header.isEmpty,
              [.control, .inputControl, .motion].contains(channel) else { throw TCPMuxError.invalidState }
        let id = UInt32(channel.rawValue)
        // The first Control flow bootstraps group authentication before the
        // common ControlSession asks to open its channel.
        if channel == .control, channels[id] != nil { return id }
        guard channels[id] == nil else { throw TCPMuxError.invalidState }
        return try extract(channel)
    }
    func enqueue(_ bytes: Data, on id: UInt32) throws {
        guard isReady, !isStopped, let key = channels[id], let flow = flows[key] else { throw TCPMuxError.closed }
        guard bytes.count <= TCPFrame.maximumPayload else { throw TCPMuxError.frameTooLarge }
        if flow.channel == .motion {
            guard bytes.count <= flow.maximumDatagram, bytes.count >= 4,
                  Int(bytes.littleEndianUInt32(at: 0)) == bytes.count - 4 else { throw InputWireError.tooLarge }
            // Motion is cumulative. Keep at most one latest unsent sample behind
            // the one write already in progress; never queue obsolete positions.
            flow.pending = [bytes]; flow.pendingBytes = bytes.count
        } else {
            guard flow.pending.count < 64, bytes.count <= Self.queueLimit - flow.pendingBytes else { throw TCPMuxError.backpressure }
            flow.pending.append(bytes); flow.pendingBytes += bytes.count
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
    private func extract(_ channel: TCPChannel) throws -> UInt32 {
        let options = nw_quic_create_options()
        if channel == .motion { nw_quic_set_stream_is_datagram(options, true) }
        else { nw_quic_set_stream_is_unidirectional(options, false) }
        guard let connection = nw_connection_group_extract_connection(group, nil, options) else { throw ControlProtocolError.unexpectedStream }
        try install(connection, channel: channel)
        return UInt32(channel.rawValue)
    }
    private func install(_ connection: nw_connection_t, channel: TCPChannel?) throws {
        guard !isStopped, flows.count < 3 else { throw ControlProtocolError.unexpectedStream }
        let key = UUID(), flow = Flow(connection, channel: channel)
        if let channel {
            let id = UInt32(channel.rawValue)
            guard channels[id] == nil else { throw ControlProtocolError.unexpectedStream }
            channels[id] = key
            if channel != .motion {
                let preface = Self.magic + Data([channel.rawValue])
                flow.pending = [preface]; flow.pendingBytes = preface.count
            }
        }
        flows[key] = flow
        nw_connection_set_queue(connection, queue)
        nw_connection_set_path_changed_handler(connection) { @Sendable [weak self] _ in
            Task { @MainActor in
                guard let self, !self.isStopped, let flow = self.flows[key], flow.ready else { return }
                do { try self.observeRoute(flow) } catch { self.fail(error) }
            }
        }
        nw_connection_set_viability_changed_handler(connection) { @Sendable [weak self] viable in
            guard !viable else { return }
            Task { @MainActor in
                guard let self, !self.isStopped, self.flows[key]?.ready == true else { return }
                self.fail(NativePathFailure.unavailable)
            }
        }
        nw_connection_set_state_changed_handler(connection) { @Sendable [weak self] state, error in
            let failure = error.map { String(describing: $0) }
            Task { @MainActor in
                guard let self, !self.isStopped, let flow = self.flows[key] else { return }
                do {
                    if state == nw_connection_state_ready { try self.ready(key, flow: flow) }
                    else if state == nw_connection_state_failed { self.failText("quic-flow:\(failure ?? "unknown")") }
                    else if state == nw_connection_state_cancelled { throw ControlProtocolError.closed }
                } catch { self.fail(error) }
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
            guard flow.channel == nil || flow.channel == .motion else { throw InputWireError.wrongChannel }
            flow.maximumDatagram = min(Self.datagramLimit, Int(nw_quic_get_stream_usable_datagram_frame_size(metadata)))
            guard flow.maximumDatagram >= 256 else { throw ControlProtocolError.incompatible }
        } else { guard flow.channel != .motion else { throw InputWireError.wrongChannel } }
        peer = pin; flow.ready = true
        try observeRoute(flow)
        if let path = nw_connection_copy_current_path(flow.connection), let endpoint = nw_path_copy_effective_remote_endpoint(path),
           nw_endpoint_get_type(endpoint) == nw_endpoint_type_host {
            remoteHost = NWEndpoint.Host(String(cString: nw_endpoint_get_hostname(endpoint)))
        }
        if !isReady {
            isReady = true; timer?.cancel(); timer = nil
            try onTransportReady()
        }
        if datagram, flow.channel == nil { try identify(key, flow: flow, channel: .motion) }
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
        guard !initiator, [.control, .inputControl, .motion].contains(channel), channels[UInt32(channel.rawValue)] == nil else { throw ControlProtocolError.unexpectedStream }
        flow.channel = channel; channels[UInt32(channel.rawValue)] = key
        try onEvent(.opened(UInt32(channel.rawValue), channel, Data()))
    }
    private func readStream(_ key: UUID) {
        guard !isStopped, let flow = flows[key] else { return }
        let maximum = flow.channel == nil ? 9 - flow.preface.count : TCPFrame.maximumPayload
        nw_connection_receive(flow.connection, 1, UInt32(maximum)) { @Sendable [weak self] data, context, complete, error in
            let bytes = data.map { Data($0 as DispatchData) }
            let failure = error.map { String(describing: $0) }
            let final = context.map { nw_content_context_get_is_final($0) } ?? false
            Task { @MainActor in
                guard let self, !self.isStopped, let flow = self.flows[key] else { return }
                do {
                    if let failure { self.failText("quic-read:\(failure)"); return }
                    if let bytes, !bytes.isEmpty {
                        if flow.channel == nil {
                            flow.preface.append(bytes)
                            if flow.preface.count == 9 {
                                guard flow.preface.prefix(8) == Self.magic, let channel = TCPChannel(rawValue: flow.preface[8]), channel != .motion else { throw ControlProtocolError.unexpectedStream }
                                try self.identify(key, flow: flow, channel: channel); flow.preface.removeAll()
                            }
                        } else { try self.deliver(bytes, flow: flow) }
                    }
                    if complete && final { throw ControlProtocolError.closed }
                    self.readStream(key)
                } catch { self.fail(error) }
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
                    if let failure { self.failText("quic-datagram:\(failure)"); return }
                    guard complete, let bytes, bytes.count >= 4, bytes.count <= flow.maximumDatagram,
                          Int(bytes.littleEndianUInt32(at: 0)) == bytes.count - 4 else { throw InputWireError.malformed }
                    try self.deliver(bytes, flow: flow); self.readDatagram(key)
                } catch { self.fail(error) }
            }
        }
    }
    private func deliver(_ bytes: Data, flow: Flow) throws {
        guard let channel = flow.channel, flow.received.isEmpty else { throw ControlProtocolError.backpressure }
        flow.received = bytes
        try onEvent(.readable(UInt32(channel.rawValue)))
        guard flow.received.isEmpty else { throw ControlProtocolError.backpressure }
    }
    private func pump(_ key: UUID) {
        guard !isStopped, let flow = flows[key], flow.ready, !flow.writing, !flow.pending.isEmpty else { return }
        let bytes = flow.pending.removeFirst(); flow.pendingBytes -= bytes.count; flow.writing = true
        let data = bytes.withUnsafeBytes { DispatchData(bytes: $0) }
        let motion = flow.channel == .motion
        nw_connection_send(flow.connection, data as dispatch_data_t, motion ? datagramContext : streamContext, motion) { @Sendable [weak self] error in
            let failure = error.map { String(describing: $0) }
            Task { @MainActor in
                guard let self, !self.isStopped, let flow = self.flows[key] else { return }
                flow.writing = false
                if let failure { self.failText("quic-write:\(failure)"); return }
                do { try self.onWriteProgress(); self.pump(key) } catch { self.fail(error) }
            }
        }
    }
    private func fail(_ error: any Error) { failText(String(describing: error)) }
    private func failText(_ reason: String) {
        guard !isStopped else { return }; stop(); onFailure(String(reason.prefix(1024)))
    }
}
