import DeskFuseCore
import Foundation
import Network
import Security

private enum TrialKind: String, CaseIterable {
    case mutualPins, wrongServerPin, wrongClientPin, missingClientCertificate
    case pairingWindow, expiredPairingWindow

    var expectsEcho: Bool { self == .mutualPins || self == .pairingWindow }
    var isPairing: Bool { self == .pairingWindow || self == .expiredPairingWindow }
}

private struct TrialReport: Encodable, Sendable {
    let transport: NativeTransport
    let scenario: String
    let passed: Bool
    let detail: String
    let clientReady: Bool
    let serverReady: Bool
    let peerCertificateChecks: Int
    let payloadEchoed: Bool
    let expectedALPN: String
    let tls13ALPNChecks: Int
}

@MainActor
private final class LoopbackTrial {
    private let transport: NativeTransport
    private let kind: TrialKind
    private let serverIdentity: NativeIdentity
    private let clientIdentity: NativeIdentity
    private let wrongIdentity: NativeIdentity
    private let queue = DispatchQueue(label: "cc.godd.deskfuse.v2.loopback")
    private var listener: NWListener?
    private var client: NWConnection?
    private var server: NWConnection?
    private var clientGroup: NWConnectionGroup?
    private var serverGroup: NWConnectionGroup?
    private var datagramFlows: [NWConnection] = []
    private var acceptedStreams: [NWConnection] = []
    private var continuation: CheckedContinuation<TrialReport, Never>?
    private var timer: Task<Void, Never>?
    private var clientReady = false
    private var serverReady = false
    private var checks = 0
    private var protocolChecks = 0
    private var finished = false
    private var startedPayload = false
    private var serverReads: Set<ObjectIdentifier> = []
    private var rejected: String?
    private var failure: String?
    private let payload = Data("DeskFuse v2 native mTLS loopback".utf8)
    private var purpose: ConnectionPurpose { kind.isPairing ? .pairing : .main }

    private func authentication(pin: DeviceID) -> PeerAuthentication {
        if kind.isPairing {
            return .pairingWindow(deadline: .now.advanced(by: .seconds(kind == .expiredPairingWindow ? -1 : 120)))
        }
        return .pinned(pin)
    }

    private func trace(_ message: String) {
        if ProcessInfo.processInfo.environment["DESKFUSE_POC_TRACE"] == "1" {
            FileHandle.standardError.write(Data("\(transport.rawValue)/\(kind.rawValue): \(message)\n".utf8))
        }
    }

    init(transport: NativeTransport, kind: TrialKind) throws {
        self.transport = transport
        self.kind = kind
        serverIdentity = try NativeIdentity.ephemeral()
        clientIdentity = try NativeIdentity.ephemeral()
        wrongIdentity = try NativeIdentity.ephemeral()
    }

    func run() async -> TrialReport {
        let report: TrialReport = await withCheckedContinuation { continuation in
            self.continuation = continuation
            do { try start() }
            catch { finish(false, "setup: \(error)") }
        }
        withExtendedLifetime(self) {}
        return report
    }

    private func observe(_ value: TLSVerification) {
        guard !finished else { return }
        checks += 1
        if case let .rejected(message) = value { rejected = message }
        evaluateFailure()
    }

    private func start() throws {
        let expectedClient = kind == .wrongClientPin ? wrongIdentity.deviceID : clientIdentity.deviceID
        let serverParameters = try NativeTLS.parameters(transport: transport, purpose: purpose, identity: serverIdentity,
                                                        peer: authentication(pin: expectedClient)) { [weak self] value in
            Task { @MainActor in self?.observe(value) }
        }
        // Bind the listener to loopback only, on an OS-assigned ephemeral port.
        serverParameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        let listener = try NWListener(using: serverParameters)
        self.listener = listener
        if transport == .quic {
            listener.newConnectionGroupHandler = { [weak self] group in
                Task { @MainActor in self?.startGroup(group, isClient: false) }
            }
        } else {
            listener.newConnectionHandler = { [weak self] connection in
                Task { @MainActor in self?.accept(connection) }
            }
        }
        listener.stateUpdateHandler = { [weak self] state in
            Task { @MainActor in
                guard let self, !self.finished else { return }
                self.trace("listener: \(state)")
                switch state {
                case .ready:
                    guard let port = self.listener?.port else { self.finish(false, "listener missing port"); return }
                    do { try self.connect(port: port) } catch { self.finish(false, "connect setup: \(error)") }
                case let .failed(error): self.finish(false, "listener: \(error)")
                default: break
                }
            }
        }
        listener.start(queue: queue)
        timer = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(5)) } catch { return }
            guard let self, !self.finished else { return }
            self.finish(false, "timeout; rejection=\(self.rejected ?? "none"); failure=\(self.failure ?? "none")")
        }
    }

    private func connect(port: NWEndpoint.Port) throws {
        guard client == nil, clientGroup == nil else { return }
        let expectedServer = kind == .wrongServerPin ? wrongIdentity.deviceID : serverIdentity.deviceID
        let parameters = try NativeTLS.parameters(transport: transport, purpose: purpose,
                                                 identity: kind == .missingClientCertificate ? nil : clientIdentity,
                                                 peer: authentication(pin: expectedServer)) { [weak self] value in
            Task { @MainActor in self?.observe(value) }
        }
        if transport == .quic {
            let descriptor = NWMultiplexGroup(to: .hostPort(host: .ipv4(.loopback), port: port))
            startGroup(NWConnectionGroup(with: descriptor, using: parameters), isClient: true)
            return
        }
        let client = NWConnection(host: .ipv4(.loopback), port: port, using: parameters)
        self.client = client
        installState(client, isClient: true)
        client.start(queue: queue)
    }

    private func startGroup(_ group: NWConnectionGroup, isClient: Bool) {
        guard !finished else { group.cancel(); return }
        if isClient { clientGroup = group } else { serverGroup = group }
        group.newConnectionHandler = { [weak self] connection in
            Task { @MainActor in self?.accept(connection) }
        }
        group.stateUpdateHandler = { [weak self, weak group] state in
            Task { @MainActor in
                guard let self, let group, !self.finished else { return }
                self.trace("group \(isClient ? "client" : "server"): \(state)")
                switch state {
                case .ready:
                    if isClient {
                        let options = NWProtocolQUIC.Options()
                        options.direction = .bidirectional
                        guard let connection = group.extract(using: options) else {
                            self.finish(false, "cannot extract QUIC stream"); return
                        }
                        self.client = connection
                        self.installState(connection, isClient: true)
                        connection.start(queue: self.queue)
                    } else { self.serverReady = true; self.sendIfReady() }
                case let .failed(error): self.failure = "group \(isClient ? "client" : "server"): \(error)"; self.evaluateFailure()
                case .waiting: break // Transient path state; retain the bounded trial deadline.
                default: break
                }
            }
        }
        group.start(queue: queue)
    }

    private func accept(_ connection: NWConnection) {
        guard !finished, acceptedStreams.count + datagramFlows.count < 64 else { connection.cancel(); return }
        let options = connection.parameters.defaultProtocolStack.transportProtocol as? NWProtocolQUIC.Options
        trace("accepted flow: datagram=\(options?.isDatagram.description ?? "n/a")")
        if options?.isDatagram == true {
            datagramFlows.append(connection)
            connection.start(queue: queue)
            return
        }
        acceptedStreams.append(connection)
        if server == nil { server = connection }
        installState(connection, isClient: false)
        connection.start(queue: queue)
    }

    private func installState(_ connection: NWConnection, isClient: Bool) {
        connection.stateUpdateHandler = { [weak self, weak connection] state in
            Task { @MainActor in
                guard let self, let connection, !self.finished else { return }
                self.trace("stream \(isClient ? "client" : "server"): \(state)")
                switch state {
                case .ready:
                    guard self.inspectProtocol(connection) else { return }
                    if let metadata = connection.metadata(definition: NWProtocolQUIC.definition) as? NWProtocolQUIC.Metadata {
                        self.trace("ready QUIC stream ID=\(metadata.streamIdentifier)")
                    }
                    if isClient { self.clientReady = true } else { self.serverReady = true }
                    if !isClient { self.readServerIfReady(connection) }
                    self.sendIfReady()
                case let .failed(error): self.failure = "stream \(isClient ? "client" : "server"): \(error)"; self.evaluateFailure()
                case .waiting: break
                default: break
                }
            }
        }
    }

    private func evaluateFailure() {
        guard let failure, !finished else { return }
        let expected = !kind.expectsEcho
        if expected && (rejected != nil || kind == .missingClientCertificate) {
            finish(true, "mTLS rejected before payload; validation=\(rejected ?? "missing certificate"); error=\(failure)")
        } else if !expected { finish(false, "unexpected network failure: \(failure); validation=\(rejected ?? "none")") }
    }

    private func sendIfReady() {
        guard clientReady && serverReady, !startedPayload, let client else { return }
        guard kind.expectsEcho else { finish(false, "both endpoints became ready despite invalid credentials"); return }
        startedPayload = true
        read(client, count: payload.count) { [weak self] data in
            guard let self else { return }
            self.finish(data == self.payload && self.checks == 2 && self.protocolChecks == 2,
                        "bidirectional application echo; mutual certificate checks=\(self.checks)", echoed: data == self.payload)
        }
        client.send(content: payload, contentContext: .defaultStream, isComplete: false, completion: .contentProcessed { [weak self] error in
            if let error { Task { @MainActor in self?.finish(false, "send: \(error)") } }
        })
    }

    private func inspectProtocol(_ connection: NWConnection) -> Bool {
        let security: sec_protocol_metadata_t?
        switch transport {
        case .tcp:
            security = (connection.metadata(definition: NWProtocolTLS.definition) as? NWProtocolTLS.Metadata)?.securityProtocolMetadata
        case .quic:
            security = (connection.metadata(definition: NWProtocolQUIC.definition) as? NWProtocolQUIC.Metadata)?.securityProtocolMetadata
        }
        guard let security, let alpn = sec_protocol_metadata_get_negotiated_protocol(security),
              String(cString: alpn) == purpose.alpn(for: transport),
              sec_protocol_metadata_get_negotiated_tls_protocol_version(security) == .TLSv13 else {
            finish(false, "negotiated TLS version/ALPN mismatch")
            return false
        }
        protocolChecks += 1
        return true
    }

    private func readServerIfReady(_ server: NWConnection) {
        guard serverReads.insert(ObjectIdentifier(server)).inserted else { return }
        read(server, count: payload.count) { [weak self] data in
            guard let self, data == self.payload else { self?.finish(false, "server payload mismatch"); return }
            server.send(content: data, contentContext: .defaultStream, isComplete: false, completion: .contentProcessed { [weak self] error in
                if let error { Task { @MainActor in self?.finish(false, "echo send: \(error)") } }
            })
        }
    }

    private func read(_ connection: NWConnection, count: Int, accumulated: Data = Data(), done: @escaping @MainActor (Data) -> Void) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: count - accumulated.count) { [weak self] data, context, ended, error in
            Task { @MainActor in
                guard let self, !self.finished else { return }
                if let error { self.finish(false, "receive: \(error)"); return }
                var all = accumulated
                if let data { all.append(data) }
                if all.count == count { done(all) }
                else if ended && context?.isFinal == true {
                    self.finish(false, "truncated application echo; endpoint=\(connection === self.client ? "client" : "server"); bytes=\(all.count)/\(count)")
                }
                else { self.read(connection, count: count, accumulated: all, done: done) }
            }
        }
    }

    private func finish(_ passed: Bool, _ detail: String, echoed: Bool = false) {
        guard !finished else { return }
        finished = true
        timer?.cancel()
        client?.cancel()
        server?.cancel()
        clientGroup?.cancel()
        serverGroup?.cancel()
        for flow in datagramFlows { flow.cancel() }
        for stream in acceptedStreams { stream.cancel() }
        listener?.cancel()
        let report = TrialReport(transport: transport, scenario: kind.rawValue, passed: passed, detail: detail,
                                 clientReady: clientReady, serverReady: serverReady,
                                 peerCertificateChecks: checks, payloadEchoed: echoed,
                                 expectedALPN: purpose.alpn(for: transport), tls13ALPNChecks: protocolChecks)
        continuation?.resume(returning: report)
        continuation = nil
    }
}

@main
private struct NetworkPoC {
    @MainActor static func main() async throws {
        var reports: [TrialReport] = []
        for transport in [NativeTransport.tcp, .quic] {
            for kind in TrialKind.allCases {
                let trial = try LoopbackTrial(transport: transport, kind: kind)
                reports.append(await trial.run())
            }
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        FileHandle.standardOutput.write(try encoder.encode(reports))
        FileHandle.standardOutput.write(Data([10]))
        if reports.contains(where: { !$0.passed }) { exit(1) }
    }
}
