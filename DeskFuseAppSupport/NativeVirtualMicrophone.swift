#if canImport(CAudioRing)

import CAudioRing
import DeskFuseCore
import Foundation
import Synchronization

public enum NativeVirtualMicrophoneError: Error, Equatable, Sendable {
    case invalidEndpoint(String)
    case invalidConfiguration(String)
    case alreadyOpen
    case notOpen
    case frameMismatch(String)
    case ringUnavailable(String)
    case brokerUnavailable(String)
    case securityUnavailable(String)
    case writeFailed(String)
}

extension NativeVirtualMicrophoneError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case let .invalidEndpoint(reason):
            return "虚拟麦克风端点无效：\(reason)"
        case let .invalidConfiguration(reason):
            return "虚拟麦克风配置无效：\(reason)"
        case .alreadyOpen:
            return "虚拟麦克风发布端已经打开"
        case .notOpen:
            return "虚拟麦克风发布端尚未打开"
        case let .frameMismatch(reason):
            return "收到的 PCM 与当前虚拟麦克风不一致：\(reason)"
        case let .ringUnavailable(reason):
            return "虚拟麦克风共享内存不可用：\(reason)"
        case let .brokerUnavailable(reason):
            return "虚拟麦克风安全 broker 不可用：\(reason)"
        case let .securityUnavailable(reason):
            return "虚拟麦克风安全门禁拒绝了本次绑定：\(reason)"
        case let .writeFailed(reason):
            return "写入虚拟麦克风失败：\(reason)"
        }
    }
}

/// A playback endpoint bound to one main session. The publisher never derives
/// this from a connection cache; the caller must pass the current main-session
/// binding explicitly. A stale binding must be rejected before reopening.
public struct NativeVirtualMicrophoneEndpoint: Equatable, Sendable {
    public let peer: AudioPeerID
    public let mainSessionID: UInt64
    public let mainGeneration: UInt64
    public let audioSessionID: AudioSessionID
    public let direction: AudioDirection
    public let endpoint: AudioEndpoint

    public init(
        peer: AudioPeerID,
        mainSessionID: UInt64,
        mainGeneration: UInt64,
        audioSessionID: AudioSessionID,
        direction: AudioDirection = .playback,
        endpoint: AudioEndpoint = .virtualMicrophone
    ) throws {
        guard mainSessionID != 0 else {
            throw NativeVirtualMicrophoneError.invalidEndpoint("主会话 id 不能为 0")
        }
        guard direction == .playback else {
            throw NativeVirtualMicrophoneError.invalidEndpoint("虚拟麦克风只接收 playback 方向")
        }
        guard endpoint == .virtualMicrophone else {
            throw NativeVirtualMicrophoneError.invalidEndpoint("端点必须是 virtualMicrophone")
        }
        self.peer = peer
        self.mainSessionID = mainSessionID
        self.mainGeneration = mainGeneration
        self.audioSessionID = audioSessionID
        self.direction = direction
        self.endpoint = endpoint
    }

    func validate() throws {
        guard mainSessionID != 0 else {
            throw NativeVirtualMicrophoneError.invalidEndpoint("主会话 id 不能为 0")
        }
        guard direction == .playback, endpoint == .virtualMicrophone else {
            throw NativeVirtualMicrophoneError.invalidEndpoint("不是虚拟麦克风 playback 端点")
        }
    }
}

public struct NativeVirtualMicrophoneConfiguration: Equatable, Sendable {
    public var channelCount: Int
    public var capacityFrames: Int
    public var deviceUID: String

    public init(
        channelCount: Int = 2,
        capacityFrames: Int = 24_000,
        deviceUID: String? = nil
    ) {
        self.channelCount = channelCount
        self.capacityFrames = capacityFrames
        self.deviceUID = deviceUID ?? String(cString: dfar_default_device_uid())
    }

    func validated() throws -> NativeVirtualMicrophoneConfiguration {
        guard (1 ... 2).contains(channelCount) else {
            throw NativeVirtualMicrophoneError.invalidConfiguration("声道数必须是 1 或 2")
        }
        guard (480 ... 480_000).contains(capacityFrames) else {
            throw NativeVirtualMicrophoneError.invalidConfiguration("ring 容量必须在 480...480000 帧")
        }
        // Only the root broker can create the unlinked ring and hand out its descriptor.
        // Callers cannot choose a shared-memory path.
        guard !deviceUID.isEmpty, deviceUID.utf8.count < 64 else {
            throw NativeVirtualMicrophoneError.invalidConfiguration("device UID 长度无效")
        }
        guard deviceUID == String(cString: dfar_default_device_uid()) else {
            throw NativeVirtualMicrophoneError.invalidConfiguration(
                "device UID 必须与 v2 HAL 驱动一致"
            )
        }
        return self
    }
}

public struct NativeVirtualMicrophoneStatistics: Equatable, Sendable {
    public let framesWritten: UInt64
    public let framesDropped: UInt64
    public let overrunFrames: UInt64
    public let overrunEvents: UInt64
    public let discardedFrames: UInt64
    public let capacityFrames: UInt64
    public let writerGeneration: UInt64
    public let brokerGeneration: UInt64
    public let channelCount: Int
    public let sampleRate: Int
    public let slotFrames: Int
    public let slotCount: Int
    public let readerPresent: Bool
    public let publisherOpen: Bool
}

/// Explicit publisher for the v2 HAL ring.
///
/// Initialization is inert. `open` asks the root broker for a sealed,
/// already-unlinked shared-memory descriptor; `write` is a bounded
/// single-writer append; and `close` marks the writer closed before unmapping
/// and releasing the broker lease. There is no direct `shm_open` path and no
/// static initializer that opens a ring. This type never inspects or installs
/// an existing HAL driver.
///
/// The publisher is not a real-time HAL callback. `Swift.Mutex` may block, and
/// every entry point here is intended for the audio pipeline thread only.
/// Accumulates drift-adjusted PCM chunks (e.g. 959 or 961 frames) and emits
/// exact multiples of `slotFrames` so the C shared-memory ring never pads
/// partial tail slots with zero samples.
internal struct NativeVirtualMicrophoneSlotAligner: Sendable {
    let slotFrames: Int
    private(set) var pendingSamples: [Float] = []

    init(slotFrames: Int = Int(DFAR_SLOT_FRAMES)) {
        self.slotFrames = max(1, slotFrames)
    }

    mutating func reset() {
        pendingSamples.removeAll(keepingCapacity: false)
    }

    mutating func enqueue(
        _ samples: [Float],
        channelCount: Int,
        flush: (UnsafeBufferPointer<Float>, Int) throws -> Void
    ) rethrows {
        let frames = samples.count / channelCount
        guard frames > 0 else { return }
        if pendingSamples.isEmpty && frames % slotFrames == 0 {
            try samples.withUnsafeBufferPointer { buffer in
                try flush(buffer, frames)
            }
            return
        }
        pendingSamples.append(contentsOf: samples)
        let totalFrames = pendingSamples.count / channelCount
        let alignedFrames = (totalFrames / slotFrames) * slotFrames
        guard alignedFrames > 0 else { return }
        let alignedSamples = alignedFrames * channelCount
        try pendingSamples.withUnsafeBufferPointer { buffer in
            let prefix = UnsafeBufferPointer(start: buffer.baseAddress, count: alignedSamples)
            try flush(prefix, alignedFrames)
        }
        pendingSamples.removeFirst(alignedSamples)
    }
}

public final class NativeVirtualMicrophonePublisher: @unchecked Sendable {
    private struct State {
        var handle: OpaquePointer?
        var configuration: NativeVirtualMicrophoneConfiguration?
        var endpoint: NativeVirtualMicrophoneEndpoint?
        var aligner = NativeVirtualMicrophoneSlotAligner()
        var framesWritten: UInt64 = 0
        var framesDropped: UInt64 = 0
    }

    private let state = Mutex(State())

    public init() {}

    deinit {
        close()
    }

    public var isOpen: Bool {
        state.withLock { state in
            guard let handle = state.handle else { return false }
            var raw = dfar_publisher_statistics()
            return dfar_publisher_statistics_get(handle, &raw) == DFAR_OK &&
                raw.publisher_open != 0
        }
    }

    public var boundEndpoint: NativeVirtualMicrophoneEndpoint? {
        state.withLock { $0.endpoint }
    }

    public func matches(_ endpoint: NativeVirtualMicrophoneEndpoint) -> Bool {
        state.withLock { current in
            guard let bound = current.endpoint else { return false }
            return bound == endpoint
        }
    }

    public func open(
        endpoint: NativeVirtualMicrophoneEndpoint,
        configuration: NativeVirtualMicrophoneConfiguration = NativeVirtualMicrophoneConfiguration()
    ) throws {
        try endpoint.validate()
        let configuration = try configuration.validated()

        try state.withLock { state in
            guard state.handle == nil else {
                throw NativeVirtualMicrophoneError.alreadyOpen
            }

            var error = dfar_error()
            var handle: OpaquePointer?
            let status = configuration.deviceUID.withCString { deviceUID in
                var options = dfar_publisher_options()
                options.device_uid = deviceUID
                options.sample_rate = UInt32(AudioSessionParameters.sampleRate)
                options.channel_count = UInt32(configuration.channelCount)
                options.capacity_frames = UInt32(configuration.capacityFrames)
                options.audio_session_id = endpoint.audioSessionID.rawValue
                options.main_session_id = endpoint.mainSessionID
                options.main_generation = endpoint.mainGeneration
                return dfar_publisher_open(&options, &handle, &error)
            }
            guard status == DFAR_OK, let handle else {
                throw Self.map(status: status, error: &error)
            }
            state.handle = handle
            state.configuration = configuration
            state.endpoint = endpoint
            state.aligner.reset()
            state.framesWritten = 0
            state.framesDropped = 0
        }
    }

    /// Bounded single-writer append. Not real-time safe: the Swift mutex can
    /// block and the C ring may drop a whole packet when the reader is behind.
    /// The frame's channel count must match the opened ring; no implicit
    /// resampling or channel conversion is performed. Call from the audio
    /// pipeline, never from a HAL I/O callback.
    public func write(_ frame: AudioPCMFrame) throws {
        try state.withLock { state in
            try Self.writeLocked(frame, state: &state)
        }
    }

    /// Writes only if the publisher is still bound to the same endpoint. The
    /// check and append happen under one lock so a concurrent close/reopen
    /// cannot redirect a stale media session into a new main session.
    public func write(
        _ frame: AudioPCMFrame,
        ifBoundTo endpoint: NativeVirtualMicrophoneEndpoint
    ) throws {
        try state.withLock { state in
            guard state.handle != nil else {
                throw NativeVirtualMicrophoneError.notOpen
            }
            guard state.endpoint == endpoint else {
                throw NativeVirtualMicrophoneError.invalidEndpoint(
                    "发布端已绑定其它主会话/音频会话"
                )
            }
            try Self.writeLocked(frame, state: &state)
        }
    }

    public func writeSilence(frames: Int) throws {
        guard frames >= 0, frames <= Int(UInt32.max) else {
            throw NativeVirtualMicrophoneError.frameMismatch("静音帧数无效")
        }
        try state.withLock { state in
            guard let handle = state.handle else {
                throw NativeVirtualMicrophoneError.notOpen
            }
            state.aligner.reset()
            var result = dfar_write_result()
            let status = dfar_publisher_write_silence(handle, UInt32(frames), &result)
            guard status == DFAR_OK else {
                throw Self.writeError(status)
            }
            state.framesWritten &+= result.frames_written
            state.framesDropped &+= result.frames_dropped
        }
    }

    public func keepalive() throws {
        try state.withLock { state in
            guard let handle = state.handle else {
                throw NativeVirtualMicrophoneError.notOpen
            }
            let status = dfar_publisher_keepalive(handle)
            guard status == DFAR_OK else {
                throw Self.writeError(status)
            }
        }
    }

    public var statistics: NativeVirtualMicrophoneStatistics? {
        state.withLock { state in
            guard let handle = state.handle else { return nil }
            var raw = dfar_publisher_statistics()
            guard dfar_publisher_statistics_get(handle, &raw) == DFAR_OK else {
                return nil
            }
            return NativeVirtualMicrophoneStatistics(
                framesWritten: raw.frames_written,
                framesDropped: raw.frames_dropped,
                overrunFrames: raw.overrun_frames,
                overrunEvents: raw.overrun_events,
                discardedFrames: raw.discarded_frames,
                capacityFrames: raw.capacity_frames,
                writerGeneration: raw.writer_generation,
                brokerGeneration: raw.broker_generation,
                channelCount: Int(raw.channel_count),
                sampleRate: Int(raw.sample_rate),
                slotFrames: Int(raw.slot_frames),
                slotCount: Int(raw.slot_count),
                readerPresent: raw.reader_present != 0,
                publisherOpen: raw.publisher_open != 0
            )
        }
    }

    public var hasLiveReader: Bool {
        statistics?.readerPresent == true
    }

    public func close() {
        state.withLock { state in
            if let handle = state.handle {
                dfar_publisher_close(handle)
            }
            state.handle = nil
            state.configuration = nil
            state.endpoint = nil
            state.aligner.reset()
        }
    }

    private static func map(
        status: dfar_status,
        error: inout dfar_error
    ) -> NativeVirtualMicrophoneError {
        switch status {
        case DFAR_ERR_ALREADY_OPEN:
            return .alreadyOpen
        case DFAR_ERR_INVALID_ARGUMENT, DFAR_ERR_INVALID_LAYOUT:
            return .invalidConfiguration(String(cString: dfar_error_message(&error)))
        case DFAR_ERR_NOT_OPEN, DFAR_ERR_CLOSED:
            return .notOpen
        case DFAR_ERR_BROKER:
            return .brokerUnavailable(String(cString: dfar_error_message(&error)))
        case DFAR_ERR_INSECURE, DFAR_ERR_SECURITY:
            return .securityUnavailable(String(cString: dfar_error_message(&error)))
        case DFAR_ERR_BUSY, DFAR_ERR_STALE, DFAR_ERR_SYSTEM:
            return .ringUnavailable(String(cString: dfar_error_message(&error)))
        default:
            return .writeFailed(String(cString: dfar_error_message(&error)))
        }
    }

    private static func writeError(_ status: dfar_status) -> NativeVirtualMicrophoneError {
        switch status {
        case DFAR_ERR_CLOSED, DFAR_ERR_STALE:
            return .notOpen
        case DFAR_ERR_INVALID_ARGUMENT:
            return .frameMismatch("共享内存拒绝该 PCM 或静音块")
        default:
            return .writeFailed("共享内存写入被拒绝")
        }
    }

    private static func writeLocked(
        _ frame: AudioPCMFrame,
        state: inout State
    ) throws {
        guard let handle = state.handle,
              let configuration = state.configuration
        else {
            throw NativeVirtualMicrophoneError.notOpen
        }
        guard frame.sampleRate == AudioSessionParameters.sampleRate else {
            throw NativeVirtualMicrophoneError.frameMismatch("采样率不是 48 kHz")
        }
        guard frame.channelCount == configuration.channelCount,
              frame.samples.count % configuration.channelCount == 0
        else {
            throw NativeVirtualMicrophoneError.frameMismatch(
                "需要 \(configuration.channelCount) 声道"
            )
        }
        let frames = frame.samples.count / configuration.channelCount
        guard frames > 0, frames <= Int(UInt32.max) else {
            throw NativeVirtualMicrophoneError.frameMismatch("帧数无效")
        }
        var written: UInt64 = 0
        var dropped: UInt64 = 0
        try state.aligner.enqueue(frame.samples, channelCount: configuration.channelCount) { buffer, alignedFrames in
            var result = dfar_write_result()
            let status = dfar_publisher_write(handle, buffer.baseAddress, UInt32(alignedFrames), &result)
            guard status == DFAR_OK else {
                throw writeError(status)
            }
            written &+= result.frames_written
            dropped &+= result.frames_dropped
        }
        state.framesWritten &+= written
        state.framesDropped &+= dropped
    }
}

/// Adapts `AudioSinkSession` PCM to the v2 shared-memory publisher.
///
/// The sink is created for one endpoint/main-session binding. It never opens a
/// device, enumerates HAL objects, or reads an installed driver. Dropping the
/// sink does not close the publisher; the owner decides the session lifetime.
/// `render` is a pipeline entry point, not a real-time HAL callback.
public final class NativeVirtualMicrophoneRenderSink: AudioRenderSink, @unchecked Sendable {
    private let publisher: NativeVirtualMicrophonePublisher
    private let binding: NativeVirtualMicrophoneEndpoint
    private let codecAvailability: AudioCodecAvailability

    public init(
        publisher: NativeVirtualMicrophonePublisher,
        binding: NativeVirtualMicrophoneEndpoint,
        codecAvailability: AudioCodecAvailability = .notLinked
    ) throws {
        try binding.validate()
        self.publisher = publisher
        self.binding = binding
        self.codecAvailability = codecAvailability
    }

    public var integration: AudioIntegrationStatus {
        let statistics = publisher.statistics
        return AudioIntegrationStatus(
            codec: codecAvailability,
            captureHALAttached: false,
            // This means the app holds a sealed broker/publisher lease for the
            // virtual render path. It is not a physical output HAL attachment.
            renderHALAttached: statistics?.publisherOpen == true,
            virtualDriverAttached: statistics?.readerPresent == true
        )
    }

    /// Not real-time safe: `publisher.write` takes a Swift mutex. Call it from
    /// the audio pipeline, never from `DoIOOperation`.
    public func render(_ frame: AudioPCMFrame, nowNanos: UInt64) throws {
        _ = nowNanos
        try publisher.write(frame, ifBoundTo: binding)
    }
}

#endif
