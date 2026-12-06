import CoreMedia
import CoreVideo
import DeskFuseCore
import Dispatch
import Foundation
import VideoToolbox

public enum RemoteDesktopCodecProbe {
    enum Stage: String, Sendable {
        case workerScheduling = "worker scheduling"
        case encoderCreation = "encode session creation"
        case encoderConfiguration = "encode configuration"
        case encoderSubmission = "encode submission"
        case encoderCallback = "encode callback wait"
        case encoderInvalidation = "encode session invalidation"
        case validateEncodedSample = "encoded sample validation"
        case decoderCreation = "decode session creation"
        case decoderSubmission = "decode submission (synchronous)"
        case decoderCallback = "decode callback wait"
        case decoderInvalidation = "decode session invalidation"
        case validateDecodedFrame = "decoded frame validation"
    }

    enum Failure: LocalizedError, CustomStringConvertible, Equatable {
        case invalidInput
        case busy
        case timedOut(stage: Stage, stageMilliseconds: UInt64, elapsedMilliseconds: UInt64)
        case hardwareUnavailable(String, OSStatus?)
        case videoToolbox(String, OSStatus)
        case noFrame(String)
        case wrongDimensions(expectedWidth: Int, expectedHeight: Int, width: Int, height: Int)

        var errorDescription: String? { description }

        var description: String {
            switch self {
            case .invalidInput: "The H.264 probe requires a BGRA frame with positive, even dimensions."
            case .busy: "Another H.264 probe is still running."
            case let .timedOut(stage, stageMilliseconds, elapsedMilliseconds):
                "The H.264 probe timed out during \(stage.rawValue) (\(stageMilliseconds) ms in stage, \(elapsedMilliseconds) ms total)."
            case let .hardwareUnavailable(stage, status):
                "Hardware H.264 \(stage) unavailable" + (status.map { " (OSStatus \($0))." } ?? ".")
            case let .videoToolbox(stage, status): "VideoToolbox \(stage) failed (OSStatus \(status))."
            case let .noFrame(stage): "Hardware H.264 \(stage) produced no usable frame."
            case let .wrongDimensions(expectedWidth, expectedHeight, width, height):
                "Expected a \(expectedWidth)×\(expectedHeight) frame; decoded \(width)×\(height)."
            }
        }
    }

    private typealias Output = (width: Int, height: Int, encodedBytes: Int)
    private static let runner = Runner()

    private struct ReadOnlyFrame: @unchecked Sendable {
        let buffer: CVPixelBuffer
    }

    /// Encodes one keyframe and decodes it without waiting for another frame or flushing the encoder.
    /// Pass an immutable frame: VideoToolbox may still release its reference after a timeout.
    public static func roundTrip(_ image: CVPixelBuffer) throws -> (width: Int, height: Int, encodedBytes: Int) {
        let width = CVPixelBufferGetWidth(image)
        let height = CVPixelBufferGetHeight(image)
        guard CVPixelBufferGetPixelFormatType(image) == kCVPixelFormatType_32BGRA,
              width > 0, height > 0, width.isMultiple(of: 2), height.isMultiple(of: 2),
              let codecWidth = Int32(exactly: width), let codecHeight = Int32(exactly: height) else {
            throw Failure.invalidInput
        }
        // A hang guard, not a speed requirement: the first hardware encoder in a process can take ~3 s
        // to create on a loaded machine (CI saw encode finish at 2.97 s), which a 3 s budget turned red.
        let progress = Progress(timeout: .seconds(20))
        let frame = ReadOnlyFrame(buffer: image)
        let output = try runner.start(progress) { () throws -> Output in
            let sample = try encode(frame.buffer, width: codecWidth, height: codecHeight, progress: progress)
            try progress.check(.validateEncodedSample)
            let encodedBytes = CMSampleBufferGetTotalSampleSize(sample)
            guard encodedBytes > 0, let format = CMSampleBufferGetFormatDescription(sample),
                  CMFormatDescriptionGetMediaSubType(format) == kCMVideoCodecType_H264 else {
                throw Failure.noFrame("encode")
            }
            let decoded = try decode(sample, format: format, progress: progress)
            try progress.check(.validateDecodedFrame)
            guard decoded.width == width, decoded.height == height else {
                throw Failure.wrongDimensions(
                    expectedWidth: width, expectedHeight: height, width: decoded.width, height: decoded.height
                )
            }
            return (width: decoded.width, height: decoded.height, encodedBytes: encodedBytes)
        }
        return try output.wait(progress)
    }

    private static func encode(_ image: CVPixelBuffer, width: Int32, height: Int32,
                               progress: Progress) throws -> CMSampleBuffer {
        let specification = [
            kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: true,
            kVTVideoEncoderSpecification_EnableLowLatencyRateControl: true,
        ] as CFDictionary
        var session: VTCompressionSession?
        try progress.check(.encoderCreation)
        let status = VTCompressionSessionCreate(
            allocator: nil, width: width, height: height, codecType: kCMVideoCodecType_H264,
            encoderSpecification: specification, imageBufferAttributes: nil, compressedDataAllocator: nil,
            outputCallback: nil, refcon: nil, compressionSessionOut: &session
        )
        try checkCreation(status, stage: "encode")
        guard let session else { throw Failure.noFrame("encoder creation") }
        defer {
            try? progress.check(.encoderInvalidation)
            VTCompressionSessionInvalidate(session)
        }
        try progress.check(.encoderConfiguration)
        try check(VTSessionSetProperty(session, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue),
                  stage: "encoder real-time configuration")

        let output = Completion<CMSampleBuffer>()
        let frameProperties = [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary
        var flags = VTEncodeInfoFlags()
        try progress.check(.encoderSubmission)
        try check(VTCompressionSessionEncodeFrame(
            session, imageBuffer: image, presentationTimeStamp: .zero,
            duration: CMTime(value: 1, timescale: 60), frameProperties: frameProperties, infoFlagsOut: &flags
        ) { status, info, sample in
            output.complete(Result {
                try check(status, stage: "encode callback")
                guard !info.contains(.frameDropped), let sample else { throw Failure.noFrame("encode") }
                return sample
            })
        }, stage: "encode submission")
        guard !flags.contains(.frameDropped) else { throw Failure.noFrame("encode") }
        try progress.check(.encoderCallback)
        return try output.wait(progress)
    }

    private static func decode(_ sample: CMSampleBuffer, format: CMFormatDescription,
                               progress: Progress) throws -> (width: Int, height: Int) {
        let specification = [kVTVideoDecoderSpecification_RequireHardwareAcceleratedVideoDecoder: true] as CFDictionary
        var session: VTDecompressionSession?
        try progress.check(.decoderCreation)
        let status = VTDecompressionSessionCreate(
            allocator: nil, formatDescription: format, decoderSpecification: specification,
            imageBufferAttributes: nil, outputCallback: nil, decompressionSessionOut: &session
        )
        try checkCreation(status, stage: "decode")
        guard let session else { throw Failure.noFrame("decoder creation") }
        defer {
            try? progress.check(.decoderInvalidation)
            VTDecompressionSessionInvalidate(session)
        }

        let output = Completion<(width: Int, height: Int)>()
        var flags = VTDecodeInfoFlags()
        try progress.check(.decoderSubmission)
        try check(VTDecompressionSessionDecodeFrame(session, sampleBuffer: sample, flags: [], infoFlagsOut: &flags) {
            status, info, image, _, _ in
            output.complete(Result {
                try check(status, stage: "decode callback")
                guard !info.contains(.frameDropped), let image else { throw Failure.noFrame("decode") }
                return (CVPixelBufferGetWidth(image), CVPixelBufferGetHeight(image))
            })
        }, stage: "decode submission")
        guard !flags.contains(.frameDropped) else { throw Failure.noFrame("decode") }
        try progress.check(.decoderCallback)
        return try output.wait(progress)
    }

    private static func checkCreation(_ status: OSStatus, stage: String) throws {
        switch status {
        case kVTCouldNotFindVideoEncoderErr, kVTCouldNotFindVideoDecoderErr,
             kVTVideoEncoderNotAvailableNowErr, kVTVideoDecoderNotAvailableNowErr:
            throw Failure.hardwareUnavailable(stage, status)
        default:
            try check(status, stage: "\(stage) session creation")
        }
    }

    private static func check(_ status: OSStatus, stage: String) throws {
        guard status == noErr else { throw Failure.videoToolbox(stage, status) }
    }

    final class Runner: Sendable {
        private let slot = DispatchSemaphore(value: 1)

        func start<Value: Sendable>(_ progress: Progress, _ work: @escaping @Sendable () throws -> Value) throws -> Completion<Value> {
            guard slot.wait(timeout: .now()) == .success else { throw Failure.busy }
            let output = Completion<Value>()
            DispatchQueue.global(qos: .userInitiated).async { [slot] in
                let result = Result {
                    try progress.check()
                    let completed = Result(catching: work)
                    try progress.check()
                    return try completed.get()
                }
                slot.signal()
                output.complete(result)
            }
            return output
        }
    }

    final class Progress: Sendable {
        private struct State {
            var stage: Stage = .workerScheduling
            var stageStartedAt: DispatchTime
            var timeout: Failure?
        }

        private let startedAt: DispatchTime
        let deadline: DispatchTime
        private let state: Mutex<State>

        init(timeout: DispatchTimeInterval) {
            let now = DispatchTime.now()
            startedAt = now
            deadline = now + timeout
            state = Mutex(State(stageStartedAt: now))
        }

        func check(_ nextStage: Stage? = nil) throws {
            try state.withLock { state in
                let now = DispatchTime.now()
                if now >= deadline || state.timeout != nil { throw recordTimeout(&state, at: now) }
                if let nextStage {
                    state.stage = nextStage
                    state.stageStartedAt = now
                }
            }
        }

        func timedOut() -> Failure {
            state.withLock { recordTimeout(&$0, at: DispatchTime.now()) }
        }

        private func recordTimeout(_ state: inout State, at now: DispatchTime) -> Failure {
            if let timeout = state.timeout { return timeout }
            let failure = Failure.timedOut(
                stage: state.stage,
                stageMilliseconds: (now.uptimeNanoseconds - state.stageStartedAt.uptimeNanoseconds) / 1_000_000,
                elapsedMilliseconds: (now.uptimeNanoseconds - startedAt.uptimeNanoseconds) / 1_000_000
            )
            state.timeout = failure
            return failure
        }
    }

    final class Completion<Value>: Sendable {
        private let result = Mutex<Result<Value, any Error>?>(nil)
        private let ready = DispatchSemaphore(value: 0)

        func complete(_ value: Result<Value, any Error>) {
            let completed = result.withLock { result in
                guard result == nil else { return false }
                result = value
                return true
            }
            if completed { ready.signal() }
        }

        func wait(_ progress: Progress, until deadline: DispatchTime? = nil) throws -> Value {
            guard ready.wait(timeout: deadline ?? progress.deadline) == .success, let value = result.withLock({ $0 }) else {
                throw progress.timedOut()
            }
            return try value.get()
        }
    }
}
