import AppKit
import Combine
import DeskFuseAppSupport
import DeskFuseCore
import Foundation

@MainActor
final class HistoryPanelViewController: NSViewController, NSCollectionViewDataSource, NSCollectionViewDelegate {
    var onRequestCopy: ((UUID) -> Void)?
    var onRequestPaste: ((UUID) -> Void)?
    var onRequestFeedback: (() -> Void)?

    private let runtime: AppRuntime
    private let searchField = NSSearchField()
    private let collectionView = HistoryPanelCollectionView()
    private let scrollView = NSScrollView()
    private let progress = NSProgressIndicator()
    private let statusLabel = NSTextField(labelWithString: "")
    private let hintLabel = NSTextField(labelWithString: "↑↓ 选择 · ↵ 复制 · ⌥↵ 粘贴 · Esc 关闭")
    private let copyButton = NSButton(title: "复制", target: nil, action: nil)
    private let pasteButton = NSButton(title: "粘贴", target: nil, action: nil)
    private let feedbackButton = NSButton(title: "反馈问题", target: nil, action: nil)

    private var rows: [HistoryEntry] = []
    private var selectedRow = 0
    private var searchTask: Task<Void, Never>?
    private var searchGeneration = 0
    private var cancellables: Set<AnyCancellable> = []
    private var released = false

    init(runtime: AppRuntime) {
        self.runtime = runtime
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) {
        fatalError("Programmatic history panel")
    }

    override func loadView() {
        let root = NSView()
        root.wantsLayer = true
        view = root

        searchField.placeholderString = "搜索历史"
        searchField.sendsSearchStringImmediately = true
        searchField.sendsWholeSearchString = false
        searchField.target = self
        searchField.action = #selector(searchChanged)
        searchField.setAccessibilityIdentifier("HistoryPanelSearch")

        progress.style = .spinning
        progress.controlSize = .small
        progress.isDisplayedWhenStopped = false

        collectionView.isSelectable = true
        collectionView.allowsMultipleSelection = false
        collectionView.allowsEmptySelection = true
        collectionView.backgroundColors = [.clear]
        collectionView.dataSource = self
        collectionView.delegate = self
        collectionView.register(
            HistoryPanelItem.self,
            forItemWithIdentifier: HistoryPanelItem.reuseIdentifier
        )
        collectionView.setAccessibilityIdentifier("HistoryPanelResults")
        collectionView.frame = NSRect(x: 0, y: 0, width: 520, height: 400)
        collectionView.autoresizingMask = [.width]
        collectionView.onItemClick = { [weak self] indexPath, clickCount in
            guard let self, self.rows.indices.contains(indexPath.item) else {
                return
            }
            self.select(index: indexPath.item)
            if clickCount >= 2 {
                self.onRequestCopy?(self.rows[indexPath.item].id)
            }
        }

        let layout = HistoryPanelFlowLayout()
        layout.sectionInset = NSEdgeInsets(top: 4, left: 6, bottom: 4, right: 6)
        layout.minimumInteritemSpacing = 0
        layout.minimumLineSpacing = 1
        collectionView.collectionViewLayout = layout

        scrollView.documentView = collectionView
        scrollView.hasVerticalScroller = true
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.setContentHuggingPriority(.defaultLow, for: .vertical)
        scrollView.setContentCompressionResistancePriority(.defaultLow, for: .vertical)

        statusLabel.textColor = .secondaryLabelColor
        statusLabel.lineBreakMode = .byWordWrapping
        statusLabel.maximumNumberOfLines = 3
        statusLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        statusLabel.setAccessibilityIdentifier("HistoryPanelStatus")

        hintLabel.textColor = .tertiaryLabelColor
        hintLabel.font = .systemFont(ofSize: 11)

        copyButton.bezelStyle = .rounded
        copyButton.controlSize = .small
        copyButton.target = self
        copyButton.action = #selector(copySelected)
        pasteButton.bezelStyle = .rounded
        pasteButton.controlSize = .small
        pasteButton.target = self
        pasteButton.action = #selector(pasteSelected)
        pasteButton.toolTip = "复制后切回打开浮窗前的前台应用并发送 ⌘V；没有辅助功能权限时只保留复制"
        feedbackButton.bezelStyle = .rounded
        feedbackButton.controlSize = .small
        feedbackButton.target = self
        feedbackButton.action = #selector(feedback)

        let searchRow = NSStackView(views: [searchField, progress])
        searchRow.orientation = .horizontal
        searchRow.spacing = 8
        searchRow.alignment = .centerY
        searchField.setContentHuggingPriority(.defaultLow, for: .horizontal)

        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let actionRow = NSStackView(
            views: [hintLabel, spacer, copyButton, pasteButton, feedbackButton]
        )
        actionRow.orientation = .horizontal
        actionRow.spacing = 8
        actionRow.alignment = .centerY

        let footer = NSStackView(views: [statusLabel, actionRow])
        footer.orientation = .vertical
        footer.spacing = 6
        footer.alignment = .leading

        let stack = NSStackView(views: [searchRow, scrollView, footer])
        stack.orientation = .vertical
        stack.spacing = 10
        stack.edgeInsets = NSEdgeInsets(top: 12, left: 12, bottom: 12, right: 12)
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)

        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            stack.topAnchor.constraint(equalTo: view.topAnchor),
            stack.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            searchRow.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -24),
            footer.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -24),
            scrollView.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -24),
            actionRow.widthAnchor.constraint(equalTo: footer.widthAnchor),
            statusLabel.widthAnchor.constraint(equalTo: footer.widthAnchor),
            scrollView.heightAnchor.constraint(greaterThanOrEqualToConstant: 180),
        ])
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        observeRuntime()
        setStatus("历史库正在打开…", color: .secondaryLabelColor)
    }

    func prepareForPresentation(resetSearch: Bool) {
        if resetSearch {
            searchField.stringValue = ""
        }
        statusLabel.textColor = .secondaryLabelColor
        reload(immediate: true)
        focusSearch()
    }

    func focusSearch() {
        view.window?.makeFirstResponder(searchField)
    }

    var isComposingSearch: Bool {
        (searchField.currentEditor() as? NSTextView)?.hasMarkedText() == true
    }

    func moveSelection(by delta: Int) {
        guard !rows.isEmpty else { return }
        let next = min(max(selectedRow + delta, 0), rows.count - 1)
        select(index: next)
    }

    func activateSelection(paste: Bool) {
        guard rows.indices.contains(selectedRow) else { return }
        let id = rows[selectedRow].id
        if paste {
            onRequestPaste?(id)
        } else {
            onRequestCopy?(id)
        }
    }

    func showStatus(_ message: String, error: Bool = false) {
        setStatus(message, color: error ? .systemOrange : .labelColor)
    }

    func releaseViews() {
        released = true
        searchTask?.cancel()
        searchTask = nil
        searchGeneration += 1
        cancellables.removeAll()
        rows = []
        selectedRow = 0
        collectionView.dataSource = nil
        collectionView.delegate = nil
        collectionView.reloadData()
        onRequestCopy = nil
        onRequestPaste = nil
        onRequestFeedback = nil
    }

    private func observeRuntime() {
        runtime.$isReady
            .receive(on: RunLoop.main)
            .sink { [weak self] ready in
                guard let self else { return }
                if ready {
                    self.reload(immediate: true)
                } else {
                    self.setStatus(
                        self.runtime.startupError ?? "历史库正在打开…",
                        color: self.runtime.startupError == nil
                            ? .secondaryLabelColor
                            : .systemOrange
                    )
                }
            }
            .store(in: &cancellables)

        runtime.$historyRevision
            .receive(on: RunLoop.main)
            .dropFirst()
            .sink { [weak self] _ in
                guard let self, self.view.window?.isVisible == true else {
                    return
                }
                self.reload(immediate: true)
            }
            .store(in: &cancellables)
    }

    @objc private func searchChanged() {
        reload(immediate: false)
    }

    @objc private func copySelected() {
        activateSelection(paste: false)
    }

    @objc private func pasteSelected() {
        activateSelection(paste: true)
    }

    @objc private func feedback() {
        onRequestFeedback?()
    }

    private func reload(immediate: Bool) {
        guard !released else { return }
        searchTask?.cancel()
        searchGeneration += 1
        let generation = searchGeneration
        let query = searchField.stringValue
            .trimmingCharacters(in: .whitespacesAndNewlines)

        guard runtime.isReady, let session = runtime.session else {
            rows = []
            selectedRow = 0
            collectionView.reloadData()
            progress.stopAnimation(nil)
            setStatus(
                runtime.startupError ?? "历史库正在打开…",
                color: runtime.startupError == nil
                    ? .secondaryLabelColor
                    : .systemOrange
            )
            updateActionAvailability()
            return
        }

        progress.startAnimation(nil)
        searchTask = Task { [weak self] in
            do {
                if !immediate {
                    try await Task.sleep(for: .milliseconds(90))
                }
                let found = try await session.rows(
                    query: query,
                    favorites: false,
                    offset: 0,
                    listID: nil
                )
                try Task.checkCancellation()
                guard let self, self.searchGeneration == generation else {
                    return
                }
                self.apply(found, query: query)
            } catch is CancellationError {
            } catch {
                guard let self, self.searchGeneration == generation else {
                    return
                }
                self.runtime.recordFailure(error)
                self.setStatus(
                    HistoryPresentation.recovery(error),
                    color: .systemOrange
                )
            }
            guard let self, self.searchGeneration == generation else {
                return
            }
            self.progress.stopAnimation(nil)
        }
    }

    private func apply(_ found: [HistoryEntry], query: String) {
        let preferred = rows.indices.contains(selectedRow)
            ? rows[selectedRow].id
            : nil
        rows = found

        collectionView.reloadData()
        if let preferred,
           let index = rows.firstIndex(where: { $0.id == preferred }) {
            select(index: index)
        } else if !rows.isEmpty {
            select(index: 0)
        } else {
            selectedRow = 0
            collectionView.deselectAll(nil)
        }

        if rows.isEmpty {
            setStatus(
                query.isEmpty
                    ? "还没有历史记录。可在历史窗口手动记录当前剪贴板。"
                    : "没有匹配的历史。",
                color: .secondaryLabelColor
            )
        } else if rows.count >= 100 {
            setStatus("显示前 100 条；完整管理请打开历史窗口。", color: .secondaryLabelColor)
        } else {
            setStatus("\(rows.count) 条历史", color: .secondaryLabelColor)
        }
        updateActionAvailability()
    }

    private func select(index: Int) {
        guard rows.indices.contains(index) else { return }
        selectedRow = index
        collectionView.selectItems(
            at: [IndexPath(item: index, section: 0)],
            scrollPosition: .nearestVerticalEdge
        )
        updateActionAvailability()
    }

    private func setStatus(_ message: String, color: NSColor) {
        statusLabel.stringValue = message
        statusLabel.textColor = color
    }

    private func updateActionAvailability() {
        let enabled = rows.indices.contains(selectedRow)
        copyButton.isEnabled = enabled
        pasteButton.isEnabled = enabled
    }

    func numberOfSections(in collectionView: NSCollectionView) -> Int {
        1
    }

    func collectionView(
        _ collectionView: NSCollectionView,
        numberOfItemsInSection section: Int
    ) -> Int {
        rows.count
    }

    func collectionView(
        _ collectionView: NSCollectionView,
        itemForRepresentedObjectAt indexPath: IndexPath
    ) -> NSCollectionViewItem {
        let item = collectionView.makeItem(
            withIdentifier: HistoryPanelItem.reuseIdentifier,
            for: indexPath
        )
        guard let item = item as? HistoryPanelItem,
              rows.indices.contains(indexPath.item) else {
            return item
        }
        item.configure(rows[indexPath.item])
        return item
    }

    func collectionView(
        _ collectionView: NSCollectionView,
        didSelectItemsAt indexPaths: Set<IndexPath>
    ) {
        guard let indexPath = indexPaths.first,
              rows.indices.contains(indexPath.item) else {
            return
        }
        selectedRow = indexPath.item
        updateActionAvailability()
    }
}

private final class HistoryPanelCollectionView: NSCollectionView {
    var onItemClick: ((IndexPath, Int) -> Void)?

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        if let indexPath = indexPathForItem(at: point) {
            onItemClick?(indexPath, event.clickCount)
        }
        super.mouseDown(with: event)
    }
}

private final class HistoryPanelFlowLayout: NSCollectionViewFlowLayout {
    override func prepare() {
        if let collectionView {
            let width = collectionView.bounds.width
                - sectionInset.left
                - sectionInset.right
            let next = NSSize(width: max(120, width), height: 58)
            if itemSize != next {
                itemSize = next
            }
        }
        super.prepare()
    }

    override func shouldInvalidateLayout(forBoundsChange newBounds: NSRect) -> Bool {
        guard let collectionView else { return false }
        return newBounds.width != collectionView.bounds.width
    }
}

private final class HistoryPanelItem: NSCollectionViewItem {
    static let reuseIdentifier = NSUserInterfaceItemIdentifier("HistoryPanelItem")

    private let titleLabel = NSTextField(labelWithString: "")
    private let detailLabel = NSTextField(labelWithString: "")

    override func loadView() {
        let root = NSView()
        root.wantsLayer = true
        root.layer?.cornerRadius = 6

        titleLabel.font = .systemFont(ofSize: 14)
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.maximumNumberOfLines = 2
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        detailLabel.font = .systemFont(ofSize: 11)
        detailLabel.textColor = .secondaryLabelColor
        detailLabel.lineBreakMode = .byTruncatingTail
        detailLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        for label in [titleLabel, detailLabel] {
            label.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview(label)
        }
        NSLayoutConstraint.activate([
            titleLabel.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 10),
            titleLabel.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -10),
            titleLabel.topAnchor.constraint(equalTo: root.topAnchor, constant: 7),
            detailLabel.leadingAnchor.constraint(equalTo: titleLabel.leadingAnchor),
            detailLabel.trailingAnchor.constraint(equalTo: titleLabel.trailingAnchor),
            detailLabel.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: 2),
            detailLabel.bottomAnchor.constraint(lessThanOrEqualTo: root.bottomAnchor, constant: -6),
        ])
        view = root
        updateSelection()
    }

    override var isSelected: Bool {
        didSet { updateSelection() }
    }

    func configure(_ entry: HistoryEntry) {
        let custom = entry.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let title = custom.isEmpty
            ? HistoryPresentation.title(entry)
            : String(custom.prefix(120))
        titleLabel.stringValue = title
        detailLabel.stringValue = detail(for: entry)
        view.toolTip = title + "\n" + entry.preview
        updateSelection()
    }

    private func detail(for entry: HistoryEntry) -> String {
        var parts: [String] = []
        if entry.favorite { parts.append("收藏") }
        if entry.availability != .local {
            parts.append(HistoryPresentation.availability(entry.availability))
        }
        if entry.formats.contains("public.png") || entry.formats.contains("public.tiff") {
            parts.append("图片")
        } else if entry.formats.contains("public.rtf") || entry.formats.contains("public.html") {
            parts.append("富文本")
        } else {
            parts.append("文字")
        }
        return parts.joined(separator: " · ")
    }

    private func updateSelection() {
        view.wantsLayer = true
        view.layer?.backgroundColor = isSelected
            ? NSColor.selectedContentBackgroundColor.withAlphaComponent(0.24).cgColor
            : NSColor.clear.cgColor
    }
}
