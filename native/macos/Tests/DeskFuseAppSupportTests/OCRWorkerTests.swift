import Darwin
import DeskFuseAppSupport
import Foundation
import Testing

private final class OCRTestBundle: NSObject {}
func testOCRWorkerExecutable() -> URL {
    let products = Bundle(for: OCRTestBundle.self).bundleURL.deletingLastPathComponent()
    let candidates = [products.appendingPathComponent("DeskFuseOCRWorker"), URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent().appendingPathComponent("DeskFuseOCRWorker")]
    return candidates.first { FileManager.default.isExecutableFile(atPath: $0.path) } ?? candidates[0]
}

private struct WorkerFixture {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("deskfuse-v2-worker-test-\(UUID())")
    var pidFile: URL { directory.appendingPathComponent("worker.pid") }
    func script(_ body: String) throws -> URL {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let script = directory.appendingPathComponent("worker")
        try Data(("#!/bin/sh\n" + body + "\n").utf8).write(to: script)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
        return script
    }
    func sleepingWorker() throws -> URL { try script("echo $$ > '\(pidFile.path)'\nexec /bin/sleep 5") }
    func pid() throws -> Int32 { try #require(Int32(String(contentsOf: pidFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines))) }
    func remove() { try? FileManager.default.removeItem(at: directory) }
}

@Suite("Disposable OCR worker lifecycle")
struct OCRWorkerTests {
    @Test func realWorkerRejectsInvalidBytesAndMissingComponentIsExplicit() async throws {
        let executable = testOCRWorkerExecutable()
        let client = OCRWorkerClient(executable: executable)
        await #expect(throws: LocalOCRError.invalidImage) { try await client.recognize(Data([1, 2, 3])) }
        let missing = OCRWorkerClient(executable: URL(fileURLWithPath: "/not-a-real-deskfuse-worker"))
        await #expect(throws: LocalOCRError.unavailable) { try await missing.recognize(Data([1])) }
    }
    @Test func timeoutKillsAndReapsWorker() async throws {
        let fixture = WorkerFixture()
        defer { fixture.remove() }
        let client = OCRWorkerClient(executable: try fixture.sleepingWorker(), timeoutMilliseconds: 1000)
        await #expect(throws: LocalOCRError.timeout) { try await client.recognize(Data([1])) }
        #expect(kill(try fixture.pid(), 0) == -1 && errno == ESRCH)
    }
    @Test func cancellationKillsAndReapsActiveWorker() async throws {
        let fixture = WorkerFixture()
        defer { fixture.remove() }
        let client = OCRWorkerClient(executable: try fixture.sleepingWorker())
        let task = Task { try await client.recognize(Data([1])) }
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while !FileManager.default.fileExists(atPath: fixture.pidFile.path), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        let pid = try fixture.pid()
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(kill(pid, 0) == -1 && errno == ESRCH)
    }
    @Test func cancelledBeforeStartDoesNotLaunch() async throws {
        let fixture = WorkerFixture()
        defer { fixture.remove() }
        let client = OCRWorkerClient(executable: try fixture.sleepingWorker())
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await client.recognize(Data([1]))
        }
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(!FileManager.default.fileExists(atPath: fixture.pidFile.path))
    }
    @Test(arguments: ["empty", "oversized", "wrong-version", "failure"])
    func invalidOutputNeverBecomesText(_ kind: String) async throws {
        let fixture = WorkerFixture()
        defer { fixture.remove() }
        let body: String
        switch kind {
        case "empty": body = "exit 0"
        case "oversized": body = "exec /usr/bin/yes 1234567890"
        case "wrong-version": body = "printf '%s' '{\"version\":2,\"text\":\"unsafe\",\"truncated\":false,\"error\":null,\"residentBytes\":1,\"physicalFootprintBytes\":1}'"
        default: body = "exit 4"
        }
        let client = OCRWorkerClient(executable: try fixture.script(body), timeoutMilliseconds: 1000)
        await #expect(throws: (any Error).self) { try await client.recognize(Data([1])) }
    }
}
