import CoreGraphics
import Foundation
import Testing
@testable import DeskFuseApp

@Suite struct RemoteAppDockTileTests {
    @Test func formalBundleNameSanitizesPathSeparatorsWithoutHashGibberish() {
        let display = RemoteAppDockTile.bundleDisplayName(appName: "Surge 面板", peerName: "godd 的 Mac mini")
        #expect(display == "Surge 面板（godd 的 Mac mini）")

        let filename = RemoteAppDockTile.sanitizedBundleFilename(for: display)
        #expect(filename == "Surge 面板（godd 的 Mac mini）")

        let unsafe = RemoteAppDockTile.sanitizedBundleFilename(for: "..A/B:C\\D")
        #expect(!unsafe.contains("/"))
        #expect(!unsafe.contains(":"))
        #expect(!unsafe.contains("\\"))
        #expect(!unsafe.hasPrefix("."))
        #expect(unsafe == "A-B-C-D")
    }

    @Test func badgedDockIconDrawsVisibleTopRightBadge() throws {
        let image = try #require(RemoteAppDockTile.renderBadgedIcon(baseImage: nil, side: 128))
        #expect(image.width == 128)
        #expect(image.height == 128)

        // Sample pixel at the top-right badge center (x = 77%, top-down y = 23%) to confirm opaque badge rendering.
        let dataProvider = try #require(image.dataProvider)
        let raw = try #require(dataProvider.data as Data?)
        let bytesPerRow = image.bytesPerRow
        let x = Int(round(128.0 * 0.77))
        let yTopDown = Int(round(128.0 * 0.23))
        let offset = yTopDown * bytesPerRow + x * 4
        #expect(offset + 3 < raw.count)
        let alpha = raw[offset + 3]
        #expect(alpha > 220)
    }
}
