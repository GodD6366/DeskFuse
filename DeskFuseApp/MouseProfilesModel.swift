import Combine
import DeskFuseAppSupport
import DeskFuseCore
import Foundation

/// Local declarative profiles. Publishing a profile never enables hardware
/// diversion, input receiving, or permission to run a workflow.
@MainActor
final class MouseProfilesModel: ObservableObject {
    private static let standardEnabledKey = "standardMouseMappingEnabled"
    static var storedStandardEnabled: Bool { UserDefaults.standard.bool(forKey: standardEnabledKey) }
    @Published private(set) var profiles: [MouseProfile] = []
    @Published private(set) var busy = false
    @Published private(set) var loaded = false
    @Published private(set) var error: String? {
        didSet { DFLog.change("mouse-profiles", "error", from: oldValue, to: error, level: .warning) }
    }
    @Published private(set) var status = ""
    @Published private(set) var selectionAcknowledged = false
    @Published private(set) var standardEnabled = MouseProfilesModel.storedStandardEnabled
    @Published private(set) var standardActive = false
    @Published var selection: UUID? { didSet { updateAcknowledgement() } }
    private let store: MouseProfileStore
    private weak var connection: MouseProfileConnection?
    private var closed = false
    private var generation: UInt64 = 0
    private let standardMapper = StandardMouseMapper()
    private var environmentMonitor: Task<Void, Never>?
    private var featureAllowsMapping = true
    var onMappingEnabled: ((Bool) -> Void)?

    var selected: MouseProfile? { profiles.first { $0.id == selection } }
    var canPublish: Bool { connection?.isStopped == false }
    var mappingEnabled: Bool { standardEnabled && featureAllowsMapping }

    init(directory: URL) { store = MouseProfileStore(directory: directory) }

    private func startStandardMapping() {
        guard !closed, environmentMonitor == nil, standardEnabled, featureAllowsMapping else { return }
        environmentMonitor = Task { [weak self] in
            if self?.loaded == false { await self?.refresh() }
            while !Task.isCancelled {
                self?.updateStandardMapping()
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    func setStandardEnabled(_ enabled: Bool) {
        guard standardEnabled != enabled else { return }
        standardEnabled = enabled
        UserDefaults.standard.set(enabled, forKey: Self.standardEnabledKey)
        reconcileStandardMapping()
    }

    func setFeatureAllowsMapping(_ allowed: Bool) {
        featureAllowsMapping = allowed
        reconcileStandardMapping()
    }

    private func reconcileStandardMapping() {
        if standardEnabled && featureAllowsMapping {
            startStandardMapping()
        } else {
            environmentMonitor?.cancel()
            environmentMonitor = nil
        }
        updateStandardMapping()
        onMappingEnabled?(mappingEnabled)
    }

    private func updateStandardMapping() {
        let enabled = mappingEnabled
        standardMapper.update(profile: selected, enabled: enabled, environment: MacInputEnvironment.cached())
        let active = enabled && standardMapper.isActive
        if standardActive != active { standardActive = active }
    }

    func refresh() async {
        guard !closed, !busy else { return }
        busy = true
        defer { busy = false }
        let epoch = generation
        do {
            let values = try await store.load()
            guard !closed, generation == epoch else { return }
            profiles = values
            loaded = true
            if !profiles.contains(where: { $0.id == selection }) { selection = profiles.first?.id }
            error = nil
            updateAcknowledgement()
            if standardEnabled { updateStandardMapping() }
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
        if await save(previous: previous, name: previous?.name ?? "鼠标按键", global: global,
                      applications: applications), let profile = selected, canPublish {
            publish(profile)
        }
    }

    func addApplication(_ bundleID: String) async {
        let trimmed = bundleID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains(" ") else { return }
        let previous = selected
        var applications = previous?.applications ?? []
        guard !applications.contains(where: { $0.bundleID == trimmed }) else { return }
        applications.append(MouseApplicationMapping(bundleID: trimmed, controls: []))
        if await save(previous: previous, name: previous?.name ?? "鼠标按键", global: previous?.global ?? [],
                      applications: applications), let profile = selected, canPublish {
            publish(profile)
        }
    }

    func removeApplication(_ bundleID: String) async {
        let previous = selected
        var applications = previous?.applications ?? []
        let beforeCount = applications.count
        applications.removeAll { $0.bundleID == bundleID }
        guard applications.count != beforeCount else { return }
        if await save(previous: previous, name: previous?.name ?? "鼠标按键", global: previous?.global ?? [],
                      applications: applications), let profile = selected, canPublish {
            publish(profile)
        }
    }

    func resetScope(bundleID: String?) async {
        let previous = selected
        if let bundleID {
            var applications = previous?.applications ?? []
            guard let index = applications.firstIndex(where: { $0.bundleID == bundleID }),
                  !applications[index].controls.isEmpty else { return }
            applications[index] = MouseApplicationMapping(bundleID: bundleID, controls: [])
            if await save(previous: previous, name: previous?.name ?? "鼠标按键", global: previous?.global ?? [],
                          applications: applications), let profile = selected, canPublish {
                publish(profile)
            }
        } else {
            guard !(previous?.global.isEmpty ?? true) else { return }
            if await save(previous: previous, name: previous?.name ?? "鼠标按键", global: [],
                          applications: previous?.applications ?? []), let profile = selected, canPublish {
                publish(profile)
            }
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
            let version = previous?.version ?? 0
            guard version < UInt64.max - 1 else { throw MouseProfileError.versionConflict }
            let profile = try MouseProfile(id: previous?.id ?? UUID(), version: version + 1,
                                           name: name, global: global, applications: applications)
            try await store.upsert(profile, replacingVersion: previous?.version)
            let values = try await store.load()
            guard !closed else { return false }
            profiles = values; selection = profile.id; error = nil
            if standardEnabled { updateStandardMapping() }
            status = "已保存到本机，尚未发布到对端"
            return true
        } catch { report(error); return false }
    }

    @discardableResult
    func remove(_ profile: MouseProfile) async -> Bool {
        guard !closed, !busy, loaded else { return false }
        busy = true
        defer { busy = false }
        do {
            try await store.remove(profile.id, replacingVersion: profile.version)
            let values = try await store.load()
            guard !closed else { return false }
            profiles = values
            if selection == profile.id { selection = profiles.first?.id }
            if standardEnabled { updateStandardMapping() }
            error = nil; status = "已删除本机配置；已发送的声明由当前会话按版本保留"
            return true
        } catch { report(error); return false }
    }

    /// Import creates a fresh local identity/version. Peer Acks, permissions and
    /// hardware enablement cannot be imported with a declarative profile.
    @discardableResult
    func importProfile(_ data: Data) async -> Bool {
        guard data.count <= MouseProfileWireMessage.maximumBodyBytes else {
            report(MouseProfileError.capacity); return false
        }
        do {
            let value = try JSONDecoder().decode(MouseProfile.self, from: data)
            try value.validate()
            return await save(previous: nil, name: value.name, global: value.global, applications: value.applications)
        } catch { report(error); return false }
    }

    func exportProfile(_ profile: MouseProfile) throws -> Data {
        try profile.validate()
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
        let data = try encoder.encode(profile)
        guard data.count <= MouseProfileWireMessage.maximumBodyBytes else { throw MouseProfileError.capacity }
        return data
    }

    func attach(_ connection: MouseProfileConnection?) {
        self.connection = connection
        connection?.onChanged = { [weak self] in self?.updateAcknowledgement() }
        updateAcknowledgement()
    }

    func publish(_ profile: MouseProfile) {
        guard !closed, !busy, let connection, !connection.isStopped else { return }
        do {
            guard profiles.contains(profile) else { throw MouseProfileError.versionConflict }
            try connection.announce(profile)
            error = nil
            status = connection.isAcknowledged(profile) ? "对端已确认当前版本" : "已排队发送，等待对端确认"
        } catch { report(error) }
    }

    func close() async {
        guard !closed else { return }
        closed = true; generation &+= 1; connection = nil
        environmentMonitor?.cancel()
        environmentMonitor = nil
        standardMapper.close()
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
        if failure as? MouseProfileError == .versionConflict {
            error = "配置已变化，请重新读取后再保存或发布。"
        } else {
            error = "鼠标配置操作未完成：\(String(describing: failure).prefix(384))。重新读取后重试；仍失败时复制诊断反馈。"
        }
    }
}
