import Combine
import DeskFuseAppSupport
import DeskFuseCore
import Foundation

@MainActor
final class MouseHardwareModel: ObservableObject {
    let manager = HIDPPManager()
    @Published private(set) var revision = 0
    @Published private(set) var busy = false
    @Published private(set) var message: String?
    @Published var deviceIndex = "255"
    @Published var sensorIndex = "0"
    @Published var dpi = "1200"
    @Published var smartShiftThreshold = "50"
    private var operation: Task<Void, Never>?
    private var generation = 0
    var running: Bool { manager.state == .running }
    init() { manager.onChange = { [weak self] in self?.revision += 1 } }
    func start() {
        do { try manager.start(); message = nil } catch { record(error) }
    }
    func stop() {
        generation += 1; operation?.cancel(); manager.stop(); message = nil
    }
    func attach(_ endpoint: UUID) {
        run {
            guard let index = UInt8(self.deviceIndex) else { throw InputWireError.invalidPayload }
            _ = try await self.manager.attachDevice(endpointID: endpoint, deviceIndex: HIDPPDeviceIndex(index))
            return "设备能力已读取"
        }
    }
    func probe(_ endpoint: UUID) {
        run {
            let result = try await self.manager.probeReceiver(endpointID: endpoint)
            return "接收器已读取 \(result.slots.count) 个配对槽位；选择对应地址后读取设备。"
        }
    }
    func readDPI(_ device: HIDPPManagerDeviceStatus) {
        run {
            guard let sensor = UInt8(self.sensorIndex) else { throw InputWireError.invalidPayload }
            let value = try await self.manager.readDPI(endpointID: device.endpointID, deviceIndex: device.deviceIndex, sensorIndex: sensor)
            return "当前 DPI：\(value.dpi)"
        }
    }
    func writeDPI(_ device: HIDPPManagerDeviceStatus) {
        run {
            guard let sensor = UInt8(self.sensorIndex), let dpi = UInt16(self.dpi) else { throw InputWireError.invalidPayload }
            let value = try await self.manager.writeDPI(endpointID: device.endpointID, deviceIndex: device.deviceIndex, sensorIndex: sensor, dpi: dpi)
            return "已回读 DPI：\(value.value.readback.dpi)"
        }
    }
    func readWheel(_ device: HIDPPManagerDeviceStatus) {
        run {
            let value = try await self.manager.readSmartShift(endpointID: device.endpointID, deviceIndex: device.deviceIndex)
            return "滚轮模式：\(value.wheelMode == .ratchet ? "刻度" : "自由")，SmartShift：\(value.autoDisengage)"
        }
    }
    func writeWheel(_ device: HIDPPManagerDeviceStatus, freeSpin: Bool) {
        run {
            guard let threshold = UInt8(self.smartShiftThreshold),
                  let patch = HIDPPSmartShiftPatch(wheelMode: freeSpin ? .freeSpin : .ratchet, autoDisengage: threshold) else { throw InputWireError.invalidPayload }
            let value = try await self.manager.writeSmartShift(endpointID: device.endpointID, deviceIndex: device.deviceIndex, patch: patch)
            return "已回读 SmartShift：\(value.value.readback.autoDisengage)"
        }
    }
    func hiRes(_ device: HIDPPManagerDeviceStatus, high: Bool?) {
        run {
            let current = try await self.manager.readHiResWheel(endpointID: device.endpointID, deviceIndex: device.deviceIndex)
            guard let high else { return "高精度滚轮：\(current.resolution == .high ? "开" : "关")" }
            // Preserve hardware inversion and keep the normal HID event target.
            // Software notifications require the unopened recovery gate.
            let mode = HIDPPHiResWheelMode(target: .hid, resolution: high ? .high : .low, isInverted: current.isInverted)
            let value = try await self.manager.writeHiResWheel(endpointID: device.endpointID, deviceIndex: device.deviceIndex, mode: mode)
            return "已回读高精度滚轮：\(value.value.readback.resolution == .high ? "开" : "关")"
        }
    }
    private func run(_ body: @escaping @MainActor () async throws -> String) {
        guard !busy, running else { return }
        busy = true; message = nil
        let expected = generation
        operation = Task {
            defer { self.busy = false; self.operation = nil }
            do {
                let result = try await body()
                guard self.generation == expected, !Task.isCancelled else { return }
                self.message = result
            } catch { if self.generation == expected { self.record(error) } }
        }
    }
    private func record(_ error: any Error) {
        message = "设备操作未完成：\(String(describing: error).prefix(512))。可停止后重新启用；仍失败时复制诊断反馈。"
    }
}
