import DeskFuseCore
import Foundation
import Network
import Testing
@testable import DeskFuseAppSupport

@Suite("Real main-confirmed clipboard Bulk business")
@MainActor
struct ClipboardBulkTransportTests {
    private func wait(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(8))
        while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        try #require(condition())
    }
    private func pair(_ root: URL, transport: NativeTransport = .tcp) async throws -> (NativeMainNode, NativeMainNode) {
        let a = try NativeIdentity.ephemeral(), b = try NativeIdentity.ephemeral()
        let first = root.appendingPathComponent("first"), second = root.appendingPathComponent("second")
        var sa = try PeerTrustStore(directory: first), sb = try PeerTrustStore(directory: second)
        try sa.trust(.init(deviceID: b.deviceID, pairingContextID: Data(repeating: 3, count: 32), trustedAt: Date()))
        try sb.trust(.init(deviceID: a.deviceID, pairingContextID: Data(repeating: 3, count: 32), trustedAt: Date()))
        let options = ControlSessionOptions(capabilities: [.heartbeat, .clipboard, .bulk])
        let client = try await NativeMainNode.open(identity: a, peer: b.deviceID, directory: first, options: options, transport: transport)
        let server = try await NativeMainNode.open(identity: b, peer: a.deviceID, directory: second, options: options, transport: transport)
        let port = try await server.startAccepting(bindHost: .ipv4(.loopback))
        try client.connect(host: .ipv4(.loopback), port: port)
        try await wait { client.isActive && server.isActive }
        return (client, server)
    }
    @Test(arguments: [NativeTransport.tcp, .quic]) func simultaneousOpenConvergesAndMainCloseStopsBothDirections(transport: NativeTransport) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("deskfuse-bulk-open-\(transport.rawValue)-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let (client, server) = try await pair(root, transport: transport); defer { client.close(); server.close() }
        let a = ClipboardBulkTransport(main: client, bindHost: .ipv4(.loopback)), b = ClipboardBulkTransport(main: server, bindHost: .ipv4(.loopback))
        defer { a.stop(); b.stop() }
        var receivedA: [ClipboardBulkMessage] = [], receivedB: [ClipboardBulkMessage] = []
        a.onPayload = { receivedA.append($0) }; b.onPayload = { receivedB.append($0) }
        async let openedA: Void = a.ensureActive()
        async let openedB: Void = b.ensureActive()
        _ = try await (openedA, openedB)
        #expect(a.isActive && b.isActive)
        let requestA = UUID(), requestB = UUID()
        try await a.send(.cancel(requestID: requestA)); try await b.send(.committed(requestID: requestB))
        try await wait { receivedA.count == 1 && receivedB.count == 1 }
        #expect(receivedA == [.committed(requestID: requestB)] && receivedB == [.cancel(requestID: requestA)])
        client.close(reason: "test-stop")
        #expect(a.isStopped && !a.isActive)
        try await wait { b.isStopped }
        await #expect(throws: BulkProtocolError.notReady) { try await a.ensureActive() }
    }
    @Test(arguments: [NativeTransport.tcp, .quic]) func failedChildCanReopenWithoutReplacingMainBinding(transport: NativeTransport) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("deskfuse-bulk-retry-\(transport.rawValue)-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let (client, server) = try await pair(root, transport: transport); defer { client.close(); server.close() }
        let a = ClipboardBulkTransport(main: client, bindHost: .ipv4(.loopback)), b = ClipboardBulkTransport(main: server, bindHost: .ipv4(.loopback))
        defer { a.stop(); b.stop() }
        let binding = client.snapshot.binding
        b.onPayload = { _ in throw BulkProtocolError.unexpected }
        try await a.ensureActive()
        try await a.send(.cancel(requestID: UUID()))
        try await wait { !a.isActive && !b.isActive }
        #expect(client.isActive && server.isActive)
        var received: [ClipboardBulkMessage] = []
        b.onPayload = { received.append($0) }
        try await b.ensureActive()
        try await wait { a.isActive && b.isActive }
        try await a.send(.cancel(requestID: UUID()))
        try await wait { received.count == 1 }
        #expect(a.isActive && b.isActive && client.snapshot.binding == binding && server.snapshot.binding == binding)
    }
    @Test(arguments: [NativeTransport.tcp, .quic]) func unexpectedBulkControlAndStaleOfferNeverDisconnectMain(transport: NativeTransport) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("deskfuse-bulk-isolation-\(transport.rawValue)-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let (client, server) = try await pair(root, transport: transport); defer { client.close(); server.close() }
        #expect(client.connectionRoute?.remoteEndpoint.isEmpty == false)
        #expect(server.connectionRoute?.remoteEndpoint.isEmpty == false)
        let a = ClipboardBulkTransport(main: client, bindHost: .ipv4(.loopback)), b = ClipboardBulkTransport(main: server, bindHost: .ipv4(.loopback))
        defer { a.stop(); b.stop() }
        var received: [ClipboardBulkMessage] = []
        b.onPayload = { received.append($0) }
        // Late or stale Bulk confirmation before any local Bulk socket exists must never tear down main.
        try await client.sendBulk(.confirmed(ticket: UUID()))
        try await a.ensureActive()
        try await wait { a.isActive && b.isActive }
        // Even an unexpected confirmation while active only closes the Bulk child, leaving main intact.
        try await client.sendBulk(.confirmed(ticket: UUID()))
        try await wait { !b.isActive }
        #expect(client.isActive && server.isActive)
        // Reopening Bulk on the surviving main succeeds immediately.
        try await b.ensureActive()
        try await wait { a.isActive && b.isActive }
        let requestID = UUID()
        try await a.send(.cancel(requestID: requestID))
        try await wait { received == [.cancel(requestID: requestID)] }
        #expect(client.isActive && server.isActive)
    }
    @Test(arguments: [NativeTransport.tcp, .quic]) func multiMiBObjectUsesSeparateSocketAndBulkFailureKeepsMainUsable(transport: NativeTransport) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("deskfuse-bulk-business-\(transport.rawValue)-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let (client, server) = try await pair(root, transport: transport); defer { client.close(); server.close() }
        #expect(client.bulkConnectHost != nil && server.bulkConnectHost != nil)
        let source = try ClipboardHistoryStore(directory: root.appendingPathComponent("source")), target = try ClipboardHistoryStore(directory: root.appendingPathComponent("target"))
        let sender = ClipboardExchange(local: client.localDeviceID, peer: server.localDeviceID, history: source)
        let receiver = ClipboardExchange(local: server.localDeviceID, peer: client.localDeviceID, history: target)
        let a = ClipboardBulkTransport(main: client, bindHost: .ipv4(.loopback)), b = ClipboardBulkTransport(main: server, bindHost: .ipv4(.loopback))
        let send = ClipboardConnection(exchange: sender, sendBulk: { try await a.send($0) }, send: { try await client.sendClipboard($0) })
        let receive = ClipboardConnection(exchange: receiver, sendBulk: { try await b.send($0) }, send: { try await server.sendClipboard($0) })
        client.onClipboard = { try send.receive($0) }; server.onClipboard = { try receive.receive($0) }
        a.onPayload = { try send.receiveBulk($0) }; b.onPayload = { try receive.receiveBulk($0) }
        a.onClosed = { if !send.isStopped { try? send.bulkClosed() } }
        b.onClosed = { if !receive.isStopped { try? receive.bulkClosed() } }
        var items: [IncomingClipboardItem] = [], failures = 0
        receive.onUpdate = { items = $0; _ = $1 }
        send.onFailure = { _ in failures += 1 }; receive.onFailure = { _ in failures += 1 }
        try await receive.setReceiveAllowed(true)
        let bytes = Data(repeating: 63, count: 2 * 1024 * 1024 + 7)
        let snapshot = try LocalClipboardSnapshot(source: client.localDeviceID, bytes: ["public.png": bytes])
        let id = try await source.store(PreparedClipboard(offer: snapshot.offer, downloaded: snapshot.bytes))
        try await send.share(id)
        try await wait { items.count == 1 }
        let first = try #require(items.first)
        #expect(first.requiresBulk && !first.locallyAvailable)
        try await b.ensureActive()
        try await receive.prepare(first.offerID, usingBulk: true)
        try await wait { items.first?.locallyAvailable == true }
        #expect(try await target.prepare(first.historyID).cachedBytes["public.png"] == bytes)
        // Confirm all source handles have observed the durable peer ack.
        let limit = ContinuousClock.now.advanced(by: .seconds(3))
        while try await source.statistics().protectedReferences > 0, ContinuousClock.now < limit { try await Task.sleep(for: .milliseconds(5)) }
        #expect(try await source.statistics().protectedReferences == 0)
        b.stop()
        try await wait { !a.isActive }
        #expect(client.isActive && server.isActive && failures == 0 && !send.isStopped && !receive.isStopped)
        // Small-object business is still usable over the existing main socket.
        let small = try LocalClipboardSnapshot(source: client.localDeviceID, bytes: ["public.utf8-plain-text": Data("main still works".utf8)])
        let smallID = try await source.store(PreparedClipboard(offer: small.offer, downloaded: small.bytes))
        try await send.share(smallID)
        try await wait { items.count == 2 }
        #expect(items.first?.title == "main still works" && items.first?.locallyAvailable == true)
        a.stop(); await send.close(); await receive.close(); try await source.close(); try await target.close()
    }

    @Test(arguments: [NativeTransport.tcp, .quic])
    func bidirectionalAsymmetricMultiMiBScreenshotsSucceedAndDeduplicateConcurrentPrepares(transport: NativeTransport) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("deskfuse-bulk-bidirectional-\(transport.rawValue)-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let (client, server) = try await pair(root, transport: transport)
        defer { client.close(); server.close() }

        let storeA = try ClipboardHistoryStore(directory: root.appendingPathComponent("storeA"))
        let storeB = try ClipboardHistoryStore(directory: root.appendingPathComponent("storeB"))
        let exchangeA = ClipboardExchange(local: client.localDeviceID, peer: server.localDeviceID, history: storeA)
        let exchangeB = ClipboardExchange(local: server.localDeviceID, peer: client.localDeviceID, history: storeB)
        let bulkA = ClipboardBulkTransport(main: client, bindHost: .ipv4(.loopback))
        let bulkB = ClipboardBulkTransport(main: server, bindHost: .ipv4(.loopback))
        let connA = ClipboardConnection(exchange: exchangeA, sendBulk: { try await bulkA.send($0) }, send: { try await client.sendClipboard($0) })
        let connB = ClipboardConnection(exchange: exchangeB, sendBulk: { try await bulkB.send($0) }, send: { try await server.sendClipboard($0) })

        client.onClipboard = { try connA.receive($0) }
        server.onClipboard = { try connB.receive($0) }
        bulkA.onPayload = { try connA.receiveBulk($0) }
        bulkB.onPayload = { try connB.receiveBulk($0) }
        bulkA.onClosed = { if !connA.isStopped { try? connA.bulkClosed() } }
        bulkB.onClosed = { if !connB.isStopped { try? connB.bulkClosed() } }

        var itemsOnA: [IncomingClipboardItem] = []
        var itemsOnB: [IncomingClipboardItem] = []
        var failures = 0
        connA.onUpdate = { itemsOnA = $0; _ = $1 }
        connB.onUpdate = { itemsOnB = $0; _ = $1 }
        connA.onFailure = { _ in failures += 1 }
        connB.onFailure = { _ in failures += 1 }
        try await connA.setReceiveAllowed(true)
        try await connB.setReceiveAllowed(true)

        // Direction 1: Acceptor (server, no explicit interfaceBinding) -> Initiator (client) reverse Bulk dial first!
        let reverseBytes = Data((0..<(1_835_008 + 13)).map { UInt8(($0 + 73) % 251) })
        let reverseSnap = try LocalClipboardSnapshot(source: server.localDeviceID, bytes: ["public.png": reverseBytes])
        let reverseID = try await storeB.store(PreparedClipboard(offer: reverseSnap.offer, downloaded: reverseSnap.bytes))
        try await connB.share(reverseID)
        try await wait { itemsOnA.count == 1 }
        let offerOnA = try #require(itemsOnA.first)
        #expect(offerOnA.requiresBulk && !offerOnA.locallyAvailable)

        try await bulkA.ensureActive()
        try await connA.cancelDownload(excludingOfferID: offerOnA.offerID)
        try await connA.prepare(offerOnA.offerID, usingBulk: true)
        // Duplicate prepare and excludingOfferID cancel while active must coalesce without restarting or failing.
        try await connA.cancelDownload(excludingOfferID: offerOnA.offerID)
        try await connA.prepare(offerOnA.offerID, usingBulk: true)
        try await wait { itemsOnA.first?.locallyAvailable == true }
        #expect(try await storeA.prepare(offerOnA.historyID).cachedBytes["public.png"] == reverseBytes)

        // Simulate Bulk child socket idle close without stopping the ClipboardBulkTransport owners.
        try await server.sendBulk(.confirmed(ticket: UUID()))
        try await wait { !bulkA.isActive && !bulkB.isActive }
        #expect(client.isActive && server.isActive && failures == 0 && !bulkA.isStopped && !bulkB.isStopped)

        // Direction 2: Initiator (client) -> Acceptor (server) reopens Bulk cleanly on the surviving main session.
        let forwardBytes = Data((0..<(1_572_864 + 19)).map { UInt8($0 % 251) })
        let forwardSnap = try LocalClipboardSnapshot(source: client.localDeviceID, bytes: ["public.png": forwardBytes])
        let forwardID = try await storeA.store(PreparedClipboard(offer: forwardSnap.offer, downloaded: forwardSnap.bytes))
        try await connA.share(forwardID)
        try await wait { itemsOnB.count == 1 }
        let offerOnB = try #require(itemsOnB.first)
        #expect(offerOnB.requiresBulk && !offerOnB.locallyAvailable)

        try await bulkB.ensureActive()
        try await connB.prepare(offerOnB.offerID, usingBulk: true)
        try await wait { itemsOnB.first?.locallyAvailable == true }
        #expect(try await storeB.prepare(offerOnB.historyID).cachedBytes["public.png"] == forwardBytes)
        #expect(client.isActive && server.isActive && failures == 0 && !connA.isStopped && !connB.isStopped)

        bulkA.stop(); bulkB.stop()
        await connA.close(); await connB.close()
        try await storeA.close(); try await storeB.close()
    }
}
