import AppKit
import DeskFuseAppSupport
import DeskFuseCore
import Foundation
import SwiftUI

@MainActor
final class HistoryWindowController: NSWindowController, NSWindowDelegate {
    let model: HistoryModel
    var didClose: (() -> Void)?

    init(runtime: AppRuntime) {
        model = HistoryModel(runtime: runtime)
        let view = HistoryView(runtime: runtime, model: model)
        let hosting = NSHostingController(rootView: view)
        let window = NSWindow(contentViewController: hosting)
        window.title = "DeskFuse Native Dev"
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        window.setContentSize(NSSize(width: 960, height: 640))
        window.minSize = NSSize(width: 720, height: 500)
        window.isReleasedWhenClosed = false
        window.center()
        super.init(window: window)
        window.delegate = self
        window.setAccessibilityIdentifier("DeskFuseNativeHistory")
    }
    required init?(coder: NSCoder) { fatalError("Programmatic native window") }
    func windowWillClose(_ notification: Notification) { model.releaseViews(); didClose?() }
    func present() { showWindow(nil); window?.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true) }
}

@MainActor
final class ApplicationDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem?
    private var controller: HistoryWindowController?
    private var runtime: AppRuntime!
    private var selfChecking = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        selfChecking = CommandLine.arguments.contains("--self-check") || CommandLine.arguments.contains("--resource-check") || CommandLine.arguments.contains("--input-delivery-check")
        let directory: URL
        let board: NSPasteboard
        if selfChecking {
            directory = FileManager.default.temporaryDirectory.appendingPathComponent("deskfuse-v2-app-check-\(UUID())")
            board = NSPasteboard(name: .init("DeskFuse-v2-app-check-\(UUID())"))
        } else {
            directory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("DeskFuse-v2-Development", isDirectory: true)
            board = .general
        }
        runtime = AppRuntime(directory: directory, board: board, ephemeral: selfChecking)
        installMenus()
        runtime.start()
        showHistory()
        if CommandLine.arguments.contains("--input-delivery-check") { Task { await inputDeliveryCheck() } }
        else if CommandLine.arguments.contains("--resource-check") { Task { await resourceCheck() } }
        else if selfChecking { Task { await selfCheck() } }
    }

    private func installMenus() {
        let main = NSMenu()
        let application = NSMenuItem()
        let appMenu = NSMenu()
        let history = NSMenuItem(title: "剪贴板历史", action: #selector(showHistory), keyEquivalent: "1")
        history.target = self
        appMenu.addItem(history)
        appMenu.addItem(withTitle: "隐藏 DeskFuse Native Dev", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "退出 DeskFuse Native Dev", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        application.submenu = appMenu
        main.addItem(application)
        let edit = NSMenuItem(title: "编辑", action: nil, keyEquivalent: "")
        let editMenu = NSMenu(title: "编辑")
        for (title, action, key) in [("剪切", "cut:", "x"), ("复制", "copy:", "c"), ("粘贴", "paste:", "v"), ("全选", "selectAll:", "a")] {
            editMenu.addItem(withTitle: title, action: Selector(action), keyEquivalent: key)
        }
        edit.submenu = editMenu
        main.addItem(edit)
        NSApp.mainMenu = main
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.button?.image = NSImage(systemSymbolName: "rectangle.on.rectangle", accessibilityDescription: "DeskFuse Native Dev")
        let menu = NSMenu()
        let open = NSMenuItem(title: "剪贴板历史…", action: #selector(showHistory), keyEquivalent: "")
        open.target = self
        menu.addItem(open)
        let capture = NSMenuItem(title: "记录当前剪贴板", action: #selector(captureCurrent), keyEquivalent: "")
        capture.target = self
        menu.addItem(capture)
        menu.addItem(.separator())
        let feedback = NSMenuItem(title: "反馈问题…", action: #selector(feedback), keyEquivalent: "")
        feedback.target = self
        menu.addItem(feedback)
        menu.addItem(withTitle: "退出", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        item.menu = menu
        statusItem = item
    }

    @objc private func showHistory() {
        if controller == nil {
            let next = HistoryWindowController(runtime: runtime)
            next.didClose = { [weak self] in self?.controller = nil }
            controller = next
        }
        controller?.present()
    }
    @objc private func captureCurrent() { showHistory(); Task { await controller?.model.capture() } }
    @objc private func feedback() { HistoryView.feedback() }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if selfChecking { return .terminateNow }
        Task {
            do { try await runtime.close(); sender.reply(toApplicationShouldTerminate: true) }
            catch {
                showHistory()
                controller?.model.error = "退出前未能物化剪贴板内容，已保留窗口。请重试退出或复制诊断后反馈。"
                sender.reply(toApplicationShouldTerminate: false)
            }
        }
        return .terminateLater
    }

    private func inputDeliveryCheck() async {
        var report: [String: Any] = ["scope": "own-process-native-keyboard-delivery", "usedGeneralPasteboard": false,
                                     "usedV1Data": false, "keychainWritten": false, "networkStarted": false]
        do {
            try await Task.sleep(for: .milliseconds(200)) // Allow the new native window's event loop to become active.
            var trials: [[String: Any]] = []
            for scenario in LocalInputReleaseScenario.allCases { trials.append(try await runLocalInputDeliveryCheck(scenario)) }
            report["trials"] = trials
            report["passed"] = trials.allSatisfy { $0["passed"] as? Bool == true }
            report["osEventsPosted"] = true
            report["globalHIDPostingPerformed"] = false
            report["globalInputCaptured"] = false
            report["cursorEventsPosted"] = false
            report["permissionPrompted"] = false
        } catch { report["passed"] = false; report["error"] = String(describing: error) }
        try? await runtime.close()
        runtime.board.releaseGlobally()
        try? FileManager.default.removeItem(at: runtime.directory)
        if let json = try? JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]) {
            FileHandle.standardOutput.write(json); FileHandle.standardOutput.write(Data([10]))
        }
        exit(report["passed"] as? Bool == true ? 0 : 1)
    }

    private func selfCheck() async {
        var report: [String: Any] = ["scope": "native-development-app-only", "usedGeneralPasteboard": false, "usedV1Data": false,
                                     "keychainWritten": false, "networkStarted": false, "bundleID": Bundle.main.bundleIdentifier ?? "none"]
        // The early-exit fixture owns an independent directory. Creating a child
        // while the primary session is creating/checking its parent races the
        // filesystem's mkdir/permission setup instead of testing App lifetime.
        let startupDirectory = runtime.directory.appendingPathExtension("startup-exit")
        do {
            report["step"] = "startup-exit"
            let startupRuntime = AppRuntime(directory: startupDirectory, board: runtime.board, ephemeral: true)
            startupRuntime.start()
            try await startupRuntime.close()
            let reopened = try await HistorySession.open(directory: startupDirectory, ephemeralIdentity: true)
            report["startupExitSettled"] = !startupRuntime.isReady && startupRuntime.session == nil
            try await reopened.close()
            report["step"] = "await-startup"
            let deadline = ContinuousClock.now.advanced(by: .seconds(10))
            while !runtime.isReady && runtime.startupError == nil && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
            guard runtime.isReady, let session = runtime.session, let controller else { throw AppActionError.sessionUnavailable }
            report["step"] = "manual-capture"
            let payload = "原生剪贴板已经接入历史库。\n搜索、收藏和复制，直接使用本机内容。\nNative AppKit + SwiftUI"
            runtime.board.clearContents()
            runtime.board.setString(payload, forType: .string)
            await controller.model.capture()
            guard controller.model.error == nil else {
                report["actionError"] = controller.model.error
                throw AppActionError.sessionUnavailable
            }
            report["step"] = "find-captured-row"
            let id = try await session.rows(query: "原生剪贴板", favorites: false).first?.id
            guard let id else { throw AppActionError.sessionUnavailable }
            report["step"] = "image-fixture"
            let alternateText = "会议记录\n讨论双机配对与撤权恢复，下一步验证真实输入。"
            let alternateID = try await session.insertFixture(text: alternateText)
            _ = try await session.insertFixture(text: "https://github.com/GodD6366/DeskFuse\n项目问题与反馈入口")
            let image = NSImage(size: NSSize(width: 96, height: 96), flipped: false) { rect in
                NSColor.systemTeal.setFill()
                rect.fill()
                NSColor.white.setFill()
                NSBezierPath(ovalIn: rect.insetBy(dx: 24, dy: 24)).fill()
                return true
            }
            guard let imageBytes = image.tiffRepresentation else { throw AppActionError.sessionUnavailable }
            runtime.board.clearContents()
            runtime.board.setData(imageBytes, forType: .tiff)
            let imageID = try await runtime.capture()
            runtime.board.clearContents()
            let ocrImageBytes = try textImageFixture()
            runtime.board.setData(ocrImageBytes, forType: .png)
            let ocrID = try await runtime.capture()
            await controller.model.refresh(select: ocrID)
            try await loadSelectedDetail(ocrID, model: controller.model)
            report["step"] = "recognition-with-selection-change"
            let recognition = Task { await controller.model.recognizeText() }
            let recognitionStartedDeadline = ContinuousClock.now.advanced(by: .seconds(2))
            while !controller.model.recognizingText, ContinuousClock.now < recognitionStartedDeadline { try await Task.sleep(for: .milliseconds(5)) }
            report["changedSelectionDuringOCR"] = controller.model.recognizingText
            controller.model.selection = alternateID
            try await loadSelectedDetail(alternateID, model: controller.model)
            await recognition.value
            if let recognitionError = controller.model.error {
                report["recognitionError"] = recognitionError
                throw AppActionError.sessionUnavailable
            }
            report["selectionSurvivedOCR"] = controller.model.selection == alternateID && controller.model.detail?.text == alternateText
            controller.model.selection = ocrID
            try await loadSelectedDetail(ocrID, model: controller.model)
            let ocrWorkers = await session.ocrWorkerMeasurements()
            report["ocrWorkerReaped"] = ocrWorkers.count == 1 && ocrWorkers.allSatisfy(\.reaped)
            let attempts = await session.ocrWorkerAttempts()
            report["ocrAttemptOutcomeRecorded"] = attempts.count == 1 && attempts[0].outcome == "completed" && attempts[0].reaped
            let diagnostic = await runtime.diagnostics(error: controller.model.error)
            report["ocrDiagnosticsOmitContent"] = !diagnostic.contains("DeskFuse OCR 7429") && !diagnostic.contains(payload) && !diagnostic.contains(alternateText)
            report["ocrTextRecognized"] = controller.model.detail?.recognized?.text.contains("7429") == true
            report["ocrSearchFindsImage"] = try await session.rows(query: "7429", favorites: false).map(\.id) == [ocrID]
            report["ocrPreservedImage"] = try await session.detail(ocrID).prepared.cachedBytes["public.png"] == ocrImageBytes
            await controller.model.copyRecognizedText()
            let recognizedText = controller.model.detail?.recognized?.text
            report["copiedOCRText"] = recognizedText?.isEmpty == false && runtime.board.string(forType: .string) == recognizedText
            report["step"] = "history-actions"
            await controller.model.refresh(select: id)
            try await loadSelectedDetail(id, model: controller.model)
            await controller.model.favorite(.offline)
            report["offlineFavorite"] = try await session.rows(query: "原生剪贴板", favorites: true).count == 1
            await controller.model.copy()
            report["copiedExactBytes"] = runtime.board.string(forType: .string) == payload
            report["detailLoaded"] = controller.model.detail?.text == payload
            controller.model.query = "找不到的内容"
            await controller.model.refresh()
            report["emptySearch"] = controller.model.rows.isEmpty
            controller.model.query = ""
            await controller.model.refresh(select: id)
            try await loadSelectedDetail(id, model: controller.model)
            try await Task.sleep(for: .milliseconds(250))
            let arguments = CommandLine.arguments
            if let index = arguments.firstIndex(of: "--evidence-directory"), index + 1 < arguments.count {
                let directory = URL(fileURLWithPath: arguments[index + 1])
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                try snapshot(controller, at: directory.appendingPathComponent("history-light.png"))
                controller.window?.appearance = NSAppearance(named: .darkAqua)
                controller.window?.setContentSize(NSSize(width: 720, height: 500))
                controller.model.selection = imageID
                try await loadSelectedDetail(imageID, model: controller.model)
                try await Task.sleep(for: .milliseconds(250))
                report["imageThumbnailLoaded"] = controller.model.thumbnail != nil
                try snapshot(controller, at: directory.appendingPathComponent("history-dark-narrow.png"))
                controller.model.selection = ocrID
                try await loadSelectedDetail(ocrID, model: controller.model)
                try await Task.sleep(for: .milliseconds(250))
                try snapshot(controller, at: directory.appendingPathComponent("history-ocr.png"))
                controller.model.error = "本地内容校验失败，未复制。请重新获取原内容，并通过反馈入口附上诊断。"
                try await Task.sleep(for: .milliseconds(100))
                try snapshot(controller, at: directory.appendingPathComponent("history-error.png"))
                controller.model.error = nil
            }
            let releasedWindow = controller.window
            controller.close()
            self.controller = nil
            // The local variable owns this controller until the check ends;
            // validate recreation now, not a false deallocation claim.
            showHistory()
            report["windowRecreated"] = self.controller?.window !== releasedWindow
            await self.controller?.model.refresh(select: id)
            let reopenedDeadline = ContinuousClock.now.advanced(by: .seconds(2))
            while self.controller?.model.rows.isEmpty == true && ContinuousClock.now < reopenedDeadline {
                try await Task.sleep(for: .milliseconds(20))
            }
            report["historySurvivedWindowClose"] = self.controller?.model.rows.contains(where: { $0.id == id }) == true
            try await runtime.copy(id) // Leave the new promise unread until close.
            try await runtime.close()
            report["materializedBeforeExit"] = runtime.board.string(forType: .string) == payload
            let checks = ["startupExitSettled", "offlineFavorite", "copiedExactBytes", "detailLoaded", "emptySearch", "windowRecreated", "historySurvivedWindowClose", "materializedBeforeExit", "ocrTextRecognized", "ocrSearchFindsImage", "ocrPreservedImage", "copiedOCRText", "ocrWorkerReaped", "changedSelectionDuringOCR", "selectionSurvivedOCR", "ocrAttemptOutcomeRecorded", "ocrDiagnosticsOmitContent"]
            report["passed"] = checks.allSatisfy { report[$0] as? Bool == true }
            report.removeValue(forKey: "step")
        } catch {
            report["passed"] = false
            report["error"] = String(describing: error)
            report["diagnostic"] = await runtime.diagnostics(error: runtime.startupError)
            try? await runtime.close()
        }
        runtime.board.releaseGlobally()
        try? FileManager.default.removeItem(at: runtime.directory)
        try? FileManager.default.removeItem(at: startupDirectory)
        do {
            let json = try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys])
            FileHandle.standardOutput.write(json)
            FileHandle.standardOutput.write(Data([10]))
        } catch { }
        exit(report["passed"] as? Bool == true ? 0 : 1)
    }

    private func snapshot(_ controller: HistoryWindowController, at url: URL) throws {
        guard let view = controller.window?.contentView else { throw AppActionError.sessionUnavailable }
        view.layoutSubtreeIfNeeded()
        guard let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { throw AppActionError.sessionUnavailable }
        view.cacheDisplay(in: view.bounds, to: bitmap)
        guard let data = bitmap.representation(using: .png, properties: [:]) else { throw AppActionError.sessionUnavailable }
        try data.write(to: url)
    }

    private func loadSelectedDetail(_ id: UUID, model: HistoryModel) async throws {
        model.selection = id
        await model.loadDetail()
        // SwiftUI's selection .task may supersede this explicit request. Await
        // the observed ID rather than assuming our own call won the generation.
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while model.selection == id, model.detail?.historyID != id, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        guard model.selection == id, model.detail?.historyID == id else { throw AppActionError.sessionUnavailable }
    }

    private func textImageFixture(label: String = "DeskFuse OCR 7429") throws -> Data {
        guard let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 1000, pixelsHigh: 200, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
              let context = NSGraphicsContext(bitmapImageRep: bitmap) else { throw LocalOCRError.invalidImage }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        NSColor.white.setFill(); NSRect(x: 0, y: 0, width: 1000, height: 200).fill()
        (label as NSString).draw(at: NSPoint(x: 30, y: 65), withAttributes: [.font: NSFont.monospacedSystemFont(ofSize: 64, weight: .regular), .foregroundColor: NSColor.black])
        NSGraphicsContext.restoreGraphicsState()
        guard let bytes = bitmap.representation(using: .png, properties: [:]) else { throw LocalOCRError.invalidImage }
        return bytes
    }

    private func closedWindowCycle() -> WeakHistoryWindow {
        let next = HistoryWindowController(runtime: runtime)
        let weakReferences = WeakHistoryWindow(next)
        next.present()
        next.close()
        return weakReferences
    }

    private func resourceCheck() async {
        let started = ContinuousClock.now
        var samples: [NativeMemorySample] = []
        var report: [String: Any] = ["scope": "single-host-native-app-resource-baseline", "usedGeneralPasteboard": false,
                                     "keychainWritten": false, "usedV1Data": false, "network": "two-loopback-TCP-control-peers-in-same-process",
                                     "sampleAPI": "task_info(TASK_VM_INFO): resident_size and phys_footprint", "ocrBatchImages": 5]
        var network: ResourceNetwork?
        func sample(_ name: String) throws {
            samples.append(try NativeMemorySample.take(name, started: started))
            FileHandle.standardError.write(Data("resource sample: \(name)\n".utf8))
        }
        do {
            let deadline = ContinuousClock.now.advanced(by: .seconds(10))
            while !runtime.isReady, runtime.startupError == nil, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
            guard runtime.isReady, let session = runtime.session else { throw AppActionError.sessionUnavailable }
            let peers = try ResourceNetwork()
            network = peers
            try await peers.start()
            try sample("initial-window-network-sqlite")
            controller?.close()
            controller = nil
            try await Task.sleep(for: .seconds(30))
            try sample("idle-window-closed-30s")
            var weakWindows: [WeakHistoryWindow] = []
            for _ in 0..<20 {
                weakWindows.append(closedWindowCycle())
                try await Task.sleep(for: .milliseconds(50))
            }
            try await Task.sleep(for: .seconds(1))
            report["windowCycles"] = 20
            report["windowObjectsReleased"] = weakWindows.allSatisfy(\.released)
            try sample("after-20-window-cycles")
            let firstStarted = ContinuousClock.now
            runtime.board.clearContents()
            runtime.board.setData(try textImageFixture(), forType: .png)
            let firstID = try await runtime.capture()
            let firstText = try await session.recognizeText(firstID)
            report["firstOCRContainsExpectedText"] = firstText.text.contains("7429")
            let firstDuration = firstStarted.duration(to: .now).components
            report["firstOCRMilliseconds"] = firstDuration.seconds * 1000 + firstDuration.attoseconds / 1_000_000_000_000_000
            try sample("after-first-ocr")
            let firstEnd = ContinuousClock.now
            for seconds in stride(from: 30, through: 300, by: 30) {
                try await Task.sleep(until: firstEnd.advanced(by: .seconds(seconds)), clock: .continuous)
                try sample("first-ocr-window-closed-\(seconds)s")
            }
            var recognized = 0
            let batchStarted = ContinuousClock.now
            for index in 0..<5 {
                runtime.board.clearContents()
                runtime.board.setData(try textImageFixture(label: "DeskFuse batch \(8100 + index)"), forType: .png)
                let id = try await runtime.capture()
                if try await session.recognizeText(id).text.contains(String(8100 + index)) { recognized += 1 }
            }
            report["batchRecognizedImages"] = recognized
            let batchDuration = batchStarted.duration(to: .now).components
            report["batchOCRMilliseconds"] = batchDuration.seconds * 1000 + batchDuration.attoseconds / 1_000_000_000_000_000
            try sample("after-batch-ocr")
            let batchEnd = ContinuousClock.now
            for seconds in stride(from: 30, through: 300, by: 30) {
                try await Task.sleep(until: batchEnd.advanced(by: .seconds(seconds)), clock: .continuous)
                try sample("batch-ocr-window-closed-\(seconds)s")
            }
            report["networkStillActive"] = peers.isActive
            report["networkPongs"] = peers.pongs
            let workers = await session.ocrWorkerMeasurements()
            report["ocrWorkers"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(workers))
            report["ocrWorkerProcessesReaped"] = workers.count == 6 && workers.allSatisfy(\.reaped)
            report["passed"] = weakWindows.allSatisfy(\.released) && recognized == 5 && firstText.text.contains("7429") && peers.isActive && workers.count == 6 && workers.allSatisfy(\.reaped)
            // Measurements are facts; exceeding a candidate budget is recorded,
            // not converted into passing performance acceptance.
            report["candidateIdleRSSBytes"] = 30 * 1024 * 1024
            report["idleRSSWithinCandidate"] = samples.first { $0.phase == "idle-window-closed-30s" }.map { $0.residentBytes <= 30 * 1024 * 1024 } ?? false
            report["performanceAccepted"] = false
        } catch { report["passed"] = false; report["error"] = String(describing: error) }
        network?.stop()
        try? await runtime.close()
        runtime.board.releaseGlobally()
        try? FileManager.default.removeItem(at: runtime.directory)
        do {
            report["samples"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(samples))
            let json = try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys])
            FileHandle.standardOutput.write(json); FileHandle.standardOutput.write(Data([10]))
        } catch { }
        exit(report["passed"] as? Bool == true ? 0 : 1)
    }
}

@main
struct DeskFuseNativeApp {
    @MainActor static func main() {
        let application = NSApplication.shared
        application.setActivationPolicy(.accessory)
        let delegate = ApplicationDelegate()
        application.delegate = delegate
        withExtendedLifetime(delegate) { application.run() }
    }
}
