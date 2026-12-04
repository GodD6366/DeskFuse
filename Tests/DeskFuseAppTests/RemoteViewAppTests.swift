import CoreGraphics
import ImageIO
import Testing
@testable import DeskFuseApp

struct RemoteViewAppTests {
    @Test func sidebarPagesIncludeRemoteDesktopAndRemoteApplications() {
        #expect(NativePage.extended.contains(.remoteDesktop))
        #expect(NativePage.extended.contains(.remoteApplications))
        #expect(NativePage.remoteDesktop.title == "远程桌面")
        #expect(NativePage.remoteApplications.title == "远程应用")
        #expect(NativePage.remoteDesktop.needsDevices)
        #expect(NativePage.remoteApplications.needsDevices)
    }

    @Test func adaptiveJPEGEncodingKeepsHighEntropyFrameUnderWireLimit() throws {
        let width = 1440
        let height = 900
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        var state: UInt64 = 0x9E3779B97F4A7C15
        for index in stride(from: 0, to: pixels.count, by: 4) {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            pixels[index] = UInt8((state >> 24) & 0xFF)
            pixels[index + 1] = UInt8((state >> 32) & 0xFF)
            pixels[index + 2] = UInt8((state >> 40) & 0xFF)
            pixels[index + 3] = 255
        }
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let image = try #require(
            pixels.withUnsafeMutableBytes { raw -> CGImage? in
                guard let ctx = CGContext(
                    data: raw.baseAddress,
                    width: width,
                    height: height,
                    bitsPerComponent: 8,
                    bytesPerRow: width * 4,
                    space: colorSpace,
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                ) else { return nil }
                return ctx.makeImage()
            }
        )

        let encoded = try #require(RemoteViewCapture.encodeJPEG(image, maxBytes: 720_000))
        #expect(encoded.count <= 720_000)

        let source = try #require(CGImageSourceCreateWithData(encoded as CFData, nil))
        #expect(CGImageSourceGetCount(source) == 1)
        let props = try #require(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any])
        let decodedWidth = try #require(props[kCGImagePropertyPixelWidth as String] as? Int)
        let decodedHeight = try #require(props[kCGImagePropertyPixelHeight as String] as? Int)
        #expect((1...1440).contains(decodedWidth))
        #expect((1...1440).contains(decodedHeight))
    }
}
