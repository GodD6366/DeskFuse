@preconcurrency import AVFoundation
import CoreGraphics
import CoreMedia
import CoreVideo
#if os(macOS)
import DeskFuseCore
#endif
import Dispatch
import Foundation
import VideoToolbox

public enum RemoteVideoCodecError: LocalizedError, Sendable {
    case invalidDimensions
    case sessionCreationFailed(OSStatus)
    case encodingFailed(OSStatus)
    case formatDescriptionFailed(OSStatus)
    case sampleBufferCreationFailed(OSStatus)

    public var errorDescription: String? {
        switch self {
        case .invalidDimensions: "无效的视频编码尺寸。"
        case let .sessionCreationFailed(status): "无法创建硬件视频编码器（OSStatus \(status)）。"
        case let .encodingFailed(status): "视频帧编码失败（OSStatus \(status)）。"
        case let .formatDescriptionFailed(status): "无法解析视频参数集（OSStatus \(status)）。"
        case let .sampleBufferCreationFailed(status): "无法构造视频解码缓冲（OSStatus \(status)）。"
        }
    }
}

#if os(macOS)
/// Real-time low-latency hardware VideoToolbox encoder (H.264 / HEVC AVCC output).
public final class RemoteVideoEncoder: @unchecked Sendable {
    private let sessionID: UUID
    private let codec: RemoteVideoCodec
    private let queue = DispatchQueue(label: "cc.godd.deskfuse.v2.remote-encoder", qos: .userInteractive)
    private let stateLock = NSLock()
    private let onFrame: @Sendable (RemoteStreamFrame) -> Void

    private var compressionSession: VTCompressionSession?
    private var encodedWidth: Int32 = 0
    private var encodedHeight: Int32 = 0
    private var quality: RemoteQualityPreset
    private var sequence: UInt64 = 0
    private var forceNextKeyFrame = true
    private var stopped = false

    public init(
        sessionID: UUID,
        codec: RemoteVideoCodec = .h264,
        quality: RemoteQualityPreset = .balanced,
        onFrame: @escaping @Sendable (RemoteStreamFrame) -> Void
    ) {
        self.sessionID = sessionID
        self.codec = codec
        self.quality = quality
        self.onFrame = onFrame
    }

    deinit {
        if let session = compressionSession {
            VTCompressionSessionInvalidate(session)
        }
    }

    public func updateQuality(_ preset: RemoteQualityPreset) {
        queue.async { [weak self] in
            guard let self, !self.isStopped else { return }
            self.quality = preset
            self.forceNextKeyFrame = true
            if let session = self.compressionSession {
                self.applyRateProperties(to: session, preset: preset)
            }
        }
    }

    public func requestKeyFrame() {
        queue.async { [weak self] in
            self?.forceNextKeyFrame = true
        }
    }

    public func invalidate() {
        stateLock.withLock { stopped = true }
        queue.sync {
            if let session = compressionSession {
                VTCompressionSessionInvalidate(session)
                compressionSession = nil
            }
            encodedWidth = 0
            encodedHeight = 0
        }
    }

    private var isStopped: Bool {
        stateLock.withLock { stopped }
    }

    private func nextSequence() -> UInt64 {
        stateLock.withLock {
            sequence &+= 1
            return sequence
        }
    }

    private struct FrameBox: @unchecked Sendable {
        let buffer: CVPixelBuffer
    }

    public func encode(
        pixelBuffer: CVPixelBuffer,
        presentationTime: CMTime,
        logicalSize: CGSize
    ) {
        let box = FrameBox(buffer: pixelBuffer)
        let width = Int32(CVPixelBufferGetWidth(pixelBuffer))
        let height = Int32(CVPixelBufferGetHeight(pixelBuffer))
        guard width >= 2, height >= 2, width <= 7680, height <= 4320 else { return }

        queue.async { [weak self] in
            guard let self, !self.isStopped else { return }
            do {
                let session = try self.ensureSession(width: width, height: height)
                let shouldForceKey = self.forceNextKeyFrame
                self.forceNextKeyFrame = false
                let frameProps: CFDictionary? = shouldForceKey
                    ? ([kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary)
                    : nil
                let duration = CMTime(value: 1, timescale: CMTimeScale(max(1, self.quality.targetFPS)))
                var flags = VTEncodeInfoFlags()
                let logicalW = Float(max(1, logicalSize.width))
                let logicalH = Float(max(1, logicalSize.height))
                let pixelW = UInt16(clamping: Int(width))
                let pixelH = UInt16(clamping: Int(height))

                let status = VTCompressionSessionEncodeFrame(
                    session,
                    imageBuffer: box.buffer,
                    presentationTimeStamp: presentationTime,
                    duration: duration,
                    frameProperties: frameProps,
                    infoFlagsOut: &flags
                ) { [weak self] encodeStatus, infoFlags, sampleBuffer in
                    guard let self, !self.isStopped,
                          encodeStatus == noErr,
                          !infoFlags.contains(.frameDropped),
                          let sampleBuffer else { return }
                    // A frame that never reaches the wire breaks every later delta frame's reference.
                    if !self.emitEncodedSample(
                        sampleBuffer,
                        pixelWidth: pixelW,
                        pixelHeight: pixelH,
                        logicalWidth: logicalW,
                        logicalHeight: logicalH
                    ) {
                        self.requestKeyFrame()
                    }
                }
                if status != noErr {
                    self.forceNextKeyFrame = true
                }
            } catch {
                self.forceNextKeyFrame = true
            }
        }
    }

    private func ensureSession(width: Int32, height: Int32) throws -> VTCompressionSession {
        if let existing = compressionSession, encodedWidth == width, encodedHeight == height {
            return existing
        }
        if let existing = compressionSession {
            VTCompressionSessionInvalidate(existing)
            compressionSession = nil
        }

        let codecType: CMVideoCodecType = codec == .hevc ? kCMVideoCodecType_HEVC : kCMVideoCodecType_H264
        let hardwareSpec: [CFString: Any] = [
            kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder: true,
            kVTVideoEncoderSpecification_EnableLowLatencyRateControl: true,
        ]
        var created: VTCompressionSession?
        var status = VTCompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            width: width,
            height: height,
            codecType: codecType,
            encoderSpecification: hardwareSpec as CFDictionary,
            imageBufferAttributes: nil,
            compressedDataAllocator: nil,
            outputCallback: nil,
            refcon: nil,
            compressionSessionOut: &created
        )
        if status != noErr || created == nil {
            status = VTCompressionSessionCreate(
                allocator: kCFAllocatorDefault,
                width: width,
                height: height,
                codecType: codecType,
                encoderSpecification: nil,
                imageBufferAttributes: nil,
                compressedDataAllocator: nil,
                outputCallback: nil,
                refcon: nil,
                compressionSessionOut: &created
            )
        }
        guard status == noErr, let session = created else {
            throw RemoteVideoCodecError.sessionCreationFailed(status)
        }

        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxFrameDelayCount, value: 0 as CFNumber)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, value: 10.0 as CFNumber)
        // Signal canonical sRGB / ITU-R BT.709 colorimetry so desktop UI text keeps accurate gamma.
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ColorPrimaries, value: kCVImageBufferColorPrimaries_ITU_R_709_2)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_TransferFunction, value: kCVImageBufferTransferFunction_sRGB)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_YCbCrMatrix, value: kCVImageBufferYCbCrMatrix_ITU_R_709_2)
        let profileLevel: CFString = codec == .hevc
            ? kVTProfileLevel_HEVC_Main_AutoLevel
            : kVTProfileLevel_H264_High_AutoLevel
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ProfileLevel, value: profileLevel)
        applyRateProperties(to: session, preset: quality)
        VTCompressionSessionPrepareToEncodeFrames(session)

        compressionSession = session
        encodedWidth = width
        encodedHeight = height
        forceNextKeyFrame = true
        return session
    }

    private func applyRateProperties(to session: VTCompressionSession, preset: RemoteQualityPreset) {
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: preset.targetFPS as CFNumber)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AverageBitRate, value: preset.targetBitrate as CFNumber)
        let bytesPerSecond = max(250_000, (preset.targetBitrate / 8) * 3 / 2)
        let limits: [NSNumber] = [NSNumber(value: bytesPerSecond), NSNumber(value: 1.0)]
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_DataRateLimits, value: limits as CFArray)
    }

    private func emitEncodedSample(
        _ sampleBuffer: CMSampleBuffer,
        pixelWidth: UInt16,
        pixelHeight: UInt16,
        logicalWidth: Float,
        logicalHeight: Float
    ) -> Bool {
        guard let blockBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else { return false }
        let totalLength = CMBlockBufferGetDataLength(blockBuffer)
        guard totalLength > 0, totalLength <= RemoteStreamFrame.maximumPayloadBytes else { return false }

        var payload = Data(count: totalLength)
        let copyStatus = payload.withUnsafeMutableBytes { raw -> OSStatus in
            guard let base = raw.baseAddress else { return kCMBlockBufferBadLengthParameterErr }
            return CMBlockBufferCopyDataBytes(blockBuffer, atOffset: 0, dataLength: totalLength, destination: base)
        }
        guard copyStatus == noErr else { return false }

        let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[CFString: Any]]
        let notSync = (attachments?.first?[kCMSampleAttachmentKey_NotSync] as? Bool) ?? false
        let isKeyFrame = !notSync

        var vps = Data()
        var sps = Data()
        var pps = Data()
        if isKeyFrame, let format = CMSampleBufferGetFormatDescription(sampleBuffer) {
            if codec == .hevc {
                guard let v = parameterSet(from: format, index: 0, hevc: true),
                      let s = parameterSet(from: format, index: 1, hevc: true),
                      let p = parameterSet(from: format, index: 2, hevc: true) else { return false }
                vps = v; sps = s; pps = p
            } else {
                guard let s = parameterSet(from: format, index: 0, hevc: false),
                      let p = parameterSet(from: format, index: 1, hevc: false) else { return false }
                sps = s; pps = p
            }
        }

        let seq = nextSequence()
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let nanos: Int64
        if pts.isValid && pts.timescale > 0 {
            let scaled = CMTimeConvertScale(pts, timescale: 1_000_000_000, method: .default)
            nanos = scaled.value
        } else {
            nanos = Int64(bitPattern: DispatchTime.now().uptimeNanoseconds)
        }

        let frame = RemoteStreamFrame(
            sessionID: sessionID,
            codec: codec,
            sequence: seq,
            presentationNanos: nanos,
            isKeyFrame: isKeyFrame,
            pixelWidth: pixelWidth,
            pixelHeight: pixelHeight,
            logicalWidth: logicalWidth,
            logicalHeight: logicalHeight,
            vps: vps,
            sps: sps,
            pps: pps,
            avccBytes: payload
        )
        onFrame(frame)
        return true
    }

    private func parameterSet(from format: CMFormatDescription, index: Int, hevc: Bool) -> Data? {
        var pointer: UnsafePointer<UInt8>?
        var size = 0
        let status: OSStatus
        if hevc {
            status = CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
                format,
                parameterSetIndex: index,
                parameterSetPointerOut: &pointer,
                parameterSetSizeOut: &size,
                parameterSetCountOut: nil,
                nalUnitHeaderLengthOut: nil
            )
        } else {
            status = CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                format,
                parameterSetIndex: index,
                parameterSetPointerOut: &pointer,
                parameterSetSizeOut: &size,
                parameterSetCountOut: nil,
                nalUnitHeaderLengthOut: nil
            )
        }
        guard status == noErr, let pointer, size > 0, size <= RemoteStreamFrame.maximumParameterSetBytes else {
            return nil
        }
        return Data(bytes: pointer, count: size)
    }
}

#endif

/// Converts incoming `RemoteStreamFrame`s (AVCC + parameter sets) into display-ready
/// `CMSampleBuffer`s for zero-copy hardware decoding on `AVSampleBufferDisplayLayer`.
public final class RemoteSampleBufferBuilder {
    private var formatDescription: CMVideoFormatDescription?
    private var cachedSets: (codec: RemoteVideoCodec, vps: Data, sps: Data, pps: Data)?
    private var waitingForKeyFrame = true
    private var lastSequence: UInt64 = 0

    public init() {}

    public func reset() {
        formatDescription = nil
        cachedSets = nil
        waitingForKeyFrame = true
    }

    /// Returns `nil` until the next key frame once the delta chain breaks, so the caller asks the
    /// host for a key frame instead of decoding against a reference it never received.
    public func makeSampleBuffer(from frame: RemoteStreamFrame) throws -> CMSampleBuffer? {
        if frame.isKeyFrame {
            try updateFormatDescriptionIfNeeded(frame)
            waitingForKeyFrame = false
        } else if waitingForKeyFrame || frame.sequence != lastSequence &+ 1 {
            waitingForKeyFrame = true
            return nil
        }
        lastSequence = frame.sequence
        guard let format = formatDescription else { return nil }

        var blockBuffer: CMBlockBuffer?
        let allocStatus = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: frame.avccBytes.count,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: frame.avccBytes.count,
            flags: 0,
            blockBufferOut: &blockBuffer
        )
        guard allocStatus == noErr, let block = blockBuffer else {
            throw RemoteVideoCodecError.sampleBufferCreationFailed(allocStatus)
        }
        let copyStatus = frame.avccBytes.withUnsafeBytes { raw -> OSStatus in
            guard let base = raw.baseAddress else { return kCMBlockBufferBadLengthParameterErr }
            return CMBlockBufferReplaceDataBytes(
                with: base,
                blockBuffer: block,
                offsetIntoDestination: 0,
                dataLength: raw.count
            )
        }
        guard copyStatus == noErr else {
            throw RemoteVideoCodecError.sampleBufferCreationFailed(copyStatus)
        }

        var timing = CMSampleTimingInfo(
            duration: .invalid,
            presentationTimeStamp: CMTime(value: frame.presentationNanos, timescale: 1_000_000_000),
            decodeTimeStamp: .invalid
        )
        var sampleSize = frame.avccBytes.count
        var sampleBuffer: CMSampleBuffer?
        let createStatus = CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault,
            dataBuffer: block,
            formatDescription: format,
            sampleCount: 1,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleSizeEntryCount: 1,
            sampleSizeArray: &sampleSize,
            sampleBufferOut: &sampleBuffer
        )
        guard createStatus == noErr, let sample = sampleBuffer else {
            throw RemoteVideoCodecError.sampleBufferCreationFailed(createStatus)
        }

        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true) {
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(
                dict,
                Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                Unmanaged.passUnretained(kCFBooleanTrue).toOpaque()
            )
            CFDictionarySetValue(
                dict,
                Unmanaged.passUnretained(kCMSampleAttachmentKey_NotSync).toOpaque(),
                Unmanaged.passUnretained(frame.isKeyFrame ? kCFBooleanFalse : kCFBooleanTrue).toOpaque()
            )
        }
        return sample
    }

    private func updateFormatDescriptionIfNeeded(_ frame: RemoteStreamFrame) throws {
        if let cached = cachedSets,
           cached.codec == frame.codec,
           cached.vps == frame.vps,
           cached.sps == frame.sps,
           cached.pps == frame.pps,
           formatDescription != nil {
            return
        }
        var created: CMVideoFormatDescription?
        let status: OSStatus
        if frame.codec == .hevc {
            status = frame.vps.withUnsafeBytes { vpsRaw in
                frame.sps.withUnsafeBytes { spsRaw in
                    frame.pps.withUnsafeBytes { ppsRaw in
                        guard let vPtr = vpsRaw.bindMemory(to: UInt8.self).baseAddress,
                              let sPtr = spsRaw.bindMemory(to: UInt8.self).baseAddress,
                              let pPtr = ppsRaw.bindMemory(to: UInt8.self).baseAddress else {
                            return OSStatus(-1)
                        }
                        let ptrs = [vPtr, sPtr, pPtr]
                        let sizes = [frame.vps.count, frame.sps.count, frame.pps.count]
                        return CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                            allocator: kCFAllocatorDefault,
                            parameterSetCount: 3,
                            parameterSetPointers: ptrs,
                            parameterSetSizes: sizes,
                            nalUnitHeaderLength: 4,
                            extensions: nil,
                            formatDescriptionOut: &created
                        )
                    }
                }
            }
        } else {
            status = frame.sps.withUnsafeBytes { spsRaw in
                frame.pps.withUnsafeBytes { ppsRaw in
                    guard let sPtr = spsRaw.bindMemory(to: UInt8.self).baseAddress,
                          let pPtr = ppsRaw.bindMemory(to: UInt8.self).baseAddress else {
                        return OSStatus(-1)
                    }
                    let ptrs = [sPtr, pPtr]
                    let sizes = [frame.sps.count, frame.pps.count]
                    return CMVideoFormatDescriptionCreateFromH264ParameterSets(
                        allocator: kCFAllocatorDefault,
                        parameterSetCount: 2,
                        parameterSetPointers: ptrs,
                        parameterSetSizes: sizes,
                        nalUnitHeaderLength: 4,
                        formatDescriptionOut: &created
                    )
                }
            }
        }
        guard status == noErr, let baseDesc = created else {
            throw RemoteVideoCodecError.formatDescriptionFailed(status)
        }
        formatDescription = ensureColorSpaceExtensions(
            baseDesc,
            codecType: frame.codec == .hevc ? kCMVideoCodecType_HEVC : kCMVideoCodecType_H264
        )
        cachedSets = (frame.codec, frame.vps, frame.sps, frame.pps)
    }

    private func ensureColorSpaceExtensions(
        _ baseDesc: CMVideoFormatDescription,
        codecType: CMVideoCodecType
    ) -> CMVideoFormatDescription {
        let existing = (CMFormatDescriptionGetExtensions(baseDesc) as? [CFString: Any]) ?? [:]
        if existing[kCMFormatDescriptionExtension_ColorPrimaries] != nil,
           existing[kCMFormatDescriptionExtension_TransferFunction] != nil,
           existing[kCMFormatDescriptionExtension_YCbCrMatrix] != nil {
            return baseDesc
        }
        var merged = existing
        merged[kCMFormatDescriptionExtension_ColorPrimaries] = merged[kCMFormatDescriptionExtension_ColorPrimaries]
            ?? kCMFormatDescriptionColorPrimaries_ITU_R_709_2
        merged[kCMFormatDescriptionExtension_TransferFunction] = merged[kCMFormatDescriptionExtension_TransferFunction]
            ?? kCMFormatDescriptionTransferFunction_sRGB
        merged[kCMFormatDescriptionExtension_YCbCrMatrix] = merged[kCMFormatDescriptionExtension_YCbCrMatrix]
            ?? kCMFormatDescriptionYCbCrMatrix_ITU_R_709_2
        let dims = CMVideoFormatDescriptionGetDimensions(baseDesc)
        var enriched: CMVideoFormatDescription?
        let status = CMVideoFormatDescriptionCreate(
            allocator: kCFAllocatorDefault,
            codecType: codecType,
            width: dims.width,
            height: dims.height,
            extensions: merged as CFDictionary,
            formatDescriptionOut: &enriched
        )
        return (status == noErr && enriched != nil) ? enriched! : baseDesc
    }
}

#if os(macOS)
/// Samples the dominant background color of a captured macOS application's titlebar
/// so optional standard-titlebar mode blends natively with the remote app's theme.
public enum RemoteTitlebarSampler {
    /// 沿上角对角线量出边界距离 d，再按 d = r(1 - 1/√2) 反推半径（像素）。
    public static func cornerRadiusPixels(buffer: CVPixelBuffer) -> Double? {
        guard CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_32BGRA,
              CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return nil }
        return cornerRadiusPixels(
            bytes: base.assumingMemoryBound(to: UInt8.self),
            width: CVPixelBufferGetWidth(buffer),
            height: CVPixelBufferGetHeight(buffer),
            stride: CVPixelBufferGetBytesPerRow(buffer)
        )
    }

    public static func cornerRadiusPixels(bytes: UnsafePointer<UInt8>, width: Int, height: Int, stride: Int) -> Double? {
        let limit = min(width, height, 120)
        guard limit >= 16, stride / 4 >= width else { return nil }
        let diagonal = 1 - 1 / 2.0.squareRoot()
        // 虚拟屏采集会把桌面合成进窗口四角，整帧的 alpha 都可能为 255。
        // 两侧都出现相近的弧线才采信，避免把标题栏横线、图标或单侧阴影认作圆角。
        if bytes[3] >= 128 {
            func boundary(right: Bool) -> Int? {
                let origin = right ? (width - 1) * 4 : 0
                func contrast(_ x: Int, _ y: Int) -> Int {
                    let offset = y * stride + origin + (right ? -x : x) * 4
                    return max(abs(Int(bytes[offset]) - Int(bytes[origin])),
                               abs(Int(bytes[offset + 1]) - Int(bytes[origin + 1])),
                               abs(Int(bytes[offset + 2]) - Int(bytes[origin + 2])))
                }
                for d in 2...min(24, (limit - 1) / 2) {
                    let delta = contrast(d, d)
                    if delta >= 36, contrast(d + 1, d + 1) >= 36,
                       contrast(2 * d, 0) < delta / 2, contrast(0, 2 * d) < delta / 2 {
                        return d
                    }
                }
                return nil
            }
            guard let left = boundary(right: false), let right = boundary(right: true),
                  abs(left - right) <= 2 else { return 0 }
            return Double(max(left, right)) / diagonal
        }
        for i in 0..<limit where bytes[i * stride + i * 4 + 3] >= 128 {
            return Double(i) / diagonal
        }
        return nil
    }

    public static func sample(buffer: CVPixelBuffer) -> RemoteTitlebarTint? {
        guard CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_32BGRA,
              CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else {
            return nil
        }
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return nil }
        let width = CVPixelBufferGetWidth(buffer)
        let height = CVPixelBufferGetHeight(buffer)
        guard width >= 64, height >= 32 else { return nil }

        let stride = CVPixelBufferGetBytesPerRow(buffer)
        let bytes = base.assumingMemoryBound(to: UInt8.self)
        var buckets: [Int: (count: Int, r: Int, g: Int, b: Int)] = [:]
        var bestKey = 0
        var bestCount = 0

        let bandHeight = max(6, min(height / 12, 40))
        for row in 0..<3 {
            let y = min(height - 1, max(2, bandHeight * (row + 1) / 4))
            for col in 0..<32 {
                let x = min(width - 1, max(0, Int(Double(width) * (0.22 + 0.56 * (Double(col) + 0.5) / 32.0))))
                let offset = y * stride + x * 4
                guard bytes[offset + 3] >= 240 else { continue }
                let b = Int(bytes[offset])
                let g = Int(bytes[offset + 1])
                let r = Int(bytes[offset + 2])
                let key = ((r >> 4) << 8) | ((g >> 4) << 4) | (b >> 4)
                let prev = buckets[key] ?? (0, 0, 0, 0)
                let next = (prev.count + 1, prev.r + r, prev.g + g, prev.b + b)
                buckets[key] = next
                if next.0 > bestCount {
                    bestKey = key
                    bestCount = next.0
                }
            }
        }
        guard let winner = buckets[bestKey], winner.count > 0 else { return nil }
        let divisor = Double(winner.count) * 255.0
        return RemoteTitlebarTint(
            r: Double(winner.r) / divisor,
            g: Double(winner.g) / divisor,
            b: Double(winner.b) / divisor
        )
    }
}
#endif
