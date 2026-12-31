import SwiftUI

struct DesktopPage: View {
    @ObservedObject var controller: MobileController
    @Binding var tab: DeskTab

    var body: some View {
        NavigationStack {
            Group {
                if tab != .desktop {
                    Color.clear
                } else if !controller.connected {
                    ContentUnavailableView {
                        Label("还未连接电脑", systemImage: "display")
                    } description: {
                        Text(controller.notice ?? "连接已配对的电脑，选择要查看的屏幕。")
                    } actions: {
                        Button("选择电脑") { tab = .devices }.buttonStyle(.borderedProminent)
                    }
                } else if controller.phase != .ready {
                    ProgressView("正在释放遥控…")
                } else if let desktop = controller.desktop {
                    DisplayChooser(desktop: desktop, name: controller.name)
                } else {
                    ContentUnavailableView("电脑未提供远程桌面", systemImage: "display.trianglebadge.exclamationmark",
                        description: Text("请检查电脑上的 DeskFuse 版本和远程控制开关，再重新连接。"))
                }
            }
            .navigationTitle("远程桌面")
        }
    }
}

private struct DisplayChooser: View {
    @ObservedObject var desktop: MobileDesktop
    let name: String
    @State private var selection: RemoteDisplayInfo?
    @Environment(\.scenePhase) private var phase

    var body: some View {
        List {
            Section {
                if desktop.listing {
                    ProgressView("正在获取显示器…")
                }
                if let notice = desktop.notice {
                    Label(notice, systemImage: "exclamationmark.triangle")
                    Button("重新获取") { desktop.refresh() }
                }
                ForEach(desktop.displays) { display in
                    Button {
                        selection = display
                    } label: {
                        VStack(spacing: 12) {
                            if let preview = display.previewJPEG {
                                DisplayPreview(data: preview)
                            }
                            HStack {
                                Label(display.name, systemImage: "display").lineLimit(1)
                                Spacer()
                                if display.isMain { Text("主屏").font(.caption).foregroundStyle(.secondary) }
                                Text("\(display.pixelWidth) × \(display.pixelHeight)")
                                    .font(.caption).monospacedDigit().foregroundStyle(.secondary)
                            }
                        }
                        .padding(.vertical, 8)
                        .frame(maxWidth: .infinity, minHeight: 48)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(desktop.listing)
                }
            } header: {
                Text(name)
            } footer: {
                Text("点显示器进入只读桌面。电脑须开启远程控制，Mac 还需允许录屏。电脑允许输入后，可在画面中开启操作。")
            }
        }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("刷新", systemImage: "arrow.clockwise") { desktop.refresh() }
                    .disabled(desktop.listing)
            }
        }
        .task(id: phase) {
            if phase == .active, desktop.displays.isEmpty, selection == nil { desktop.refresh() }
        }
        .fullScreenCover(item: $selection) { display in
            DesktopViewer(desktop: desktop, display: display)
        }
        .privacySensitive()
        .overlay {
            if phase != .active { Color(uiColor: .systemBackground).ignoresSafeArea() }
        }
    }
}

private struct DisplayPreview: View {
    let data: Data
    @State private var preview: CGImage?

    var body: some View {
        ZStack {
            if let preview {
                Image(decorative: preview, scale: 1).resizable().scaledToFit()
                    .frame(maxHeight: 190).clipShape(.rect(cornerRadius: 10))
            } else {
                Image(systemName: "display").foregroundStyle(.secondary).frame(height: 80)
            }
        }
        .task(id: data) {
            let image = await AttachmentPreview.thumbnail(data, maxPixelSize: 640)
            if !Task.isCancelled { preview = image }
        }
    }
}

private struct DesktopViewer: View {
    @ObservedObject var desktop: MobileDesktop
    let display: RemoteDisplayInfo
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase
    @State private var showingGestures = false
    @State private var draft = ""
    @FocusState private var editing: Bool

    var body: some View {
        VStack(spacing: 0) {
            titleBar
            ZStack {
                DesktopCanvas(desktop: desktop)
                if let notice = desktop.notice {
                    ContentUnavailableView {
                        Label("无法显示桌面", systemImage: "display")
                    } description: {
                        Text(notice)
                    } actions: {
                        Button("重新连接") { desktop.start(display) }.buttonStyle(.borderedProminent)
                    }
                } else if !desktop.hasFrame {
                    ProgressView("正在接收画面…")
                        .padding().background(.regularMaterial, in: .rect(cornerRadius: 16))
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .clipped()
            if desktop.operating { inputBar }
        }
        .background(Color.black.ignoresSafeArea())
        .preferredColorScheme(.dark)
        .privacySensitive()
        .overlay { if phase != .active { Color.black.ignoresSafeArea() } }
        .onAppear { desktop.start(display) }
        .onDisappear { desktop.stop() }
        .onChange(of: phase) { _, value in
            if value != .active { dismiss() }
        }
        .onChange(of: desktop.operating) { _, enabled in
            if !enabled { editing = false; draft = "" }
        }
        .alert("桌面手势", isPresented: $showingGestures) {
            Button("知道了", role: .cancel) {}
        } message: {
            Text("双指捏合缩放，放大后单指平移。开启操作后，轻点为左键，双击打开，长按后拖动，双指轻点为右键，双指滑动滚动内容。")
        }
    }

    private var titleBar: some View {
        HStack(spacing: 8) {
            Button {
                desktop.setOperating(false)
                dismiss()
            } label: {
                Image(systemName: "xmark").frame(width: 44, height: 44).contentShape(Rectangle())
            }
            .accessibilityLabel("关闭桌面")
            Text(display.name).font(.headline).lineLimit(1)
            Spacer()
            if desktop.hasFrame {
                if desktop.inputPermitted {
                    Button(desktop.operating ? "停止操作" : "开启操作") {
                        desktop.setOperating(!desktop.operating)
                    }
                    .buttonStyle(.borderedProminent)
                } else {
                    Label("只读", systemImage: "eye").font(.caption)
                }
            }
            Menu {
                Picker("画质", selection: Binding(get: { desktop.quality }, set: desktop.updateQuality)) {
                    ForEach(RemoteQualityPreset.allCases.filter { $0 != .uhd || desktop.supports4K }) { quality in
                        Text(quality.title).tag(quality)
                    }
                }
                .disabled(!desktop.hasFrame)
                Button("手势说明", systemImage: "hand.draw") { showingGestures = true }
            } label: {
                Image(systemName: "ellipsis.circle").frame(width: 44, height: 44)
            }
            .accessibilityLabel("画质和手势")
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(.horizontal, 8)
        .foregroundStyle(.white)
    }

    private var inputBar: some View {
        HStack(spacing: 8) {
            if editing {
                Button("收起", systemImage: "keyboard.chevron.compact.down") { editing = false }
                    .labelStyle(.iconOnly)
            } else {
                Button("Esc") { desktop.key(53) }
                Button("Tab") { desktop.key(48) }
                Button("退格", systemImage: "delete.left") { desktop.key(51) }.labelStyle(.iconOnly)
                Button("回车", systemImage: "return") { desktop.key(36) }.labelStyle(.iconOnly)
            }
            TextField("输入文字", text: $draft)
                .textFieldStyle(.roundedBorder).focused($editing).autocorrectionDisabled()
                .textInputAutocapitalization(.never).submitLabel(.send)
                .onSubmit(commit)
            if editing || !draft.isEmpty {
                Button("发送文字", systemImage: "arrow.up.circle.fill", action: commit)
                    .labelStyle(.iconOnly).disabled(draft.isEmpty || draft.utf8.count > MobileDesktop.textLimit)
            }
        }
        .buttonStyle(.bordered)
        .padding(.horizontal, 10).padding(.vertical, 6)
        .overlay(alignment: .topTrailing) {
            if draft.utf8.count > MobileDesktop.textLimit {
                Text("内容过长，请分段发送").font(.caption).padding(6).background(.regularMaterial).offset(y: -30)
            }
        }
    }

    private func commit() {
        guard desktop.operating, draft.utf8.count <= MobileDesktop.textLimit else { return }
        desktop.text(draft)
        draft = ""
    }
}
