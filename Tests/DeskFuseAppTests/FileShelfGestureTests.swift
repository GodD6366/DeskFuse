import AppKit
import DeskFuseCore
import Testing
@testable import DeskFuseApp

@MainActor
struct FileShelfGestureTests {
    private let oscillation: [CGFloat] = [0, 8, 16, 24, 16, 8, 0, 8, 16, 24, 16, 8, 0, 8, 16, 24, 16, 8, 0]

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

    @Test func requiresThreeFullRapidRoundTrips() {
        var shake = FileShelfShake()
        let small: [CGFloat] = [0, 4, 8, 12, 8, 4, 0, 4, 8, 12, 8, 4, 0]
        shake.begin(pasteboardCount: 4)
        #expect(revealed(&shake, points: small + small, count: 5, files: true, interval: 0.02) == 0)
        shake.begin(pasteboardCount: 4)
        #expect(revealed(&shake, points: Array(oscillation.dropLast()), count: 5, files: true) == 0)
        let completed = shake.sample(x: 0, time: 0.63, pasteboardCount: 5, hasFiles: true)
        #expect(completed)
        shake.begin(pasteboardCount: 4)
        #expect(revealed(&shake, points: [0, 24, 0, 24, 0, 24, 0], count: 5, files: true, interval: 0.17) == 0)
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

    private func enableShelf(_ runtime: AppRuntime) async throws {
        runtime.start()
        for _ in 0..<200 where !runtime.isReady { try await Task.sleep(for: .milliseconds(20)) }
        try #require(runtime.isReady)
        runtime.updatePreferences { $0.fileShelfEnabled = true }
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
        let runtime = AppRuntime(directory: directory.appendingPathComponent("runtime", isDirectory: true), board: board, ephemeral: true)
        try await enableShelf(runtime)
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
        try await runtime.close()
    }

    @Test func thumbnailAndSpaceFollowTheStackAndClickedTile() async throws {
        _ = NSApplication.shared
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let runtime = AppRuntime(directory: directory.appendingPathComponent("runtime", isDirectory: true), board: board, ephemeral: true)
        try await enableShelf(runtime)
        let controller = runtime.fileShelf
        defer { controller.stop() }
        let document = directory.appendingPathComponent("one.txt")
        let picture = directory.appendingPathComponent("two.png")
        try Data("hello".utf8).write(to: document)
        let bitmap = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 320, pixelsHigh: 160,
            bitsPerSample: 8, samplesPerPixel: 3, hasAlpha: false, isPlanar: false, colorSpaceName: .deviceRGB,
            bytesPerRow: 0, bitsPerPixel: 0))
        try #require(bitmap.representation(using: .png, properties: [:])).write(to: picture)
        let thumbnail = await FileShelfThumbnail.load(picture, size: 80, scale: 2)
        #expect(thumbnail != nil)
        controller.add([document])
        controller.addRemote([picture])
        controller.show(runtime: runtime)
        let panel = try #require(NSApp.windows.first { $0.title == "文件暂存抽屉" && $0.isVisible })
        func press(_ window: NSWindow, _ code: UInt16 = 49, flags: NSEvent.ModifierFlags = [], repeated: Bool = false) throws {
            let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags,
                timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: " ",
                charactersIgnoringModifiers: " ", isARepeat: repeated, keyCode: code))
            window.sendEvent(event)
        }
        try press(panel, flags: .shift)
        #expect(!controller.preview.isVisible)
        try press(panel)
        let preview = try #require(controller.preview.window)
        #expect(preview.title == picture.lastPathComponent)
        try press(preview, repeated: true)
        #expect(controller.preview.isVisible)
        try press(preview)
        #expect(!controller.preview.isVisible)
        controller.toggleExpanded()
        let surface = try #require(panel.contentView)
        func tile(_ view: NSView) -> FileShelfDragView? {
            if let drag = view as? FileShelfDragView, drag.urls == [document] { return drag }
            return view.subviews.lazy.compactMap { tile($0) }.first
        }
        for _ in 0..<50 where tile(surface) == nil { try await Task.sleep(for: .milliseconds(20)) }
        let target = try #require(tile(surface))
        let click = try #require(NSEvent.mouseEvent(with: .leftMouseDown, location: .zero, modifierFlags: [],
            timestamp: 0, windowNumber: panel.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
        target.mouseDown(with: click)
        try press(panel)
        #expect(controller.preview.window?.title == document.lastPathComponent)
        try press(try #require(controller.preview.window), 53)
        #expect(!controller.preview.isVisible)
        try press(panel)
        controller.removeRemote([document])
        #expect(!controller.preview.isVisible)
        try press(panel)
        #expect(controller.preview.window?.title == picture.lastPathComponent)
        controller.hideRemote()
        #expect(!controller.preview.isVisible)
        #expect(controller.shelf.urls == [picture])
        try await runtime.close()
    }

    @Test func remoteShowIsIdempotentAndNeverEchoesAReveal() async throws {
        _ = NSApplication.shared
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let runtime = AppRuntime(directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString), board: board, ephemeral: true)
        try await enableShelf(runtime)
        _ = runtime.devicesModel()
        let controller = runtime.fileShelf
        defer { controller.stop() }
        var reveals = 0
        controller.onReveal = { _ in reveals += 1 }
        controller.show(runtime: runtime)
        let panel = try #require(NSApp.windows.first { $0.title == "文件暂存抽屉" && $0.isVisible })
        let expectedCompact = NSSize(width: DFMetrics.fileShelfSize.width + DFMetrics.fileShelfShadowPad * 2,
                                     height: DFMetrics.fileShelfSize.height + DFMetrics.fileShelfShadowPad * 2)
        let expectedExpanded = NSSize(width: DFMetrics.fileShelfExpandedSize.width + DFMetrics.fileShelfShadowPad * 2,
                                      height: DFMetrics.fileShelfExpandedSize.height + DFMetrics.fileShelfShadowPad * 2)
        #expect(panel.frame.size == expectedCompact)
        controller.toggleExpanded()
        controller.show(runtime: runtime)
        #expect(panel.isVisible && panel.frame.size == expectedExpanded)
        #expect(reveals == 0)
        controller.stop()
        #expect(!panel.isVisible)
        controller.toggle(runtime: runtime)
        #expect(reveals == 1)
        try await runtime.close()
    }

    @Test func glassShellUsesCutoutOuterShadowAndPassThroughMargin() async throws {
        _ = NSApplication.shared
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let runtime = AppRuntime(directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString), board: board, ephemeral: true)
        try await enableShelf(runtime)
        let controller = runtime.fileShelf
        controller.show(runtime: runtime)
        defer { controller.stop() }
        let panel = try #require(NSApp.windows.first { $0.delegate === controller })
        let stage = try #require(panel.contentView)
        #expect(!panel.hasShadow && !panel.isOpaque)
        // Outer shadow margin must not intercept clicks/drags.
        #expect(stage.hitTest(NSPoint(x: 4, y: 4)) == nil)
        let trayView = try #require(stage.subviews.first)
        let host: NSView
        if #available(macOS 26.0, *) {
            let glass = try #require(trayView as? NSGlassEffectView)
            #expect(glass.style == .regular)
            host = try #require(glass.contentView)
        } else {
            let material = try #require(trayView as? NSVisualEffectView)
            #expect(material.material == .popover && material.blendingMode == .behindWindow)
            host = try #require(material.subviews.first { $0.registeredDraggedTypes.contains(.fileURL) })
        }
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            panel.appearance = NSAppearance(named: appearance)
            stage.layoutSubtreeIfNeeded()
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
        try await runtime.close()
    }

    @Test func normalizedAnchorMapsConsistentlyAcrossDifferentScreens() {
        let primary = NSRect(x: 0, y: 0, width: 1920, height: 1080)
        let secondary = NSRect(x: 1920, y: 0, width: 2560, height: 1440)
        let tray = DFMetrics.fileShelfSize
        // Top-left corner maps to (0, 0) on both displays (visual top-left = maxY - height in AppKit).
        let topLeft = ShelfAnchor(x: 0, y: 0)
        let r1 = FileShelfPlacement.trayRect(for: topLeft, traySize: tray, in: primary)
        let r2 = FileShelfPlacement.trayRect(for: topLeft, traySize: tray, in: secondary)
        #expect(r1.minX == primary.minX + DFSpace.m && r1.maxY == primary.maxY - DFSpace.m)
        #expect(r2.minX == secondary.minX + DFSpace.m && r2.maxY == secondary.maxY - DFSpace.m)
        // Bottom-right corner maps to (1, 1) on both displays.
        let bottomRight = ShelfAnchor(x: 1, y: 1)
        let b1 = FileShelfPlacement.trayRect(for: bottomRight, traySize: tray, in: primary)
        let b2 = FileShelfPlacement.trayRect(for: bottomRight, traySize: tray, in: secondary)
        #expect(b1.maxX == primary.maxX - DFSpace.m && b1.minY == primary.minY + DFSpace.m)
        #expect(b2.maxX == secondary.maxX - DFSpace.m && b2.minY == secondary.minY + DFSpace.m)
        // Window frame expands uniformly by shadow padding.
        let winRect = FileShelfPlacement.windowRect(for: r1)
        #expect(winRect.width == tray.width + DFMetrics.fileShelfShadowPad * 2)
        #expect(winRect.height == tray.height + DFMetrics.fileShelfShadowPad * 2)
        // Round-trip from positioned tray rect back to normalized anchor.
        let mid = ShelfAnchor(x: 0.35, y: 0.65)
        let midRect = FileShelfPlacement.trayRect(for: mid, traySize: tray, in: primary)
        let roundTripped = FileShelfPlacement.anchor(forTrayRect: midRect, in: primary)
        #expect(abs(roundTripped.x - mid.x) < 0.01 && abs(roundTripped.y - mid.y) < 0.01)
    }

    @Test func repositionBroadcastsNewAnchorAndClearEmptiesShelf() async throws {
        _ = NSApplication.shared
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let fileA = directory.appendingPathComponent("a.txt")
        let fileB = directory.appendingPathComponent("b.txt")
        try Data("a".utf8).write(to: fileA)
        try Data("b".utf8).write(to: fileB)

        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let runtime = AppRuntime(directory: directory.appendingPathComponent("runtime", isDirectory: true), board: board, ephemeral: true)
        try await enableShelf(runtime)
        _ = runtime.devicesModel()
        let controller = runtime.fileShelf
        defer { controller.stop() }

        var revealedAnchors: [ShelfAnchor] = []
        var removedBatches: [[URL]] = []
        controller.onReveal = { revealedAnchors.append($0) }
        controller.onLocalRemove = { removedBatches.append($0) }

        controller.add([fileA, fileB])
        controller.show(runtime: runtime, anchor: ShelfAnchor(x: 0.1, y: 0.1))
        let panel = try #require(NSApp.windows.compactMap { $0 as? NSPanel }.first { $0.delegate === controller && $0.isVisible })
        let screen = try #require(panel.screen ?? NSScreen.main)
        let targetTray = FileShelfPlacement.trayRect(for: ShelfAnchor(x: 0.85, y: 0.75), traySize: DFMetrics.fileShelfSize, in: screen.visibleFrame)
        panel.setFrame(FileShelfPlacement.windowRect(for: targetTray), display: false)
        controller.didReposition(panel: panel)

        #expect(revealedAnchors.count == 1)
        #expect(abs(controller.currentAnchor.x - 0.85) < 0.02)
        #expect(abs(controller.currentAnchor.y - 0.75) < 0.02)

        controller.clear()
        #expect(controller.shelf.urls.isEmpty)
        #expect(removedBatches.flatMap { $0 } == [fileA, fileB])
        #expect(FileManager.default.fileExists(atPath: fileA.path) && FileManager.default.fileExists(atPath: fileB.path))
        try await runtime.close()
    }

    @Test func hideRemoteDoesNotEchoLocalClose() async throws {
        _ = NSApplication.shared
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let runtime = AppRuntime(directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString), board: board, ephemeral: true)
        try await enableShelf(runtime)
        _ = runtime.devicesModel()
        let controller = runtime.fileShelf
        defer { controller.stop() }
        var localCloses = 0
        controller.onLocalClose = { localCloses += 1 }
        controller.show(runtime: runtime, anchor: ShelfAnchor(x: 0.3, y: 0.7))
        #expect(controller.isVisible && controller.currentAnchor == ShelfAnchor(x: 0.3, y: 0.7))
        controller.hideRemote()
        #expect(!controller.isVisible && localCloses == 0)
        controller.show(runtime: runtime)
        controller.close()
        #expect(!controller.isVisible && localCloses == 1)
        try await runtime.close()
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
        controller.onReveal = { _ in reveals += 1 }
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
