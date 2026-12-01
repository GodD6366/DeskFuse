import DeskFuseCore
import Foundation
import Testing
@testable import DeskFuseAppSupport

@MainActor
private final class ClipboardSendGate {
    var waiter: CheckedContinuation<Void, Never>?
    func wait() async { await withCheckedContinuation { waiter = $0 } }
    func release() { let held = waiter; waiter = nil; held?.resume() }
}

@Suite("Clipboard FIFO and stop boundaries")
@MainActor
struct ClipboardConnectionTests {
    private let local = try! DeviceID(spkiSHA256: Array(repeating: 81, count: 32))
    private let peer = try! DeviceID(spkiSHA256: Array(repeating: 82, count: 32))
    private func offer(_ index: Int) throws -> ClipboardOffer {
        try LocalClipboardSnapshot(source: peer, bytes: ["public.utf8-plain-text": Data("FIFO item \(index)".utf8)]).offer
    }
    private func waitUntil(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        #expect(condition())
        guard condition() else { throw ClipboardWireError.invalidRequest }
    }

    @Test func unsupportedFormatAndFullHistoryRejectOnlyThoseOffers() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("deskfuse-clipboard-reject-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let history = try ClipboardHistoryStore(directory: directory, limits: HistoryLimits(entries: 1))
        let exchange = ClipboardExchange(local: local, peer: peer, history: history, receiveAllowed: true)
        var sent: [ClipboardWireMessage] = [], failures = 0, rejections: [UUID] = []
        let bridge = ClipboardConnection(exchange: exchange) { sent.append($0) }
        bridge.onFailure = { _ in failures += 1 }
        bridge.onUpdate = { _, effects in
            for effect in effects {
                if case let .rejected(offerID, _) = effect { rejections.append(offerID) }
            }
        }
        let valid = try offer(1), overflow = try offer(2)
        let unsupported = try LocalClipboardSnapshot(source: peer, bytes: ["public.unsupported": Data([1])]).offer
        for offer in [valid, unsupported, overflow, valid] { try bridge.receive(.offer(offer)) }
        try await waitUntil { sent.count == 4 }
        #expect(sent == [.receipt(offerID: valid.entryID, status: .accepted),
                         .receipt(offerID: unsupported.entryID, status: .unavailable),
                         .receipt(offerID: overflow.entryID, status: .failed),
                         .receipt(offerID: valid.entryID, status: .accepted)])
        #expect(rejections == [unsupported.entryID, overflow.entryID])
        #expect(!bridge.isStopped && failures == 0)
        #expect(try await history.statistics().entries == 1)
        await bridge.close(); try await history.close()
    }

    @Test(arguments: [false, true]) func failedDownloadDoesNotStopTheClipboardConnection(usingBulk: Bool) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("deskfuse-clipboard-download-full-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let history = try ClipboardHistoryStore(directory: directory, limits: HistoryLimits(entries: 8, bytes: 16))
        let exchange = ClipboardExchange(local: local, peer: peer, history: history, receiveAllowed: true)
        let existing = try LocalClipboardSnapshot(source: peer, bytes: ["public.utf8-plain-text": Data("existing".utf8)]).offer
        _ = try await exchange.receive(.offer(existing))
        var pull: UUID?, rejection: UUID?, receipts: [ClipboardWireMessage] = [], failures = 0
        let bridge = ClipboardConnection(exchange: exchange, sendBulk: { message in
            if case let .pull(_, _, requestID, _) = message { pull = requestID }
        }, send: { message in
            if case let .pull(_, _, requestID, _) = message { pull = requestID }
            if case .receipt = message { receipts.append(message) }
        })
        bridge.onUpdate = { _, effects in
            for effect in effects {
                if case let .rejected(offerID, .storage) = effect { rejection = offerID }
            }
        }
        bridge.onFailure = { _ in failures += 1 }
        let bytes = Data(repeating: 3, count: 12)
        let incoming = try LocalClipboardSnapshot(source: peer, bytes: ["public.png": bytes]).offer
        try bridge.receive(.offer(incoming))
        try await bridge.prepare(incoming.entryID, usingBulk: usingBulk)
        let requestID = try #require(pull)
        if usingBulk { try bridge.receiveBulk(.chunk(requestID: requestID, offset: 0, bytes: bytes, final: true)) }
        else { try bridge.receive(.chunk(requestID: requestID, offset: 0, bytes: bytes, final: true)) }
        try await waitUntil { rejection == incoming.entryID }
        let supported = try LocalClipboardSnapshot(source: peer, bytes: ["public.utf8-plain-text": Data("next".utf8)]).offer
        try bridge.receive(.offer(supported))
        try await waitUntil { receipts.contains(.receipt(offerID: supported.entryID, status: .accepted)) }
        #expect(!bridge.isStopped && failures == 0)
        #expect(await exchange.items().first(where: { $0.offerID == supported.entryID })?.locallyAvailable == true)
        #expect(try await history.statistics().stagingBytes == 0)
        await bridge.close(); try await history.close()
    }
    @Test func FIFOAcrossDiskAndNetworkSuspensionsAndPermissionWithdrawal() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("deskfuse-clipboard-fifo-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let history = try ClipboardHistoryStore(directory: directory)
        let exchange = ClipboardExchange(local: local, peer: peer, history: history)
        let gate = ClipboardSendGate()
        var receipts: [ClipboardWireMessage] = [], updates = 0
        let bridge = ClipboardConnection(exchange: exchange) { message in
            receipts.append(message)
            if receipts.count == 1 { await gate.wait() }
        }
        bridge.onUpdate = { _, _ in updates += 1 }
        try await bridge.setReceiveAllowed(true)
        let first = try offer(1), second = try offer(2), third = try offer(3)
        try bridge.receive(.offer(first))
        try await waitUntil { gate.waiter != nil }
        try bridge.receive(.offer(second)); try bridge.receive(.offer(third))
        try await bridge.setReceiveAllowed(false)
        gate.release()
        try await waitUntil { receipts.count == 3 && updates == 3 }
        #expect(receipts == [.receipt(offerID: first.entryID, status: .accepted), .receipt(offerID: second.entryID, status: .permissionDenied), .receipt(offerID: third.entryID, status: .permissionDenied)])
        #expect(try await history.statistics().entries == 1)
        await bridge.close(); try await history.close()
    }
    @Test func overflowStopsOnceAndCloseDrainsWithoutLatePublication() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("deskfuse-clipboard-overflow-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let history = try ClipboardHistoryStore(directory: directory)
        let exchange = ClipboardExchange(local: local, peer: peer, history: history)
        let gate = ClipboardSendGate()
        var failures = 0, updates = 0
        let bridge = ClipboardConnection(exchange: exchange) { _ in await gate.wait() }
        bridge.onFailure = { _ in failures += 1 }
        bridge.onUpdate = { _, _ in updates += 1 }
        try bridge.receive(.offer(offer(0)))
        try await waitUntil { gate.waiter != nil }
        for index in 1...ClipboardConnection.maximumPending { try bridge.receive(.offer(offer(index))) }
        #expect(throws: ClipboardWireError.tooLarge) { try bridge.receive(.offer(offer(99))) }
        #expect(bridge.isStopped && failures == 1)
        #expect(throws: ClipboardWireError.notAllowed) { try bridge.receive(.offer(offer(100))) }
        gate.release(); await bridge.close()
        #expect(updates == 0 && failures == 1)
        #expect(try await history.statistics().entries == 0)
        try await history.close()
        let reopened = try ClipboardHistoryStore(directory: directory); try await reopened.close()
    }
    @Test func lostDurableAcknowledgementPreservesLocalPublicationAndMainBridge() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("deskfuse-clipboard-bulk-ack-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let history = try ClipboardHistoryStore(directory: directory)
        let exchange = ClipboardExchange(local: local, peer: peer, history: history)
        var request: UUID?, committed = 0, failures = 0, localPublications = 0
        let bridge = ClipboardConnection(exchange: exchange, sendBulk: { message in
            switch message {
            case let .pull(_, _, id, _): request = id
            case .committed: throw BulkProtocolError.closed
            default: break
            }
        }, send: { _ in })
        bridge.onBulkFailure = { _ in committed += 1 }
        bridge.onFailure = { _ in failures += 1 }
        bridge.onUpdate = { _, effects in
            for effect in effects {
                if case .received(_, _, true) = effect { localPublications += 1 }
            }
        }
        try await bridge.setReceiveAllowed(true)
        let snapshot = try LocalClipboardSnapshot(source: peer, bytes: ["public.png": Data([3,4,5])])
        try bridge.receive(.offer(snapshot.offer))
        // prepare is in the same FIFO and therefore follows Offer persistence.
        try await bridge.prepare(snapshot.offer.entryID, usingBulk: true)
        try bridge.receiveBulk(.chunk(requestID: try #require(request), offset: 0, bytes: Data([3,4,5]), final: true))
        try await waitUntil { committed == 1 }
        #expect(!bridge.isStopped && failures == 0 && localPublications == 1)
        #expect(try await history.statistics().protectedReferences == 0)
        #expect(await exchange.items().first?.locallyAvailable == true)
        await bridge.close(); try await history.close()
    }
    @Test func protocolFaultClosesBridgeButUnavailableLocalActionCanRecover() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("deskfuse-clipboard-fault-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let history = try ClipboardHistoryStore(directory: directory)
        let exchange = ClipboardExchange(local: local, peer: peer, history: history)
        var failures = 0
        let bridge = ClipboardConnection(exchange: exchange) { _ in }
        bridge.onFailure = { _ in failures += 1 }
        await #expect(throws: ClipboardWireError.notAllowed) { try await bridge.prepare(UUID()) }
        #expect(!bridge.isStopped)
        try bridge.receive(.chunk(requestID: UUID(), offset: 0, bytes: Data([1]), final: true))
        try await waitUntil { bridge.isStopped }
        #expect(failures == 1)
        await bridge.close(); try await history.close()
    }
}
