import OSLog
import SwiftUI
import AppKit
import DeskFuseEngine

/// Selection and searches are temporary UI state. Only an explicit restore
/// command changes the pasteboard, and only its applied event dismisses the panel.
struct MenuBarClipboardView: View {
    @Bindable var store: AppStore
    @Environment(\.openWindow) private var openWindow
    @FocusState private var searchFocused: Bool
    @State private var query = ""
    @State private var debouncedSearch = ""
    @State private var source: String?
    @State private var selectedID: UInt64?
    @State private var keyboardScrollID: UInt64?
    @State private var presentationOrder: [UInt64] = []
    @Bindable private var library = ClipboardLibraryStore.shared
    @State private var listID: String?
    @AppStorage("deskfuse.clipboard.displayMode") private var displayMode: ClipboardDisplayMode = .list
    @State private var pageItems: [ClipboardLibraryItem] = []
    @State private var pageRevision: UInt64?
    @State private var commandHeld = false
    @State private var nextOffset: Int?
    @State private var nextCursor: ClipboardLibraryCursor?
    @State private var calendarRevision = 0
    @State private var searching = false
    @State private var pageRequest = UUID()
    @State private var paginationGeneration = UUID()
    @State private var searchError: String?
    @State private var copyError: String?
    @State private var copying = false
    @State private var showCopyProgress = false
    @State private var preparationToken: String?
    @State private var session = UUID()
    @State private var panelActive = false
    @State private var lastPanelEndedAt: Date?
    @State private var fileAvailability: [UInt64: Bool] = [:]
    @State private var panel = MenuBarPanelHandle()
    @State private var previewing = false
    @State private var previewContent: ClipboardContent?
    @State private var previewImage: NSImage?
    @State private var previewAnchor = ClipboardQuickLookAnchor()
    @State private var previewID: UInt64?
    @State private var previewTask: Task<Void, Never>?
    @State private var followTask: Task<Void, Never>?
    @State private var followID: UInt64?
    @AppStorage(wrappedValue: ClipboardOCRIndexer.defaultAutomaticIndexing,
                 ClipboardOCRIndexer.automaticIndexingKey)
    private var automaticOCR: Bool
    /// 底部面板从窗口底边升起的展开状态。窗口位置固定，只移动内容（同 Clipbara）。
    @State private var dockRevealed = false
    @Environment(\.colorScheme) private var colorScheme

    /// 横/竖布局由面板控制器持有：右上角按钮就地切换后，这里立即跟着换版式。
    private var dockMode: Bool { ClipboardPanelController.shared.dockPresentation }

    private var history: [HistoryItem] { store.snapshot?.history ?? [] }
    /// 设备 ID → 展示名，本机统一为「这台 Mac」，与历史来源和预览头部一致。
    private var deviceNames: [String: String] { library.displayDeviceNames(snapshot: store.snapshot) }
    private var sourceChoices: [ClipboardLibraryChoice] {
        library.sourceChoices(legacyNames: history.map(\.source), snapshot: store.snapshot)
    }
    /// Every record the panel may show, deduplicated and ordered newest first.
    /// The library page already carries the engine's order key; snapshot-only
    /// records are merged by the same key instead of being prepended, so a
    /// remote row newer than the local history still sorts to the top.
    private var baseItems: [HistoryItem] {
        // Record identity must be unique: `ForEach` and the per-card lookup
        // dictionaries both key on `id`. Engine snapshots are normally unique,
        // but a stale or legacy entry must never trap the panel on duplicates.
        var seen = Set<UInt64>()
        let page = library.project(pageItems, revision: pageRevision, listID: listID, search: query, source: source).compactMap { item -> HistoryItem? in
            let display = library.displayItem(item, snapshot: store.snapshot)
            return seen.insert(display.id).inserted ? display : nil
        }
        var order: [UInt64: UInt64] = [:]
        for item in pageItems { order[item.id] = item.sort_at_ms ?? item.copied_at_ms ?? 0 }
        // `pageItems` is only refreshed while the panel is open, so a record copied
        // while it was closed would wait for the library query to appear. The engine
        // snapshot history is already in memory and current; merge those records in
        // by recency. Active searches and list filters keep the query as the source
        // of truth because their ordering and membership differ.
        guard query.isEmpty, source == nil, listID == nil, !history.isEmpty else { return page }
        let fresh = history.filter { !library.isLocallyDeleted($0.id) && seen.insert($0.id).inserted }
        guard !fresh.isEmpty else { return page }
        for item in fresh { order[item.id] = item.copiedAtMs ?? 0 }
        return (fresh + page).sorted {
            let left = order[$0.id] ?? 0, right = order[$1.id] ?? 0
            return left == right ? $0.id > $1.id : left > right
        }
    }
    /// Remote index file rows with no local payload are omitted: the panel
    /// previously rendered an "文件不可用" marker after the async probe, which
    /// grew the card and shifted the whole list. Only that stable, engine-reported
    /// case is filtered; local records are never hidden, and an async probe only
    /// disables copy instead of removing a row that already rendered.
    private var items: [HistoryItem] {
        let unavailable = Set(pageItems.lazy.filter { $0.remote == true && $0.available == false }.map(\.id))
        let ranks = Dictionary(uniqueKeysWithValues: presentationOrder.enumerated().map { ($0.element, $0.offset) })
        let ordered = presentationOrder.isEmpty ? baseItems : baseItems.sorted {
            let left = ranks[$0.id], right = ranks[$1.id]
            if let left, let right { return left < right }
            if left != nil { return false }
            if right != nil { return true }
            return ($0.copiedAtMs ?? 0, $0.id) > ($1.copiedAtMs ?? 0, $1.id)
        }
        return ordered.filter { item in
            guard item.fileCount > 0 else { return true }
            return !unavailable.contains(item.id)
        }
    }
    private var titles: [UInt64: String] {
        Dictionary(library.project(pageItems, revision: pageRevision, listID: listID).compactMap { item in
            (item.title?.isEmpty == false) ? (item.id, item.title!) : nil
        }, uniquingKeysWith: { _, latest in latest })
    }
    private var selectedItem: HistoryItem? { items.first { $0.id == selectedID } }
    private var searchKey: String {
        "\(listID ?? "")|\(query)|\(source ?? "")|\(library.revision)|\(library.reloadRevision)|\(panelActive)|\(history.map(\.id))|\(calendarRevision)"
    }

    var body: some View {
        currentLayout
            .scrollIndicators(.never)
            .modifier(ClipboardPanelSizing(dock: dockMode))
            .modifier(ClipboardPanelChrome(dock: dockMode))
            .offset(y: dockMode && !dockRevealed ? ClipboardPanelController.shared.panelHeight : 0)
            .overlay(alignment: .top) { dockStatusToast }
            .onChange(of: ClipboardPanelController.shared.dockPresentation) { _, isDock in
                guard isDock else { dockRevealed = true; return }
                guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { dockRevealed = true; return }
                dockRevealed = false
                DispatchQueue.main.async {
                    withAnimation(.easeOut(duration: 0.25)) { dockRevealed = true }
                }
            }
            .background(MenuBarPanelBridge(handle: panel, opened: beginSession, closed: endSession, modifiersChanged: { commandHeld = $0.contains(.command) }, keyDown: handleKey))
        .task(id: searchKey) { if panelActive { await searchHistory() } }
        .task(id: panelActive) {
            guard panelActive else { return }
            while !Task.isCancelled {
                await library.refresh()
                do { try await Task.sleep(for: .seconds(30)) } catch { return }
            }
        }
        .task(id: copying) {
            showCopyProgress = false
            guard copying else { return }
            do { try await Task.sleep(for: .milliseconds(150)) } catch { return }
            if copying { showCopyProgress = true }
        }
        .onChange(of: items.map(\.id), initial: true) { _, ids in
            guard !searching else { return }
            if selectedID.map(ids.contains) != true { selectedID = ids.first }
            if let previewID, !ids.contains(previewID) { dismissPreview() }
            fileAvailability = fileAvailability.filter { ids.contains($0.key) }
        }
        // The open preview follows the selection instead of closing, so the
        // arrow keys can switch records while the popover stays up. A record
        // that vanished still dismisses it.
        .onChange(of: selectedID) { _, id in
            guard previewing else { return }
            if let id { followSelection(id) } else { dismissPreview() }
        }
        .onReceive(NotificationCenter.default.publisher(for: .NSCalendarDayChanged)) { _ in calendarRevision += 1 }
        .onReceive(NotificationCenter.default.publisher(for: .NSSystemTimeZoneDidChange)) { _ in calendarRevision += 1 }
        .onChange(of: query) { _, _ in presentationOrder = [] }
        .onChange(of: source) { _, _ in presentationOrder = [] }
        .onChange(of: listID) { _, _ in
            presentationOrder = []
            let cached = library.cachedPage(listID: listID, search: query, source: source)
            pageItems = cached?.items ?? []; pageRevision = cached?.revision
        }
        .onDisappear { endSession() }
    }

    @ViewBuilder private var currentLayout: some View {
        if dockMode { dockLayout } else { columnLayout }
    }

    private var columnLayout: some View {
        VStack(spacing: 0) {
            header
            Divider()
            historyList
            Divider()
            footer
        }
    }

    // MARK: - 底部横向面板（结构参考 Clipbara）

    private var dockLayout: some View {
        VStack(spacing: 0) {
            dockNavigation
            dockRail
        }
    }

    /// 44pt 单行导航：搜索、列表标签、来源设备与三个操作按钮，宽度与 Clipbara 一致。
    private var dockNavigation: some View {
        HStack(spacing: 10) {
            dockSearchField
            Rectangle()
                .fill(DFPalette.line(colorScheme))
                .frame(width: 1, height: 20)
            ClipboardLibraryTabs(selectedListID: $listID, inlineAddButton: true)
            Spacer(minLength: 8)
            sourceMenu
            if store.shelf != nil { dockTrayButton }
            moreMenu
        }
        .padding(.horizontal, 14)
        .frame(height: 44)
    }

    private var dockSearchField: some View {
        HStack(spacing: 7) {
            Image(systemName: "magnifyingglass")
                .font(DFType.caption)
                .foregroundStyle(DFPalette.secondaryText(colorScheme))
            TextField("搜索最近内容", text: $query)
                .textFieldStyle(.plain)
                .focused($searchFocused)
                .font(DFType.body)
            if query.isEmpty {
                if commandHeld {
                    Text("⌘ F").font(DFType.caption).foregroundStyle(.tertiary)
                }
            } else {
                Button { query = "" } label: {
                    Image(systemName: "xmark.circle.fill").font(DFType.caption)
                }
                .buttonStyle(.plain)
                .foregroundStyle(DFPalette.secondaryText(colorScheme))
                .accessibilityLabel("清除搜索")
            }
        }
        .padding(.horizontal, 9)
        .frame(width: 236, height: 28)
        .background(DFPalette.control(colorScheme), in: RoundedRectangle(cornerRadius: DFRadius.control, style: .continuous))
    }

    private var dockTrayButton: some View {
        Button { closePanel(); store.shelf?.show() } label: {
            Image(systemName: "tray")
                .font(DFType.icon(.regular, weight: .medium))
                .frame(width: 28, height: 28)
                .contentShape(Rectangle())
        }
        .buttonStyle(ClipboardHeaderButtonStyle())
        .help("打开文件暂存区")
        .accessibilityLabel("文件暂存区")
    }

    /// 单行卡片带：264×228pt 卡片、8pt 间距，铺满整个屏幕宽度。
    private var dockRail: some View {
        let rows = Dictionary(library.project(pageItems, revision: pageRevision, listID: listID).map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })
        let positions = Dictionary(items.enumerated().map { ($0.element.id, $0.offset) }, uniquingKeysWith: { first, _ in first })
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return ScrollViewReader { proxy in
            Group {
                if items.isEmpty {
                    ScrollView { emptyState.frame(maxWidth: .infinity).padding(.vertical, 24) }
                } else {
                    ScrollView(.horizontal) {
                        LazyHStack(alignment: .top, spacing: 8) {
                            ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                                ClipboardDockCard(
                                    item: item,
                                    title: titles[item.id],
                                    appID: item.sourceAppId,
                                    meta: rows[item.id].map { row in
                                        let originDevice = row.source_device_id.flatMap { deviceNames[$0] }
                                        return ClipboardItemMeta(
                                            remote: row.remote ?? false,
                                            available: row.available ?? true,
                                            originDevice: originDevice,
                                            ocrText: row.ocr_text
                                        )
                                    },
                                    memberships: rows[item.id]?.memberships ?? [],
                                    selected: item.id == selectedID,
                                    index: positions[item.id] ?? 99,
                                    showShortcut: commandHeld,
                                    remoteUnavailable: isRemoteUnavailable(rows[item.id]),
                                    ocrHit: isOCRHit(rows[item.id], needle: needle),
                                    client: store.client,
                                    presentation: session,
                                    active: panelActive,
                                    availability: { fileAvailability[item.id] = $0 },
                                    onSelect: { selectedID = item.id; searchFocused = false; copyError = nil; requestPayloadIfNeeded(item.id) },
                                    onPaste: { copySelected(paste: true, id: item.id) },
                                    onCopy: { copySelected(paste: false, id: item.id) },
                                    onPreview: { previewFromMenu(item) },
                                    showsPreview: ClipboardPreviewPolicy.shouldPreview(item, displayMode: .grid),
                                    onRename: { library.rename(item.id, title: $0) },
                                    onDelete: { deleteItem(item.id) }
                                )
                                .frame(width: 264, height: 228)
                                .background {
                                    if item.id == selectedID { ClipboardQuickLookAnchorView(anchor: previewAnchor, itemID: item.id) }
                                }
                                .id(item.id)
                            }
                            if nextOffset != nil {
                                ClipboardPaginationTrigger(itemCount: nextOffset ?? 0, searching: searching) {
                                    Task { await searchHistory(append: true) }
                                }
                                .id(paginationGeneration)
                            }
                        }
                        .padding(.horizontal, 16)
                        .padding(.top, 10)
                    }
                    .scrollIndicators(.never)
                    // 面板窗口只是隐藏，滚动位置会留在上次会话；用会话 ID 重建滚动视图，
                    // 每次打开都从最近一条开始并保留左右 16pt 留白。
                    .id(session)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .onChange(of: keyboardScrollID) { _, id in
                guard let id, dockMode else { return }
                withAnimation(.easeOut(duration: 0.15)) { proxy.scrollTo(id, anchor: .center) }
            }
        }
    }

    /// 底部面板没有页脚：错误与复制进度用导航下方的浮动胶囊提示。
    @ViewBuilder private var dockStatusToast: some View {
        if dockMode, let message = dockStatus {
            HStack(spacing: 6) {
                if showCopyProgress {
                    ProgressView().controlSize(.mini)
                } else {
                    Image(systemName: "exclamationmark.triangle")
                        .font(DFType.caption)
                        .foregroundStyle(DFPalette.warning)
                }
                Text(message)
                    .font(DFType.caption)
                    .lineLimit(1)
                    .foregroundStyle(colorScheme == .dark ? Color.white.opacity(0.9) : Color.primary.opacity(0.86))
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 5)
            .background(.regularMaterial, in: Capsule())
            .overlay { Capsule().strokeBorder(DFPalette.border, lineWidth: DFMetrics.hairline) }
            .padding(.top, 50)
            .transition(.opacity)
            .allowsHitTesting(false)
        }
    }

    private var dockStatus: String? {
        (copyError ?? library.error ?? ClipboardPanelController.shared.error).map(friendlyError)
            ?? (showCopyProgress ? "正在准备剪贴板内容…" : nil)
    }

    private var header: some View {
        NativeGlassGroup {
            VStack(spacing: 10) {
                HStack(spacing: 10) {
                    Image(systemName: "rectangle.on.rectangle").font(DFType.icon(.medium))
                    Text("最近剪贴板").font(DFType.title)
                    Spacer(minLength: 4)
                    ClipboardDisplayModePicker(mode: $displayMode)
                    sourceMenu
                    if store.shelf != nil {
                        Button { closePanel(); store.shelf?.show() } label: {
                            Image(systemName: "tray")
                                .font(DFType.icon(.regular, weight: .medium))
                                .frame(width: 32, height: 32)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(ClipboardHeaderButtonStyle())
                        .help("打开文件暂存区")
                        .accessibilityLabel("文件暂存区")
                    }
                    moreMenu
                }
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    TextField("搜索最近内容", text: $query)
                        .textFieldStyle(.plain).focused($searchFocused)
                    if query.isEmpty {
                        Text("⌘ F").font(DFType.caption).foregroundStyle(.tertiary)
                            .opacity(commandHeld ? 1 : 0).accessibilityHidden(!commandHeld)
                    } else {
                        Button { query = "" } label: { Image(systemName: "xmark.circle.fill") }
                            .buttonStyle(.plain).foregroundStyle(.secondary).accessibilityLabel("清除搜索")
                    }
                }
                .font(DFType.body).padding(.horizontal, 11).frame(height: DFMetrics.controlHeight)
                .modifier(NativeGlassBackdrop(cornerRadius: DFRadius.control))
                ClipboardLibraryTabs(selectedListID: $listID)
            }
            .padding(16)
        }
    }

    private var sourceMenu: some View {
        Menu {
            Picker("来源设备", selection: $source) {
                Text("全部设备").tag(String?.none)
                ForEach(sourceChoices) { value in
                    Text(value.name).tag(Optional(value.id))
                }
            }
        } label: {
            Text(sourceChoices.first(where: { $0.id == source })?.name ?? source ?? "全部设备")
                .font(DFType.caption).lineLimit(1).truncationMode(.tail)
                .frame(minWidth: 72, maxWidth: 100, minHeight: 32, alignment: .trailing)
                .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .accessibilityLabel("来源设备")
        .help("筛选来源设备")
    }

    private var moreMenu: some View {
        Menu {
            Button(dockMode ? "切换为竖版面板" : "切换为横版面板") {
                ClipboardPanelController.shared.togglePanelLayout()
            }
            Divider()
            if dockMode {
                Button("查看全部") { showAll() }
                Divider()
            }
            Button("打开 DeskFuse") { closePanel(); openMainWindow() }
            if store.shelf != nil {
                Button("文件暂存区") { closePanel(); store.shelf?.show() }
            }
            Divider()
            Button("设置…") { closePanel(); store.openSettings() }
            Button("反馈问题…") { closePanel(); SupportCenter.reportProblem(store) }
            Divider()
            Button("退出 DeskFuse") { NSApp.terminate(nil) }
        } label: {
            Image(systemName: "ellipsis.circle")
                // 圆框符号在同排 14pt 非圆框图标旁偏小，提高一档让三者视觉等大。
                .font(DFType.icon(.medium, weight: .medium))
                .frame(width: 32, height: 32)
                .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
        .accessibilityLabel("更多操作")
        .help("更多操作")
    }

    private var historyList: some View {
        // Resolve per-card metadata once per body evaluation. Scanning
        // `pageItems`/`items` inside the card builder made every selection change
        // O(cards x items) on the main thread, which is what made clicking a card
        // feel sticky once the page held enough rows.
        let rows = Dictionary(library.project(pageItems, revision: pageRevision, listID: listID).map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })
        let positions = Dictionary(items.enumerated().map { ($0.element.id, $0.offset) }, uniquingKeysWith: { first, _ in first })
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return ScrollViewReader { proxy in
            Group {
                if displayMode == .grid {
                    if items.isEmpty {
                        ScrollView { emptyState }
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        ClipboardMasonryGrid(items: items, selected: selectedID, columnCount: 2,
                                             hasMore: nextOffset != nil, paginationOffset: nextOffset ?? 0, paginationGeneration: paginationGeneration, searching: searching,
                                             loadMore: { Task { await searchHistory(append: true) } }) { item, isSelected in
                            MenuBarClipboardCard(
                                item: item,
                                selected: isSelected,
                                client: store.client,
                                appID: item.sourceAppId,
                                meta: rows[item.id].map { row in
                                    let originDevice = row.source_device_id.flatMap { deviceNames[$0] }
                                    return ClipboardItemMeta(
                                        remote: row.remote ?? false,
                                        available: row.available ?? true,
                                        originDevice: originDevice,
                                        ocrText: row.ocr_text
                                    )
                                },
                                memberships: rows[item.id]?.memberships ?? [],
                                title: titles[item.id],
                                index: positions[item.id] ?? 99,
                                showShortcut: commandHeld,
                                remoteUnavailable: isRemoteUnavailable(rows[item.id]),
                                ocrHit: isOCRHit(rows[item.id], needle: needle),
                                presentation: session,
                                active: panelActive,
                                availability: { fileAvailability[item.id] = $0 },
                                onSelect: { selectedID = item.id; searchFocused = false; copyError = nil; requestPayloadIfNeeded(item.id) },
                                onPaste: { copySelected(paste: true, id: item.id) },
                                onCopy: { copySelected(paste: false, id: item.id) },
                                showsPreview: ClipboardPreviewPolicy.shouldPreview(item, displayMode: displayMode),
                                onPreview: { previewFromMenu(item) },
                                onRename: { library.rename(item.id, title: $0) },
                                onDelete: { deleteItem(item.id) }
                            )
                            .background {
                                if isSelected { ClipboardQuickLookAnchorView(anchor: previewAnchor, itemID: item.id) }
                            }
                        }
                    }
                } else {
                    ScrollView {
                        LazyVStack(spacing: 3) {
                            if items.isEmpty {
                                emptyState
                            } else {
                                ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                                    MenuBarClipboardRow(item: item, index: index, showShortcuts: commandHeld, selected: selectedID == item.id,
                                        client: store.client, appID: item.sourceAppId,
                                        title: titles[item.id],
                                        meta: rows[item.id].map { row in
                                            let originDevice = row.source_device_id.flatMap { deviceNames[$0] }
                                            return ClipboardItemMeta(
                                                remote: row.remote ?? false,
                                                available: row.available ?? true,
                                                originDevice: originDevice,
                                                ocrText: row.ocr_text
                                            )
                                        },
                                        memberships: rows[item.id]?.memberships ?? [],
                                        remoteUnavailable: isRemoteUnavailable(rows[item.id]),
                                        ocrHit: isOCRHit(rows[item.id], needle: needle),
                                        presentation: session, active: panelActive, availability: { available in
                                            fileAvailability[item.id] = available
                                        }, select: { selectedID = item.id; searchFocused = false; copyError = nil; requestPayloadIfNeeded(item.id) },
                                        onCopy: { copySelected(paste: false, id: item.id) },
                                        onPaste: { copySelected(paste: true, id: item.id) },
                                        showsPreview: ClipboardPreviewPolicy.shouldPreview(item, displayMode: displayMode),
                                        onPreview: { previewFromMenu(item) },
                                        onRename: { library.rename(item.id, title: $0) },
                                        onDelete: { deleteItem(item.id) })
                                    .background {
                                        if selectedID == item.id { ClipboardQuickLookAnchorView(anchor: previewAnchor, itemID: item.id) }
                                    }
                                    .simultaneousGesture(TapGesture(count: 2).onEnded { copySelected(paste: true, id: item.id) })
                                    .id(item.id)
                                }
                            }
                            if nextOffset != nil {
                                ClipboardPaginationTrigger(itemCount: nextOffset ?? 0, searching: searching) {
                                    Task { await searchHistory(append: true) }
                                }
                                .id(paginationGeneration)
                            }
                        }
                        .padding(.horizontal, 12).padding(.vertical, 10)

                    }
                    .scrollIndicators(.never)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .onChange(of: keyboardScrollID) { _, id in
                if let id { proxy.scrollTo(id) }
            }
        }
        // Reset both list and grid scrolling without recreating the search field.
        .id(query)
    }

    @ViewBuilder private var emptyState: some View {
        if store.starting || searching {
            ProgressView(store.starting ? "正在启动…" : "正在搜索…")
                .frame(maxWidth: .infinity).padding(.vertical, 65)
        } else {
            ClipboardEmptyState(
                symbol: history.isEmpty ? "clipboard" : "magnifyingglass",
                title: store.client == nil ? "引擎尚未就绪" : searchError != nil ? "搜索失败" : history.isEmpty ? "还没有剪贴板记录" : "没有匹配内容",
                message: store.client == nil ? (store.errorNotice.message ?? "请稍后重试") : searchError ?? (history.isEmpty ? "复制文字、图片或文件后，会显示在这里" : "试试其他关键词，或清除筛选"),
                onClear: !history.isEmpty && (!query.isEmpty || source != nil || listID != nil)
                    ? { query = ""; source = nil; listID = nil; searchError = nil } : nil
            )
        }
    }

    private var footer: some View {
        NativeGlassGroup {
            VStack(spacing: 10) {
                if let message = (copyError ?? library.error ?? ClipboardPanelController.shared.error).map(friendlyError) {
                    Label(message, systemImage: "exclamationmark.triangle")
                        .font(DFType.caption).foregroundStyle(DFPalette.warning)
                        .lineLimit(3).frame(maxWidth: .infinity, alignment: .leading)
                        .accessibilityLabel("剪贴板提示：\(message)")
                }
                HStack(spacing: 8) {
                    Button { showAll() } label: { Label("查看全部", systemImage: "arrow.up.right") }
                        .buttonStyle(DFButtonStyle(compact: true)).fixedSize()
                    Spacer(minLength: 0)
                    if showCopyProgress { ProgressView().controlSize(.mini).help("正在准备剪贴板内容") }
                    if let item = selectedItem {
                        WorkflowMenu(store: store, historyID: item.id,
                                     contentType: item.fileCount > 0 ? .files : (item.hasImage ? .image : .text))
                        WorkflowShareMenu(store: store, historyID: item.id,
                                          contentType: item.fileCount > 0 ? .files : (item.hasImage ? .image : .text))
                    }
                }
                .font(DFType.body).controlSize(.small)
                .disabled(copying || store.client == nil)
                WorkflowRunStatusView(compact: true)
                if let error = store.errorNotice.message { Text(error).font(DFType.caption).foregroundStyle(DFPalette.danger).lineLimit(3) }
            }
            .padding(.horizontal, 16).padding(.vertical, 13)
        }
    }

    @MainActor private func searchHistory(append: Bool = false) async {
        if append && (searching || nextOffset == nil) { return }
        let requested = searchKey
        let request = UUID(); pageRequest = request
        if !append { paginationGeneration = UUID() }
        searching = true; searchError = nil
        defer { if pageRequest == request { searching = false } }
        do {
            // Debounce typing, not panel presentation or history refresh.
            if !append, let cached = library.cachedPage(listID: listID, search: query, source: source) {
                pageItems = cached.items; pageRevision = cached.revision
            }
            if !append, !query.isEmpty, debouncedSearch != query {
                debouncedSearch = query
                try await Task.sleep(for: .milliseconds(120))
            } else if query.isEmpty { debouncedSearch = "" }
            let retainedCount = presentationOrder.isEmpty ? 0 : pageItems.count
            var result = try await library.query(
                listID: listID,
                search: query,
                source: source,
                offset: append ? (nextOffset ?? 0) : 0,
                cursor: append ? nextCursor : nil
            )
            // A reuse revision must not collapse an already paged presentation
            // back to one page, moving or dropping the record just clicked.
            while !append, result.items.count < retainedCount, let offset = result.next_offset {
                guard !Task.isCancelled, pageRequest == request, requested == searchKey, panelActive else { return }
                let next = try await library.query(
                    listID: listID,
                    search: query,
                    source: source,
                    offset: offset,
                    cursor: result.next_cursor
                )
                result.items += next.items
                result.next_offset = next.next_offset
                result.next_cursor = next.next_cursor
            }
            guard !Task.isCancelled, pageRequest == request, requested == searchKey, panelActive else { return }
            if append {
                let existing = Set(pageItems.map(\.id)); pageItems += result.items.filter { !existing.contains($0.id) }
            } else { pageItems = result.items }
            if pageItems.count > ClipboardPaging.maxLoadedItems {
                pageItems.removeFirst(pageItems.count - ClipboardPaging.maxLoadedItems)
            }
            if !presentationOrder.isEmpty {
                let known = Set(presentationOrder)
                presentationOrder += result.items.map(\.id).filter { !known.contains($0) }
                if presentationOrder.count > ClipboardPaging.maxLoadedItems {
                    presentationOrder.removeFirst(presentationOrder.count - ClipboardPaging.maxLoadedItems)
                }
            }
            pageRevision = append ? min(pageRevision ?? 0, result.revision ?? 0) : result.revision
            nextOffset = result.next_offset
            nextCursor = result.next_cursor
            if automaticOCR {
                for item in result.items where item.has_image && (item.ocr_version ?? 0) < ClipboardOCRIndexer.version {
                    ClipboardOCRIndexer.shared.schedule(item.id, client: store.client)
                }
            }
            if selectedID.map({ id in items.contains(where: { $0.id == id }) }) != true { selectedID = items.first?.id }
        } catch {
            guard !Task.isCancelled, pageRequest == request, requested == searchKey else { return }
            searchError = error.userFacingMessage
        }
    }

    private func beginSession() {
        if let ended = lastPanelEndedAt, Date().timeIntervalSince(ended) >= 10 * 60 {
            query = ""
            debouncedSearch = ""
            source = nil
            listID = nil
        }
        presentationOrder = []
        keyboardScrollID = nil
        commandHeld = NSEvent.modifierFlags.contains(.command)
        session = UUID(); panelActive = true; copying = false; copyError = nil
        // 打开时焦点在内容上：空格预览、方向键选择；敲字才进入搜索（见 handleKey）。
        searchFocused = false
        releaseSearchFocus()
        selectedID = items.first?.id
        // 布局由控制器在弹出时决定（偏好或面板内切换的结果）；竖面保留列表/网格模式。
        guard dockMode else { dockRevealed = true; return }
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            dockRevealed = true
            return
        }
        dockRevealed = false
        // 先让窗口完成显示的下一帧再开始位移，避免曲线在窗口真正出现前就走完。
        DispatchQueue.main.async {
            withAnimation(.easeOut(duration: 0.25)) { dockRevealed = true }
        }
    }
    private func endSession() {
        dismissPreview()
        ClipboardSystemQuickLook.shared.close("end session")
        dockRevealed = false
        commandHeld = false
        panelActive = false; session = UUID(); copying = false
        lastPanelEndedAt = Date()
        pageRequest = UUID(); searching = false
        nextCursor = nil
        if pageItems.count > ClipboardPaging.maxLoadedItems {
            pageItems = Array(pageItems.suffix(ClipboardPaging.maxLoadedItems))
            nextOffset = pageItems.count
        }
        fileAvailability = [:]
        cancelPreparation()
    }

    /// Space 只开系统快速查看；面板里的小预览气泡只由鼠标（右键“预览”）打开。
    private func toggleQuickLook() {
        guard let id = selectedID else { return }
        dismissPreview()
        ClipboardSystemQuickLook.shared.toggle(id)
    }
    /// Mouse-only read-only bubble: it never prepares a paste and never changes
    /// the selection. It appears only once there is something to show.
    private func previewFromMenu(_ item: HistoryItem) {
        selectedID = item.id
        searchFocused = false
        if item.fileCount > 0 {
            ClipboardItemActions.revealInFinder(item.id)
            return
        }
        guard ClipboardPreviewPolicy.shouldPreview(item, displayMode: displayMode) else { return }
        previewSelected()
    }
    private func dismissPreview() {
        followTask?.cancel()
        followTask = nil
        followID = nil
        previewTask?.cancel()
        previewTask = nil
        previewID = nil
        previewing = false
        previewContent = nil
        previewImage = nil
        ClipboardQuickLookController.shared.close()
    }
    private func previewSelected() {
        guard let item = selectedItem, ClipboardPreviewPolicy.shouldPreview(item, displayMode: displayMode) else { return }
        followSelection(item.id)
    }
    /// Point the preview at `id` through the selected row's anchor view.
    /// SwiftUI installs the incoming row's anchor only after the swap, and a
    /// lazy row may still be scrolling into place, so retry briefly. While the
    /// bubble is up this is what makes up/down switch records in place;
    /// re-calling `present` repositions it without closing.
    private func followSelection(_ id: UInt64) {
        guard followID != id else { return }
        if followID == nil, previewing, previewID == id { return }
        followTask?.cancel()
        previewTask?.cancel()
        followID = id
        followTask = Task { @MainActor in
            for _ in 0..<15 {
                guard !Task.isCancelled, followID == id,
                      items.contains(where: { $0.id == id }) else { return }
                if let view = previewAnchor.view as? ClipboardQuickLookAnchorNSView,
                   view.itemID == id, view.window != nil, !view.clipboardPreviewVisibleRect.isEmpty {
                    followID = nil
                    followTask = nil
                    previewItem(id, from: view)
                    return
                }
                do { try await Task.sleep(for: .milliseconds(30)) } catch { return }
            }
            guard !Task.isCancelled, followID == id else { return }
            followID = nil
            followTask = nil
            // The target row never rendered; never leave a stale bubble behind.
            if previewID != id { dismissPreview() }
        }
    }
    private struct PreviewPayload {
        var content: ClipboardContent?
        var image: NSImage?
        var isPlaceholder = false
    }
    private func previewItem(_ id: UInt64, from anchor: NSView) {
        guard panelActive, let item = items.first(where: { $0.id == id }),
              ClipboardPreviewPolicy.shouldPreview(item, displayMode: displayMode),
              store.client != nil, anchor.window != nil else { return }
        guard previewID != id || !previewing || !ClipboardQuickLookController.shared.isAnchored(to: anchor) else { return }
        previewTask?.cancel()
        previewID = id
        previewing = true
        // Never show the previous record's image/text under a new target.
        let immediate = immediatePayload(for: id) ?? previewStatus("正在加载预览…", id: id)
        showPreview(immediate, id: id, from: anchor)
        previewTask = Task { @MainActor in
            let loaded = await loadPreviewPayload(id)
            guard !Task.isCancelled, previewing, previewID == id else { return }
            guard anchor.window != nil else {
                if ClipboardQuickLookController.shared.isShown { dismissPreview() }
                else { abandonUnshownPreview(id) }
                return
            }
            guard let loaded else {
                showPreview(previewStatus("暂时无法预览此内容", id: id), id: id, from: anchor)
                return
            }
            showPreview(loaded, id: id, from: anchor)
        }
    }
    /// 列表里已经有的文字或缩略图先上屏。完整内容到达后只替换内容，不再经过空白转圈。
    private func immediatePayload(for id: UInt64) -> PreviewPayload? {
        guard let item = items.first(where: { $0.id == id }) else { return nil }
        if item.hasImage {
            guard let image = cachedPreviewImage(id) else { return nil }
            return PreviewPayload(content: nil, image: image)
        }
        if item.fileCount > 0 { return nil }
        let text = item.preview.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        return PreviewPayload(
            content: ClipboardContent(canRequestFiles: false, id: id, text: item.preview, truncated: true, imagePng: Data(), filePaths: [], rtf: Data()),
            image: nil
        )
    }
    private func cachedPreviewImage(_ id: UInt64) -> NSImage? {
        for size in [320, 480, 160] {
            if case let image?? = ClipboardThumbnailCache.shared.cached(id, maxPixelSize: size) {
                return image
            }
        }
        return nil
    }
    private func loadPreviewPayload(_ id: UInt64) async -> PreviewPayload? {
        guard let client = store.client else { return nil }
        var content = try? await client.content(id)
        // A remote index row has no local payload yet. Ask the source device
        // and retry briefly, the same way the main window's preview does.
        if content == nil, pageItems.first(where: { $0.id == id })?.available == false {
            library.wantPayload(id)
            for _ in 0..<10 {
                try? await Task.sleep(for: .milliseconds(400))
                guard !Task.isCancelled, previewing, previewID == id else { return nil }
                if let retried = try? await client.content(id) { content = retried; break }
            }
        }
        guard !Task.isCancelled, previewing, previewID == id else { return nil }
        guard let content else { return nil }
        let media = await ClipboardMediaLoader.shared.load(content)
        guard !Task.isCancelled, previewing, previewID == id else { return nil }
        let image = media.thumbnail.flatMap { NSImage(data: $0) } ?? cachedPreviewImage(id)
        guard image != nil || !content.text.isEmpty || !content.filePaths.isEmpty else { return nil }
        return PreviewPayload(content: content, image: image)
    }
    private func previewStatus(_ text: String, id: UInt64) -> PreviewPayload {
        PreviewPayload(content: ClipboardContent(canRequestFiles: false, id: id, text: text,
                                                truncated: false, imagePng: Data(), filePaths: [], rtf: Data()), image: nil, isPlaceholder: true)
    }
    private func showPreview(_ payload: PreviewPayload, id: UInt64, from anchor: NSView) {
        let controller = ClipboardQuickLookController.shared
        previewContent = payload.content
        previewImage = payload.image
        controller.update(content: payload.content, image: payload.image)
        controller.present(itemID: id, from: anchor, lockSize: !payload.isPlaceholder,
                           navigate: { keyCode in
            switch keyCode {
            case 49: toggleQuickLook()
            case 123: moveSelection(.left)
            case 124: moveSelection(.right)
            case 125: moveSelection(.down)
            default: moveSelection(.up)
            }
        }) { dismissPreview() }
    }
    /// 这次请求没能显示出来。不要关上一张还在的气泡，也不要留着“正在预览”的空状态。
    private func abandonUnshownPreview(_ id: UInt64) {
        guard previewID == id, !ClipboardQuickLookController.shared.isShown else { return }
        previewTask = nil
        previewID = nil
        previewing = false
        previewContent = nil
        previewImage = nil
    }
    private func cancelPreparation() {
        guard let token = preparationToken else { return }
        preparationToken = nil
        if let client = store.client { Task { try? await client.cancelClipboardPreparation(token) } }
    }
    private func closePanel() { endSession(); ClipboardPanelController.shared.close() }
    private func deleteItem(_ id: UInt64) {
        if let item = items.first(where: { $0.id == id }) {
            let row = pageItems.first(where: { $0.id == id })
            library.remember(item, memberships: row?.memberships ?? [], title: row?.title)
        }
        fileAvailability[id] = nil
        let deletingSelection = selectedID == id
        library.delete([id])
        if deletingSelection { selectedID = items.first?.id }
    }
    /// Remote index rows have no local payload; ask the source device for it.
    private func requestPayloadIfNeeded(_ id: UInt64) {
        guard let item = pageItems.first(where: { $0.id == id }), item.available == false else { return }
        library.wantPayload(id)
    }
    private func isRemoteUnavailable(_ row: ClipboardLibraryItem?) -> Bool {
        row?.remote == true && row?.available == false
    }
    private func isOCRHit(_ row: ClipboardLibraryItem?, needle: String) -> Bool {
        guard !needle.isEmpty, let text = row?.ocr_text?.lowercased() else { return false }
        return text.contains(needle)
    }
    private func copySelected(paste: Bool, id: UInt64? = nil) {
        // Resolve the clicked identity directly, not a selection captured by the
        // previous render. Background metadata refresh must not swallow a copy.
        guard let id = id ?? selectedID, let item = items.first(where: { $0.id == id }),
              let client = store.client, !copying else { return }
        selectedID = id
        guard pageItems.first(where: { $0.id == id })?.available != false,
              fileAvailability[id] != false else {
            requestPayloadIfNeeded(id)
            copyError = "内容尚未就绪，请等待获取完成后重试。"
            return
        }
        if presentationOrder.isEmpty { presentationOrder = items.map(\.id) }
        let operation = session
        let nativeSession = ClipboardPanelController.shared.session
        let token = nativeSession.uuidString
        let generation = panel.generation
        preparationToken = token
        copying = true; copyError = nil
        Task { @MainActor in
            do {
                let changeCount = try await client.prepareClipboardPaste(item.id, session: token)
                guard panelActive, session == operation, panel.generation == generation,
                      preparationToken == token, ClipboardPanelController.shared.session == nativeSession else { return }
                if paste {
                    try await ClipboardPanelController.shared.pasteRestoredContent(expectedChangeCount: changeCount, in: nativeSession)
                } else {
                    copying = false; closePanel()
                }
                if session == operation { copying = false; preparationToken = nil }
            } catch {
                guard ClipboardPanelController.shared.session == nativeSession else { return }
                preparationToken = nil; copying = false; copyError = error.userFacingMessage
                ClipboardPanelController.shared.reportPasteFailure(error.userFacingMessage)
                store.error = error.userFacingMessage
            }
        }
    }

    private func showAll() {
        store.clipboardNavigation = ClipboardNavigationRequest(query: query, source: source, selectedID: selectedID, listID: listID)
        store.selectedPage = .clipboard
        closePanel(); openMainWindow()
    }
    private func openMainWindow() {
        store.openMain()
    }
    private func handleKey(_ event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
        let fieldEditor = panel.window?.firstResponder as? NSTextView
        if fieldEditor?.hasMarkedText() == true { return false }
        let editingText = fieldEditor != nil
        if modifiers == .command {
            let character = event.charactersIgnoringModifiers?.lowercased() ?? ""
            if character == "f" { searchFocused = true; return true }
            if character == "c" {
                if editingText, (fieldEditor?.selectedRange.length ?? 0) > 0 { return false }
                copySelected(paste: false); return true
            }
            if !editingText, character == "s", let item = selectedItem {
                closePanel(); ClipboardItemActions.save(item); return true
            }
            if !editingText, character == "e", let item = selectedItem {
                closePanel(); ClipboardItemActions.edit(item, title: titles[item.id]); return true
            }
            if !editingText, character == "o", let item = selectedItem, item.fileCount > 0 || item.hasImage {
                closePanel(); ClipboardItemActions.openInPreview(item.id); return true
            }
            if let digit = Int(character), (1...9).contains(digit), items.indices.contains(digit - 1) {
                guard !copying else { return true }
                selectedID = items[digit - 1].id; copySelected(paste: true); return true
            }
        }
        if modifiers == [.command, .shift] {
            let character = event.charactersIgnoringModifiers?.lowercased() ?? ""
            if character == "r" {
                guard let item = selectedItem, item.fileCount > 0 else { return true }
                ClipboardItemActions.revealInFinder(item.id); return true
            }
        }
        if !editingText, modifiers.isEmpty || modifiers == .shift, startsTyping(event) {
            beginTyping(event); return true
        }
        guard modifiers.isEmpty else { return false }
        // Space opens the system Quick Look for the selected record. While the
        // search field has focus the space belongs to the field editor, so it is
        // only claimed once nothing is being typed into.
        if event.keyCode == 49 {
            ClipboardPanelLog.logger.notice("space editing=\(editingText, privacy: .public) selected=\(selectedID ?? 0, privacy: .public)")
            guard !editingText else { return false }
            toggleQuickLook()
            return true
        }
        // While a record's title is being edited (not the search field), let the
        // field editor own Return/Esc/arrows/Delete.
        if editingText && !searchFocused { return false }
        switch event.keyCode {
        case 53:
            // Esc leaves the preview before it reaches the panel itself.
            if ClipboardSystemQuickLook.shared.close("escape") {
                // 先关快速查看，再按一次 Esc 才收起面板。
            } else if previewing {
                dismissPreview()
            } else if dockMode, !query.isEmpty {
                query = ""
            } else if dockMode, listID != nil {
                listID = nil
            } else {
                closePanel()
            }
            return true
        case 36, 76: copySelected(paste: true); return true
        case 51, 117:
            // Backspace/Forward Delete belong to the focused search field while
            // the user is editing; only delete the selected record otherwise.
            if editingText { return false }
            guard let id = selectedID else { return true }
            deleteItem(id); return true
        case 123, 124, 125, 126:
            let direction: ClipboardMasonryNavigation.Direction
            switch event.keyCode {
            case 123: direction = .left
            case 124: direction = .right
            case 125: direction = .down
            default: direction = .up
            }
            moveSelection(direction)
            return true
        default: return false
        }
    }
    /// 面板成为 key window 时，AppKit 会把第一个文本框设为第一响应者，SwiftUI 的
    /// FocusState 拦不住。显示完成后把焦点从搜索框交还给窗口本身。
    private func releaseSearchFocus() {
        let window = panel.window
        for delay in [0.0, 0.08] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                guard let window, panelActive, !searchFocused, window.firstResponder is NSTextView else { return }
                window.makeFirstResponder(nil)
                ClipboardPanelLog.logger.notice("released search focus")
            }
        }
    }
    /// 敲下第一个字符时才进入搜索：把焦点交给搜索框，再把这次按键交给它的
    /// field editor，输入法组字和光标位置都与直接在框里输入一致。
    private func beginTyping(_ event: NSEvent) {
        searchFocused = true
        let window = panel.window
        DispatchQueue.main.async {
            guard let editor = window?.firstResponder as? NSTextView else { return }
            editor.moveToEndOfDocument(nil)
            editor.keyDown(with: event)
        }
    }
    /// 可打印字符（含 Shift）算作开始输入；空格、控制键和方向/功能键不算。
    private func startsTyping(_ event: NSEvent) -> Bool {
        guard event.modifierFlags.intersection([.command, .control, .option]).isEmpty,
              let scalar = event.characters?.unicodeScalars.first else { return false }
        if scalar == " " || CharacterSet.controlCharacters.contains(scalar) { return false }
        return !(0xF700...0xF8FF).contains(scalar.value)
    }

    /// Arrow navigation shared by the panel keys and the open preview popover.
    /// With the preview up, the previewed record is the base, so up/down keep
    /// switching from what is currently on screen instead of snapping back to
    /// the selection the popover was opened from.
    private func moveSelection(_ direction: ClipboardMasonryNavigation.Direction) {
        guard !items.isEmpty else { return }
        let base = followID ?? previewID ?? selectedID
        if dockMode {
            // 底部横向面板只有一排卡片，左右移动；上下键不改变选择。
            guard direction == .left || direction == .right else { return }
            let old = items.firstIndex { $0.id == base } ?? 0
            let next = min(items.count - 1, max(0, old + (direction == .right ? 1 : -1)))
            selectedID = items[next].id
        } else if displayMode == .grid {
            if let id = ClipboardMasonryNavigation.target(items: items, selected: base, columnCount: 2, direction: direction) {
                selectedID = id
            }
        } else if direction == .down || direction == .up {
            let old = items.firstIndex { $0.id == base } ?? 0
            let next = min(items.count - 1, max(0, old + (direction == .down ? 1 : -1)))
            selectedID = items[next].id
        }
        keyboardScrollID = selectedID
        searchFocused = false; copyError = nil
        // The selection may already be the target (a grid jump landing on the
        // selected row), so `onChange(of: selectedID)` alone would miss it.
        if previewing, let id = selectedID { followSelection(id) }
        if let id = selectedID { ClipboardSystemQuickLook.shared.follow(id) }
    }
}

/// 面板外壳：底部横向面板用系统毛玻璃材质（对应 Clipbara 的 NSVisualEffectView），
/// 纵向面板沿用原来的实心表面与浮层圆角。
private struct ClipboardPanelChrome: ViewModifier {
    let dock: Bool

    func body(content: Content) -> some View {
        if dock {
            content
                .dfFloating(opaque: false)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: DFRadius.card, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: DFRadius.card, style: .continuous)
                        .strokeBorder(DFPalette.border, lineWidth: DFMetrics.hairline)
                }
                .clipShape(RoundedRectangle(cornerRadius: DFRadius.card, style: .continuous))
        } else {
            content
                .dfFloating(opaque: true)
                .modifier(ClipboardPopupSurface())
        }
    }
}

/// 底部面板的宽度由窗口决定（会话内会按结果数收窄），纵向面板沿用固定的 440×高度。
private struct ClipboardPanelSizing: ViewModifier {
    let dock: Bool

    func body(content: Content) -> some View {
        if dock {
            content.frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            content.frame(width: ClipboardPanelController.shared.panelWidth,
                          height: ClipboardPanelController.shared.panelHeight)
        }
    }
}

enum ClipboardPanelLog {
    static let logger = Logger(subsystem: "cc.deskfuse", category: "clipboard_panel")
}
