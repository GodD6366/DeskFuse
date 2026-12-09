import AppKit
import Testing
@testable import DeskFuseApp

@MainActor
struct FileShelfGestureTests {
    private let oscillation: [CGFloat] = [0, 4, 8, 12, 8, 4, 0, 4, 8, 12, 8, 4, 0]

    private func revealed(_ shake: inout FileShelfShake, points: [CGFloat], count: Int, files: Bool, interval: TimeInterval = 0.035) -> Int {
        points.enumerated().filter { index, point in
            shake.sample(x: point, time: Double(index) * interval, pasteboardCount: count, hasFiles: files)
        }.count
    }

    @Test func revealsOncePerFileDragEvenWithSmallPointerDeltas() {
        var shake = FileShelfShake()
        shake.begin(pasteboardCount: 4)
        #expect(revealed(&shake, points: oscillation + oscillation, count: 5, files: true) == 1)
        shake.begin(pasteboardCount: 5)
        #expect(revealed(&shake, points: oscillation, count: 6, files: true) == 1)
    }

    @Test func staleFilePasteboardTextDragsAndOrdinaryMotionCannotReveal() {
        var shake = FileShelfShake()
        shake.begin(pasteboardCount: 4)
        #expect(revealed(&shake, points: oscillation, count: 4, files: true) == 0)
        #expect(revealed(&shake, points: oscillation, count: 5, files: false) == 0)
        shake.begin(pasteboardCount: 5)
        #expect(revealed(&shake, points: [0, 20, 40, 80, 120], count: 6, files: true) == 0)
        shake.begin(pasteboardCount: 6)
        #expect(revealed(&shake, points: oscillation, count: 7, files: true, interval: 0.35) == 0)
    }

    @Test func remoteUpdatesDoNotEchoLocalReferences() throws {
        let controller = FileShelfController()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let local = directory.appendingPathComponent("local")
        let remote = directory.appendingPathComponent("remote")
        try Data([7]).write(to: remote)
        var added: [[URL]] = [], removed: [[URL]] = []
        controller.onLocalAdd = { added.append($0) }
        controller.onLocalRemove = { removed.append($0) }
        controller.add([local, local]); controller.add([local]); controller.addRemote([remote])
        #expect(added == [[local]])
        controller.setPreparing(2); controller.report("无法读取远端文件")
        #expect(controller.preparingCount == 2 && controller.message == "无法读取远端文件")
        #expect(controller.shelf.urls == [local, remote])
        controller.remove([remote])
        #expect(removed == [[remote]])
        #expect(try Data(contentsOf: remote) == Data([7]))
        controller.remove([remote]); controller.removeRemote([local]); controller.clear()
        #expect(removed == [[remote]] && controller.shelf.urls.isEmpty)
        controller.setPreparing(0)
        #expect(controller.preparingCount == 0)
    }

    @Test func pendingDownloadsDoNotBlockReadyNativeDragTargets() async throws {
        _ = NSApplication.shared
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let files = [directory.appendingPathComponent("一.txt"), directory.appendingPathComponent("二.txt")]
        for file in files { try Data([1]).write(to: file) }
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let runtime = AppRuntime(directory: directory, board: board, ephemeral: true)
        let controller = runtime.fileShelf
        controller.add([files[0]])
        controller.addRemote([files[1]])
        controller.setPreparing(1)
        controller.show(runtime: runtime)
        defer { controller.stop() }
        let panel = try #require(NSApp.windows.first { $0.title == "文件暂存抽屉" && $0.isVisible })
        let surface = try #require(panel.contentView)
        func descendants(of view: NSView) -> [NSView] { [view] + view.subviews.flatMap { descendants(of: $0) } }
        func hits(_ urls: [URL]) -> Bool {
            surface.layoutSubtreeIfNeeded()
            return descendants(of: surface).compactMap { $0 as? FileShelfDragView }.contains { view in
                guard view.urls == urls && !view.bounds.isEmpty else { return false }
                let center = surface.convert(NSPoint(x: view.bounds.midX, y: view.bounds.midY), from: view)
                return surface.hitTest(center) === view
            }
        }
        for _ in 0..<50 where !hits(files) { try await Task.sleep(for: .milliseconds(20)) }
        #expect(hits(files))
        #expect(descendants(of: surface).contains { $0.registeredDraggedTypes.contains(.fileURL) })
        controller.toggleExpanded()
        for _ in 0..<50 where !files.allSatisfy({ hits([$0]) }) { try await Task.sleep(for: .milliseconds(20)) }
        #expect(files.allSatisfy { hits([$0]) })
    }

    @Test func remoteShowIsIdempotentAndNeverEchoesAReveal() throws {
        _ = NSApplication.shared
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let runtime = AppRuntime(directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString), board: board, ephemeral: true)
        _ = runtime.devicesModel()
        let controller = runtime.fileShelf
        defer { controller.stop() }
        var reveals = 0
        controller.onReveal = { reveals += 1 }
        controller.show(runtime: runtime)
        let panel = try #require(NSApp.windows.first { $0.title == "文件暂存抽屉" && $0.isVisible })
        #expect(panel.frame.size == DFMetrics.fileShelfSize)
        controller.toggleExpanded()
        controller.show(runtime: runtime)
        #expect(panel.isVisible && panel.frame.size == DFMetrics.fileShelfExpandedSize)
        #expect(reveals == 0)
        controller.stop()
        #expect(!panel.isVisible)
        controller.toggle(runtime: runtime)
        #expect(reveals == 1)
    }

    @Test func glassShellHasNoWindowShadowOrOpaqueHostCorners() throws {
        _ = NSApplication.shared
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let runtime = AppRuntime(directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString), board: board, ephemeral: true)
        let controller = runtime.fileShelf
        controller.show(runtime: runtime)
        defer { controller.stop() }
        let panel = try #require(NSApp.windows.first { $0.delegate === controller })
        let surface = try #require(panel.contentView)
        #expect(!panel.hasShadow && !panel.isOpaque)
        let host: NSView
        if #available(macOS 26.0, *) {
            let glass = try #require(surface as? NSGlassEffectView)
            #expect(glass.style == .clear)
            host = try #require(glass.contentView)
        } else {
            let material = try #require(surface as? NSVisualEffectView)
            #expect(material.material == .popover && material.blendingMode == .behindWindow)
            host = try #require(material.subviews.first { $0.registeredDraggedTypes.contains(.fileURL) })
        }
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            panel.appearance = NSAppearance(named: appearance)
            surface.layoutSubtreeIfNeeded()
            panel.displayIfNeeded()
            let image = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: image)
            for horizontal in [1, image.pixelsWide - 2] {
                for vertical in [1, image.pixelsHigh - 2] {
                    let pixel = try #require(image.colorAt(x: horizontal, y: vertical))
                    #expect(pixel.alphaComponent == 0)
                }
            }
        }
    }

    @Test func disabledFileShelfRejectsEveryPresentationEntryPoint() async throws {
        _ = NSApplication.shared
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let runtime = AppRuntime(directory: directory, board: board, ephemeral: true)
        runtime.start()
        for _ in 0..<200 where !runtime.isReady { try await Task.sleep(for: .milliseconds(20)) }
        #expect(runtime.isReady)
        runtime.updatePreferences { $0.fileShelfEnabled = false }
        let controller = runtime.fileShelf
        _ = runtime.devicesModel()
        var reveals = 0
        controller.onReveal = { reveals += 1 }
        controller.start(runtime: runtime)
        controller.revealFromShake(runtime: runtime)
        controller.toggle(runtime: runtime)
        controller.show(runtime: runtime)
        #expect(!NSApp.windows.contains { $0.delegate === controller && $0.isVisible })
        #expect(reveals == 0)
        runtime.updatePreferences { $0.fileShelfEnabled = true }
        controller.toggle(runtime: runtime)
        #expect(NSApp.windows.contains { $0.delegate === controller && $0.isVisible })
        #expect(reveals == 1)
        runtime.updatePreferences { $0.fileShelfEnabled = false }
        #expect(!NSApp.windows.contains { $0.delegate === controller && $0.isVisible })
        try await runtime.close()
    }
}
