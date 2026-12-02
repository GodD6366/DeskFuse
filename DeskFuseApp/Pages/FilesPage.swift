import AppKit
import DeskFuseAppSupport
import DeskFuseCore
import SwiftUI
import UniformTypeIdentifiers

struct FilesPageView: View {
    @ObservedObject var model: DevicesModel
    @ObservedObject var lanWeb: LanWebSharingModel
    let navigate: (NativePage) -> Void
    @State private var selectedPeerID: String?
    @State private var dropTargeted = false
    @State private var clearing: IncomingTransfer?
    @State private var addressCopied = false
    @State private var copyFeedbackTask: Task<Void, Never>?
    @State private var lanActionError: String?
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var onlinePeers: [TrustedPeer] {
        model.peers.filter { model.session(for: $0)?.mainActive == true }
    }

    private var selectedPeer: TrustedPeer? {
        if let selectedPeerID,
           let peer = model.peers.first(where: { $0.deviceID.fingerprint == selectedPeerID }) {
            return peer
        }
        return onlinePeers.first ?? model.peers.first
    }

    private var session: DevicesPeerSession? {
        guard let peer = selectedPeer else { return nil }
        return model.session(for: peer)
    }

    private var canSend: Bool {
        session?.filesAvailable == true && session?.transferBusy != true
    }

    private var totalTaskCount: Int {
        (session?.outgoingFiles.count ?? 0) + (session?.transferItems.count ?? 0) + lanWeb.tasks.count
    }

    private var hasAnyTasks: Bool {
        totalTaskCount > 0
    }

    var body: some View {
        if let session {
            ObservedFilePeer(session: session) { page }
        } else { page }
    }

    private var page: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: DFSpace.m) {
                if let runtime = model.runtime { TransferCacheNotice(runtime: runtime) }
                if let error = session?.transferError {
                    DFNotice(tone: .warning, title: "传输未完成", message: error,
                             actionTitle: "反馈问题", action: { DeskFuseSupport.feedback(error: error) })
                }
                if let lanNotice = lanActionError ?? lanWeb.error {
                    DFNotice(tone: .warning, title: "局域网传输", message: lanNotice)
                }

                transferHubCard
            }
            .frame(maxWidth: DFMetrics.focusMaxWidth, alignment: .leading)
            .frame(maxWidth: .infinity)
            .padding(.horizontal, DFMetrics.pageInset)
            .padding(.top, DFSpace.l)
            .padding(.bottom, DFMetrics.pageBottomInset)
        }
        .scrollIndicators(.never)
        .background(Color.clear)
        .onAppear { selectDefaultPeer() }
        .onChange(of: model.peers.count) { _, _ in selectDefaultPeer() }
        .onChange(of: lanWeb.liveAddress) { _, _ in addressCopied = false }
        .confirmationDialog("清理这条传输任务？", isPresented: Binding(
            get: { clearing != nil },
            set: { if !$0 { clearing = nil } }
        ), titleVisibility: .visible) {
            if let item = clearing {
                Button(item.progress == nil ? "移除记录" : "清理下载", role: .destructive) {
                    Task { await session?.removeReceivedFiles(item); clearing = nil }
                }
            }
            Button("取消", role: .cancel) { clearing = nil }
        } message: {
            Text(clearing?.progress?.savedToDownloads == true ? "只清理记录和缓存，下载文件夹中的文件会保留。" : clearing?.progress == nil ? "只移除任务记录，不影响对方的文件。" : "将删除从这台设备下载的文件和进度。仍被本机剪贴板引用时无法清理。")
        }
    }

    // MARK: - 统一传输中心卡片

    private var transferHubCard: some View {
        VStack(spacing: 0) {
            HStack(alignment: .top, spacing: 0) {
                sendColumn
                    .frame(maxWidth: .infinity, alignment: .topLeading)
                    .padding(DFMetrics.cardPadding)

                DFVerticalDivider()

                lanWebColumn
                    .frame(width: 348, alignment: .topLeading)
                    .padding(DFMetrics.cardPadding)
            }

            DFDivider()

            tasksSection
                .padding(DFMetrics.cardPadding)
        }
        .dfCard()
    }

    // MARK: - 左上：发送文件给 Mac

    private var sendColumn: some View {
        VStack(alignment: .leading, spacing: DFSpace.m) {
            HStack(spacing: DFSpace.s) {
                DFIcon(.send, size: 13)
                    .foregroundStyle(DFPalette.accent)
                Text("发送文件给 Mac")
                    .font(DFType.section)
                Spacer(minLength: DFSpace.xs)
                if onlinePeers.count > 1 {
                    DFMenuPicker(
                        accessibilityLabel: "发送到",
                        options: onlinePeers.map { ($0.deviceID.fingerprint, $0.name) },
                        selection: Binding(
                            get: { selectedPeer?.deviceID.fingerprint ?? "" },
                            set: { selectedPeerID = $0 }
                        ),
                        width: 164
                    )
                } else if let peer = selectedPeer, !onlinePeers.isEmpty {
                    HStack(spacing: 6) {
                        Circle()
                            .fill(DFPalette.success)
                            .frame(width: 6, height: 6)
                        Text(peer.name)
                            .font(DFType.detail.weight(.medium))
                            .lineLimit(1)
                    }
                    .padding(.horizontal, DFSpace.s)
                    .frame(height: DFMetrics.compactControlHeight)
                    .background(DFPalette.control(scheme),
                                in: RoundedRectangle(cornerRadius: DFRadius.badge, style: .continuous))
                } else {
                    Button("前往设备") { navigate(.devices) }
                        .buttonStyle(.df(.plain, compact: true))
                }
            }

            dropArea

            HStack(spacing: DFSpace.s) {
                if let status = session?.transferStatus, !status.isEmpty {
                    HStack(spacing: 4) {
                        DFIcon(.checkCircle, size: 12)
                        Text(status)
                            .lineLimit(1)
                    }
                    .font(DFType.caption)
                    .foregroundStyle(DFPalette.success)
                } else {
                    Text(onlinePeers.isEmpty
                         ? (model.peers.isEmpty ? "尚未配对其他 Mac" : "已配对电脑当前离线")
                         : "发送后修改原文件不影响已传内容")
                    .font(DFType.caption)
                    .dfSecondaryText()
                    .lineLimit(1)
                }
                Spacer(minLength: DFSpace.xs)
                Button("选择文件") {
                    Task { await session?.chooseFiles() }
                }
                .buttonStyle(.df(.primary, compact: true))
                .disabled(!canSend)
            }
        }
    }

    // MARK: - 右上：手机扫码传输

    private var lanWebColumn: some View {
        VStack(alignment: .leading, spacing: DFSpace.m) {
            HStack(spacing: DFSpace.s) {
                DFIcon(.qr, size: 13)
                    .foregroundStyle(lanWeb.liveAddress != nil ? DFPalette.accent : DFPalette.secondaryText(scheme))
                Text("手机扫码传输")
                    .font(DFType.section)
                if lanWeb.liveAddress != nil {
                    Circle()
                        .fill(DFPalette.success)
                        .frame(width: 6, height: 6)
                }
                Spacer(minLength: DFSpace.xs)
                if lanWeb.configuring {
                    ProgressView().controlSize(.small)
                }
                Toggle("", isOn: Binding(
                    get: { lanWeb.effectiveEnabled },
                    set: { lanWeb.setEnabled($0) }
                ))
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
                .disabled(lanWeb.configuring)
                .accessibilityLabel("允许局域网访问")
            }

            Group {
                if let address = lanWeb.liveAddress {
                    VStack(alignment: .leading, spacing: DFSpace.s) {
                        HStack(alignment: .center, spacing: DFSpace.m) {
                            if let qr = lanWeb.effectiveQRImage {
                                Image(nsImage: qr)
                                    .interpolation(.none)
                                    .resizable()
                                    .scaledToFit()
                                    .frame(width: 112, height: 112)
                                    .padding(6)
                                    .background(Color.white, in: RoundedRectangle(cornerRadius: DFRadius.control, style: .continuous))
                                    .overlay {
                                        RoundedRectangle(cornerRadius: DFRadius.control, style: .continuous)
                                            .strokeBorder(DFPalette.line(scheme), lineWidth: DFMetrics.hairline)
                                    }
                                    .accessibilityLabel("用手机相机扫描二维码打开局域网传输网页")
                            } else {
                                VStack(spacing: DFSpace.xs) {
                                    DFIcon(.qr, size: 32, lineWidth: 1.3).dfSecondaryText()
                                    Text("二维码不可用").font(DFType.caption).dfSecondaryText()
                                }
                                .frame(width: 124, height: 124)
                                .background(DFPalette.control(scheme), in: RoundedRectangle(cornerRadius: DFRadius.control, style: .continuous))
                            }

                            VStack(alignment: .leading, spacing: DFSpace.s) {
                                Text("扫码互传照片与文字")
                                    .font(DFType.detail)
                                    .dfSecondaryText()

                                if lanWeb.addresses.count > 1 {
                                    DFMenuPicker(
                                        accessibilityLabel: "访问地址",
                                        options: lanWeb.addresses.map { (value: $0, title: $0) },
                                        selection: $lanWeb.selectedAddress,
                                        width: 184
                                    )
                                } else {
                                    Text(address)
                                        .font(DFType.monoStrong)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                        .padding(.horizontal, DFSpace.s)
                                        .padding(.vertical, DFSpace.xs)
                                        .background(DFPalette.control(scheme), in: RoundedRectangle(cornerRadius: DFRadius.badge, style: .continuous))
                                }

                                HStack(spacing: DFSpace.xs) {
                                    Button {
                                        if let entry = lanWeb.entryAddress { copyLanAddress(entry) }
                                    } label: {
                                        HStack(spacing: 4) {
                                            DFIcon(addressCopied ? .check : .copy, size: 12)
                                            Text(addressCopied ? "已复制" : "复制")
                                        }
                                        .contentTransition(.opacity)
                                        .animation(reduceMotion ? nil : DFMotion.snappy, value: addressCopied)
                                    }
                                    .buttonStyle(.df(.secondary, compact: true))
                                    .disabled(lanWeb.configuring || lanWeb.entryAddress == nil)

                                    Button {
                                        if let entry = lanWeb.entryAddress { openLanAddress(entry) }
                                    } label: {
                                        HStack(spacing: 4) {
                                            DFIcon(.external, size: 12)
                                            Text("打开")
                                        }
                                    }
                                    .buttonStyle(.df(.secondary, compact: true))
                                    .disabled(lanWeb.configuring || lanWeb.entryAddress == nil)

                                    Button {
                                        lanActionError = nil
                                        addressCopied = false
                                        copyFeedbackTask?.cancel()
                                        Task { await lanWeb.regenerateQRCode() }
                                    } label: {
                                        DFIcon(.refreshCw, size: 13)
                                            .frame(width: DFMetrics.compactControlHeight, height: DFMetrics.compactControlHeight)
                                            .background(DFPalette.control(scheme), in: RoundedRectangle(cornerRadius: DFRadius.control, style: .continuous))
                                            .overlay {
                                                RoundedRectangle(cornerRadius: DFRadius.control, style: .continuous)
                                                    .strokeBorder(DFPalette.line(scheme).opacity(0.65), lineWidth: DFMetrics.hairline)
                                            }
                                            .contentShape(RoundedRectangle(cornerRadius: DFRadius.control, style: .continuous))
                                    }
                                    .buttonStyle(.dfPressScale)
                                    .accessibilityLabel("重新生成二维码")
                                    .disabled(!lanWeb.canRegenerateQRCode)
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    .frame(maxWidth: .infinity, minHeight: 164, alignment: .center)
                    .transition(reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: 0.985)))
                } else {
                    VStack(spacing: DFSpace.s) {
                        ZStack {
                            Circle()
                                .fill(DFPalette.control(scheme))
                                .frame(width: 44, height: 44)
                            DFIcon(.qr, size: 20, lineWidth: 1.4)
                                .dfSecondaryText()
                        }
                        Text(lanWeb.effectiveEnabled ? "等待局域网地址" : "扫码传输照片与文字")
                            .font(DFType.bodyMedium)
                        Text(lanWeb.effectiveEnabled
                             ? "服务监听成功后会在此显示二维码。"
                             : "开启后，同一局域网手机扫码即可互传。")
                        .font(DFType.caption)
                        .dfSecondaryText()
                        .multilineTextAlignment(.center)
                        if !lanWeb.effectiveEnabled {
                            Button("开启局域网访问") { lanWeb.setEnabled(true) }
                                .buttonStyle(.df(.secondary, compact: true))
                                .disabled(lanWeb.configuring)
                                .padding(.top, DFSpace.xxs)
                        }
                    }
                    .frame(maxWidth: .infinity, minHeight: 164, alignment: .center)
                    .transition(reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: 0.985)))
                }
            }

            Text("离开此页仍保持开启，重启后自动恢复。")
                .font(DFType.caption)
                .dfSecondaryText()
                .lineLimit(1)
        }
        .animation(reduceMotion ? .easeOut(duration: 0.16) : DFMotion.settle, value: lanWeb.effectiveEnabled)
        .animation(reduceMotion ? .easeOut(duration: 0.16) : DFMotion.settle, value: lanWeb.liveAddress == nil)
    }

    private func copyLanAddress(_ address: String) {
        let item = NSPasteboardItem()
        let concealed = NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")
        let transient = NSPasteboard.PasteboardType("org.nspasteboard.TransientType")
        guard item.setString(address, forType: .string), item.setData(Data([1]), forType: concealed),
              item.setData(Data([1]), forType: transient) else {
            lanActionError = "无法复制地址，请重试或直接扫码。"
            return
        }
        let board = NSPasteboard.general
        board.prepareForNewContents(with: .currentHostOnly)
        if board.writeObjects([item]) {
            lanActionError = nil
            addressCopied = true
            copyFeedbackTask?.cancel()
            copyFeedbackTask = Task { @MainActor in
                try? await Task.sleep(for: .seconds(2))
                guard !Task.isCancelled else { return }
                addressCopied = false
            }
        } else {
            lanActionError = "无法复制地址，请重试或直接扫码。"
        }
    }

    private func openLanAddress(_ address: String) {
        guard let url = URL(string: address), NSWorkspace.shared.open(url) else {
            lanActionError = "无法打开浏览器，请复制地址后手动访问。"
            return
        }
        lanActionError = nil
    }

    private var dropArea: some View {
        Button {
            if canSend {
                Task { await session?.chooseFiles() }
            } else {
                navigate(.devices)
            }
        } label: {
            VStack(spacing: DFSpace.s) {
                DFIcon(.tray, size: 32, lineWidth: 1.3)
                    .foregroundStyle(dropTargeted ? DFPalette.accent : DFPalette.secondaryText(scheme))
                    .scaleEffect(dropTargeted && !reduceMotion ? 1.08 : 1)
                Text(dropTargeted ? "松开即可发送" : "拖入文件或文件夹")
                    .font(DFType.section)
                    .foregroundStyle(.primary)
                Text(canSend
                     ? "点击或拖入 · 自动保存到对方下载文件夹"
                     : (model.peers.isEmpty
                        ? "请先在设备页添加并连接另一台 Mac"
                        : "当前选中的电脑离线或未开启文件传输"))
                    .font(DFType.detail)
                    .dfSecondaryText()
                    .multilineTextAlignment(.center)
            }
            .frame(maxWidth: .infinity, minHeight: 164)
            .padding(DFSpace.m)
            .background {
                RoundedRectangle(cornerRadius: DFRadius.card, style: .continuous)
                    .fill(dropTargeted ? DFPalette.accent.opacity(0.10) : DFPalette.control(scheme))
            }
            .overlay {
                RoundedRectangle(cornerRadius: DFRadius.card, style: .continuous)
                    .strokeBorder(
                        dropTargeted ? DFPalette.accent : DFPalette.line(scheme),
                        style: StrokeStyle(lineWidth: dropTargeted ? 1.5 : 1, dash: [6, 4])
                    )
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.dfPressScale)
        .scaleEffect(dropTargeted && !reduceMotion ? 1.012 : 1)
        .animation(reduceMotion ? nil : DFMotion.snappy, value: dropTargeted)
        .onDrop(of: [UTType.fileURL], isTargeted: $dropTargeted) { providers in
            guard canSend, let session else { return false }
            for provider in providers {
                _ = provider.loadObject(ofClass: URL.self) { url, _ in
                    guard let url else { return }
                    Task { @MainActor in
                        await session.shareFiles([url])
                    }
                }
            }
            return true
        }
    }

    // MARK: - 底部：统一传输任务

    private var tasksSection: some View {
        VStack(alignment: .leading, spacing: DFSpace.m) {
            HStack(spacing: DFSpace.s) {
                DFIcon(.arrowUpDown, size: 13)
                    .foregroundStyle(DFPalette.secondaryText(scheme))
                Text("传输任务")
                    .font(DFType.section)
                if totalTaskCount > 0 {
                    Text("\(totalTaskCount)")
                        .font(DFType.caption.weight(.medium))
                        .monospacedDigit()
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(DFPalette.control(scheme), in: Capsule())
                        .dfSecondaryText()
                }
                Spacer(minLength: DFSpace.s)
                Text("跨 Mac 复制文件时，粘贴即自动传输")
                    .font(DFType.caption)
                    .dfSecondaryText()
            }

            if hasAnyTasks {
                VStack(spacing: 0) {
                    if let session {
                        let outgoing = session.outgoingFiles
                        let incoming = session.transferItems
                        ForEach(Array(outgoing.enumerated()), id: \.element.transferID) { index, manifest in
                            if index > 0 { DFDivider() }
                            outgoingRow(manifest, session: session)
                        }
                        ForEach(Array(incoming.enumerated()), id: \.element.id) { index, item in
                            if index > 0 || !outgoing.isEmpty { DFDivider() }
                            incomingRow(item, session: session)
                        }
                    }
                    let macTaskCount = (session?.outgoingFiles.count ?? 0) + (session?.transferItems.count ?? 0)
                    ForEach(Array(lanWeb.tasks.enumerated()), id: \.element.id) { index, task in
                        if index > 0 || macTaskCount > 0 { DFDivider() }
                        lanUploadRow(task)
                    }
                }
            } else {
                HStack(spacing: DFSpace.m) {
                    ZStack {
                        RoundedRectangle(cornerRadius: DFRadius.control, style: .continuous)
                            .fill(DFPalette.control(scheme))
                        DFIcon(.arrowUpDown, size: 16, lineWidth: 1.5)
                            .dfSecondaryText()
                    }
                    .frame(width: 36, height: 36)

                    VStack(alignment: .leading, spacing: 2) {
                        Text("暂无传输任务")
                            .font(DFType.bodyMedium)
                        Text("拖入文件、在其他 Mac 复制文件或用手机扫码发送后，会显示在这里。")
                            .font(DFType.detail)
                            .dfSecondaryText()
                    }
                    Spacer(minLength: 0)
                }
                .padding(.vertical, DFSpace.xs)
            }
        }
    }

    private func lanUploadRow(_ task: LanWebUploadTask) -> some View {
        HStack(alignment: .top, spacing: DFSpace.m) {
            let tint = task.state == "error" ? DFPalette.warning : DFPalette.accent
            ZStack {
                RoundedRectangle(cornerRadius: DFRadius.control, style: .continuous)
                    .fill(tint.opacity(0.12))
                DFIcon(.qr, size: 16, lineWidth: 1.7)
                    .foregroundStyle(tint)
            }
            .frame(width: 36, height: 36)

            VStack(alignment: .leading, spacing: DFSpace.xs) {
                HStack(alignment: .firstTextBaseline, spacing: DFSpace.s) {
                    Text(task.name)
                        .font(DFType.bodyMedium)
                        .lineLimit(2)
                    Text("手机")
                        .font(DFType.tiny.weight(.medium))
                        .dfSecondaryText()
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(DFPalette.control(scheme),
                                    in: RoundedRectangle(cornerRadius: DFRadius.small, style: .continuous))
                    Spacer(minLength: DFSpace.xs)
                    Text(task.stateTitle)
                        .font(DFType.caption)
                        .foregroundStyle(task.state == "error" ? DFPalette.warning : DFPalette.secondaryText(scheme))
                }

                if task.isActive {
                    if task.state == "receiving", let total = task.totalBytes, total > 0 {
                        let ratio = min(1.0, Double(task.receivedBytes) / Double(total))
                        ProgressView(value: ratio)
                            .tint(DFPalette.accent)
                        Text("\(ByteCountFormatter.string(fromByteCount: Int64(task.receivedBytes), countStyle: .file)) / \(ByteCountFormatter.string(fromByteCount: Int64(total), countStyle: .file))")
                            .font(DFType.caption)
                            .monospacedDigit()
                            .dfSecondaryText()
                    } else {
                        HStack(spacing: 6) {
                            ProgressView().controlSize(.mini)
                            Text(task.state == "committing" ? "正在保存到列表…" : "已接收 \(ByteCountFormatter.string(fromByteCount: Int64(task.receivedBytes), countStyle: .file))")
                                .font(DFType.caption)
                                .dfSecondaryText()
                        }
                    }
                }

                if !task.message.isEmpty {
                    Text(task.message)
                        .font(DFType.caption)
                        .dfSecondaryText()
                }

                if let written = task.clipboardWritten {
                    HStack(spacing: 4) {
                        DFIcon(written ? .checkCircle : .copy, size: 12)
                        Text(written ? "已写入 Mac 剪贴板" : "未覆盖 Mac 当前剪贴板")
                    }
                    .font(DFType.caption)
                    .foregroundStyle(written ? DFPalette.success : DFPalette.secondaryText(scheme))
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, DFSpace.m)
    }

    private func outgoingRow(_ manifest: TransferManifest, session: DevicesPeerSession) -> some View {
        HStack(alignment: .top, spacing: DFSpace.m) {
            ZStack {
                RoundedRectangle(cornerRadius: DFRadius.control, style: .continuous)
                    .fill(DFPalette.accent.opacity(0.12))
                DFIcon(.arrowUp, size: 20, lineWidth: 1.8)
                    .foregroundStyle(DFPalette.accent)
            }
            .frame(width: 40, height: 40)

            VStack(alignment: .leading, spacing: 4) {
                Text(manifest.entries.first?.path ?? "文件")
                    .font(DFType.bodyMedium)
                    .lineLimit(2)
                let status = session.outgoingFileStatus[manifest.transferID]
                Text("\(ByteCountFormatter.string(fromByteCount: Int64(manifest.totalBytes), countStyle: .file)) · \(outgoingLabel(status))")
                    .font(DFType.detail)
                    .monospacedDigit()
                    .dfSecondaryText()
                HStack(spacing: DFSpace.m) {
                    Button(status == nil ? "发送" : "重发") { Task { await session.announceFiles(manifest) } }
                        .buttonStyle(.df(.plain, compact: true))
                    Button("移除") { Task { await session.removeSourceFiles(manifest) } }
                        .buttonStyle(.df(.plain, compact: true))
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, DFSpace.m)
    }

    private func outgoingLabel(_ status: OutgoingTransferState?) -> String {
        switch status {
        case .none: "未向对方发送"
        case .awaitingReceipt: "等待对方确认"
        case .transferring: "对方已开始下载"
        case .receipt(.accepted): "等待开始传输"
        case .receipt(.complete): "对方已下载"
        case .receipt(.denied): "对方未允许接收，请让对方开启后重发"
        case .receipt(.unavailable): "对方待处理任务已满，请让对方清理后重发"
        case .receipt(.cancelled): "对方已清理任务，可重发"
        case .receipt(.failed): "对方未能保存文件，请在接收端查看原因"
        }
    }

    private func incomingRow(_ item: IncomingTransfer, session: DevicesPeerSession) -> some View {
        HStack(alignment: .top, spacing: DFSpace.m) {
            let verified = item.progress?.phase == .verified
            let tint = item.failure != nil ? DFPalette.warning : (verified ? DFPalette.success : DFPalette.accent)
            ZStack {
                RoundedRectangle(cornerRadius: DFRadius.control, style: .continuous)
                    .fill(tint.opacity(0.12))
                DFIcon(.arrowDown, size: 20, lineWidth: 1.8)
                    .foregroundStyle(tint)
            }
            .frame(width: 40, height: 40)

            VStack(alignment: .leading, spacing: 4) {
                Text(item.title)
                    .font(DFType.bodyMedium)
                    .lineLimit(2)

                if let progress = item.progress {
                    if progress.phase == .verified {
                        HStack(spacing: 4) {
                            DFIcon(.checkCircle, size: 13)
                            Text(progress.savedToDownloads ? "已保存到下载文件夹" : "已校验 · \(ByteCountFormatter.string(fromByteCount: Int64(progress.totalBytes), countStyle: .file))")
                        }
                        .font(DFType.detail)
                        .foregroundStyle(DFPalette.success)
                    } else {
                        let ratio = Double(progress.receivedBytes) / Double(max(1, progress.totalBytes))
                        HStack(spacing: DFSpace.s) {
                            ProgressView(value: ratio)
                                .tint(DFPalette.accent)
                            Text("\(Int(ratio * 100))%")
                                .font(DFType.detail)
                                .monospacedDigit()
                                .dfSecondaryText()
                        }
                        Text("\(ByteCountFormatter.string(fromByteCount: Int64(progress.receivedBytes), countStyle: .file)) / \(ByteCountFormatter.string(fromByteCount: Int64(progress.totalBytes), countStyle: .file))")
                            .font(DFType.caption)
                            .monospacedDigit()
                            .dfSecondaryText()
                    }
                } else {
                    Text("等待下载")
                        .font(DFType.detail)
                        .dfSecondaryText()
                }

                if let failure = item.failure ?? (item.progress?.phase == .failed && item.progress?.materialized == true
                    ? "本地文件已更改或损坏。请清理后让发送方重发。" : nil) {
                    Text(failure)
                        .font(DFType.caption)
                        .foregroundStyle(DFPalette.warning)
                }

                HStack(spacing: DFSpace.m) {
                    if item.active {
                        Button("暂停") { session.cancelFiles(item) }
                            .buttonStyle(.df(.plain, compact: true))
                    } else if item.progress?.savedToDownloads == true {
                        Button("打开下载文件夹") { NSWorkspace.shared.open(.downloadsDirectory) }
                            .buttonStyle(.df(.plain, compact: true))
                    } else if item.isClipboard && item.progress?.phase == .verified {
                        Button("复制文件") { Task { await session.copyFiles(item) } }
                            .buttonStyle(.df(.plain, compact: true))
                    } else if item.isOffered && item.progress?.materialized != true {
                        Button(item.progress?.phase == .verified ? "重试保存" : item.progress == nil ? "下载" : "继续下载") {
                            Task {
                                if !session.receiveFiles { session.setFileReceiving(true) }
                                await session.downloadFiles(item)
                            }
                        }
                        .buttonStyle(.df(.plain, compact: true))
                        .disabled(session.transferBusy)
                    }
                    if !item.active && !session.transferBusy {
                        Button("清理") { clearing = item }
                            .buttonStyle(.df(.plain, compact: true))
                    }
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, DFSpace.m)
    }


    private func selectDefaultPeer() {
        guard selectedPeerID == nil else { return }
        selectedPeerID = onlinePeers.first?.deviceID.fingerprint ?? model.peers.first?.deviceID.fingerprint
    }
}

private struct ObservedFilePeer<Content: View>: View {
    @ObservedObject var session: DevicesPeerSession
    @ViewBuilder let content: () -> Content
    var body: some View { content() }
}

private struct TransferCacheNotice: View {
    @ObservedObject var runtime: AppRuntime
    @State private var confirming = false

    var body: some View {
        if let message = runtime.transferLibraryError {
            DFNotice(tone: .warning, title: "文件缓存", message: message,
                     actionTitle: runtime.transferLibraryCanReset ? "重建缓存" : "反馈问题",
                     action: {
                         if runtime.transferLibraryCanReset { confirming = true }
                         else { DeskFuseSupport.feedback(error: message) }
                     })
            .confirmationDialog("移出旧缓存并重建？", isPresented: $confirming, titleVisibility: .visible) {
                Button("重建文件缓存") { Task { await runtime.resetTransferLibrary() } }
                Button("取消", role: .cancel) { }
            } message: {
                Text("旧缓存会移到恢复文件夹，不会直接删除。剪贴板历史不受影响。")
            }
        }
    }
}
