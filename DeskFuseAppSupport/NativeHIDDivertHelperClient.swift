import DeskFuseCore
import Dispatch
import Foundation

public enum NativeHIDDivertHelperError: Error, Equatable, Sendable {
    case helperNotFound
    case alreadyRunning
    case notRunning
    case busy
    case notPrepared
    case alreadyArmed
    case launchFailed(String)
    case stdinClosed
    case timedOut(String)
    case helperExited(status: Int32, diagnostic: String)
    case helperReported(String)
    case protocolViolation(String)
    case invalidRequest(String)
}

extension NativeHIDDivertHelperError: CustomStringConvertible {
    public var description: String {
        switch self {
        case .helperNotFound:
            return "DeskFuseHIDRecoveryHelper 不存在或不可执行"
        case .alreadyRunning:
            return "helper 已在运行"
        case .notRunning:
            return "helper 未运行"
        case .busy:
            return "helper 正在执行另一条命令"
        case .notPrepared:
            return "helper 尚未进入等待 arm 状态"
        case .alreadyArmed:
            return "helper 已经 arm，不能重复写入"
        case let .launchFailed(detail):
            return "helper 启动失败：\(detail)"
        case .stdinClosed:
            return "helper stdin 已关闭"
        case let .timedOut(operation):
            return "等待 helper \(operation) 超时"
        case let .helperExited(status, diagnostic):
            let tail = diagnostic.isEmpty ? "" : "：\(diagnostic)"
            return "helper 已退出（status \(status)）\(tail)"
        case let .helperReported(message):
            return "helper 报告错误：\(message)"
        case let .protocolViolation(detail):
            return "helper 输出不符合既有协议：\(detail)"
        case let .invalidRequest(detail):
            return "helper 请求参数无效：\(detail)"
        }
    }
}

public struct NativeHIDDivertEndpointInfo: Sendable, Equatable {
    public let registryID: String
    public let vendorID: Int
    public let productID: Int
    public let product: String
    public let serial: String
    public let locationID: String

    public init(
        registryID: String,
        vendorID: Int,
        productID: Int,
        product: String,
        serial: String,
        locationID: String
    ) {
        self.registryID = registryID
        self.vendorID = vendorID
        self.productID = productID
        self.product = product
        self.serial = serial
        self.locationID = locationID
    }

    public var summary: String {
        let name = product.isEmpty ? "Logitech HID++" : product
        if !serial.isEmpty { return "\(name) · serial \(serial)" }
        if !registryID.isEmpty { return "\(name) · registry \(registryID)" }
        return name
    }
}

/// The exact selector required by the helper. Product names are never used:
/// the helper rejects ambiguous endpoint matches.
public struct NativeHIDDivertEndpoint: Sendable, Equatable {
    public let registryID: UInt64?
    public let serialNumber: String?

    public init(serialNumber: String?, registryID: UInt64?) throws {
        let serial = serialNumber?.trimmingCharacters(in: .whitespacesAndNewlines)
        let registry = registryID.flatMap { $0 > 0 ? $0 : nil }
        guard serial?.isEmpty == false || registry != nil else {
            throw NativeHIDDivertHelperError.invalidRequest(
                "endpoint 需要精确 serial 或 registry ID"
            )
        }
        self.serialNumber = serial?.isEmpty == false ? serial : nil
        self.registryID = registry
    }

    public init(identity: HIDPPHIDEndpointIdentity) throws {
        try self.init(
            serialNumber: identity.serialNumber,
            registryID: identity.registryID
        )
    }

    var selectorArguments: [String] {
        if let serialNumber {
            return ["--endpoint-serial", serialNumber]
        }
        return ["--endpoint-registry-id", String(registryID ?? 0)]
    }
}

public struct NativeHIDDivertControlInfo: Sendable, Equatable, Identifiable {
    public let index: Int
    public let controlID: UInt16
    public let taskID: Int
    public let flags: UInt16
    public let divertable: Bool
    public let virtual: Bool
    public let persistent: Bool
    public let supportsRawXY: Bool
    public let reporting: UInt16?
    public let diverted: Bool?
    public let remap: String?

    public var id: UInt16 { controlID }
    public var hex: String { String(format: "0x%04x", controlID) }
    public var isCleanForTemporaryDivert: Bool {
        diverted == false && remap?.isEmpty != false
    }
}

public struct NativeHIDDivertStatus: Sendable, Equatable {
    public let state: String
    public let active: Bool
    public let pressedControls: [UInt16]
    public let buttonReports: UInt64
    public let rawXYReports: UInt64
    public let droppedRawXYReports: UInt64
    public let ignoredForeignControls: UInt64
    public let overflowed: Bool
    public let developmentOnly: Bool
    public let manifestPath: String?
}

public struct NativeHIDDivertArmReceipt: Sendable, Equatable {
    public let sessionID: UUID
    public let manifestPath: String
    public let controlIDs: [UInt16]
    public let developmentOnly: Bool
}

public struct NativeHIDDivertRestoreResult: Sendable, Equatable {
    public let controlID: UInt16
    public let outcome: String
    public let detail: String
}

public struct NativeHIDDivertRestoreReceipt: Sendable, Equatable {
    public let sessionID: UUID?
    public let reason: String
    public let restored: Bool
    public let detail: String
    public let manifestPath: String?
    public let receiptPath: String?
    public let results: [NativeHIDDivertRestoreResult]
}

public struct NativeHIDDivertInspection: Sendable, Equatable {
    public let endpoint: NativeHIDDivertEndpointInfo?
    public let deviceIndex: Int?
    public let featureIndex: Int?
    public let featureVersion: Int?
    public let controls: [NativeHIDDivertControlInfo]
}

public enum NativeHIDDivertStopOutcome: Sendable, Equatable {
    /// No helper process was running and no earlier arm needed recovery.
    case notRunning
    /// The helper was prepared but never wrote divert.
    case restoredWithoutDivert
    case restored(NativeHIDDivertRestoreReceipt)
    case restorePending(NativeHIDDivertRestoreReceipt)
    /// The helper did not exit before the bounded wait. It was not terminated;
    /// its lease remains available to `--recover`.
    case unresponsive(String)
    case exitedWithoutReceipt(status: Int32)
}

public struct NativeHIDDivertInspectRequest: Sendable {
    public let endpoint: NativeHIDDivertEndpoint
    public let deviceIndex: HIDPPDeviceIndex
    public let discoveryTimeout: TimeInterval

    public init(
        endpoint: NativeHIDDivertEndpoint,
        deviceIndex: HIDPPDeviceIndex,
        discoveryTimeout: TimeInterval = 5
    ) throws {
        guard discoveryTimeout >= 1, discoveryTimeout <= 60 else {
            throw NativeHIDDivertHelperError.invalidRequest(
                "discoveryTimeout 必须在 1...60 秒"
            )
        }
        self.endpoint = endpoint
        self.deviceIndex = deviceIndex
        self.discoveryTimeout = discoveryTimeout
    }
}

public struct NativeHIDDivertDevelopmentRequest: Sendable {
    public let endpoint: NativeHIDDivertEndpoint
    public let deviceIndex: HIDPPDeviceIndex
    public let controlIDs: Set<HIDPPControlID>
    public let profileID: UUID
    public let profileVersion: UInt64
    public let expectedDeviceName: String?
    public let discoveryTimeout: TimeInterval
    public let leaseTimeout: TimeInterval

    public init(
        endpoint: NativeHIDDivertEndpoint,
        deviceIndex: HIDPPDeviceIndex,
        controlIDs: Set<HIDPPControlID>,
        profileID: UUID,
        profileVersion: UInt64,
        expectedDeviceName: String? = nil,
        discoveryTimeout: TimeInterval = 5,
        leaseTimeout: TimeInterval = 10
    ) throws {
        guard !controlIDs.isEmpty else {
            throw NativeHIDDivertHelperError.invalidRequest("至少选择一个 control")
        }
        guard profileVersion > 0, profileVersion < .max else {
            throw NativeHIDDivertHelperError.invalidRequest(
                "profileVersion 必须在 1..<UInt64.max"
            )
        }
        guard discoveryTimeout >= 1, discoveryTimeout <= 60 else {
            throw NativeHIDDivertHelperError.invalidRequest(
                "discoveryTimeout 必须在 1...60 秒"
            )
        }
        guard leaseTimeout >= 2, leaseTimeout <= 300 else {
            throw NativeHIDDivertHelperError.invalidRequest(
                "leaseTimeout 必须在 2...300 秒"
            )
        }
        self.endpoint = endpoint
        self.deviceIndex = deviceIndex
        self.controlIDs = controlIDs
        self.profileID = profileID
        self.profileVersion = profileVersion
        self.expectedDeviceName = expectedDeviceName
        self.discoveryTimeout = discoveryTimeout
        self.leaseTimeout = leaseTimeout
    }
}

/// Owns one `DeskFuseHIDRecoveryHelper` process.
///
/// The helper is the only owner that writes `--dev-apply` divert. This client
/// sends only the commands the helper already documents (`heartbeat`, `arm`,
/// `status`, `stop`) and decodes only its existing JSON event stream. It never
/// injects input itself and never fabricates recovery evidence.
///
/// Ordering: stdout is framed on its own queue and consumed by a single main
/// actor task, so button down/up/cancel reports reach the caller in wire order.
@MainActor
public final class NativeHIDDivertHelperClient {
    public enum Phase: Sendable, Equatable {
        case idle
        case inspecting
        case preparing
        case armed
        case stopping
        case restored
        case failed(String)

        public var isRunning: Bool {
            switch self {
            case .inspecting, .preparing, .armed, .stopping:
                return true
            case .idle, .restored, .failed:
                return false
            }
        }

        public var isArmed: Bool {
            self == .armed
        }
    }

    public private(set) var phase: Phase = .idle
    public private(set) var endpoint: NativeHIDDivertEndpointInfo?
    public private(set) var deviceIndex: Int?
    public private(set) var featureIndex: Int?
    public private(set) var featureVersion: Int?
    public private(set) var controls: [NativeHIDDivertControlInfo] = []
    public private(set) var armReceipt: NativeHIDDivertArmReceipt?
    public private(set) var restoreReceipt: NativeHIDDivertRestoreReceipt?
    public private(set) var lastStatus: NativeHIDDivertStatus?
    public private(set) var lastError: String?
    public private(set) var stderrTail = ""
    public private(set) var processIdentifier: Int32?
    public private(set) var manifestPath: String?

    public var onStateChange: @MainActor () -> Void = {}
    public var onIntent: @MainActor (MouseIntentEvent) -> Void = { _ in }
    public var onRestore: @MainActor (NativeHIDDivertRestoreReceipt) -> Void = { _ in }

    public static let maximumLineBytes = 16 * 1024
    public static let maximumBufferedLines = 1_024

    private let executableURL: URL?
    private let stateDirectory: URL?
    private let leaseDirectory: URL?
    private let stdoutQueue = DispatchQueue(
        label: "cc.godd.deskfuse.hidpp-helper.stdout"
    )
    private let stderrQueue = DispatchQueue(
        label: "cc.godd.deskfuse.hidpp-helper.stderr"
    )

    private var process: Process?
    private var stdinHandle: FileHandle?
    private var stdoutHandle: FileHandle?
    private var stderrHandle: FileHandle?
    private var heartbeatTask: Task<Void, Never>?
    private var heartbeatInterval: TimeInterval = 3
    private var runGeneration: UInt64 = 0
    private var lineContinuation: AsyncStream<String>.Continuation?
    private var lineTask: Task<Void, Never>?
    private var intentContinuation:
        AsyncStream<(generation: UInt64, event: MouseIntentEvent)>.Continuation?
    private var intentTask: Task<Void, Never>?
    private var pendingKind: PendingKind?
    private var pendingToken: UUID?
    private var pendingTimeout: Task<Void, Never>?
    private var preparation: CheckedContinuation<NativeHIDDivertInspection, any Error>?
    private var inspection: CheckedContinuation<NativeHIDDivertInspection, any Error>?
    private var arming: CheckedContinuation<NativeHIDDivertArmReceipt, any Error>?
    private var queryingStatus: CheckedContinuation<NativeHIDDivertStatus, any Error>?
    private var recovering: CheckedContinuation<NativeHIDDivertRestoreReceipt, any Error>?
    private var stopWaiters: [CheckedContinuation<NativeHIDDivertStopOutcome, Never>] = []
    private var stopTimeout: Task<Void, Never>?
    private var pendingExitStatus: Int32?
    private var stdoutDrained = false
    private var lastExitStatus: Int32?

    private enum PendingKind: Sendable, Equatable {
        case inspect
        case prepare
        case arm
        case status
        case recover

        var description: String {
            switch self {
            case .inspect: "巡检"
            case .prepare: "准备"
            case .arm: "arm"
            case .status: "状态"
            case .recover: "恢复"
            }
        }
    }

    public init(
        executableURL: URL? = nil,
        stateDirectory: URL? = nil,
        leaseDirectory: URL? = nil
    ) {
        self.executableURL = executableURL ?? Self.defaultExecutableURL()
        self.stateDirectory = stateDirectory
        self.leaseDirectory = leaseDirectory
    }

    public var isRunning: Bool {
        process?.isRunning == true
    }

    public var isArmed: Bool {
        phase.isArmed && isRunning
    }

    public var defaultStopTimeout: TimeInterval {
        max(6, heartbeatInterval * 3 + 5)
    }

    // MARK: - Commands

    /// Read-only inspection. The helper exits on its own after printing the
    /// control table; this command never writes the device.
    ///
    /// The caller must stop any in-process `HIDPPManager` first: the helper
    /// opens the same IOHID device and must not share it with another owner.
    public func inspect(
        _ request: NativeHIDDivertInspectRequest
    ) async throws -> NativeHIDDivertInspection {
        try ensureIdle()
        let token = try begin(.inspect)
        do {
            try launch(
                arguments: [
                    "--inspect",
                    "--device", String(request.deviceIndex.rawValue),
                ]
                    + request.endpoint.selectorArguments
                    + commonArguments(discoveryTimeout: request.discoveryTimeout)
            )
        } catch {
            endPending(token)
            throw error
        }
        return try await withCheckedThrowingContinuation { continuation in
            inspection = continuation
            scheduleTimeout(
                seconds: request.discoveryTimeout + 5,
                token: token,
                operation: "巡检"
            )
        }
    }

    /// Launches `--dev-apply`, prints the read-only control table, and stops at
    /// `waiting-for-arm`. No device write occurs until `arm()` is called.
    public func prepareDevelopment(
        _ request: NativeHIDDivertDevelopmentRequest
    ) async throws -> NativeHIDDivertInspection {
        try ensureIdle()
        heartbeatInterval = max(1, request.leaseTimeout / 3)
        let token = try begin(.prepare)
        var arguments = [
            "--dev-apply",
            "--device", String(request.deviceIndex.rawValue),
            "--profile-id", request.profileID.uuidString,
            "--profile-version", String(request.profileVersion),
            "--lease-timeout", String(request.leaseTimeout),
        ]
        if let name = request.expectedDeviceName { arguments += ["--expected-device-name", name] }
        for controlID in request.controlIDs.sorted() {
            arguments.append("--cid")
            arguments.append(String(format: "0x%04x", controlID.rawValue))
        }
        arguments += request.endpoint.selectorArguments
        arguments += commonArguments(discoveryTimeout: request.discoveryTimeout)
        do {
            try launch(arguments: arguments)
        } catch {
            endPending(token)
            throw error
        }
        phase = .preparing
        notify()
        return try await withCheckedThrowingContinuation { continuation in
            preparation = continuation
            scheduleTimeout(
                seconds: request.discoveryTimeout + 10,
                token: token,
                operation: "准备"
            )
        }
    }

    /// The only call that writes divert. It requires a prepared helper and an
    /// explicit user action; it never retries automatically.
    public func arm(timeout: TimeInterval = 30) async throws -> NativeHIDDivertArmReceipt {
        guard phase == .preparing, isRunning else {
            throw NativeHIDDivertHelperError.notPrepared
        }
        let token = try begin(.arm)
        guard write("arm\n") else {
            endPending(token)
            throw NativeHIDDivertHelperError.stdinClosed
        }
        return try await withCheckedThrowingContinuation { continuation in
            arming = continuation
            scheduleTimeout(seconds: timeout, token: token, operation: "arm")
        }
    }

    public func requestStatus(
        timeout: TimeInterval = 3
    ) async throws -> NativeHIDDivertStatus {
        guard isRunning else { throw NativeHIDDivertHelperError.notRunning }
        let token = try begin(.status)
        guard write("status\n") else {
            endPending(token)
            throw NativeHIDDivertHelperError.stdinClosed
        }
        return try await withCheckedThrowingContinuation { continuation in
            queryingStatus = continuation
            scheduleTimeout(seconds: timeout, token: token, operation: "状态")
        }
    }

    /// One-shot `--recover` for a manifest left by an interrupted helper.
    ///
    /// The caller must stop any in-process `HIDPPManager` first. Recovery
    /// writes only the temporary divert bits recorded in the manifest.
    public func recover(
        manifestPath: String,
        discoveryTimeout: TimeInterval = 5
    ) async throws -> NativeHIDDivertRestoreReceipt {
        try ensureIdle()
        let token = try begin(.recover)
        do {
            try launch(
                arguments: [
                    "--recover",
                    "--manifest", manifestPath,
                ] + commonArguments(discoveryTimeout: discoveryTimeout)
            )
        } catch {
            endPending(token)
            throw error
        }
        return try await withCheckedThrowingContinuation { continuation in
            recovering = continuation
            scheduleTimeout(
                seconds: discoveryTimeout + 20,
                token: token,
                operation: "恢复"
            )
        }
    }

    /// Sends `stop`, closes stdin, and waits for the helper process to exit.
    /// The helper is never terminated before that wait: a pending restore must
    /// be allowed to write its receipt. A timeout leaves the process alive and
    /// reports `unresponsive`; the lease remains for a later `--recover`.
    public func stop(timeout: TimeInterval? = nil) async -> NativeHIDDivertStopOutcome {
        guard process != nil else {
            let outcome = terminalOutcome()
            cleanupAfterExit()
            return outcome
        }

        if phase != .stopping {
            phase = .stopping
            _ = write("stop\n")
            try? stdinHandle?.close()
            stdinHandle = nil
            heartbeatTask?.cancel()
            heartbeatTask = nil
        }
        notify()
        let wait = timeout ?? defaultStopTimeout

        return await withCheckedContinuation { continuation in
            stopWaiters.append(continuation)
            guard stopTimeout == nil else { return }
            stopTimeout = Task { [weak self] in
                try? await Task.sleep(for: .seconds(wait))
                guard let self, !Task.isCancelled else {
                    return
                }
                guard !self.stopWaiters.isEmpty else { return }
                self.stopTimeout = nil
                let message = self.process?.isRunning == true
                    ? "等待 helper 退出恢复超时；进程仍在运行且未终止。lease/manifest 保留给 --recover。"
                    : "helper 进程已退出，但恢复输出未在超时内完成；receipt 未确认。manifest 保留给 --recover。"
                if let token = self.pendingToken {
                    self.endPending(token)
                }
                self.resumePending(
                    throwing: NativeHIDDivertHelperError.timedOut("停止/恢复")
                )
                self.lastError = message
                self.stopWaiters.forEach {
                    $0.resume(returning: .unresponsive(message))
                }
                self.stopWaiters.removeAll()
                self.notify()
            }
        }
    }

    // MARK: - Launch and plumbing

    public static func defaultExecutableURL() -> URL? {
        let environment = ProcessInfo.processInfo.environment[
            "DESKFUSE_HID_HELPER_PATH"
        ]
        if let environment, !environment.isEmpty {
            let url = URL(fileURLWithPath: environment)
            if FileManager.default.isExecutableFile(atPath: url.path) {
                return url
            }
        }
        let bundled = Bundle.main.bundleURL
            .appendingPathComponent("Contents/Helpers/DeskFuseHIDRecoveryHelper")
        if FileManager.default.isExecutableFile(atPath: bundled.path) {
            return bundled
        }
        if let executable = Bundle.main.executableURL {
            let sibling = executable
                .deletingLastPathComponent()
                .appendingPathComponent("DeskFuseHIDRecoveryHelper")
            if FileManager.default.isExecutableFile(atPath: sibling.path) {
                return sibling
            }
        }
        return nil
    }

    private func commonArguments(discoveryTimeout: TimeInterval) -> [String] {
        var arguments = [
            "--discovery-timeout", String(discoveryTimeout),
            "--parent-pid", String(ProcessInfo.processInfo.processIdentifier),
        ]
        if let stateDirectory {
            arguments += ["--state-dir", stateDirectory.path]
        }
        if let leaseDirectory {
            arguments += ["--lease-dir", leaseDirectory.path]
        }
        return arguments
    }

    private func launch(arguments: [String]) throws {
        guard let executableURL else {
            throw NativeHIDDivertHelperError.helperNotFound
        }
        guard FileManager.default.isExecutableFile(atPath: executableURL.path) else {
            throw NativeHIDDivertHelperError.helperNotFound
        }

        resetRunState()
        runGeneration &+= 1
        let generation = runGeneration
        let stdinPipe = Pipe()
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        let process = Process()
        process.executableURL = executableURL
        process.arguments = arguments
        process.standardInput = stdinPipe
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe
        process.terminationHandler = { [weak self] finished in
            let status = finished.terminationStatus
            Task { @MainActor [weak self] in
                self?.processDidTerminate(status: status)
            }
        }

        let (lines, lineContinuation) = AsyncStream<String>.makeStream(
            bufferingPolicy: .bufferingOldest(Self.maximumBufferedLines)
        )
        self.lineContinuation = lineContinuation
        lineTask = Task { @MainActor [weak self] in
            for await line in lines {
                guard let self, self.runGeneration == generation else { continue }
                self.handleLine(line, generation: generation)
            }
        }
        let (intents, intentContinuation) = AsyncStream<
            (generation: UInt64, event: MouseIntentEvent)
        >.makeStream(
            bufferingPolicy: .bufferingOldest(Self.maximumBufferedLines)
        )
        self.intentContinuation = intentContinuation
        intentTask = Task { @MainActor [weak self] in
            for await item in intents {
                guard let self, self.runGeneration == item.generation else { continue }
                self.onIntent(item.event)
            }
        }

        do {
            try process.run()
        } catch {
            lineContinuation.finish()
            intentContinuation.finish()
            lineTask?.cancel()
            intentTask?.cancel()
            lineTask = nil
            intentTask = nil
            self.lineContinuation = nil
            self.intentContinuation = nil
            throw NativeHIDDivertHelperError.launchFailed(
                String(describing: error)
            )
        }

        self.process = process
        processIdentifier = process.processIdentifier
        stdinHandle = stdinPipe.fileHandleForWriting
        stdoutHandle = stdoutPipe.fileHandleForReading
        stderrHandle = stderrPipe.fileHandleForReading
        phase = .inspecting
        startHeartbeat()
        startReaders()
        notify()
    }

    private func startReaders() {
        guard let stdoutHandle, let stderrHandle else { return }
        let lineContinuation = lineContinuation
        let maximumLineBytes = Self.maximumLineBytes
        let failure: @Sendable (String) -> Void = { [weak self] message in
            Task { @MainActor [weak self] in
                self?.handleProtocolFailure(message)
            }
        }
        let stdoutFinished: @Sendable () -> Void = { [weak self] in
            Task { @MainActor [weak self] in
                self?.stdoutReaderFinished()
            }
        }
        let stderrLine: @Sendable (String) -> Void = { [weak self] line in
            Task { @MainActor [weak self] in
                self?.handleStderrLine(line)
            }
        }

        let stdoutBox = NativeHIDDivertFileHandleBox(stdoutHandle)
        stdoutQueue.async {
            let framer = NativeHIDDivertLineFramer(
                maximumLineBytes: maximumLineBytes
            )
            var discard = false
            while true {
                let data: Data?
                do {
                    data = try stdoutBox.handle.read(upToCount: 64 * 1024)
                } catch {
                    failure("stdout 读取失败：\(error)")
                    break
                }
                guard let data, !data.isEmpty else { break }
                // After a protocol failure keep draining so the helper can
                // finish writing and reach its own restore path instead of
                // blocking on a full stdout pipe.
                if discard { continue }
                let framed = framer.append(data)
                if framed.overflowed {
                    failure("stdout 单行超过 \(maximumLineBytes) 字节")
                    discard = true
                    continue
                }
                for line in framed.lines {
                    if let lineContinuation,
                       case .dropped = lineContinuation.yield(line)
                    {
                        failure("stdout 行缓冲溢出")
                        discard = true
                        break
                    }
                }
            }
            stdoutFinished()
        }

        let stderrBox = NativeHIDDivertFileHandleBox(stderrHandle)
        stderrQueue.async {
            let framer = NativeHIDDivertLineFramer(maximumLineBytes: 8 * 1024)
            while true {
                let data: Data?
                do {
                    data = try stderrBox.handle.read(upToCount: 16 * 1024)
                } catch {
                    break
                }
                guard let data, !data.isEmpty else { break }
                let framed = framer.append(data)
                if framed.overflowed { break }
                for line in framed.lines { stderrLine(line) }
            }
        }
    }

    private func startHeartbeat() {
        heartbeatTask?.cancel()
        let interval = max(1, heartbeatInterval)
        heartbeatTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(interval))
                guard !Task.isCancelled, let self, self.isRunning else { return }
                _ = self.write("heartbeat\n")
            }
        }
    }

    @discardableResult
    private func write(_ line: String) -> Bool {
        guard let stdinHandle, process?.isRunning == true else { return false }
        do {
            try stdinHandle.write(contentsOf: Data(line.utf8))
            return true
        } catch {
            lastError = "helper stdin 写入失败：\(error)"
            notify()
            return false
        }
    }

    // MARK: - Command bookkeeping

    private func ensureIdle() throws {
        guard process == nil else {
            throw NativeHIDDivertHelperError.alreadyRunning
        }
        guard pendingKind == nil, stopWaiters.isEmpty else {
            throw NativeHIDDivertHelperError.busy
        }
    }

    private func begin(_ kind: PendingKind) throws -> UUID {
        guard pendingKind == nil else {
            throw NativeHIDDivertHelperError.busy
        }
        let token = UUID()
        pendingKind = kind
        pendingToken = token
        return token
    }

    private func endPending(_ token: UUID) {
        guard pendingToken == token else { return }
        pendingTimeout?.cancel()
        pendingTimeout = nil
        pendingKind = nil
        pendingToken = nil
    }

    private func scheduleTimeout(
        seconds: TimeInterval,
        token: UUID,
        operation: String
    ) {
        pendingTimeout?.cancel()
        pendingTimeout = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard let self, !Task.isCancelled, self.pendingToken == token else {
                return
            }
            self.failPending(
                .timedOut(operation),
                token: token
            )
        }
    }

    private func failPending(
        _ error: NativeHIDDivertHelperError,
        token: UUID
    ) {
        guard pendingToken == token else { return }
        endPending(token)
        resumePending(throwing: error)
        if isRunning {
            Task { [weak self] in
                guard let self else { return }
                _ = await self.stop()
            }
        }
        notify()
    }

    private func resumePending(throwing error: any Error) {
        lastError = String(describing: error)
        if let preparation {
            self.preparation = nil
            preparation.resume(throwing: error)
        }
        if let inspection {
            self.inspection = nil
            inspection.resume(throwing: error)
        }
        if let arming {
            self.arming = nil
            arming.resume(throwing: error)
        }
        if let queryingStatus {
            self.queryingStatus = nil
            queryingStatus.resume(throwing: error)
        }
        if let recovering {
            self.recovering = nil
            recovering.resume(throwing: error)
        }
    }

    // MARK: - Event decoding

    private func handleLine(_ line: String, generation: UInt64) {
        guard runGeneration == generation else { return }
        guard let data = line.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data),
              let fields = object as? [String: Any],
              let event = fields["event"] as? String
        else {
            handleProtocolFailure("无法解析 stdout JSON：\(line.prefix(120))")
            return
        }

        switch event {
        case "endpoint":
            endpoint = NativeHIDDivertEndpointInfo(
                registryID: Self.string(fields["registryID"]) ?? "",
                vendorID: Self.int(fields["vendorID"]) ?? 0,
                productID: Self.int(fields["productID"]) ?? 0,
                product: Self.string(fields["product"]) ?? "",
                serial: Self.string(fields["serial"]) ?? "",
                locationID: Self.string(fields["locationID"]) ?? ""
            )
        case "device":
            deviceIndex = Self.int(fields["deviceIndex"])
            featureIndex = Self.int(fields["featureIndex"])
            featureVersion = Self.int(fields["featureVersion"])
        case "controls":
            controls.removeAll(keepingCapacity: true)
        case "control":
            guard let cid = Self.hex(fields["cid"]), cid != 0 else {
                handleProtocolFailure("control 事件缺少有效 cid")
                return
            }
            let control = NativeHIDDivertControlInfo(
                index: Self.int(fields["index"]) ?? -1,
                controlID: cid,
                taskID: Self.int(fields["task"]) ?? 0,
                flags: Self.hex(fields["flags"]) ?? 0,
                divertable: Self.bool(fields["divertable"]) ?? false,
                virtual: Self.bool(fields["virtual"]) ?? false,
                persistent: Self.bool(fields["persistent"]) ?? false,
                supportsRawXY: Self.bool(fields["rawXY"]) ?? false,
                reporting: Self.hex(fields["reporting"]),
                diverted: Self.bool(fields["diverted"]),
                remap: Self.string(fields["remap"])
            )
            controls.removeAll { $0.controlID == cid }
            controls.append(control)
            controls.sort { $0.controlID < $1.controlID }
        case "waiting-for-arm":
            guard pendingKind == .prepare, let token = pendingToken else {
                return
            }
            endPending(token)
            phase = .preparing
            let value = inspectionValue()
            preparation?.resume(returning: value)
            preparation = nil
            notify()
        case "manifest":
            manifestPath = Self.string(fields["path"])
        case "armed":
            guard let session = Self.uuid(fields["session"]),
                  let manifest = Self.string(fields["manifest"])
            else {
                handleProtocolFailure("armed 事件缺少 session/manifest")
                return
            }
            let receipt = NativeHIDDivertArmReceipt(
                sessionID: session,
                manifestPath: manifest,
                controlIDs: Self.intArray(fields["controls"]),
                developmentOnly: Self.bool(fields["developmentOnly"]) ?? false
            )
            armReceipt = receipt
            manifestPath = manifest
            if phase != .stopping {
                phase = .armed
            }
            if pendingKind == .arm, let token = pendingToken {
                endPending(token)
            }
            arming?.resume(returning: receipt)
            arming = nil
            notify()
        case "heartbeat":
            break
        case "intent":
            guard let profileID = Self.uuid(fields["profile"]),
                  let version = Self.uint64(fields["version"]),
                  let cid = Self.int(fields["cid"]),
                  cid > 0, cid <= Int(UInt16.max),
                  let phaseName = Self.string(fields["phase"]),
                  let phase = Self.intentPhase(phaseName)
            else {
                handleProtocolFailure("intent 事件字段不完整")
                return
            }
            do {
                let event = try MouseIntentEvent(
                    profileID: profileID,
                    profileVersion: version,
                    controlID: UInt16(cid),
                    phase: phase,
                    deltaX: Double(Self.int(fields["dx"]) ?? 0),
                    deltaY: Double(Self.int(fields["dy"]) ?? 0)
                )
                if let intentContinuation,
                   case .dropped = intentContinuation.yield(
                       (generation: generation, event: event)
                   )
                {
                    handleProtocolFailure("intent 缓冲溢出")
                }
            } catch {
                handleProtocolFailure("intent 事件无效：\(error)")
            }
        case "rawXY":
            break
        case "status":
            let value = NativeHIDDivertStatus(
                state: Self.string(fields["state"]) ?? "unknown",
                active: Self.bool(fields["active"]) ?? false,
                pressedControls: Self.intArray(fields["pressed"]),
                buttonReports: Self.uint64(fields["buttonReports"]) ?? 0,
                rawXYReports: Self.uint64(fields["rawXYReports"]) ?? 0,
                droppedRawXYReports: Self.uint64(fields["droppedRawXYReports"]) ?? 0,
                ignoredForeignControls: Self.uint64(fields["ignoredForeignControls"]) ?? 0,
                overflowed: Self.bool(fields["overflowed"]) ?? false,
                developmentOnly: Self.bool(fields["developmentOnly"]) ?? false,
                manifestPath: Self.string(fields["manifest"]).flatMap {
                    $0.isEmpty ? nil : $0
                }
            )
            lastStatus = value
            if let token = pendingToken, pendingKind == .status {
                endPending(token)
            }
            queryingStatus?.resume(returning: value)
            queryingStatus = nil
            notify()
        case "restore":
            guard let restored = Self.bool(fields["restored"]) else {
                handleProtocolFailure("restore 事件缺少 restored")
                return
            }
            let receipt = restoreReceipt(from: fields, restored: restored)
            restoreReceipt = receipt
            onRestore(receipt)
            if restored {
                lastError = nil
                phase = .restored
            } else {
                phase = .failed("恢复未验证：\(receipt.detail)")
            }
            notify()
        case "recovery":
            guard let restored = Self.bool(fields["restored"]) else {
                handleProtocolFailure("recovery 事件缺少 restored")
                return
            }
            var receipt = restoreReceipt(from: fields, restored: restored)
            receipt = NativeHIDDivertRestoreReceipt(
                sessionID: nil,
                reason: "recover",
                restored: receipt.restored,
                detail: receipt.detail,
                manifestPath: receipt.manifestPath,
                receiptPath: receipt.receiptPath,
                results: receipt.results
            )
            restoreReceipt = receipt
            onRestore(receipt)
            if restored {
                lastError = nil
                phase = .restored
            } else {
                phase = .failed("恢复未验证：\(receipt.detail)")
            }
            if let token = pendingToken, pendingKind == .recover {
                endPending(token)
            }
            recovering?.resume(returning: receipt)
            recovering = nil
            notify()
        case "already-armed":
            if pendingKind == .arm, let token = pendingToken {
                endPending(token)
            }
            arming?.resume(throwing: NativeHIDDivertHelperError.alreadyArmed)
            arming = nil
            lastError = NativeHIDDivertHelperError.alreadyArmed.description
            notify()
        default:
            // Unknown events are retained as diagnostics but never treated as
            // state. The helper may add events without breaking older clients.
            appendStderr("ignored event: \(event)")
        }
    }

    private func restoreReceipt(
        from fields: [String: Any],
        restored: Bool
    ) -> NativeHIDDivertRestoreReceipt {
        let results = (fields["results"] as? [[String: Any]] ?? []).compactMap {
            item -> NativeHIDDivertRestoreResult? in
            guard let cid = Self.int(item["cid"]), cid > 0, cid <= Int(UInt16.max)
            else { return nil }
            return NativeHIDDivertRestoreResult(
                controlID: UInt16(cid),
                outcome: Self.string(item["outcome"]) ?? "unknown",
                detail: Self.string(item["detail"]) ?? ""
            )
        }
        return NativeHIDDivertRestoreReceipt(
            sessionID: Self.uuid(fields["session"]),
            reason: Self.string(fields["reason"]) ?? "unknown",
            restored: restored,
            detail: Self.string(fields["detail"]) ?? "",
            manifestPath: Self.string(fields["manifest"]),
            receiptPath: Self.string(fields["receipt"]),
            results: results
        )
    }

    private func inspectionValue() -> NativeHIDDivertInspection {
        NativeHIDDivertInspection(
            endpoint: endpoint,
            deviceIndex: deviceIndex,
            featureIndex: featureIndex,
            featureVersion: featureVersion,
            controls: controls
        )
    }

    private func handleStderrLine(_ line: String) {
        appendStderr(line)
        if line.contains("arm failed:") {
            if let token = pendingToken, pendingKind == .arm {
                endPending(token)
            }
            let message = line.trimmingCharacters(in: .whitespacesAndNewlines)
            lastError = message
            phase = .failed(message)
            arming?.resume(
                throwing: NativeHIDDivertHelperError.helperReported(message)
            )
            arming = nil
            notify()
            Task { [weak self] in
                guard let self else { return }
                _ = await self.stop()
            }
        } else if line.contains("restore failed:") {
            lastError = line.trimmingCharacters(in: .whitespacesAndNewlines)
            notify()
        }
    }

    private func appendStderr(_ line: String) {
        stderrTail.append(line)
        stderrTail.append("\n")
        if stderrTail.utf8.count > 8 * 1024 {
            stderrTail = String(stderrTail.suffix(4 * 1024))
        }
    }

    private func handleProtocolFailure(_ message: String) {
        lastError = message
        if let token = pendingToken {
            endPending(token)
        }
        resumePending(
            throwing: NativeHIDDivertHelperError.protocolViolation(message)
        )
        if isRunning {
            Task { [weak self] in
                guard let self else { return }
                _ = await self.stop()
            }
        }
        notify()
    }

    // MARK: - Exit and cleanup

    private func stdoutReaderFinished() {
        stdoutDrained = true
        let task = lineTask
        lineContinuation?.finish()
        lineContinuation = nil
        Task { @MainActor [weak self] in
            _ = await task?.value
            self?.finalizeExitIfReady()
        }
    }

    private func processDidTerminate(status: Int32) {
        pendingExitStatus = status
        lastExitStatus = status
        if restoreReceipt?.restored == true {
            phase = .restored
        }
        finalizeExitIfReady()
        notify()
    }

    private func finalizeExitIfReady() {
        guard let status = pendingExitStatus, stdoutDrained else { return }
        pendingExitStatus = nil
        heartbeatTask?.cancel()
        heartbeatTask = nil
        stopTimeout?.cancel()
        stopTimeout = nil
        intentContinuation?.finish()
        intentContinuation = nil
        // Let the single ordered consumer drain already-buffered up/cancel
        // events. Cancelling here could strand a remote held button.
        intentTask = nil

        if let token = pendingToken {
            endPending(token)
        }

        let inspectionError = NativeHIDDivertHelperError.helperExited(
            status: status,
            diagnostic: stderrTail.trimmingCharacters(in: .whitespacesAndNewlines)
        )
        if let preparation {
            self.preparation = nil
            preparation.resume(throwing: inspectionError)
        }
        if let inspection {
            self.inspection = nil
            if status == 0 {
                inspection.resume(returning: inspectionValue())
            } else {
                inspection.resume(throwing: inspectionError)
            }
        }
        if let arming {
            self.arming = nil
            arming.resume(throwing: inspectionError)
        }
        if let queryingStatus {
            self.queryingStatus = nil
            queryingStatus.resume(throwing: inspectionError)
        }
        if let recovering {
            self.recovering = nil
            if status == 0, let receipt = restoreReceipt {
                recovering.resume(returning: receipt)
            } else {
                recovering.resume(throwing: inspectionError)
            }
        }

        switch phase {
        case .restored:
            break
        case .stopping:
            if let receipt = restoreReceipt {
                phase = receipt.restored ? .restored : .failed(
                    "恢复未验证：\(receipt.detail)"
                )
            } else if armReceipt == nil {
                phase = .restored
            } else {
                phase = .failed(
                    "helper 已退出但没有恢复 receipt；manifest 保留给 --recover。"
                )
            }
        case .failed:
            break
        default:
            if armReceipt != nil {
                phase = .failed(
                    "helper 在 arm 后退出（status \(status)），未验证恢复。"
                )
            } else if status != 0 {
                phase = .failed(
                    "helper 在准备阶段退出（status \(status)）：\(stderrTail.trimmingCharacters(in: .whitespacesAndNewlines))"
                )
            } else {
                phase = .restored
            }
        }

        let outcome = stopOutcomeAfterExit(status: status)
        stopWaiters.forEach { $0.resume(returning: outcome) }
        stopWaiters.removeAll()
        cleanupAfterExit()
        notify()
    }

    private func stopOutcomeAfterExit(status: Int32) -> NativeHIDDivertStopOutcome {
        if let receipt = restoreReceipt {
            return receipt.restored ? .restored(receipt) : .restorePending(receipt)
        }
        if armReceipt == nil {
            return .restoredWithoutDivert
        }
        return .exitedWithoutReceipt(status: status)
    }

    private func terminalOutcome() -> NativeHIDDivertStopOutcome {
        if let receipt = restoreReceipt {
            return receipt.restored ? .restored(receipt) : .restorePending(receipt)
        }
        if armReceipt != nil {
            return .exitedWithoutReceipt(status: lastExitStatus ?? -1)
        }
        return .notRunning
    }

    private func cleanupAfterExit() {
        process = nil
        processIdentifier = nil
        stdinHandle = nil
        try? stdoutHandle?.close()
        try? stderrHandle?.close()
        stdoutHandle = nil
        stderrHandle = nil
        heartbeatTask?.cancel()
        heartbeatTask = nil
        stopTimeout?.cancel()
        stopTimeout = nil
        lineContinuation?.finish()
        lineContinuation = nil
        lineTask?.cancel()
        lineTask = nil
        intentContinuation?.finish()
        intentContinuation = nil
        intentTask = nil
    }

    private func resetRunState() {
        endpoint = nil
        deviceIndex = nil
        featureIndex = nil
        featureVersion = nil
        controls.removeAll(keepingCapacity: true)
        armReceipt = nil
        restoreReceipt = nil
        lastStatus = nil
        lastError = nil
        stderrTail = ""
        manifestPath = nil
        pendingExitStatus = nil
        stdoutDrained = false
        lastExitStatus = nil
    }

    private func notify() {
        onStateChange()
    }

    // MARK: - Field helpers

    private static func string(_ value: Any?) -> String? {
        value as? String
    }

    private static func int(_ value: Any?) -> Int? {
        if let number = value as? NSNumber { return number.intValue }
        if let string = value as? String { return Int(string) }
        return nil
    }

    private static func uint64(_ value: Any?) -> UInt64? {
        if let number = value as? NSNumber { return number.uint64Value }
        if let string = value as? String { return UInt64(string) }
        return nil
    }

    private static func hex(_ value: Any?) -> UInt16? {
        if let number = value as? NSNumber { return number.uint16Value }
        guard let string = value as? String else { return nil }
        if string.hasPrefix("0x") || string.hasPrefix("0X") {
            return UInt16(string.dropFirst(2), radix: 16)
        }
        return UInt16(string)
    }

    private static func bool(_ value: Any?) -> Bool? {
        if let value = value as? Bool { return value }
        if let number = value as? NSNumber { return number.boolValue }
        return nil
    }

    private static func intArray(_ value: Any?) -> [UInt16] {
        (value as? [Any] ?? []).compactMap { item in
            guard let value = int(item), value > 0, value <= Int(UInt16.max)
            else { return nil }
            return UInt16(value)
        }
    }

    private static func uuid(_ value: Any?) -> UUID? {
        guard let string = value as? String else { return nil }
        return UUID(uuidString: string)
    }

    private static func intentPhase(_ value: String) -> MouseIntentPhase? {
        switch value {
        case "down": .down
        case "up": .up
        case "gesture": .gesture
        case "cancel": .cancel
        default: nil
        }
    }
}

private final class NativeHIDDivertFileHandleBox: @unchecked Sendable {
    let handle: FileHandle

    init(_ handle: FileHandle) {
        self.handle = handle
    }
}

private struct NativeHIDDivertFramedLines {
    let lines: [String]
    let overflowed: Bool
}

private final class NativeHIDDivertLineFramer: @unchecked Sendable {
    private let maximumLineBytes: Int
    private var buffer = Data()
    private var overflowed = false

    init(maximumLineBytes: Int) {
        self.maximumLineBytes = maximumLineBytes
    }

    func append(_ data: Data) -> NativeHIDDivertFramedLines {
        guard !overflowed else {
            return NativeHIDDivertFramedLines(lines: [], overflowed: true)
        }
        buffer.append(data)
        var lines: [String] = []
        while let newline = buffer.firstIndex(of: 0x0A) {
            let line = buffer[buffer.startIndex..<newline]
            buffer.removeSubrange(buffer.startIndex...newline)
            if line.count > maximumLineBytes {
                overflowed = true
                buffer.removeAll()
                return NativeHIDDivertFramedLines(lines: [], overflowed: true)
            }
            if !line.isEmpty {
                lines.append(String(decoding: line, as: UTF8.self))
            }
        }
        if buffer.count > maximumLineBytes {
            overflowed = true
            buffer.removeAll()
            return NativeHIDDivertFramedLines(lines: [], overflowed: true)
        }
        return NativeHIDDivertFramedLines(lines: lines, overflowed: false)
    }
}
