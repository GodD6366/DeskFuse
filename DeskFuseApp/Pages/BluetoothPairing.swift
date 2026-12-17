import AppKit
import DeskFuseAppSupport
import DeskFuseCore
import IOBluetoothUI
import SwiftUI

/// Available before the microphone feature or the virtual driver is enabled.
struct BluetoothPairingButton: View {
    let model: DevicesModel
    @State private var presented = false

    var body: some View {
        Button("蓝牙配对与测试") { presented = true }
            .buttonStyle(.df(.secondary, compact: true))
            .sheet(isPresented: $presented) { BluetoothPairingGuide(model: model) }
    }
}

private struct BluetoothPairingGuide: View {
    @ObservedObject var model: DevicesModel
    @Environment(\.dismiss) private var dismiss
    @State private var peerID = ""
    @State private var provider = false
    @State private var adding = false
    @State private var pairingStatus = ""

    private var trusted: [TrustedPeer] { model.peers.filter { $0.status == .trusted } }
    private var peer: TrustedPeer? { trusted.first { $0.deviceID.fingerprint == peerID } }

    var body: some View {
        VStack(alignment: .leading, spacing: DFSpace.l) {
            HStack {
                Text("蓝牙配对与测试").font(DFType.pageTitle)
                Spacer()
                Button("关闭") { dismiss() }.buttonStyle(.df(.secondary, compact: true))
            }
            VStack(alignment: .leading, spacing: DFSpace.s) {
                Text("1   选择已在 DeskFuse 配对的电脑").font(DFType.title)
                HStack {
                    Picker("对方电脑", selection: $peerID) {
                        Text("选择电脑").tag("")
                        ForEach(trusted, id: \.deviceID) { item in
                            Text(item.name + " · " + String(item.deviceID.fingerprint.prefix(6)))
                                .tag(item.deviceID.fingerprint)
                        }
                    }.labelsHidden()
                    Button("添加电脑") { adding = true }
                        .buttonStyle(.df(.secondary, compact: true))
                        .sheet(isPresented: $adding) { AddDeviceSheet(model: model) }
                }
                Text("首次添加时，两台电脑请在同一局域网打开 DeskFuse。").dfSecondaryText()
            }
            .disabled(model.testingBluetooth)
            Divider()
            VStack(alignment: .leading, spacing: DFSpace.s) {
                HStack {
                    Text("2   配对蓝牙").font(DFType.title)
                    Spacer()
                    Button("搜索并配对") { pair() }
                        .buttonStyle(.df(.secondary, compact: true))
                        .disabled(model.testingBluetooth)
                }
                Text("两端打开蓝牙。从一端搜索并选择对方电脑，两端核对并确认配对码。已经配对可直接测试。")
                    .dfSecondaryText()
                if !pairingStatus.isEmpty { Text(pairingStatus).font(DFType.bodyMedium) }
            }
            Divider()
            VStack(alignment: .leading, spacing: DFSpace.s) {
                Text("3   两端选择不同角色，先在共享端开始测试").font(DFType.title)
                DFSegmented(options: [(true, "共享端"), (false, "接收端")], selection: $provider)
                    .disabled(model.testingBluetooth)
                Text("仅测试蓝牙连接，限时 60 秒。不会打开麦克风，无需安装虚拟声卡。")
                    .dfSecondaryText()
                if !model.bluetoothResult.isEmpty {
                    Text(model.bluetoothResult).font(DFType.bodyMedium)
                }
                HStack {
                    if model.testingBluetooth {
                        ProgressView().controlSize(.small)
                        Button("取消测试") { model.stopBluetoothTest("测试已取消") }
                            .buttonStyle(.df(.secondary, compact: true))
                    } else {
                        Button("开始测试") {
                            if let peer { model.testBluetooth(peer.deviceID, provider: provider) }
                        }
                        .buttonStyle(.df(.primary, compact: true))
                        .disabled(peer == nil)
                        if model.bluetoothVerified, let peer {
                            Button("开启麦克风共享并仅用蓝牙常驻") {
                                model.enableVerifiedBluetooth(peer.deviceID, provider: provider)
                                dismiss()
                            }
                            .buttonStyle(.df(.secondary, compact: true))
                        }
                    }
                }
            }
        }
        .font(DFType.detail)
        .padding(DFSpace.xl)
        .frame(width: 484)
        .onAppear {
            provider = UserDefaults.standard.string(forKey: "df.native.microphone.side") == "provider"
            peerID = model.linkPeer?.deviceID.fingerprint ?? (trusted.count == 1 ? trusted[0].deviceID.fingerprint : "")
        }
        .onChange(of: trusted) { _, peers in
            if peer == nil { peerID = peers.count == 1 ? peers[0].deviceID.fingerprint : "" }
        }
        .onChange(of: peerID) { _, _ in model.stopBluetoothTest(); pairingStatus = "" }
        .onChange(of: provider) { _, _ in model.stopBluetoothTest() }
        .onDisappear { model.stopBluetoothTest() }
    }

    private func pair() {
        model.stopBluetoothTest()
        guard let panel = IOBluetoothPairingController() as IOBluetoothPairingController? else {
            pairingStatus = "无法打开蓝牙配对窗口，请检查蓝牙是否开启。"
            return
        }
        panel.setTitle("DeskFuse 蓝牙配对")
        panel.setDescriptionText("选择对方电脑，并在两端确认配对请求。")
        let response = panel.runModal()
        pairingStatus = response == kIOBluetoothUISuccess
            ? "系统已完成配对，请在两端开始测试。"
            : "配对未完成。请确认另一台电脑已开启蓝牙且可被发现。"
    }
}
