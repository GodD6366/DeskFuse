import DeskFuseCore
import Foundation
import Network

private enum Scenario: String, CaseIterable { case fullPairing, unilateralConfirmation, cancelled, expired, knownPeer }
private struct Report: Encodable {
    let scenario: String
    let passed: Bool
    let detail: String
    let initialAuthenticatedSockets: Int
    let newPinnedAuthenticatedSockets: Int
    let completeProcessedWriteReceipts: Int
    let localDurableCommits: Int
    let mutualMainReady: Bool
    let mainProbeDelivered: Bool
    let wrongFingerprintRejectedWithoutTrust: Bool
    let remoteConfirmDidNotVerifyLocal: Bool
    let pairingResourcesStopped: Bool
    let maximumReassemblyBytes: Int
    let usedGeneralPasteboard = false
    let keychainWritten = false
    let realOutOfBandUserVerification = false
    let crossMachineInterop = false
    let protocolFrozen = false
}
private enum TrialError: Error { case failed(String) }

@MainActor
private final class Trial {
    private let scenario: Scenario
    private let first: NativeIdentity
    private let second: NativeIdentity
    private let directory = FileManager.default.temporaryDirectory.appendingPathComponent("deskfuse-native-pairing-poc-\(UUID())")
    private var firstNode: NativePairingNode?
    private var secondNode: NativePairingNode?
    private var mainListener: NWListener?
    private var mainClient: NativeControlPeer?
    private var mainServer: NativeControlPeer?
    private var mainFailure: String?
    private var mainMessage = false
    init(_ scenario: Scenario) throws { self.scenario = scenario; first = try .ephemeral(); second = try .ephemeral() }

    func run() async -> Report {
        var passed = false
        var detail = ""
        var wrongFingerprintRejected = false
        var remoteDidNotVerify = false
        var mainReady = false
        var commits = 0
        defer { try? FileManager.default.removeItem(at: directory) }
        do {
            if scenario == .knownPeer {
                var store = try PeerTrustStore(directory: directory.appendingPathComponent("first"))
                try store.trust(TrustedPeer(deviceID: second.deviceID, pairingContextID: Data(repeating: 7, count: 32), trustedAt: Date()))
            }
            let duration: UInt64 = scenario == .expired ? 700 : 15_000
            let firstNode = try await NativePairingNode.open(identity: first, role: .initiator, directory: directory.appendingPathComponent("first"), bindHost: .ipv4(.loopback), duration: duration, approval: .fullFingerprint)
            let secondNode = try await NativePairingNode.open(identity: second, role: .acceptor, directory: directory.appendingPathComponent("second"), bindHost: .ipv4(.loopback), duration: duration, approval: .fullFingerprint)
            self.firstNode = firstNode; self.secondNode = secondNode
            let port = try await secondNode.startAccepting()
            try firstNode.connect(host: .ipv4(.loopback), port: port)
            if scenario == .knownPeer {
                try await wait { firstNode.isStopped }
                let store = try PeerTrustStore(directory: directory.appendingPathComponent("first"))
                passed = firstNode.snapshot.failure == "alreadyKnown" && store.trusted(second.deviceID)?.pairingContextID == Data(repeating: 7, count: 32)
                detail = "known pin rejected without overwrite; no Complete/main connection"
            } else {
                try await wait { firstNode.snapshot.phase == .peerObserved && secondNode.snapshot.phase == .peerObserved }
                guard await firstNode.trustedPeers().isEmpty, await secondNode.trustedPeers().isEmpty else { throw TrialError.failed("trust before confirmation") }
                if scenario == .expired {
                    try await wait { firstNode.isStopped && secondNode.isStopped }
                    let firstEmpty = await firstNode.trustedPeers().isEmpty
                    let secondEmpty = await secondNode.trustedPeers().isEmpty
                    passed = firstEmpty && secondEmpty
                    detail = "real listeners/peers expired without confirmation or traffic; no persistent trust"
                } else if scenario == .cancelled {
                    firstNode.cancelLocally()
                    try await wait { firstNode.isStopped && secondNode.isStopped }
                    let firstEmpty = await firstNode.trustedPeers().isEmpty
                    let secondEmpty = await secondNode.trustedPeers().isEmpty
                    passed = firstEmpty && secondEmpty
                    detail = "local cancellation closed resources; receiver did not gain trust"
                } else {
                    firstNode.verifyLocally(fullFingerprint: first.deviceID.fingerprint)
                    try await wait { firstNode.snapshot.failure == "fingerprintMismatch" }
                    wrongFingerprintRejected = !firstNode.snapshot.localVerified && !firstNode.snapshot.localTrustCommitted
                    firstNode.verifyLocally(fullFingerprint: second.deviceID.displayFingerprint)
                    try await wait { firstNode.snapshot.localVerified && secondNode.snapshot.peerConfirmed }
                    remoteDidNotVerify = !secondNode.snapshot.localVerified && !secondNode.snapshot.localTrustCommitted && secondNode.pinnedAuthentications == 0
                    if scenario == .unilateralConfirmation {
                        try await Task.sleep(for: .milliseconds(150))
                        let firstEmpty = await firstNode.trustedPeers().isEmpty
                        let secondEmpty = await secondNode.trustedPeers().isEmpty
                        passed = remoteDidNotVerify && firstNode.pinnedAuthentications == 0 && firstEmpty && secondEmpty
                        detail = "one local/OOB confirmation never activates pending listener/Complete or trust"
                    } else {
                        secondNode.verifyLocally(fullFingerprint: first.deviceID.displayFingerprint)
                        try await wait { firstNode.snapshot.localTrustCommitted && secondNode.snapshot.localTrustCommitted }
                        let firstStore = try PeerTrustStore(directory: directory.appendingPathComponent("first"))
                        let secondStore = try PeerTrustStore(directory: directory.appendingPathComponent("second"))
                        guard let firstTrust = firstStore.trusted(second.deviceID), let secondTrust = secondStore.trusted(first.deviceID),
                              firstTrust.pairingContextID == secondTrust.pairingContextID else { throw TrialError.failed("persistent trust mismatch") }
                        commits = 2
                        try startMain(firstTrust: firstTrust, secondTrust: secondTrust)
                        try await wait { self.mainClient?.isActive == true && self.mainServer?.isActive == true && self.mainMessage || self.mainFailure != nil }
                        if let mainFailure { throw TrialError.failed(mainFailure) }
                        mainReady = mainClient?.isActive == true && mainServer?.isActive == true
                        passed = mainReady && mainMessage && wrongFingerprintRejected && remoteDidNotVerify && firstNode.pinnedAuthentications == 1 && secondNode.pinnedAuthentications == 1 && firstNode.completeWriteReceipts == 1 && secondNode.completeWriteReceipts == 1
                        detail = "two real pairing TLS connections, exact local fingerprints, processed Complete writes, persistent trust, NEW main TLS + mutual Ready and probe"
                    }
                }
            }
        } catch { detail = String(describing: error) }
        mainClient?.close(); mainServer?.close(); mainListener?.cancel()
        firstNode?.stop(); secondNode?.stop()
        await firstNode?.close(); await secondNode?.close()
        let report = Report(scenario: scenario.rawValue, passed: passed, detail: detail,
                            initialAuthenticatedSockets: (firstNode?.initialAuthentications ?? 0) + (secondNode?.initialAuthentications ?? 0),
                            newPinnedAuthenticatedSockets: (firstNode?.pinnedAuthentications ?? 0) + (secondNode?.pinnedAuthentications ?? 0),
                            completeProcessedWriteReceipts: (firstNode?.completeWriteReceipts ?? 0) + (secondNode?.completeWriteReceipts ?? 0),
                            localDurableCommits: commits, mutualMainReady: mainReady, mainProbeDelivered: mainMessage,
                            wrongFingerprintRejectedWithoutTrust: wrongFingerprintRejected, remoteConfirmDidNotVerifyLocal: remoteDidNotVerify,
                            pairingResourcesStopped: firstNode?.isStopped == true && secondNode?.isStopped == true,
                            maximumReassemblyBytes: max(firstNode?.peakReassemblyBytes ?? 0, secondNode?.peakReassemblyBytes ?? 0))
        return report
    }
    private func wait(_ ready: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(9))
        while !ready(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        guard ready() else { throw TrialError.failed("timeout: \(scenario.rawValue), first=\(firstNode?.snapshot.phase.rawValue ?? "nil")/\(firstNode?.stopReason ?? "running"), second=\(secondNode?.snapshot.phase.rawValue ?? "nil")/\(secondNode?.stopReason ?? "running")") }
    }
    private func startMain(firstTrust: TrustedPeer, secondTrust: TrustedPeer) throws {
        let parameters = try NativeTLS.parameters(transport: .tcp, purpose: .main, identity: second, peer: .pinned(first.deviceID))
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        let listener = try NWListener(using: parameters)
        mainListener = listener
        listener.newConnectionHandler = { [weak self] connection in
            Task { @MainActor in
                guard let self, self.mainServer == nil else { connection.cancel(); return }
                do {
                    let peer = try NativeControlPeer(connection: connection, role: .server, local: self.second.deviceID, trust: secondTrust)
                    self.mainServer = peer
                    peer.onDeliveryProbe = { [weak self] bytes in self?.mainMessage = bytes == Data("paired-main-ready".utf8) }
                    peer.onClosed = { [weak self] reason in self?.mainFailure = reason }
                    peer.start()
                } catch { self.mainFailure = String(describing: error); connection.cancel() }
            }
        }
        listener.stateUpdateHandler = { [weak self] state in
            Task { @MainActor in
                guard let self else { return }
                if case let .failed(error) = state { self.mainFailure = String(describing: error) }
                if case .ready = state, let port = self.mainListener?.port, self.mainClient == nil {
                    do {
                        let parameters = try NativeTLS.parameters(transport: .tcp, purpose: .main, identity: self.first, peer: .pinned(self.second.deviceID))
                        let peer = try NativeControlPeer(connection: NWConnection(host: .ipv4(.loopback), port: port, using: parameters), role: .client, local: self.first.deviceID, trust: firstTrust)
                        self.mainClient = peer
                        peer.onActive = { [weak peer] in try peer?.sendDeliveryProbe(Data("paired-main-ready".utf8)) }
                        peer.onClosed = { [weak self] reason in self?.mainFailure = reason }
                        peer.start()
                    } catch { self.mainFailure = String(describing: error) }
                }
            }
        }
        listener.start(queue: DispatchQueue(label: "cc.godd.deskfuse.v2.paired-main-poc"))
    }
}

@main
private struct PairingPoC {
    @MainActor static func main() async throws {
        var reports: [Report] = []
        for scenario in Scenario.allCases { reports.append(await (try Trial(scenario)).run()) }
        let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        FileHandle.standardOutput.write(try encoder.encode(reports)); FileHandle.standardOutput.write(Data([10]))
        if !reports.allSatisfy(\.passed) { exit(1) }
    }
}
