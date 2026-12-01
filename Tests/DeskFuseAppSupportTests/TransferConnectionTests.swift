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
        var marker: FinderPasteMarker?
        outgoing.clipboardGeneration = { 100 }
        incoming.onClipboardOffer = { item, generation in
            guard generation == board.changeCount else { return }
            marker = FinderPasteMarker.writePlaceholder(to: board)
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
        #expect(localBulk.pullCount == 0)
        #expect(board.string(forType: .string) == nil)
        #expect(board.string(forType: .fileURL) == nil)
        let pending = try #require(marker)
        #expect(pending.shouldIntercept(frontmost: FinderPasteMarker.bundleID, changeCount: board.changeCount,
                                        marker: FinderPasteMarker.readPlaceholder(from: board), online: true))
        let destination = root.appendingPathComponent("finder", isDirectory: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
        let outcome = try await FinderPasteWorkflow.run(resolve: { destination }) { target in
            let delivery = try TransferDeliveryTarget(target, for: manifest)
            try await incoming.download(manifest.transferID)
            try await wait { incoming.items.first?.progress?.phase == .verified }
            try await receiverLibrary.receiver.deliver(transferID: manifest.transferID, source: receiver.peer,
                manifestHash: manifest.sha256, to: delivery)
        }
        #expect(outcome == .delivered)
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
        try await localFiles.download(offer.transferID)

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
        let incoming = TransferConnection(main: receiver, bulk: localBulk, library: receiverLibrary)
        defer { outgoing.stop(); incoming.stop() }
        var statuses: [UUID: OutgoingTransferState] = [:]
        outgoing.onOutgoingStatus = { statuses = $0 }
        try incoming.setReceiveAllowed(true)
        let document = root.appendingPathComponent("document.txt")
        try Data("hello".utf8).write(to: document)
        try await outgoing.share([document])
        try await wait { incoming.items.count == 1 && statuses.values.contains(.receipt(.accepted)) }
        let offer = try #require(incoming.items.first?.manifest)
        #expect(offer.entries.map(\.path) == ["document.txt"])
        #expect(incoming.items.first?.progress == nil && incoming.items.first?.active == false)
        #expect(localBulk.pullCount == 0)
        try await incoming.download(offer.transferID)
        try await wait { statuses[offer.transferID] == .receipt(.complete) && incoming.items.first?.progress?.phase == .verified }
        #expect(localBulk.pullCount == 1)
        try await incoming.removeReceived(offer.transferID)
        try await outgoing.removeSource(offer.transferID)
        try await sender.sendTransfer(.withdraw(transferID: offer.transferID, manifestHash: offer.sha256))
        try await outgoing.share([document])
        try await wait { incoming.items.count == 1 && incoming.items.first?.id != offer.transferID }
        #expect(sender.isActive && receiver.isActive)

        let undownloaded = try #require(incoming.items.first)
        try await incoming.removeReceived(undownloaded.id)
        try await wait { statuses[undownloaded.id] == .receipt(.cancelled) }
        #expect(incoming.items.isEmpty)
        #expect(sender.isActive && receiver.isActive)
        await incoming.close(); await outgoing.close(); await receiverLibrary.close(); await senderLibrary.close()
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
        try await wait { receipts[rejected.transferID] == .accepted }
        await #expect(throws: TransferError.receiveQuotaExceeded) { try await files.download(rejected.transferID) }
        try await wait { receipts[rejected.transferID] == .failed }
        #expect(files.items.first(where: { $0.id == rejected.transferID })?.failure?.contains("可用容量") == true)
        #expect(sender.isActive && receiver.isActive)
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
