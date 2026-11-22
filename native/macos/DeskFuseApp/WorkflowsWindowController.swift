import AppKit
import SwiftUI

@MainActor
final class WorkflowsWindowController: NSWindowController, NSWindowDelegate {
    let model: WorkflowsModel
    let automation: WorkflowsAutomationModel
    var didClose: (() -> Void)?

    init(runtime: AppRuntime) {
        model = WorkflowsModel(runtime: runtime)
        automation = WorkflowsAutomationModel(runtime: runtime)
        let hosting = NSHostingController(
            rootView: WorkflowsView(
                runtime: runtime,
                model: model,
                automation: automation
            )
        )
        let window = NSWindow(contentViewController: hosting)
        window.title = "DeskFuse Native Dev · 工作流"
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        window.setContentSize(NSSize(width: 980, height: 720))
        window.minSize = NSSize(width: 860, height: 620)
        window.isReleasedWhenClosed = false
        window.center()
        super.init(window: window)
        window.delegate = self
        window.setAccessibilityIdentifier("DeskFuseNativeWorkflows")
    }

    required init?(coder: NSCoder) { fatalError("Programmatic native window") }

    func present() {
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func windowWillClose(_ notification: Notification) {
        model.releaseViews()
        automation.releaseViews()
        didClose?()
    }
}
