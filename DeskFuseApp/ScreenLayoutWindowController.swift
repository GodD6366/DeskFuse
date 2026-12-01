import AppKit
import DeskFuseAppSupport
import DeskFuseCore
import SwiftUI

@MainActor
final class ScreenLayoutWindowController: NSWindowController, NSWindowDelegate {
    let model: ScreenLayoutEditorModel

    init(store: ScreenLayoutStore, layout: ScreenLayout?,
         unavailable: Set<ScreenLayoutDisplayKey> = [], deviceNames: [String: String] = [:]) {
        model = ScreenLayoutEditorModel(
            store: store,
            layout: layout,
            unavailable: unavailable,
            deviceNames: deviceNames
        )
        let hosting = NSHostingController(rootView: ScreenLayoutEditorView(model: model))
        let window = NSWindow(contentViewController: hosting)
        window.title = "多显示器布局（开发）"
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        window.setContentSize(NSSize(width: 820, height: 600))
        window.minSize = NSSize(width: 760, height: 520)
        window.isReleasedWhenClosed = false
        window.center()
        super.init(window: window)
        window.delegate = self
        window.setAccessibilityIdentifier("DeskFuseNativeScreenLayout")
    }

    required init?(coder: NSCoder) { fatalError("Programmatic native window") }

    func present() {
        window?.center()
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }
}
