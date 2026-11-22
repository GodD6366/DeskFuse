import AppKit
import DeskFuseCore
import DeskFuseAppSupport
import SwiftUI

struct DevicesView: View {
    @ObservedObject var model: DevicesModel
    @State private var forgetting: TrustedPeer?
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
                        if !model.selectedNetworkInterface.isEmpty,
                           !model.networkInterfaces.contains(where: { $0.name == model.selectedNetworkInterface }) {
                            Text("\(model.selectedNetworkInterface)（当前不可用）").tag(model.selectedNetworkInterface)
                        }
                    }.disabled(model.busy || model.hasAttempt || model.hasMainAttempt)
                    pairingSection
                    if let error = model.connectionError {
                        Label(error, systemImage: "exclamationmark.triangle")
                            .foregroundStyle(.orange).textSelection(.enabled)
                    }
                    savedDevices
                    if let message = model.connectionPreferencesError {
                        Label(message, systemImage: "externaldrive.badge.exclamationmark")
                            .foregroundStyle(.orange)
                    }
                    inputSection
                    if let error = model.inputError {
                        Label(error, systemImage: "exclamationmark.triangle")
                            .foregroundStyle(.orange).textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if let error = model.error, !model.hasAttempt {
                        Label(error, systemImage: "exclamationmark.triangle")
                            .foregroundStyle(.orange).textSelection(.enabled)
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
        }
        .background(Color(nsColor: .windowBackgroundColor)).frame(minWidth: 640, minHeight: 500)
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
        .confirmationDialog("解除本机与这台设备的配对？", isPresented: Binding(get: { forgetting != nil }, set: { if !$0 { forgetting = nil } }), titleVisibility: .visible) {
            if let peer = forgetting {
                Button("解除配对", role: .destructive) {
                    Task { await model.forget(peer); forgetting = nil }
                }
            }
            Button("取消", role: .cancel) { forgetting = nil }
        } message: {
            Text("本机将移除信任记录。之后需要重新发起请求并在对端允许；对端的记录需在对端单独解除。")
        }
    }

    @ViewBuilder private var pairingSection: some View {
        if !model.identityReady {
            ProgressView("正在读取本机身份…")
            if model.error != nil {
                Button("重新读取身份") { Task { await model.start() } }.disabled(model.busy)
            }
        } else {
            if model.hasAttempt {
                HStack {
                    Text(model.status).font(.headline)
                    Spacer()
                    Button(model.localTrustCommitted ? "结束配对窗口" : "取消配对") {
                        Task { await model.stopPairing() }
                    }
                }
                if let error = model.error {
                    Label(error, systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.orange).textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let port = model.port {
                    Text("等待端口：\(String(port))").textSelection(.enabled)
                    Text("在另一台 Mac 发现设备并请求配对，也可输入本机局域网 IP 和这个端口。关闭本窗口会停止等待。")
                        .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                if model.localTrustCommitted {
                    Text("已与“\(model.peerName)”配对。").foregroundStyle(.secondary)
                }
            } else {
                Button("等待另一台 Mac 配对") { Task { await model.beginAccepting() } }
                    .disabled(model.busy || model.sessions.count >= NativePeerSessionPool.maximumSessions)
                Divider()
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    TextField("对端 IP 或主机名", text: $model.host).textFieldStyle(.roundedBorder)
                    TextField("端口", text: $model.remotePort).textFieldStyle(.roundedBorder).frame(width: 100)
                    Button("连接配对") { Task { await model.beginConnecting() } }
                        .disabled(model.busy || model.sessions.count >= NativePeerSessionPool.maximumSessions)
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
                    Button(device.purpose == .pairing ? "请求配对" : "连接") {
                        Task { await model.connectDiscovered(device) }
                    }.disabled(model.busy || model.hasAttempt)
                }
            }
            if let error = model.discoveryError {
                Text(error).font(.callout).foregroundStyle(.orange)
            }
        }
    }

    @ViewBuilder private var savedDevices: some View {
        Divider()
        HStack {
            Text("已保存设备").font(.headline)
            Spacer()
            Text("\(model.sessions.count)/\(NativePeerSessionPool.maximumSessions) 已管理")
                .font(.caption).foregroundStyle(.secondary)
        }
        Picker("手动连接传输", selection: Binding(get: { model.mainTransport }, set: { model.setMainTransport($0) })) {
            Text("自动（优先 QUIC）").tag(MainTransportMode.automatic)
            Text("TCP").tag(MainTransportMode.tcp)
            Text("QUIC").tag(MainTransportMode.quic)
        }.disabled(model.busy)
        Toggle("新连接默认网络中断后自动恢复", isOn: Binding(
            get: { model.automaticReconnect },
            set: { model.setAutomaticReconnect($0) }
        ))
        if model.peers.isEmpty {
            Text("还没有已保存的配对。").foregroundStyle(.secondary)
        }
        ForEach(model.peers, id: \.deviceID) { peer in
            if let session = model.session(for: peer) {
                PeerSessionCard(
                    model: model,
                    session: session,
                    onForget: { forgetting = peer }
                )
            } else {
                UnmanagedPeerRow(model: model, peer: peer, onForget: { forgetting = peer })
            }
        }
    }

    @ViewBuilder private var inputSection: some View {
        Divider()
        Text("键鼠与跨屏").font(.headline)
        if !model.inputLocalDisplays.isEmpty {
            Picker("本机跨屏起点显示器", selection: $model.inputLocalDisplayID) {
                ForEach(model.inputLocalDisplays, id: \.id) { display in
                    Text(display.name).tag(display.id)
                }
            }.disabled(model.inputControlling)
        }
        GroupBox("键鼠控制") {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Toggle("自动跨屏", isOn: Binding(
                        get: { model.screenCrossing },
                        set: { model.setScreenCrossing($0) }
                    )).disabled(model.inputControlling || model.receiveOwner != nil)
                    Button("排列显示器…") { model.showScreenLayout() }
                        .disabled(model.inputControlling || model.receiveOwner != nil)
                }
                if model.usesArbitraryScreenLayout {
                    Text("自动跨屏使用已保存的多设备显示器排列。未连接设备标为不可用，不会路由。")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if let owner = model.controlSession {
                    HStack {
                        Text("正在控制：\(owner.peer.name)").font(.callout)
                        Spacer()
                        Button("返回本机") { model.endInputControl() }
                    }
                } else if let owner = model.receiveOwner {
                    HStack {
                        Text("正在接收 \(owner.peer.name) 的键鼠").font(.callout)
                        Spacer()
                        Button("停止接收") { model.setInputReceiving(false, peer: owner.peer) }
                    }
                } else {
                    Text("同一时间，本机只会控制一台设备，或接收一台设备的键鼠。")
                        .font(.caption).foregroundStyle(.secondary)
                }
                HStack {
                    Button("辅助功能权限") { DevicesModel.openInputPermissions() }
                    Button("输入监控权限") { DevicesModel.openInputPermissions(monitoring: true) }
                }
                if !model.inputStatus.isEmpty {
                    Text(model.inputStatus).font(.callout).foregroundStyle(.secondary)
                }
                Text("自动跨屏只在松开按键时进入另一台设备。释放旧设备并等 HID helper 恢复后，才会申请新设备；失败或超时就停在本机。")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }.padding(8).frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

private struct UnmanagedPeerRow: View {
    @ObservedObject var model: DevicesModel
    let peer: TrustedPeer
    let onForget: () -> Void
    @State private var host = ""
    @State private var port = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: "desktopcomputer").foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 2) {
                    Text(peer.name).font(.callout)
                    Text("未建立会话").font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button("解除配对…", action: onForget).disabled(model.busy)
            }
            HStack(spacing: 8) {
                TextField("对端 IP 或主机名", text: $host).textFieldStyle(.roundedBorder)
                TextField("等待连接端口", text: $port).textFieldStyle(.roundedBorder).frame(width: 140)
                if model.hasRememberedConnection(peer) {
                    Button("使用上次连接") { Task { await model.reconnectRemembered(peer) } }
                }
                Button("等待这台设备连接") { Task { await model.waitForConnection(to: peer) } }
                Button("连接这台设备") { Task { await model.connect(peer, host: host, port: port) } }
            }.disabled(model.busy || model.sessions.count >= NativePeerSessionPool.maximumSessions)
        }.padding(.vertical, 8)
    }
}

private struct PeerSessionCard: View {
    @ObservedObject var model: DevicesModel
    @ObservedObject var session: DevicesPeerSession
    let onForget: () -> Void
    @State private var host = ""
    @State private var port = ""
    @State private var clearingTransfer: IncomingTransfer?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            header
            if !session.mainActive { manualConnect }
            VStack(alignment: .leading, spacing: 6) {
                Toggle("网络中断后自动恢复", isOn: Binding(
                    get: { session.automaticReconnect },
                    set: { session.setAutomaticReconnect($0) }
                ))
                Toggle("启动时恢复这台设备的连接", isOn: Binding(
                    get: { session.restoreOnLaunch },
                    set: { session.setRestoreOnLaunch($0) }
                )).disabled(!session.canRememberConnection)
                Text("只恢复已配对设备的网络连接。键鼠、音频、剪贴板和文件接收仍需重新开启。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if let error = session.mainError {
                Label(error, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange).textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !session.workflowSyncStatus.isEmpty {
                Text(session.workflowSyncStatus).font(.callout).foregroundStyle(.secondary)
            }
            RemoteWorkflowSection(session: session)
            if session.clipboardAvailable { clipboardSection }
            if session.filesAvailable { fileSection }
            if session.audioAvailable { audioSection }
            if session.inputAvailable { inputSection }
            if let error = session.clipboardError {
                Label(error, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange).textSelection(.enabled)
            }
        }
        .padding(.vertical, 10)
        .contentShape(Rectangle())
        .onTapGesture { model.focus(session) }
        .confirmationDialog("清理这台设备的下载文件？", isPresented: Binding(
            get: { clearingTransfer != nil },
            set: { if !$0 { clearingTransfer = nil } }
        ), titleVisibility: .visible) {
            if let item = clearingTransfer {
                Button("清理下载", role: .destructive) {
                    Task { await session.removeReceivedFiles(item); clearingTransfer = nil }
                }
            }
            Button("取消", role: .cancel) { clearingTransfer = nil }
        } message: {
            Text("将删除从这台设备下载的文件和进度。仍被本机剪贴板引用时无法清理，请先复制其他内容。")
        }
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "desktopcomputer").foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 4) {
                Text(session.peer.name).font(.callout.weight(.medium))
                Label(session.mainStatus, systemImage: session.mainActive ? "checkmark.shield" : "network")
                    .font(.callout)
                if let snapshot = session.mainSnapshot {
                    Text("\(snapshot.transport.rawValue.uppercased()) · \(snapshot.phase.rawValue)")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if let message = session.recoveryMessage {
                    Text(message).font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer()
            VStack(alignment: .trailing, spacing: 6) {
                if session.hasMainAttempt { Button("断开连接") { session.disconnect() } }
                else if session.reconnecting { Button("停止恢复") { session.disconnect() } }
                else if session.canReconnect { Button("重新连接") { Task { await session.reconnect() } } }
                Button("解除配对…", action: onForget).disabled(model.busy)
            }
        }
    }

    private var manualConnect: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                TextField("对端 IP 或主机名", text: $host).textFieldStyle(.roundedBorder)
                TextField("等待连接端口", text: $port).textFieldStyle(.roundedBorder).frame(width: 140)
            }
            HStack {
                Button("等待这台设备连接") { Task { await model.waitForConnection(to: session.peer) } }
                Button("连接这台设备") { Task { await model.connect(session.peer, host: host, port: port) } }
            }
            if let value = session.port {
                Text("等待连接端口：\(String(value))").textSelection(.enabled)
            }
        }.disabled(session.busy)
    }

    private var inputSection: some View {
        GroupBox("键鼠控制") {
            VStack(alignment: .leading, spacing: 10) {
                Toggle("允许这台设备控制本机", isOn: Binding(
                    get: { model.receiveOwner === session && session.inputReceiving },
                    set: { value in model.setInputReceiving(value, peer: session.peer) }
                )).disabled(model.controlSession != nil)
                if !session.inputRemoteDisplays.isEmpty {
                    Picker("对端显示器", selection: $session.inputRemoteDisplayID) {
                        ForEach(session.inputRemoteDisplays, id: \.id) { display in
                            Text(display.name).tag(display.id)
                        }
                    }.disabled(model.controlSession != nil)
                }
                HStack {
                    Picker("对端在本机的", selection: $session.remoteScreenSide) {
                        Text("左侧").tag(ScreenSide.left)
                        Text("右侧").tag(ScreenSide.right)
                        Text("上方").tag(ScreenSide.above)
                        Text("下方").tag(ScreenSide.below)
                    }.disabled(model.controlSession != nil || model.usesArbitraryScreenLayout)
                    if model.controlSession === session {
                        Button("返回本机") { model.endInputControl() }
                    } else {
                        Button("开始控制 \(session.peer.name)") {
                            Task { await model.beginInputControl(peer: session.peer) }
                        }.disabled(model.inputControlling || model.receiveOwner != nil
                            || session.inputRemoteDisplays.isEmpty)
                    }
                }
                Text("先在对端开启“允许这台设备控制本机”，再在本机开始控制。按 Control+Option+Command+Esc 返回本机。")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                if let error = session.inputError {
                    Text(error).font(.caption).foregroundStyle(.orange)
                }
            }.padding(8).frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var audioSection: some View {
        GroupBox("虚拟麦克风") {
            VStack(alignment: .leading, spacing: 10) {
                if let state = session.audioSnapshot {
                    Toggle("允许这台设备发送本机麦克风", isOn: Binding(
                        get: { state.captureAllowed },
                        set: { session.setAudioCaptureAllowed($0) }
                    ))
                    Toggle("允许本机接收这台设备的麦克风", isOn: Binding(
                        get: { state.receivingAllowed },
                        set: { session.setAudioReceivingAllowed($0) }
                    ))
                    Text("发送许可也允许对端请求本机采集。本机虚拟麦克风同时只由一台设备接收。")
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
                            Button("发送麦克风") { Task { await session.requestAudio(.capture) } }
                                .disabled(!state.captureAllowed)
                        } else { Button("停止发送") { session.stopAudio(.capture) } }
                        if state.playback == nil {
                            Button("接收对端麦克风") { Task { await session.requestAudio(.playback) } }
                                .disabled(!state.receivingAllowed)
                        } else { Button("停止接收") { session.stopAudio(.playback) } }
                        Toggle("发送静音", isOn: Binding(
                            get: { state.muted },
                            set: { value in Task { await session.setAudioMuted(value) } }
                        )).disabled(state.capture == nil)
                    }
                    Text("发送：\(audioPhase(state.capture)) · 接收：\(audioPhase(state.playback))")
                        .font(.caption).foregroundStyle(.secondary)
                    if let error = state.error {
                        Text(error).foregroundStyle(.orange).textSelection(.enabled)
                    }
                } else {
                    Text("正在准备音频会话…").foregroundStyle(.secondary)
                    if let error = session.audioError {
                        Text(error).foregroundStyle(.orange).textSelection(.enabled)
                    }
                }
            }.padding(8).frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var fileSection: some View {
        GroupBox("文件与文件夹") {
            VStack(alignment: .leading, spacing: 10) {
                Toggle("允许这台设备发送文件", isOn: Binding(
                    get: { session.receiveFiles },
                    set: { session.setFileReceiving($0) }
                ))
                Button("发送文件或文件夹…") { Task { await session.chooseFiles() } }
                    .disabled(session.transferBusy)
                ForEach(session.outgoingFiles, id: \.transferID) { manifest in
                    HStack {
                        Text(manifest.entries.filter { !$0.path.contains("/") }.map(\.path).joined(separator: "、"))
                            .lineLimit(1)
                        Spacer()
                        Button("重新发送") { Task { await session.announceFiles(manifest) } }
                            .disabled(session.transferBusy)
                        Button("移除快照") { Task { await session.removeSourceFiles(manifest) } }
                            .disabled(session.transferBusy)
                    }
                }
                ForEach(session.transferItems) { item in
                    VStack(alignment: .leading, spacing: 6) {
                        Text(item.title).lineLimit(2)
                        if let progress = item.progress {
                            ProgressView(
                                value: Double(progress.receivedBytes),
                                total: max(1, Double(progress.totalBytes))
                            )
                            Text("\(ByteCountFormatter.string(fromByteCount: Int64(progress.receivedBytes), countStyle: .file)) / \(ByteCountFormatter.string(fromByteCount: Int64(progress.totalBytes), countStyle: .file))")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        HStack {
                            if item.active {
                                Button("取消下载") { session.cancelFiles(item) }
                            } else if item.progress?.phase == .verified {
                                Button("复制文件") { Task { await session.copyFiles(item) } }
                                    .disabled(session.transferBusy)
                            } else {
                                Button(item.progress == nil ? "下载" : "继续下载") {
                                    Task { await session.downloadFiles(item) }
                                }.disabled(!session.receiveFiles || session.transferBusy)
                            }
                            Button("清理下载…") { clearingTransfer = item }
                                .disabled(item.active || session.transferBusy)
                        }
                        if let failure = item.failure {
                            Text(failure).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                if !session.transferStatus.isEmpty {
                    Text(session.transferStatus).font(.caption).foregroundStyle(.secondary)
                }
                if let error = session.transferError {
                    Text(error).foregroundStyle(.orange)
                }
            }.padding(8).frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var clipboardSection: some View {
        GroupBox("剪贴板") {
            VStack(alignment: .leading, spacing: 10) {
                Toggle("允许这台设备发送剪贴板", isOn: Binding(
                    get: { session.receiveClipboard },
                    set: { enabled in Task { await session.setClipboardReceiving(enabled) } }
                ))
                Toggle("自动同步文字和图片", isOn: Binding(
                    get: { session.automaticClipboardSync },
                    set: { enabled in Task { await session.setAutomaticClipboardSync(enabled) } }
                ))
                HStack {
                    Button("发送当前剪贴板") { Task { await session.sendCurrentClipboard() } }
                        .disabled(session.clipboardBusy)
                    if session.clipboardBusy { ProgressView().controlSize(.small) }
                }
                Text("每台设备单独保存接收许可。自动同步期间本机有新复制时保留本机内容。")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                ForEach(session.clipboardItems, id: \.offerID) { item in
                    HStack(alignment: .top, spacing: 12) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(item.title).lineLimit(2)
                            if !item.locallyAvailable {
                                Text(item.expired ? "保留期已到，请对端重新发送"
                                     : item.requiresBulk ? "通过大对象通道下载" : "尚未下载")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }.frame(maxWidth: .infinity, alignment: .leading)
                        if item.locallyAvailable {
                            Button("复制") { Task { await session.copyClipboard(item) } }
                                .disabled(session.clipboardBusy)
                        } else {
                            Button("下载") { Task { await session.prepareClipboard(item) } }
                                .disabled(session.clipboardBusy || !session.receiveClipboard || item.expired)
                        }
                    }
                }
                if !session.clipboardStatus.isEmpty {
                    Text(session.clipboardStatus).font(.caption).foregroundStyle(.secondary)
                }
            }.padding(8).frame(maxWidth: .infinity, alignment: .leading)
        }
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
    @ObservedObject var session: DevicesPeerSession

    var body: some View {
        if session.remoteWorkflowAvailable {
            GroupBox("远端工作流") { content }
        }
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 10) {
            Toggle("允许这台设备触发本机工作流", isOn: Binding(
                get: { session.remoteWorkflowEnabled },
                set: { enabled in Task { await session.setRemoteWorkflowEnabled(enabled) } }
            )).disabled(session.remoteWorkflowBusy)
            hint("远端请求使用本机当前剪贴板作为输入；本机需先在工作流自动化里启用自动规则。")
            if session.remoteWorkflowEnabled {
                hint("已授权本机 \(session.remoteWorkflowLocalRules.count) 条“远端授权”规则，仅限当前连接；断开后自动撤销。")
            }
            if !session.remoteWorkflowLocalResultFiles.isEmpty {
                HStack {
                    Button("把本机结果文件发给对端") {
                        Task { await session.shareRemoteWorkflowResultFiles() }
                    }
                    Text("不会自动上传。").font(.caption).foregroundStyle(.secondary)
                }
            }
            if session.remoteWorkflowRules.isEmpty {
                hint("对端尚未授权任何规则。需要先在对端打开同类开关，再由本机触发。")
            } else {
                HStack {
                    Picker("对端规则", selection: $session.remoteWorkflowRuleID) {
                        ForEach(session.remoteWorkflowRules, id: \.id) { rule in
                            Text(rule.name).tag(rule.id)
                        }
                    }
                    Button("触发") { Task { await session.triggerRemoteWorkflow() } }
                        .disabled(session.remoteWorkflowBusy || session.remoteWorkflowRuleID.isEmpty)
                    Button("取消") { session.cancelRemoteWorkflow() }
                }
            }
            if let result = session.remoteWorkflowResult {
                Text(Self.describe(result))
                    .font(.caption).textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                if result.files.contains(where: { $0.availableLocally }) {
                    hint("结果文件仍在对端，没有自动传输；可在对端用文件传输发送。")
                }
            }
            if !session.remoteWorkflowStatus.isEmpty {
                hint(session.remoteWorkflowStatus)
            }
        }.padding(8).frame(maxWidth: .infinity, alignment: .leading)
    }

    private func hint(_ value: String) -> some View {
        Text(value)
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private static func describe(_ result: WorkflowRemoteResult) -> String {
        let outcome: String
        switch result.outcome {
        case let .completed(count): outcome = "已完成 \(count) 个动作"
        case let .cancelled(index): outcome = index.map { "已取消（第 \($0 + 1) 个动作）" } ?? "已取消"
        case let .failed(index, message): outcome = (index.map { "第 \($0 + 1) 个动作失败" } ?? "执行失败") + "：\(message)"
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
        window.setContentSize(NSSize(width: 760, height: 760)); window.minSize = NSSize(width: 640, height: 500)
        window.isReleasedWhenClosed = false; window.center()
        super.init(window: window); window.delegate = self
    }
    required init?(coder: NSCoder) { fatalError("Programmatic window") }
    func present() { showWindow(nil); window?.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true) }
    func windowWillClose(_ notification: Notification) { model.cancelFromWindow(); didClose?() }
}
