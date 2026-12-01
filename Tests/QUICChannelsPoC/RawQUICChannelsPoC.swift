import DeskFuseCore
import Foundation
// Network's C handles support thread-safe calls, but the SDK's OS_nw_* protocols
// lack Swift Sendable annotations. Keep this compatibility boundary local; all
// probe state is MainActor-owned and ALL C callbacks are explicitly @Sendable.
@preconcurrency import Network
import Security

private struct ChannelReport: Encodable {
    let scope = "single-host-quic-channels-only"
    let passed: Bool
    let detail: String
    let mutualCertificateChecks: Int
    let streamRoles: [UInt8]
    let clientStreamIDs: [UInt64]
    let serverStreamIDs: [UInt64]
    let bulkBytes: Int
    let datagramEchoed: Bool
    let usableDatagramBytes: Int
    let measuredInputLatency = false
    let crossMachineInterop = false
    let protocolFrozen = false
}

/// Public Network C metadata supplies the flow kind absent from the Swift overlay.
/// Still entirely Swift + Network.framework, with no private object bridging.
@MainActor
private final class ChannelsTrial {
    private let clientIdentity: NativeIdentity
    private let serverIdentity: NativeIdentity
    private let queue = DispatchQueue(label: "cc.godd.deskfuse.v2.quic-channels")
    private var listener: nw_listener_t?
    private var clientGroup: nw_connection_group_t?
    private var serverGroup: nw_connection_group_t?
    private var connections: [nw_connection_t] = []
    private var continuation: CheckedContinuation<ChannelReport, Never>?
    private var timer: Task<Void, Never>?
    private var finished = false
    private var checks = 0
    private var echoedRoles: Set<UInt8> = []
    private var serverRoles: Set<UInt8> = []
    private var clientIDs: [UInt64] = []
    private var serverIDs: [UInt64] = []
    private var datagramEchoed = false
    private var usableDatagramBytes = 0
    private let datagram = Data("DeskFuse-v2-datagram-probe".utf8)
    private let sizes: [UInt8: Int] = [1: 64, 2: 128, 3: 1_048_576]
    private let streamContext = nw_content_context_create("deskfuse-probe-stream")
    private let datagramContext = nw_content_context_create("deskfuse-probe-datagram")

    init() throws {
        clientIdentity = try NativeIdentity.ephemeral()
        serverIdentity = try NativeIdentity.ephemeral()
        nw_content_context_set_is_final(streamContext, true)
    }

    func run() async -> ChannelReport {
        let report: ChannelReport = await withCheckedContinuation { continuation in
            self.continuation = continuation
            do { try start() } catch { finish(false, "setup: \(error)") }
        }
        withExtendedLifetime(self) {}
        return report
    }

    private func start() throws {
        let parameters = try NativeTLS.quicParameters(purpose: .main, identity: serverIdentity,
                                                      peer: .pinned(clientIdentity.deviceID)) { [weak self] value in
            Task { @MainActor in self?.verified(value) }
        }
        nw_parameters_set_local_endpoint(parameters, nw_endpoint_create_host("127.0.0.1", "0"))
        guard let listener = nw_listener_create(parameters) else { throw IdentityError.invalidSessionParameters }
        self.listener = listener
        nw_listener_set_queue(listener, queue)
        nw_listener_set_new_connection_group_handler(listener) { @Sendable [weak self] group in
            Task { @MainActor in self?.startGroup(group, client: false) }
        }
        nw_listener_set_state_changed_handler(listener) { @Sendable [weak self] state, error in
            let failure = error.map { String(describing: $0) }
            Task { @MainActor in
                guard let self, !self.finished else { return }
                if state == nw_listener_state_ready, let current = self.listener {
                    do { try self.connect(nw_listener_get_port(current)) } catch { self.finish(false, "client setup: \(error)") }
                } else if state == nw_listener_state_failed { self.finish(false, "listener: \(failure ?? "unknown")") }
            }
        }
        nw_listener_start(listener)
        timer = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(10)) } catch { return }
            self?.finish(false, "timeout waiting for three stream echoes and datagram")
        }
    }

    private func verified(_ value: TLSVerification) {
        guard !finished else { return }
        switch value {
        case .accepted: checks += 1; finishIfComplete()
        case let .rejected(reason): finish(false, "certificate: \(reason)")
        }
    }

    private func connect(_ port: UInt16) throws {
        guard clientGroup == nil else { return }
        let parameters = try NativeTLS.quicParameters(purpose: .main, identity: clientIdentity,
                                                      peer: .pinned(serverIdentity.deviceID)) { [weak self] value in
            Task { @MainActor in self?.verified(value) }
        }
        let endpoint = nw_endpoint_create_host("127.0.0.1", String(port))
        let descriptor = nw_group_descriptor_create_multiplex(endpoint)
        let group = nw_connection_group_create(descriptor, parameters)
        startGroup(group, client: true)
    }

    private func startGroup(_ group: nw_connection_group_t, client: Bool) {
        guard !finished else { nw_connection_group_cancel(group); return }
        if client { clientGroup = group } else { serverGroup = group }
        nw_connection_group_set_queue(group, queue)
        nw_connection_group_set_new_connection_handler(group) { @Sendable [weak self] connection in
            Task { @MainActor in self?.install(connection, client: client, role: nil) }
        }
        nw_connection_group_set_state_changed_handler(group) { @Sendable [weak self] state, error in
            let failure = error.map { String(describing: $0) }
            Task { @MainActor in
                guard let self, !self.finished else { return }
                if state == nw_connection_group_state_ready, client, let current = self.clientGroup { self.openChannels(current) }
                else if state == nw_connection_group_state_failed { self.finish(false, "group: \(failure ?? "unknown")") }
            }
        }
        nw_connection_group_start(group)
    }

    private func openChannels(_ group: nw_connection_group_t) {
        for role: UInt8 in [1, 2, 3] {
            let options = nw_quic_create_options()
            nw_quic_set_stream_is_unidirectional(options, false)
            guard let stream = nw_connection_group_extract_connection(group, nil, options) else {
                finish(false, "stream extract failed"); return
            }
            install(stream, client: true, role: role)
        }
        let options = nw_quic_create_options()
        nw_quic_set_stream_is_datagram(options, true)
        guard let flow = nw_connection_group_extract_connection(group, nil, options) else {
            finish(false, "datagram extract failed"); return
        }
        install(flow, client: true, role: nil)
    }

    private func install(_ connection: nw_connection_t, client: Bool, role: UInt8?) {
        guard !finished, connections.count < 64 else { nw_connection_cancel(connection); return }
        let connectionIndex = connections.count
        connections.append(connection)
        nw_connection_set_queue(connection, queue)
        nw_connection_set_state_changed_handler(connection) { @Sendable [weak self] state, error in
            let failure = error.map { String(describing: $0) }
            Task { @MainActor in
                guard let self, !self.finished else { return }
                let connection = self.connections[connectionIndex]
                if state == nw_connection_state_ready {
                    guard let metadata = nw_connection_copy_protocol_metadata(connection, nw_protocol_copy_quic_definition()) else {
                        self.finish(false, "QUIC metadata absent"); return
                    }
                    let security = nw_quic_copy_sec_protocol_metadata(metadata)
                    guard let alpn = sec_protocol_metadata_get_negotiated_protocol(security), String(cString: alpn) == "deskfuse/2",
                          sec_protocol_metadata_get_negotiated_tls_protocol_version(security) == .TLSv13 else {
                        self.finish(false, "TLS/ALPN mismatch"); return
                    }
                    switch nw_quic_get_stream_type(metadata) {
                    case UInt8(nw_quic_stream_type_datagram.rawValue):
                        self.startDatagram(connection, client: client, metadata: metadata)
                    case UInt8(nw_quic_stream_type_bidirectional.rawValue):
                        if client, let role {
                            self.clientIDs.append(nw_quic_get_stream_id(metadata))
                            self.startClientStream(connection, role: role)
                        } else if !client {
                            self.serverIDs.append(nw_quic_get_stream_id(metadata))
                            self.startServerStream(connection)
                        }
                    default: self.finish(false, "unexpected QUIC flow kind")
                    }
                } else if state == nw_connection_state_failed { self.finish(false, "flow: \(failure ?? "unknown")") }
            }
        }
        nw_connection_start(connection)
    }

    private func frame(_ role: UInt8) -> Data {
        let size = sizes[role] ?? 0
        let length = UInt32(size)
        return Data([role, UInt8(length & 255), UInt8((length >> 8) & 255), UInt8((length >> 16) & 255), UInt8(length >> 24)]) +
            Data((0..<size).map { UInt8(($0 + Int(role)) % 251) })
    }

    private func startClientStream(_ connection: nw_connection_t, role: UInt8) {
        let expected = frame(role)
        read(connection, count: expected.count) { [weak self] received in
            guard let self else { return }
            guard received == expected else { self.finish(false, "stream \(role) payload mismatch"); return }
            self.echoedRoles.insert(role)
            self.finishIfComplete()
        }
        write(connection, data: expected)
    }

    private func startServerStream(_ connection: nw_connection_t) {
        read(connection, count: 5) { [weak self] header in
            guard let self, let role = header.first, let size = self.sizes[role] else {
                self?.finish(false, "unknown probe stream role"); return
            }
            let length = header.dropFirst().reversed().reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
            guard length == size, self.serverRoles.insert(role).inserted else { self.finish(false, "duplicate/invalid stream header"); return }
            self.read(connection, count: size) { [weak self] payload in
                guard let self else { return }
                let received = header + payload
                guard received == self.frame(role) else { self.finish(false, "server integrity mismatch"); return }
                self.write(connection, data: received)
            }
        }
    }

    private func write(_ connection: nw_connection_t, data: Data, offset: Int = 0) {
        guard !finished, offset < data.count else { return }
        guard let connectionIndex = connections.firstIndex(where: { $0 === connection }) else { finish(false, "unowned stream"); return }
        let end = min(offset + 32 * 1024, data.count)
        let slice = data.subdata(in: offset..<end).withUnsafeBytes { DispatchData(bytes: $0) }
        nw_connection_send(connection, slice as dispatch_data_t, streamContext, false) { @Sendable [weak self] error in
            let failure = error.map { String(describing: $0) }
            Task { @MainActor in
                guard let self, !self.finished else { return }
                if let failure { self.finish(false, "stream write: \(failure)") }
                else { self.write(self.connections[connectionIndex], data: data, offset: end) }
            }
        }
    }

    private func read(_ connection: nw_connection_t, count: Int, accumulated: Data = Data(), done: @escaping @MainActor (Data) -> Void) {
        guard let connectionIndex = connections.firstIndex(where: { $0 === connection }) else { finish(false, "unowned stream"); return }
        nw_connection_receive(connection, 1, UInt32(count - accumulated.count)) { @Sendable [weak self] data, context, complete, error in
            let failure = error.map { String(describing: $0) }
            let chunk = data.map { Data($0 as DispatchData) }
            let isFinal = context.map { nw_content_context_get_is_final($0) } ?? false
            Task { @MainActor in
                guard let self, !self.finished else { return }
                if let failure { self.finish(false, "stream read: \(failure)"); return }
                var all = accumulated
                if let chunk { all.append(chunk) }
                if all.count == count { done(all) }
                else if complete && isFinal { self.finish(false, "stream ended early") }
                else { self.read(self.connections[connectionIndex], count: count, accumulated: all, done: done) }
            }
        }
    }

    private func startDatagram(_ connection: nw_connection_t, client: Bool, metadata: nw_protocol_metadata_t) {
        guard let connectionIndex = connections.firstIndex(where: { $0 === connection }) else { finish(false, "unowned datagram"); return }
        let usable = Int(nw_quic_get_stream_usable_datagram_frame_size(metadata))
        usableDatagramBytes = min(usableDatagramBytes == 0 ? 1100 : usableDatagramBytes, usable)
        guard usableDatagramBytes >= datagram.count else { finish(false, "negotiated datagram payload too small"); return }
        nw_connection_receive_message(connection) { @Sendable [weak self] data, _, complete, error in
            let failure = error.map { String(describing: $0) }
            let bytes = data.map { Data($0 as DispatchData) }
            Task { @MainActor in
                guard let self, !self.finished else { return }
                guard failure == nil, complete, bytes == self.datagram else {
                    self.finish(false, "datagram incomplete/mismatch: \(failure ?? "none")"); return
                }
                if client { self.datagramEchoed = true; self.finishIfComplete() }
                else { self.sendDatagram(self.connections[connectionIndex]) }
            }
        }
        if client { sendDatagram(connection) }
    }

    private func sendDatagram(_ connection: nw_connection_t) {
        let bytes = datagram.withUnsafeBytes { DispatchData(bytes: $0) }
        nw_connection_send(connection, bytes as dispatch_data_t, datagramContext, true) { @Sendable [weak self] error in
            let failure = error.map { String(describing: $0) }
            if let failure { Task { @MainActor in self?.finish(false, "datagram send: \(failure)") } }
        }
    }

    private func finishIfComplete() {
        guard echoedRoles == [1, 2, 3], datagramEchoed, checks >= 2 else { return }
        guard checks == 2, Set(clientIDs).count == 3, Set(clientIDs) == Set(serverIDs) else {
            finish(false, "stream identity or mutual certificate check mismatch"); return
        }
        finish(true, "three bidirectional streams and Datagram echoed exactly; Bulk writes paced at 32KiB; public C flow metadata used")
    }

    private func finish(_ passed: Bool, _ detail: String) {
        guard !finished else { return }
        finished = true
        timer?.cancel()
        for connection in connections { nw_connection_cancel(connection) }
        if let clientGroup { nw_connection_group_cancel(clientGroup) }
        if let serverGroup { nw_connection_group_cancel(serverGroup) }
        if let listener { nw_listener_cancel(listener) }
        continuation?.resume(returning: ChannelReport(passed: passed, detail: detail, mutualCertificateChecks: checks,
                                                      streamRoles: echoedRoles.sorted(), clientStreamIDs: clientIDs.sorted(),
                                                      serverStreamIDs: serverIDs.sorted(), bulkBytes: sizes[3] ?? 0,
                                                      datagramEchoed: datagramEchoed, usableDatagramBytes: usableDatagramBytes))
        continuation = nil
    }
}

@main
private struct QUICChannelsPoC {
    @MainActor static func main() async throws {
        let report = await (try ChannelsTrial()).run()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        FileHandle.standardOutput.write(try encoder.encode(report))
        FileHandle.standardOutput.write(Data([10]))
        if !report.passed { exit(1) }
    }
}
