import CryptoKit
import DeskFuseCore
import Foundation
import Network

private struct MuxReport: Encodable {
    let scope = "single-host-native-tcp-multiplexing"
    let passed: Bool
    let detail: String
    let bulkBytes: Int
    let bulkHashMatches: Bool
    let controlEchoed: Bool
    let inputEchoed: Bool
    let cancellationAcknowledged: Bool
    let serverInitiatedStreamEchoed: Bool
    let mutualCertificateChecks: Int
    let framesSent: Int
    let framesReceived: Int
    let peakQueuedSendBytes: Int
    let peakReceiveBytes: Int
    let maximumOutstandingSocketWrites = 1
    let protocolFrozen = false
    let crossMachineInterop = false
    let inputLatencyMeasured = false
}

@MainActor
private final class MuxTrial {
    private let first: NativeIdentity
    private let second: NativeIdentity
    private var listener: NWListener?
    private var client: NativeTCPPeer?
    private var server: NativeTCPPeer?
    private var continuation: CheckedContinuation<MuxReport, Never>?
    private var timer: Task<Void, Never>?
    private var finished = false
    private var checks = 0
    private var clientReady = false
    private var serverReady = false
    private var begun = false
    private var controlID: UInt32 = 0
    private var inputID: UInt32 = 0
    private var bulkID: UInt32 = 0
    private var cancelID: UInt32 = 0
    private var reverseID: UInt32 = 0
    private var sentBytes = 0
    private var receivedBulk = Data()
    private var controlReceived = Data()
    private var inputReceived = Data()
    private var reverseReceived = Data()
    private var cancelled = false
    private var reverseEchoed = false
    private var localBulkFIN = false
    private var bulkClosed = false
    private var backpressureHits = 0
    private let bulk = Data((0..<1_048_576).map { UInt8($0 % 251) })
    private let control = Data("control-during-bulk".utf8)
    private let input = Data("reliable-input-during-bulk".utf8)
    private let reverse = Data("server-created-even-stream".utf8)

    init() throws { first = try NativeIdentity.ephemeral(); second = try NativeIdentity.ephemeral() }

    func run() async -> MuxReport {
        let report: MuxReport = await withCheckedContinuation { continuation in
            self.continuation = continuation
            do { try start() } catch { finish(false, "setup: \(error)") }
        }
        withExtendedLifetime(self) {}
        return report
    }

    private func verified(_ result: TLSVerification) {
        switch result {
        case .accepted: checks += 1; checkCompletion()
        case let .rejected(error): finish(false, "certificate rejected: \(error)")
        }
    }

    private func start() throws {
        let parameters = try NativeTLS.parameters(transport: .tcp, purpose: .main, identity: second, peer: .pinned(first.deviceID)) { [weak self] result in
            Task { @MainActor in self?.verified(result) }
        }
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        let listener = try NWListener(using: parameters)
        self.listener = listener
        listener.newConnectionHandler = { [weak self] connection in
            Task { @MainActor in self?.accept(connection) }
        }
        listener.stateUpdateHandler = { [weak self] state in
            Task { @MainActor in
                guard let self, !self.finished else { return }
                if case .ready = state, let port = self.listener?.port {
                    do { try self.connect(port) } catch { self.finish(false, "connect: \(error)") }
                } else if case let .failed(error) = state { self.finish(false, "listen: \(error)") }
            }
        }
        listener.start(queue: DispatchQueue(label: "cc.godd.deskfuse.v2.tcp-mux-probe"))
        timer = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(10)) } catch { return }
            self?.finish(false, "timeout waiting for transfer/credit/FIN/reset completion")
        }
    }

    private func connect(_ port: NWEndpoint.Port) throws {
        guard client == nil else { return }
        let parameters = try NativeTLS.parameters(transport: .tcp, purpose: .main, identity: first, peer: .pinned(second.deviceID)) { [weak self] result in
            Task { @MainActor in self?.verified(result) }
        }
        let connection = NWConnection(host: .ipv4(.loopback), port: port, using: parameters)
        let peer = NativeTCPPeer(connection: connection, role: .client, localSessionInitiator: true)
        client = peer
        peer.onTransportReady = { [weak self] in self?.clientReady = true; try self?.beginIfReady() }
        peer.onEvent = { [weak self] event in try self?.event(event, clientSide: true) }
        peer.onWriteProgress = { [weak self] in try self?.fillBulk(); self?.checkCompletion() }
        peer.onFailure = { [weak self] error in self?.finish(false, "client: \(error)") }
        peer.start()
    }

    private func accept(_ connection: NWConnection) {
        guard !finished, server == nil else { connection.cancel(); return }
        let peer = NativeTCPPeer(connection: connection, role: .server, localSessionInitiator: false)
        server = peer
        peer.onTransportReady = { [weak self] in self?.serverReady = true; try self?.beginIfReady() }
        peer.onEvent = { [weak self] event in try self?.event(event, clientSide: false) }
        peer.onWriteProgress = { [weak self] in self?.checkCompletion() }
        peer.onFailure = { [weak self] error in self?.finish(false, "server: \(error)") }
        peer.start()
    }

    private func beginIfReady() throws {
        guard clientReady, serverReady, !begun, let client, let server else { return }
        begun = true
        controlID = try client.open(.control)
        inputID = try client.open(.inputControl)
        bulkID = try client.open(.data, header: Data("bulk".utf8))
        cancelID = try client.open(.data, header: Data("cancel".utf8))
        reverseID = try server.open(.data, header: Data("reverse".utf8))
        try fillBulk()
        try client.enqueue(control, on: controlID)
        try client.enqueue(input, on: inputID)
    }

    private func fillBulk() throws {
        guard begun, !finished, let client, !localBulkFIN else { return }
        while sentBytes < bulk.count {
            let end = min(sentBytes + TCPFrame.maximumPayload, bulk.count)
            do { try client.enqueue(bulk.subdata(in: sentBytes..<end), on: bulkID) }
            catch TCPMuxError.backpressure { backpressureHits += 1; return }
            sentBytes = end
        }
        try client.finish(bulkID)
        localBulkFIN = true
    }

    private func event(_ event: TCPMuxEvent, clientSide: Bool) throws {
        guard !finished, let peer = clientSide ? client : server else { return }
        switch event {
        case let .accepted(id):
            if clientSide && id == cancelID { try peer.cancel(id) }
            if !clientSide && id == reverseID { try peer.enqueue(reverse, on: id) }
        case let .readable(id):
            let bytes = try peer.consume(id)
            if clientSide {
                if id == controlID { controlReceived.append(bytes) }
                else if id == inputID { inputReceived.append(bytes) }
                else if id == reverseID { try peer.enqueue(bytes, on: id) }
            } else {
                if id == bulkID { receivedBulk.append(bytes) }
                else if id == controlID || id == inputID { try peer.enqueue(bytes, on: id) }
                else if id == reverseID { reverseReceived.append(bytes); reverseEchoed = reverseReceived == reverse }
            }
        case let .writable(id): if clientSide && id == bulkID { try fillBulk() }
        case let .remoteFinished(id):
            if !clientSide && id == bulkID { try peer.finish(id) }
        case let .closed(id):
            if clientSide && id == cancelID { cancelled = true }
            if clientSide && id == bulkID { bulkClosed = true }
        case .opened, .reset: break
        case let .rejected(id, _): throw ProbeError.failed("unexpected refusal \(id)")
        }
        checkCompletion()
    }

    private func checkCompletion() {
        guard !finished, begun, checks == 2, bulkClosed, cancelled, reverseEchoed,
              controlReceived == control, inputReceived == input else { return }
        let matches = SHA256.hash(data: receivedBulk) == SHA256.hash(data: bulk)
        finish(matches && backpressureHits > 0, "1MiB exact hash, Control/Input echoes, even stream, RESET fence and FIN credit settlement; backpressure hits=\(backpressureHits)")
    }

    private func finish(_ passed: Bool, _ detail: String) {
        guard !finished else { return }
        finished = true
        timer?.cancel()
        let peers = [client, server].compactMap { $0 }
        let report = MuxReport(passed: passed, detail: detail, bulkBytes: receivedBulk.count,
                              bulkHashMatches: SHA256.hash(data: receivedBulk) == SHA256.hash(data: bulk),
                              controlEchoed: controlReceived == control, inputEchoed: inputReceived == input,
                              cancellationAcknowledged: cancelled, serverInitiatedStreamEchoed: reverseEchoed,
                              mutualCertificateChecks: checks, framesSent: peers.reduce(0) { $0 + $1.framesSent },
                              framesReceived: peers.reduce(0) { $0 + $1.framesReceived },
                              peakQueuedSendBytes: peers.map(\.peakQueuedSendBytes).max() ?? 0,
                              peakReceiveBytes: peers.map(\.peakReceivedBytes).max() ?? 0)
        for peer in peers { peer.stop() }
        listener?.cancel()
        continuation?.resume(returning: report)
        continuation = nil
    }
}

private enum ProbeError: Error { case failed(String) }

@main
private struct TCPMuxPoC {
    @MainActor static func main() async throws {
        let report = await (try MuxTrial()).run()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        FileHandle.standardOutput.write(try encoder.encode(report))
        FileHandle.standardOutput.write(Data([10]))
        if !report.passed { exit(1) }
    }
}
