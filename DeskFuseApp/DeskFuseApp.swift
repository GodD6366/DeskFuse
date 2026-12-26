import AppKit
import Combine
import DeskFuseAppSupport
import DeskFuseCore
import Foundation
import Network
import SwiftUI

typealias HistoryWindowController = MainWindowController

/// Schedules `NSApp.terminate(nil)` onto the main RunLoop (outside `_dispatch_main_queue_drain`).
///
/// Calling `NSApp.terminate(nil)` synchronously from a `DispatchQueue.main` / `@MainActor`
/// job (such as the `SIGTERM` `DispatchSource` handler or a `Task`) deadlocks whenever
/// `applicationShouldTerminate(_:)` returns `.terminateLater`: AppKit spins a nested run loop
/// inside `_shouldTerminate` waiting for `reply(toApplicationShouldTerminate:)`, while
/// `libdispatch` cannot re-enter `_dispatch_main_queue_drain` to run the `@MainActor` teardown `Task`.
@MainActor
final class MainRunLoopTerminationScheduler {
    private let runLoop: CFRunLoop
    private let performTerminate: @MainActor () -> Void
    private var scheduled = false

    init(
        runLoop: CFRunLoop = CFRunLoopGetMain(),
        performTerminate: @escaping @MainActor () -> Void = { NSApp.terminate(nil) }
    ) {
        self.runLoop = runLoop
        self.performTerminate = performTerminate
    }

    /// Ends all window-attached sheets and active modal sessions so AppKit does not silently
    /// cancel `NSApp.terminate(nil)` (for example when `UpdateReleaseSheet` or `PermissionPromptView` is open).
    static func dismissAttachedSheetsAndModals() {
        for window in NSApp.windows {
            if let sheet = window.attachedSheet {
                window.endSheet(sheet, returnCode: .cancel)
                sheet.orderOut(nil)
            }
        }
        if NSApp.modalWindow != nil {
            NSApp.abortModal()
        }
    }

    func schedule() {
        guard !scheduled else { return }
        scheduled = true
        let action = performTerminate
        CFRunLoopPerformBlock(runLoop, CFRunLoopMode.commonModes.rawValue) { [weak self] in
            MainActor.assumeIsolated {
                self?.scheduled = false
                Self.dismissAttachedSheetsAndModals()
                action()
            }
        }
        CFRunLoopWakeUp(runLoop)
    }

    static func scheduleDefaultTerminate() {
        CFRunLoopPerformBlock(CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue) {
            MainActor.assumeIsolated {
                Self.dismissAttachedSheetsAndModals()
                NSApp.terminate(nil)
            }
        }
        CFRunLoopWakeUp(CFRunLoopGetMain())
    }
}

@MainActor
final class ApplicationDelegate: NSObject, NSApplicationDelegate, NSMenuItemValidation {
    private var statusItem: NSStatusItem?
    private var statusMenu: NSMenu?
    private let keepAwakeItem = NSMenuItem(title: "保持唤醒", action: nil, keyEquivalent: "")
    private var controller: HistoryWindowController?
    private lazy var audioComponents = AudioComponentsModel(mayStart: { [weak self] in
        guard let self else { return false }
        return !self.maintenanceActive && !self.autoMigration.blocksMainInterface && !self.autoMigrationRunning
            && self.migrationController?.model.busy != true && self.legacyCleanup.removing == nil
            && self.runtime?.updates.handoffToHelper != true
    }, onChange: { [weak self] in self?.runtime?.devices?.refreshVirtualMicrophone() })
    private var maintenanceActive = false
    private var migrationController: MigrationWindowController?
    private var baseDataDirectory: URL!
    private var historyPanelController: HistoryPanelController?
    private var preferencesObserver: AnyCancellable?
    private let historyPanelHotKey = NativeHistoryPanelHotKey.shared
    private var runtime: AppRuntime!
    private var selfChecking = false
    private var terminateSignal: DispatchSourceSignal?
    private let terminationScheduler = MainRunLoopTerminationScheduler()
    private var terminationInProgress = false
    private let autoMigration = AutoMigrationBannerState()
    private let legacyCleanup = LegacyCleanupModel()
    private let permissionCoordinator = PermissionCoordinator.shared
    private var autoMigrationTask: Task<Void, Never>?
    private var autoMigrationRunning = false
    private var startupMigrationCheckInProgress = false
    private var isHeadlessCheck = false
    private static let hideDockIconDefaultsKey = "deskfuse.hideDockIcon"

    func applicationDidFinishLaunching(_ notification: Notification) {
        let isUIPreview = CommandLine.arguments.contains("--ui-preview")
        selfChecking = CommandLine.arguments.contains("--self-check") || CommandLine.arguments.contains("--resource-check") || CommandLine.arguments.contains("--input-delivery-check") || CommandLine.arguments.contains("--pairing-ui-check") || CommandLine.arguments.contains("--network-input-check") || CommandLine.arguments.contains("--ui-gallery") || isUIPreview
        isHeadlessCheck = selfChecking && !isUIPreview
        let directory: URL
        let board: NSPasteboard
        if selfChecking {
            directory = FileManager.default.temporaryDirectory.appendingPathComponent("deskfuse-v2-app-check-\(UUID())")
            board = NSPasteboard(name: .init("DeskFuse-v2-app-check-\(UUID())"))
        } else {
            directory = NativeAppIdentity.baseDataDirectory()
            board = .general
        }
        baseDataDirectory = directory
        let selected: URL
        var locationFailure: String?
        var requiredHistoryCapacity: NativeRuntimeLocationStore.HistoryCapacity?
        do {
            let selection = selfChecking ? nil : try NativeRuntimeLocationStore.loadRuntime(base: directory)
            selected = selection?.directory ?? directory
            requiredHistoryCapacity = selection?.historyCapacity
        }
        catch {
            selected = directory
            locationFailure = "已选迁移数据目录无法打开，未回退到其他数据：\(error.localizedDescription)。请从“从旧版迁移…”菜单明确切回原生旧目录，或检查所选目录权限。"
        }
        runtime = AppRuntime(directory: selected, board: board, ephemeral: selfChecking, locationFailure: locationFailure,
                             requiredHistoryCapacity: requiredHistoryCapacity)
        if !selfChecking {
            runtime.onPairingRequest = { [weak self] in
                self?.showMainWindow()
            }
        }
        DeskFuseSupport.runtime = runtime
        configureUpdateSafety()
        if !selfChecking {
            signal(SIGTERM, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
            source.setEventHandler { [weak self] in self?.handleTerminateSignal() }
            terminateSignal = source
            source.resume()
            observeSystemEvents()
            startupMigrationCheckInProgress = true
            legacyCleanup.context = { [weak self] in
                guard let self else { return .init(activeDirectory: nil, migrationInProgress: true) }
                return .init(activeDirectory: self.runtime.isReady ? self.runtime.directory : nil,
                             migrationInProgress: self.startupMigrationCheckInProgress || self.autoMigrationRunning
                                || self.maintenanceActive || self.migrationController?.model.busy == true,
                             inputActive: self.runtime.legacyInputInUse)
            }
        }
        WorkflowIntentBridge.shared.attach(runtime)
        configurePermissionCoordinator()
        configureAutoMigrationBanner()
        if !selfChecking, locationFailure == nil,
           NativeAutoMigrationStore.shouldRunOnFirstLaunch(
               base: directory,
               current: selected,
               legacySource: NativeAppIdentity.legacyDataDirectory()
           ) {
            autoMigration.phase = .migrating
        }
        installMenus()
        if !selfChecking {
            HistoryPanelLayoutPreference.seedDefaultIfNeeded(runtimeDirectory: selected)
        }
        runtime.start()
        observeHistoryPanelPreferences()
        HistoryPanelTargetTracker.shared.start()
        showMainWindow()
        if CommandLine.arguments.contains("--ui-preview") {
            Task {
                try? await waitForPairing { runtime.isReady }
                try? await seedGalleryFixtures()
                if CommandLine.arguments.contains("--ui-preview-input-controller") {
                    if let devices = controller?.state.startDevices() {
                        try? await Task.sleep(for: .milliseconds(450))
                        devices.enableAsInputController()
                    }
                }
                if CommandLine.arguments.contains("--ui-preview-panel") {
                    try? await Task.sleep(for: .milliseconds(500))
                    presentHistoryPanel()
                }
                if CommandLine.arguments.contains("--ui-preview-onboarding") {
                    try? await Task.sleep(for: .milliseconds(350))
                    permissionCoordinator.presentOnboarding(manual: false)
                }
            }
        } else if CommandLine.arguments.contains("--ui-gallery") { Task { await uiGallery() } }
        else if CommandLine.arguments.contains("--network-input-check") { Task { await networkInputCheck() } }
        else if CommandLine.arguments.contains("--pairing-ui-check") { Task { await pairingUICheck() } }
        else if CommandLine.arguments.contains("--input-delivery-check") { Task { await inputDeliveryCheck() } }
        else if CommandLine.arguments.contains("--resource-check") { Task { await resourceCheck() } }
        else if selfChecking { Task { await selfCheck() } }
        else { scheduleFirstLaunchMigrationCheck() }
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
        let shelf = NSMenuItem(title: "文件暂存抽屉…", action: #selector(toggleFileShelf), keyEquivalent: "")
        shelf.target = self
        appMenu.addItem(shelf)
        let devices = NSMenuItem(title: "设备与配对…", action: #selector(showDevices), keyEquivalent: "2")
        devices.target = self
        appMenu.addItem(devices)
        addRemoteMenus(to: appMenu)
        let workflows = NSMenuItem(title: "工作流…", action: #selector(showWorkflows), keyEquivalent: "3")
        workflows.target = self
        appMenu.addItem(workflows)
        let settings = NSMenuItem(title: "设置…", action: #selector(showSettings), keyEquivalent: ",")
        settings.target = self; appMenu.addItem(settings)
        appMenu.addItem(withTitle: "隐藏 \(NativeAppIdentity.displayName)", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "退出 \(NativeAppIdentity.displayName)", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        application.submenu = appMenu
        main.addItem(application)
        let edit = NSMenuItem(title: "编辑", action: nil, keyEquivalent: "")
        let editMenu = NSMenu(title: "编辑")
        for (title, action, key) in [("剪切", "cut:", "x"), ("复制", "copy:", "c"), ("粘贴", "paste:", "v"), ("全选", "selectAll:", "a")] {
            editMenu.addItem(withTitle: title, action: Selector(action), keyEquivalent: key)
        }
        edit.submenu = editMenu
        main.addItem(edit)
        let help = NSMenuItem()
        let helpMenu = NSMenu(title: "帮助")
        let website = NSMenuItem(title: "官方网站", action: #selector(openWebsite), keyEquivalent: "")
        website.target = self; helpMenu.addItem(website)
        helpMenu.addItem(.separator())
        let diagnostics = NSMenuItem(title: "复制版本与环境信息", action: #selector(copyEnvironment), keyEquivalent: "")
        diagnostics.target = self; helpMenu.addItem(diagnostics)
        let feedback = NSMenuItem(title: "反馈问题…", action: #selector(feedback), keyEquivalent: "")
        feedback.target = self; helpMenu.addItem(feedback)
        helpMenu.addItem(.separator())
        let exportLogs = NSMenuItem(title: "导出诊断日志…", action: #selector(exportDiagnostics), keyEquivalent: "")
        exportLogs.target = self; helpMenu.addItem(exportLogs)
        let openLogs = NSMenuItem(title: "打开日志文件夹", action: #selector(openLogsFolder), keyEquivalent: "")
        openLogs.target = self; helpMenu.addItem(openLogs)
        help.submenu = helpMenu; main.addItem(help); NSApp.helpMenu = helpMenu
        NSApp.mainMenu = main
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.button?.image = DeskFuseBrandMark.statusIcon()
            ?? NSImage(systemSymbolName: "rectangle.on.rectangle", accessibilityDescription: NativeAppIdentity.displayName)
        item.button?.toolTip = "DeskFuse 剪贴板"
        item.button?.target = self
        item.button?.action = #selector(statusItemClicked(_:))
        item.button?.sendAction(on: [.leftMouseDown, .rightMouseUp])
        if let appIcon = DeskFuseBrandMark.image(dark: false) {
            NSApp.applicationIconImage = appIcon
        }
        let menu = NSMenu()
        let open = NSMenuItem(title: "打开 DeskFuse", action: #selector(showMainWindow), keyEquivalent: "")
        open.target = self
        menu.addItem(open)
        let openPanel = NSMenuItem(title: "历史浮窗…", action: #selector(showHistoryPanel), keyEquivalent: "")
        openPanel.target = self
        menu.addItem(openPanel)
        let openShelf = NSMenuItem(title: "文件暂存抽屉…", action: #selector(toggleFileShelf), keyEquivalent: "")
        openShelf.target = self
        menu.addItem(openShelf)
        addRemoteMenus(to: menu)
        keepAwakeItem.submenu = makeKeepAwakeMenu()
        menu.addItem(keepAwakeItem)
        let appearanceItem = NSMenuItem(title: "外观", action: nil, keyEquivalent: "")
        let appearanceMenu = NSMenu(title: "外观")
        for mode in NativeAppearanceMode.allCases {
            let modeItem = NSMenuItem(title: mode.title, action: #selector(selectAppearance(_:)), keyEquivalent: "")
            modeItem.target = self
            modeItem.representedObject = mode.rawValue
            modeItem.image = NSImage(systemSymbolName: mode.symbol, accessibilityDescription: mode.title)
            appearanceMenu.addItem(modeItem)
        }
        appearanceItem.submenu = appearanceMenu
        menu.addItem(appearanceItem)
        let settingsMenu = NSMenuItem(title: "设置…", action: #selector(showSettings), keyEquivalent: ",")
        settingsMenu.target = self
        menu.addItem(settingsMenu)
        menu.addItem(.separator())
        menu.addItem(withTitle: "退出", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        statusMenu = menu
        statusItem = item
    }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        if item.action == #selector(toggleFileShelf) {
            return !maintenanceActive && !autoMigration.blocksMainInterface && runtime?.preferencesLoaded == true
                && runtime?.preferences.fileShelfAvailable == true
        }
        if item.action == #selector(selectAppearance(_:)) {
            let raw = item.representedObject as? String
            let current = runtime?.preferences.appearance.rawValue ?? NativeAppearanceMode.system.rawValue
            item.state = raw == current ? .on : .off
            return !maintenanceActive && runtime?.preferencesLoaded == true
        }
        guard item.action == #selector(selectKeepAwake(_:)) else { return true }
        let mode = item.representedObject as? NativeKeepAwake.Mode
        item.state = mode == (runtime?.keepAwake.mode ?? .off) ? .on : .off
        return !maintenanceActive && runtime?.canChangeKeepAwake == true
    }

    func makeKeepAwakeMenu() -> NSMenu {
        let menu = NSMenu(title: "保持唤醒")
        for option in KeepAwakeMenu.options {
            let item = menu.addItem(withTitle: option.title, action: #selector(selectKeepAwake(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = option.value
        }
        return menu
    }

    @objc private func selectKeepAwake(_ sender: NSMenuItem) {
        guard !maintenanceActive, let mode = sender.representedObject as? NativeKeepAwake.Mode else { return }
        runtime?.setKeepAwake(mode)
    }

    @objc private func selectAppearance(_ sender: NSMenuItem) {
        guard !maintenanceActive,
              let raw = sender.representedObject as? String,
              let mode = NativeAppearanceMode(rawValue: raw) else { return }
        runtime?.updatePreferences { $0.appearance = mode }
    }

    @objc private func statusItemClicked(_ sender: NSStatusBarButton) {
        let event = NSApp.currentEvent
        let isRightClick = event?.type == .rightMouseUp
            || (event?.modifierFlags.contains(.control) == true)
        if isRightClick, let menu = statusMenu {
            keepAwakeItem.title = runtime?.keepAwake.unavailable == true ? "保持唤醒（未生效）" : "保持唤醒"
            statusItem?.menu = menu
            sender.performClick(nil)
            statusItem?.menu = nil
            return
        }
        toggleHistoryPanel(atPointer: false, statusButton: sender)
    }

    @objc private func showMainWindow() { presentMain(nil) }
    @objc private func showHistory() { presentMain(.clipboard) }

    /// 主窗口承载全部日常页面；菜单和快捷键只切换页面，不再各自开窗。
    private func presentMain(_ page: NativePage? = nil) {
        guard !maintenanceActive else { return }
        if controller == nil {
            let next = MainWindowController(runtime: runtime, autoMigration: autoMigration, legacyCleanup: legacyCleanup,
                                            permissionCoordinator: permissionCoordinator)
            next.state.audioComponents = audioComponents
            next.state.openMigration = { [weak self] in self?.showMigration() }
            next.didClose = { [weak self] in self?.controller = nil }
            controller = next
        }
        controller?.present(page)
    }
    @objc private func showHistoryPanel() { presentHistoryPanel(atPointer: true, statusButton: nil) }
    @objc private func toggleFileShelf() {
        guard !maintenanceActive, !autoMigration.blocksMainInterface, let runtime, runtime.preferencesLoaded else { return }
        runtime.fileShelf.toggle(runtime: runtime)
    }
    private func presentHistoryPanel(atPointer: Bool = true, statusButton: NSStatusBarButton? = nil) {
        guard !maintenanceActive, !autoMigration.blocksMainInterface,
              runtime.preferences.isFeatureEnabled(.clipboard) else { return }
        if historyPanelController == nil {
            let next = HistoryPanelController(
                runtime: runtime,
                onOpenMainWindow: { [weak self] in self?.presentMain(nil) },
                onOpenSettings: { [weak self] in self?.presentMain(.settings) },
                onFeedback: { DeskFuseSupport.feedback() },
                onQuit: { MainRunLoopTerminationScheduler.scheduleDefaultTerminate() }
            )
            next.didClose = { [weak self] in self?.historyPanelController = nil }
            historyPanelController = next
        }
        historyPanelController?.present(atPointer: atPointer, statusButton: statusButton)
    }
    private func toggleHistoryPanel(atPointer: Bool = true, statusButton: NSStatusBarButton? = nil) {
        if let controller = historyPanelController, controller.isPresented {
            controller.closePanel()
        } else {
            presentHistoryPanel(atPointer: atPointer, statusButton: statusButton)
        }
    }
    @objc private func captureCurrent() {
        guard !autoMigration.blocksMainInterface, runtime.preferences.isFeatureEnabled(.clipboard) else { return }
        showHistory(); Task { await controller?.model.capture() }
    }
    @objc private func showSettings() { presentMain(.settings) }
    @objc private func showDevices() { presentMain(.devices) }
    private func addRemoteMenus(to menu: NSMenu) {
        let item = menu.addItem(withTitle: NativePage.remoteControl.title + "…", action: #selector(showRemoteControl), keyEquivalent: "")
        item.target = self
    }
    @objc private func showRemoteControl() { presentMain(.remoteControl) }
    @objc private func showWorkflows() { presentMain(.workflows) }
    @objc private func showMigration() {
        guard !maintenanceActive, !autoMigration.blocksMainInterface, legacyCleanup.removing == nil,
              !audioComponents.busy else { return }
        if let migrationController { migrationController.present(); return }
        guard let runtime else { return }
        Task { @MainActor [weak self] in
            let identity: String
            do {
                if let session = runtime.session { identity = await session.source.fingerprint }
                else { identity = try await NativeMigrationAppService.localIdentity() }
            } catch { self?.showHistory(); self?.controller?.model.error = "本机身份未能读取：\(error.localizedDescription)"; return }
            guard let self, self.runtime === runtime, !self.maintenanceActive, self.legacyCleanup.removing == nil else { return }
            if self.migrationController == nil {
                let next = MigrationWindowController(base: self.baseDataDirectory, current: runtime.directory, identity: identity,
                    begin: { [weak self] in
                        guard let self else { throw CocoaError(.userCancelled) }
                        try await self.beginLocalMaintenance()
                    }, end: { [weak self] in self?.endLocalMaintenance() },
                    mayStart: { [weak self] in
                        guard let self else { return false }
                        return self.legacyCleanup.removing == nil
                    })
                next.didClose = { [weak self] in self?.migrationController = nil }
                self.migrationController = next
            }
            self.migrationController?.present()
        }
    }

    private func beginLocalMaintenance() async throws {
        guard !maintenanceActive, !audioComponents.busy, legacyCleanup.removing == nil else { throw CocoaError(.fileLocking) }
        maintenanceActive = true
        DFLog.info("app", "进入本地维护（迁移），关闭运行时")
        do { try await runtime.close() }
        catch { maintenanceActive = false; DFLog.error("app", "进入本地维护失败", error: error); throw error }
        RemoteWindowManager.shared.closeAll()
        RemoteHostParkedStreams.shared.destroyAll()
        RemoteVirtualDisplayManager.shared.destroyAll()
        teardownHistoryPanel()
        permissionCoordinator.teardown()
        controller?.close(); controller = nil
    }

    private func endLocalMaintenance() {
        guard maintenanceActive else { return }
        let board = runtime.board
        let selected: URL
        var locationFailure: String?
        var requiredHistoryCapacity: NativeRuntimeLocationStore.HistoryCapacity?
        do {
            let selection = selfChecking ? nil : try NativeRuntimeLocationStore.loadRuntime(base: baseDataDirectory)
            selected = selection?.directory ?? runtime.directory
            requiredHistoryCapacity = selection?.historyCapacity
        }
        catch { selected = runtime.directory; locationFailure = "迁移数据选择未能读取：\(error.localizedDescription)" }
        runtime = AppRuntime(directory: selected, board: board, ephemeral: selfChecking, locationFailure: locationFailure,
                             requiredHistoryCapacity: requiredHistoryCapacity)
        if !selfChecking {
            runtime.onPairingRequest = { [weak self] in
                self?.showMainWindow()
            }
        }
        DeskFuseSupport.runtime = runtime
        DFLog.info("app", "结束本地维护，重新打开运行时")
        configureUpdateSafety()
        WorkflowIntentBridge.shared.attach(runtime)
        maintenanceActive = false
        runtime.start()
        observeHistoryPanelPreferences()
        HistoryPanelTargetTracker.shared.start()
    }

    @objc private func openWebsite() {
        if let url = DeskFuseSupport.websiteURL { NSWorkspace.shared.open(url) }
    }
    @objc private func feedback() { DeskFuseSupport.feedback() }
    @objc private func exportDiagnostics() { DeskFuseSupport.exportDiagnostics() }
    @objc private func openLogsFolder() { DeskFuseSupport.openLogsFolder() }
    private var systemEventObservers: [NSObjectProtocol] = []
    /// Sleep, wake and fast-user-switch events explain most dropped sessions.
    private func observeSystemEvents() {
        guard systemEventObservers.isEmpty else { return }
        let center = NSWorkspace.shared.notificationCenter
        let events: [(Notification.Name, String)] = [
            (NSWorkspace.willSleepNotification, "系统即将睡眠"),
            (NSWorkspace.didWakeNotification, "系统已唤醒"),
            (NSWorkspace.screensDidSleepNotification, "显示器已睡眠"),
            (NSWorkspace.screensDidWakeNotification, "显示器已唤醒"),
            (NSWorkspace.sessionDidResignActiveNotification, "用户会话已切出"),
            (NSWorkspace.sessionDidBecomeActiveNotification, "用户会话已恢复"),
        ]
        systemEventObservers = events.map { name, message in
            center.addObserver(forName: name, object: nil, queue: .main) { _ in DFLog.info("system", message) }
        }
    }
    @objc private func copyEnvironment() { Task { await DeskFuseSupport.copyEnvironment(runtime: runtime) } }
    private func observeHistoryPanelPreferences() {
        preferencesObserver = runtime.$preferences
            .receive(on: RunLoop.main)
            .sink { [weak self] preferences in
                Task { @MainActor [weak self] in
                    self?.applyHistoryPanelHotKey(preferences)
                    self?.applyShelfHotKey(preferences)
                    self?.applyDockIconPolicy(preferences)
                    self?.applyAppearancePolicy(preferences)
                }
            }
    }
    private func applyAppearancePolicy(_ preferences: NativePreferences) {
        guard !selfChecking, runtime.preferencesLoaded, preferences == runtime.preferences else { return }
        UserDefaults.standard.set(preferences.appearance.rawValue, forKey: NativeAppearanceMode.defaultsKey)
        let target = preferences.appearance.nsAppearance
        if NSApp.appearance != target {
            NSApp.appearance = target
        }
        controller?.window?.appearance = target
        historyPanelController?.panelWindow?.appearance = target
        HistoryPanelQuickLookBubbleController.shared.syncAppearance(target)
        HistoryDockHoverPreviewController.shared.syncAppearance(target)
        HistoryPanelInputPromptController.shared.syncAppearance(target)
        permissionCoordinator.syncAppearance(target)
    }
    private func applyDockIconPolicy(_ preferences: NativePreferences) {
        guard !selfChecking, runtime.preferencesLoaded, preferences == runtime.preferences else { return }
        UserDefaults.standard.set(preferences.hideDockIcon, forKey: Self.hideDockIconDefaultsKey)
        let target: NSApplication.ActivationPolicy = preferences.hideDockIcon ? .accessory : .regular
        if NSApp.activationPolicy() != target {
            NSApp.setActivationPolicy(target)
        }
        if target == .regular, let appIcon = DeskFuseBrandMark.image(dark: false) {
            NSApp.applicationIconImage = appIcon
        }
    }
    private func applyHistoryPanelHotKey(_ preferences: NativePreferences) {
        guard !selfChecking, !maintenanceActive, preferences == runtime.preferences else { return }
        guard preferences.historyPanelHotKeyEnabled, preferences.isFeatureEnabled(.clipboard) else {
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
    private func applyShelfHotKey(_ preferences: NativePreferences) {
        guard !selfChecking, !maintenanceActive, preferences == runtime.preferences else { return }
        let registration = NativeHistoryPanelHotKey.shelf
        guard preferences.fileShelfAvailable, let binding = preferences.shelfHotKey else { registration.unregister(); return }
        try? registration.register(binding) { [weak self] in self?.toggleFileShelf() }
    }

    private func teardownHistoryPanel() {
        preferencesObserver?.cancel()
        preferencesObserver = nil
        historyPanelHotKey.unregister()
        NativeHistoryPanelHotKey.shelf.unregister()
        runtime?.fileShelf.close()
        HistoryPanelTargetTracker.shared.stop()
        if let controller = historyPanelController {
            controller.teardown()
            historyPanelController = nil
        }
    }
    private func configurePermissionCoordinator() {
        permissionCoordinator.isHeadlessMode = isHeadlessCheck
        permissionCoordinator.isMainWindowVisible = { [weak self] in
            self?.controller?.window?.isVisible == true
        }
        permissionCoordinator.canRelaunchApp = { [weak self] in
            guard let self else { return false }
            let isAppBundle = Bundle.main.bundleURL.pathExtension.lowercased() == "app"
            return isAppBundle && !self.maintenanceActive && !self.autoMigrationRunning
                && !self.audioComponents.busy && self.legacyCleanup.removing == nil
                && self.migrationController?.model.busy != true
        }
        permissionCoordinator.onOnboardingCompleted = { [weak self] in
            guard let self, !self.selfChecking, self.runtime.preferencesLoaded,
                  !self.runtime.preferences.permissionOnboardingCompleted else { return }
            self.runtime.updatePreferences { $0.permissionOnboardingCompleted = true }
        }
        permissionCoordinator.onRelaunchRequested = { [weak self] in
            self?.relaunchInstalledApplication()
        }
    }

    private func evaluatePermissionOnboardingIfNeeded() {
        guard !selfChecking, !maintenanceActive, runtime.isReady, runtime.preferencesLoaded else { return }
        permissionCoordinator.evaluateOnboardingIfNeeded(
            completed: runtime.preferences.permissionOnboardingCompleted,
            migrationBlocking: autoMigration.blocksMainInterface,
            hasStartupError: runtime.startupError != nil
        )
    }

    private func relaunchInstalledApplication() {
        let appURL = Bundle.main.bundleURL.standardizedFileURL
        guard appURL.pathExtension.lowercased() == "app" else { return }
        permissionCoordinator.dismissActivePrompt(markOnboardingCompleted: false)
        controller?.state.updateSheetPresented = false
        MainRunLoopTerminationScheduler.dismissAttachedSheetsAndModals()

        // Wait for this process to exit completely before opening a fresh instance so macOS
        // reloads TCC permissions cleanly and the new instance never collides with our locks/ports.
        let watcher = Process()
        watcher.executableURL = URL(fileURLWithPath: "/bin/sh")
        watcher.arguments = [
            "-c",
            #"pid="$1"; app="$2"; i=0; while kill -0 "$pid" 2>/dev/null && [ "$i" -lt 150 ]; do sleep 0.1; i=$((i+1)); done; /usr/bin/open -n "$app""#,
            "_",
            String(getpid()),
            appURL.path,
        ]
        watcher.standardInput = FileHandle.nullDevice
        watcher.standardOutput = FileHandle.nullDevice
        watcher.standardError = FileHandle.nullDevice
        do {
            try watcher.run()
            MainRunLoopTerminationScheduler.scheduleDefaultTerminate()
        } catch {
            DFLog.error("permissions", "启动重启守护脚本失败，回退直接打开", error: error)
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.createsNewApplicationInstance = true
            NSWorkspace.shared.openApplication(at: appURL, configuration: configuration) { _, openError in
                Task { @MainActor in
                    if let openError {
                        DFLog.error("permissions", "重新打开 DeskFuse 失败", error: openError)
                    } else {
                        MainRunLoopTerminationScheduler.scheduleDefaultTerminate()
                    }
                }
            }
        }
    }

    private func configureAutoMigrationBanner() {
        autoMigration.retry = { [weak self] in
            self?.startAutomaticMigration(force: true)
        }
        autoMigration.skip = { [weak self] in
            guard let self else { return }
            try? NativeAutoMigrationStore.saveRecord(
                NativeAutoMigrationRecord(status: .skipped, reason: "user-dismissed"),
                base: self.baseDataDirectory
            )
            self.autoMigration.phase = .idle
            self.evaluatePermissionOnboardingIfNeeded()
        }
        autoMigration.dismiss = { [weak self] in
            self?.autoMigration.phase = .idle
        }
    }

    private func scheduleFirstLaunchMigrationCheck() {
        guard !selfChecking else { return }
        autoMigrationTask?.cancel()
        autoMigrationTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.startupMigrationCheckInProgress = false }
            let deadline = ContinuousClock.now + .seconds(15)
            while !self.runtime.isReady && self.runtime.startupError == nil && ContinuousClock.now < deadline {
                if Task.isCancelled { return }
                try? await Task.sleep(for: .milliseconds(50))
            }
            guard self.runtime.isReady, self.runtime.startupError == nil, !self.maintenanceActive else {
                if !self.autoMigrationRunning, self.autoMigration.phase == .migrating {
                    self.autoMigration.phase = .idle
                }
                return
            }
            let legacySource = NativeAppIdentity.legacyDataDirectory()
            if NativeAutoMigrationStore.shouldRunOnFirstLaunch(
                base: self.baseDataDirectory,
                current: self.runtime.directory,
                legacySource: legacySource
            ) {
                await self.performAutomaticMigration(legacySource: legacySource)
            } else {
                if !self.autoMigrationRunning, self.autoMigration.phase == .migrating {
                    self.autoMigration.phase = .idle
                }
                await self.backfillLegacySourceAppsIfNeeded(legacySource: legacySource)
            }
            let readyDeadline = ContinuousClock.now + .seconds(10)
            while (!self.runtime.isReady || !self.runtime.preferencesLoaded)
                    && self.runtime.startupError == nil
                    && ContinuousClock.now < readyDeadline {
                if Task.isCancelled { return }
                try? await Task.sleep(for: .milliseconds(50))
            }
            self.evaluatePermissionOnboardingIfNeeded()
        }
    }

    private func backfillLegacySourceAppsIfNeeded(legacySource: URL) async {
        guard !selfChecking, let session = runtime.session else { return }
        let runtimeDirectory = runtime.directory
        let marker = LegacySourceAppBackfill.markerURL(runtimeDirectory: runtimeDirectory)
        guard !FileManager.default.fileExists(atPath: marker.path) else { return }
        let mapping = await Task.detached(priority: .utility) {
            LegacySourceAppBackfill.readMapping(runtimeDirectory: runtimeDirectory, legacySource: legacySource)
        }.value
        guard let mapping else { return }
        do {
            let updated = try await session.backfillSourceAppIDs(mapping)
            LegacySourceAppBackfill.markCompleted(runtimeDirectory: runtimeDirectory)
            if updated > 0 {
                runtime.historyChanged()
            }
        } catch {
            // Leave marker absent so a future launch can retry once the store is ready.
        }
    }

    private func startAutomaticMigration(force: Bool) {
        guard !selfChecking, !maintenanceActive, !autoMigrationRunning, legacyCleanup.removing == nil else { return }
        if force { NativeAutoMigrationStore.clearRecord(base: baseDataDirectory) }
        autoMigrationTask?.cancel()
        autoMigrationTask = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.performAutomaticMigration(legacySource: NativeAppIdentity.legacyDataDirectory())
        }
    }

    private func performAutomaticMigration(legacySource: URL) async {
        guard !maintenanceActive, !autoMigrationRunning, legacyCleanup.removing == nil else { return }
        autoMigrationRunning = true
        defer { autoMigrationRunning = false }
        autoMigration.phase = .migrating
        try? NativeAutoMigrationStore.saveRecord(
            NativeAutoMigrationRecord(status: .pending, reason: "in-progress"),
            base: baseDataDirectory
        )
        do {
            let identity: String
            if let session = runtime.session {
                identity = await session.source.fingerprint
            } else {
                identity = try await NativeMigrationAppService.localIdentity()
            }
            let prepared = try await NativeMigrationAppService.prepareAutomaticMigration(
                base: baseDataDirectory,
                legacySource: legacySource,
                identity: identity
            )
            let savedPage = controller?.state.page ?? .clipboard
            let savedSettingsCategory = controller?.state.settingsCategory ?? .general
            let wasWindowOpen = controller != nil
            let currentDirectory = runtime.directory

            try await beginLocalMaintenance()
            var adoptError: Error?
            do {
                try await NativeMigrationAppService.adoptPreparedAutomaticMigration(
                    prepared,
                    base: baseDataDirectory,
                    current: currentDirectory,
                    identity: identity
                )
            } catch {
                adoptError = error
            }
            endLocalMaintenance()
            if wasWindowOpen {
                presentMain(savedPage)
                controller?.state.settingsCategory = savedSettingsCategory
            }
            if let adoptError {
                throw adoptError
            }
            autoMigration.phase = .completed(
                entries: prepared.importedEntries,
                settingsMigrated: prepared.settingsMigrated
            )
        } catch NativeAutoMigrationError.v1StillRunning {
            autoMigration.phase = .v1Running
        } catch NativeAutoMigrationError.legacySourceMissing {
            autoMigration.phase = .idle
        } catch {
            autoMigration.phase = .failed(error.localizedDescription)
        }
    }

    func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        RemoteWindowManager.shared.makeDockMenu()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showMainWindow()
        return true
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    private func configureUpdateSafety() {
        runtime.updates.installationBlocked = { [weak self] in
            guard let self else { return true }
            return self.maintenanceActive || self.startupMigrationCheckInProgress || self.autoMigrationRunning ||
                self.autoMigration.phase == .migrating || self.migrationController?.model.busy == true ||
                self.audioComponents.busy || self.legacyCleanup.removing != nil
        }
        runtime.updates.onWillHandoffToHelper = { [weak self] in
            guard let self else { return }
            self.controller?.state.updateSheetPresented = false
            self.permissionCoordinator.dismissActivePrompt(markOnboardingCompleted: false)
            MainRunLoopTerminationScheduler.dismissAttachedSheetsAndModals()
            // Watchdog: if AppKit still blocks `NSApp.terminate(nil)` (e.g. active menu tracking
            // or system modal), shut down cleanly and exit so DeskFuseUpdateHelper never times out.
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(4))
                guard let self, self.runtime?.updates.handoffToHelper == true, !self.terminationInProgress else { return }
                self.terminationInProgress = true
                DFLog.warning("update", "AppKit 延迟响应更新退出，执行更新专用清理退出")
                MainRunLoopTerminationScheduler.dismissAttachedSheetsAndModals()
                let runtimeToClose = self.runtime
                let closeDone = UpdateQuitReply()
                let finish: @MainActor () -> Void = { [weak self] in
                    guard !closeDone.done else { return }
                    closeDone.done = true
                    self?.teardownHistoryPanel()
                    DiagnosticLog.shared.markCleanExit()
                    exit(0)
                }
                Task { try? await runtimeToClose?.close(); finish() }
                Task { try? await Task.sleep(for: .seconds(8)); finish() }
            }
        }
    }

    private func handleTerminateSignal() {
        guard !terminationInProgress else { return }
        DFLog.info("app", "收到 SIGTERM，请求正常退出")
        terminationScheduler.schedule()
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if selfChecking { return .terminateNow }
        if terminationInProgress { return .terminateLater }
        if legacyCleanup.removing != nil { return .terminateCancel }
        if runtime?.updates.handoffToHelper == true {
            terminationInProgress = true
            // The helper waits at most 60 s for this process to exit; an owner stuck in close must not strand the update.
            let reply = UpdateQuitReply()
            let finish: @MainActor () -> Void = { [weak self] in
                guard !reply.done else { return }
                reply.done = true
                self?.teardownHistoryPanel()
                sender.reply(toApplicationShouldTerminate: true)
            }
            Task { try? await runtime.close(); finish() }
            Task { try? await Task.sleep(for: .seconds(10)); finish() }
            return .terminateLater
        }
        if maintenanceActive || autoMigration.phase == .migrating || audioComponents.busy || migrationController?.model.busy == true {
            DFLog.info("app", "退出被推迟：维护、迁移或音频组件安装正在进行")
            return .terminateCancel
        }
        terminationInProgress = true
        DFLog.info("app", "开始退出，关闭运行时")
        Task {
            do {
                try await runtime.close()
                DFLog.info("app", "运行时已关闭，准备退出")
                teardownHistoryPanel()
                sender.reply(toApplicationShouldTerminate: true)
            }
            catch {
                terminationInProgress = false
                DFLog.error("app", "退出前关闭运行时失败，已取消退出", error: error)
                showHistory()
                controller?.model.error = "剪贴板内容尚未保存，窗口已保留。请重试退出，或在帮助菜单复制版本与环境信息后反馈。"
                sender.reply(toApplicationShouldTerminate: false)
            }
        }
        return .terminateLater
    }
    func applicationWillTerminate(_ notification: Notification) {
        RemoteWindowManager.shared.closeAll()
        RemoteHostParkedStreams.shared.destroyAll()
        RemoteVirtualDisplayManager.shared.destroyAll()
        runtime?.keepAwake.select(.off)
        permissionCoordinator.teardown()
        teardownHistoryPanel()
        DFLog.info("app", "正常退出")
        DiagnosticLog.shared.markCleanExit()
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
        let firstDirectory = runtime.directory.appendingPathExtension("clipboard-first")
        let secondDirectory = runtime.directory.appendingPathExtension("clipboard-second")
        let firstRuntime = AppRuntime(directory: firstDirectory, board: NSPasteboard(name: .init("DeskFuse-clipboard-first-\(UUID())")), ephemeral: true, downloadsDirectory: firstDirectory.appendingPathComponent("Downloads"))
        let secondRuntime = AppRuntime(directory: secondDirectory, board: NSPasteboard(name: .init("DeskFuse-clipboard-second-\(UUID())")), ephemeral: true, downloadsDirectory: secondDirectory.appendingPathComponent("Downloads"))
        let first = firstRuntime.devicesModel()
        let second = secondRuntime.devicesModel()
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
            firstRuntime.setAutomaticHistory(false); secondRuntime.setAutomaticHistory(false)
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
            let offlinePeer = TrustedPeer(deviceID: try NativeIdentity.ephemeral().deviceID,
                                          pairingContextID: Data(repeating: 0, count: 32),
                                          trustedAt: Date(), displayName: "家里的电脑")
            let healthWindow = MainWindowController(runtime: firstRuntime)
            first.peers.append(offlinePeer)
            guard let offlineSession = first.createSession(offlinePeer) else { throw AppActionError.sessionUnavailable }
            offlineSession.reportMainError("对端不在当前网络。")
            report["offlinePeerDoesNotAffectHealth"] = first.mainActive && !offlineSession.mainActive
                && healthWindow.state.healthIssues.isEmpty
            if let evidenceDirectory {
                if let connectedPeer = reloaded.first { healthWindow.state.selectedDeviceID = connectedPeer.deviceID.fingerprint }
                healthWindow.present(.devices)
                try await Task.sleep(for: .milliseconds(150))
                try snapshotWindow(healthWindow, at: evidenceDirectory.appendingPathComponent("devices-partially-offline.png"))
                healthWindow.close()
            }
            await first.forget(offlinePeer)
            firstRuntime.startupError = "本机故障测试"
            report["localFailureStillAffectsHealth"] = healthWindow.state.healthIssues.contains { $0.id == "runtime" }
            firstRuntime.startupError = nil
            try await waitForPairing { first.inputAvailable && second.inputAvailable && !first.inputRemoteDisplays.isEmpty && !second.inputRemoteDisplays.isEmpty }
            report["inputPermissionDefaultsOn"] = first.primarySession?.inputReceiving == true && second.primarySession?.inputReceiving == true && !first.inputReceiving && !second.inputReceiving && first.inputPhase == .idle && second.inputPhase == .idle
            report["inputDisplayAdvertised"] = first.inputRemoteDisplays.first?.id == second.inputLocalDisplayID && second.inputRemoteDisplays.first?.id == first.inputLocalDisplayID
            second.setInputReceiving(false)
            report["inputDeniedWhenReceiverOff"] = try await first.checkInputDeniedWithoutCapture()
            guard let firstSession = first.primarySession, let secondSession = second.primarySession else {
                throw AppActionError.sessionUnavailable
            }
            report["clipboardSyncDefaultsOn"] = firstSession.clipboardSyncActive && secondSession.clipboardSyncActive
            report["step"] = "explicit-lan-file"
            try await waitForPairing { firstSession.filesAvailable && secondSession.filesAvailable }
            try FileManager.default.createDirectory(at: secondRuntime.downloadsDirectory, withIntermediateDirectories: true)
            let explicitSource = firstDirectory.appendingPathComponent("LAN 文件.bin")
            let existing = secondRuntime.downloadsDirectory.appendingPathComponent(explicitSource.lastPathComponent)
            let received = secondRuntime.downloadsDirectory.appendingPathComponent("LAN 文件 副本.bin")
            let payload = Data([0, 42, 255]), original = Data([7])
            try payload.write(to: explicitSource)
            try original.write(to: existing, options: .withoutOverwriting)
            let boardGeneration = secondRuntime.board.changeCount
            try await firstSession.sendFiles([explicitSource])
            try await waitForPairing { firstSession.outgoingFileStatus.values.contains(.receipt(.complete)) }
            report["explicitSendSavedWithoutOverwriteOrClipboard"] = try Data(contentsOf: existing) == original
                && Data(contentsOf: received) == payload && secondRuntime.board.changeCount == boardGeneration
            report["step"] = "finder-file-clipboard"
            try await waitForPairing { firstSession.canShareClipboardFiles && secondSession.canShareClipboardFiles }
            let finderFixture = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent(".deskfuse-finder-fixture-\(UUID())", isDirectory: true)
            try FileManager.default.createDirectory(at: finderFixture, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
            defer { try? FileManager.default.removeItem(at: finderFixture) }
            let finderSource = finderFixture.appendingPathComponent("Finder 文件.dmg")
            let finderBytes = Data([0, 0xFF, 0xFD, 42])
            try finderBytes.write(to: finderSource)
            firstRuntime.board.clearContents()
            guard firstRuntime.board.writeObjects([finderSource as NSURL]) else { throw AppActionError.sessionUnavailable }
            try await waitForPairing { secondRuntime.board.types?.contains(.fileURL) == true }
            report["finderFileSyncNeedsNoManualAction"] = secondRuntime.board.string(forType: .string) == nil
            let copiedFinderURL = secondRuntime.board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true])?.first as? URL
            report["finderCopyPublishesOriginalFile"] = copiedFinderURL?.lastPathComponent == finderSource.lastPathComponent
                && copiedFinderURL.flatMap { try? Data(contentsOf: $0) } == finderBytes
            report.removeValue(forKey: "step")
            firstSession.setClipboardSyncPaused(true); secondSession.setClipboardSyncPaused(true)
            try await waitForPairing { !first.receiveClipboard && !second.receiveClipboard && !secondRuntime.preferencesSaving }
            report["clipboardPauseSaved"] = secondRuntime.preferences.isClipboardSyncPaused(for: secondSession.id)
                && secondRuntime.preferencesError == nil
            report["step"] = "recopy-file-history"
            for testRuntime in [firstRuntime, secondRuntime] {
                guard let entry = try await testRuntime.session?.rows(query: finderSource.lastPathComponent, favorites: false, kind: .file).first else {
                    throw AppActionError.sessionUnavailable
                }
                testRuntime.board.clearContents()
                try await testRuntime.copy(entry.id)
                let restored = testRuntime.board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true])?.first as? URL
                guard restored?.lastPathComponent == finderSource.lastPathComponent,
                      restored.flatMap({ try? Data(contentsOf: $0) }) == finderBytes else { throw ClipboardError.publicationFailed }
            }
            report["finderHistoryRestoresBothCopies"] = true
            report.removeValue(forKey: "step")
            let entriesBeforeDenied = try await secondRuntime.session?.statistics().entries
            let inline = "跨设备剪贴板 · 手动接收"
            secondRuntime.board.clearContents(); secondRuntime.board.setString("本机已有内容", forType: .string)
            let unchangedGeneration = secondRuntime.board.changeCount
            firstRuntime.board.clearContents(); firstRuntime.board.setString(inline, forType: .string)
            await first.sendCurrentClipboard()
            try await waitForPairing { first.clipboardStatus.contains("未接收") }
            report["clipboardDeniedWithoutStore"] = try await secondRuntime.session?.statistics().entries == entriesBeforeDenied && second.clipboardItems.isEmpty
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
            let previousBinding = first.mainSnapshot?.binding
            firstSession.setClipboardSyncPaused(false)
            firstSession.disconnect(); secondSession.disconnect()
            await secondSession.begin(accepting: true, bindHost: .ipv4(.loopback), endpoint: nil, mode: .tcp)
            guard let renewedPort = secondSession.port, let endpointPort = NWEndpoint.Port(rawValue: renewedPort) else {
                throw AppActionError.sessionUnavailable
            }
            await firstSession.begin(accepting: false, bindHost: nil,
                                     endpoint: .hostPort(host: .ipv4(.loopback), port: endpointPort), mode: .tcp)
            try await waitForPairing { first.mainActive && second.mainActive }
            report["clipboardSyncRestoredOnReconnect"] = first.mainSnapshot?.binding != previousBinding
                && firstSession.clipboardSyncActive && secondSession.clipboardSyncPaused
                && !secondSession.clipboardSyncActive && !secondSession.receiveClipboard
            secondSession.setClipboardSyncPaused(false)
            try await waitForPairing { firstSession.clipboardSyncActive && secondSession.clipboardSyncActive }
            let latest = "配对后自动同步最新复制内容"
            firstRuntime.board.clearContents(); firstRuntime.board.setString(latest, forType: .string)
            try await waitForPairing { secondRuntime.board.string(forType: .string) == latest }
            report["clipboardAutomaticCopyArrives"] = secondRuntime.board.string(forType: .string) == latest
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
            guard let staleRecord = second.peers.first else { throw AppActionError.sessionUnavailable }
            await second.startDiscovery()
            await first.beginAccepting()
            try await waitForPairing {
                second.nearbyPairingDevices.contains { $0.advertisedIdentity == staleRecord.deviceID }
            }
            report["oneSidedRecordVisible"] = !second.nearbyAddableDevices.contains { $0.advertisedIdentity == staleRecord.deviceID }
            await second.forgetAndResumePairing(staleRecord)
            guard second.awaitingPeer, second.peers.isEmpty,
                  let discovered = second.nearbyAddableDevices.first(where: { $0.advertisedIdentity == staleRecord.deviceID }) else {
                throw AppActionError.sessionUnavailable
            }
            await second.stopPairing()
            await second.beginAccepting(duration: 500)
            try await waitForPairing { second.snapshot?.phase == .closed }
            await second.connectDiscovered(discovered)
            try await waitForPairing { first.pairingRequest != nil }
            guard let repairRequest = first.pairingRequest else { throw AppActionError.sessionUnavailable }
            report["repairRequiresReceiverApproval"] = first.peers.isEmpty && second.peers.isEmpty && !second.canInitiatePairing
            first.approvePairing(repairRequest)
            try await waitForPairing { first.mainActive && second.mainActive }
            report["oneSidedPairingRepaired"] = first.peers.first?.pairingContextID == second.peers.first?.pairingContextID
                && second.peers.first?.pairingContextID != staleRecord.pairingContextID
            let checks = ["preparationSettledOnClose", "receiverConsentPending", "requestWaitsForReceiver", "bothSaved", "trustReloaded", "localForgetPersisted", "remoteTrustNotSilentlyRemoved", "windowWasListening", "closedWindowStopsPairing", "diagnosticsOmitIdentity", "mutualMainReadyInApp", "activeSessionSurvivesWindowClose", "localUnpairStopsMain", "remoteEOFStopsMain", "clipboardSyncDefaultsOn", "clipboardPauseSaved", "clipboardSyncRestoredOnReconnect", "clipboardAutomaticCopyArrives", "clipboardDeniedWithoutStore", "remoteArrivalDoesNotOverwrite", "clipboardInlineCopiedExactly", "clipboardReferenceNotPrematurelyLocal", "clipboardDownloadPreservesSourceSnapshot", "clipboardDownloadedCopiedExactly", "clipboardDownloadDoesNotOverwriteLocalCopy", "clipboardPNGDownloadedCopiedExactly", "clipboardExplicitReshareMergesLocally", "clipboardHistoryRefreshPublished", "unpairRevokesClipboard", "remoteEOFRevokesClipboard", "inputPermissionDefaultsOn", "inputDisplayAdvertised", "inputDeniedWhenReceiverOff", "clipboardBulkReferenceNotLocal", "clipboardBulkDownloadDoesNotOverwriteLocalCopy", "clipboardBulkDownloadedCopiedExactly", "clipboardBulkKeptMainAndInput", "clipboardBulkExplicitReshareMergesLocally"]
            report["passed"] = (checks + ["oneSidedRecordVisible", "repairRequiresReceiverApproval", "oneSidedPairingRepaired",
                                          "offlinePeerDoesNotAffectHealth", "localFailureStillAffectsHealth", "explicitSendSavedWithoutOverwriteOrClipboard",
                                          "finderFileSyncNeedsNoManualAction", "finderCopyPublishesOriginalFile", "finderHistoryRestoresBothCopies"])
                .allSatisfy { report[$0] as? Bool == true }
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

    // MARK: - 界面画廊

    /// 只渲染主窗口页面，用于设计评审；使用临时历史库、内存身份与 loopback
    /// 配对，不做交互断言，也不读取 general pasteboard 或写入 Keychain。
    private func uiGallery() async {
        var report: [String: Any] = [
            "scope": "native-ui-gallery-render-only",
            "usedGeneralPasteboard": false,
            "usedV1Data": false,
            "keychainWritten": false,
            "networkStarted": true,
            "realDeviceAcceptance": false,
        ]
        var images: [String] = []
        let evidence = CommandLine.arguments.firstIndex(of: "--evidence-directory").flatMap { index -> URL? in
            index + 1 < CommandLine.arguments.count ? URL(fileURLWithPath: CommandLine.arguments[index + 1]) : nil
        }
        let peerRuntime = AppRuntime(
            directory: runtime.directory.appendingPathExtension("gallery-peer"),
            board: NSPasteboard(name: .init("DeskFuse-gallery-peer-\(UUID())")),
            ephemeral: true
        )
        let peer = DevicesModel(
            directory: runtime.directory.appendingPathExtension("gallery-peer-devices"),
            ephemeral: true,
            runtime: peerRuntime
        )
        do {
            guard let evidence else { throw AppActionError.sessionUnavailable }
            try FileManager.default.createDirectory(at: evidence, withIntermediateDirectories: true)
            report["step"] = "await-runtime"
            try await waitForPairing { runtime.isReady }
            report["step"] = "seed-fixtures"
            runtime.setFeature(.workflows, enabled: true)
            try await waitForPairing { runtime.workflowReady }
            try await seedGalleryFixtures()
            peerRuntime.start()
            try await waitForPairing { peerRuntime.isReady }
            await peer.start()
            if controller == nil { showHistory() }
            report["step"] = "start-devices"
            guard let controller, let devices = controller.state.startDevices() else {
                throw AppActionError.sessionUnavailable
            }
            controller.window?.setContentSize(NSSize(width: 1180, height: 820))
            try await waitForPairing { !devices.localFingerprint.isEmpty }
            report["step"] = "pair-peer"
            report["pairing"] = try await pairGalleryPeer(devices: devices, peer: peer)
            // 没有辅助功能/输入监控授权的机器上主控无法启动，这里继续渲染其余页面而不是整体失败。
            devices.enableAsInputController()
            try? await waitForPairing { devices.routingLayout?.remoteDisplays.isEmpty == false }
            // Seed a realistic asymmetric two-Mac flush layout (e.g. 1512x982 MacBook Pro bottom-aligned
            // flush left of the local screen) so the gallery screenshot verifies real proportional display
            // sizing and 2D alignment rather than loopback identical monitors.
            if let existing = devices.routingLayout,
               let localDisplay = existing.localDisplays.first,
               let remoteDisplay = existing.remoteDisplays.first {
                let laptopW = 1512.0
                let laptopH = 982.0
                let remoteX = localDisplay.frame.minX - laptopW
                let remoteY = localDisplay.frame.maxY - laptopH
                if let remoteRect = try? ScreenLayoutRect(x: remoteX, y: remoteY, width: laptopW, height: laptopH),
                   let updatedRemote = try? remoteDisplay.withFrame(remoteRect),
                   let realistic = try? existing.replacingDisplay(updatedRemote) {
                    try? await devices.arbitraryLayoutStore.save(realistic)
                    devices.routingLayout = realistic
                    devices.usesArbitraryScreenLayout = true
                }
            }
            report.removeValue(forKey: "step")
            try await Task.sleep(for: .milliseconds(700))

            let pages: [(String, NativePage)] = [
                ("clipboard", .clipboard),
                ("input", .input),
                ("files", .files),
                ("remote", .remoteControl),
                ("microphone", .microphone),
                ("mouse", .mouse),
                ("workflows", .workflows),
                ("devices", .devices),
            ]
            for (name, page) in pages {
                images += try await galleryShot(controller, page: page, name: name, evidence: evidence)
            }
            ClipboardPageView.galleryPresentationOverride = .grid
            images += try await galleryShot(controller, page: .clipboard, name: "clipboard-masonry", evidence: evidence)
            ClipboardPageView.galleryPresentationOverride = nil

            LanWebSharingModel.galleryPreviewAddress = "http://192.168.1.42:54321"
            images += try await galleryShot(controller, page: .files, name: "files-lan-web", evidence: evidence)
            LanWebSharingModel.galleryPreviewAddress = nil

            MicrophonePageView.galleryPreviewSide = "provider"
            MicrophonePageView.galleryPreviewStreaming = true
            images += try await galleryShot(controller, page: .microphone, name: "microphone-active", evidence: evidence)
            MicrophonePageView.galleryPreviewStreaming = false
            MicrophonePageView.galleryPreviewSide = nil

            for category in NativeSettingsCategory.allCases {
                images += try await galleryShot(controller, page: .settings, category: category,
                                                name: "settings-\(category.rawValue)", evidence: evidence)
            }
            controller.window?.appearance = NSAppearance(named: .darkAqua)
            for (name, page) in [("clipboard", NativePage.clipboard), ("input", .input),
                                 ("mouse", .mouse), ("devices", .devices),
                                 ("files", .files), ("remote", .remoteControl),
                                 ("workflows", .workflows), ("ai", .ai)] {
                images += try await galleryShot(controller, page: page, name: "\(name)-dark", evidence: evidence)
            }
            MicrophonePageView.galleryPreviewSide = "provider"
            MicrophonePageView.galleryPreviewStreaming = true
            images += try await galleryShot(controller, page: .microphone, name: "microphone-active-dark", evidence: evidence)
            MicrophonePageView.galleryPreviewStreaming = false
            MicrophonePageView.galleryPreviewSide = nil

            images += try await galleryShot(controller, page: .settings, category: .general,
                                            name: "settings-general-dark", evidence: evidence)
            controller.window?.appearance = NSAppearance(named: .aqua)
            controller.window?.setContentSize(NSSize(width: 1000, height: 660))
            images += try await galleryShot(controller, page: .settings, category: .general,
                                            name: "settings-general-narrow", evidence: evidence)
            images += try await galleryShot(controller, page: .clipboard, name: "clipboard-narrow", evidence: evidence)
            images += try await galleryShot(controller, page: .devices, name: "devices-narrow", evidence: evidence)
            MicrophonePageView.galleryPreviewSide = "receiver"
            images += try await galleryShot(controller, page: .microphone, name: "microphone-receiver-narrow", evidence: evidence)
            MicrophonePageView.galleryPreviewSide = nil
            controller.window?.setContentSize(DFMetrics.windowDefault)

            autoMigration.phase = .migrating
            images += try await galleryShot(controller, page: .clipboard, name: "migration-overlay", evidence: evidence)
            autoMigration.phase = .idle

            DFFeatureDemo.galleryUseStillFrame = true
            let featureGatePages: [(String, NativePage, NativeFeature)] = [
                ("feature-gate-clipboard", .clipboard, .clipboard),
                ("feature-gate-input", .input, .input),
                ("feature-gate-remote-control", .remoteControl, .remoteControl),
                ("feature-gate-files", .files, .files),
                ("feature-gate-microphone", .microphone, .microphone),
                ("feature-gate-mouse", .mouse, .mouse),
                ("feature-gate-workflows", .workflows, .workflows),
            ]
            for (name, page, feature) in featureGatePages {
                runtime.setFeature(feature, enabled: false)
                images += try await galleryShot(controller, page: page, name: name, evidence: evidence)
                if feature == .workflows {
                    controller.state.openFeatureSettings(feature)
                    images += try await galleryShot(controller, page: .settings,
                                                    name: "settings-feature-target", evidence: evidence)
                }
                runtime.setFeature(feature, enabled: true)
            }
            DFFeatureDemo.galleryUseStillFrame = false

            try await waitForPairing { runtime.workflowReady }
            images += try await galleryAuxiliaryShots(controller: controller, devices: devices, evidence: evidence)
            report["images"] = images
            report["passed"] = images.count == pages.count + NativeSettingsCategory.allCases.count + 34
        } catch {
            report["passed"] = false
            report["error"] = String(describing: error)
            report["images"] = images
        }
        controller?.window?.appearance = NSAppearance(named: .aqua)
        await peer.close()
        try? await peerRuntime.close()
        peerRuntime.board.releaseGlobally()
        controller?.close()
        controller = nil
        try? await runtime.close()
        runtime.board.releaseGlobally()
        try? FileManager.default.removeItem(at: runtime.directory)
        try? FileManager.default.removeItem(at: peerRuntime.directory)
        try? FileManager.default.removeItem(at: peer.directory)
        if let json = try? JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]) {
            FileHandle.standardOutput.write(json)
            FileHandle.standardOutput.write(Data([10]))
        }
        exit(report["passed"] as? Bool == true ? 0 : 1)
    }

    private func galleryAuxiliaryShots(controller: MainWindowController, devices: DevicesModel,
                                       evidence: URL) async throws -> [String] {
        var images: [String] = []
        try await captureWindow(named: "screen-layout", title: "多显示器布局（开发）",
                                evidence: evidence, images: &images) {
            devices.showScreenLayout()
            try await Task.sleep(for: .milliseconds(900))
        }
        try await captureWindow(named: "migration", title: "从旧版迁移",
                                evidence: evidence, images: &images) {
            controller.state.openMigration()
            try await Task.sleep(for: .milliseconds(500))
        }
        controller.state.showAudioSetup = true
        images += try await galleryShot(controller, page: .microphone, name: "audio-components", evidence: evidence)
        controller.state.showAudioSetup = false
        let (workflows, automation) = controller.state.workflows
        if runtime.workflowReady {
            automation.bind()
            await automation.refresh()
            let panel = WorkflowsAutomationPanel(runtime: runtime, model: automation, workflows: workflows)
            let window = NSWindow(contentViewController: NSHostingController(rootView: panel))
            window.title = "自动规则（开发）"
            window.styleMask = [.titled, .closable, .resizable]
            window.setContentSize(NSSize(width: 1180, height: 800))
            window.isReleasedWhenClosed = false
            window.center()
            let host = NSWindowController(window: window)
            host.showWindow(nil)
            try await Task.sleep(for: .milliseconds(700))
            try snapshotWindow(host, at: evidence.appendingPathComponent("automation.png"))
            images.append("automation.png")
            host.close()
        }
        let panelHost = HistoryPanelController(runtime: runtime)
        panelHost.autoDismissEnabled = false
        HistoryPanelView.galleryDisplayModeOverride = .grid
        panelHost.present(atPointer: false, statusButton: nil, forceDockMode: false)
        try await Task.sleep(for: .milliseconds(700))
        if let panelWindow = panelHost.panelWindow {
            panelWindow.appearance = NSAppearance(named: .aqua)
            try snapshotWindow(panelHost, at: evidence.appendingPathComponent("history-panel-vertical.png"))
            images.append("history-panel-vertical.png")
        }
        HistoryPanelView.galleryDisplayModeOverride = .list
        panelHost.present(atPointer: false, statusButton: nil, forceDockMode: false)
        try await Task.sleep(for: .milliseconds(700))
        if let panelWindow = panelHost.panelWindow {
            panelWindow.appearance = NSAppearance(named: .aqua)
            try snapshotWindow(panelHost, at: evidence.appendingPathComponent("history-panel-list.png"))
            images.append("history-panel-list.png")
        }
        HistoryPanelView.galleryDisplayModeOverride = nil
        panelHost.present(atPointer: false, statusButton: nil, forceDockMode: true)
        panelHost.model.dockRevealed = true
        try await Task.sleep(for: .milliseconds(700))
        if let panelWindow = panelHost.panelWindow {
            for (appearance, name) in [(NSAppearance.Name.aqua, "history-panel-dock.png"), (.darkAqua, "history-panel-dock-dark.png")] {
                panelWindow.appearance = NSAppearance(named: appearance)
                try await Task.sleep(for: .milliseconds(300))
                try snapshotWindow(panelHost, at: evidence.appendingPathComponent(name))
                images.append(name)
            }
        }
        panelHost.teardown()
        return images
    }

    private func captureWindow(named name: String, title: String, evidence: URL,
                               images: inout [String],
                               open: () async throws -> Void) async throws {
        try await open()
        guard let window = NSApp.windows.first(where: { $0.title == title && $0.isVisible }) else { return }
        let host = NSWindowController(window: window)
        try snapshotWindow(host, at: evidence.appendingPathComponent("\(name).png"))
        images.append("\(name).png")
        window.orderOut(nil)
        window.close()
    }

    private func seedGalleryFixtures() async throws {
        guard let session = runtime.session else { throw AppActionError.sessionUnavailable }
        let fixtures: [(text: String, appID: String)] = [
            ("DeskFuse 原生版界面重设计\n三栏布局：分组、历史列表与内容预览。", "com.apple.Notes"),
            ("https://github.com/GodD6366/DeskFuse\n项目问题与反馈入口", "com.apple.Safari"),
            ("func pair(_ peer: Peer) async throws -> Session {\n    try await peer.connect()\n}", "com.apple.Terminal"),
            ("会议记录\n讨论双机配对、撤权恢复与键盘共享的默认关闭行为。", "com.apple.TextEdit"),
            (Array(repeating: ["周三例会：确认剪贴板只在明确接收后写入本机历史。",
                               "跨屏时指针从屏幕边缘滑出，就切换到下一台电脑。",
                               "文件发送后直接落在对端的下载文件夹，不改动剪贴板。",
                               "远程控制需要先在对端确认，之后每次打开自动连接。"], count: 10).joined().joined(separator: "\n"), "com.apple.finder"),
        ]
        for fixture in fixtures {
            _ = try await session.insertFixture(text: fixture.text, sourceAppID: fixture.appID)
        }
        let image = NSImage(size: NSSize(width: 480, height: 300), flipped: false) { rect in
            NSColor.systemIndigo.setFill()
            rect.fill()
            NSColor.white.withAlphaComponent(0.9).setFill()
            NSBezierPath(roundedRect: rect.insetBy(dx: 36, dy: 48), xRadius: 18, yRadius: 18).fill()
            return true
        }
        guard let tiff = image.tiffRepresentation else { throw AppActionError.sessionUnavailable }
        _ = try await session.insertImage(tiff, title: nil, sourceAppID: "com.apple.Preview")
        guard let model = controller?.model else { throw AppActionError.sessionUnavailable }
        await model.refresh()
        if let second = model.rows.dropFirst().first?.id {
            model.selection = second
            await model.loadDetail()
        }
    }

    private func pairGalleryPeer(devices: DevicesModel, peer: DevicesModel) async throws -> [String: Any] {
        await peer.beginAccepting(bindHost: .ipv4(.loopback))
        guard let port = peer.port else { throw AppActionError.sessionUnavailable }
        devices.host = "127.0.0.1"
        devices.remotePort = String(port)
        await devices.beginConnecting()
        try await waitForPairing { peer.pairingRequest != nil }
        if let request = peer.pairingRequest { peer.approvePairing(request) }
        try await waitForPairing { devices.peers.count == 1 && peer.peers.count == 1 }
        try await waitForPairing { devices.mainActive && peer.mainActive }
        try await waitForPairing { devices.inputAvailable && peer.inputAvailable &&
            !devices.inputRemoteDisplays.isEmpty && !peer.inputRemoteDisplays.isEmpty
        }
        await devices.stopPairing()
        await peer.stopPairing()
        return [
            "saved": devices.peers.count == 1,
            "mutualMainReady": devices.mainActive && peer.mainActive,
            "inputAvailable": devices.inputAvailable,
        ]
    }

    private func galleryShot(_ controller: MainWindowController, page: NativePage,
                             category: NativeSettingsCategory? = nil,
                             name: String, evidence: URL) async throws -> [String] {
        if let category { controller.state.settingsCategory = category }
        controller.state.page = page
        if page.needsDevices { _ = controller.state.startDevices() }
        try await Task.sleep(for: .milliseconds(page == .remoteControl ? 4000 : 700))
        try snapshot(controller, at: evidence.appendingPathComponent("\(name).png"))
        return ["\(name).png"]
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
        try snapshotWindow(controller, at: url)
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
        if CommandLine.arguments.contains("--probe-permissions") {
            exit(DeskFusePermissionProbe.runAndPrintJSON())
        }
        #if DEBUG
        let skipCodesign = CommandLine.arguments.contains("--skip-codesign-for-testing")
        #else
        let skipCodesign = false
        #endif
        switch NativeUpdateInstaller.handleSelfTestIfRequested(skipCodesignForTesting: skipCodesign) {
        case .notRequested:
            break
        case .acknowledged:
            exit(0)
        case let .failed(reason):
            fputs("DeskFuse update self-test failed: \(reason)\n", stderr)
            exit(1)
        }
        let application = NSApplication.shared
        let headlessCheck = CommandLine.arguments.contains("--self-check")
            || CommandLine.arguments.contains("--resource-check")
            || CommandLine.arguments.contains("--input-delivery-check")
            || CommandLine.arguments.contains("--pairing-ui-check")
            || CommandLine.arguments.contains("--network-input-check")
            || CommandLine.arguments.contains("--ui-gallery")
        if !headlessCheck, !CommandLine.arguments.contains("--ui-preview") {
            DeskFuseSupport.startLogging()
        }
        if !headlessCheck, !CommandLine.arguments.contains("--ui-preview"),
           NativeAppInstallation.requiresInstallation(bundleURL: Bundle.main.bundleURL,
                                                       bundleIdentifier: Bundle.main.bundleIdentifier) {
            let installer = InstallationWindowController()
            application.setActivationPolicy(.regular)
            application.delegate = installer
            withExtendedLifetime(installer) { application.run() }
            return
        }
        let hideDock = headlessCheck || UserDefaults.standard.bool(forKey: "deskfuse.hideDockIcon")
        application.setActivationPolicy(hideDock ? .accessory : .regular)
        if !headlessCheck,
           let rawAppearance = UserDefaults.standard.string(forKey: NativeAppearanceMode.defaultsKey),
           let appearance = NativeAppearanceMode(rawValue: rawAppearance) {
            application.appearance = appearance.nsAppearance
        }
        let delegate = ApplicationDelegate()
        application.delegate = delegate
        withExtendedLifetime(delegate) { application.run() }
    }
}

/// One-shot guard for the update-handoff quit reply (close finished or deadline hit).
@MainActor private final class UpdateQuitReply { var done = false }

extension NativeAppearanceMode {
    static let defaultsKey = "deskfuse.appearance"

    var title: String {
        switch self {
        case .system: "自动"
        case .light: "浅色"
        case .dark: "深色"
        }
    }

    var icon: DFLucideIcon {
        switch self {
        case .system: .sunMoon
        case .light: .sun
        case .dark: .moon
        }
    }

    var symbol: String {
        switch self {
        case .system: "circle.lefthalf.filled"
        case .light: "sun.max"
        case .dark: "moon"
        }
    }

    var nsAppearance: NSAppearance? {
        switch self {
        case .system: nil
        case .light: NSAppearance(named: .aqua)
        case .dark: NSAppearance(named: .darkAqua)
        }
    }
}
