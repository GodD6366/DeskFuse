import AppKit
import DeskFuseAppSupport
import DeskFuseCore
import SwiftUI

enum ClipboardPresentation: String, CaseIterable {
    case list, grid

    var icon: DFLucideIcon { self == .grid ? .grid : .list }
    var symbol: String { self == .grid ? "square.grid.2x2" : "list.bullet" }
    var title: String { self == .grid ? "瀑布流" : "列表" }
}

private struct PendingClipboardDownload: View {
    @ObservedObject var paste: RemoteClipboardPasteController

    var body: some View {
        if let id = paste.pendingDownloadID {
            Button("下载并复制 · " + ByteCountFormatter.string(fromByteCount: Int64(paste.totalBytes), countStyle: .file)) {
                paste.downloadForCopy(id)
            }
            .buttonStyle(.df(.secondary, compact: true))
        }
    }
}

struct ClipboardPageView: View {
    @ObservedObject var runtime: AppRuntime
    @ObservedObject var model: HistoryModel
    let openWorkflows: () -> Void

    /// Gallery-only override so `--ui-gallery` can capture both list and masonry modes.
    static var galleryPresentationOverride: ClipboardPresentation?

    @AppStorage("deskfuse.clipboard.textDisplayMode") private var textPresentationRaw = ClipboardPresentation.grid.rawValue
    @AppStorage("deskfuse.clipboard.imageDisplayMode") private var imagePresentationRaw = ClipboardPresentation.grid.rawValue
    @State private var pendingListDelete: HistoryList?
    @State private var listEditor: ListEditor?
    @State private var titleEditor: TitleEditor?
    @State private var searchFocus = false
    @State private var lastRefreshedQuery = ""
    @State private var hoveredRailTitle: String?
    @State private var hostWindow: NSWindow?
    @State private var keyMonitor: Any?
    @Namespace private var railSelectionNS
    @Namespace private var presentationSwitchNS
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var presentation: ClipboardPresentation {
        if let override = Self.galleryPresentationOverride { return override }
        let raw = model.kind == .image ? imagePresentationRaw : textPresentationRaw
        return ClipboardPresentation(rawValue: raw) ?? .grid
    }

    private func setPresentation(_ value: ClipboardPresentation) {
        if model.kind == .image {
            imagePresentationRaw = value.rawValue
        } else {
            textPresentationRaw = value.rawValue
        }
    }

    init(runtime: AppRuntime, model: HistoryModel, openWorkflows: @escaping () -> Void) {
        self.runtime = runtime
        self.model = model
        self.openWorkflows = openWorkflows
    }

    var body: some View {
        VStack(spacing: 0) {
            errorBanner
            captureNotice
            if let startupError = runtime.startupError {
                DFEmptyState(icon: .alert, title: "历史库未能打开", message: startupError,
                             actionTitle: "重试", action: { runtime.start() },
                             secondaryTitle: "反馈问题",
                             secondaryAction: { DeskFuseSupport.feedback(error: startupError) })
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if !runtime.isReady {
                VStack(spacing: DFSpace.m) {
                    ProgressView().controlSize(.small)
                    Text("正在打开历史库…").font(DFType.detail).dfSecondaryText()
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                GeometryReader { proxy in
                    let compact = proxy.size.width < 860
                    let paneWidth: CGFloat = presentation == .grid
                        ? min(440, max(320, proxy.size.width * 0.46))
                        : min(DFMetrics.clipboardList, max(260, proxy.size.width * 0.42))
                    HStack(spacing: 0) {
                        if !compact {
                            rail
                                .frame(width: DFMetrics.clipboardRail)
                                .frame(maxHeight: .infinity)
                            DFGlassVerticalDivider()
                        }
                        ScrollViewReader { scroll in
                            historyPane(compact: compact, paneWidth: paneWidth)
                                .frame(width: paneWidth)
                                .frame(maxHeight: .infinity)
                                .onChange(of: model.selection) { _, id in
                                    if model.isSelecting, let id { scroll.scrollTo(id) }
                                }
                        }
                        DFGlassVerticalDivider()
                        // Give the preview an exact width: with only maxWidth its content's
                        // ideal width (image, OCR card, footer) pushed it past the window's
                        // right edge, so the right padding looked cut off.
                        previewPane
                            .frame(width: max(0, proxy.size.width - paneWidth - (compact ? 0 : DFMetrics.clipboardRail) - (compact ? 1 : 2) * DFMetrics.hairline))
                            .frame(maxHeight: .infinity)
                            .clipped()
                    }
                    .frame(width: proxy.size.width, height: proxy.size.height, alignment: .topLeading)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task(id: refreshKey) {
            guard runtime.isReady else { return }
            let currentQuery = model.query
            if currentQuery != lastRefreshedQuery && !currentQuery.isEmpty {
                do { try await Task.sleep(for: .milliseconds(120)) } catch { return }
                guard !Task.isCancelled else { return }
            }
            lastRefreshedQuery = currentQuery
            await model.refresh()
        }
        .task(id: DetailKey(id: model.selection, availability: model.selected?.availability)) {
            await model.loadDetail(force: true)
        }
        .onAppear {
            installKeyMonitor()
        }
        .onDisappear {
            removeKeyMonitor()
            HistoryPanelSystemQuickLook.shared.close()
        }
        .onChange(of: model.selection) { _, _ in
            guard let entry = model.selected else {
                HistoryPanelSystemQuickLook.shared.close()
                return
            }
            HistoryPanelSystemQuickLook.shared.follow(entry: entry, runtime: runtime) { message in
                model.error = message
            }
        }
        .background(ClipboardWindowAccessor { window in
            hostWindow = window
        })
        .sheet(item: $listEditor) { editor in listSheet(editor) }
        .sheet(item: $titleEditor) { editor in titleSheet(editor) }
        .confirmationDialog(
            deletionDialogTitle,
            isPresented: Binding(
                get: { model.pendingDeletion != nil },
                set: { if !$0 { model.pendingDeletion = nil } }
            ),
            titleVisibility: .visible
        ) {
            if let plan = model.pendingDeletion {
                if plan.totalCount == 1 {
                    Button("删除记录", role: .destructive) {
                        model.pendingDeletion = nil
                        Task { await model.removeEntries(plan.allIDs, includeProtected: true) }
                    }
                } else {
                    Button("删除全部 \(plan.totalCount) 条", role: .destructive) {
                        model.pendingDeletion = nil
                        Task { await model.removeEntries(plan.allIDs, includeProtected: true) }
                    }
                    if plan.unprotectedCount > 0 {
                        Button("仅删除未收藏和未分组的 \(plan.unprotectedCount) 条") {
                            model.pendingDeletion = nil
                            Task { await model.removeEntries(plan.unprotectedIDs, includeProtected: false) }
                        }
                    }
                }
            }
            Button("取消", role: .cancel) { model.pendingDeletion = nil }
        } message: {
            Text(deletionDialogMessage)
        }
        .confirmationDialog(
            model.pendingAgeCleanup.map { "清理最近 \($0.days) 天内的记录？" } ?? "清理历史记录？",
            isPresented: Binding(
                get: { model.pendingAgeCleanup != nil },
                set: { if !$0 { model.pendingAgeCleanup = nil } }
            ),
            titleVisibility: .visible
        ) {
            if let plan = model.pendingAgeCleanup {
                Button("清理", role: .destructive) {
                    Task { await model.performAgeCleanup(plan) }
                }
            }
            Button("取消", role: .cancel) { model.pendingAgeCleanup = nil }
        } message: {
            let estimate = model.pendingAgeCleanup.map { "预计清理 \($0.preview.count) 条记录。" } ?? ""
            Text(estimate + "收藏、已命名、已加入列表、正在使用和同步保留的记录会保留。清理后无法恢复。")
        }
        .confirmationDialog("删除这个列表？", isPresented: Binding(
            get: { pendingListDelete != nil },
            set: { if !$0 { pendingListDelete = nil } }
        ), titleVisibility: .visible) {
            if let list = pendingListDelete {
                Button("删除列表", role: .destructive) {
                    pendingListDelete = nil
                    Task { await model.deleteList(list.id) }
                }
            }
            Button("取消", role: .cancel) { pendingListDelete = nil }
        } message: {
            Text("只删除列表与分组关系，历史内容仍保留在“全部”里。")
        }
    }

    private struct RefreshKey: Equatable {
        let isReady: Bool
        let search: HistoryPagination.Query
        let revision: Int
    }

    private var refreshKey: RefreshKey {
        RefreshKey(isReady: runtime.isReady, search: model.currentSearch, revision: runtime.historyRevision)
    }

    private struct DetailKey: Equatable {
        let id: UUID?
        let availability: HistoryAvailability?
    }

    private var deletionDialogTitle: String {
        guard let plan = model.pendingDeletion else { return "删除历史记录？" }
        if plan.totalCount == 1 {
            return "删除这条受保护的历史记录？"
        }
        if plan.unprotectedCount == 0 {
            return "删除已选中的 \(plan.totalCount) 条受保护记录？"
        }
        return "删除已选中的 \(plan.totalCount) 条历史记录？"
    }

    private var deletionDialogMessage: String {
        guard let plan = model.pendingDeletion else { return "删除后无法恢复。" }
        if plan.totalCount == 1, let entry = plan.entries.first {
            let listNames = entry.listIDs.compactMap { id in model.lists.first(where: { $0.id == id })?.name }
            if !entry.title.isEmpty {
                return "这条记录已命名。删除后将清除名称，且无法恢复。"
            }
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
        if plan.unprotectedCount == 0 {
            return "这 \(plan.totalCount) 条记录均已收藏、已命名或属于自定义列表，删除后将同时清除这些标记并从列表中移除，且无法恢复。"
        }
        return "其中 \(plan.protectedCount) 条已收藏、已命名或属于自定义列表，删除后将同时清除这些标记并从列表中移除，且无法恢复。"
    }

    @ViewBuilder private var captureNotice: some View {
        if let notice = runtime.historyCaptureNotice {
            DFNotice(tone: .warning, title: "未自动记录", message: notice,
                     actionTitle: "清理历史",
                     action: {
                         if !model.rows.isEmpty {
                             withMotion(DFMotion.snappy) {
                                 model.enterSelectionMode(preselecting: model.selection)
                             }
                         } else {
                             clearFilters()
                         }
                     })
                .padding(.horizontal, DFMetrics.pageInset)
                .padding(.top, DFSpace.s)
        }
    }

    @ViewBuilder private var errorBanner: some View {
        if let error = model.error {
            DFNotice(tone: .warning, title: "操作没有完成", message: error,
                     actionTitle: "重试",
                     action: { model.error = nil; Task { await model.refresh(); await model.loadDetail(force: true) } },
                     onDismiss: { model.error = nil })
                .padding(.horizontal, DFMetrics.pageInset)
                .padding(.top, DFSpace.s)
        }
    }

    // MARK: - 左栏

    private var rail: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("分组与列表").font(DFType.title)
                Spacer()
            }
            .padding(.horizontal, DFMetrics.pageInset)
            .frame(height: 52)

            ScrollView {
                VStack(alignment: .leading, spacing: DFSpace.xs) {
                    railRow(title: "全部", icon: .tray, count: model.kindCounts?.total,
                            selected: model.listID == nil && model.kind == nil && !model.favorites) {
                        model.favorites = false
                        model.kind = nil
                        model.listID = nil
                    }

                    DFGlassDivider()
                        .padding(.vertical, 4)

                    railGroup("类型")
                    ForEach(HistoryKind.allCases, id: \.self) { kind in
                        railRow(title: kind.title, icon: HistoryDisplay.icon(kind),
                                count: model.kindCounts?.count(kind),
                                selected: model.kind == kind && model.listID == nil) {
                            model.favorites = false
                            model.listID = nil
                            model.kind = model.kind == kind ? nil : kind
                        }
                    }
                    railRow(title: "收藏", icon: .star, count: nil,
                            selected: model.favorites) {
                        model.kind = nil
                        model.listID = nil
                        model.favorites.toggle()
                    }

                    DFGlassDivider()
                        .padding(.vertical, 4)

                    railGroup("我的列表")
                    ForEach(model.lists, id: \.id) { list in
                        railRow(title: list.name, icon: .folder, count: list.memberCount,
                                selected: model.listID == list.id) {
                            model.favorites = false
                            model.kind = nil
                            Task { await model.selectList(list.id) }
                        }
                        .contextMenu {
                            Button("重命名…") { listEditor = .rename(list) }
                            Button("删除列表…", role: .destructive) { pendingListDelete = list }
                        }
                    }

                    DFGlassDivider()
                        .padding(.vertical, 4)

                    Button {
                        listEditor = .create
                    } label: {
                        HStack(spacing: DFSpace.s + 2) {
                            DFIcon(.plusCircle, size: 15)
                            Text("新建列表").font(DFType.detail.weight(.medium))
                            Spacer()
                        }
                        .foregroundStyle(DFPalette.systemAccent)
                        .padding(.horizontal, DFSpace.s)
                        .frame(height: 34)
                        .background(DFPalette.glassStagePillFill(scheme), in: RoundedRectangle(cornerRadius: DFRadius.row, style: .continuous))
                        .overlay {
                            RoundedRectangle(cornerRadius: DFRadius.row, style: .continuous)
                                .strokeBorder(DFPalette.glassBlockBorder(scheme), lineWidth: DFMetrics.hairline)
                        }
                        .contentShape(RoundedRectangle(cornerRadius: DFRadius.row, style: .continuous))
                    }
                    .buttonStyle(.dfPressScale)
                }
                .padding(.horizontal, DFSpace.m)
                .padding(.top, 4)
                .padding(.bottom, DFSpace.l)
            }
            .scrollIndicators(.never)
        }
        .background(Color.clear)
    }

    @ViewBuilder private func railGroup(_ title: String) -> some View {
        Text(title)
            .font(DFType.caption.weight(.medium))
            .dfSecondaryText()
            .padding(.horizontal, DFSpace.s)
            .padding(.top, DFSpace.xs)
            .padding(.bottom, 2)
    }

    private func railRow(title: String, icon: DFLucideIcon, count: Int?, selected: Bool,
                         action: @escaping () -> Void) -> some View {
        let isEmpty = (count == 0) && !selected
        let hovering = hoveredRailTitle == title
        let rowShape = RoundedRectangle(cornerRadius: DFRadius.row, style: .continuous)
        return Button {
            withMotion(DFMotion.snappy) { action() }
        } label: {
            HStack(spacing: DFSpace.s + 1) {
                DFIcon(icon, size: 14, lineWidth: selected ? 1.85 : 1.65)
                    .foregroundStyle(selected ? DFPalette.systemAccent : (isEmpty ? DFPalette.secondaryText(scheme) : Color.primary.opacity(0.76)))
                    .frame(width: 18)
                Text(title)
                    .font(selected ? DFType.bodyMedium.weight(.semibold) : DFType.body)
                    .lineLimit(1)
                Spacer(minLength: DFSpace.xs)
                if let count {
                    Text(count.formatted())
                        .font(DFType.caption)
                        .monospacedDigit()
                        .foregroundStyle(selected ? Color.primary.opacity(0.78) : DFPalette.tertiaryText(scheme))
                }
            }
            .foregroundStyle(selected ? Color.primary : (isEmpty ? DFPalette.secondaryText(scheme) : Color.primary))
            .padding(.horizontal, DFSpace.s)
            .frame(height: 32)
            .background {
                if selected {
                    rowShape
                        .fill(DFPalette.glassSidebarSelection(scheme))
                        .overlay {
                            rowShape.strokeBorder(DFPalette.glassBlockBorder(scheme), lineWidth: DFMetrics.hairline)
                        }
                        .shadow(color: DFPalette.glassAmbientShadow(scheme), radius: 5, y: 1.5)
                        .matchedGeometryEffect(id: "clipboard-rail-pill", in: railSelectionNS)
                } else if hovering {
                    rowShape
                        .fill(DFPalette.glassSidebarHover(scheme))
                }
            }
            .contentShape(rowShape)
        }
        .buttonStyle(.dfPressScale)
        .animation(reduceMotion ? nil : DFMotion.snappy, value: hovering)
        .onHover { hoveredRailTitle = $0 ? title : (hoveredRailTitle == title ? nil : hoveredRailTitle) }
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    // MARK: - 历史列表

    private func historyPane(compact: Bool, paneWidth: CGFloat) -> some View {
        VStack(spacing: 0) {
            VStack(spacing: DFSpace.m) {
                HStack(spacing: DFSpace.s) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("历史记录").font(DFType.title)
                        HStack(spacing: 5) {
                            Circle()
                                .fill(runtime.clipboardSyncDeviceCount > 0 ? DFPalette.success : DFPalette.tertiaryText(scheme))
                                .frame(width: 6, height: 6)
                            Text(runtime.clipboardSyncDeviceCount > 0
                                 ? "正在与 \(runtime.clipboardSyncDeviceCount) 台设备同步" : "已暂停")
                                .font(DFType.caption).dfSecondaryText()
                        }
                    }
                    Spacer()
                    DFGlassStatPill(label: "记录", value: (model.kindCounts?.total ?? model.rows.count).formatted(), luminous: true)
                    if compact {
                        compactFilterMenu
                    }
                    Menu {
                        Button(model.isSelecting ? "退出批量选择" : "批量选择") {
                            withMotion(DFMotion.snappy) {
                                if model.isSelecting { model.exitSelectionMode() }
                                else { model.enterSelectionMode() }
                            }
                        }
                        .disabled(model.rows.isEmpty && !model.isSelecting)
                        Button(model.allVisibleSelected ? "取消全选" : "全选当前列表") {
                            withMotion(DFMotion.snappy) { model.toggleSelectAllVisible() }
                        }
                        .disabled(model.rows.isEmpty)
                        Divider()
                        Button("刷新") { Task { await model.refresh() } }
                        Button("清除筛选") { clearFilters() }
                            .disabled(model.kind == nil && !model.favorites && model.listID == nil && model.query.isEmpty)
                        Divider()
                        Button("清理最近 1 天…") { Task { await model.prepareAgeCleanup(days: 1) } }
                        Button("清理最近 7 天…") { Task { await model.prepareAgeCleanup(days: 7) } }
                        Button("清理最近 30 天…") { Task { await model.prepareAgeCleanup(days: 30) } }
                    } label: {
                        DFIcon(.ellipsis, size: 14)
                            .foregroundStyle(Color.primary.opacity(scheme == .dark ? 0.80 : 0.72))
                            .frame(width: 28, height: 28)
                            .background(DFPalette.glassStageTrackFill(scheme), in: Circle())
                            .overlay {
                                Circle().strokeBorder(DFPalette.glassBlockBorder(scheme), lineWidth: DFMetrics.hairline)
                            }
                            .contentShape(Circle())
                    }
                    .menuStyle(.button)
                    .buttonStyle(.plain)
                    .menuIndicator(.hidden)
                    .frame(width: 28, height: 28)
                    .fixedSize()
                    .accessibilityLabel("历史操作")
                }

                PendingClipboardDownload(paste: runtime.remoteClipboardPaste)
                DFGlassSearchField(placeholder: "搜索剪贴板", text: $model.query, shortcut: "⌘ F")

                HStack(spacing: DFSpace.s) {
                    filterChip
                    Spacer(minLength: DFSpace.xs)
                    selectionToggleButton
                    DFGlassCapsuleTrack(padding: 3, luminous: true) {
                        HStack(spacing: 2) {
                            ForEach(ClipboardPresentation.allCases, id: \.self) { value in
                                let active = presentation == value
                                Button {
                                    withMotion(DFMotion.snappy) { setPresentation(value) }
                                } label: {
                                    DFIcon(value.icon, size: 14)
                                        .foregroundStyle(active ? Color.primary : DFPalette.secondaryText(scheme))
                                        .frame(width: 32, height: 26)
                                        .background {
                                            if active {
                                                Capsule()
                                                    .fill(DFPalette.glassActivePill(scheme))
                                                    .shadow(color: DFShadow.rowColor, radius: 3, y: 1)
                                                    .matchedGeometryEffect(id: "clipboard-presentation-pill", in: presentationSwitchNS)
                                            }
                                        }
                                        .contentShape(Capsule())
                                }
                                .buttonStyle(.dfPressScale)
                                .accessibilityLabel(value.title)
                                .accessibilityAddTraits(active ? .isSelected : [])
                            }
                        }
                    }
                    .fixedSize()
                }
            }
            .padding(.horizontal, 14)
            .padding(.top, 16)
            .padding(.bottom, 10)

            if model.loading && model.rows.isEmpty {
                Spacer()
                ProgressView().controlSize(.small)
                Spacer()
            } else if model.rows.isEmpty {
                VStack(spacing: DFSpace.s + 2) {
                    DFIcon(model.query.isEmpty && !filterActive ? .clipboard : .search, size: 26, lineWidth: 1.6)
                        .dfSecondaryText()
                        .opacity(0.75)
                    Text(model.query.isEmpty && !filterActive ? "还没有剪贴板记录" : "没有匹配内容")
                        .font(DFType.bodyMedium.weight(.semibold))
                    Text(model.query.isEmpty && !filterActive
                         ? "复制文字、图片或文件后，会显示在这里"
                         : "试试其他关键词，或清除筛选")
                        .font(DFType.detail)
                        .dfSecondaryText()
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 260)
                    Button(model.query.isEmpty && !filterActive ? "记录当前剪贴板" : "清除筛选") {
                        if model.query.isEmpty && !filterActive { Task { await model.capture() } }
                        else { clearFilters() }
                    }
                    .buttonStyle(.df(.secondary, compact: true))
                    .padding(.top, DFSpace.xxs)
                }
                .padding(.top, 44)
                .padding(.horizontal, 14)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            } else {
                ScrollView {
                    if presentation == .grid {
                        ClipboardMasonryGrid(
                            entries: model.rows,
                            columnCount: paneWidth < 300 ? 1 : 2
                        ) { entry in
                            ClipboardMasonryCard(
                                entry: entry,
                                selected: model.selection == entry.id,
                                session: runtime.session,
                                selectionMode: model.isSelecting,
                                order: model.batch.number(entry.id),
                                onSelect: {
                                    resignTextEditorFocus()
                                    let modifiers = NSApp.currentEvent?.modifierFlags ?? []
                                    withMotion(DFMotion.snappy) {
                                        model.handleItemClick(entry.id, modifiers: modifiers)
                                    }
                                },
                                onCopy: {
                                    resignTextEditorFocus()
                                    model.selection = entry.id
                                    Task { await model.copy() }
                                },
                                onDelete: { model.requestDelete([entry]) }
                            )
                            .historyReorder(entry.id, move: model.reorder)
                            .contextMenu { contextMenu(for: entry) }
                        }
                        .transition(.opacity)
                        .historyInfiniteScroll(model.nextPage, load: model.loadNextPage)
                    } else {
                        LazyVStack(spacing: DFSpace.s) {
                            ForEach(model.rows, id: \.id) { entry in
                                clipboardRow(entry)
                                    .historyReorder(entry.id, move: model.reorder)
                            }
                        }
                        .padding(.horizontal, 14)
                        .padding(.top, DFSpace.xs)
                        .padding(.bottom, DFSpace.m)
                        .transition(.opacity)
                        .historyInfiniteScroll(model.nextPage, load: model.loadNextPage)
                    }
                }
                .scrollIndicators(.never)
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    if model.isSelecting {
                        batchActionBar
                            .transition(.move(edge: .bottom).combined(with: .opacity))
                    }
                }
                .animation(DFMotion.settle, value: presentation)
                .animation(reduceMotion ? nil : DFMotion.snappy, value: model.isSelecting)
            }
        }
        .background(Color.clear)
    }

    private var selectionToggleButton: some View {
        let active = model.isSelecting
        return Button {
            resignTextEditorFocus()
            withMotion(DFMotion.snappy) {
                if active {
                    model.exitSelectionMode()
                } else {
                    model.enterSelectionMode()
                }
            }
        } label: {
            HStack(spacing: 4) {
                DFIcon(active ? .check : .checkCircle, size: 12.5)
                Text(active ? "完成" : "多选")
                    .font(DFType.caption.weight(.semibold))
                    .lineLimit(1)
            }
            .foregroundStyle(active ? DFPalette.systemAccent : DFPalette.secondaryText(scheme))
            .padding(.horizontal, 9)
            .frame(height: 28)
            .background(
                active
                    ? DFPalette.systemAccent.opacity(scheme == .dark ? 0.20 : 0.12)
                    : DFPalette.glassStagePillFill(scheme),
                in: Capsule()
            )
            .overlay {
                Capsule().strokeBorder(
                    active ? DFPalette.systemAccent.opacity(0.28) : DFPalette.glassBlockBorder(scheme),
                    lineWidth: DFMetrics.hairline
                )
            }
            .contentShape(Capsule())
        }
        .buttonStyle(.dfPressScale)
        .disabled(model.rows.isEmpty && !active)
        .opacity(model.rows.isEmpty && !active ? 0.45 : 1)
        .fixedSize()
        .accessibilityLabel(active ? "完成批量选择" : "批量选择")
    }

    private var batchActionBar: some View {
        let count = model.selectedIDs.count
        let protectedCount = model.selectedProtectedCount
        return VStack(alignment: .leading, spacing: 6) {
            if protectedCount > 0 {
                HStack(spacing: 5) {
                    DFIcon(.star, size: 10.5, filled: true)
                        .foregroundStyle(DFPalette.warning)
                    Text("含 \(protectedCount) 条收藏或自定义列表，删除前会确认")
                        .font(DFType.tiny)
                        .dfSecondaryText()
                        .lineLimit(1)
                }
            }
            HStack(spacing: DFSpace.s) {
                Text("已选 \(count) 项")
                    .font(DFType.caption.weight(.semibold))
                    .monospacedDigit()
                    .foregroundStyle(count > 0 ? Color.primary : DFPalette.secondaryText(scheme))
                    .lineLimit(1)

                Button {
                    withMotion(DFMotion.snappy) { model.toggleSelectAllVisible() }
                } label: {
                    Text(model.allVisibleSelected ? "取消全选" : "全选")
                        .font(DFType.caption.weight(.medium))
                        .foregroundStyle(DFPalette.systemAccent)
                        .padding(.horizontal, 6)
                        .frame(minHeight: 26)
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .disabled(model.rows.isEmpty)

                Spacer(minLength: 4)

                Button("按序复制") { Task { await model.copySelection() } }
                    .buttonStyle(.df(.primary, compact: true))
                    .disabled(count == 0 || model.actionBusy)

                Button {
                    model.requestDeleteSelected()
                } label: {
                    HStack(spacing: 4) {
                        DFIcon(.trash, size: 12, lineWidth: 1.9)
                        Text("删除")
                    }
                }
                .buttonStyle(.df(.destructive, compact: true))
                .disabled(count == 0 || model.actionBusy)
                .accessibilityLabel("批量删除已选记录")
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(
            DFPalette.glassSelectedBlockFill(scheme),
            in: RoundedRectangle(cornerRadius: DFRadius.card, style: .continuous)
        )
        .overlay {
            RoundedRectangle(cornerRadius: DFRadius.card, style: .continuous)
                .strokeBorder(DFPalette.glassBlockBorder(scheme), lineWidth: 0.75)
        }
        .shadow(color: DFPalette.glassAmbientShadow(scheme), radius: 10, y: 3)
        .padding(.horizontal, 12)
        .padding(.top, 6)
        .padding(.bottom, 10)
    }

    private var filterChip: some View {
        HStack(spacing: 5) {
            DFIcon(filterIcon, size: 12.5)
            Text(filterTitle).font(DFType.caption.weight(.semibold)).lineLimit(1)
            if filterActive {
                Button { clearFilters() } label: {
                    DFIcon(.xCircle, size: 12)
                        .frame(width: 22, height: 22)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("清除筛选")
            }
        }
        .foregroundStyle(filterActive ? DFPalette.systemAccent : DFPalette.secondaryText(scheme))
        .padding(.leading, 10)
        .padding(.trailing, filterActive ? 4 : 10)
        .frame(height: 28)
        .background(
            filterActive
                ? DFPalette.systemAccent.opacity(scheme == .dark ? 0.20 : 0.12)
                : DFPalette.glassStagePillFill(scheme),
            in: Capsule()
        )
        .overlay {
            Capsule().strokeBorder(
                filterActive ? DFPalette.systemAccent.opacity(0.28) : DFPalette.glassBlockBorder(scheme),
                lineWidth: DFMetrics.hairline
            )
        }
    }

    private var filterTitle: String {
        if let list = model.currentList { return list.name }
        if let kind = model.kind { return kind.title }
        if model.favorites { return "收藏" }
        return "所有内容"
    }

    private var filterIcon: DFLucideIcon {
        if model.listID != nil { return .folder }
        if let kind = model.kind { return HistoryDisplay.icon(kind) }
        if model.favorites { return .star }
        return .laptop
    }

    private var filterActive: Bool {
        model.listID != nil || model.kind != nil || model.favorites
    }

    private func clearFilters() {
        model.query = ""
        model.kind = nil
        model.favorites = false
        model.listID = nil
    }

    private func clipboardRow(_ entry: HistoryEntry) -> some View {
        let checked = model.selectedIDs.contains(entry.id)
        let selected = model.isSelecting ? checked : (model.selection == entry.id)
        return ClipboardHistoryRowView(
            entry: entry,
            selected: selected,
            order: model.batch.number(entry.id),
            isSelecting: model.isSelecting,
            onTap: {
                resignTextEditorFocus()
                let modifiers = NSApp.currentEvent?.modifierFlags ?? []
                withMotion(DFMotion.snappy) { model.handleItemClick(entry.id, modifiers: modifiers) }
            },
            onDelete: { model.requestDelete([entry]) },
            menuContent: { contextMenu(for: entry) }
        )
    }

    @ViewBuilder private func rowWatermark(for entry: HistoryEntry) -> some View {
        if let icon = ClipboardAppInfoCache.shared.icon(for: entry.sourceAppID) {
            Image(nsImage: icon)
                .resizable()
                .scaledToFit()
                .frame(width: 54, height: 54)
                .rotationEffect(.degrees(-32))
                .offset(x: 14, y: 14)
                .opacity(scheme == .dark ? 0.09 : 0.07)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }

    @ViewBuilder private func contextMenu(for entry: HistoryEntry) -> some View {
        if model.isSelecting, model.selectedIDs.contains(entry.id), model.selectedIDs.count > 1 {
            let count = model.selectedIDs.count
            let needsConfirm = model.selectedProtectedCount > 0
            Button(needsConfirm ? "删除已选中的 \(count) 条…" : "删除已选中的 \(count) 条", role: .destructive) {
                model.requestDeleteSelected()
            }
            Button("取消选择") {
                withMotion(DFMotion.snappy) { model.exitSelectionMode() }
            }
        } else {
            Button("复制") { model.selection = entry.id; Task { await model.copy() } }
                .disabled(entry.availability != .local)
            Button(entry.favorite ? "取消收藏" : "收藏") {
                model.selection = entry.id
                Task { await model.favorite(entry.favorite ? .none : .reference) }
            }
            Menu("加入列表") {
                if model.lists.isEmpty {
                    Button("还没有列表") {}.disabled(true)
                } else {
                    ForEach(model.lists, id: \.id) { list in
                        Button(list.name) { Task { await model.addHistory(entry.id, to: list.id) } }
                    }
                }
                Button("新建列表…") { listEditor = .createAdding(entry) }
            }
            Button("编辑标题…") { titleEditor = TitleEditor(entry: entry) }
            if canSystemQuickLook(entry) {
                Button("在快速查看中打开") { openQuickLook(entry) }
            }
            Divider()
            Button("批量选择") {
                withMotion(DFMotion.snappy) { model.enterSelectionMode(preselecting: entry.id) }
            }
            Button(entry.isCollectionProtected ? "删除…" : "删除", role: .destructive) {
                model.requestDelete([entry])
            }
        }
    }

    // MARK: - 预览

    private var previewPane: some View {
        ZStack {
            if let entry = model.selected {
                let kind = HistoryDisplay.kind(entry)
                VStack(spacing: 0) {
                    previewHeader(entry)
                    DFGlassDivider()
                    previewContent(entry, kind: kind)
                    DFGlassDivider()
                    previewFooter(entry)
                }
                .id(entry.id)
                .transition(.opacity)
                .background(Color.clear)
            } else {
                DFEmptyState(icon: .clipboard, title: "选择一条历史",
                             message: "选择文字、图片、富文本或文件，即可查看并再次复制。")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Color.clear)
                    .transition(.opacity)
            }
        }
        .animation(reduceMotion ? .easeOut(duration: 0.12) : DFMotion.page, value: model.selection)
    }

    private var compactFilterMenu: some View {
        Menu {
            Button {
                model.favorites = false
                model.kind = nil
                model.listID = nil
                Task { await model.refresh() }
            } label: {
                Label("全部", systemImage: "tray.full")
            }
            Divider()
            Menu("类型") {
                ForEach(HistoryKind.allCases, id: \.self) { kind in
                    Button {
                        model.favorites = false
                        model.listID = nil
                        model.kind = model.kind == kind ? nil : kind
                        Task { await model.refresh() }
                    } label: {
                        if model.kind == kind {
                            Label(kind.title, systemImage: "checkmark")
                        } else {
                            Text(kind.title)
                        }
                    }
                }
            }
            Button {
                model.kind = nil
                model.listID = nil
                model.favorites.toggle()
                Task { await model.refresh() }
            } label: {
                Label(model.favorites ? "取消收藏筛选" : "只看收藏", systemImage: "star")
            }
            if !model.lists.isEmpty {
                Menu("我的列表") {
                    ForEach(model.lists, id: \.id) { list in
                        Button {
                            model.favorites = false
                            model.kind = nil
                            Task { await model.selectList(list.id) }
                        } label: {
                            if model.listID == list.id {
                                Label(list.name, systemImage: "checkmark")
                            } else {
                                Text(list.name)
                            }
                        }
                    }
                }
            }
            Divider()
            Button("新建列表…") { listEditor = .create }
        } label: {
            DFIcon(.sliders, size: 14)
                .foregroundStyle(hasFilter ? DFPalette.systemAccent : Color.primary.opacity(scheme == .dark ? 0.78 : 0.72))
                .frame(width: 28, height: 28)
                .background(DFPalette.glassStageTrackFill(scheme), in: Circle())
                .overlay {
                    Circle().strokeBorder(DFPalette.glassBlockBorder(scheme), lineWidth: DFMetrics.hairline)
                }
                .contentShape(Circle())
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .accessibilityLabel("筛选剪贴板")
    }

    private var hasFilter: Bool {
        model.kind != nil || model.favorites || model.listID != nil
    }

    private func previewHeader(_ entry: HistoryEntry) -> some View {
        HStack(spacing: DFSpace.s) {
            DFGlassMicroBadge(previewSource(entry), luminous: true)
            if !entry.formats.contains(FinderHistoryReference.format) {
                DFGlassMicroBadge(byteCount(entry), luminous: true)
            }
            Spacer()
            DFStatusPill(text: HistoryPresentation.availability(entry.availability),
                         tone: HistoryDisplay.tone(entry.availability))
        }
        .padding(.leading, DFMetrics.cardPadding)
        .padding(.trailing, DFMetrics.pageInset)
        .frame(height: 48)
    }

    private func previewSource(_ entry: HistoryEntry) -> String {
        if entry.formats.contains(FinderHistoryReference.format), entry.sourceDeviceFingerprint != nil { return "已配对的电脑" }
        return entry.availability == .local ? "本机历史" : "已配对的电脑"
    }

    private func byteCount(_ entry: HistoryEntry) -> String {
        guard let detail = model.detail, detail.historyID == entry.id else { return "—" }
        let bytes = detailByteCount(detail)
        return ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
    }

    private func detailByteCount(_ detail: HistoryDetail) -> Int {
        let offered = detail.prepared.offer.representations.reduce(0) { $0 + $1.byteCount }
        return offered > 0 ? offered : detail.prepared.cachedBytes.values.reduce(0) { $0 + $1.count }
    }

    @ViewBuilder private func previewContent(_ entry: HistoryEntry, kind: HistoryKind) -> some View {
        if kind == .file {
            HStack(spacing: DFSpace.s) {
                DFIcon(.doc, size: 16)
                    .foregroundStyle(DFPalette.clipTint("file", scheme))
                Text(entry.preview)
                    .font(DFType.body)
                    .textSelection(.enabled)
                Spacer(minLength: 0)
            }
            .padding(DFMetrics.cardPadding)
            .dfGlassBlock(cornerRadius: DFRadius.block)
            .padding(.leading, DFMetrics.cardPadding)
            .padding(.trailing, DFMetrics.pageInset)
            .padding(.vertical, DFMetrics.cardPadding)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        } else if model.loadingDetail {
            VStack(spacing: DFSpace.m) {
                ProgressView().controlSize(.small)
                Text(model.fetchingRemote ? "正在从来源设备下载…" : "正在准备内容…")
                    .font(DFType.detail).dfSecondaryText()
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let detail = model.detail, detail.historyID == entry.id {
            ScrollView {
                VStack(alignment: .leading, spacing: DFSpace.l) {
                    if kind == .image, let image = model.thumbnail {
                        imagePreview(image)
                    }
                    if kind == .image, detail.recognized == nil {
                        HStack {
                            Button {
                                Task { await model.recognizeText() }
                            } label: {
                                Label(model.recognizingText ? "正在识别…" : "识别图片文字",
                                      systemImage: "text.viewfinder")
                            }
                            .buttonStyle(.dfGlassSecondary)
                            .disabled(model.actionBusy || entry.availability != .local)
                            Spacer()
                        }
                    }
                    if let attributed = richText(detail) {
                        Text(attributed)
                            .font(DFType.body)
                            .lineSpacing(5)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    } else if let text = detail.text, !text.isEmpty {
                        Text(text)
                            .font(DFType.body)
                            .lineSpacing(5)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    } else if kind != .image {
                        Text("内容已保存在本机，复制到支持的应用中查看。")
                            .font(DFType.detail)
                            .dfSecondaryText()
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    if detail.textTruncated {
                        Text("当前仅预览前 1 MiB 文字，复制时保留完整内容。")
                            .font(DFType.caption).dfSecondaryText()
                    }
                    if let message = detail.previewMessage {
                        DFNotice(tone: .warning, title: "预览不完整", message: message)
                    }
                    if let recognized = detail.recognized {
                        recognizedCard(recognized)
                    }
                    metadata(entry, detail: detail, kind: kind)
                }
                .padding(DFMetrics.cardPadding + 2)
                .frame(maxWidth: 720, alignment: .leading)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .scrollIndicators(.never)
            .dfGlassBlock(cornerRadius: DFRadius.block)
            .padding(.leading, DFMetrics.cardPadding)
            .padding(.trailing, DFMetrics.pageInset)
            .padding(.vertical, DFSpace.m)
        } else {
            let canFetch = runtime.devices?.canFetchClipboard(historyID: entry.id) == true
            DFEmptyState(
                icon: .download,
                title: "内容尚未保存在本机",
                message: canFetch
                    ? "可从已连接的来源设备下载后再预览或复制。"
                    : "来源设备未连接或这条引用已失效，请在对端重新复制。",
                actionTitle: canFetch ? "立即下载" : nil,
                action: canFetch ? { Task { await model.downloadSelected() } } : nil
            )
        }
    }

    private func imagePreview(_ image: NSImage) -> some View {
        ZStack {
            Checkerboard()
            Image(nsImage: image)
                .resizable()
                .interpolation(.high)
                .scaledToFit()
                .frame(maxHeight: 380)
        }
        .frame(maxWidth: .infinity)
        .dfGlassBlock(cornerRadius: DFRadius.block)
        .accessibilityLabel("历史图片预览")
    }

    private func recognizedCard(_ recognized: HistoryRecognizedText) -> some View {
        ClipboardRecognizedTextCard(recognized: recognized) {
            Task { await model.copyRecognizedText() }
        }
    }

    private func metadata(_ entry: HistoryEntry, detail: HistoryDetail, kind: HistoryKind) -> some View {
        let bytes = detailByteCount(detail)
        return VStack(alignment: .leading, spacing: 0) {
            DFValueRow(title: "类型", value: kind.title)
            DFGlassDivider()
            DFValueRow(title: "大小", value: ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file))
            if let image = model.thumbnail {
                DFGlassDivider()
                DFValueRow(title: "尺寸", value: "\(Int(image.size.width)) × \(Int(image.size.height))")
            }
            DFGlassDivider()
            DFValueRow(title: "添加时间", value: HistoryDisplay.absoluteTime(entry))
            if !detail.prepared.offer.representations.isEmpty {
                DFGlassDivider()
                DFValueRow(title: "格式", value: formatNames(detail.prepared.offer.representations.map(\.type)))
            }
        }
        .padding(.horizontal, DFMetrics.cardPadding)
        .padding(.vertical, DFSpace.xs)
        .background(
            DFPalette.glassBlockSubtle(scheme).opacity(scheme == .dark ? 0.55 : 0.65),
            in: RoundedRectangle(cornerRadius: DFRadius.card, style: .continuous)
        )
        .overlay {
            RoundedRectangle(cornerRadius: DFRadius.card, style: .continuous)
                .strokeBorder(DFPalette.glassDivider(scheme), lineWidth: DFMetrics.hairline)
        }
    }

    private func formatNames(_ formats: [String]) -> String {
        formats.map {
            switch $0 {
            case "public.utf8-plain-text": "纯文本"
            case "public.png": "PNG"
            case "public.tiff": "TIFF"
            case "public.rtf": "RTF"
            case "public.html": "HTML"
            default: $0
            }
        }.joined(separator: " · ")
    }

    private func previewFooter(_ entry: HistoryEntry) -> some View {
        HStack(spacing: DFSpace.s) {
            if let confirmation = model.confirmation {
                HStack(spacing: DFSpace.xs) {
                    DFIcon(.checkCircle, size: 13)
                    Text(confirmation).font(DFType.caption)
                }
                .foregroundStyle(DFPalette.success)
            } else {
                // 空间不够时整组隐藏，优先保障右侧主操作按钮完整显示。
                ViewThatFits(in: .horizontal) {
                    DFKeyboardHint(keys: "Space", label: "预览")
                    EmptyView()
                }
            }
            Spacer(minLength: DFSpace.xs)
            if model.actionBusy { ProgressView().controlSize(.small) }
            DFGlassCapsuleTrack(padding: 3, luminous: true) {
                HStack(spacing: 2) {
                    Button {
                        Task { await model.favorite(entry.favorite ? .none : .reference) }
                    } label: {
                        DFIcon(.star, size: 14, filled: entry.favorite)
                            .foregroundStyle(entry.favorite ? DFPalette.warning : Color.primary.opacity(scheme == .dark ? 0.78 : 0.68))
                    }
                    .buttonStyle(.dfGlassIcon(size: 26))
                    .accessibilityLabel(entry.favorite ? "取消收藏" : "收藏")

                    quickLookButton(entry)
                    moreButton(entry)
                }
            }
            .fixedSize()

            let canCopy = entry.availability == .local || runtime.devices?.canFetchClipboard(historyID: entry.id) == true
            ViewThatFits(in: .horizontal) {
                DFGlassPrimaryActionPill(
                    "复制",
                    icon: .copy,
                    keycap: "⇧⌘C",
                    disabled: !canCopy || model.actionBusy
                ) {
                    Task { await model.copy() }
                }
                DFGlassPrimaryActionPill(
                    "复制",
                    icon: .copy,
                    keycap: nil,
                    disabled: !canCopy || model.actionBusy
                ) {
                    Task { await model.copy() }
                }
            }
            .fixedSize(horizontal: true, vertical: false)
            .layoutPriority(2)
            .keyboardShortcut("c", modifiers: [.command, .shift])
        }
        .padding(.leading, DFMetrics.cardPadding)
        .padding(.trailing, DFMetrics.pageInset)
        .frame(height: 56)
        .background(Color.clear)
    }

    @ViewBuilder private func quickLookButton(_ entry: HistoryEntry) -> some View {
        let options = NativeHistoryExportFormat.ordered(for: entry.formats)
        let isFile = entry.formats.contains(FinderHistoryReference.format)
        if isFile || options.count <= 1 {
            if canSystemQuickLook(entry) {
                Button { toggleSystemQuickLook(entry) } label: { DFIcon(.eye, size: 14) }
                    .buttonStyle(.dfGlassIcon(size: 26))
                    .accessibilityLabel("快速查看")
            }
        } else {
            Menu {
                Button("系统快速查看 (Space)") { toggleSystemQuickLook(entry) }
                Divider()
                ForEach(options, id: \.rawValue) { format in
                    Button(format.title) {
                        HistoryPanelSystemQuickLook.shared.show(entry: entry, runtime: runtime, format: format) { model.error = $0 }
                    }
                }
            } label: {
                DFIcon(.eye, size: 14)
                    .foregroundStyle(Color.primary.opacity(scheme == .dark ? 0.78 : 0.68))
                    .frame(width: 26, height: 26)
                    .contentShape(Circle())
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .disabled(entry.availability == .referenceOnly)
            .accessibilityLabel("快速查看")
        }
    }

    private func moreButton(_ entry: HistoryEntry) -> some View {
        Menu {
            Menu("加入列表") {
                if model.lists.isEmpty {
                    Button("还没有列表") {}.disabled(true)
                } else {
                    ForEach(model.lists, id: \.id) { list in
                        Button(list.name) { Task { await model.addHistory(entry.id, to: list.id) } }
                    }
                }
                Button("新建列表…") { listEditor = .createAdding(entry) }
            }
            if let list = model.currentList {
                Button("从“\(list.name)”移除") { Task { await model.removeHistory(entry.id, from: list.id) } }
            }
            Button("编辑标题…") { titleEditor = TitleEditor(entry: entry) }
            if canSystemQuickLook(entry) {
                Button("在快速查看中打开") { openQuickLook(entry) }
            }
            Divider()
            Button(entry.isCollectionProtected ? "删除记录…" : "删除记录", role: .destructive) {
                model.requestDelete([entry])
            }
        } label: {
            DFIcon(.ellipsis, size: 14)
                .foregroundStyle(Color.primary.opacity(scheme == .dark ? 0.78 : 0.68))
                .frame(width: 26, height: 26)
                .contentShape(Circle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .frame(width: 26, height: 26)
        .fixedSize()
        .accessibilityLabel("更多操作")
    }

    private func canSystemQuickLook(_ entry: HistoryEntry) -> Bool {
        if entry.formats.contains(FinderHistoryReference.format) {
            return entry.availability == .local
        }
        guard !NativeHistoryExportFormat.ordered(for: entry.formats).isEmpty else { return false }
        return entry.availability == .local || runtime.devices?.canFetchClipboard(historyID: entry.id) == true
    }

    private func openQuickLook(_ entry: HistoryEntry) {
        toggleSystemQuickLook(entry)
    }

    private func toggleSystemQuickLook(_ entry: HistoryEntry) {
        HistoryPanelSystemQuickLook.shared.toggle(entry: entry, runtime: runtime) { message in
            model.error = message
        }
    }

    private func resignTextEditorFocus() {
        let window = hostWindow ?? NSApp.keyWindow
        if let textView = window?.firstResponder as? NSTextView, textView.isEditable {
            window?.makeFirstResponder(nil)
        }
    }

    private func installKeyMonitor() {
        guard keyMonitor == nil else { return }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            let handled: Bool = MainActor.assumeIsolated {
                handleKeyDown(event)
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

    private func handleKeyDown(_ event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])

        let targetWindow = hostWindow ?? NSApp.keyWindow
        let quickLookWindow = HistoryPanelSystemQuickLook.shared.window
        let isMainWindow = targetWindow != nil && event.window === targetWindow
        let isQuickLookWindow = quickLookWindow != nil && event.window === quickLookWindow
        guard isMainWindow || isQuickLookWindow else { return false }

        if isMainWindow {
            if targetWindow?.attachedSheet != nil
                || model.pendingDeletion != nil
                || pendingListDelete != nil
                || listEditor != nil
                || titleEditor != nil {
                return false
            }
            if let textView = targetWindow?.firstResponder as? NSTextView,
               textView.isEditable || textView.hasMarkedText() {
                return false
            }
        }

        if modifiers == .shift, isMainWindow {
            let direction: HistoryMasonryNavigation.Direction
            switch event.keyCode {
            case 123 where presentation == .grid: direction = .left
            case 124 where presentation == .grid: direction = .right
            case 125: direction = .down
            case 126: direction = .up
            default: return false
            }
            if let id = HistoryMasonryNavigation.target(
                entries: model.rows, selected: model.selection, columnCount: presentation == .grid ? 2 : 1,
                direction: direction, panel: false
            ) {
                model.selectRange(to: id)
            }
            return true
        }

        if modifiers == .command, isMainWindow, model.isSelecting, !model.selectedIDs.isEmpty,
           event.charactersIgnoringModifiers?.lowercased() == "c" {
            Task { await model.copySelection() }
            return true
        }

        if modifiers == .command, isMainWindow,
           event.charactersIgnoringModifiers?.lowercased() == "a" {
            guard !model.rows.isEmpty else { return false }
            withMotion(DFMotion.snappy) { model.selectAllVisible() }
            return true
        }

        guard modifiers.isEmpty else { return false }

        switch event.keyCode {
        case 123, 124:
            return isQuickLookWindow && HistoryPanelSystemQuickLook.shared.moveFile(by: event.keyCode == 123 ? -1 : 1)
        case 49: // Space: 切换系统快速查看
            if isQuickLookWindow {
                HistoryPanelSystemQuickLook.shared.close()
                return true
            }
            if let entry = model.selected {
                toggleSystemQuickLook(entry)
                return true
            }
            if HistoryPanelSystemQuickLook.shared.isVisible {
                HistoryPanelSystemQuickLook.shared.close()
                return true
            }
            return false
        case 51, 117: // Backspace / Forward Delete
            guard isMainWindow else { return false }
            if model.isSelecting {
                guard !model.selectedIDs.isEmpty else { return false }
                model.requestDeleteSelected()
                return true
            }
            if let entry = model.selected {
                model.requestDelete([entry])
                return true
            }
            return false
        case 53: // Esc: 先关快速查看，再退出批量选择
            if HistoryPanelSystemQuickLook.shared.close() {
                return true
            }
            if isMainWindow && model.isSelecting {
                withMotion(DFMotion.snappy) { model.exitSelectionMode() }
                return true
            }
            return false
        default:
            return false
        }
    }

    private func richText(_ detail: HistoryDetail) -> AttributedString? {
        ClipboardRichTextCache.shared.attributedText(for: detail, darkMode: scheme == .dark)
    }

    // MARK: - 列表/标题编辑

    enum ListEditor: Identifiable {
        case create
        case createAdding(HistoryEntry)
        case rename(HistoryList)

        var id: String {
            switch self {
            case .create: "create"
            case let .createAdding(entry): "create-adding-\(entry.id)"
            case let .rename(list): "rename-\(list.id)"
            }
        }
    }

    struct TitleEditor: Identifiable {
        let entry: HistoryEntry
        var id: UUID { entry.id }
    }

    private func listSheet(_ editor: ListEditor) -> some View {
        ListEditorSheet(editor: editor, model: model)
    }

    private func titleSheet(_ editor: TitleEditor) -> some View {
        TitleEditorSheet(entry: editor.entry, model: model) {
            titleEditor = nil
        }
    }
}

private struct ListEditorSheet: View {
    let editor: ClipboardPageView.ListEditor
    @ObservedObject var model: HistoryModel
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""

    var body: some View {
        VStack(alignment: .leading, spacing: DFSpace.l) {
            Text(title).font(DFType.title)
            TextField("列表名称", text: $name)
                .textFieldStyle(.roundedBorder)
                .onSubmit { save() }
            Text("列表只改变分组，不会复制或删除历史内容。")
                .font(DFType.detail).dfSecondaryText()
            HStack {
                Spacer()
                Button("取消") { dismiss() }
                Button("保存") { save() }
                    .buttonStyle(.dfPrimary)
                    .keyboardShortcut(.defaultAction)
                    .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(DFSpace.xl)
        .frame(width: 400)
        .onAppear {
            if case let .rename(list) = editor { name = list.name }
        }
    }

    private var title: String {
        if case .rename = editor { return "重命名列表" }
        return "新建列表"
    }

    private func save() {
        let value = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return }
        dismiss()
        Task {
            switch editor {
            case .create:
                if let created = await model.createList(named: value) { await model.selectList(created.id) }
            case let .createAdding(entry):
                if let created = await model.createList(named: value) {
                    _ = await model.addHistory(entry.id, to: created.id)
                }
            case let .rename(list):
                _ = await model.renameList(list.id, to: value)
            }
        }
    }
}

private struct TitleEditorSheet: View {
    let entry: HistoryEntry
    @ObservedObject var model: HistoryModel
    let close: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var title = ""

    var body: some View {
        VStack(alignment: .leading, spacing: DFSpace.l) {
            Text("编辑标题").font(DFType.title)
            TextField("标题", text: $title)
                .textFieldStyle(.roundedBorder)
                .onSubmit { save() }
            Text("留空会恢复显示内容预览。标题只用于识别，不会改变原内容。")
                .font(DFType.detail).dfSecondaryText()
            HStack {
                Spacer()
                Button("取消") { dismiss(); close() }
                Button("保存") { save() }
                    .buttonStyle(.dfPrimary)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(DFSpace.xl)
        .frame(width: 420)
        .onAppear { title = entry.title }
    }

    private func save() {
        dismiss(); close()
        Task { await model.setTitle(entry.id, title: title) }
    }
}

private struct ClipboardRecognizedTextCard: View {
    let recognized: HistoryRecognizedText
    let onCopy: () -> Void
    @State private var expanded = false
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: DFSpace.s) {
                Button {
                    withAnimation(reduceMotion ? nil : DFMotion.snappy) {
                        expanded.toggle()
                    }
                } label: {
                    HStack(spacing: DFSpace.s) {
                        Image(systemName: "text.viewfinder")
                            .font(DFType.bodyMedium)
                            .foregroundStyle(DFPalette.success)
                        Text(recognized.text.isEmpty ? "未识别到文字" : "\(recognized.text.count) 字")
                            .font(DFType.detail.monospacedDigit())
                            .dfSecondaryText()
                            .lineLimit(1)
                        Spacer(minLength: 0)
                    }
                    .frame(minHeight: 28)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(expanded ? "收起图片文字" : "展开图片文字")

                if !recognized.text.isEmpty {
                    Button("复制文字", action: onCopy)
                        .buttonStyle(.dfGlassSecondary(compact: true))
                }
            }
            .padding(.horizontal, DFSpace.m)
            .padding(.vertical, DFSpace.s + 2)

            if expanded {
                VStack(alignment: .leading, spacing: DFSpace.s) {
                    DFGlassDivider()
                    if recognized.text.isEmpty {
                        Text("没有识别到文字。").font(DFType.detail).dfSecondaryText()
                    } else {
                        Text(recognized.text)
                            .font(DFType.body)
                            .lineSpacing(4)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    if recognized.truncated {
                        Text("文字较多，当前仅保留部分识别结果。").font(DFType.caption).dfSecondaryText()
                    }
                }
                .padding(.horizontal, DFSpace.m)
                .padding(.bottom, DFSpace.m)
                .transition(.opacity)
            }
        }
        .background {
            ZStack {
                RoundedRectangle(cornerRadius: DFRadius.card, style: .continuous)
                    .fill(DFPalette.glassBlockFill(scheme))
                RoundedRectangle(cornerRadius: DFRadius.card, style: .continuous)
                    .fill(DFPalette.success.opacity(DFOpacity.faint))
            }
        }
        .overlay {
            RoundedRectangle(cornerRadius: DFRadius.card, style: .continuous)
                .strokeBorder(DFPalette.success.opacity(0.24), lineWidth: 0.75)
        }
    }

}

private struct ClipboardWindowAccessor: NSViewRepresentable {
    let onResolve: (NSWindow?) -> Void

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        DispatchQueue.main.async { [weak view] in
            onResolve(view?.window)
        }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        DispatchQueue.main.async { [weak nsView] in
            onResolve(nsView?.window)
        }
    }
}

private struct ClipboardHistoryRowView<MenuContent: View>: View {
    let entry: HistoryEntry
    let selected: Bool
    let order: Int?
    let isSelecting: Bool
    let onTap: () -> Void
    let onDelete: () -> Void
    @ViewBuilder let menuContent: () -> MenuContent

    @State private var hovering = false
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let kind = HistoryDisplay.kind(entry)
        let tint = DFPalette.clipTint(kind.rawValue, scheme)
        let cardShape = RoundedRectangle(cornerRadius: DFRadius.card, style: .continuous)
        Button(action: onTap) {
            HStack(alignment: .top, spacing: DFSpace.s + 2) {
                if isSelecting {
                    ClipboardSelectionIndicator(order: order)
                        .padding(.top, 4)
                }
                DFIcon(HistoryDisplay.icon(kind), size: 13)
                    .foregroundStyle(tint)
                    .frame(width: 26, height: 26)
                    .background(
                        tint.opacity(scheme == .dark ? 0.18 : DFOpacity.soft),
                        in: RoundedRectangle(cornerRadius: DFRadius.badge, style: .continuous)
                    )
                VStack(alignment: .leading, spacing: 5) {
                    Text(HistoryDisplay.title(entry))
                        .font(DFType.body)
                        .foregroundStyle(Color.primary)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                    HStack(spacing: 5) {
                        Text(HistoryDisplay.time(entry))
                            .font(DFType.tiny)
                            .monospacedDigit()
                            .foregroundStyle(DFPalette.tertiaryText(scheme))
                        if entry.favorite {
                            DFIcon(.star, size: 10, filled: true)
                                .foregroundStyle(DFPalette.warning)
                        }
                        if let recognized = entry.recognizedPreview, !recognized.isEmpty {
                            DFGlassMicroBadge("OCR", tint: DFPalette.success)
                        }
                        if entry.availability != .local {
                            DFIcon(.download, size: 10.5)
                                .foregroundStyle(DFPalette.tertiaryText(scheme))
                        }
                    }
                }
                Spacer(minLength: hovering && !isSelecting ? 28 : 0)
            }
            .padding(.horizontal, DFSpace.m)
            .padding(.vertical, 10)
            .background(alignment: .bottomTrailing) {
                if let icon = ClipboardAppInfoCache.shared.icon(for: entry.sourceAppID) {
                    Image(nsImage: icon)
                        .resizable()
                        .scaledToFit()
                        .frame(width: 54, height: 54)
                        .rotationEffect(.degrees(-32))
                        .offset(x: 14, y: 14)
                        .opacity(scheme == .dark ? 0.09 : 0.07)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
            .dfGlassBlock(cornerRadius: DFRadius.card, selected: selected, hovering: hovering)
            .contentShape(cardShape)
        }
        .buttonStyle(.dfPressScale)
        .overlay(alignment: .trailing) {
            if hovering && !isSelecting {
                Button(action: onDelete) {
                    DFIcon(.trash, size: 12, lineWidth: 1.9)
                        .frame(width: 24, height: 24)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(Color.primary)
                .background(DFPalette.glassSelectedBlockFill(scheme), in: Circle())
                .overlay { Circle().strokeBorder(DFPalette.glassBlockBorder(scheme), lineWidth: 0.75) }
                .shadow(color: DFPalette.glassAmbientShadow(scheme), radius: 4, y: 1.5)
                .padding(.trailing, DFSpace.s + 2)
                .accessibilityLabel("删除")
                .transition(.opacity)
            }
        }
        .animation(reduceMotion ? nil : DFMotion.snappy, value: selected)
        .animation(reduceMotion ? nil : DFMotion.snappy, value: hovering)
        .onHover { hovering = $0 }
        .contextMenu { menuContent() }
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

@MainActor
private final class ClipboardRichTextCache {
    static let shared = ClipboardRichTextCache()

    private final class Entry: NSObject {
        let attributed: AttributedString?
        init(_ attributed: AttributedString?) { self.attributed = attributed }
    }

    private let cache: NSCache<NSString, Entry> = {
        let store = NSCache<NSString, Entry>()
        store.countLimit = 32
        return store
    }()

    func attributedText(for detail: HistoryDetail, darkMode: Bool) -> AttributedString? {
        let html = detail.prepared.cachedBytes["public.html"]
        let rtf = detail.prepared.cachedBytes["public.rtf"]
        let documentType: NSAttributedString.DocumentType?
        let data: Data?
        if let html { data = html; documentType = .html }
        else if let rtf { data = rtf; documentType = .rtf }
        else { return nil }
        guard let data, let type = documentType else { return nil }
        let key = "\(detail.historyID.uuidString)-\(data.count)-\(darkMode ? "d" : "l")" as NSString
        if let hit = cache.object(forKey: key) {
            return hit.attributed
        }
        guard let parsed = try? NSAttributedString(data: data,
                                                   options: [.documentType: type],
                                                   documentAttributes: nil) else {
            cache.setObject(Entry(nil), forKey: key)
            return nil
        }
        let display: NSAttributedString
        if darkMode {
            let mutable = NSMutableAttributedString(attributedString: parsed)
            let fullRange = NSRange(location: 0, length: mutable.length)
            mutable.removeAttribute(.backgroundColor, range: fullRange)
            mutable.enumerateAttribute(.foregroundColor, in: fullRange) { value, range, _ in
                guard let color = value as? NSColor,
                      let rgb = color.usingColorSpace(.sRGB) else {
                    mutable.addAttribute(.foregroundColor, value: NSColor.labelColor, range: range)
                    return
                }
                let luminance = 0.2126 * rgb.redComponent + 0.7152 * rgb.greenComponent + 0.0722 * rgb.blueComponent
                if luminance < 0.35 {
                    mutable.addAttribute(.foregroundColor, value: NSColor.labelColor, range: range)
                }
            }
            display = mutable
        } else {
            display = parsed
        }
        let attributed = try? AttributedString(display, including: \.appKit)
        cache.setObject(Entry(attributed), forKey: key)
        return attributed
    }
}

private struct Checkerboard: View {
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        Canvas { context, size in
            let cell: CGFloat = 12
            let light = scheme == .dark ? Color.white.opacity(0.055) : Color.black.opacity(0.032)
            let dark = scheme == .dark ? Color.white.opacity(0.085) : Color.black.opacity(0.055)
            var row = 0
            var y: CGFloat = 0
            while y < size.height {
                var column = 0
                var x: CGFloat = 0
                while x < size.width {
                    let rect = CGRect(x: x, y: y, width: cell, height: cell)
                    context.fill(Path(rect), with: .color((row + column).isMultiple(of: 2) ? light : dark))
                    x += cell
                    column += 1
                }
                y += cell
                row += 1
            }
        }
    }
}
