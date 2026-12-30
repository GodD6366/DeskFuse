import AppKit
import DeskFuseCore
import SwiftUI
import Testing
@testable import DeskFuseApp

@MainActor
struct FeatureDemoTests {
    @Test func timelineWrapsWithoutDependingOnWallClockPhase() {
        #expect(DFFeatureDemo.phase(0) == 0)
        #expect(DFFeatureDemo.phase(DFFeatureDemo.period / 2) == 0.5)
        #expect(DFFeatureDemo.phase(DFFeatureDemo.period) == 0)
        #expect(DFFeatureDemo.phase(-DFFeatureDemo.period / 4) == 0.75)
    }

    @Test func openingTheGateDoesNotActivateTheFeatureOrChangeOtherSettings() async throws {
        _ = NSApplication.shared
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let runtime = AppRuntime(directory: directory, board: board, ephemeral: true)
        runtime.start()
        for _ in 0..<200 where !runtime.isReady { try await Task.sleep(for: .milliseconds(20)) }
        try #require(runtime.isReady)
        #expect(!runtime.preferences.isFeatureEnabled(.workflows))
        runtime.setFeature(.files, enabled: false)
        let gate = FeatureDisabledGateView(feature: .workflows, runtime: runtime) {
            Issue.record("Enabling must not detour through Settings")
        }
        let before = runtime.preferences.disabledFeatures
        let changeCount = board.changeCount
        let host = NSHostingView(rootView: gate)
        host.frame.size = CGSize(width: 740, height: 540)
        host.layoutSubtreeIfNeeded()
        let image = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: image)
        #expect(image.pixelsWide >= 740)
        #expect(runtime.preferences.disabledFeatures == before)
        #expect(board.changeCount == changeCount)
        gate.enableFeature()
        #expect(runtime.preferences.isFeatureEnabled(.workflows))
        #expect(!runtime.preferences.isFeatureEnabled(.files))
        try await runtime.close()
    }

    @Test(arguments: NativeFeature.allCases)
    func illustrationsRenderMotionAndAStableLoop(feature: NativeFeature) throws {
        _ = NSApplication.shared
        for dark in [false, true] {
            // Compare independently drawn frames in the same bitmap format and color space.
            let bounds = CGRect(origin: .zero, size: DFFeatureDemo.size)
            let colorSpace = try #require(CGColorSpace(name: CGColorSpace.sRGB))
            let context = try #require(CGContext(
                data: nil, width: Int(bounds.width), height: Int(bounds.height),
                bitsPerComponent: 8, bytesPerRow: Int(bounds.width) * 4,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ))
            func pixels(at progress: Double) throws -> Data {
                let scene = DFFeatureDemo.frame(feature, progress: progress, dark: dark)
                    .frame(width: bounds.width, height: bounds.height)
                context.clear(bounds)
                context.saveGState()
                ImageRenderer(content: scene).render { _, draw in draw(context) }
                context.restoreGState()
                return Data(bytes: try #require(context.data), count: context.bytesPerRow * context.height)
            }
            let first = try pixels(at: 0)
            let final = try pixels(at: 1)
            let moving = try pixels(at: 0.43)
            let still = try pixels(at: DFFeatureDemo.still)
            #expect(first.elementsEqual(final))
            #expect(try pixels(at: 0.25).elementsEqual(pixels(at: 1.25)))
            #expect(!first.elementsEqual(moving))
            #expect(!still.elementsEqual(moving))
        }
    }
}
