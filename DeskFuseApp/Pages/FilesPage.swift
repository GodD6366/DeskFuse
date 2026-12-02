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

    private var hasTasks: Bool {
        guard let session else { return false }
        return !session.outgoingFiles.isEmpty || !session.transferItems.isEmpty
    }

    var body: some View {
        if let session {
            ObservedFilePeer(session: session) { page }
        } else { page }
    }

    private var page: some View {
        HStack(spacing: 0) {
            leftPane
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            DFVerticalDivider()
            rightPane
                .frame(width: 360)
                .frame(maxHeight: .infinity)
        }
        .background(DFPalette.canvas(scheme))
        .onAppear { selectDefaultPeer() }
        .onChange(of: model.peers.count) { _, _ in selectDefaultPeer() }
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

    // MARK: - 左侧发送区

    private var leftPane: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: DFSpace.l) {
                if let runtime = model.runtime { TransferCacheNotice(runtime: runtime) }
                if let error = session?.transferError {
                    DFNotice(tone: .warning, title: "传输未完成", message: error,
                             actionTitle: "反馈问题", action: { DeskFuseSupport.feedback(error: error) })
                }
                if let lanNotice = lanActionError ?? lanWeb.error {
                    DFNotice(tone: .warning, title: "局域网传输", message: lanNotice)
                }

                lanWebSection

                sendSection
            }
            .padding(.horizontal, DFMetrics.pageInset)
            .padding(.top, DFSpace.l)
            .padding(.bottom, DFMetrics.pageBottomInset)
        }
        .scrollIndicators(.never)
        .onChange(of: lanWeb.liveAddress) { _, _ in addressCopied = false }
    }

    private var lanWebSection: some View {
        VStack(alignment: .leading, spacing: DFSpace.s) {
            Text("手机扫码传输")
                .font(DFType.caption.weight(.semibold))
                .dfSecondaryText()

            VStack(spacing: 0) {
                HStack(spacing: DFSpace.m) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("允许局域网访问")
                            .font(DFType.section)
                        Text("同一局域网内的手机扫码即可发送照片或文字。")
                            .font(DFType.detail)
                            .dfSecondaryText()
                    }
                    Spacer(minLength: DFSpace.s)
                    if lanWeb.configuring {
                        ProgressView().controlSize(.small)
                    }
                    Toggle("", isOn: Binding(
                        get: { lanWeb.effectiveEnabled },
                        set: { lanWeb.setEnabled($0) }
                    ))
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .disabled(lanWeb.configuring)
                    .accessibilityLabel("允许局域网访问")
                }
                .padding(DFMetrics.cardPadding)

                DFDivider()

                if let address = lanWeb.liveAddress {
                    HStack(alignment: .center, spacing: DFSpace.l) {
                        if let qr = lanWeb.effectiveQRImage {
                            Image(nsImage: qr)
                                .interpolation(.none)
                                .resizable()
                                .scaledToFit()
                                .frame(width: 128, height: 128)
                                .padding(DFSpace.s)
                                .background(Color.white, in: RoundedRectangle(cornerRadius: DFRadius.card, style: .continuous))
                                .overlay {
                                    RoundedRectangle(cornerRadius: DFRadius.card, style: .continuous)
                                        .strokeBorder(DFPalette.line(scheme), lineWidth: DFMetrics.hairline)
                                }
                                .accessibilityLabel("用手机相机扫描二维码打开局域网传输网页")
                        } else {
                            VStack(spacing: DFSpace.xs) {
                                DFIcon(.qr, size: 36, lineWidth: 1.3).dfSecondaryText()
                                Text("二维码不可用").font(DFType.detail)
                                Text("仍可使用访问地址打开网页。").font(DFType.caption).dfSecondaryText()
                            }
                            .frame(width: 144, height: 144)
                        }

                        VStack(alignment: .leading, spacing: DFSpace.s) {
                            Text("用手机相机扫码")
                                .font(DFType.section)
                            Text("发送照片或文字，也可取用 Mac 列表内容。")
                                .font(DFType.detail)
                                .dfSecondaryText()

                            if lanWeb.addresses.count > 1 {
                                DFMenuPicker(
                                    accessibilityLabel: "访问地址",
                                    options: lanWeb.addresses.map { (value: $0, title: $0) },
                                    selection: $lanWeb.selectedAddress,
                                    width: 240
                                )
                            } else {
                                Text(address)
                                    .font(DFType.monoStrong)
                                    .padding(.horizontal, DFSpace.s)
                                    .padding(.vertical, DFSpace.xs)
                                    .background(DFPalette.control(scheme), in: RoundedRectangle(cornerRadius: DFRadius.badge, style: .continuous))
                            }

                            HStack(spacing: DFSpace.s) {
                                Button {
                                    if let entry = lanWeb.entryAddress { copyLanAddress(entry) }
                                } label: {
                                    HStack(spacing: 5) {
                                        DFIcon(addressCopied ? .check : .copy, size: 13)
                                        Text(addressCopied ? "已复制地址" : "复制地址")
                                    }
                                }
                                .buttonStyle(.df(.secondary, compact: true))

                                Button {
                                    if let entry = lanWeb.entryAddress { openLanAddress(entry) }
                                } label: {
                                    HStack(spacing: 5) {
                                        DFIcon(.external, size: 13)
                                        Text("打开网页")
                                    }
                                }
                                .buttonStyle(.df(.secondary, compact: true))
                            }
                            .disabled(lanWeb.configuring || lanWeb.entryAddress == nil)

                            Button("重新生成二维码") {
                                lanActionError = nil
                                addressCopied = false
                                copyFeedbackTask?.cancel()
                                Task { await lanWeb.regenerateQRCode() }
                            }
                            .buttonStyle(.df(.plain, compact: true))
                            .disabled(!lanWeb.canRegenerateQRCode)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .padding(DFMetrics.cardPadding)
                } else {
                    VStack(spacing: DFSpace.s) {
                        DFIcon(.qr, size: 36, lineWidth: 1.2)
                            .dfSecondaryText()
                        Text(lanWeb.effectiveEnabled ? "等待可访问地址" : "开启后扫码传输")
                            .font(DFType.title)
                        Text(lanWeb.effectiveEnabled
                             ? "服务成功监听局域网后，二维码和地址会显示在这里。"
                             : "开启开关后，二维码和访问地址会显示在这里。")
                            .font(DFType.detail)
                            .dfSecondaryText()
                            .multilineTextAlignment(.center)
                            .frame(maxWidth: 340)
                        if !lanWeb.effectiveEnabled {
                            Button("开启") { lanWeb.setEnabled(true) }
                                .buttonStyle(.dfPrimary)
                                .disabled(lanWeb.configuring)
                                .padding(.top, DFSpace.xxs)
                        }
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, DFSpace.l)
                    .padding(.horizontal, DFMetrics.cardPadding)
                }
            }
            .dfCard()

            Text("离开此页仍保持可用；重启后自动恢复上次的开关。")
                .font(DFType.caption)
                .dfSecondaryText()
                .padding(.horizontal, DFSpace.xs)
        }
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

    private var sendSection: some View {
        VStack(alignment: .leading, spacing: DFSpace.s) {
            HStack(alignment: .firstTextBaseline) {
                Text("发送文件")
                    .font(DFType.caption.weight(.semibold))
                    .dfSecondaryText()
                Spacer()
                if let status = session?.transferStatus, !status.isEmpty {
                    HStack(spacing: 4) {
                        DFIcon(.checkCircle, size: 12)
                        Text(status)
                    }
                    .font(DFType.caption)
                    .foregroundStyle(DFPalette.success)
                } else {
                    Text("文件会自动保存到对方的下载文件夹")
                        .font(DFType.caption)
                        .dfSecondaryText()
                }
            }

            VStack(spacing: 0) {
                dropArea
                    .padding(DFSpace.m)

                DFDivider()

                sendFooterBar
                    .padding(.horizontal, DFMetrics.cardPadding)
                    .padding(.vertical, DFSpace.m)
            }
            .dfCard()

            Text("文件只发送给下方选中的在线电脑；发送后继续修改原文件不会影响已发送内容。")
                .font(DFType.caption)
                .dfSecondaryText()
                .padding(.horizontal, DFSpace.xs)
        }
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
                DFIcon(.tray, size: 40, lineWidth: 1.2)
                    .foregroundStyle(dropTargeted ? DFPalette.accent : DFPalette.secondaryText(scheme))
                Text(dropTargeted ? "松开即可发送" : "拖入文件或文件夹")
                    .font(DFType.section)
                    .foregroundStyle(.primary)
                Text(canSend
                     ? "或点击选择 · 只会发送给下方选中的在线电脑"
                     : (model.peers.isEmpty
                        ? "请先在设备页添加并连接另一台 Mac"
                        : "当前选中的电脑离线或未开启文件传输"))
                    .font(DFType.detail)
                    .dfSecondaryText()
                    .multilineTextAlignment(.center)
            }
            .frame(maxWidth: .infinity, minHeight: 240)
            .padding(DFSpace.l)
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
        .buttonStyle(.plain)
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

    private var sendFooterBar: some View {
        HStack(spacing: DFSpace.s) {
            if onlinePeers.isEmpty {
                Text(model.peers.isEmpty ? "还没有在线电脑" : "已配对电脑目前离线")
                    .font(DFType.detail)
                    .dfSecondaryText()
                Button("前往设备") { navigate(.devices) }
                    .buttonStyle(.df(.plain, compact: true))
                Spacer()
                Button("发送") {}
                    .buttonStyle(.dfPrimary)
                    .disabled(true)
            } else {
                Text("发送到")
                    .font(DFType.detail)
                    .dfSecondaryText()
                if onlinePeers.count > 1 {
                    DFMenuPicker(
                        accessibilityLabel: "发送到",
                        options: onlinePeers.map { ($0.deviceID.fingerprint, $0.name) },
                        selection: Binding(
                            get: { selectedPeer?.deviceID.fingerprint ?? "" },
                            set: { selectedPeerID = $0 }
                        ),
                        width: 180
                    )
                } else if let peer = selectedPeer {
                    HStack(spacing: 6) {
                        Circle().fill(DFPalette.success).frame(width: 6, height: 6)
                        Text(peer.name).font(DFType.bodyMedium).lineLimit(1)
                    }
                    .padding(.horizontal, DFSpace.s)
                    .frame(height: 28)
                    .background(DFPalette.control(scheme),
                                in: RoundedRectangle(cornerRadius: DFRadius.badge, style: .continuous))
                }
                Spacer()
                Button("选择文件发送") {
                    Task { await session?.chooseFiles() }
                }
                .buttonStyle(.dfPrimary)
                .disabled(!canSend)
            }
        }
    }

    // MARK: - 右侧传输任务

    private var rightPane: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: DFSpace.s) {
                HStack(alignment: .firstTextBaseline) {
                    Text("传输任务")
                        .font(DFType.caption.weight(.semibold))
                        .dfSecondaryText()
                    Spacer()
                    if let session, hasTasks {
                        Text("\(session.outgoingFiles.count + session.transferItems.count)")
                            .font(DFType.caption)
                            .monospacedDigit()
                            .dfSecondaryText()
                    }
                }

                VStack(spacing: 0) {
                    if let session, hasTasks {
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
                    } else {
                        VStack(spacing: DFSpace.m) {
                            DFIcon(.arrowUpDown, size: 40, lineWidth: 1.2)
                                .dfSecondaryText()
                            Text("还没有传输任务")
                                .font(DFType.title)
                            Text("开启剪贴板同步后，在另一台 Mac 复制文件，即可在本机 Finder 直接粘贴。")
                                .font(DFType.detail)
                                .dfSecondaryText()
                                .multilineTextAlignment(.center)
                            Button("选择文件发送") {
                                if canSend {
                                    Task { await session?.chooseFiles() }
                                } else {
                                    navigate(.devices)
                                }
                            }
                            .buttonStyle(.dfPrimary)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 32)
                        .padding(.horizontal, DFSpace.m)
                    }
                }
                .padding(.horizontal, DFMetrics.cardPadding)
                .padding(.vertical, hasTasks ? DFSpace.xs : 0)
                .dfCard()

                if !hasTasks {
                    Text("在另一台电脑粘贴文件时会自动开始传输。")
                        .font(DFType.caption)
                        .dfSecondaryText()
                        .padding(.horizontal, DFSpace.xs)
                }

                if !lanWeb.tasks.isEmpty {
                    lanUploadTasksSection
                }
            }
            .padding(.horizontal, DFSpace.l)
            .padding(.top, DFSpace.l)
            .padding(.bottom, DFMetrics.pageBottomInset)
        }
        .scrollIndicators(.never)
    }

    private var lanUploadTasksSection: some View {
        VStack(alignment: .leading, spacing: DFSpace.s) {
            Text("手机发送记录")
                .font(DFType.caption.weight(.semibold))
                .dfSecondaryText()

            VStack(spacing: 0) {
                ForEach(Array(lanWeb.tasks.enumerated()), id: \.element.id) { index, task in
                    if index > 0 { DFDivider() }
                    lanUploadRow(task)
                }
            }
            .padding(.horizontal, DFMetrics.cardPadding)
            .padding(.vertical, DFSpace.xs)
            .dfCard()
        }
        .padding(.top, DFSpace.s)
    }

    private func lanUploadRow(_ task: LanWebUploadTask) -> some View {
        VStack(alignment: .leading, spacing: DFSpace.xs) {
            HStack(alignment: .firstTextBaseline, spacing: DFSpace.s) {
                Text(task.name)
                    .font(DFType.bodyMedium)
                    .lineLimit(2)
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
        .padding(.vertical, DFSpace.s)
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
