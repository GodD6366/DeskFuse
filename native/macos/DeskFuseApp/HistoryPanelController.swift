import AppKit
import DeskFuseAppSupport
import DeskFuseCore
import Foundation

private final class HistoryPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

/// Remembers the last non-DeskFuse frontmost application from launch, so the
/// menu path can still paste into the app that was active before the menu was
/// opened. Building this tracker does not touch the pasteboard or permissions.
@MainActor
final class HistoryPanelTargetTracker {
    static let shared = HistoryPanelTargetTracker()

    private var targetValue: NativeWorkflowPasteTarget?
    private var observer: NSObjectProtocol?
    private var started = false

    private init() {}

    var target: NativeWorkflowPasteTarget? { targetValue }

    func start() {
        guard !started else { return }
        started = true
        observer = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { notification in
            guard let app = notification.userInfo?[
                NSWorkspace.applicationUserInfoKey
            ] as? NSRunningApplication else {
                return
            }
            let processIdentifier = app.processIdentifier
            let bundleIdentifier = app.bundleIdentifier
            let localizedName = app.localizedName
            let launchDate = app.launchDate
            MainActor.assumeIsolated {
                HistoryPanelTargetTracker.shared.recordActivation(
                    processIdentifier: processIdentifier,
                    bundleIdentifier: bundleIdentifier,
                    localizedName: localizedName,
                    launchDate: launchDate
                )
            }
        }
    }

    func rememberCurrent() {
        guard let target = NativeWorkflowPasteController.captureFrontmost(),
              !NativeWorkflowPasteController.isDeskFuse(target) else {
            return
        }
        targetValue = target
    }

    func stop() {
        if let observer {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
            self.observer = nil
        }
        started = false
    }

    private func recordActivation(
        processIdentifier: pid_t,
        bundleIdentifier: String?,
        localizedName: String?,
        launchDate: Date?
    ) {
        if processIdentifier == ProcessInfo.processInfo.processIdentifier {
            return
        }
        if let own = Bundle.main.bundleIdentifier,
           bundleIdentifier == own {
            return
        }
        targetValue = NativeWorkflowPasteTarget(
            processIdentifier: processIdentifier,
            bundleIdentifier: bundleIdentifier,
            localizedName: localizedName
                ?? bundleIdentifier
                ?? "未知应用",
            launchDate: launchDate
        )
    }
}

@MainActor
final class HistoryPanelController: NSWindowController, NSWindowDelegate {
    private let runtime: AppRuntime
    private let content: HistoryPanelViewController
    private var eventMonitor: Any?
    private var actionTask: Task<Void, Never>?
    private var presentedTarget: NativeWorkflowPasteTarget?
    private(set) var isPresented = false
    var didClose: (() -> Void)?

    init(runtime: AppRuntime) {
        self.runtime = runtime
        content = HistoryPanelViewController(runtime: runtime)

        let panel = HistoryPanel(
            contentRect: NSRect(x: 0, y: 0, width: 560, height: 480),
            styleMask: [.titled, .closable, .resizable, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.title = "DeskFuse 历史浮窗"
        panel.isFloatingPanel = true
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.becomesKeyOnlyIfNeeded = false
        panel.isMovableByWindowBackground = true
        panel.minSize = NSSize(width: 480, height: 360)
        panel.setContentSize(NSSize(width: 560, height: 480))
        panel.contentViewController = content
        panel.center()

        super.init(window: panel)
        panel.delegate = self

        content.onRequestCopy = { [weak self] id in
            self?.requestCopy(id, paste: false)
        }
        content.onRequestPaste = { [weak self] id in
            self?.requestCopy(id, paste: true)
        }
        content.onRequestFeedback = {
            HistoryView.feedback()
        }
    }

    required init?(coder: NSCoder) {
        fatalError("Programmatic history panel")
    }

    func present() {
        HistoryPanelTargetTracker.shared.rememberCurrent()
        if isPresented {
            window?.orderFrontRegardless()
            window?.makeKey()
            content.focusSearch()
            return
        }
        presentedTarget = HistoryPanelTargetTracker.shared.target
        content.prepareForPresentation(resetSearch: true)
        window?.orderFrontRegardless()
        window?.makeKey()
        isPresented = true
        installKeyMonitor()
        content.focusSearch()
    }

    func closePanel() {
        actionTask?.cancel()
        actionTask = nil
        window?.close()
    }

    func windowWillClose(_ notification: Notification) {
        isPresented = false
        actionTask?.cancel()
        actionTask = nil
        removeKeyMonitor()
        content.releaseViews()
        didClose?()
    }

    private func installKeyMonitor() {
        removeKeyMonitor()
        eventMonitor = NSEvent.addLocalMonitorForEvents(
            matching: .keyDown
        ) { [weak self] event in
            let consumed = MainActor.assumeIsolated {
                guard let self else { return false }
                return self.handleKey(event)
            }
            return consumed ? nil : event
        }
    }

    private func removeKeyMonitor() {
        if let eventMonitor {
            NSEvent.removeMonitor(eventMonitor)
            self.eventMonitor = nil
        }
    }

    private func handleKey(_ event: NSEvent) -> Bool {
        guard event.window === window else { return false }
        // Let an active input-method composition consume arrows, Return and
        // Escape before they become panel navigation.
        guard !content.isComposingSearch else { return false }

        if event.modifierFlags.contains(.command) {
            return false
        }

        switch event.keyCode {
        case 125:
            content.moveSelection(by: 1)
            return true
        case 126:
            content.moveSelection(by: -1)
            return true
        case 36, 76:
            content.activateSelection(
                paste: event.modifierFlags.contains(.option)
            )
            return true
        case 53:
            closePanel()
            return true
        default:
            return false
        }
    }

    private func requestCopy(_ id: UUID, paste: Bool) {
        guard actionTask == nil else { return }
        actionTask = Task { [weak self] in
            guard let self else { return }
            await self.copy(id, paste: paste)
            self.actionTask = nil
        }
    }

    private func copy(_ id: UUID, paste: Bool) async {
        guard !runtime.isStopping else {
            content.showStatus("DeskFuse 正在退出，未复制。", error: true)
            return
        }
        content.showStatus(
            paste ? "正在复制并准备粘贴…" : "正在准备内容…"
        )
        do {
            // The existing runtime publication path protects the entry,
            // verifies the clipboard generation and never reads another
            // application's pasteboard provider.
            try await runtime.copy(id)
        } catch is CancellationError {
            return
        } catch AppActionError.clipboardChanged {
            content.showStatus(
                "准备内容时剪贴板发生变化，未覆盖新复制。请重试。",
                error: true
            )
            return
        } catch AppActionError.sessionUnavailable {
            content.showStatus(
                "历史库当前不可用，未复制。请重新打开 DeskFuse 后再试。",
                error: true
            )
            return
        } catch {
            runtime.recordFailure(error)
            content.showStatus(
                HistoryPresentation.recovery(error),
                error: true
            )
            return
        }

        guard !Task.isCancelled else { return }
        guard paste else {
            content.showStatus("已复制。按 Esc 关闭。")
            return
        }

        guard let target = presentedTarget else {
            content.showStatus(
                "内容已复制，但没有记录到可粘贴的原应用。请手动粘贴。",
                error: true
            )
            return
        }

        guard !Task.isCancelled else { return }
        let generation = runtime.board.changeCount
        window?.orderOut(nil)
        guard activate(target) else {
            content.showStatus("原应用已退出或身份发生变化。内容已复制，请手动粘贴。", error: true)
            restorePanel()
            return
        }

        let deadline = ContinuousClock.now.advanced(by: .milliseconds(600))
        var failure = NativeWorkflowPasteController.preflight(target)
        while failure == .targetNotFrontmost,
              ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(30))
            if Task.isCancelled {
                return
            }
            failure = NativeWorkflowPasteController.preflight(target)
        }
        if failure == nil {
            failure = NativeWorkflowPasteController.paste(
                into: target,
                expectedChangeCount: generation,
                pasteboard: runtime.board
            )
        }

        guard !Task.isCancelled else { return }
        if let failure {
            content.showStatus(
                pasteFailureMessage(failure, target: target),
                error: true
            )
            restorePanel()
            return
        }
        closePanel()
    }

    private func restorePanel() {
        window?.orderFrontRegardless()
        window?.makeKey()
        content.focusSearch()
    }

    private func activate(_ target: NativeWorkflowPasteTarget) -> Bool {
        guard let app = NSRunningApplication(
            processIdentifier: target.processIdentifier
        ), !app.isTerminated, !NativeWorkflowPasteController.isDeskFuse(target),
              app.bundleIdentifier == target.bundleIdentifier,
              let expected = target.launchDate, app.launchDate == expected else {
            return false
        }
        return app.activate(options: [])
    }

    private func pasteFailureMessage(
        _ failure: NativeWorkflowPasteFailure,
        target: NativeWorkflowPasteTarget
    ) -> String {
        switch failure {
        case .targetNotCaptured:
            return "内容已复制，但没有记录到原应用。请手动粘贴。"
        case .targetIsDeskFuse:
            return "原应用是 DeskFuse 自身，未自动粘贴。内容已复制。"
        case .targetTerminated:
            return "原应用 \(target.localizedName) 已退出。内容已复制，请手动粘贴。"
        case .targetNotFrontmost:
            return "未能把 \(target.localizedName) 切回前台。内容已复制，请手动粘贴。"
        case .accessibilityDenied:
            return "未获得辅助功能权限，未自动粘贴。内容已复制，请在原应用按 ⌘V。"
        case .clipboardChanged:
            return "复制后剪贴板又发生变化，未自动粘贴。请重新选择一条历史。"
        case .pasteboardUnavailable:
            return "剪贴板当前不可用，未自动粘贴。请重试。"
        case .eventInjectionFailed:
            return "无法向 \(target.localizedName) 发送粘贴按键。内容已复制，请手动粘贴。"
        }
    }
}
