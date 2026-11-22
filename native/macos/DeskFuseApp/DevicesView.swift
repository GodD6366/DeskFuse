import AppKit
import DeskFuseCore
import DeskFuseAppSupport
import SwiftUI

struct DevicesView: View {
    @ObservedObject var model: DevicesModel
    @State private var forgetting: TrustedPeer?
    @State private var clearingTransfer: IncomingTransfer?
    @State private var showingMouseProfiles = false
    var body: some View {
        VStack(spacing: 0) {
          ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                Text("设备与配对").font(.title2.weight(.semibold))
                HStack(alignment: .top, spacing: 16) {
                    MouseHardwareView(
                        model: model.mouseHardware,
                        profiles: model.mouseProfilesModel,
                        inputReady: model.inputCanDeliverMouseIntent
                    )
                    MouseProfilesEntry(model: model.mouseProfilesModel, showing: $showingMouseProfiles)
                        .frame(width: 280)
                }
                Picker("网络接口", selection: Binding(get: { model.selectedNetworkInterface }, set: { model.selectNetworkInterface($0) })) {
                    Text("自动选择").tag("")
                    ForEach(model.networkInterfaces) { interface in Text(interface.title).tag(interface.name) }
                    if !model.selectedNetworkInterface.isEmpty, !model.networkInterfaces.contains(where: { $0.name == model.selectedNetworkInterface }) {
                        Text("\(model.selectedNetworkInterface)（当前不可用）").tag(model.selectedNetworkInterface)
                    }
                }.disabled(model.busy || model.hasAttempt || model.hasMainAttempt)
                if !model.identityReady {
                    ProgressView("正在读取本机身份…")
                    if model.error != nil { Button("重新读取身份") { Task { await model.start() } }.disabled(model.busy) }
                } else {
                    if model.hasAttempt {
                        HStack {
                            Text(model.status).font(.headline)
                            Spacer()
                            Button(model.localTrustCommitted ? "结束配对窗口" : "取消配对") { Task { await model.stopPairing() } }
                        }
                        if let error = model.error {
                            Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.orange).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                        }
                        if let port = model.port {
                            Text("等待端口：\(String(port))").textSelection(.enabled)
                            Text("在另一台 Mac 发现设备并请求配对，也可输入本机局域网 IP 和这个端口。关闭本窗口会停止等待。")
                                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        }
                        if model.localTrustCommitted {
                            Text("已与“\(model.peerName)”配对。")
                                .foregroundStyle(.secondary)
                        }
                    } else {
                        Button("等待另一台 Mac 配对") { Task { await model.beginAccepting() } }.disabled(model.busy || model.hasMainAttempt)
                        Divider()
                        HStack(alignment: .firstTextBaseline, spacing: 12) {
                            TextField("对端 IP 或主机名", text: $model.host).textFieldStyle(.roundedBorder)
                            TextField("端口", text: $model.remotePort).textFieldStyle(.roundedBorder).frame(width: 100)
                            Button("连接配对") { Task { await model.beginConnecting() } }.disabled(model.busy || model.hasMainAttempt)
                        }
                    }
                    HStack {
                        if model.discovering { Button("停止发现") { model.stopDiscovery() } }
                        else { Button("发现局域网设备") { Task { await model.startDiscovery() } } }
                        if model.discovering { ProgressView().controlSize(.small) }
                    }
                    ForEach(model.discoveredDevices) { device in
                        HStack {
                            Text(device.name)
                            Spacer()
                            Button(device.purpose == .pairing ? "请求配对" : "连接") { Task { await model.connectDiscovered(device) } }
                                .disabled(model.busy || model.hasAttempt || model.hasMainAttempt)
                        }
                    }
                    if let error = model.discoveryError { Text(error).font(.callout).foregroundStyle(.orange) }
                    Divider()
                    Text("已保存设备").font(.headline)
                    Picker("手动连接传输", selection: $model.mainTransport) {
                        Text("自动（优先 QUIC）").tag(MainTransportMode.automatic)
                        Text("TCP").tag(MainTransportMode.tcp)
                        Text("QUIC").tag(MainTransportMode.quic)
                    }.disabled(model.hasMainAttempt || model.busy)
                    Toggle("网络中断后自动恢复连接", isOn: Binding(get: { model.automaticReconnect }, set: { model.setAutomaticReconnect($0) }))
                    if let message = model.recoveryMessage { Text(message).font(.callout).foregroundStyle(.secondary) }
                    if model.peers.isEmpty { Text("还没有已保存的配对。").foregroundStyle(.secondary) }
                    if let connection = model.mainSnapshot {
                        HStack {
                            Label(model.mainStatus, systemImage: model.mainActive ? "checkmark.shield" : "network")
                                .font(.headline)
                            Spacer()
                            if model.hasMainAttempt { Button("断开连接") { model.disconnectMain() } }
                            else if model.reconnecting { Button("停止恢复") { model.disconnectMain() } }
                            else if model.canReconnect { Button("重新连接") { Task { await model.reconnectMain() } } }
                        }
                        Text(model.peers.first(where: { $0.deviceID == connection.peer })?.name ?? "Mac").font(.callout)
                        if !model.workflowSyncStatus.isEmpty { Text(model.workflowSyncStatus).font(.callout).foregroundStyle(.secondary) }
                        RemoteWorkflowSection(model: model)
                        if let port = connection.listeningPort {
                            Text("等待连接端口：\(String(port))").textSelection(.enabled)
                            Text("在对端发现设备并连接，也可手动输入本机局域网 IP 和这个端口。")
                                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    if let error = model.mainError {
                        Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.orange).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    }
                    if !model.inputLocalDisplays.isEmpty {
                        Picker("本机跨屏起点显示器", selection: $model.inputLocalDisplayID) {
                            ForEach(model.inputLocalDisplays, id: \.id) { display in Text(display.name).tag(display.id) }
                        }.disabled(model.hasMainAttempt)
                    }
                    if model.inputAvailable {
                        GroupBox("键鼠控制") {
                            VStack(alignment: .leading, spacing: 12) {
                                Toggle("允许这次连接控制本机", isOn: Binding(get: { model.inputReceiving }, set: { model.setInputReceiving($0) }))
                                    .disabled(model.inputControlling)
                                if !model.inputRemoteDisplays.isEmpty {
                                    Picker("对端显示器", selection: $model.inputRemoteDisplayID) {
                                        ForEach(model.inputRemoteDisplays, id: \.id) { display in Text(display.name).tag(display.id) }
                                    }.disabled(model.inputControlling)
                                }
                                HStack {
                                    Picker("对端在本机的", selection: $model.remoteScreenSide) {
                                        Text("左侧").tag(ScreenSide.left); Text("右侧").tag(ScreenSide.right)
                                        Text("上方").tag(ScreenSide.above); Text("下方").tag(ScreenSide.below)
                                    }.disabled(model.inputControlling || model.usesArbitraryScreenLayout)
                                    Toggle("自动跨屏", isOn: Binding(get: { model.screenCrossing }, set: { model.setScreenCrossing($0) })).disabled(model.inputReceiving)
                                    Button("排列显示器…") { model.showScreenLayout() }
                                        .disabled(model.inputControlling || model.inputReceiving)
                                }
                                if model.usesArbitraryScreenLayout {
                                    Text("自动跨屏使用已保存的显示器排列。").font(.caption).foregroundStyle(.secondary)
                                }
                                HStack {
                                    if model.inputControlling { Button("返回本机") { model.endInputControl() } }
                                    else { Button("开始控制对端") { Task { await model.beginInputControl() } }.disabled(model.inputReceiving || model.inputRemoteDisplays.isEmpty) }
                                    Button("辅助功能权限") { DevicesModel.openInputPermissions() }
                                    Button("输入监控权限") { DevicesModel.openInputPermissions(monitoring: true) }
                                }
                                Text("先在对端开启“允许这次连接控制本机”，再在本机开始控制。按 Control+Option+Command+Esc 返回本机。")
                                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                                if !model.inputStatus.isEmpty { Text(model.inputStatus).font(.callout).foregroundStyle(.secondary) }
                            }.padding(8).frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    if let error = model.inputError {
                        Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.orange).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    }
                    if model.audioAvailable {
                        GroupBox("虚拟麦克风") {
                            VStack(alignment: .leading, spacing: 10) {
                                if let state = model.audioSnapshot {
                                    Toggle("允许这次连接发送本机麦克风", isOn: Binding(
                                        get: { state.captureAllowed }, set: { model.setAudioCaptureAllowed($0) }))
                                    Toggle("允许这次连接接收对端麦克风", isOn: Binding(
                                        get: { state.receivingAllowed }, set: { model.setAudioReceivingAllowed($0) }))
                                    Text("发送许可也允许对端请求本机采集。接收需要本机已安装并配置 v2 音频驱动与 broker。")
                                        .font(.caption).foregroundStyle(.secondary)
                                    HStack {
                                        Picker("本机输入", selection: $model.audioDeviceUID) {
                                            Text("系统默认").tag("")
                                            ForEach(model.audioDevices) { device in Text(device.name).tag(device.uid) }
                                        }.onChange(of: model.audioDeviceUID) { _, _ in model.selectAudioInput() }
                                        Button("刷新设备") { model.refreshAudioDevices() }
                                        Button("麦克风权限") { Task { await model.requestMicrophonePermission() } }
                                    }
                                    HStack {
                                        if state.capture == nil {
                                            Button("发送麦克风") { Task { await model.requestAudio(.capture) } }.disabled(!state.captureAllowed)
                                        } else { Button("停止发送") { model.stopAudio(.capture) } }
                                        if state.playback == nil {
                                            Button("接收对端麦克风") { Task { await model.requestAudio(.playback) } }.disabled(!state.receivingAllowed)
                                        } else { Button("停止接收") { model.stopAudio(.playback) } }
                                        Toggle("发送静音", isOn: Binding(get: { state.muted }, set: { value in
                                            Task { await model.setAudioMuted(value) }
                                        })).disabled(state.capture == nil)
                                    }
                                    Text("发送：\(audioPhase(state.capture)) · 接收：\(audioPhase(state.playback))")
                                        .font(.callout).foregroundStyle(.secondary)
                                    if let error = state.error { Text(error).foregroundStyle(.orange).textSelection(.enabled) }
                                } else { Text("正在准备音频会话…").foregroundStyle(.secondary) }
                                if let error = model.audioError { Text(error).foregroundStyle(.orange).textSelection(.enabled) }
                            }.padding(8).frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    if model.filesAvailable {
                        GroupBox("文件与文件夹") {
                            VStack(alignment: .leading, spacing: 12) {
                                Toggle("允许这次连接接收文件", isOn: Binding(get: { model.receiveFiles }, set: { model.setFileReceiving($0) }))
                                Button("发送文件或文件夹…") { Task { await model.chooseFiles() } }.disabled(model.transferBusy)
                                ForEach(model.outgoingFiles, id: \.transferID) { manifest in
                                    HStack {
                                        Text(manifest.entries.filter { !$0.path.contains("/") }.map(\.path).joined(separator: "、")).lineLimit(1)
                                        Spacer()
                                        Button("重新发送") { Task { await model.announceFiles(manifest) } }.disabled(model.transferBusy)
                                        Button("移除快照") { Task { await model.removeSourceFiles(manifest) } }.disabled(model.transferBusy)
                                    }
                                }
                                ForEach(model.transferItems) { item in
                                    VStack(alignment: .leading, spacing: 6) {
                                        Text(item.title).lineLimit(2)
                                        if let progress = item.progress {
                                            ProgressView(value: Double(progress.receivedBytes), total: max(1, Double(progress.totalBytes)))
                                            Text("\(ByteCountFormatter.string(fromByteCount: Int64(progress.receivedBytes), countStyle: .file)) / \(ByteCountFormatter.string(fromByteCount: Int64(progress.totalBytes), countStyle: .file))").font(.caption).foregroundStyle(.secondary)
                                        }
                                        HStack {
                                            if item.active { Button("取消下载") { model.cancelFiles(item) } }
                                            else if item.progress?.phase == .verified { Button("复制文件") { Task { await model.copyFiles(item) } }.disabled(model.transferBusy) }
                                            else { Button(item.progress == nil ? "下载" : "继续下载") { Task { await model.downloadFiles(item) } }.disabled(!model.receiveFiles || model.transferBusy) }
                                        }
                                        Button("清理下载…") { clearingTransfer = item }.disabled(item.active || model.transferBusy)
                                        if let failure = item.failure { Text(failure).font(.callout).foregroundStyle(.secondary) }
                                    }
                                }
                                if !model.transferStatus.isEmpty { Text(model.transferStatus).font(.callout).foregroundStyle(.secondary) }
                                if let error = model.transferError { Text(error).foregroundStyle(.orange) }
                            }.padding(8).frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    if model.clipboardAvailable {
                        GroupBox("剪贴板") {
                            VStack(alignment: .leading, spacing: 12) {
                                Toggle("允许这次连接接收剪贴板", isOn: Binding(get: { model.receiveClipboard }, set: { enabled in Task { await model.setClipboardReceiving(enabled) } }))
                                Toggle("自动同步文字和图片", isOn: Binding(get: { model.automaticClipboardSync }, set: { enabled in Task { await model.setAutomaticClipboardSync(enabled) } }))
                                HStack {
                                    Button("发送当前剪贴板") { Task { await model.sendCurrentClipboard() } }.disabled(model.clipboardBusy)
                                    if model.clipboardBusy { ProgressView().controlSize(.small) }
                                }
                                Text("可手动发送文字、图片或富文本。开启自动同步后，新收到的内容会下载并复制；期间本机有新复制时保留本机内容。")
                                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                                ForEach(model.clipboardItems, id: \.offerID) { item in
                                    HStack(alignment: .top, spacing: 12) {
                                        VStack(alignment: .leading, spacing: 4) {
                                            Text(item.title).lineLimit(2)
                                            if !item.locallyAvailable {
                                                Text(item.expired ? "保留期已到，请对端重新发送" : item.requiresBulk ? "通过大对象通道下载" : "尚未下载")
                                                    .font(.caption).foregroundStyle(.secondary)
                                            }
                                        }.frame(maxWidth: .infinity, alignment: .leading)
                                        if item.locallyAvailable { Button("复制") { Task { await model.copyClipboard(item) } }.disabled(model.clipboardBusy) }
                                        else { Button("下载") { Task { await model.prepareClipboard(item) } }.disabled(model.clipboardBusy || !model.receiveClipboard || item.expired) }
                                    }
                                }
                                if !model.clipboardStatus.isEmpty { Text(model.clipboardStatus).font(.callout).foregroundStyle(.secondary) }
                            }.padding(8).frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    if let error = model.clipboardError {
                        Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.orange).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    }
                    if !model.peers.isEmpty, !model.hasMainAttempt {
                        HStack {
                            TextField("对端 IP 或主机名", text: $model.mainHost).textFieldStyle(.roundedBorder)
                            TextField("等待连接端口", text: $model.mainRemotePort).textFieldStyle(.roundedBorder).frame(width: 140)
                        }
                    }
                    ForEach(model.peers, id: \.deviceID) { peer in
                      VStack(alignment: .leading, spacing: 12) {
                        HStack(alignment: .top, spacing: 12) {
                            Image(systemName: "desktopcomputer").foregroundStyle(.secondary)
                            Text(peer.name).font(.callout)
                            Spacer()
                            Button("解除配对…") { forgetting = peer }.disabled(model.busy)
                        }
                        HStack(spacing: 12) {
                            Button("等待这台设备连接") { Task { await model.beginMainWaiting(for: peer) } }
                            Button("连接这台设备") { Task { await model.beginMainConnecting(to: peer) } }
                        }.disabled(model.busy || model.hasMainAttempt)
                      }.padding(.vertical, 6)
                    }
                }
                if model.busy { ProgressView().controlSize(.small) }
                if let error = model.error, !model.hasAttempt {
                    Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.orange).textSelection(.enabled)
                }
            }.padding(20).frame(maxWidth: .infinity, alignment: .leading)
          }
          Divider()
          HStack(spacing: 16) {
                    Spacer()
                    Button("复制诊断") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(model.diagnostics(), forType: .string)
                    }
                    Button("反馈问题", systemImage: "bubble.left") { HistoryView.feedback() }
          }.buttonStyle(.plain).font(.callout).padding(.horizontal, 20).padding(.vertical, 12)
        }.background(Color(nsColor: .windowBackgroundColor)).frame(minWidth: 640, minHeight: 500)
        .task { await model.start() }
        .sheet(isPresented: $showingMouseProfiles) {
            MouseProfilesView(model: model.mouseProfilesModel)
        }
        .alert("配对请求", isPresented: Binding(get: { model.pairingRequest != nil }, set: { _ in }), presenting: model.pairingRequest) { request in
            Button("允许") { model.approvePairing(request) }
            Button("拒绝", role: .cancel) { model.rejectPairing(request) }
        } message: { request in
            Text("“\(request.name)”请求与这台 Mac 配对。")
        }
        .confirmationDialog("清理这次下载的本地文件？", isPresented: Binding(get: { clearingTransfer != nil }, set: { if !$0 { clearingTransfer = nil } }), titleVisibility: .visible) {
            if let item = clearingTransfer { Button("清理下载", role: .destructive) { Task { await model.removeReceivedFiles(item); clearingTransfer = nil } } }
            Button("取消", role: .cancel) { clearingTransfer = nil }
        } message: { Text("将删除已下载的文件和下载进度。仍被本机剪贴板引用时无法清理，请先复制其他内容。") }
        .confirmationDialog("解除本机与这台设备的配对？", isPresented: Binding(get: { forgetting != nil }, set: { if !$0 { forgetting = nil } }), titleVisibility: .visible) {
            if let peer = forgetting { Button("解除配对", role: .destructive) { Task { await model.forget(peer); forgetting = nil } } }
            Button("取消", role: .cancel) { forgetting = nil }
        } message: { Text("本机将移除信任记录。之后需要重新发起请求并在对端允许；对端的记录需在对端单独解除。") }
    }

    private func audioPhase(_ phase: AudioSessionPhase?) -> String {
        switch phase {
        case .none: "未开启"
        case .negotiating: "正在协商"
        case .active: "运行中"
        case .draining: "正在停止"
        case .closed: "已停止"
        }
    }
}

private struct RemoteWorkflowSection: View {
    @ObservedObject var model: DevicesModel

    var body: some View {
        if model.remoteWorkflowAvailable {
            GroupBox("远端工作流") { content }
        }
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 10) {
            Toggle("允许这台设备触发本机工作流", isOn: Binding(
                get: { model.remoteWorkflowEnabled },
                set: { enabled in Task { await model.setRemoteWorkflowEnabled(enabled) } }
            )).disabled(model.remoteWorkflowBusy)
            hint("远端请求使用本机当前剪贴板作为输入；本机需先在工作流自动化里启用自动规则。")
            if model.remoteWorkflowEnabled {
                hint("已授权本机 \(model.remoteWorkflowLocalRules.count) 条“远端授权”规则，仅限当前连接；断开后自动撤销。")
            }
            if !model.remoteWorkflowLocalResultFiles.isEmpty {
                HStack {
                    Button("把本机结果文件发给对端") {
                        Task { await model.shareRemoteWorkflowResultFiles() }
                    }
                    Text("不会自动上传。").font(.callout).foregroundStyle(.secondary)
                }
            }
            if model.remoteWorkflowRules.isEmpty {
                hint("对端尚未授权任何规则。需要先在对端打开同类开关，再由本机触发。")
            } else {
                HStack {
                    Picker("对端规则", selection: $model.remoteWorkflowRuleID) {
                        ForEach(model.remoteWorkflowRules, id: \.id) { rule in
                            Text(rule.name).tag(rule.id)
                        }
                    }
                    Button("触发") { Task { await model.triggerRemoteWorkflow() } }
                        .disabled(model.remoteWorkflowBusy || model.remoteWorkflowRuleID.isEmpty)
                    Button("取消") { model.cancelRemoteWorkflow() }
                }
            }
            if let result = model.remoteWorkflowResult {
                Text(Self.describe(result))
                    .font(.callout).textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                if result.files.contains(where: { $0.availableLocally }) {
                    hint("结果文件仍在对端，没有自动传输；可在对端用文件传输发送。")
                }
            }
            if !model.remoteWorkflowStatus.isEmpty {
                hint(model.remoteWorkflowStatus)
            }
        }.padding(8).frame(maxWidth: .infinity, alignment: .leading)
    }

    private func hint(_ value: String) -> some View {
        Text(value)
            .font(.callout)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private static func describe(_ result: WorkflowRemoteResult) -> String {
        let outcome: String
        switch result.outcome {
        case let .completed(count):
            outcome = "已完成 \(count) 个动作"
        case let .cancelled(index):
            outcome = index.map { "已取消（第 \($0 + 1) 个动作）" } ?? "已取消"
        case let .failed(index, message):
            outcome = (index.map { "第 \($0 + 1) 个动作失败" } ?? "执行失败") + "：\(message)"
        }
        var lines = ["远端结果：\(outcome)"]
        if let text = result.text, !text.isEmpty {
            lines.append(String(text.prefix(2_000)))
            if result.truncated {
                lines.append("（文字已截断：完整 \(result.textByteCount) 字节，摘要 \(result.textDigest ?? "-")）")
            }
        } else if result.textByteCount > 0 {
            lines.append("文字未随回包发送：\(result.textByteCount) 字节，摘要 \(result.textDigest ?? "-")。")
        }
        if !result.files.isEmpty {
            let bytes = result.files.reduce(UInt64(0)) { $0 + $1.byteCount }
            lines.append("结果文件 \(result.files.count) 个，共 \(bytes) 字节。")
        }
        return lines.joined(separator: "\n")
    }
}

@MainActor
final class DevicesWindowController: NSWindowController, NSWindowDelegate {
    let model: DevicesModel
    var didClose: (() -> Void)?
    init(model: DevicesModel) {
        self.model = model
        let window = NSWindow(contentViewController: NSHostingController(rootView: DevicesView(model: model)))
        window.title = "DeskFuse Native Dev · 设备与配对"
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        window.setContentSize(NSSize(width: 720, height: 700)); window.minSize = NSSize(width: 640, height: 500)
        window.isReleasedWhenClosed = false; window.center()
        super.init(window: window); window.delegate = self
    }
    required init?(coder: NSCoder) { fatalError("Programmatic window") }
    func present() { showWindow(nil); window?.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true) }
    func windowWillClose(_ notification: Notification) { model.cancelFromWindow(); didClose?() }
}
