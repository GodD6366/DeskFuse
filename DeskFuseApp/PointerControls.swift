import AppKit
import CryptoKit
import DeskFuseAppSupport
import DeskFuseCore
import SwiftUI

/// State belongs to the physical input source. A temporary override never changes the saved layout.
@MainActor
final class PointerControls: ObservableObject {
    let trail = PointerTrail()
    private let defaults = UserDefaults.standard
    private var scope = "default"
    private var lastEdge = ""
    private var lastHit: UInt64 = 0
    private var pressure = 0.0
    private var bypassUntil: UInt64 = 0
    private let hotKeys = NativeWorkflowHotKeyCenter(signature: 0x44465054)
    private var shortcuts: Set<String> = []
    private var modifiers: Set<UInt16> = []
    private var consumed: Set<UInt16> = []
    private var gainTable: [String: Double]
    private var cachedGain: [ScreenLayoutDisplayKey: Double] = [:]
    @Published var rateLimit = UserDefaults.standard.integer(forKey: "motionRateLimit") {
        didSet { defaults.set(rateLimit, forKey: "motionRateLimit") }
    }
    @Published var resistance = 0 { didSet { defaults.set(resistance, forKey: "edgeResistance." + scope); resetEdge() } }
    @Published var corners = 0 { didSet { defaults.set(corners, forKey: "edgeCorners." + scope); resetEdge() } }
    @Published var locked = false { didSet { bypassUntil = 0; resetEdge() } }
    @Published var fullScreenGuard = UserDefaults.standard.bool(forKey: "pointerFullScreenGuard") {
        didSet { defaults.set(fullScreenGuard, forKey: "pointerFullScreenGuard") }
    }
    @Published var useShortcuts = UserDefaults.standard.bool(forKey: "pointerShortcuts") {
        didSet { defaults.set(useShortcuts, forKey: "pointerShortcuts") }
    }
    @Published var swapCommand = UserDefaults.standard.bool(forKey: "swapSharedCommand") {
        didSet { defaults.set(swapCommand, forKey: "swapSharedCommand") }
    }
    @Published var shortcutError: String?

    init() {
        gainTable = UserDefaults.standard.dictionary(forKey: "remotePointerGains") as? [String: Double] ?? [:]
        restoreScene()
    }

    private func restoreScene() {
        resistance = min(2, max(0, defaults.integer(forKey: "edgeResistance." + scope)))
        corners = min(20, max(0, defaults.integer(forKey: "edgeCorners." + scope)))
    }

    func selectScene(_ scene: InputSceneKey) {
        let key = scene.storageKey.map { "desk." + Data(SHA256.hash(data: Data($0.utf8))).base64EncodedString() } ?? "default"
        guard scope != key else { return }
        scope = key
        locked = false
        restoreScene()
    }

    func gain(for display: ScreenLayoutDisplayKey?) -> Double {
        guard let display else { return 1 }
        if let gain = cachedGain[display] { return gain }
        let gain = min(3, max(0.25, gainTable[display.deviceFingerprint + "/" + display.displayID] ?? 1))
        cachedGain[display] = gain
        return gain
    }

    func setGain(_ value: Double, for display: ScreenLayoutDisplayKey) {
        objectWillChange.send()
        cachedGain[display] = nil
        gainTable[display.deviceFingerprint + "/" + display.displayID] = value
        defaults.set(gainTable, forKey: "remotePointerGains")
    }

    func resetEdge() { lastHit = 0; pressure = 0; lastEdge = "" }

    func allowBriefly() { bypassUntil = NativePairingClock.milliseconds + 5_000; resetEdge() }

    func permit(_ crossing: ScreenLayoutCrossing, in layout: ScreenLayout, point: InputAnchor, dx: Double, dy: Double) -> Bool {
        guard let source = layout.display(crossing.source) else { return false }
        if crossing.target.deviceFingerprint == source.deviceFingerprint { return true }
        let edge = crossing.seam.sourceEdge
        let length = crossing.seam.overlap.length / (edge.isVertical ? source.scaleY : source.scaleX)
        return permit(edge, bounds: source.nativeBounds, point: point, dx: dx, dy: dy,
                      local: source.isLocal, seam: length, key: source.key.displayID + crossing.target.deviceFingerprint + crossing.target.key.displayID)
    }

    func permit(_ edge: ScreenLayoutEdge, bounds: InputDisplayBounds, point: InputAnchor, dx: Double, dy: Double,
                local: Bool = false, seam: Double? = nil, key: String = "legacy") -> Bool {
        let now = NativePairingClock.milliseconds
        if now < bypassUntil { return true }
        if locked { return false }
        if local, fullScreenGuard, NSApp.currentSystemPresentationOptions.contains(.fullScreen) { return false }
        let span = edge.isVertical ? bounds.height : bounds.width
        let along = edge.isVertical ? point.y - bounds.y : point.x - bounds.x
        let inset = min(span * Double(corners) / 100, (seam ?? span) * 0.35)
        if corners > 0 && min(along, span - 1 - along) < inset { resetEdge(); return false }
        guard resistance > 0 else { return true }
        let id = key + String(describing: edge)
        let gap = now &- lastHit
        if lastEdge != id || gap > 400 {
            pressure = 0
        } else if gap >= 85 {
            resetEdge()
            return true
        }
        lastHit = now
        lastEdge = id
        // Count outward movement only, never the distance of the initial flick.
        pressure += min(8, abs(edge.isVertical ? dx : dy))
        guard pressure >= (resistance == 1 ? 16 : 36) else { return false }
        resetEdge()
        return true
    }

    func stop() {
        hotKeys.stop()
        shortcuts.removeAll()
        resetCapture()
        locked = false
    }

    func resetCapture() {
        modifiers.removeAll()
        consumed.removeAll()
        resetEdge()
    }

    func register(for model: DevicesModel) {
        hotKeys.stop()
        shortcuts.removeAll()
        shortcutError = nil
        guard useShortcuts, model.screenCrossing, !model.stopping else { return }
        let keys: [(String, UInt32)] = [("lock", 37), ("pass", 35), ("home", 4), ("next", 29), ("one", 18), ("two", 19),
                                        ("three", 20), ("four", 21), ("five", 23), ("six", 22), ("seven", 26), ("eight", 28), ("nine", 25)]
        do {
            let bindings = try keys.map { id, code in
                try WorkflowAutomationHotKeyBinding(id: id, ruleID: id, hotKey: WorkflowHotKey(
                    keyCode: code, modifiers: [.command, .option, .control]))
            }
            let failures = try hotKeys.start(bindings: bindings) { [weak model] action in
                model?.pointerAction(action)
            }
            shortcuts = Set(bindings.map(\.id)).subtracting(failures.map(\.bindingID))
            if !failures.isEmpty { shortcutError = "快捷键冲突：" + failures.map { $0.hotKey.displayName }.joined(separator: "、") }
        } catch { shortcutError = "无法注册指针快捷键，请检查系统快捷键设置。" }
    }

    static let numbers = ["one", "two", "three", "four", "five", "six", "seven", "eight", "nine"]

    // While controlling another display, physical key events are captured before Carbon sees them.
    func filter(_ event: SemanticInput, model: DevicesModel) -> SemanticInput? {
        let key: InputControl
        switch event {
        case let .press(k), let .release(k), let .keyRepeat(k): key = k
        default: return event
        }
        guard case let .key(7, usage) = key else { return event }
        if (224...231).contains(usage) {
            if case .press = event { modifiers.insert(usage) }
            if case .release = event { modifiers.remove(usage) }
            if swapCommand, [224, 227, 228, 231].contains(usage) {
                let mapped = InputControl.key(page: 7, usage: usage ^ 3)
                switch event {
                case .press: return .press(mapped)
                case .release: return .release(mapped)
                default: break
                }
            }
        }
        if consumed.contains(usage) {
            if case .release = event { consumed.remove(usage) }
            return nil
        }
        guard !shortcuts.isEmpty, case .press = event, Set(modifiers.map { $0 % 4 }) == [0, 2, 3] else { return event }
        let action: String
        switch usage {
        case 11: action = "home"
        case 15: action = "lock"
        case 19: action = "pass"
        case 39: action = "next"
        case 30...38: action = Self.numbers[Int(usage - 30)]
        default: return event
        }
        guard shortcuts.contains(action) else { return event }
        consumed.insert(usage)
        model.pointerAction(action)
        return nil
    }
}

extension DevicesModel {
    var pointerTargets: [DevicesPeerSession] {
        onlineIncludedScreenSessions.filter { $0.inputAvailable && !$0.inputRemoteDisplays.isEmpty }
            .sorted { $0.id.fingerprint < $1.id.fingerprint }
    }

    func pointerAction(_ action: String) {
        guard screenCrossing, canConfigureInputLayout, receiveOwner == nil, connectionBlocks.isEmpty, !stopping else { return }
        if action == "lock" { pointerControls.locked.toggle(); return }
        if action == "pass" { pointerControls.allowBriefly(); return }
        guard canChangeLocalInput else { return }
        if action == "home" {
            let frame = CGDisplayBounds(CGMainDisplayID())
            boundaryReturn = InputAnchor(x: frame.midX, y: frame.midY)
            pointerControls.locked = false
            endInputControl()
            return
        }
        let targets = pointerTargets
        let index = action == "next" ? (targets.firstIndex { $0 === controlSession }.map { $0 + 1 } ?? 0)
            : PointerControls.numbers.firstIndex(of: action)
        guard let index, !targets.isEmpty, index < targets.count || action == "next" else { return }
        let target = index < targets.count ? targets[index] : nil
        let generation = inputGeneration
        Task { [weak self] in
            for _ in 0..<100 {
                guard let self, self.canChangeLocalInput, !self.stopping, self.inputGeneration == generation, self.connectionBlocks.isEmpty,
                      self.screenCrossing, self.canConfigureInputLayout, self.receiveOwner == nil else { return }
                if !MacInputCapture.hasBlockingHeldControls(), self.controlSession?.inputSource?.hasHeldControls != true {
                    if let target {
                        guard self.pointerTargets.contains(where: { $0 === target }) else { return }
                        await self.beginInputControl(session: target)
                    } else { self.endInputControl() }
                    return
                }
                try? await Task.sleep(for: .milliseconds(15))
            }
        }
    }
}

private struct PointerTrailSettings: View {
    @ObservedObject var trail: PointerTrail
    let inputEnabled: Bool

    private var detail: String {
        guard inputEnabled else { return "在「功能管理」中开启键鼠共享后生效。" }
        switch trail.mode {
        case .off: return "移动鼠标时不显示轨迹。"
        case .gesture: return "快速连续晃动 3 个来回后显示约 2 秒。拖动时隐藏。"
        case .always: return "移动时持续显示，拖动时隐藏。"
        }
    }

    var body: some View {
        DFSection(padding: DFSpace.m) {
            DFSettingRow(title: "指针尾迹", detail: detail) {
                DFSegmented<PointerTrail.Mode>(
                    options: [(.off, "关闭"), (.gesture, "晃动时显示"), (.always, "始终显示")],
                    selection: $trail.mode
                )
                .frame(width: 264)
                .accessibilityLabel("指针尾迹")
            }
            if trail.mode != .off {
                DFDivider()
                DFSettingRow(title: "尾迹时长", detail: "每段轨迹从出现到消失的时间。") {
                    DFMenuPicker(accessibilityLabel: "尾迹时长",
                                 options: (1...10).map { ($0 * 100, "\($0 * 100) 毫秒") },
                                 selection: $trail.duration)
                }
            }
        }
    }
}

struct PointerSettings: View {
    @ObservedObject var model: DevicesModel
    @ObservedObject var controls: PointerControls
    var searching = false

    var body: some View {
        SettingsDisclosure("跨屏与指针", icon: .mouse, summary: controls.locked ? "已锁定指针" : "指针尾迹、跨屏保护与快捷键",
                           initiallyExpanded: searching) {
            PointerTrailSettings(trail: controls.trail, inputEnabled: model.runtime?.preferences.isFeatureEnabled(.input) == true)
            crossingSection
            shortcutSection
            inputSection
        }
    }

    private var crossingSection: some View {
        DFSection("跨屏保护", icon: .monitor, padding: DFSpace.m) {
            DFSettingRow(title: "跨屏阻力", detail: "继续向外推或在 0.4 秒内再碰一次边缘。文件直拖不受影响。") {
                DFSegmented(options: [(0, "无"), (1, "中"), (2, "高")], selection: $controls.resistance)
                    .frame(width: 200)
                    .accessibilityLabel("跨屏阻力")
            }
            DFDivider()
            DFSettingRow(title: "角落保护", detail: "屏幕边缘两端不跨屏，较短的相邻边会保留通道。") {
                DFMenuPicker(accessibilityLabel: "角落保护",
                             options: [0, 3, 5, 10, 15, 20].map { ($0, $0 == 0 ? "关闭" : "\($0)%") },
                             selection: $controls.corners)
            }
            DFDivider()
            DFToggleRow("全屏防误触", detail: "全屏游戏或演示时阻止跨屏，可用快捷键临时放行。", isOn: $controls.fullScreenGuard)
            DFDivider()
            DFToggleRow("锁定指针", detail: "临时停留在当前设备，紧急返回仍然可用。", isOn: $controls.locked)
        }
    }

    private var shortcutSection: some View {
        DFSection("设备切换", icon: .command, padding: DFSpace.m) {
            DFToggleRow("指针快捷键", detail: controls.useShortcuts
                ? "按住 ⌃⌥⌘，再按 L 锁定或解锁、P 放行 5 秒、H 召回本机、0 轮换设备。"
                : "使用快捷键锁定、临时放行、召回指针或切换设备。", isOn: $controls.useShortcuts)
                .onChange(of: controls.useShortcuts) { _, _ in controls.register(for: model) }
            if let error = controls.shortcutError {
                DFNotice(tone: .warning, title: "指针快捷键不可用", message: error)
            }
            ForEach(Array(model.pointerTargets.prefix(9).enumerated()), id: \.element.id) { index, session in
                DFDivider()
                DFSettingRow(title: session.peer.name, detail: controls.useShortcuts ? "⌃⌥⌘\(index + 1)" : "已加入当前场景") {
                    Button("移到这台设备") { model.pointerAction(PointerControls.numbers[index]) }
                        .buttonStyle(.df(.secondary, compact: true))
                        .disabled(!model.screenCrossing || !model.canConfigureInputLayout || !model.canChangeLocalInput)
                }
            }
        }
    }

    private var inputSection: some View {
        DFSection("键鼠输入", icon: .keyboard, padding: DFSpace.m) {
            ForEach(model.routingLayout?.displays.filter { !$0.isLocal } ?? [], id: \.key) { display in
                DFSettingRow(title: display.name, detail: "指针速度仅在这块屏幕上生效。") {
                    DFMenuPicker<Double>(accessibilityLabel: "\(display.name) 指针速度",
                                 options: [0.5, 0.75, 1, 1.25, 1.5, 2].map { ($0, "\(Int($0 * 100))%") },
                                 selection: Binding(get: { controls.gain(for: display.key) },
                                                    set: { controls.setGain($0, for: display.key) }))
                }
                DFDivider()
            }
            DFSettingRow(title: "鼠标发送频率", detail: "仅合并移动事件，点击和按键即时发送。下次跨屏时生效。") {
                DFMenuPicker(accessibilityLabel: "鼠标发送频率",
                             options: [0, 125, 250, 500].map { ($0, $0 == 0 ? "自动" : "\($0) Hz") },
                             selection: $controls.rateLimit)
            }
            DFDivider()
            DFToggleRow("交换 Command 和 Control", detail: "仅在从这台 Mac 向其他电脑发送按键时生效。", isOn: $controls.swapCommand)
                .disabled(model.inputControlling)
        }
    }
}
