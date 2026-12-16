import AppKit
import DeskFuseAppSupport
import DeskFuseCore
import Foundation

@MainActor
final class MigrationModel: ObservableObject {
    @Published private(set) var busy = false
    @Published private(set) var report = "选择旧数据源创建计划，或打开已有计划。没有操作会在打开窗口时自动执行。"
    @Published private(set) var error: String? {
        didSet {
            if error != nil, error != oldValue { DFLog.warning("migration", "migration operation failed") }
        }
    }
    @Published private(set) var bundle: URL?
    @Published private(set) var snapshot: NativeMigrationAppSnapshot?
    @Published private(set) var source: URL?
    @Published private(set) var lockFile: URL?
    @Published private(set) var workFolder: URL?
    @Published var includeHistory = true
    @Published var includeSettings = true
    @Published var database = "state.sqlite3"
    @Published var blobs = "blobs"
    @Published var v1Stopped = false
    @Published var allowPartial = false
    @Published var overwritePreferences = false
    @Published var overwriteDefinitions = false
    @Published var overwriteAutomation = false
    @Published var overwriteMouseProfiles = false
    @Published private(set) var target: URL
    @Published private(set) var current: URL
    @Published private(set) var quickStatus: String?
    let base: URL
    let identity: String
    let legacySource: URL = NativeAppIdentity.legacyDataDirectory()
    private let beginMaintenance: @MainActor () async throws -> Void
    private let endMaintenance: @MainActor () -> Void
    private let mayStart: @MainActor () -> Bool

    private func canStart() -> Bool {
        guard !busy else { return false }
        guard mayStart() else { error = "正在清理旧版文件，请等清理结束后再试。"; return false }
        return true
    }

    var hasLegacySource: Bool { NativeAutoMigrationStore.hasLegacyDatabase(in: legacySource) }
    var isUsingImportedData: Bool { current.standardizedFileURL != base.standardizedFileURL }

    func runQuickImport() async {
        guard canStart() else { return }
        busy = true; error = nil; quickStatus = "正在从旧版 DeskFuse 导入剪贴板历史与设置…"
        defer { busy = false }
        var suspended = false
        DFLog.info("migration", "quick import started")
        do {
            let prepared = try await NativeMigrationAppService.prepareAutomaticMigration(
                base: base,
                legacySource: legacySource,
                identity: identity
            )
            try await beginMaintenance(); suspended = true
            try await NativeMigrationAppService.adoptPreparedAutomaticMigration(
                prepared,
                base: base,
                current: current,
                identity: identity
            )
            current = prepared.target
            target = prepared.target
            let countText = String(prepared.importedEntries)
            let summary = prepared.settingsMigrated
                ? "已完成一键导入（\(countText) 条剪贴板历史及设置），原旧版数据保留未改动。"
                : "已完成一键导入（\(countText) 条剪贴板历史），原旧版数据保留未改动。"
            DFLog.info("migration", "quick import completed entries=\(prepared.importedEntries) settings=\(prepared.settingsMigrated)")
            quickStatus = summary
            report = summary
        } catch {
            quickStatus = nil
            self.error = error.localizedDescription
        }
        if suspended { endMaintenance() }
    }

    init(base: URL, current: URL, identity: String, begin: @escaping @MainActor () async throws -> Void,
         end: @escaping @MainActor () -> Void, mayStart: @escaping @MainActor () -> Bool) {
        self.base = base; self.current = current
        self.target = NativeRuntimeLocationStore.importedTarget(base: base); self.identity = identity
        beginMaintenance = begin; endMaintenance = end
        self.mayStart = mayStart
    }
    func selectSource() { source = selectDirectory(message: "选择已停止的 v1 数据快照根目录，不会自动查找生产数据。") }
    func selectWorkspace() { workFolder = selectDirectory(message: "选择迁移工作目录；计划、备份和暂存分别位于其独立子目录。") }
    func selectLock() {
        let panel = NSOpenPanel(); panel.canChooseDirectories = false
        panel.message = "选择 v1 实际使用的实例锁文件；任意其他文件不能证明 v1 已停止。"
        if panel.runModal() == .OK { lockFile = panel.url }
    }
    private func selectDirectory(message: String) -> URL? {
        let panel = NSOpenPanel(); panel.canChooseDirectories = true; panel.canChooseFiles = false; panel.message = message
        return panel.runModal() == .OK ? panel.url : nil
    }
    func openPlan() async {
        guard canStart(), let selected = selectDirectory(message: "选择包含 plan.json 的已有迁移计划目录。"),
              canStart() else { return }
        busy = true; error = nil
        defer { busy = false }
        do {
            let selectedTarget = try await NativeMigrationAppService.planTarget(bundle: selected, base: base, identity: identity)
            let read = try await NativeMigrationAppService.inspect(bundle: selected, target: selectedTarget, identity: identity)
            target = selectedTarget
            bundle = selected; snapshot = read; report = read.text
        } catch { self.error = error.localizedDescription }
    }
    func reload() async {
        guard canStart(), let bundle else { return }
        busy = true; error = nil
        defer { busy = false }
        do {
            let read = try await NativeMigrationAppService.inspect(bundle: bundle, target: target, identity: identity)
            snapshot = read; report = read.text
        } catch { snapshot = nil; self.error = error.localizedDescription }
    }
    func createPlan() async {
        guard canStart(), v1Stopped, let source, let lockFile, let workFolder, includeSettings || includeHistory else { return }
        busy = true; error = nil
        defer { busy = false }
        do {
            let newTarget = NativeRuntimeLocationStore.importedTarget(base: base)
            let config = NativeMigrationConfiguration(
                roots: .init(workspace: workFolder.appendingPathComponent("workspace"), source: source,
                             staging: workFolder.appendingPathComponent("staging"), target: newTarget),
                v1InstanceLock: lockFile, identity: .init(localDeviceID: identity),
                settings: includeSettings ? .init(database: database) : nil,
                history: includeHistory ? .init(database: database, blobs: blobs) : nil)
            let configData = try JSONEncoder().encode(config)
            let output = workFolder.appendingPathComponent("plan-" + UUID().uuidString.lowercased())
            let read = try await NativeMigrationAppService.create(configuration: configData, bundle: output,
                target: newTarget, identity: identity)
            target = newTarget
            bundle = output; snapshot = read; report = read.text
        } catch { self.error = error.localizedDescription }
    }
    var readyToCreate: Bool { source != nil && lockFile != nil && workFolder != nil && v1Stopped && (includeHistory || includeSettings) }
    var options: NativeMigrationReviewActivationOptions {
        .init(allowPartial: allowPartial, overwritePreferences: overwritePreferences,
              overwriteDefinitions: overwriteDefinitions, overwriteAutomation: overwriteAutomation,
              overwriteMouseProfiles: overwriteMouseProfiles)
    }
    func perform(_ action: NativeMigrationAppAction) async {
        guard canStart() else { return }
        if action != .original && action != .previous {
            guard v1Stopped, bundle != nil, snapshot != nil else { return }
        }
        busy = true; error = nil
        defer { busy = false }
        DFLog.info("migration", "action=\(action.rawValue) started")
        let selectedOptions = options
        var suspended = false
        do {
            if action == .rollback, target.standardizedFileURL == current.standardizedFileURL {
                throw MigrationError.phaseConflict("请先切回原生旧目录，再撤回当前已选数据的迁移输出")
            }
            try await beginMaintenance(); suspended = true
            if action == .previous {
                current = try await NativeMigrationAppService.usePrevious(base: base, current: current)
                report = "已切换到上次使用的数据目录。两个目录均保留。"
            } else if action == .original {
                try await NativeMigrationAppService.useOriginal(base: base, current: current)
                current = base
                report = "已切回原生旧目录。迁移数据和备份保留。"
            } else if let bundle, let snapshot {
                if action == .adopt {
                    try await NativeMigrationAppService.adopt(bundle: bundle, base: base, current: current, target: target,
                        identity: identity, expectedPlan: snapshot.planFingerprint, expectedInput: snapshot.inputFingerprint)
                    current = target
                    report = "已选择迁移数据，正在重新打开。原生旧目录与 v1 源保持原样。"
                } else {
                    let read = try await NativeMigrationAppService.execute(action, bundle: bundle, target: target, identity: identity,
                        expectedPlan: snapshot.planFingerprint, expectedInput: snapshot.inputFingerprint, options: selectedOptions)
                    self.snapshot = read; report = read.text
                }
            }
            DFLog.info("migration", "action=\(action.rawValue) completed")
        } catch {
            DFLog.warning("migration", "action=\(action.rawValue) failed type=\(type(of: error))")
            self.snapshot = nil
            self.error = "操作未确认成功：\(error.localizedDescription)。请重新读取计划状态后选择续接或撤回；不要重复创建计划覆盖现场。"
        }
        if suspended { endMaintenance() }
    }
}
