import AppKit
import CryptoKit
import DeskFuseCore
import Foundation
import Testing
@testable import DeskFuseAppSupport

@Suite("File drag pasteboard and staging")
@MainActor
struct FileDragPasteboardTests {
    private func temporaryRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("deskfuse-filedrag-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    @Test func summaryDescribesFilesAndFoldersWithoutHashing() throws {
        let root = try temporaryRoot(); defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("报告.txt")
        try Data(repeating: 1, count: 1_234).write(to: file)
        let folder = root.appendingPathComponent("Folder", isDirectory: true)
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("sub"), withIntermediateDirectories: true)
        try Data(repeating: 2, count: 100).write(to: folder.appendingPathComponent("a.bin"))
        try Data(repeating: 3, count: 50).write(to: folder.appendingPathComponent("sub/b.bin"))
        let summary = try FileDragPasteboard.summary(for: [file, folder])
        #expect(summary.items.map(\.name) == ["报告.txt", "Folder"])
        #expect(summary.items.map(\.isDirectory) == [false, true])
        #expect(summary.items[0].byteCount == 1_234)
        #expect(summary.items[1].byteCount == 150)
        #expect(summary.totalBytes == 1_384)
    }

    @Test func linksAndOversizedSelectionsCannotTravel() throws {
        let root = try temporaryRoot(); defer { try? FileManager.default.removeItem(at: root) }
        let target = root.appendingPathComponent("t.txt"); try Data([1]).write(to: target)
        let link = root.appendingPathComponent("link.txt")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        #expect(throws: TransferError.self) { try FileDragPasteboard.summary(for: [link]) }
        let many = try (0..<17).map { index -> URL in
            let url = root.appendingPathComponent("f\(index)"); try Data([1]).write(to: url); return url
        }
        #expect(throws: TransferError.self) { try FileDragPasteboard.summary(for: many) }
        #expect(throws: TransferError.self) { try FileDragPasteboard.summary(for: []) }
    }

    @Test func dragPasteboardReadingSeesOnlyFileURLs() throws {
        let root = try temporaryRoot(); defer { try? FileManager.default.removeItem(at: root) }
        let board = NSPasteboard(name: .init("cc.godd.deskfuse.test.filedrag.\(UUID())"))
        defer { board.releaseGlobally() }
        let file = root.appendingPathComponent("a.txt"); try Data([1]).write(to: file)
        board.clearContents()
        board.setString("just text", forType: .string)
        #expect(!FileDragPasteboard.hasFileURLs(board))
        #expect(FileDragPasteboard.fileURLs(board).isEmpty)
        board.clearContents()
        #expect(board.writeObjects([file as NSURL]))
        #expect(FileDragPasteboard.hasFileURLs(board))
        #expect(FileDragPasteboard.fileURLs(board).map(\.lastPathComponent) == ["a.txt"])
        // The probe wires the pasteboard facts into the pure gate input.
        var baseline = FileDragBaseline()
        baseline.observe(anyButtonDown: false, changeCount: board.changeCount - 1)
        let probe = FileDragPasteboard.probe(heldButtons: [0], modifierHeld: false, baseline: baseline, pasteboard: board)
        #expect(probe.hasFileURLs && probe.changeCount != probe.baselineChangeCount)
        #expect(FileDragGate.decide(probe, peerSupportsFileDrag: true) == .fileDrag)
    }

    @Test func promisedFilesAreMovedToTheLocationTheDropTargetChose() throws {
        let root = try temporaryRoot(); defer { try? FileManager.default.removeItem(at: root) }
        let staging = try FileDragStaging.makeStagingDirectory(root: root)
        try Data("one".utf8).write(to: staging.appendingPathComponent("one.txt"))
        let folder = staging.appendingPathComponent("Folder"); try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("two".utf8).write(to: folder.appendingPathComponent("two.txt"))
        let drop = root.appendingPathComponent("drop", isDirectory: true)
        try FileDragStaging.deliver(name: "one.txt", from: staging, to: drop.appendingPathComponent("renamed.txt"))
        try FileDragStaging.deliver(name: "Folder", from: staging, to: drop.appendingPathComponent("Folder"))
        #expect(try String(contentsOf: drop.appendingPathComponent("renamed.txt"), encoding: .utf8) == "one")
        #expect(try String(contentsOf: drop.appendingPathComponent("Folder/two.txt"), encoding: .utf8) == "two")
        #expect(throws: (any Error).self) { try FileDragStaging.deliver(name: "missing", from: staging, to: drop.appendingPathComponent("x")) }
        FileDragStaging.remove(staging)
        #expect(!FileManager.default.fileExists(atPath: staging.path))
    }

    @Test func unclaimedStagedFilesFallBackToDownloadsUnderFreeNames() throws {
        let root = try temporaryRoot(); defer { try? FileManager.default.removeItem(at: root) }
        let staging = try FileDragStaging.makeStagingDirectory(root: root)
        let downloads = root.appendingPathComponent("Downloads", isDirectory: true)
        try FileManager.default.createDirectory(at: downloads, withIntermediateDirectories: true)
        try Data("existing".utf8).write(to: downloads.appendingPathComponent("a.txt"))
        try Data("new".utf8).write(to: staging.appendingPathComponent("a.txt"))
        let moved = try FileDragStaging.moveRemaining(from: staging, toDownloads: downloads)
        #expect(moved.map(\.lastPathComponent) == ["a 2.txt"])
        #expect(try String(contentsOf: downloads.appendingPathComponent("a.txt"), encoding: .utf8) == "existing")
        #expect(try String(contentsOf: downloads.appendingPathComponent("a 2.txt"), encoding: .utf8) == "new")
    }
}

@Suite("File drag transfer over real connections", .serialized)
@MainActor
struct FileDragTransferTests {
    private func wait(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(15))
        while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        try #require(condition())
    }

    private func pair(_ root: URL, transport: NativeTransport, targetSupportsDrag: Bool = true) async throws -> (NativeMainNode, NativeMainNode) {
        let a = try NativeIdentity.ephemeral(), b = try NativeIdentity.ephemeral()
        let first = root.appendingPathComponent("first"), second = root.appendingPathComponent("second")
        var sa = try PeerTrustStore(directory: first), sb = try PeerTrustStore(directory: second)
        try sa.trust(.init(deviceID: b.deviceID, pairingContextID: Data(repeating: 3, count: 32), trustedAt: Date()))
        try sb.trust(.init(deviceID: a.deviceID, pairingContextID: Data(repeating: 3, count: 32), trustedAt: Date()))
        let options = ControlSessionOptions(capabilities: [.heartbeat, .input, .transfer, .bulk])
        let client = try await NativeMainNode.open(identity: a, peer: b.deviceID, directory: first, options: options, transport: transport)
        // A peer that never advertises transfer-over-Bulk (Windows, older builds) is modelled as input+transfer only:
        // nothing beyond that is negotiated, so no drag (or transfer link) capability can appear.
        let server = try await NativeMainNode.open(identity: b, peer: a.deviceID, directory: second,
                                                   options: targetSupportsDrag ? options : .init(capabilities: [.heartbeat, .input, .transfer]),
                                                   transport: transport)
        let port = try await server.startAccepting(bindHost: .ipv4(.loopback))
        try client.connect(host: .ipv4(.loopback), port: port)
        try await wait { client.isActive && server.isActive }
        return (client, server)
    }

    @MainActor private struct Rig {
        let root: URL
        let source: TransferConnection, target: TransferConnection
        let sourceLibrary: TransferLibrary, targetLibrary: TransferLibrary
        let sourceBulk: ClipboardBulkTransport, targetBulk: ClipboardBulkTransport
        let client: NativeMainNode, server: NativeMainNode
        func close() async {
            source.stop(); target.stop(); sourceBulk.stop(); targetBulk.stop(); client.close(); server.close()
            await source.close(); await target.close()
            try? FileManager.default.removeItem(at: root)
        }
    }

    private func rig(transport: NativeTransport) async throws -> Rig {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("deskfuse-filedrag-e2e-\(transport.rawValue)-\(UUID())", isDirectory: true)
        let (client, server) = try await pair(root, transport: transport)
        let sourceLibrary = try await TransferLibrary.open(directory: root.appendingPathComponent("source-library"))
        let targetLibrary = try await TransferLibrary.open(directory: root.appendingPathComponent("target-library"))
        let sourceBulk = ClipboardBulkTransport(main: client, bindHost: .ipv4(.loopback))
        let targetBulk = ClipboardBulkTransport(main: server, bindHost: .ipv4(.loopback))
        let source = TransferConnection(main: client, bulk: sourceBulk, library: sourceLibrary, downloadsDirectory: root.appendingPathComponent("source-downloads"))
        let target = TransferConnection(main: server, bulk: targetBulk, library: targetLibrary, downloadsDirectory: root.appendingPathComponent("target-downloads"))
        try target.setReceiveAllowed(true)
        return Rig(root: root, source: source, target: target, sourceLibrary: sourceLibrary, targetLibrary: targetLibrary,
                   sourceBulk: sourceBulk, targetBulk: targetBulk, client: client, server: server)
    }

    private func makeFiles(in root: URL) throws -> (urls: [URL], digest: Data) {
        let dir = root.appendingPathComponent("dragged", isDirectory: true)
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("Folder"), withIntermediateDirectories: true)
        var big = Data(count: 1_572_864 + 17)
        for index in 0..<big.count { big[index] = UInt8((index &* 31 &+ (index >> 9)) & 0xFF) }
        let file = dir.appendingPathComponent("movie.bin"); try big.write(to: file)
        try Data("inner".utf8).write(to: dir.appendingPathComponent("Folder/inner.txt"))
        return ([file, dir.appendingPathComponent("Folder")], Data(SHA256.hash(data: big)))
    }

    @Test(arguments: [NativeTransport.tcp, .quic])
    func aDragIsOfferedNotPulledUntilTheDropAndLandsInTheChosenDirectory(transport: NativeTransport) async throws {
        let rig = try await rig(transport: transport)
        let (urls, digest) = try makeFiles(in: rig.root)
        #expect(rig.client.fileDragAvailable && rig.server.fileDragAvailable)
        let summary = try FileDragPasteboard.summary(for: urls)
        var began: FileDragSummary?, offered: (UUID, UUID)?, ended: (UUID, FileDragEndReason)?
        rig.source.dragSourceAdmitted = { $0 == summary.dragID }
        rig.target.dragAdmitted = { $0 == summary.dragID }
        rig.target.onDragBegin = { began = $0 }
        rig.target.onDragOffer = { offered = ($0, $1) }
        rig.source.onDragEnd = { ended = ($0, $1) }
        try await rig.source.beginDrag(summary)
        try await wait { began != nil }
        #expect(began == summary)
        try await rig.source.offerDrag(dragID: summary.dragID, urls: urls)
        try await wait { offered != nil }
        let (dragID, transferID) = try #require(offered)
        #expect(dragID == summary.dragID)
        // The offer is only an offer: nothing is pulled until the drop decides.
        try await Task.sleep(for: .milliseconds(400))
        let waiting = try #require(rig.target.items.first { $0.id == transferID })
        #expect(waiting.isDrag && waiting.isOffered && !waiting.active && waiting.progress == nil)
        #expect(!rig.source.isServingDrag)
        let drop = rig.root.appendingPathComponent("drop", isDirectory: true)
        try FileManager.default.createDirectory(at: drop, withIntermediateDirectories: true)
        rig.target.setDragDestination(transferID, directory: drop)
        try await rig.target.download(transferID)
        try await wait { rig.target.items.first { $0.id == transferID }?.progress?.savedToDownloads == true }
        let received = try Data(contentsOf: drop.appendingPathComponent("movie.bin"))
        #expect(Data(SHA256.hash(data: received)) == digest)
        #expect(try String(contentsOf: drop.appendingPathComponent("Folder/inner.txt"), encoding: .utf8) == "inner")
        // The ordinary Downloads folder stayed untouched, and the drop result reaches the source.
        #expect(!FileManager.default.fileExists(atPath: rig.root.appendingPathComponent("target-downloads/movie.bin").path))
        try await rig.target.endDrag(dragID: dragID, reason: .dropped)
        try await wait { ended != nil }
        #expect(ended?.0 == summary.dragID && ended?.1 == .dropped)
        try await rig.source.releaseDrag(dragID: summary.dragID)
        try await rig.target.removeReceived(transferID)
        await rig.close()
    }

    @Test(arguments: [NativeTransport.tcp, .quic])
    func anOfferTheTargetDoesNotAdmitIsRefusedAndNothingIsPulled(transport: NativeTransport) async throws {
        let rig = try await rig(transport: transport)
        let (urls, _) = try makeFiles(in: rig.root)
        let summary = try FileDragPasteboard.summary(for: urls)
        var rejected: UUID?, offered = false
        rig.source.dragSourceAdmitted = { $0 == summary.dragID }
        rig.source.onDragRejected = { rejected = $0 }
        rig.target.dragAdmitted = { _ in false }       // e.g. the local user cancelled in the meantime
        rig.target.onDragOffer = { _, _ in offered = true }
        try await rig.source.offerDrag(dragID: summary.dragID, urls: urls)
        try await wait { rejected != nil }
        #expect(rejected == summary.dragID && !offered)
        #expect(rig.target.items.isEmpty)
        #expect(!rig.source.isServingDrag)
        await rig.close()
    }

    @Test(arguments: [NativeTransport.tcp, .quic])
    func aSnapshotIsNotServedOnceTheDragIsNoLongerAdmittedOnTheSource(transport: NativeTransport) async throws {
        let rig = try await rig(transport: transport)
        let (urls, _) = try makeFiles(in: rig.root)
        let summary = try FileDragPasteboard.summary(for: urls)
        var offered: (UUID, UUID)?
        var sourceAlive = true
        rig.source.dragSourceAdmitted = { $0 == summary.dragID && sourceAlive }
        rig.target.dragAdmitted = { $0 == summary.dragID }
        rig.target.onDragOffer = { offered = ($0, $1) }
        try await rig.source.offerDrag(dragID: summary.dragID, urls: urls)
        try await wait { offered != nil }
        let (_, transferID) = try #require(offered)
        // The source gave up (Esc / timeout) before the target pulled.
        sourceAlive = false
        let drop = rig.root.appendingPathComponent("drop", isDirectory: true)
        try FileManager.default.createDirectory(at: drop, withIntermediateDirectories: true)
        rig.target.setDragDestination(transferID, directory: drop)
        try? await rig.target.download(transferID)
        try await Task.sleep(for: .milliseconds(800))
        #expect(!FileManager.default.fileExists(atPath: drop.appendingPathComponent("movie.bin").path))
        #expect(rig.target.items.first { $0.id == transferID }?.progress?.savedToDownloads != true)
        await rig.close()
    }

    @Test(arguments: [NativeTransport.tcp, .quic])
    func aPeerThatNeverNegotiatedDragIsNeverSentAnyDragMessage(transport: NativeTransport) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("deskfuse-filedrag-plain-\(transport.rawValue)-\(UUID())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let (client, server) = try await pair(root, transport: transport, targetSupportsDrag: false)
        defer { client.close(); server.close() }
        #expect(!client.fileDragAvailable && !server.fileDragAvailable)
        let library = try await TransferLibrary.open(directory: root.appendingPathComponent("lib"))
        let bulk = ClipboardBulkTransport(main: client, bindHost: .ipv4(.loopback)); defer { bulk.stop() }
        let connection = TransferConnection(main: client, bulk: bulk, library: library, downloadsDirectory: root.appendingPathComponent("dl"))
        defer { connection.stop() }
        let summary = try FileDragSummary(items: [FileDragItem(name: "a", byteCount: 1, isDirectory: false)])
        connection.dragSourceAdmitted = { _ in true }
        // Without the negotiated capability the drag message cannot even be queued; the main connection stays healthy.
        await #expect(throws: (any Error).self) { try await connection.beginDrag(summary) }
        try await Task.sleep(for: .milliseconds(200))
        #expect(client.isActive && server.isActive)
    }
}
