import AVFoundation
import AudioToolbox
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
/// The HAL output unit is configured in input-only mode with a 48 kHz
/// interleaved Float32 client format, so sample-rate conversion happens inside
/// CoreAudio. Frames are accumulated in a bounded ring and sliced into the
/// configured 5/10/20 ms size. The render callback only copies into that ring
/// under a short mutex; it never awaits an actor, performs I/O, or allocates.
public final class NativeAudioCapture: AudioCaptureSource, @unchecked Sendable {
    public let configuration: NativeAudioCaptureConfiguration

    private static let maximumFramesPerSlice = 4_096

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
        allDeviceIDs().compactMap { descriptor(for: $0) }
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
            let hardwareChannels = Self.inputChannelCount(device.deviceID)
            guard hardwareChannels > 0 else {
                throw NativeAudioCaptureError.noInputDevice
            }

            let generation: UInt64 = try state.withLock { state in
                guard !state.isRunning else {
                    throw NativeAudioCaptureError.alreadyRunning
                }
                state.generation &+= 1
                return state.generation
            }

            let context = CallbackContext(
                generation: generation,
                capture: self,
                hardwareChannels: min(2, hardwareChannels),
                outputChannels: configuration.channelCount,
                maximumFrames: Self.maximumFramesPerSlice
            )
            let unit = try Self.makeAudioUnit(
                deviceID: device.deviceID,
                hardwareChannels: context.hardwareChannels,
                context: context
            )

            state.withLock { state in
                state.audioUnit = unit
                state.callbackContext = context
                state.isRunning = true
                state.deviceUID = device.uid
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
            guard state.isRunning, let samples = state.takeFrame() else {
                return nil
            }
            return try AudioPCMFrame(
                sampleRate: AudioSessionParameters.sampleRate,
                channelCount: configuration.channelCount,
                samples: samples
            )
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
                return status
            }

            if context.hardwareChannels == context.outputChannels {
                state.append(context.pcm, sampleCount: frameCount * context.hardwareChannels)
            } else {
                context.convert(frameCount: frameCount)
                state.append(context.output, sampleCount: frameCount * context.outputChannels)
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

private final class CallbackContext: @unchecked Sendable {
    let generation: UInt64
    weak var capture: NativeAudioCapture?
    let hardwareChannels: Int
    let outputChannels: Int
    let maximumFrames: Int
    let pcm: UnsafeMutablePointer<Float>
    let output: UnsafeMutablePointer<Float>
    let bufferList: UnsafeMutableAudioBufferListPointer

    init(
        generation: UInt64,
        capture: NativeAudioCapture,
        hardwareChannels: Int,
        outputChannels: Int,
        maximumFrames: Int
    ) {
        self.generation = generation
        self.capture = capture
        self.hardwareChannels = hardwareChannels
        self.outputChannels = outputChannels
        self.maximumFrames = maximumFrames

        pcm = .allocate(capacity: maximumFrames * hardwareChannels)
        pcm.initialize(repeating: 0, count: maximumFrames * hardwareChannels)
        output = .allocate(capacity: maximumFrames * outputChannels)
        output.initialize(repeating: 0, count: maximumFrames * outputChannels)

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
        output.deinitialize(count: maximumFrames * outputChannels)
        output.deallocate()
        free(bufferList.unsafeMutablePointer)
    }

    /// Callback-thread channel adaptation. No allocation, no locks beyond the
    /// capture state lock already held by the caller.
    func convert(frameCount: Int) {
        if hardwareChannels == 1, outputChannels == 2 {
            for frame in 0 ..< frameCount {
                let value = pcm[frame]
                output[frame * 2] = value
                output[frame * 2 + 1] = value
            }
            return
        }
        if hardwareChannels == 2, outputChannels == 1 {
            for frame in 0 ..< frameCount {
                output[frame] = (pcm[frame * 2] + pcm[frame * 2 + 1]) * 0.5
            }
        }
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
        guard let device = descriptor(for: try defaultInputDeviceID()) else {
            throw NativeAudioCaptureError.noInputDevice
        }
        return device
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
        hardwareChannels: Int,
        context: CallbackContext
    ) throws -> AudioUnitBox {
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

            var format = AudioStreamBasicDescription(
                mSampleRate: Double(AudioSessionParameters.sampleRate),
                mFormatID: kAudioFormatLinearPCM,
                mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
                mBytesPerPacket: UInt32(MemoryLayout<Float>.size * hardwareChannels),
                mFramesPerPacket: 1,
                mBytesPerFrame: UInt32(MemoryLayout<Float>.size * hardwareChannels),
                mChannelsPerFrame: UInt32(hardwareChannels),
                mBitsPerChannel: 32,
                mReserved: 0
            )
            try check(
                AudioUnitSetProperty(
                    unit,
                    kAudioUnitProperty_StreamFormat,
                    kAudioUnitScope_Input,
                    1,
                    &format,
                    UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
                ),
                "set 48 kHz client format"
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
            return AudioUnitBox(unit)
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
