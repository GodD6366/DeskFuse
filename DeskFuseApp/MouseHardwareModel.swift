import AppKit
import Combine
import CoreGraphics
import DeskFuseAppSupport
import DeskFuseCore
import Foundation

struct MouseControlRow: Identifiable, Equatable {
    let controlID: UInt16
    let taskID: Int
    let flags: UInt16
    let divertable: Bool
    let virtual: Bool
    let persistent: Bool
    let supportsRawXY: Bool
    let reporting: UInt16?
    let diverted: Bool?
    let remap: String?
    let cleanForTemporaryDivert: Bool

    var id: UInt16 { controlID }
    var hex: String { String(format: "0x%04x", controlID) }
    var canSelect: Bool {
        divertable && !virtual && diverted != true && cleanForTemporaryDivert
    }

    init(
        controlID: UInt16,
        taskID: Int,
        flags: UInt16,
        divertable: Bool,
        virtual: Bool,
        persistent: Bool,
        supportsRawXY: Bool,
        reporting: UInt16?,
        diverted: Bool?,
        remap: String?,
        cleanForTemporaryDivert: Bool
    ) {
        self.controlID = controlID
        self.taskID = taskID
        self.flags = flags
        self.divertable = divertable
        self.virtual = virtual
        self.persistent = persistent
        self.supportsRawXY = supportsRawXY
        self.reporting = reporting
        self.diverted = diverted
        self.remap = remap
        self.cleanForTemporaryDivert = cleanForTemporaryDivert
    }

    init(_ info: HIDPPReprogControlInfo, reporting: HIDPPReprogReportingState?) {
        self.init(
            controlID: info.controlID.rawValue,
            taskID: Int(info.taskID),
            flags: info.flags.rawValue,
            divertable: info.isDivertable,
            virtual: info.flags.isVirtual,
            persistent: info.flags.isPersistentlyDivertable,
            supportsRawXY: info.flags.supportsRawXY,
            reporting: reporting?.flags.rawValue,
            diverted: reporting?.isDiverted,
            remap: reporting?.remap?.description,
            cleanForTemporaryDivert: reporting?.isCleanForTemporaryDivert ?? false
        )
    }

    init(_ info: NativeHIDDivertControlInfo) {
        self.init(
            controlID: info.controlID,
            taskID: info.taskID,
            flags: info.flags,
            divertable: info.divertable,
            virtual: info.virtual,
            persistent: info.persistent,
            supportsRawXY: info.supportsRawXY,
            reporting: info.reporting,
            diverted: info.diverted,
            remap: info.remap,
            cleanForTemporaryDivert: info.isCleanForTemporaryDivert
        )
    }
}

struct MouseHardwareTarget: Equatable {
    let endpointID: UUID
    let deviceIndex: HIDPPDeviceIndex
    let product: String
    let endpoint: NativeHIDDivertEndpoint

    init(
        endpointID: UUID,
        deviceIndex: HIDPPDeviceIndex,
        product: String,
        identity: HIDPPHIDEndpointIdentity
    ) throws {
        self.endpointID = endpointID
        self.deviceIndex = deviceIndex
        self.product = product
        endpoint = try NativeHIDDivertEndpoint(identity: identity)
    }

    var summary: String {
        "\(product.isEmpty ? "Logitech HID++" : product) · 地址 \(deviceIndex.rawValue)"
    }
}

@MainActor
final class MouseHardwareModel: ObservableObject {
    let manager = HIDPPManager()
    let helper = NativeHIDDivertHelperClient()
    let inventory = MouseDeviceInventory()
    @Published private(set) var revision = 0
    @Published private(set) var busy = false
    @Published private(set) var message: String? {
        didSet { DFLog.change("mouse-hardware", "message", from: oldValue, to: message, level: .warning) }
    }
    @Published var deviceIndex = "255"
    @Published var sensorIndex = "0"
    @Published var dpi = "1200"
    @Published var smartShiftThreshold = "50"
    @Published private(set) var helperNotice: String? {
        didSet { DFLog.change("mouse-hardware", "helperNotice", from: oldValue, to: helperNotice, level: .info) }
    }
    @Published private(set) var helperError: String? {
        didSet { DFLog.change("mouse-hardware", "helperError", from: oldValue, to: helperError, level: .warning) }
    }
    @Published private(set) var restoreSummary: String?
    @Published private(set) var controlRows: [MouseControlRow] = []
    @Published var selectedControlIDs: Set<UInt16> = []
    @Published private(set) var helperTarget: MouseHardwareTarget?
    @Published private(set) var mxRemapActive = false
    @Published private(set) var mxRemapNotice: String? {
        didSet { DFLog.change("mouse-hardware", "mxRemapNotice", from: oldValue, to: mxRemapNotice, level: .info) }
    }
    @Published private(set) var mxRemapPressCount = 0
    @Published private(set) var mxRemapError: String? {
        didSet { DFLog.change("mouse-hardware", "mxRemapError", from: oldValue, to: mxRemapError, level: .warning) }
    }
    @Published private(set) var mxRecoveryManifest: String? {
        didSet {
            if gameActive { reconcileBackground() }
        }
    }
    @Published private(set) var g502RemapActive = false
    @Published private(set) var g502RemapPressCount = 0
    @Published private(set) var g502RemapError: String? {
        didSet { DFLog.change("mouse-hardware", "g502RemapError", from: oldValue, to: g502RemapError, level: .warning) }
    }
    var remoteMXLease: () -> UUID? = { nil }
    private var remoteMXPresses = MouseIntentState()
    private var remoteG502Presses = MouseIntentState()
    var canAcceptLocalMXButtons: () -> Bool = { false }
    /// Local profile and master switch, supplied by DevicesModel. They stay
    /// valid while the window is closed so remapping is not page-scoped.
    var localMXProfile: (@MainActor () -> MouseProfile?)?
    var localMXMappingEnabled: (@MainActor () -> Bool)?
    private struct MXRemapDesired: Equatable {
        let address: MouseDeviceOption.Address
        let remoteLease: UUID?
        let profileID: UUID
        let profileVersion: UInt64
        let controls: Set<UInt16>
        /// What the divert session writes to the mouse; lease/profile only route intents.
        func sameHardware(as other: Self) -> Bool { address == other.address && controls == other.controls }
    }
    private var mxExecution: MXButtonExecution?
    private var mxSink: MacCGEventSink?
    private var mxArmTask: Task<Void, Never>?
    private var mxStopTask: Task<Void, Never>?
    private var mxIntentTask: Task<Void, Never>?
    private var mxIntentContinuation: AsyncStream<MouseIntentEvent>.Continuation?
    private var mxToken: UUID?
    private var mxDesired: MXRemapDesired?
    private var gameActive = false
    private var backgroundRequested = false
    private var mxBackground: Task<Void, Never>?
    private var mxInventory: Task<Void, Never>?
    private var mxRetryAt: ContinuousClock.Instant?
    private var mxReassertAt: ContinuousClock.Instant?
    private enum WheelCheck {
        case settled, retry(ContinuousClock.Instant)
    }
    private var wheelChecks: [MouseDeviceOption.Address: WheelCheck] = [:]
    private var mxActivity: NSObjectProtocol?
    private var g502Execution: MXButtonExecution?
    private var g502Sink: MacCGEventSink?
    private var g502ArmTask: Task<Void, Never>?
    private var g502StopTask: Task<Void, Never>?
    private var g502IntentTask: Task<Void, Never>?
    private var g502IntentContinuation: AsyncStream<MouseIntentEvent>.Continuation?
    private var g502Token: UUID?
    private var g502Desired: MXRemapDesired?
    private var g502SpySessionID: UUID?
    private var g502RetryAt: ContinuousClock.Instant?
    private var g502Activity: NSObjectProtocol?

    /// Returns the selected profile only when the existing MouseProfile
    /// connection has received an exact Ack for it. Provided by DevicesModel;
    /// it never grants input or bypasses the profile mailbox.
    var acknowledgedProfile: (@MainActor () -> MouseProfile?)?
    /// Hands one decoded physical-button event to the existing reliable input
    /// controller, which performs profile admission and lease checks.
    var deliverIntent: (@MainActor (MouseIntentEvent) throws -> Void)?
    var canDeliverIntents: (@MainActor () -> Bool)?

    private var operation: Task<Void, Never>?
    private var helperStopTask: Task<Void, Never>?
    private var generation = 0
    private var preparedProfile: (id: UUID, version: UInt64)?
    private var productionSessionID: UUID?
    private var productionManifestPath: String?
    private var managedStopTask: Task<Void, Never>?
    private var managedStopToken: UUID?
    private var managedIntentContinuation: AsyncStream<MouseIntentEvent>.Continuation?
    private var managedIntentTask: Task<Void, Never>?

    var running: Bool { manager.state == .running }

    init() {
        manager.onChange = { [weak self] in
            guard let self else { return }
            self.revision += 1
            if self.mxRemapActive, !self.manager.divertStatuses.contains(where: {
                $0.id == self.productionSessionID && $0.state == .armed
            }) {
                self.requestLocalMXStop()
            }
            if self.g502RemapActive, !self.manager.buttonSpyStatuses.contains(where: {
                $0.id == self.g502SpySessionID && $0.isActive
            }) {
                self.requestLocalG502Stop()
            }
        }
        helper.onStateChange = { [weak self] in self?.helperChanged() }
        helper.onIntent = { [weak self] event in self?.receiveHelperIntent(event) }
        helper.onRestore = { [weak self] receipt in self?.recordRestore(receipt) }
    }

    var selectedControlCount: Int { selectedControlIDs.count }
    var helperRunning: Bool { helper.isRunning }
    var recoveryManifestPath: String? {
        helper.manifestPath
            ?? helper.armReceipt?.manifestPath
            ?? helper.restoreReceipt?.manifestPath
            ?? productionManifestPath
    }
    var helperPhaseDescription: String {
        switch helper.phase {
        case .idle: "未启动"
        case .inspecting: "只读巡检中"
        case .preparing: "已读取控件表，等待显式 arm"
        case .armed: "已临时接管，等待按键事件"
        case .stopping: "正在停止并等待恢复"
        case .restored: "已停止"
        case let .failed(detail): "失败：\(detail)"
        }
    }

    func start() {
        guard !helper.isRunning, mxToken == nil, mxStopTask == nil, g502Token == nil, g502StopTask == nil else {
            message = "实体键改键正在使用鼠标，先停止改键并等待恢复，再启用设备访问。"
            return
        }
        do { try manager.start(); message = nil } catch { record(error) }
    }

    /// Process-wide inventory and remap coordinator. It is idempotent and is
    /// not page-scoped: leaving the mouse page must not restore the buttons.
    func startBackground() {
        backgroundRequested = true
        reconcileBackground()
    }

    func setGameActive(_ active: Bool) {
        guard gameActive != active else { return }
        gameActive = active
        if active {
            requestLocalMXStop()
            requestLocalG502Stop()
            stopInputDiversion()
        }
        reconcileBackground()
    }

    private func reconcileBackground() {
        // Keep recovery running until hardware confirms the original button assignments.
        guard backgroundRequested, !gameActive || mxRecoveryManifest != nil else {
            mxBackground?.cancel(); mxBackground = nil
            mxInventory?.cancel(); mxInventory = nil
            return
        }
        if mxBackground == nil {
            mxBackground = Task { [weak self] in
                while !Task.isCancelled {
                    await self?.reconcileMXRemap()
                    await self?.reconcileG502Remap()
                    await self?.reconcileWheelModes()
                    try? await Task.sleep(for: .seconds(1))
                }
            }
        }
        if mxInventory == nil {
            let inventory = inventory
            mxInventory = Task { await inventory.refresh(using: self) }
        }
    }

    private func reconcileWheelModes() async {
        guard !gameActive, running, !busy, !helper.isRunning, mxArmTask == nil, mxStopTask == nil,
              mxRecoveryManifest == nil, manager.hasWheelSelection else { return }
        let addresses = Set(inventory.options.filter { $0.model != .g502Lightspeed }.compactMap(\.address))
        wheelChecks = wheelChecks.filter { addresses.contains($0.key) }
        for address in addresses {
            switch wheelChecks[address] {
            case .settled: continue
            case .retry(let date) where date > .now: continue
            default: break
            }
            guard !Task.isCancelled,
                  manager.endpoints.contains(where: { $0.id == address.endpoint && $0.isOpen }) else { continue }
            // Retry a sleeping mouse slowly. A native mode button remains under the
            // user's control after the initial reconnect/rearm check.
            do {
                try await ensureMXDeviceAttached(address)
                guard manager.devices.contains(where: {
                    $0.endpointID == address.endpoint && $0.deviceIndex == address.index && $0.capabilities.smartShiftAvailable
                }) else { wheelChecks[address] = .settled; continue }
                let confirm = try await manager.reconcileWheelMode(address)
                let diverted = mxRemapActive && mxDesired?.address == address && mxDesired?.controls.contains(0xC4) == true
                wheelChecks[address] = confirm || diverted ? .retry(.now.advanced(by: .seconds(3))) : .settled
            } catch {
                wheelChecks[address] = .retry(.now.advanced(by: .seconds(15)))
                if !Task.isCancelled { DFLog.warning("mouse-hardware", "滚轮模式核对未完成 slot=\(address.index.rawValue)") }
            }
        }
    }

    private func reconcileMXRemap() async {
        guard mxBackground != nil, mxArmTask == nil, mxStopTask == nil else { return }
        if !running, !busy, !helper.isRunning {
            do { try manager.start() } catch { record(error) }
        }
        if mxRecoveryManifest != nil {
            guard !busy, managedStopTask == nil, mxRetryAt.map({ $0 <= .now }) ?? true else { return }
            if productionSessionID != nil {
                // A live session whose restore readback failed: retry on the same session.
                await stopManagedDivert()
                return
            }
            guard let address = localMXRecoveryAddress() else { return }
            let task = Task { [weak self] in
                guard let self else { return }
                defer { self.mxArmTask = nil }
                await self.retryAutomaticMXRecovery(address: address)
            }
            mxArmTask = task
            await task.value
            guard mxRecoveryManifest == nil else { return }
        }
        guard let (desired, profile) = localMXConfiguration() else {
            await stopMXRemap()
            if localMXMappingEnabled?() != true {
                mxRetryAt = nil
                if mxRecoveryManifest == nil { mxRemapError = nil }
            }
            return
        }
        if mxRemapActive, let active = mxDesired, active.sameHardware(as: desired),
           manager.divertStatuses.contains(where: { $0.id == productionSessionID && $0.state == .armed }) {
            // Crossing screens or switching profile only reroutes intents; rewriting divert
            // on every crossing raced live button reports and stranded the recovery manifest.
            if active != desired { rerouteMXRemap(to: desired, profile: profile) }
            // Forced takeover: re-divert whatever a reconnect or another mouse app cleared.
            if let sessionID = productionSessionID, mxReassertAt.map({ $0 <= .now }) ?? true {
                mxReassertAt = .now.advanced(by: .seconds(3))
                if let retaken = try? await manager.reassertDivert(sessionID: sessionID),
                   retaken.contains(where: { $0.rawValue == 0xC4 }) {
                    DFLog.info("mouse-hardware", "滚轮模式键重新接管")
                    wheelChecks[desired.address] = nil
                }
            }
            return
        }
        if mxToken != nil { await stopMXRemap(); return }
        guard !busy, productionSessionID == nil, managedStopTask == nil,
              mxRetryAt.map({ $0 <= .now }) ?? true else { return }
        let token = UUID()
        mxToken = token
        let task = Task { [weak self] in
            guard let self else { return }
            defer { self.mxArmTask = nil }
            await self.startMXRemap(desired, profile: profile, token: token)
            if self.productionSessionID == nil { self.mxToken = nil }
        }
        mxArmTask = task
        await task.value
    }

    private func localMXRecoveryAddress() -> MouseDeviceOption.Address? {
        guard mxBackground != nil, running, !helper.isRunning,
              let address = inventory.options.first(where: { $0.model == .mxMaster3 && $0.address != nil })?.address,
              manager.endpoints.contains(where: { $0.id == address.endpoint && $0.isOpen })
        else { return nil }
        return address
    }

    private func localMXConfiguration() -> (MXRemapDesired, MouseProfile)? {
        let lease = remoteMXLease()
        guard !gameActive, mxBackground != nil, running, !helper.isRunning, mxRecoveryManifest == nil,
              localMXMappingEnabled?() == true,
              let profile = lease == nil ? localMXProfile?() : acknowledgedProfile?(),
              let address = inventory.options.first(where: { $0.model == .mxMaster3 && $0.address != nil })?.address,
              manager.endpoints.contains(where: { $0.id == address.endpoint && $0.isOpen })
        else { return nil }
        // Held for as long as mapping is on, across crossings, receiving and other
        // mouse software; intents that cannot be delivered right now are dropped.
        let environment = MacInputEnvironment.cached()
        let controls = MXButtonExecution.configuredControls(profile)
        guard !controls.isEmpty, environment.canCapture, environment.canPost else { return nil }
        return (MXRemapDesired(address: address, remoteLease: lease, profileID: profile.id, profileVersion: profile.version,
                               controls: controls), profile)
    }

    /// Reconcile immediately after an edit or a control transition instead of
    /// waiting for the next one-second tick.
    func refreshMXRemap() {
        mxRetryAt = nil
        g502RetryAt = nil
        Task {
            await self.reconcileMXRemap()
            await self.reconcileG502Remap()
        }
    }

    private func ensureMXDeviceAttached(_ address: MouseDeviceOption.Address) async throws {
        if !manager.devices.contains(where: {
            $0.endpointID == address.endpoint && $0.deviceIndex == address.index
        }) {
            _ = try await manager.attachDevice(endpointID: address.endpoint, deviceIndex: address.index)
        }
    }

    private func retryAutomaticMXRecovery(address: MouseDeviceOption.Address) async {
        do {
            try await ensureMXDeviceAttached(address)
            let result = try await manager.recoverUnrecoveredDiverts(
                endpointID: address.endpoint,
                deviceIndex: address.index
            )
            applyStaleRecoveryResult(result)
        } catch {
            mxRetryAt = .now.advanced(by: .seconds(5))
        }
    }

    @discardableResult
    private func applyStaleRecoveryResult(_ result: HIDPPDivertStaleRecoveryResult) -> Bool {
        switch result {
        case .nonePending:
            mxRecoveryManifest = nil
            return true
        case let .recovered(receipts):
            DFLog.info("mouse-hardware", "已自动恢复上次未正常退出遗留的 MX 实体键接管（\(receipts.count) 份 manifest）")
            productionManifestPath = nil
            mxRecoveryManifest = nil
            mxRemapError = nil
            mxRetryAt = nil
            return true
        case .heldByLiveLease:
            mxRemapError = "鼠标实体键正由恢复助手使用，稍后会自动重试。"
            mxRetryAt = .now.advanced(by: .seconds(5))
            return false
        case let .notVerifiable(manifestPath, _):
            productionManifestPath = manifestPath
            mxRecoveryManifest = manifestPath
            mxRemapError = "上次未正常退出遗留的鼠标实体键尚未确认恢复，正在自动重试；也可以点击「重试恢复」。"
            mxRetryAt = .now.advanced(by: .seconds(5))
            return false
        }
    }

    private func startMXRemap(_ desired: MXRemapDesired, profile: MouseProfile, token: UUID) async {
        do {
            try await ensureMXDeviceAttached(desired.address)
        } catch {
            mxRemapNotice = "暂时无法读取鼠标，实体键改键暂停。"
            return
        }
        guard mxStopTask == nil, localMXConfiguration()?.0 == desired else { return }
        do {
            let staleRecovery = try await manager.recoverUnrecoveredDiverts(
                endpointID: desired.address.endpoint,
                deviceIndex: desired.address.index
            )
            guard applyStaleRecoveryResult(staleRecovery) else { return }
        } catch {
            mxRemapError = "实体键状态恢复失败，稍后会自动重试：\(String(describing: error).prefix(200))"
            mxRetryAt = .now.advanced(by: .seconds(5))
            return
        }
        guard mxStopTask == nil, localMXConfiguration()?.0.sameHardware(as: desired) == true else { return }
        let ids = Set(desired.controls.compactMap(HIDPPControlID.init(rawValue:)))
        guard !ids.isEmpty else { return }
        let (stream, continuation) = AsyncStream<MouseIntentEvent>.makeStream(bufferingPolicy: .bufferingOldest(64))
        mxIntentContinuation = continuation
        do {
            let gate = try HIDPPDivertWriteGate.userRemap(reason: "local mouse button remap")
            let bounds = CGDisplayBounds(CGMainDisplayID())
            let live = CGEvent(source: nil)?.location ?? CGPoint(x: bounds.midX, y: bounds.midY)
            let sink = try MacCGEventSink(bounds: bounds, initialLocation: live, tracksCursor: true)
            let receipt = try await manager.armDivert(
                endpointID: desired.address.endpoint,
                deviceIndex: desired.address.index,
                controlIDs: ids,
                profileID: desired.profileID,
                profileVersion: desired.profileVersion,
                recoveryGate: gate,
                expectedDeviceName: desired.address.name,
                onIntent: { [weak self] event in
                    if case .dropped = continuation.yield(event) {
                        Task { @MainActor in self?.handleLocalMXOverflow(token: token) }
                    }
                },
                onOverflow: { [weak self] _ in
                    Task { @MainActor in self?.handleLocalMXOverflow(token: token) }
                },
                beforeDeviceWrite: { [weak self] in
                    guard let self, self.mxToken == token, self.mxStopTask == nil,
                          self.localMXConfiguration()?.0.sameHardware(as: desired) == true else {
                        throw CancellationError()
                    }
                },
                onUnverifiedArm: { [weak self] manifest in
                    self?.productionManifestPath = manifest
                    self?.mxRecoveryManifest = manifest
                }
            )
            productionSessionID = receipt.arm.sessionID
            productionManifestPath = receipt.arm.manifestPath
            guard mxStopTask == nil, localMXConfiguration()?.0.sameHardware(as: desired) == true else {
                requestLocalMXStop()
                return
            }
            mxExecution = MXButtonExecution(profile: profile)
            mxSink = sink
            mxDesired = desired
            mxRemapActive = true
            mxRemapError = nil
            mxRetryAt = nil
            mxIntentTask = Task { [weak self] in
                for await event in stream {
                    guard !Task.isCancelled, let self, self.mxToken == token, self.mxRemapActive else { return }
                    self.receiveLocalMXIntent(event)
                }
            }
            if mxActivity == nil {
                mxActivity = ProcessInfo.processInfo.beginActivity(
                    options: [.userInitiated, .latencyCritical], reason: "DeskFuse 鼠标实体键改键")
            }
            wheelChecks[desired.address] = nil
            mxRemapNotice = "实体键改键已启用。"
        } catch {
            continuation.finish()
            mxIntentContinuation = nil
            guard !(error is CancellationError) else { return }
            mxRemapError = "实体键改键未能启用：\(String(describing: error).prefix(256))"
            mxRetryAt = .now.advanced(by: .seconds(15))
        }
    }

    private func handleLocalMXOverflow(token: UUID) {
        guard mxToken == token, mxStopTask == nil else { return }
        mxRemapError = "实体键事件队列溢出，正在恢复鼠标原有功能。"
        requestLocalMXStop()
    }

    private func receiveLocalMXIntent(_ armed: MouseIntentEvent) {
        guard mxSink != nil, mxExecution != nil, let current = mxDesired else { return }
        if armed.controlID == 0xC4, armed.phase == .down {
            DFLog.info("mouse-hardware", "收到已改键的滚轮模式键按下")
        }
        // Route under the live controller state, not the one-second reconcile snapshot.
        if let (live, profile) = localMXConfiguration(), live != current, live.sameHardware(as: current) {
            rerouteMXRemap(to: live, profile: profile)
        }
        guard let sink = mxSink, let desired = mxDesired else { return }
        do {
            // The divert router stamps the profile it was armed with; route under the current one.
            let event = try MouseIntentEvent(profileID: desired.profileID, profileVersion: desired.profileVersion,
                                             controlID: armed.controlID, phase: armed.phase,
                                             deltaX: armed.deltaX, deltaY: armed.deltaY)
            if let lease = desired.remoteLease {
                guard lease == remoteMXLease(), let deliverIntent, localMXMappingEnabled?() == true else { return }
                if event.phase == .down {
                    guard let profile = acknowledgedProfile?(), profile.id == event.profileID,
                          profile.version == event.profileVersion else { return }
                }
                var next = remoteMXPresses
                do { try next.apply(event) } catch MouseProfileError.unmatchedRelease { return } // pressed before rerouting
                try deliverIntent(event)
                remoteMXPresses = next
                if event.phase == .down { mxRemapPressCount += 1 }
                return
            }
            // Mid-transition or another device is driving this Mac: swallow, keep the takeover.
            guard canAcceptLocalMXButtons() else { return }
            guard MacInputEnvironment.cached().canPost else { throw MouseProfileError.permissionDenied }
            let hotKeys = CFPreferencesCopyAppValue("AppleSymbolicHotKeys" as CFString, "com.apple.symbolichotkeys" as CFString)
                as? [String: Any] ?? [:]
            let frontmostBundleID = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
            if let batch = try mxExecution?.next(event, hotKeys: hotKeys, targetBundleID: frontmostBundleID) {
                try sink.apply(batch)
                if event.phase == .down { mxRemapPressCount += 1 }
            }
        } catch {
            mxRemapError = error is MXButtonExecutionError
                ? "系统快捷键未启用或没有可用绑定，请在系统键盘快捷键设置中检查。"
                : "鼠标动作未能提交：\(String(describing: error).prefix(256))"
        }
    }

    private func rerouteMXRemap(to desired: MXRemapDesired, profile: MouseProfile) {
        let releases = remoteMXPresses.cancelAll()
        if let lease = mxDesired?.remoteLease, lease == remoteMXLease() {
            for release in releases { try? deliverIntent?(release) }
        }
        _ = mxSink?.emergencyRelease()
        mxExecution = MXButtonExecution(profile: profile)
        mxDesired = desired
    }

    func stopMXRemap() async {
        requestLocalMXStop()
        if let stopTask = mxStopTask {
            await stopTask.value
        } else {
            await mxArmTask?.value
        }
    }

    // MARK: - G502 LIGHTSPEED Button Spy (0x8110)

    private func localG502Configuration() -> (MXRemapDesired, MouseProfile)? {
        let lease = remoteMXLease()
        guard !gameActive, mxBackground != nil, running, !helper.isRunning,
              localMXMappingEnabled?() == true, lease != nil || canAcceptLocalMXButtons(),
              let profile = lease == nil ? localMXProfile?() : acknowledgedProfile?(),
              let address = inventory.options.first(where: { $0.model == .g502Lightspeed && $0.address != nil })?.address,
              manager.endpoints.contains(where: { $0.id == address.endpoint && $0.isOpen })
        else { return nil }
        let environment = MacInputEnvironment.cached()
        let controls = MXButtonExecution.configuredG502Controls(profile)
        guard !controls.isEmpty, environment.canCapture, environment.canPost,
              HIDPPOfficialDriverDetector().detect().isEmpty else { return nil }
        return (MXRemapDesired(address: address, remoteLease: lease, profileID: profile.id, profileVersion: profile.version,
                               controls: controls), profile)
    }

    private func reconcileG502Remap() async {
        guard mxBackground != nil, g502ArmTask == nil, g502StopTask == nil else { return }
        if !running, !busy, !helper.isRunning {
            do { try manager.start() } catch { record(error) }
        }
        guard let (desired, _) = localG502Configuration() else {
            await stopG502Remap()
            let hasConfigured = (localMXProfile?().map { !MXButtonExecution.configuredG502Controls($0).isEmpty } ?? false)
            if localMXMappingEnabled?() != true || !hasConfigured {
                g502RetryAt = nil
                g502RemapError = nil
            }
            return
        }
        if g502RemapActive, g502Desired == desired,
           manager.buttonSpyStatuses.contains(where: { $0.id == g502SpySessionID && $0.isActive }) { return }
        if g502Token != nil {
            await stopG502Remap()
        }
        guard !busy, g502SpySessionID == nil,
              g502RetryAt.map({ $0 <= .now }) ?? true,
              let (latestDesired, latestProfile) = localG502Configuration() else { return }
        let token = UUID()
        g502Token = token
        let task = Task { [weak self] in
            guard let self else { return }
            defer { self.g502ArmTask = nil }
            await self.startG502Remap(latestDesired, profile: latestProfile, token: token)
            if self.g502SpySessionID == nil { self.g502Token = nil }
        }
        g502ArmTask = task
        await task.value
    }

    private func startG502Remap(_ desired: MXRemapDesired, profile: MouseProfile, token: UUID) async {
        do {
            try await ensureMXDeviceAttached(desired.address)
        } catch {
            g502RemapError = "暂时无法读取 G502 鼠标，实体键监听稍后自动重试。"
            g502RetryAt = .now.advanced(by: .seconds(5))
            return
        }
        guard g502StopTask == nil, localG502Configuration()?.0 == desired else { return }
        let (stream, continuation) = AsyncStream<MouseIntentEvent>.makeStream(bufferingPolicy: .bufferingOldest(64))
        g502IntentContinuation = continuation
        do {
            let bounds = CGDisplayBounds(CGMainDisplayID())
            let live = CGEvent(source: nil)?.location ?? CGPoint(x: bounds.midX, y: bounds.midY)
            let sink = try MacCGEventSink(bounds: bounds, initialLocation: live, tracksCursor: true)
            let receipt = try await manager.startMouseButtonSpy(
                endpointID: desired.address.endpoint,
                deviceIndex: desired.address.index,
                controlIDs: desired.controls,
                profileID: desired.profileID,
                profileVersion: desired.profileVersion,
                expectedDeviceName: desired.address.name,
                onIntent: { [weak self] event in
                    if case .dropped = continuation.yield(event) {
                        Task { @MainActor in self?.handleLocalG502Overflow(token: token) }
                    }
                },
                onOverflow: { [weak self] _ in
                    Task { @MainActor in self?.handleLocalG502Overflow(token: token) }
                },
                beforeDeviceWrite: { [weak self] in
                    guard let self, self.g502Token == token, self.g502StopTask == nil,
                          self.localG502Configuration()?.0 == desired else {
                        throw CancellationError()
                    }
                }
            )
            g502SpySessionID = receipt.sessionID
            guard g502StopTask == nil, localG502Configuration()?.0 == desired else {
                requestLocalG502Stop()
                return
            }
            g502Execution = MXButtonExecution(
                profile: profile,
                controls: MXButtonExecution.g502Controls,
                allowsNone: false
            )
            g502Sink = sink
            g502Desired = desired
            g502RemapActive = true
            g502RemapError = nil
            g502RetryAt = nil
            g502IntentTask = Task { [weak self] in
                for await event in stream {
                    guard !Task.isCancelled, let self, self.g502Token == token, self.g502RemapActive else { return }
                    self.receiveLocalG502Intent(event)
                }
            }
            if g502Activity == nil {
                g502Activity = ProcessInfo.processInfo.beginActivity(
                    options: [.userInitiated, .latencyCritical], reason: "DeskFuse G502 实体键监听")
            }
        } catch {
            continuation.finish()
            g502IntentContinuation = nil
            guard !(error is CancellationError) else { return }
            if case HIDPPManagerError.featureUnavailable(.mouseButtonSpy) = error {
                g502RemapError = "当前鼠标固件未报告实体键监听能力（0x8110）。"
            } else {
                g502RemapError = "G502 实体键监听未能启用：\(String(describing: error).prefix(256))"
            }
            g502RetryAt = .now.advanced(by: .seconds(15))
        }
    }

    private func handleLocalG502Overflow(token: UUID) {
        guard g502Token == token, g502StopTask == nil else { return }
        g502RemapError = "G502 实体键事件队列溢出，已暂停监听。"
        requestLocalG502Stop()
    }

    private func receiveLocalG502Intent(_ event: MouseIntentEvent) {
        guard let sink = g502Sink, g502Execution != nil else { return }
        do {
            if let lease = g502Desired?.remoteLease {
                guard lease == remoteMXLease(), let deliverIntent, localMXMappingEnabled?() == true else {
                    requestLocalG502Stop(); return
                }
                if event.phase == .down {
                    guard let profile = acknowledgedProfile?(), profile.id == event.profileID, profile.version == event.profileVersion else {
                        requestLocalG502Stop(); return
                    }
                }
                var next = remoteG502Presses
                try next.apply(event)
                try deliverIntent(event)
                remoteG502Presses = next
                if event.phase == .down { g502RemapPressCount += 1 }
                return
            }
            guard canAcceptLocalMXButtons(), MacInputEnvironment.cached().canPost else {
                throw MouseProfileError.permissionDenied
            }
            let hotKeys = CFPreferencesCopyAppValue("AppleSymbolicHotKeys" as CFString, "com.apple.symbolichotkeys" as CFString)
                as? [String: Any] ?? [:]
            let frontmostBundleID = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
            if let batch = try g502Execution?.next(event, hotKeys: hotKeys, targetBundleID: frontmostBundleID) {
                try sink.apply(batch)
                if event.phase == .down { g502RemapPressCount += 1 }
            }
        } catch {
            g502RemapError = error is MXButtonExecutionError
                ? "系统快捷键未启用或没有可用绑定，请在系统键盘快捷键设置中检查。"
                : "G502 鼠标动作未能提交，已暂停实体键监听。"
            requestLocalG502Stop()
        }
    }

    func stopG502Remap() async {
        requestLocalG502Stop()
        if let stopTask = g502StopTask {
            await stopTask.value
        } else {
            await g502ArmTask?.value
        }
    }

    func requestLocalG502Stop() {
        guard g502Token != nil || g502SpySessionID != nil, g502StopTask == nil else { return }
        g502RemapActive = false
        let releases = remoteG502Presses.cancelAll()
        if let lease = g502Desired?.remoteLease, lease == remoteMXLease() {
            for release in releases { try? deliverIntent?(release) }
        }
        g502Desired = nil
        g502IntentContinuation?.finish()
        g502IntentContinuation = nil
        g502IntentTask?.cancel()
        g502IntentTask = nil
        g502Execution = nil
        _ = g502Sink?.emergencyRelease()
        g502Sink = nil
        if let g502Activity {
            ProcessInfo.processInfo.endActivity(g502Activity)
            self.g502Activity = nil
        }
        g502StopTask = Task { [weak self] in
            guard let self else { return }
            await self.g502ArmTask?.value
            if let sessionID = self.g502SpySessionID {
                self.g502SpySessionID = nil
                try? await self.manager.stopMouseButtonSpy(sessionID: sessionID)
            }
            self.g502Token = nil
            self.g502StopTask = nil
        }
    }

    func requestLocalMXStop() {
        guard mxToken != nil, mxStopTask == nil else { return }
        mxRemapActive = false
        if let address = mxDesired?.address { wheelChecks[address] = .settled }
        let releases = remoteMXPresses.cancelAll()
        if let lease = mxDesired?.remoteLease, lease == remoteMXLease() {
            for release in releases { try? deliverIntent?(release) }
        }
        mxDesired = nil
        mxIntentContinuation?.finish()
        mxIntentContinuation = nil
        mxIntentTask?.cancel()
        mxIntentTask = nil
        mxExecution = nil
        _ = mxSink?.emergencyRelease()
        mxSink = nil
        if let mxActivity {
            ProcessInfo.processInfo.endActivity(mxActivity)
            self.mxActivity = nil
        }
        mxStopTask = Task { [weak self] in
            guard let self else { return }
            await self.mxArmTask?.value
            await self.stopManagedDivert()
            self.mxToken = nil
            self.mxStopTask = nil
            if self.mxRemapError == nil, self.mxRecoveryManifest == nil {
                self.mxRemapNotice = "已恢复鼠标原有功能。"
            }
        }
    }

    func recoverMXRemap() {
        guard let manifest = mxRecoveryManifest, !helper.isRunning else { return }
        mxRetryAt = nil
        run(requiresManager: false) { [self] in
            await stopMXRemap()
            manager.stop()
            defer {
                if !helper.isRunning, !Task.isCancelled {
                    start()
                    if mxRecoveryManifest == nil { refreshMXRemap() }
                }
            }
            do {
                let receipt = try await helper.recover(manifestPath: manifest)
                recordRestore(receipt)
                if receipt.restored {
                    productionSessionID = nil
                    productionManifestPath = nil
                    mxRecoveryManifest = nil
                    mxRemapError = nil
                    mxRetryAt = nil
                    mxRemapNotice = "已回读确认：按键恢复鼠标原有功能。"
                } else {
                    mxRemapNotice = "尚未确认恢复。请确认鼠标已重新连接后重试。"
                }
            } catch {
                mxRemapNotice = "恢复未完成：\(error)"
                throw error
            }
            return mxRemapNotice ?? ""
        }
    }

    /// UI-facing stop. The restore wait is asynchronous; disconnect, sleep and
    /// app-exit paths use `stopAndWait()` instead.
    func stop() {
        generation += 1
        operation?.cancel()
        operation = nil
        busy = false
        let previous = helperStopTask
        helperStopTask = Task { [weak self] in
            await previous?.value
            await self?.performStop()
        }
    }

    func stopAndWait() async {
        generation += 1
        operation?.cancel()
        operation = nil
        busy = false
        let previous = helperStopTask
        let task = Task { [weak self] in
            await previous?.value
            await self?.performStop()
        }
        helperStopTask = task
        await task.value
    }

    /// Non-blocking path for disconnect, revoked lease, boundary return and
    /// sleep. It sends `stop` and waits for exit, but never terminates the
    /// helper before that wait completes.
    func stopInputDiversion() {
        if helper.phase == .inspecting { return }
        guard helper.isRunning || helper.phase == .armed || (mxToken == nil && productionSessionID != nil)
        else { return }
        let previous = helperStopTask
        helperStopTask = Task { [weak self] in
            await previous?.value
            guard let self else { return }
            if self.mxToken == nil { await self.stopManagedDivert() }
            if self.helper.isRunning || self.helper.phase == .armed {
                let outcome = await self.helper.stop()
                self.applyStopOutcome(outcome)
            }
        }
    }

    func waitForInputDiversionStop() async {
        await mxStopTask?.value
        await g502StopTask?.value
        await helperStopTask?.value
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

    // MARK: - REPROG_CONTROLS_V4 read-only table

    func readControlTable(_ device: HIDPPManagerDeviceStatus) {
        run {
            guard let endpoint = self.manager.endpoints.first(where: { $0.id == device.endpointID }) else {
                throw InputWireError.invalidPayload
            }
            let target = try MouseHardwareTarget(
                endpointID: device.endpointID,
                deviceIndex: device.deviceIndex,
                product: endpoint.identity.product,
                identity: endpoint.identity
            )
            let controls = try await self.manager.reprogControlTable(
                endpointID: device.endpointID,
                deviceIndex: device.deviceIndex
            )
            var rows: [MouseControlRow] = []
            for info in controls {
                var reporting: HIDPPReprogReportingState?
                if info.isDivertable {
                    reporting = try? await self.manager.reprogReporting(
                        endpointID: device.endpointID,
                        deviceIndex: device.deviceIndex,
                        controlID: info.controlID
                    )
                }
                rows.append(MouseControlRow(info, reporting: reporting))
            }
            self.helperTarget = target
            self.controlRows = rows
            self.selectedControlIDs = self.selectedControlIDs.filter { id in
                rows.contains { $0.controlID == id && $0.canSelect }
            }
            self.helperError = nil
            self.helperNotice = nil
            return "已读取 \(rows.count) 个控件；只有临时 divert 干净且可接管的项可选。"
        }
    }

    /// Stops the in-process IOKit manager before the helper opens the same
    /// endpoint. Any production divert session is restored first; if that
    /// restore is unverified, the helper is not launched over a live write.
    func prepareHelper() {
        run {
            guard let target = self.helperTarget else {
                throw NativeHIDDivertHelperError.invalidRequest(
                    "先读取一个设备的控件表"
                )
            }
            guard let profile = self.acknowledgedProfile?() else {
                throw NativeHIDDivertHelperError.invalidRequest(
                    "当前 profile 尚未被对端 Ack；先在现有鼠标配置中发布并等待确认"
                )
            }
            guard self.canDeliverIntents?() == true else {
                throw NativeHIDDivertHelperError.invalidRequest(
                    "先开启并保持远端键鼠控制，再准备 arm"
                )
            }
            let selectable = Set(
                self.controlRows.filter(\.canSelect).map(\.controlID)
            )
            let ids = Set(
                self.selectedControlIDs
                    .intersection(selectable)
                    .compactMap(HIDPPControlID.init(rawValue:))
            )
            guard !ids.isEmpty else {
                throw NativeHIDDivertHelperError.invalidRequest("至少勾选一个可接管控件")
            }
            try await self.stopManagerForHelper()
            let request = try NativeHIDDivertDevelopmentRequest(
                endpoint: target.endpoint,
                deviceIndex: target.deviceIndex,
                controlIDs: ids,
                profileID: profile.id,
                profileVersion: profile.version
            )
            let inspection = try await self.helper.prepareDevelopment(request)
            self.controlRows = inspection.controls.map(MouseControlRow.init)
            self.selectedControlIDs = self.selectedControlIDs.filter { id in
                inspection.controls.contains {
                    $0.controlID == id
                        && $0.divertable
                        && !$0.virtual
                        && $0.isCleanForTemporaryDivert
                }
            }
            self.preparedProfile = (profile.id, profile.version)
            self.helperError = nil
            self.helperNotice = "helper 已准备，尚未写入 Divert。确认控件后点击 arm。"
            return "helper 已读取控件表；arm 是单独的显式写入。"
        }
    }

    func armHelper() {
        run(requiresManager: false) {
            guard self.helper.phase == .preparing, self.helperRunning else {
                throw NativeHIDDivertHelperError.notPrepared
            }
            guard !self.gameActive, self.canDeliverIntents?() == true else {
                throw NativeHIDDivertHelperError.invalidRequest(
                    "远端控制已停止；不 arm，避免按键被接管后无法送达"
                )
            }
            guard let profile = self.acknowledgedProfile?(),
                  let prepared = self.preparedProfile,
                  profile.id == prepared.id,
                  profile.version == prepared.version
            else {
                throw NativeHIDDivertHelperError.invalidRequest(
                    "profile 版本变化或尚未 Ack；停止 helper 后重新准备"
                )
            }
            let receipt = try await self.helper.arm()
            self.selectedControlIDs = Set(receipt.controlIDs)
            self.restoreSummary = nil
            self.helperError = nil
            self.helperNotice = "已 arm \(receipt.controlIDs.count) 个控件。按键事件只进入已 Ack profile 的现有可靠输入流；停止时等待恢复 receipt。"
            return "arm 已完成：\(receipt.manifestPath)"
        }
    }

    func requestHelperStatus() {
        run(requiresManager: false) {
            let status = try await self.helper.requestStatus()
            return "helper 状态：\(status.state)，active=\(status.active)，按键报告 \(status.buttonReports)"
        }
    }

    /// UI-facing stop for the helper. It waits for the helper to exit and
    /// write its restore receipt; it never calls terminate first.
    func stopHelper() {
        let previous = helperStopTask
        helperStopTask = Task { [weak self] in
            await previous?.value
            guard let self else { return }
            if self.helper.isRunning || self.helper.phase == .armed {
                let outcome = await self.helper.stop()
                self.applyStopOutcome(outcome)
            }
        }
    }

    func requestRecovery(for manifestPath: String) {
        run(requiresManager: false) {
            if let id = self.productionSessionID {
                if self.manager.state == .running,
                   self.manager.divertStatuses.contains(where: { $0.id == id })
                {
                    throw NativeHIDDivertHelperError.invalidRequest(
                        "生产 Divert 会话仍活动；先停止并等待恢复，再对残留 manifest 执行 --recover"
                    )
                }
                self.productionSessionID = nil
            }
            if self.running {
                self.manager.stop()
            }
            let receipt = try await self.helper.recover(
                manifestPath: manifestPath
            )
            if receipt.restored {
                self.productionManifestPath = nil
            }
            self.recordRestore(receipt)
            return receipt.restored
                ? "已按 manifest 恢复并回读"
                : "恢复未验证：\(receipt.detail)"
        }
    }

    // MARK: - Production evidence path

    /// Callable production integration point. It is intentionally not exposed
    /// by the UI: a caller must supply a real `HIDPPRecoveryEvidence` whose
    /// scenario set covers every required failure. Passing `nil` is not
    /// expressible, and this method never constructs a development gate.
    ///
    /// This path uses the in-process manager, which persists a manifest and
    /// restores through the same manifest format the helper can recover with
    /// `--recover`.
    @discardableResult
    func armManagedDivert(
        evidence: HIDPPRecoveryEvidence,
        device: HIDPPManagerDeviceStatus
    ) async throws -> HIDPPManagerDivertReceipt {
        guard !busy, running, !helper.isRunning else {
            throw NativeHIDDivertHelperError.alreadyRunning
        }
        guard let profile = acknowledgedProfile?() else {
            throw NativeHIDDivertHelperError.invalidRequest(
                "profile 尚未 Ack"
            )
        }
        guard !gameActive, canDeliverIntents?() == true else {
            throw NativeHIDDivertHelperError.invalidRequest(
                "远端键鼠控制未就绪"
            )
        }
        let selectable = Set(controlRows.filter(\.canSelect).map(\.controlID))
        let ids = Set(
            selectedControlIDs
                .intersection(selectable)
                .compactMap(HIDPPControlID.init(rawValue:))
        )
        guard !ids.isEmpty else {
            throw NativeHIDDivertHelperError.invalidRequest("未选择控件")
        }
        let gate = HIDPPDivertWriteGate(evidence: evidence)
        guard gate.allowsWrites else {
            throw HIDPPManagerError.divertGateClosed
        }

        busy = true
        defer { busy = false }
        let (events, continuation) = AsyncStream<MouseIntentEvent>.makeStream(
            bufferingPolicy: .bufferingOldest(256)
        )
        managedIntentContinuation = continuation
        managedIntentTask = Task { @MainActor [weak self] in
            for await event in events {
                self?.receiveManagedIntent(event)
            }
        }
        do {
            let receipt = try await manager.armDivert(
                endpointID: device.endpointID,
                deviceIndex: device.deviceIndex,
                controlIDs: ids,
                profileID: profile.id,
                profileVersion: profile.version,
                recoveryGate: gate,
                allowDevelopmentGate: false,
                onIntent: { [weak self] event in
                    if case .dropped = continuation.yield(event) {
                        Task { @MainActor [weak self] in
                            self?.handleManagedOverflow()
                        }
                    }
                },
                beforeDeviceWrite: { [weak self] in
                    guard self?.gameActive == false else { throw CancellationError() }
                }
            )
            productionSessionID = receipt.arm.sessionID
            productionManifestPath = receipt.arm.manifestPath
            guard !gameActive else {
                await stopManagedDivert()
                throw CancellationError()
            }
            helperNotice = "生产路径已用 recovery evidence 打开 gate；manifest: \(receipt.arm.manifestPath)"
            return receipt
        } catch {
            continuation.finish()
            managedIntentContinuation = nil
            managedIntentTask?.cancel()
            managedIntentTask = nil
            throw error
        }
    }

    // MARK: - Intent delivery

    private func receiveHelperIntent(_ event: MouseIntentEvent) {
        guard !gameActive else { return }
        guard let deliverIntent else {
            if helper.phase == .stopping || helper.phase == .restored { return }
            helperError = "按键事件没有可用的现有输入流；已请求 helper 恢复。"
            stopHelper()
            return
        }
        do {
            try deliverIntent(event)
        } catch {
            if helper.phase == .stopping || helper.phase == .restored {
                return
            }
            helperError = "按键事件未进入已 Ack profile 的可靠输入流：\(String(describing: error).prefix(256))。已请求 helper 恢复。"
            stopHelper()
        }
    }

    private func receiveManagedIntent(_ event: MouseIntentEvent) {
        guard !gameActive else { return }
        do {
            guard let deliverIntent else {
                throw InputControllerError.unavailable
            }
            try deliverIntent(event)
        } catch {
            helperError = "生产路径按键事件未进入现有可靠输入流：\(error)"
            Task { await self.stopManagedDivert() }
        }
    }

    private func handleManagedOverflow() {
        helperError = "生产路径 intent 队列溢出；已请求恢复。"
        Task { await self.stopManagedDivert() }
    }

    // MARK: - Stop and recovery

    private func performStop() async {
        backgroundRequested = false
        reconcileBackground()
        inventory.stop()
        wheelChecks.removeAll()
        await stopMXRemap()
        await stopG502Remap()
        if helper.phase != .inspecting,
           helper.isRunning || helper.phase == .armed
        {
            let outcome = await helper.stop()
            applyStopOutcome(outcome)
        }
        await stopManagedDivert()
        manager.stop()
        message = nil
    }

    private func stopManagerForHelper() async throws {
        await stopMXRemap()
        await stopG502Remap()
        await stopManagedDivert()
        if manager.state != .running {
            productionSessionID = nil
        }
        guard productionSessionID == nil, productionManifestPath == nil else {
            throw NativeHIDDivertHelperError.invalidRequest(
                "生产 Divert 尚未验证恢复；manifest 已保留，请先按 manifest 恢复，再启动 helper"
            )
        }
        manager.stop()
    }

    private func stopManagedDivert() async {
        if let task = managedStopTask {
            await task.value
            return
        }
        let token = UUID()
        managedStopToken = token
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.performManagedStop()
        }
        managedStopTask = task
        await task.value
        if managedStopToken == token {
            managedStopTask = nil
            managedStopToken = nil
        }
    }

    private func performManagedStop() async {
        managedIntentContinuation?.finish()
        managedIntentContinuation = nil
        await managedIntentTask?.value
        managedIntentTask = nil
        guard let id = productionSessionID else { return }
        do {
            let receipt = try await manager.restoreDivert(sessionID: id)
            if receipt.restored {
                productionSessionID = nil
                productionManifestPath = nil
                mxRecoveryManifest = nil
            }
            restoreSummary = receipt.restored
                ? "生产 Divert 已回读恢复（\(receipt.recovery?.results.count ?? 0) 个控件）"
                : "生产 Divert 恢复未验证：\(receipt.detail ?? "readback 未通过")"
            if !receipt.restored {
                mxRecoveryManifest = productionManifestPath
                mxRetryAt = .now.advanced(by: .seconds(5))
                mxRemapError = "鼠标原有功能尚未确认恢复，正在自动重试。"
                helperError = "生产 Divert 恢复未验证；lease/manifest 保留，可用 helper --recover。"
            }
        } catch {
            // Session gone (manager restarted): fall back to manifest recovery instead of looping on a dead ID.
            if manager.state != .running || !manager.divertStatuses.contains(where: { $0.id == id }) {
                productionSessionID = nil
            }
            mxRecoveryManifest = productionManifestPath
            mxRetryAt = .now.advanced(by: .seconds(5))
            mxRemapError = "鼠标原有功能恢复失败，正在自动重试；也可以点击「重试恢复」。"
            helperError = "生产 Divert 恢复失败：\(error)。manifest 保留，可用 helper --recover。"
        }
    }

    private func applyStopOutcome(_ outcome: NativeHIDDivertStopOutcome) {
        preparedProfile = nil
        switch outcome {
        case .notRunning:
            break
        case .restoredWithoutDivert:
            helperNotice = "helper 已退出；本次没有写入 Divert。"
            helperError = nil
        case let .restored(receipt):
            recordRestore(receipt)
            helperNotice = "helper 已退出，恢复已按控件回读验证。"
            helperError = nil
        case let .restorePending(receipt):
            recordRestore(receipt)
            helperError = "恢复未验证；lease/manifest 保留。请用 --recover 重试，不要直接重启 helper。"
        case let .unresponsive(message):
            helperError = message
        case let .exitedWithoutReceipt(status):
            helperError = "helper 已退出（status \(status)）但没有恢复 receipt；manifest 保留给 --recover。"
        }
    }

    private func recordRestore(_ receipt: NativeHIDDivertRestoreReceipt) {
        restoreSummary = receipt.restored
            ? "恢复已回读验证 · \(receipt.reason) · \(receipt.results.count) 个控件"
            : "恢复未验证 · \(receipt.reason) · \(receipt.detail)"
    }

    private func helperChanged() {
        revision += 1
        if let error = helper.lastError, !error.isEmpty {
            helperError = error
        }
        if helper.phase == .restored {
            preparedProfile = nil
        }
    }

    // MARK: - Operation plumbing

    private func run(
        requiresManager: Bool = true,
        _ body: @escaping @MainActor () async throws -> String
    ) {
        guard !busy else { return }
        if requiresManager {
            guard running, !helper.isRunning else { return }
        }
        busy = true
        message = nil
        let expected = generation
        operation = Task {
            defer { self.busy = false; self.operation = nil }
            do {
                let result = try await body()
                guard self.generation == expected, !Task.isCancelled else { return }
                self.message = result
            } catch {
                if self.generation == expected {
                    if let helperError = error as? NativeHIDDivertHelperError {
                        self.helperError = helperError.description
                    }
                    self.record(error)
                }
            }
        }
    }

    private func record(_ error: any Error) {
        message = "设备操作未完成：\(String(describing: error).prefix(512))。可停止后重新启用；仍失败时复制诊断反馈。"
    }
}
