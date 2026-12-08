import CoreMedia
import CoreVideo
import DeskFuseAppSupport
import DeskFuseCore
import Foundation
import Testing

struct RemoteVideoCodecTests {
    @Test func cornerRadiusIsMeasuredFromTheTransparentWindowCorner() {
        // 合成一张左上角为 r=52px 圆角的 BGRA 窗口画面（2x 屏即 26pt），外侧透明。
        let width = 200, height = 120, stride = width * 4, radius = 52.0
        var bytes = [UInt8](repeating: 255, count: stride * height)
        for y in 0..<Int(radius) { for x in 0..<Int(radius) {
            let dx = radius - Double(x) - 0.5, dy = radius - Double(y) - 0.5
            if (dx * dx + dy * dy).squareRoot() > radius { bytes[y * stride + x * 4 + 3] = 0 }
        } }
        let measured = bytes.withUnsafeBufferPointer {
            RemoteTitlebarSampler.cornerRadiusPixels(bytes: $0.baseAddress!, width: width, height: height, stride: stride)
        }
        #expect(abs((measured ?? 0) - radius) <= 4)
        let square = [UInt8](repeating: 255, count: stride * height)
        #expect(square.withUnsafeBufferPointer {
            RemoteTitlebarSampler.cornerRadiusPixels(bytes: $0.baseAddress!, width: width, height: height, stride: stride)
        } == 0)
    }

    @Test func encoderProducesKeyframeThatSampleBufferBuilderAccepts() async throws {
        var pixelBuffer: CVPixelBuffer?
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault,
            640,
            480,
            kCVPixelFormatType_32BGRA,
            [kCVPixelBufferIOSurfacePropertiesKey: [:] as [String: Any]] as CFDictionary,
            &pixelBuffer
        )
        #expect(status == kCVReturnSuccess)
        let buffer = try #require(pixelBuffer)
        CVPixelBufferLockBaseAddress(buffer, [])
        if let base = CVPixelBufferGetBaseAddress(buffer) {
            let stride = CVPixelBufferGetBytesPerRow(buffer)
            let bytes = base.assumingMemoryBound(to: UInt8.self)
            for y in 0..<480 {
                for x in 0..<640 {
                    let offset = y * stride + x * 4
                    bytes[offset] = UInt8((x + y) & 0xFF)
                    bytes[offset + 1] = UInt8((x * 2) & 0xFF)
                    bytes[offset + 2] = UInt8((y * 2) & 0xFF)
                    bytes[offset + 3] = 255
                }
            }
        }
        CVPixelBufferUnlockBaseAddress(buffer, [])

        let sid = UUID()
        let collected = Mutex<[RemoteStreamFrame]>([])
        let encoder = RemoteVideoEncoder(sessionID: sid, codec: .h264, quality: .balanced) { frame in
            collected.withLock { $0.append(frame) }
        }
        defer { encoder.invalidate() }

        encoder.encode(
            pixelBuffer: buffer,
            presentationTime: CMTime(value: 1, timescale: 60),
            logicalSize: CGSize(width: 320, height: 240)
        )

        // Allow generous headroom for first-run VideoToolbox XPC / AMFI cold-start under build load;
        // warm runs return on the first 15ms poll (~0.3s).
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while collected.withLock({ $0.isEmpty }), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(15))
        }

        let frames = collected.withLock { $0 }
        let first = try #require(frames.first)
        #expect(first.sessionID == sid)
        #expect(first.isKeyFrame)
        #expect(first.pixelWidth == 640 && first.pixelHeight == 480)
        #expect(!first.sps.isEmpty && !first.pps.isEmpty && !first.avccBytes.isEmpty)

        // Binary round-trip + AVSampleBufferDisplayLayer sample buffer creation.
        let wire = try first.encodeBinary()
        let decoded = try RemoteStreamFrame.decodeBinary(wire)
        #expect(decoded == first)

        let builder = RemoteSampleBufferBuilder()
        let sampleBuffer = try #require(try builder.makeSampleBuffer(from: decoded))
        #expect(CMSampleBufferIsValid(sampleBuffer))
        #expect(CMSampleBufferGetTotalSampleSize(sampleBuffer) == first.avccBytes.count)

        // A delta frame after a sequence gap references a frame the viewer never saw: hold until a key frame.
        func delta(_ sequence: UInt64) -> RemoteStreamFrame {
            RemoteStreamFrame(
                sessionID: sid, codec: .h264, sequence: sequence, presentationNanos: Int64(sequence),
                isKeyFrame: false, pixelWidth: 640, pixelHeight: 480, logicalWidth: 320, logicalHeight: 240,
                avccBytes: first.avccBytes
            )
        }
        #expect(try builder.makeSampleBuffer(from: delta(first.sequence + 1)) != nil)
        #expect(try builder.makeSampleBuffer(from: delta(first.sequence + 3)) == nil)
        #expect(try builder.makeSampleBuffer(from: delta(first.sequence + 4)) == nil)
        #expect(try builder.makeSampleBuffer(from: first) != nil)
        #expect(try builder.makeSampleBuffer(from: delta(first.sequence + 1)) != nil)
    }

    @Test func titlebarSamplerDetectsDarkAndLightChrome() throws {
        func makeSolidBuffer(r: UInt8, g: UInt8, b: UInt8) throws -> CVPixelBuffer {
            var pb: CVPixelBuffer?
            #expect(CVPixelBufferCreate(kCFAllocatorDefault, 320, 200, kCVPixelFormatType_32BGRA, nil, &pb) == kCVReturnSuccess)
            let buffer = try #require(pb)
            CVPixelBufferLockBaseAddress(buffer, [])
            if let base = CVPixelBufferGetBaseAddress(buffer) {
                let stride = CVPixelBufferGetBytesPerRow(buffer)
                let bytes = base.assumingMemoryBound(to: UInt8.self)
                for y in 0..<200 {
                    for x in 0..<320 {
                        let o = y * stride + x * 4
                        bytes[o] = b; bytes[o + 1] = g; bytes[o + 2] = r; bytes[o + 3] = 255
                    }
                }
            }
            CVPixelBufferUnlockBaseAddress(buffer, [])
            return buffer
        }

        let darkTint = try #require(RemoteTitlebarSampler.sample(buffer: try makeSolidBuffer(r: 32, g: 34, b: 38)))
        #expect(darkTint.isDark)
        let lightTint = try #require(RemoteTitlebarSampler.sample(buffer: try makeSolidBuffer(r: 242, g: 244, b: 248)))
        #expect(!lightTint.isDark)
    }

    @Test func capturePixelSizeMaintainsRetinaSharpnessAndEvenDimensions() {
        let retina = RemoteCaptureStreamSession.computePixelSize(
            logicalSize: CGSize(width: 1001, height: 641),
            scaleFactor: 2.0,
            maxLongEdge: 2560
        )
        #expect(Int(retina.width).isMultiple(of: 2) && Int(retina.height).isMultiple(of: 2))
        #expect(Int(retina.width) == 2002 && Int(retina.height) == 1282)

        let capped = RemoteCaptureStreamSession.computePixelSize(
            logicalSize: CGSize(width: 2560, height: 1440),
            scaleFactor: 2.0,
            maxLongEdge: 1920
        )
        #expect(Int(capped.width) == 1920 && Int(capped.height) == 1080)
    }

    @Test @MainActor func hostSleepGuardAcquiresAndReleasesAcrossMultipleSessions() {
        let guardObj = RemoteHostSleepGuard()
        let s1 = UUID()
        let s2 = UUID()

        #expect(!guardObj.isHoldingAssertion)
        guardObj.beginSession(s1)
        #expect(guardObj.isHoldingAssertion)
        guardObj.beginSession(s2)
        #expect(guardObj.isHoldingAssertion)
        guardObj.endSession(s1)
        #expect(guardObj.isHoldingAssertion)
        guardObj.endSession(s2)
        #expect(!guardObj.isHoldingAssertion)
    }

    @Test @MainActor func virtualDisplayRuntimeProbeReportsAvailableOnMacOS() {
        #expect(RemoteVirtualDisplayManager.isSupported)
        #expect(RemoteVirtualDisplayManager.shared.activeApplicationDisplayCount == 0)
    }
}
