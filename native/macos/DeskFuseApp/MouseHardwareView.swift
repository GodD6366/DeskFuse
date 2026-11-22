import DeskFuseCore
import SwiftUI

struct MouseHardwareView: View {
    @ObservedObject var model: MouseHardwareModel
    @ObservedObject var profiles: MouseProfilesModel
    var inputReady: Bool

    var body: some View {
        GroupBox("Logitech 鼠标") {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    if model.running { Button("停止设备访问") { model.stop() } }
                    else { Button("启用设备访问") { model.start() }.disabled(model.busy || model.helperRunning) }
                    if model.busy { ProgressView().controlSize(.small) }
                    Spacer()
                    if model.helperRunning { Text(model.helperPhaseDescription).font(.caption).foregroundStyle(.secondary) }
                }
                if model.running {
                    if model.manager.driverConflict.isConflict {
                        Text("检测到其他鼠标驱动，配置写入已停用。退出驱动后重新启用设备访问。").foregroundStyle(.orange)
                    }
                    HStack {
                        TextField("设备地址（直连通常255，接收器1–6）", text: $model.deviceIndex)
                        TextField("传感器", text: $model.sensorIndex).frame(width: 80)
                    }
                    ForEach(model.manager.endpoints) { endpoint in
                        HStack {
                            Text(endpoint.identity.product.isEmpty ? "Logitech HID++" : endpoint.identity.product)
                            Button("读取设备") { model.attach(endpoint.id) }
                            Button("读取 Unifying 槽位") { model.probe(endpoint.id) }
                        }.disabled(model.busy || !endpoint.isOpen)
                    }
                    ForEach(model.manager.receivers, id: \.endpointID) { receiver in
                        ForEach(receiver.snapshot.slots, id: \.slot) { slot in
                            Text("槽位 \(slot.slot)：\(slot.name ?? "Logitech")").font(.caption)
                        }
                    }
                    ForEach(model.manager.devices) { device in
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Text("设备地址 \(device.deviceIndex.rawValue) · HID++ \(device.protocolVersion.major).\(device.protocolVersion.minor)")
                                Button("读取控件表") { model.readControlTable(device) }
                            }
                            if device.capabilities.dpiAvailable {
                                HStack {
                                    TextField("DPI", text: $model.dpi).frame(width: 100)
                                    Button("读取 DPI") { model.readDPI(device) }
                                    Button("应用 DPI") { model.writeDPI(device) }.disabled(!model.manager.isWriteAllowed)
                                }
                            }
                            if device.capabilities.smartShiftAvailable {
                                HStack {
                                    TextField("SmartShift 1–255", text: $model.smartShiftThreshold).frame(width: 150)
                                    Button("读取滚轮") { model.readWheel(device) }
                                    Button("刻度模式") { model.writeWheel(device, freeSpin: false) }.disabled(!model.manager.isWriteAllowed)
                                    Button("自由模式") { model.writeWheel(device, freeSpin: true) }.disabled(!model.manager.isWriteAllowed)
                                }
                            }
                            if device.capabilities.hiResWheelAvailable {
                                HStack {
                                    Button("读取高精度滚轮") { model.hiRes(device, high: nil) }
                                    Button("启用高精度") { model.hiRes(device, high: true) }.disabled(!model.manager.isWriteAllowed)
                                    Button("关闭高精度") { model.hiRes(device, high: false) }.disabled(!model.manager.isWriteAllowed)
                                }
                            }
                        }.disabled(model.busy)
                    }
                }

                Divider()
                hardwareDiversion

                if let message = model.message { Text(message).textSelection(.enabled) }
                if let notice = model.helperNotice {
                    Text(notice).foregroundStyle(.secondary).textSelection(.enabled)
                }
                if let error = model.helperError {
                    Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.orange).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                }
                if let restore = model.restoreSummary {
                    Text(restore).font(.caption).textSelection(.enabled)
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var hardwareDiversion: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("按键接管（开发验收）").font(.headline)
                Text(model.helperPhaseDescription).font(.caption).foregroundStyle(.secondary)
            }
            Text("默认关闭。只有显式点击才会启动 helper；启动前会停止本页的 IOKit 设备访问，避免两个进程同时读写。")
                .font(.caption).foregroundStyle(.secondary)
            Text("当前 profile：\(profiles.selected?.name ?? "无") · \(profiles.selectionAcknowledged ? "对端已 Ack" : "尚未 Ack")；远端控制：\(inputReady ? "已就绪" : "未就绪")")
                .font(.caption)
            if let target = model.helperTarget {
                Text("目标：\(target.summary)").font(.caption)
            }

            if !model.controlRows.isEmpty {
                ScrollView {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(model.controlRows) { row in
                            Toggle(isOn: selectionBinding(row)) {
                                HStack(spacing: 6) {
                                    Text(row.hex).monospaced()
                                    if row.diverted == true { Text("已 divert").foregroundStyle(.orange) }
                                    if row.virtual { Text("virtual") }
                                    if row.persistent { Text("persistent") }
                                    if row.supportsRawXY { Text("rawXY") }
                                    if row.canSelect { Text("可临时接管").foregroundStyle(.secondary) }
                                    else if row.diverted == false { Text("不可接管").foregroundStyle(.secondary) }
                                }
                            }
                            .disabled(!row.canSelect || model.helperRunning || model.busy)
                        }
                    }
                }
                .frame(maxHeight: 180)
                Text("仅勾选临时 divert 干净、非 persistent/rawXY/remap 的控件。arm 后修改选择需要先 stop。")
                    .font(.caption).foregroundStyle(.secondary)
            }

            HStack {
                Button("启动 helper（只读准备）") { model.prepareHelper() }
                    .disabled(model.busy || !model.running || model.helperRunning || model.helperTarget == nil
                        || model.selectedControlIDs.isEmpty || !profiles.selectionAcknowledged || !inputReady)
                Button("arm（写入 Divert）") { model.armHelper() }
                    .disabled(model.busy || model.helper.phase != .preparing || !profiles.selectionAcknowledged || !inputReady)
                Button("查询状态") { model.requestHelperStatus() }
                    .disabled(model.busy || !model.helperRunning)
                Button("停止并等待恢复") { model.stopHelper() }
                    .disabled(!model.helperRunning || model.helper.phase == .inspecting)
                if let manifest = model.recoveryManifestPath,
                   !model.helperRunning,
                   model.helper.restoreReceipt?.restored != true
                {
                    Button("按 manifest 恢复") { model.requestRecovery(for: manifest) }
                        .disabled(model.busy)
                }
            }
            Text("arm 会临时接管所选物理按键；只有在你仍能保持远端控制并随时返回本机时才继续。")
                .font(.caption).foregroundStyle(.orange)
            if let receipt = model.helper.restoreReceipt {
                VStack(alignment: .leading, spacing: 2) {
                    Text("恢复 receipt：\(receipt.restored ? "已回读验证" : "未验证") · \(receipt.reason)")
                        .font(.caption)
                    ForEach(receipt.results, id: \.controlID) { result in
                        Text("\(String(format: "0x%04x", result.controlID)) · \(result.outcome) · \(result.detail)")
                            .font(.caption2).foregroundStyle(.secondary)
                    }
                }
            }

            Text("生产 evidence 入口：`armManagedDivert(evidence:device:)` 已接线，必须传入完整 HIDPPRecoveryEvidence；当前没有已验证证据，因此不提供 UI 按钮。")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private func selectionBinding(_ row: MouseControlRow) -> Binding<Bool> {
        Binding(
            get: { model.selectedControlIDs.contains(row.controlID) },
            set: { selected in
                guard row.canSelect else { return }
                if selected { model.selectedControlIDs.insert(row.controlID) }
                else { model.selectedControlIDs.remove(row.controlID) }
            }
        )
    }
}
