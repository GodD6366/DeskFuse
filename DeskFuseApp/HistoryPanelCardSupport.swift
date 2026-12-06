import AppKit
import DeskFuseAppSupport
import DeskFuseCore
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
    let onSelect: () -> Void
    let onCopy: () -> Void
    let onPaste: () -> Void
    let onPastePlainText: () -> Void
    let onCopyImageText: (() -> Void)?
    let onRecognizeImageText: (() -> Void)?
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
                image: String? = nil,
                action: @escaping () -> Void
            ) {
                let target = MenuAction(action)
                targets.append(target)
                let item = NSMenuItem(title: title, action: #selector(MenuAction.invoke(_:)), keyEquivalent: key)
                item.target = target
                item.isEnabled = enabled
                item.state = checked ? .on : .off
                if !key.isEmpty { item.keyEquivalentModifierMask = modifiers }
                if let image {
                    item.image = NSImage(systemSymbolName: image, accessibilityDescription: title)
                }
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
                add("粘贴至“\(targetName)”", to: menu, image: "arrow.uturn.forward") {
                    value.onPaste()
                }
                if !hasImage && !hasFiles {
                    add("粘贴为纯文本", to: menu) {
                        value.onPastePlainText()
                    }
                }
            }
            add("复制", to: menu, key: "c") {
                value.onCopy()
            }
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
                add("新建列表…", to: child, image: "plus", action: value.onCreateList)
            }
            menu.addItem(.separator())
            add(entry.isCollectionProtected ? "删除…" : "删除", to: menu, image: "delete.left", action: value.onDelete)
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
            withExtendedLifetime(targets) {
                NSMenu.popUpContextMenu(menu, with: event, for: self)
            }
        }
    }
}

// MARK: - 新建列表弹窗（右键“添加到列表 → 新建列表…”，创建后自动加入当前条目）

struct HistoryPanelListCreator: View {
    @Environment(\.dismiss) private var dismiss
    @FocusState private var focused: Bool
    @State private var name = ""
    let onCreate: (String) -> Void

    private var trimmed: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        VStack(alignment: .leading, spacing: DFSpace.l) {
            Text("新建列表").font(DFType.pageTitle.weight(.bold))
            TextField("列表名称", text: $name)
                .textFieldStyle(.roundedBorder)
                .focused($focused)
                .onSubmit(save)
            Text("创建后会把这条内容加入新列表；列表只改变分组，不会复制或删除历史内容。")
                .font(DFType.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button("取消") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("创建", action: save)
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.dfPrimary)
                    .disabled(trimmed.isEmpty)
            }
        }
        .padding(DFSpace.xl)
        .frame(width: 360)
        .onAppear { focused = true }
    }

    private func save() {
        guard !trimmed.isEmpty else { return }
        onCreate(trimmed)
        dismiss()
    }
}

// MARK: - 标题编辑弹窗（与 v1 ClipboardTitleEditor 对齐）

struct HistoryPanelTitleEditor: View {
    @Environment(\.dismiss) private var dismiss
    @FocusState private var focused: Bool
    @State private var draft: String
    private let initialTitle: String
    private let onSave: (String) -> Void

    init(title: String, onSave: @escaping (String) -> Void) {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        initialTitle = trimmed
        _draft = State(initialValue: trimmed)
        self.onSave = onSave
    }

    var body: some View {
        VStack(alignment: .leading, spacing: DFSpace.l) {
            Text("编辑标题").font(DFType.pageTitle.weight(.bold))
            TextField("标题", text: $draft)
                .textFieldStyle(.roundedBorder)
                .focused($focused)
                .onSubmit(save)
            Text("留空并保存可移除自定义标题，不会修改剪贴板内容。")
                .font(DFType.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button("取消") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("保存", action: save)
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.dfPrimary)
            }
        }
        .padding(DFSpace.xl)
        .frame(width: 360)
        .onAppear { focused = true }
    }

    private func save() {
        let value = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        if value != initialTitle {
            onSave(value)
        }
        dismiss()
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
        let materialized: MaterializedClipboard
        do {
            materialized = try await session.publication(entry.id)
        } catch let original as HistoryError where original == .referenceOnly || original == .missingBlob {
            guard let devices = runtime.devices, await devices.fetchClipboard(historyID: entry.id) == true else {
                throw original
            }
            materialized = try await session.publication(entry.id)
        }
        let preferredOrder: [NativeHistoryExportFormat] = [.png, .tiff, .rtf, .plainText, .html]
        guard let format = requested ?? preferredOrder.first(where: { materialized.bytes[$0.uti] != nil }),
              let bytes = materialized.bytes[format.uti] else {
            throw NativeHistoryExportError.unsupportedFormat
        }
        let artifact = try await staging.stage(bytes, format: format, historyID: entry.id, title: title)
        return .staged(artifact)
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
