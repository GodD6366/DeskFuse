import DeskFuseCore
import Foundation
import Network
import Testing
@testable import DeskFuseAppSupport

@Suite("End-to-end clipboard collection sync connection (QUIC & TCP)")
@MainActor
struct ClipboardCollectionSyncConnectionTests {
    private func wait(_ condition: () -> Bool, timeout: Duration = .seconds(10)) async throws {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while !condition(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(condition())
    }

    private func waitAsync(_ condition: () async throws -> Bool, timeout: Duration = .seconds(10)) async throws {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while ContinuousClock.now < deadline {
            if try await condition() { return }
            try await Task.sleep(for: .milliseconds(15))
        }
        try #require(try await condition())
    }

    private func pair(
        _ root: URL,
        transport: NativeTransport
    ) async throws -> (
        client: NativeMainNode,
        server: NativeMainNode,
        identityA: NativeIdentity,
        identityB: NativeIdentity
    ) {
        let a = try NativeIdentity.ephemeral()
        let b = try NativeIdentity.ephemeral()
        let first = root.appendingPathComponent("node-a", isDirectory: true)
        let second = root.appendingPathComponent("node-b", isDirectory: true)
        var sa = try PeerTrustStore(directory: first)
        var sb = try PeerTrustStore(directory: second)
        try sa.trust(.init(deviceID: b.deviceID, pairingContextID: Data(repeating: 9, count: 32), trustedAt: Date()))
        try sb.trust(.init(deviceID: a.deviceID, pairingContextID: Data(repeating: 9, count: 32), trustedAt: Date()))
        let options = ControlSessionOptions(capabilities: [.heartbeat, .clipboard, .clipboardCollections])
        let client = try await NativeMainNode.open(
            identity: a, peer: b.deviceID, directory: first, options: options, transport: transport
        )
        let server = try await NativeMainNode.open(
            identity: b, peer: a.deviceID, directory: second, options: options, transport: transport
        )
        let port = try await server.startAccepting(bindHost: .ipv4(.loopback))
        try client.connect(host: .ipv4(.loopback), port: port)
        try await wait { client.isActive && server.isActive }
        #expect(client.clipboardCollectionsAvailable && server.clipboardCollectionsAvailable)
        return (client, server, a, b)
    }

    @Test(arguments: [NativeTransport.tcp, .quic])
    func offlineReconnectSyncsFavoritesListsLargeBlobsAndDeletionsOverTransport(transport: NativeTransport) async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("deskfuse-col-e2e-\(transport.rawValue)-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let (client, server, identityA, identityB) = try await pair(root, transport: transport)
        defer { client.close(); server.close() }

        let worker = OCRWorkerClient.resolveExecutable()
        let clipWorker = ClipboardCaptureWorkerClient.resolveExecutable(near: worker)

        let storeA = try ClipboardHistoryStore(directory: root.appendingPathComponent("hist-a", isDirectory: true))
        await storeA.setSyncDeviceID(identityA.deviceID)
        let sessionA = HistorySession(store: storeA, source: identityA.deviceID, workerExecutable: worker, clipboardWorkerExecutable: clipWorker)

        let storeB = try ClipboardHistoryStore(directory: root.appendingPathComponent("hist-b", isDirectory: true))
        await storeB.setSyncDeviceID(identityB.deviceID)
        let sessionB = HistorySession(store: storeB, source: identityB.deviceID, workerExecutable: worker, clipboardWorkerExecutable: clipWorker)

        defer {
            Task {
                try? await sessionA.close()
                try? await sessionB.close()
            }
        }

        // Seed offline data on A: 1 regular item (must NOT sync), 1 favorited text, 1 list with 140 KiB image.
        let regularA = try LocalClipboardSnapshot(source: identityA.deviceID, bytes: ["public.utf8-plain-text": Data("local-only-draft".utf8)])
        _ = try await storeA.store(try PreparedClipboard(offer: regularA.offer, downloaded: regularA.bytes))

        let favTextA = try LocalClipboardSnapshot(source: identityA.deviceID, bytes: ["public.utf8-plain-text": Data("sync-favorite-note".utf8)])
        let favIDA = try await storeA.store(try PreparedClipboard(offer: favTextA.offer, downloaded: favTextA.bytes))
        try await sessionA.favorite(favIDA, mode: .offline)
        try await sessionA.setTitle(favIDA, title: "置顶备忘")

        var largeImage = Data(count: 140 * 1024)
        for i in 0..<largeImage.count { largeImage[i] = UInt8((i * 17 + 3) & 0xFF) }
        let imgSnapA = try LocalClipboardSnapshot(source: identityA.deviceID, bytes: ["public.png": largeImage])
        let imgIDA = try await storeA.store(try PreparedClipboard(offer: imgSnapA.offer, downloaded: imgSnapA.bytes))
        let listA = try await sessionA.createList(name: "设计素材")
        try await sessionA.addListMember(imgIDA, to: listA.id)

        // Seed offline data on B: its own list and favorite link.
        let linkSnapB = try LocalClipboardSnapshot(source: identityB.deviceID, bytes: ["public.utf8-plain-text": Data("https://deskfuse.example/docs".utf8)])
        let linkIDB = try await storeB.store(try PreparedClipboard(offer: linkSnapB.offer, downloaded: linkSnapB.bytes))
        try await sessionB.favorite(linkIDB, mode: .offline)
        let listB = try await sessionB.createList(name: "文档链接")
        try await sessionB.addListMember(linkIDB, to: listB.id)

        // Bring collection sync connections online.
        var updatesA = 0
        var updatesB = 0
        let connA = try ClipboardCollectionSyncConnection(main: client, peerDeviceID: identityB.deviceID, session: sessionA)
        let connB = try ClipboardCollectionSyncConnection(main: server, peerDeviceID: identityA.deviceID, session: sessionB)
        defer { connA.close(); connB.close() }
        connA.onLibraryUpdated = { updatesA += 1 }
        connB.onLibraryUpdated = { updatesB += 1 }

        // Wait for convergence + large blob pull completion.
        try await waitAsync {
            guard case let .synchronized(dA) = connA.state,
                  case let .synchronized(dB) = connB.state,
                  dA == dB else { return false }
            let missingA = try await sessionA.missingCollectionBlobs()
            let missingB = try await sessionB.missingCollectionBlobs()
            return missingA.isEmpty && missingB.isEmpty
        }

        #expect(updatesA >= 1 && updatesB >= 1)

        // Verify B has A's favorite, custom title, list, and exact 140 KiB image, without A's plain history.
        let rowsB = try await sessionB.rows(query: "", favorites: false, limit: 50)
        #expect(rowsB.count == 3)
        #expect(!rowsB.contains { $0.preview.contains("local-only-draft") })
        let syncedFavB = try #require(rowsB.first { $0.title == "置顶备忘" })
        #expect(syncedFavB.favorite)

        let listsB = try await sessionB.lists()
        #expect(Set(listsB.map(\.name)) == ["设计素材", "文档链接"])
        let designListB = try #require(listsB.first { $0.name == "设计素材" })
        let designMembersB = try await sessionB.list(designListB.id).members
        #expect(designMembersB.count == 1)
        let fetchedImageB = try await storeB.prepare(designMembersB[0].historyID).cachedBytes["public.png"]
        #expect(fetchedImageB == largeImage)

        // Verify live deletion sync: B deletes "设计素材" and deletes syncedFavB, then triggers sync.
        try await sessionB.deleteList(designListB.id)
        _ = try await sessionB.remove([syncedFavB.id], options: .explicitForce)
        let expectedDigestAfterDelete = try await sessionB.collectionSyncDigest()
        connB.triggerSync()

        try await waitAsync {
            guard case let .synchronized(dA) = connA.state,
                  case let .synchronized(dB) = connB.state,
                  dA == expectedDigestAfterDelete,
                  dB == expectedDigestAfterDelete else { return false }
            let listsA = try await sessionA.lists()
            return listsA.map(\.name) == ["文档链接"]
        }

        // Main connection remained healthy throughout.
        #expect(client.isActive && server.isActive)
    }

    @Test(arguments: [NativeTransport.tcp, .quic])
    func malformedCollectionPayloadIsIsolatedWithoutTearingDownMainConnection(transport: NativeTransport) async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("deskfuse-col-isolate-\(transport.rawValue)-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let (client, server, identityA, identityB) = try await pair(root, transport: transport)
        defer { client.close(); server.close() }

        let worker = OCRWorkerClient.resolveExecutable()
        let clipWorker = ClipboardCaptureWorkerClient.resolveExecutable(near: worker)
        let storeA = try ClipboardHistoryStore(directory: root.appendingPathComponent("hist-a", isDirectory: true))
        await storeA.setSyncDeviceID(identityA.deviceID)
        let sessionA = HistorySession(store: storeA, source: identityA.deviceID, workerExecutable: worker, clipboardWorkerExecutable: clipWorker)
        let storeB = try ClipboardHistoryStore(directory: root.appendingPathComponent("hist-b", isDirectory: true))
        await storeB.setSyncDeviceID(identityB.deviceID)
        let sessionB = HistorySession(store: storeB, source: identityB.deviceID, workerExecutable: worker, clipboardWorkerExecutable: clipWorker)
        defer {
            Task {
                try? await sessionA.close()
                try? await sessionB.close()
            }
        }

        let connA = try ClipboardCollectionSyncConnection(main: client, peerDeviceID: identityB.deviceID, session: sessionA)
        let connB = try ClipboardCollectionSyncConnection(main: server, peerDeviceID: identityA.deviceID, session: sessionB)
        defer { connA.close(); connB.close() }

        try await wait {
            if case let .synchronized(a) = connA.state, case let .synchronized(b) = connB.state { return a == b }
            return false
        }

        // Send unexpected/unmatched collection messages (stale page & blobUnavailable) — must not tear down main!
        try await client.sendClipboardCollections(.unavailable(round: "unknown-round"))
        try await client.sendClipboardCollections(.blobUnavailable(
            contentHash: String(repeating: "aa", count: 32),
            type: "public.png"
        ))
        try await Task.sleep(for: .milliseconds(100))

        #expect(client.isActive && server.isActive)
        // Normal sync still works immediately afterwards.
        let list = try await sessionA.createList(name: "恢复验证")
        connA.triggerSync()
        try await waitAsync {
            let listsB = try await sessionB.lists()
            return listsB.contains { $0.id == list.id && $0.name == "恢复验证" }
        }
        #expect(client.isActive && server.isActive)
    }
}
