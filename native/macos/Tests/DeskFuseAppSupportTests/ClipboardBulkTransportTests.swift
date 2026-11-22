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
    private func pair(_ root: URL) async throws -> (NativeMainNode, NativeMainNode) {
        let a = try NativeIdentity.ephemeral(), b = try NativeIdentity.ephemeral()
        let first = root.appendingPathComponent("first"), second = root.appendingPathComponent("second")
        var sa = try PeerTrustStore(directory: first), sb = try PeerTrustStore(directory: second)
        try sa.trust(.init(deviceID: b.deviceID, pairingContextID: Data(repeating: 3, count: 32), trustedAt: Date()))
        try sb.trust(.init(deviceID: a.deviceID, pairingContextID: Data(repeating: 3, count: 32), trustedAt: Date()))
        let options = ControlSessionOptions(capabilities: [.heartbeat, .clipboard, .bulk])
        let client = try await NativeMainNode.open(identity: a, peer: b.deviceID, directory: first, options: options)
        let server = try await NativeMainNode.open(identity: b, peer: a.deviceID, directory: second, options: options)
        let port = try await server.startAccepting(bindHost: .ipv4(.loopback))
        try client.connect(host: .ipv4(.loopback), port: port)
        try await wait { client.isActive && server.isActive }
        return (client, server)
    }
    @Test func simultaneousOpenConvergesAndMainCloseStopsBothDirections() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("deskfuse-bulk-open-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let (client, server) = try await pair(root); defer { client.close(); server.close() }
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
    @Test func failedChildCanReopenWithoutReplacingMainBinding() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("deskfuse-bulk-retry-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let (client, server) = try await pair(root); defer { client.close(); server.close() }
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
    @Test func multiMiBObjectUsesSeparateSocketAndBulkFailureKeepsMainUsable() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("deskfuse-bulk-business-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let (client, server) = try await pair(root); defer { client.close(); server.close() }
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
}
