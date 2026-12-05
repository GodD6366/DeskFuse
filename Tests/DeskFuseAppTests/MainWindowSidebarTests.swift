import AppKit
import SwiftUI
import Testing
@testable import DeskFuseApp

@MainActor
struct MainWindowSidebarTests {
    @Test(arguments: [NSAppearance.Name.aqua, .darkAqua])
    func sidebarHeaderReceivesClicksAboveTheScrollView(appearance: NSAppearance.Name) throws {
        _ = NSApplication.shared
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let runtime = AppRuntime(directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString),
                                 board: board, ephemeral: true)
        let controller = MainWindowController(runtime: runtime)
        let window = try #require(controller.window)
        defer { window.close() }
        window.appearance = NSAppearance(named: appearance)
        try #require(controller.state.sidebarVisible)
        let windowFrameView = try #require(window.contentView?.superview)
        windowFrameView.layoutSubtreeIfNeeded()
        windowFrameView.displayIfNeeded()

        let buttonSize = DFMetrics.compactControlHeight
        let toggleX = DFMetrics.sidebarWidth - (DFSpace.s + 2) - buttonSize / 2
        let healthX = toggleX - buttonSize - DFSpace.xs
        for (label, centerX) in [("运行状态", healthX), ("隐藏侧栏", toggleX)] {
            for (offsetX, offsetY): (CGFloat, CGFloat) in [(0, 0), (-10, 0), (10, 0), (0, -10), (0, 10)] {
                let point = NSPoint(x: centerX + offsetX, y: window.frame.height - 15 + offsetY)
                let hitsShell = windowFrameView.hitTest(point) is NSHostingView<MainShellView>
                #expect(hitsShell, "\(label) at offset (\(offsetX), \(offsetY)) must hit the main shell, not the scroll view or title bar")
            }
        }
    }
}
