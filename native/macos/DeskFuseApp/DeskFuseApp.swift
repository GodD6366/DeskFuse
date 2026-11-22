import AppKit
import Combine
import DeskFuseAppSupport
import DeskFuseCore
import Foundation
import Network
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
    private var devicesController: DevicesWindowController?
    private var settingsController: SettingsWindowController?
    private var audioComponentsController: AudioComponentsWindowController?
    private var maintenanceActive = false
    private var migrationController: MigrationWindowController?
    private var baseDataDirectory: URL!
    private var workflowsController: WorkflowsWindowController?
    private var historyPanelController: HistoryPanelController?
    private var preferencesObserver: AnyCancellable?
    private let historyPanelHotKey = NativeHistoryPanelHotKey.shared
    private var runtime: AppRuntime!
    private var selfChecking = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        selfChecking = CommandLine.arguments.contains("--self-check") || CommandLine.arguments.contains("--resource-check") || CommandLine.arguments.contains("--input-delivery-check") || CommandLine.arguments.contains("--pairing-ui-check") || CommandLine.arguments.contains("--network-input-check")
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
        baseDataDirectory = directory
        let selected: URL
        var locationFailure: String?
        do { selected = selfChecking ? directory : try NativeRuntimeLocationStore.load(base: directory) }
        catch {
            selected = directory
            locationFailure = "已选迁移数据目录无法打开，未回退到其他数据：\(error.localizedDescription)。请从“从旧版迁移…”菜单明确切回原生旧目录，或检查所选目录权限。"
        }
        runtime = AppRuntime(directory: selected, board: board, ephemeral: selfChecking, locationFailure: locationFailure)
        WorkflowIntentBridge.shared.attach(runtime)
        installMenus()
        runtime.start()
        observeHistoryPanelPreferences()
        HistoryPanelTargetTracker.shared.start()
        showHistory()
        if CommandLine.arguments.contains("--network-input-check") { Task { await networkInputCheck() } }
        else if CommandLine.arguments.contains("--pairing-ui-check") { Task { await pairingUICheck() } }
        else if CommandLine.arguments.contains("--input-delivery-check") { Task { await inputDeliveryCheck() } }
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
        let historyPanel = NSMenuItem(title: "历史浮窗…", action: #selector(showHistoryPanel), keyEquivalent: "")
        historyPanel.target = self
        appMenu.addItem(historyPanel)
        let devices = NSMenuItem(title: "设备与配对…", action: #selector(showDevices), keyEquivalent: "2")
        devices.target = self
        appMenu.addItem(devices)
        let workflows = NSMenuItem(title: "工作流…", action: #selector(showWorkflows), keyEquivalent: "3")
        workflows.target = self
        appMenu.addItem(workflows)
        let settings = NSMenuItem(title: "设置…", action: #selector(showSettings), keyEquivalent: ",")
        settings.target = self; appMenu.addItem(settings)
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
        let openPanel = NSMenuItem(title: "历史浮窗…", action: #selector(showHistoryPanel), keyEquivalent: "")
        openPanel.target = self
        menu.addItem(openPanel)
        let devicesMenu = NSMenuItem(title: "设备与配对…", action: #selector(showDevices), keyEquivalent: "")
        devicesMenu.target = self
        menu.addItem(devicesMenu)
        let workflowsMenu = NSMenuItem(title: "工作流…", action: #selector(showWorkflows), keyEquivalent: "")
        workflowsMenu.target = self
        menu.addItem(workflowsMenu)
        let capture = NSMenuItem(title: "记录当前剪贴板", action: #selector(captureCurrent), keyEquivalent: "")
        capture.target = self
        menu.addItem(capture)
        let componentsMenu = NSMenuItem(title: "虚拟麦克风组件…", action: #selector(showAudioComponents), keyEquivalent: "")
        componentsMenu.target = self; menu.addItem(componentsMenu)
        let migrationMenu = NSMenuItem(title: "从旧版迁移…", action: #selector(showMigration), keyEquivalent: "")
        migrationMenu.target = self; menu.addItem(migrationMenu)
        menu.addItem(.separator())
        let feedback = NSMenuItem(title: "反馈问题…", action: #selector(feedback), keyEquivalent: "")
        feedback.target = self
        menu.addItem(feedback)
        menu.addItem(withTitle: "退出", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        item.menu = menu
        statusItem = item
    }

    @objc private func showHistory() {
        guard !maintenanceActive else { return }
        if controller == nil {
            let next = HistoryWindowController(runtime: runtime)
            next.didClose = { [weak self] in self?.controller = nil }
            controller = next
        }
        controller?.present()
    }
    @objc private func showHistoryPanel() { presentHistoryPanel() }
    private func presentHistoryPanel() {
        guard !maintenanceActive else { return }
        if historyPanelController == nil {
            let next = HistoryPanelController(runtime: runtime)
            next.didClose = { [weak self] in self?.historyPanelController = nil }
            historyPanelController = next
        }
        historyPanelController?.present()
    }
    private func toggleHistoryPanel() {
        if let controller = historyPanelController, controller.isPresented {
            controller.closePanel()
        } else {
            presentHistoryPanel()
        }
    }
    @objc private func captureCurrent() { showHistory(); Task { await controller?.model.capture() } }
    @objc private func showSettings() {
        guard !maintenanceActive else { return }
        if settingsController == nil {
            let opened = SettingsWindowController(runtime: runtime)
            opened.didClose = { [weak self] in self?.settingsController = nil }
            settingsController = opened
        }
        settingsController?.present()
    }
    @objc private func showDevices() {
        guard !maintenanceActive else { return }
        guard runtime.isReady else { showHistory(); return }
        if devicesController == nil {
            let next = DevicesWindowController(model: runtime.devicesModel())
            next.didClose = { [weak self] in self?.devicesController = nil }
            devicesController = next
        }
        devicesController?.present()
    }
    @objc private func showWorkflows() {
        guard !maintenanceActive else { return }
        if workflowsController == nil {
            let next = WorkflowsWindowController(runtime: runtime)
            next.didClose = { [weak self] in self?.workflowsController = nil }
            workflowsController = next
        }
        workflowsController?.present()
    }
    @objc private func showAudioComponents() {
        guard !maintenanceActive, migrationController?.model.busy != true else { return }
        if audioComponentsController == nil {
            let next = AudioComponentsWindowController(begin: { [weak self] in
                guard let self else { throw CocoaError(.userCancelled) }
                try await self.beginLocalMaintenance()
            }, end: { [weak self] in self?.endLocalMaintenance() })
            next.didClose = { [weak self] in self?.audioComponentsController = nil }
            audioComponentsController = next
        }
        audioComponentsController?.present()
    }

    @objc private func showMigration() {
        guard !maintenanceActive, audioComponentsController?.model.busy != true else { return }
        if let migrationController { migrationController.present(); return }
        guard let runtime else { return }
        Task { @MainActor [weak self] in
            let identity: String
            do {
                if let session = runtime.session { identity = await session.source.fingerprint }
                else { identity = try await NativeMigrationAppService.localIdentity() }
            } catch { self?.showHistory(); self?.controller?.model.error = "本机身份未能读取：\(error.localizedDescription)"; return }
            guard let self, self.runtime === runtime, !self.maintenanceActive else { return }
            if self.migrationController == nil {
                let next = MigrationWindowController(base: self.baseDataDirectory, current: runtime.directory, identity: identity,
                    begin: { [weak self] in
                        guard let self else { throw CocoaError(.userCancelled) }
                        try await self.beginLocalMaintenance()
                    }, end: { [weak self] in self?.endLocalMaintenance() })
                next.didClose = { [weak self] in self?.migrationController = nil }
                self.migrationController = next
            }
            self.migrationController?.present()
        }
    }

    private func beginLocalMaintenance() async throws {
        guard !maintenanceActive else { throw CocoaError(.fileLocking) }
        maintenanceActive = true
        do { try await runtime.close() }
        catch { maintenanceActive = false; throw error }
        teardownHistoryPanel()
        controller?.close(); controller = nil
        devicesController?.close(); devicesController = nil
        settingsController?.close(); settingsController = nil
        workflowsController?.close(); workflowsController = nil
    }

    private func endLocalMaintenance() {
        guard maintenanceActive else { return }
        let board = runtime.board
        let selected: URL
        var locationFailure: String?
        do { selected = selfChecking ? runtime.directory : try NativeRuntimeLocationStore.load(base: baseDataDirectory) }
        catch { selected = runtime.directory; locationFailure = "迁移数据选择未能读取：\(error.localizedDescription)" }
        runtime = AppRuntime(directory: selected, board: board, ephemeral: selfChecking, locationFailure: locationFailure)
        WorkflowIntentBridge.shared.attach(runtime)
        maintenanceActive = false
        runtime.start()
        observeHistoryPanelPreferences()
        HistoryPanelTargetTracker.shared.start()
    }

    @objc private func feedback() { HistoryView.feedback() }
    private func observeHistoryPanelPreferences() {
        preferencesObserver = runtime.$preferences
            .receive(on: RunLoop.main)
            .sink { [weak self] preferences in
                Task { @MainActor [weak self] in
                    self?.applyHistoryPanelHotKey(preferences)
                }
            }
    }
    private func applyHistoryPanelHotKey(_ preferences: NativePreferences) {
        guard !maintenanceActive, preferences == runtime.preferences else { return }
        guard preferences.historyPanelHotKeyEnabled else {
            historyPanelHotKey.unregister()
            return
        }
        let binding = preferences.historyPanelHotKey
            ?? NativeHistoryPanelHotKeyDefaults.binding
        do {
            try historyPanelHotKey.register(binding) { [weak self] in
                self?.toggleHistoryPanel()
            }
        } catch {
            // The registration failure is published by NativeHistoryPanelHotKey
            // and shown in Settings; no fallback shortcut is installed.
        }
    }
    private func teardownHistoryPanel() {
        preferencesObserver?.cancel()
        preferencesObserver = nil
        historyPanelHotKey.unregister()
        HistoryPanelTargetTracker.shared.stop()
        if let controller = historyPanelController {
            controller.closePanel()
            historyPanelController = nil
        }
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if selfChecking { return .terminateNow }
        if maintenanceActive || audioComponentsController?.model.busy == true || migrationController?.model.busy == true { return .terminateCancel }
        Task {
            do {
                try await runtime.close()
                teardownHistoryPanel()
                sender.reply(toApplicationShouldTerminate: true)
            }
            catch {
                devicesController?.close(); devicesController = nil
                showHistory()
                controller?.model.error = "退出前未能物化剪贴板内容，已保留窗口。请重试退出或复制诊断后反馈。"
                sender.reply(toApplicationShouldTerminate: false)
            }
        }
        return .terminateLater
    }
    func applicationWillTerminate(_ notification: Notification) {
        teardownHistoryPanel()
    }

    private func networkInputCheck() async {
        var report: [String: Any] = ["scope": "native-network-authorized-own-process-keyboard", "usedGeneralPasteboard": false,
                                     "usedV1Data": false, "keychainWritten": false, "networkStarted": true,
                                     "globalHIDPostingPerformed": false, "globalInputCaptured": false, "cursorEventsPosted": false,
                                     "permissionPrompted": false, "physicalHardwareReleaseVerified": false]
        do {
            try await Task.sleep(for: .milliseconds(200))
            var trials: [[String: Any]] = []
            for scenario in NetworkInputScenario.allCases { trials.append(try await runNetworkInputTargetCheck(scenario)) }
            report["trials"] = trials
            let controller = try await runNetworkInputControllerCheck()
            report["controller"] = controller
            report["passed"] = trials.allSatisfy { $0["passed"] as? Bool == true } && controller["passed"] as? Bool == true
            report["osEventsPosted"] = true
        } catch { report["passed"] = false; report["error"] = String(describing: error) }
        try? await runtime.close()
        runtime.board.releaseGlobally()
        try? FileManager.default.removeItem(at: runtime.directory)
        if let json = try? JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]) {
            FileHandle.standardOutput.write(json); FileHandle.standardOutput.write(Data([10]))
        }
        exit(report["passed"] as? Bool == true ? 0 : 1)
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

    private func pairingUICheck() async {
        var report: [String: Any] = ["scope": "native-pairing-main-clipboard-ui-loopback", "usedGeneralPasteboard": false,
                                     "usedV1Data": false, "keychainWritten": false, "realOutOfBandUserVerification": false]
        let firstRuntime = AppRuntime(directory: runtime.directory.appendingPathExtension("clipboard-first"), board: NSPasteboard(name: .init("DeskFuse-clipboard-first-\(UUID())")), ephemeral: true)
        let secondRuntime = AppRuntime(directory: runtime.directory.appendingPathExtension("clipboard-second"), board: NSPasteboard(name: .init("DeskFuse-clipboard-second-\(UUID())")), ephemeral: true)
        let first = DevicesModel(directory: runtime.directory.appendingPathExtension("pair-first"), ephemeral: true, runtime: firstRuntime)
        let second = DevicesModel(directory: runtime.directory.appendingPathExtension("pair-second"), ephemeral: true, runtime: secondRuntime)
        let earlyClose = DevicesModel(directory: runtime.directory.appendingPathExtension("pair-early-close"), ephemeral: true)
        let firstWindow = DevicesWindowController(model: first)
        let secondWindow = DevicesWindowController(model: second)
        do {
            await earlyClose.start()
            let preparing = Task { await earlyClose.beginAccepting(bindHost: .ipv4(.loopback)) }
            await Task.yield()
            await earlyClose.close()
            await preparing.value
            report["preparationSettledOnClose"] = !earlyClose.hasAttempt && earlyClose.port == nil && !earlyClose.busy
            firstRuntime.start(); secondRuntime.start()
            try await waitForPairing { firstRuntime.isReady && secondRuntime.isReady }
            await first.start(); await second.start()
            guard !first.localFingerprint.isEmpty, !second.localFingerprint.isEmpty else { throw AppActionError.sessionUnavailable }
            firstWindow.present(); secondWindow.present()
            await second.beginAccepting(bindHost: .ipv4(.loopback))
            guard let port = second.port else { throw AppActionError.sessionUnavailable }
            first.host = "127.0.0.1"; first.remotePort = String(port)
            await first.beginConnecting()
            try await waitForPairing { first.snapshot?.localVerified == true && second.pairingRequest != nil }
            let evidenceDirectory = CommandLine.arguments.firstIndex(of: "--evidence-directory").flatMap { index in
                index + 1 < CommandLine.arguments.count ? URL(fileURLWithPath: CommandLine.arguments[index + 1]) : nil
            }
            if let evidenceDirectory {
                try FileManager.default.createDirectory(at: evidenceDirectory, withIntermediateDirectories: true)
                try await Task.sleep(for: .milliseconds(150))
                try snapshotWindow(firstWindow, at: evidenceDirectory.appendingPathComponent("pairing-awaiting.png"))
            }
            report["receiverConsentPending"] = first.peers.isEmpty && second.peers.isEmpty && second.snapshot?.localVerified == false && first.snapshot?.localVerified == true
            try await Task.sleep(for: .milliseconds(200))
            report["requestWaitsForReceiver"] = second.pairingRequest != nil && first.peers.isEmpty && second.peers.isEmpty
            if let evidenceDirectory { try snapshotWindow(secondWindow, at: evidenceDirectory.appendingPathComponent("pairing-request.png")) }
            guard let request = second.pairingRequest else { throw AppActionError.sessionUnavailable }
            second.approvePairing(request)
            try await waitForPairing { first.peers.count == 1 && second.peers.count == 1 }
            report["bothSaved"] = first.peers[0].pairingContextID == second.peers[0].pairingContextID
            if let evidenceDirectory { try await Task.sleep(for: .milliseconds(150)); try snapshotWindow(firstWindow, at: evidenceDirectory.appendingPathComponent("pairing-saved.png")) }
            try await waitForPairing { first.mainActive && second.mainActive }
            await first.stopPairing(); await second.stopPairing()
            let reloaded = try await PeerTrustAdministration.list(directory: first.directory)
            report["trustReloaded"] = reloaded.count == 1
            try await waitForPairing { first.mainActive && second.mainActive }
            report["mutualMainReadyInApp"] = first.mainSnapshot?.binding != nil && first.mainSnapshot?.binding == second.mainSnapshot?.binding
            try await waitForPairing { first.inputAvailable && second.inputAvailable && !first.inputRemoteDisplays.isEmpty && !second.inputRemoteDisplays.isEmpty }
            report["inputPermissionDefaultsOff"] = !first.inputReceiving && !second.inputReceiving && first.inputPhase == .idle && second.inputPhase == .idle
            report["inputDisplayAdvertised"] = first.inputRemoteDisplays.first?.id == second.inputLocalDisplayID && second.inputRemoteDisplays.first?.id == first.inputLocalDisplayID
            report["inputDefaultDeniedWithoutCapture"] = try await first.checkInputDeniedWithoutCapture()
            report["clipboardPermissionDefaultsOff"] = !first.receiveClipboard && !second.receiveClipboard && first.clipboardAvailable && second.clipboardAvailable
            let inline = "跨设备剪贴板 · 明确接收后保存在历史"
            secondRuntime.board.clearContents(); secondRuntime.board.setString("本机已有内容", forType: .string)
            let unchangedGeneration = secondRuntime.board.changeCount
            firstRuntime.board.clearContents(); firstRuntime.board.setString(inline, forType: .string)
            await first.sendCurrentClipboard()
            try await waitForPairing { first.clipboardStatus.contains("未接收") }
            report["clipboardDeniedWithoutStore"] = try await secondRuntime.session?.statistics().entries == 0 && second.clipboardItems.isEmpty
            await second.setClipboardReceiving(true)
            await first.sendCurrentClipboard()
            try await waitForPairing { second.clipboardItems.first?.locallyAvailable == true }
            report["remoteArrivalDoesNotOverwrite"] = secondRuntime.board.changeCount == unchangedGeneration && secondRuntime.board.string(forType: .string) == "本机已有内容"
            guard let inlineItem = second.clipboardItems.first else { throw AppActionError.sessionUnavailable }
            await second.copyClipboard(inlineItem)
            report["clipboardInlineCopiedExactly"] = secondRuntime.board.string(forType: .string) == inline && second.clipboardError == nil
            let longText = String(repeating: "原生网络剪贴板 · 分块下载后完整验证。\n", count: 2_000)
            firstRuntime.board.clearContents(); firstRuntime.board.setString(longText, forType: .string)
            await first.sendCurrentClipboard()
            try await waitForPairing { second.clipboardItems.count == 2 }
            guard let reference = second.clipboardItems.first else { throw AppActionError.sessionUnavailable }
            report["clipboardReferenceNotPrematurelyLocal"] = !reference.locallyAvailable && !reference.requiresBulk
            // A later copy on the sender cannot mutate an already announced Offer.
            firstRuntime.board.clearContents(); firstRuntime.board.setString("之后复制的新内容", forType: .string)
            secondRuntime.board.clearContents(); secondRuntime.board.setString("下载期间本机的新复制", forType: .string)
            await second.prepareClipboard(reference)
            try await waitForPairing { second.clipboardItems.first?.locallyAvailable == true }
            guard let downloaded = second.clipboardItems.first else { throw AppActionError.sessionUnavailable }
            report["clipboardDownloadDoesNotOverwriteLocalCopy"] = secondRuntime.board.string(forType: .string) == "下载期间本机的新复制"
            report["clipboardDownloadPreservesSourceSnapshot"] = try await secondRuntime.session?.detail(downloaded.historyID).text == longText
            await second.copyClipboard(downloaded)
            report["clipboardDownloadedCopiedExactly"] = secondRuntime.board.string(forType: .string) == longText && second.clipboardError == nil
            let png = try textImageFixture()
            firstRuntime.board.clearContents(); firstRuntime.board.setData(png, forType: .png)
            await first.sendCurrentClipboard()
            try await waitForPairing { second.clipboardItems.count == 3 }
            guard let imageReference = second.clipboardItems.first else { throw AppActionError.sessionUnavailable }
            await second.prepareClipboard(imageReference)
            try await waitForPairing { second.clipboardItems.first?.locallyAvailable == true }
            guard let imageItem = second.clipboardItems.first else { throw AppActionError.sessionUnavailable }
            await second.copyClipboard(imageItem)
            report["clipboardPNGDownloadedCopiedExactly"] = secondRuntime.board.data(forType: .png) == png && second.clipboardError == nil
            await first.setClipboardReceiving(true)
            await second.sendCurrentClipboard() // Explicit re-share of a provider we own.
            try await waitForPairing { first.clipboardItems.first?.locallyAvailable == true }
            report["clipboardExplicitReshareMergesLocally"] = first.clipboardError == nil && second.clipboardError == nil && first.clipboardItems.count == 1
            report["clipboardHistoryRefreshPublished"] = secondRuntime.historyRevision >= 5
            report["clipboardBytes"] = longText.utf8.count
            // Exercise the actual App model with a >1MiB named pasteboard,
            // independent main-confirmed Bulk socket and explicit final copy.
            let bulkText = String(repeating: "Bulk clipboard 0123456789\n", count: 85_000)
            firstRuntime.board.clearContents(); firstRuntime.board.setString(bulkText, forType: .string)
            await first.sendCurrentClipboard()
            try await waitForPairing { second.clipboardItems.count == 4 }
            guard let bulkReference = second.clipboardItems.first else { throw AppActionError.sessionUnavailable }
            report["clipboardBulkReferenceNotLocal"] = bulkReference.requiresBulk && !bulkReference.locallyAvailable
            firstRuntime.board.clearContents(); firstRuntime.board.setString("source changed after Bulk offer", forType: .string)
            secondRuntime.board.clearContents(); secondRuntime.board.setString("local copy during Bulk download", forType: .string)
            let bulkGeneration = secondRuntime.board.changeCount
            await second.prepareClipboard(bulkReference)
            try await waitForPairing { second.clipboardItems.first?.locallyAvailable == true }
            guard let bulkItem = second.clipboardItems.first else { throw AppActionError.sessionUnavailable }
            report["clipboardBulkDownloadDoesNotOverwriteLocalCopy"] = secondRuntime.board.changeCount == bulkGeneration && secondRuntime.board.string(forType: .string) == "local copy during Bulk download"
            await second.copyClipboard(bulkItem)
            report["clipboardBulkDownloadedCopiedExactly"] = secondRuntime.board.string(forType: .string) == bulkText && second.clipboardError == nil
            report["clipboardBulkKeptMainAndInput"] = first.mainActive && second.mainActive && first.inputAvailable && second.inputAvailable
            await second.sendCurrentClipboard()
            try await waitForPairing { first.clipboardItems.count == 2 }
            report["clipboardBulkExplicitReshareMergesLocally"] = first.clipboardItems.first?.locallyAvailable == true && first.clipboardError == nil && second.clipboardError == nil
            report["clipboardBulkBytes"] = bulkText.utf8.count
            if let evidenceDirectory {
                secondWindow.window?.setContentSize(NSSize(width: 720, height: 900))
                try await Task.sleep(for: .milliseconds(150))
                try snapshotWindow(secondWindow, at: evidenceDirectory.appendingPathComponent("clipboard-received.png"))
                secondWindow.window?.appearance = NSAppearance(named: .darkAqua)
                secondWindow.window?.setContentSize(NSSize(width: 640, height: 500))
                try await Task.sleep(for: .milliseconds(150))
                scrollWindowToBottom(secondWindow)
                try snapshotWindow(secondWindow, at: evidenceDirectory.appendingPathComponent("clipboard-dark-narrow.png"))
                secondWindow.window?.appearance = NSAppearance(named: .aqua)
            }
            if let evidenceDirectory {
                firstWindow.window?.setContentSize(NSSize(width: 720, height: 800))
                try await Task.sleep(for: .milliseconds(150))
                try snapshotWindow(firstWindow, at: evidenceDirectory.appendingPathComponent("devices-connected.png"))
            }
            firstWindow.close()
            try await Task.sleep(for: .milliseconds(100))
            report["activeSessionSurvivesWindowClose"] = first.mainActive && second.mainActive
            firstWindow.present()
            if let saved = first.peers.first { await first.forget(saved) }
            report["localUnpairStopsMain"] = !first.mainActive && first.mainSnapshot?.phase == .closed
            report["unpairRevokesClipboard"] = !first.clipboardAvailable && !first.receiveClipboard
            try await waitForPairing { !second.mainActive && second.mainSnapshot?.phase == .closed }
            report["remoteEOFStopsMain"] = !second.mainActive && second.mainSnapshot?.phase == .closed
            report["remoteEOFRevokesClipboard"] = !second.clipboardAvailable && !second.receiveClipboard
            report["localForgetPersisted"] = try await PeerTrustAdministration.list(directory: first.directory).isEmpty
            report["remoteTrustNotSilentlyRemoved"] = try await PeerTrustAdministration.list(directory: second.directory).count == 1
            await first.beginAccepting(bindHost: .ipv4(.loopback))
            report["windowWasListening"] = first.port != nil
            firstWindow.close()
            await first.stopPairing()
            report["closedWindowStopsPairing"] = !first.hasAttempt && first.port == nil
            let diagnostic = first.diagnostics()
            report["diagnosticsOmitIdentity"] = !diagnostic.contains(first.localFingerprint) && !diagnostic.contains(second.localFingerprint)
            let checks = ["preparationSettledOnClose", "receiverConsentPending", "requestWaitsForReceiver", "bothSaved", "trustReloaded", "localForgetPersisted", "remoteTrustNotSilentlyRemoved", "windowWasListening", "closedWindowStopsPairing", "diagnosticsOmitIdentity", "mutualMainReadyInApp", "activeSessionSurvivesWindowClose", "localUnpairStopsMain", "remoteEOFStopsMain", "clipboardPermissionDefaultsOff", "clipboardDeniedWithoutStore", "remoteArrivalDoesNotOverwrite", "clipboardInlineCopiedExactly", "clipboardReferenceNotPrematurelyLocal", "clipboardDownloadPreservesSourceSnapshot", "clipboardDownloadedCopiedExactly", "clipboardDownloadDoesNotOverwriteLocalCopy", "clipboardPNGDownloadedCopiedExactly", "clipboardExplicitReshareMergesLocally", "clipboardHistoryRefreshPublished", "unpairRevokesClipboard", "remoteEOFRevokesClipboard", "inputPermissionDefaultsOff", "inputDisplayAdvertised", "inputDefaultDeniedWithoutCapture", "clipboardBulkReferenceNotLocal", "clipboardBulkDownloadDoesNotOverwriteLocalCopy", "clipboardBulkDownloadedCopiedExactly", "clipboardBulkKeptMainAndInput", "clipboardBulkExplicitReshareMergesLocally"]
            report["passed"] = checks.allSatisfy { report[$0] as? Bool == true }
        } catch { report["passed"] = false; report["error"] = String(describing: error); report["firstDiagnostic"] = first.diagnostics(); report["secondDiagnostic"] = second.diagnostics() }
        await first.close(); await second.close(); await earlyClose.close()
        try? await firstRuntime.close(); try? await secondRuntime.close()
        firstRuntime.board.releaseGlobally(); secondRuntime.board.releaseGlobally()
        try? FileManager.default.removeItem(at: firstRuntime.directory)
        try? FileManager.default.removeItem(at: secondRuntime.directory)
        firstWindow.close(); secondWindow.close()
        try? await runtime.close()
        runtime.board.releaseGlobally()
        try? FileManager.default.removeItem(at: runtime.directory)
        try? FileManager.default.removeItem(at: first.directory)
        try? FileManager.default.removeItem(at: second.directory)
        try? FileManager.default.removeItem(at: earlyClose.directory)
        if let json = try? JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]) {
            FileHandle.standardOutput.write(json); FileHandle.standardOutput.write(Data([10]))
        }
        exit(report["passed"] as? Bool == true ? 0 : 1)
    }
    private func waitForPairing(_ ready: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(8))
        while !ready(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        guard ready() else { throw AppActionError.sessionUnavailable }
    }
    private func scrollWindowToBottom(_ controller: NSWindowController) {
        func find(_ view: NSView) -> NSScrollView? {
            if let scroll = view as? NSScrollView { return scroll }
            for child in view.subviews { if let found = find(child) { return found } }
            return nil
        }
        if let content = controller.window?.contentView, let document = find(content)?.documentView {
            document.scrollToVisible(NSRect(x: 0, y: document.bounds.maxY - 1, width: 1, height: 1))
            content.layoutSubtreeIfNeeded()
        }
    }
    private func snapshotWindow(_ controller: NSWindowController, at url: URL) throws {
        guard let view = controller.window?.contentView else { throw AppActionError.sessionUnavailable }
        view.layoutSubtreeIfNeeded()
        guard let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { throw AppActionError.sessionUnavailable }
        view.cacheDisplay(in: view.bounds, to: bitmap)
        guard let data = bitmap.representation(using: .png, properties: [:]) else { throw AppActionError.sessionUnavailable }
        try data.write(to: url)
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
