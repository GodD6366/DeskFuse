import AppKit
import DeskFuseAppSupport
import DeskFuseCore
import SwiftUI

struct HistoryView: View {
    @ObservedObject var runtime: AppRuntime
    @StateObject var model: HistoryModel
    @FocusState private var searchFocused: Bool

    init(runtime: AppRuntime, model: HistoryModel) {
        self.runtime = runtime
        _model = StateObject(wrappedValue: model)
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
        .onAppear { searchFocused = true }
        .onDisappear { model.releaseViews() }
    }

    private var historyList: some View {
        VStack(spacing: 12) {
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
                                Text(HistoryPresentation.title(entry)).font(.system(size: 14)).lineLimit(3)
                                Spacer(minLength: 4)
                                if entry.favorite { Image(systemName: "star.fill").foregroundStyle(.secondary).accessibilityLabel("已收藏") }
                            }
                            if entry.availability != .local {
                                Text(HistoryPresentation.availability(entry.availability)).font(.caption).foregroundStyle(.secondary)
                            }
                        }.padding(.vertical, 6).tag(entry.id)
                    }
                }.listStyle(.inset).disabled(model.loading)
                if model.rows.isEmpty && !model.loading {
                    ContentUnavailableView {
                        Label(model.query.isEmpty ? (model.favorites ? "还没有收藏" : "还没有历史记录") : "没有找到相关内容", systemImage: "doc.text.magnifyingglass")
                    } description: {
                        Text(model.query.isEmpty ? "复制一些文字或图片，再点击“记录当前剪贴板”。" : "试试其他关键词，或清除搜索。")
                    } actions: {
                        if !model.query.isEmpty { Button("清除搜索") { model.query = "" } }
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
                    Button("复制", systemImage: "doc.on.doc") { Task { await model.copy() } }
                        .buttonStyle(.borderedProminent).keyboardShortcut("c", modifiers: [.command, .shift])
                        .disabled(entry.availability != .local)
                }.disabled(model.actionBusy || model.loading)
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

    static func feedback() { if let url = URL(string: "https://github.com/GodD6366/DeskFuse/issues/new") { NSWorkspace.shared.open(url) } }
}
