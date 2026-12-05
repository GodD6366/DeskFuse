import CoreVideo
import Dispatch
import Foundation
import Testing
@testable import DeskFuseAppSupport

struct RemoteDesktopCodecProbeTests {
    typealias Probe = RemoteDesktopCodecProbe

    @Test func roundTripsSynthesizedPixelsThroughHardwareH264() throws {
        let width = 320
        let height = 180
        let image = try makeFrame(width: width, height: height)
        try #require(CVPixelBufferLockBaseAddress(image, []) == kCVReturnSuccess)
        do {
            defer { CVPixelBufferUnlockBaseAddress(image, []) }
            let pixels = try #require(CVPixelBufferGetBaseAddress(image))
            let stride = CVPixelBufferGetBytesPerRow(image)
            for row in 0..<height {
                for column in 0..<width {
                    let color: UInt32 = (row < height / 2) == (column < width / 2) ? 0xFF12_A0F0 : 0xFFF0_2010
                    pixels.storeBytes(of: color.littleEndian, toByteOffset: row * stride + column * 4, as: UInt32.self)
                }
            }
        }

        do {
            let decoded = try RemoteDesktopCodecProbe.roundTrip(image)
            #expect(decoded.width == width)
            #expect(decoded.height == height)
            #expect(decoded.encodedBytes > 0)
        } catch let failure as RemoteDesktopCodecProbe.Failure {
            guard case .hardwareUnavailable = failure else { throw failure }
            withKnownIssue("Real H.264 round trip not verified: \(failure.localizedDescription)") {
                Issue.record("A hardware encoder and decoder must both be available; software fallback is disabled.")
            }
        }
    }

    @Test(arguments: [
        (319, 180, kCVPixelFormatType_32BGRA),
        (320, 179, kCVPixelFormatType_32BGRA),
        (320, 180, kCVPixelFormatType_32ARGB),
    ]) func rejectsUnsupportedInput(width: Int, height: Int, format: OSType) throws {
        let image = try makeFrame(width: width, height: height, format: format)
        #expect(throws: RemoteDesktopCodecProbe.Failure.invalidInput) {
            try RemoteDesktopCodecProbe.roundTrip(image)
        }
    }

    @Test func errorsIncludeStageStatusAndDimensions() {
        let unavailable = RemoteDesktopCodecProbe.Failure.hardwareUnavailable("encode", -12908)
        let failed = RemoteDesktopCodecProbe.Failure.videoToolbox("decode submission", -12902)
        let dropped = RemoteDesktopCodecProbe.Failure.noFrame("decode")
        let mismatch = RemoteDesktopCodecProbe.Failure.wrongDimensions(
            expectedWidth: 320, expectedHeight: 180, width: 320, height: 176
        )

        #expect(unavailable.localizedDescription == "Hardware H.264 encode unavailable (OSStatus -12908).")
        #expect(failed.localizedDescription == "VideoToolbox decode submission failed (OSStatus -12902).")
        #expect(dropped.localizedDescription == "Hardware H.264 decode produced no usable frame.")
        #expect(mismatch.localizedDescription == "Expected a 320×180 frame; decoded 320×176.")
    }

    @Test(arguments: [
        Probe.Stage.encoderCreation, .encoderConfiguration, .encoderSubmission, .encoderInvalidation,
        .decoderCreation, .decoderSubmission, .decoderInvalidation,
    ]) func outerTimeoutNamesBlockedStageAndKeepsWorkerSlot(stage: Probe.Stage) throws {
        let runner = Probe.Runner()
        let progress = Probe.Progress(timeout: .seconds(10))
        let entered = DispatchSemaphore(value: 0)
        let unblock = DispatchSemaphore(value: 0)
        defer { unblock.signal() }

        let output = try runner.start(progress) {
            try progress.check(stage)
            entered.signal()
            return unblock.wait(timeout: .now() + .seconds(5)) == .success
        }
        try #require(entered.wait(timeout: .now() + .seconds(5)) == .success)

        let error = #expect(throws: Probe.Failure.self) { try output.wait(progress, until: .now()) }
        let failure = try #require(error)
        guard case let .timedOut(blockedStage, stageMilliseconds, elapsedMilliseconds) = failure else {
            Issue.record("Expected a timeout while the worker was blocked")
            return
        }
        #expect(blockedStage == stage)
        #expect(stageMilliseconds <= elapsedMilliseconds)
        #expect(failure.localizedDescription.contains(stage.rawValue))
        #expect(failure.localizedDescription.contains("\(elapsedMilliseconds) ms total"))
        #expect(String(describing: failure as any Error) == failure.localizedDescription)

        let nextProgress = Probe.Progress(timeout: .seconds(5))
        #expect(throws: Probe.Failure.busy) { try runner.start(nextProgress) { true } }
        #expect(throws: Probe.Failure.busy) { try runner.start(nextProgress) { true } }

        unblock.signal()
        #expect(throws: failure) { try output.wait(progress, until: .now() + .seconds(5)) }
        let recovered = try runner.start(nextProgress) { true }
        #expect(try recovered.wait(nextProgress))
    }

    @Test func expiredBudgetCannotAdvanceBeyondWorkerScheduling() throws {
        let runner = Probe.Runner()
        let progress = Probe.Progress(timeout: .seconds(0))
        let output = try runner.start(progress) {
            try progress.check(.encoderCreation)
            return true
        }
        let error = #expect(throws: Probe.Failure.self) { try output.wait(progress) }
        guard case let .timedOut(stage, _, _) = try #require(error) else {
            Issue.record("Expected an already-expired worker budget to time out")
            return
        }
        #expect(stage == .workerScheduling)
    }

    @Test(arguments: [
        (Probe.Stage.encoderCallback, Probe.Stage.encoderInvalidation),
        (.decoderCallback, .decoderInvalidation),
    ]) func innerTimeoutKeepsCallbackStageAfterCleanup(callback: Probe.Stage, cleanup: Probe.Stage) throws {
        let progress = Probe.Progress(timeout: .seconds(5))
        let output = Probe.Completion<Void>()
        try progress.check(callback)

        let error = #expect(throws: Probe.Failure.self) { try output.wait(progress, until: .now()) }
        let failure = try #require(error)
        guard case let .timedOut(blockedStage, _, _) = failure else {
            Issue.record("Expected a timeout while waiting for the callback")
            return
        }
        #expect(blockedStage == callback)
        #expect(throws: failure) { try progress.check(cleanup) }
        output.complete(.success(()))
        #expect(progress.timedOut() == failure)
    }

    private func makeFrame(width: Int, height: Int, format: OSType = kCVPixelFormatType_32BGRA) throws -> CVPixelBuffer {
        var image: CVPixelBuffer?
        let status = CVPixelBufferCreate(kCFAllocatorDefault, width, height, format, nil, &image)
        try #require(status == kCVReturnSuccess)
        return try #require(image)
    }
}
