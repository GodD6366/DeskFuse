import CoreGraphics
import Foundation
import Network
import Testing
@testable import DeskFuseCore

private final class TargetSinkLog: Sendable {
    struct State { var anchor: InputAnchor?; var held: Set<InputControl> = []; var presses = 0; var releases = 0; var emergency = 0; var motion = MotionTotals.zero; var discreteScrolls: [(x: Double, y: Double)] = [] }
    let value = Mutex(State())
    let releaseGate = DispatchSemaphore(value: 0)
    let emergencyCleanupGate = DispatchSemaphore(value: 0)
    let blockRelease: Bool
    let failPress: Bool
    let failEmergency: Bool
    let failSecureInput: Bool
    init(blockRelease: Bool = false, failPress: Bool = false, failEmergency: Bool = false,
         failSecureInput: Bool = false) {
        self.blockRelease = blockRelease; self.failPress = failPress; self.failEmergency = failEmergency
        self.failSecureInput = failSecureInput
    }
}
private enum TargetSinkError: Error { case failed }
private final class TargetSink: InputBatchSink {
    let log: TargetSinkLog
    init(_ log: TargetSinkLog) { self.log = log }
    func apply(_ injections: [InputInjection]) throws {
        for injection in injections {
            switch injection {
            case let .anchor(anchor):
                log.value.withLock { $0.anchor = anchor }
            case let .semantic(.press(control)):
                let isFirstPress = log.value.withLock {
                    $0.held.insert(control); $0.presses += 1
                    return $0.presses == 1
                }
                if log.failSecureInput, isFirstPress { throw MacInputError.secureInput }
                if log.failPress { throw TargetSinkError.failed }
            case let .semantic(.release(control)):
                if log.blockRelease { _ = log.releaseGate.wait(timeout: .now() + .seconds(2)) }
                log.value.withLock { $0.held.remove(control); $0.releases += 1 }
            case let .motion(totals):
                log.value.withLock { $0.motion.dx += totals.dx; $0.motion.dy += totals.dy; $0.motion.scrollX += totals.scrollX; $0.motion.scrollY += totals.scrollY }
            case let .semantic(.discreteScroll(x, y)):
                log.value.withLock { $0.discreteScrolls.append((x: x, y: y)) }
            default: break
            }
        }
    }
    func emergencyRelease() -> String? {
        let isFinalCleanupAfterSecureInput = log.value.withLock {
            $0.held.removeAll(); $0.emergency += 1
            return log.failSecureInput && $0.emergency == 2
        }
        if isFinalCleanupAfterSecureInput { _ = log.emergencyCleanupGate.wait(timeout: .now() + .seconds(2)) }
        return log.failEmergency ? "uncertain OS release" : nil
    }
}
@MainActor
private struct TargetFixture {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("deskfuse-native-input-target-\(UUID())")
    let local = try! NativeIdentity.ephemeral(), peer = try! NativeIdentity.ephemeral()
    func connect(transport: NativeTransport = .tcp, capabilities: ControlCapabilities = [.heartbeat, .input]) async throws -> (NativeMainNode, NativeMainNode) {
        let clientDirectory = directory.appendingPathComponent("client"), serverDirectory = directory.appendingPathComponent("server")
        var first = try PeerTrustStore(directory: clientDirectory), second = try PeerTrustStore(directory: serverDirectory)
        try first.trust(.init(deviceID: local.deviceID, pairingContextID: Data(repeating: 1, count: 32), trustedAt: Date()))
        try second.trust(.init(deviceID: peer.deviceID, pairingContextID: Data(repeating: 1, count: 32), trustedAt: Date()))
        let client = try await NativeMainNode.open(identity: peer, peer: local.deviceID, directory: clientDirectory, options: .init(capabilities: capabilities), transport: transport)
        let server = try await NativeMainNode.open(identity: local, peer: peer.deviceID, directory: serverDirectory, options: .init(capabilities: capabilities), transport: transport)
        let port = try await server.startAccepting(bindHost: .ipv4(.loopback))
        try client.connect(host: .ipv4(.loopback), port: port)
        try await wait { client.isActive && server.isActive }
        return (client, server)
    }
    func wait(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        try #require(condition())
    }
    func remove() { try? FileManager.default.removeItem(at: directory) }
    nonisolated static let postingAllowedEnvironment = MacInputEnvironment(
        accessibilityTrusted: true, listenAccess: true, postAccess: true, secureInput: false, capsLock: false
    )
    func target(_ server: NativeMainNode, log: TargetSinkLog, clock: @escaping @Sendable () -> UInt64 = { NativePairingClock.milliseconds },
                displayIDs: [String] = ["test-display"],
                environment: @escaping @Sendable () -> MacInputEnvironment = { TargetFixture.postingAllowedEnvironment }) throws -> NativeInputTarget {
        let sinks = Dictionary(uniqueKeysWithValues: displayIDs.map { id -> (String, InputSinkFactory) in (id, { TargetSink(log) }) })
        let target = try NativeInputTarget(main: server, local: local.deviceID, displaySinks: sinks, topologyGeneration: 1, clock: clock, environment: environment)
        server.onInputLease = { [weak target] message in try target?.receiveLease(message) }
        server.onInputEnvelope = { [weak target] message in try target?.receive(message) }
        server.onClosed = { [weak target] _ in target?.stop() }
        return target
    }
    func request(_ client: NativeMainNode, ttl: UInt64 = 500) async throws {
        try await client.sendInputLease(.request(requestID: UUID(), displayID: "test-display", topologyGeneration: 1, ttl: ttl))
    }
    func press(_ client: NativeMainNode, target: NativeInputTarget) throws {
        let lease = try #require(target.lease)
        try client.sendInput(.init(lease: lease, payload: .reliable(.enter(epoch: 1, anchor: .init(x: 0, y: 0), held: [.key(page: 7, usage: 4)]), sequence: 1)))
    }
}

@Suite("Network input target local permission and thread admission")
@MainActor
struct NativeInputTargetTests {
    @Test func concurrentInputPreflightsSpanCacheRefreshes() {
        _ = MacInputEnvironment.cached()
        let deadline = ContinuousClock.now + .seconds(1)
        DispatchQueue.concurrentPerform(iterations: 8) { _ in
            repeat {
                _ = MacInputEnvironment.cached().postBlocker
                Thread.sleep(forTimeInterval: 0.0001)
            } while ContinuousClock.now < deadline
        }
    }

    @Test func targetSecureInputDoesNotChangePostingPermission() {
        for secure in [false, true] {
            for trusted in [false, true] {
                for post in [false, true] {
                    let environment = MacInputEnvironment(accessibilityTrusted: trusted, listenAccess: true,
                                                          postAccess: post, secureInput: secure, capsLock: false)
                    #expect(environment.canPost == (trusted && post))
                    #expect(environment.canCapture == (trusted && !secure))
                }
            }
        }
    }

    @Test func missingPostingPermissionDeniesRequestAndRevokesActiveLeaseWithoutClosingMain() async throws {
        let f = TargetFixture(); defer { f.remove() }
        let (client, server) = try await f.connect(); defer { client.close(); server.close() }
        let canPost = Mutex(false)
        let log = TargetSinkLog()
        let target = try f.target(server, log: log, environment: {
            let allowed = canPost.withLock { $0 }
            return MacInputEnvironment(accessibilityTrusted: allowed, listenAccess: true, postAccess: allowed, secureInput: false, capsLock: false)
        })
        var replies: [InputLeaseWireMessage] = []
        client.onInputLease = { replies.append($0) }
        try target.setAllowed(true)
        try await f.request(client)
        try await f.wait { replies.contains { if case .denied(_, .permissionDenied) = $0 { true } else { false } } }
        #expect(target.lease == nil && client.isActive && server.isActive)

        canPost.withLock { $0 = true }
        try await f.request(client)
        try await f.wait { target.lease != nil && client.inputChannelsReady && server.inputChannelsReady }
        let activeLease = try #require(target.lease)
        try f.press(client, target: target)
        try await f.wait { log.value.withLock { $0.presses == 1 } }

        canPost.withLock { $0 = false }
        try await f.wait { replies.contains(.revoked(leaseID: activeLease.id, reason: .permissionRevoked)) }
        #expect(target.lease == nil && client.isActive && server.isActive && target.failure == nil)
        await target.close()
    }

    @Test func secureInputSinkRejectionEndsTheLeaseWithoutClosingTheDeviceSession() async throws {
        let f = TargetFixture(); defer { f.remove() }
        let (client, server) = try await f.connect(); defer { client.close(); server.close() }
        let log = TargetSinkLog(failSecureInput: true)
        let target = try f.target(server, log: log)
        try target.setAllowed(true)
        var replies: [InputLeaseWireMessage] = []
        client.onInputLease = { replies.append($0) }
        try await f.request(client)
        try await f.wait { target.lease != nil && client.inputChannelsReady && server.inputChannelsReady }
        let previousLease = try #require(target.lease)
        try f.press(client, target: target)
        try await f.wait { target.lease == nil && target.hasPendingRelease }
        let unblock = Task { log.emergencyCleanupGate.signal() }
        try await target.waitForRelease()
        _ = await unblock.value
        try await f.wait {
            replies.contains(.revoked(leaseID: previousLease.id, reason: .secureInput))
        }
        // Secure Event Input is temporary: the device session and local
        // authorization must survive so control can resume after the dialog.
        #expect(client.isActive && server.isActive)
        #expect(target.allowed)
        #expect(target.failure == nil)
        try await f.request(client)
        try await f.wait { target.lease != nil }
        #expect(target.lease?.id != previousLease.id)
        try f.press(client, target: target)
        try await f.wait { log.value.withLock { $0.presses == 2 && !$0.held.isEmpty } }
        await target.close()
    }

    @Test func targetStallRejectsLateInputAndRenewalWithoutClosingMain() async throws {
        let fixture = TargetFixture(); defer { fixture.remove() }
        let (client, server) = try await fixture.connect(); defer { client.close(); server.close() }
        let clock = Mutex<UInt64>(1_000)
        let log = TargetSinkLog(), target = try fixture.target(server, log: log, clock: { clock.withLock { $0 } })
        var replies: [InputLeaseWireMessage] = []; client.onInputLease = { replies.append($0) }
        try target.setAllowed(true)
        try await fixture.request(client)
        try await fixture.wait { replies.count == 1 && client.inputChannelsReady && server.inputChannelsReady }
        let lease = try #require(target.lease)
        try fixture.press(client, target: target)
        try await fixture.wait { log.value.withLock { $0.presses == 1 } }
        clock.withLock { $0 = 1_500 }
        try target.receiveLease(.renew(leaseID: lease.id, ttl: 500))
        let held: Set<InputControl> = [.key(page: 7, usage: 4)]
        try client.sendInput(.init(lease: lease, payload: .reliable(.enter(epoch: 2, anchor: .init(x: 0, y: 0), held: held), sequence: 2)))
        try await fixture.wait { replies.contains(.revoked(leaseID: lease.id, reason: .expired)) }
        #expect(!replies.contains(.renewed(leaseID: lease.id, ttl: 500)))
        #expect(client.isActive && server.isActive && target.failure == nil)
        #expect(log.value.withLock { $0.presses == 1 && $0.held.isEmpty })
        await target.close()
    }

    @Test func controllerStallDoesNotReviveLeaseWhenRenewalAcknowledgementArrives() async throws {
        let fixture = TargetFixture(); defer { fixture.remove() }
        let (client, server) = try await fixture.connect(); defer { client.close(); server.close() }
        let targetClock = Mutex<UInt64>(1_000), sourceClock = Mutex<UInt64>(10_000)
        let target = try fixture.target(server, log: TargetSinkLog(), clock: { targetClock.withLock { $0 } })
        let source = try NativeInputController(main: client, clock: { sourceClock.withLock { $0 } })
        var delayedReply: InputLeaseWireMessage?
        client.onInputLease = { message in
            if case .renewed = message { delayedReply = message } else { try source.receive(message) }
        }
        try target.setAllowed(true)
        try await source.request(displayID: "test-display", topologyGeneration: 1)
        try await fixture.wait { source.phase == .granted && client.inputChannelsReady && server.inputChannelsReady }
        try source.begin(anchor: .init(x: 0, y: 0))
        sourceClock.withLock { $0 = 10_334 }
        try await fixture.wait { delayedReply != nil }
        sourceClock.withLock { $0 = 11_000 }
        #expect(!source.canCapture && source.captureDeadline == nil)
        try source.receive(try #require(delayedReply))
        #expect(source.phase == .idle && source.lease == nil && source.failure == InputControllerError.expired.rawValue)
        try await fixture.wait { target.lease == nil && !target.hasPendingRelease }
        #expect(client.isActive && server.isActive)
        try await source.request(displayID: "test-display", topologyGeneration: 1)
        try await fixture.wait { source.phase == .granted }
        await target.close()
    }

    @Test func explicitSecondaryDisplayDoesNotFallBackToPrimary() async throws {
        let fixture = TargetFixture(); defer { fixture.remove() }
        let (client, server) = try await fixture.connect(); defer { client.close(); server.close() }
        let primary = try InputDisplayDescriptor(id: "primary", name: "Primary", bounds: .init(x: 0, y: 0, width: 100, height: 100))
        let secondary = try InputDisplayDescriptor(id: "secondary", name: "Secondary", bounds: .init(x: 100, y: 0, width: 100, height: 100))
        let target = try fixture.target(server, log: TargetSinkLog(), displayIDs: [primary.id, secondary.id])
        let clock = Mutex<UInt64>(1_000)
        let source = try NativeInputController(main: client, clock: { clock.withLock { $0 } })
        client.onInputLease = { try source.receive($0) }
        let selected = try #require(InputDisplayDescriptor.controlTarget(in: [primary, secondary], requestedID: secondary.id, preferredID: primary.id))
        #expect(InputDisplayDescriptor.controlTarget(in: [primary], requestedID: secondary.id, preferredID: primary.id) == nil)
        try target.setAllowed(true)
        try await source.request(displayID: selected.id, topologyGeneration: 1, bounds: selected.bounds)
        try await fixture.wait { source.phase == .granted }
        #expect(source.lease?.displayID == secondary.id && target.lease?.displayID == secondary.id)
        await target.close()
    }
    @Test func defaultDenyWrongDisplayAndBusyCannotGrantExtraLease() async throws {
        let f = TargetFixture(); defer { f.remove() }
        let (client, server) = try await f.connect(); defer { client.close(); server.close() }
        let target = try f.target(server, log: TargetSinkLog())
        var replies: [InputLeaseWireMessage] = []; client.onInputLease = { replies.append($0) }
        try await f.request(client)
        try await f.wait { replies.count == 1 }
        guard case .denied(_, .permissionDenied) = replies[0] else { throw TargetSinkError.failed }
        #expect(target.lease == nil && !target.allowed)
        try target.setAllowed(true)
        try await client.sendInputLease(.request(requestID: UUID(), displayID: "other-display", topologyGeneration: 1, ttl: 500))
        try await f.wait { replies.count == 2 }
        guard case .denied(_, .wrongTarget) = replies[1] else { throw TargetSinkError.failed }
        try await f.request(client)
        try await f.wait { target.lease != nil && replies.count == 3 }
        let active = target.lease
        try await f.request(client)
        try await f.wait { replies.count == 4 }
        guard case .denied(_, .busy) = replies[3] else { throw TargetSinkError.failed }
        #expect(target.lease == active)
        await target.close()
    }
    @Test func idleExpiryActuallyReleasesSinkAndReportsRevokedAfterRelease() async throws {
        let f = TargetFixture(); defer { f.remove() }
        let (client, server) = try await f.connect(); defer { client.close(); server.close() }
        let log = TargetSinkLog(), target = try f.target(server, log: log)
        var replies: [InputLeaseWireMessage] = []; client.onInputLease = { replies.append($0) }
        try target.setAllowed(true); try await f.request(client, ttl: 150)
        try await f.wait { target.lease != nil && client.inputChannelsReady && server.inputChannelsReady }
        try f.press(client, target: target)
        try await f.wait { log.value.withLock { $0.presses == 1 } }
        try await f.wait { replies.contains { if case .revoked(_, .expired) = $0 { true } else { false } } }
        #expect(target.lease == nil && log.value.withLock { $0.held.isEmpty && $0.releases == 1 })
        await target.close()
    }
    @Test func localWithdrawalClosesGateBeforeBlockedReleaseAcknowledgement() async throws {
        let f = TargetFixture(); defer { f.remove() }
        let (client, server) = try await f.connect(); defer { client.close(); server.close() }
        let log = TargetSinkLog(blockRelease: true), target = try f.target(server, log: log)
        var revoked = false
        client.onInputLease = { if case .revoked = $0 { revoked = true } }
        try target.setAllowed(true); try await f.request(client)
        try await f.wait { target.lease != nil && client.inputChannelsReady && server.inputChannelsReady }
        try f.press(client, target: target)
        try await f.wait { log.value.withLock { $0.presses == 1 } }
        try target.setAllowed(false)
        #expect(target.lease == nil && !target.allowed && !revoked)
        log.releaseGate.signal()
        try await f.wait { revoked }
        #expect(log.value.withLock { $0.held.isEmpty })
        await target.close()
    }
    @Test func renewUsesThreadReceiptAndReleasePermitsOnlyFreshLease() async throws {
        let f = TargetFixture(); defer { f.remove() }
        let (client, server) = try await f.connect(); defer { client.close(); server.close() }
        let log = TargetSinkLog(), target = try f.target(server, log: log)
        var replies: [InputLeaseWireMessage] = []; client.onInputLease = { replies.append($0) }
        try target.setAllowed(true); try await f.request(client)
        try await f.wait { target.lease != nil && client.inputChannelsReady && server.inputChannelsReady }
        let first = try #require(target.lease)
        try f.press(client, target: target)
        try await f.wait { log.value.withLock { $0.presses == 1 } }
        try await client.sendInputLease(.renew(leaseID: first.id, ttl: 1_000))
        try await f.wait { replies.contains(.renewed(leaseID: first.id, ttl: 1_000)) }
        try await client.sendInputLease(.release(leaseID: first.id))
        try await f.wait { replies.contains(.revoked(leaseID: first.id, reason: .leave)) }
        #expect(log.value.withLock { $0.held.isEmpty })
        try await f.request(client)
        try await f.wait { target.lease != nil }
        #expect(target.lease?.id != first.id)
        await target.close()
    }
    @Test func staleLeasePayloadAndSinkFailureCloseMainAndDrainThread() async throws {
        for fault in ["lease", "sink"] {
            let f = TargetFixture(); defer { f.remove() }
            let (client, server) = try await f.connect(); defer { client.close(); server.close() }
            let log = TargetSinkLog(failPress: fault == "sink"), target = try f.target(server, log: log)
            client.onInputLease = { _ in }
            try target.setAllowed(true); try await f.request(client)
            try await f.wait { target.lease != nil && client.inputChannelsReady && server.inputChannelsReady }
            if fault == "lease" {
                let actual = try #require(target.lease)
                let stale = InputLease(id: UUID(), session: actual.session, displayID: actual.displayID, topologyGeneration: 1)
                try client.sendInput(.init(lease: stale, payload: .reliable(.reset, sequence: 1)))
            } else { try f.press(client, target: target) }
            try await f.wait { target.isStopped && server.isStopped && client.isStopped }
            await target.close()
            #expect(log.value.withLock { $0.held.isEmpty })
        }
    }
    @Test func mainCloseSynchronouslyStopsLocalInputGateAndReleasesThread() async throws {
        let f = TargetFixture(); defer { f.remove() }
        let (client, server) = try await f.connect(); defer { client.close(); server.close() }
        let log = TargetSinkLog(), target = try f.target(server, log: log)
        client.onInputLease = { _ in }
        try target.setAllowed(true); try await f.request(client)
        try await f.wait { target.lease != nil && client.inputChannelsReady && server.inputChannelsReady }
        try f.press(client, target: target)
        try await f.wait { log.value.withLock { $0.presses == 1 } }
        server.close(reason: "local-unpaired")
        #expect(target.isStopped && target.lease == nil && !target.allowed)
        await target.close()
        #expect(log.value.withLock { $0.held.isEmpty && $0.releases == 1 })
    }
    @Test func withdrawalDuringSinkStartupCannotSendLateGrant() async throws {
        let f = TargetFixture(); defer { f.remove() }
        let (client, server) = try await f.connect(); defer { client.close(); server.close() }
        let started = Mutex(false), gate = DispatchSemaphore(value: 0), log = TargetSinkLog()
        let target = try NativeInputTarget(
            main: server, local: f.local.deviceID,
            displaySinks: ["test-display": {
                started.withLock { $0 = true }
                _ = gate.wait(timeout: .now() + .seconds(2))
                return TargetSink(log)
            }],
            topologyGeneration: 1,
            clock: { NativePairingClock.milliseconds },
            environment: { TargetFixture.postingAllowedEnvironment }
        )
        var replies: [InputLeaseWireMessage] = []
        client.onInputLease = { replies.append($0) }
        server.onInputLease = { try target.receiveLease($0) }
        server.onInputEnvelope = { try target.receive($0) }
        server.onClosed = { _ in target.stop() }
        try target.setAllowed(true); try await f.request(client)
        try await f.wait { started.withLock { $0 } }
        try target.setAllowed(false)
        gate.signal()
        // A subsequent denied request is an ordering fence behind the admitted
        // request: its reply proves no old startup is still waiting to grant.
        try await f.request(client)
        try await f.wait { replies.contains { if case .denied(_, .permissionDenied) = $0 { true } else { false } } }
        #expect(!replies.contains { if case .grant = $0 { true } else { false } })
        #expect(target.lease == nil && server.isActive && client.isActive)
        await target.close()
    }
    @Test func closeReportsUncertainEmergencyReleaseInsteadOfSuccessfulDrain() async throws {
        let f = TargetFixture(); defer { f.remove() }
        let (client, server) = try await f.connect(); defer { client.close(); server.close() }
        let target = try f.target(server, log: TargetSinkLog(failEmergency: true))
        client.onInputLease = { _ in }
        try target.setAllowed(true); try await f.request(client)
        try await f.wait { target.lease != nil }
        target.stop(); await target.close()
        #expect(target.failure?.contains("uncertain OS release") == true)
        #expect(server.isStopped)
    }

    @Test func sourceControllerSequencesMotionBarriersRenewsAndWaitsForReleaseAck() async throws {
        let f = TargetFixture(); defer { f.remove() }
        let (client, server) = try await f.connect(); defer { client.close(); server.close() }
        let log = TargetSinkLog(), target = try f.target(server, log: log)
        let source = try NativeInputController(main: client)
        var events: [InputWirePacket] = []
        server.onInputEnvelope = { envelope in
            if let lease = target.lease { events.append(try envelope.decode(authorized: lease)) }
            try target.receive(envelope)
        }
        client.onInputLease = { try source.receive($0) }
        client.onClosed = { _ in source.stop() }
        try target.setAllowed(true)
        try await source.request(displayID: "test-display", topologyGeneration: 1, ttl: 200)
        try await f.wait { source.phase == .granted && client.inputChannelsReady && server.inputChannelsReady }
        try source.begin(anchor: .init(x: 10, y: 10))
        try source.move(dx: 4, dy: -2, scrollY: 0.5)
        try source.send(.press(.key(page: 7, usage: 4)))
        try source.move(dx: 3)
        try source.send(.release(.key(page: 7, usage: 4)))
        try await f.wait { log.value.withLock { $0.presses == 1 && $0.releases == 1 } && events.count == 5 }
        // Allow more than one original lease TTL. Renewed deadlines are derived
        // from request send time, never receipt time; no manual test renewal.
        let renewDeadline = ContinuousClock.now.advanced(by: .milliseconds(450))
        while ContinuousClock.now < renewDeadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(source.canCapture && target.lease != nil)
        let reliable = events.compactMap { packet -> (ReliableInput, UInt64)? in if case let .reliable(event, sequence) = packet.payload { (event, sequence) } else { nil } }
        #expect(reliable.map { $0.1 } == [1, 2, 3])
        #expect(reliable.contains { if case let .transition(final, nextEpoch, anchor, .press) = $0.0 { final.sequence == 1 && final.totals == .init(dx: 4, dy: -2, scrollY: 0.5) && nextEpoch == 2 && anchor == .init(x: 14, y: 8) } else { false } })
        #expect(reliable.contains { if case let .transition(final, nextEpoch, anchor, .release) = $0.0 { final.sequence == 2 && final.totals == .init(dx: 3) && nextEpoch == 3 && anchor == .init(x: 17, y: 8) } else { false } })
        source.release()
        #expect(!source.canCapture && source.phase == .releasing)
        try await f.wait { source.phase == .idle && target.lease == nil }
        #expect(client.isActive && source.failure == nil)
        await target.close(); source.stop()
    }
    @Test func sourceDenialIsRecoverableAndForgedGrantClosesInsteadOfCapturing() async throws {
        let f = TargetFixture(); defer { f.remove() }
        let (client, server) = try await f.connect(); defer { client.close(); server.close() }
        let target = try f.target(server, log: TargetSinkLog()), source = try NativeInputController(main: client)
        client.onInputLease = { try source.receive($0) }; client.onClosed = { _ in source.stop() }
        try await source.request(displayID: "test-display", topologyGeneration: 1)
        try await f.wait { source.phase == .idle && source.denial == .permissionDenied }
        #expect(!source.canCapture && client.isActive)
        #expect(throws: InputControllerError.unavailable) { try source.begin(anchor: .init(x: 0, y: 0)) }
        #expect(throws: InputControllerError.invalidReply) {
            try source.receive(.grant(requestID: UUID(), leaseID: UUID(), displayID: "test-display", topologyGeneration: 1, ttl: 1_000))
        }
        #expect(source.isStopped && !client.isActive)
        await target.close()
    }
    @Test func sourceInvalidLocalSequenceClosesAndTargetReleasesHeldKeys() async throws {
        let f = TargetFixture(); defer { f.remove() }
        let (client, server) = try await f.connect(); defer { client.close(); server.close() }
        let log = TargetSinkLog(), target = try f.target(server, log: log), source = try NativeInputController(main: client)
        client.onInputLease = { try source.receive($0) }; client.onClosed = { _ in source.stop() }
        try target.setAllowed(true); try await source.request(displayID: "test-display", topologyGeneration: 1)
        try await f.wait { source.phase == .granted && client.inputChannelsReady && server.inputChannelsReady }
        try source.begin(anchor: .init(x: 0, y: 0), held: [.key(page: 7, usage: 4)])
        try await f.wait { log.value.withLock { $0.presses == 1 } }
        #expect(throws: InputControllerError.invalidState) { try source.send(.press(.key(page: 7, usage: 4))) }
        #expect(!source.canCapture && source.isStopped)
        try await f.wait { target.isStopped }
        await target.close()
        #expect(log.value.withLock { $0.held.isEmpty && $0.releases == 1 })
    }

    @Test func reliableSnapshotSettlesFinalMotionEvenWhenLastMotionDeliveryIsDropped() async throws {
        let f = TargetFixture(); defer { f.remove() }
        let (client, server) = try await f.connect(); defer { client.close(); server.close() }
        let log = TargetSinkLog(), target = try f.target(server, log: log), source = try NativeInputController(main: client)
        client.onInputLease = { try source.receive($0) }; client.onClosed = { _ in source.stop() }
        var snapshots = 0
        server.onInputEnvelope = { envelope in
            if envelope.channel == .motion { return } // Simulate complete final Motion loss at application admission.
            if let lease = target.lease, case .reliable(.snapshot, _) = try envelope.decode(authorized: lease).payload { snapshots += 1 }
            try target.receive(envelope)
        }
        try target.setAllowed(true); try await source.request(displayID: "test-display", topologyGeneration: 1)
        try await f.wait { source.phase == .granted && client.inputChannelsReady && server.inputChannelsReady }
        try source.begin(anchor: .init(x: 0, y: 0)); try source.move(dx: 17, dy: -3, scrollX: 0.5, scrollY: 1.25)
        try await f.wait { snapshots >= 1 && log.value.withLock { $0.motion == .init(dx: 17, dy: -3, scrollX: 0.5, scrollY: 1.25) } }
        #expect(source.captureDeadline != nil && source.canCapture)
        source.release(); try await f.wait { source.phase == .idle }
        #expect(source.captureDeadline == nil)
        await target.close(); source.stop()
    }

    @Test(arguments: [NativeTransport.quic, .tcp], [-920.0, -456.0, -96.0])
    func staggeredScreensKeepTheSameLayoutPointAcrossEnterAndReturn(transport: NativeTransport, y: Double) async throws {
        let f = TargetFixture(); defer { f.remove() }
        let (client, server) = try await f.connect(transport: transport)
        defer { client.close(); server.close() }
        let log = TargetSinkLog(), target = try f.target(server, log: log), source = try NativeInputController(main: client)
        client.onInputLease = { try source.receive($0) }
        client.onClosed = { _ in source.stop() }
        try target.setAllowed(true)

        // Built-in below the peer, external to its right and 156 pt lower.
        let controller = f.peer.deviceID, receiver = f.local.deviceID
        let remoteBounds = try InputDisplayBounds(x: 0, y: 0, width: 2048, height: 1152)
        let external = try ScreenLayoutDisplayKey(device: controller, displayID: "external")
        let remote = try ScreenLayoutDisplayKey(device: receiver, displayID: "test-display")
        let layout = try ScreenLayout(localDevice: controller, displays: [
            .init(key: external, name: "External", role: .local,
                  frame: .init(x: 2048, y: 156, width: 1920, height: 1080),
                  nativeBounds: .init(x: 1512, y: -996, width: 1920, height: 1080)),
            .init(key: .init(device: controller, displayID: "builtin"), name: "Built-in", role: .local,
                  frame: .init(x: 536, y: 1152, width: 1512, height: 982),
                  nativeBounds: .init(x: 0, y: 0, width: 1512, height: 982)),
            .init(key: remote, name: "Remote", role: .remote,
                  frame: .init(x: 0, y: 0, width: 2048, height: 1152), nativeBounds: remoteBounds)
        ])
        guard case let .cross(enter) = layout.decision(
            active: external, previous: .init(x: 1518, y: y), current: .init(x: 1512, y: y),
            pointerIsClamped: true
        ) else { Issue.record("Missing external-to-remote seam"); return }
        #expect(enter.targetKey == remote)
        try await source.request(displayID: enter.targetKey.displayID, topologyGeneration: 1, bounds: remoteBounds)
        try await f.wait { source.phase == .granted && client.inputChannelsReady && server.inputChannelsReady }
        try source.begin(anchor: enter.entry)
        try source.move(dx: -12)
        try await f.wait { log.value.withLock { $0.motion.dx == -12 } }
        #expect(log.value.withLock { $0.anchor } == InputAnchor(x: 2045, y: y + 1152))
        #expect(source.currentAnchor.y == y + 1152)
        guard case let .cross(back) = layout.decision(
            active: remote, previous: source.currentAnchor, current: .init(x: 2050, y: source.currentAnchor.y),
            pointerIsClamped: false
        ) else { Issue.record("Missing return seam"); return }
        #expect(back.targetKey == external)
        #expect(back.entry.y == y)
        source.release(); try await f.wait { source.phase == .idle }
        await target.close(); source.stop()
    }

    @Test func sourceClampsBeforeAccumulatingSoBarriersCannotDriftBeyondTarget() async throws {
        let f = TargetFixture(); defer { f.remove() }
        let (client, server) = try await f.connect(); defer { client.close(); server.close() }
        let log = TargetSinkLog(), target = try f.target(server, log: log), source = try NativeInputController(main: client)
        client.onInputLease = { try source.receive($0) }; client.onClosed = { _ in source.stop() }
        try target.setAllowed(true)
        try await source.request(displayID: "test-display", topologyGeneration: 1, bounds: .init(x: 0, y: 0, width: 100, height: 100))
        try await f.wait { source.phase == .granted && client.inputChannelsReady && server.inputChannelsReady }
        try source.begin(anchor: .init(x: 50, y: 50))
        try source.move(dx: 1_000, dy: -1_000)
        try source.send(.press(.key(page: 7, usage: 4)))
        try source.move(dx: -1)
        try source.send(.release(.key(page: 7, usage: 4)))
        try await f.wait { log.value.withLock { $0.releases == 1 } }
        #expect(log.value.withLock { $0.motion.dx == 48 && $0.motion.dy == -50 })
        source.release(); try await f.wait { source.phase == .idle }
        await target.close(); source.stop()
    }

    @Test(arguments: [NativeTransport.quic, .tcp])
    func inputOnlyBindingRetiresOldLeaseAndAllowsFreshInput(transport: NativeTransport) async throws {
        let f = TargetFixture(); defer { f.remove() }
        let (client, server) = try await f.connect(transport: transport, capabilities: [.heartbeat, .input, .deliveryProbe])
        defer { client.close(); server.close() }
        let log = TargetSinkLog()
        let target = try f.target(server, log: log)
        var probes = 0
        server.onDeliveryProbe = { _ in probes += 1 }
        try await client.sendDeliveryProbe(Data([1]))
        try await f.wait { probes == 1 }
        var replies: [InputLeaseWireMessage] = []
        client.onInputLease = { replies.append($0) }
        try target.setAllowed(true)
        try await f.request(client)
        try await f.wait { target.lease != nil && replies.count == 1 }
        let old = try #require(target.lease)
        try f.press(client, target: target)
        try await f.wait { log.value.withLock { $0.presses == 1 } }
        try target.setAllowed(false)
        server.restrictToIncomingInput()
        try await f.wait { replies.count == 2 }
        guard case .revoked(old.id, .permissionRevoked) = replies[1] else { throw TargetSinkError.failed }
        #expect(log.value.withLock { $0.held.isEmpty && $0.releases == 1 })
        try await client.sendDeliveryProbe(Data([2]))
        await #expect(throws: ControlProtocolError.notReady) { try await server.sendDeliveryProbe(Data([3])) }
        try target.setAllowed(true)
        try await f.request(client)
        try await f.wait { target.lease != nil && replies.count == 3 }
        #expect(probes == 1)
        #expect(target.lease?.id != old.id)
        #expect(server.isActive && server.isInputOnly)
        try f.press(client, target: target)
        try await f.wait { log.value.withLock { $0.presses == 2 } }
        await target.close()
    }

    @Test(arguments: [NativeTransport.quic, .tcp])
    func continuousAndDiscreteWheelScrollsDeliverEndToEndAcrossTransports(transport: NativeTransport) async throws {
        let f = TargetFixture(); defer { f.remove() }
        let (client, server) = try await f.connect(transport: transport); defer { client.close(); server.close() }
        let log = TargetSinkLog(), target = try f.target(server, log: log), source = try NativeInputController(main: client)
        client.onInputLease = { try source.receive($0) }; client.onClosed = { _ in source.stop() }
        try target.setAllowed(true)
        try await source.request(displayID: "test-display", topologyGeneration: 1)
        try await f.wait { source.phase == .granted && client.inputChannelsReady && server.inputChannelsReady }
        try source.begin(anchor: .init(x: 10, y: 10))
        try source.move(scrollX: 4, scrollY: -15)
        try source.send(.discreteScroll(x: 0, y: -1))
        try source.send(.discreteScroll(x: 0, y: -0.125))
        try await f.wait {
            log.value.withLock {
                $0.motion.scrollX == 4 && $0.motion.scrollY == -15 && $0.discreteScrolls.count == 2
            }
        }
        let scrolls = log.value.withLock { $0.discreteScrolls }
        #expect(scrolls[0].x == 0 && scrolls[0].y == -1)
        #expect(scrolls[1].x == 0 && scrolls[1].y == -0.125)

        // Exercise the controller's actual smoothing path through both transports.
        let previous = (MacWheelGlide.isEnabled, MacScrollReversal.isEnabled)
        defer { MacWheelGlide.isEnabled = previous.0; MacScrollReversal.isEnabled = previous.1 }
        MacWheelGlide.isEnabled = true
        MacScrollReversal.isEnabled = true
        let wheel = try #require(CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 2,
                                        wheel1: 1, wheel2: -1, wheel3: 0))
        let buffer = MacCaptureBuffer(deadline: 1_000) {}
        try #require(buffer.captureWheel(wheel, now: 0))
        for i in 1...80 {
            buffer.flushWheel(now: Double(i) * 0.008, deadlineClock: UInt64(i * 8))
            for event in buffer.drain().events {
                guard case let .motion(delta) = event else { Issue.record("Unexpected detent"); continue }
                try source.move(scrollX: delta.scrollX, scrollY: delta.scrollY)
            }
        }
        try await f.wait { log.value.withLock { $0.motion.scrollX == 4 + 59 && $0.motion.scrollY == -15 - 59 } }
        #expect(log.value.withLock { $0.discreteScrolls.count } == 2)
        source.release(); try await f.wait { source.phase == .idle }
        await target.close(); source.stop()
    }

}
