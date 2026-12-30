import AppKit
import DeskFuseAppSupport
import DeskFuseCore
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Live HID++ Telemetry & Hardware Controls

@MainActor
final class MouseHardwareLiveController: ObservableObject {
    @Published private(set) var attachedDevice: HIDPPManagerDeviceStatus?
    @Published private(set) var dpiLevels: HIDPPDPILevels?
    @Published private(set) var dpiSetting: HIDPPDPISetting?
    @Published private(set) var smartShift: HIDPPSmartShiftConfiguration?
    @Published private(set) var hiResCapability: HIDPPHiResWheelCapability?
    @Published private(set) var hiResMode: HIDPPHiResWheelMode?
    @Published private(set) var writing = false
    @Published private(set) var error: String? {
        didSet { DFLog.change("mouse-inspector", "error", from: oldValue, to: error, level: .warning) }
    }
    @Published private(set) var driverConflictNames: [String] = []

    private var activeAddress: MouseDeviceOption.Address?
    private var revision = 0

    var supportsFeelControls: Bool {
        dpiSetting != nil || hiResMode != nil
    }

    var supportsSmartShift: Bool {
        smartShift != nil
    }

    func reset() {
        activeAddress = nil
        attachedDevice = nil
        dpiLevels = nil
        dpiSetting = nil
        smartShift = nil
        hiResCapability = nil
        hiResMode = nil
        writing = false
        error = nil
        driverConflictNames = []
    }

    func observe(
        address: MouseDeviceOption.Address?,
        model: MousePhotoModel?,
        hardware: MouseHardwareModel
    ) async {
        guard let address else {
            reset()
            return
        }
        if activeAddress != address {
            reset()
            activeAddress = address
        }

        while !Task.isCancelled {
            let expected = revision
            if !writing, !hardware.helperRunning, hardware.running {
                await refreshOnce(address: address, model: model, manager: hardware.manager, expectedRevision: expected)
            }
            try? await Task.sleep(for: .seconds(4))
        }
    }

    private func refreshOnce(
        address: MouseDeviceOption.Address,
        model: MousePhotoModel?,
        manager: HIDPPManager,
        expectedRevision: Int
    ) async {
        driverConflictNames = manager.driverConflict.drivers.map(\.rawValue).sorted()

        var device = manager.devices.first {
            $0.endpointID == address.endpoint && $0.deviceIndex == address.index
        }
        if device == nil {
            device = try? await manager.attachDevice(endpointID: address.endpoint, deviceIndex: address.index)
        }
        guard !Task.isCancelled, activeAddress == address, revision == expectedRevision, !writing else { return }
        attachedDevice = device
        driverConflictNames = manager.driverConflict.drivers.map(\.rawValue).sorted()

        guard let device else {
            // Fall back to direct wheel mode read if attach did not complete.
            if model != .g502Lightspeed,
               let wheel = try? await manager.mouseWheelMode(
                   endpointID: address.endpoint,
                   deviceIndex: address.index,
                   deviceName: address.name
               ),
               !Task.isCancelled, activeAddress == address, revision == expectedRevision, !writing {
                smartShift = try? HIDPPSmartShiftConfiguration(
                    wheelMode: wheel,
                    autoDisengage: 255,
                    autoDisengageDefault: 255
                )
            }
            return
        }

        if device.capabilities.dpiAvailable {
            if dpiLevels == nil {
                dpiLevels = try? await manager.dpiLevels(
                    endpointID: address.endpoint,
                    deviceIndex: address.index,
                    sensorIndex: 0
                )
            }
            if let current = try? await manager.readDPI(
                endpointID: address.endpoint,
                deviceIndex: address.index,
                sensorIndex: 0
            ), !Task.isCancelled, activeAddress == address, revision == expectedRevision, !writing {
                dpiSetting = current
            }
        }

        if device.capabilities.smartShiftAvailable, model != .g502Lightspeed {
            if let config = try? await manager.readSmartShift(
                endpointID: address.endpoint,
                deviceIndex: address.index
            ), !Task.isCancelled, activeAddress == address, revision == expectedRevision, !writing {
                smartShift = config
            }
        }

        if device.capabilities.hiResWheelAvailable {
            if hiResCapability == nil {
                hiResCapability = try? await manager.hiResWheelCapability(
                    endpointID: address.endpoint,
                    deviceIndex: address.index
                )
            }
            if let mode = try? await manager.readHiResWheel(
                endpointID: address.endpoint,
                deviceIndex: address.index
            ), !Task.isCancelled, activeAddress == address, revision == expectedRevision, !writing {
                hiResMode = mode
            }
        }
    }

    func setDPI(_ dpi: UInt16, address: MouseDeviceOption.Address, manager: HIDPPManager) async {
        guard !writing else { return }
        revision += 1
        writing = true
        error = nil
        defer { writing = false }
        do {
            let receipt = try await manager.writeDPI(
                endpointID: address.endpoint,
                deviceIndex: address.index,
                sensorIndex: 0,
                dpi: dpi
            )
            dpiSetting = receipt.value.readback
        } catch HIDPPManagerError.officialDriverConflict {
            error = "Logitech 官方驱动正在管理鼠标，请在驱动中调整或退出驱动后重试。"
        } catch {
            self.error = "指针 DPI 未能确认写入，请确认鼠标已连接后重试。"
        }
    }

    func setWheelMode(_ mode: HIDPPWheelMode, address: MouseDeviceOption.Address, manager: HIDPPManager) async {
        guard !writing, activeAddress == address else { return }
        revision += 1
        writing = true
        error = nil
        defer { writing = false }
        do {
            if attachedDevice?.capabilities.smartShiftAvailable == true,
               let patch = HIDPPSmartShiftPatch(wheelMode: mode) {
                let receipt = try await manager.writeSmartShift(
                    endpointID: address.endpoint,
                    deviceIndex: address.index,
                    patch: patch
                )
                smartShift = receipt.value.readback
            } else if let readback = try await manager.mouseWheelMode(
                endpointID: address.endpoint,
                deviceIndex: address.index,
                deviceName: address.name,
                setting: mode
            ) {
                smartShift = try? HIDPPSmartShiftConfiguration(
                    wheelMode: readback,
                    autoDisengage: smartShift?.autoDisengage ?? 255,
                    autoDisengageDefault: smartShift?.autoDisengageDefault ?? 255
                )
            }
        } catch HIDPPManagerError.officialDriverConflict {
            error = "Logitech 官方驱动正在管理滚轮，请在驱动中切换或退出驱动后重试。"
        } catch {
            self.error = "滚轮模式未能确认写入，请确认鼠标已连接后重试。"
        }
    }

    func setSmartShiftAutoDisengage(_ value: UInt8, address: MouseDeviceOption.Address, manager: HIDPPManager) async {
        guard !writing, let patch = HIDPPSmartShiftPatch(autoDisengage: value) else { return }
        revision += 1
        writing = true
        error = nil
        defer { writing = false }
        do {
            let receipt = try await manager.writeSmartShift(
                endpointID: address.endpoint,
                deviceIndex: address.index,
                patch: patch
            )
            smartShift = receipt.value.readback
        } catch HIDPPManagerError.officialDriverConflict {
            error = "Logitech 官方驱动正在管理 SmartShift，请退出驱动后重试。"
        } catch {
            self.error = "SmartShift 参数未能确认写入，请重试。"
        }
    }

    func setHiRes(high: Bool, address: MouseDeviceOption.Address, manager: HIDPPManager) async {
        guard !writing else { return }
        revision += 1
        writing = true
        error = nil
        defer { writing = false }
        do {
            let current = try await manager.readHiResWheel(
                endpointID: address.endpoint,
                deviceIndex: address.index
            )
            // Keep normal HID target so wheel scroll remains safe without recovery gate.
            let next = HIDPPHiResWheelMode(
                target: .hid,
                resolution: high ? .high : .low,
                isInverted: current.isInverted
            )
            let receipt = try await manager.writeHiResWheel(
                endpointID: address.endpoint,
                deviceIndex: address.index,
                mode: next
            )
            hiResMode = receipt.value.readback
        } catch HIDPPManagerError.officialDriverConflict {
            error = "Logitech 官方驱动正在管理滚轮，请退出驱动后重试。"
        } catch {
            self.error = "高精度滚轮设置未能确认写入，请重试。"
        }
    }
}

// MARK: - Action Definitions & Categorized Picker Popover

enum MouseActionCatalog {
    struct Choice: Identifiable {
        let title: String
        let intent: MouseActionIntent
        var id: String { title }
        init(_ title: String, _ intent: MouseActionIntent) {
            self.title = title
            self.intent = intent
        }
    }

    static let buttons: [Choice] = [
        .init("主键点击", .mouseButton(0)),
        .init("副键点击", .mouseButton(1)),
        .init("中键点击", .mouseButton(2)),
    ]

    static let navigation: [Choice] = [
        .init("后退", .back),
        .init("前进", .forward),
        .init("调度中心", .missionControl),
        .init("应用窗口", .keyChord([224, 81])),
        .init("向左切换桌面", .switchDesktopLeft),
        .init("向右切换桌面", .switchDesktopRight),
        .init("显示桌面（F11）", .keyChord([68])),
    ]

    static let editing: [Choice] = [
        .init("复制", .copy),
        .init("粘贴", .paste),
        .init("剪切", .cut),
        .init("全选", .selectAll),
        .init("撤销", .undo),
        .init("重做", .redo),
        .init("查找", .find),
        .init("保存", .save),
        .init("关闭窗口", .keyChord([227, 26])),
    ]

    static let allPresets: [Choice] = buttons + navigation + editing

    static func title(_ action: MouseActionIntent) -> String {
        if let choice = allPresets.first(where: { $0.intent == action }) { return choice.title }
        switch action {
        case .none: return "停用此按键"
        case .scroll: return "滚动"
        case .workflow: return "运行工作流"
        case let .mouseButton(button): return "按钮 \(Int(button) + 1)"
        case let .keyChord(keys): return shortcutTitle(keys)
        default: return "自定义动作"
        }
    }

    private static func shortcutTitle(_ keys: [UInt16]) -> String {
        let symbols: [UInt16: String] = [
            40: "↩", 41: "Esc", 42: "⌫", 43: "⇥", 44: "空格",
            79: "→", 80: "←", 81: "↓", 82: "↑",
            224: "⌃", 225: "⇧", 226: "⌥", 227: "⌘",
            228: "⌃", 229: "⇧", 230: "⌥", 231: "⌘",
        ]
        return keys.map { key in
            if let symbol = symbols[key] { return symbol }
            if (4...29).contains(key), let letter = UnicodeScalar(Int(key) + 61) { return String(letter) }
            if (30...39).contains(key) { return String((Int(key) - 29) % 10) }
            if (58...69).contains(key) { return "F\(key - 57)" }
            return "键 \(key)"
        }.joined()
    }
}

struct MouseActionPickerPopover: View {
    let controls: [MousePhotoModel.Control]
    let scopeName: String?
    let directMapping: (MousePhotoModel.Control) -> MouseActionIntent?
    let globalMapping: (MousePhotoModel.Control) -> MouseActionIntent?
    let state: (MousePhotoModel.Control) -> MousePhotoModel.MappingState
    let requiresGlobalMXFirst: (MousePhotoModel.Control) -> Bool
    let allowsDisable: (MousePhotoModel.Control) -> Bool
    let enabled: Bool
    let save: (MousePhotoModel.Control, MouseActionIntent?) -> Void
    let record: (MousePhotoModel.Control) -> Void
    let switchToGlobal: () -> Void

    @State private var selectedControlID: UInt16?
    @State private var hoveredRowID: String?
    @Environment(\.colorScheme) private var scheme

    private var control: MousePhotoModel.Control {
        controls.first { $0.id == selectedControlID } ?? controls[0]
    }

    var body: some View {
        VStack(alignment: .leading, spacing: DFSpace.s) {
            header

            if !enabled {
                Text("正在读取或保存配置…")
                    .font(DFType.caption)
                    .dfSecondaryText()
                    .padding(.vertical, DFSpace.s)
            } else if requiresGlobalMXFirst(control) {
                VStack(alignment: .leading, spacing: DFSpace.s) {
                    Text("实体扩展键需先在「所有 App」中配置动作，才能按应用单独覆盖。")
                        .font(DFType.detail)
                        .dfSecondaryText()
                        .fixedSize(horizontal: false, vertical: true)
                    if let action = directMapping(control) {
                        Text("此应用保留了未生效动作：\(MouseActionCatalog.title(action))")
                            .font(DFType.caption)
                            .dfSecondaryText()
                    }
                    HStack(spacing: DFSpace.s) {
                        Button("前往「所有 App」配置", action: switchToGlobal)
                            .buttonStyle(.df(.secondary, compact: true))
                        if directMapping(control) != nil {
                            Button("清除", role: .destructive) { save(control, nil) }
                                .buttonStyle(.df(.destructive, compact: true))
                        }
                    }
                }
                .padding(.vertical, DFSpace.xs)
            } else if !state(control).allowsNewMapping {
                VStack(alignment: .leading, spacing: DFSpace.s) {
                    Text("暂不支持改键。按下这颗键仍执行鼠标原有功能。")
                        .font(DFType.detail)
                        .dfSecondaryText()
                        .fixedSize(horizontal: false, vertical: true)
                    if let action = directMapping(control) {
                        Text("已保存但未生效：\(MouseActionCatalog.title(action))")
                            .font(DFType.caption)
                            .dfSecondaryText()
                        Button("清除已保存的动作", role: .destructive) { save(control, nil) }
                            .buttonStyle(.df(.destructive, compact: true))
                    }
                }
                .padding(.vertical, DFSpace.xs)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: DFSpace.xxs) {
                        if !allowsDisable(control) {
                            Text("此实体键会保留鼠标原有功能，按下时额外触发所选动作。")
                                .font(DFType.tiny)
                                .dfSecondaryText()
                                .fixedSize(horizontal: false, vertical: true)
                                .padding(.horizontal, DFSpace.s)
                                .padding(.bottom, DFSpace.xs)
                        }
                        defaultRow
                        if allowsDisable(control) {
                            actionRow("停用此按键", id: "disable", action: MouseActionIntent.none)
                        }

                        if let current = directMapping(control),
                           !MouseActionCatalog.allPresets.contains(where: { $0.intent == current }),
                           current != .none {
                            sectionTitle("当前快捷键")
                            actionRow(MouseActionCatalog.title(current), id: "custom-active", action: current)
                        }

                        sectionTitle("系统导航")
                        ForEach(MouseActionCatalog.navigation) { choice in
                            actionRow(choice.title, id: "nav-\(choice.id)", action: choice.intent)
                        }

                        sectionTitle("编辑常用")
                        ForEach(MouseActionCatalog.editing) { choice in
                            actionRow(choice.title, id: "edit-\(choice.id)", action: choice.intent)
                        }

                        if control.standard {
                            sectionTitle("鼠标点击")
                            ForEach(MouseActionCatalog.buttons) { choice in
                                actionRow(choice.title, id: "btn-\(choice.id)", action: choice.intent)
                            }
                        }
                    }
                    .padding(.vertical, DFSpace.xxs)
                }
                .frame(height: 296)

                DFDivider()

                Button {
                    record(control)
                } label: {
                    HStack(spacing: DFSpace.s) {
                        DFIcon(.keyboard, size: 14)
                            .foregroundStyle(DFPalette.accent)
                        Text("录制快捷键…")
                            .font(DFType.bodyMedium)
                        Spacer()
                        Text("自定义")
                            .font(DFType.caption)
                            .dfSecondaryText()
                    }
                    .padding(.horizontal, DFSpace.s)
                    .frame(height: 30)
                    .background(
                        hoveredRowID == "record-shortcut" ? DFPalette.control(scheme) : Color.clear,
                        in: RoundedRectangle(cornerRadius: DFRadius.badge, style: .continuous)
                    )
                    .contentShape(RoundedRectangle(cornerRadius: DFRadius.badge, style: .continuous))
                }
                .buttonStyle(.plain)
                .onHover { inside in
                    hoveredRowID = inside ? "record-shortcut" : (hoveredRowID == "record-shortcut" ? nil : hoveredRowID)
                }
            }
        }
        .padding(DFSpace.m)
        .frame(width: controls.count > 1 ? 308 : 252)
    }

    @ViewBuilder
    private var header: some View {
        VStack(alignment: .leading, spacing: DFSpace.xs) {
            HStack(spacing: DFSpace.s) {
                Text(controls.count > 1 ? "滚轮按键" : (control.id == 2 ? "中键" : control.title))
                    .font(DFType.bodyMedium.weight(.semibold))
                Spacer(minLength: DFSpace.xs)
                if let scopeName {
                    DFBadge(text: scopeName, tone: .accent)
                }
            }
            if controls.count > 1 {
                DFSegmented(
                    options: controls.map { (value: $0.id, title: $0.title) },
                    selection: Binding(get: { control.id }, set: { selectedControlID = $0 })
                )
            }
        }
    }

    private var defaultRow: some View {
        let label: String
        let subtitle: String?
        if scopeName != nil {
            label = "跟随默认"
            if let inherited = globalMapping(control) {
                subtitle = MouseActionCatalog.title(inherited)
            } else {
                subtitle = "原始功能"
            }
        } else {
            label = "跟随默认"
            subtitle = "保持原始功能"
        }
        return actionRow(label, subtitle: subtitle, id: "default", action: nil)
    }

    private func sectionTitle(_ title: String) -> some View {
        Text(title)
            .font(DFType.tiny.weight(.semibold))
            .dfSecondaryText()
            .padding(.horizontal, DFSpace.s)
            .padding(.top, DFSpace.s)
            .padding(.bottom, DFSpace.xxs)
    }

    private func actionRow(
        _ label: String,
        subtitle: String? = nil,
        id: String,
        action: MouseActionIntent?
    ) -> some View {
        let active = directMapping(control) == action
        let hovered = hoveredRowID == id
        let shape = RoundedRectangle(cornerRadius: DFRadius.badge, style: .continuous)

        return Button {
            save(control, action)
        } label: {
            HStack(spacing: DFSpace.s) {
                Text(label)
                    .font(active ? DFType.bodyMedium : DFType.body)
                    .foregroundStyle(active ? DFPalette.accent : Color.primary)
                    .lineLimit(1)
                Spacer(minLength: DFSpace.xs)
                if let subtitle {
                    Text(subtitle)
                        .font(DFType.caption)
                        .dfSecondaryText()
                        .lineLimit(1)
                }
                if active {
                    DFIcon(.check, size: 13)
                        .foregroundStyle(DFPalette.accent)
                }
            }
            .padding(.horizontal, DFSpace.s)
            .frame(height: 28)
            .background(
                active ? DFPalette.accentSoft : (hovered ? DFPalette.control(scheme) : Color.clear),
                in: shape
            )
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .onHover { inside in
            hoveredRowID = inside ? id : (hoveredRowID == id ? nil : hoveredRowID)
        }
    }
}

// MARK: - Shortcut Recorder Sheet

struct MouseShortcutRecordingSheet: View {
    let control: MousePhotoModel.Control
    let scopeName: String?
    let record: (MouseActionIntent) -> Void
    let cancel: () -> Void
    @State private var capture = ForegroundShortcutCapture()
    @State private var invalid = false

    var body: some View {
        VStack(alignment: .leading, spacing: DFSpace.m) {
            HStack(spacing: DFSpace.s) {
                Text("录制快捷键 · \(control.id == 2 ? "中键" : control.title)")
                    .font(DFType.title)
                if let scopeName {
                    DFBadge(text: scopeName, tone: .accent)
                }
            }
            Text(invalid ? "无法识别这个按键，请换一组快捷键。" : "按下要绑定的快捷键组合，或按 Esc 取消。")
                .font(DFType.body)
                .dfSecondaryText()
            HStack {
                Spacer()
                Button("取消", action: cancel)
                    .buttonStyle(.df(.secondary, compact: true))
            }
        }
        .padding(DFSpace.xl)
        .frame(width: 380, alignment: .leading)
        .onAppear {
            capture.start(handle)
        }
        .onDisappear {
            capture.stop()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in
            capture.stop()
            cancel()
        }
    }

    private func handle(_ event: NSEvent) {
        let flags = event.modifierFlags
        let modifiers: [(NSEvent.ModifierFlags, UInt16)] = [
            (.control, 224), (.shift, 225), (.option, 226), (.command, 227),
        ]
        let keys = modifiers.compactMap { flags.contains($0.0) ? $0.1 : nil }
        if event.keyCode == 53 && keys.isEmpty { cancel(); return }
        guard let key = MacHIDKeyMap.usageToVirtualKey.keys.sorted().first(where: {
            $0 < 224 && MacHIDKeyMap.usageToVirtualKey[$0] == event.keyCode
        }) else {
            invalid = true
            return
        }
        record(.keyChord(keys + [key]))
    }
}

// MARK: - Bottom Dock Popovers (Feel / SmartShift / Device Info / Sync)

struct MouseDPIEdit {
    private(set) var draft: UInt16?

    mutating func begin(current: UInt16) {
        draft = current
    }

    mutating func change(_ raw: Double, range: HIDPPDPILevels.Range, current: UInt16) -> UInt16? {
        let bounded = min(Double(range.high), max(Double(range.low), raw))
        let steps = ((bounded - Double(range.low)) / Double(range.step)).rounded()
        let target = range.low + UInt16(steps) * range.step
        // Keyboard and accessibility changes can arrive without a drag session.
        guard draft != nil else { return target == current ? nil : target }
        draft = target
        return nil
    }

    mutating func end(current: UInt16) -> UInt16? {
        defer { draft = nil }
        guard let draft, draft != current else { return nil }
        return draft
    }
}

struct MouseFeelPopover: View {
    let address: MouseDeviceOption.Address
    let model: MousePhotoModel?
    @ObservedObject var live: MouseHardwareLiveController
    let manager: HIDPPManager

    @State private var dpiEdit = MouseDPIEdit()

    private var commonPresets: [UInt16] {
        guard let levels = live.dpiLevels else { return [] }
        if let list = levels.list { return list }
        let candidates: [UInt16] = [800, 1000, 1200, 1600, 2400, 3200, 4000]
        return candidates.filter { levels.contains($0) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: DFSpace.m) {
            HStack {
                Text("手感与指针").font(DFType.title)
                Spacer()
                if live.writing {
                    ProgressView().controlSize(.small).accessibilityLabel("正在写入鼠标设置")
                }
            }

            if let setting = live.dpiSetting {
                VStack(alignment: .leading, spacing: DFSpace.s) {
                    HStack {
                        Text("指针灵敏度").font(DFType.bodyMedium)
                        Spacer()
                        Text("\(Int(dpiEdit.draft ?? setting.dpi).formatted()) DPI")
                            .font(DFType.monoStrong)
                            .foregroundStyle(DFPalette.accent)
                            .monospacedDigit()
                    }

                    if let range = live.dpiLevels?.range, range.high > range.low {
                        // Snap in the binding only. Slider's step draws a tick for every DPI level.
                        Slider(
                            value: Binding(
                                get: { Double(dpiEdit.draft ?? setting.dpi) },
                                set: { raw in
                                    if let target = dpiEdit.change(raw, range: range, current: setting.dpi) {
                                        Task { await live.setDPI(target, address: address, manager: manager) }
                                    }
                                }
                            ),
                            in: Double(range.low)...Double(range.high),
                            onEditingChanged: { editing in
                                if editing {
                                    dpiEdit.begin(current: setting.dpi)
                                } else if let target = dpiEdit.end(current: setting.dpi) {
                                    Task { await live.setDPI(target, address: address, manager: manager) }
                                }
                            }
                        )
                        .disabled(live.writing)
                    }

                    if !commonPresets.isEmpty {
                        HStack(spacing: DFSpace.xs) {
                            ForEach(commonPresets.prefix(5), id: \.self) { value in
                                let active = setting.dpi == value
                                Button {
                                    Task { await live.setDPI(value, address: address, manager: manager) }
                                } label: {
                                    Text("\(value)")
                                        .font(DFType.caption.weight(.medium))
                                        .monospacedDigit()
                                        .foregroundStyle(active ? Color.white : Color.primary)
                                        .padding(.horizontal, DFSpace.s)
                                        .frame(height: 24)
                                        .background(
                                            active ? DFPalette.accentFill : Color.primary.opacity(DFOpacity.faint),
                                            in: Capsule()
                                        )
                                        .contentShape(Capsule())
                                }
                                .buttonStyle(.plain)
                                .disabled(live.writing)
                            }
                        }
                    }
                }
            }

            if let hiRes = live.hiResMode {
                if live.dpiSetting != nil { DFDivider() }
                DFSettingRow(
                    title: "高精度滚轮",
                    detail: "启用后滚轮输出更细腻的滚动步进"
                ) {
                    Toggle("", isOn: Binding(
                        get: { hiRes.resolution == .high },
                        set: { value in
                            Task { await live.setHiRes(high: value, address: address, manager: manager) }
                        }
                    ))
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .disabled(live.writing)
                    .accessibilityLabel("高精度滚轮")
                }
            }

            if model == .g502Lightspeed {
                Text("G502 的滚轮棘轮/自由模式由鼠标顶部的机械键切换。")
                    .font(DFType.caption)
                    .dfSecondaryText()
                    .fixedSize(horizontal: false, vertical: true)
            }

            if let error = live.error {
                Text(error)
                    .font(DFType.caption)
                    .foregroundStyle(DFPalette.warning)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(DFSpace.l)
        .frame(width: 320, alignment: .leading)
        .onChange(of: address) { _, _ in dpiEdit = MouseDPIEdit() }
    }
}

struct MouseSmartShiftPopover: View {
    let address: MouseDeviceOption.Address
    @ObservedObject var live: MouseHardwareLiveController
    let manager: HIDPPManager

    @State private var draftThreshold: Double = 20
    @State private var draggingThreshold = false

    private var smartShiftEnabled: Bool {
        guard let config = live.smartShift else { return false }
        return config.autoDisengage < 255
    }

    var body: some View {
        VStack(alignment: .leading, spacing: DFSpace.m) {
            HStack {
                Text("滚轮与 SmartShift").font(DFType.title)
                Spacer()
                if live.writing {
                    ProgressView().controlSize(.small).accessibilityLabel("正在写入滚轮设置")
                }
            }

            if let config = live.smartShift {
                VStack(alignment: .leading, spacing: DFSpace.s) {
                    Text("滚轮模式").font(DFType.bodyMedium)
                    DFSegmented(
                        options: [(.freeSpin, "自由滚动"), (.ratchet, "棘轮")],
                        selection: Binding(
                            get: { config.wheelMode },
                            set: { next in
                                Task { await live.setWheelMode(next, address: address, manager: manager) }
                            }
                        )
                    )
                    .disabled(live.writing)
                }

                if live.attachedDevice?.capabilities.smartShiftAvailable == true {
                    DFDivider()

                    DFSettingRow(
                        title: "自动切换自由滚动",
                        detail: "快速拨动滚轮时自动从棘轮切到自由滚动"
                    ) {
                        Toggle("", isOn: Binding(
                            get: { smartShiftEnabled },
                            set: { on in
                                let target: UInt8
                                if on {
                                    let fallback = config.autoDisengageDefault < 255 ? config.autoDisengageDefault : 20
                                    target = max(1, min(50, fallback))
                                } else {
                                    target = 255
                                }
                                Task { await live.setSmartShiftAutoDisengage(target, address: address, manager: manager) }
                            }
                        ))
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .controlSize(.small)
                        .disabled(live.writing)
                        .accessibilityLabel("自动切换自由滚动")
                    }

                    if smartShiftEnabled {
                        VStack(alignment: .leading, spacing: DFSpace.xs) {
                            HStack {
                                Text("切换灵敏度").font(DFType.caption).dfSecondaryText()
                                Spacer()
                                Text("\(Int((draggingThreshold ? draftThreshold : Double(min(50, config.autoDisengage))).rounded()))")
                                    .font(DFType.monoStrong)
                                    .monospacedDigit()
                            }
                            Slider(
                                value: Binding(
                                    get: { draggingThreshold ? draftThreshold : Double(min(50, config.autoDisengage)) },
                                    set: { draftThreshold = $0.rounded() }
                                ),
                                in: 1...50,
                                step: 1,
                                onEditingChanged: { editing in
                                    draggingThreshold = editing
                                    if !editing {
                                        let target = UInt8(max(1, min(50, Int(draftThreshold.rounded()))))
                                        if target != config.autoDisengage {
                                            Task { await live.setSmartShiftAutoDisengage(target, address: address, manager: manager) }
                                        }
                                    }
                                }
                            )
                            .disabled(live.writing)
                            HStack {
                                Text("更易触发").font(DFType.tiny).dfSecondaryText()
                                Spacer()
                                Text("更稳重").font(DFType.tiny).dfSecondaryText()
                            }
                        }
                    }
                }
            }

            if let error = live.error {
                Text(error)
                    .font(DFType.caption)
                    .foregroundStyle(DFPalette.warning)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(DFSpace.l)
        .frame(width: 316, alignment: .leading)
        .onAppear {
            if let value = live.smartShift?.autoDisengage, value < 255 {
                draftThreshold = Double(min(50, value))
            }
        }
        .onChange(of: live.smartShift?.autoDisengage) { _, newValue in
            if !draggingThreshold, let newValue, newValue < 255 {
                draftThreshold = Double(min(50, newValue))
            }
        }
    }
}

struct MouseWheelPopover: View {
    @ObservedObject var profiles: MouseProfilesModel
    let onWheelToggle: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: DFSpace.m) {
            VStack(alignment: .leading, spacing: DFSpace.xxs) {
                Text("鼠标滚轮").font(DFType.title)
                Text("仅作用于外接鼠标滚轮，不影响触控板。")
                    .font(DFType.caption)
                    .dfSecondaryText()
            }

            VStack(spacing: DFSpace.m) {
                DFSettingRow(
                    title: "反转方向",
                    detail: "反转鼠标滚轮上下滚动方向"
                ) {
                    Toggle("", isOn: Binding(
                        get: { profiles.reverseWheel },
                        set: { value in
                            profiles.setReverseWheel(value)
                            if value { onWheelToggle() }
                        }
                    ))
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .accessibilityLabel("反转鼠标滚轮方向")
                }

                DFDivider()

                DFSettingRow(
                    title: "平滑滚动",
                    detail: "将离散滚轮刻度转为连续平滑滚动"
                ) {
                    Toggle("", isOn: Binding(
                        get: { profiles.smoothWheel },
                        set: { value in
                            profiles.setSmoothWheel(value)
                            if value { onWheelToggle() }
                        }
                    ))
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .accessibilityLabel("启用鼠标平滑滚动")
                }
            }
        }
        .padding(DFSpace.l)
        .frame(width: 288, alignment: .leading)
    }
}

struct MouseDeviceInfoPopover: View {
    let mouse: MouseDeviceOption?
    @ObservedObject var profiles: MouseProfilesModel
    @ObservedObject var hardware: MouseHardwareModel
    @ObservedObject var live: MouseHardwareLiveController
    let openPermissions: () -> Void

    private var capabilitiesSummary: String {
        guard let caps = live.attachedDevice?.capabilities else { return "标准 HID 鼠标" }
        var items: [String] = []
        if caps.dpiAvailable { items.append("DPI") }
        if caps.smartShiftAvailable { items.append("SmartShift") }
        if caps.hiResWheelAvailable { items.append("高精度滚轮") }
        if caps.reprogrammableControlsAvailable { items.append("实体扩展键") }
        if caps.mouseButtonSpyAvailable { items.append("实体键监听") }
        return items.isEmpty ? "基础 HID++" : items.joined(separator: " · ")
    }

    private var standardStatusLabel: String {
        switch profiles.standardState {
        case .disabled: profiles.selected?.hasAnyMapping == true ? "已暂停" : "未配置"
        case .idleNoMappings: "已就绪（未配置标准按键）"
        case .active: "已启用"
        case .missingPermissions: "等待输入权限"
        case .secureInputBlocked: "安全输入暂停中"
        case .tapUnavailable: "监听未启动（需重启应用）"
        }
    }

    private var firmwareSummary: String? {
        guard let firmware = live.attachedDevice?.identification?.firmware else { return nil }
        if let main = firmware.first(where: { $0.kind == .mainApplication }) {
            return main.displayVersion
        }
        return firmware.first?.displayVersion
    }

    var body: some View {
        VStack(alignment: .leading, spacing: DFSpace.m) {
            HStack(spacing: DFSpace.s) {
                Text("设备信息").font(DFType.title)
                Spacer()
                DFStatusPill(
                    text: mouse == nil ? "未连接" : "已连接",
                    tone: mouse == nil ? .neutral : .success
                )
            }

            VStack(spacing: 0) {
                DFValueRow(title: "鼠标", value: mouse?.name ?? "通用鼠标")
                DFDivider()
                DFValueRow(
                    title: "标准按键改键",
                    value: standardStatusLabel
                )
                if mouse?.model == .mxMaster3 || hardware.mxRemapActive || hardware.mxRecoveryManifest != nil {
                    DFDivider()
                    DFValueRow(
                        title: "MX 实体键接管",
                        value: hardware.mxRemapActive
                            ? (hardware.mxRemapPressCount > 0 ? "运行中 · 已触发 \(hardware.mxRemapPressCount) 次" : "运行中")
                            : (hardware.mxRecoveryManifest != nil ? "待恢复原有功能" : "未激活")
                    )
                }
                if mouse?.model == .g502Lightspeed || hardware.g502RemapActive {
                    DFDivider()
                    DFValueRow(
                        title: "G502 实体键监听",
                        value: hardware.g502RemapActive
                            ? (hardware.g502RemapPressCount > 0 ? "运行中 · 已触发 \(hardware.g502RemapPressCount) 次" : "运行中")
                            : "未激活"
                    )
                }
                if let attached = live.attachedDevice {
                    DFDivider()
                    DFValueRow(
                        title: "协议",
                        value: "HID++ \(attached.protocolVersion.major).\(attached.protocolVersion.minor)"
                    )
                    if let firmware = firmwareSummary {
                        DFDivider()
                        DFValueRow(title: "固件", value: firmware)
                    }
                    DFDivider()
                    DFValueRow(title: "硬件能力", value: capabilitiesSummary)
                }
            }

            if !live.driverConflictNames.isEmpty {
                DFNotice(
                    tone: .warning,
                    title: "检测到官方驱动运行",
                    message: "当前正在运行 \(live.driverConflictNames.joined(separator: "、"))。实体扩展键由 DeskFuse 强制接管；DPI 等硬件写入暂停以避免冲突。"
                )
            }

            if let error = hardware.mxRemapError ?? hardware.g502RemapError {
                Text(error)
                    .font(DFType.caption)
                    .foregroundStyle(DFPalette.warning)
                    .fixedSize(horizontal: false, vertical: true)
            } else if mouse?.model == .mxMaster3, mouse?.address != nil {
                Text("跨屏控制期间，MX 实体扩展键会自动交还鼠标原有功能。")
                    .font(DFType.caption)
                    .dfSecondaryText()
                    .fixedSize(horizontal: false, vertical: true)
            } else if mouse?.model == .g502Lightspeed, mouse?.address != nil {
                Text("G502 实体扩展键通过 HID++ 监听触发，保留鼠标原有功能。")
                    .font(DFType.caption)
                    .dfSecondaryText()
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack(spacing: DFSpace.s) {
                if hardware.mxRecoveryManifest != nil {
                    Button("重试恢复原有功能", action: hardware.recoverMXRemap)
                        .buttonStyle(.df(.primary, compact: true))
                        .disabled(hardware.busy || hardware.helperRunning)
                }
                if !MacInputEnvironment.cached().canPost || !MacInputEnvironment.cached().listenAccess {
                    Button("检查输入权限", action: openPermissions)
                        .buttonStyle(.df(.secondary, compact: true))
                }
            }
        }
        .padding(DFSpace.l)
        .frame(width: 340, alignment: .leading)
    }
}

struct MouseSyncPopover: View {
    @ObservedObject var profiles: MouseProfilesModel
    let onExport: () -> Void
    let onImport: () -> Void

    private var globalCount: Int {
        profiles.selected?.global.count ?? 0
    }

    private var appCount: Int {
        profiles.selected?.applications.count ?? 0
    }

    var body: some View {
        VStack(alignment: .leading, spacing: DFSpace.m) {
            HStack {
                Text("配置与同步").font(DFType.title)
                Spacer()
                DFStatusPill(
                    text: profiles.selectionAcknowledged ? "对端已确认" : (profiles.canPublish ? "待确认" : "仅本机"),
                    tone: profiles.selectionAcknowledged ? .success : .neutral
                )
            }

            VStack(spacing: 0) {
                DFValueRow(title: "同步状态", value: profiles.status.isEmpty ? "已保存到本机" : profiles.status)
                DFDivider()
                DFValueRow(title: "配置版本", value: profiles.selected.map { "v\($0.version)" } ?? "尚未创建")
                DFDivider()
                DFValueRow(title: "已配置映射", value: "全局 \(globalCount) 项 · 应用 \(appCount) 个")
            }

            HStack(spacing: DFSpace.s) {
                if let profile = profiles.selected, profiles.canPublish {
                    Button("立即同步") { profiles.publish(profile) }
                        .buttonStyle(.df(.primary, compact: true))
                        .disabled(profiles.busy)
                }
                Button("重新读取") { Task { await profiles.refresh() } }
                    .buttonStyle(.df(.secondary, compact: true))
                    .disabled(profiles.busy)
            }

            DFDivider()

            HStack(spacing: DFSpace.s) {
                Button("导出配置…", action: onExport)
                    .buttonStyle(.df(.secondary, compact: true))
                    .disabled(profiles.selected == nil)
                Button("导入配置…", action: onImport)
                    .buttonStyle(.df(.secondary, compact: true))
                    .disabled(profiles.busy || !profiles.loaded)
            }
        }
        .padding(DFSpace.l)
        .frame(width: 332, alignment: .leading)
    }
}

// MARK: - App Scope Picker Popover ("所有 App" + "+")

enum MouseAppResolver {
    struct AppChoice: Identifiable, Equatable {
        let bundleID: String
        let name: String
        let icon: NSImage?
        var id: String { bundleID }
    }

    @MainActor
    static func displayInfo(for bundleID: String) -> AppChoice {
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) {
            let bundle = Bundle(url: url)
            let name = (bundle?.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String)
                ?? (bundle?.object(forInfoDictionaryKey: "CFBundleName") as? String)
                ?? url.deletingPathExtension().lastPathComponent
            let icon = NSWorkspace.shared.icon(forFile: url.path)
            return AppChoice(bundleID: bundleID, name: name, icon: icon)
        }
        let fallback = bundleID.split(separator: ".").last.map(String.init) ?? bundleID
        return AppChoice(bundleID: bundleID, name: fallback, icon: nil)
    }

    @MainActor
    static func runningApps(excluding excluded: Set<String>) -> [AppChoice] {
        let selfBundle = Bundle.main.bundleIdentifier
        var seen = excluded
        if let selfBundle { seen.insert(selfBundle) }
        var result: [AppChoice] = []
        for app in NSWorkspace.shared.runningApplications {
            guard app.activationPolicy == .regular,
                  let bundleID = app.bundleIdentifier,
                  !bundleID.isEmpty,
                  !bundleID.contains(" "),
                  !seen.contains(bundleID) else { continue }
            seen.insert(bundleID)
            let name = app.localizedName ?? displayInfo(for: bundleID).name
            result.append(AppChoice(bundleID: bundleID, name: name, icon: app.icon))
        }
        return result.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }
}

struct MouseAppPickerPopover: View {
    let existingBundleIDs: Set<String>
    let onSelect: (String) -> Void
    let onBrowse: () -> Void
    @State private var hoveredID: String?
    @Environment(\.colorScheme) private var scheme

    private var candidates: [MouseAppResolver.AppChoice] {
        MouseAppResolver.runningApps(excluding: existingBundleIDs)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: DFSpace.s) {
            Text("添加应用专属配置")
                .font(DFType.bodyMedium.weight(.semibold))
            Text("在选定应用处于前台时，自动切换鼠标按键映射。")
                .font(DFType.caption)
                .dfSecondaryText()
                .fixedSize(horizontal: false, vertical: true)

            if candidates.isEmpty {
                Text("当前没有可添加的其他运行中应用，可从应用程序文件夹选取。")
                    .font(DFType.caption)
                    .dfSecondaryText()
                    .padding(.vertical, DFSpace.s)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: DFSpace.xxs) {
                        ForEach(candidates) { app in
                            let shape = RoundedRectangle(cornerRadius: DFRadius.badge, style: .continuous)
                            Button {
                                onSelect(app.bundleID)
                            } label: {
                                HStack(spacing: DFSpace.s) {
                                    if let icon = app.icon {
                                        Image(nsImage: icon)
                                            .resizable()
                                            .frame(width: 20, height: 20)
                                    } else {
                                        DFIcon(.grid, size: 15).dfSecondaryText()
                                            .frame(width: 20, height: 20)
                                    }
                                    Text(app.name)
                                        .font(DFType.body)
                                        .lineLimit(1)
                                    Spacer()
                                }
                                .padding(.horizontal, DFSpace.s)
                                .frame(height: 30)
                                .background(
                                    hoveredID == app.id ? DFPalette.control(scheme) : Color.clear,
                                    in: shape
                                )
                                .contentShape(shape)
                            }
                            .buttonStyle(.plain)
                            .onHover { inside in
                                hoveredID = inside ? app.id : (hoveredID == app.id ? nil : hoveredID)
                            }
                        }
                    }
                }
                .frame(maxHeight: 220)
            }

            DFDivider()

            Button {
                onBrowse()
            } label: {
                HStack(spacing: DFSpace.s) {
                    DFIcon(.folder, size: 14).foregroundStyle(DFPalette.accent)
                    Text("从「应用程序」选取…").font(DFType.bodyMedium)
                    Spacer()
                }
                .padding(.horizontal, DFSpace.s)
                .frame(height: 30)
                .background(
                    hoveredID == "browse-apps" ? DFPalette.control(scheme) : Color.clear,
                    in: RoundedRectangle(cornerRadius: DFRadius.badge, style: .continuous)
                )
                .contentShape(RoundedRectangle(cornerRadius: DFRadius.badge, style: .continuous))
            }
            .buttonStyle(.plain)
            .onHover { inside in
                hoveredID = inside ? "browse-apps" : (hoveredID == "browse-apps" ? nil : hoveredID)
            }
        }
        .padding(DFSpace.m)
        .frame(width: 268)
    }
}
