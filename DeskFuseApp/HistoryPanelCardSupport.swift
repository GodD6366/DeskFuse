import AppKit
import DeskFuseAppSupport
import DeskFuseCore
import ImageIO
import Observation
import QuickLookUI
import SwiftUI
import UniformTypeIdentifiers
import VisionKit

// MARK: - 原生右键菜单（与 v1 ClipboardHistoryContextMenu 对齐）

/// 原生菜单在跟踪期间独立持有菜单项，避免 SwiftUI 刷新打断展开中的子菜单，
/// 同时让面板的外点击与失焦监听识别菜单会话、不在右键期间收起面板。
@MainActor
enum HistoryPanelMenuSession {
    static var isTracking = false
}

struct HistoryPanelPeerOption {
    let id: DeviceID
    let name: String
    let connected: Bool
}

struct HistoryPanelMenuContext {
    let entry: HistoryEntry
    let originDeviceName: String
    let isRemote: Bool
    let lists: [HistoryList]
    let peers: [HistoryPanelPeerOption]
    let workflowsEnabled: Bool
    let workflows: [WorkflowDefinition]
    let pasteTargetName: String?
    let showsPreview: Bool
    let onMenuWillOpen: () -> Void
    let onSelect: () -> Void
    let onCopy: () -> Void
    let onToggleFavorite: () -> Void
    let onPaste: () -> Void
    let onPastePlainText: () -> Void
    let onCopyImageText: (() -> Void)?
    let onRecognizeImageText: (() -> Void)?
    let onPrepareAI: () -> Void
    let onEditTitle: () -> Void
    let onSave: () -> Void
    let onEditContent: (NSPoint) -> Void
    let onOpenInPreview: () -> Void
    let onToggleList: (String) -> Void
    let onCreateList: () -> Void
    let onDelete: () -> Void
    let onPreview: () -> Void
    let onSendToPeer: (DeviceID) -> Void
    let onRunWorkflow: (WorkflowDefinition) -> Void
}

extension View {
    func historyPanelContextMenu(_ context: HistoryPanelMenuContext) -> some View {
        overlay {
            HistoryPanelContextMenu(context: context)
                .accessibilityHidden(true)
        }
    }
}

private struct HistoryPanelContextMenu: NSViewRepresentable {
    let context: HistoryPanelMenuContext

    func makeNSView(context: Context) -> MenuView { MenuView(configuration: self) }
    func updateNSView(_ view: MenuView, context: Context) { view.configuration = self }

    @MainActor
    final class MenuAction: NSObject {
        let action: () -> Void
        init(_ action: @escaping () -> Void) { self.action = action }
        @objc func invoke(_ sender: NSMenuItem) { action() }
    }

    @MainActor
    final class MenuView: NSView {
        var configuration: HistoryPanelContextMenu

        init(configuration: HistoryPanelContextMenu) {
            self.configuration = configuration
            super.init(frame: .zero)
        }

        required init?(coder: NSCoder) { nil }

        // 单击选中、双击粘贴与滚动全部透传给卡片自身，仅拦截右键与 Control+左键。
        override func hitTest(_ point: NSPoint) -> NSView? {
            guard let event = NSApp.currentEvent,
                  event.type == .rightMouseDown
                    || (event.type == .leftMouseDown && event.modifierFlags.contains(.control))
            else { return nil }
            return super.hitTest(point)
        }

        override func rightMouseDown(with event: NSEvent) { showMenu(event) }

        override func mouseDown(with event: NSEvent) {
            if event.modifierFlags.contains(.control) {
                showMenu(event)
            } else {
                super.mouseDown(with: event)
            }
        }

        private func showMenu(_ event: NSEvent) {
            let value = configuration.context
            let entry = value.entry
            let clickPoint = NSEvent.mouseLocation
            value.onMenuWillOpen()
            value.onSelect()

            let hasImage = HistoryMasonryLayout.hasImage(entry)
            let hasFiles = entry.formats.contains(FinderHistoryReference.format)
            let menu = NSMenu()
            menu.autoenablesItems = false
            var targets: [MenuAction] = []

            func add(
                _ title: String,
                to targetMenu: NSMenu,
                enabled: Bool = true,
                checked: Bool = false,
                key: String = "",
                modifiers: NSEvent.ModifierFlags = .command,
                action: @escaping () -> Void
            ) {
                let target = MenuAction(action)
                targets.append(target)
                let item = NSMenuItem(title: title, action: #selector(MenuAction.invoke(_:)), keyEquivalent: key)
                item.target = target
                item.isEnabled = enabled
                item.state = checked ? .on : .off
                if !key.isEmpty { item.keyEquivalentModifierMask = modifiers }
                targetMenu.addItem(item)
            }

            func submenu(_ title: String, enabled: Bool = true, build: (NSMenu) -> Void) {
                let child = NSMenu(title: title)
                child.autoenablesItems = false
                build(child)
                let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
                item.submenu = child
                item.isEnabled = enabled && child.items.contains(where: \.isEnabled)
                menu.addItem(item)
            }

            if value.isRemote {
                let status = entry.availability == .local
                    ? "来自 \(value.originDeviceName)（已获取）"
                    : "来自 \(value.originDeviceName)（使用时自动获取）"
                add(status, to: menu, enabled: false, action: {})
                menu.addItem(.separator())
            }

            if let targetName = value.pasteTargetName {
                add("粘贴至“\(targetName)”", to: menu) {
                    value.onPaste()
                }
                if !hasImage && !hasFiles && entry.formats.contains("public.utf8-plain-text") {
                    add("粘贴为纯文本", to: menu, key: "\r", modifiers: .shift) {
                        value.onPastePlainText()
                    }
                }
            }
            add("复制", to: menu, key: "c") {
                value.onCopy()
            }
            add(
                entry.favorite ? "取消收藏" : "收藏",
                to: menu,
                action: value.onToggleFavorite
            )
            if hasImage, let preview = entry.recognizedPreview, !preview.isEmpty,
               let copyImageText = value.onCopyImageText {
                add("复制图中文字", to: menu) {
                    copyImageText()
                }
            }
            menu.addItem(.separator())

            let hasTitle = !entry.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            add(hasTitle ? "编辑标题" : "添加标题", to: menu, key: "t", action: value.onEditTitle)
            if hasImage, entry.recognizedPreview == nil,
               let recognizeImageText = value.onRecognizeImageText {
                add("识别图片文字", to: menu) {
                    recognizeImageText()
                }
            }
            if !hasFiles {
                add("用 AI 整理…", to: menu, action: value.onPrepareAI)
                add(hasImage ? "保存图片" : "保存文本", to: menu, key: "s", action: value.onSave)
                add(hasImage ? "编辑图片" : "编辑文本", to: menu, key: "e") {
                    value.onEditContent(clickPoint)
                }
            }
            if hasImage {
                add("在“预览”中打开", to: menu, key: "o", action: value.onOpenInPreview)
            }

            submenu("添加到列表") { child in
                for list in value.lists {
                    let present = entry.listIDs.contains(list.id)
                    add(list.name, to: child, checked: present) {
                        value.onToggleList(list.id)
                    }
                }
                if !value.lists.isEmpty { child.addItem(.separator()) }
                add("新建列表…", to: child, action: value.onCreateList)
            }
            menu.addItem(.separator())
            add(entry.isCollectionProtected ? "删除…" : "删除", to: menu, action: value.onDelete)
            menu.addItem(.separator())

            if value.showsPreview {
                add("预览", to: menu, action: value.onPreview)
            }

            submenu("发送到设备", enabled: !hasFiles) { child in
                if value.peers.isEmpty {
                    add("请先添加一台设备", to: child, enabled: false, action: {})
                } else {
                    for peer in value.peers {
                        add(peer.name, to: child, enabled: peer.connected) {
                            value.onSendToPeer(peer.id)
                        }
                    }
                }
            }

            if value.workflowsEnabled && !hasFiles {
                submenu("使用工作流") { child in
                    let compatible = value.workflows.filter { flow in
                        guard flow.enabled else { return false }
                        switch flow.inputType {
                        case .any: return true
                        case .text: return !hasImage
                        case .image: return hasImage
                        case .files: return false
                        }
                    }
                    if compatible.isEmpty {
                        add("没有适合此内容的已启用工作流", to: child, enabled: false, action: {})
                    } else {
                        for flow in compatible {
                            add(flow.name, to: child) {
                                value.onRunWorkflow(flow)
                            }
                        }
                    }
                }
            }

            HistoryPanelMenuSession.isTracking = true
            defer { HistoryPanelMenuSession.isTracking = false }
            // macOS 27 上带 Dock 图标的普通 App 无法在其他 App 的全屏桌面弹出菜单，跟踪期间临时切为 accessory。
            let restorePolicy: NSApplication.ActivationPolicy? =
                NSApp.activationPolicy() == .regular && Self.isOverFullScreenApp(window) ? .regular : nil
            if restorePolicy != nil { NSApp.setActivationPolicy(.accessory) }
            defer { if let restorePolicy { NSApp.setActivationPolicy(restorePolicy) } }
            withExtendedLifetime(targets) {
                NSMenu.popUpContextMenu(menu, with: event, for: self)
            }
        }

        /// 前台其他 App 在面板所在屏幕上有一个铺满整屏的普通层级窗口，即视为处于其全屏桌面。
        private static func isOverFullScreenApp(_ window: NSWindow?) -> Bool {
            guard let screen = window?.screen ?? NSScreen.main,
                  let front = NSWorkspace.shared.frontmostApplication,
                  front.processIdentifier != ProcessInfo.processInfo.processIdentifier,
                  let infos = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
                    as? [[String: Any]],
                  let primaryHeight = NSScreen.screens.first?.frame.height
            else { return false }
            // CGWindow 坐标原点在主屏左上角，换算成 AppKit 坐标后与屏幕 frame 比较。
            let f = screen.frame
            let target = CGRect(x: f.minX, y: primaryHeight - f.maxY, width: f.width, height: f.height)
            return infos.contains { info in
                guard (info[kCGWindowOwnerPID as String] as? pid_t) == front.processIdentifier,
                      (info[kCGWindowLayer as String] as? Int) == 0,
                      let dict = info[kCGWindowBounds as String] as? NSDictionary,
                      let bounds = CGRect(dictionaryRepresentation: dict as CFDictionary)
                else { return false }
                return bounds.integral == target.integral
            }
        }
    }
}

// MARK: - 非激活浮窗输入弹窗（修复 macOS 14 下 .sheet 无法点击/聚焦输入框的问题）

final class HistoryPromptPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

@MainActor
private final class HistoryPromptFieldBridge {
    weak var textField: NSTextField?
}

@MainActor
@Observable
private final class HistoryPromptModel {
    var heading = ""
    var placeholder = ""
    var helperText = ""
    var confirmTitle = "保存"
    var allowEmpty = false
    var text = ""
    var initialText = ""
}

@MainActor
final class HistoryPanelInputPromptController: NSObject, NSWindowDelegate {
    static let shared = HistoryPanelInputPromptController()

    struct Configuration {
        let windowTitle: String
        let heading: String
        let placeholder: String
        let helperText: String
        let initialText: String
        let confirmTitle: String
        let allowEmpty: Bool
    }

    private let model = HistoryPromptModel()
    private let fieldBridge = HistoryPromptFieldBridge()
    private var panel: HistoryPromptPanel?
    private var hostingController: NSHostingController<HistoryPromptView>?
    private weak var parentPanel: NSWindow?
    private var confirmHandler: ((String) -> Void)?

    override init() {
        super.init()
    }

    var isVisible: Bool { panel?.isVisible == true }
    var window: NSWindow? { isVisible ? panel : nil }
    var promptPanel: NSPanel { ensurePanel() }

    func syncAppearance(_ appearance: NSAppearance?) {
        panel?.appearance = appearance
    }

    func presentTitleEditor(
        initialTitle: String,
        parentPanel: NSWindow?,
        onSave: @escaping (String) -> Void
    ) {
        let trimmed = initialTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        let config = Configuration(
            windowTitle: trimmed.isEmpty ? "添加标题" : "编辑标题",
            heading: trimmed.isEmpty ? "添加标题" : "编辑标题",
            placeholder: "标题",
            helperText: "留空并保存可移除自定义标题，不会修改剪贴板内容。",
            initialText: trimmed,
            confirmTitle: "保存",
            allowEmpty: true
        )
        present(config, parentPanel: parentPanel) { updated in
            if updated != trimmed {
                onSave(updated)
            }
        }
    }

    func presentListCreator(
        parentPanel: NSWindow?,
        onCreate: @escaping (String) -> Void
    ) {
        let config = Configuration(
            windowTitle: "新建列表",
            heading: "新建列表",
            placeholder: "列表名称",
            helperText: "创建后会把这条内容加入新列表；列表只改变分组，不会复制或删除历史内容。",
            initialText: "",
            confirmTitle: "创建",
            allowEmpty: false
        )
        present(config, parentPanel: parentPanel, onConfirm: onCreate)
    }

    func present(
        _ configuration: Configuration,
        parentPanel: NSWindow?,
        onConfirm: @escaping (String) -> Void
    ) {
        self.parentPanel = parentPanel
        self.confirmHandler = onConfirm

        model.heading = configuration.heading
        model.placeholder = configuration.placeholder
        model.helperText = configuration.helperText
        model.confirmTitle = configuration.confirmTitle
        model.allowEmpty = configuration.allowEmpty
        model.initialText = configuration.initialText
        model.text = configuration.initialText

        let panel = ensurePanel()
        panel.title = configuration.windowTitle
        panel.appearance = NSApp.appearance
        hostingController?.view.layoutSubtreeIfNeeded()
        position(panel, relativeTo: parentPanel)
        panel.orderFrontRegardless()
        panel.makeKey()
        let shouldSelectAll = !configuration.initialText.isEmpty
        focusTextField(selectAll: shouldSelectAll)
        DispatchQueue.main.async { [weak self] in
            guard let self, self.isVisible else { return }
            self.focusTextField(selectAll: shouldSelectAll)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.06) { [weak self] in
            guard let self, self.isVisible else { return }
            self.focusTextField(selectAll: shouldSelectAll)
        }
    }

    func close(restoreParent: Bool = true) {
        let parent = restoreParent ? parentPanel : nil
        parentPanel = nil
        confirmHandler = nil
        panel?.makeFirstResponder(nil)
        panel?.orderOut(nil)
        if let parent, parent.isVisible {
            parent.makeKey()
        }
    }

    func windowWillClose(_ notification: Notification) {
        let parent = parentPanel
        parentPanel = nil
        confirmHandler = nil
        panel?.makeFirstResponder(nil)
        if let parent, parent.isVisible {
            parent.makeKey()
        }
    }

    private func ensurePanel() -> HistoryPromptPanel {
        if let panel { return panel }
        let created = HistoryPromptPanel(
            contentRect: NSRect(x: 0, y: 0, width: 360, height: 176),
            styleMask: [.titled, .closable, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        created.isFloatingPanel = true
        created.hidesOnDeactivate = false
        created.isReleasedWhenClosed = false
        created.level = NSWindow.Level(rawValue: NSWindow.Level.popUpMenu.rawValue + 3)
        created.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
        created.delegate = self

        let root = HistoryPromptView(
            model: model,
            bridge: fieldBridge,
            onConfirm: { [weak self] value in
                guard let self else { return }
                let handler = self.confirmHandler
                self.close(restoreParent: true)
                handler?(value)
            },
            onCancel: { [weak self] in
                self?.close(restoreParent: true)
            }
        )
        let hosting = NSHostingController(rootView: root)
        hosting.sizingOptions = []
        created.contentViewController = hosting
        self.hostingController = hosting
        self.panel = created
        return created
    }

    private func position(_ panel: HistoryPromptPanel, relativeTo parent: NSWindow?) {
        let fittingHeight = hostingController?.view.fittingSize.height ?? 176
        let contentSize = NSSize(width: 360, height: max(168, min(260, ceil(fittingHeight))))
        let frameSize = panel.frameRect(forContentRect: NSRect(origin: .zero, size: contentSize)).size
        let screen = parent?.screen
            ?? NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) })
            ?? NSScreen.main
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1280, height: 800)
        let minX = visible.minX + 12
        let maxX = max(minX, visible.maxX - 12 - frameSize.width)
        let minY = visible.minY + 12
        let maxY = max(minY, visible.maxY - 12 - frameSize.height)

        let targetX: CGFloat
        let targetY: CGFloat
        if let parent {
            targetX = min(max(parent.frame.midX - frameSize.width / 2, minX), maxX)
            let aboveY = parent.frame.maxY + 14
            if aboveY <= maxY {
                targetY = aboveY
            } else {
                targetY = min(max(parent.frame.midY - frameSize.height / 2, minY), maxY)
            }
        } else {
            targetX = min(max(visible.midX - frameSize.width / 2, minX), maxX)
            targetY = min(max(visible.midY - frameSize.height / 2, minY), maxY)
        }
        panel.setFrame(NSRect(origin: NSPoint(x: targetX, y: targetY), size: frameSize), display: true)
    }

    private func focusTextField(selectAll: Bool) {
        guard let panel, panel.isVisible, let textField = fieldBridge.textField else { return }
        panel.makeKey()
        panel.makeFirstResponder(textField)
        if selectAll {
            textField.currentEditor()?.selectAll(nil)
        }
    }
}

private struct HistoryPromptView: View {
    @Bindable var model: HistoryPromptModel
    let bridge: HistoryPromptFieldBridge
    let onConfirm: (String) -> Void
    let onCancel: () -> Void

    private var trimmed: String { model.text.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var canSubmit: Bool { model.allowEmpty || !trimmed.isEmpty }

    var body: some View {
        VStack(alignment: .leading, spacing: DFSpace.l) {
            Text(model.heading)
                .font(DFType.pageTitle.weight(.bold))
            HistoryPromptTextField(
                text: $model.text,
                placeholder: model.placeholder,
                bridge: bridge,
                onSubmit: submit,
                onCancel: onCancel
            )
            .frame(height: 28)
            Text(model.helperText)
                .font(DFType.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button("取消", action: onCancel)
                    .keyboardShortcut(.cancelAction)
                Button(model.confirmTitle, action: submit)
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.dfPrimary)
                    .disabled(!canSubmit)
            }
        }
        .padding(DFSpace.xl)
        .frame(width: 360)
    }

    private func submit() {
        guard canSubmit else { return }
        onConfirm(trimmed)
    }
}

private final class HistoryPromptNSTextField: NSTextField {
    override var acceptsFirstResponder: Bool { true }

    override func mouseDown(with event: NSEvent) {
        if let window, !window.isKeyWindow {
            window.makeKey()
        }
        super.mouseDown(with: event)
        if window?.firstResponder !== currentEditor() {
            window?.makeFirstResponder(self)
        }
    }
}

private struct HistoryPromptTextField: NSViewRepresentable {
    @Binding var text: String
    let placeholder: String
    let bridge: HistoryPromptFieldBridge
    let onSubmit: () -> Void
    let onCancel: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(text: $text, onSubmit: onSubmit, onCancel: onCancel)
    }

    func makeNSView(context: Context) -> HistoryPromptNSTextField {
        let field = HistoryPromptNSTextField()
        field.stringValue = text
        field.placeholderString = placeholder
        field.isEditable = true
        field.isSelectable = true
        field.isBezeled = true
        field.bezelStyle = .roundedBezel
        field.focusRingType = .default
        field.usesSingleLineMode = true
        field.cell?.isScrollable = true
        field.cell?.wraps = false
        field.font = .systemFont(ofSize: 13)
        field.delegate = context.coordinator
        bridge.textField = field
        return field
    }

    func updateNSView(_ field: HistoryPromptNSTextField, context: Context) {
        context.coordinator.text = $text
        context.coordinator.onSubmit = onSubmit
        context.coordinator.onCancel = onCancel
        field.placeholderString = placeholder
        bridge.textField = field
        if field.stringValue != text, (field.currentEditor() as? NSTextView)?.hasMarkedText() != true {
            field.stringValue = text
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSTextFieldDelegate {
        var text: Binding<String>
        var onSubmit: () -> Void
        var onCancel: () -> Void

        init(text: Binding<String>, onSubmit: @escaping () -> Void, onCancel: @escaping () -> Void) {
            self.text = text
            self.onSubmit = onSubmit
            self.onCancel = onCancel
        }

        func controlTextDidChange(_ obj: Notification) {
            guard let field = obj.object as? NSTextField else { return }
            text.wrappedValue = field.stringValue
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            if textView.hasMarkedText() {
                return false
            }
            if commandSelector == #selector(NSResponder.insertNewline(_:)) {
                onSubmit()
                return true
            }
            if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
                onCancel()
                return true
            }
            return false
        }
    }
}

// MARK: - 独立文本编辑器窗口（与 v1 ClipboardContentEditorController 对齐）

@MainActor
final class HistoryPanelContentEditorController: NSObject, NSWindowDelegate {
    static let shared = HistoryPanelContentEditorController()
    private var windows: [UUID: NSWindow] = [:]

    func owns(_ window: NSWindow?) -> Bool {
        guard let window else { return false }
        return windows.values.contains { $0 === window }
    }

    func containsWindow(at point: NSPoint) -> Bool {
        windows.values.contains { $0.isVisible && $0.frame.contains(point) }
    }

    func present(
        entryID: UUID,
        title: String,
        text: String,
        rtf: Data,
        at point: NSPoint?,
        panelVisible: Bool,
        onSave: @escaping (NSAttributedString) -> Void
    ) {
        if let existing = windows[entryID] {
            existing.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        let hosting = NSHostingController(rootView: HistoryPanelContentEditorView(
            initial: Self.initialText(text, rtf: rtf),
            onSave: { attributed in
                onSave(attributed)
            },
            close: { [weak self] in
                self?.windows[entryID]?.performClose(nil)
            }
        ))
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 560, height: 400),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = title.isEmpty ? "编辑文本" : title
        window.contentViewController = hosting
        window.delegate = self
        window.minSize = NSSize(width: 480, height: 320)
        window.isReleasedWhenClosed = false
        if panelVisible {
            window.level = .popUpMenu
        }
        if let point {
            place(window, near: point)
        } else {
            window.center()
        }
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        windows[entryID] = window
    }

    private func place(_ window: NSWindow, near point: NSPoint) {
        guard let screen = NSScreen.screens.first(where: { NSMouseInRect(point, $0.frame, false) }) ?? NSScreen.main else {
            window.center()
            return
        }
        let visible = screen.visibleFrame
        var frame = window.frame
        frame.origin.x = min(max(point.x - 24, visible.minX), visible.maxX - frame.width)
        frame.origin.y = min(max(point.y + 24 - frame.height, visible.minY), visible.maxY - frame.height)
        window.setFrame(frame, display: false)
    }

    private static func initialText(_ text: String, rtf: Data) -> NSAttributedString {
        let base: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 15),
            .foregroundColor: NSColor.textColor,
        ]
        guard !rtf.isEmpty,
              let rich = NSMutableAttributedString(rtf: rtf, documentAttributes: nil),
              rich.string == text
        else { return NSAttributedString(string: text, attributes: base) }
        let range = NSRange(location: 0, length: rich.length)
        rich.removeAttribute(.backgroundColor, range: range)
        rich.addAttribute(.foregroundColor, value: NSColor.textColor, range: range)
        return rich
    }

    static func extractStyledRTF(from attributed: NSAttributedString) -> Data? {
        let range = NSRange(location: 0, length: attributed.length)
        var styled = false
        attributed.enumerateAttributes(in: range) { attrs, _, stop in
            let font = attrs[.font] as? NSFont
            let styledFont = font.map {
                !NSFontManager.shared.traits(of: $0).isDisjoint(with: [.boldFontMask, .italicFontMask])
            } ?? false
            let underlined = ((attrs[.underlineStyle] as? NSNumber)?.intValue ?? 0) != 0
            let struckThrough = ((attrs[.strikethroughStyle] as? NSNumber)?.intValue ?? 0) != 0
            if styledFont || underlined || struckThrough {
                styled = true
                stop.pointee = true
            }
        }
        return styled ? attributed.rtf(from: range) : nil
    }

    func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow else { return }
        windows = windows.filter { $0.value !== window }
    }
}

private enum HistoryPanelTextStyle {
    case bold, italic, underline, strikethrough
}

@MainActor
private final class HistoryPanelTextViewBridge {
    weak var textView: NSTextView?

    func toggle(_ style: HistoryPanelTextStyle) {
        guard let textView else { return }
        textView.window?.makeFirstResponder(textView)
        let range = textView.selectedRange
        guard range.length > 0, let storage = textView.textStorage,
              textView.shouldChangeText(in: range, replacementString: nil)
        else { return }
        storage.beginEditing()
        defer {
            storage.endEditing()
            textView.didChangeText()
        }
        switch style {
        case .bold:
            toggleTrait(.boldFontMask, in: storage, range: range, fallback: textView.font)
        case .italic:
            toggleTrait(.italicFontMask, in: storage, range: range, fallback: textView.font)
        case .underline:
            toggleLineStyle(.underlineStyle, in: storage, range: range)
        case .strikethrough:
            toggleLineStyle(.strikethroughStyle, in: storage, range: range)
        }
    }

    private func toggleTrait(_ trait: NSFontTraitMask, in storage: NSTextStorage, range: NSRange, fallback: NSFont?) {
        let font = (storage.attribute(.font, at: range.location, effectiveRange: nil) as? NSFont)
            ?? fallback
            ?? NSFont.systemFont(ofSize: 15)
        let manager = NSFontManager.shared
        let next = manager.traits(of: font).contains(trait)
            ? manager.convert(font, toNotHaveTrait: trait)
            : manager.convert(font, toHaveTrait: trait)
        storage.addAttribute(.font, value: next, range: range)
    }

    private func toggleLineStyle(_ key: NSAttributedString.Key, in storage: NSTextStorage, range: NSRange) {
        let current = (storage.attribute(key, at: range.location, effectiveRange: nil) as? NSNumber)?.intValue ?? 0
        if current == 0 {
            storage.addAttribute(key, value: NSUnderlineStyle.single.rawValue, range: range)
        } else {
            storage.removeAttribute(key, range: range)
        }
    }
}

private struct HistoryPanelContentEditorView: View {
    let onSave: (NSAttributedString) -> Void
    let close: () -> Void
    @State private var attributed: NSAttributedString
    @State private var plainOnly = false
    @State private var bridge = HistoryPanelTextViewBridge()

    init(
        initial: NSAttributedString,
        onSave: @escaping (NSAttributedString) -> Void,
        close: @escaping () -> Void
    ) {
        self.onSave = onSave
        self.close = close
        _attributed = State(initialValue: initial)
    }

    var body: some View {
        VStack(spacing: 0) {
            toolbar
            Divider()
            HistoryPanelRichTextView(text: $attributed, plainOnly: plainOnly, bridge: bridge)
                .padding(.horizontal, 18)
                .padding(.vertical, 12)
        }
        .frame(minWidth: 480, minHeight: 320)
        .background(Color(nsColor: .textBackgroundColor))
    }

    private var toolbar: some View {
        HStack(spacing: 10) {
            styleButton("B", label: "粗体") { bridge.toggle(.bold) }
                .font(DFType.body.weight(.bold))
            styleButton("I", label: "斜体") { bridge.toggle(.italic) }
                .italic()
            styleButton("U", label: "下划线") { bridge.toggle(.underline) }
                .underline()
            styleButton("S", label: "删除线") { bridge.toggle(.strikethrough) }
                .strikethrough()
            Spacer(minLength: 8)
            Button(plainOnly ? "使用富文本" : "使用纯文本") {
                plainOnly.toggle()
                if plainOnly {
                    attributed = NSAttributedString(string: attributed.string, attributes: [
                        .font: NSFont.systemFont(ofSize: 15),
                        .foregroundColor: NSColor.textColor,
                    ])
                }
            }
            Button("保存") {
                onSave(attributed)
                close()
            }
            .keyboardShortcut(.defaultAction)
            .buttonStyle(.dfPrimary)
        }
        .controlSize(.regular)
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    private func styleButton(_ title: String, label: String, action: @escaping () -> Void) -> some View {
        Button(title, action: action)
            .buttonStyle(.bordered)
            .frame(minWidth: 28)
            .accessibilityLabel(label)
    }
}

private struct HistoryPanelRichTextView: NSViewRepresentable {
    @Binding var text: NSAttributedString
    var plainOnly: Bool
    var bridge: HistoryPanelTextViewBridge

    func makeCoordinator() -> Coordinator { Coordinator(text: $text) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        let view = NSTextView()
        view.delegate = context.coordinator
        view.isRichText = !plainOnly
        view.allowsUndo = true
        view.usesFindBar = true
        view.isAutomaticQuoteSubstitutionEnabled = false
        view.font = .systemFont(ofSize: 15)
        view.textContainerInset = NSSize(width: 4, height: 8)
        view.minSize = NSSize(width: 0, height: 0)
        view.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        view.isVerticallyResizable = true
        view.isHorizontallyResizable = false
        view.textContainer?.widthTracksTextView = true
        view.drawsBackground = false
        view.textStorage?.setAttributedString(text)
        scroll.documentView = view
        bridge.textView = view
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let view = scroll.documentView as? NSTextView else { return }
        view.isRichText = !plainOnly
        bridge.textView = view
        if view.attributedString() != text {
            view.textStorage?.setAttributedString(text)
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        var text: Binding<NSAttributedString>
        init(text: Binding<NSAttributedString>) { self.text = text }
        func textDidChange(_ notification: Notification) {
            guard let view = notification.object as? NSTextView else { return }
            text.wrappedValue = view.attributedString()
        }
    }
}

// MARK: - 卡片预览气泡与代码语法高亮（与 v1 ClipboardQuickLookController / ClipboardCodePreview 对齐）

extension NSView {
    var historyPreviewVisibleRect: NSRect { visibleRect.intersection(bounds) }
}

@MainActor
final class HistoryPanelQuickLookAnchor {
    weak var view: NSView?
}

struct HistoryPanelQuickLookAnchorView: NSViewRepresentable {
    let anchor: HistoryPanelQuickLookAnchor
    let entryID: UUID

    func makeNSView(context: Context) -> HistoryPanelQuickLookAnchorNSView {
        let view = HistoryPanelQuickLookAnchorNSView()
        view.anchor = anchor
        view.entryID = entryID
        anchor.view = view
        return view
    }

    func updateNSView(_ view: HistoryPanelQuickLookAnchorNSView, context: Context) {
        view.anchor = anchor
        view.entryID = entryID
        anchor.view = view
    }

    static func dismantleNSView(_ view: HistoryPanelQuickLookAnchorNSView, coordinator: Void) {
        if view.anchor?.view === view { view.anchor?.view = nil }
    }
}

@MainActor
final class HistoryPanelQuickLookAnchorNSView: NSView {
    weak var anchor: HistoryPanelQuickLookAnchor?
    var entryID: UUID?
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

struct HistoryPanelCodeDocument {
    let language: String
    let text: String

    static func detect(_ source: String) -> Self? {
        let sample = String(source.prefix(50_000)).trimmingCharacters(in: .whitespacesAndNewlines)
        if sample.hasPrefix("```"), let newline = source.firstIndex(of: "\n"),
           let closing = source.range(of: "```", options: .backwards), closing.lowerBound > newline {
            let label = source[..<newline].trimmingCharacters(in: .whitespacesAndNewlines)
                .replacingOccurrences(of: "```", with: "")
            return Self(language: label.isEmpty ? "代码" : label.uppercased(),
                        text: String(source[source.index(after: newline)..<closing.lowerBound]))
        }
        if sample.hasPrefix("{") || sample.hasPrefix("[") {
            if source.utf8.count <= 200_000,
               let value = try? JSONSerialization.jsonObject(with: Data(source.utf8)),
               let data = try? JSONSerialization.data(withJSONObject: value, options: [.prettyPrinted, .withoutEscapingSlashes]),
               let formatted = String(data: data, encoding: .utf8) {
                return Self(language: "JSON", text: formatted)
            }
            if sample.range(of: #"[\{,]\s*"[^"\n]+"\s*:"#, options: .regularExpression) != nil {
                return Self(language: "JSON", text: source)
            }
        }
        let signatures: [(String, String)] = [
            ("Python", #"(?m)^\s*(?:def\s+\w+\([^\n]*\)\s*(?:->[^\n]+)?:|from\s+[\w.]+\s+import\s+\w+|class\s+\w+(?:\([^\n]*\))?:)"#),
            ("Swift", #"(?m)^\s*(?:func\s+\w+\(|(?:struct|enum|class)\s+\w+[^\n]*\{|import\s+(?:SwiftUI|AppKit|Foundation)\b)"#),
            ("JavaScript / TypeScript", #"(?m)^\s*(?:(?:export\s+)?(?:async\s+)?function\s+\w+\(|(?:const|let|var)\s+\w+\s*=|import\s+.+\s+from\s+['"])"#),
            ("Rust", #"(?m)^\s*(?:(?:pub\s+)?(?:async\s+)?fn\s+\w+\(|use\s+\w+::|impl\s+\w+[^\n]*\{)"#),
            ("SQL", #"(?is)^\s*(?:SELECT\s+.+\s+FROM\s+|INSERT\s+INTO\s+|CREATE\s+TABLE\s+|UPDATE\s+\w+\s+SET\s+)"#),
            ("HTML / XML", #"(?is)^\s*(?:<!DOCTYPE\s+html|<\?xml|<(?:html|div|span|body|svg)\b[^>]*>)"#),
            ("代码", #"(?m)^\s*(?:#include\s*[<"]|(?:public|private|protected)\s+(?:static\s+)?(?:class|void|int|string)\s+\w+|#!/(?:usr/)?bin/)"#),
        ]
        for (language, pattern) in signatures where sample.range(of: pattern, options: .regularExpression) != nil {
            return Self(language: language, text: source)
        }
        return nil
    }

    var highlighted: AttributedString {
        var result = AttributedString(text)
        let sample = String(text.prefix(50_000))
        let pattern = #"("(?:\\.|[^"\\])*"|'(?:\\.|[^'\\])*')|(//[^\n]*|/\*[\s\S]*?\*/|(?m:^\s*#[^\n]*))|\b(true|false|null|nil|None|True|False|const|let|var|func|fn|def|class|struct|enum|import|from|return|if|else|for|while|async|await|try|throw|pub|use|SELECT|FROM|WHERE|INSERT|INTO)\b|\b(\d+(?:\.\d+)?(?:[eE][+-]?\d+)?)\b"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return result }
        for match in regex.matches(in: sample, range: NSRange(sample.startIndex..., in: sample)) {
            guard let range = Range(match.range, in: text),
                  let lower = AttributedString.Index(range.lowerBound, within: result),
                  let upper = AttributedString.Index(range.upperBound, within: result) else { continue }
            let color: Color = match.range(at: 1).location != NSNotFound ? DFPalette.success
                : match.range(at: 2).location != NSNotFound ? Color.secondary
                : match.range(at: 3).location != NSNotFound ? DFPalette.accent : DFPalette.warning
            result[lower..<upper].foregroundColor = color
        }
        return result
    }
}

private struct HistoryPanelCodePreview: View {
    let document: HistoryPanelCodeDocument

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Label(document.language, systemImage: "chevron.left.forwardslash.chevron.right")
                .font(DFType.detail.weight(.medium))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
            Divider()
            ScrollView([.horizontal, .vertical]) {
                Text(document.highlighted)
                    .font(DFType.mono)
                    .lineSpacing(4)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: true, vertical: true)
                    .padding(18)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .background(Color(nsColor: .textBackgroundColor))
    }
}

@MainActor
@Observable
private final class HistoryPanelQuickLookBubbleModel {
    var text: String?
    var image: NSImage?
}

@MainActor
final class HistoryPanelQuickLookBubbleController: NSObject, NSPopoverDelegate {
    static let shared = HistoryPanelQuickLookBubbleController()
    @ObservationIgnored private let model = HistoryPanelQuickLookBubbleModel()
    @ObservationIgnored private var popover: NSPopover?
    @ObservationIgnored private var hosting: NSHostingController<BubbleHost>?
    @ObservationIgnored private var dismissHandler: (() -> Void)?
    @ObservationIgnored private var navigateHandler: ((UInt16) -> Void)?
    @ObservationIgnored private var keyMonitor: Any?
    @ObservationIgnored private var lockedSize = false
    @ObservationIgnored private var closeRequested = false
    @ObservationIgnored private weak var positioningView: NSView?
    private var presented = false
    private var presentedEntryID: UUID?

    var window: NSWindow? {
        guard presented else { return nil }
        return popover?.contentViewController?.view.window
    }

    var isShown: Bool { presented && popover?.isShown == true }

    func isAnchored(to view: NSView) -> Bool { isShown && positioningView === view }

    func syncAppearance(_ appearance: NSAppearance?) {
        popover?.appearance = appearance
    }

    func present(
        entryID: UUID,
        from anchor: NSView,
        preferredEdge: NSRectEdge = .minX,
        lockSize: Bool = true,
        navigate: ((UInt16) -> Void)? = nil,
        dismiss: @escaping () -> Void
    ) {
        guard let parent = anchor.window, let container = parent.contentView else { return }
        dismissHandler = dismiss
        navigateHandler = navigate

        let popover: NSPopover
        if let existing = self.popover {
            popover = existing
        } else {
            let hosting = NSHostingController(rootView: BubbleHost(model: model))
            hosting.sizingOptions = []
            let created = NSPopover()
            created.behavior = .applicationDefined
            created.animates = false
            created.delegate = self
            created.contentViewController = hosting
            self.hosting = hosting
            self.popover = created
            popover = created
        }

        guard Self.displayable(text: model.text, image: model.image) else { return }
        let switchingAnchor = presentedEntryID != entryID || positioningView !== anchor || !popover.isShown
        if switchingAnchor { lockedSize = false }
        if !lockedSize {
            applyContentSize(preferredContentSize(text: model.text, image: model.image), to: popover)
            lockedSize = lockSize
        }
        positioningView = anchor
        presentedEntryID = entryID
        presented = true
        popover.appearance = NSApp.appearance
        if !popover.isShown {
            let parentWasKey = parent.isKeyWindow
            let rect = anchor.convert(anchor.historyPreviewVisibleRect, to: container)
            popover.show(relativeTo: rect, of: container, preferredEdge: preferredEdge)
            if parentWasKey { parent.makeKey() }
        }
        refreshPosition()
        installKeyMonitor()
    }

    func refreshPosition() {
        guard let popover, popover.isShown, let anchor = positioningView,
              let container = anchor.window?.contentView, !anchor.historyPreviewVisibleRect.isEmpty else { return }
        popover.positioningRect = anchor.convert(anchor.historyPreviewVisibleRect, to: container)
    }

    func update(text: String?, image: NSImage?) {
        guard Self.displayable(text: text, image: image) else { return }
        model.text = text
        model.image = image
        guard let popover, presented, !lockedSize else { return }
        applyContentSize(preferredContentSize(text: text, image: image), to: popover)
        lockedSize = true
    }

    private func applyContentSize(_ size: NSSize, to popover: NSPopover) {
        popover.contentSize = size
        hosting?.view.frame.size = size
    }

    func close() {
        guard presented || popover?.isShown == true else { return }
        relinquish()
        hidePopover()
        clearModel()
    }

    func popoverShouldClose(_ popover: NSPopover) -> Bool { closeRequested }

    private func hidePopover() {
        guard let popover else { return }
        closeRequested = true
        popover.close()
        closeRequested = false
    }

    func popoverDidClose(_ notification: Notification) {
        guard presented else { return }
        let dismiss = dismissHandler
        relinquish()
        clearModel()
        dismiss?()
    }

    private func relinquish() {
        presented = false
        lockedSize = false
        positioningView = nil
        presentedEntryID = nil
        dismissHandler = nil
        navigateHandler = nil
        removeKeyMonitor()
    }

    private func clearModel() {
        model.text = nil
        model.image = nil
    }

    private static func displayable(text: String?, image: NSImage?) -> Bool {
        if image != nil { return true }
        if let text, !text.isEmpty { return true }
        return false
    }

    private func dismissAndNotify() {
        guard presented else { return }
        let dismiss = dismissHandler
        relinquish()
        hidePopover()
        clearModel()
        dismiss?()
    }

    private func installKeyMonitor() {
        guard keyMonitor == nil else { return }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            let handled: Bool = MainActor.assumeIsolated {
                guard let self, self.presented, event.window === self.window else { return false }
                switch event.keyCode {
                case 49:
                    if let navigate = self.navigateHandler { navigate(event.keyCode) } else { self.dismissAndNotify() }
                    return true
                case 53:
                    self.dismissAndNotify()
                    return true
                case 123, 124, 125, 126:
                    guard let navigate = self.navigateHandler,
                          event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty
                    else { return false }
                    navigate(event.keyCode)
                    return true
                default:
                    return false
                }
            }
            return handled ? nil : event
        }
    }

    private func removeKeyMonitor() {
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
    }

    private func preferredContentSize(text: String?, image: NSImage?) -> NSSize {
        if let image {
            let sourceWidth = max(image.size.width, 1)
            let sourceHeight = max(image.size.height, 1)
            let scale = min(1, 696 / sourceWidth, 536 / sourceHeight)
            let width = min(720, max(300, sourceWidth * scale + 24))
            let height = min(560, max(220, sourceHeight * scale + 24))
            return NSSize(width: width, height: height)
        }
        if let text, !text.isEmpty {
            let measuredText = String(text.prefix(4_000))
            if HistoryPanelCodeDocument.detect(text) != nil { return NSSize(width: 640, height: 480) }
            let font = NSFont.systemFont(ofSize: 16)
            let naturalWidth = (measuredText as NSString).size(withAttributes: [.font: font]).width + 36
            let width = min(600, max(360, naturalWidth))
            let bounds = (measuredText as NSString).boundingRect(
                with: NSSize(width: width - 36, height: CGFloat.greatestFiniteMagnitude),
                options: [.usesLineFragmentOrigin, .usesFontLeading],
                attributes: [.font: font]
            )
            return NSSize(width: width, height: min(460, max(160, ceil(bounds.height) * 1.2 + 40)))
        }
        return NSSize(width: 220, height: 104)
    }

    private struct BubbleHost: View {
        @Bindable var model: HistoryPanelQuickLookBubbleModel

        var body: some View {
            Group {
                if let image = model.image {
                    Image(nsImage: image)
                        .resizable()
                        .scaledToFit()
                        .padding(12)
                } else if let text = model.text, !text.isEmpty {
                    if let document = HistoryPanelCodeDocument.detect(text) {
                        HistoryPanelCodePreview(document: document)
                    } else {
                        ScrollView {
                            Text(text)
                                .font(DFType.title)
                                .lineSpacing(3)
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.horizontal, 18)
                                .padding(.vertical, 14)
                        }
                    }
                } else {
                    Color.clear
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(nsColor: .windowBackgroundColor))
        }
    }
}

// MARK: - 空格键系统快速查看（与 v1 ClipboardSystemQuickLook 对齐）

private final class HistoryPanelQLItem: NSObject, QLPreviewItem {
    let previewItemURL: URL?
    let previewItemTitle: String?

    init(url: URL, title: String) {
        previewItemURL = url
        previewItemTitle = title
    }
}

@MainActor
private enum HistoryPreviewLayout {
    static func fit(_ image: NSImage, in window: NSWindow, footer: CGFloat = 0) {
        guard let screen = window.screen ?? NSScreen.main, image.size.width > 0, image.size.height > 0 else { return }
        let area = screen.visibleFrame
        let bounds = area.insetBy(dx: round(area.width * 0.06), dy: round(area.height * 0.06))
        let available = window.contentRect(forFrameRect: bounds).size
        let scale = min(available.width / image.size.width, (available.height - footer) / image.size.height)
        let size = NSSize(width: round(image.size.width * scale), height: round(image.size.height * scale) + footer)
        var frame = window.frameRect(forContentRect: NSRect(origin: .zero, size: size))
        frame.origin = NSPoint(x: round(area.midX - frame.width / 2), y: round(area.midY - frame.height / 2))
        window.setFrame(frame, display: true)
    }

    static func image(at url: URL) -> NSImage? {
        guard UTType(filenameExtension: url.pathExtension)?.conforms(to: .image) == true else { return nil }
        return NSImage(contentsOf: url)
    }

    static func position(_ window: NSWindow, on preferredScreen: NSScreen?) {
        let screen = preferredScreen ?? NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main
        guard let area = screen?.visibleFrame else { return }
        let frame = area.insetBy(dx: round(area.width * 0.06), dy: round(area.height * 0.06))
        window.setFrame(frame, display: false)
    }
}

@MainActor
final class HistoryPanelSystemQuickLook: NSObject, NSWindowDelegate {
    static let shared = HistoryPanelSystemQuickLook()

    private enum PreviewPayload {
        case staged(NativeHistoryExportArtifact)
        case localFiles([URL], title: String)

        var itemCount: Int {
            switch self {
            case .staged: 1
            case .localFiles(let urls, _): urls.count
            }
        }

        var stagedToken: UUID? {
            if case .staged(let artifact) = self { return artifact.token }
            return nil
        }

        func item(at index: Int) -> HistoryPanelQLItem? {
            switch self {
            case .staged(let artifact):
                guard index == 0 else { return nil }
                return HistoryPanelQLItem(url: artifact.url, title: artifact.title)
            case .localFiles(let urls, let title):
                guard urls.indices.contains(index) else { return nil }
                let url = urls[index]
                let itemTitle = urls.count == 1 ? title : url.lastPathComponent
                return HistoryPanelQLItem(url: url, title: itemTitle)
            }
        }
    }

    private let staging = NativeHistoryExportStaging()
    private var currentPayload: PreviewPayload?
    private var currentItems: [HistoryPanelQLItem] = []
    private var currentEntryID: UUID?
    private var panel: NSPanel?
    private var fileIndex = 0
    private var requestToken: UUID?
    private weak var previewRuntime: AppRuntime?
    private weak var copyAccessory: HistoryPreviewCopyAccessory?
    var isVisible: Bool { panel?.isVisible == true }
    var window: NSWindow? { isVisible ? panel : nil }

    func toggle(entry: HistoryEntry, runtime: AppRuntime, onError: @escaping @MainActor (String) -> Void) {
        if currentEntryID == entry.id {
            close()
        } else {
            show(entry: entry, runtime: runtime, onError: onError)
        }
    }

    func follow(entry: HistoryEntry, runtime: AppRuntime, onError: @escaping @MainActor (String) -> Void) {
        guard currentEntryID != nil, currentEntryID != entry.id else { return }
        show(entry: entry, runtime: runtime, onError: onError)
    }

    @discardableResult
    func close() -> Bool {
        let wasOpen = currentEntryID != nil
        if let panel { panel.close() } else { reset() }
        return wasOpen
    }

    private func reset() {
        panel = nil
        currentEntryID = nil
        requestToken = nil
        releasePayload()
    }

    private func releasePayload() {
        let oldToken = currentPayload?.stagedToken
        currentPayload = nil
        currentItems = []
        if let oldToken {
            Task { await staging.remove(oldToken) }
        }
    }

    func show(entry: HistoryEntry, runtime: AppRuntime, format: NativeHistoryExportFormat? = nil, onError: @escaping @MainActor (String) -> Void) {
        previewRuntime = runtime
        currentEntryID = entry.id
        let token = UUID()
        requestToken = token
        Task { @MainActor in
            do {
                let payload = try await preparePreview(entry: entry, runtime: runtime, format: format)
                guard requestToken == token else {
                    if let stagedToken = payload.stagedToken {
                        await staging.remove(stagedToken)
                    }
                    return
                }
                let previousToken = currentPayload?.stagedToken
                currentPayload = payload
                currentItems = (0..<payload.itemCount).compactMap { payload.item(at: $0) }
                present()
                if let previousToken, previousToken != payload.stagedToken {
                    await staging.remove(previousToken)
                }
            } catch {
                guard requestToken == token else { return }
                close()
                onError(HistoryPresentation.recovery(error))
            }
        }
    }

    private func preparePreview(entry: HistoryEntry, runtime: AppRuntime, format requested: NativeHistoryExportFormat?) async throws -> PreviewPayload {
        guard let session = runtime.session else { throw AppActionError.sessionUnavailable }
        let custom = entry.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let title = custom.isEmpty ? HistoryMasonryLayout.panelClipboardTitle(entry) : custom
        if entry.formats.contains(FinderHistoryReference.format) {
            if case .local(let urls) = try await session.fileReference(entry.id) {
                let existing = urls.filter { FileManager.default.fileExists(atPath: $0.path) }
                if !existing.isEmpty {
                    return .localFiles(existing, title: title)
                }
            }
            throw NativeHistoryExportError.unsupportedFormat
        }
        let preferredOrder: [NativeHistoryExportFormat] = [.png, .tiff, .rtf, .plainText, .html]
        guard let format = requested ?? preferredOrder.first(where: { entry.formats.contains($0.uti) }) else {
            throw NativeHistoryExportError.unsupportedFormat
        }
        let bytes: Data
        do {
            bytes = try await session.previewBytes(entry.id, format: format)
        } catch let original as HistoryError where original == .referenceOnly || original == .missingBlob {
            guard let devices = runtime.devices, await devices.fetchClipboard(historyID: entry.id) == true else {
                throw original
            }
            bytes = try await session.previewBytes(entry.id, format: format)
        }
        let artifact = try await staging.stage(bytes, format: format, historyID: entry.id, title: title)
        return .staged(artifact)
    }

    /// A separate owner can preview a local file without exporting it through clipboard history.
    func showLocalFile(_ url: URL, in window: NSPanel, on screen: NSScreen?, runtime: AppRuntime) {
        close()
        previewRuntime = runtime
        currentEntryID = UUID()
        currentItems = [HistoryPanelQLItem(url: url, title: url.lastPathComponent)]
        window.delegate = self
        window.isReleasedWhenClosed = false
        HistoryPreviewLayout.position(window, on: screen)
        panel = window
        present()
    }

    private func present() {
        guard let item = currentItems.first else { return }
        if panel == nil {
            let frame = NSRect.zero
            let window = NSPanel(contentRect: frame, styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.delegate = self
            HistoryPreviewLayout.position(window, on: NSApp.mainWindow?.screen)
            panel = window
        }
        fileIndex = 0
        display(item)
        if panel?.isVisible != true { panel?.makeKeyAndOrderFront(nil) }
    }

    func moveFile(by offset: Int) -> Bool {
        guard currentItems.count > 1 else { return false }
        fileIndex = min(max(fileIndex + offset, 0), currentItems.count - 1)
        display(currentItems[fileIndex])
        return true
    }

    private func display(_ item: HistoryPanelQLItem) {
        guard let panel else { return }
        if let copyAccessory, let index = panel.titlebarAccessoryViewControllers.firstIndex(of: copyAccessory) {
            panel.removeTitlebarAccessoryViewController(at: index)
        }
        copyAccessory = nil
        if let url = item.previewItemURL, let image = HistoryPreviewLayout.image(at: url), let id = currentEntryID {
            (panel.contentView as? QLPreviewView)?.close()
            let accessory = HistoryPreviewCopyAccessory { [weak previewRuntime] text in
                try? previewRuntime?.copyRecognizedText(text)
            }
            copyAccessory = accessory
            panel.addTitlebarAccessoryViewController(accessory)
            let host = NSHostingView(rootView: HistoryPanelQuickPreviewController.LiveTextImageView(
                image: image, entryID: id, onAnalyzingChange: { _ in },
                onTranscript: { [weak accessory] text in accessory?.transcript = text }
            ))
            host.sizingOptions = []
            panel.contentView = host
            HistoryPreviewLayout.fit(image, in: panel)
        } else {
            let view: QLPreviewView
            if let existing = panel.contentView as? QLPreviewView { view = existing } else {
                view = QLPreviewView(frame: .zero, style: .normal) ?? QLPreviewView()
                view.autostarts = true
                panel.contentView = view
                HistoryPreviewLayout.position(panel, on: panel.screen)
            }
            view.previewItem = item
        }
        let title = item.previewItemTitle ?? "快速查看"
        panel.title = currentItems.count > 1 ? "\(title)  (\(fileIndex + 1)/\(currentItems.count))" : title
    }

    func windowWillClose(_ notification: Notification) { reset() }
}

// MARK: - 悬浮窗空格预览面板（全屏空间兼容 + 永不掉空 + 苹果原生 VisionKit 实况文本 OCR）

private final class HistoryPreviewCopyAccessory: NSTitlebarAccessoryViewController {
    private let copy: (String) -> Void
    var transcript = "" { didSet { isHidden = transcript.isEmpty } }

    init(copy: @escaping (String) -> Void) {
        self.copy = copy
        super.init(nibName: nil, bundle: nil)
        let button = NSButton(title: "复制全部文字", target: self, action: #selector(copyText))
        button.bezelStyle = .rounded
        button.sizeToFit()
        view = button
        layoutAttribute = .right
        isHidden = true
    }

    required init?(coder: NSCoder) { nil }
    @objc private func copyText() { copy(transcript) }
}

private final class HistoryQuickPreviewPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

@MainActor
@Observable
private final class HistoryPanelQuickPreviewModel {
    enum Content {
        case loading
        case image(NSImage, id: UUID, pixelSize: String)
        case text(String)
        case code(HistoryPanelCodeDocument)
        case file(URL, title: String)
        case unavailable(String)
    }

    var title = ""
    var content: Content = .loading
    var recognizedTranscript = ""
    var liveTextSupported = ImageAnalyzer.isSupported
    var liveTextAnalyzing = false
}

@MainActor
final class HistoryPanelQuickPreviewController: NSObject, NSWindowDelegate {
    static let shared = HistoryPanelQuickPreviewController()

    private let model = HistoryPanelQuickPreviewModel()
    private var panel: HistoryQuickPreviewPanel?
    private var hostingController: NSHostingController<PreviewRootView>?
    private var currentEntryID: UUID?
    private var loadTask: Task<Void, Never>?
    private var keyMonitor: Any?
    private var navigateHandler: ((UInt16) -> Void)?
    private var pasteHandler: (() -> Void)?
    private var copyTranscriptHandler: ((String) -> Void)?

    var isVisible: Bool { panel?.isVisible == true }
    var window: NSWindow? { isVisible ? panel : nil }

    func toggle(
        entry: HistoryEntry,
        runtime: AppRuntime,
        isDockMode: Bool,
        navigate: @escaping (UInt16) -> Void,
        onPaste: @escaping () -> Void,
        onError: @escaping @MainActor (String) -> Void
    ) {
        if isVisible, currentEntryID == entry.id {
            close()
        } else {
            show(
                entry: entry,
                runtime: runtime,
                isDockMode: isDockMode,
                navigate: navigate,
                onPaste: onPaste,
                onError: onError
            )
        }
    }

    func follow(
        entry: HistoryEntry,
        runtime: AppRuntime,
        isDockMode: Bool,
        navigate: @escaping (UInt16) -> Void,
        onPaste: @escaping () -> Void,
        onError: @escaping @MainActor (String) -> Void
    ) {
        guard isVisible, currentEntryID != entry.id else { return }
        show(
            entry: entry,
            runtime: runtime,
            isDockMode: isDockMode,
            navigate: navigate,
            onPaste: onPaste,
            onError: onError
        )
    }

    @discardableResult
    func close() -> Bool {
        let wasOpen = isVisible || currentEntryID != nil
        loadTask?.cancel()
        loadTask = nil
        currentEntryID = nil
        removeKeyMonitor()
        navigateHandler = nil
        pasteHandler = nil
        copyTranscriptHandler = nil
        panel?.orderOut(nil)
        return wasOpen
    }

    private func show(
        entry: HistoryEntry,
        runtime: AppRuntime,
        isDockMode: Bool,
        navigate: @escaping (UInt16) -> Void,
        onPaste: @escaping () -> Void,
        onError: @escaping @MainActor (String) -> Void
    ) {
        loadTask?.cancel()
        currentEntryID = entry.id
        navigateHandler = navigate
        pasteHandler = onPaste
        copyTranscriptHandler = { [weak runtime] text in
            guard let runtime, !text.isEmpty else { return }
            try? runtime.copyRecognizedText(text)
        }

        let custom = entry.title.trimmingCharacters(in: .whitespacesAndNewlines)
        model.title = custom.isEmpty ? HistoryMasonryLayout.panelClipboardTitle(entry) : custom
        model.recognizedTranscript = ""
        model.liveTextAnalyzing = false

        // 本地图片先用缩略图瞬时呈现，避免打开瞬间闪空；文本直接先显预览。
        if HistoryMasonryLayout.hasImage(entry),
           let cached = HistoryThumbnailCache.shared.cached(entry.id, maxPixelSize: 480)
            ?? HistoryThumbnailCache.shared.cached(entry.id, maxPixelSize: 320) {
            model.content = .image(cached, id: entry.id, pixelSize: Self.pixelSizeLabel(for: cached))
        } else if !entry.formats.contains(FinderHistoryReference.format),
                  !entry.preview.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            if let doc = HistoryPanelCodeDocument.detect(entry.preview) {
                model.content = .code(doc)
            } else {
                model.content = .text(entry.preview)
            }
        } else {
            model.content = .loading
        }

        presentPanel(isDockMode: isDockMode)
        installKeyMonitor()

        let targetID = entry.id
        loadTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                try await self.loadFullContent(entry: entry, runtime: runtime)
            } catch is CancellationError {
            } catch {
                guard self.currentEntryID == targetID else { return }
                let message = HistoryPresentation.recovery(error)
                self.model.content = .unavailable(message)
                onError(message)
            }
        }
    }

    private func loadFullContent(entry: HistoryEntry, runtime: AppRuntime) async throws {
        guard let session = runtime.session else { throw AppActionError.sessionUnavailable }
        let targetID = entry.id

        if entry.formats.contains(FinderHistoryReference.format) {
            if case .local(let urls) = try await session.fileReference(entry.id),
               let first = urls.first(where: { FileManager.default.fileExists(atPath: $0.path) }) {
                guard !Task.isCancelled, currentEntryID == targetID else { return }
                if let image = HistoryPreviewLayout.image(at: first) {
                    showImage(image, id: targetID)
                } else {
                    model.content = .file(first, title: first.lastPathComponent)
                }
                return
            }
            guard !Task.isCancelled, currentEntryID == targetID else { return }
            model.content = .unavailable("原文件已移动或不在本机")
            return
        }

        let materialized: MaterializedClipboard
        do {
            materialized = try await session.publication(entry.id)
        } catch let original as HistoryError where original == .referenceOnly || original == .missingBlob {
            guard let devices = runtime.devices, await devices.fetchClipboard(historyID: entry.id) == true else {
                throw original
            }
            materialized = try await session.publication(entry.id)
        }
        guard !Task.isCancelled, currentEntryID == targetID else { return }

        if let data = materialized.bytes["public.png"] ?? materialized.bytes["public.tiff"],
           let image = NSImage(data: data) {
            showImage(image, id: entry.id)
            return
        }

        if let textData = materialized.bytes["public.utf8-plain-text"],
           let text = String(data: textData, encoding: .utf8),
           !text.isEmpty {
            if let doc = HistoryPanelCodeDocument.detect(text) {
                model.content = .code(doc)
            } else {
                model.content = .text(text)
            }
            return
        }

        if let rtfData = materialized.bytes["public.rtf"],
           let attributed = NSAttributedString(rtf: rtfData, documentAttributes: nil),
           !attributed.string.isEmpty {
            model.content = .text(attributed.string)
            return
        }

        model.content = .unavailable("此剪贴板格式暂不支持预览")
    }

    private func showImage(_ image: NSImage, id: UUID) {
        model.content = .image(image, id: id, pixelSize: Self.pixelSizeLabel(for: image))
        if let panel { HistoryPreviewLayout.fit(image, in: panel, footer: 44) }
    }

    private func presentPanel(isDockMode: Bool) {
        let panel: HistoryQuickPreviewPanel
        if let existing = self.panel {
            panel = existing
        } else {
            let created = HistoryQuickPreviewPanel(
                contentRect: NSRect(x: 0, y: 0, width: 720, height: 540),
                styleMask: [.titled, .closable, .resizable, .nonactivatingPanel],
                backing: .buffered,
                defer: false
            )
            created.titleVisibility = .visible
            created.isFloatingPanel = true
            created.isMovableByWindowBackground = true
            created.level = NSWindow.Level(rawValue: NSWindow.Level.popUpMenu.rawValue + 2)
            created.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
            created.hidesOnDeactivate = false
            created.isReleasedWhenClosed = false
            created.minSize = NSSize(width: 420, height: 300)
            created.delegate = self

            let root = PreviewRootView(
                model: model,
                onCopyTranscript: { [weak self] text in
                    self?.copyTranscriptHandler?(text)
                },
                onPaste: { [weak self] in
                    self?.pasteHandler?()
                },
                onClose: { [weak self] in
                    self?.close()
                }
            )
            let hosting = NSHostingController(rootView: root)
            hosting.sizingOptions = []
            created.contentViewController = hosting
            self.hostingController = hosting
            self.panel = created
            panel = created
        }

        panel.title = model.title
        panel.appearance = NSApp.appearance
        panel.level = NSWindow.Level(rawValue: NSWindow.Level.popUpMenu.rawValue + 2)
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]

        if !panel.isVisible {
            HistoryPreviewLayout.position(panel, on: nil)
            panel.orderFrontRegardless()
        }
    }

    private func installKeyMonitor() {
        guard keyMonitor == nil else { return }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            let handled: Bool = MainActor.assumeIsolated {
                guard let self, self.isVisible, event.window === self.panel else { return false }
                let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
                guard modifiers.isEmpty else { return false }
                switch event.keyCode {
                case 49, 53: // Space / Esc
                    self.close()
                    return true
                case 36, 76: // Return
                    self.pasteHandler?()
                    return true
                case 123, 124, 125, 126: // Arrow keys follow selection
                    self.navigateHandler?(event.keyCode)
                    return true
                default:
                    return false
                }
            }
            return handled ? nil : event
        }
    }

    private func removeKeyMonitor() {
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
    }

    func windowWillClose(_ notification: Notification) {
        loadTask?.cancel()
        loadTask = nil
        currentEntryID = nil
        removeKeyMonitor()
    }

    private static func pixelSizeLabel(for image: NSImage) -> String {
        if let rep = image.representations.first, rep.pixelsWide > 0, rep.pixelsHigh > 0 {
            return "\(rep.pixelsWide) × \(rep.pixelsHigh)"
        }
        return "\(Int(image.size.width)) × \(Int(image.size.height))"
    }

    // MARK: - 预览内容视图

    private struct PreviewRootView: View {
        @Bindable var model: HistoryPanelQuickPreviewModel
        let onCopyTranscript: (String) -> Void
        let onPaste: () -> Void
        let onClose: () -> Void
        @Environment(\.colorScheme) private var scheme
        @State private var copiedToast = false

        var body: some View {
            VStack(spacing: 0) {
                contentBody
                    .frame(maxWidth: .infinity, maxHeight: .infinity)

                footerBar.frame(height: 44)
            }
            .background(DFPalette.contentCanvas(scheme))
        }

        @ViewBuilder
        private var contentBody: some View {
            switch model.content {
            case .loading:
                ProgressView("正在加载预览…")
                    .font(DFType.detail)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            case .image(let image, let id, _):
                LiveTextImageView(
                    image: image,
                    entryID: id,
                    onAnalyzingChange: { model.liveTextAnalyzing = $0 },
                    onTranscript: { model.recognizedTranscript = $0 }
                )
            case .code(let document):
                HistoryPanelCodePreview(document: document)
            case .text(let text):
                ScrollView {
                    Text(text)
                        .font(DFType.title)
                        .lineSpacing(4)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, DFSpace.l)
                        .padding(.vertical, DFSpace.m)
                }
            case .file(let url, let title):
                QuickLookEmbeddedView(url: url, title: title)
            case .unavailable(let message):
                VStack(spacing: DFSpace.s) {
                    DFIcon(.alert, size: 22)
                        .foregroundStyle(DFPalette.secondaryText(scheme))
                    Text(message)
                        .font(DFType.detail)
                        .foregroundStyle(DFPalette.secondaryText(scheme))
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }

        private var footerBar: some View {
            HStack(spacing: DFSpace.s) {
                if case .image(_, _, let pixelSize) = model.content {
                    DFGlassMicroBadge(pixelSize)
                    if model.liveTextAnalyzing {
                        ProgressView().controlSize(.mini)
                        Text("正在识别实况文本…")
                            .font(DFType.caption)
                            .foregroundStyle(DFPalette.secondaryText(scheme))
                    } else if !model.recognizedTranscript.isEmpty {
                        DFGlassMicroBadge("实况文本 · 可直接划选", tint: DFPalette.success)
                    } else if model.liveTextSupported {
                        Text("支持系统实况文本 OCR")
                            .font(DFType.caption)
                            .foregroundStyle(DFPalette.tertiaryText(scheme))
                    }
                } else {
                    Text("Space / Esc 关闭 · 方向键切换")
                        .font(DFType.caption)
                        .foregroundStyle(DFPalette.tertiaryText(scheme))
                }

                Spacer(minLength: DFSpace.s)

                if case .image = model.content, !model.recognizedTranscript.isEmpty {
                    Button {
                        onCopyTranscript(model.recognizedTranscript)
                        copiedToast = true
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
                            copiedToast = false
                        }
                    } label: {
                        Text(copiedToast ? "已复制文字" : "复制全部文字")
                            .font(DFType.caption.weight(.medium))
                            .foregroundStyle(Color.primary)
                            .padding(.horizontal, 10)
                            .frame(height: 28)
                            .background(DFPalette.control(scheme), in: Capsule())
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.dfPressScale)
                }

                DFGlassPrimaryActionPill("粘贴", keycap: "↵") {
                    onPaste()
                }
            }
            .padding(.horizontal, DFSpace.m)
            .padding(.vertical, DFSpace.s)
        }
    }

    // MARK: - 苹果原生 VisionKit 实况文本图片视图（直接划选/复制/翻译/二维码识别）

    fileprivate struct LiveTextImageView: NSViewRepresentable {
        let image: NSImage
        let entryID: UUID
        let onAnalyzingChange: @MainActor (Bool) -> Void
        let onTranscript: @MainActor (String) -> Void

        func makeCoordinator() -> Coordinator {
            Coordinator()
        }

        func makeNSView(context: Context) -> LiveTextHostNSView {
            let host = LiveTextHostNSView()
            context.coordinator.update(
                host: host,
                image: image,
                entryID: entryID,
                onAnalyzingChange: onAnalyzingChange,
                onTranscript: onTranscript
            )
            return host
        }

        func updateNSView(_ host: LiveTextHostNSView, context: Context) {
            context.coordinator.update(
                host: host,
                image: image,
                entryID: entryID,
                onAnalyzingChange: onAnalyzingChange,
                onTranscript: onTranscript
            )
        }

        static func dismantleNSView(_ nsView: LiveTextHostNSView, coordinator: Coordinator) {
            coordinator.cancel()
        }

        final class FittingImageView: NSImageView {
            override var intrinsicContentSize: NSSize {
                NSSize(width: NSView.noIntrinsicMetric, height: NSView.noIntrinsicMetric)
            }
        }

        final class LiveTextHostNSView: NSView {
            let imageView = FittingImageView()
            let overlayView = ImageAnalysisOverlayView()

            override var intrinsicContentSize: NSSize {
                NSSize(width: NSView.noIntrinsicMetric, height: NSView.noIntrinsicMetric)
            }

            override init(frame frameRect: NSRect) {
                super.init(frame: frameRect)
                wantsLayer = true
                layer?.masksToBounds = true

                imageView.imageScaling = .scaleProportionallyUpOrDown
                imageView.imageAlignment = .alignCenter
                imageView.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
                imageView.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
                imageView.setContentHuggingPriority(.defaultLow, for: .horizontal)
                imageView.setContentHuggingPriority(.defaultLow, for: .vertical)
                imageView.translatesAutoresizingMaskIntoConstraints = false
                addSubview(imageView)

                overlayView.preferredInteractionTypes = [.textSelection, .dataDetectors]
                overlayView.isSupplementaryInterfaceHidden = false
                overlayView.trackingImageView = imageView
                overlayView.translatesAutoresizingMaskIntoConstraints = false
                addSubview(overlayView)

                NSLayoutConstraint.activate([
                    imageView.leadingAnchor.constraint(equalTo: leadingAnchor),
                    imageView.trailingAnchor.constraint(equalTo: trailingAnchor),
                    imageView.topAnchor.constraint(equalTo: topAnchor),
                    imageView.bottomAnchor.constraint(equalTo: bottomAnchor),
                    overlayView.leadingAnchor.constraint(equalTo: imageView.leadingAnchor),
                    overlayView.trailingAnchor.constraint(equalTo: imageView.trailingAnchor),
                    overlayView.topAnchor.constraint(equalTo: imageView.topAnchor),
                    overlayView.bottomAnchor.constraint(equalTo: imageView.bottomAnchor),
                ])
            }

            @available(*, unavailable)
            required init?(coder: NSCoder) {
                fatalError("Programmatic live text host")
            }
        }

        @MainActor
        final class Coordinator {
            private let analyzer = ImageAnalyzer()
            private var lastEntryID: UUID?
            private var lastImageRef: ObjectIdentifier?
            private var task: Task<Void, Never>?

            func cancel() {
                task?.cancel()
                task = nil
            }

            func update(
                host: LiveTextHostNSView,
                image: NSImage,
                entryID: UUID,
                onAnalyzingChange: @escaping @MainActor (Bool) -> Void,
                onTranscript: @escaping @MainActor (String) -> Void
            ) {
                let imageRef = ObjectIdentifier(image)
                guard lastEntryID != entryID || lastImageRef != imageRef else { return }
                lastEntryID = entryID
                lastImageRef = imageRef

                host.imageView.image = image
                host.overlayView.analysis = nil
                task?.cancel()
                onTranscript("")

                guard ImageAnalyzer.isSupported,
                      let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
                    onAnalyzingChange(false)
                    return
                }

                onAnalyzingChange(true)
                let analyzer = self.analyzer
                task = Task { @MainActor [weak host] in
                    defer { onAnalyzingChange(false) }
                    do {
                        let config = ImageAnalyzer.Configuration([.text, .machineReadableCode])
                        let analysis = try await analyzer.analyze(cgImage, orientation: .up, configuration: config)
                        guard !Task.isCancelled, let host else { return }
                        host.overlayView.analysis = analysis
                        onTranscript(analysis.transcript.trimmingCharacters(in: .whitespacesAndNewlines))
                    } catch {
                        // 无法识别或取消时保持图片正常展示
                    }
                }
            }
        }
    }

    // MARK: - 嵌入式 QuickLook 视图（用于 PDF/文档/音视频，全屏兼容且永不掉空）

    private struct QuickLookEmbeddedView: NSViewRepresentable {
        let url: URL
        let title: String

        func makeNSView(context: Context) -> QLPreviewView {
            let view = QLPreviewView(frame: .zero, style: .normal) ?? QLPreviewView()
            view.shouldCloseWithWindow = false
            view.autostarts = true
            view.previewItem = HistoryPanelQLItem(url: url, title: title)
            return view
        }

        func updateNSView(_ view: QLPreviewView, context: Context) {
            if (view.previewItem as? HistoryPanelQLItem)?.previewItemURL != url {
                view.previewItem = HistoryPanelQLItem(url: url, title: title)
            }
        }

        static func dismantleNSView(_ view: QLPreviewView, coordinator: ()) {
            view.close()
        }
    }
}

// MARK: - 横版 Dock 悬停预览浮窗（严格位于 Dock 上方空白区，支持 0ms 平滑 A→B 切换）

final class HistoryHoverPreviewPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

@MainActor
private final class HoverTrackingContainerView: NSView {
    var onHoverChanged: ((Bool) -> Void)?
    private var trackingArea: NSTrackingArea?

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea {
            removeTrackingArea(trackingArea)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        onHoverChanged?(true)
    }

    override func mouseExited(with event: NSEvent) {
        onHoverChanged?(false)
    }
}

@MainActor
@Observable
private final class HistoryDockHoverPreviewModel {
    struct FileItem: Equatable, Identifiable {
        let id = UUID()
        let name: String
        let path: String
    }

    enum Content {
        case loading
        case image(NSImage, pixelSize: String)
        case code(HistoryPanelCodeDocument)
        case link(urlString: String, host: String?, customTitle: String?)
        case text(String, customTitle: String?)
        case files(items: [FileItem], totalCount: Int, icon: NSImage?, customTitle: String?)
        case remoteOnly(summary: String?, image: NSImage?, customTitle: String?, originDeviceName: String)
        case unavailable(String)
    }

    var content: Content = .loading
    var metaLabel = ""
    var sourceLabel = ""
}

@MainActor
final class HistoryDockHoverPreviewController: NSObject {
    static let shared = HistoryDockHoverPreviewController()

    private struct AnchorGeometry {
        let cardRect: DockHoverRect
        let dockRect: DockHoverRect
        let visibleScreen: DockHoverRect
        let availableWidth: Double
        let availableHeight: Double
    }

    private struct DecodedHoverImage: Sendable {
        let cgImage: CGImage
        let originalWidth: Int
        let originalHeight: Int
    }

    private let model = HistoryDockHoverPreviewModel()
    private var panel: HistoryHoverPreviewPanel?
    private var trackingContainer: HoverTrackingContainerView?
    private var hostingController: NSHostingController<HoverPreviewRootView>?
    private var currentEntryID: UUID?
    private var currentAnchor: AnchorGeometry?
    private var loadTask: Task<Void, Never>?
    private var keyMonitor: Any?

    var onPointerHoverChanged: ((Bool) -> Void)?
    var onRequestDismiss: (() -> Void)?
    var onRequestSpaceQuickLook: (() -> Void)?

    var isVisible: Bool { panel?.isVisible == true }
    var isKeyWindow: Bool { panel?.isKeyWindow == true }
    var window: NSWindow? { isVisible ? panel : nil }

    func syncAppearance(_ appearance: NSAppearance?) {
        panel?.appearance = appearance
    }

    func present(
        entry: HistoryEntry,
        originDeviceName: String,
        isRemote: Bool,
        runtime: AppRuntime,
        cardRect: NSRect,
        dockRect: NSRect,
        visibleScreen: NSRect,
        animateTransition: Bool,
        onPointerHoverChanged: @escaping (Bool) -> Void,
        onRequestDismiss: (() -> Void)? = nil,
        onRequestSpaceQuickLook: (() -> Void)? = nil
    ) {
        loadTask?.cancel()
        loadTask = nil

        self.onPointerHoverChanged = onPointerHoverChanged
        self.onRequestDismiss = onRequestDismiss
        self.onRequestSpaceQuickLook = onRequestSpaceQuickLook
        trackingContainer?.onHoverChanged = { [weak self] inside in
            self?.onPointerHoverChanged?(inside)
        }

        let targetID = entry.id
        currentEntryID = targetID

        let hoverCardRect = Self.hoverRect(from: cardRect)
        let hoverDockRect = Self.hoverRect(from: dockRect)
        let hoverScreenRect = Self.hoverRect(from: visibleScreen)
        let availableWidth = max(280.0, hoverScreenRect.width - 24.0)
        let availableHeight = max(120.0, hoverScreenRect.maxY - 12.0 - (hoverDockRect.maxY + 10.0))
        let anchor = AnchorGeometry(
            cardRect: hoverCardRect,
            dockRect: hoverDockRect,
            visibleScreen: hoverScreenRect,
            availableWidth: availableWidth,
            availableHeight: availableHeight
        )
        currentAnchor = anchor

        let custom = entry.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let customTitle: String? = custom.isEmpty ? nil : custom
        let hasImage = HistoryMasonryLayout.hasImage(entry)
        let hasFiles = entry.formats.contains(FinderHistoryReference.format)
        let trimmedPreview = entry.preview.trimmingCharacters(in: .whitespacesAndNewlines)

        model.metaLabel = HistoryMasonryLayout.dockMetaLabel(for: entry)
        model.sourceLabel = isRemote ? originDeviceName : "本机"

        let initialSize: (width: Double, height: Double)
        if entry.availability != .local {
            let cached = hasImage
                ? (HistoryThumbnailCache.shared.cached(entry.id, maxPixelSize: 480)
                    ?? HistoryThumbnailCache.shared.cached(entry.id, maxPixelSize: 320))
                : nil
            let summary = trimmedPreview.isEmpty ? nil : entry.preview
            model.content = .remoteOnly(
                summary: summary,
                image: cached,
                customTitle: customTitle,
                originDeviceName: originDeviceName
            )
            if let cached {
                let px = Self.pixelDimensions(for: cached)
                initialSize = DockHoverPreviewLayout.fittedImageSize(
                    pixelWidth: Double(px.width),
                    pixelHeight: Double(px.height),
                    availableWidth: availableWidth,
                    availableHeight: availableHeight,
                    footerHeight: 68
                )
            } else if let summary {
                let textSize = Self.preferredTextSize(
                    summary,
                    hasTitle: customTitle != nil,
                    availableWidth: availableWidth,
                    availableHeight: availableHeight,
                    extraHeight: 36
                )
                initialSize = (max(360, textSize.width), max(160, textSize.height))
            } else {
                initialSize = (380, 168)
            }
            showPanel(preferredSize: initialSize, anchor: anchor, animateTransition: animateTransition)
            return
        }

        if hasImage {
            if let cached = HistoryThumbnailCache.shared.cached(entry.id, maxPixelSize: 480)
                ?? HistoryThumbnailCache.shared.cached(entry.id, maxPixelSize: 320) {
                let px = Self.pixelDimensions(for: cached)
                model.content = .image(cached, pixelSize: "\(px.width) × \(px.height)")
                initialSize = DockHoverPreviewLayout.fittedImageSize(
                    pixelWidth: Double(px.width),
                    pixelHeight: Double(px.height),
                    availableWidth: availableWidth,
                    availableHeight: availableHeight
                )
            } else {
                model.content = .loading
                initialSize = (360, 240)
            }
        } else if hasFiles {
            let fallbackName = HistoryMasonryLayout.panelClipboardTitle(entry)
            model.content = .files(
                items: [HistoryDockHoverPreviewModel.FileItem(name: fallbackName, path: "")],
                totalCount: 1,
                icon: nil,
                customTitle: customTitle
            )
            initialSize = (420, 176)
        } else if HistoryCardKind.linkURL(in: trimmedPreview) != nil {
            let parts = HistoryCardKind.linkParts(in: trimmedPreview)
            model.content = .link(urlString: trimmedPreview, host: parts?.host, customTitle: customTitle)
            initialSize = Self.preferredLinkSize(
                trimmedPreview,
                hasTitle: customTitle != nil,
                availableWidth: availableWidth,
                availableHeight: availableHeight
            )
        } else if !trimmedPreview.isEmpty {
            if let doc = HistoryPanelCodeDocument.detect(entry.preview) {
                model.content = .code(doc)
                initialSize = Self.preferredCodeSize(availableWidth: availableWidth, availableHeight: availableHeight)
            } else {
                model.content = .text(entry.preview, customTitle: customTitle)
                initialSize = Self.preferredTextSize(
                    entry.preview,
                    hasTitle: customTitle != nil,
                    availableWidth: availableWidth,
                    availableHeight: availableHeight
                )
            }
        } else {
            model.content = .loading
            initialSize = (380, 180)
        }

        showPanel(preferredSize: initialSize, anchor: anchor, animateTransition: animateTransition)

        guard let session = runtime.session else { return }
        let backingScale = Double(panel?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0)
        let maxDecodePx = max(1520, Int(ceil(max(availableWidth, availableHeight) * backingScale)))
        loadTask = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.loadLocalContent(
                entry: entry,
                customTitle: customTitle,
                session: session,
                anchor: anchor,
                maxDecodePx: maxDecodePx
            )
        }
    }

    func hide() {
        loadTask?.cancel()
        loadTask = nil
        currentEntryID = nil
        currentAnchor = nil
        removeKeyMonitor()
        panel?.orderOut(nil)
        model.content = .loading
    }

    private func loadLocalContent(
        entry: HistoryEntry,
        customTitle: String?,
        session: HistorySession,
        anchor: AnchorGeometry,
        maxDecodePx: Int
    ) async {
        let targetID = entry.id
        guard entry.availability == .local else { return }

        if entry.formats.contains(FinderHistoryReference.format) {
            guard case .local(let urls) = try? await session.fileReference(targetID) else { return }
            guard !Task.isCancelled, currentEntryID == targetID, isVisible else { return }
            let existing = urls.filter { FileManager.default.fileExists(atPath: $0.path) }
            if existing.count == 1,
               let onlyURL = existing.first,
               UTType(filenameExtension: onlyURL.pathExtension)?.conforms(to: .image) == true {
                let decoded = await Task.detached(priority: .userInitiated) {
                    Self.decodeHoverImage(url: onlyURL, maxPixelSize: maxDecodePx)
                }.value
                guard !Task.isCancelled, currentEntryID == targetID, isVisible else { return }
                if let decoded {
                    let image = NSImage(
                        cgImage: decoded.cgImage,
                        size: NSSize(width: decoded.cgImage.width, height: decoded.cgImage.height)
                    )
                    model.content = .image(image, pixelSize: "\(decoded.originalWidth) × \(decoded.originalHeight)")
                    let nextSize = DockHoverPreviewLayout.fittedImageSize(
                        pixelWidth: Double(decoded.originalWidth),
                        pixelHeight: Double(decoded.originalHeight),
                        availableWidth: anchor.availableWidth,
                        availableHeight: anchor.availableHeight
                    )
                    refineFrameIfNeeded(preferredSize: nextSize, anchor: anchor)
                    return
                }
            }

            let sourceURLs = existing.isEmpty ? urls : existing
            guard !sourceURLs.isEmpty else {
                model.content = .unavailable("原文件已移动或不在本机")
                return
            }
            let items = sourceURLs.prefix(8).map {
                HistoryDockHoverPreviewModel.FileItem(name: $0.lastPathComponent, path: $0.path)
            }
            let icon = existing.first.map { NSWorkspace.shared.icon(forFile: $0.path) }
            model.content = .files(items: items, totalCount: sourceURLs.count, icon: icon, customTitle: customTitle)
            model.metaLabel = sourceURLs.count == 1 ? "1 个文件" : "\(sourceURLs.count) 个文件"
            let rowsHeight = Double(min(items.count, 5)) * 42.0
            let titleExtra = customTitle != nil ? 34.0 : 0.0
            let nextSize = (width: min(600.0, anchor.availableWidth), height: min(440.0, max(200.0, rowsHeight + 68.0 + titleExtra)))
            refineFrameIfNeeded(preferredSize: nextSize, anchor: anchor)
            return
        }

        guard let materialized = try? await session.publication(targetID) else {
            if !Task.isCancelled, currentEntryID == targetID, case .loading = model.content {
                model.content = .unavailable("暂时无法加载本地预览")
            }
            return
        }
        guard !Task.isCancelled, currentEntryID == targetID, isVisible else { return }

        if let data = materialized.bytes["public.png"] ?? materialized.bytes["public.tiff"] {
            let decoded = await Task.detached(priority: .userInitiated) {
                Self.decodeHoverImage(data: data, maxPixelSize: maxDecodePx)
            }.value
            guard !Task.isCancelled, currentEntryID == targetID, isVisible else { return }
            guard let decoded else {
                if case .loading = model.content {
                    model.content = .unavailable("无法解码此图片预览")
                }
                return
            }
            let image = NSImage(
                cgImage: decoded.cgImage,
                size: NSSize(width: decoded.cgImage.width, height: decoded.cgImage.height)
            )
            model.content = .image(image, pixelSize: "\(decoded.originalWidth) × \(decoded.originalHeight)")
            let nextSize = DockHoverPreviewLayout.fittedImageSize(
                pixelWidth: Double(decoded.originalWidth),
                pixelHeight: Double(decoded.originalHeight),
                availableWidth: anchor.availableWidth,
                availableHeight: anchor.availableHeight
            )
            refineFrameIfNeeded(preferredSize: nextSize, anchor: anchor)
            return
        }

        let resolvedText: String? = {
            if let textData = materialized.bytes["public.utf8-plain-text"],
               let text = String(data: textData, encoding: .utf8),
               !text.isEmpty {
                return text
            }
            if let rtfData = materialized.bytes["public.rtf"],
               let attributed = NSAttributedString(rtf: rtfData, documentAttributes: nil),
               !attributed.string.isEmpty {
                return attributed.string
            }
            return nil
        }()

        guard let fullText = resolvedText else {
            if case .loading = model.content {
                model.content = .unavailable("此剪贴板格式暂不支持悬停预览")
            }
            return
        }

        let trimmedFull = fullText.trimmingCharacters(in: .whitespacesAndNewlines)
        if HistoryCardKind.linkURL(in: trimmedFull) != nil {
            let parts = HistoryCardKind.linkParts(in: trimmedFull)
            model.content = .link(urlString: trimmedFull, host: parts?.host, customTitle: customTitle)
            model.metaLabel = "URL"
            let nextSize = Self.preferredLinkSize(
                trimmedFull,
                hasTitle: customTitle != nil,
                availableWidth: anchor.availableWidth,
                availableHeight: anchor.availableHeight
            )
            refineFrameIfNeeded(preferredSize: nextSize, anchor: anchor)
            return
        }

        model.metaLabel = "\(fullText.count) 字符"
        if let doc = HistoryPanelCodeDocument.detect(fullText) {
            model.content = .code(doc)
            let nextSize = Self.preferredCodeSize(availableWidth: anchor.availableWidth, availableHeight: anchor.availableHeight)
            refineFrameIfNeeded(preferredSize: nextSize, anchor: anchor)
        } else {
            model.content = .text(fullText, customTitle: customTitle)
            let nextSize = Self.preferredTextSize(
                fullText,
                hasTitle: customTitle != nil,
                availableWidth: anchor.availableWidth,
                availableHeight: anchor.availableHeight
            )
            refineFrameIfNeeded(preferredSize: nextSize, anchor: anchor)
        }
    }

    private func showPanel(
        preferredSize: (width: Double, height: Double),
        anchor: AnchorGeometry,
        animateTransition: Bool
    ) {
        let panel = ensurePanel()
        panel.appearance = NSApp.appearance
        let targetHoverRect = DockHoverPreviewLayout.frameAboveDock(
            cardRect: anchor.cardRect,
            dockRect: anchor.dockRect,
            visibleScreen: anchor.visibleScreen,
            preferredSize: preferredSize
        )
        let targetFrame = Self.nsRect(from: targetHoverRect)
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion

        if animateTransition, panel.isVisible {
            panel.alphaValue = 1
            if reduceMotion {
                panel.setFrame(targetFrame, display: true)
            } else {
                NSAnimationContext.runAnimationGroup { context in
                    context.duration = 0.16
                    context.timingFunction = CAMediaTimingFunction(name: .easeOut)
                    panel.animator().setFrame(targetFrame, display: true)
                }
            }
            panel.orderFrontRegardless()
        } else if panel.isVisible {
            panel.alphaValue = 1
            panel.setFrame(targetFrame, display: true)
            panel.orderFrontRegardless()
        } else {
            panel.setFrame(targetFrame, display: true)
            if reduceMotion {
                panel.alphaValue = 1
                panel.orderFrontRegardless()
            } else {
                panel.alphaValue = 0
                panel.orderFrontRegardless()
                NSAnimationContext.runAnimationGroup { context in
                    context.duration = 0.14
                    context.timingFunction = CAMediaTimingFunction(name: .easeOut)
                    panel.animator().alphaValue = 1
                }
            }
        }
        installKeyMonitor()
    }

    private func refineFrameIfNeeded(preferredSize: (width: Double, height: Double), anchor: AnchorGeometry) {
        guard let panel, panel.isVisible else { return }
        let targetHoverRect = DockHoverPreviewLayout.frameAboveDock(
            cardRect: anchor.cardRect,
            dockRect: anchor.dockRect,
            visibleScreen: anchor.visibleScreen,
            preferredSize: preferredSize
        )
        let targetFrame = Self.nsRect(from: targetHoverRect)
        let deltaW = abs(panel.frame.width - targetFrame.width)
        let deltaH = abs(panel.frame.height - targetFrame.height)
        let deltaX = abs(panel.frame.origin.x - targetFrame.origin.x)
        let deltaY = abs(panel.frame.origin.y - targetFrame.origin.y)
        guard deltaW > 8 || deltaH > 8 || deltaX > 8 || deltaY > 2 else { return }
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            panel.setFrame(targetFrame, display: true)
        } else {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.14
                context.timingFunction = CAMediaTimingFunction(name: .easeOut)
                panel.animator().setFrame(targetFrame, display: true)
            }
        }
    }

    private func ensurePanel() -> HistoryHoverPreviewPanel {
        if let panel { return panel }
        let created = HistoryHoverPreviewPanel(
            contentRect: NSRect(x: 0, y: 0, width: 420, height: 260),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        created.isFloatingPanel = true
        created.level = NSWindow.Level(rawValue: NSWindow.Level.popUpMenu.rawValue + 1)
        created.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
        created.hidesOnDeactivate = false
        created.isReleasedWhenClosed = false
        created.isOpaque = false
        created.backgroundColor = .clear
        created.hasShadow = true

        let hosting = NSHostingController(rootView: HoverPreviewRootView(model: model))
        hosting.sizingOptions = []
        hosting.view.wantsLayer = true
        hosting.view.layer?.backgroundColor = NSColor.clear.cgColor
        hosting.view.autoresizingMask = [.width, .height]

        let container = HoverTrackingContainerView(frame: NSRect(origin: .zero, size: created.frame.size))
        container.autoresizingMask = [.width, .height]
        container.onHoverChanged = { [weak self] inside in
            self?.onPointerHoverChanged?(inside)
        }
        hosting.view.frame = container.bounds
        container.addSubview(hosting.view)
        created.contentView = container

        self.hostingController = hosting
        self.trackingContainer = container
        self.panel = created
        return created
    }

    private func installKeyMonitor() {
        guard keyMonitor == nil else { return }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            let handled: Bool = MainActor.assumeIsolated {
                guard let self, self.isVisible, event.window === self.panel else { return false }
                let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
                guard modifiers.isEmpty else { return false }
                switch event.keyCode {
                case 53: // Esc
                    self.onRequestDismiss?()
                    return true
                case 49: // Space
                    self.onRequestSpaceQuickLook?()
                    return true
                default:
                    return false
                }
            }
            return handled ? nil : event
        }
    }

    private func removeKeyMonitor() {
        if let keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
        }
        keyMonitor = nil
    }

    private static func hoverRect(from rect: NSRect) -> DockHoverRect {
        DockHoverRect(
            minX: Double(rect.minX),
            minY: Double(rect.minY),
            width: Double(rect.width),
            height: Double(rect.height)
        )
    }

    private static func nsRect(from rect: DockHoverRect) -> NSRect {
        NSRect(
            x: round(rect.minX),
            y: round(rect.minY),
            width: round(rect.width),
            height: round(rect.height)
        )
    }

    private static func pixelDimensions(for image: NSImage) -> (width: Int, height: Int) {
        if let rep = image.representations.first, rep.pixelsWide > 0, rep.pixelsHigh > 0 {
            return (rep.pixelsWide, rep.pixelsHigh)
        }
        return (max(1, Int(round(image.size.width))), max(1, Int(round(image.size.height))))
    }

    private static func preferredCodeSize(availableWidth: Double, availableHeight: Double) -> (width: Double, height: Double) {
        (min(820, max(420, availableWidth * 0.8)), min(600, max(260, availableHeight)))
    }

    private static func preferredLinkSize(
        _ urlString: String,
        hasTitle: Bool,
        availableWidth: Double,
        availableHeight: Double
    ) -> (width: Double, height: Double) {
        let baseWidth = min(680.0, max(420.0, Double(urlString.count) * 7.5 + 72.0))
        let width = min(baseWidth, max(280.0, availableWidth))
        let lines = max(1, Int(ceil(Double(urlString.count) / max(32.0, (width - 48.0) / 7.5))))
        let height = min(340.0, min(availableHeight, max(180.0, Double(lines) * 20.0 + (hasTitle ? 116.0 : 86.0))))
        return (width, height)
    }

    private static func preferredTextSize(
        _ text: String,
        hasTitle: Bool,
        availableWidth: Double,
        availableHeight: Double,
        extraHeight: Double = 0
    ) -> (width: Double, height: Double) {
        let sample = String(text.prefix(4_000))
        let font = NSFont.systemFont(ofSize: 13.5)
        let naturalWidth = Double((sample as NSString).size(withAttributes: [.font: font]).width) + 44.0
        let width = min(720.0, min(max(320.0, availableWidth * 0.75), max(400.0, naturalWidth)))
        let bounds = (sample as NSString).boundingRect(
            with: NSSize(width: max(240.0, width - 36.0), height: .greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: [.font: font]
        )
        let chromeHeight = 32.0 + 28.0 + (hasTitle ? 34.0 : 0.0) + extraHeight
        let height = min(600.0, min(availableHeight, max(180.0, ceil(Double(bounds.height)) * 1.2 + chromeHeight)))
        return (width, height)
    }

    private nonisolated static func decodeHoverImage(data: Data, maxPixelSize: Int) -> DecodedHoverImage? {
        let options: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard let source = CGImageSourceCreateWithData(data as CFData, options as CFDictionary) else {
            return nil
        }
        return decodeHoverImage(source: source, maxPixelSize: maxPixelSize)
    }

    private nonisolated static func decodeHoverImage(url: URL, maxPixelSize: Int) -> DecodedHoverImage? {
        let options: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard let source = CGImageSourceCreateWithURL(url as CFURL, options as CFDictionary) else {
            return nil
        }
        return decodeHoverImage(source: source, maxPixelSize: maxPixelSize)
    }

    private nonisolated static func decodeHoverImage(source: CGImageSource, maxPixelSize: Int) -> DecodedHoverImage? {
        let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        var rawW = (props?[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue ?? 0
        var rawH = (props?[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue ?? 0
        if let orientation = (props?[kCGImagePropertyOrientation] as? NSNumber)?.uint32Value,
           (5...8).contains(orientation) {
            swap(&rawW, &rawH)
        }
        let thumbOptions: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: max(1520, maxPixelSize),
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOptions as CFDictionary) else {
            return nil
        }
        let finalW = rawW > 0 ? rawW : cgImage.width
        let finalH = rawH > 0 ? rawH : cgImage.height
        return DecodedHoverImage(cgImage: cgImage, originalWidth: finalW, originalHeight: finalH)
    }

    private struct HoverPreviewRootView: View {
        @Bindable var model: HistoryDockHoverPreviewModel
        @Environment(\.colorScheme) private var scheme

        private var containerShape: RoundedRectangle {
            RoundedRectangle(cornerRadius: DFRadius.glassInner, style: .continuous)
        }

        var body: some View {
            VStack(spacing: 0) {
                contentBody
                    .frame(maxWidth: .infinity, maxHeight: .infinity)

                footerBar
            }
            .background(DFPalette.contentCanvas(scheme))
            .clipShape(containerShape)
            .overlay {
                containerShape.strokeBorder(DFPalette.line(scheme), lineWidth: DFMetrics.hairline)
            }
        }

        @ViewBuilder
        private var contentBody: some View {
            switch model.content {
            case .loading:
                ProgressView("正在加载预览…")
                    .font(DFType.detail)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)

            case .image(let image, _):
                Image(nsImage: image)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fit)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)

            case .code(let document):
                HistoryPanelCodePreview(document: document)

            case .link(let urlString, let host, let customTitle):
                VStack(alignment: .leading, spacing: 0) {
                    if let customTitle {
                        titleHeader(customTitle)
                    }
                    ScrollView {
                        VStack(alignment: .leading, spacing: DFSpace.s) {
                            HStack(spacing: DFSpace.s) {
                                RoundedRectangle(cornerRadius: DFRadius.control, style: .continuous)
                                    .fill(DFPalette.clipTint("link", scheme).opacity(scheme == .dark ? 0.18 : 0.11))
                                    .frame(width: 28, height: 28)
                                    .overlay {
                                        Image(systemName: "link")
                                            .font(DFType.scaledIcon(13, weight: .semibold))
                                            .foregroundStyle(DFPalette.clipTint("link", scheme))
                                    }
                                Text(host ?? "链接")
                                    .font(DFType.title)
                                    .foregroundStyle(Color.primary)
                                    .lineLimit(1)
                            }
                            Text(urlString)
                                .font(DFType.mono)
                                .foregroundStyle(DFPalette.accent)
                                .lineSpacing(3)
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .padding(DFSpace.l)
                    }
                }

            case .text(let text, let customTitle):
                VStack(alignment: .leading, spacing: 0) {
                    if let customTitle {
                        titleHeader(customTitle)
                    }
                    ScrollView {
                        Text(text)
                            .font(DFType.body)
                            .lineSpacing(3.5)
                            .foregroundStyle(Color.primary)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, DFSpace.l)
                            .padding(.vertical, DFSpace.m)
                    }
                }

            case .files(let items, let totalCount, let icon, let customTitle):
                VStack(alignment: .leading, spacing: 0) {
                    if let customTitle {
                        titleHeader(customTitle)
                    }
                    ScrollView {
                        VStack(alignment: .leading, spacing: DFSpace.s) {
                            HStack(spacing: DFSpace.s) {
                                if let icon {
                                    Image(nsImage: icon)
                                        .resizable()
                                        .scaledToFit()
                                        .frame(width: 28, height: 28)
                                } else {
                                    RoundedRectangle(cornerRadius: DFRadius.control, style: .continuous)
                                        .fill(DFPalette.clipTint("file", scheme).opacity(scheme == .dark ? 0.18 : 0.11))
                                        .frame(width: 28, height: 28)
                                        .overlay {
                                            Image(systemName: "doc.fill")
                                                .font(DFType.scaledIcon(13, weight: .semibold))
                                                .foregroundStyle(DFPalette.clipTint("file", scheme))
                                        }
                                }
                                Text(totalCount == 1 ? "本地文件" : "共 \(totalCount) 个文件")
                                    .font(DFType.section)
                                    .foregroundStyle(Color.primary)
                            }

                            ForEach(items) { item in
                                VStack(alignment: .leading, spacing: DFSpace.xxs) {
                                    Text(item.name)
                                        .font(DFType.bodyMedium)
                                        .foregroundStyle(Color.primary)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                    if !item.path.isEmpty {
                                        Text(item.path)
                                            .font(DFType.caption)
                                            .foregroundStyle(DFPalette.secondaryText(scheme))
                                            .lineLimit(1)
                                            .truncationMode(.middle)
                                            .textSelection(.enabled)
                                    }
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.vertical, DFSpace.xs)
                                .padding(.horizontal, DFSpace.s)
                                .background(
                                    DFPalette.control(scheme),
                                    in: RoundedRectangle(cornerRadius: DFRadius.control, style: .continuous)
                                )
                            }

                            if totalCount > items.count {
                                Text("还有 \(totalCount - items.count) 个文件…")
                                    .font(DFType.caption)
                                    .foregroundStyle(DFPalette.tertiaryText(scheme))
                            }
                        }
                        .padding(DFSpace.l)
                    }
                }

            case .remoteOnly(let summary, let image, let customTitle, let originDeviceName):
                VStack(alignment: .leading, spacing: 0) {
                    if let customTitle {
                        titleHeader(customTitle)
                    }
                    HStack(spacing: DFSpace.xs) {
                        Image(systemName: "arrow.down.circle")
                            .font(DFType.scaledIcon(11.5, weight: .semibold))
                            .foregroundStyle(DFPalette.accent)
                        Text("来自 \(originDeviceName) · 点击或按空格获取完整内容")
                            .font(DFType.caption.weight(.medium))
                            .foregroundStyle(DFPalette.accent)
                            .lineLimit(1)
                    }
                    .padding(.horizontal, DFSpace.m)
                    .padding(.vertical, DFSpace.s)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(DFPalette.accentFaint)
                    .overlay(alignment: .bottom) {
                        Rectangle()
                            .fill(DFPalette.line(scheme))
                            .frame(height: DFMetrics.hairline)
                    }

                    if let image {
                        Image(nsImage: image)
                            .resizable()
                            .interpolation(.high)
                            .aspectRatio(contentMode: .fit)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else if let summary, !summary.isEmpty {
                        ScrollView {
                            Text(summary)
                                .font(DFType.body)
                                .lineSpacing(3.5)
                                .foregroundStyle(Color.primary)
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.horizontal, DFSpace.l)
                                .padding(.vertical, DFSpace.m)
                        }
                    } else {
                        VStack(spacing: DFSpace.s) {
                            Image(systemName: "icloud.and.arrow.down")
                                .font(DFType.scaledIcon(22, weight: .regular))
                                .foregroundStyle(DFPalette.secondaryText(scheme))
                            Text("内容保存在 \(originDeviceName)")
                                .font(DFType.detail)
                                .foregroundStyle(DFPalette.secondaryText(scheme))
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }

            case .unavailable(let message):
                VStack(spacing: DFSpace.s) {
                    DFIcon(.alert, size: 20)
                        .foregroundStyle(DFPalette.secondaryText(scheme))
                    Text(message)
                        .font(DFType.detail)
                        .foregroundStyle(DFPalette.secondaryText(scheme))
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }

        private func titleHeader(_ title: String) -> some View {
            Text(title)
                .font(DFType.section)
                .foregroundStyle(Color.primary)
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, DFSpace.l)
                .padding(.vertical, DFSpace.s)
                .background(DFPalette.glassBlockSubtle(scheme))
                .overlay(alignment: .bottom) {
                    Rectangle()
                        .fill(DFPalette.line(scheme))
                        .frame(height: DFMetrics.hairline)
                }
        }

        private var footerBar: some View {
            HStack(spacing: DFSpace.s) {
                if case .image(_, let pixelSize) = model.content {
                    DFGlassMicroBadge(pixelSize)
                }
                if !model.metaLabel.isEmpty {
                    DFGlassMicroBadge(model.metaLabel)
                }
                if !model.sourceLabel.isEmpty {
                    DFGlassMicroBadge(model.sourceLabel)
                }
                Spacer(minLength: DFSpace.s)
                Text("空格大图预览")
                    .font(DFType.tiny)
                    .foregroundStyle(DFPalette.tertiaryText(scheme))
            }
            .padding(.horizontal, DFSpace.m)
            .frame(height: 32)
            .background(DFPalette.contentCanvas(scheme))
            .overlay(alignment: .top) {
                Rectangle()
                    .fill(DFPalette.line(scheme))
                    .frame(height: DFMetrics.hairline)
            }
        }
    }
}
