import DeskFuseAppSupport
import DeskFuseCore
import Foundation
import Network
import Testing
@testable import DeskFuseApp

@MainActor
struct MouseProfileSharingTests {
    private func wait(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        try #require(condition())
    }

    @Test(arguments: [NativeTransport.quic, .tcp])
    func reconnectSharesOfflineEditsAndReverseEditsSurviveRestart(transport: NativeTransport) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let first = try NativeIdentity.ephemeral(), second = try NativeIdentity.ephemeral()
        let firstDir = directory.appendingPathComponent("first"), secondDir = directory.appendingPathComponent("second")
        for (folder, identity) in [(firstDir, second), (secondDir, first)] {
            var trust = try PeerTrustStore(directory: folder)
            try trust.trust(TrustedPeer(deviceID: identity.deviceID, pairingContextID: Data(repeating: 3, count: 32), trustedAt: Date()))
        }
        let firstProfiles = firstDir.appendingPathComponent("MouseProfiles"), secondProfiles = secondDir.appendingPathComponent("MouseProfiles")
        let sender = MouseProfilesModel(directory: firstProfiles), receiver = MouseProfilesModel(directory: secondProfiles)
        sender.setFeatureAllowsMapping(false); receiver.setFeatureAllowsMapping(false)
        await sender.refresh(); await receiver.refresh()
        await sender.setButton(3, action: .back)
        await sender.setButton(3, action: .copy, bundleID: "com.apple.finder")
        await receiver.setButton(4, action: .forward)
        let offline = try #require(sender.selected)
        let options = ControlSessionOptions(capabilities: [.heartbeat, .input, .mouseProfiles])
        let client = try await NativeMainNode.open(identity: first, peer: second.deviceID, directory: firstDir, options: options, transport: transport)
        let server = try await NativeMainNode.open(identity: second, peer: first.deviceID, directory: secondDir, options: options, transport: transport)
        defer { client.close(); server.close() }
        let port = try await server.startAccepting(bindHost: .ipv4(.loopback))
        try client.connect(host: .ipv4(.loopback), port: port)
        try await wait { client.isActive && server.isActive }
        let outgoing = try MouseProfileConnection(main: client), incoming = try MouseProfileConnection(main: server)
        sender.register(outgoing); sender.attach(outgoing)
        receiver.register(incoming); receiver.attach(incoming)
        try await wait { receiver.selected == offline && sender.selectionAcknowledged && receiver.selectionAcknowledged }
        #expect(StandardMouseMapper.resolvedAction(controlID: 3, in: offline, bundleID: "com.apple.finder") == .copy)

        let findShortcut = MouseActionIntent.keyChord([227, 9]) // Left Command + F
        await sender.setButton(4, action: findShortcut)
        let configured = try #require(sender.selected)
        try await wait { receiver.selected == configured && sender.selectionAcknowledged && receiver.selectionAcknowledged }
        let synced = try #require(receiver.selected)
        #expect(StandardMouseMapper.resolvedAction(controlID: 4, in: synced, bundleID: nil) == findShortcut)

        await sender.setButton(3, action: .switchDesktopLeft)
        await sender.setButton(4, action: .switchDesktopRight)
        let desktops = try #require(sender.selected)
        try await wait { receiver.selected == desktops && sender.selectionAcknowledged && receiver.selectionAcknowledged }
        let received = try #require(receiver.selected)
        #expect(StandardMouseMapper.resolvedAction(controlID: 3, in: received, bundleID: nil) == .switchDesktopLeft)
        #expect(StandardMouseMapper.resolvedAction(controlID: 4, in: received, bundleID: nil) == .switchDesktopRight)

        await receiver.setButton(3, action: .paste, bundleID: "com.apple.finder")
        let edited = try #require(receiver.selected)
        #expect(edited.version > desktops.version)
        try await wait { sender.selected == edited && receiver.selectionAcknowledged }
        await receiver.close(); await sender.close()
        let reopened = MouseProfilesModel(directory: firstProfiles)
        reopened.setFeatureAllowsMapping(false)
        await reopened.refresh()
        #expect(reopened.selected == edited)
        await reopened.close()
    }

    @Test func simultaneousOfflineEditsConvergeWithoutReusingAnImmutableRevision() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let first = MouseProfileStore(directory: directory.appendingPathComponent("first"))
        let second = MouseProfileStore(directory: directory.appendingPathComponent("second"))
        let baseline = try #require(MouseProfileStore.active(in: try await first.edit(previous: nil, name: "Mouse", global: [], applications: [])))
        _ = try await second.accept(baseline)
        let left = try #require(MouseProfileStore.active(in: try await first.edit(previous: baseline, name: "Mouse", global: [.init(controlID: 3, action: .paste)], applications: [])))
        let right = try #require(MouseProfileStore.active(in: try await second.edit(previous: baseline, name: "Mouse", global: [.init(controlID: 3, action: .copy)], applications: [])))
        #expect(left.version == right.version && left.id != right.id)
        let expected = MouseProfileStore.active(in: [left, right])
        #expect(try await MouseProfileStore.active(in: first.accept(right)) == expected)
        #expect(try await MouseProfileStore.active(in: second.accept(left)) == expected)
        #expect(try await MouseProfileStore.active(in: second.accept(baseline)) == expected)
        await first.close(); await second.close()
    }

    @Test func remotePressUsesTargetAppAndReleasesOriginalBindingAfterProfileChange() throws {
        let profile = try MouseProfile(version: 5, name: "Mouse", global: [], applications: [
            .init(bundleID: "com.apple.finder", controls: [.init(controlID: 3, action: .copy)])
        ])
        var captured = MouseIntentState(), resolver = MouseIntentResolver()
        for bundle in ["com.apple.finder", "com.apple.Safari"] {
            guard case let .mouseIntent(down) = try captured.captured(.press(.button(3)), profile: profile) else {
                Issue.record("Expected the mapped physical button to use the target profile"); return
            }
            try captured.apply(down)
            let actual = try resolver.resolve(down, profile: profile, targetBundleID: bundle, inputAllowed: true)
            let controls = try MouseIntentResolver.macControls(bundle == "com.apple.finder" ? .copy : .mouseButton(3))
            #expect(actual == controls.map { .input(.press($0)) })
            guard case let .mouseIntent(up) = try captured.captured(.release(.button(3)), profile: nil) else {
                Issue.record("Lost release of the original profile"); return
            }
            try captured.apply(up)
            #expect(try resolver.resolve(up, profile: nil, targetBundleID: nil, inputAllowed: true) == controls.reversed().map { .input(.release($0)) })
        }
        #expect(try captured.captured(.press(.button(1)), profile: profile) == .press(.button(1)))
        #expect(try captured.captured(.press(.button(3)), profile: nil) == .press(.button(3)))
    }

    @Test func buttonRemappingAutoEnablesWhenMappingsExistAndDisablesWhenCleared() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let model = MouseProfilesModel(directory: directory)
        model.setFeatureAllowsMapping(false)
        await model.refresh()
        #expect(!model.standardEnabled)

        await model.setButton(3, action: .back)
        #expect(model.standardEnabled)

        await model.setButton(3, action: nil)
        #expect(!model.standardEnabled)

        await model.setButton(4, action: .copy, bundleID: "com.apple.Safari")
        #expect(model.standardEnabled)

        await model.resetScope(bundleID: "com.apple.Safari")
        #expect(!model.standardEnabled)

        await model.setButton(4, action: .paste, bundleID: "com.apple.finder")
        #expect(model.standardEnabled)
        await model.close()

        let reopened = MouseProfilesModel(directory: directory)
        reopened.setFeatureAllowsMapping(false)
        await reopened.refresh()
        #expect(reopened.standardEnabled)
        await reopened.close()
    }
}
