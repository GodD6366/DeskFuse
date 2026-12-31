import Combine
import DeskFuseAppSupport
import DeskFuseCore
import Foundation

/// Local declarative profiles. Publishing a profile never enables hardware
/// diversion, input receiving, or permission to run a workflow.
@MainActor
final class MouseProfilesModel: ObservableObject {
    private static let reverseWheelKey = "reverseMouseWheel"
    private static let smoothWheelKey = "smoothMouseWheel"
    @Published private(set) var reverseWheel = UserDefaults.standard.bool(forKey: MouseProfilesModel.reverseWheelKey)
    @Published private(set) var smoothWheel = UserDefaults.standard.bool(forKey: MouseProfilesModel.smoothWheelKey)
    private let wheelEngine = MacScrollWheelEngine()
    @Published private(set) var profiles: [MouseProfile] = []
    @Published private(set) var busy = false
    @Published private(set) var loaded = false
    @Published private(set) var error: String?
    @Published private(set) var status = ""
    @Published private(set) var selectionAcknowledged = false {
        didSet {
            if oldValue != selectionAcknowledged {
                DFLog.info("mouse-profiles", "selection acknowledged=\(selectionAcknowledged)")
            }
        }
    }
    @Published private(set) var standardEnabled = false
    @Published private(set) var standardState: StandardMouseMappingState = .disabled
    var standardActive: Bool { standardState == .active }
    @Published var selection: UUID? { didSet { updateAcknowledgement() } }
    private let store: MouseProfileStore
    private weak var connection: MouseProfileConnection?
    private var connections: [ObjectIdentifier: MouseProfileConnection] = [:]
    private var closed = false
    private var generation: UInt64 = 0
    private let standardMapper = StandardMouseMapper()
    private var environmentMonitor: Task<Void, Never>?
    private var gameActive = false
    private(set) var featureAllowsMapping = true
    var onMappingEnabled: ((Bool) -> Void)?

    var selected: MouseProfile? { profiles.first { $0.id == selection } }
    var canPublish: Bool { connection?.isStopped == false }
    private var localMouseEnabled: Bool { featureAllowsMapping && !gameActive && !closed }
    var mappingEnabled: Bool { standardEnabled && localMouseEnabled }

    init(directory: URL) { store = MouseProfileStore(directory: directory) }

    private func startStandardMapping() {
        guard environmentMonitor == nil, mappingEnabled else { return }
        environmentMonitor = Task { [weak self] in
            if self?.loaded == false { await self?.refresh() }
            while !Task.isCancelled {
                self?.updateStandardMapping()
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    private func syncStandardEnabled() {
        let shouldEnable = selected?.hasAnyMapping == true
        if standardEnabled != shouldEnable {
            standardEnabled = shouldEnable
            reconcileStandardMapping()
        } else if standardEnabled {
            updateStandardMapping()
        }
    }

    func setFeatureAllowsMapping(_ allowed: Bool) {
        featureAllowsMapping = allowed
        reconcileStandardMapping()
        reconcileWheel()
    }

    func setGameActive(_ active: Bool) {
        guard gameActive != active, !closed else { return }
        gameActive = active
        // Release a held replacement now so the game receives the next mouse-up.
        if active { standardMapper.close() }
        reconcileStandardMapping()
        reconcileWheel()
    }

    func setReverseWheel(_ enabled: Bool) {
        reverseWheel = enabled
        UserDefaults.standard.set(enabled, forKey: Self.reverseWheelKey)
        reconcileWheel()
    }

    func setSmoothWheel(_ enabled: Bool) {
        smoothWheel = enabled
        UserDefaults.standard.set(enabled, forKey: Self.smoothWheelKey)
        reconcileWheel()
    }

    func stopLocalWheelGlide() { wheelEngine.stopGlide() }

    private func reconcileWheel() {
        wheelEngine.configure(reverse: reverseWheel && localMouseEnabled, smooth: smoothWheel && localMouseEnabled)
    }

    private func reconcileStandardMapping() {
        if mappingEnabled {
            startStandardMapping()
        } else {
            environmentMonitor?.cancel()
            environmentMonitor = nil
        }
        updateStandardMapping()
        onMappingEnabled?(mappingEnabled)
    }

    func refreshEnvironment() {
        updateStandardMapping(environment: MacInputEnvironment.current())
    }

    private func updateStandardMapping(environment: MacInputEnvironment? = nil) {
        let enabled = mappingEnabled
        standardMapper.update(profile: selected, enabled: enabled, environment: environment ?? MacInputEnvironment.cached())
        let nextState: StandardMouseMappingState = enabled ? standardMapper.state : .disabled
        if standardState != nextState { standardState = nextState }
    }

    func refresh() async {
        guard !closed, !busy else { return }
        busy = true
        defer { busy = false }
        let epoch = generation
        do {
            let values = try await store.load()
            guard !closed, generation == epoch else { return }
            apply(values)
            loaded = true
            if let selected { publish(selected) }
            updateAcknowledgement()
        } catch { report(error) }
    }

    func setButton(_ controlID: UInt16, action: MouseActionIntent?, bundleID: String? = nil) async {
        let previous = selected
        let global: [MouseControlMapping]
        var applications = previous?.applications ?? []
        if let bundleID {
            global = previous?.global ?? []
            if let index = applications.firstIndex(where: { $0.bundleID == bundleID }) {
                let updatedControls = MouseControlMapping.setting(controlID, to: action, in: applications[index].controls)
                applications[index] = MouseApplicationMapping(bundleID: bundleID, controls: updatedControls)
            } else {
                let updatedControls = MouseControlMapping.setting(controlID, to: action, in: [])
                applications.append(MouseApplicationMapping(bundleID: bundleID, controls: updatedControls))
            }
        } else {
            global = MouseControlMapping.setting(controlID, to: action, in: previous?.global ?? [])
        }
        await save(previous: previous, name: previous?.name ?? "鼠标按键", global: global,
                   applications: applications)
    }

    func addApplication(_ bundleID: String) async {
        let trimmed = bundleID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains(" ") else { return }
        let previous = selected
        var applications = previous?.applications ?? []
        guard !applications.contains(where: { $0.bundleID == trimmed }) else { return }
        applications.append(MouseApplicationMapping(bundleID: trimmed, controls: []))
        await save(previous: previous, name: previous?.name ?? "鼠标按键", global: previous?.global ?? [],
                   applications: applications)
    }

    func removeApplication(_ bundleID: String) async {
        let previous = selected
        var applications = previous?.applications ?? []
        let beforeCount = applications.count
        applications.removeAll { $0.bundleID == bundleID }
        guard applications.count != beforeCount else { return }
        await save(previous: previous, name: previous?.name ?? "鼠标按键", global: previous?.global ?? [],
                   applications: applications)
    }

    func resetScope(bundleID: String?) async {
        let previous = selected
        if let bundleID {
            var applications = previous?.applications ?? []
            guard let index = applications.firstIndex(where: { $0.bundleID == bundleID }),
                  !applications[index].controls.isEmpty else { return }
            applications[index] = MouseApplicationMapping(bundleID: bundleID, controls: [])
            await save(previous: previous, name: previous?.name ?? "鼠标按键", global: previous?.global ?? [],
                   applications: applications)
        } else {
            guard !(previous?.global.isEmpty ?? true) else { return }
            await save(previous: previous, name: previous?.name ?? "鼠标按键", global: [],
                   applications: previous?.applications ?? [])
        }
    }

    /// `previous` is the revision captured by the editor, not the live current
    /// selection after a suspension. Store compare-and-save rejects stale edits.
    @discardableResult
    func save(previous: MouseProfile?, name: String, global: [MouseControlMapping],
              applications: [MouseApplicationMapping]) async -> Bool {
        guard !closed, !busy, loaded else { return false }
        busy = true
        defer { busy = false }
        do {
            let values = try await store.edit(previous: previous, name: name, global: global, applications: applications)
            guard !closed else { return false }
            apply(values)
            if let selected { publish(selected) }
            DFLog.info("mouse-profiles", "saved globalMappings=\(global.count) applications=\(applications.count)")
            return true
        } catch { report(error); return false }
    }

    @discardableResult
    func importProfile(_ data: Data) async -> Bool {
        guard data.count <= MouseProfileWireMessage.maximumBodyBytes else {
            report(MouseProfileError.capacity); return false
        }
        do {
            let value = try JSONDecoder().decode(MouseProfile.self, from: data)
            try value.validate()
            return await save(previous: selected, name: value.name, global: value.global, applications: value.applications)
        } catch { report(error); return false }
    }

    func exportProfile(_ profile: MouseProfile) throws -> Data {
        try profile.validate()
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
        let data = try encoder.encode(profile)
        guard data.count <= MouseProfileWireMessage.maximumBodyBytes else { throw MouseProfileError.capacity }
        return data
    }

    private func apply(_ values: [MouseProfile]) {
        let active = MouseProfileStore.active(in: values)
        if let selected {
            guard let active, (active.version, active.id.uuidString) >= (selected.version, selected.id.uuidString) else { return }
        }
        profiles = values
        selection = active?.id
        error = nil
        syncStandardEnabled()
    }

    func register(_ peer: MouseProfileConnection) {
        connections[ObjectIdentifier(peer)] = peer
        peer.onChanged = { [weak self] in self?.updateAcknowledgement() }
        peer.onProfile = { [weak self] profile in
            Task { await self?.receive(profile) }
        }
        if let selected { announce(selected, to: peer) }
    }

    func unregister(_ peer: MouseProfileConnection) {
        connections.removeValue(forKey: ObjectIdentifier(peer))
    }

    private func receive(_ profile: MouseProfile) async {
        guard !closed else { return }
        do {
            let values = try await store.accept(profile)
            guard !closed, let active = MouseProfileStore.active(in: values),
                  selected != active else { return }
            apply(values)
            publish(active)
        } catch { report(error) }
    }

    func attach(_ connection: MouseProfileConnection?) {
        self.connection = connection
        updateAcknowledgement()
    }

    private func announce(_ profile: MouseProfile, to peer: MouseProfileConnection) {
        guard !peer.isStopped, !peer.isAcknowledged(profile) else { return }
        do { try peer.announce(profile) } catch { report(error) }
    }

    func publish(_ profile: MouseProfile) {
        guard !closed, selected == profile else { return }
        for peer in connections.values { announce(profile, to: peer) }
        updateAcknowledgement()
    }

    func close() async {
        guard !closed else { return }
        closed = true; generation &+= 1; connection = nil; connections.removeAll()
        environmentMonitor?.cancel()
        environmentMonitor = nil
        standardMapper.close()
        wheelEngine.configure(reverse: false, smooth: false)
        await store.close()
    }

    private func updateAcknowledgement() {
        guard let connection, !connection.isStopped else {
            selectionAcknowledged = false
            status = "尚未连接支持鼠标配置的对端"
            return
        }
        if let selected, connection.isAcknowledged(selected) {
            selectionAcknowledged = true
            status = "对端已确认当前版本"
        } else {
            selectionAcknowledged = false
            status = "当前版本尚未由对端确认"
        }
    }

    private func report(_ failure: any Error) {
        guard !closed else { return }
        DFLog.warning("mouse-profiles", "operation failed type=\(type(of: failure)) conflict=\(failure as? MouseProfileError == .versionConflict)")
        if failure as? MouseProfileError == .versionConflict {
            error = "配置已变化，请重新读取后再保存或发布。"
        } else {
            error = "鼠标配置操作未完成：\(String(describing: failure).prefix(384))。重新读取后重试；仍失败时复制诊断反馈。"
        }
    }
}
