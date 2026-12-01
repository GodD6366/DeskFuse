import AppKit
import DeskFuseAppSupport
import DeskFuseCore
import SwiftUI

struct MousePageView: View {
    let openPermissions: () -> Void
    @ObservedObject private var profiles: MouseProfilesModel
    @ObservedObject private var hardware: MouseHardwareModel
    @ObservedObject private var inventory: MouseDeviceInventory
    @State private var deviceID: String?
    @State private var angle: MousePhotoModel.Angle = .top
    @State private var saving = false
    @State private var recording: MousePhotoModel.Control?
    @State private var primaryEdit: MouseActionIntent?
    @Environment(\.colorScheme) private var scheme

    init(model: DevicesModel, openPermissions: @escaping () -> Void = {}) {
        self.openPermissions = openPermissions
        _profiles = ObservedObject(wrappedValue: model.mouseProfilesModel)
        _hardware = ObservedObject(wrappedValue: model.mouseHardware)
        _inventory = ObservedObject(wrappedValue: model.mouseHardware.inventory)
    }

    private var mouse: MouseDeviceOption? { inventory.options.first { $0.id == deviceID } ?? inventory.options.first }
    private var editable: Bool { profiles.loaded && !profiles.busy && !saving }
    private var acceptsMXButtons: Bool {
        mouse?.model == .mxMaster3 && mouse?.address != nil
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: DFSpace.l) {
                header
                HStack {
                    Toggle("启用鼠标按键改键", isOn: Binding(get: { profiles.standardEnabled }, set: { value in
                        profiles.setStandardEnabled(value)
                        hardware.refreshMXRemap()
                    }))
                        .disabled(!profiles.loaded)
                    Spacer()
                    if profiles.standardEnabled, !profiles.standardActive {
                        Button("检查输入权限", action: openPermissions)
                    }
                }
                if mouse?.model == .mxMaster3 || hardware.mxRecoveryManifest != nil {
                    mxRemapStatus
                }
                if let address = mouse?.address, mouse?.model != .g502Lightspeed {
                    MouseWheelControl(address: address, manager: hardware.manager).id(address)
                } else if mouse?.model == .g502Lightspeed {
                    Text("G502 的滚轮模式由鼠标顶部的机械键切换。")
                        .font(DFType.caption).dfSecondaryText()
                }
                if let error = profiles.error {
                    DFNotice(tone: .warning, title: "鼠标配置未保存", message: error)
                    Button("重新读取配置") { Task { await profiles.refresh() } }
                }
                if let model = mouse?.model {
                    MousePhotoEditor(model: model, angle: angle, title: actionTitle,
                                     state: mappingState, editor: photoEditor)
                } else {
                    standardEditor
                }
            }
            .frame(maxWidth: 1040, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, DFMetrics.pageInset)
            .padding(.top, DFSpace.l)
            .padding(.bottom, DFMetrics.pageBottomInset)
        }
        .scrollIndicators(.never)
        .background(DFPalette.canvas(scheme))
        .task { hardware.startBackground() }
        .task { if !profiles.loaded { await profiles.refresh() } }
        .onChange(of: mouse?.id) { _, _ in angle = .top }
        .onChange(of: mouse?.model) { _, _ in angle = .top }
        .alert("修改左键？", isPresented: Binding(get: { primaryEdit != nil }, set: { if !$0 { primaryEdit = nil } }), presenting: primaryEdit) { action in
            Button("确认修改") { commit(MousePhotoModel.standardControls[0], action: action) }
            Button("取消", role: .cancel) {}
        } message: { _ in
            Text("启用映射后，左键将执行新动作。按住 ⌥ 再点左键，仍可正常点击。")
        }
        .sheet(item: $recording) { control in
            MouseShortcutRecording(control: control) { intent in
                recording = nil
                save(control, action: intent)
            } cancel: {
                recording = nil
            }
        }
    }

    private var header: some View {
        HStack(spacing: DFSpace.m) {
            DFIcon(.mouse, size: 23).foregroundStyle(DFPalette.accent)
                .frame(width: 40, height: 40)
                .background(DFPalette.accent.opacity(0.10), in: RoundedRectangle(cornerRadius: DFRadius.control))
            VStack(alignment: .leading, spacing: DFSpace.xxs) {
                if inventory.options.count > 1 {
                    Picker("已连接的鼠标", selection: Binding(get: { mouse?.id }, set: { deviceID = $0 })) {
                        ForEach(inventory.options) { option in Text(option.name).tag(Optional(option.id)) }
                    }
                    .labelsHidden()
                    .accessibilityLabel("已连接的鼠标")
                    .frame(maxWidth: 240, alignment: .leading)
                } else {
                    Text(mouse?.name ?? "通用鼠标").font(DFType.bodyMedium)
                }
                Text(mouse == nil ? "未检测到外接鼠标 · 仍可编辑标准按键" : "已连接 · 点击按键或卡片选择动作")
                    .font(DFType.caption).dfSecondaryText()
            }
            Spacer(minLength: DFSpace.s)
            if saving {
                ProgressView().controlSize(.small).accessibilityLabel("正在保存")
            } else if profiles.selectionAcknowledged {
                DFBadge(text: "配置已同步", tone: .neutral)
            }
            if mouse?.model != nil {
                DFSegmented(options: [(.top, "俯视图"), (.side, "侧视图")], selection: $angle)
                    .frame(width: 132)
            }
        }
    }

    private var mxRemapStatus: some View {
        VStack(alignment: .leading, spacing: DFSpace.xs) {
            HStack(spacing: DFSpace.s) {
                if hardware.mxRemapActive {
                    DFStatusPill(text: "实体键改键已启用", tone: .success)
                    if hardware.mxRemapPressCount > 0 {
                        Text("已向系统提交 \(hardware.mxRemapPressCount) 次实体键动作")
                            .font(DFType.caption).dfSecondaryText()
                    }
                } else if hardware.mxRecoveryManifest != nil {
                    Button("重试恢复原有功能", action: hardware.recoverMXRemap)
                        .disabled(hardware.busy || hardware.helperRunning)
                } else if !MacInputEnvironment.cached().canPost {
                    Button("检查输入权限", action: openPermissions)
                }
                Spacer()
            }
            if let error = hardware.mxRemapError {
                Text(error).font(DFType.caption).foregroundStyle(DFPalette.warning)
            } else if let notice = hardware.mxRemapNotice, notice != "实体键改键已启用。" {
                Text(notice).font(DFType.caption).dfSecondaryText()
            } else if acceptsMXButtons {
                Text(profiles.standardEnabled
                     ? "为滚轮模式键或拇指手势键选择动作。跨屏控制时暂时恢复原有功能。"
                     : "选择动作后，打开上方“启用鼠标按键改键”即可生效。")
                    .font(DFType.caption).dfSecondaryText()
            } else if mouse?.model == .mxMaster3 {
                Text("已识别鼠标，暂时读不到实体按键。")
                    .font(DFType.caption).dfSecondaryText()
            }
        }
    }

    private var standardEditor: some View {
        VStack(spacing: 0) {
            ForEach(MousePhotoModel.standardControls) { control in
                HStack {
                    Text(control.title).font(DFType.bodyMedium)
                    Spacer()
                    Menu { choices(control) } label: { Text(actionTitle(control)) }
                        .tint(mappingState(control).reflectsAppliedMapping ? DFPalette.accent : .primary)
                        .fixedSize()
                        .accessibilityLabel(control.title)
                        .accessibilityValue(actionTitle(control))
                }
                .padding(.vertical, DFSpace.s)
                .frame(minHeight: 44)
                if control != MousePhotoModel.standardControls.last { DFDivider() }
            }
        }
        .padding(.horizontal, DFMetrics.cardPadding)
        .dfCard()
    }

    private func mapping(_ control: MousePhotoModel.Control) -> MouseActionIntent? {
        profiles.selected?.global.first { $0.controlID == control.id }?.action
    }

    private func mappingState(_ control: MousePhotoModel.Control) -> MousePhotoModel.MappingState {
        if acceptsMXButtons, MXButtonExecution.controls.contains(control.id) {
            guard let action = mapping(control) else { return .original }
            guard MXButtonExecution.supports(action) else { return .hardwareUnavailable }
            guard profiles.standardEnabled else { return .disabled }
            let environment = MacInputEnvironment.cached()
            guard environment.canPost, environment.listenAccess else { return .waitingForInputAccess }
            return hardware.mxRemapActive ? .active : .disabled
        }
        return control.mappingState(configured: mapping(control) != nil, standardEnabled: profiles.standardEnabled,
                             standardActive: profiles.standardActive)
    }

    private func actionTitle(_ control: MousePhotoModel.Control) -> String {
        let action = mapping(control).map(MouseActionMenu.title)
        switch mappingState(control) {
        case .original: return "保持原始功能"
        case .active: return action ?? "保持原始功能"
        case .disabled: return "\(action ?? "已保存") · 未启用"
        case .waitingForInputAccess: return "\(action ?? "已保存") · 未生效"
        case .hardwareUnavailable: return action.map { "\($0) · 未生效" } ?? "暂不支持改键"
        }
    }

    private func photoEditor(_ controls: [MousePhotoModel.Control], dismiss: @escaping () -> Void) -> some View {
        PhotoActionEditor(controls: controls, mapping: mapping, state: mappingState,
                          enabled: editable) { control, action in
            dismiss()
            save(control, action: action)
        } record: { control in
            dismiss()
            recording = control
        }
    }

    @ViewBuilder private func choices(_ control: MousePhotoModel.Control) -> some View {
        if !editable {
            Text(profiles.loaded ? "正在保存…" : "正在读取配置…")
        } else {
            Button { save(control, action: nil) } label: {
                choiceLabel("保持原始功能", selected: mapping(control) == nil)
            }
            Button { save(control, action: MouseActionIntent.none) } label: {
                choiceLabel("停用此按键", selected: mapping(control) == MouseActionIntent.none)
            }
            Divider()
            ForEach(MouseActionMenu.buttons) { choice in choiceButton(choice, control: control) }
            Divider()
            ForEach(MouseActionMenu.presets) { choice in choiceButton(choice, control: control) }
            Divider()
            Button("录制快捷键…") { recording = control }
        }
    }

    private func choiceButton(_ choice: MouseActionMenu.Choice, control: MousePhotoModel.Control) -> some View {
        Button { save(control, action: choice.intent) } label: {
            choiceLabel(choice.title, selected: mapping(control) == choice.intent)
        }
    }

    @ViewBuilder private func choiceLabel(_ title: String, selected: Bool) -> some View {
        if selected { Label(title, systemImage: "checkmark") } else { Text(title) }
    }

    private func save(_ control: MousePhotoModel.Control, action: MouseActionIntent?) {
        if control.id == StandardMouseControl.primaryID, let action, action != .mouseButton(0) {
            primaryEdit = action
        } else {
            commit(control, action: action)
        }
    }

    private func commit(_ control: MousePhotoModel.Control, action: MouseActionIntent?) {
        guard editable, mapping(control) != action, action == nil || mappingState(control).allowsNewMapping else { return }
        saving = true
        Task {
            defer { saving = false }
            await profiles.setButton(control.id, action: action)
            hardware.refreshMXRemap()
        }
    }
}

private struct MouseWheelControl: View {
    let address: MouseDeviceOption.Address
    let manager: HIDPPManager
    @State private var mode: HIDPPWheelMode?
    @State private var applyError: String?
    @State private var writing = false
    @State private var revision = 0

    var body: some View {
        VStack(alignment: .leading, spacing: DFSpace.xs) {
            if let mode {
                HStack(spacing: DFSpace.s) {
                    Text("滚轮模式").font(DFType.bodyMedium)
                    DFSegmented(options: [(.freeSpin, "自由滚动"), (.ratchet, "棘轮")],
                                selection: Binding(get: { mode }, set: setMode))
                        .frame(width: 155)
                        .disabled(writing)
                    if writing { ProgressView().controlSize(.small).accessibilityLabel("正在更改滚轮模式") }
                }
            }
            if let applyError {
                Text(applyError).font(DFType.caption).foregroundStyle(DFPalette.warning)
            }
        }
        .task {
            while !Task.isCancelled {
                let expected = revision
                if !writing {
                    do {
                        let readback = try await manager.mouseWheelMode(endpointID: address.endpoint,
                            deviceIndex: address.index, deviceName: address.name)
                        guard !Task.isCancelled else { return }
                        if revision == expected, !writing { mode = readback }
                        if readback == nil { return }
                    } catch {
                        guard !Task.isCancelled else { return }
                        if revision == expected, mode != nil, !writing {
                            applyError = "暂时读不到滚轮模式，请确认鼠标已连接。"
                        }
                    }
                }
                try? await Task.sleep(for: .seconds(3))
            }
        }
    }

    private func setMode(_ selection: HIDPPWheelMode) {
        guard !writing, selection != mode else { return }
        revision += 1
        writing = true
        applyError = nil
        Task {
            defer { writing = false }
            do {
                mode = try await manager.mouseWheelMode(endpointID: address.endpoint, deviceIndex: address.index,
                                                        deviceName: address.name, setting: selection)
            } catch HIDPPManagerError.officialDriverConflict {
                applyError = "Logitech 驱动正在管理滚轮，请在驱动中切换模式，或退出驱动后重试。"
            } catch {
                applyError = "滚轮模式未能确认，请确认鼠标已连接后重试。"
            }
        }
    }
}

private struct MouseShortcutRecording: View {
    let control: MousePhotoModel.Control
    let record: (MouseActionIntent) -> Void
    let cancel: () -> Void
    @State private var monitor: Any?
    @State private var invalid = false

    var body: some View {
        VStack(alignment: .leading, spacing: DFSpace.m) {
            Text("录制快捷键 · \(control.title)").font(DFType.title)
            Text(invalid ? "无法识别这个按键，请换一组。" : "按下要绑定的快捷键，或按 Esc 取消。")
                .font(DFType.body).dfSecondaryText()
            Button("取消", action: cancel)
        }
        .padding(DFSpace.xl)
        .frame(width: 370, alignment: .leading)
        .onAppear {
            NativeHistoryPanelHotKey.shared.setSuspended(true)
            NativeHistoryPanelHotKey.shelf.setSuspended(true)
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
                MainActor.assumeIsolated {
                    if !event.isARepeat { handle(event) }
                }
                return nil
            }
        }
        .onDisappear {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
            NativeHistoryPanelHotKey.shared.setSuspended(false)
            NativeHistoryPanelHotKey.shelf.setSuspended(false)
        }
    }

    private func handle(_ event: NSEvent) {
        let flags = event.modifierFlags
        let modifiers: [(NSEvent.ModifierFlags, UInt16)] = [(.control, 224), (.shift, 225), (.option, 226), (.command, 227)]
        let keys = modifiers.compactMap { flags.contains($0.0) ? $0.1 : nil }
        if event.keyCode == 53 && keys.isEmpty { cancel(); return }
        guard let key = MacHIDKeyMap.usageToVirtualKey.keys.sorted().first(where: {
            $0 < 224 && MacHIDKeyMap.usageToVirtualKey[$0] == event.keyCode
        }) else { invalid = true; return }
        record(.keyChord(keys + [key]))
    }
}

private enum MouseActionMenu {
    struct Choice: Identifiable {
        let title: String
        let intent: MouseActionIntent
        var id: String { title }
        init(_ title: String, _ intent: MouseActionIntent) { self.title = title; self.intent = intent }
    }

    static let buttons: [Choice] = [
        .init("主键点击", .mouseButton(0)), .init("副键点击", .mouseButton(1)), .init("中键点击", .mouseButton(2)),
    ]
    static let presets: [Choice] = [
        .init("后退", .back), .init("前进", .forward),
        .init("向左切换桌面", .switchDesktopLeft), .init("向右切换桌面", .switchDesktopRight),
        .init("调度中心", .missionControl), .init("应用窗口", .keyChord([224, 81])),
        .init("显示桌面（F11）", .keyChord([68])), .init("复制", .copy), .init("粘贴", .paste),
        .init("剪切", .cut), .init("全选", .selectAll), .init("撤销", .undo), .init("重做", .redo),
        .init("查找", .find), .init("保存", .save), .init("关闭窗口", .keyChord([227, 26])),
    ]

    static func title(_ action: MouseActionIntent) -> String {
        if let choice = (buttons + presets).first(where: { $0.intent == action }) { return choice.title }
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
        let symbols: [UInt16: String] = [40: "↩", 41: "Esc", 42: "⌫", 43: "⇥", 44: "空格",
            79: "→", 80: "←", 81: "↓", 82: "↑", 224: "⌃", 225: "⇧", 226: "⌥", 227: "⌘",
            228: "⌃", 229: "⇧", 230: "⌥", 231: "⌘"]
        return keys.map { key in
            if let symbol = symbols[key] { return symbol }
            if (4...29).contains(key), let letter = UnicodeScalar(Int(key) + 61) { return String(letter) }
            if (30...39).contains(key) { return String((Int(key) - 29) % 10) }
            if (58...69).contains(key) { return "F\(key - 57)" }
            return "键 \(key)"
        }.joined()
    }
}

private struct MousePhotoEditor<ActionMenu: View>: View {
    let model: MousePhotoModel
    let angle: MousePhotoModel.Angle
    let title: (MousePhotoModel.Control) -> String
    let state: (MousePhotoModel.Control) -> MousePhotoModel.MappingState
    @ViewBuilder let editor: ([MousePhotoModel.Control], @escaping () -> Void) -> ActionMenu
    @State private var hovered: UInt16?
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        GeometryReader { geometry in
            let pins = model.pins(angle)
            let size = geometry.size
            let cardWidth = min(188, size.width * 0.24)
            let inset = DFSpace.m
            let photo = MousePhotoModel.fittedPhoto(in: CGRect(x: cardWidth + inset, y: inset,
                width: max(1, size.width - 2 * (cardWidth + inset)), height: size.height - 2 * inset), source: model.photoSize)
            let cards = cardFrames(for: pins, photo: photo, width: cardWidth, size: size)
            ZStack(alignment: .topLeading) {
                DFDotGrid().allowsHitTesting(false)
                if let url = Bundle.module.resourceURL?.appendingPathComponent("Resources/Mice/\(model.imageName(angle)).png"),
                   let image = NSImage(contentsOf: url) {
                    Image(nsImage: image).resizable().interpolation(.high)
                        .frame(width: photo.width, height: photo.height)
                        .position(x: photo.midX, y: photo.midY)
                        .accessibilityHidden(true).allowsHitTesting(false)
                }
                Canvas { context, _ in
                    for pin in pins {
                        guard let card = cards[pin.id] else { continue }
                        let point = pin.point(in: photo)
                        let startX = pin.left ? card.maxX : card.minX
                        let elbowX = startX + (point.x - startX) * 0.42
                        let active = hovered == pin.id
                        var path = Path()
                        path.move(to: CGPoint(x: startX, y: card.midY))
                        path.addLine(to: CGPoint(x: elbowX, y: card.midY))
                        path.addLine(to: point)
                        context.stroke(path, with: .color(active ? DFPalette.accent : DFPalette.secondaryText(scheme).opacity(0.4)),
                                       style: StrokeStyle(lineWidth: active ? 2 : 1, lineCap: .round, lineJoin: .round))
                    }
                }.allowsHitTesting(false)
                ForEach(Array(pins.enumerated()), id: \.element.id) { index, pin in
                    if let card = cards[pin.id] {
                        actionButton(pin, location: "按键卡片") {
                            HStack(spacing: DFSpace.s) {
                                number(index, active: hovered == pin.id, available: pin.controls.contains { state($0).allowsNewMapping })
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(pin.controls.count == 1 ? pin.controls[0].title : "滚轮")
                                        .font(DFType.bodyMedium).lineLimit(1)
                                    Text(summary(pin))
                                        .font(DFType.caption)
                                        .foregroundStyle(pin.controls.contains { state($0).reflectsAppliedMapping } ? DFPalette.accent : DFPalette.secondaryText(scheme))
                                        .lineLimit(1)
                                }
                                Spacer(minLength: 0)
                                Image(systemName: "chevron.down").font(DFType.tiny).dfSecondaryText()
                            }
                            .padding(.horizontal, DFSpace.s)
                            .frame(width: card.width, height: card.height, alignment: .leading)
                            .background(DFPalette.surface(scheme), in: RoundedRectangle(cornerRadius: DFRadius.control))
                            .overlay {
                                RoundedRectangle(cornerRadius: DFRadius.control).strokeBorder(
                                    hovered == pin.id ? DFPalette.accent : DFPalette.line(scheme), lineWidth: DFMetrics.hairline
                                ).allowsHitTesting(false)
                            }
                            .contentShape(Rectangle())
                        }
                        .position(x: card.midX, y: card.midY)
                    }
                    actionButton(pin, location: "照片热点") {
                        number(index, active: true, available: pin.controls.contains { state($0).allowsNewMapping })
                    }.position(pin.point(in: photo))
                }
            }.frame(width: size.width, height: size.height)
        }
        .frame(height: 390)
        .dfCard()
        .onChange(of: angle) { _, _ in hovered = nil }
        .onChange(of: model) { _, _ in hovered = nil }
    }

    private func summary(_ pin: MousePhotoModel.Pin) -> String {
        if pin.controls.count == 1 { return title(pin.controls[0]) }
        guard let standard = pin.controls.first(where: { state($0).allowsNewMapping }) else { return "暂不支持改键" }
        return "按下：\(title(standard))"
    }

    private func actionButton<Label: View>(_ pin: MousePhotoModel.Pin, location: String, @ViewBuilder label: () -> Label) -> some View {
        PhotoActionButton(label: label(), accessibilityTitle: "\(pin.controls.map(\.title).joined(separator: "、"))，\(location)",
                          accessibilitySummary: summary(pin)) { dismiss in
            editor(pin.controls, dismiss)
        }
            .onHover { inside in
                if inside { hovered = pin.id }
                else if hovered == pin.id { hovered = nil }
            }
    }

    private func number(_ index: Int, active: Bool, available: Bool) -> some View {
        Text(index + 1, format: .number)
            .font(DFType.tiny.weight(.semibold)).monospacedDigit()
            .foregroundStyle(available ? (active ? Color.white : DFPalette.accent) : DFPalette.secondaryText(scheme))
            .frame(width: 24, height: 24)
            .background(active && available ? DFPalette.accent : DFPalette.control(scheme), in: Circle())
            .contentShape(Circle())
    }

    private func cardFrames(for pins: [MousePhotoModel.Pin], photo: CGRect, width: CGFloat, size: CGSize) -> [UInt16: CGRect] {
        let height: CGFloat = 52
        var frames: [UInt16: CGRect] = [:]
        for left in [true, false] {
            let column = pins.filter { $0.left == left }.sorted { $0.anchor.y < $1.anchor.y }
            let spacing = height + DFSpace.s
            var previous = DFSpace.m - spacing
            for (index, pin) in column.enumerated() {
                let remaining = CGFloat(column.count - index - 1)
                let idealY = pin.point(in: photo).y - height / 2
                let y = max(previous + spacing, min(idealY, size.height - DFSpace.m - height - remaining * spacing))
                frames[pin.id] = CGRect(x: left ? DFSpace.m : size.width - width - DFSpace.m,
                                        y: y, width: width, height: height)
                previous = y
            }
        }
        return frames
    }
}

private struct PhotoActionButton<Label: View, Editor: View>: View {
    let label: Label
    let accessibilityTitle: String
    let accessibilitySummary: String
    @ViewBuilder let editor: (@escaping () -> Void) -> Editor
    @State private var presented = false

    var body: some View {
        Button { presented = true } label: { label }
            .buttonStyle(.plain)
            .fixedSize()
            .accessibilityLabel(accessibilityTitle)
            .accessibilityValue(accessibilitySummary)
            .popover(isPresented: $presented, arrowEdge: .bottom) { editor { presented = false } }
    }
}

private struct PhotoActionEditor: View {
    let controls: [MousePhotoModel.Control]
    let mapping: (MousePhotoModel.Control) -> MouseActionIntent?
    let state: (MousePhotoModel.Control) -> MousePhotoModel.MappingState
    let enabled: Bool
    let save: (MousePhotoModel.Control, MouseActionIntent?) -> Void
    let record: (MousePhotoModel.Control) -> Void
    @State private var selected: UInt16?
    @Environment(\.colorScheme) private var scheme

    private var control: MousePhotoModel.Control { controls.first { $0.id == selected } ?? controls[0] }

    var body: some View {
        VStack(alignment: .leading, spacing: DFSpace.s) {
            if controls.count > 1 {
                DFSegmented(options: controls.map { (value: $0.id, title: $0.title) },
                            selection: Binding(get: { control.id }, set: { selected = $0 }))
            } else {
                Text(control.title).font(DFType.bodyMedium)
            }
            if !enabled {
                Text("正在读取或保存配置…").font(DFType.caption).dfSecondaryText()
            } else if !state(control).allowsNewMapping {
                Text("暂不支持改键。按下这颗键仍执行鼠标原有功能。")
                    .font(DFType.caption).dfSecondaryText().fixedSize(horizontal: false, vertical: true)
                if let action = mapping(control) {
                    Text("已保存但未生效：\(MouseActionMenu.title(action))").font(DFType.caption).dfSecondaryText()
                    Button("清除已保存的动作", role: .destructive) { save(control, nil) }
                }
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: DFSpace.xxs) {
                        row("保持原始功能", action: nil)
                        row("停用此按键", action: MouseActionIntent.none)
                        DFDivider()
                        if control.standard {
                            ForEach(MouseActionMenu.buttons) { row($0.title, action: $0.intent) }
                            DFDivider()
                        }
                        ForEach(MouseActionMenu.presets) { row($0.title, action: $0.intent) }
                    }
                }
                .frame(height: 260)
                DFDivider()
                Button { record(control) } label: {
                    Label("录制快捷键…", systemImage: "keyboard")
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(DFSpace.s)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(DFSpace.m)
        .frame(width: controls.count > 1 ? 300 : 225)
    }

    private func row(_ label: String, action: MouseActionIntent?) -> some View {
        let active = mapping(control) == action
        return Button { save(control, action) } label: {
            HStack {
                Text(label)
                Spacer()
                if active { Image(systemName: "checkmark").foregroundStyle(DFPalette.accent) }
            }
            .font(DFType.body)
            .padding(.horizontal, DFSpace.s)
            .frame(height: 26)
            .background(active ? DFPalette.control(scheme) : Color.clear, in: RoundedRectangle(cornerRadius: DFRadius.badge))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}
