import SwiftUI
import UIKit

enum DeskTab: Hashable { case devices, remote, desktop, transfer }

struct DeskFuseHome: View {
    @Environment(\.scenePhase) private var phase
    @StateObject private var controller = MobileController()
    @State private var tab = DeskTab.devices
    @State private var destination = DeskTab.remote
    @State private var backgroundSince: ContinuousClock.Instant?
    @State private var transferID = UUID()

    var body: some View {
        TabView(selection: $tab) {
            Tab("电脑", systemImage: "laptopcomputer", value: .devices) {
                DeviceList(remote: controller, tab: $tab)
            }
            Tab("遥控", systemImage: "appletvremote.gen4.fill", value: .remote) {
                RemoteView(remote: controller, tab: $tab)
            }
            Tab("桌面", systemImage: "display", value: .desktop) {
                DesktopPage(controller: controller, tab: $tab)
            }
            Tab("快传", systemImage: "folder.fill", value: .transfer) {
                ConnectionView().id(transferID)
            }
        }
        .tabViewStyle(.tabBarOnly)
        .task { await controller.loadSaved() }
        .onChange(of: phase) { _, newPhase in
            if newPhase != .inactive { controller.setForeground(newPhase == .active) }
            if newPhase == .inactive {
                controller.endControl()
                controller.desktop?.leave()
            }
            // A hidden tab may not observe scene transitions. Discard its whole session, including sheets.
            if newPhase == .background { backgroundSince = .now }
            if newPhase == .active, let since = backgroundSince {
                backgroundSince = nil
                if since.duration(to: .now) >= .seconds(120) {
                    SharedDestination.clear()
                    transferID = UUID()
                }
            }
        }
        .onChange(of: controller.phase) { oldValue, value in
            if oldValue == .connecting && value == .ready && tab == .devices { tab = destination }
        }
        .onChange(of: tab) { oldValue, newValue in
            if oldValue == .remote { controller.endControl() }
            if oldValue == .desktop { controller.desktop?.leave() }
            if newValue == .devices { destination = oldValue == .desktop ? .desktop : .remote }
            if newValue != .devices && (controller.phase == .browsing || controller.busy) {
                controller.disconnect()
            }
        }
    }
}

private struct DeviceList: View {
    @ObservedObject var remote: MobileController
    @Binding var tab: DeskTab
    @State private var pending: DiscoveredDevice?
    @State private var forgetting: TrustedPeer?

    var body: some View {
        NavigationStack {
            List {
                if remote.connected || remote.busy {
                    Section {
                        Label(remote.name, systemImage: "desktopcomputer")
                        if remote.connected {
                            Button("打开遥控") { tab = .remote }
                            if remote.desktop != nil { Button("打开远程桌面") { tab = .desktop } }
                        } else {
                            ProgressView(remote.phase == .pairing ? "等待电脑允许配对…" : "正在建立加密连接…")
                        }
                        Button(remote.busy ? "取消" : "断开连接", role: .destructive) { remote.disconnect() }
                    }
                } else {
                    discovery
                    if !remote.saved.isEmpty {
                        Section("已配对") {
                            ForEach(remote.saved, id: \.deviceID) { peer in
                                HStack {
                                    if let device = remote.nearby.first(where: { $0.advertisedIdentity == peer.deviceID }) {
                                        Button { remote.select(device) } label: {
                                            Label("连接 \(peer.name)", systemImage: "desktopcomputer")
                                        }
                                        .buttonStyle(.borderless)
                                    } else {
                                        Label(peer.name, systemImage: "desktopcomputer")
                                        Text(remote.phase == .browsing ? "等待上线" : "未连接")
                                            .font(.caption).foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    Menu {
                                        Button("在本机解除配对", role: .destructive) { forgetting = peer }
                                    } label: {
                                        Image(systemName: "ellipsis.circle").frame(width: 44, height: 44)
                                    }
                                    .accessibilityLabel("管理 \(peer.name)")
                                }
                            }
                        }
                    }
                }
                if let notice = remote.notice {
                    Text(notice).foregroundStyle(.secondary)
                }
                Section {
                    Button { tab = .transfer } label: {
                        Label("临时扫码快传", systemImage: "qrcode.viewfinder")
                    }
                } footer: {
                    Text("只想传文字或照片？快传独立使用，无需配对或授予控制权限。")
                }
            }
            .navigationTitle("电脑")
            .alert("请求配对", isPresented: Binding(get: { pending != nil }, set: { if !$0 { pending = nil } }),
                   presenting: pending) { device in
                Button("发起配对") { remote.select(device) }
                Button("取消", role: .cancel) {}
            } message: { device in
                Text("只与自己的电脑配对。请在「\(device.name)」上确认本次请求，电脑可能向其信任网络介绍这台设备。")
            }
            .alert("解除本机配对？", isPresented: Binding(get: { forgetting != nil }, set: { if !$0 { forgetting = nil } }),
                   presenting: forgetting) { peer in
                Button("解除配对", role: .destructive) { remote.forget(peer) }
                Button("取消", role: .cancel) {}
            } message: { peer in
                Text("这只移除本机记录。如需重新配对，请同时在「\(peer.name)」上移除本机。")
            }
        }
    }

    private var discovery: some View {
        Section {
            if remote.phase == .browsing {
                HStack {
                    ProgressView()
                    Text("正在寻找电脑…")
                    Spacer()
                    Button("停止") { remote.disconnect() }
                }
                ForEach(remote.nearby.filter { $0.purpose == .pairing }) { device in
                    Button { pending = device } label: {
                        HStack {
                            Label(device.name, systemImage: "laptopcomputer")
                            Spacer()
                            Text("配对")
                        }
                    }
                }
            } else {
                Button { remote.discover() } label: {
                    Label("查找附近的电脑", systemImage: "wifi")
                        .frame(minHeight: 44)
                }
            }
        } header: {
            Text("遥控、触控板与远程桌面")
        } footer: {
            Text("连接同一个局域网。首次使用时，在电脑的「设备」页开启添加设备。已配对的电脑在下方显示，打开 DeskFuse 后即可查找。")
        }
    }
}

private struct RemoteView: View {
    @ObservedObject var remote: MobileController
    @Binding var tab: DeskTab
    @State private var trackpad = false
    @Environment(\.verticalSizeClass) private var heightClass

    private var active: Bool { remote.phase == .controlling }

    var body: some View {
        NavigationStack {
            Group {
                if remote.connected {
                    VStack(spacing: 12) {
                        Picker("模式", selection: $trackpad) {
                            Text("遥控").tag(false)
                            Text("触控板").tag(true)
                        }
                        .pickerStyle(.segmented).frame(maxWidth: 280)
                        if remote.displays.count > 1 && remote.phase == .ready {
                            Picker("显示器", selection: $remote.displayID) {
                                ForEach(remote.displays, id: \.id) { Text($0.name).tag($0.id) }
                            }
                        }
                        if let notice = remote.notice {
                            Text(notice).font(.subheadline).foregroundStyle(.secondary)
                        }
                        let layout = heightClass == .compact
                            ? AnyLayout(HStackLayout(spacing: 16)) : AnyLayout(VStackLayout(spacing: 16))
                        layout {
                            surface
                            keys
                                .frame(maxWidth: heightClass == .compact ? 280 : .infinity)
                                .disabled(!active)
                        }
                    }
                    .padding(20)
                    .frame(maxWidth: 720)
                } else {
                    ContentUnavailableView {
                        Label("还未连接电脑", systemImage: "macbook.and.iphone")
                    } description: {
                        Text(remote.notice ?? "先连接一台电脑，就能用手机翻页、暂停视频和移动指针。")
                    } actions: {
                        Button("选择电脑") { tab = .devices }.buttonStyle(.borderedProminent)
                    }
                }
            }
            .background(Color(uiColor: .systemGroupedBackground).ignoresSafeArea())
            .navigationTitle(remote.connected ? remote.name : "遥控")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if remote.phase == .requesting || active {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("停止", role: .destructive) { remote.endControl() }
                    }
                }
            }
        }
    }

    private var surface: some View {
        ZStack {
            if active {
                TouchSurface(remote: remote, trackpad: trackpad)
                    .id(trackpad)
                VStack(spacing: 12) {
                    Image(systemName: trackpad ? "hand.draw" : "arrow.left.and.right").font(.largeTitle)
                    Text(trackpad ? "单指移动 · 轻点左键\n双指滚动 · 双指轻点右键" : "左右轻扫翻页\n轻点发送空格")
                }
                .foregroundStyle(.secondary).multilineTextAlignment(.center).allowsHitTesting(false)
            } else if remote.phase == .requesting || remote.phase == .releasing {
                ProgressView(remote.phase == .requesting ? "正在申请控制…" : "正在停止…")
            } else if remote.displays.isEmpty {
                ContentUnavailableView("等待电脑显示器", systemImage: "display",
                    description: Text("请在电脑端开启键鼠共享并允许接收控制。"))
            } else {
                VStack(spacing: 16) {
                    Label("已加密连接", systemImage: "lock.fill").foregroundStyle(.secondary)
                    Text("请在电脑的「键鼠共享」中允许接收，确保电脑未设为主控。")
                        .font(.footnote).foregroundStyle(.secondary)
                        .multilineTextAlignment(.center).padding(.horizontal)
                    Button("开始控制") { remote.takeControl() }
                        .buttonStyle(.borderedProminent).controlSize(.large)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(uiColor: .secondarySystemGroupedBackground), in: .rect(cornerRadius: 32))
        .clipShape(.rect(cornerRadius: 32))
    }

    private var keys: some View {
        Grid(horizontalSpacing: 12, verticalSpacing: 12) {
            GridRow {
                key("播放或暂停（空格）", icon: "playpause.fill", usage: 0x2C)
                key("Esc", icon: nil, usage: 0x29)
            }
            GridRow {
                key("上一页", icon: "chevron.left", usage: 0x50)
                key("下一页", icon: "chevron.right", usage: 0x4F)
            }
        }
    }

    private func key(_ title: String, icon: String?, usage: UInt16) -> some View {
        Button { remote.tap(.key(page: 7, usage: usage)) } label: {
            Group {
                if let icon { Image(systemName: icon) } else { Text(title) }
            }
            .font(.title2.weight(.medium))
            .frame(maxWidth: .infinity, minHeight: 56)
            .background(Color(uiColor: .secondarySystemGroupedBackground), in: .rect(cornerRadius: 18))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
    }
}

/// One pan recognizer keeps single-finger motion and two-finger scrolling mutually exclusive.
private struct TouchSurface: UIViewRepresentable {
    let remote: MobileController
    let trackpad: Bool

    func makeCoordinator() -> Coordinator { Coordinator(remote: remote, trackpad: trackpad) }

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.isMultipleTouchEnabled = true
        let coordinator = context.coordinator
        let pan = UIPanGestureRecognizer(target: coordinator, action: #selector(Coordinator.pan(_:)))
        pan.maximumNumberOfTouches = 2
        view.addGestureRecognizer(pan)
        let single = UITapGestureRecognizer(target: coordinator, action: #selector(Coordinator.tap(_:)))
        single.require(toFail: pan)
        view.addGestureRecognizer(single)
        if trackpad {
            let two = UITapGestureRecognizer(target: coordinator, action: #selector(Coordinator.tap(_:)))
            two.numberOfTouchesRequired = 2
            two.require(toFail: pan)
            single.require(toFail: two)
            view.addGestureRecognizer(two)
        }
        return view
    }

    func updateUIView(_ view: UIView, context: Context) {}

    @MainActor
    final class Coordinator: NSObject {
        let remote: MobileController
        let trackpad: Bool

        init(remote: MobileController, trackpad: Bool) {
            self.remote = remote
            self.trackpad = trackpad
        }

        @objc func tap(_ gesture: UITapGestureRecognizer) {
            if trackpad { remote.tap(.button(gesture.numberOfTouchesRequired == 2 ? 1 : 0)) }
            else { remote.tap(.key(page: 7, usage: 0x2C)) }
        }

        @objc func pan(_ gesture: UIPanGestureRecognizer) {
            let delta = gesture.translation(in: gesture.view)
            if trackpad {
                guard gesture.state == .changed || gesture.state == .began else { return }
                gesture.setTranslation(.zero, in: gesture.view)
                remote.move(delta, scroll: gesture.numberOfTouches == 2)
            } else if gesture.state == .ended, abs(delta.x) >= 40, abs(delta.x) > abs(delta.y) {
                remote.tap(.key(page: 7, usage: delta.x < 0 ? 0x4F : 0x50))
            }
        }
    }
}
