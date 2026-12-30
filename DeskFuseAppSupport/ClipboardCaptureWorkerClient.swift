import CryptoKit
import Darwin
import DeskFuseCore
import Foundation

public enum ClipboardCaptureWorkerError: Error, Equatable, Sendable {
    case unavailable, busy, invalidReply, workerFailed
}

public struct ClipboardCaptureAttempt: Codable, Sendable {
    public let processID: Int32?
    public let phase: String
    public let outcome: String
    public let elapsedMilliseconds: Int64
    public let budgetBytes: Int
    public let receivedReplyBytes: Int
    public let capturedBytes: Int
    public let changeCount: Int?
    public let terminationReason: String?
    public let terminationStatus: Int32?
    public let reaped: Bool
}

public enum WorkflowClipboardContent: Equatable, Sendable {
    case text(String)
    case image(Data, type: String)
    case files([URL])
}

public struct WorkflowClipboardSnapshot: Equatable, Sendable {
    public let generation: Int
    public let descriptor: WorkflowAutomationInput
    public let content: WorkflowClipboardContent
    public let isOwnPublication: Bool

    public init(
        generation: Int,
        descriptor: WorkflowAutomationInput,
        content: WorkflowClipboardContent,
        isOwnPublication: Bool
    ) {
        self.generation = generation
        self.descriptor = descriptor
        self.content = content
        self.isOwnPublication = isOwnPublication
    }
}

public struct ClipboardMarkerSnapshot: Equatable, Sendable {
    public let generation: Int
    public let values: [String: Data]

    public init(generation: Int, values: [String: Data]) {
        self.generation = generation
        self.values = values
    }
}

public struct ClipboardReferenceSnapshot: Equatable, Sendable {
    public let generation: Int
    public let fileURLs: [URL]

    public init(generation: Int, fileURLs: [URL]) {
        self.generation = generation
        self.fileURLs = fileURLs
    }
}

/// One child process per capture, one request, then reap. The pasteboard read
/// that can block on another application's data provider never runs in the app
/// process; a hard parent deadline kills and reaps the child. Payload bytes
/// travel through a private temporary directory (never stdout) and are fully
/// length/hash checked after the child has exited.
public actor ClipboardCaptureWorkerClient {
    public static var bundledExecutable: URL {
        Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/DeskFuseClipboardWorker")
    }

    /// The app always uses the signed helper inside its own bundle. Unbundled
    /// development runs (and `swift test`, which builds executable products but
    /// not the app bundle) resolve the same binary from their build products.
    /// A missing helper is still an explicit failure; there is no in-process
    /// fallback for the capture path.
    public static func resolveExecutable(near reference: URL) -> URL {
        var candidates = [
            bundledExecutable,
            reference.deletingLastPathComponent().appendingPathComponent("DeskFuseClipboardWorker"),
        ]
        var directory = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent()
        for _ in 0..<4 {
            candidates.append(directory.appendingPathComponent("DeskFuseClipboardWorker"))
            directory.deleteLastPathComponent()
        }
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0.path) } ?? candidates[0]
    }

    private let executable: URL
    private let timeoutMilliseconds: Int
    private var activeOperation: CaptureOperation?
    private var activeTask: Task<CapturePayload, any Error>?
    private var attempts: [ClipboardCaptureAttempt] = []
    private var closed = false

    public init(executable: URL = ClipboardCaptureWorkerClient.bundledExecutable, timeoutMilliseconds: Int = 5_000) {
        self.executable = executable
        self.timeoutMilliseconds = max(ClipboardCaptureWire.minimumDeadlineMilliseconds,
                                      min(timeoutMilliseconds, ClipboardCaptureWire.maximumDeadlineMilliseconds))
    }

    /// `expectedChangeCount` is optional because the existing session API does
    /// not sample the pasteboard; the worker always verifies the generation
    /// before and after its own reads.
    public func capture(name: String, source: DeviceID, expectedChangeCount: Int? = nil,
                        maximumBytes: Int = MaterializedClipboard.maximumBytes, sourceAppID: String? = nil,
                        allowSensitive: Bool = false) async throws -> MaterializedClipboard {
        let payload = try await perform(
            mode: .history,
            name: name,
            expectedChangeCount: expectedChangeCount,
            maximumBytes: maximumBytes,
            allowOwnPublication: false,
            allowSensitive: allowSensitive,
            sourceAppID: sourceAppID
        )
        do {
            return try MaterializedClipboard(source: source, bytes: payload.payloads, concealed: payload.isSensitive)
        } catch let error as ClipboardError {
            throw error
        } catch {
            throw ClipboardCaptureWorkerError.workerFailed
        }
    }

    /// Workflow capture uses the same disposable worker but accepts one pasteboard
    /// item with a bounded file URL list. File URLs are only parsed; no selected
    /// file is opened here or in the worker.
    public func captureWorkflow(
        name: String,
        allowOwnPublication: Bool,
        expectedChangeCount: Int? = nil,
        maximumBytes: Int = MaterializedClipboard.maximumBytes
    ) async throws -> WorkflowClipboardSnapshot {
        let payload = try await perform(
            mode: .workflow,
            name: name,
            expectedChangeCount: expectedChangeCount,
            maximumBytes: maximumBytes,
            allowOwnPublication: allowOwnPublication
        )
        return try Self.workflowSnapshot(from: payload)
    }

    /// Reads only DeskFuse's origin and file-reference markers. No text, image
    /// or referenced file content is read, so retention and startup recovery
    /// never depend on a content provider just to learn what we published.
    public func readMarkers(name: String) async throws -> ClipboardMarkerSnapshot {
        let payload = try await perform(
            mode: .markers,
            name: name,
            expectedChangeCount: nil,
            maximumBytes: MaterializedClipboard.maximumBytes,
            allowOwnPublication: true
        )
        return ClipboardMarkerSnapshot(generation: payload.changeCount, values: payload.markers)
    }

    /// Reads a bounded file URL list without materializing text or images and
    /// without opening the referenced files. A worker failure is propagated so
    /// callers can protect retained results instead of treating it as empty.
    public func readFileReferences(
        name: String,
        expectedChangeCount: Int? = nil,
        allowOwnPublication: Bool = true,
        sourceAppID: String? = nil
    ) async throws -> ClipboardReferenceSnapshot {
        let payload = try await perform(
            mode: .references,
            name: name,
            expectedChangeCount: expectedChangeCount,
            maximumBytes: MaterializedClipboard.maximumBytes,
            allowOwnPublication: allowOwnPublication, sourceAppID: sourceAppID
        )
        return ClipboardReferenceSnapshot(generation: payload.changeCount, fileURLs: payload.fileURLs)
    }

    private func perform(
        mode: ClipboardCaptureMode,
        name: String,
        expectedChangeCount: Int?,
        maximumBytes: Int,
        allowOwnPublication: Bool,
        allowSensitive: Bool = false,
        sourceAppID: String? = nil
    ) async throws -> CapturePayload {
        guard !closed else { throw ClipboardCaptureWorkerError.unavailable }
        guard activeOperation == nil else { throw ClipboardCaptureWorkerError.busy }
        guard !name.isEmpty, name.utf8.count <= ClipboardCaptureWire.maximumPasteboardNameBytes,
              !name.contains("\0") else { throw ClipboardCaptureError.unsupported }
        guard maximumBytes > 0, maximumBytes <= MaterializedClipboard.maximumBytes else {
            throw ClipboardCaptureError.tooLarge
        }
        guard (expectedChangeCount ?? 0) >= 0 else { throw ClipboardCaptureError.changedDuringRead }
        try Task.checkCancellation()
        let operation = CaptureOperation(executable: executable, timeoutMilliseconds: timeoutMilliseconds,
                                         pasteboardName: name, expectedChangeCount: expectedChangeCount,
                                         maximumBytes: maximumBytes, mode: mode,
                                         allowOwnPublication: allowOwnPublication,
                                         allowSensitive: allowSensitive, sourceAppID: sourceAppID)
        // Shutdown needs the same completion handle; it must not poll the
        // caller's task to learn whether the child was reaped.
        let task = Task { try await operation.run() }
        activeOperation = operation
        activeTask = task
        defer { finish(operation) }
        let payload = try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            operation.cancel()
            task.cancel()
        }
        guard !closed else { throw CancellationError() }
        return payload
    }

    public func diagnostics() -> [ClipboardCaptureAttempt] { attempts }

    /// Does not return until the active capture has killed/reaped its child and
    /// removed the temporary directory. A session must await this before it
    /// closes the history database.
    public func close() async {
        closed = true
        guard let operation = activeOperation, let task = activeTask else { return }
        operation.cancel()
        _ = try? await task.value
        finish(operation)
    }

    private func finish(_ operation: CaptureOperation) {
        guard activeOperation === operation else { return }
        if let attempt = operation.attempt {
            if attempts.count == 32 { attempts.removeFirst() }
            attempts.append(attempt)
        }
        activeOperation = nil
        activeTask = nil
    }
}

private struct CapturePayload: Sendable {
    let changeCount: Int
    let payloads: [String: Data]
    let fileURLs: [URL]
    let fileByteCount: Int
    let markers: [String: Data]
    let isOwnPublication: Bool
    let isSensitive: Bool
}

private extension ClipboardCaptureWorkerClient {
    static func workflowSnapshot(from payload: CapturePayload) throws -> WorkflowClipboardSnapshot {
        if !payload.fileURLs.isEmpty {
            let identity = payload.fileURLs
                .prefix(WorkflowLimits.maximumFileEntries)
                .map(\.standardizedFileURL.absoluteString)
                .joined(separator: "\n")
                .data(using: .utf8) ?? Data()
            let digest = identity.count <= WorkflowAutomationLimits.maximumDigestBytes
                ? WorkflowAutomationDigest.sha256Hex(identity)
                : nil
            return WorkflowClipboardSnapshot(
                generation: payload.changeCount,
                descriptor: WorkflowAutomationInput(
                    contentType: .files,
                    byteCount: payload.fileByteCount,
                    digest: digest,
                    isImageOnly: WorkflowAutomationInput.areAllImageFiles(payload.fileURLs)
                ),
                content: .files(payload.fileURLs),
                isOwnPublication: payload.isOwnPublication
            )
        }
        if let data = payload.payloads["public.utf8-plain-text"] {
            guard !data.isEmpty else { throw ClipboardCaptureError.empty }
            guard let text = String(data: data, encoding: .utf8) else {
                throw ClipboardCaptureError.unsupported
            }
            let digest = data.count <= WorkflowAutomationLimits.maximumDigestBytes
                ? WorkflowAutomationDigest.sha256Hex(data)
                : nil
            return WorkflowClipboardSnapshot(
                generation: payload.changeCount,
                descriptor: WorkflowAutomationInput(
                    contentType: .text,
                    byteCount: data.count,
                    digest: digest
                ),
                content: .text(text),
                isOwnPublication: payload.isOwnPublication
            )
        }
        for type in ["public.png", "public.tiff"] {
            guard let data = payload.payloads[type] else { continue }
            let digest = data.count <= WorkflowAutomationLimits.maximumDigestBytes
                ? WorkflowAutomationDigest.sha256Hex(data)
                : nil
            return WorkflowClipboardSnapshot(
                generation: payload.changeCount,
                descriptor: WorkflowAutomationInput(
                    contentType: .image,
                    byteCount: data.count,
                    digest: digest
                ),
                content: .image(data, type: type),
                isOwnPublication: payload.isOwnPublication
            )
        }
        throw ClipboardCaptureWorkerError.invalidReply
    }
}

/// Process/pipe state is synchronized by a lock; blocking launch, pipe and file
/// IO run on @concurrent while cancellation/watchdog can terminate the child and
/// unblock both pipes.
private final class CaptureOperation: @unchecked Sendable {
    private let executable: URL
    private let timeoutMilliseconds: Int
    private let pasteboardName: String
    private let expectedChangeCount: Int?
    private let maximumBytes: Int
    private let mode: ClipboardCaptureMode
    private let allowOwnPublication: Bool
    private let allowSensitive: Bool
    private let sourceAppID: String?
    private let lock = NSLock()
    private var process: Process?
    private var cancelled = false
    private var timedOut = false
    private var watchdogArmed = true
    private var terminalAttempt: ClipboardCaptureAttempt?
    private var currentPhase = "prepare"
    private var interruptionPhase: String?
    var attempt: ClipboardCaptureAttempt? { lock.withLock { terminalAttempt } }

    init(executable: URL, timeoutMilliseconds: Int, pasteboardName: String,
         expectedChangeCount: Int?, maximumBytes: Int, mode: ClipboardCaptureMode,
         allowOwnPublication: Bool, allowSensitive: Bool = false, sourceAppID: String?) {
        self.sourceAppID = sourceAppID
        self.executable = executable
        self.timeoutMilliseconds = timeoutMilliseconds
        self.pasteboardName = pasteboardName
        self.expectedChangeCount = expectedChangeCount
        self.maximumBytes = maximumBytes
        self.mode = mode
        self.allowOwnPublication = allowOwnPublication
        self.allowSensitive = allowSensitive
    }

    func cancel() { terminate(timeout: false) }

    private func terminate(timeout: Bool) {
        lock.withLock {
            if timeout, !watchdogArmed { return }
            if interruptionPhase == nil { interruptionPhase = currentPhase }
            if timeout { timedOut = true } else { cancelled = true }
            if let process, process.isRunning {
                // The child is disposable; SIGKILL makes the deadline
                // independent of a provider call that cannot be interrupted.
                kill(process.processIdentifier, SIGKILL)
            }
        }
    }

    @concurrent func run() async throws -> CapturePayload {
        let started = ContinuousClock.now
        var phase = "prepare"
        var outcome = "failed"
        var replyBytes = 0
        var capturedBytes = 0
        var changeCount: Int?
        var launched = false
        var childPID: Int32?
        var timer: (any DispatchSourceTimer)?
        var directory: URL?
        let child = Process()
        defer {
            timer?.cancel()
            if launched {
                lock.withLock {
                    if child.isRunning { kill(child.processIdentifier, SIGKILL) }
                }
                child.waitUntilExit()
            }
            if let directory { try? FileManager.default.removeItem(at: directory) }
            let elapsed = started.duration(to: .now).components
            let stoppedAt = lock.withLock { interruptionPhase ?? phase }
            let attempt = ClipboardCaptureAttempt(
                processID: childPID, phase: stoppedAt, outcome: outcome,
                elapsedMilliseconds: elapsed.seconds * 1000 + elapsed.attoseconds / 1_000_000_000_000_000,
                budgetBytes: maximumBytes, receivedReplyBytes: replyBytes, capturedBytes: capturedBytes,
                changeCount: changeCount,
                terminationReason: launched ? (child.terminationReason == .exit ? "exit" : "signal") : nil,
                terminationStatus: launched ? child.terminationStatus : nil,
                reaped: launched && !child.isRunning)
            lock.withLock { process = nil; terminalAttempt = attempt }
        }

        let temporaryDirectory: URL
        do { temporaryDirectory = try Self.makeTemporaryDirectory() } catch {
            throw ClipboardCaptureWorkerError.workerFailed
        }
        directory = temporaryDirectory
        let requestData: Data
        do {
            requestData = try JSONEncoder().encode(ClipboardCaptureWire.Request(
                pasteboardName: pasteboardName, expectedChangeCount: expectedChangeCount,
                maximumBytes: maximumBytes, deadlineMilliseconds: timeoutMilliseconds,
                temporaryDirectory: temporaryDirectory.path, mode: mode,
                allowOwnPublication: allowOwnPublication, allowSensitive: allowSensitive,
                sourceAppID: sourceAppID))
        } catch {
            throw ClipboardCaptureWorkerError.workerFailed
        }
        guard requestData.count <= ClipboardCaptureWire.maximumRequestBytes else {
            throw ClipboardCaptureWorkerError.workerFailed
        }

        child.executableURL = executable
        child.arguments = []
        child.qualityOfService = .utility
        // No identity, Keychain, network, database or caller path is passed.
        child.environment = ["PATH": "/usr/bin:/bin", "HOME": NSHomeDirectory(),
                             "TMPDIR": FileManager.default.temporaryDirectory.path]
        let input = Pipe()
        let output = Pipe()
        defer {
            try? input.fileHandleForWriting.close()
            try? output.fileHandleForReading.close()
        }
        child.standardInput = input
        child.standardOutput = output
        child.standardError = FileHandle.nullDevice
        do {
            guard fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1) != -1 else {
                throw ClipboardCaptureWorkerError.workerFailed
            }
            try lock.withLock {
                guard !cancelled else { throw CancellationError() }
                guard executable.isFileURL, FileManager.default.isExecutableFile(atPath: executable.path) else {
                    throw ClipboardCaptureWorkerError.unavailable
                }
                do { try child.run() } catch { throw ClipboardCaptureWorkerError.unavailable }
                launched = true
                childPID = child.processIdentifier
                process = child
            }
            // Release unused parent ends explicitly, including an early child
            // exit while the request is still being written.
            try? input.fileHandleForReading.close()
            try? output.fileHandleForWriting.close()
            let watchdog = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
            watchdog.schedule(deadline: .now() + .milliseconds(max(1, timeoutMilliseconds)))
            watchdog.setEventHandler { [weak self] in self?.terminate(timeout: true) }
            watchdog.resume()
            timer = watchdog

            phase = "send-request"; setPhase(phase)
            let length = UInt32(requestData.count)
            try input.fileHandleForWriting.write(contentsOf: Data((0..<4).map { UInt8(truncatingIfNeeded: length >> ($0 * 8)) }))
            try input.fileHandleForWriting.write(contentsOf: requestData)
            try? input.fileHandleForWriting.close()

            phase = "read-reply"; setPhase(phase)
            var replyData = Data()
            while let part = try output.fileHandleForReading.read(upToCount: 16 * 1024), !part.isEmpty {
                replyBytes += part.count
                guard replyData.count + part.count <= ClipboardCaptureWire.maximumReplyBytes else {
                    throw ClipboardCaptureWorkerError.invalidReply
                }
                replyData.append(part)
            }
            try? output.fileHandleForReading.close()

            phase = "wait-exit"; setPhase(phase)
            child.waitUntilExit()
            lock.withLock { watchdogArmed = false }
            timer?.cancel()
            try checkTermination()
            if child.terminationReason == .exit, child.terminationStatus == 124 {
                outcome = "worker-watchdog"
                throw ClipboardCaptureError.timeout
            }

            phase = "validate-reply"; setPhase(phase)
            guard let reply = try? JSONDecoder().decode(ClipboardCaptureWire.Reply.self, from: replyData),
                  reply.version == ClipboardCaptureWire.version,
                  reply.mode == mode,
                  reply.changeCount >= 0,
                  reply.formats.count <= ClipboardCaptureWire.maximumFormats,
                  reply.markers.map({
                      $0.count <= ClipboardCaptureWire.markerTypes.count
                  }) ?? true,
                  reply.fileByteCount.map({
                      $0 >= 0 && $0 <= Int(WorkflowLimits.maximumFileTotalBytes)
                  }) ?? true else {
                throw ClipboardCaptureWorkerError.invalidReply
            }
            changeCount = reply.changeCount
            if let code = reply.error {
                guard reply.formats.isEmpty, reply.fileURLs == nil, reply.markers == nil,
                      let errorCode = ClipboardCaptureWire.ErrorCode(rawValue: code) else {
                    throw ClipboardCaptureWorkerError.invalidReply
                }
                outcome = "worker-reported"
                throw Self.captureError(errorCode)
            }
            guard child.terminationReason == .exit, child.terminationStatus == 0 else {
                throw ClipboardCaptureWorkerError.workerFailed
            }
            if let expectedChangeCount, expectedChangeCount != reply.changeCount {
                throw ClipboardCaptureError.changedDuringRead
            }
            if reply.isSensitive, !(mode == .history && allowSensitive) {
                throw ClipboardCaptureWorkerError.invalidReply
            }
            switch mode {
            case .history:
                guard reply.fileURLs == nil, reply.markers == nil,
                      !reply.formats.isEmpty else {
                    throw ClipboardCaptureWorkerError.invalidReply
                }
            case .workflow:
                guard reply.markers == nil else { throw ClipboardCaptureWorkerError.invalidReply }
                switch (reply.fileURLs, reply.formats.isEmpty) {
                case (nil, false), (.some, true): break
                default: throw ClipboardCaptureWorkerError.invalidReply
                }
            case .references:
                guard reply.formats.isEmpty, reply.markers == nil,
                      reply.fileByteCount == nil else {
                    throw ClipboardCaptureWorkerError.invalidReply
                }
            case .markers:
                guard reply.formats.isEmpty, reply.fileURLs == nil,
                      reply.fileByteCount == nil else {
                    throw ClipboardCaptureWorkerError.invalidReply
                }
            }

            // The child has been reaped; the files can no longer be replaced by
            // it while they are verified. Every declared byte is re-hashed.
            phase = "read-payload"; setPhase(phase)
            try checkTermination()
            try Task.checkCancellation()
            var payloads: [String: Data] = [:]
            var names = Set<String>()
            for format in reply.formats {
                try Task.checkCancellation()
                guard ClipboardCaptureWire.supportedTypes.contains(format.type),
                      ClipboardCaptureWire.isPayloadName(format.file),
                      names.insert(format.file).inserted,
                      payloads[format.type] == nil,
                      format.byteCount >= 0,
                      format.byteCount <= maximumBytes - capturedBytes,
                      let expected = ClipboardCaptureWire.digest(fromHex: format.sha256) else {
                    throw ClipboardCaptureWorkerError.invalidReply
                }
                let data = try Self.readVerifiedFile(
                    at: temporaryDirectory.appendingPathComponent(format.file),
                    byteCount: format.byteCount,
                    expected: expected
                )
                capturedBytes += data.count
                payloads[format.type] = data
            }

            var fileURLs: [URL] = []
            var fileByteCount = 0
            if let list = reply.fileURLs {
                guard mode == .workflow || mode == .references,
                      ClipboardCaptureWire.isFileListName(list.file),
                      list.count > 0,
                      list.count <= ClipboardCaptureWire.maximumFileURLEntries,
                      list.byteCount > 0,
                      list.byteCount <= ClipboardCaptureWire.maximumFileURLListBytes,
                      let expected = ClipboardCaptureWire.digest(fromHex: list.sha256) else {
                    throw ClipboardCaptureWorkerError.invalidReply
                }
                let total: Int
                if mode == .workflow {
                    guard let byteCount = reply.fileByteCount, byteCount >= 0 else {
                        throw ClipboardCaptureWorkerError.invalidReply
                    }
                    total = byteCount
                } else {
                    total = 0
                }
                let data = try Self.readVerifiedFile(
                    at: temporaryDirectory.appendingPathComponent(list.file),
                    byteCount: list.byteCount,
                    expected: expected
                )
                guard let values = try? JSONDecoder().decode([String].self, from: data),
                      values.count == list.count else {
                    throw ClipboardCaptureWorkerError.invalidReply
                }
                var expectedBytes = 0
                fileURLs.reserveCapacity(values.count)
                for value in values {
                    guard value.utf8.count <= ClipboardCaptureWire.maximumFileURLBytes,
                          !value.contains("\0"),
                          let url = URL(string: value), url.isFileURL else {
                        throw ClipboardCaptureWorkerError.invalidReply
                    }
                    expectedBytes += value.utf8.count + 1
                    guard expectedBytes <= ClipboardCaptureWire.maximumFileURLListBytes else {
                        throw ClipboardCaptureWorkerError.invalidReply
                    }
                    fileURLs.append(url)
                }
                fileByteCount = total
            }

            var markers: [String: Data] = [:]
            if let list = reply.markers {
                guard mode == .markers, list.count <= ClipboardCaptureWire.markerTypes.count else {
                    throw ClipboardCaptureWorkerError.invalidReply
                }
                var markerBytes = 0
                for marker in list {
                    try Task.checkCancellation()
                    guard ClipboardCaptureWire.markerTypes.contains(marker.type),
                          ClipboardCaptureWire.isPayloadName(marker.file),
                          names.insert(marker.file).inserted,
                          markers[marker.type] == nil,
                          marker.byteCount >= 0,
                          marker.byteCount <= ClipboardCaptureWire.maximumMarkerBytes,
                          marker.byteCount <= ClipboardCaptureWire.maximumMarkerTotalBytes - markerBytes,
                          let expected = ClipboardCaptureWire.digest(fromHex: marker.sha256) else {
                        throw ClipboardCaptureWorkerError.invalidReply
                    }
                    let data = try Self.readVerifiedFile(
                        at: temporaryDirectory.appendingPathComponent(marker.file),
                        byteCount: marker.byteCount,
                        expected: expected
                    )
                    markerBytes += data.count
                    markers[marker.type] = data
                }
            }

            outcome = "completed"
            return CapturePayload(
                changeCount: reply.changeCount,
                payloads: payloads,
                fileURLs: fileURLs,
                fileByteCount: fileByteCount,
                markers: markers,
                isOwnPublication: reply.isOwnPublication,
                isSensitive: reply.isSensitive
            )
        } catch {
            let reported: any Error
            do {
                try checkTermination()
                reported = error
            } catch {
                reported = error
            }
            if reported is CancellationError { outcome = "cancelled"; throw CancellationError() }
            if let typed = reported as? ClipboardCaptureError {
                if outcome != "worker-watchdog" { outcome = typed == .timeout ? "parent-watchdog" : typed.rawValue }
                throw typed
            }
            if let typed = reported as? ClipboardCaptureWorkerError {
                outcome = typed.diagnostic
                throw typed
            }
            if let typed = reported as? ClipboardError {
                outcome = "invalid-content"
                throw typed
            }
            outcome = "io-failed"
            throw ClipboardCaptureWorkerError.workerFailed
        }
    }

    private func checkTermination() throws {
        try lock.withLock {
            if cancelled { throw CancellationError() }
            if timedOut { throw ClipboardCaptureError.timeout }
        }
    }

    private static func readVerifiedFile(
        at url: URL,
        byteCount: Int,
        expected: Data
    ) throws -> Data {
        let descriptor = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { throw ClipboardCaptureWorkerError.workerFailed }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? file.close() }
        var info = stat()
        guard fstat(descriptor, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
              info.st_uid == getuid(), info.st_nlink == 1,
              (info.st_mode & 0o077) == 0,
              info.st_size == off_t(byteCount) else {
            throw ClipboardCaptureWorkerError.workerFailed
        }
        var data = Data()
        while data.count < byteCount {
            try Task.checkCancellation()
            guard let part = try file.read(upToCount: min(64 * 1024, byteCount - data.count)),
                  !part.isEmpty else {
                throw ClipboardCaptureWorkerError.workerFailed
            }
            data.append(part)
        }
        guard try file.read(upToCount: 1)?.isEmpty != false,
              data.count == byteCount,
              Data(SHA256.hash(data: data)) == expected else {
            throw ClipboardCaptureWorkerError.workerFailed
        }
        return data
    }

    private func setPhase(_ phase: String) { lock.withLock { currentPhase = phase } }

    private static func makeTemporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("deskfuse-clipboard-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        return url
    }

    private static func captureError(_ code: ClipboardCaptureWire.ErrorCode) -> any Error {
        switch code {
        case .empty: ClipboardCaptureError.empty
        case .sensitive: ClipboardCaptureError.sensitive
        case .universalClipboard: ClipboardCaptureError.universalClipboard
        case .ownPublication: ClipboardCaptureError.ownPublication
        case .multipleItems: ClipboardCaptureError.multipleItems
        case .fileTransferRequired: ClipboardCaptureError.fileTransferRequired
        case .unsupported: ClipboardCaptureError.unsupported
        case .changedDuringRead: ClipboardCaptureError.changedDuringRead
        case .tooLarge: ClipboardCaptureError.tooLarge
        case .invalidRequest, .ioFailed, .workerFailed: ClipboardCaptureWorkerError.workerFailed
        }
    }
}

private extension ClipboardCaptureWorkerError {
    var diagnostic: String {
        switch self {
        case .unavailable: "unavailable"
        case .busy: "busy"
        case .invalidReply: "invalid-reply"
        case .workerFailed: "worker-failed"
        }
    }
}
