import AppKit
import DeskFuseCore
import QuickLookUI
import VisionKit
import Testing
@testable import DeskFuseApp

@MainActor
struct HistoryPreviewTests {
    private func wait(_ details: @autoclosure () -> String = "", sourceLocation: SourceLocation = #_sourceLocation,
                      until ready: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while !ready(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        try #require(ready(), "\(details())", sourceLocation: sourceLocation)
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

        // Rasterize a document at a fixed resolution. A lazy NSImage drawing
        // handler inherits the host screen's backing scale when encoded as TIFF.
        let sample = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 1600, pixelsHigh: 1200,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ))
        let context = try #require(NSGraphicsContext(bitmapImageRep: sample))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        NSColor.white.setFill()
        NSRect(x: 0, y: 0, width: 1600, height: 1200).fill()
        for (index, line) in ["Clipboard Preview", "Reference number 7429", "Select and copy the text."].enumerated() {
            (line as NSString).draw(at: NSPoint(x: 140, y: 760 - index * 160), withAttributes: [
                .font: NSFont(name: "Helvetica", size: 96) ?? NSFont.systemFont(ofSize: 96),
                .foregroundColor: NSColor.black,
            ])
        }
        NSGraphicsContext.restoreGraphicsState()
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
        func verifyImage(_ name: String, window: () -> NSWindow?) async throws -> Bool {
            // swift test has no NSApplication.run() driving display passes. Flush the
            // hosting view before checking its SwiftUI children and their geometry.
            func layout() -> NSView? {
                guard let panel = window() else { return nil }
                panel.contentView?.layoutSubtreeIfNeeded()
                panel.displayIfNeeded()
                return panel.contentView
            }
            try await wait("\(name) preview missing overlay") { overlay(in: layout()) != nil }
            // SwiftUI can replace the AppKit view during a display pass. Check
            // layout and Live Text on the same, currently attached overlay.
            func fittedOverlay() -> ImageAnalysisOverlayView? {
                guard let current = overlay(in: layout()), current.window === window(),
                      current.bounds.height > 0,
                      abs(current.bounds.width - current.bounds.height * 4 / 3) < 2 else { return nil }
                return current
            }
            try await wait("\(name) preview missing fitted overlay") { fittedOverlay() != nil }
            guard ImageAnalyzer.isSupported else { return false }
            // The system OCR service took 21.6 s on a cold Apple Silicon runner.
            // Keep the 10 s UI deadlines independent of recognition. A detached
            // or incorrectly sized overlay must fail even while OCR is pending.
            let recognitionDeadline = ContinuousClock.now.advanced(by: .seconds(60))
            while ContinuousClock.now < recognitionDeadline {
                let visible = try #require(fittedOverlay(), "\(name) lost its fitted preview during OCR")
                if visible.analysis != nil { break }
                try await Task.sleep(for: .milliseconds(100))
            }
            let transcript = try #require(fittedOverlay()?.analysis?.transcript,
                                          "\(name) VisionKit did not return an analysis within 60 s")
            let environment = ProcessInfo.processInfo.environment
            if transcript.isEmpty, environment["GITHUB_ACTIONS"] == "true",
               environment["RUNNER_ENVIRONMENT"] == "github-hosted" {
                // Hosted Apple Silicon VMs can advertise Live Text but return no text
                // for this document. Keep layout checks and report the missing OCR.
                withKnownIssue("Hosted VisionKit returned no text in the \(name) preview") {
                    #expect(transcript.contains("7429"))
                }
                return false
            }
            try #require(transcript.contains("7429"), "Missing sample digits in \(name) preview")
            return true
        }
        preview.toggle(entry: imageRow, runtime: runtime, onError: fail)
        let canVerifyCopy = try await verifyImage("main") { preview.window }
        if canVerifyCopy {
            let panel = try #require(preview.window)
            let accessory = try #require(panel.titlebarAccessoryViewControllers.first { ($0.view as? NSButton)?.title == "复制全部文字" })
            try await wait {
                panel.displayIfNeeded()
                return !accessory.isHidden && accessory.view.window === panel
            }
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
        _ = try await verifyImage("floating") { floating.window }
        try await runtime.close()
    }
}
