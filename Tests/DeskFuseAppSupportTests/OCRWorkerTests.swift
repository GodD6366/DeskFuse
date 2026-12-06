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

struct WorkerFixture {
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
    /// The shell creates the pid file before writing to it, so wait for a parsable pid, not the file.
    func waitForPID() async throws -> Int32 {
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while ContinuousClock.now < deadline {
            if let pid = try? String(contentsOf: pidFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
               let value = Int32(pid) { return value }
            try await Task.sleep(for: .milliseconds(10))
        }
        return try pid()
    }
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
        let failedLaunch = try #require(await missing.diagnostics().last)
        #expect(failedLaunch.processID == nil && !failedLaunch.reaped && failedLaunch.outcome == "unavailable")
    }
    @Test func timeoutKillsAndReapsWorker() async throws {
        let fixture = WorkerFixture()
        defer { fixture.remove() }
        let client = OCRWorkerClient(executable: try fixture.sleepingWorker(), timeoutMilliseconds: 1000)
        await #expect(throws: LocalOCRError.timeout) { try await client.recognize(Data([1])) }
        #expect(kill(try fixture.pid(), 0) == -1 && errno == ESRCH)
        let attempt = try #require(await client.diagnostics().last)
        #expect(attempt.reaped && attempt.outcome == "parent-watchdog")
        #expect(attempt.phase == "read-reply" && attempt.terminationReason == "signal" && attempt.terminationStatus == SIGKILL)
    }
    @Test func cancellationKillsAndReapsActiveWorker() async throws {
        let fixture = WorkerFixture()
        defer { fixture.remove() }
        let client = OCRWorkerClient(executable: try fixture.sleepingWorker())
        let task = Task { try await client.recognize(Data([1])) }
        let pid = try await fixture.waitForPID()
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(kill(pid, 0) == -1 && errno == ESRCH)
        #expect(await client.diagnostics().last?.outcome == "cancelled")
    }
    @Test func closeRejectsNewWorkAndWaitsForActiveProcessReaping() async throws {
        let fixture = WorkerFixture()
        defer { fixture.remove() }
        let client = OCRWorkerClient(executable: try fixture.sleepingWorker())
        let task = Task { try await client.recognize(Data([1])) }
        let pid = try await fixture.waitForPID()
        await #expect(throws: LocalOCRError.busy) { try await client.recognize(Data([2])) }
        let closing = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            await client.close()
        }
        await closing.value
        let attempt = try #require(await client.diagnostics().last)
        #expect(attempt.processID == pid && attempt.reaped && attempt.outcome == "cancelled")
        #expect(kill(pid, 0) == -1 && errno == ESRCH)
        await #expect(throws: CancellationError.self) { try await task.value }
        await #expect(throws: LocalOCRError.unavailable) { try await client.recognize(Data([3])) }
        await client.close()
    }
    @Test func maximumInputWithEarlyWorkerExitDoesNotDeadlockOrSignalParent() async throws {
        let fixture = WorkerFixture()
        defer { fixture.remove() }
        let client = OCRWorkerClient(executable: try fixture.script("exit 4"), timeoutMilliseconds: 1000)
        await #expect(throws: LocalOCRError.workerFailed) { try await client.recognize(Data(repeating: 42, count: 8 * 1024 * 1024)) }
        let attempt = try #require(await client.diagnostics().last)
        #expect(attempt.reaped && attempt.requestedImageBytes == 8 * 1024 * 1024)
        #expect(attempt.phase == "send-image" && attempt.terminationReason == "exit" && attempt.terminationStatus == 4)
    }
    @Test func childWatchdogExitIsDistinctFromMalformedReplyAndParentWatchdog() async throws {
        let fixture = WorkerFixture()
        defer { fixture.remove() }
        let client = OCRWorkerClient(executable: try fixture.script("/bin/cat > /dev/null\nexit 124"), timeoutMilliseconds: 1000)
        await #expect(throws: LocalOCRError.timeout) { try await client.recognize(Data([1])) }
        let attempt = try #require(await client.diagnostics().last)
        #expect(attempt.reaped && attempt.outcome == "worker-watchdog" && attempt.terminationStatus == 124)
    }
    @Test func frameworkFailureKeepsSafeCodeWithoutMislabelingItAsInvalidImage() async throws {
        let fixture = WorkerFixture()
        defer { fixture.remove() }
        let body = #"""
        /bin/cat > /dev/null
        printf '%s' '{"version":1,"text":"must-not-enter-diagnostics","truncated":false,"error":"recognitionFailed","residentBytes":1,"physicalFootprintBytes":1,"errorDomain":"com.apple.Vision","errorCode":9}'
        exit 1
        """#
        let client = OCRWorkerClient(executable: try fixture.script(body))
        await #expect(throws: LocalOCRError.recognitionFailed) { try await client.recognize(Data([1])) }
        let attempt = try #require(await client.diagnostics().last)
        #expect(attempt.outcome == "recognition-failed" && attempt.workerErrorDomain == "com.apple.Vision" && attempt.workerErrorCode == 9)
        #expect(attempt.reaped && attempt.terminationStatus == 1)
        let diagnostics = String(decoding: try JSONEncoder().encode(attempt), as: UTF8.self)
        #expect(!diagnostics.contains("must-not-enter-diagnostics"))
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
        let attempts = await client.diagnostics()
        #expect(attempts.count == 1 && attempts[0].reaped)
        let diagnostics = String(decoding: try JSONEncoder().encode(attempts), as: UTF8.self)
        #expect(!diagnostics.contains("unsafe") && !diagnostics.contains(fixture.directory.path))
    }
}
