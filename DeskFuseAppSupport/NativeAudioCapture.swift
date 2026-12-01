import AVFoundation
import AudioToolbox
import CAudioRing
import CoreAudio
import DeskFuseCore
import Foundation
import Synchronization

public enum NativeAudioPermission: Sendable, Equatable {
    case notDetermined
    case denied
    case restricted
    case authorized
}

public enum NativeAudioCaptureError: Error, Equatable, Sendable {
    case invalidConfiguration(String)
    case permissionNotDetermined
    case permissionDenied
    case permissionRestricted
    case noInputDevice
    case deviceUnavailable(String)
    case alreadyRunning
    case coreAudio(operation: String, status: OSStatus)
}

extension NativeAudioCaptureError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case let .invalidConfiguration(reason):
            return "采集配置无效：\(reason)"
        case .permissionNotDetermined:
            return "尚未授予麦克风权限；需要用户明确授权后才能开始采集"
        case .permissionDenied:
            return "麦克风权限已被拒绝，请在系统设置中允许 DeskFuse 使用麦克风"
        case .permissionRestricted:
            return "当前系统限制麦克风访问"
        case .noInputDevice:
            return "没有可用的麦克风输入设备"
        case let .deviceUnavailable(uid):
            return "选择的麦克风已不可用：\(uid)"
        case .alreadyRunning:
            return "麦克风采集已经启动"
        case let .coreAudio(operation, status):
            return "CoreAudio 操作失败（\(operation)，OSStatus \(status)）"
        }
    }
}

public struct NativeAudioInputDevice: Equatable, Sendable, Identifiable {
    public let deviceID: AudioDeviceID
    public let uid: String
    public let name: String

    public var id: String { uid }
}

public struct NativeAudioCaptureConfiguration: Equatable, Sendable {
    public var channelCount: Int
    public var frameDuration: AudioFrameDuration
    public var maximumQueuedFrames: Int
    public var deviceUID: String?
    public var muted: Bool

    public init(
        channelCount: Int = 1,
        frameDuration: AudioFrameDuration = .ms20,
        maximumQueuedFrames: Int = 8,
        deviceUID: String? = nil,
        muted: Bool = false
    ) {
        self.channelCount = channelCount
        self.frameDuration = frameDuration
        self.maximumQueuedFrames = maximumQueuedFrames
        self.deviceUID = deviceUID
        self.muted = muted
    }

    public var samplesPerFrame: Int {
        frameDuration.samples(at: AudioSessionParameters.sampleRate) * channelCount
    }

    func validate() throws {
        guard (1 ... 2).contains(channelCount) else {
            throw NativeAudioCaptureError.invalidConfiguration("声道数必须在 1...2")
        }
        guard (1 ... 64).contains(maximumQueuedFrames) else {
            throw NativeAudioCaptureError.invalidConfiguration("队列帧数必须在 1...64")
        }
    }
}

public struct NativeAudioCaptureStatistics: Equatable, Sendable {
    public let appendedFrames: Int
    public let droppedFrames: Int
    public let deliveredFrames: Int
    public let renderErrors: Int
    public let overrunDrops: Int
    public let queuedFrames: Int

    public init(
        appendedFrames: Int = 0,
        droppedFrames: Int = 0,
        deliveredFrames: Int = 0,
        renderErrors: Int = 0,
        overrunDrops: Int = 0,
        queuedFrames: Int = 0
    ) {
        self.appendedFrames = appendedFrames
        self.droppedFrames = droppedFrames
        self.deliveredFrames = deliveredFrames
        self.renderErrors = renderErrors
        self.overrunDrops = overrunDrops
        self.queuedFrames = queuedFrames
    }
}

/// CoreAudio input adapter for the Phase 1 audio core.
///
/// Nothing here touches a device until `start()` is called. `start()` also
/// never asks for permission: it reports `.permissionNotDetermined` so the app
/// can present its own explanation and call `requestMicrophonePermission()`
/// from an explicit user action.
///
/// The HAL output unit is configured in input-only mode using the hardware's
/// native sample rate and channel count (Float32 interleaved). Any channel
/// downmix/upmix and sample-rate conversion to 48 kHz happen in a preallocated
/// callback-thread converter (`AudioConverterRef` when needed) with zero
/// heap allocation. Frames are accumulated in a bounded ring and sliced into
/// the configured 5/10/20 ms size.
public final class NativeAudioCapture: AudioCaptureSource, @unchecked Sendable {
    public let configuration: NativeAudioCaptureConfiguration

    private static let maximumFramesPerSlice = 4_096
    private static let consecutiveRenderErrorThreshold = 5

    private struct State {
        var audioUnit: AudioUnitBox?
        var callbackContext: CallbackContext?
        var generation: UInt64 = 0
        var isRunning = false
        var muted = false
        var deviceUID: String?
        var buffer: [Float]
        var capacity: Int
        var samplesPerFrame: Int
        var readIndex = 0
        var writeIndex = 0
        var count = 0
        var appendedFrames = 0
        var droppedFrames = 0
        var deliveredFrames = 0
        var renderErrors = 0
        var consecutiveRenderErrors = 0
        var lastRenderStatus: OSStatus = noErr
        var overrunDrops = 0

        init(capacity: Int, samplesPerFrame: Int) {
            buffer = [Float](repeating: 0, count: capacity)
            self.capacity = capacity
            self.samplesPerFrame = samplesPerFrame
        }

        mutating func clearQueue() {
            readIndex = 0
            writeIndex = 0
            count = 0
        }

        /// Appends interleaved samples. Overflow drops the oldest whole frames
        /// so channel alignment and the fixed-frame contract are preserved.
        mutating func append(_ source: UnsafePointer<Float>, sampleCount: Int) {
            guard sampleCount > 0, samplesPerFrame > 0 else { return }
            appendedFrames += sampleCount / samplesPerFrame

            if sampleCount >= capacity {
                let keep = capacity / samplesPerFrame * samplesPerFrame
                let offset = sampleCount - keep
                droppedFrames += (sampleCount - keep) / samplesPerFrame
                clearQueue()
                for index in 0 ..< keep {
                    buffer[index] = muted ? 0 : source[offset + index]
                }
                writeIndex = keep % capacity
                count = keep
                return
            }

            let overflow = count + sampleCount - capacity
            if overflow > 0 {
                let framesToDrop = (overflow + samplesPerFrame - 1) / samplesPerFrame
                let samplesToDrop = min(framesToDrop * samplesPerFrame, count)
                readIndex = (readIndex + samplesToDrop) % capacity
                count -= samplesToDrop
                droppedFrames += samplesToDrop / samplesPerFrame
            }

            for index in 0 ..< sampleCount {
                buffer[writeIndex] = muted ? 0 : source[index]
                writeIndex += 1
                if writeIndex == capacity {
                    writeIndex = 0
                }
                count += 1
            }
        }

        mutating func takeFrame() -> [Float]? {
            guard count >= samplesPerFrame, samplesPerFrame > 0 else { return nil }
            var frame = [Float](repeating: 0, count: samplesPerFrame)
            for index in 0 ..< samplesPerFrame {
                frame[index] = buffer[readIndex]
                readIndex += 1
                if readIndex == capacity {
                    readIndex = 0
                }
            }
            count -= samplesPerFrame
            deliveredFrames += 1
            return frame
        }
    }

    private let state: Mutex<State>
    private let lifecycle = Mutex(())

    public init(configuration: NativeAudioCaptureConfiguration = .init()) throws {
        try configuration.validate()
        self.configuration = configuration
        let samplesPerFrame = configuration.samplesPerFrame
        let capacity = configuration.maximumQueuedFrames * samplesPerFrame
        var initial = State(capacity: capacity, samplesPerFrame: samplesPerFrame)
        initial.muted = configuration.muted
        state = Mutex(initial)
    }

    deinit {
        stop()
    }

    public var integration: AudioIntegrationStatus {
        let running = state.withLock { $0.isRunning }
        return AudioIntegrationStatus(
            codec: OpusCodec.linkedAvailability,
            captureHALAttached: running,
            renderHALAttached: false,
            virtualDriverAttached: false
        )
    }

    public var isRunning: Bool {
        state.withLock { $0.isRunning }
    }

    public var currentDeviceUID: String? {
        state.withLock { $0.deviceUID }
    }

    public var statistics: NativeAudioCaptureStatistics {
        state.withLock { state in
            NativeAudioCaptureStatistics(
                appendedFrames: state.appendedFrames,
                droppedFrames: state.droppedFrames,
                deliveredFrames: state.deliveredFrames,
                renderErrors: state.renderErrors,
                overrunDrops: state.overrunDrops,
                queuedFrames: state.samplesPerFrame > 0
                    ? state.count / state.samplesPerFrame
                    : 0
            )
        }
    }

    public var permission: NativeAudioPermission {
        Self.microphonePermission
    }

    public static var microphonePermission: NativeAudioPermission {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            return .authorized
        case .denied:
            return .denied
        case .restricted:
            return .restricted
        case .notDetermined:
            return .notDetermined
        @unknown default:
            return .denied
        }
    }

    /// Explicit, user-initiated permission request. Never called from `start()`.
    public static func requestMicrophonePermission() async -> NativeAudioPermission {
        let current = microphonePermission
        guard current == .notDetermined else { return current }
        let granted = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            AVCaptureDevice.requestAccess(for: .audio) { allowed in
                continuation.resume(returning: allowed)
            }
        }
        return granted ? .authorized : .denied
    }

    public static func inputDevices() -> [NativeAudioInputDevice] {
        allDeviceIDs().compactMap { descriptor(for: $0) }.filter { !isDeskFuseInput($0) }
    }

    public func setMuted(_ muted: Bool) {
        state.withLock {
            if $0.muted != muted { $0.clearQueue() }
            $0.muted = muted
        }
    }

    public func start() throws {
        try lifecycle.withLock { _ in
            switch Self.microphonePermission {
            case .authorized:
                break
            case .notDetermined:
                throw NativeAudioCaptureError.permissionNotDetermined
            case .denied:
                throw NativeAudioCaptureError.permissionDenied
            case .restricted:
                throw NativeAudioCaptureError.permissionRestricted
            }

            let device = try Self.resolveInputDevice(uid: configuration.deviceUID)
            let fallbackChannels = Self.inputChannelCount(device.deviceID)
            guard fallbackChannels > 0 else {
                throw NativeAudioCaptureError.noInputDevice
            }

            let generation: UInt64 = try state.withLock { state in
                guard !state.isRunning else {
                    throw NativeAudioCaptureError.alreadyRunning
                }
                state.generation &+= 1
                return state.generation
            }

            let (unit, context) = try Self.makeAudioUnit(
                deviceID: device.deviceID,
                fallbackChannels: fallbackChannels,
                outputChannels: configuration.channelCount,
                generation: generation,
                capture: self
            )

            state.withLock { state in
                state.audioUnit = unit
                state.callbackContext = context
                state.isRunning = true
                state.deviceUID = device.uid
                state.consecutiveRenderErrors = 0
                state.lastRenderStatus = noErr
                state.clearQueue()
            }

            let status = AudioOutputUnitStart(unit.unit)
            guard status == noErr else {
                state.withLock { state in
                    state.isRunning = false
                    state.audioUnit = nil
                    state.callbackContext = nil
                    state.deviceUID = nil
                    state.generation &+= 1
                    state.clearQueue()
                }
                AudioUnitUninitialize(unit.unit)
                AudioComponentInstanceDispose(unit.unit)
                throw NativeAudioCaptureError.coreAudio(
                    operation: "AudioOutputUnitStart",
                    status: status
                )
            }
        }
    }

    public func stop() {
        lifecycle.withLock { _ in
            let pending: (AudioUnitBox?, CallbackContext?) = state.withLock { state in
                guard state.isRunning || state.audioUnit != nil else {
                    return (nil, nil)
                }
                state.isRunning = false
                state.generation &+= 1
                let unit = state.audioUnit
                state.audioUnit = nil
                let context = state.callbackContext
                state.callbackContext = nil
                state.deviceUID = nil
                state.clearQueue()
                return (unit, context)
            }

            // Keep the callback context alive until the HAL has stopped calling
            // into it; the tuple's last use is inside this scope.
            withExtendedLifetime(pending) {
                if let unit = pending.0 {
                    AudioOutputUnitStop(unit.unit)
                    AudioUnitUninitialize(unit.unit)
                    AudioComponentInstanceDispose(unit.unit)
                }
            }
        }
    }

    /// Returns one fixed frame, or nil while the queue has less than a frame.
    public func read(nowNanos: UInt64) throws -> AudioPCMFrame? {
        _ = nowNanos
        return try state.withLock { state in
            guard state.isRunning else {
                return nil
            }
            if let samples = state.takeFrame() {
                return try AudioPCMFrame(
                    sampleRate: AudioSessionParameters.sampleRate,
                    channelCount: configuration.channelCount,
                    samples: samples
                )
            }
            if state.consecutiveRenderErrors >= Self.consecutiveRenderErrorThreshold,
               state.lastRenderStatus != noErr
            {
                throw NativeAudioCaptureError.coreAudio(
                    operation: "AudioUnitRender",
                    status: state.lastRenderStatus
                )
            }
            return nil
        }
    }

    /// Keeps the capture timeline alive across underruns. Returns nil when the
    /// source is stopped, so callers do not synthesize audio for a dead device.
    public func readOrSilence(nowNanos: UInt64) throws -> AudioPCMFrame? {
        if let frame = try read(nowNanos: nowNanos) {
            return frame
        }
        let running = state.withLock { $0.isRunning }
        guard running else { return nil }
        return try AudioPCMFrame.silence(
            frames: configuration.frameDuration.samples(at: AudioSessionParameters.sampleRate),
            channelCount: configuration.channelCount
        )
    }

    fileprivate func handleInput(
        flags: UnsafeMutablePointer<AudioUnitRenderActionFlags>,
        timestamp: UnsafePointer<AudioTimeStamp>,
        bus: UInt32,
        frames: UInt32,
        context: CallbackContext
    ) -> OSStatus {
        // The realtime callback never waits behind a consumer, mute change or
        // shutdown. An unavailable queue slot drops this callback's slice.
        state.withLockIfAvailable { state in
            guard state.isRunning,
                  state.generation == context.generation,
                  let unit = state.audioUnit?.unit
            else {
                return noErr
            }
            let frameCount = Int(frames)
            guard frameCount > 0, frameCount <= context.maximumFrames else {
                state.overrunDrops += 1
                return noErr
            }

            let hardwareSamples = frameCount * context.hardwareChannels
            context.bufferList[0].mNumberChannels = UInt32(context.hardwareChannels)
            context.bufferList[0].mDataByteSize = UInt32(hardwareSamples * MemoryLayout<Float>.size)
            context.bufferList[0].mData = UnsafeMutableRawPointer(context.pcm)

            let status = AudioUnitRender(
                unit,
                flags,
                timestamp,
                bus,
                frames,
                context.bufferList.unsafeMutablePointer
            )
            guard status == noErr else {
                state.renderErrors += 1
                state.consecutiveRenderErrors += 1
                state.lastRenderStatus = status
                return status
            }
            state.consecutiveRenderErrors = 0
            state.lastRenderStatus = noErr

            let (converted, convertedFrames, convertStatus) = context.converter.process(
                input: context.pcm,
                frameCount: frameCount
            )
            guard convertStatus == noErr else {
                state.renderErrors += 1
                state.consecutiveRenderErrors += 1
                state.lastRenderStatus = convertStatus
                return convertStatus
            }
            if convertedFrames > 0 {
                state.append(converted, sampleCount: convertedFrames * context.outputChannels)
            }
            return noErr
        } ?? noErr
    }
}

// MARK: - CoreAudio callback

private func audioCaptureInputCallback(
    _ refCon: UnsafeMutableRawPointer,
    _ flags: UnsafeMutablePointer<AudioUnitRenderActionFlags>,
    _ timestamp: UnsafePointer<AudioTimeStamp>,
    _ bus: UInt32,
    _ frames: UInt32,
    _ data: UnsafeMutablePointer<AudioBufferList>?
) -> OSStatus {
    _ = data
    let context = Unmanaged<CallbackContext>.fromOpaque(refCon).takeUnretainedValue()
    guard let capture = context.capture else { return noErr }
    return capture.handleInput(
        flags: flags,
        timestamp: timestamp,
        bus: bus,
        frames: frames,
        context: context
    )
}

private let kCaptureConverterNoMoreData: OSStatus = 0x6E6F_6461 // 'noda'

private struct CaptureConverterInputState {
    var source: UnsafePointer<Float>
    var remainingFrames: UInt32
    var bytesPerFrame: UInt32
    var channelCount: UInt32
}

private func captureConverterInputProc(
    _ converter: AudioConverterRef,
    _ ioNumberDataPackets: UnsafeMutablePointer<UInt32>,
    _ ioData: UnsafeMutablePointer<AudioBufferList>,
    _ outDataPacketDescription: UnsafeMutablePointer<UnsafeMutablePointer<AudioStreamPacketDescription>?>?,
    _ inUserData: UnsafeMutableRawPointer?
) -> OSStatus {
    _ = converter
    _ = outDataPacketDescription
    guard let raw = inUserData else {
        ioNumberDataPackets.pointee = 0
        return kCaptureConverterNoMoreData
    }
    let state = raw.assumingMemoryBound(to: CaptureConverterInputState.self)
    if state.pointee.remainingFrames == 0 {
        ioNumberDataPackets.pointee = 0
        ioData.pointee.mNumberBuffers = 1
        ioData.pointee.mBuffers.mNumberChannels = state.pointee.channelCount
        ioData.pointee.mBuffers.mDataByteSize = 0
        ioData.pointee.mBuffers.mData = nil
        return kCaptureConverterNoMoreData
    }
    let provide = min(ioNumberDataPackets.pointee, state.pointee.remainingFrames)
    let byteCount = provide * state.pointee.bytesPerFrame
    ioNumberDataPackets.pointee = provide
    ioData.pointee.mNumberBuffers = 1
    ioData.pointee.mBuffers.mNumberChannels = state.pointee.channelCount
    ioData.pointee.mBuffers.mDataByteSize = byteCount
    ioData.pointee.mBuffers.mData = UnsafeMutableRawPointer(mutating: state.pointee.source)
    state.pointee.source = state.pointee.source.advanced(by: Int(provide * state.pointee.channelCount))
    state.pointee.remainingFrames -= provide
    return noErr
}

/// Real-time-safe channel adapter and optional sample-rate converter to 48 kHz.
/// All buffers and any `AudioConverterRef` are allocated upfront in `init`.
internal final class NativeAudioCaptureConverter: @unchecked Sendable {
    let hardwareSampleRate: Double
    let hardwareChannels: Int
    let outputSampleRate: Double
    let outputChannels: Int
    let maximumInputFrames: Int
    let maximumOutputFrames: Int

    private let channelBuffer: UnsafeMutablePointer<Float>
    private let resampledBuffer: UnsafeMutablePointer<Float>?
    private let audioConverter: AudioConverterRef?

    init(
        hardwareSampleRate: Double,
        hardwareChannels: Int,
        outputChannels: Int,
        outputSampleRate: Double = Double(AudioSessionParameters.sampleRate),
        maximumInputFrames: Int = 4_096
    ) throws {
        guard hardwareSampleRate >= 8_000, hardwareSampleRate <= 384_000 else {
            throw NativeAudioCaptureError.invalidConfiguration("硬件采样率无效：\(hardwareSampleRate)")
        }
        guard (1 ... 16).contains(hardwareChannels), (1 ... 2).contains(outputChannels) else {
            throw NativeAudioCaptureError.invalidConfiguration("声道数配置无效")
        }
        self.hardwareSampleRate = hardwareSampleRate
        self.hardwareChannels = hardwareChannels
        self.outputSampleRate = outputSampleRate
        self.outputChannels = outputChannels
        self.maximumInputFrames = maximumInputFrames

        channelBuffer = .allocate(capacity: maximumInputFrames * outputChannels)
        channelBuffer.initialize(repeating: 0, count: maximumInputFrames * outputChannels)

        if abs(hardwareSampleRate - outputSampleRate) > 0.5 {
            var inputDesc = AudioStreamBasicDescription(
                mSampleRate: hardwareSampleRate,
                mFormatID: kAudioFormatLinearPCM,
                mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
                mBytesPerPacket: UInt32(MemoryLayout<Float>.size * outputChannels),
                mFramesPerPacket: 1,
                mBytesPerFrame: UInt32(MemoryLayout<Float>.size * outputChannels),
                mChannelsPerFrame: UInt32(outputChannels),
                mBitsPerChannel: 32,
                mReserved: 0
            )
            var outputDesc = AudioStreamBasicDescription(
                mSampleRate: outputSampleRate,
                mFormatID: kAudioFormatLinearPCM,
                mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
                mBytesPerPacket: UInt32(MemoryLayout<Float>.size * outputChannels),
                mFramesPerPacket: 1,
                mBytesPerFrame: UInt32(MemoryLayout<Float>.size * outputChannels),
                mChannelsPerFrame: UInt32(outputChannels),
                mBitsPerChannel: 32,
                mReserved: 0
            )
            var converter: AudioConverterRef?
            let status = AudioConverterNew(&inputDesc, &outputDesc, &converter)
            guard status == noErr, let converter else {
                channelBuffer.deinitialize(count: maximumInputFrames * outputChannels)
                channelBuffer.deallocate()
                throw NativeAudioCaptureError.coreAudio(
                    operation: "create sample rate converter",
                    status: status
                )
            }
            let ratio = outputSampleRate / hardwareSampleRate
            let maxOut = max(maximumInputFrames, Int(ceil(Double(maximumInputFrames) * ratio)) + 128)
            maximumOutputFrames = maxOut
            let outPtr = UnsafeMutablePointer<Float>.allocate(capacity: maxOut * outputChannels)
            outPtr.initialize(repeating: 0, count: maxOut * outputChannels)
            resampledBuffer = outPtr
            audioConverter = converter
        } else {
            maximumOutputFrames = maximumInputFrames
            resampledBuffer = nil
            audioConverter = nil
        }
    }

    deinit {
        if let audioConverter {
            AudioConverterDispose(audioConverter)
        }
        if let resampledBuffer {
            resampledBuffer.deinitialize(count: maximumOutputFrames * outputChannels)
            resampledBuffer.deallocate()
        }
        channelBuffer.deinitialize(count: maximumInputFrames * outputChannels)
        channelBuffer.deallocate()
    }

    func process(
        input: UnsafePointer<Float>,
        frameCount: Int
    ) -> (pointer: UnsafePointer<Float>, frames: Int, status: OSStatus) {
        guard frameCount > 0, frameCount <= maximumInputFrames else {
            return (UnsafePointer(channelBuffer), 0, noErr)
        }

        let channelSource: UnsafePointer<Float>
        if hardwareChannels == outputChannels {
            channelSource = input
        } else {
            adaptChannels(input: input, frameCount: frameCount)
            channelSource = UnsafePointer(channelBuffer)
        }

        guard let audioConverter, let resampledBuffer else {
            return (channelSource, frameCount, noErr)
        }

        var inputState = CaptureConverterInputState(
            source: channelSource,
            remainingFrames: UInt32(frameCount),
            bytesPerFrame: UInt32(MemoryLayout<Float>.size * outputChannels),
            channelCount: UInt32(outputChannels)
        )
        var outputPacketCount = UInt32(maximumOutputFrames)
        var outputList = AudioBufferList(
            mNumberBuffers: 1,
            mBuffers: AudioBuffer(
                mNumberChannels: UInt32(outputChannels),
                mDataByteSize: UInt32(maximumOutputFrames * outputChannels * MemoryLayout<Float>.size),
                mData: UnsafeMutableRawPointer(resampledBuffer)
            )
        )
        let status = withUnsafeMutablePointer(to: &inputState) { statePointer in
            AudioConverterFillComplexBuffer(
                audioConverter,
                captureConverterInputProc,
                UnsafeMutableRawPointer(statePointer),
                &outputPacketCount,
                &outputList,
                nil
            )
        }
        if status == noErr || status == kCaptureConverterNoMoreData {
            return (UnsafePointer(resampledBuffer), Int(outputPacketCount), noErr)
        }
        return (UnsafePointer(resampledBuffer), 0, status)
    }

    private func adaptChannels(input: UnsafePointer<Float>, frameCount: Int) {
        if hardwareChannels == 1, outputChannels == 2 {
            for frame in 0 ..< frameCount {
                let value = input[frame]
                channelBuffer[frame * 2] = value
                channelBuffer[frame * 2 + 1] = value
            }
            return
        }
        if outputChannels == 1 {
            let scale = 1.0 / Float(hardwareChannels)
            for frame in 0 ..< frameCount {
                let base = frame * hardwareChannels
                var sum: Float = 0
                for channel in 0 ..< hardwareChannels {
                    sum += input[base + channel]
                }
                channelBuffer[frame] = sum * scale
            }
            return
        }
        // hardwareChannels > 2 -> stereo: average even channels to L and odd to R.
        let leftCount = (hardwareChannels + 1) / 2
        let rightCount = hardwareChannels / 2
        let leftScale = 1.0 / Float(max(1, leftCount))
        let rightScale = 1.0 / Float(max(1, rightCount))
        for frame in 0 ..< frameCount {
            let base = frame * hardwareChannels
            var leftSum: Float = 0
            var rightSum: Float = 0
            for channel in 0 ..< hardwareChannels {
                if channel % 2 == 0 {
                    leftSum += input[base + channel]
                } else {
                    rightSum += input[base + channel]
                }
            }
            channelBuffer[frame * 2] = leftSum * leftScale
            channelBuffer[frame * 2 + 1] = rightSum * rightScale
        }
    }
}

private final class CallbackContext: @unchecked Sendable {
    let generation: UInt64
    weak var capture: NativeAudioCapture?
    let hardwareChannels: Int
    let outputChannels: Int
    let maximumFrames: Int
    let pcm: UnsafeMutablePointer<Float>
    let converter: NativeAudioCaptureConverter
    let bufferList: UnsafeMutableAudioBufferListPointer

    init(
        generation: UInt64,
        capture: NativeAudioCapture,
        hardwareSampleRate: Double,
        hardwareChannels: Int,
        outputChannels: Int,
        maximumFrames: Int
    ) throws {
        self.generation = generation
        self.capture = capture
        self.hardwareChannels = hardwareChannels
        self.outputChannels = outputChannels
        self.maximumFrames = maximumFrames
        converter = try NativeAudioCaptureConverter(
            hardwareSampleRate: hardwareSampleRate,
            hardwareChannels: hardwareChannels,
            outputChannels: outputChannels,
            maximumInputFrames: maximumFrames
        )

        pcm = .allocate(capacity: maximumFrames * hardwareChannels)
        pcm.initialize(repeating: 0, count: maximumFrames * hardwareChannels)

        let list = AudioBufferList.allocate(maximumBuffers: 1)
        list[0] = AudioBuffer(
            mNumberChannels: UInt32(hardwareChannels),
            mDataByteSize: 0,
            mData: UnsafeMutableRawPointer(pcm)
        )
        bufferList = list
    }

    deinit {
        pcm.deinitialize(count: maximumFrames * hardwareChannels)
        pcm.deallocate()
        free(bufferList.unsafeMutablePointer)
    }
}

/// `AudioComponentInstance` is an opaque C pointer and therefore not Sendable.
/// This box is only read or written under the capture mutex or while the unit
/// is being started/stopped on the lifecycle serialization point.
private final class AudioUnitBox: @unchecked Sendable {
    let unit: AudioComponentInstance

    init(_ unit: AudioComponentInstance) {
        self.unit = unit
    }
}

// MARK: - CoreAudio HAL helpers

extension NativeAudioCapture {
    private static let deskFuseInputUIDs: Set<String> = [String(cString: dfar_default_device_uid()), "com.deskfuse.microphone.input"]

    private static func propertyAddress(
        _ selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal
    ) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: scope,
            mElement: kAudioObjectPropertyElementMain
        )
    }

    private static func resolveInputDevice(uid: String?) throws -> NativeAudioInputDevice {
        if let uid {
            guard let device = inputDevices().first(where: { $0.uid == uid }) else {
                throw NativeAudioCaptureError.deviceUnavailable(uid)
            }
            return device
        }
        if let systemDefault = try? defaultInputDeviceID(),
           let device = descriptor(for: systemDefault), !isDeskFuseInput(device) { return device }
        guard let fallback = inputDevices().first else { throw NativeAudioCaptureError.noInputDevice }
        return fallback
    }

    private static func isDeskFuseInput(_ device: NativeAudioInputDevice) -> Bool {
        deskFuseInputUIDs.contains(device.uid)
    }

    private static func defaultInputDeviceID() throws -> AudioDeviceID {
        var address = propertyAddress(kAudioHardwarePropertyDefaultInputDevice)
        var deviceID: AudioDeviceID = 0
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &size,
            &deviceID
        )
        guard status == noErr else {
            throw NativeAudioCaptureError.coreAudio(
                operation: "default input device",
                status: status
            )
        }
        guard deviceID != 0 else {
            throw NativeAudioCaptureError.noInputDevice
        }
        return deviceID
    }

    private static func allDeviceIDs() -> [AudioDeviceID] {
        var address = propertyAddress(kAudioHardwarePropertyDevices)
        let system = AudioObjectID(kAudioObjectSystemObject)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr,
              size >= UInt32(MemoryLayout<AudioDeviceID>.size)
        else {
            return []
        }
        let count = Int(size) / MemoryLayout<AudioDeviceID>.size
        var deviceIDs = [AudioDeviceID](repeating: 0, count: count)
        let status = deviceIDs.withUnsafeMutableBytes { bytes in
            guard let baseAddress = bytes.baseAddress else { return OSStatus(-1) }
            return AudioObjectGetPropertyData(system, &address, 0, nil, &size, baseAddress)
        }
        guard status == noErr else { return [] }
        return deviceIDs
    }

    private static func descriptor(for deviceID: AudioDeviceID) -> NativeAudioInputDevice? {
        guard inputChannelCount(deviceID) > 0 else { return nil }
        let uid = stringProperty(deviceID, selector: kAudioDevicePropertyDeviceUID)
            ?? "device-\(deviceID)"
        let name = stringProperty(deviceID, selector: kAudioObjectPropertyName)
            ?? "输入设备 \(deviceID)"
        return NativeAudioInputDevice(deviceID: deviceID, uid: uid, name: name)
    }

    private static func inputChannelCount(_ deviceID: AudioDeviceID) -> Int {
        var address = propertyAddress(
            kAudioDevicePropertyStreamConfiguration,
            scope: kAudioObjectPropertyScopeInput
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(deviceID, &address, 0, nil, &size) == noErr,
              size >= UInt32(MemoryLayout<AudioBufferList>.size)
        else {
            return 0
        }
        let raw = UnsafeMutableRawPointer.allocate(
            byteCount: Int(size),
            alignment: MemoryLayout<AudioBufferList>.alignment
        )
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, raw) == noErr else {
            return 0
        }
        let list = UnsafeMutableAudioBufferListPointer(
            raw.assumingMemoryBound(to: AudioBufferList.self)
        )
        return list.reduce(0) { $0 + Int($1.mNumberChannels) }
    }

    private static func stringProperty(
        _ objectID: AudioObjectID,
        selector: AudioObjectPropertySelector
    ) -> String? {
        var address = propertyAddress(selector)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let status = withUnsafeMutablePointer(to: &value) { pointer in
            AudioObjectGetPropertyData(objectID, &address, 0, nil, &size, pointer)
        }
        guard status == noErr, let value else { return nil }
        return value.takeRetainedValue() as String
    }

    private static func makeAudioUnit(
        deviceID: AudioDeviceID,
        fallbackChannels: Int,
        outputChannels: Int,
        generation: UInt64,
        capture: NativeAudioCapture
    ) throws -> (AudioUnitBox, CallbackContext) {
        var description = AudioComponentDescription(
            componentType: kAudioUnitType_Output,
            componentSubType: kAudioUnitSubType_HALOutput,
            componentManufacturer: kAudioUnitManufacturer_Apple,
            componentFlags: 0,
            componentFlagsMask: 0
        )
        guard let component = AudioComponentFindNext(nil, &description) else {
            throw NativeAudioCaptureError.coreAudio(
                operation: "find HAL output unit",
                status: -1
            )
        }
        var unit: AudioComponentInstance?
        let status = AudioComponentInstanceNew(component, &unit)
        guard status == noErr, let unit else {
            throw NativeAudioCaptureError.coreAudio(
                operation: "create HAL output unit",
                status: status
            )
        }

        do {
            var enableInput: UInt32 = 1
            try check(
                AudioUnitSetProperty(
                    unit,
                    kAudioOutputUnitProperty_EnableIO,
                    kAudioUnitScope_Input,
                    1,
                    &enableInput,
                    UInt32(MemoryLayout<UInt32>.size)
                ),
                "enable input bus"
            )

            var disableOutput: UInt32 = 0
            try check(
                AudioUnitSetProperty(
                    unit,
                    kAudioOutputUnitProperty_EnableIO,
                    kAudioUnitScope_Output,
                    0,
                    &disableOutput,
                    UInt32(MemoryLayout<UInt32>.size)
                ),
                "disable output bus"
            )

            var selectedDevice = deviceID
            try check(
                AudioUnitSetProperty(
                    unit,
                    kAudioOutputUnitProperty_CurrentDevice,
                    kAudioUnitScope_Global,
                    0,
                    &selectedDevice,
                    UInt32(MemoryLayout<AudioDeviceID>.size)
                ),
                "select input device"
            )

            // Query the hardware input bus format so the AUHAL client stream
            // runs at the device's native sample rate and channel count
            // (AUHAL input-only mode rejects sample-rate conversion on many
            // 44.1 kHz / Bluetooth / multi-channel microphones).
            var hardwareFormat = AudioStreamBasicDescription()
            var hardwareFormatSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
            let hardwareStatus = AudioUnitGetProperty(
                unit,
                kAudioUnitProperty_StreamFormat,
                kAudioUnitScope_Input,
                1,
                &hardwareFormat,
                &hardwareFormatSize
            )
            let hardwareSampleRate: Double
            let hardwareChannels: Int
            if hardwareStatus == noErr, hardwareFormat.mSampleRate >= 8_000 {
                hardwareSampleRate = hardwareFormat.mSampleRate
                let reportedChannels = Int(hardwareFormat.mChannelsPerFrame)
                hardwareChannels = max(1, min(16, reportedChannels > 0 ? reportedChannels : fallbackChannels))
            } else {
                hardwareSampleRate = Double(AudioSessionParameters.sampleRate)
                hardwareChannels = max(1, min(16, fallbackChannels))
            }

            var format = AudioStreamBasicDescription(
                mSampleRate: hardwareSampleRate,
                mFormatID: kAudioFormatLinearPCM,
                mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
                mBytesPerPacket: UInt32(MemoryLayout<Float>.size * hardwareChannels),
                mFramesPerPacket: 1,
                mBytesPerFrame: UInt32(MemoryLayout<Float>.size * hardwareChannels),
                mChannelsPerFrame: UInt32(hardwareChannels),
                mBitsPerChannel: 32,
                mReserved: 0
            )
            // Bus 1's Input scope is the fixed hardware format and rejects
            // writes with kAudioUnitErr_PropertyNotWritable (-10865). The
            // client format belongs to the Output scope of the input bus: that
            // is the stream the render callback reads.
            try check(
                AudioUnitSetProperty(
                    unit,
                    kAudioUnitProperty_StreamFormat,
                    kAudioUnitScope_Output,
                    1,
                    &format,
                    UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
                ),
                "set hardware-rate client format"
            )

            let context = try CallbackContext(
                generation: generation,
                capture: capture,
                hardwareSampleRate: hardwareSampleRate,
                hardwareChannels: hardwareChannels,
                outputChannels: outputChannels,
                maximumFrames: maximumFramesPerSlice
            )

            var maximumFrames = UInt32(maximumFramesPerSlice)
            try check(
                AudioUnitSetProperty(
                    unit,
                    kAudioUnitProperty_MaximumFramesPerSlice,
                    kAudioUnitScope_Global,
                    0,
                    &maximumFrames,
                    UInt32(MemoryLayout<UInt32>.size)
                ),
                "set maximum frames"
            )

            var callback = AURenderCallbackStruct(
                inputProc: audioCaptureInputCallback,
                inputProcRefCon: Unmanaged.passUnretained(context).toOpaque()
            )
            try check(
                AudioUnitSetProperty(
                    unit,
                    kAudioOutputUnitProperty_SetInputCallback,
                    kAudioUnitScope_Global,
                    0,
                    &callback,
                    UInt32(MemoryLayout<AURenderCallbackStruct>.size)
                ),
                "set input callback"
            )

            try check(AudioUnitInitialize(unit), "initialize")
            return (AudioUnitBox(unit), context)
        } catch {
            AudioComponentInstanceDispose(unit)
            throw error
        }
    }

    private static func check(_ status: OSStatus, _ operation: String) throws {
        guard status == noErr else {
            throw NativeAudioCaptureError.coreAudio(operation: operation, status: status)
        }
    }
}
