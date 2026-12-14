import AppKit
import CryptoKit
import DeskFuseCore
import Foundation
import Testing
@testable import DeskFuseAppSupport

@Suite(.serialized)
@MainActor
struct TransferConnectionTests {
    private final class Clock {
        var time: UInt64 = 0
    }

    private func wait(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(8))
        while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        try #require(condition())
    }

    private func manifest(_ name: String = "document.txt", bytes: Data) throws -> TransferManifest {
        try TransferManifest(entries: [TransferEntry(path: name, kind: .file, byteCount: UInt64(bytes.count), sha256: Data(SHA256.hash(data: bytes)))])
    }

    @Test func subchannelInterruptionsAreResumableButOtherFailuresAreNot() {
        // 跨设备粘贴文件按这些原因原地续传；改动文案须同步，否则会退回直接失败。
        #expect(TransferConnection.isResumableInterruption("文件流中断，已保存进度，可继续"))
        #expect(TransferConnection.isResumableInterruption("传输中断，已保存进度，可继续下载"))
        #expect(!TransferConnection.isResumableInterruption(TransferConnection.recovery(TransferError.integrityFailure)))
        #expect(!TransferConnection.isResumableInterruption("已暂停，可继续下载"))
    }

    @Test func clipboardFileOffersRequireSyncAndOnlySendBytesAfterDownload() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("deskfuse-clipboard-file-link-\(UUID())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let (sender, receiver) = try TestMainLink.pair()
        let (remoteBulk, localBulk) = TestBulkLink.pair()
        let senderLibrary = try await TransferLibrary.open(directory: root.appendingPathComponent("outgoing"))
        let receiverLibrary = try await TransferLibrary.open(directory: root.appendingPathComponent("incoming"))
        let outgoing = TransferConnection(main: sender, bulk: remoteBulk, library: senderLibrary)
        let incoming = TransferConnection(main: receiver, bulk: localBulk, library: receiverLibrary)
        defer { outgoing.stop(); incoming.stop() }
        let bytes = Data([0, 0xFF, 0xFD, 42])
        let source = root.appendingPathComponent("installer.dmg")
        try bytes.write(to: source)
        let manifest = try await senderLibrary.clipboardSource.prepareClipboard([source])
        try Data("updated".utf8).write(to: source)
        let board = NSPasteboard(name: .init("cc.godd.deskfuse.test.clipboard-file-link.\(UUID())"))
        defer { board.releaseGlobally() }
        var published: UUID?
        let history = try await HistorySession.open(directory: root.appendingPathComponent("history"), ephemeralIdentity: true)
        var historyID: UUID?
        incoming.onVerifiedClipboardFiles = { manifest in
            historyID = try? await history.recordRemoteFiles(manifest, source: receiver.peer)
        }
        var download: Task<Void, Error>?
        outgoing.clipboardGeneration = { 100 }
        incoming.onClipboardOffer = { item, generation in
            guard generation == board.changeCount else { return }
            board.clearContents()
            board.setString("new local copy", forType: .string)
            download = Task { try await incoming.download(item.id) }
            published = item.id
        }
        try incoming.setReceiveAllowed(true)

        try await outgoing.setClipboardAvailability(true)
        try await outgoing.announceClipboard(manifest, admitted: { true })
        #expect(incoming.items.isEmpty)

        incoming.clipboardGeneration = { board.changeCount }
        try await incoming.setClipboardAvailability(true)
        try await outgoing.announceClipboard(manifest, admitted: { true })
        try await wait { published == manifest.transferID }
        try await download?.value
        try await wait { incoming.items.first?.clipboardHistoryProcessed == true }
        let stored = try #require(historyID)
        #expect(try await history.fileReference(stored) == .remote(transferID: manifest.transferID, source: Data(receiver.peer.spkiSHA256), manifestHash: manifest.sha256))
        #expect(try await history.rows(query: "installer", favorites: false, kind: .file).map(\.id) == [stored])
        #expect(board.string(forType: .string) == "new local copy")
        try await history.close()
        let destination = root.appendingPathComponent("finder", isDirectory: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
        let delivery = try TransferDeliveryTarget(destination, for: manifest)
        try await receiverLibrary.receiver.deliver(transferID: manifest.transferID, source: receiver.peer,
            manifestHash: manifest.sha256, to: delivery)
        #expect(try FileManager.default.contentsOfDirectory(atPath: destination.path) == ["installer.dmg"])
        #expect(try Data(contentsOf: destination.appendingPathComponent("installer.dmg")) == bytes)
        await outgoing.close(); await incoming.close()
        await senderLibrary.close(); await receiverLibrary.close()
    }

    @Test func cacheRecoveryPreservesTheOldDirectoryAndCannotMoveAnOpenLibrary() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("deskfuse-transfer-library-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appendingPathComponent("Transfers", isDirectory: true)
        let library = try await TransferLibrary.open(directory: directory)
        #expect(throws: TransferError.alreadyOpen) { try TransferLibrary.setAsideUnavailableCache(directory: directory) }
        await library.close()
        let marker = directory.appendingPathComponent("Received").appendingPathComponent("invalid-entry")
        let old = Data([1, 2, 3])
        try old.write(to: marker)
        await #expect(throws: TransferError.unsafeFile) { try await TransferLibrary.open(directory: directory) }
        try TransferLibrary.setAsideUnavailableCache(directory: directory)
        let rebuilt = try await TransferLibrary.open(directory: directory)
        let contents = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
        let backup = try #require(contents.first(where: { $0.lastPathComponent.hasPrefix("Transfers-Recovery-") }))
        #expect(try Data(contentsOf: backup.appendingPathComponent("Received/invalid-entry")) == old)
        #expect(try await rebuilt.receiver.list().isEmpty)
        await rebuilt.close()
    }

    @Test(arguments: [false, true])
    func durableProgressRefreshesJobClockButDoesNotHideAStalledLane(stalledLane: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("deskfuse-transfer-clock-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let (sender, receiver) = try TestMainLink.pair()
        let (remoteBulk, localBulk) = TestBulkLink.pair()
        let library = try await TransferLibrary.open(directory: root.appendingPathComponent("cache"))
        let clock = Clock()
        let localFiles = TransferConnection(main: receiver, bulk: localBulk, library: library, now: { clock.time })
        defer { localFiles.stop() }
        let chunk = Data(repeating: 7, count: TransferManifest.chunkBytes)
        let bytes = Data(repeating: 7, count: chunk.count * 5)
        let activeFile = try #require(try manifest("active.txt", bytes: bytes).entries.first)
        let stalledFile = try #require(try manifest("stalled.txt", bytes: bytes).entries.first)
        let offer = try TransferManifest(entries: stalledLane ? [activeFile, stalledFile] : [activeFile])
        var requests: [UInt64: UUID] = [:]
        sender.onTransfer = { _ in }
        remoteBulk.onTransfer = { message in
            if case let .pull(_, _, request, file, chunk) = message, file == 0 { requests[chunk] = request }
        }
        try localFiles.setReceiveAllowed(true)
        try await sender.sendTransfer(.offer(offer))
        try await wait { localFiles.items.first?.id == offer.transferID }

        for index in 0..<2 {
            try await wait { requests[UInt64(index)] != nil }
            let request = try #require(requests[UInt64(index)])
            clock.time = UInt64(index + 1) * 6_000
            try await remoteBulk.sendTransfer(.chunk(requestID: request, chunkIndex: UInt64(index), bytes: chunk))
            try await wait { localFiles.items.first?.progress?.receivedChunks == index + 1 }
            if index == 0 { try await localFiles.checkTimeouts() }
        }
        try await localFiles.checkTimeouts()
        #expect(localFiles.items.first?.active == !stalledLane)
        if !stalledLane {
            clock.time = 22_000
            try await localFiles.checkTimeouts()
        }
        #expect(localFiles.items.first?.active == false)
        #expect(localFiles.items.first?.progress?.receivedChunks == 2)
        #expect(localFiles.items.first?.failure?.contains("超时") == true)
        #expect(sender.isActive && receiver.isActive)
        await localFiles.close(); await library.close()
    }

    @Test func cleaningVerifiedDownloadAndRepeatedLateWithdrawKeepMainAlive() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("deskfuse-transfer-withdraw-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let (sender, receiver) = try TestMainLink.pair()
        let (remoteBulk, localBulk) = TestBulkLink.pair()
        let senderLibrary = try await TransferLibrary.open(directory: root.appendingPathComponent("outgoing"))
        let receiverLibrary = try await TransferLibrary.open(directory: root.appendingPathComponent("incoming"))
        let outgoing = TransferConnection(main: sender, bulk: remoteBulk, library: senderLibrary)
        let downloads = root.appendingPathComponent("Downloads")
        let incoming = TransferConnection(main: receiver, bulk: localBulk, library: receiverLibrary, downloadsDirectory: downloads)
        defer { outgoing.stop(); incoming.stop() }
        var statuses: [UUID: OutgoingTransferState] = [:]
        outgoing.onOutgoingStatus = { statuses = $0 }
        try incoming.setReceiveAllowed(true)
        let document = root.appendingPathComponent("document.txt")
        try Data("hello".utf8).write(to: document)
        try await outgoing.share([document])
        try await wait { statuses.values.contains(.receipt(.failed)) }
        let offer = try #require(incoming.items.first?.manifest)
        #expect(incoming.items.first?.progress?.phase == .verified)
        #expect(incoming.items.first?.progress?.savedToDownloads == false)
        try FileManager.default.createDirectory(at: downloads, withIntermediateDirectories: false)
        try await incoming.download(offer.transferID)
        #expect(offer.entries.map(\.path) == ["document.txt"])
        #expect(incoming.items.first?.progress?.savedToDownloads == true)
        try await wait { statuses[offer.transferID] == .receipt(.complete) && incoming.items.first?.progress?.phase == .verified }
        #expect(localBulk.pullCount == 1)
        try await incoming.removeReceived(offer.transferID)
        #expect(try Data(contentsOf: downloads.appendingPathComponent("document.txt")) == Data("hello".utf8))
        try await outgoing.removeSource(offer.transferID)
        try await sender.sendTransfer(.withdraw(transferID: offer.transferID, manifestHash: offer.sha256))
        try await outgoing.share([document])
        try await wait { incoming.items.count == 1 && incoming.items.first?.id != offer.transferID }
        #expect(sender.isActive && receiver.isActive)

        let second = try #require(incoming.items.first)
        try await wait { statuses[second.id] == .receipt(.complete) }
        try await incoming.removeReceived(second.id)
        #expect(incoming.items.isEmpty)
        #expect(sender.isActive && receiver.isActive)
        await incoming.close(); await outgoing.close(); await receiverLibrary.close(); await senderLibrary.close()
    }

    @Test(arguments: [MainTransportMode.automatic, .tcp])
    func explicitSendAutomaticallySavesWithoutReplacingOrUsingClipboard(mode: MainTransportMode) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let local = try NativeIdentity.ephemeral(), remote = try NativeIdentity.ephemeral()
        let first = root.appendingPathComponent("first"), second = root.appendingPathComponent("second")
        var firstTrust = try PeerTrustStore(directory: first), secondTrust = try PeerTrustStore(directory: second)
        let context = Data(repeating: 7, count: 32)
        try firstTrust.trust(.init(deviceID: remote.deviceID, pairingContextID: context, trustedAt: Date()))
        try secondTrust.trust(.init(deviceID: local.deviceID, pairingContextID: context, trustedAt: Date()))
        let common: ControlCapabilities = [.heartbeat, .clipboard, .bulk, .transfer, .clipboardFiles, .input, .transferLink]
        let options = ControlSessionOptions(capabilities: common.union(.sharedShelf), receiveMaximum: 2 * 1024 * 1024)
        let legacy = ControlSessionOptions(capabilities: common.union(.init(rawValue: 1 << 28)), receiveMaximum: 2 * 1024 * 1024)
        let transport: NativeTransport = mode == .automatic ? .quic : .tcp
        let client = try await NativeMainNode.open(identity: local, peer: remote.deviceID, directory: first, options: options, transport: transport, tcpFallback: mode == .automatic)
        let server = try await NativeMainNode.open(identity: remote, peer: local.deviceID, directory: second, options: legacy, transport: transport, tcpFallback: mode == .automatic)
        defer { client.close(); server.close() }
        let port = try await server.startAccepting(bindHost: .ipv4(.loopback))
        try client.connect(host: .ipv4(.loopback), port: port)
        try await wait { client.isActive && server.isActive }
        #expect(!client.sharedShelfAvailable && !server.sharedShelfAvailable)
        #expect(client.snapshot.transport == transport && server.snapshot.transport == transport)
        let sendingBulk = ClipboardBulkTransport(main: client, bindHost: .ipv4(.loopback)), receivingBulk = ClipboardBulkTransport(main: server, bindHost: .ipv4(.loopback))
        defer { sendingBulk.stop(); receivingBulk.stop() }
        let sender = TransferConnection(main: client, bulk: sendingBulk, library: try await .open(directory: first.appendingPathComponent("cache")))
        let downloads = second.appendingPathComponent("Downloads")
        try FileManager.default.createDirectory(at: downloads, withIntermediateDirectories: true)
        let receiver = TransferConnection(main: server, bulk: receivingBulk, library: try await .open(directory: second.appendingPathComponent("cache")), downloadsDirectory: downloads)
        defer { sender.stop(); receiver.stop() }
        receiver.clipboardGeneration = { Issue.record("显式发送不应读取剪贴板"); return nil }
        receiver.onClipboardOffer = { _, _ in Issue.record("显式发送不应发布剪贴板引用") }
        try receiver.setReceiveAllowed(true)
        let stem = "deskfuse-test-\(UUID())"
        let source = root.appendingPathComponent(stem + ".bin")
        let existing = downloads.appendingPathComponent(source.lastPathComponent)
        let copy = downloads.appendingPathComponent(stem + " 副本.bin")
        let original = Data([11]), payload = Data(repeating: 123, count: TransferManifest.chunkBytes * 2 + 1)
        try original.write(to: existing, options: .withoutOverwriting)
        try payload.write(to: source)
        var statuses: [UUID: OutgoingTransferState] = [:]
        sender.onOutgoingStatus = { statuses = $0 }
        try await sender.share([source])
        try await wait { statuses.values.contains(.receipt(.complete)) }
        #expect(try Data(contentsOf: existing) == original)
        #expect(try Data(contentsOf: copy) == payload)
        #expect(receiver.items.first?.progress?.savedToDownloads == true)
    }

    @Test(arguments: [MainTransportMode.automatic, .tcp])
    func shelfRequiresMutualParticipationAndKeepsExplicitSendSeparate(mode: MainTransportMode) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let local = try NativeIdentity.ephemeral(), remote = try NativeIdentity.ephemeral()
        let first = root.appendingPathComponent("first"), second = root.appendingPathComponent("second")
        var firstTrust = try PeerTrustStore(directory: first), secondTrust = try PeerTrustStore(directory: second)
        let context = Data(repeating: 7, count: 32)
        try firstTrust.trust(.init(deviceID: remote.deviceID, pairingContextID: context, trustedAt: Date()))
        try secondTrust.trust(.init(deviceID: local.deviceID, pairingContextID: context, trustedAt: Date()))
        let options = ControlSessionOptions(capabilities: [.heartbeat, .clipboard, .bulk, .transfer, .clipboardFiles, .sharedShelf, .sharedShelfSync], receiveMaximum: 2 * 1024 * 1024)
        let transport: NativeTransport = mode == .automatic ? .quic : .tcp
        let client = try await NativeMainNode.open(identity: local, peer: remote.deviceID, directory: first, options: options, transport: transport, tcpFallback: mode == .automatic)
        let server = try await NativeMainNode.open(identity: remote, peer: local.deviceID, directory: second, options: options, transport: transport, tcpFallback: mode == .automatic)
        defer { client.close(); server.close() }
        let port = try await server.startAccepting(bindHost: .ipv4(.loopback))
        try client.connect(host: .ipv4(.loopback), port: port)
        try await wait { client.isActive && server.isActive }
        #expect(client.snapshot.transport == transport && server.snapshot.transport == transport)
        let sendingBulk = ClipboardBulkTransport(main: client, bindHost: .ipv4(.loopback)), receivingBulk = ClipboardBulkTransport(main: server, bindHost: .ipv4(.loopback))
        defer { sendingBulk.stop(); receivingBulk.stop() }
        let sender = TransferConnection(main: client, bulk: sendingBulk, library: try await .open(directory: first.appendingPathComponent("cache")))
        let downloads = second.appendingPathComponent("Downloads")
        try FileManager.default.createDirectory(at: downloads, withIntermediateDirectories: true)
        let receiver = TransferConnection(main: server, bulk: receivingBulk, library: try await .open(directory: second.appendingPathComponent("cache")), downloadsDirectory: downloads)
        defer { sender.stop(); receiver.stop() }
        receiver.clipboardGeneration = { Issue.record("显式发送不应读取剪贴板"); return nil }
        receiver.onClipboardOffer = { _, _ in Issue.record("显式发送不应发布剪贴板引用") }
        try receiver.setReceiveAllowed(true)
        let source = root.appendingPathComponent("folder", isDirectory: true)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: false)
        let bytes = Data(repeating: 33, count: TransferManifest.largeChunkBytes + 133)
        try bytes.write(to: source.appendingPathComponent("data.bin"))
        let item = UUID()
        var ready: URL?, consumed = false, lostMembership = false, remoteJoined = false, shownAnchor: ShelfAnchor?, shown = false, hidden = false
        sender.shelfAdmitted = { true }
        receiver.shelfAdmitted = { true }
        sender.onShelfEvent = { event in
            if case let .consumed(id) = event { consumed = id == item }
            if case .participation(true) = event { remoteJoined = true }
        }
        receiver.onShelfEvent = { event in
            switch event {
            case let .ready(_, url): ready = url
            case .participation(false): lostMembership = true
            case let .show(anchor): shown = true; shownAnchor = anchor
            case .hide: hidden = true
            default: break
            }
        }
        #expect(client.sharedShelfAvailable && server.sharedShelfAvailable)
        try await sender.sendShelfParticipation(true)
        await #expect(throws: TransferError.paused) { try await sender.offerSharedShelf(itemID: item, url: source) }
        try await receiver.sendShelfParticipation(true)
        try await wait { remoteJoined }
        let expectedAnchor = ShelfAnchor(x: 0.25, y: 0.75)
        try await sender.showSharedShelf(anchor: expectedAnchor)
        try await wait { shown }
        if client.sharedShelfSyncAvailable {
            #expect(shownAnchor == expectedAnchor)
            try await sender.hideSharedShelf()
            try await wait { hidden }
        } else {
            #expect(shownAnchor == nil)
        }
        try await sender.offerSharedShelf(itemID: item, url: source)
        try await wait { ready != nil }
        let cached = try #require(ready)
        #expect(cached.lastPathComponent == "folder")
        #expect(!cached.path.hasPrefix(downloads.path))
        #expect(cached.path.contains("/ShelfSessions/"))
        #expect(try Data(contentsOf: cached.appendingPathComponent("data.bin")) == bytes)
        #expect(try FileManager.default.contentsOfDirectory(atPath: downloads.path).isEmpty)
        #expect(!consumed)
        try await client.sendTransfer(.shelfConsumed(item)) { true }
        try await receiver.consumeSharedShelf(itemID: item)
        try await wait { consumed }
        #expect(!FileManager.default.fileExists(atPath: cached.path))
        ready = nil
        try await sender.offerSharedShelf(itemID: UUID(), url: source)
        try await wait { ready != nil }
        let secondCache = try #require(ready)
        receiver.shelfAdmitted = { false }
        try await sender.sendShelfParticipation(false)
        try await wait { lostMembership }
        #expect(!FileManager.default.fileExists(atPath: secondCache.path))
        await #expect(throws: TransferError.paused) { try await sender.showSharedShelf() }
        #expect(client.isActive && server.isActive)
        var statuses: [UUID: OutgoingTransferState] = [:]
        sender.onOutgoingStatus = { statuses = $0 }
        try await sender.share([source])
        try await wait { statuses.values.contains(.receipt(.complete)) }
        #expect(try Data(contentsOf: downloads.appendingPathComponent("folder/data.bin")) == bytes)
        await receiver.close(); await sender.close()
    }

    @Test(arguments: [MainTransportMode.automatic, .tcp])
    func shelfDegradesCleanlyForBuild613PeerWithoutSharedShelfSync(mode: MainTransportMode) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let local = try NativeIdentity.ephemeral(), remote = try NativeIdentity.ephemeral()
        let first = root.appendingPathComponent("first"), second = root.appendingPathComponent("second")
        var firstTrust = try PeerTrustStore(directory: first), secondTrust = try PeerTrustStore(directory: second)
        let context = Data(repeating: 9, count: 32)
        try firstTrust.trust(.init(deviceID: remote.deviceID, pairingContextID: context, trustedAt: Date()))
        try secondTrust.trust(.init(deviceID: local.deviceID, pairingContextID: context, trustedAt: Date()))
        let base: ControlCapabilities = [.heartbeat, .clipboard, .bulk, .transfer, .sharedShelf]
        let modernOptions = ControlSessionOptions(capabilities: base.union(.sharedShelfSync), receiveMaximum: 2 * 1024 * 1024)
        let build613Options = ControlSessionOptions(capabilities: base, receiveMaximum: 2 * 1024 * 1024)
        let transport: NativeTransport = mode == .automatic ? .quic : .tcp
        let client = try await NativeMainNode.open(identity: local, peer: remote.deviceID, directory: first, options: modernOptions, transport: transport, tcpFallback: mode == .automatic)
        let server = try await NativeMainNode.open(identity: remote, peer: local.deviceID, directory: second, options: build613Options, transport: transport, tcpFallback: mode == .automatic)
        defer { client.close(); server.close() }
        let port = try await server.startAccepting(bindHost: .ipv4(.loopback))
        try client.connect(host: .ipv4(.loopback), port: port)
        try await wait { client.isActive && server.isActive }
        #expect(client.sharedShelfAvailable && server.sharedShelfAvailable)
        #expect(!client.sharedShelfSyncAvailable && !server.sharedShelfSyncAvailable)
        let sendingBulk = ClipboardBulkTransport(main: client, bindHost: .ipv4(.loopback))
        let receivingBulk = ClipboardBulkTransport(main: server, bindHost: .ipv4(.loopback))
        defer { sendingBulk.stop(); receivingBulk.stop() }
        let sender = TransferConnection(main: client, bulk: sendingBulk, library: try await .open(directory: first.appendingPathComponent("cache")))
        let receiver = TransferConnection(main: server, bulk: receivingBulk, library: try await .open(directory: second.appendingPathComponent("cache")))
        defer { sender.stop(); receiver.stop() }
        try receiver.setReceiveAllowed(true)
        var remoteJoined = false, shown = false, shownAnchor: ShelfAnchor? = .center
        sender.shelfAdmitted = { true }
        receiver.shelfAdmitted = { true }
        sender.onShelfEvent = { if case .participation(true) = $0 { remoteJoined = true } }
        receiver.onShelfEvent = {
            if case let .show(anchor) = $0 { shown = true; shownAnchor = anchor }
        }
        try await sender.sendShelfParticipation(true)
        try await receiver.sendShelfParticipation(true)
        try await wait { remoteJoined }
        // Modern side downgrades to 9-byte shelfShow(nil) and skips shelfHide so build 613 never disconnects.
        try await sender.showSharedShelf(anchor: ShelfAnchor(x: 0.2, y: 0.8))
        try await wait { shown }
        #expect(shownAnchor == nil)
        try await sender.hideSharedShelf()
        #expect(client.isActive && server.isActive)
        await receiver.close(); await sender.close()
    }

    @Test func shelfFailureClearsPreparingAndOldConnectionCannotSupplyBytes() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let (remote, local) = try TestMainLink.pair()
        let (remoteBulk, localBulk) = TestBulkLink.pair()
        let library = try await TransferLibrary.open(directory: root)
        let files = TransferConnection(main: local, bulk: localBulk, library: library)
        defer { files.stop() }
        files.shelfAdmitted = { true }
        var pending: Set<UUID> = [], failures: Set<UUID> = [], unavailable = false
        var advertised: TransferManifest?
        files.onShelfEvent = { event in
            switch event {
            case let .offered(id, _): pending.insert(id)
            case let .failed(id, _): pending.remove(id); failures.insert(id)
            case .ready: Issue.record("中断的文件不能显示为可拖出")
            default: break
            }
        }
        remote.onTransfer = { if case let .shelfOffer(_, manifest) = $0 { advertised = manifest } }
        try files.setReceiveAllowed(true)
        try await files.sendShelfParticipation(true)
        try await remote.sendTransfer(.shelfParticipation(true))
        let document = root.appendingPathComponent("source.txt")
        try Data([1, 2]).write(to: document)
        let outgoing = UUID()
        try await files.offerSharedShelf(itemID: outgoing, url: document)
        let offer = try #require(advertised)
        try await remote.sendTransfer(.receipt(transferID: offer.transferID, manifestHash: offer.sha256, status: .denied))
        try await wait { failures.contains(outgoing) }
        let incoming = UUID()
        try await remote.sendTransfer(.shelfOffer(incoming, manifest(bytes: Data([2]))))
        try await wait { pending.contains(incoming) && localBulk.pullCount > 0 }
        try files.bulkClosed()
        try await wait { failures.contains(incoming) && pending.isEmpty }
        try await files.offerSharedShelf(itemID: UUID(), url: document)
        let retired = try #require(advertised)
        await files.close()
        let next = TransferConnection(main: local, bulk: localBulk, library: library)
        defer { next.stop() }
        next.shelfAdmitted = { true }
        try await next.sendShelfParticipation(true)
        try await remote.sendTransfer(.shelfParticipation(true))
        remoteBulk.onTransfer = { if case .unavailable = $0 { unavailable = true } }
        try await remoteBulk.sendTransfer(.pull(transferID: retired.transferID, manifestHash: retired.sha256, requestID: UUID(), fileIndex: 0, chunkIndex: 0))
        try await wait { unavailable }
        #expect(local.isActive && remote.isActive)
        await next.close(); await library.close()
    }

    @Test func shelfMaterializationFailureNotifiesBothPeersWithoutPublishingURL() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let (remote, local) = try TestMainLink.pair()
        let (remoteBulk, localBulk) = TestBulkLink.pair()
        let library = try await TransferLibrary.open(directory: root)
        let files = TransferConnection(main: local, bulk: localBulk, library: library)
        defer { files.stop() }
        let item = UUID(), payload = Data([7]), offer = try manifest(bytes: payload)
        var failed = false, rejected = false, corrupted = false
        files.shelfAdmitted = { true }
        files.onShelfEvent = { event in
            if case let .failed(id, _) = event { failed = id == item }
            if case .ready = event { Issue.record("校验未通过，不能发布拖出 URL") }
        }
        remote.onTransfer = { if case let .receipt(id, hash, .failed) = $0 { rejected = id == offer.transferID && hash == offer.sha256 } }
        remoteBulk.onTransfer = { message in
            switch message {
            case let .pull(_, _, request, _, chunk): try localBulk.onTransfer(.chunk(requestID: request, chunkIndex: chunk, bytes: payload))
            case .done:
                let caches = try FileManager.default.contentsOfDirectory(at: root.appendingPathComponent("ShelfSessions"), includingPropertiesForKeys: nil)
                let cache = try #require(caches.first)
                try Data([8]).write(to: cache.appendingPathComponent("Received").appendingPathComponent(offer.transferID.uuidString).appendingPathComponent("0.part"))
                corrupted = true
            default: break
            }
        }
        try files.setReceiveAllowed(true)
        try await files.sendShelfParticipation(true)
        try await remote.sendTransfer(.shelfParticipation(true))
        try await remote.sendTransfer(.shelfOffer(item, offer))
        try await wait { failed && rejected }
        #expect(corrupted && files.items.isEmpty && local.isActive && remote.isActive)
        await files.close(); await library.close()
    }

    /// 正文走 main 数据流时 Bulk 会因空闲被关闭；这不能暂停接收或撤掉发送端读流（实机：>30s 的文件最后报「文件操作未完成」）。
    @Test(arguments: [MainTransportMode.automatic, .tcp])
    func transferLinkCloseMidTransferResumesAutomatically(mode: MainTransportMode) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let local = try NativeIdentity.ephemeral(), remote = try NativeIdentity.ephemeral()
        let first = root.appendingPathComponent("first"), second = root.appendingPathComponent("second")
        var firstTrust = try PeerTrustStore(directory: first), secondTrust = try PeerTrustStore(directory: second)
        let context = Data(repeating: 7, count: 32)
        try firstTrust.trust(.init(deviceID: remote.deviceID, pairingContextID: context, trustedAt: Date()))
        try secondTrust.trust(.init(deviceID: local.deviceID, pairingContextID: context, trustedAt: Date()))
        let options = ControlSessionOptions(capabilities: [.heartbeat, .clipboard, .bulk, .transfer, .clipboardFiles, .dataStreams], receiveMaximum: 2 * 1024 * 1024)
        let transport: NativeTransport = mode == .automatic ? .quic : .tcp
        let client = try await NativeMainNode.open(identity: local, peer: remote.deviceID, directory: first, options: options, transport: transport, tcpFallback: mode == .automatic)
        let server = try await NativeMainNode.open(identity: remote, peer: local.deviceID, directory: second, options: options, transport: transport, tcpFallback: mode == .automatic)
        defer { client.close(); server.close() }
        let port = try await server.startAccepting(bindHost: .ipv4(.loopback))
        try client.connect(host: .ipv4(.loopback), port: port)
        try await wait { client.isActive && server.isActive }
        // 双方协商独立传输链路：文件正文走 Bulk 连接，不占主连接。
        try #require(client.transferLinkAvailable && server.transferLinkAvailable)
        let sendingBulk = ClipboardBulkTransport(main: client, bindHost: .ipv4(.loopback)), receivingBulk = ClipboardBulkTransport(main: server, bindHost: .ipv4(.loopback))
        defer { sendingBulk.stop(); receivingBulk.stop() }
        let sender = TransferConnection(main: client, bulk: sendingBulk, library: try await .open(directory: first.appendingPathComponent("cache")))
        let downloads = second.appendingPathComponent("Downloads")
        try FileManager.default.createDirectory(at: downloads, withIntermediateDirectories: true)
        let clock = Clock()
        let receiver = TransferConnection(main: server, bulk: receivingBulk,
            library: try await .open(directory: second.appendingPathComponent("cache")),
            downloadsDirectory: downloads, now: { clock.time })
        defer { sender.stop(); receiver.stop() }
        try receiver.setReceiveAllowed(true)
        let source = root.appendingPathComponent("deskfuse-idle-\(UUID()).bin")
        let payload = Data((0..<(TransferManifest.chunkBytes * 512 + 7)).map { UInt8(truncatingIfNeeded: $0 &* 31) })
        try payload.write(to: source)
        var statuses: [UUID: OutgoingTransferState] = [:]
        sender.onOutgoingStatus = { statuses = $0 }
        // Drive the progress throttle past its 80 ms interval after each publication.
        // Interrupt synchronously on the first durable chunk, before another can land.
        var interruptedAt: UInt64?
        receiver.onUpdate = { [weak receiver] items in
            clock.time += 100
            guard interruptedAt == nil, let bytes = items.first?.progress?.receivedBytes, bytes > 0 else { return }
            interruptedAt = bytes
            do {
                try sender.bulkClosed()
                try receiver?.bulkClosed()
            } catch { Issue.record("Failed to interrupt transfer: \(error)") }
        }
        try await sender.share([source])
        try await wait { statuses.values.contains(.receipt(.complete)) }
        let midway = try #require(interruptedAt)
        #expect(midway > 0 && midway < UInt64(payload.count))
        #expect(receiver.items.first?.failure == nil)
        // 双方都协商了大分块：正文按 1 MiB 大分块走独立传输链路（QUIC 与 TCP 主连接下都一样）。
        #expect(receiver.items.first?.manifest.chunkBytes == TransferManifest.largeChunkBytes)
        #expect(try Data(contentsOf: downloads.appendingPathComponent(source.lastPathComponent)) == payload)
    }

    @Test func withdrawalFreesAnnouncementSlotAndQuotaFailureIsTaskScoped() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("deskfuse-transfer-capacity-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let (sender, receiver) = try TestMainLink.pair()
        let bulk = TestBulkLink()
        let library = try await TransferLibrary.open(directory: root.appendingPathComponent("cache"), quotaBytes: 1)
        let files = TransferConnection(main: receiver, bulk: bulk, library: library)
        defer { files.stop() }
        var receipts: [UUID: TransferWireStatus] = [:]
        sender.onTransfer = { message in
            if case let .receipt(id, _, status) = message { receipts[id] = status }
        }
        try files.setReceiveAllowed(true)
        let offers = try (0..<9).map { try manifest("file-\($0)", bytes: Data([1, 2])) }
        for offer in offers { try await sender.sendTransfer(.offer(offer)) }
        let rejected = try #require(offers.last), withdrawn = try #require(offers.first)
        try await wait { receipts[rejected.transferID] == .unavailable }
        #expect(files.items.count == 8)
        for _ in 0..<2 { try await sender.sendTransfer(.withdraw(transferID: withdrawn.transferID, manifestHash: withdrawn.sha256)) }
        try await sender.sendTransfer(.offer(rejected))
        try await wait { receipts[rejected.transferID] == .failed }
        #expect(files.items.first(where: { $0.id == rejected.transferID })?.failure?.contains("可用容量") == true)
        #expect(sender.isActive && receiver.isActive)
        await files.close(); await library.close()
    }

    @Test func deliveredSendSnapshotsAreReleasedWhenTheQuotaIsFull() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("deskfuse-transfer-quota-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let (peer, local) = try TestMainLink.pair()
        let library = try await TransferLibrary.open(directory: root.appendingPathComponent("cache"), quotaBytes: 100)
        let files = TransferConnection(main: local, bulk: TestBulkLink(), library: library)
        defer { files.stop() }
        var offers: [TransferManifest] = [], withdrawn: [UUID] = []
        peer.onTransfer = { message in
            if case let .offer(manifest) = message { offers.append(manifest) }
            if case let .withdraw(id, _) = message { withdrawn.append(id) }
        }
        let first = root.appendingPathComponent("first.bin"), second = root.appendingPathComponent("second.bin")
        try Data(repeating: 1, count: 60).write(to: first); try Data(repeating: 2, count: 60).write(to: second)
        try await files.share([first])
        try await wait { offers.count == 1 }
        // 未送达的快照不能被挤掉：第二个文件放不下就照常报容量不足。
        await #expect(throws: TransferError.tooLarge) { try await files.share([second]) }
        try await peer.sendTransfer(.receipt(transferID: offers[0].transferID, manifestHash: offers[0].sha256, status: .complete))
        try await files.share([second])
        try await wait { offers.count == 2 }
        #expect(withdrawn == [offers[0].transferID])
        #expect(try await library.source.list().map(\.transferID) == [offers[1].transferID])
        await files.close(); await library.close()
    }

    @Test func sendSnapshotsLeftFromBeforeARestartAreReleasedWhenTheQuotaIsFull() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("deskfuse-transfer-orphan-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = root.appendingPathComponent("cache")
        let first = root.appendingPathComponent("first.bin"), second = root.appendingPathComponent("second.bin")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data(repeating: 1, count: 60).write(to: first); try Data(repeating: 2, count: 60).write(to: second)
        let before = try await TransferLibrary.open(directory: cache, quotaBytes: 100)
        let stale = try await before.source.prepare([first])
        await before.close()
        // 重启后：旧快照只剩发送记录，不挂在任何连接上。
        let library = try await TransferLibrary.open(directory: cache, quotaBytes: 100)
        let (peer, local) = try TestMainLink.pair()
        let files = TransferConnection(main: local, bulk: TestBulkLink(), library: library)
        defer { files.stop() }
        var offers: [TransferManifest] = []
        peer.onTransfer = { if case let .offer(manifest) = $0 { offers.append(manifest) } }
        try await files.share([second])
        try await wait { offers.count == 1 }
        #expect(try await library.source.list().map(\.transferID) == [offers[0].transferID])
        #expect(offers[0].transferID != stale.transferID)
        await files.close(); await library.close()
    }

    @Test func protocolFaultStopsTransferConnectionWithoutClosingMain() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = try await TransferLibrary.open(directory: root)
        let (sender, receiver) = try TestMainLink.pair()
        let (sendBulk, receiveBulk) = TestBulkLink.pair()
        let files = TransferConnection(main: receiver, bulk: receiveBulk, library: library)
        var errors: [String] = []
        files.onError = { errors.append($0) }
        try files.setReceiveAllowed(true)

        let id = UUID()
        let first = try TransferManifest(
            transferID: id,
            entries: [try TransferEntry(path: "a.bin", kind: .file, byteCount: 1, sha256: Data(repeating: 1, count: 32))]
        )
        let conflicting = try TransferManifest(
            transferID: id,
            entries: [try TransferEntry(path: "b.bin", kind: .file, byteCount: 2, sha256: Data(repeating: 2, count: 32))]
        )
        try await sender.sendTransfer(.offer(first))
        try await wait { files.items.count == 1 }
        try await sender.sendTransfer(.offer(conflicting))
        try await wait { files.isStopped && !errors.isEmpty }
        #expect(sender.isActive && receiver.isActive)
        _ = sendBulk
        await files.close(); await library.close()
    }
}

@MainActor
private final class TestMainLink: TransferMainLink {
    let peer: DeviceID
    let transferBinding: ControlBinding? = nil
    let dataStreamsAvailable = false
    let isMainInitiator = false
    private(set) var isActive = true
    weak var remote: TestMainLink?
    var onTransfer: @MainActor (TransferControlMessage) throws -> Void = { _ in }
    var onDataStream: @MainActor (MainDataStreamEvent) throws -> Void = { _ in }
    private var closeObservers: [UUID: @MainActor (String) -> Void] = [:]

    init(peer: DeviceID) { self.peer = peer }

    static func pair() throws -> (TestMainLink, TestMainLink) {
        let first = TestMainLink(peer: try DeviceID(spkiSHA256: Array(repeating: 1, count: 32)))
        let second = TestMainLink(peer: try DeviceID(spkiSHA256: Array(repeating: 2, count: 32)))
        first.remote = second; second.remote = first
        return (first, second)
    }

    func observeClose(_ handler: @escaping @MainActor (String) -> Void) throws -> UUID {
        let token = UUID()
        closeObservers[token] = handler
        return token
    }
    func removeCloseObserver(_ token: UUID) { closeObservers.removeValue(forKey: token) }
    func close(reason: String) {
        guard isActive else { return }
        isActive = false
        let observers = closeObservers.values
        closeObservers.removeAll()
        for handler in observers { handler(reason) }
        remote?.close(reason: reason)
    }
    func sendTransfer(_ message: TransferControlMessage, admitted: @MainActor () -> Bool = { true }) async throws {
        guard isActive, let remote, remote.isActive, admitted() else { throw TransferError.closed }
        try remote.onTransfer(TransferControlMessage.decode(message.encoded()))
    }
    func dataStreamHeader(transferID: UUID, manifestHash: Data, requestID: UUID, fileIndex: UInt32, role: MainDataStreamRole) throws -> MainDataStreamHeader { throw TransferError.closed }
    func openDataStream(_ header: MainDataStreamHeader) throws -> UInt32 { throw TransferError.closed }
    func sendDataStream(_ bytes: Data, on id: UInt32) throws { throw TransferError.closed }
    var largeTransferChunksAvailable: Bool { false }
    var transferLinkAvailable: Bool { false }
    var sharedShelfSyncAvailable: Bool { true }
    func consumeDataStream(_ id: UInt32, maximum: Int) throws -> Data { throw TransferError.closed }
    func closeDataStream(_ id: UInt32) { }
}

@MainActor
private final class TestBulkLink: TransferBulkLink {
    let isActive = true
    private(set) var pullCount = 0
    weak var remote: TestBulkLink?
    var onTransfer: @MainActor (TransferBulkMessage) throws -> Void = { _ in }

    static func pair() -> (TestBulkLink, TestBulkLink) {
        let first = TestBulkLink(), second = TestBulkLink()
        first.remote = second; second.remote = first
        return (first, second)
    }
    func ensureActive() async throws { }
    func sendTransfer(_ message: TransferBulkMessage) async throws {
        guard let remote else { throw TransferError.closed }
        if case .pull = message { pullCount += 1 }
        try remote.onTransfer(TransferBulkMessage.decode(message.encoded()))
    }
}
