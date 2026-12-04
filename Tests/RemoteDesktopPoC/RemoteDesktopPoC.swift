import CoreGraphics
import CoreMedia
import CoreVideo
import DeskFuseAppSupport
import DeskFuseCore
import Foundation
@preconcurrency import ScreenCaptureKit

private enum ProbeError: Error {
    case usage, screenRecordingUnavailable, displayUnavailable, frameUnavailable, invalidGeometry, invalidDecode
}

private struct Result: Encodable {
    let scope = "local-single-frame-no-network-or-input"
    let source: String
    let decodedWidth: Int
    let decodedHeight: Int
    let encodedBytes: Int
    let coldCodecMilliseconds: Double
    let mappedCenterX: Double
    let mappedCenterY: Double
}

@main
private enum RemoteDesktopPoC {
    static func main() async {
        let timeout = DispatchWorkItem {
            FileHandle.standardError.write(Data("remote desktop probe timed out\n".utf8))
            exit(1)
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + 20, execute: timeout)
        defer { timeout.cancel() }
        do {
            let source: String
            let frame: CVPixelBuffer
            let bounds: CGRect
            switch Array(CommandLine.arguments.dropFirst()) {
            case ["--synthetic"]:
                source = "synthetic"
                bounds = CGRect(x: -1280, y: -120, width: 1280, height: 720)
                frame = try syntheticFrame()
            case ["--main-display"]:
                source = "main-display"
                (frame, bounds) = try await mainDisplayFrame()
            default:
                print("Usage: deskfuse-remote-desktop-poc --synthetic | --main-display")
                throw ProbeError.usage
            }
            let started = DispatchTime.now().uptimeNanoseconds
            let decoded = try RemoteDesktopCodecProbe.roundTrip(frame)
            let elapsed = Double(DispatchTime.now().uptimeNanoseconds - started) / 1_000_000
            guard decoded.width == CVPixelBufferGetWidth(frame), decoded.height == CVPixelBufferGetHeight(frame),
                  decoded.encodedBytes > 0 else { throw ProbeError.invalidDecode }
            let viewer = CGSize(width: 1000, height: 800)
            guard let geometry = RemoteDesktopGeometry(displayBounds: bounds,
                    encodedSize: CGSize(width: decoded.width, height: decoded.height), viewerSize: viewer, generation: 1),
                  let center = geometry.anchor(at: CGPoint(x: viewer.width / 2, y: viewer.height / 2), generation: 1),
                  abs(center.x - bounds.midX) <= 1, abs(center.y - bounds.midY) <= 1 else { throw ProbeError.invalidGeometry }
            let result = Result(source: source, decodedWidth: decoded.width, decodedHeight: decoded.height,
                                encodedBytes: decoded.encodedBytes, coldCodecMilliseconds: elapsed,
                                mappedCenterX: center.x, mappedCenterY: center.y)
            print(String(decoding: try JSONEncoder().encode(result), as: UTF8.self))
        } catch {
            FileHandle.standardError.write(Data("remote desktop probe: \(error)\n".utf8))
            exit(1)
        }
    }

    private static func mainDisplayFrame() async throws -> (CVPixelBuffer, CGRect) {
        guard CGPreflightScreenCaptureAccess() else { throw ProbeError.screenRecordingUnavailable }
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        let identifier = CGMainDisplayID()
        guard let display = content.displays.first(where: { $0.displayID == identifier }) else { throw ProbeError.displayUnavailable }
        let bounds = CGDisplayBounds(identifier)
        guard bounds.width > 0, bounds.height > 0 else { throw ProbeError.displayUnavailable }
        let scale = min(1920 / bounds.width, 1080 / bounds.height, 1)
        let configuration = SCStreamConfiguration()
        configuration.width = max(2, Int(bounds.width * scale / 2) * 2)
        configuration.height = max(2, Int(bounds.height * scale / 2) * 2)
        configuration.pixelFormat = kCVPixelFormatType_32BGRA
        let filter = SCContentFilter(display: display, excludingWindows: [])
        let sample = try await SCScreenshotManager.captureSampleBuffer(contentFilter: filter, configuration: configuration)
        guard let buffer = sample.imageBuffer else { throw ProbeError.frameUnavailable }
        return (buffer, bounds)
    }

    private static func syntheticFrame() throws -> CVPixelBuffer {
        var buffer: CVPixelBuffer?
        let attributes = [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary
        guard CVPixelBufferCreate(nil, 1280, 720, kCVPixelFormatType_32BGRA, attributes, &buffer) == kCVReturnSuccess,
              let buffer, CVPixelBufferLockBaseAddress(buffer, []) == kCVReturnSuccess else { throw ProbeError.frameUnavailable }
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { throw ProbeError.frameUnavailable }
        for row in 0..<CVPixelBufferGetHeight(buffer) {
            let pixels = base.advanced(by: row * CVPixelBufferGetBytesPerRow(buffer)).assumingMemoryBound(to: UInt32.self)
            for column in 0..<CVPixelBufferGetWidth(buffer) {
                pixels[column] = (row / 64 + column / 64).isMultiple(of: 2) ? 0xff258aea : 0xff131923
            }
        }
        return buffer
    }
}
