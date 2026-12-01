import DeskFuseAppSupport
import DeskFuseCore
import Foundation
import Testing

@Suite("Paired-device clipboard sync policy")
@MainActor
struct ClipboardSyncPolicyTests {
    private let local = try! DeviceID(spkiSHA256: Array(repeating: 83, count: 32))
    private let peer = try! DeviceID(spkiSHA256: Array(repeating: 84, count: 32))
    private let other = try! DeviceID(spkiSHA256: Array(repeating: 85, count: 32))

    @Test func defaultAndExistingPreferencesAllowPairedClipboardSync() throws {
        let defaults = NativePreferences()
        #expect(defaults.allowsClipboardSync(for: peer))
        let encoded = try JSONEncoder().encode(defaults)
        var legacy = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        legacy.removeValue(forKey: "clipboardPausedPeers")
        let decoded = try JSONDecoder().decode(NativePreferences.self, from: JSONSerialization.data(withJSONObject: legacy))
        #expect(decoded.allowsClipboardSync(for: peer))
    }

    @Test func pausePersistsForOnlyThatDeviceAndNewConnectionsRestoreTheChoice() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("deskfuse-clipboard-policy-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let settings = root.appendingPathComponent("Settings")
        let history = try ClipboardHistoryStore(directory: root.appendingPathComponent("History"))
        let store = NativePreferencesStore(directory: settings)
        var preferences = try await store.load()

        func expectConnection(to remote: DeviceID, allows: Bool) async throws {
            let exchange = ClipboardExchange(local: local, peer: remote, history: history)
            var receipt: ClipboardWireMessage?
            let bridge = ClipboardConnection(exchange: exchange) { receipt = $0 }
            try await bridge.setReceiveAllowed(preferences.allowsClipboardSync(for: remote))
            #expect(bridge.receiveAllowed == allows)
            let snapshot = try LocalClipboardSnapshot(source: remote, bytes: ["public.utf8-plain-text": Data(UUID().uuidString.utf8)])
            try bridge.receive(.offer(snapshot.offer))
            let deadline = ContinuousClock.now + .seconds(3)
            while receipt == nil, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
            #expect(receipt == .receipt(offerID: snapshot.offer.entryID, status: allows ? .accepted : .permissionDenied))
            #expect(!bridge.isStopped)
            await bridge.close()
        }

        try await expectConnection(to: peer, allows: true)
        preferences.setClipboardSyncPaused(true, for: peer)
        try await store.save(preferences)
        await store.close()

        let reopened = NativePreferencesStore(directory: settings)
        preferences = try await reopened.load(requiringPersisted: true)
        #expect(preferences.isClipboardSyncPaused(for: peer))
        #expect(!preferences.isClipboardSyncPaused(for: other))
        try await expectConnection(to: peer, allows: false)
        try await expectConnection(to: other, allows: true)
        #expect(try await history.statistics().entries == 2)

        preferences.setClipboardSyncPaused(false, for: peer)
        try await reopened.save(preferences)
        preferences = try await reopened.load(requiringPersisted: true)
        try await expectConnection(to: peer, allows: true)
        await reopened.close(); try await history.close()
    }

    @Test func disablingTheFeatureDoesNotEraseSavedPeerChoices() {
        var preferences = NativePreferences()
        preferences.setClipboardSyncPaused(true, for: peer)
        preferences.setFeature(.clipboard, enabled: false)
        #expect(!preferences.allowsClipboardSync(for: other))
        preferences.setFeature(.clipboard, enabled: true)
        #expect(!preferences.allowsClipboardSync(for: peer))
        #expect(preferences.allowsClipboardSync(for: other))
    }

    @Test func aSupersededCopyIsNotAnnouncedAfterTheSendWait() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("deskfuse-clipboard-latest-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let history = try ClipboardHistoryStore(directory: root)
        let snapshot = try LocalClipboardSnapshot(source: local, bytes: ["public.utf8-plain-text": Data("latest".utf8)])
        let id = try await history.store(PreparedClipboard(offer: snapshot.offer))
        let exchange = ClipboardExchange(local: local, peer: peer, history: history)
        var enteredSend = false
        var currentGeneration = 1
        var announced: [ClipboardWireMessage] = []
        let bridge = ClipboardConnection(exchange: exchange, sendCheckingAdmission: { message, admitted in
            enteredSend = true
            let deadline = ContinuousClock.now + .seconds(3)
            while currentGeneration == 1, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
            if admitted() { announced.append(message) }
        })
        let previous = Task { try await bridge.share(id, admitted: { currentGeneration == 1 }) }
        let deadline = ContinuousClock.now + .seconds(3)
        while !enteredSend, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        #expect(enteredSend)
        currentGeneration = 2
        try await previous.value
        #expect(announced.isEmpty)
        try await bridge.share(id, admitted: { currentGeneration == 2 })
        #expect(announced.count == 1)
        await bridge.close(); try await history.close()
    }
}
