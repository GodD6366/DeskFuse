import Foundation
import Network
import Testing
@testable import DeskFuseCore

@MainActor
private struct BulkFixture {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("deskfuse-bulk-node-\(UUID())")
    let first = try! NativeIdentity.ephemeral(), second = try! NativeIdentity.ephemeral()
    func pair(capabilities: ControlCapabilities = [.heartbeat, .bulk], transport: NativeTransport = .tcp) async throws -> (NativeMainNode, NativeMainNode) {
        var firstStore = try PeerTrustStore(directory: directory.appendingPathComponent("first")), secondStore = try PeerTrustStore(directory: directory.appendingPathComponent("second"))
        try firstStore.trust(.init(deviceID: second.deviceID, pairingContextID: Data(repeating: 3, count: 32), trustedAt: Date()))
        try secondStore.trust(.init(deviceID: first.deviceID, pairingContextID: Data(repeating: 3, count: 32), trustedAt: Date()))
        let client = try await NativeMainNode.open(identity: first, peer: second.deviceID, directory: directory.appendingPathComponent("first"), options: .init(capabilities: capabilities), transport: transport)
        let server = try await NativeMainNode.open(identity: second, peer: first.deviceID, directory: directory.appendingPathComponent("second"), options: .init(capabilities: capabilities), transport: transport)
        let port = try await server.startAccepting(bindHost: .ipv4(.loopback))
        try client.connect(host: .ipv4(.loopback), port: port)
        try await wait { client.isActive && server.isActive }
        return (client, server)
    }
    func wait(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(7))
        while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        try #require(condition())
    }
    func remove() { try? FileManager.default.removeItem(at: directory) }
}

@Suite("Main-confirmed independent pinned Bulk socket")
@MainActor
struct NativeBulkNodeTests {
    @Test(arguments: [NativeTransport.tcp, .quic]) func mainConfirmationIsRequiredBeforePayloadAndMainCloseStopsBothSockets(transport: NativeTransport) async throws {
        let f = BulkFixture(); defer { f.remove() }
        let (client, server) = try await f.pair(transport: transport); defer { client.close(); server.close() }
        let listener = try NativeBulkNode(main: server, accepting: true)
        let port = try await listener.startAccepting(bindHost: .ipv4(.loopback))
        let connector = try NativeBulkNode(main: client, accepting: false, ticket: listener.ticket)
        defer { listener.close(); connector.close() }
        var confirmation: BulkControlMessage?, serverBytes = Data(), clientBytes = Data()
        client.onBulk = { confirmation = $0 }
        listener.onPayload = { serverBytes.append($0) }; connector.onPayload = { clientBytes.append($0) }
        try connector.connect(host: .ipv4(.loopback), port: port)
        try await f.wait { confirmation != nil || listener.isStopped || connector.isStopped }
        #expect(listener.reason == nil)
        #expect(connector.reason == nil)
        try #require(confirmation != nil)
        #expect(!listener.isActive && !connector.isActive)
        await #expect(throws: BulkProtocolError.notReady) { try await connector.send(Data([1])) }
        try connector.confirmFromMain(try #require(confirmation))
        #expect(throws: BulkProtocolError.bindingMismatch) { try connector.confirmFromMain(try #require(confirmation)) }
        try await f.wait { listener.isActive && connector.isActive }
        #expect(listener.authenticatedPeer == f.first.deviceID && connector.authenticatedPeer == f.second.deviceID)
        let block = Data((0..<32_768).map { UInt8($0 % 251) })
        for _ in 0..<64 { try await connector.send(block) }
        try await f.wait { serverBytes.count == block.count * 64 }
        #expect(serverBytes == Data(repeating: 0, count: 0) + (0..<64).reduce(into: Data()) { data, _ in data.append(block) })
        try await listener.send(Data("reverse".utf8))
        try await f.wait { clientBytes == Data("reverse".utf8) }
        var stops = 0; connector.onClosed = { _ in stops += 1 }
        client.close(reason: "local-unpaired")
        #expect(connector.isStopped && stops == 1)
        try await f.wait { listener.isStopped }
        connector.close(); #expect(stops == 1)
        await #expect(throws: BulkProtocolError.notReady) { try await connector.send(Data([1])) }
        #expect(connector.peakQueuedBytes <= 128 * 1024)
    }
    @Test func sendBudgetDoesNotStallFastLinksButStillThrottlesRealtime() throws {
        // 4 GiB/s：同一毫秒内连发 16 个 256 KiB 分块不应被毫秒时钟卡住。
        var fast = BulkSendBudget()
        for _ in 0..<16 { #expect(try fast.admit(bytes: 256 * 1024, now: 10, rate: 4 * 1024 * 1024 * 1024) == 0) }
        // 键鼠/音频活跃（64 MiB/s）：突发只有 2 MiB，同一毫秒内第 9 个 256 KiB 要等。
        var realtime = BulkSendBudget()
        for _ in 0..<8 { #expect(try realtime.admit(bytes: 256 * 1024, now: 10, rate: 64 * 1024 * 1024) == 0) }
        #expect(try realtime.admit(bytes: 256 * 1024, now: 10, rate: 64 * 1024 * 1024) > 0)
        // 一个 1 MiB 大分块消息（含帧头）必须能在限速下发出，而不是被判超限关闭连接。
        var single = BulkSendBudget()
        #expect(try single.admit(bytes: BulkMessage.maximumBodyBytes + 4, now: 10, rate: 64 * 1024 * 1024) == 0)
    }
    @Test func realtimePacingAdaptsToRoundTripInsteadOfFixedCap() {
        var c = BulkRateController()
        // 空闲：不设限，只积累基线（1 ms）。
        for s in 1...5 { c.observe(rtt: 1, sample: UInt64(s), realtime: false) }
        #expect(c.rate(rtt: 1, realtime: false) == BulkRateController.unlimited)
        #expect(c.rate(rtt: 1, realtime: true) == BulkRateController.initialRealtime)
        // 雷电：键鼠活跃但 RTT 不涨，约 9 个采样（~1 s）爆发回到上限，远高于雷电实测吞吐。
        var sample: UInt64 = 5
        for _ in 0..<9 { sample += 1; c.observe(rtt: 1, sample: sample, realtime: true) }
        #expect(c.realtimeRate == BulkRateController.realtimeCeiling)
        // 同一采样重复读取（每个分块都会读）不得重复调整。
        c.observe(rtt: 40, sample: sample, realtime: true)
        #expect(c.realtimeRate == BulkRateController.realtimeCeiling)
        // Wi-Fi 排队：RTT 抬升超过基线+12 ms 就乘性减，直到下限。
        for _ in 0..<20 { sample += 1; c.observe(rtt: 40, sample: sample, realtime: true) }
        #expect(c.realtimeRate == BulkRateController.minimumRealtime)
        // 中间地带（轻微抖动）保持不变。
        sample += 1; c.observe(rtt: 8, sample: sample, realtime: true)
        #expect(c.realtimeRate == BulkRateController.minimumRealtime)
        // 高延迟远程链路仍保持硬上限。
        #expect(c.rate(rtt: 200, realtime: false) == BulkRateController.slowLinkRate)
    }
    @Test func wrongTicketAndUnnegotiatedCapabilityCannotAuthorizeBulk() async throws {
        let f = BulkFixture(); defer { f.remove() }
        let (plainClient, plainServer) = try await f.pair(capabilities: [.heartbeat]); defer { plainClient.close(); plainServer.close() }
        #expect(throws: ControlProtocolError.unsupportedCapability) { try NativeBulkNode(main: plainClient, accepting: true) }
        plainClient.close(); plainServer.close()
        let (client, server) = try await f.pair(); defer { client.close(); server.close() }
        let listener = try NativeBulkNode(main: server, accepting: true)
        let port = try await listener.startAccepting(bindHost: .ipv4(.loopback))
        let wrong = try NativeBulkNode(main: client, accepting: false, ticket: UUID())
        defer { listener.close(); wrong.close() }
        client.onBulk = { _ in Issue.record("wrong Bulk ticket must never be confirmed through main") }
        try wrong.connect(host: .ipv4(.loopback), port: port)
        try await f.wait { listener.isStopped && wrong.isStopped }
        #expect(!listener.isActive && !wrong.isActive && client.isActive && server.isActive)
    }
    @Test func confirmationFromOtherTicketAndDuplicateConfirmationAreRejected() async throws {
        let f = BulkFixture(); defer { f.remove() }
        let (client, server) = try await f.pair(); defer { client.close(); server.close() }
        let listener = try NativeBulkNode(main: server, accepting: true), connector = try NativeBulkNode(main: client, accepting: false)
        defer { listener.close(); connector.close() }
        #expect(throws: BulkProtocolError.bindingMismatch) { try connector.confirmFromMain(.confirmed(ticket: UUID())) }
        #expect(throws: BulkProtocolError.bindingMismatch) { try listener.confirmFromMain(.confirmed(ticket: listener.ticket)) }
        #expect(throws: BulkProtocolError.bindingMismatch) { try connector.confirmFromMain(.confirmed(ticket: connector.ticket)) }
        #expect(!connector.isActive)
    }
    @Test func mainClosureStopsListenerAndWakesPreparationWithoutLeavingAChild() async throws {
        let f = BulkFixture(); defer { f.remove() }
        let (client, server) = try await f.pair(); defer { client.close(); server.close() }
        let listener = try NativeBulkNode(main: server, accepting: true)
        let prepare = Task { try await listener.startAccepting(bindHost: .ipv4(.loopback)) }
        await Task.yield()
        server.close(reason: "app-exit")
        _ = try? await prepare.value
        #expect(listener.isStopped && listener.listeningPort == nil)
        await #expect(throws: BulkProtocolError.unexpected) { try await listener.startAccepting(bindHost: .ipv4(.loopback)) }
    }
    @Test func bulkWireBodiesAndMainControlAreBoundedAndTruncationIsRejected() throws {
        let binding = ControlBinding(sessionID: UUID(), generation: 1), ticket = UUID()
        let messages: [BulkMessage] = [.hello(binding, ticket: ticket), .ready(binding, ticket: ticket), .payload(Data(repeating: 4, count: 32_768))]
        for message in messages {
            let framed = try message.framed()
            for split in [0,1,4,48,framed.count].filter({ $0 <= framed.count }) {
                var decoder = try ControlMessageDecoder(maximum: BulkMessage.maximumBodyBytes)
                let bodies = try decoder.append(Data(framed.prefix(split)), now: 1) + decoder.append(Data(framed.dropFirst(split)), now: 2)
                #expect(try bodies.map(BulkMessage.decode) == [message])
            }
        }
        let chunk = BulkMessage.payload(Data(repeating: 5, count: BulkMessage.maximumLinkPayloadBytes))
        var linkDecoder = try ControlMessageDecoder(maximum: BulkMessage.maximumBodyBytes)
        let framedChunk = try chunk.framed()
        let decoded = try stride(from: 0, to: framedChunk.count, by: 64 * 1024).flatMap {
            try linkDecoder.append(framedChunk.subdata(in: $0..<min($0 + 64 * 1024, framedChunk.count)), now: 1)
        }
        #expect(try decoded.map(BulkMessage.decode) == [chunk])
        #expect(throws: BulkProtocolError.tooLarge) { try BulkMessage.payload(Data(repeating: 0, count: BulkMessage.maximumLinkPayloadBytes + 1)).framed() }
        #expect(throws: BulkProtocolError.tooLarge) { try BulkMessage.payload(Data()).framed() }
        #expect(throws: BulkProtocolError.malformed) { try BulkMessage.decode(Data([1])) }
        for message: BulkControlMessage in [.offer(ticket: ticket, port: 123), .confirmed(ticket: ticket)] {
            let framed = try ControlMessage.bulk(binding, message).framed()
            #expect(try ControlMessage.decode(Data(framed.dropFirst(4))) == .bulk(binding, message))
            let encoded = try message.encoded()
            for length in 0..<encoded.count { #expect(throws: BulkProtocolError.malformed) { try BulkControlMessage.decode(Data(encoded.prefix(length))) } }
        }
        #expect(throws: BulkProtocolError.malformed) { try BulkControlMessage.offer(ticket: ticket, port: 0).encoded() }
    }
    @Test func actualWrongPinAndPayloadBeforeBindingNeverBecomeActive() async throws {
        for wrongPin in [false, true] {
            let f = BulkFixture(); defer { f.remove() }
            let (client, server) = try await f.pair(); defer { client.close(); server.close() }
            let listener = try NativeBulkNode(main: server, accepting: true)
            let port = try await listener.startAccepting(bindHost: .ipv4(.loopback))
            defer { listener.close() }
            let identity = wrongPin ? try NativeIdentity.ephemeral() : f.first
            let parameters = try NativeTLS.parameters(transport: .tcp, purpose: .bulk, identity: identity, peer: .pinned(f.second.deviceID))
            let raw = NWConnection(host: .ipv4(.loopback), port: NWEndpoint.Port(rawValue: port)!, using: parameters)
            raw.stateUpdateHandler = { state in
                if case .ready = state {
                    raw.send(content: try! BulkMessage.payload(Data([1])).framed(), completion: .contentProcessed { _ in })
                }
            }
            raw.start(queue: DispatchQueue(label: "deskfuse-bulk-negative-test"))
            try await f.wait { listener.isStopped }
            raw.cancel()
            #expect(!listener.isActive && server.isActive && client.isActive)
            if wrongPin { #expect(listener.authenticatedPeer == nil) }
        }
    }
    @Test func withholdingMainConfirmationTimesOutWithoutDeliveringPayload() async throws {
        let f = BulkFixture(); defer { f.remove() }
        let (client, server) = try await f.pair(); defer { client.close(); server.close() }
        let listener = try NativeBulkNode(main: server, accepting: true)
        let port = try await listener.startAccepting(bindHost: .ipv4(.loopback))
        let connector = try NativeBulkNode(main: client, accepting: false, ticket: listener.ticket)
        defer { listener.close(); connector.close() }
        client.onBulk = { _ in } // Do not route the main confirmation to Bulk.
        try connector.connect(host: .ipv4(.loopback), port: port)
        try await f.wait { connector.isStopped && listener.isStopped }
        #expect(!connector.isActive && !listener.isActive && client.isActive && server.isActive)
        #expect([connector.reason, listener.reason].contains("timeout"))
    }

    @Test func transportEnforcesIPv4OnlyAndRejectsIPv6Endpoints() throws {
        #expect(NativeConnectionRoute.isIPv6Address("fe80::1a2b:3c4d:5e6f"))
        #expect(NativeConnectionRoute.isIPv6Address("FE80::1%bridge0"))
        #expect(NativeConnectionRoute.isIPv6Address("[fe80::1%bridge0]:59445"))
        #expect(NativeConnectionRoute.isIPv6Address("fe80::1%bridge0#59445"))
        #expect(NativeConnectionRoute.isIPv6Address("::1"))
        #expect(!NativeConnectionRoute.isIPv6Address("192.168.1.20"))
        #expect(!NativeConnectionRoute.isIPv6Address("127.0.0.1:50946"))
        #expect(!NativeConnectionRoute.isIPv6Address("169.254.10.20#59445"))
        #expect(!NativeConnectionRoute.isIPv6Address("mac-mini.local"))

        #expect(NativeConnectionRoute.isIPv6Host(.ipv6(.loopback)))
        #expect(NativeConnectionRoute.isIPv6Host(NWEndpoint.Host("fe80::1%bridge0")))
        #expect(!NativeConnectionRoute.isIPv6Host(.ipv4(.loopback)))
        #expect(!NativeConnectionRoute.isIPv6Host(NWEndpoint.Host("192.168.10.5")))

        let ipv4 = NWEndpoint.Host("192.168.10.5")
        #expect(NativeConnectionRoute.nwEndpointHostString(ipv4) == "192.168.10.5")

        let identity = try NativeIdentity.ephemeral()
        let peer = try NativeIdentity.ephemeral().deviceID
        for transport in [NativeTransport.tcp, .quic] {
            let params = try NativeTLS.parameters(transport: transport, purpose: .main, identity: identity, peer: .pinned(peer))
            let ip = params.defaultProtocolStack.internetProtocol as? NWProtocolIP.Options
            #expect(ip?.version == .v4)
        }

        let invalidPref = NativePeerConnectionPreference(endpoint: .hostPort(host: "fe80::1%bridge0", port: 59445), transport: .quic)
        #expect(throws: (any Error).self) { try invalidPref.validate() }
        let validPref = NativePeerConnectionPreference(endpoint: .hostPort(host: "169.254.10.20", port: 59445), transport: .quic)
        try validPref.validate()
    }

    @Test(arguments: [NativeTransport.quic, .tcp])
    func mainAndBulkConnectionsStayStrictlyOnIPv4(transport: NativeTransport) async throws {
        let f = BulkFixture(); defer { f.remove() }
        let (client, server) = try await f.pair(transport: transport); defer { client.close(); server.close() }
        #expect(client.bulkConnectHost == .ipv4(.loopback))
        #expect(server.bulkConnectHost == .ipv4(.loopback))
        if let route = client.connectionRoute, !route.remoteEndpoint.isEmpty {
            #expect(!NativeConnectionRoute.isIPv6Address(route.remoteEndpoint))
            #expect(!NativeConnectionRoute.isIPv6Address(route.localEndpoint))
        }
        let listener = try NativeBulkNode(main: server, accepting: true)
        defer { listener.close() }
        let connector = try NativeBulkNode(main: client, accepting: false, ticket: listener.ticket)
        defer { connector.close() }
        #expect(throws: BulkProtocolError.unexpected) {
            try connector.connect(host: .ipv6(.loopback), port: 4433)
        }
        #expect(throws: BulkProtocolError.unexpected) {
            try connector.connect(host: NWEndpoint.Host("fe80::1%bridge0"), port: 4433)
        }
    }
}
