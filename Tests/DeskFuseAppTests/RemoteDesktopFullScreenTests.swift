import AppKit
import DeskFuseCore
import SwiftUI
import Testing
@testable import DeskFuseApp

@MainActor
struct RemoteDesktopFullScreenTests {
    @Test func initialWindowSizeDoesNotLimitNativeFullScreen() async throws {
        _ = NSApplication.shared
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let peer = try NativeIdentity.ephemeral().deviceID
        var trust = try PeerTrustStore(directory: directory)
        try trust.trust(TrustedPeer(deviceID: peer, pairingContextID: Data(repeating: 9, count: 32), trustedAt: Date()))
        let main = try await NativeMainNode.open(
            identity: .ephemeral(), peer: peer, directory: directory,
            options: ControlSessionOptions(capabilities: [.heartbeat, .remoteView]), transport: .tcp
        )
        defer { main.close() }
        let session = RemoteComputerSession(peerID: peer, peerName: "DeskFuse 布局测试", main: main, featureEnabled: false)
        let display = RemoteDisplayInfo(displayID: 1, name: "16:9", width: 1920, height: 1080,
                                        pixelWidth: 3840, pixelHeight: 2160, scaleFactor: 2, refreshHz: 60,
                                        isMain: true, isVirtual: false, originX: 0, originY: 0)
        let controller = RemoteDesktopWindowController(display: display, allDisplays: [display], session: session)
        let window = try #require(controller.window)
        defer { window.close() }
        let host = try #require(window.contentViewController as? NSHostingController<RemoteDesktopOverlayView>)
        let screen = try #require(window.screen ?? NSScreen.main)
        let original = window.frame
        let originalContent = window.contentLayoutRect.size

        // AppKit computes full-screen constraints on the next run loop turn.
        // Exercise the real window offscreen without switching the user's Space.
        await withCheckedContinuation { continuation in
            RunLoop.main.perform { continuation.resume() }
        }
        window.layoutIfNeeded()
        #expect(window.maxFullScreenContentSize.width >= screen.frame.width)
        #expect(window.maxFullScreenContentSize.height >= screen.frame.height)

        window.setContentSize(screen.frame.size)
        window.layoutIfNeeded()
        #expect(host.rootView.canvas.bounds.size == screen.frame.size)
        window.setFrame(original, display: false)
        window.layoutIfNeeded()
        #expect(host.rootView.canvas.bounds.size == originalContent)
    }
}
