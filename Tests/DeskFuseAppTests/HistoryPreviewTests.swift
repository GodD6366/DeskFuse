import AppKit
import DeskFuseCore
import QuickLookUI
import VisionKit
import Testing
@testable import DeskFuseApp

@MainActor
struct HistoryPreviewTests {
    private func wait(until ready: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while !ready(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        try #require(ready())
    }

    @Test func selectionWhileOpeningAndReopenKeepTheRequestedItem() async throws {
        _ = NSApplication.shared
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let board = NSPasteboard.withUniqueName()
        let runtime = AppRuntime(directory: directory, board: board, ephemeral: true)
        let preview = HistoryPanelSystemQuickLook()
        defer { preview.close(); board.releaseGlobally(); try? FileManager.default.removeItem(at: directory) }
        let store = try ClipboardHistoryStore(directory: directory)
        let files = ["one.txt", "two.txt"].map { directory.appendingPathComponent($0) }
        for file in files { try Data(file.lastPathComponent.utf8).write(to: file) }
        let fileID = try await store.recordFiles(.local(files), names: files.map { $0.lastPathComponent })
        try await store.close()
        runtime.start()
        try await wait { runtime.isReady || runtime.startupError != nil }
        let session = try #require(runtime.session)
        _ = try await session.insertText("first preview")
        _ = try await session.insertText("second preview")
        let rows = try await session.rows(query: "preview", favorites: false)
        let first = try #require(rows.first { $0.preview == "first preview" })
        let second = try #require(rows.first { $0.preview == "second preview" })
        let fail: @MainActor (String) -> Void = { Issue.record("Preview failed: \($0)") }
        func displayedText() -> String? {
            guard let view = preview.window?.contentView as? QLPreviewView,
                  let url = view.previewItem?.previewItemURL else { return nil }
            return try? String(contentsOf: url, encoding: .utf8)
        }
        preview.toggle(entry: first, runtime: runtime, onError: fail)
        preview.follow(entry: second, runtime: runtime, onError: fail)
        try await wait { displayedText() == "second preview" }
        let window = try #require(preview.window)
        let screen = try #require(window.screen).visibleFrame
        #expect(abs(window.frame.width - screen.width * 0.88) <= 1)
        #expect(abs(window.frame.height - screen.height * 0.88) <= 1)
        #expect(abs(window.frame.midX - screen.midX) <= 1)
        #expect(abs(window.frame.midY - screen.midY) <= 1)
        preview.window?.resignKey()
        #expect(displayedText() == "second preview")
        #expect(preview.close())
        preview.show(entry: second, runtime: runtime, format: .plainText, onError: fail)
        try await wait { displayedText() == "second preview" }
        #expect(preview.close())
        let fileRows = try await session.rows(query: "", favorites: false, kind: .file)
        let fileRow = try #require(fileRows.first { $0.id == fileID })
        preview.toggle(entry: fileRow, runtime: runtime, onError: fail)
        try await wait { displayedText() == "one.txt" }
        #expect(preview.moveFile(by: 1))
        #expect(displayedText() == "two.txt")
        preview.window?.performClose(nil)
        try await wait { !preview.isVisible }
        preview.toggle(entry: fileRow, runtime: runtime, onError: fail)
        try await wait { displayedText() == "one.txt" }
        #expect(preview.close())

        let size = NSSize(width: 800, height: 600)
        let sample = NSImage(size: size, flipped: false) { rect in
            NSColor.white.setFill(); rect.fill()
            ("Preview 7429" as NSString).draw(at: NSPoint(x: 60, y: 300), withAttributes: [.font: NSFont.systemFont(ofSize: 72), .foregroundColor: NSColor.black])
            return true
        }
        let imageID = try await session.insertImage(try #require(sample.tiffRepresentation))
        let images = try await session.rows(query: "", favorites: false)
        let imageRow = try #require(images.first { $0.id == imageID })
        func overlay(in view: NSView?) -> ImageAnalysisOverlayView? {
            if let overlay = view as? ImageAnalysisOverlayView { return overlay }
            for child in view?.subviews ?? [] {
                if let found = overlay(in: child) { return found }
            }
            return nil
        }
        func verifyImage(_ window: @escaping () -> NSWindow?) async throws {
            try await wait { overlay(in: window()?.contentView) != nil }
            let overlay = try #require(overlay(in: window()?.contentView))
            try await wait { overlay.bounds.height > 0 && abs(overlay.bounds.width - overlay.bounds.height * 4 / 3) < 2 }
            if ImageAnalyzer.isSupported {
                try await wait { overlay.analysis?.transcript.contains("7429") == true }
            }
        }
        preview.toggle(entry: imageRow, runtime: runtime, onError: fail)
        try await verifyImage { preview.window }
        if ImageAnalyzer.isSupported {
            let panel = try #require(preview.window)
            let accessory = try #require(panel.titlebarAccessoryViewControllers.first { ($0.view as? NSButton)?.title == "复制全部文字" })
            try await wait { !accessory.isHidden && accessory.view.window === panel }
            let liveText = try #require(overlay(in: panel.contentView))
            #expect(!liveText.isSupplementaryInterfaceHidden)
            #expect(!accessory.view.convert(accessory.view.bounds, to: nil).intersects(liveText.convert(liveText.bounds, to: nil)))
            let button = try #require(accessory.view as? NSButton)
            #expect(button.sendAction(button.action, to: button.target))
            #expect(board.string(forType: .string)?.contains("7429") == true)
        }
        #expect(preview.close())
        let floating = HistoryPanelQuickPreviewController()
        defer { floating.close() }
        floating.toggle(entry: imageRow, runtime: runtime, isDockMode: false, navigate: { _ in }, onPaste: {}, onError: fail)
        try await verifyImage { floating.window }
        try await runtime.close()
    }
}
