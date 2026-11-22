import Foundation
import Network
import Testing
@testable import DeskFuseCore

@MainActor
private struct BulkFixture {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("deskfuse-bulk-node-\(UUID())")
    let first = try! NativeIdentity.ephemeral(), second = try! NativeIdentity.ephemeral()
    func pair(capabilities: ControlCapabilities = [.heartbeat, .bulk]) async throws -> (NativeMainNode, NativeMainNode) {
        var firstStore = try PeerTrustStore(directory: directory.appendingPathComponent("first")), secondStore = try PeerTrustStore(directory: directory.appendingPathComponent("second"))
        try firstStore.trust(.init(deviceID: second.deviceID, pairingContextID: Data(repeating: 3, count: 32), trustedAt: Date()))
        try secondStore.trust(.init(deviceID: first.deviceID, pairingContextID: Data(repeating: 3, count: 32), trustedAt: Date()))
        let client = try await NativeMainNode.open(identity: first, peer: second.deviceID, directory: directory.appendingPathComponent("first"), options: .init(capabilities: capabilities))
        let server = try await NativeMainNode.open(identity: second, peer: first.deviceID, directory: directory.appendingPathComponent("second"), options: .init(capabilities: capabilities))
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
    @Test func mainConfirmationIsRequiredBeforePayloadAndMainCloseStopsBothSockets() async throws {
        let f = BulkFixture(); defer { f.remove() }
        let (client, server) = try await f.pair(); defer { client.close(); server.close() }
        let listener = try NativeBulkNode(main: server, accepting: true)
        let port = try await listener.startAccepting(bindHost: .ipv4(.loopback))
        let connector = try NativeBulkNode(main: client, accepting: false, ticket: listener.ticket)
        defer { listener.close(); connector.close() }
        var confirmation: BulkControlMessage?, serverBytes = Data(), clientBytes = Data()
        client.onBulk = { confirmation = $0 }
        listener.onPayload = { serverBytes.append($0) }; connector.onPayload = { clientBytes.append($0) }
        try connector.connect(host: .ipv4(.loopback), port: port)
        try await f.wait { confirmation != nil }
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
        #expect(throws: BulkProtocolError.tooLarge) { try BulkMessage.payload(Data(repeating: 0, count: 32_769)).framed() }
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

}
