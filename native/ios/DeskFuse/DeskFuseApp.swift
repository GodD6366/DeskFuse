import SwiftUI
import AVFoundation
import UIKit
import VisionKit

@main
struct DeskFuseApp: App {
    var body: some Scene {
        WindowGroup { DeskFuseHome() }
    }
}

struct ConnectionView: View {
    @Environment(\.scenePhase) private var phase
    @State private var session: QuickShare?
    @State private var incoming: SharedContent?
    @State private var pending: MobileLink?
    @State private var showCamera = false
    @State private var connecting = false
    @State private var errorMessage: String?

    var body: some View {
        Group {
            if let session {
                TransferView(session: session, incoming: $incoming, disconnect: disconnect)
            } else {
                welcome
            }
        }
        .privacySensitive()
        .overlay {
            if phase != .active {
                ZStack {
                    Color(uiColor: .systemBackground).ignoresSafeArea()
                    Label("DeskFuse", systemImage: "lock.fill").font(.title2.bold())
                }
            }
        }
        .onChange(of: phase) { _, value in
            if value == .background {
                showCamera = false
                pending = nil
                connecting = false
            }
        }
        .onDisappear {
            pending = nil
            connecting = false
        }
    }

    private var welcome: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    Image(systemName: "macbook.and.iphone")
                        .font(.largeTitle).foregroundStyle(.tint)
                        .padding(20).background(.tint.opacity(0.1), in: .rect(cornerRadius: 20))
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 8) {
                        Text("与电脑互传").font(.largeTitle.bold())
                        Text("传照片和文字，也能取回电脑上分享的内容。")
                            .foregroundStyle(.secondary)
                    }
                    VStack(alignment: .leading, spacing: 16) {
                        Label("让两台设备接入同一个可信局域网。", systemImage: "wifi")
                        Label("在电脑端打开「局域网传输」，开启手机扫码快传。", systemImage: "desktopcomputer")
                        Label("退到后台超过两分钟，回来后需要重新扫码。", systemImage: "clock")
                    }
                    .labelStyle(.titleAndIcon)
                    .fixedSize(horizontal: false, vertical: true)

                    if let pending {
                        confirmation(pending)
                    } else {
                        Button { Task { await requestCamera() } } label: {
                            Label("扫描电脑二维码", systemImage: "qrcode.viewfinder")
                                .frame(maxWidth: .infinity, minHeight: 32)
                        }
                        .buttonStyle(.borderedProminent).controlSize(.large)
                        HStack {
                            Text("已复制快传链接？").foregroundStyle(.secondary)
                            Spacer()
                            PasteButton(payloadType: String.self) { values in
                                accept(values.first)
                            }
                        }
                    }
                    if let errorMessage {
                        Label(errorMessage, systemImage: "exclamationmark.triangle")
                            .foregroundStyle(.secondary)
                        Button("打开系统设置") {
                            if let url = URL(string: UIApplication.openSettingsURLString) {
                                UIApplication.shared.open(url)
                            }
                        }
                    }
                }
                .padding(24)
                .frame(maxWidth: 540, alignment: .leading)
                .frame(maxWidth: .infinity)
            }
            .navigationTitle("DeskFuse")
            .navigationBarTitleDisplayMode(.inline)
            .sheet(isPresented: $showCamera) {
                NavigationStack {
                    QRScanner { value in
                        showCamera = false
                        accept(value)
                    }
                    .navigationTitle("扫描快传二维码")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("取消") { showCamera = false }
                        }
                    }
                }
            }
        }
        .task(id: connecting) {
            guard connecting, let pending else { return }
            do {
                let (peer, content) = try await QuickShare.connect(pending)
                try Task.checkCancellation()
                SharedDestination.clear()
                self.pending = nil
                incoming = content
                session = peer
            } catch {
                guard !Task.isCancelled else { return }
                if (error as? QuickShareError) == .expired { self.pending = nil }
                errorMessage = message(for: error)
            }
            connecting = false
        }
    }

    private func confirmation(_ link: MobileLink) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("\(link.desktop.rawValue) · \(link.address)").font(.headline).monospacedDigit()
            Text("请核对电脑地址。快传使用未加密的 HTTP，只在可信网络使用，勿发送密码或验证码。")
            Text(link.desktop == .mac
                ? "可访问这台 Mac 的剪贴板历史。发送的内容可能同步到其他已配对电脑。"
                : "连接时接收 Windows 当前分享的一项，最大 64 MiB。二维码自生成起 15 分钟有效。")
                .foregroundStyle(.secondary)
            if connecting {
                ProgressView("正在连接…")
            } else {
                Button {
                    errorMessage = nil
                    connecting = true
                } label: {
                    Text(link.desktop == .mac ? "连接 Mac" : "连接并接收").frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent).controlSize(.large)
            }
            Button("取消", role: .cancel) {
                connecting = false
                pending = nil
                errorMessage = nil
            }
            .frame(minHeight: 44)
        }
        .padding().background(.regularMaterial, in: .rect(cornerRadius: 18))
    }

    private func requestCamera() async {
        guard DataScannerViewController.isSupported,
              await AVCaptureDevice.requestAccess(for: .video), DataScannerViewController.isAvailable else {
            accept(nil)
            return
        }
        errorMessage = nil
        showCamera = true
    }

    private func accept(_ code: String?) {
        guard let code else {
            errorMessage = "相机不可用。请检查相机权限，或粘贴电脑上的快传链接。"
            return
        }
        do {
            pending = try MobileLink(code)
            errorMessage = nil
        } catch {
            errorMessage = message(for: error)
        }
    }

    private func disconnect() {
        SharedDestination.clear()
        incoming = nil
        session = nil
        errorMessage = nil
    }
}

private struct QRScanner: UIViewControllerRepresentable {
    let finish: (String?) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(finish: finish) }

    func makeUIViewController(context: Context) -> DataScannerViewController {
        let scanner = DataScannerViewController(recognizedDataTypes: [.barcode(symbologies: [.qr])],
                                                recognizesMultipleItems: false, isHighlightingEnabled: true)
        scanner.delegate = context.coordinator
        Task { @MainActor in
            do { try scanner.startScanning() } catch { scanner.delegate = nil; finish(nil) }
        }
        return scanner
    }

    func updateUIViewController(_ controller: DataScannerViewController, context: Context) {}

    static func dismantleUIViewController(_ scanner: DataScannerViewController, coordinator: Coordinator) {
        scanner.stopScanning()
        scanner.delegate = nil
    }

    @MainActor
    final class Coordinator: NSObject, DataScannerViewControllerDelegate {
        let finish: (String?) -> Void

        init(finish: @escaping (String?) -> Void) { self.finish = finish }

        func dataScanner(_ scanner: DataScannerViewController, didAdd addedItems: [RecognizedItem],
                         allItems: [RecognizedItem]) {
            for case .barcode(let code) in addedItems {
                guard let value = code.payloadStringValue else { continue }
                scanner.delegate = nil
                scanner.stopScanning()
                finish(value)
                return
            }
        }

        func dataScanner(_ scanner: DataScannerViewController,
                         becameUnavailableWithError error: DataScannerViewController.ScanningUnavailable) {
            scanner.delegate = nil
            finish(nil)
        }
    }
}

/// Never surface a system error containing a request URL or an access token.
func message(for error: Error) -> String {
    (error as? QuickShareError)?.errorDescription ?? "操作未完成，请重试。"
}
