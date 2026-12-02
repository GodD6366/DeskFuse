import AppKit
import Combine
import DeskFuseAppSupport
import DeskFuseCore
import SwiftUI

@MainActor
final class HistoryPanelModel: ObservableObject {
    let runtime: AppRuntime
    @Published var query = "" {
        didSet { if query != oldValue { reload(immediate: false) } }
    }
    @Published private(set) var rows: [HistoryEntry] = []
    @Published private(set) var lists: [HistoryList] = []
    @Published private(set) var workflows: [WorkflowDefinition] = []
    @Published private(set) var localDeviceFingerprint: String?
    @Published var listID: String?
    @Published var favoritesOnly = false
    @Published var selectedKind: HistoryKind?
    @Published var selection: UUID?
    @Published var scrollRequestID: UUID?
    @Published private(set) var loading = false
    @Published private(set) var copying = false
    @Published private(set) var status = ""
    @Published private(set) var error: String? {
        didSet { DFLog.change("history-panel", "error", from: oldValue, to: error, level: .warning) }
    }
    @Published private(set) var focusToken = 0
    @Published private(set) var sessionID = UUID()
    @Published var isDockMode = false
    @Published var commandHeld = false
    @Published var dockRevealed = false
    @Published var pasteTargetName: String?
    @Published var editingTitleEntry: HistoryEntry?
    @Published private(set) var previewingID: UUID?
    @Published private(set) var appearance: NativeAppearanceMode

    let previewAnchor = HistoryPanelQuickLookAnchor()

    private var searchTask: Task<Void, Never>?
    private var retryTask: Task<Void, Never>?
    private var previewTask: Task<Void, Never>?
    private var followTask: Task<Void, Never>?
    private var followID: UUID?
    private var prefetchingIDs: Set<UUID> = []
    private var cancellables: Set<AnyCancellable> = []
    private var retryCount = 0
    private var search = HistorySearchGeneration()
    private let pageSize = 120
    private var pagination = HistoryPagination()
    private var loadedSearch: HistoryPagination.Query?
    private var loadedRevision: Int?
    private var loadedPages = 0
    private var lastPanelEndedAt: Date?
    private var released = false

    private static let idleResetInterval: TimeInterval = 10 * 60

    private var currentSearch: HistoryPagination.Query {
        HistoryPagination.Query(
            text: query.trimmingCharacters(in: .whitespacesAndNewlines),
            favorites: favoritesOnly,
            kind: selectedKind,
            listID: listID
        )
    }

    var nextPage: HistoryPagination.Request? {
        guard loadedSearch == currentSearch, loadedRevision == runtime.historyRevision else { return nil }
        return pagination.next
    }

    init(runtime: AppRuntime) {
        self.runtime = runtime
        self.appearance = runtime.preferences.appearance
        runtime.$isReady
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.reload(immediate: true) }
            .store(in: &cancellables)
        runtime.$historyRevision
            .receive(on: RunLoop.main)
            .dropFirst()
            .sink { [weak self] _ in self?.reload(immediate: true) }
            .store(in: &cancellables)
        runtime.$workflowReady
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.reloadWorkflows() }
            .store(in: &cancellables)
        runtime.$preferences
            .map(\.appearance)
            .removeDuplicates()
            .receive(on: RunLoop.main)
            .sink { [weak self] in self?.appearance = $0 }
            .store(in: &cancellables)
    }

    func setAppearance(_ mode: NativeAppearanceMode) {
        runtime.updatePreferences { $0.appearance = mode }
    }

    var selectedEntry: HistoryEntry? {
        guard search.actionable != nil, let selection else { return nil }
        return rows.first { $0.id == selection }
    }

    func actionGeneration(for id: UUID) -> Int? {
        guard rows.contains(where: { $0.id == id }) else { return nil }
        return search.actionable
    }

    func allowsAction(_ generation: Int) -> Bool { search.allows(generation) }

    func prepareForPresentation(dockMode: Bool, pasteTargetName: String?) {
        self.isDockMode = dockMode
        self.pasteTargetName = pasteTargetName
        loadedSearch = nil
        loadedPages = 0
        if let ended = lastPanelEndedAt, Date().timeIntervalSince(ended) >= Self.idleResetInterval {
            query = ""
            favoritesOnly = false
            selectedKind = nil
            listID = nil
        }
        lastPanelEndedAt = nil
        error = nil
        status = ""
        copying = false
        editingTitleEntry = nil
        dismissBubblePreview()
        HistoryPanelSystemQuickLook.shared.close()
        commandHeld = NSEvent.modifierFlags.contains(.command)
        sessionID = UUID()
        reloadWorkflows()
        reload(immediate: true)

        if !dockMode || NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            dockRevealed = true
        } else {
            dockRevealed = false
            DispatchQueue.main.async { [weak self] in
                withMotion(.easeOut(duration: 0.25)) {
                    self?.dockRevealed = true
                }
            }
        }
    }

    func requestFocus() {
        focusToken += 1
    }

    func selectFilter(favorites: Bool = false, kind: HistoryKind? = nil, listID: String? = nil) {
        self.favoritesOnly = favorites
        self.selectedKind = kind
        self.listID = listID
        reload(immediate: true)
    }

    func recognizeImageText(_ entry: HistoryEntry) {
        guard let session = runtime.session else { return }
        showStatus("正在识别图片文字…", copying: true)
        Task { [weak self] in
            guard let self else { return }
            defer { self.finishCopy() }
            do {
                if entry.availability != .local, let devices = self.runtime.devices {
                    _ = await devices.fetchClipboard(historyID: entry.id)
                }
                _ = try await session.recognizeText(entry.id)
                self.runtime.historyChanged()
            } catch {
                self.showStatus(HistoryPresentation.recovery(error), error: true)
            }
        }
    }

    func copyRecognizedImageText(_ entry: HistoryEntry, onCopied: @escaping () -> Void) {
        guard let session = runtime.session else { return }
        Task { [weak self] in
            guard let self else { return }
            do {
                let detail = try? await session.detail(entry.id)
                let text = detail?.recognized?.text ?? entry.recognizedPreview ?? ""
                guard !text.isEmpty else {
                    self.showStatus("没有识别到可复制的图片文字。", error: true)
                    return
                }
                try self.runtime.copyRecognizedText(text)
                onCopied()
            } catch {
                self.showStatus(HistoryPresentation.recovery(error), error: true)
            }
        }
    }

    // MARK: - 来源设备与连接列表（对齐 v1 displaySource / peersMenu）

    func isRemote(_ entry: HistoryEntry) -> Bool {
        if let fp = entry.sourceDeviceFingerprint, let local = localDeviceFingerprint {
            return fp != local
        }
        return entry.availability != .local
    }

    func originDeviceName(for entry: HistoryEntry) -> String {
        guard let fp = entry.sourceDeviceFingerprint else {
            return entry.availability == .local ? "这台 Mac" : "其他设备"
        }
        if fp == localDeviceFingerprint {
            return "这台 Mac"
        }
        if let session = runtime.devices?.sessions.first(where: { $0.id.fingerprint == fp }) {
            let trimmed = session.peer.name.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return trimmed }
        }
        if let peer = runtime.devices?.peers.first(where: { $0.deviceID.fingerprint == fp }) {
            let trimmed = peer.name.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return trimmed }
        }
        return "远端设备 · \(fp.prefix(6))"
    }

    var peerOptions: [HistoryPanelPeerOption] {
        guard let devices = runtime.devices else { return [] }
        if !devices.sessions.isEmpty {
            return devices.sessions.map { session in
                let name = session.peer.name.trimmingCharacters(in: .whitespacesAndNewlines)
                return HistoryPanelPeerOption(
                    id: session.id,
                    name: name.isEmpty ? "设备 · \(session.id.fingerprint.prefix(6))" : name,
                    connected: session.clipboardAvailable && !session.clipboardBusy
                )
            }
        }
        return devices.peers.map { peer in
            let name = peer.name.trimmingCharacters(in: .whitespacesAndNewlines)
            return HistoryPanelPeerOption(
                id: peer.deviceID,
                name: name.isEmpty ? "设备 · \(peer.deviceID.fingerprint.prefix(6))" : name,
                connected: false
            )
        }
    }

    var workflowsEnabled: Bool {
        runtime.preferences.isFeatureEnabled(.workflows) && runtime.workflowReady
    }

    func reloadWorkflows() {
        guard runtime.workflowReady, let session = runtime.workflows else {
            workflows = []
            return
        }
        Task { [weak self] in
            guard let snapshot = try? await session.snapshot() else { return }
            self?.workflows = snapshot.definitions
        }
    }

    // MARK: - 查询与分页

    func reload(immediate: Bool) {
        guard !released else { return }
        searchTask?.cancel()
        retryTask?.cancel()
        retryTask = nil
        let filters = currentSearch
        let revision = runtime.historyRevision
        let filterUnchanged = filters == loadedSearch && search.actionable != nil
        let requestGeneration = filterUnchanged ? search.beginRefreshing() : search.begin()
        pagination.reset()
        let pages = filters == loadedSearch ? max(1, loadedPages) : 1
        let activeListID = filters.listID

        guard runtime.isReady, let session = runtime.session else {
            rows = []
            selection = nil
            loading = false
            status = runtime.startupError ?? "历史库正在打开…"
            error = runtime.startupError
            if runtime.startupError == nil, retryCount < 40 {
                retryCount += 1
                retryTask = Task { [weak self] in
                    try? await Task.sleep(for: .milliseconds(250))
                    guard !Task.isCancelled else { return }
                    self?.reload(immediate: true)
                }
            }
            return
        }

        retryCount = 0
        loading = true
        error = nil
        searchTask = Task { [weak self] in
            guard let self else { return }
            defer { if self.search.current == requestGeneration { self.loading = false } }
            do {
                if !immediate {
                    try await Task.sleep(for: .milliseconds(90))
                }
                async let fetchedLists = session.lists()
                async let localSource = session.source
                var found: [HistoryEntry] = []
                var nextOffset: Int? = 0
                var pageCount = 0
                while let offset = nextOffset, pageCount < pages {
                    let page = try await filters.page(in: session, size: self.pageSize, offset: offset)
                    guard self.search.current == requestGeneration, revision == self.runtime.historyRevision else { return }
                    found += page.rows
                    nextOffset = page.nextOffset
                    pageCount += 1
                }
                let loadedLists = (try? await fetchedLists) ?? self.lists
                let resolvedLocal = await localSource.fingerprint
                try Task.checkCancellation()
                guard self.search.current == requestGeneration, filters == self.currentSearch,
                      revision == self.runtime.historyRevision else { return }
                self.localDeviceFingerprint = resolvedLocal
                self.lists = loadedLists
                if let activeListID, !loadedLists.contains(where: { $0.id == activeListID }) {
                    self.listID = nil
                    self.reload(immediate: true)
                    return
                }
                self.search.publish(requestGeneration)
                self.loadedSearch = filters
                self.loadedRevision = revision
                self.loadedPages = pageCount
                self.pagination.publish(nextOffset: nextOffset, generation: requestGeneration)
                var unique = Set<UUID>()
                found = found.filter { unique.insert($0.id).inserted }
                self.rows = found
                if let previewing = self.previewingID, !found.contains(where: { $0.id == previewing }) {
                    self.dismissBubblePreview()
                }
                if let selected = self.selection, found.contains(where: { $0.id == selected }) {
                    // Keep the current selection across a refresh.
                } else {
                    self.selection = found.first?.id
                }
                self.status = found.isEmpty
                    ? (filters.text.isEmpty ? "还没有历史记录" : "没有匹配的历史")
                    : "\(found.count) 条历史"
            } catch is CancellationError {
            } catch {
                guard !self.released, self.search.current == requestGeneration else { return }
                if let activeListID, (try? await session.lists())?.contains(where: { $0.id == activeListID }) == false {
                    guard !self.released, self.search.current == requestGeneration else { return }
                    self.listID = nil
                    self.reload(immediate: true)
                    return
                }
                self.rows = []
                self.selection = nil
                let message = HistoryPresentation.recovery(error)
                self.error = message
                self.status = message
            }
        }
    }

    func loadNextPage(_ request: HistoryPagination.Request) async {
        guard !released, let session = runtime.session, let generation = search.actionable,
              request == nextPage, pagination.beginAppend(request) else { return }
        let filters = currentSearch
        loading = true
        defer {
            pagination.cancelAppend(request)
            if search.allows(generation) { loading = false }
        }
        do {
            let page = try await filters.page(in: session, size: pageSize, offset: request.offset)
            guard request == nextPage, let updated = pagination.append(page, for: request, to: rows) else { return }
            loadedPages += 1
            rows = updated
            error = nil
        } catch is CancellationError {
        } catch {
            guard request == nextPage else { return }
            showStatus(HistoryPresentation.recovery(error), error: true, copying: copying)
        }
    }

    // MARK: - 卡片选中、预取、四向导航与增删改

    func select(_ id: UUID, followPreview: Bool = true) {
        selection = id
        if error != nil, !copying {
            error = nil
        }
        if let entry = rows.first(where: { $0.id == id }) {
            prefetchRemoteIfNeeded(entry)
            if followPreview {
                if previewingID != nil {
                    followBubbleSelection(id)
                }
                HistoryPanelSystemQuickLook.shared.follow(entry: entry, runtime: runtime) { [weak self] msg in
                    self?.showStatus(msg, error: true)
                }
            }
        }
    }

    private func prefetchRemoteIfNeeded(_ entry: HistoryEntry) {
        guard entry.availability != .local, !prefetchingIDs.contains(entry.id),
              let devices = runtime.devices else { return }
        prefetchingIDs.insert(entry.id)
        let id = entry.id
        Task { [weak self] in
            let fetched = await devices.fetchClipboard(historyID: id, allowPreempt: false)
            self?.prefetchingIDs.remove(id)
            if fetched == true {
                self?.runtime.historyChanged()
            }
        }
    }

    func move(_ direction: HistoryMasonryNavigation.Direction, displayMode: ClipboardPresentation) {
        guard !rows.isEmpty else { return }
        let base = followID ?? previewingID ?? selection
        let targetID: UUID?
        if isDockMode {
            guard direction == .left || direction == .right else { return }
            let old = rows.firstIndex { $0.id == base } ?? 0
            let next = min(rows.count - 1, max(0, old + (direction == .right ? 1 : -1)))
            targetID = rows[next].id
        } else if displayMode == .grid {
            targetID = HistoryMasonryNavigation.target(
                entries: rows,
                selected: base,
                columnCount: 2,
                direction: direction
            )
        } else {
            guard direction == .up || direction == .down else { return }
            let old = rows.firstIndex { $0.id == base } ?? 0
            let next = min(rows.count - 1, max(0, old + (direction == .down ? 1 : -1)))
            targetID = rows[next].id
        }
        guard let targetID else { return }
        scrollRequestID = targetID
        select(targetID, followPreview: true)
    }

    func requestTitleEdit(_ entry: HistoryEntry) {
        editingTitleEntry = entry
    }

    func rename(_ id: UUID, title: String) {
        guard let session = runtime.session else { return }
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalized: String? = trimmed.isEmpty ? nil : trimmed
        Task { [weak self] in
            do {
                try await session.setTitle(id, title: normalized)
                self?.runtime.historyChanged()
            } catch {
                self?.showStatus(HistoryPresentation.recovery(error), error: true)
            }
        }
    }

    func toggleListMembership(_ entry: HistoryEntry, listID targetListID: String) {
        guard let session = runtime.session else { return }
        let isMember = entry.listIDs.contains(targetListID)
        Task { [weak self] in
            do {
                if isMember {
                    try await session.removeListMember(entry.id, from: targetListID)
                } else {
                    try await session.addListMember(entry.id, to: targetListID)
                }
                self?.runtime.historyChanged()
            } catch {
                self?.showStatus(HistoryPresentation.recovery(error), error: true)
            }
        }
    }

    func delete(_ id: UUID) {
        guard let session = runtime.session else { return }
        let currentIndex = rows.firstIndex { $0.id == id }
        let wasSelected = selection == id
        let fallbackID: UUID? = {
            guard let currentIndex else { return nil }
            let remaining = rows.filter { $0.id != id }
            guard !remaining.isEmpty else { return nil }
            return remaining[min(currentIndex, remaining.count - 1)].id
        }()
        if previewingID == id {
            dismissBubblePreview()
        }
        Task { [weak self] in
            do {
                try await session.remove(id)
                if wasSelected {
                    self?.selection = fallbackID
                }
                self?.runtime.historyChanged()
            } catch {
                self?.showStatus(HistoryPresentation.recovery(error), error: true)
            }
        }
    }

    func deleteSelected() {
        guard let entry = selectedEntry else { return }
        delete(entry.id)
    }

    // MARK: - 预览气泡与系统快速查看（对齐 v1 MenuBarClipboardView）

    func toggleSystemQuickLook() {
        guard let entry = selectedEntry else { return }
        dismissBubblePreview()
        HistoryPanelSystemQuickLook.shared.toggle(entry: entry, runtime: runtime) { [weak self] msg in
            self?.showStatus(msg, error: true)
        }
    }

    func previewFromMenu(_ entry: HistoryEntry, displayMode: ClipboardPresentation) {
        let gridMode = isDockMode || displayMode == .grid
        select(entry.id, followPreview: false)
        guard HistoryMasonryLayout.shouldPreview(entry, gridPresentation: gridMode) else { return }
        followBubbleSelection(entry.id)
    }

    @discardableResult
    func dismissBubblePreview() -> Bool {
        let wasActive = previewingID != nil || HistoryPanelQuickLookBubbleController.shared.isShown
        followTask?.cancel()
        followTask = nil
        followID = nil
        previewTask?.cancel()
        previewTask = nil
        previewingID = nil
        HistoryPanelQuickLookBubbleController.shared.close()
        return wasActive
    }

    private func followBubbleSelection(_ id: UUID) {
        guard followID != id else { return }
        if followID == nil, previewingID == id, HistoryPanelQuickLookBubbleController.shared.isShown { return }
        followTask?.cancel()
        previewTask?.cancel()
        followID = id
        let preferredEdge: NSRectEdge = isDockMode ? .minY : .minX
        followTask = Task { @MainActor [weak self] in
            for _ in 0..<15 {
                guard let self, !Task.isCancelled, self.followID == id,
                      self.rows.contains(where: { $0.id == id }) else { return }
                if let view = self.previewAnchor.view as? HistoryPanelQuickLookAnchorNSView,
                   view.entryID == id, view.window != nil, !view.historyPreviewVisibleRect.isEmpty {
                    self.followID = nil
                    self.followTask = nil
                    self.presentBubblePreview(id, from: view, preferredEdge: preferredEdge)
                    return
                }
                try? await Task.sleep(for: .milliseconds(30))
            }
            guard let self, !Task.isCancelled, self.followID == id else { return }
            self.followID = nil
            self.followTask = nil
            if self.previewingID != id {
                self.dismissBubblePreview()
            }
        }
    }

    private func presentBubblePreview(_ id: UUID, from anchor: NSView, preferredEdge: NSRectEdge) {
        guard let entry = rows.first(where: { $0.id == id }),
              runtime.session != nil, anchor.window != nil else { return }
        guard previewingID != id || !HistoryPanelQuickLookBubbleController.shared.isAnchored(to: anchor) else { return }
        previewTask?.cancel()
        previewingID = id

        let hasImage = HistoryMasonryLayout.hasImage(entry)
        let cachedImage = hasImage
            ? (HistoryThumbnailCache.shared.cached(id, maxPixelSize: 480)
                ?? HistoryThumbnailCache.shared.cached(id, maxPixelSize: 320))
            : nil
        let immediateText: String? = {
            guard !hasImage else { return nil }
            let trimmed = entry.preview.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : entry.preview
        }()
        let isPlaceholder = cachedImage == nil && immediateText == nil
        showBubble(
            text: immediateText ?? (isPlaceholder ? "正在加载预览…" : nil),
            image: cachedImage,
            id: id,
            from: anchor,
            preferredEdge: preferredEdge,
            lockSize: !isPlaceholder
        )

        previewTask = Task { @MainActor [weak self] in
            guard let self, let session = self.runtime.session else { return }
            var detail = try? await session.detail(id)
            if detail == nil, entry.availability != .local, let devices = self.runtime.devices {
                if await devices.fetchClipboard(historyID: id) == true {
                    detail = try? await session.detail(id)
                }
            }
            guard !Task.isCancelled, self.previewingID == id else { return }
            guard anchor.window != nil else {
                self.dismissBubblePreview()
                return
            }
            let fullImage = detail?.thumbnail.flatMap(NSImage.init(data:)) ?? cachedImage
            let fullText = detail?.text ?? immediateText
            if fullImage == nil && (fullText?.isEmpty ?? true) {
                self.showBubble(
                    text: "暂时无法预览此内容",
                    image: nil,
                    id: id,
                    from: anchor,
                    preferredEdge: preferredEdge,
                    lockSize: false
                )
            } else {
                self.showBubble(
                    text: fullText,
                    image: fullImage,
                    id: id,
                    from: anchor,
                    preferredEdge: preferredEdge,
                    lockSize: true
                )
            }
        }
    }

    private func showBubble(
        text: String?,
        image: NSImage?,
        id: UUID,
        from anchor: NSView,
        preferredEdge: NSRectEdge,
        lockSize: Bool
    ) {
        let controller = HistoryPanelQuickLookBubbleController.shared
        controller.update(text: text, image: image)
        let displayMode = HistoryPanelView.currentDisplayMode()
        controller.present(
            entryID: id,
            from: anchor,
            preferredEdge: preferredEdge,
            lockSize: lockSize,
            navigate: { [weak self] keyCode in
                guard let self else { return }
                switch keyCode {
                case 49: self.toggleSystemQuickLook()
                case 123: self.move(.left, displayMode: displayMode)
                case 124: self.move(.right, displayMode: displayMode)
                case 125: self.move(.down, displayMode: displayMode)
                default: self.move(.up, displayMode: displayMode)
                }
            },
            dismiss: { [weak self] in
                self?.previewingID = nil
            }
        )
    }

    // MARK: - 状态与生命周期

    func showStatus(_ message: String, error: Bool = false, copying: Bool = false) {
        status = message
        self.error = error ? message : nil
        self.copying = copying
    }

    func finishCopy() { copying = false }

    func resetTransientState() {
        search.begin()
        pagination.reset()
        searchTask?.cancel()
        retryTask?.cancel()
        searchTask = nil
        retryTask = nil
        dismissBubblePreview()
        HistoryPanelSystemQuickLook.shared.close()
        editingTitleEntry = nil
        loading = false
        commandHeld = false
        copying = false
        dockRevealed = false
        lastPanelEndedAt = Date()
    }

    func release() {
        released = true
        resetTransientState()
        cancellables.removeAll()
        rows = []
        lists = []
        workflows = []
        selection = nil
    }
}

struct HistoryPanelView: View {
    @ObservedObject var model: HistoryPanelModel
    let onCopy: (UUID) -> Void
    let onPaste: (UUID) -> Void
    let onPastePlainText: (UUID) -> Void
    let onSave: (HistoryEntry) -> Void
    let onEditContent: (HistoryEntry, NSPoint?) -> Void
    let onOpenInPreview: (HistoryEntry) -> Void
    let onSendToPeer: (HistoryEntry, DeviceID) -> Void
    let onRunWorkflow: (HistoryEntry, WorkflowDefinition) -> Void
    let onToggleLayout: () -> Void
    let onOpenMainWindow: () -> Void
    let onOpenSettings: () -> Void
    let onFeedback: () -> Void
    let onQuit: () -> Void
    let onClose: () -> Void

    /// Gallery-only override so `--ui-gallery` can render vertical masonry deterministically.
    static var galleryDisplayModeOverride: ClipboardPresentation?

    static func currentDisplayMode() -> ClipboardPresentation {
        if let override = galleryDisplayModeOverride { return override }
        let raw = UserDefaults.standard.string(forKey: "deskfuse.clipboard.displayMode") ?? ClipboardPresentation.list.rawValue
        return ClipboardPresentation(rawValue: raw) ?? .list
    }

    @AppStorage("deskfuse.clipboard.displayMode") private var displayModeRaw = ClipboardPresentation.list.rawValue
    @FocusState private var searchFocused: Bool
    @Namespace private var panelMotionNamespace
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var displayMode: ClipboardPresentation {
        if let override = Self.galleryDisplayModeOverride { return override }
        return ClipboardPresentation(rawValue: displayModeRaw) ?? .list
    }

    private func setDisplayMode(_ next: ClipboardPresentation) {
        displayModeRaw = next.rawValue
    }

    var body: some View {
        ZStack(alignment: .top) {
            Group {
                if model.isDockMode {
                    dockLayout
                } else {
                    columnLayout
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .modifier(HistoryPanelChrome(dock: model.isDockMode))
            .offset(y: model.isDockMode && !model.dockRevealed ? 320 : 0)

            dockStatusToast
        }
        .sheet(item: Binding(
            get: { model.editingTitleEntry.map(TitleSheetItem.init(entry:)) },
            set: { if $0 == nil { model.editingTitleEntry = nil } }
        )) { item in
            HistoryPanelTitleEditor(title: item.entry.title) { updated in
                model.rename(item.entry.id, title: updated)
            }
        }
        .onChange(of: model.focusToken) { _, _ in
            searchFocused = true
        }
        .onChange(of: model.sessionID) { _, _ in
            searchFocused = false
        }
    }

    private struct TitleSheetItem: Identifiable {
        let entry: HistoryEntry
        var id: UUID { entry.id }
    }

    // MARK: - 竖版浮窗（与 v1 MenuBarClipboardView columnLayout 对齐）

    private var columnLayout: some View {
        VStack(spacing: 0) {
            columnHeader
            DFDivider()
            columnBody
            if model.error != nil || model.copying {
                DFDivider()
                columnStatusBanner
            }
        }
    }

    private var columnHeader: some View {
        VStack(spacing: 10) {
            HStack(spacing: 10) {
                DFIcon(.clipboard, size: 17, lineWidth: 1.8)
                Text("最近剪贴板")
                    .font(DFType.title)
                Spacer(minLength: 4)
                displayModePicker
                moreMenu
            }

            searchField(width: nil, height: DFMetrics.controlHeight)

            filterTabs
        }
        .padding(.horizontal, 16)
        .padding(.top, 14)
        .padding(.bottom, 12)
    }

    private var displayModePicker: some View {
        HStack(spacing: 2) {
            ForEach(ClipboardPresentation.allCases, id: \.self) { value in
                let active = displayMode == value
                Button {
                    withMotion(DFMotion.snappy) { setDisplayMode(value) }
                } label: {
                    DFIcon(value == .list ? .list : .grid, size: 14)
                        .frame(width: 32, height: 28)
                        .foregroundStyle(active ? DFPalette.accent : DFPalette.secondaryText(scheme))
                        .background {
                            if active {
                                let indicator = RoundedRectangle(cornerRadius: DFRadius.control, style: .continuous)
                                indicator
                                    .fill(DFPalette.elevated(scheme))
                                    .overlay {
                                        indicator.strokeBorder(DFPalette.line(scheme).opacity(0.55), lineWidth: DFMetrics.hairline)
                                    }
                                    .shadow(color: DFShadow.rowColor, radius: DFShadow.rowRadius, y: DFShadow.rowY)
                                    .modifier(PanelOptionalMatchedGeometry(
                                        id: "displayMode",
                                        namespace: panelMotionNamespace,
                                        enabled: !reduceMotion
                                    ))
                            }
                        }
                        .contentShape(RoundedRectangle(cornerRadius: DFRadius.control, style: .continuous))
                }
                .buttonStyle(.dfPressScale)
                .accessibilityLabel(value.title)
                .accessibilityAddTraits(active ? .isSelected : [])
            }
        }
        .padding(2)
        .background(
            DFPalette.control(scheme),
            in: RoundedRectangle(cornerRadius: DFRadius.control, style: .continuous)
        )
    }

    private var columnBody: some View {
        let positions = Dictionary(
            model.rows.enumerated().map { ($0.element.id, $0.offset) },
            uniquingKeysWith: { first, _ in first }
        )
        return ScrollViewReader { proxy in
            Group {
                if model.rows.isEmpty {
                    ScrollView {
                        emptyState
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 48)
                    }
                    .scrollIndicators(.never)
                } else if displayMode == .grid {
                    ScrollView {
                        HistoryPanelMasonryGrid(entries: model.rows, columnCount: 2) { entry in
                            let selected = model.selection == entry.id
                            HistoryPanelGridCard(
                                entry: entry,
                                selected: selected,
                                index: positions[entry.id] ?? 99,
                                showShortcut: model.commandHeld,
                                sessionID: model.sessionID,
                                session: model.runtime.session,
                                menuContext: menuContext(for: entry, gridMode: true),
                                onSelect: {
                                    searchFocused = false
                                    model.select(entry.id)
                                },
                                onPaste: {
                                    searchFocused = false
                                    model.select(entry.id, followPreview: false)
                                    onPaste(entry.id)
                                },
                                onEditTitle: {
                                    model.requestTitleEdit(entry)
                                }
                            )
                            .background {
                                if selected {
                                    HistoryPanelQuickLookAnchorView(anchor: model.previewAnchor, entryID: entry.id)
                                }
                            }
                        }
                        .historyInfiniteScroll(model.nextPage, load: model.loadNextPage)
                    }
                    .scrollIndicators(.never)
                } else {
                    ScrollView {
                        LazyVStack(spacing: 3) {
                            ForEach(Array(model.rows.enumerated()), id: \.element.id) { index, entry in
                                let selected = model.selection == entry.id
                                HistoryPanelRow(
                                    entry: entry,
                                    originDeviceName: model.originDeviceName(for: entry),
                                    index: index,
                                    selected: selected,
                                    showShortcut: model.commandHeld,
                                    sessionID: model.sessionID,
                                    session: model.runtime.session,
                                    menuContext: menuContext(for: entry, gridMode: false),
                                    onSelect: {
                                        searchFocused = false
                                        model.select(entry.id)
                                    },
                                    onPaste: {
                                        searchFocused = false
                                        model.select(entry.id, followPreview: false)
                                        onPaste(entry.id)
                                    }
                                )
                                .background {
                                    if selected {
                                        HistoryPanelQuickLookAnchorView(anchor: model.previewAnchor, entryID: entry.id)
                                    }
                                }
                                .id(entry.id)
                            }
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 10)
                        .historyInfiniteScroll(model.nextPage, load: model.loadNextPage)
                    }
                    .scrollIndicators(.never)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .onChange(of: model.scrollRequestID) { _, id in
                guard let id, !model.isDockMode else { return }
                withMotion(.easeOut(duration: 0.15)) {
                    proxy.scrollTo(id, anchor: .center)
                }
            }
        }
    }

    private var columnStatusBanner: some View {
        HStack(spacing: DFSpace.s) {
            if let error = model.error {
                DFIcon(.alert, size: 12)
                    .foregroundStyle(DFPalette.warning)
                Text(error)
                    .font(DFType.caption)
                    .foregroundStyle(DFPalette.warning)
                    .lineLimit(2)
            } else if model.copying {
                ProgressView().controlSize(.mini)
                Text(model.status)
                    .font(DFType.caption)
                    .dfSecondaryText()
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    // MARK: - 底部横版浮窗（与 v1 MenuBarClipboardView dockLayout / ClipboardDockCard 对齐）

    private var dockLayout: some View {
        VStack(spacing: 0) {
            dockNavigation
            DFDivider()
            dockRail
        }
    }

    private var dockNavigation: some View {
        HStack(spacing: 10) {
            searchField(width: 236, height: 28)
            Rectangle()
                .fill(DFPalette.line(scheme))
                .frame(width: 1, height: 18)
            filterTabs
            Spacer(minLength: 8)
            moreMenu
        }
        .padding(.horizontal, 14)
        .frame(height: 44)
    }

    private var dockRail: some View {
        ScrollViewReader { proxy in
            Group {
                if model.rows.isEmpty {
                    emptyState
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ScrollView(.horizontal) {
                        LazyHStack(alignment: .top, spacing: 10) {
                            ForEach(Array(model.rows.enumerated()), id: \.element.id) { index, entry in
                                let selected = model.selection == entry.id
                                HistoryDockCard(
                                    entry: entry,
                                    index: index,
                                    selected: selected,
                                    showShortcut: model.commandHeld,
                                    sessionID: model.sessionID,
                                    session: model.runtime.session,
                                    menuContext: menuContext(for: entry, gridMode: true),
                                    onSelect: {
                                        searchFocused = false
                                        model.select(entry.id)
                                    },
                                    onPaste: {
                                        searchFocused = false
                                        model.select(entry.id, followPreview: false)
                                        onPaste(entry.id)
                                    },
                                    onEditTitle: {
                                        model.requestTitleEdit(entry)
                                    }
                                )
                                .frame(width: 264, height: 228)
                                .background {
                                    if selected {
                                        HistoryPanelQuickLookAnchorView(anchor: model.previewAnchor, entryID: entry.id)
                                    }
                                }
                                .id(entry.id)
                            }
                        }
                        .padding(.horizontal, 16)
                        .padding(.top, 10)
                        .padding(.bottom, 12)
                        .historyInfiniteScroll(model.nextPage, axis: .horizontal, load: model.loadNextPage)
                    }
                    .scrollIndicators(.never)
                    .id(model.sessionID)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .onChange(of: model.scrollRequestID) { _, id in
                guard let id, model.isDockMode else { return }
                withMotion(.easeOut(duration: 0.15)) {
                    proxy.scrollTo(id, anchor: .center)
                }
            }
        }
    }

    @ViewBuilder private var dockStatusToast: some View {
        if model.isDockMode, let message = dockStatusMessage {
            HStack(spacing: 6) {
                if model.copying {
                    ProgressView().controlSize(.mini)
                } else {
                    DFIcon(.alert, size: 12)
                        .foregroundStyle(DFPalette.warning)
                }
                Text(message)
                    .font(DFType.caption)
                    .lineLimit(1)
                    .foregroundStyle(Color.primary)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 5)
            .background(DFPalette.elevated(scheme), in: Capsule())
            .overlay { Capsule().strokeBorder(DFPalette.line(scheme), lineWidth: DFMetrics.hairline) }
            .shadow(color: DFShadow.hoverColor, radius: 10, y: 4)
            .padding(.top, 50)
            .transition(.opacity)
            .allowsHitTesting(false)
        }
    }

    private var dockStatusMessage: String? {
        if let error = model.error { return error }
        if model.copying { return model.status }
        return nil
    }

    // MARK: - 卡片右键菜单上下文与共享控件

    private func menuContext(for entry: HistoryEntry, gridMode: Bool) -> HistoryPanelMenuContext {
        HistoryPanelMenuContext(
            entry: entry,
            originDeviceName: model.originDeviceName(for: entry),
            isRemote: model.isRemote(entry),
            lists: model.lists,
            peers: model.peerOptions,
            workflowsEnabled: model.workflowsEnabled,
            workflows: model.workflows,
            pasteTargetName: model.pasteTargetName,
            showsPreview: HistoryMasonryLayout.shouldPreview(entry, gridPresentation: gridMode),
            onSelect: {
                searchFocused = false
                model.select(entry.id)
            },
            onCopy: { onCopy(entry.id) },
            onPaste: { onPaste(entry.id) },
            onPastePlainText: { onPastePlainText(entry.id) },
            onCopyImageText: {
                model.copyRecognizedImageText(entry) {
                    onClose()
                }
            },
            onRecognizeImageText: {
                model.recognizeImageText(entry)
            },
            onEditTitle: { model.requestTitleEdit(entry) },
            onSave: { onSave(entry) },
            onEditContent: { point in onEditContent(entry, point) },
            onOpenInPreview: { onOpenInPreview(entry) },
            onToggleList: { targetList in model.toggleListMembership(entry, listID: targetList) },
            onDelete: { model.delete(entry.id) },
            onPreview: { model.previewFromMenu(entry, displayMode: displayMode) },
            onSendToPeer: { peerID in onSendToPeer(entry, peerID) },
            onRunWorkflow: { flow in onRunWorkflow(entry, flow) }
        )
    }

    private func searchField(width: CGFloat?, height: CGFloat) -> some View {
        HStack(spacing: 7) {
            DFIcon(.search, size: 13)
                .dfSecondaryText()
            TextField("搜索最近内容", text: $model.query)
                .textFieldStyle(.plain)
                .focused($searchFocused)
                .font(DFType.body)
                .onSubmit {
                    if let entry = model.selectedEntry {
                        onPaste(entry.id)
                    }
                }
            if model.query.isEmpty {
                Text("⌘ F")
                    .font(DFType.tiny.weight(.medium))
                    .foregroundStyle(DFPalette.tertiaryText(scheme))
                    .padding(.horizontal, 5)
                    .padding(.vertical, 2)
                    .background(
                        DFPalette.control(scheme),
                        in: RoundedRectangle(cornerRadius: DFRadius.small, style: .continuous)
                    )
                    .opacity(model.commandHeld ? 1 : 0)
                    .accessibilityHidden(!model.commandHeld)
            } else {
                Button { model.query = "" } label: {
                    DFIcon(.xCircle, size: 13)
                        .frame(width: 24, height: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(DFPalette.secondaryText(scheme))
                .accessibilityLabel("清除搜索")
            }
        }
        .padding(.horizontal, 10)
        .frame(width: width, height: height)
        .frame(maxWidth: width == nil ? .infinity : nil)
        .background(
            model.isDockMode ? DFPalette.control(scheme) : DFPalette.surface(scheme),
            in: RoundedRectangle(cornerRadius: DFRadius.control, style: .continuous)
        )
        .overlay {
            RoundedRectangle(cornerRadius: DFRadius.control, style: .continuous)
                .strokeBorder(
                    searchFocused ? DFPalette.accent : DFPalette.line(scheme),
                    lineWidth: searchFocused ? 1.25 : DFMetrics.hairline
                )
        }
        .animation(reduceMotion ? nil : DFMotion.snappy, value: searchFocused)
    }

    private var activeFilterKey: String {
        if let listID = model.listID { return "list:\(listID)" }
        if model.favoritesOnly { return "favorites" }
        if model.selectedKind == .image { return "image" }
        return "all"
    }

    private var filterTabs: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 6) {
                tabPill(
                    key: "all",
                    title: "全部",
                    active: activeFilterKey == "all",
                    action: { withMotion(DFMotion.snappy) { model.selectFilter() } }
                )
                tabPill(
                    key: "image",
                    title: "图片",
                    active: activeFilterKey == "image",
                    action: { withMotion(DFMotion.snappy) { model.selectFilter(kind: .image) } }
                )
                tabPill(
                    key: "favorites",
                    title: "收藏",
                    active: activeFilterKey == "favorites",
                    action: { withMotion(DFMotion.snappy) { model.selectFilter(favorites: true) } }
                )
                ForEach(model.lists, id: \.id) { list in
                    let key = "list:\(list.id)"
                    tabPill(
                        key: key,
                        title: list.name,
                        active: activeFilterKey == key,
                        action: { withMotion(DFMotion.snappy) { model.selectFilter(listID: list.id) } }
                    )
                }
            }
            .padding(.vertical, 2)
        }
        .scrollIndicators(.never)
        .frame(maxWidth: .infinity, minHeight: 28, maxHeight: 30, alignment: .leading)
    }

    private func tabPill(key: String, title: String, active: Bool, action: @escaping () -> Void) -> some View {
        HistoryPanelTabPill(
            title: title,
            active: active,
            reduceMotion: reduceMotion,
            namespace: panelMotionNamespace,
            action: action
        )
    }

    private var moreMenu: some View {
        Menu {
            Button("查看全部") {
                onClose()
                onOpenMainWindow()
            }
            Divider()
            Button(model.isDockMode ? "切换为竖版面板" : "切换为横版面板") {
                onToggleLayout()
            }
            Menu("外观") {
                Picker("外观", selection: Binding(
                    get: { model.appearance },
                    set: { model.setAppearance($0) }
                )) {
                    ForEach(NativeAppearanceMode.allCases) { mode in
                        Label(mode.title, systemImage: mode.symbol)
                            .tag(mode)
                    }
                }
                .pickerStyle(.inline)
                .labelsHidden()
            }
            Divider()
            Button("打开 DeskFuse") {
                onClose()
                onOpenMainWindow()
            }
            Button("设置…") {
                onClose()
                onOpenSettings()
            }
            Button("反馈问题…") {
                onClose()
                onFeedback()
            }
            Divider()
            Button("退出 DeskFuse") {
                onQuit()
            }
        } label: {
            HistoryPanelMoreIcon()
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .accessibilityLabel("更多操作")
    }

    private var emptyState: some View {
        let hasFilter = !model.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || model.favoritesOnly
            || model.selectedKind != nil
            || model.listID != nil
        return VStack(spacing: DFSpace.s) {
            DFIcon(hasFilter ? .search : .clipboard, size: 28, lineWidth: 1.3)
                .dfSecondaryText()
            Text(hasFilter ? "没有匹配内容" : "还没有剪贴板记录")
                .font(DFType.section)
            Text(hasFilter ? "试试其他关键词，或清除筛选" : "复制文字、图片或文件后，会显示在这里")
                .font(DFType.caption)
                .dfSecondaryText()
            if hasFilter {
                Button("清除筛选") {
                    model.query = ""
                    model.selectFilter()
                }
                .buttonStyle(.df(.secondary, compact: true))
                .padding(.top, DFSpace.xxs)
            }
        }
    }
}

// MARK: - 共享卡片图片视图（与 v1 ClipboardCardImage 完全一致）

/// 按图片自身比例展示，不加外框底色盒；未加载或不可用时用 16:10 占位框。
private struct HistoryPanelCardImage: View {
    let image: NSImage?
    let loading: Bool
    let maxHeight: CGFloat
    let unavailable: String

    private static let placeholderAspect: CGFloat = 16 / 10

    var body: some View {
        Group {
            if let image, image.size.width > 1, image.size.height > 1 {
                Image(nsImage: image)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(image.size, contentMode: .fit)
                    .frame(maxWidth: .infinity, maxHeight: maxHeight)
            } else {
                ZStack {
                    RoundedRectangle(cornerRadius: DFRadius.control, style: .continuous)
                        .fill(Color(nsColor: .quaternaryLabelColor).opacity(0.25))
                    if loading {
                        ProgressView().controlSize(.small)
                    } else {
                        Label(unavailable, systemImage: "photo.badge.exclamationmark")
                            .font(DFType.caption)
                            .dfSecondaryText()
                    }
                }
                .aspectRatio(Self.placeholderAspect, contentMode: .fit)
                .frame(maxWidth: .infinity, maxHeight: maxHeight)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: DFRadius.control, style: .continuous))
        .fixedSize(horizontal: false, vertical: true)
    }
}

// MARK: - 竖版列表行（与 v1 MenuBarClipboardRow + ClipboardRecordLabel 完全一致）

private struct HistoryPanelRow: View {
    let entry: HistoryEntry
    let originDeviceName: String
    let index: Int
    let selected: Bool
    let showShortcut: Bool
    let sessionID: UUID
    let session: HistorySession?
    let menuContext: HistoryPanelMenuContext
    let onSelect: () -> Void
    let onPaste: () -> Void

    @State private var thumbnail: NSImage?
    @State private var hovering = false
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var hasImage: Bool { HistoryMasonryLayout.hasImage(entry) }
    private var remoteUnavailable: Bool { entry.availability != .local }
    private var customTitle: String? {
        let trimmed = entry.title.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
    private var previewSnippet: String? {
        let trimmed = entry.preview.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    var body: some View {
        HStack(spacing: 12) {
            leadingVisual
                .frame(width: 42, height: 42)
                .clipShape(RoundedRectangle(cornerRadius: DFRadius.control, style: .continuous))
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 4) {
                Text(customTitle ?? HistoryMasonryLayout.panelClipboardTitle(entry))
                    .font(customTitle != nil ? DFType.bodyMedium.weight(.semibold) : DFType.bodyMedium)
                    .foregroundStyle(.primary)
                    .lineLimit(customTitle != nil ? 1 : 2)
                    .truncationMode(.tail)
                    .multilineTextAlignment(.leading)

                if customTitle != nil, let previewSnippet, previewSnippet != customTitle {
                    Text(previewSnippet)
                        .font(DFType.detail)
                        .dfSecondaryText()
                        .lineLimit(1)
                        .truncationMode(.tail)
                }

                Text("来自 \(originDeviceName)")
                    .font(DFType.caption)
                    .dfSecondaryText()
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            VStack(alignment: .trailing, spacing: 14) {
                HStack(spacing: 4) {
                    if entry.ocrMatched {
                        Image(systemName: "text.viewfinder")
                            .font(DFType.caption)
                            .foregroundStyle(.secondary)
                    }
                    if remoteUnavailable {
                        Image(systemName: "arrow.down.circle")
                            .font(DFType.caption)
                            .foregroundStyle(.secondary)
                    }
                    Text(HistoryPanelClock.format(milliseconds: entry.lastUsedMilliseconds))
                        .font(DFType.caption)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
                if index < 9 {
                    Text("⌘ \(index + 1)")
                        .font(DFType.caption.weight(.medium))
                        .monospacedDigit()
                        .foregroundStyle(DFPalette.secondaryText(scheme))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(
                            DFPalette.control(scheme),
                            in: RoundedRectangle(cornerRadius: DFRadius.badge, style: .continuous)
                        )
                        .opacity(showShortcut ? 1 : 0)
                        .accessibilityHidden(!showShortcut)
                }
            }
            .fixedSize(horizontal: true, vertical: false)
        }
        .foregroundStyle(.primary)
        .padding(.horizontal, 10)
        .padding(.vertical, 10)
        .frame(minHeight: 64)
        .background(
            selected ? DFPalette.selectedSurface(scheme) : (hovering ? DFPalette.surface(scheme).opacity(0.85) : Color.clear),
            in: RoundedRectangle(cornerRadius: DFRadius.control, style: .continuous)
        )
        .overlay {
            RoundedRectangle(cornerRadius: DFRadius.control, style: .continuous)
                .strokeBorder(
                    selected ? DFPalette.accent.opacity(0.55) : (hovering ? DFPalette.line(scheme).opacity(0.6) : Color.clear),
                    lineWidth: selected ? 1.25 : DFMetrics.hairline
                )
        }
        .animation(reduceMotion ? nil : DFMotion.snappy, value: hovering)
        .animation(reduceMotion ? nil : DFMotion.snappy, value: selected)
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .onTapGesture(perform: onSelect)
        .simultaneousGesture(TapGesture(count: 2).onEnded { onPaste() })
        .historyPanelContextMenu(menuContext)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(customTitle ?? HistoryMasonryLayout.panelClipboardTitle(entry))
        .accessibilityAddTraits(selected ? .isSelected : [])
        .task(id: "\(entry.id.uuidString)-\(entry.lastUsedMilliseconds)-\(sessionID.uuidString)-\(entry.availability)") {
            await loadThumbnail()
        }
        .onDisappear { thumbnail = nil }
    }

    @ViewBuilder private var leadingVisual: some View {
        if hasImage, let thumbnail {
            Image(nsImage: thumbnail)
                .resizable()
                .aspectRatio(contentMode: .fill)
        } else {
            ZStack {
                RoundedRectangle(cornerRadius: DFRadius.control, style: .continuous)
                    .fill(Color.primary.opacity(0.035))
                if let icon = ClipboardAppInfoCache.shared.icon(for: entry.sourceAppID) {
                    Image(nsImage: icon)
                        .resizable()
                        .scaledToFit()
                        .padding(6)
                } else {
                    Image(systemName: HistoryDisplay.symbol(HistoryDisplay.kind(entry)))
                        .font(DFType.pageTitle.weight(.regular))
                        .dfSecondaryText()
                }
            }
        }
    }

    @MainActor
    private func loadThumbnail() async {
        guard hasImage else { thumbnail = nil; return }
        if let cached = HistoryThumbnailCache.shared.cached(entry.id, maxPixelSize: 320) {
            thumbnail = cached
            return
        }
        thumbnail = nil
        guard entry.availability == .local, let session else { return }
        let loaded = await HistoryThumbnailCache.shared.thumbnail(for: entry.id, session: session, maxPixelSize: 320)
        guard !Task.isCancelled else { return }
        thumbnail = loaded
    }
}

// MARK: - 竖版瀑布流网格与卡片（与 v1 ClipboardMasonryGrid + MenuBarClipboardCard 完全一致）

private struct HistoryPanelMasonryGrid<Card: View>: View {
    let entries: [HistoryEntry]
    let columnCount: Int
    @ViewBuilder let card: (HistoryEntry) -> Card

    var body: some View {
        let columns = HistoryMasonryLayout.panelColumns(for: entries, columnCount: columnCount)
        HStack(alignment: .top, spacing: 12) {
            ForEach(columns.indices, id: \.self) { index in
                LazyVStack(spacing: 12) {
                    ForEach(columns[index], id: \.id) { entry in
                        card(entry)
                            .id(entry.id)
                            .transition(.opacity)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .top)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .animation(DFMotion.snappy, value: entries.map(\.id))
    }
}

private struct HistoryPanelGridCard: View {
    let entry: HistoryEntry
    let selected: Bool
    let index: Int
    let showShortcut: Bool
    let sessionID: UUID
    let session: HistorySession?
    let menuContext: HistoryPanelMenuContext
    let onSelect: () -> Void
    let onPaste: () -> Void
    let onEditTitle: () -> Void

    @State private var thumbnail: NSImage?
    @State private var loading = false
    @State private var hovering = false
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private static let maxContentHeight: CGFloat = 160

    private var hasImage: Bool { HistoryMasonryLayout.hasImage(entry) }
    private var remoteUnavailable: Bool { entry.availability != .local }
    private var customTitle: String? {
        let trimmed = entry.title.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
    private var gridKindKey: String {
        if entry.formats.contains(FinderHistoryReference.format) { return "file" }
        if hasImage { return "image" }
        if HistoryCardKind.linkURL(in: entry.preview.trimmingCharacters(in: .whitespacesAndNewlines)) != nil { return "link" }
        return "text"
    }
    private var gridKindSymbol: String {
        switch gridKindKey {
        case "file": "doc"
        case "image": "photo"
        case "link": "link"
        default: "text.alignleft"
        }
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: DFRadius.card, style: .continuous)
        ZStack(alignment: .topLeading) {
            shape
                .fill(selected ? DFPalette.selectedSurface(scheme) : DFPalette.surface(scheme))
                .overlay(alignment: .bottomTrailing) { watermark }
                .clipShape(shape)

            VStack(spacing: 0) {
                if let customTitle {
                    Text(customTitle)
                        .font(DFType.bodyMedium.weight(.semibold))
                        .foregroundStyle(Color.primary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .frame(maxWidth: .infinity, alignment: .center)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 8)
                        .background(selected ? DFPalette.accent.opacity(scheme == .dark ? 0.22 : 0.12) : DFPalette.control(scheme))
                        .overlay(alignment: .bottom) {
                            Rectangle()
                                .fill(selected ? DFPalette.accent.opacity(0.24) : DFPalette.line(scheme).opacity(0.65))
                                .frame(height: DFMetrics.hairline)
                        }
                        .contentShape(Rectangle())
                        .onTapGesture(perform: onSelect)
                        .highPriorityGesture(TapGesture(count: 2).onEnded { onEditTitle() })
                }

                VStack(alignment: .leading, spacing: 10) {
                    content
                    if remoteUnavailable && !hasImage {
                        Text("使用时从来源设备获取")
                            .font(DFType.caption)
                            .foregroundStyle(.secondary)
                    }
                    metadata
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
                .onTapGesture(perform: onSelect)
                .simultaneousGesture(TapGesture(count: 2).onEnded { onPaste() })
            }
        }
        .clipShape(shape)
        .overlay {
            shape.strokeBorder(
                selected ? DFPalette.accent : (hovering ? DFPalette.accent.opacity(0.45) : DFPalette.border),
                lineWidth: selected ? DFMetrics.selectionStroke : (hovering ? 1.0 : DFMetrics.hairline + 0.25)
            )
        }
        .shadow(
            color: hovering && !selected ? DFShadow.hoverColor : DFShadow.color,
            radius: hovering && !selected ? DFShadow.hoverRadius : DFShadow.radius,
            y: hovering && !selected ? DFShadow.hoverY : DFShadow.y
        )
        .offset(y: hovering && !selected && !reduceMotion ? -1 : 0)
        .animation(reduceMotion ? nil : DFMotion.snappy, value: hovering)
        .animation(reduceMotion ? nil : DFMotion.snappy, value: selected)
        .contentShape(shape)
        .onHover { hovering = $0 }
        .historyPanelContextMenu(menuContext)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(customTitle ?? HistoryMasonryLayout.panelClipboardTitle(entry))
        .accessibilityAddTraits(selected ? .isSelected : [])
        .task(id: "\(entry.id.uuidString)-\(entry.lastUsedMilliseconds)-\(sessionID.uuidString)-\(entry.availability)") {
            await loadThumbnail()
        }
        .onDisappear { thumbnail = nil; loading = false }
    }

    @ViewBuilder private var content: some View {
        if hasImage {
            HistoryPanelCardImage(
                image: thumbnail,
                loading: loading,
                maxHeight: Self.maxContentHeight,
                unavailable: remoteUnavailable ? "待获取图片" : "图片不可用"
            )
        } else {
            Text(HistoryMasonryLayout.panelClipboardTitle(entry))
                .font(DFType.body)
                .lineSpacing(2)
                .lineLimit(4)
                .truncationMode(.tail)
                .multilineTextAlignment(.leading)
                .foregroundStyle(Color(nsColor: .labelColor))
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var metadata: some View {
        HStack(spacing: 5) {
            Image(systemName: gridKindSymbol)
                .font(DFType.tiny.weight(.semibold))
                .foregroundStyle(DFPalette.clipTint(gridKindKey, scheme))
            if entry.ocrMatched {
                Image(systemName: "text.viewfinder")
                    .font(DFType.caption)
                    .foregroundStyle(.secondary)
            }
            if remoteUnavailable {
                Image(systemName: "arrow.down.circle")
                    .font(DFType.caption)
                    .foregroundStyle(.secondary)
            }
            Text(HistoryPanelClock.format(milliseconds: entry.lastUsedMilliseconds))
                .font(DFType.caption)
                .monospacedDigit()
                .foregroundStyle(.secondary)
            Spacer(minLength: 4)
            if index < 9 {
                Text("⌘ \(index + 1)")
                    .font(DFType.caption.weight(.medium))
                    .monospacedDigit()
                    .foregroundStyle(DFPalette.secondaryText(scheme))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(
                        DFPalette.control(scheme),
                        in: RoundedRectangle(cornerRadius: DFRadius.badge, style: .continuous)
                    )
                    .opacity(showShortcut ? 1 : 0)
                    .accessibilityHidden(!showShortcut)
            }
        }
        .frame(maxWidth: .infinity)
    }

    @ViewBuilder private var watermark: some View {
        if let icon = ClipboardAppInfoCache.shared.icon(for: entry.sourceAppID) {
            Image(nsImage: icon)
                .resizable()
                .scaledToFit()
                .frame(width: 88, height: 88)
                .rotationEffect(.degrees(-45))
                .offset(x: 22, y: 22)
                .opacity(0.05)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }

    @MainActor
    private func loadThumbnail() async {
        guard hasImage else { thumbnail = nil; loading = false; return }
        if let cached = HistoryThumbnailCache.shared.cached(entry.id, maxPixelSize: 320) {
            thumbnail = cached
            loading = false
            return
        }
        thumbnail = nil
        guard entry.availability == .local, let session else { loading = false; return }
        loading = true
        let loaded = await HistoryThumbnailCache.shared.thumbnail(for: entry.id, session: session, maxPixelSize: 320)
        guard !Task.isCancelled else { return }
        loading = false
        thumbnail = loaded
    }
}

// MARK: - 底部横版卡片（与 v1 ClipboardDockCard 完全一致：264×228pt）

private struct HistoryDockCard: View {
    let entry: HistoryEntry
    let index: Int
    let selected: Bool
    let showShortcut: Bool
    let sessionID: UUID
    let session: HistorySession?
    let menuContext: HistoryPanelMenuContext
    let onSelect: () -> Void
    let onPaste: () -> Void
    let onEditTitle: () -> Void

    @State private var thumbnail: NSImage?
    @State private var loadingThumbnail = false
    @State private var hovering = false
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var kind: DockKind { DockKind(entry: entry) }
    private var tint: Color { DFPalette.clipTint(kind.paletteKey, scheme) }
    private var secondary: Color { DFPalette.secondaryText(scheme) }
    private var remoteUnavailable: Bool { entry.availability != .local }
    private var customTitle: String? {
        let trimmed = entry.title.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
    private var metaLabel: String { HistoryMasonryLayout.dockMetaLabel(for: entry) }
    private var cardShape: RoundedRectangle {
        RoundedRectangle(cornerRadius: DFRadius.card, style: .continuous)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let customTitle {
                fusedTitleHeader(customTitle)
            }

            VStack(alignment: .leading, spacing: 8) {
                if customTitle == nil {
                    typeHeader
                }
                cardContent
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                cardFooter(showKindBadge: customTitle != nil)
            }
            .padding(.horizontal, 12)
            .padding(.top, customTitle != nil ? 9 : 12)
            .padding(.bottom, 10)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .contentShape(Rectangle())
            .onTapGesture(perform: onSelect)
            .simultaneousGesture(TapGesture(count: 2).onEnded { onPaste() })
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(cardBackground, in: cardShape)
        .overlay(alignment: .bottomTrailing) { sourceAppWatermark }
        .clipShape(cardShape)
        .overlay {
            cardShape.strokeBorder(borderColor, lineWidth: borderWidth)
        }
        .shadow(color: shadow.color, radius: shadow.radius, y: shadow.y)
        .scaleEffect(hovering && !selected && !reduceMotion ? 1.012 : 1)
        .offset(y: hovering && !selected && !reduceMotion ? -2 : 0)
        .animation(reduceMotion ? nil : DFMotion.snappy, value: hovering)
        .animation(reduceMotion ? nil : DFMotion.snappy, value: selected)
        .contentShape(cardShape)
        .onHover { hovering = $0 }
        .historyPanelContextMenu(menuContext)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(customTitle ?? HistoryMasonryLayout.panelClipboardTitle(entry))
        .accessibilityAddTraits(selected ? .isSelected : [])
        .task(id: "\(entry.id.uuidString)-\(entry.lastUsedMilliseconds)-\(sessionID.uuidString)-\(entry.availability)") {
            await loadThumbnail()
        }
        .onDisappear { thumbnail = nil; loadingThumbnail = false }
    }

    private func fusedTitleHeader(_ title: String) -> some View {
        HStack(spacing: 6) {
            Text(title)
                .font(DFType.bodyMedium.weight(.semibold))
                .foregroundStyle(Color.primary)
                .lineLimit(1)
                .truncationMode(.tail)

            Spacer(minLength: 6)

            Text(HistoryMasonryLayout.relativeChineseTime(milliseconds: entry.lastUsedMilliseconds))
                .font(DFType.caption)
                .foregroundStyle(secondary)
                .lineLimit(1)
                .fixedSize()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(selected ? DFPalette.accent.opacity(scheme == .dark ? 0.22 : 0.12) : DFPalette.control(scheme))
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(selected ? DFPalette.accent.opacity(0.24) : DFPalette.line(scheme).opacity(0.65))
                .frame(height: DFMetrics.hairline)
        }
        .contentShape(Rectangle())
        .onTapGesture(perform: onSelect)
        .highPriorityGesture(TapGesture(count: 2).onEnded { onEditTitle() })
    }

    private var typeHeader: some View {
        HStack(spacing: 6) {
            kindBadge
            Spacer(minLength: 6)
            Text(HistoryMasonryLayout.relativeChineseTime(milliseconds: entry.lastUsedMilliseconds))
                .font(DFType.caption)
                .foregroundStyle(secondary)
                .lineLimit(1)
                .fixedSize()
        }
        .frame(height: 22)
    }

    private var kindBadge: some View {
        HStack(spacing: 4) {
            Image(systemName: kind.symbol)
                .font(DFType.caption.weight(.semibold))
            Text(kind.label)
                .font(DFType.caption.weight(.semibold))
                .lineLimit(1)
        }
        .foregroundStyle(tint)
        .padding(.horizontal, 7)
        .padding(.vertical, 3)
        .background(
            tint.opacity(scheme == .dark ? 0.18 : 0.13),
            in: RoundedRectangle(cornerRadius: DFRadius.badge, style: .continuous)
        )
    }

    @ViewBuilder private var cardContent: some View {
        switch kind {
        case .image:
            HistoryPanelCardImage(
                image: thumbnail,
                loading: loadingThumbnail,
                maxHeight: customTitle != nil ? 132 : 148,
                unavailable: remoteUnavailable ? "待获取图片" : "图片不可用"
            )
        case .link:
            let parts = HistoryCardKind.linkParts(in: entry.preview)
            VStack(alignment: .leading, spacing: 3) {
                Text(parts?.host ?? HistoryMasonryLayout.panelClipboardTitle(entry))
                    .font(DFType.body.weight(.semibold))
                    .foregroundStyle(Color(nsColor: .labelColor))
                    .lineLimit(1)
                    .truncationMode(.tail)
                if let path = parts?.path, !path.isEmpty {
                    Text(path)
                        .font(DFType.caption)
                        .foregroundStyle(secondary)
                        .lineLimit(2)
                        .truncationMode(.middle)
                }
            }
        case .text, .file:
            let bodyText = entry.preview.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? HistoryMasonryLayout.panelClipboardTitle(entry)
                : entry.preview
            Text(bodyText)
                .font(DFType.body)
                .lineSpacing(2)
                .lineLimit(customTitle != nil ? 5 : 6)
                .truncationMode(.tail)
                .multilineTextAlignment(.leading)
                .foregroundStyle(Color(nsColor: .labelColor))
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func cardFooter(showKindBadge: Bool) -> some View {
        HStack(spacing: 5) {
            if showKindBadge {
                kindBadge
            }
            if entry.ocrMatched {
                Image(systemName: "text.viewfinder")
                    .font(DFType.caption)
                    .foregroundStyle(secondary)
            }
            if remoteUnavailable {
                Image(systemName: "arrow.down.circle")
                    .font(DFType.caption)
                    .foregroundStyle(secondary)
            }
            if !metaLabel.isEmpty {
                Text(metaLabel)
                    .font(DFType.caption)
                    .foregroundStyle(secondary)
                    .lineLimit(1)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(
                        DFPalette.control(scheme),
                        in: RoundedRectangle(cornerRadius: DFRadius.badge, style: .continuous)
                    )
            }
            Spacer(minLength: 2)
            if showShortcut, index < 9 {
                Text("⌘ \(index + 1)")
                    .font(DFType.caption.weight(.medium))
                    .monospacedDigit()
                    .foregroundStyle(secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(
                        DFPalette.control(scheme),
                        in: RoundedRectangle(cornerRadius: DFRadius.badge, style: .continuous)
                    )
            }
        }
        .frame(height: 22)
    }

    @ViewBuilder private var sourceAppWatermark: some View {
        if let icon = ClipboardAppInfoCache.shared.icon(for: entry.sourceAppID) {
            Image(nsImage: icon)
                .resizable()
                .scaledToFit()
                .frame(width: 88, height: 88)
                .rotationEffect(.degrees(-45))
                .offset(x: 22, y: 22)
                .opacity(0.05)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }

    private var cardBackground: some ShapeStyle {
        AnyShapeStyle(selected ? DFPalette.selectedSurface(scheme) : DFPalette.surface(scheme))
    }

    private var borderColor: Color {
        if selected { return DFPalette.accent }
        if hovering { return DFPalette.accent.opacity(0.55) }
        return DFPalette.border
    }

    private var borderWidth: CGFloat {
        selected ? 1.75 : (hovering ? 1.0 : DFMetrics.hairline + 0.25)
    }

    private var shadow: (color: Color, radius: CGFloat, y: CGFloat) {
        if selected { return (DFPalette.accent.opacity(scheme == .dark ? 0.28 : 0.20), 10, 4) }
        if hovering { return (Color.black.opacity(scheme == .dark ? 0.34 : 0.14), 10, 4) }
        return (Color.black.opacity(scheme == .dark ? 0.22 : 0.06), 3, 1)
    }

    @MainActor
    private func loadThumbnail() async {
        guard kind == .image else { thumbnail = nil; loadingThumbnail = false; return }
        if let cached = HistoryThumbnailCache.shared.cached(entry.id, maxPixelSize: 480) {
            thumbnail = cached
            loadingThumbnail = false
            return
        }
        thumbnail = nil
        guard entry.availability == .local, let session else { loadingThumbnail = false; return }
        loadingThumbnail = true
        let loaded = await HistoryThumbnailCache.shared.thumbnail(for: entry.id, session: session, maxPixelSize: 480)
        guard !Task.isCancelled else { return }
        loadingThumbnail = false
        thumbnail = loaded
    }

    /// 内容类型与 v1 `ClipboardDockCard.Kind` 对齐：仅分文本、图片与链接，不额外切出代码盒。
    private enum DockKind {
        case text, image, link, file

        init(entry: HistoryEntry) {
            if entry.formats.contains(FinderHistoryReference.format) { self = .file; return }
            if HistoryMasonryLayout.hasImage(entry) {
                self = .image
                return
            }
            let trimmed = entry.preview.trimmingCharacters(in: .whitespacesAndNewlines)
            if HistoryCardKind.linkURL(in: trimmed) != nil {
                self = .link
                return
            }
            self = .text
        }

        var paletteKey: String {
            switch self {
            case .text: "text"
            case .file: "file"
            case .image: "image"
            case .link: "link"
            }
        }

        var label: String {
            switch self {
            case .text: "文本"
            case .file: "文件"
            case .image: "图片"
            case .link: "链接"
            }
        }

        var symbol: String {
            switch self {
            case .text: "text.alignleft"
            case .file: "doc"
            case .image: "photo"
            case .link: "link"
            }
        }
    }
}

private enum HistoryPanelClock {
    private static let formatter: DateFormatter = {
        let value = DateFormatter()
        value.locale = Locale(identifier: "en_US_POSIX")
        value.dateFormat = "HH:mm"
        return value
    }()

    static func format(milliseconds: Int64) -> String {
        formatter.string(from: Date(timeIntervalSince1970: Double(milliseconds) / 1000))
    }
}

/// v1 `ClipboardPanelChrome`: the vertical panel is an opaque popup surface; only the bottom dock is translucent.
private struct HistoryPanelChrome: ViewModifier {
    let dock: Bool
    @Environment(\.colorScheme) private var scheme

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: DFRadius.panel, style: .continuous)
        if dock {
            content
                .background {
                    ZStack {
                        shape.fill(scheme == .dark ? AnyShapeStyle(.thickMaterial) : AnyShapeStyle(.regularMaterial))
                        shape.fill(DFPalette.dockBackdropTint(scheme))
                    }
                }
                .clipShape(shape)
                .overlay { shape.strokeBorder(DFPalette.line(scheme), lineWidth: DFMetrics.hairline) }
        } else {
            content
                .background(DFPalette.sidebar(scheme), in: shape)
                .clipShape(shape)
                .overlay { shape.strokeBorder(DFPalette.line(scheme), lineWidth: DFMetrics.hairline) }
        }
    }
}

private struct HistoryPanelTabPill: View {
    let title: String
    let active: Bool
    let reduceMotion: Bool
    let namespace: Namespace.ID
    let action: () -> Void

    @State private var hovering = false
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(active ? DFType.caption.weight(.semibold) : DFType.caption)
                .foregroundStyle(active ? Color.white : DFPalette.secondaryText(scheme))
                .lineLimit(1)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background {
                    if active {
                        Capsule()
                            .fill(DFPalette.accentFill)
                            .modifier(PanelOptionalMatchedGeometry(
                                id: "filterTab",
                                namespace: namespace,
                                enabled: !reduceMotion
                            ))
                    } else {
                        Capsule()
                            .fill(hovering ? DFPalette.sidebarHover(scheme) : DFPalette.control(scheme))
                            .overlay {
                                Capsule().strokeBorder(
                                    DFPalette.line(scheme).opacity(hovering ? 0.9 : 0.55),
                                    lineWidth: DFMetrics.hairline
                                )
                            }
                    }
                }
                .contentShape(Capsule())
        }
        .buttonStyle(.dfPressScale)
        .onHover { hovering = $0 }
        .accessibilityAddTraits(active ? .isSelected : [])
    }
}

private struct HistoryPanelMoreIcon: View {
    @State private var hovering = false
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        DFIcon(.ellipsis, size: 15)
            .foregroundStyle(hovering ? Color.primary : DFPalette.secondaryText(scheme))
            .frame(width: 28, height: 28)
            .background(
                hovering ? DFPalette.sidebarHover(scheme) : Color.clear,
                in: RoundedRectangle(cornerRadius: DFRadius.control, style: .continuous)
            )
            .contentShape(RoundedRectangle(cornerRadius: DFRadius.control, style: .continuous))
            .onHover { hovering = $0 }
    }
}

private struct PanelOptionalMatchedGeometry: ViewModifier {
    let id: String
    let namespace: Namespace.ID
    let enabled: Bool

    func body(content: Content) -> some View {
        if enabled {
            content.matchedGeometryEffect(id: id, in: namespace)
        } else {
            content
        }
    }
}
