import AppKit
import CryptoKit
import DeskFuseCore
import Foundation

private struct ReaderReport: Codable, Sendable {
    let available: Bool
    let byteCount: Int?
    let sha256: String?
}

private struct ScenarioReport: Encodable {
    let name: String
    let passed: Bool
    let detail: String
}

private struct ClipboardReport: Encodable {
    let scope = "native-named-pasteboard-only"
    let scenarios: [ScenarioReport]
    let observedCallbacks: Int
    let callbacksOnMainThread: Int
    let maximumCallbackNanoseconds: UInt64
    let emptyFailureObserved: Bool
    let usedGeneralPasteboard = false
    let simulatedNetworkFetch = false
    let windowsClipboardTested = false
    let coldOrHotUIPerformanceMeasured = false
}

private enum ProbeError: Error { case failed(String) }

@MainActor
private final class ClipboardTrial {
    private let source = try! DeviceID(spkiSHA256: Array(repeating: 42, count: 32))
    private var observations: [ClipboardRenderObservation] = []
    private var emptyFailure = false

    func run() async -> ClipboardReport {
        var results: [ScenarioReport] = []
        let cases: [(String, @MainActor () async throws -> String)] = [
            ("cross-process-cached-unicode", { try await self.cachedUnicode() }),
            ("cache-miss-returns-unavailable", { try await self.missAndRetry() }),
            ("expired-missing-data", { try await self.expired() }),
            ("source-offline-with-local-cache", { try await self.offline() }),
            ("new-copy-fences-background-completion", { try self.ownership() }),
        ]
        for (name, body) in cases {
            do { results.append(ScenarioReport(name: name, passed: true, detail: try await body())) }
            catch { results.append(ScenarioReport(name: name, passed: false, detail: String(describing: error))) }
        }
        return ClipboardReport(scenarios: results, observedCallbacks: observations.count,
                               callbacksOnMainThread: observations.filter(\.wasMainThread).count,
                               maximumCallbackNanoseconds: observations.map(\.elapsedNanoseconds).max() ?? 0,
                               emptyFailureObserved: emptyFailure)
    }

    private func board() -> NSPasteboard { NSPasteboard(name: .init("DeskFuse-v2-poc-\(UUID())")) }
    private func require(_ condition: Bool, _ message: String) throws { if !condition { throw ProbeError.failed(message) } }
    private func hash(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }

    private func cachedUnicode() async throws -> String {
        let board = board()
        defer { board.releaseGlobally() }
        let payload = Data("原生剪贴板，不修改当前内容。🌱".utf8)
        let snapshot = try LocalClipboardSnapshot(source: source, bytes: ["public.utf8-plain-text": payload])
        let publication = try NativeClipboardPublication(prepared: PreparedClipboard(offer: snapshot.offer), pasteboard: board)
        let boardName = board.name.rawValue
        async let firstRead = read(boardName, type: "public.utf8-plain-text")
        async let secondRead = read(boardName, type: "public.utf8-plain-text")
        let (first, second) = try await (firstRead, secondRead)
        try require(first.available && first.byteCount == payload.count && first.sha256 == hash(payload), "cross-process cache data mismatch")
        try require(second.sha256 == first.sha256, "second reader saw mutated snapshot")
        let callbacks = publication.provider.renderObservations
        observations += callbacks
        try require(!callbacks.isEmpty && callbacks.allSatisfy { $0.availability == .local }, "provider did not supply cached bytes")
        try require(publication.checkOwnership(), "reading unexpectedly changed ownership")
        return "two concurrent child processes read exact Unicode bytes; provider callbacks=\(callbacks.count); origin marker present=\(board.data(forType: NativeClipboardPublication.originType) != nil)"
    }

    private func missAndRetry() async throws -> String {
        let board = board()
        defer { board.releaseGlobally() }
        let payload = Data(repeating: 65, count: 32_000)
        let snapshot = try LocalClipboardSnapshot(source: source, bytes: ["public.utf8-plain-text": payload])
        let publication = try NativeClipboardPublication(prepared: PreparedClipboard(offer: snapshot.offer), pasteboard: board)
        let result = try await read(board.name.rawValue, type: "public.utf8-plain-text")
        emptyFailure = result.available && result.byteCount == 0
        observations += publication.provider.renderObservations
        try require(!result.available, "AppKit supplied empty/incorrect success instead of nil; adjust publication policy")
        try require(publication.provider.renderObservations.last?.availability == .requiresDownload, "cache miss did not report requiresDownload")
        // Model the explicit download completion by supplying already verified bytes.
        let replacement = try publication.replaceAfterDownload(PreparedClipboard(offer: snapshot.offer, downloaded: snapshot.bytes))
        let retry = try await read(board.name.rawValue, type: "public.utf8-plain-text")
        observations += replacement.provider.renderObservations
        try require(retry.sha256 == hash(payload) && retry.byteCount == payload.count, "explicit local materialization/retry failed")
        return "uncached read returned nil; explicit materialization+generation-checked republish then fresh read returned 32000 exact bytes"
    }

    private func expired() async throws -> String {
        let board = board()
        defer { board.releaseGlobally() }
        let snapshot = try LocalClipboardSnapshot(source: source, bytes: ["public.rtf": Data([1, 2, 3])])
        let publication = try NativeClipboardPublication(prepared: PreparedClipboard(offer: snapshot.offer), pasteboard: board,
                                                         deadlineStart: .now.advanced(by: .seconds(-601)))
        let result = try await read(board.name.rawValue, type: "public.rtf")
        observations += publication.provider.renderObservations
        try require(!result.available && publication.provider.renderObservations.last?.availability == .expired, "expired remote representation was supplied")
        return "expired uncached content returned nil; provider recorded explicit expired state"
    }

    private func offline() async throws -> String {
        let board = board()
        defer { board.releaseGlobally() }
        let payload = Data("already downloaded".utf8)
        let snapshot = try LocalClipboardSnapshot(source: source, bytes: ["public.utf8-plain-text": payload])
        let publication = try NativeClipboardPublication(prepared: PreparedClipboard(offer: snapshot.offer), pasteboard: board,
                                                         deadlineStart: .now.advanced(by: .seconds(-601)))
        publication.provider.invalidate(.sourceUnavailable)
        let result = try await read(board.name.rawValue, type: "public.utf8-plain-text")
        observations += publication.provider.renderObservations
        try require(result.sha256 == hash(payload), "source offline/retention should not delete verified local cache")
        return "verified local cache remained readable after source unavailable and source retention expiry"
    }

    private func ownership() throws -> String {
        let board = board()
        defer { board.releaseGlobally() }
        let snapshot = try LocalClipboardSnapshot(source: source, bytes: ["public.rtf": Data([1, 2, 3])])
        let publication = try NativeClipboardPublication(prepared: PreparedClipboard(offer: snapshot.offer), pasteboard: board)
        board.clearContents()
        board.setString("new user copy", forType: .string)
        do {
            _ = try publication.replaceAfterDownload(PreparedClipboard(offer: snapshot.offer, downloaded: snapshot.bytes))
            throw ProbeError.failed("stale download overwrote new copy")
        } catch ClipboardError.ownershipChanged { }
        try require(board.string(forType: .string) == "new user copy", "new clipboard value was altered")
        return "changeCount fence refused late publication; newer named-pasteboard copy preserved"
    }

    /// Child reads while async main keeps the provider's run loop responsive.
    /// Waiting synchronously on Process here would deadlock provider callbacks.
    private func read(_ boardName: String, type: String) async throws -> ReaderReport {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
        process.arguments = ["--read", boardName, type]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        let watchdog = Task { @MainActor in
            do { try await Task.sleep(for: .seconds(3)) } catch { return }
            if process.isRunning { process.terminate() }
            do { try await Task.sleep(for: .seconds(1)) } catch { return }
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
        }
        defer { watchdog.cancel() }
        let status: Int32 = try await withCheckedThrowingContinuation { continuation in
            process.terminationHandler = { finished in continuation.resume(returning: finished.terminationStatus) }
            do { try process.run() } catch { continuation.resume(throwing: error) }
        }
        let bytes = try pipe.fileHandleForReading.readToEnd() ?? Data()
        try pipe.fileHandleForReading.close()
        try require(status == 0, "reader subprocess failed: \(status)")
        return try JSONDecoder().decode(ReaderReport.self, from: bytes)
    }
}

@main
private struct ClipboardPoC {
    @MainActor static func main() async throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        if CommandLine.arguments.count == 4, CommandLine.arguments[1] == "--read" {
            guard CommandLine.arguments[2].hasPrefix("DeskFuse-v2-poc-") else { exit(2) }
            let board = NSPasteboard(name: .init(CommandLine.arguments[2]))
            let data = board.data(forType: .init(CommandLine.arguments[3]))
            let hash = data.map { SHA256.hash(data: $0).map { String(format: "%02x", $0) }.joined() }
            FileHandle.standardOutput.write(try encoder.encode(ReaderReport(available: data != nil, byteCount: data?.count, sha256: hash)))
            return
        }
        let report = await ClipboardTrial().run()
        FileHandle.standardOutput.write(try encoder.encode(report))
        FileHandle.standardOutput.write(Data([10]))
        if report.scenarios.contains(where: { !$0.passed }) { exit(1) }
    }
}
