import AppKit
import Combine
import DeskFuseAppSupport
import DeskFuseCore
import SwiftUI

@MainActor
final class HistoryPanelModel: ObservableObject {
    let runtime: AppRuntime
    @Published var query = "" {
        didSet {
            if query != oldValue {
                pendingMoves.removeAll()
                dismissDockHoverPreview(suppressPointer: true)
                reload(immediate: false)
            }
        }
    }
    @Published private(set) var rows: [HistoryEntry] = []
    @Published private(set) var totalCount = 0
    @Published private(set) var lists: [HistoryList] = []
    @Published private(set) var workflows: [WorkflowDefinition] = []
    @Published private(set) var localDeviceFingerprint: String?
    @Published var listID: String?
    @Published var favoritesOnly = false
    @Published var selectedKind: HistoryKind?
    @Published var selection: UUID?
    @Published private(set) var batch = OrderedHistorySelection()
    // Only the toolbar button makes plain clicks toggle checkmarks.
    @Published private var explicitBatchMode = false
    var batchMode: Bool { explicitBatchMode || !batch.ids.isEmpty }

    func isHighlighted(_ id: UUID) -> Bool {
        batchMode ? batch.members.contains(id) : selection == id
    }

    func toggleBatchMode() {
        explicitBatchMode = !batchMode
        batch = OrderedHistorySelection()
        dismissDockHoverPreview(suppressPointer: true)
    }

    func click(_ id: UUID, modifiers: NSEvent.ModifierFlags = []) {
        if modifiers.contains(.shift) {
            select(id, extending: true)
            return
        }
        select(id)
        if explicitBatchMode || modifiers.contains(.command) {
            batch.toggle(id)
        } else if !batch.ids.isEmpty {
            batch = OrderedHistorySelection()
        }
    }

    func toggleFocusedCheckmark() {
        guard batchMode, let selection else { return }
        batch.toggle(selection)
    }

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
    @Published private(set) var dockScrolledFromStart = false
    @Published var pasteTargetName: String?
    @Published var pendingDeleteEntry: HistoryEntry?
    @Published private(set) var previewingID: UUID?
    @Published private(set) var appearance: NativeAppearanceMode

    var onQuickPreviewPaste: ((UUID) -> Void)?
    var hostWindowProvider: (() -> NSWindow?)?
    let previewAnchor = HistoryPanelQuickLookAnchor()
    let dockReorder = HistoryDockReorder()

    private var dockCardAnchors: [UUID: WeakNSViewBox] = [:]
    private var dockHoverMachine = DockHoverPreviewStateMachine<UUID>()
    private var dockHoverTimerTask: Task<Void, Never>?
    var dockHoverActiveEntryID: UUID? { dockHoverMachine.activeEntryID }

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
    // Key only the result scrollers by the query that produced the visible rows.
    @Published private(set) var loadedSearch: HistoryPagination.Query?
    private var loadedRevision: Int?
    private var loadedPages = 0
    private var pendingMoves: [(direction: HistoryMasonryNavigation.Direction, mode: ClipboardPresentation, extending: Bool)] = []
    private var lastPanelEndedAt: Date?
    private var released = false

    private static let idleResetInterval: TimeInterval = 60

    private var currentSearch: HistoryPagination.Query {
        HistoryPagination.Query(
            text: query.trimmingCharacters(in: .whitespacesAndNewlines),
            favorites: favoritesOnly,
            kind: selectedKind,
            listID: listID
        )
    }

    func reorder(_ source: UUID, _ target: UUID, _ after: Bool) -> Bool {
        guard loadedSearch == currentSearch, isDockMode || loadedRevision == runtime.historyRevision else { return false }
        return runtime.moveHistoryEntry(source, relativeTo: target, after: after, rows: rows, listID: listID) { [weak self] in
            self?.reload(immediate: true)
            self?.error = "未能保存剪贴板顺序，请刷新后重试。"
        }
    }

    func finishDockReorder(_ event: NSEvent? = nil) {
        guard dockReorder.isTracking else { return }
        guard let move = dockReorder.finish(event, rows: rows), move.source != move.destination,
              reorder(rows[move.source].id, rows[move.destination].id, move.source < move.destination) else {
            if loadedRevision != runtime.historyRevision { reload(immediate: true) }
            return
        }
        var reordered = rows
        let source = reordered.remove(at: move.source)
        reordered.insert(source, at: move.destination)
        rows = reordered
        selection = source.id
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
            .sink { [weak self] _ in
                // Keep the grabbed card in place until release. A saved move publishes its own revision.
                guard let self, self.lastPanelEndedAt == nil, !self.dockReorder.isTracking else { return }
                self.reload(immediate: true)
            }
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

    func prepareForPresentation(dockMode: Bool, pasteTargetName: String?, now: Date = Date()) {
        self.isDockMode = dockMode
        self.pasteTargetName = pasteTargetName
        pendingMoves.removeAll()
        scrollRequestID = nil
        // Reuse the scroll views and loaded pages for a quick reopen.
        if let lastPanelEndedAt, now.timeIntervalSince(lastPanelEndedAt) >= Self.idleResetInterval {
            loadedSearch = nil
            loadedPages = 0
            rows = []
            totalCount = 0
            dockScrolledFromStart = false
            selection = nil
            explicitBatchMode = false
            batch = OrderedHistorySelection()
            favoritesOnly = false
            selectedKind = nil
            listID = nil
            query = ""
            sessionID = UUID()
        }
        lastPanelEndedAt = nil
        error = nil
        status = ""
        copying = false
        pendingDeleteEntry = nil
        resetDockHoverPreview()
        HistoryPanelInputPromptController.shared.close(restoreParent: false)
        dismissBubblePreview()
        HistoryPanelQuickPreviewController.shared.close()
        commandHeld = NSEvent.modifierFlags.contains(.command)
        reloadWorkflows()
        reload(immediate: true)
        dockRevealed = true
    }

    func requestFocus() {
        focusToken += 1
    }

    func selectFilter(favorites: Bool = false, kind: HistoryKind? = nil, listID: String? = nil) {
        pendingMoves.removeAll()
        dismissDockHoverPreview(suppressPointer: true)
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
                guard let text = try await session.recognizedText(entry.id)?.text, !text.isEmpty else {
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
        guard workflowsEnabled, let session = runtime.workflows else {
            workflows = []
            return
        }
        Task { [weak self] in
            guard let snapshot = try? await session.snapshot(),
                  let self, self.runtime.workflows === session else { return }
            self.workflows = snapshot.definitions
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
        let sameSearch = filters == loadedSearch
        if !sameSearch {
            dockReorder.cancel()
            batch = OrderedHistorySelection()
        }
        let requestGeneration = sameSearch && search.actionable != nil ? search.beginRefreshing() : search.begin()
        pagination.reset()
        let pages = sameSearch ? max(1, loadedPages) : 1
        let activeListID = filters.listID

        guard runtime.isReady, let session = runtime.session else {
            rows = []
            totalCount = 0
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
                async let fetchedTotal = session.rowCount(
                    query: filters.text,
                    favorites: filters.favorites,
                    listID: filters.listID,
                    kind: filters.kind
                )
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
                let resolvedTotal = try? await fetchedTotal
                let resolvedLocal = await localSource.fingerprint
                try Task.checkCancellation()
                guard self.search.current == requestGeneration, filters == self.currentSearch,
                      revision == self.runtime.historyRevision else { return }
                if sameSearch, self.dockReorder.isTracking, self.loadedRevision != revision { return }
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
                // Follow a newly recalled card in All, without interrupting a
                // search, a batch selection, or an ordinary manual reorder.
                if sameSearch, filters == HistoryPagination.Query(text: "", favorites: false), !self.batchMode,
                   self.previewingID == nil, !HistoryPanelQuickPreviewController.shared.isVisible,
                   let first = found.first, first.isCollectionProtected, !self.rows.isEmpty,
                   self.rows.allSatisfy({ $0.lastUsedMilliseconds < first.lastUsedMilliseconds }) {
                    self.dismissDockHoverPreview(suppressPointer: true)
                    self.selection = first.id
                    self.scrollRequestID = first.id
                }
                self.rows = found
                self.batch.retain(Set(found.map(\.id)))
                self.totalCount = resolvedTotal ?? found.count
                if !sameSearch {
                    self.scrollRequestID = nil
                    self.dockScrolledFromStart = false
                    self.dismissBubblePreview()
                } else if let previewing = self.previewingID, !found.contains(where: { $0.id == previewing }) {
                    self.dismissBubblePreview()
                }
                if let hovered = self.dockHoverMachine.activeEntryID, !found.contains(where: { $0.id == hovered }) {
                    self.dismissDockHoverPreview(suppressPointer: false)
                }
                if !sameSearch || !found.contains(where: { $0.id == self.selection }) {
                    self.selection = found.first?.id
                }
                if !self.pendingMoves.isEmpty {
                    let moves = self.pendingMoves
                    self.pendingMoves.removeAll()
                    for move in moves {
                        self.move(move.direction, displayMode: move.mode, extending: move.extending)
                    }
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
                self.totalCount = 0
                self.selection = nil
                self.pendingMoves.removeAll()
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

    func select(_ id: UUID, followPreview: Bool = true, extending: Bool = false) {
        if extending {
            batch.extend(in: rows.map(\.id), from: selection, to: id)
        } else if batchMode {
            batch.endRange()
        }
        pendingMoves.removeAll()
        if scrollRequestID != id { scrollRequestID = nil }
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
                let displayMode = HistoryPanelView.currentDisplayMode()
                HistoryPanelQuickPreviewController.shared.follow(
                    entry: entry,
                    runtime: runtime,
                    isDockMode: isDockMode,
                    navigate: { [weak self] keyCode in
                        self?.handleQuickPreviewNavigation(keyCode, displayMode: displayMode)
                    },
                    onPaste: { [weak self] in
                        guard let self, let current = self.selectedEntry else { return }
                        self.onQuickPreviewPaste?(current.id)
                    },
                    onError: { [weak self] msg in
                        self?.showStatus(msg, error: true)
                    }
                )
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

    func move(_ direction: HistoryMasonryNavigation.Direction, displayMode: ClipboardPresentation, extending: Bool = false) {
        dismissDockHoverPreview(suppressPointer: true)
        // Resolve early key presses against the new first page, never the previous session's rows.
        if loadedSearch != currentSearch && loading {
            pendingMoves.append((direction, displayMode, extending))
            return
        }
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
        select(targetID, followPreview: true, extending: extending)
    }

    func toggleFavorite(_ entry: HistoryEntry) {
        guard let session = runtime.session else { return }
        let nextMode: HistoryFavorite = entry.favorite ? .none : .reference
        Task { [weak self] in
            do {
                try await session.favorite(entry.id, mode: nextMode)
                self?.runtime.historyChanged()
            } catch {
                self?.showStatus(HistoryPresentation.recovery(error), error: true)
            }
        }
    }

    func requestTitleEdit(_ entry: HistoryEntry) {
        dismissDockHoverPreview(suppressPointer: true)
        dismissBubblePreview()
        HistoryPanelInputPromptController.shared.presentTitleEditor(
            initialTitle: entry.title,
            parentPanel: hostWindowProvider?()
        ) { [weak self] updated in
            self?.rename(entry.id, title: updated)
        }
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

    func requestCreateList(for entry: HistoryEntry) {
        dismissDockHoverPreview(suppressPointer: true)
        dismissBubblePreview()
        HistoryPanelInputPromptController.shared.presentListCreator(
            parentPanel: hostWindowProvider?()
        ) { [weak self] name in
            self?.createList(named: name, adding: entry)
        }
    }

    /// 新建手动列表并把发起右键菜单的条目加入其中。
    func createList(named name: String, adding entry: HistoryEntry) {
        guard let session = runtime.session else {
            showStatus("历史库尚未打开，列表未创建。", error: true)
            return
        }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        guard trimmed.utf8.count <= HistoryCollectionLimits.standard.listNameBytes else {
            showStatus("列表名称过长，请缩短后重试。", error: true)
            return
        }
        Task { [weak self] in
            do {
                let created = try await session.createList(name: trimmed)
                try await session.addListMember(entry.id, to: created.id)
                self?.runtime.historyChanged()
            } catch {
                self?.runtime.historyChanged()
                self?.showStatus(HistoryPresentation.recovery(error), error: true)
            }
        }
    }

    func delete(_ id: UUID) {
        dismissDockHoverPreview(suppressPointer: true)
        if let entry = rows.first(where: { $0.id == id }), entry.isCollectionProtected {
            pendingDeleteEntry = entry
            return
        }
        performDelete(id, includeProtected: false)
    }

    func confirmDelete(_ entry: HistoryEntry) {
        pendingDeleteEntry = nil
        performDelete(entry.id, includeProtected: true)
    }

    private func performDelete(_ id: UUID, includeProtected: Bool) {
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
        let options: HistoryRemovalOptions = includeProtected ? .explicitForce : .explicitUnprotected
        Task { [weak self] in
            do {
                let result = try await session.remove([id], options: options.union(.includeFoldedText))
                if result.skippedProtectedIDs.contains(id) { throw HistoryError.protectedEntry }
                if result.missingIDs.contains(id) { throw HistoryError.missingEntry }
                if wasSelected {
                    self?.selection = fallbackID
                }
                self?.runtime.handleHistoryRemoved(Set(result.removedIDs))
            } catch HistoryError.protectedEntry where !includeProtected {
                self?.reload(immediate: true)
                if let entry = self?.rows.first(where: { $0.id == id }) {
                    self?.pendingDeleteEntry = entry
                } else {
                    self?.showStatus(HistoryPresentation.recovery(HistoryError.protectedEntry), error: true)
                }
            } catch {
                self?.showStatus(HistoryPresentation.recovery(error), error: true)
            }
        }
    }

    func deleteSelected() {
        guard let entry = selectedEntry else { return }
        delete(entry.id)
    }

    // MARK: - 横版 Dock 悬停预览状态机驱动

    func registerDockCardAnchor(_ id: UUID, view: NSView) {
        dockCardAnchors[id] = WeakNSViewBox(view)
    }

    func unregisterDockCardAnchor(_ id: UUID, view: NSView) {
        if dockCardAnchors[id]?.view === view || dockCardAnchors[id]?.view == nil {
            dockCardAnchors.removeValue(forKey: id)
        }
    }

    func dockCardScreenRect(for id: UUID) -> NSRect? {
        guard let view = dockCardAnchors[id]?.view, let window = view.window else { return nil }
        let rectInWindow = view.convert(view.bounds, to: nil)
        return window.convertToScreen(rectInWindow)
    }

    private var canTriggerDockHoverPreview: Bool {
        guard isDockMode, NSEvent.pressedMouseButtons & 1 == 0 else { return false }
        guard !HistoryPanelMenuSession.isTracking else { return false }
        guard !HistoryPanelQuickPreviewController.shared.isVisible else { return false }
        guard !HistoryPanelInputPromptController.shared.isVisible else { return false }
        guard pendingDeleteEntry == nil else { return false }
        guard previewingID == nil && !HistoryPanelQuickLookBubbleController.shared.isShown else { return false }
        guard let hostWindow = hostWindowProvider?(), hostWindow.isVisible, hostWindow.attachedSheet == nil else {
            return false
        }
        return true
    }

    func setDockScrolledFromStart(_ scrolled: Bool) {
        let next = !rows.isEmpty && scrolled
        guard dockScrolledFromStart != next else { return }
        dockScrolledFromStart = next
    }

    func dockCardHoverChanged(_ id: UUID, inside: Bool, allowsPreview: Bool = true) {
        let nowMs = Self.nowMilliseconds()
        if inside {
            guard canTriggerDockHoverPreview else { return }
            guard allowsPreview else {
                let effect = dockHoverMachine.pointerEnteredNonPreviewCard(nowMs: nowMs)
                applyDockHoverEffect(effect)
                return
            }
            let effect = dockHoverMachine.pointerEnteredCard(id, at: Self.currentPointer(), nowMs: nowMs)
            applyDockHoverEffect(effect)
        } else {
            let effect = dockHoverMachine.pointerExitedCard(id, nowMs: nowMs)
            applyDockHoverEffect(effect)
        }
    }

    func dockCardHoverMoved(_ id: UUID, allowsPreview: Bool = true) {
        guard allowsPreview else { return }
        guard dockHoverMachine.suppressedPointer != nil else { return }
        dockCardHoverChanged(id, inside: true, allowsPreview: true)
    }

    func dockHoverPreviewSurfaceChanged(inside: Bool) {
        let effect: DockHoverPreviewEffect<UUID> = inside
            ? dockHoverMachine.pointerEnteredPreview()
            : dockHoverMachine.pointerExitedPreview(nowMs: Self.nowMilliseconds())
        applyDockHoverEffect(effect)
    }

    @discardableResult
    func dismissDockHoverPreview(suppressPointer: Bool, preserveWarmWindow: Bool = false) -> Bool {
        let wasActive = dockHoverMachine.activeEntryID != nil || HistoryDockHoverPreviewController.shared.isVisible
        dockHoverTimerTask?.cancel()
        dockHoverTimerTask = nil
        let point = suppressPointer ? Self.currentPointer() : nil
        _ = dockHoverMachine.dismissAndSuppress(
            at: point,
            nowMs: Self.nowMilliseconds(),
            preserveWarmWindow: preserveWarmWindow
        )
        hideDockHoverPreviewRestoringKeyIfNeeded()
        return wasActive
    }

    func resetDockHoverPreview() {
        dockHoverTimerTask?.cancel()
        dockHoverTimerTask = nil
        dockHoverMachine.reset()
        HistoryDockHoverPreviewController.shared.hide()
    }

    private func hideDockHoverPreviewRestoringKeyIfNeeded() {
        let wasKey = HistoryDockHoverPreviewController.shared.isKeyWindow
        HistoryDockHoverPreviewController.shared.hide()
        if wasKey, let hostWindow = hostWindowProvider?(), hostWindow.isVisible {
            hostWindow.makeKey()
        }
    }

    private func applyDockHoverEffect(_ effect: DockHoverPreviewEffect<UUID>) {
        switch effect {
        case .none:
            break
        case .cancelTimer:
            dockHoverTimerTask?.cancel()
            dockHoverTimerTask = nil
        case .scheduleTimer(let afterMs):
            dockHoverTimerTask?.cancel()
            dockHoverTimerTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(afterMs))
                guard let self, !Task.isCancelled else { return }
                self.dockHoverTimerTask = nil
                let next = self.dockHoverMachine.timerFired(nowMs: Self.nowMilliseconds())
                self.applyDockHoverEffect(next)
            }
        case .show(let id):
            dockHoverTimerTask?.cancel()
            dockHoverTimerTask = nil
            presentDockHoverPreview(for: id, animateTransition: false)
        case .switchTo(let id):
            dockHoverTimerTask?.cancel()
            dockHoverTimerTask = nil
            presentDockHoverPreview(for: id, animateTransition: true)
        case .hide:
            dockHoverTimerTask?.cancel()
            dockHoverTimerTask = nil
            hideDockHoverPreviewRestoringKeyIfNeeded()
        }
    }

    private func presentDockHoverPreview(for id: UUID, animateTransition: Bool) {
        guard canTriggerDockHoverPreview,
              let entry = rows.first(where: { $0.id == id }),
              let dockWindow = hostWindowProvider?() else {
            dismissDockHoverPreview(suppressPointer: false)
            return
        }
        let dockRect = dockWindow.frame
        let cardRect = dockCardScreenRect(for: id)
            ?? NSRect(x: dockRect.midX - 126, y: dockRect.minY + 14, width: 252, height: 234)
        let screen = dockWindow.screen
            ?? NSScreen.screens.first(where: { $0.frame.intersects(dockRect) })
            ?? NSScreen.main
        let visibleScreen = screen?.visibleFrame ?? dockRect

        HistoryDockHoverPreviewController.shared.present(
            entry: entry,
            originDeviceName: originDeviceName(for: entry),
            isRemote: isRemote(entry),
            runtime: runtime,
            cardRect: cardRect,
            dockRect: dockRect,
            visibleScreen: visibleScreen,
            animateTransition: animateTransition,
            onPointerHoverChanged: { [weak self] inside in
                self?.dockHoverPreviewSurfaceChanged(inside: inside)
            },
            onRequestDismiss: { [weak self] in
                guard let self else { return }
                self.dismissDockHoverPreview(suppressPointer: true)
                self.hostWindowProvider?()?.makeKey()
            },
            onRequestSpaceQuickLook: { [weak self] in
                self?.toggleSystemQuickLook()
            }
        )
    }

    private static func nowMilliseconds() -> Int64 {
        Int64(ProcessInfo.processInfo.systemUptime * 1000)
    }

    private static func currentPointer() -> DockHoverPoint {
        let pt = NSEvent.mouseLocation
        return DockHoverPoint(x: Double(pt.x), y: Double(pt.y))
    }

    // MARK: - 预览气泡与系统快速查看（对齐 v1 MenuBarClipboardView）

    func toggleSystemQuickLook() {
        let hoveredID = dockHoverMachine.activeEntryID
        if hoveredID != nil || HistoryDockHoverPreviewController.shared.isVisible {
            dismissDockHoverPreview(suppressPointer: true)
        }
        if let hoveredID, rows.contains(where: { $0.id == hoveredID }) {
            selection = hoveredID
        }
        guard let entry = selectedEntry else { return }
        dismissBubblePreview()
        let displayMode = HistoryPanelView.currentDisplayMode()
        HistoryPanelQuickPreviewController.shared.toggle(
            entry: entry,
            runtime: runtime,
            isDockMode: isDockMode,
            navigate: { [weak self] keyCode in
                self?.handleQuickPreviewNavigation(keyCode, displayMode: displayMode)
            },
            onPaste: { [weak self] in
                guard let self, let current = self.selectedEntry else { return }
                self.onQuickPreviewPaste?(current.id)
            },
            onError: { [weak self] msg in
                self?.showStatus(msg, error: true)
            }
        )
    }

    private func handleQuickPreviewNavigation(_ keyCode: UInt16, displayMode: ClipboardPresentation) {
        switch keyCode {
        case 123: move(.left, displayMode: displayMode)
        case 124: move(.right, displayMode: displayMode)
        case 125: move(.down, displayMode: displayMode)
        case 126: move(.up, displayMode: displayMode)
        default: break
        }
    }

    func previewFromMenu(_ entry: HistoryEntry, displayMode: ClipboardPresentation) {
        dismissDockHoverPreview(suppressPointer: true)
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
        dockReorder.cancel()
        batch.endRange()
        pendingMoves.removeAll()
        search.begin()
        pagination.reset()
        searchTask?.cancel()
        retryTask?.cancel()
        searchTask = nil
        retryTask = nil
        resetDockHoverPreview()
        dockCardAnchors.removeAll()
        HistoryPanelInputPromptController.shared.close(restoreParent: false)
        dismissBubblePreview()
        HistoryPanelQuickPreviewController.shared.close()
        pendingDeleteEntry = nil
        loading = false
        commandHeld = false
        copying = false
        dockRevealed = false
        if lastPanelEndedAt == nil { lastPanelEndedAt = Date() }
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
    let onCommitSelection: () -> Void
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
    @State private var columnStartRequest = 0
    @State private var dockStartRequest = 0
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

            dockStatusToast
        }
        .confirmationDialog(
            "删除这条受保护的历史记录？",
            isPresented: Binding(
                get: { model.pendingDeleteEntry != nil },
                set: { if !$0 { model.pendingDeleteEntry = nil } }
            ),
            titleVisibility: .visible
        ) {
            if let entry = model.pendingDeleteEntry {
                Button("删除记录", role: .destructive) {
                    model.confirmDelete(entry)
                }
            }
            Button("取消", role: .cancel) {
                model.pendingDeleteEntry = nil
            }
        } message: {
            Text(panelDeleteMessage)
        }
        .onChange(of: model.focusToken) { _, _ in
            searchFocused = true
        }
        .onChange(of: model.dockRevealed) { _, _ in
            searchFocused = false
        }
    }

    private var panelDeleteMessage: String {
        guard let entry = model.pendingDeleteEntry else { return "删除后无法恢复。" }
        if entry.hasFoldedText { return "同一正文的所有格式、标题、收藏和列表归属都会一起删除，且无法恢复。" }
        let listNames = entry.listIDs.compactMap { id in model.lists.first(where: { $0.id == id })?.name }
        switch (entry.favorite, !entry.listIDs.isEmpty) {
        case (true, true):
            let listsText = listNames.isEmpty ? "自定义列表" : "列表「\(listNames.joined(separator: "、"))」"
            return "这条记录已收藏且属于\(listsText)。删除后将同时取消收藏并移出列表，且无法恢复。"
        case (true, false):
            return "这条记录已收藏。删除后将同时取消收藏，且无法恢复。"
        case (false, true):
            let listsText = listNames.isEmpty ? "自定义列表" : "列表「\(listNames.joined(separator: "、"))」"
            return "这条记录属于\(listsText)。删除后将同时从列表中移除，且无法恢复。"
        case (false, false):
            return "删除后无法恢复。"
        }
    }

    // MARK: - 竖版浮窗（柔雾瓷块：微液态玻璃外框 + 纯白大圆角块 + 两列瀑布流/单列列表）

    private var columnLayout: some View {
        VStack(spacing: 0) {
            columnHeader
            columnBody
            columnFooter
        }
    }

    private var columnHeader: some View {
        VStack(spacing: 9) {
            HStack(spacing: 8) {
                filterTabs(compact: true)
                columnToolCluster
            }

            searchField(width: nil, height: 34)
        }
        .padding(.horizontal, 14)
        .padding(.top, 14)
        .padding(.bottom, 10)
    }

    private var columnToolCluster: some View {
        DFGlassCapsuleTrack(padding: 3, legible: true) {
            HStack(spacing: 2) {
                ForEach(ClipboardPresentation.allCases, id: \.self) { value in
                    let active = displayMode == value
                    Button {
                        withMotion(DFMotion.snappy) { setDisplayMode(value) }
                    } label: {
                        DFIcon(value == .list ? .list : .grid, size: 13)
                            .frame(width: 28, height: 26)
                            .foregroundStyle(active ? Color.primary : DFPalette.glassLegibleText(scheme))
                            .background {
                                if active {
                                    Capsule()
                                        .fill(DFPalette.glassActivePill(scheme))
                                        .shadow(color: DFShadow.rowColor, radius: 3, y: 1)
                                        .modifier(PanelOptionalMatchedGeometry(
                                            id: "displayMode",
                                            namespace: panelMotionNamespace,
                                            enabled: !reduceMotion
                                        ))
                                }
                            }
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.dfPressScale)
                    .accessibilityLabel(value.title)
                    .accessibilityAddTraits(active ? .isSelected : [])
                }

                Rectangle()
                    .fill(DFPalette.line(scheme).opacity(0.65))
                    .frame(width: DFMetrics.hairline, height: 14)
                    .padding(.horizontal, 2)

                jumpToStartButton
                layoutToggleButton
                moreMenu
            }
        }
        .fixedSize()
    }

    private var jumpToStartButton: some View {
        Button {
            guard let first = model.rows.first else { return }
            searchFocused = false
            model.dismissDockHoverPreview(suppressPointer: true)
            model.select(first.id)
            columnStartRequest += 1
        } label: {
            Image(systemName: "arrow.up.to.line")
                .font(DFType.scaledIcon(12.5, weight: .medium))
                .foregroundStyle(DFPalette.glassLegibleText(scheme))
                .frame(width: 28, height: 26)
                .contentShape(Capsule())
        }
        .buttonStyle(.dfPressScale)
        .accessibilityLabel("回到顶部")
        .disabled(model.rows.isEmpty)
    }

    private var layoutToggleButton: some View {
        Button(action: onToggleLayout) {
            Image(systemName: model.isDockMode ? "rectangle.split.1x2" : "rectangle.split.3x1")
                .font(DFType.scaledIcon(12.5, weight: .medium))
                .foregroundStyle(DFPalette.glassLegibleText(scheme))
                .frame(width: 28, height: 26)
                .contentShape(Capsule())
        }
        .buttonStyle(.dfPressScale)
        .accessibilityLabel(model.isDockMode ? "切换为竖版面板" : "切换为横版面板")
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
                            let focused = model.selection == entry.id
                            HistoryPanelGridCard(
                                entry: entry,
                                originDeviceName: model.originDeviceName(for: entry),
                                isRemote: model.isRemote(entry),
                                selected: model.isHighlighted(entry.id),
                                badge: badge(for: entry.id, index: positions[entry.id] ?? 99),
                                sessionID: model.sessionID,
                                session: model.runtime.session,
                                menuContext: menuContext(for: entry, gridMode: true),
                                onSelect: {
                                    searchFocused = false
                                    model.click(entry.id, modifiers: NSEvent.modifierFlags)
                                },
                                onPaste: { pasteOnDoubleClick(entry.id) },
                                onEditTitle: {
                                    model.requestTitleEdit(entry)
                                }
                            )
                            .historyReorder(entry.id, move: model.reorder)
                            .background {
                                if focused {
                                    HistoryPanelQuickLookAnchorView(anchor: model.previewAnchor, entryID: entry.id)
                                }
                            }
                        }
                        .id("history-start")
                        .historyInfiniteScroll(model.nextPage, load: model.loadNextPage)
                    }
                    .scrollIndicators(.never)
                } else {
                    ScrollView {
                        LazyVStack(spacing: 8) {
                            ForEach(Array(model.rows.enumerated()), id: \.element.id) { index, entry in
                                let focused = model.selection == entry.id
                                HistoryPanelRow(
                                    entry: entry,
                                    originDeviceName: model.originDeviceName(for: entry),
                                    isRemote: model.isRemote(entry),
                                    selected: model.isHighlighted(entry.id),
                                    badge: badge(for: entry.id, index: index),
                                    sessionID: model.sessionID,
                                    session: model.runtime.session,
                                    menuContext: menuContext(for: entry, gridMode: false),
                                    onSelect: {
                                        searchFocused = false
                                        model.click(entry.id, modifiers: NSEvent.modifierFlags)
                                    },
                                    onPaste: { pasteOnDoubleClick(entry.id) }
                                )
                                .historyReorder(entry.id, move: model.reorder)
                                .background {
                                    if focused {
                                        HistoryPanelQuickLookAnchorView(anchor: model.previewAnchor, entryID: entry.id)
                                    }
                                }
                                .id(entry.id)
                            }
                        }
                        .padding(.horizontal, 14)
                        .padding(.top, 2)
                        .padding(.bottom, 8)
                        .id("history-start")
                        .historyInfiniteScroll(model.nextPage, load: model.loadNextPage)
                    }
                    .scrollIndicators(.never)
                }
            }
            .id(model.loadedSearch)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .onAppear {
                if let id = model.selection { proxy.scrollTo(id) }
            }
            .onChange(of: model.scrollRequestID) { _, id in
                guard let id, !model.isDockMode else { return }
                proxy.scrollTo(id)
                model.scrollRequestID = nil
            }
            .onChange(of: columnStartRequest) { _, _ in
                proxy.scrollTo("history-start", anchor: .top)
            }
        }
    }

    private var connectedPeerCount: Int {
        model.peerOptions.filter(\.connected).count
    }

    private func badge(for id: UUID, index: Int) -> HistoryPanelBadge {
        HistoryPanelBadge(index: index, focused: model.selection == id, showShortcut: model.commandHeld,
                          batchMode: model.batchMode, order: model.batch.number(id))
    }

    private func pasteOnDoubleClick(_ id: UUID) {
        guard !model.batchMode, NSEvent.modifierFlags.intersection([.command, .shift]).isEmpty else { return }
        searchFocused = false
        model.select(id, followPreview: false)
        onPaste(id)
    }

    private var pasteActions: some View {
        HStack(spacing: DFSpace.s) {
            if model.batchMode {
                Button("用 AI 整理") { prepareAI(model.batch.ids) }
                    .buttonStyle(.df(.secondary, compact: true))
                    .disabled(model.copying || model.batch.ids.isEmpty)
            }
            Button(model.batchMode ? "取消" : "多选") {
                searchFocused = false
                model.toggleBatchMode()
            }
            .buttonStyle(.df(.secondary, compact: true))
            .disabled(model.copying)
            DFGlassPrimaryActionPill(
                model.batchMode ? "按序粘贴 · \(model.batch.ids.count)" : "粘贴",
                keycap: "↵",
                disabled: model.copying || (model.batchMode ? model.batch.ids.isEmpty : model.selectedEntry == nil)
            ) {
                searchFocused = false
                onCommitSelection()
            }
        }
    }

    private var columnFooter: some View {
        HStack(spacing: 8) {
            if let error = model.error {
                HStack(spacing: 6) {
                    DFIcon(.alert, size: 12)
                        .foregroundStyle(DFPalette.warning)
                    Text(error)
                        .font(DFType.caption)
                        .foregroundStyle(DFPalette.warning)
                        .lineLimit(1)
                }
                .padding(.horizontal, 10)
                .frame(height: 28)
                .background(DFPalette.warning.opacity(DFOpacity.soft), in: Capsule())
            } else if model.copying {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.mini)
                    Text(model.status.isEmpty ? "正在粘贴…" : model.status)
                        .font(DFType.caption)
                        .dfSecondaryText()
                        .lineLimit(1)
                }
                .padding(.horizontal, 10)
                .frame(height: 28)
                .background(DFPalette.glassPill(scheme), in: Capsule())
            } else {
                DFGlassStatPill(label: "记录", value: "\(model.totalCount)")
                if connectedPeerCount > 0 && !model.batchMode {
                    DFGlassStatPill(label: "同步", value: "\(connectedPeerCount) 台")
                }
            }

            Spacer(minLength: 4)

            pasteActions
        }
        .padding(.horizontal, 14)
        .padding(.top, 8)
        .padding(.bottom, 14)
    }

    // MARK: - 底部横版浮窗（柔雾瓷块：微液态玻璃底部条 + 顶栏胶囊 + 横向纯白大圆角 Bento 卡片）

    private var dockLayout: some View {
        VStack(spacing: 0) {
            dockNavigation
            dockRail
        }
    }

    private var dockNavigation: some View {
        HStack(spacing: 10) {
            searchField(width: 232, height: 32)
            filterTabs(compact: false)
            DFGlassCapsuleTrack(padding: 3, legible: true) {
                HStack(spacing: 2) {
                    layoutToggleButton
                    moreMenu
                }
            }
            .fixedSize()
            pasteActions
        }
        .padding(.horizontal, 14)
        .padding(.top, 12)
        .padding(.bottom, 8)
    }

    private var dockRail: some View {
        ScrollViewReader { proxy in
            GeometryReader { viewport in
                if model.rows.isEmpty {
                    emptyState
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ScrollView(.horizontal) {
                        LazyHStack(alignment: .top, spacing: DockRail.spacing) {
                            ForEach(Array(model.rows.enumerated()), id: \.element.id) { index, entry in
                                let focused = model.selection == entry.id
                                HistoryDockCard(
                                    entry: entry,
                                    originDeviceName: model.originDeviceName(for: entry),
                                    isRemote: model.isRemote(entry),
                                    selected: model.isHighlighted(entry.id),
                                    badge: badge(for: entry.id, index: index),
                                    sessionID: model.sessionID,
                                    session: model.runtime.session,
                                    menuContext: menuContext(for: entry, gridMode: true),
                                    onSelect: {
                                        guard model.dockReorder.drag == nil else { return }
                                        searchFocused = false
                                        model.click(entry.id, modifiers: NSEvent.modifierFlags)
                                    },
                                    onPaste: {
                                        guard model.dockReorder.drag == nil else { return }
                                        pasteOnDoubleClick(entry.id)
                                    },
                                    onEditTitle: {
                                        guard model.dockReorder.drag == nil else { return }
                                        model.requestTitleEdit(entry)
                                    },
                                    onHoverChanged: { inside, allowsPreview in
                                        model.dockCardHoverChanged(entry.id, inside: inside, allowsPreview: allowsPreview)
                                    },
                                    onHoverMoved: { allowsPreview in
                                        model.dockCardHoverMoved(entry.id, allowsPreview: allowsPreview)
                                    }
                                )
                                .frame(width: DockRail.cardWidth, height: 234)
                                .modifier(DockCardMotion(reorder: model.dockReorder, index: index))
                                .background {
                                    HistoryDockCardAnchorView(
                                        entryID: entry.id,
                                        onRegister: { id, view in
                                            model.registerDockCardAnchor(id, view: view)
                                        },
                                        onUnregister: { id, view in
                                            model.unregisterDockCardAnchor(id, view: view)
                                        }
                                    )
                                    if focused {
                                        HistoryPanelQuickLookAnchorView(anchor: model.previewAnchor, entryID: entry.id)
                                    }
                                }
                                .id(entry.id)
                            }
                        }
                        .padding(.horizontal, DockRail.inset)
                        .padding(.top, 4)
                        .padding(.bottom, 14)
                        .frame(minWidth: viewport.size.width, alignment: .leading)
                        .id("history-start")
                        .background {
                            DockHorizontalScrollObserver(
                                reorder: model.dockReorder,
                                hasItems: !model.rows.isEmpty,
                                isScrolledFromStart: model.dockScrolledFromStart,
                                scrollToStartToken: dockStartRequest,
                                onScrolledFromStartChanged: { scrolled in
                                    guard model.dockScrolledFromStart != scrolled else { return }
                                    withMotion(DFMotion.snappy) {
                                        model.setDockScrolledFromStart(scrolled)
                                    }
                                },
                                onFallbackScrollToStart: {
                                    withMotion(DFMotion.settle) {
                                        proxy.scrollTo("history-start", anchor: .leading)
                                    }
                                }
                            )
                        }
                        .historyInfiniteScroll(model.nextPage, axis: .horizontal, load: model.loadNextPage)
                    }
                    .scrollIndicators(.never)
                    .id(model.loadedSearch)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .overlay(alignment: .topLeading) {
                if !model.rows.isEmpty && model.dockScrolledFromStart {
                    DockJumpToStartFloatingButton(
                        onAction: {
                            guard let first = model.rows.first else { return }
                            searchFocused = false
                            model.dismissDockHoverPreview(suppressPointer: true)
                            model.select(first.id)
                            withMotion(DFMotion.snappy) {
                                model.setDockScrolledFromStart(false)
                            }
                            dockStartRequest += 1
                        },
                        onHoverChanged: { inside in
                            if inside {
                                model.dismissDockHoverPreview(suppressPointer: false)
                            }
                        }
                    )
                    .padding(.leading, 14)
                    .padding(.top, 103)
                    .transition(
                        reduceMotion
                            ? .opacity
                            : .opacity
                                .combined(with: .scale(scale: 0.84))
                                .combined(with: .offset(x: -10))
                    )
                }
            }
            .onAppear {
                if let id = model.selection { proxy.scrollTo(id) }
            }
            .onChange(of: model.sessionID) { _, _ in
                model.setDockScrolledFromStart(false)
            }
            .onChange(of: model.rows.isEmpty) { _, isEmpty in
                if isEmpty {
                    model.setDockScrolledFromStart(false)
                }
            }
            .onChange(of: model.scrollRequestID) { _, id in
                guard let id, model.isDockMode else { return }
                proxy.scrollTo(id)
                model.scrollRequestID = nil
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

    private func prepareAI(_ ids: [UUID]) {
        let rows = model.rows
        let store = model.runtime.readyAIIntegration?.selectionStore
        onClose()
        store?.present(ids: ids, rows: rows)
    }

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
            onMenuWillOpen: {
                model.dismissDockHoverPreview(suppressPointer: true)
            },
            onSelect: {
                searchFocused = false
                model.select(entry.id)
            },
            onCopy: { onCopy(entry.id) },
            onToggleFavorite: { model.toggleFavorite(entry) },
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
            onPrepareAI: { prepareAI(model.batch.members.contains(entry.id) ? model.batch.ids : [entry.id]) },
            onEditTitle: { model.requestTitleEdit(entry) },
            onSave: { onSave(entry) },
            onEditContent: { point in onEditContent(entry, point) },
            onOpenInPreview: { onOpenInPreview(entry) },
            onToggleList: { targetList in model.toggleListMembership(entry, listID: targetList) },
            onCreateList: { model.requestCreateList(for: entry) },
            onDelete: { model.delete(entry.id) },
            onPreview: { model.previewFromMenu(entry, displayMode: displayMode) },
            onSendToPeer: { peerID in onSendToPeer(entry, peerID) },
            onRunWorkflow: { flow in onRunWorkflow(entry, flow) }
        )
    }

    private func searchField(width: CGFloat?, height: CGFloat) -> some View {
        HStack(spacing: 7) {
            DFIcon(.search, size: 13)
                .foregroundStyle(DFPalette.tertiaryText(scheme))
            TextField("搜索最近剪贴板…", text: $model.query)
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
                    .font(DFType.tiny.weight(.semibold))
                    .foregroundStyle(DFPalette.tertiaryText(scheme))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(
                        DFPalette.glassPill(scheme),
                        in: RoundedRectangle(cornerRadius: DFRadius.badge, style: .continuous)
                    )
                    .opacity(model.commandHeld ? 1 : 0.72)
                    .accessibilityHidden(!model.commandHeld)
            } else {
                Button { model.query = "" } label: {
                    DFIcon(.xCircle, size: 13)
                        .frame(width: 24, height: 24)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(DFPalette.secondaryText(scheme))
                .accessibilityLabel("清除搜索")
            }
        }
        .padding(.horizontal, 12)
        .frame(width: width, height: height)
        .frame(maxWidth: width == nil ? .infinity : nil)
        .background(DFPalette.glassBlockFill(scheme), in: Capsule())
        .overlay {
            Capsule()
                .strokeBorder(
                    searchFocused ? DFPalette.glassSelectionBorder(scheme) : DFPalette.glassBlockBorder(scheme),
                    lineWidth: searchFocused ? 1.25 : DFMetrics.hairline
                )
        }
        .shadow(color: DFPalette.glassAmbientShadow(scheme), radius: 5, y: 1.5)
        .animation(reduceMotion ? nil : DFMotion.snappy, value: searchFocused)
    }

    private var activeFilterKey: String {
        if let listID = model.listID { return "list:\(listID)" }
        if model.favoritesOnly { return "favorites" }
        if model.selectedKind == .image { return "image" }
        return "all"
    }

    private func filterTabs(compact: Bool) -> some View {
        DFScrollableGlassCapsuleTrack(
            padding: 3,
            legible: true,
            alignment: .leading,
            scrollResetID: AnyHashable(model.sessionID),
            activeScrollTarget: AnyHashable(activeFilterKey)
        ) {
            HStack(spacing: 2) {
                tabPill(
                    key: "all",
                    title: "全部",
                    symbol: "square.grid.2x2",
                    compact: compact,
                    active: activeFilterKey == "all",
                    action: { withMotion(DFMotion.snappy) { model.selectFilter() } }
                )
                .id(AnyHashable("all"))
                tabPill(
                    key: "image",
                    title: "图片",
                    symbol: "photo",
                    compact: compact,
                    active: activeFilterKey == "image",
                    action: { withMotion(DFMotion.snappy) { model.selectFilter(kind: .image) } }
                )
                .id(AnyHashable("image"))
                tabPill(
                    key: "favorites",
                    title: "收藏",
                    symbol: "star",
                    compact: compact,
                    active: activeFilterKey == "favorites",
                    action: { withMotion(DFMotion.snappy) { model.selectFilter(favorites: true) } }
                )
                .id(AnyHashable("favorites"))
                ForEach(model.lists, id: \.id) { list in
                    let key = "list:\(list.id)"
                    tabPill(
                        key: key,
                        title: list.name,
                        symbol: "folder",
                        compact: false,
                        active: activeFilterKey == key,
                        action: { withMotion(DFMotion.snappy) { model.selectFilter(listID: list.id) } }
                    )
                    .id(AnyHashable(key))
                }
            }
        }
    }

    private func tabPill(
        key: String,
        title: String,
        symbol: String,
        compact: Bool,
        active: Bool,
        action: @escaping () -> Void
    ) -> some View {
        HistoryPanelTabPill(
            title: title,
            symbol: symbol,
            compact: compact,
            active: active,
            reduceMotion: reduceMotion,
            namespace: panelMotionNamespace,
            action: action
        )
    }

    private var moreMenu: some View {
        Menu {
            Button("查看全部历史") {
                onClose()
                onOpenMainWindow()
            }
            Divider()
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

// MARK: - 竖版单列独立瓷块（柔雾瓷块风格：纯白大圆角 Block + 语义微点 + 底部元数据微胶囊）

private struct HistoryPanelBadge: View {
    let index: Int
    let focused: Bool
    let showShortcut: Bool
    let batchMode: Bool
    let order: Int?

    var body: some View {
        if batchMode {
            ClipboardSelectionIndicator(order: order)
                .overlay {
                    if focused {
                        Circle().inset(by: -2).stroke(DFPalette.systemAccent, lineWidth: 1.5)
                    }
                }
                .fixedSize()
        } else if index < 9 {
            DFGlassMicroBadge("⌘ \(index + 1)", inverted: focused)
                .opacity(showShortcut || focused ? 1 : 0.72)
        }
    }
}

private struct HistoryPanelRow: View {
    let entry: HistoryEntry
    let originDeviceName: String
    let isRemote: Bool
    let selected: Bool
    let badge: HistoryPanelBadge
    let sessionID: UUID
    let session: HistorySession?
    let menuContext: HistoryPanelMenuContext
    let onSelect: () -> Void
    let onPaste: () -> Void

    @State private var thumbnail: NSImage?
    @State private var hovering = false
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var hasImage: Bool { HistoryMasonryLayout.hasImage(entry) || HistoryMasonryLayout.isImageFile(entry) }
    private var remoteUnavailable: Bool { entry.availability != .local }
    private var customTitle: String? {
        let trimmed = entry.title.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
    private var kindKey: String {
        if entry.formats.contains(FinderHistoryReference.format) { return "file" }
        if hasImage { return "image" }
        if HistoryCardKind.linkURL(in: entry.preview.trimmingCharacters(in: .whitespacesAndNewlines)) != nil { return "link" }
        return "text"
    }
    private var kindSymbol: String {
        switch kindKey {
        case "file": "doc"
        case "image": "photo"
        case "link": "link"
        default: "text.alignleft"
        }
    }
    private var metaLabel: String { HistoryMasonryLayout.dockMetaLabel(for: entry) }
    private var cardShape: RoundedRectangle {
        RoundedRectangle(cornerRadius: DFRadius.block, style: .continuous)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let customTitle {
                Text(customTitle)
                    .font(DFType.bodyMedium.weight(.semibold))
                    .foregroundStyle(Color.primary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(DFPalette.glassBlockSubtle(scheme), in: Rectangle())
                    .overlay(alignment: .bottom) {
                        Rectangle()
                            .fill(DFPalette.line(scheme).opacity(0.65))
                            .frame(height: DFMetrics.hairline)
                    }
            }

            VStack(alignment: .leading, spacing: 8) {
                // 内容主体
                rowContent

                // 底行：类型 icon · 时间 · 大小 · 来源(设备) · 快捷键（右下角保留源软件水印）
                HStack(spacing: 6) {
                    Image(systemName: kindSymbol)
                        .font(DFType.scaledIcon(11.5, weight: .semibold))
                        .foregroundStyle(DFPalette.clipTint(kindKey, scheme))
                    Text(HistoryMasonryLayout.relativeChineseTime(milliseconds: entry.lastUsedMilliseconds))
                        .font(DFType.caption)
                        .monospacedDigit()
                        .foregroundStyle(DFPalette.tertiaryText(scheme))
                        .lineLimit(1)
                        .fixedSize()
                    if !metaLabel.isEmpty {
                        DFGlassMicroBadge(metaLabel)
                    }
                    DFGlassMicroBadge(isRemote ? originDeviceName : "本机")
                    if entry.favorite {
                        Image(systemName: "star.fill")
                            .font(DFType.scaledIcon(10.5, weight: .semibold))
                            .foregroundStyle(DFPalette.warning)
                            .accessibilityLabel("已收藏")
                    }
                    if entry.ocrMatched {
                        DFGlassMicroBadge("OCR", tint: DFPalette.success)
                    }
                    if remoteUnavailable {
                        Image(systemName: "arrow.down.circle")
                            .font(DFType.caption)
                            .foregroundStyle(DFPalette.secondaryText(scheme))
                    }

                    Spacer(minLength: 4)

                    badge
                }
            }
            .padding(.horizontal, 12)
            .padding(.top, customTitle != nil ? 9 : 11)
            .padding(.bottom, 10)
        }
        .background {
            ZStack {
                cardShape.fill(selected ? DFPalette.glassSelectedBlockFill(scheme) : DFPalette.glassBlockFill(scheme))
                if selected {
                    cardShape.fill(DFPalette.glassSelectionWash(scheme))
                }
            }
        }
        .overlay(alignment: .bottomTrailing) { rowWatermark }
        .clipShape(cardShape)
        .overlay {
            cardShape.strokeBorder(
                selected ? DFPalette.glassSelectionBorder(scheme)
                    : (hovering ? DFPalette.line(scheme) : DFPalette.glassBlockBorder(scheme)),
                lineWidth: selected ? 2.0 : 0.75
            )
        }
        .shadow(
            color: selected ? DFPalette.glassSelectionShadow(scheme)
                : (hovering ? DFPalette.glassHoverShadow(scheme) : DFPalette.glassAmbientShadow(scheme)),
            radius: selected ? 12 : (hovering ? 9 : 7),
            y: selected ? 4 : 2
        )
        .animation(reduceMotion ? nil : DFMotion.snappy, value: hovering)
        .animation(reduceMotion ? nil : DFMotion.snappy, value: selected)
        .contentShape(cardShape)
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

    @ViewBuilder private var rowContent: some View {
        if hasImage {
            HistoryPanelCardImage(
                image: thumbnail,
                loading: false,
                maxHeight: 96,
                unavailable: remoteUnavailable ? "待获取图片" : "图片不可用"
            )
        } else if kindKey == "link" {
            let parts = HistoryCardKind.linkParts(in: entry.preview)
            VStack(alignment: .leading, spacing: 2) {
                Text(parts?.host ?? HistoryMasonryLayout.panelClipboardTitle(entry))
                    .font(DFType.bodyMedium.weight(.semibold))
                    .foregroundStyle(Color.primary)
                    .lineLimit(1)
                if let path = parts?.path, !path.isEmpty {
                    Text(path)
                        .font(DFType.caption)
                        .foregroundStyle(DFPalette.secondaryText(scheme))
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        } else {
            let bodyText = entry.preview.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? HistoryMasonryLayout.panelClipboardTitle(entry)
                : entry.preview
            Text(bodyText)
                .font(DFType.body)
                .lineSpacing(2)
                .foregroundStyle(Color.primary)
                .lineLimit(2)
                .truncationMode(.tail)
                .multilineTextAlignment(.leading)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    @ViewBuilder private var rowWatermark: some View {
        if let icon = ClipboardAppInfoCache.shared.icon(for: entry.sourceAppID) {
            Image(nsImage: icon)
                .resizable()
                .scaledToFit()
                .frame(width: 68, height: 68)
                .rotationEffect(.degrees(-35))
                .offset(x: 16, y: 16)
                .opacity(scheme == .dark ? 0.10 : 0.08)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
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

// MARK: - 竖版两列瀑布流网格与「柔雾瓷块」卡片

private struct HistoryPanelMasonryGrid<Card: View>: View {
    let entries: [HistoryEntry]
    let columnCount: Int
    @ViewBuilder let card: (HistoryEntry) -> Card

    var body: some View {
        let columns = HistoryMasonryLayout.panelColumns(for: entries, columnCount: columnCount)
        HStack(alignment: .top, spacing: HistoryMasonryLayout.panelSpacing) {
            ForEach(columns.indices, id: \.self) { index in
                LazyVStack(spacing: HistoryMasonryLayout.panelSpacing) {
                    ForEach(columns[index], id: \.id) { entry in
                        card(entry)
                            .id(entry.id)
                            .transition(.opacity)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .top)
            }
        }
        .padding(.horizontal, 14)
        .padding(.top, 2)
        .padding(.bottom, 8)
        .animation(DFMotion.snappy, value: entries.count)
    }
}

private struct HistoryPanelGridCard: View {
    let entry: HistoryEntry
    let originDeviceName: String
    let isRemote: Bool
    let selected: Bool
    let badge: HistoryPanelBadge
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

    private static let maxContentHeight: CGFloat = 148

    private var hasImage: Bool { HistoryMasonryLayout.hasImage(entry) || HistoryMasonryLayout.isImageFile(entry) }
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
    private var metaLabel: String { HistoryMasonryLayout.dockMetaLabel(for: entry) }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: DFRadius.block, style: .continuous)
        ZStack(alignment: .topLeading) {
            ZStack {
                shape.fill(selected ? DFPalette.glassSelectedBlockFill(scheme) : DFPalette.glassBlockFill(scheme))
                if selected {
                    shape.fill(DFPalette.glassSelectionWash(scheme))
                }
            }
            .overlay(alignment: .bottomTrailing) { watermark }
            .clipShape(shape)

            VStack(spacing: 0) {
                if let customTitle {
                    Text(customTitle)
                        .font(DFType.section)
                        .foregroundStyle(Color.primary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .frame(maxWidth: .infinity, alignment: .center)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 11)
                        .padding(.vertical, 8)
                        .background(DFPalette.glassBlockSubtle(scheme), in: Rectangle())
                        .overlay(alignment: .bottom) {
                            Rectangle()
                                .fill(DFPalette.line(scheme).opacity(0.65))
                                .frame(height: DFMetrics.hairline)
                        }
                        .contentShape(Rectangle())
                        .onTapGesture(perform: onSelect)
                        .highPriorityGesture(TapGesture(count: 2).onEnded { onEditTitle() })
                }

                VStack(alignment: .leading, spacing: 8) {
                    content

                    if remoteUnavailable && !hasImage {
                        Text("使用时从来源设备获取")
                            .font(DFType.tiny)
                            .foregroundStyle(DFPalette.tertiaryText(scheme))
                    }

                    metadata
                }
                .padding(11)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
                .onTapGesture(perform: onSelect)
                .simultaneousGesture(TapGesture(count: 2).onEnded { onPaste() })
            }
        }
        .clipShape(shape)
        .overlay {
            shape.strokeBorder(
                selected ? DFPalette.glassSelectionBorder(scheme)
                    : (hovering ? DFPalette.line(scheme) : DFPalette.glassBlockBorder(scheme)),
                lineWidth: selected ? 2.0 : 0.75
            )
        }
        .shadow(
            color: selected ? DFPalette.glassSelectionShadow(scheme)
                : (hovering ? DFPalette.glassHoverShadow(scheme) : DFPalette.glassAmbientShadow(scheme)),
            radius: selected ? 12 : (hovering ? 9 : 7),
            y: selected ? 4 : 2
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
        } else if gridKindKey == "link" {
            let parts = HistoryCardKind.linkParts(in: entry.preview)
            VStack(alignment: .leading, spacing: 3) {
                Text(parts?.host ?? HistoryMasonryLayout.panelClipboardTitle(entry))
                    .font(DFType.bodyMedium.weight(.semibold))
                    .foregroundStyle(Color.primary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                if let path = parts?.path, !path.isEmpty {
                    Text(path)
                        .font(DFType.caption)
                        .foregroundStyle(DFPalette.secondaryText(scheme))
                        .lineLimit(2)
                        .truncationMode(.middle)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        } else {
            Text(HistoryMasonryLayout.panelClipboardTitle(entry))
                .font(DFType.detail)
                .lineSpacing(2)
                .lineLimit(4)
                .truncationMode(.tail)
                .multilineTextAlignment(.leading)
                .foregroundStyle(Color.primary)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var metadata: some View {
        HStack(spacing: 4) {
            Image(systemName: gridKindSymbol)
                .font(DFType.scaledIcon(10.5, weight: .semibold))
                .foregroundStyle(DFPalette.clipTint(gridKindKey, scheme))
            Text(HistoryPanelClock.format(milliseconds: entry.lastUsedMilliseconds))
                .font(DFType.tiny)
                .monospacedDigit()
                .foregroundStyle(DFPalette.tertiaryText(scheme))
                .lineLimit(1)
                .fixedSize()
            if !metaLabel.isEmpty {
                DFGlassMicroBadge(metaLabel)
            }
            if isRemote {
                DFGlassMicroBadge(originDeviceName)
            }
            if entry.favorite {
                Image(systemName: "star.fill")
                    .font(DFType.scaledIcon(10, weight: .semibold))
                    .foregroundStyle(DFPalette.warning)
                    .accessibilityLabel("已收藏")
            }
            if entry.ocrMatched {
                Image(systemName: "text.viewfinder")
                    .font(DFType.tiny)
                    .foregroundStyle(DFPalette.success)
            }
            if remoteUnavailable {
                Image(systemName: "arrow.down.circle")
                    .font(DFType.tiny)
                    .foregroundStyle(DFPalette.tertiaryText(scheme))
            }
            Spacer(minLength: 2)
            badge
        }
        .frame(maxWidth: .infinity)
    }

    @ViewBuilder private var watermark: some View {
        if let icon = ClipboardAppInfoCache.shared.icon(for: entry.sourceAppID) {
            Image(nsImage: icon)
                .resizable()
                .scaledToFit()
                .frame(width: 72, height: 72)
                .rotationEffect(.degrees(-45))
                .offset(x: 18, y: 18)
                .opacity(scheme == .dark ? 0.10 : 0.08)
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

// MARK: - 底部横版「柔雾瓷块」卡片（252×234pt 纯白大圆角 Bento 卡片）

private struct HistoryDockCard: View {
    let entry: HistoryEntry
    let originDeviceName: String
    let isRemote: Bool
    let selected: Bool
    let badge: HistoryPanelBadge
    let sessionID: UUID
    let session: HistorySession?
    let menuContext: HistoryPanelMenuContext
    let onSelect: () -> Void
    let onPaste: () -> Void
    let onEditTitle: () -> Void
    let onHoverChanged: (Bool, Bool) -> Void
    let onHoverMoved: (Bool) -> Void

    private struct TextTruncationMeasurement: Equatable {
        let entryID: UUID
        let textLength: Int
        let textHash: Int
        let maxLines: Int
        let ready: Bool
        let truncated: Bool
    }

    @State private var thumbnail: NSImage?
    @State private var loadingThumbnail = false
    @State private var hovering = false
    @State private var textTruncationMeasurement: TextTruncationMeasurement?
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var kind: DockKind { DockKind(entry: entry) }
    private var tint: Color { DFPalette.clipTint(kind.paletteKey, scheme) }
    private var secondary: Color { DFPalette.secondaryText(scheme) }
    private var tertiary: Color { DFPalette.tertiaryText(scheme) }
    private var remoteUnavailable: Bool { entry.availability != .local }
    private var customTitle: String? {
        let trimmed = entry.title.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
    private var textLineLimit: Int { customTitle != nil ? 5 : 6 }
    private var bodyText: String {
        entry.preview.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? HistoryMasonryLayout.panelClipboardTitle(entry)
            : entry.preview
    }
    private var isDefinitelyTruncatedText: Bool {
        guard kind == .text else { return false }
        return DockHoverPreviewTextPolicy.isDefinitelyTruncated(
            preview: entry.preview,
            textByteCount: entry.textByteCount,
            maxLines: textLineLimit,
            isLocal: entry.availability == .local
        )
    }
    private var isCurrentTextMeasuredTruncated: Bool {
        guard let measurement = textTruncationMeasurement,
              measurement.ready,
              measurement.entryID == entry.id,
              measurement.textLength == bodyText.utf8.count,
              measurement.textHash == bodyText.hashValue,
              measurement.maxLines == textLineLimit else {
            return false
        }
        return measurement.truncated
    }
    private var allowsHoverPreview: Bool {
        DockHoverPreviewTextPolicy.shouldAllowHoverPreview(
            isTextCard: kind == .text,
            isDefinitelyTruncated: isDefinitelyTruncatedText,
            isVisuallyTruncated: isCurrentTextMeasuredTruncated
        )
    }
    private var metaLabel: String { HistoryMasonryLayout.dockMetaLabel(for: entry) }
    private var cardShape: RoundedRectangle {
        RoundedRectangle(cornerRadius: DFRadius.block, style: .continuous)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let customTitle {
                fusedTitleHeader(customTitle)
            }

            VStack(alignment: .leading, spacing: 9) {
                cardContent
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                cardFooter
            }
            .padding(.horizontal, 13)
            .padding(.top, customTitle != nil ? 10 : 12)
            .padding(.bottom, 11)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .contentShape(Rectangle())
            .onTapGesture(perform: onSelect)
            .simultaneousGesture(TapGesture(count: 2).onEnded { onPaste() })
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background {
            ZStack {
                cardShape.fill(selected ? DFPalette.glassSelectedBlockFill(scheme) : DFPalette.glassBlockFill(scheme))
                if selected {
                    cardShape.fill(DFPalette.glassSelectionWash(scheme))
                }
            }
        }
        .overlay(alignment: .bottomTrailing) { sourceAppWatermark }
        .clipShape(cardShape)
        .overlay {
            cardShape.strokeBorder(borderColor, lineWidth: borderWidth)
        }
        .shadow(color: shadow.color, radius: shadow.radius, y: shadow.y)
        .scaleEffect(hovering && !selected && !reduceMotion ? 1.01 : 1)
        .offset(y: hovering && !selected && !reduceMotion ? -2 : 0)
        .animation(reduceMotion ? nil : DFMotion.snappy, value: hovering)
        .animation(reduceMotion ? nil : DFMotion.snappy, value: selected)
        .contentShape(cardShape)
        .onContinuousHover { phase in
            switch phase {
            case .active:
                if !hovering {
                    hovering = true
                    onHoverChanged(true, allowsHoverPreview)
                } else {
                    onHoverMoved(allowsHoverPreview)
                }
            case .ended:
                if hovering {
                    hovering = false
                    onHoverChanged(false, allowsHoverPreview)
                }
            }
        }
        .onChange(of: allowsHoverPreview) { _, allowed in
            if hovering {
                onHoverChanged(true, allowed)
            }
        }
        .historyPanelContextMenu(menuContext)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(customTitle ?? HistoryMasonryLayout.panelClipboardTitle(entry))
        .accessibilityAddTraits(selected ? .isSelected : [])
        .task(id: "\(entry.id.uuidString)-\(entry.lastUsedMilliseconds)-\(sessionID.uuidString)-\(entry.availability)") {
            await loadThumbnail()
        }
        .onDisappear {
            if hovering {
                hovering = false
                onHoverChanged(false, allowsHoverPreview)
            }
            thumbnail = nil
            loadingThumbnail = false
        }
    }

    private func fusedTitleHeader(_ title: String) -> some View {
        Text(title)
            .font(DFType.bodyMedium.weight(.semibold))
            .foregroundStyle(Color.primary)
            .lineLimit(1)
            .truncationMode(.tail)
            .frame(maxWidth: .infinity, alignment: .center)
            .multilineTextAlignment(.center)
            .padding(.horizontal, 13)
            .padding(.vertical, 9)
            .background(DFPalette.glassBlockSubtle(scheme), in: Rectangle())
            .overlay(alignment: .bottom) {
                Rectangle()
                    .fill(DFPalette.line(scheme).opacity(0.65))
                    .frame(height: DFMetrics.hairline)
            }
            .contentShape(Rectangle())
            .onTapGesture(perform: onSelect)
            .highPriorityGesture(TapGesture(count: 2).onEnded { onEditTitle() })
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
            VStack(alignment: .leading, spacing: 6) {
                RoundedRectangle(cornerRadius: DFRadius.control, style: .continuous)
                    .fill(tint.opacity(scheme == .dark ? 0.18 : 0.10))
                    .frame(width: 34, height: 34)
                    .overlay {
                        Image(systemName: "link")
                            .font(DFType.scaledIcon(14, weight: .semibold))
                            .foregroundStyle(tint)
                    }
                Text(parts?.host ?? HistoryMasonryLayout.panelClipboardTitle(entry))
                    .font(DFType.title)
                    .foregroundStyle(Color.primary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                if let path = parts?.path, !path.isEmpty {
                    Text(path)
                        .font(DFType.caption)
                        .foregroundStyle(secondary)
                        .lineLimit(3)
                        .truncationMode(.middle)
                }
            }
            .padding(.top, 2)
        case .file:
            let name = HistoryMasonryLayout.panelClipboardTitle(entry)
            VStack(alignment: .leading, spacing: 8) {
                RoundedRectangle(cornerRadius: DFRadius.card, style: .continuous)
                    .fill(tint.opacity(scheme == .dark ? 0.18 : 0.11))
                    .frame(width: 42, height: 42)
                    .overlay {
                        Image(systemName: "doc.fill")
                            .font(DFType.scaledIcon(18, weight: .semibold))
                            .foregroundStyle(tint)
                    }
                Text(name)
                    .font(DFType.bodyMedium.weight(.semibold))
                    .foregroundStyle(Color.primary)
                    .lineLimit(2)
                    .truncationMode(.middle)
            }
            .padding(.top, 4)
        case .text:
            let displayText = bodyText
            let maxLines = textLineLimit
            let needsMeasurement = !isDefinitelyTruncatedText
            DockCardMeasurableText(
                text: displayText,
                maxLines: maxLines,
                measureTruncation: needsMeasurement,
                onTruncationMeasured: { truncated in
                    let next = TextTruncationMeasurement(
                        entryID: entry.id,
                        textLength: displayText.utf8.count,
                        textHash: displayText.hashValue,
                        maxLines: maxLines,
                        ready: true,
                        truncated: truncated
                    )
                    if textTruncationMeasurement != next {
                        textTruncationMeasurement = next
                    }
                }
            )
        }
    }

    private var cardFooter: some View {
        HStack(spacing: 5) {
            Image(systemName: kind.symbol)
                .font(DFType.scaledIcon(11.5, weight: .semibold))
                .foregroundStyle(tint)
            Text(HistoryMasonryLayout.relativeChineseTime(milliseconds: entry.lastUsedMilliseconds))
                .font(DFType.caption)
                .monospacedDigit()
                .foregroundStyle(tertiary)
                .lineLimit(1)
                .fixedSize()
            if !metaLabel.isEmpty {
                DFGlassMicroBadge(metaLabel)
            }
            DFGlassMicroBadge(isRemote ? originDeviceName : "本机")
            if entry.favorite {
                Image(systemName: "star.fill")
                    .font(DFType.scaledIcon(10.5, weight: .semibold))
                    .foregroundStyle(DFPalette.warning)
                    .accessibilityLabel("已收藏")
            }
            if entry.ocrMatched {
                DFGlassMicroBadge("OCR", tint: DFPalette.success)
            }
            if remoteUnavailable {
                Image(systemName: "arrow.down.circle")
                    .font(DFType.caption)
                    .foregroundStyle(secondary)
            }
            Spacer(minLength: 2)
            badge
        }
        .frame(height: 22)
    }

    @ViewBuilder private var sourceAppWatermark: some View {
        if let icon = ClipboardAppInfoCache.shared.icon(for: entry.sourceAppID) {
            Image(nsImage: icon)
                .resizable()
                .scaledToFit()
                .frame(width: 84, height: 84)
                .rotationEffect(.degrees(-45))
                .offset(x: 20, y: 20)
                .opacity(scheme == .dark ? 0.10 : 0.08)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }

    private var borderColor: Color {
        if selected { return DFPalette.glassSelectionBorder(scheme) }
        if hovering { return DFPalette.line(scheme) }
        return DFPalette.glassBlockBorder(scheme)
    }

    private var borderWidth: CGFloat {
        selected ? 2.0 : (hovering ? 0.9 : 0.75)
    }

    private var shadow: (color: Color, radius: CGFloat, y: CGFloat) {
        if selected { return (DFPalette.glassSelectionShadow(scheme), 12, 4) }
        if hovering { return (DFPalette.glassHoverShadow(scheme), 10, 3) }
        return (DFPalette.glassAmbientShadow(scheme), 7, 2)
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

    private enum DockKind {
        case text, image, link, file

        init(entry: HistoryEntry) {
            if HistoryMasonryLayout.isImageFile(entry) { self = .image; return }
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

/// 苹果原生液态玻璃外框：竖屏与横屏统一由 `DFGlassPanelChrome`（macOS 26+ 为 `NSGlassEffectView`）呈现。
private struct HistoryPanelChrome: ViewModifier {
    let dock: Bool

    func body(content: Content) -> some View {
        content
            .modifier(DFGlassPanelChrome(cornerRadius: DFRadius.glassShell))
    }
}

private struct HistoryPanelTabPill: View {
    let title: String
    let symbol: String
    let compact: Bool
    let active: Bool
    let reduceMotion: Bool
    let namespace: Namespace.ID
    let action: () -> Void

    @State private var hovering = false
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: symbol)
                    .font(DFType.scaledIcon(compact ? 11 : 12, weight: active ? .semibold : .medium))
                if active || !compact {
                    Text(title)
                        .font(active ? DFType.caption.weight(.semibold) : DFType.caption.weight(.medium))
                        .lineLimit(1)
                }
            }
            .foregroundStyle(active ? Color.primary : (hovering ? Color.primary : DFPalette.glassLegibleText(scheme)))
            .padding(.horizontal, active ? (compact ? 10 : 11) : (compact ? 8 : 9))
            .frame(height: 26)
            .background {
                if active {
                    Capsule()
                        .fill(DFPalette.glassActivePill(scheme))
                        .overlay {
                            Capsule().strokeBorder(DFPalette.glassBlockBorder(scheme), lineWidth: DFMetrics.hairline)
                        }
                        .shadow(color: DFShadow.rowColor, radius: 4, y: 1.5)
                        .modifier(PanelOptionalMatchedGeometry(
                            id: "filterTab",
                            namespace: namespace,
                            enabled: !reduceMotion
                        ))
                } else if hovering {
                    Capsule()
                        .fill(DFPalette.sidebarHover(scheme))
                }
            }
            .contentShape(Capsule())
        }
        .buttonStyle(.dfPressScale)
        .onHover { hovering = $0 }
        .accessibilityLabel(title)
        .accessibilityAddTraits(active ? .isSelected : [])
    }
}

private struct HistoryPanelMoreIcon: View {
    @State private var hovering = false
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        DFIcon(.ellipsis, size: 14)
            .foregroundStyle(hovering ? Color.primary : DFPalette.glassLegibleText(scheme))
            .frame(width: 28, height: 26)
            .background(
                hovering ? DFPalette.sidebarHover(scheme) : Color.clear,
                in: Capsule()
            )
            .contentShape(Capsule())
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

@MainActor
private final class WeakNSViewBox {
    weak var view: NSView?
    init(_ view: NSView?) {
        self.view = view
    }
}

private struct HistoryDockCardAnchorView: NSViewRepresentable {
    let entryID: UUID
    let onRegister: @MainActor (UUID, NSView) -> Void
    let onUnregister: @MainActor (UUID, NSView) -> Void

    func makeNSView(context: Context) -> AnchorNSView {
        let view = AnchorNSView()
        view.entryID = entryID
        view.onUnregister = onUnregister
        onRegister(entryID, view)
        return view
    }

    func updateNSView(_ view: AnchorNSView, context: Context) {
        if let oldID = view.entryID, oldID != entryID {
            onUnregister(oldID, view)
        }
        view.entryID = entryID
        view.onUnregister = onUnregister
        onRegister(entryID, view)
    }

    static func dismantleNSView(_ view: AnchorNSView, coordinator: Void) {
        if let id = view.entryID {
            view.onUnregister?(id, view)
        }
    }

    @MainActor
    final class AnchorNSView: NSView {
        var entryID: UUID?
        var onUnregister: (@MainActor (UUID, NSView) -> Void)?
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
}

private struct DockJumpToStartFloatingButton: View {
    let onAction: () -> Void
    let onHoverChanged: (Bool) -> Void

    @State private var hovering = false
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Button(action: onAction) {
            Image(systemName: "arrow.left.to.line")
                .font(DFType.scaledIcon(13.5, weight: .semibold))
                .foregroundStyle(hovering ? Color.primary : DFPalette.glassLegibleText(scheme))
                .offset(x: hovering && !reduceMotion ? -1.5 : 0)
                .frame(width: 36, height: 36)
                .background {
                    Circle()
                        .fill(hovering ? DFPalette.glassActivePill(scheme).opacity(0.22) : Color.clear)
                }
                .dfGlassPill(interactive: true)
                .contentShape(Circle())
        }
        .buttonStyle(DFPressScaleButtonStyle(pressedScale: 0.94))
        .scaleEffect(hovering && !reduceMotion ? 1.05 : 1)
        .animation(reduceMotion ? nil : DFMotion.snappy, value: hovering)
        .onHover { inside in
            hovering = inside
            onHoverChanged(inside)
        }
        .accessibilityLabel("回到最左侧")
    }
}

private struct DockHorizontalScrollObserver: NSViewRepresentable {
    let reorder: HistoryDockReorder
    let hasItems: Bool
    let isScrolledFromStart: Bool
    let scrollToStartToken: Int
    let onScrolledFromStartChanged: @MainActor (Bool) -> Void
    let onFallbackScrollToStart: @MainActor () -> Void

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: ObserverNSView, context: Context) -> CGSize? {
        proposal.replacingUnspecifiedDimensions()
    }

    func makeNSView(context: Context) -> ObserverNSView {
        let view = ObserverNSView()
        reorder.rail = view
        view.hasItems = hasItems
        view.syncExternalScrolledState(isScrolledFromStart)
        view.lastHandledStartToken = scrollToStartToken
        view.onScrolledFromStartChanged = onScrolledFromStartChanged
        view.onFallbackScrollToStart = onFallbackScrollToStart
        return view
    }

    func updateNSView(_ view: ObserverNSView, context: Context) {
        reorder.rail = view
        view.hasItems = hasItems
        view.syncExternalScrolledState(isScrolledFromStart)
        view.onScrolledFromStartChanged = onScrolledFromStartChanged
        view.onFallbackScrollToStart = onFallbackScrollToStart
        view.attachIfNeeded()
        if view.lastHandledStartToken != scrollToStartToken {
            view.lastHandledStartToken = scrollToStartToken
            view.beginScrollToStartTransition()
            DispatchQueue.main.async { [weak view] in
                view?.scrollToStart()
            }
        } else {
            DispatchQueue.main.async { [weak view] in
                view?.syncOffset()
            }
        }
    }

    static func dismantleNSView(_ view: ObserverNSView, coordinator: Void) {
        view.detach()
    }

    @MainActor
    final class ObserverNSView: NSView {
        var hasItems = false
        var lastHandledStartToken = 0
        var onScrolledFromStartChanged: (@MainActor (Bool) -> Void)?
        var onFallbackScrollToStart: (@MainActor () -> Void)?

        private weak var observedScrollView: NSScrollView?
        private weak var observedClipView: NSClipView?
        private weak var observedDocumentView: NSView?
        private var lastReportedScrolled: Bool?
        private var isAnimatingToStart = false
        private var animationGeneration: UInt64 = 0

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        func syncExternalScrolledState(_ scrolled: Bool) {
            if !isAnimatingToStart {
                lastReportedScrolled = scrolled
            }
        }

        func beginScrollToStartTransition() {
            isAnimatingToStart = true
            lastReportedScrolled = false
        }

        override func viewDidMoveToSuperview() {
            super.viewDidMoveToSuperview()
            if superview == nil {
                detach()
            } else {
                attachIfNeeded()
                DispatchQueue.main.async { [weak self] in
                    self?.syncOffset()
                }
            }
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window == nil {
                detach()
            } else {
                attachIfNeeded()
                DispatchQueue.main.async { [weak self] in
                    self?.syncOffset()
                }
            }
        }

        func attachIfNeeded() {
            guard let scrollView = enclosingScrollView else { return }
            let clipView = scrollView.contentView
            let documentView = scrollView.documentView
            if observedScrollView === scrollView,
               observedClipView === clipView,
               observedDocumentView === documentView {
                return
            }
            detach()
            observedScrollView = scrollView
            observedClipView = clipView
            observedDocumentView = documentView

            clipView.postsBoundsChangedNotifications = true
            clipView.postsFrameChangedNotifications = true
            let center = NotificationCenter.default
            center.addObserver(self, selector: #selector(handleScrollNotification), name: NSView.boundsDidChangeNotification, object: clipView)
            center.addObserver(self, selector: #selector(handleScrollNotification), name: NSView.frameDidChangeNotification, object: clipView)
            center.addObserver(self, selector: #selector(handleWillStartLiveScroll), name: NSScrollView.willStartLiveScrollNotification, object: scrollView)
            center.addObserver(self, selector: #selector(handleScrollNotification), name: NSScrollView.didLiveScrollNotification, object: scrollView)
            center.addObserver(self, selector: #selector(handleScrollNotification), name: NSScrollView.didEndLiveScrollNotification, object: scrollView)
            if let documentView {
                documentView.postsFrameChangedNotifications = true
                center.addObserver(self, selector: #selector(handleScrollNotification), name: NSView.frameDidChangeNotification, object: documentView)
            }
        }

        func detach() {
            NotificationCenter.default.removeObserver(self)
            observedScrollView = nil
            observedClipView = nil
            observedDocumentView = nil
            lastReportedScrolled = nil
            isAnimatingToStart = false
        }

        @objc private func handleWillStartLiveScroll(_ notification: Notification) {
            isAnimatingToStart = false
            syncOffset()
        }

        @objc private func handleScrollNotification(_ notification: Notification) {
            syncOffset()
        }

        func syncOffset() {
            guard let scrollView = observedScrollView ?? enclosingScrollView else {
                isAnimatingToStart = false
                report(false)
                return
            }
            let offset = Double(scrollView.contentView.bounds.origin.x + scrollView.contentInsets.left)
            let scrolled = DockRailScrollPolicy.shouldShowJumpToStart(
                horizontalOffset: offset,
                hasItems: hasItems
            )
            if isAnimatingToStart {
                if !scrolled {
                    isAnimatingToStart = false
                    report(false)
                }
                return
            }
            report(scrolled)
        }

        func scrollToStart() {
            attachIfNeeded()
            guard let scrollView = observedScrollView ?? enclosingScrollView else {
                isAnimatingToStart = false
                onFallbackScrollToStart?()
                return
            }
            let clipView = scrollView.contentView
            let target = NSPoint(x: -scrollView.contentInsets.left, y: clipView.bounds.origin.y)
            report(false)
            if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
                isAnimatingToStart = false
                clipView.scroll(to: target)
                scrollView.reflectScrolledClipView(clipView)
                syncOffset()
                return
            }
            animationGeneration &+= 1
            let generation = animationGeneration
            isAnimatingToStart = true
            NSAnimationContext.runAnimationGroup({ context in
                context.duration = 0.24
                context.timingFunction = CAMediaTimingFunction(name: .easeOut)
                clipView.animator().setBoundsOrigin(target)
            }, completionHandler: { [weak self, weak scrollView] in
                MainActor.assumeIsolated {
                    if let scrollView {
                        scrollView.reflectScrolledClipView(scrollView.contentView)
                    }
                    guard let self, self.animationGeneration == generation else { return }
                    self.isAnimatingToStart = false
                    self.syncOffset()
                }
            })
        }

        private func report(_ scrolled: Bool) {
            guard lastReportedScrolled != scrolled else { return }
            lastReportedScrolled = scrolled
            onScrolledFromStartChanged?(scrolled)
        }
    }
}

struct DockCardMeasurableText: View {
    let text: String
    let maxLines: Int
    let measureTruncation: Bool
    let onTruncationMeasured: (Bool) -> Void

    private struct LayoutSnapshot: Equatable {
        let textLength: Int
        let textHash: Int
        let maxLines: Int
        let ready: Bool
        let truncated: Bool
    }

    var body: some View {
        let measureText = DockHoverPreviewTextPolicy.trimmingTrailingNewlines(text)
        Text(text)
            .font(DFType.body)
            .lineSpacing(2.5)
            .lineLimit(maxLines)
            .truncationMode(.tail)
            .multilineTextAlignment(.leading)
            .foregroundStyle(Color.primary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background {
                if measureTruncation {
                    GeometryReader { visibleProxy in
                        let width = visibleProxy.size.width
                        let visibleHeight = visibleProxy.size.height
                        Text(measureText)
                            .font(DFType.body)
                            .lineSpacing(2.5)
                            .multilineTextAlignment(.leading)
                            .fixedSize(horizontal: false, vertical: true)
                            .background {
                                GeometryReader { fullProxy in
                                    let fullHeight = fullProxy.size.height
                                    let ready = width > 0 && visibleHeight > 0 && fullHeight > 0
                                    let snapshot = LayoutSnapshot(
                                        textLength: text.utf8.count,
                                        textHash: text.hashValue,
                                        maxLines: maxLines,
                                        ready: ready,
                                        truncated: ready && fullHeight > visibleHeight + 1.0
                                    )
                                    Color.clear.onChange(of: snapshot, initial: true) { _, next in
                                        guard next.ready else { return }
                                        onTruncationMeasured(next.truncated)
                                    }
                                }
                            }
                            .frame(width: width > 0 ? width : nil, alignment: .leading)
                            .hidden()
                    }
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                }
            }
    }
}
