import DeskFuseCore
import SwiftUI

struct MouseHardwareView: View {
    @ObservedObject var model: MouseHardwareModel
    var body: some View {
        GroupBox("Logitech 鼠标") {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    if model.running { Button("停止设备访问") { model.stop() } }
                    else { Button("启用设备访问") { model.start() }.disabled(model.busy) }
                    if model.busy { ProgressView().controlSize(.small) }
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
                            Text("设备地址 \(device.deviceIndex.rawValue) · HID++ \(device.protocolVersion.major).\(device.protocolVersion.minor)")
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
                    Text("按键接管尚未开放；停止访问不会撤销已应用的 DPI 或滚轮配置。").font(.caption).foregroundStyle(.secondary)
                }
                if let message = model.message { Text(message).textSelection(.enabled) }
            }.frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}
