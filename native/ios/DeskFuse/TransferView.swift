import SwiftUI

struct TransferView: View {
    let session: QuickShare
    @Binding var incoming: SharedContent?
    let disconnect: () -> Void
    @State private var composing = false
    @State private var receipt: String?
    @State private var refreshID = UUID()

    var body: some View {
        NavigationStack {
            Group {
                switch session.desktop {
                case .mac:
                    MacHistory(session: session, refreshID: refreshID)
                case .windows:
                    WindowsInbox(session: session, incoming: $incoming, refreshID: refreshID)
                }
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("断开", action: disconnect)
                }
                ToolbarItem(placement: .principal) {
                    VStack(spacing: 2) {
                        Text(session.name).font(.headline).lineLimit(1)
                        Text(session.address).font(.caption).monospacedDigit().foregroundStyle(.secondary)
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("刷新", systemImage: "arrow.clockwise") { refreshID = UUID() }
                }
            }
            .safeAreaInset(edge: .bottom) {
                VStack(spacing: 12) {
                    if let receipt {
                        Label(receipt, systemImage: "checkmark.circle.fill")
                            .font(.subheadline).multilineTextAlignment(.center)
                    }
                    Button {
                        receipt = nil
                        composing = true
                    } label: {
                        Label("发送到 \(session.desktop.rawValue)", systemImage: "arrow.up")
                            .font(.headline).frame(maxWidth: .infinity, minHeight: 30)
                    }
                    .buttonStyle(.borderedProminent).buttonBorderShape(.capsule).controlSize(.large)
                    ShareDestinationButton(session: session)
                }
                .frame(maxWidth: 420).padding()
                .frame(maxWidth: .infinity).background(.bar)
            }
            .sheet(isPresented: $composing) {
                SendView(session: session) { result in
                    composing = false
                    receipt = result
                    if session.desktop == .mac { refreshID = UUID() }
                }
            }
        }
    }
}

private struct ShareDestinationButton: View {
    let session: QuickShare
    @State private var expires: Date?
    @State private var confirming = false
    @State private var failed = false

    var body: some View {
        Button {
            if expires != nil {
                SharedDestination.clear()
                expires = nil
            } else {
                confirming = true
            }
        } label: {
            HStack {
                Label(expires == nil ? "用于系统分享" : "关闭系统分享", systemImage: "square.and.arrow.up")
                if let expires { Text(expires, style: .timer).monospacedDigit().fixedSize() }
            }
            .font(.subheadline).frame(minHeight: 44)
        }
        .alert("在其他 App 中发送到这台电脑？", isPresented: $confirming) {
            Button("允许两分钟") {
                expires = SharedDestination.enable(session)
                failed = expires == nil
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("快传凭据将通过本机钥匙串临时提供给 DeskFuse 分享扩展。在相册、Safari 或「文件」中点分享，选择 DeskFuse 并确认发送。")
        }
        .alert("未能共享快传凭据", isPresented: $failed) {
            Button("知道了", role: .cancel) {}
        } message: {
            Text("可在系统分享菜单中选择 DeskFuse，直接粘贴电脑端的快传链接。")
        }
        .task(id: expires) {
            guard let deadline = expires else { return }
            do { try await Task.sleep(for: .seconds(max(0, deadline.timeIntervalSinceNow))) } catch { return }
            guard deadline == expires, !Task.isCancelled else { return }
            SharedDestination.clear()
            expires = nil
        }
    }
}

private struct WindowsInbox: View {
    let session: QuickShare
    @Binding var incoming: SharedContent?
    let refreshID: UUID
    @State private var loadedID: UUID?
    @State private var errorMessage: String?

    var body: some View {
        VStack {
            if let errorMessage {
                Label(errorMessage, systemImage: "exclamationmark.triangle")
                    .font(.subheadline).padding()
            }
            if loadedID != nil && loadedID != refreshID {
                ProgressView("正在接收…").frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let incoming {
                ReceivedContentView(content: incoming).id(loadedID)
            } else {
                ContentUnavailableView("还没有收到内容", systemImage: "tray",
                    description: Text("在 Windows 上分享一段文字或一个文件，再点右上角刷新。"))
            }
        }
        .task(id: refreshID) {
            // The connection handshake already fetched the first Windows item.
            guard loadedID != nil else { loadedID = refreshID; return }
            guard loadedID != refreshID else { return }
            errorMessage = nil
            do {
                let received = try await session.receiveWindows()
                try Task.checkCancellation()
                incoming = received
            } catch {
                guard !Task.isCancelled else { return }
                errorMessage = message(for: error)
            }
            loadedID = refreshID
        }
    }
}

private struct MacHistory: View {
    let session: QuickShare
    let refreshID: UUID
    @State private var query = ""
    @State private var list: String?
    @State private var rows: [HistoryRow] = []
    @State private var nextOffset: Int?
    @State private var pageRequest: UUID? = UUID()
    @State private var errorMessage: String?

    var body: some View {
        List {
            if !session.lists.isEmpty {
                Picker("列表", selection: $list) {
                    Text("全部").tag(String?.none)
                    ForEach(session.lists) { item in Text(item.name).tag(Optional(item.id)) }
                }
            }
            Section("Mac 剪贴板") {
                ForEach(rows) { row in
                    NavigationLink {
                        HistoryDetail(session: session, row: row)
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: row.hasImage ? "photo" : "text.alignleft")
                                .foregroundStyle(.tint).frame(width: 26)
                            VStack(alignment: .leading, spacing: 4) {
                                Text(row.title.isEmpty ? row.preview : row.title).lineLimit(2)
                                Text(Date(timeIntervalSince1970: Double(row.copiedAtMs) / 1000),
                                     format: .dateTime.month().day().hour().minute())
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                if pageRequest != nil {
                    ProgressView().frame(maxWidth: .infinity)
                } else if let errorMessage {
                    Text(errorMessage)
                    Button("重试") { pageRequest = UUID() }
                } else if rows.isEmpty {
                    ContentUnavailableView("暂无记录", systemImage: "doc.on.clipboard",
                        description: Text(query.isEmpty ? "在 Mac 上复制内容后刷新。" : "换个关键词试试。"))
                } else if nextOffset != nil {
                    Button("加载更多") { pageRequest = UUID() }
                }
            }
        }
        .searchable(text: $query, prompt: "搜索剪贴板")
        .onChange(of: query) { reset() }
        .onChange(of: list) { reset() }
        .onChange(of: refreshID) { reset() }
        .task(id: pageRequest) {
            guard let request = pageRequest else { return }
            let offset = nextOffset ?? 0
            do {
                if offset == 0 && !query.isEmpty { try await Task.sleep(for: .milliseconds(300)) }
                let page = try await session.history(query: query, list: list, offset: offset)
                guard !Task.isCancelled, pageRequest == request else { return }
                // New copies on the Mac can shift pages while the list is open.
                var seen = Set(rows.map(\.id))
                rows.append(contentsOf: page.items.filter { seen.insert($0.id).inserted })
                nextOffset = page.nextOffset.flatMap { $0 > offset ? $0 : nil }
                errorMessage = nil
            } catch {
                guard !Task.isCancelled, pageRequest == request else { return }
                errorMessage = message(for: error)
            }
            pageRequest = nil
        }
    }

    private func reset() {
        rows = []
        nextOffset = nil
        errorMessage = nil
        pageRequest = UUID()
    }
}

private struct HistoryDetail: View {
    let session: QuickShare
    let row: HistoryRow
    @State private var content: SharedContent?
    @State private var errorMessage: String?
    @State private var retryID = UUID()

    var body: some View {
        Group {
            if let content {
                ReceivedContentView(content: content)
            } else if let errorMessage {
                ContentUnavailableView {
                    Label("无法读取", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(errorMessage)
                } actions: {
                    Button("重试") { retryID = UUID() }
                }
            } else {
                ProgressView("正在读取…")
            }
        }
        .navigationTitle(row.hasImage ? "图片" : "文字")
        .task(id: retryID) {
            guard content == nil else { return }
            errorMessage = nil
            do {
                let item = try await session.read(row)
                try Task.checkCancellation()
                content = item
            } catch {
                if !Task.isCancelled { errorMessage = message(for: error) }
            }
        }
    }
}
