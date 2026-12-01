import Darwin
import DeskFuseCore
import Foundation

public enum LocalOCRError: Error, Equatable, Sendable {
    case unsupported, invalidImage, imageTooLarge, busy, unavailable, timeout, invalidReply, workerFailed, recognitionFailed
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

public struct OCRWorkerAttempt: Codable, Sendable {
    public let processID: Int32?
    public let phase: String
    public let outcome: String
    public let elapsedMilliseconds: Int64
    public let requestedImageBytes: Int
    public let receivedReplyBytes: Int
    public let terminationReason: String?
    public let terminationStatus: Int32?
    public let ioErrorDomain: String?
    public let ioErrorCode: Int?
    public let workerErrorDomain: String?
    public let workerErrorCode: Int?
    public let reaped: Bool
}

/// One child, one request, then reap. The only data input is a bounded anonymous
/// pipe; no temporary image file, caller path, network address, identity or DB.
public actor OCRWorkerClient {
    public static var bundledExecutable: URL { Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/DeskFuseOCRWorker") }

    /// Resolves the signed helper inside `.app` bundles first, falling back to
    /// sibling build products for unbundled development and test runs.
    public static func resolveExecutable(near reference: URL = OCRWorkerClient.bundledExecutable) -> URL {
        var candidates = [
            bundledExecutable,
            reference.deletingLastPathComponent().appendingPathComponent("DeskFuseOCRWorker"),
        ]
        var directory = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent()
        for _ in 0..<4 {
            candidates.append(directory.appendingPathComponent("DeskFuseOCRWorker"))
            directory.deleteLastPathComponent()
        }
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0.path) } ?? candidates[0]
    }
    private let executable: URL
    private let timeoutMilliseconds: Int
    private var activeOperation: WorkerOperation?
    private var activeTask: Task<OCRWorkerResult, any Error>?
    private var attempts: [OCRWorkerAttempt] = []
    private var closed = false
    public init(executable: URL, timeoutMilliseconds: Int = 30_000) {
        self.executable = executable; self.timeoutMilliseconds = timeoutMilliseconds
    }
    public func recognize(_ bytes: Data) async throws -> OCRWorkerResult {
        guard !closed else { throw LocalOCRError.unavailable }
        guard activeOperation == nil else { throw LocalOCRError.busy }
        guard !bytes.isEmpty, bytes.count <= MaterializedClipboard.maximumBytes else { throw LocalOCRError.invalidImage }
        try Task.checkCancellation()
        let operation = WorkerOperation(executable: executable, timeoutMilliseconds: timeoutMilliseconds)
        // This operation's lifetime includes shutdown/cancellation, so close()
        // needs the same completion handle instead of polling a caller's task.
        let task = Task { try await operation.run(bytes) }
        activeOperation = operation
        activeTask = task
        defer { finish(operation) }
        let result = try await withTaskCancellationHandler {
            try await task.value
        } onCancel: { operation.cancel(); task.cancel() }
        guard !closed else { throw CancellationError() }
        return result
    }
    public func diagnostics() -> [OCRWorkerAttempt] { attempts }
    /// Does not return until the active call has killed/reaped its child and
    /// published a terminal attempt. A session must await this before DB close.
    public func close() async {
        closed = true
        guard let operation = activeOperation, let task = activeTask else { return }
        operation.cancel()
        _ = try? await task.value
        finish(operation)
    }
    private func finish(_ operation: WorkerOperation) {
        guard activeOperation === operation else { return }
        if let attempt = operation.attempt {
            if attempts.count == 32 { attempts.removeFirst() }
            attempts.append(attempt)
        }
        activeOperation = nil
        activeTask = nil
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
    private var terminalAttempt: OCRWorkerAttempt?
    private var currentPhase = "launch"
    private var interruptionPhase: String?
    var attempt: OCRWorkerAttempt? { lock.withLock { terminalAttempt } }
    init(executable: URL, timeoutMilliseconds: Int) { self.executable = executable; self.timeoutMilliseconds = timeoutMilliseconds }

    func cancel() { terminate(timeout: false) }
    private func terminate(timeout: Bool) {
        lock.withLock {
            if interruptionPhase == nil { interruptionPhase = currentPhase }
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
        var phase = "launch"
        var outcome = "failed"
        var replyBytes = 0
        var ioErrorDomain: String?
        var ioErrorCode: Int?
        var workerErrorDomain: String?
        var workerErrorCode: Int?
        var launched = false
        var watchdog: (any DispatchSourceTimer)?
        defer {
            watchdog?.cancel()
            lock.withLock {
                if launched, child.isRunning { kill(child.processIdentifier, SIGKILL) }
            }
            if launched { child.waitUntilExit() }
            let elapsed = started.duration(to: .now).components
            let stoppedAt = lock.withLock { interruptionPhase ?? phase }
            let attempt = OCRWorkerAttempt(processID: launched ? child.processIdentifier : nil, phase: stoppedAt, outcome: outcome,
                                           elapsedMilliseconds: elapsed.seconds * 1000 + elapsed.attoseconds / 1_000_000_000_000_000,
                                           requestedImageBytes: image.count, receivedReplyBytes: replyBytes,
                                           terminationReason: launched ? (child.terminationReason == .exit ? "exit" : "signal") : nil,
                                           terminationStatus: launched ? child.terminationStatus : nil,
                                           ioErrorDomain: ioErrorDomain, ioErrorCode: ioErrorCode,
                                           workerErrorDomain: workerErrorDomain, workerErrorCode: workerErrorCode,
                                           reaped: launched && !child.isRunning)
            lock.withLock { process = nil; terminalAttempt = attempt }
        }
        child.executableURL = executable
        child.arguments = []
        child.qualityOfService = .utility
        child.environment = ["PATH": "/usr/bin:/bin", "HOME": NSHomeDirectory(), "TMPDIR": FileManager.default.temporaryDirectory.path]
        let input = Pipe()
        let output = Pipe()
        defer {
            try? input.fileHandleForWriting.close()
            try? output.fileHandleForReading.close()
        }
        child.standardInput = input
        child.standardOutput = output
        child.standardError = FileHandle.nullDevice // Never forward framework output or image content into diagnostics.
        do {
            guard fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1) != -1 else { throw LocalOCRError.workerFailed }
            try lock.withLock {
                guard !cancelled else { throw CancellationError() }
                guard executable.isFileURL, FileManager.default.isExecutableFile(atPath: executable.path) else { throw LocalOCRError.unavailable }
                do { try child.run() } catch {
                    let native = error as NSError
                    ioErrorDomain = native.domain; ioErrorCode = native.code
                    throw LocalOCRError.unavailable
                }
                launched = true
                process = child
            }
            // Explicitly release unused parent ends, including early child exit
            // while a maximum-size image is being written.
            try? input.fileHandleForReading.close()
            try? output.fileHandleForWriting.close()
            let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
            timer.schedule(deadline: .now() + .milliseconds(max(1, min(timeoutMilliseconds, 60_000))))
            timer.setEventHandler { [weak self] in self?.terminate(timeout: true) }
            timer.resume()
            watchdog = timer
            phase = "send-image"
            setPhase(phase)
            let length = UInt32(image.count)
            try input.fileHandleForWriting.write(contentsOf: Data((0..<4).map { UInt8(truncatingIfNeeded: length >> ($0 * 8)) }))
            try input.fileHandleForWriting.write(contentsOf: image)
            try input.fileHandleForWriting.close()
            phase = "read-reply"
            setPhase(phase)
            var reply = Data()
            let maximumReply = 512 * 1024 // JSON control-character escapes can expand 64KiB text up to 6x.
            while let part = try output.fileHandleForReading.read(upToCount: 16 * 1024), !part.isEmpty {
                replyBytes += part.count
                guard reply.count + part.count <= maximumReply else { throw LocalOCRError.invalidReply }
                reply.append(part)
            }
            phase = "wait-exit"
            setPhase(phase)
            child.waitUntilExit()
            try checkTermination()
            if child.terminationReason == .exit, child.terminationStatus == 124 {
                outcome = "worker-watchdog"
                throw LocalOCRError.timeout
            }
            phase = "validate-reply"
            setPhase(phase)
            struct Reply: Decodable {
                let version: Int
                let text: String?
                let truncated: Bool
                let error: String?
                let residentBytes: UInt64
                let physicalFootprintBytes: UInt64
                let errorDomain: String?
                let errorCode: Int?
            }
            guard let decoded = try? JSONDecoder().decode(Reply.self, from: reply), decoded.version == 1 else { throw LocalOCRError.invalidReply }
            if let domain = decoded.errorDomain {
                let safe = domain.utf8.count <= 128 && domain.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || ".-_".contains($0)) }
                let known = domain.hasPrefix("com.apple.") || ["VNErrorDomain", "NSCocoaErrorDomain", "NSOSStatusErrorDomain", "NSPOSIXErrorDomain", "NSMachErrorDomain"].contains(domain)
                workerErrorDomain = safe && known ? domain : "other"
                workerErrorCode = decoded.errorCode
            }
            if decoded.error == "imageTooLarge" { throw LocalOCRError.imageTooLarge }
            if decoded.error == "invalidImage" { throw LocalOCRError.invalidImage }
            if decoded.error == "recognitionFailed" { throw LocalOCRError.recognitionFailed }
            guard decoded.error == nil, child.terminationReason == .exit, child.terminationStatus == 0,
                  let text = decoded.text, text.utf8.count <= HistoryRecognizedText.maximumUTF8Bytes else { throw LocalOCRError.workerFailed }
            let elapsed = started.duration(to: .now).components
            outcome = "completed"
            return OCRWorkerResult(text: text, truncated: decoded.truncated,
                                   measurement: OCRWorkerMeasurement(processID: child.processIdentifier, residentBytes: decoded.residentBytes,
                                                                     physicalFootprintBytes: decoded.physicalFootprintBytes,
                                                                     elapsedMilliseconds: elapsed.seconds * 1000 + elapsed.attoseconds / 1_000_000_000_000_000,
                                                                     reaped: !child.isRunning))
        } catch {
            let reported: any Error
            do {
                try checkTermination()
                reported = error
            } catch { reported = error }
            if reported is CancellationError { outcome = "cancelled"; throw CancellationError() }
            if let typed = reported as? LocalOCRError {
                if outcome != "worker-watchdog" { outcome = typed == .timeout ? "parent-watchdog" : typed.rawDiagnostic }
                throw typed
            }
            let native = reported as NSError
            ioErrorDomain = native.domain; ioErrorCode = native.code
            outcome = "io-failed"
            throw LocalOCRError.workerFailed
        }
    }
    private func checkTermination() throws {
        try lock.withLock {
            if cancelled { throw CancellationError() }
            if timedOut { throw LocalOCRError.timeout }
        }
    }
    private func setPhase(_ phase: String) { lock.withLock { currentPhase = phase } }
}

private extension LocalOCRError {
    var rawDiagnostic: String {
        switch self {
        case .unsupported: "unsupported"
        case .invalidImage: "invalid-image"
        case .imageTooLarge: "image-too-large"
        case .busy: "busy"
        case .unavailable: "unavailable"
        case .timeout: "timeout"
        case .invalidReply: "invalid-reply"
        case .workerFailed: "worker-failed"
        case .recognitionFailed: "recognition-failed"
        }
    }
}
