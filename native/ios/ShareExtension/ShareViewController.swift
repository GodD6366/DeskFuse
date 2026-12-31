import SwiftUI
import UIKit

@objc(ShareViewController)
final class ShareViewController: UIViewController {
    override func viewDidLoad() {
        super.viewDidLoad()
        guard let context = extensionContext else { return }
        let host = UIHostingController(rootView: ShareSheet(context: context))
        addChild(host)
        host.view.frame = view.bounds
        host.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(host.view)
        host.didMove(toParent: self)
    }
}

private enum Destination {
    case authorized(QuickShare)
    case pasted(MobileLink)

    var desktop: MobileLink.Desktop {
        switch self {
        case .authorized(let session): session.desktop
        case .pasted(let link): link.desktop
        }
    }

    var address: String {
        switch self {
        case .authorized(let session): session.address
        case .pasted(let link): link.address
        }
    }
}

private struct ShareSheet: View {
    let context: NSExtensionContext
    @State private var selection: ShareImport?
    @State private var destination: Destination?
    @State private var loading: Progress?
    @State private var sending: Task<Void, Never>?
    @State private var errorMessage: String?
    @State private var receipt: String?
    @State private var finished = false

    private var needsWindows: Bool {
        if case .file(let file) = selection { return !file.isImage }
        return false
    }

    var body: some View {
        NavigationStack {
            Group {
                if let receipt {
                    VStack(spacing: 20) {
                        Image(systemName: "checkmark.circle.fill").font(.largeTitle).foregroundStyle(.tint)
                        Text(receipt).font(.headline).multilineTextAlignment(.center)
                        Button("完成", action: finish).buttonStyle(.borderedProminent).controlSize(.large)
                    }
                    .padding()
                } else if let selection {
                    Form {
                        Section("分享内容") { preview(selection) }
                        recipient
                        if let errorMessage {
                            Label(errorMessage, systemImage: "exclamationmark.triangle")
                        }
                    }
                    .safeAreaInset(edge: .bottom) {
                        if let destination {
                            if sending != nil {
                                ProgressView("正在发送…").padding()
                            } else if !needsWindows || destination.desktop == .windows {
                                Button { send(selection, to: destination) } label: {
                                    Label("发送到 \(destination.desktop.rawValue)", systemImage: "arrow.up")
                                        .font(.headline).frame(maxWidth: .infinity, minHeight: 32)
                                }
                                .buttonStyle(.borderedProminent).buttonBorderShape(.capsule)
                                .controlSize(.large).padding().background(.bar)
                            }
                        }
                    }
                } else if let errorMessage {
                    ContentUnavailableView("无法分享", systemImage: "exclamationmark.triangle",
                                           description: Text(errorMessage))
                } else {
                    ProgressView("正在读取分享内容…")
                }
            }
            .navigationTitle("DeskFuse 快传")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if receipt == nil {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("取消", action: finish)
                    }
                }
            }
        }
        .privacySensitive()
        .task { await prepare() }
        .onDisappear { cleanUp() }
    }

    @ViewBuilder
    private func preview(_ item: ShareImport) -> some View {
        switch item {
        case .text(let draft):
            if case .text(let text) = draft.content {
                Text(verbatim: String(text.prefix(512))).lineLimit(6)
                Text("将发送全文，共 \(text.count) 字符").font(.caption).foregroundStyle(.secondary)
            }
        case .file(let file):
            HStack(spacing: 12) {
                if let thumbnail = file.thumbnail {
                    Image(decorative: thumbnail, scale: 1).resizable().scaledToFit()
                        .frame(width: 84, height: 84).clipShape(.rect(cornerRadius: 12))
                } else {
                    Image(systemName: "doc").font(.title2).foregroundStyle(.tint)
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: file.name).lineLimit(3).truncationMode(.middle)
                    Text(ByteCountFormatter.string(fromByteCount: Int64(file.length), countStyle: .file))
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }

    private var recipient: some View {
        Section {
            if let destination {
                if case .authorized(let session) = destination {
                    Label(session.name, systemImage: "desktopcomputer").lineLimit(1)
                }
                Text("\(destination.desktop.rawValue) · \(destination.address)").monospacedDigit()
                Button("更换电脑") {
                    self.destination = nil
                    errorMessage = nil
                }
            } else {
                Text("请粘贴电脑上的快传链接，或先在 DeskFuse 快传页点「用于系统分享」，再从原应用分享。")
                PasteButton(payloadType: String.self) { strings in
                    guard strings.count == 1, let text = strings.first, let link = try? MobileLink(text) else {
                        errorMessage = QuickShareError.invalidCode.errorDescription
                        return
                    }
                    destination = .pasted(link)
                    errorMessage = nil
                }
            }
        } header: {
            Text("接收电脑")
        } footer: {
            if destination?.desktop == .mac && needsWindows {
                Text("Mac 快传只接收照片、文字和链接。普通文件请发送到 Windows。")
            } else if destination?.desktop == .mac {
                Text("内容会加入 Mac 剪贴板历史，可能同步到其他已配对电脑。")
            }
            Text("请核对电脑地址。快传使用未加密的 HTTP，仅在可信局域网使用，勿发送敏感内容。")
        }
        .disabled(sending != nil)
    }

    private func prepare() async {
        guard selection == nil, receipt == nil, !finished else { return }
        destination = SharedDestination.load().map(Destination.authorized)
        defer { loading = nil }
        do {
            let item = try await ShareImport.load(from: context) { loading = $0 }
            guard !Task.isCancelled, !finished else { return }
            selection = item
        } catch ShareImport.ImportError.singleItem {
            errorMessage = "一次只能分享一段文字、一个链接、一张照片或一个文件。"
        } catch ShareImport.ImportError.emptyText {
            errorMessage = "没有可以发送的文字。"
        } catch {
            errorMessage = (error as? QuickShareError)?.errorDescription ?? "读取失败，请重新选择内容。"
        }
    }

    private func send(_ item: ShareImport, to target: Destination) {
        guard sending == nil, !finished, receipt == nil else { return }
        errorMessage = nil
        sending = Task {
            defer { sending = nil }
            do {
                let session: QuickShare
                switch target {
                case .authorized(let selected):
                    // Never switch destinations behind the user's confirmation.
                    guard let active = SharedDestination.load(), active.address == selected.address,
                          active.desktop == selected.desktop, active.credential == selected.credential else {
                        destination = nil
                        errorMessage = "系统分享授权已结束或电脑已切换，请重新授权或粘贴快传链接。"
                        return
                    }
                    session = active
                case .pasted(let link):
                    session = try await QuickShare.outgoing(link)
                }
                try Task.checkCancellation()
                let result: String
                switch item {
                case .text(let draft):
                    result = try await session.send(draft)
                case .file(let file):
                    result = try await session.sendFile(at: file.url, name: file.name, id: file.id)
                    file.discard()
                }
                try Task.checkCancellation()
                receipt = result
                selection = nil
            } catch {
                guard !Task.isCancelled else { return }
                if (error as? QuickShareError) == .expired { destination = nil }
                errorMessage = (error as? QuickShareError)?.errorDescription ?? "发送未完成，请先检查电脑是否已收到。"
            }
        }
    }

    private func cleanUp() {
        loading?.cancel()
        sending?.cancel()
        if case .file(let file) = selection { file.discard() }
    }

    private func finish() {
        guard !finished else { return }
        finished = true
        cleanUp()
        if receipt != nil {
            context.completeRequest(returningItems: nil, completionHandler: nil)
        } else {
            context.cancelRequest(withError: CocoaError(.userCancelled))
        }
    }
}
