import CryptoKit
import DeskFuseCore
import Foundation
import Network

private enum Scenario: String, CaseIterable {
    case mutualReady, earlyDelivery, wrongBinding, oversizedHeader, missingReady, unexpectedStream, socketPinMismatch
    var expectedFailure: String? {
        switch self {
        case .mutualReady: nil
        case .earlyDelivery: "notReady"
        case .wrongBinding: "bindingMismatch"
        case .oversizedHeader: "tooLarge"
        case .missingReady: "handshakeTimeout"
        case .unexpectedStream: "unexpectedStream"
        case .socketPinMismatch: "pinMismatch"
        }
    }
}
private struct Report: Encodable {
    let scenario: String
    let passed: Bool
    let detail: String
    let authenticatedSocketPins: Int
    let activeEndpoints: Int
    let receivedPongs: Int
    let largeMessageBytes: Int
    let largeHashMatches: Bool
    let reverseMessageReceived: Bool
    let smallMessageAfterLargeReceived: Bool
    let preReadySendRejected: Bool
    let closeCallbacks: Int
    let revocationObserved: Bool
    let peakReassemblyBytes: Int
    let peakOutboundBytes: Int
    let scope = "single-host-tcp-control-session-poc"
    let protocolFrozen = false
    let crossMachineInterop = false
    let inputOrClipboardAuthorized = false
}

@MainActor
private final class Trial {
    private let scenario: Scenario
    private let first: NativeIdentity
    private let second: NativeIdentity
    private var listener: NWListener?
    private var client: NativeControlPeer?
    private var server: NativeControlPeer?
    private var raw: NativeTCPPeer?
    private var rawID: UInt32?
    private var rawDecoder = try! ControlMessageDecoder(maximum: 4096)
    private var continuation: CheckedContinuation<Report, Never>?
    private var timer: Task<Void, Never>?
    private var finished = false
    private var actives = 0
    private var closes = 0
    private var preReadyRejected = false
    private var hashMatches = false
    private var reverseReceived = false
    private var smallReceived = false
    private var largeReceived = 0
    private var closing = false
    private let large = Data((0..<1_048_576).map { UInt8($0 % 251) })
    private let reverse = Data("server-to-client-after-mutual-ready".utf8)
    private let small = Data("ordered-small-message-after-large".utf8)

    init(_ scenario: Scenario, first: NativeIdentity, second: NativeIdentity) { self.scenario = scenario; self.first = first; self.second = second }
    private func trust(_ peer: DeviceID) -> TrustedPeer { TrustedPeer(deviceID: peer, pairingContextID: Data(repeating: 8, count: 32), trustedAt: Date()) }

    func run() async -> Report {
        let report = await withCheckedContinuation { continuation in
            self.continuation = continuation
            do { try start() } catch { finish(false, "setup: \(error)") }
        }
        withExtendedLifetime(self) {}
        return report
    }
    private func start() throws {
        let parameters = try NativeTLS.parameters(transport: .tcp, purpose: .main, identity: second, peer: .pinned(first.deviceID))
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        let listener = try NWListener(using: parameters)
        self.listener = listener
        listener.newConnectionHandler = { [weak self] connection in
            Task { @MainActor in
                guard let self, !self.finished, self.server == nil else { connection.cancel(); return }
                do {
                    let expected = self.scenario == .socketPinMismatch ? try DeviceID(spkiSHA256: Array(repeating: 9, count: 32)) : self.first.deviceID
                    let peer = try NativeControlPeer(connection: connection, role: .server, local: self.second.deviceID, trust: self.trust(expected),
                                                     options: .init(receiveMaximum: ControlMessage.maximumBodyBytes))
                    self.server = peer
                    peer.onActive = { [weak self] in
                        guard let self else { return }
                        self.actives += 1
                        if self.scenario == .mutualReady { try self.server?.sendDeliveryProbe(self.reverse) }
                    }
                    peer.onDeliveryProbe = { [weak self] bytes in
                        guard let self else { return }
                        if bytes.count == self.large.count {
                            self.largeReceived = bytes.count
                            self.hashMatches = SHA256.hash(data: bytes) == SHA256.hash(data: self.large)
                        } else { self.smallReceived = bytes == self.small }
                    }
                    peer.onClosed = { [weak self] reason in self?.closed(reason, serverSide: true) }
                    peer.start()
                } catch { self.finish(false, "accept: \(error)") }
            }
        }
        listener.stateUpdateHandler = { [weak self] state in
            Task { @MainActor in
                guard let self, !self.finished else { return }
                if case .ready = state, let port = self.listener?.port {
                    do { try self.connect(port) } catch { self.finish(false, "connect: \(error)") }
                } else if case let .failed(error) = state { self.finish(false, "listen: \(error)") }
            }
        }
        listener.start(queue: DispatchQueue(label: "cc.godd.deskfuse.v2.control-probe"))
        timer = Task { [weak self] in
            let deadline = ContinuousClock.now.advanced(by: .seconds(9))
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(50)) } catch { return }
                guard let self, !self.finished else { return }
                if self.scenario == .mutualReady, !self.closing,
                   self.hashMatches, self.reverseReceived, self.smallReceived,
                   (self.client?.receivedPongs ?? 0) > 0, (self.server?.receivedPongs ?? 0) > 0 {
                    self.closing = true
                    self.client?.close(reason: "local trust revoked")
                }
                if ContinuousClock.now >= deadline { self.finish(false, "trial timeout"); return }
            }
        }
    }

    private func connect(_ port: NWEndpoint.Port) throws {
        guard client == nil, raw == nil else { return }
        let parameters = try NativeTLS.parameters(transport: .tcp, purpose: .main, identity: first, peer: .pinned(second.deviceID))
        let connection = NWConnection(host: .ipv4(.loopback), port: port, using: parameters)
        if scenario == .mutualReady {
            let peer = try NativeControlPeer(connection: connection, role: .client, local: first.deviceID, trust: trust(second.deviceID), options: .init(receiveMaximum: 64 * 1024))
            client = peer
            do { try peer.sendDeliveryProbe(Data([1])) }
            catch ControlProtocolError.notReady { preReadyRejected = true }
            peer.onActive = { [weak self] in
                guard let self else { return }
                self.actives += 1
                try self.client?.sendDeliveryProbe(self.large)
                try self.client?.sendDeliveryProbe(self.small)
            }
            peer.onDeliveryProbe = { [weak self] bytes in
                guard let self else { return }
                self.reverseReceived = bytes == self.reverse
            }
            peer.onClosed = { [weak self] reason in self?.closed(reason, serverSide: false) }
            peer.start()
        } else {
            let peer = NativeTCPPeer(connection: connection, role: .client, localSessionInitiator: true)
            raw = peer
            peer.onTransportReady = { [weak self] in try self?.sendInvalidHandshake() }
            peer.onEvent = { [weak self] event in try self?.rawEvent(event) }
            peer.onFailure = { [weak self] _ in
                // Server's explicit rejection callback is the success condition,
                // not merely observing some client transport error.
                if self?.scenario == .mutualReady { self?.finish(false, "unexpected raw client") }
            }
            peer.start()
        }
    }
    private func sendInvalidHandshake() throws {
        guard let raw else { return }
        if scenario == .unexpectedStream { _ = try raw.open(.inputControl); return }
        let id = try raw.open(.control)
        rawID = id
        let binding = try ControlBinding.fresh()
        switch scenario {
        case .earlyDelivery: try raw.enqueue(ControlMessage.deliveryProbe(binding, Data([1])).framed(), on: id)
        case .oversizedHeader: try raw.enqueue(Data([1, 0, 64, 0]), on: id)
        case .wrongBinding, .missingReady:
            let hello = ControlHello(device: first.deviceID, initiator: true, binding: binding, capabilities: [.heartbeat, .deliveryProbe], required: [.heartbeat], receiveMaximum: 4096)
            try raw.enqueue(ControlMessage.hello(hello).framed(), on: id)
        default: break
        }
    }
    private func rawEvent(_ event: TCPMuxEvent) throws {
        guard let raw, let rawID else { return }
        if case let .readable(id) = event, id == rawID {
            let bytes = try raw.consume(rawID)
            let bodies = try rawDecoder.append(bytes, now: DispatchTime.now().uptimeNanoseconds / 1_000_000)
            for body in bodies {
                let message = try ControlMessage.decode(body)
                if scenario == .wrongBinding, case .hello = message {
                    try raw.enqueue(ControlMessage.ready(try .fresh(), trusted: true).framed(), on: rawID)
                }
                // missingReady deliberately consumes the valid Hello/Ready
                // without acknowledging: TLS .ready alone grants no business.
            }
        }
    }
    private func closed(_ reason: String, serverSide: Bool) {
        guard !finished else { return }
        closes += 1
        if scenario == .mutualReady {
            if closing, closes == 2 {
                finish(actives == 2 && preReadyRejected && hashMatches && reverseReceived && smallReceived && client?.isActive == false && server?.isActive == false,
                       "mutual Ready, 1MiB exact hash, ordered next message, reverse delivery, bidirectional Pong, immediate local revoke and remote EOF")
            } else if !closing { finish(false, "unexpected close: \(reason)") }
        } else if serverSide {
            let rejected = scenario.expectedFailure.map { reason.hasSuffix($0) } == true
            finish(rejected && actives == 0 && server?.deliveredMessages == 0, "server rejected: \(reason)")
        }
    }
    private func finish(_ passed: Bool, _ detail: String) {
        guard !finished else { return }
        finished = true
        timer?.cancel()
        let peers = [client, server].compactMap { $0 }
        let report = Report(scenario: scenario.rawValue, passed: passed, detail: detail,
                            authenticatedSocketPins: peers.filter { $0.authenticatedPeer != nil }.count,
                            activeEndpoints: actives, receivedPongs: peers.reduce(0) { $0 + $1.receivedPongs },
                            largeMessageBytes: largeReceived, largeHashMatches: hashMatches, reverseMessageReceived: reverseReceived,
                            smallMessageAfterLargeReceived: smallReceived, preReadySendRejected: preReadyRejected,
                            closeCallbacks: closes, revocationObserved: closing && peers.allSatisfy { !$0.isActive },
                            peakReassemblyBytes: peers.map(\.peakReassemblyBytes).max() ?? 0,
                            peakOutboundBytes: peers.map(\.peakOutboundBytes).max() ?? 0)
        for peer in peers { peer.close() }
        raw?.stop()
        listener?.cancel()
        continuation?.resume(returning: report)
        continuation = nil
    }
}

@main
private struct ControlPoC {
    @MainActor static func main() async throws {
        let first = try NativeIdentity.ephemeral()
        let second = try NativeIdentity.ephemeral()
        var reports: [Report] = []
        for scenario in Scenario.allCases { reports.append(await Trial(scenario, first: first, second: second).run()) }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        FileHandle.standardOutput.write(try encoder.encode(reports))
        FileHandle.standardOutput.write(Data([10]))
        if !reports.allSatisfy(\.passed) { exit(1) }
    }
}
