import Darwin
import Foundation

public struct WorkflowShortcutDescriptor: Equatable, Sendable {
    public let name: String
    public let identifier: String

    public init(name: String, identifier: String) {
        self.name = name
        self.identifier = identifier
    }
}

/// Local-only binding for a synchronized logical shortcut step. The shortcut
/// body never leaves this Mac; other devices must bind their own shortcut.
public struct WorkflowShortcutBinding: Codable, Equatable, Sendable {
    public let logicalID: String
    public let identifier: String
    public let name: String

    public init(logicalID: String, identifier: String, name: String) throws {
        guard WorkflowIdentifierRules.isValid(logicalID),
              !identifier.isEmpty,
              identifier.utf8.count <= 256,
              !identifier.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }),
              !name.isEmpty,
              name.utf8.count <= 1024,
              !name.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
            throw WorkflowError.invalidShortcut(index: 0)
        }
        self.logicalID = logicalID
        self.identifier = identifier
        self.name = name
    }
}

public enum WorkflowShortcutBindingError: Error, Sendable {
    case corrupt
}

/// Small JSON binding table in a private directory. Updates are atomic and
/// serialized by an in-process lock; the app owns one store per process, so a
/// second process is not a supported writer.
public final class WorkflowShortcutBindingStore: @unchecked Sendable {
    public static let fileName = "shortcut-bindings.json"
    private static let maximumBytes = 1024 * 1024

    private let directoryURL: URL
    private let lock = NSLock()
    private var directory: TransferDirectory?
    private var cached: [WorkflowShortcutBinding]?

    public init(directory: URL) {
        self.directoryURL = directory
    }

    public func bindings() throws -> [WorkflowShortcutBinding] {
        lock.lock()
        defer { lock.unlock() }
        return try loaded()
    }

    public func binding(forLogicalID logicalID: String) throws -> WorkflowShortcutBinding? {
        try bindings().first { $0.logicalID == logicalID }
    }

    public func bind(_ binding: WorkflowShortcutBinding) throws {
        lock.lock()
        defer { lock.unlock() }
        var values = try loaded()
        values.removeAll { $0.logicalID == binding.logicalID }
        values.append(binding)
        values.sort { $0.logicalID.utf8.lexicographicallyPrecedes($1.logicalID.utf8) }
        try write(values)
    }

    public func remove(logicalID: String) throws {
        lock.lock()
        defer { lock.unlock() }
        var values = try loaded()
        values.removeAll { $0.logicalID == logicalID }
        try write(values)
    }

    public func close() {
        lock.lock()
        defer { lock.unlock() }
        directory?.close()
        directory = nil
        cached = nil
    }

    private func loaded() throws -> [WorkflowShortcutBinding] {
        if let cached { return cached }
        let directory = try opened()
        guard try directory.exists(Self.fileName) else {
            cached = []
            return []
        }
        let data = try directory.read(Self.fileName, maximum: Self.maximumBytes)
        let document: Document
        do {
            document = try JSONDecoder().decode(Document.self, from: data)
        } catch {
            throw WorkflowShortcutBindingError.corrupt
        }
        guard document.version == 1 else { throw WorkflowShortcutBindingError.corrupt }
        var seen: Set<String> = []
        for binding in document.bindings {
            let validated = try WorkflowShortcutBinding(
                logicalID: binding.logicalID,
                identifier: binding.identifier,
                name: binding.name
            )
            guard seen.insert(validated.logicalID).inserted else {
                throw WorkflowShortcutBindingError.corrupt
            }
        }
        cached = document.bindings
        return document.bindings
    }

    private func write(_ values: [WorkflowShortcutBinding]) throws {
        let directory = try opened()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(Document(version: 1, bindings: values))
        guard data.count <= Self.maximumBytes else { throw WorkflowError.capacityExceeded }
        try directory.atomicWrite(Self.fileName, data: data)
        cached = values
    }

    private func opened() throws -> TransferDirectory {
        if let directory { return directory }
        let directory = try TransferDirectory(localURL: directoryURL)
        try directory.lease()
        self.directory = directory
        return directory
    }

    private struct Document: Codable {
        var version: Int
        var bindings: [WorkflowShortcutBinding]
    }
}

public struct WorkflowShortcutRunRequest: Sendable {
    public let identifier: String
    public let inputURLs: [URL]
    public let outputURL: URL
    public let outputKind: WorkflowContentType
    public let timeout: TimeInterval

    public init(
        identifier: String,
        inputURLs: [URL],
        outputURL: URL,
        outputKind: WorkflowContentType,
        timeout: TimeInterval = 600
    ) {
        self.identifier = identifier
        self.inputURLs = inputURLs
        self.outputURL = outputURL
        self.outputKind = outputKind
        self.timeout = timeout
    }
}

public enum WorkflowShortcutRunResult: Equatable, Sendable {
    case text(String)
    /// One image file for `.image`, or the produced file set for `.files`.
    case files([URL])
}

/// Controls `/usr/bin/shortcuts` directly with an argument array. There is no
/// shell, the child gets a hard deadline, and cancellation terminates and
/// waits for it before returning. External side effects already performed by a
/// shortcut cannot be undone.
public struct WorkflowShortcutRunner: Sendable {
    public static let maximumOutputBytes = 64 * 1024 * 1024
    public static let listTimeout: TimeInterval = 15

    public let executableURL: URL

    public init(executableURL: URL = URL(fileURLWithPath: "/usr/bin/shortcuts")) {
        self.executableURL = executableURL
    }

    public func list(cancellation: WorkflowCancellationToken = WorkflowCancellationToken())
        throws -> [WorkflowShortcutDescriptor] {
        let result = try invoke(
            arguments: ["list", "--show-identifiers"],
            timeout: Self.listTimeout,
            cancellation: cancellation,
            captureOutput: true
        )
        guard result.status == 0 else { throw WorkflowError.shortcutFailed }
        guard let text = String(data: result.output, encoding: .utf8) else {
            throw WorkflowError.shortcutFailed
        }
        var descriptors: [WorkflowShortcutDescriptor] = []
        for line in text.split(separator: "\n") {
            guard let open = line.range(of: " (", options: .backwards),
                  line.hasSuffix(")") else { continue }
            let name = line[..<open.lowerBound].trimmingCharacters(in: .whitespaces)
            let identifier = line[open.upperBound..<line.index(before: line.endIndex)]
                .trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty, !identifier.isEmpty,
                  identifier.utf8.count <= 256 else { continue }
            descriptors.append(.init(name: name, identifier: identifier))
        }
        return descriptors
    }

    public func run(
        _ request: WorkflowShortcutRunRequest,
        cancellation: WorkflowCancellationToken
    ) throws -> WorkflowShortcutRunResult {
        try cancellation.check()
        guard !request.identifier.isEmpty,
              request.identifier.utf8.count <= 256,
              request.timeout > 0,
              request.timeout.isFinite,
              request.timeout <= 600 else {
            throw WorkflowError.shortcutNotBound
        }
        guard request.outputKind != .any else { throw WorkflowError.shortcutOutputMismatch }
        if request.outputKind == .files {
            try FileManager.default.createDirectory(
                at: request.outputURL,
                withIntermediateDirectories: false,
                attributes: [.posixPermissions: 0o700]
            )
        } else {
            guard !FileManager.default.fileExists(atPath: request.outputURL.path) else {
                throw WorkflowError.unsafeFileName
            }
        }

        let available = try list(cancellation: cancellation)
        guard available.contains(where: { $0.identifier == request.identifier }) else {
            throw WorkflowError.shortcutNotFound
        }

        var arguments = ["run", request.identifier]
        for input in request.inputURLs {
            arguments.append("--input-path")
            arguments.append(input.path)
        }
        arguments.append("--output-path")
        arguments.append(request.outputURL.path)

        let result = try invoke(
            arguments: arguments,
            timeout: request.timeout,
            cancellation: cancellation,
            captureOutput: false
        )
        guard result.status == 0 else { throw WorkflowError.shortcutFailed }
        return try inspectOutput(request)
    }

    private func inspectOutput(_ request: WorkflowShortcutRunRequest) throws
        -> WorkflowShortcutRunResult {
        let url = request.outputURL
        var info = stat()
        guard lstat(url.path, &info) == 0 else { throw WorkflowError.shortcutOutputMismatch }
        let isDirectory = info.st_mode & S_IFMT == S_IFDIR
        let isFile = info.st_mode & S_IFMT == S_IFREG
        guard isDirectory || isFile else { throw WorkflowError.shortcutOutputMismatch }

        switch request.outputKind {
        case .text:
            guard isFile, UInt64(info.st_size) <= UInt64(Self.maximumOutputBytes) else {
                throw WorkflowError.shortcutOutputMismatch
            }
            let data = try readVerifiedFile(url, maximum: Self.maximumOutputBytes)
            guard let text = String(data: data, encoding: .utf8) else {
                throw WorkflowError.shortcutOutputMismatch
            }
            return .text(text)
        case .image:
            guard isFile,
                  UInt64(info.st_size) <= UInt64(WorkflowImageLimits.maximumEncodedBytes) else {
                throw WorkflowError.shortcutOutputMismatch
            }
            guard isImageFile(url) else { throw WorkflowError.shortcutOutputMismatch }
            return .files([url])
        case .files:
            if isFile {
                guard UInt64(info.st_size) <= WorkflowFileRules.maximumTotalBytes else {
                    throw WorkflowError.fileTooLarge
                }
                return .files([url])
            }
            let children = try FileManager.default.contentsOfDirectory(
                at: url,
                includingPropertiesForKeys: [.isSymbolicLinkKey, .isDirectoryKey],
                options: []
            )
            guard !children.isEmpty else { throw WorkflowError.shortcutOutputMismatch }
            return .files(children.sorted { $0.lastPathComponent < $1.lastPathComponent })
        case .any:
            throw WorkflowError.shortcutOutputMismatch
        }
    }

    private func isImageFile(_ url: URL) -> Bool {
        guard let data = try? readVerifiedFile(url, maximum: WorkflowImageLimits.maximumEncodedBytes) else {
            return false
        }
        return WorkflowImageProcessor.detectFormat(data) != nil
    }

    private func readVerifiedFile(_ url: URL, maximum: Int) throws -> Data {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw WorkflowError.shortcutOutputMismatch }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        let signature = try TransferFileSignature(fd)
        guard signature.kind == S_IFREG, signature.owner == getuid(), signature.links == 1,
              signature.size >= 0, signature.size <= maximum else { throw WorkflowError.shortcutOutputMismatch }
        var data = Data()
        while let chunk = try handle.read(upToCount: min(1_048_576, maximum - data.count + 1)), !chunk.isEmpty {
            guard chunk.count <= maximum - data.count else { throw WorkflowError.fileTooLarge }
            data.append(chunk)
        }
        guard data.count == signature.size, try TransferFileSignature(fd) == signature else { throw WorkflowError.sourceChanged }
        return data
    }

    private struct InvocationResult {
        let status: Int32
        let output: Data
    }

    private func invoke(
        arguments: [String],
        timeout: TimeInterval,
        cancellation: WorkflowCancellationToken,
        captureOutput: Bool
    ) throws -> InvocationResult {
        let maximumCapturedBytes = 1024 * 1024
        let captureURL = captureOutput
            ? FileManager.default.temporaryDirectory
                .appendingPathComponent("deskfuse-shortcuts-\(UUID().uuidString)")
            : nil
        defer {
            if let captureURL { try? FileManager.default.removeItem(at: captureURL) }
        }

        let process = Process()
        process.executableURL = executableURL
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice

        var captureHandle: FileHandle?
        defer { try? captureHandle?.close() }
        if let captureURL {
            let fd = open(captureURL.path, O_CREAT | O_EXCL | O_NOFOLLOW | O_WRONLY | O_CLOEXEC, 0o600)
            guard fd >= 0 else { throw WorkflowError.shortcutFailed }
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            captureHandle = handle
            process.standardOutput = handle
        } else { process.standardOutput = FileHandle.nullDevice }

        do {
            try process.run()
        } catch {
            throw WorkflowError.shortcutFailed
        }
        let deadline = ContinuousClock.now.advanced(by: .milliseconds(Int64(timeout * 1000)))
        while process.isRunning {
            if let captureHandle {
                var info = stat()
                if fstat(captureHandle.fileDescriptor, &info) != 0 || info.st_size > maximumCapturedBytes {
                    terminate(process); throw WorkflowError.shortcutFailed
                }
            }
            if cancellation.isCancelled {
                terminate(process)
                throw WorkflowError.cancelled
            }
            if ContinuousClock.now >= deadline {
                terminate(process)
                throw WorkflowError.shortcutTimedOut
            }
            usleep(50_000)
        }
        process.waitUntilExit()
        try? captureHandle?.close()
        var output = Data()
        if let captureURL {
            let attributes = try? FileManager.default.attributesOfItem(atPath: captureURL.path)
            let size = (attributes?[.size] as? NSNumber)?.intValue ?? 0
            guard size <= maximumCapturedBytes else { throw WorkflowError.shortcutFailed }
            if let handle = try? FileHandle(forReadingFrom: captureURL) {
                output = (try? handle.read(upToCount: maximumCapturedBytes + 1)) ?? Data()
                try? handle.close()
            }
        }
        return InvocationResult(
            status: process.terminationStatus,
            output: output
        )
    }

    private func terminate(_ process: Process) {
        guard process.isRunning else { return }
        process.terminate()
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while process.isRunning, ContinuousClock.now < deadline {
            usleep(50_000)
        }
        if process.isRunning {
            Darwin.kill(process.processIdentifier, SIGKILL)
        }
        process.waitUntilExit()
    }
}
