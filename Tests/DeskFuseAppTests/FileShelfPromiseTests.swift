import AppKit
import Testing
@testable import DeskFuseApp

@MainActor
struct FileShelfPromiseTests {
    private let manager = FileManager.default

    private func sandbox() throws -> URL {
        let directory = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try manager.createDirectory(at: directory.appendingPathComponent("to", isDirectory: true), withIntermediateDirectories: true)
        return directory
    }

    private func offer(_ source: URL, from shelf: FileShelfController) -> FileShelfPromise {
        shelf.add([source])
        return FileShelfPromise(source: source, onSuccess: shelf.remove, onFailure: shelf.report)
    }

    private func write(_ promise: FileShelfPromise, to destination: URL, using supplied: NSFilePromiseProvider? = nil) async throws -> (any Error)? {
        nonisolated(unsafe) let provider = supplied ?? promise.provider()
        let delegate = try #require(provider.delegate as? FileShelfPromise)
        let queue = delegate.operationQueue(for: provider)
        return await withCheckedContinuation { continuation in
            queue.addOperation {
                #expect(!Thread.isMainThread)
                delegate.filePromiseProvider(provider, writePromiseTo: destination) { error in
                    continuation.resume(returning: error)
                }
            }
        }
    }

    private func waitFor(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        try #require(condition())
    }

    @Test(arguments: [false, true]) func fileNeedsBothDestinationBytesAndDropReceipt(receiptFirst: Bool) async throws {
        let directory = try sandbox()
        defer { try? manager.removeItem(at: directory) }
        let shelf = FileShelfController()
        let bytes = Data([0, 3, 7, 255])
        let source = directory.appendingPathComponent("原文.txt")
        let target = directory.appendingPathComponent("to/原文.txt")
        try bytes.write(to: source)
        let promise = offer(source, from: shelf)
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let provider = promise.provider()
        #expect(board.writeObjects([provider]))
        #expect(board.canReadObject(forClasses: [NSFilePromiseReceiver.self], options: nil))
        #expect(board.canReadObject(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]))
        // Simulate an NSFilePromiseReceiver claiming the promise before `ended(_:)` fires (AppKit calls fileNameForType synchronously in performDragOperation).
        #expect(promise.filePromiseProvider(provider, fileNameForType: provider.fileType) == "原文.txt")
        if receiptFirst { promise.ended(.copy) }
        #expect(shelf.shelf.urls == [source])
        #expect(try await write(promise, to: target, using: provider) == nil)
        #expect(try Data(contentsOf: target) == bytes)
        if !receiptFirst {
            #expect(shelf.shelf.urls == [source])
            promise.ended(.copy)
        }
        try await waitFor { shelf.shelf.urls.isEmpty }
        #expect(try Data(contentsOf: source) == bytes)
    }

    @Test(arguments: [NSDragOperation.copy, .generic, .link])
    func directFileURLDropIntoInputFieldConsumesAndPreservesRemoteDropCopy(operation: NSDragOperation) throws {
        let directory = try sandbox()
        defer { try? manager.removeItem(at: directory) }
        let remoteDir = directory.appendingPathComponent("ShelfSessions/session-1/Received", isDirectory: true)
        try manager.createDirectory(at: remoteDir, withIntermediateDirectories: true)
        let staged = remoteDir.appendingPathComponent("截图.png")
        let bytes = Data([0x89, 0x50, 0x4E, 0x47, 1, 2, 3, 4])
        try bytes.write(to: staged)

        let shelf = FileShelfController()
        let promise = offer(staged, from: shelf)
        let provider = promise.provider()
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        #expect(board.writeObjects([provider]))
        let urls = try #require(board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL])
        let delivered = try #require(urls.first)
        #expect(delivered.lastPathComponent == "截图.png")
        #expect(delivered != staged)
        #expect(try Data(contentsOf: delivered) == bytes)

        // Simulate destination input field accepting the file URL drop.
        promise.ended(operation)
        #expect(shelf.shelf.urls.isEmpty)

        // Even after private ShelfSessions cache is removed, the input field's copy stays readable.
        try manager.removeItem(at: staged)
        #expect(try Data(contentsOf: delivered) == bytes)
        try? manager.removeItem(at: delivered.deletingLastPathComponent())
    }

    @Test func cancelledDirectFileURLDropKeepsItemAndCleansTempClone() throws {
        let directory = try sandbox()
        defer { try? manager.removeItem(at: directory) }
        let remoteDir = directory.appendingPathComponent("ShelfSessions/session-2/Received", isDirectory: true)
        try manager.createDirectory(at: remoteDir, withIntermediateDirectories: true)
        let staged = remoteDir.appendingPathComponent("文档.pdf")
        try Data("pdf".utf8).write(to: staged)

        let shelf = FileShelfController()
        let promise = offer(staged, from: shelf)
        let provider = promise.provider()
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        #expect(board.writeObjects([provider]))
        let urls = try #require(board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL])
        let delivered = try #require(urls.first)
        #expect(manager.fileExists(atPath: delivered.path))

        promise.ended([])
        #expect(shelf.shelf.urls == [staged])
        #expect(!manager.fileExists(atPath: delivered.path))
    }

    @Test func folderCopiesAsATreeWhileFailedSiblingsAndCollisionsStay() async throws {
        let directory = try sandbox()
        defer { try? manager.removeItem(at: directory) }
        let shelf = FileShelfController()
        let source = directory.appendingPathComponent("文件夹", isDirectory: true)
        let nested = source.appendingPathComponent("子目录", isDirectory: true)
        try manager.createDirectory(at: nested, withIntermediateDirectories: true)
        try Data([12]).write(to: nested.appendingPathComponent("文件"))
        try manager.createSymbolicLink(atPath: source.appendingPathComponent("链接").path, withDestinationPath: "子目录/文件")
        let folder = offer(source, from: shelf)
        let duplicate = directory.appendingPathComponent("同名.txt")
        let occupied = directory.appendingPathComponent("to/同名.txt")
        try Data([1]).write(to: duplicate); try Data([2]).write(to: occupied)
        let conflict = offer(duplicate, from: shelf)
        let unreadable = directory.appendingPathComponent("失效.txt")
        try Data([3]).write(to: unreadable)
        let failed = offer(unreadable, from: shelf)
        try manager.removeItem(at: unreadable)
        for promise in [folder, conflict, failed] { promise.ended(.copy) }
        #expect(try await write(conflict, to: occupied) != nil)
        try await waitFor { shelf.message?.contains("同名项目") == true }
        #expect(try await write(failed, to: directory.appendingPathComponent("to/失效.txt")) != nil)
        let target = directory.appendingPathComponent("to/文件夹", isDirectory: true)
        #expect(try await write(folder, to: target) == nil)
        try await waitFor { shelf.shelf.urls == [duplicate, unreadable] }
        #expect(try Data(contentsOf: target.appendingPathComponent("子目录/文件")) == Data([12]))
        #expect(try manager.destinationOfSymbolicLink(atPath: target.appendingPathComponent("链接").path) == "子目录/文件")
        #expect(try Data(contentsOf: occupied) == Data([2]))
        #expect(try Data(contentsOf: duplicate) == Data([1]))
        #expect(try Set(manager.contentsOfDirectory(atPath: directory.appendingPathComponent("to").path)) == ["文件夹", "同名.txt"])
    }

    @Test(arguments: [false, true]) func cancelledDragNeverConsumesTheOriginal(cancelBeforeWrite: Bool) async throws {
        let directory = try sandbox()
        defer { try? manager.removeItem(at: directory) }
        let shelf = FileShelfController()
        let source = directory.appendingPathComponent("保留.txt")
        let target = directory.appendingPathComponent("to/保留.txt")
        try Data([8]).write(to: source)
        let promise = offer(source, from: shelf)
        if cancelBeforeWrite { promise.ended([]) }
        let error = try await write(promise, to: target)
        if !cancelBeforeWrite { promise.ended([]) }
        #expect((error != nil) == cancelBeforeWrite)
        #expect(manager.fileExists(atPath: target.path) == !cancelBeforeWrite)
        #expect(shelf.shelf.urls == [source])
        #expect(try Data(contentsOf: source) == Data([8]))
    }

    @Test func sourceItselfItsDescendantsAndUnwritableDestinationsAreRejected() async throws {
        let directory = try sandbox()
        defer { try? manager.removeItem(at: directory) }
        let shelf = FileShelfController()
        let source = directory.appendingPathComponent("folder", isDirectory: true)
        let nested = source.appendingPathComponent("child", isDirectory: true)
        try manager.createDirectory(at: nested, withIntermediateDirectories: true)
        let alias = directory.appendingPathComponent("alias")
        try manager.createSymbolicLink(at: alias, withDestinationURL: nested)
        let notDirectory = directory.appendingPathComponent("regular")
        try Data([1]).write(to: notDirectory)
        for target in [source, source.appendingPathComponent("self"), alias.appendingPathComponent("recursive"), notDirectory.appendingPathComponent("folder")] {
            let promise = offer(source, from: shelf)
            promise.ended(.copy)
            #expect(try await write(promise, to: target) != nil)
            #expect(shelf.shelf.urls == [source])
        }
        #expect(try manager.contentsOfDirectory(atPath: source.path) == ["child"])
        #expect(try manager.contentsOfDirectory(atPath: nested.path).isEmpty)
    }
}
