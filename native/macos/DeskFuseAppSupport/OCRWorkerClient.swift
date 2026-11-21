import Darwin
import DeskFuseCore
import Foundation

public enum LocalOCRError: Error, Equatable, Sendable {
    case unsupported, invalidImage, imageTooLarge, busy, unavailable, timeout, invalidReply, workerFailed
}

public struct OCRWorkerMeasurement: Codable, Sendable {
    public let processID: Int32
    public let residentBytes: UInt64
    public let physicalFootprintBytes: UInt64
    public let elapsedMilliseconds: Int64
    public let reaped: Bool
}

public struct OCRWorkerResult: Sendable {
    public let text: String
    public let truncated: Bool
    public let measurement: OCRWorkerMeasurement
}

/// One child, one request, then reap. The only data input is a bounded anonymous
/// pipe; no temporary image file, caller path, network address, identity or DB.
public actor OCRWorkerClient {
    public static var bundledExecutable: URL { Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/DeskFuseOCRWorker") }
    private let executable: URL
    private let timeoutMilliseconds: Int
    public init(executable: URL, timeoutMilliseconds: Int = 30_000) {
        self.executable = executable; self.timeoutMilliseconds = timeoutMilliseconds
    }
    public func recognize(_ bytes: Data) async throws -> OCRWorkerResult {
        guard !bytes.isEmpty, bytes.count <= PreparedClipboard.maximumCacheBytes else { throw LocalOCRError.invalidImage }
        try Task.checkCancellation()
        let operation = WorkerOperation(executable: executable, timeoutMilliseconds: timeoutMilliseconds)
        return try await withTaskCancellationHandler {
            try await operation.run(bytes)
        } onCancel: { operation.cancel() }
    }
}

/// Process/pipe state is synchronized by lock; blocking IO stays on @concurrent
/// while cancellation/watchdog can terminate the child and unblock both pipes.
private final class WorkerOperation: @unchecked Sendable {
    private let executable: URL
    private let timeoutMilliseconds: Int
    private let lock = NSLock()
    private var process: Process?
    private var cancelled = false
    private var timedOut = false
    init(executable: URL, timeoutMilliseconds: Int) { self.executable = executable; self.timeoutMilliseconds = timeoutMilliseconds }

    func cancel() { terminate(timeout: false) }
    private func terminate(timeout: Bool) {
        lock.withLock {
            if timeout { timedOut = true } else { cancelled = true }
            if let process, process.isRunning {
                // The child is disposable; SIGKILL makes timeout/cancellation
                // independent of Vision's synchronous perform/termination state.
                kill(process.processIdentifier, SIGKILL)
            }
        }
    }

    @concurrent func run(_ image: Data) async throws -> OCRWorkerResult {
        let started = ContinuousClock.now
        let child = Process()
        child.executableURL = executable
        child.arguments = []
        child.qualityOfService = .utility
        child.environment = ["PATH": "/usr/bin:/bin", "HOME": NSHomeDirectory(), "TMPDIR": FileManager.default.temporaryDirectory.path]
        let input = Pipe()
        let output = Pipe()
        guard fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1) != -1 else { throw LocalOCRError.workerFailed }
        child.standardInput = input
        child.standardOutput = output
        child.standardError = FileHandle.nullDevice // Never forward framework output or image content into diagnostics.
        try lock.withLock {
            guard !cancelled else { throw CancellationError() }
            guard executable.isFileURL, FileManager.default.isExecutableFile(atPath: executable.path) else { throw LocalOCRError.unavailable }
            do { try child.run() } catch { throw LocalOCRError.unavailable }
            process = child
        }
        let pid = child.processIdentifier
        let watchdog = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
        watchdog.schedule(deadline: .now() + .milliseconds(max(1, min(timeoutMilliseconds, 60_000))))
        watchdog.setEventHandler { [weak self] in self?.terminate(timeout: true) }
        watchdog.resume()
        defer {
            watchdog.cancel()
            lock.withLock {
                if child.isRunning { kill(pid, SIGKILL) }
                process = nil
            }
            child.waitUntilExit()
            try? input.fileHandleForWriting.close()
            try? output.fileHandleForReading.close()
        }
        do {
            let length = UInt32(image.count)
            try input.fileHandleForWriting.write(contentsOf: Data((0..<4).map { UInt8(truncatingIfNeeded: length >> ($0 * 8)) }))
            try input.fileHandleForWriting.write(contentsOf: image)
            try input.fileHandleForWriting.close()
            var reply = Data()
            let maximumReply = 512 * 1024 // JSON control-character escapes can expand 64KiB text up to 6x.
            while let part = try output.fileHandleForReading.read(upToCount: 16 * 1024), !part.isEmpty {
                guard reply.count + part.count <= maximumReply else { throw LocalOCRError.invalidReply }
                reply.append(part)
            }
            child.waitUntilExit()
            try checkTermination()
            struct Reply: Decodable {
                let version: Int
                let text: String?
                let truncated: Bool
                let error: String?
                let residentBytes: UInt64
                let physicalFootprintBytes: UInt64
            }
            guard let decoded = try? JSONDecoder().decode(Reply.self, from: reply), decoded.version == 1 else { throw LocalOCRError.invalidReply }
            if decoded.error == "imageTooLarge" { throw LocalOCRError.imageTooLarge }
            if decoded.error == "invalidImage" { throw LocalOCRError.invalidImage }
            guard decoded.error == nil, child.terminationReason == .exit, child.terminationStatus == 0,
                  let text = decoded.text, text.utf8.count <= HistoryRecognizedText.maximumUTF8Bytes else { throw LocalOCRError.workerFailed }
            let elapsed = started.duration(to: .now).components
            return OCRWorkerResult(text: text, truncated: decoded.truncated,
                                   measurement: OCRWorkerMeasurement(processID: pid, residentBytes: decoded.residentBytes,
                                                                     physicalFootprintBytes: decoded.physicalFootprintBytes,
                                                                     elapsedMilliseconds: elapsed.seconds * 1000 + elapsed.attoseconds / 1_000_000_000_000_000,
                                                                     reaped: !child.isRunning))
        } catch {
            try checkTermination()
            if let typed = error as? LocalOCRError { throw typed }
            throw LocalOCRError.workerFailed
        }
    }
    private func checkTermination() throws {
        try lock.withLock {
            if cancelled { throw CancellationError() }
            if timedOut { throw LocalOCRError.timeout }
        }
    }
}
