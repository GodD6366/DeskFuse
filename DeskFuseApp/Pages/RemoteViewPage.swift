import DeskFuseCore
import SwiftUI

struct RemoteViewPage: View {
    @ObservedObject var model: DevicesModel
    @Binding var selection: String
    let kind: RemoteViewKind
    let openDevices: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: DFSpace.m) {
            if model.peers.isEmpty {
                ContentUnavailableView {
                    Label("还没有已配对的电脑", systemImage: "laptopcomputer")
                } description: {
                    Text("先在设备页完成配对并连接另一台 Mac，即可查看它的显示器或应用窗口。")
                } actions: {
                    Button("打开设备页", action: openDevices)
                        .buttonStyle(.df(.primary))
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                deviceHeader
                if let session = model.session(forFingerprint: selection) {
                    RemoteDeviceView(session: session, kind: kind, openDevices: openDevices)
                        .id(selection)
                } else {
                    ContentUnavailableView {
                        Label("设备未连接", systemImage: "network.slash")
                    } description: {
                        Text("先连接所选电脑，再查看它的屏幕或应用窗口。")
                    } actions: {
                        Button("打开设备页", action: openDevices)
                            .buttonStyle(.df(.primary))
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .padding(DFMetrics.pageInset)
        .task(id: model.peers.map { $0.deviceID.fingerprint }) {
            if !model.peers.contains(where: { $0.deviceID.fingerprint == selection }) {
                if let online = model.peers.first(where: { model.session(for: $0)?.mainActive == true }) {
                    selection = online.deviceID.fingerprint
                } else if let first = model.peers.first {
                    selection = first.deviceID.fingerprint
                }
            }
        }
    }

    private var deviceHeader: some View {
        HStack(spacing: DFSpace.s) {
            let active = model.session(forFingerprint: selection)?.mainActive == true
            Circle()
                .fill(active ? DFPalette.success : Color.secondary.opacity(0.45))
                .frame(width: 8, height: 8)
            Picker("设备", selection: $selection) {
                if !model.peers.contains(where: { $0.deviceID.fingerprint == selection }) {
                    Text("选择电脑").tag(selection)
                }
                ForEach(model.peers, id: \.deviceID.fingerprint) { peer in
                    let online = model.session(for: peer)?.mainActive == true
                    Text(online ? peer.name : "\(peer.name)（离线）")
                        .tag(peer.deviceID.fingerprint)
                }
            }
            .labelsHidden()
            .frame(maxWidth: 320)
            Spacer(minLength: 0)
        }
    }
}

private struct RemoteDeviceView: View {
    @ObservedObject var session: DevicesPeerSession
    let kind: RemoteViewKind
    let openDevices: () -> Void

    var body: some View {
        if let view = session.remoteView {
            RemoteTargetsView(link: view, kind: kind)
                .id(ObjectIdentifier(view))
        } else {
            ContentUnavailableView {
                Label(
                    session.mainActive ? "对方尚不支持远程查看" : "设备未连接",
                    systemImage: kind == .desktop ? "display" : "macwindow.on.rectangle"
                )
            } description: {
                Text(
                    session.mainActive
                        ? "请在两台 Mac 上安装支持远程查看的 DeskFuse，然后重新连接。"
                        : "先连接这台电脑，再查看它的屏幕或应用窗口。"
                )
            } actions: {
                Button("打开设备页", action: openDevices)
                    .buttonStyle(.df(.primary))
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

private struct RemoteTargetsView: View {
    @ObservedObject var link: RemoteViewSession
    let kind: RemoteViewKind
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        VStack(alignment: .leading, spacing: DFSpace.m) {
            toolbar
            if let notice = link.notice {
                noticeBanner(notice)
            }
            stageContent
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .task(id: kind) {
            if link.activeKind != kind || (link.targets.isEmpty && link.activeTarget == nil && !link.loadingTargets) {
                link.list(kind)
            }
        }
        .onDisappear { link.finishViewing() }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didMiniaturizeNotification)) { note in
            guard (note.object as? NSWindow)?.identifier?.rawValue == "DeskFuseMain"
                    || (note.object as? NSWindow)?.title == "DeskFuse" else { return }
            link.finishViewing()
        }
    }

    private var toolbar: some View {
        HStack(spacing: DFSpace.s) {
            if let target = link.activeTarget {
                HStack(spacing: DFSpace.xs) {
                    Image(systemName: kind == .desktop ? "display" : "macwindow")
                        .foregroundStyle(DFPalette.secondaryText(scheme))
                    Text(target.title)
                        .font(DFType.bodyMedium)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer(minLength: DFSpace.s)
                Button {
                    link.backToTargets()
                } label: {
                    Label("切换目标", systemImage: "list.bullet")
                }
                .buttonStyle(.df(.secondary, compact: true))
                Button {
                    link.finishViewing()
                } label: {
                    Label("结束查看", systemImage: "xmark")
                }
                .buttonStyle(.df(.secondary, compact: true))
            } else {
                Button {
                    link.list(kind)
                } label: {
                    HStack(spacing: DFSpace.xs) {
                        if link.loadingTargets {
                            ProgressView().controlSize(.mini)
                        } else {
                            Image(systemName: "arrow.clockwise")
                        }
                        Text(kind == .desktop ? "刷新显示器" : "刷新应用窗口")
                    }
                }
                .buttonStyle(.df(.secondary, compact: true))
                .disabled(link.loadingTargets)
                Spacer(minLength: DFSpace.s)
            }

            if link.sharing {
                Button {
                    link.stopSharing()
                } label: {
                    Label("停止向对方共享", systemImage: "stop.circle")
                }
                .buttonStyle(.df(.destructive, compact: true))
            }
            if link.sharingPaused {
                Button {
                    link.allowSharing()
                } label: {
                    Label("恢复允许对方查看", systemImage: "play.circle")
                }
                .buttonStyle(.df(.primary, compact: true))
            }
        }
        .padding(.horizontal, DFSpace.m)
        .padding(.vertical, DFSpace.s)
        .dfCard(radius: DFRadius.control)
    }

    private func noticeBanner(_ text: String) -> some View {
        HStack(spacing: DFSpace.s) {
            Image(systemName: "info.circle")
                .foregroundStyle(DFPalette.secondaryText(scheme))
            Text(text)
                .font(DFType.detail)
                .foregroundStyle(DFPalette.secondaryText(scheme))
                .textSelection(.enabled)
            Spacer(minLength: DFSpace.s)
            if link.activeTarget == nil {
                Button("重试") { link.list(kind) }
                    .buttonStyle(.df(.secondary, compact: true))
                    .disabled(link.loadingTargets)
            }
        }
        .padding(.horizontal, DFSpace.m)
        .padding(.vertical, DFSpace.s)
        .dfControlSurface()
    }

    @ViewBuilder
    private var stageContent: some View {
        if let image = link.image {
            ZStack {
                RoundedRectangle(cornerRadius: DFRadius.block, style: .continuous)
                    .fill(Color.black.opacity(scheme == .dark ? 0.55 : 0.88))
                Image(nsImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .padding(DFSpace.xs)
                    .accessibilityLabel(link.activeTarget?.title ?? "远程画面")
            }
            .clipShape(RoundedRectangle(cornerRadius: DFRadius.block, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: DFRadius.block, style: .continuous)
                    .strokeBorder(DFPalette.glassBlockBorder(scheme), lineWidth: 0.75)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if link.loadingFirstFrame || link.loadingTargets {
            VStack(spacing: DFSpace.s) {
                ProgressView()
                Text(loadingCaption)
                    .font(DFType.detail)
                    .foregroundStyle(DFPalette.secondaryText(scheme))
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .dfCard()
        } else if link.activeTarget == nil {
            if link.targets.isEmpty {
                ContentUnavailableView {
                    Label(
                        kind == .desktop ? "暂无可查看的显示器" : "暂无可查看的应用窗口",
                        systemImage: kind == .desktop ? "display" : "macwindow.on.rectangle"
                    )
                } description: {
                    Text(
                        kind == .desktop
                            ? "点击「刷新显示器」重新读取对方在线屏幕。"
                            : "点击「刷新应用窗口」重新读取对方桌面上打开的窗口。"
                    )
                } actions: {
                    Button(kind == .desktop ? "刷新显示器" : "刷新应用窗口") {
                        link.list(kind)
                    }
                    .buttonStyle(.df(.primary))
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .dfCard()
            } else {
                ScrollView {
                    LazyVStack(spacing: DFSpace.xs) {
                        ForEach(link.targets) { target in
                            RemoteTargetRow(target: target, kind: kind) {
                                link.select(target)
                            }
                        }
                    }
                    .padding(DFSpace.s)
                }
                .dfCard()
            }
        }
    }

    private var loadingCaption: String {
        if link.loadingFirstFrame {
            return "正在连接画面…"
        }
        return kind == .desktop ? "正在读取对方显示器…" : "正在读取对方应用窗口…"
    }
}

private struct RemoteTargetRow: View {
    let target: RemoteViewTarget
    let kind: RemoteViewKind
    let action: () -> Void
    @Environment(\.colorScheme) private var scheme
    @State private var hovering = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: DFRadius.control, style: .continuous)
        Button(action: action) {
            HStack(spacing: DFSpace.s) {
                Image(systemName: kind == .desktop ? "display" : "macwindow")
                    .font(DFType.icon(.regular, weight: .medium))
                    .foregroundStyle(DFPalette.systemAccent)
                    .frame(width: 24, height: 24)
                Text(target.title)
                    .font(DFType.body)
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: DFSpace.s)
                Image(systemName: "chevron.right")
                    .font(DFType.caption.weight(.semibold))
                    .foregroundStyle(DFPalette.tertiaryText(scheme))
            }
            .padding(.horizontal, DFSpace.m)
            .padding(.vertical, DFSpace.s + 2)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                hovering ? DFPalette.glassSidebarHover(scheme) : Color.clear,
                in: shape
            )
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
    }
}
