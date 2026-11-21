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
        try bridge.receive(.receipt(offerID: UUID(), status: .accepted))
        try await waitUntil { bridge.isStopped }
        #expect(failures == 1)
        await bridge.close(); try await history.close()
    }
}
