import AppKit
import DeskFuseAppSupport
import DeskFuseCore
import SwiftUI

struct HistoryView: View {
    @ObservedObject var runtime: AppRuntime
    @StateObject var model: HistoryModel
    @StateObject private var export: HistoryExportModel
    @FocusState private var searchFocused: Bool
    @State private var listNameDraft = ""
    @State private var editingList: HistoryList?
    @State private var showingListEditor = false
    @State private var pendingListDelete: HistoryList?
    @State private var pendingHistoryDelete: HistoryEntry?
    @State private var titleDraft = ""
    @State private var editingTitleID: UUID?
    @State private var showingTitleEditor = false

    init(runtime: AppRuntime, model: HistoryModel) {
        self.runtime = runtime
        _model = StateObject(wrappedValue: model)
        _export = StateObject(wrappedValue: HistoryExportModel(runtime: runtime))
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Image(systemName: "doc.on.clipboard").font(.title2).foregroundStyle(.secondary)
                Text("剪贴板历史").font(.title2.weight(.semibold))
                Spacer()
                if model.actionBusy { ProgressView().controlSize(.small).accessibilityLabel("正在处理") }
                Toggle("自动记录", isOn: Binding(get: { runtime.automaticHistory }, set: { runtime.setAutomaticHistory($0) })).toggleStyle(.checkbox)
                Button("记录当前剪贴板", systemImage: "plus") { Task { await model.capture() } }
                    .disabled(!runtime.isReady || model.actionBusy)
                    .help("手动保存当前的一份文字、图片或富文本")
            }.padding(20)
            Divider()
            if let error = runtime.startupError {
                ContentUnavailableView {
                    Label("历史库未能打开", systemImage: "exclamationmark.triangle")
                } description: { Text(error).textSelection(.enabled) }
                actions: { Button("重试") { runtime.start() } }
            } else if !runtime.isReady {
                VStack(spacing: 12) { ProgressView(); Text("正在打开历史库…").foregroundStyle(.secondary) }.frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                HSplitView {
                    historyList.frame(minWidth: 280, idealWidth: 340, maxWidth: 440)
                    detail.frame(minWidth: 320, maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            if let error = model.error {
                Divider()
                HStack(alignment: .top, spacing: 12) {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    Text(error).font(.callout).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                    Button("重新读取") { model.error = nil; Task { await model.refresh(); await model.loadDetail(force: true) } }
                    Button("关闭", systemImage: "xmark") { model.error = nil }.labelStyle(.iconOnly)
                }.padding(12).background(.quaternary.opacity(0.3))
            }
            Divider()
            HStack(spacing: 16) {
                if let confirmation = model.confirmation { Text(confirmation).foregroundStyle(.secondary) }
                Spacer()
                Button("复制诊断") { Task {
                    let text = await runtime.diagnostics(error: model.error ?? runtime.startupError)
                    runtime.board.clearContents()
                    runtime.board.setString(text, forType: .string)
                } }
                Button("反馈问题", systemImage: "bubble.left") { Self.feedback() }
            }.buttonStyle(.plain).font(.callout).padding(.horizontal, 20).padding(.vertical, 12)
        }
        .frame(minWidth: 720, minHeight: 480)
        .background(Color(nsColor: .windowBackgroundColor))
        .task(id: "\(runtime.isReady)-\(model.query)-\(model.favorites)-\(runtime.historyRevision)") {
            guard runtime.isReady else { return }
            await model.refresh()
        }
        .task(id: model.selection) { await model.loadDetail() }
        .onAppear { export.resume(); searchFocused = true }
        .onDisappear { export.suspend(); model.releaseViews() }
        .sheet(isPresented: $showingListEditor) { listEditor }
        .sheet(isPresented: $showingTitleEditor) { titleEditor }
        .confirmationDialog("删除这条历史记录？", isPresented: Binding(
            get: { pendingHistoryDelete != nil },
            set: { if !$0 { pendingHistoryDelete = nil } }
        ), titleVisibility: .visible) {
            if let entry = pendingHistoryDelete {
                Button("删除记录", role: .destructive) {
                    pendingHistoryDelete = nil
                    Task { await model.remove(entry.id) }
                }
            }
            Button("取消", role: .cancel) { pendingHistoryDelete = nil }
        } message: {
            Text("删除后无法恢复。收藏、列表成员、当前剪贴板、正在读取的内容或未到期分享仍受保护，不能删除。")
        }
        .alert("删除列表？", isPresented: deleteListPresented, presenting: pendingListDelete) { list in
            Button("删除列表", role: .destructive) { Task { await model.deleteList(list.id) } }
            Button("取消", role: .cancel) {}
        } message: { list in
            Text("“\(list.name)”会被删除，列表中的历史内容仍保留在历史库中。")
        }
    }

    private var historyList: some View {
        VStack(spacing: 12) {
            HStack(spacing: 8) {
                Menu {
                    Button("全部历史") { Task { await model.selectList(nil) } }
                    if !model.lists.isEmpty { Divider() }
                    ForEach(model.lists, id: \.id) { list in
                        Button {
                            Task { await model.selectList(list.id) }
                        } label: {
                            Text(model.listID == list.id ? "✓ \(list.name)" : list.name)
                        }
                    }
                } label: {
                    Label(model.currentList?.name ?? "全部历史", systemImage: "folder")
                        .lineLimit(1)
                }
                .menuStyle(.borderlessButton)
                .disabled(model.actionBusy)
                .help("按列表筛选历史")
                Spacer(minLength: 4)
                Button("新建列表", systemImage: "folder.badge.plus") { beginCreateList() }
                    .labelStyle(.iconOnly)
                    .help("新建列表")
                    .disabled(model.actionBusy)
                if let list = model.currentList {
                    Menu {
                        Button("重命名列表…") { beginRenameList(list) }
                        Button("删除列表…", role: .destructive) { pendingListDelete = list }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                    .menuStyle(.borderlessButton)
                    .help("管理列表“\(list.name)”")
                    .disabled(model.actionBusy)
                }
            }
            TextField("搜索历史", text: $model.query)
                .textFieldStyle(.roundedBorder).focused($searchFocused)
                .accessibilityLabel("搜索历史")
            Picker("历史范围", selection: $model.favorites) {
                Text("全部").tag(false)
                Text("收藏").tag(true)
            }.pickerStyle(.segmented).labelsHidden()
            ZStack {
                List(selection: $model.selection) {
                    ForEach(model.rows, id: \.id) { entry in
                        VStack(alignment: .leading, spacing: 6) {
                            HStack(alignment: .top) {
                                if entry.formats.contains("public.png") || entry.formats.contains("public.tiff") { Image(systemName: "photo").foregroundStyle(.secondary).accessibilityLabel("图片") }
                                Text(Self.title(entry)).font(.system(size: 14)).lineLimit(3)
                                Spacer(minLength: 4)
                                if entry.favorite { Image(systemName: "star.fill").foregroundStyle(.secondary).accessibilityLabel("已收藏") }
                            }
                            if entry.availability != .local {
                                Text(HistoryPresentation.availability(entry.availability)).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        .padding(.vertical, 6)
                        .tag(entry.id)
                        .onDrag { export.dragProvider(for: entry) ?? NSItemProvider() }
                        .contextMenu {
                            Button("删除记录…", role: .destructive) { pendingHistoryDelete = entry }
                                .disabled(model.actionBusy)
                        }
                    }
                }.listStyle(.inset).disabled(model.loading)
                if model.rows.isEmpty && !model.loading {
                    if let list = model.currentList {
                        ContentUnavailableView {
                            Label(model.query.isEmpty ? "“\(list.name)”还没有内容" : "这个列表里没有匹配内容", systemImage: "folder")
                        } description: {
                            Text(model.query.isEmpty ? "在全部历史中选择条目，再用“加入列表”把它放进这里。" : "试试其他关键词，或清除搜索。")
                        } actions: {
                            if !model.query.isEmpty {
                                Button("清除搜索") { model.query = "" }
                            } else {
                                Button("查看全部历史") { Task { await model.selectList(nil) } }
                            }
                        }
                    } else {
                        ContentUnavailableView {
                            Label(model.query.isEmpty ? (model.favorites ? "还没有收藏" : "还没有历史记录") : "没有找到相关内容", systemImage: "doc.text.magnifyingglass")
                        } description: {
                            Text(model.query.isEmpty ? "复制一些文字或图片，再点击“记录当前剪贴板”。" : "试试其他关键词，或清除搜索。")
                        } actions: {
                            if !model.query.isEmpty { Button("清除搜索") { model.query = "" } }
                        }
                    }
                }
            }
            if model.loading { ProgressView().controlSize(.small).accessibilityLabel("正在搜索") }
            if model.hasMore {
                Button("载入更多") { Task { await model.refresh(more: true) } }.disabled(model.loading)
            }
        }.padding(16)
    }

    @ViewBuilder private var detail: some View {
        if let entry = model.selected {
            VStack(alignment: .leading, spacing: 16) {
                HStack {
                    Text(HistoryPresentation.availability(entry.availability)).font(.callout).foregroundStyle(.secondary)
                    Spacer()
                    if entry.favorite {
                        Button("取消收藏", systemImage: "star.slash") { Task { await model.favorite(.none) } }
                    } else {
                        Menu {
                            Button("收藏引用") { Task { await model.favorite(.reference) } }
                            Button("保存在本机并收藏") { Task { await model.favorite(.offline) } }.disabled(entry.availability != .local)
                        } label: { Label("收藏", systemImage: "star") }
                    }
                    Menu {
                        Button("删除记录…", role: .destructive) { pendingHistoryDelete = entry }
                    } label: { Image(systemName: "ellipsis.circle") }
                    .help("历史记录操作")
                    quickLookControl(entry)
                    if export.preparing { ProgressView().controlSize(.small).accessibilityLabel("正在准备快速查看") }
                    Button("复制", systemImage: "doc.on.doc") { Task { await model.copy() } }
                        .buttonStyle(.borderedProminent).keyboardShortcut("c", modifiers: [.command, .shift])
                        .disabled(entry.availability != .local)
                }.disabled(model.actionBusy || model.loading)
                if let exportError = export.error {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                        Text(exportError).font(.callout).textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        Button("关闭", systemImage: "xmark") { export.clearError() }.labelStyle(.iconOnly)
                    }
                }
                VStack(alignment: .leading, spacing: 8) {
                    HStack(alignment: .firstTextBaseline) {
                        Text(Self.detailTitle(entry)).font(.headline).textSelection(.enabled)
                        Spacer(minLength: 8)
                        Button("编辑标题", systemImage: "pencil") { beginTitleEdit(entry) }
                            .labelStyle(.iconOnly)
                            .help(entry.title.isEmpty ? "为这条历史添加标题" : "编辑标题")
                    }
                    HStack(spacing: 10) {
                        Menu {
                            if model.lists.isEmpty {
                                Button("还没有列表") {}.disabled(true)
                            } else {
                                ForEach(model.lists, id: \.id) { list in
                                    Button(list.name) { Task { await model.addHistory(entry.id, to: list.id) } }
                                        .disabled(model.listID == list.id)
                                }
                                Divider()
                            }
                            Button("新建列表…") { beginCreateList() }
                        } label: {
                            Label("加入列表", systemImage: "folder.badge.plus")
                        }
                        .fixedSize()
                        .disabled(model.actionBusy || model.loading)
                        if let list = model.currentList {
                            Button("从“\(list.name)”移除", systemImage: "folder.badge.minus") {
                                Task { await model.removeHistory(entry.id, from: list.id) }
                            }
                            .disabled(model.actionBusy || model.loading)
                        }
                    }
                }
                Divider()
                if (entry.formats.contains("public.png") || entry.formats.contains("public.tiff")), model.detail?.recognized == nil {
                    Button(model.recognizingText ? "正在识别…" : "识别图片文字") { Task { await model.recognizeText() } }
                        .disabled(model.actionBusy || entry.availability != .local || model.detail == nil)
                }
                if model.loadingDetail { ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity) }
                else if let loaded = model.detail, loaded.historyID == entry.id {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 20) {
                            if let image = model.thumbnail {
                                Image(nsImage: image).resizable().scaledToFit().frame(maxHeight: 320).accessibilityLabel("历史图片预览")
                            }
                            if let text = loaded.text { Text(text).font(.system(size: 15)).lineSpacing(6).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }
                            if loaded.textTruncated { Text("当前仅预览前 1MiB 文字，复制时保留完整内容。").font(.callout).foregroundStyle(.secondary) }
                            if let message = loaded.previewMessage { Text(message).foregroundStyle(.secondary) }
                            if let recognized = loaded.recognized {
                                Divider()
                                HStack {
                                    Text("图片文字").font(.headline)
                                    Spacer()
                                    if !recognized.text.isEmpty { Button("复制文字") { Task { await model.copyRecognizedText() } }.disabled(model.actionBusy) }
                                }
                                if recognized.text.isEmpty { Text("没有识别到文字。").foregroundStyle(.secondary) }
                                else { Text(recognized.text).font(.system(size: 15)).lineSpacing(6).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }
                                if recognized.truncated { Text("文字较多，当前仅保留部分识别结果。").font(.callout).foregroundStyle(.secondary) }
                            }
                            if loaded.text == nil && model.thumbnail == nil && loaded.previewMessage == nil {
                                Text("富文本内容已保存在本机，可复制到支持的应用中查看。").foregroundStyle(.secondary)
                            }
                        }.frame(maxWidth: .infinity, alignment: .leading)
                    }
                } else {
                    Text("这份内容尚未准备好。可以保留引用，或在内容可用后重试。").foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }.padding(20)
        } else {
            ContentUnavailableView("选择一条历史", systemImage: "doc.on.clipboard", description: Text("预览内容，然后复制到需要的应用。"))
        }
    }

    private var listEditor: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(editingList == nil ? "新建列表" : "重命名列表")
                .font(.title3.weight(.semibold))
            TextField("列表名称", text: $listNameDraft)
                .textFieldStyle(.roundedBorder)
                .onSubmit { saveListName() }
            Text("列表只改变分组，不会复制或删除历史内容。")
                .font(.caption).foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("取消") { showingListEditor = false }
                Button("保存") { saveListName() }
                    .buttonStyle(.borderedProminent)
                    .disabled(trimmedListName.isEmpty)
            }
        }
        .padding(20)
        .frame(width: 360)
    }

    private var titleEditor: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("编辑标题").font(.title3.weight(.semibold))
            TextField("标题", text: $titleDraft)
                .textFieldStyle(.roundedBorder)
                .onSubmit { saveTitle() }
            Text("留空会恢复显示内容预览。标题只用于识别，不会改变原内容。")
                .font(.caption).foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("取消") { showingTitleEditor = false }
                Button("保存") { saveTitle() }
                    .buttonStyle(.borderedProminent)
                    .disabled(model.actionBusy)
            }
        }
        .padding(20)
        .frame(width: 400)
    }

    private var trimmedListName: String {
        listNameDraft.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var deleteListPresented: Binding<Bool> {
        Binding(
            get: { pendingListDelete != nil },
            set: { if !$0 { pendingListDelete = nil } }
        )
    }

    private func beginCreateList() {
        editingList = nil
        listNameDraft = ""
        showingListEditor = true
    }

    private func beginRenameList(_ list: HistoryList) {
        editingList = list
        listNameDraft = list.name
        showingListEditor = true
    }

    private func saveListName() {
        let name = trimmedListName
        guard !name.isEmpty else { return }
        let list = editingList
        showingListEditor = false
        Task {
            if let list {
                await model.renameList(list.id, to: name)
            } else if let created = await model.createList(named: name) {
                await model.selectList(created.id)
            }
        }
    }

    private func beginTitleEdit(_ entry: HistoryEntry) {
        editingTitleID = entry.id
        titleDraft = entry.title
        showingTitleEditor = true
    }

    @ViewBuilder private func quickLookControl(_ entry: HistoryEntry) -> some View {
        let options = export.previewOptions(for: entry)
        if options.count == 1, let format = options.first {
            Button("快速查看", systemImage: "eye") {
                export.preview(entry, format: format)
            }
            .disabled(entry.availability == .referenceOnly || export.preparing)
            .help(entry.availability == .referenceOnly ? "内容尚未下载到本机，无法快速查看" : "用系统 Quick Look 查看\(format.title)")
        } else {
            Menu {
                if options.isEmpty {
                    Button("原格式无法用 Quick Look 预览") {}.disabled(true)
                } else {
                    ForEach(options, id: \.rawValue) { format in
                        Button(format.title) { export.preview(entry, format: format) }
                    }
                }
            } label: {
                Label("快速查看", systemImage: "eye")
            }
            .fixedSize()
            .disabled(entry.availability == .referenceOnly || export.preparing)
            .help(
                entry.availability == .referenceOnly
                    ? "内容尚未下载到本机，无法快速查看"
                    : (options.isEmpty ? "原格式无法用 Quick Look 预览" : "选择交给系统 Quick Look 的格式")
            )
        }
    }

    private func saveTitle() {
        guard let id = editingTitleID else { return }
        let title = titleDraft
        showingTitleEditor = false
        Task { await model.setTitle(id, title: title) }
    }

    static func feedback() { if let url = URL(string: "https://github.com/GodD6366/DeskFuse/issues/new") { NSWorkspace.shared.open(url) } }

    static func title(_ entry: HistoryEntry) -> String {
        let custom = entry.title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !custom.isEmpty { return String(custom.prefix(120)) }
        return HistoryPresentation.title(entry)
    }

    static func detailTitle(_ entry: HistoryEntry) -> String {
        let custom = entry.title.trimmingCharacters(in: .whitespacesAndNewlines)
        return custom.isEmpty ? HistoryPresentation.title(entry) : custom
    }
}
