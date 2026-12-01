import DeskFuseCore
import Foundation

public struct NativeMigrationAppSnapshot: Sendable {
    public let planFingerprint: String
    public let inputFingerprint: String
    public let text: String
    public let started: Bool
    public let committed: Bool
    public let rolledBack: Bool
}

public enum NativeMigrationAppAction: String, CaseIterable, Identifiable, Sendable {
    case precheck, run, resume, rollback, review, activate, rollbackReview, adopt, original, previous
    public var id: String { rawValue }
    public var title: String {
        switch self {
        case .precheck: "预检目标"
        case .run: "运行迁移"
        case .resume: "续接中断迁移"
        case .rollback: "撤回迁移输出"
        case .review: "检查审核激活"
        case .activate: "激活审核配置"
        case .rollbackReview: "撤回审核激活"
        case .adopt: "使用已迁移数据"
        case .original: "切回原生旧目录"
        case .previous: "切回上次数据目录"
        }
    }
}

/// Same planner/transaction/activator as the CLI. The caller closes the current
/// AppRuntime before touching its target and keeps the maintenance gate closed
/// until this synchronous transaction has fully settled.
public enum NativeMigrationAppService {
    @concurrent public static func create(configuration: Data, bundle: URL,
                                         target: URL, identity: String) async throws -> NativeMigrationAppSnapshot {
        let decoded = try JSONDecoder().decode(NativeMigrationConfiguration.self, from: configuration)
        try validate(target: decoded.roots.target, identity: decoded.identity.localDeviceID,
                     expectedTarget: target, expectedIdentity: identity)
        let built = try NativeMigrationPlanner().build(configurationData: configuration)
        defer { built.cleanup() }
        try NativeMigrationPlanBundle.save(built, to: bundle)
        let loaded = try checkedPlan(bundle, target: target, identity: identity)
        return try snapshot(loaded, extra: "计划已保存；尚未修改目标数据。")
    }

    @concurrent public static func inspect(bundle: URL, target: URL, identity: String) async throws -> NativeMigrationAppSnapshot {
        try snapshot(checkedPlan(bundle, target: target, identity: identity), extra: "只读计划与事务状态。")
    }

    @concurrent public static func execute(_ action: NativeMigrationAppAction, bundle: URL,
                                          target: URL, identity: String,
                                          expectedPlan: String, expectedInput: String,
                                          options: NativeMigrationReviewActivationOptions) async throws -> NativeMigrationAppSnapshot {
        let loaded = try checkedPlan(bundle, target: target, identity: identity)
        guard loaded.planFingerprint == expectedPlan, loaded.inputFingerprint == expectedInput else {
            throw MigrationError.phaseConflict("计划已变化，请重新读取并审核")
        }
        let status = try loaded.status()
        var extra = ""
        switch action {
        case .precheck:
            let lease = try MigrationQuiescenceLease(url: loaded.v1InstanceLock)
            defer { lease.close() }
            let report = try MigrationPrecheck().run(paths: loaded.paths, plan: loaded.plan,
                options: .init(sourceIsQuiescent: true, quiescenceLockURL: loaded.v1InstanceLock,
                               freeSpaceReserveBytes: loaded.freeSpaceReserveBytes), quiescenceLease: lease)
            extra = "预检通过：源 \(report.sourceByteCount) 字节，输出 \(report.outputByteCount) 字节。未写目标。"
        case .run:
            guard !status.started else { throw MigrationError.phaseConflict("已有事务，请选择续接或撤回") }
            let result = try loaded.transaction().run()
            extra = "迁移已提交 \(result.publishedOutputs.count) 个输出；配置/工作流仍需审核激活。"
        case .resume:
            switch try loaded.transaction().resume() {
            case .committed(let result): extra = "续接完成：\(result.publishedOutputs.count) 个输出。"
            case .rolledBack: extra = "已续接完成撤回事务。"
            }
        case .rollback:
            // Reviewed models must first be rolled back through their own
            // digest-bound journal before removing their source review outputs.
            if status.committed {
                let review = try NativeMigrationReviewActivator().inspect(loaded: loaded, options: options)
                guard review.journalState == nil || review.journalState == "rolledBack" else {
                    throw MigrationError.phaseConflict("已有配置激活 journal，请先撤回审核激活，再撤回迁移输出")
                }
            }
            let result = try loaded.transaction().rollback()
            extra = "已撤回 \(result.withdrawnOutputs.count) 个输出；受保护的 v1 备份保留。"
        case .review, .activate:
            let activator = NativeMigrationReviewActivator()
            let report = try action == .activate
                ? activator.apply(loaded: loaded, options: options)
                : activator.inspect(loaded: loaded, options: options)
            extra = reviewText(report)
        case .adopt, .original, .previous:
            throw MigrationError.invalidArgument("data selection requires the explicit adoption operation")
        case .rollbackReview:
            let report = try NativeMigrationReviewActivator().rollback(loaded: loaded)
            extra = "配置恢复状态：\(report.journalState)；实际恢复：\(report.performed)\n"
                + report.conflicts.prefix(100).joined(separator: "\n")
        }
        return try snapshot(loaded, extra: extra)
    }

    @concurrent public static func planTarget(bundle: URL, base: URL, identity: String) async throws -> URL {
        let loaded = try NativeMigrationPlanBundle.load(from: bundle)
        guard try NativeRuntimeLocationStore.isManagedTarget(loaded.paths.resolvedTargetRoot, base: base),
              loaded.report.identity.localDeviceID.lowercased() == identity.lowercased() else {
            throw MigrationError.phaseConflict("只能打开本机身份、Imported 受管目录中的计划；其他计划请使用 CLI")
        }
        return loaded.paths.resolvedTargetRoot
    }

    @concurrent public static func adopt(bundle: URL, base: URL, current: URL, target: URL, identity: String,
                                        expectedPlan: String, expectedInput: String) async throws {
        let loaded = try checkedPlan(bundle, target: target, identity: identity)
        let status = try loaded.status()
        guard loaded.planFingerprint == expectedPlan, loaded.inputFingerprint == expectedInput,
              status.committed, !status.rolledBack else {
            throw MigrationError.phaseConflict("只有已提交且指纹一致的计划可以切换使用")
        }
        if loaded.requiresUserActivation,
           NativeMigrationReviewActivator().hasReviewModels(in: loaded) {
            let report = try NativeMigrationReviewActivator().inspect(loaded: loaded)
            if report.journalState == "committed" {
                guard try NativeMigrationReviewActivator().inspectRollback(loaded: loaded).restorable else {
                    throw MigrationError.phaseConflict("已激活配置在其后改变，请核对后再切换")
                }
            } else {
                guard report.canApply, report.changes.allSatisfy({ $0.action == "skip" }) else {
                    throw MigrationError.phaseConflict("请先完成审核配置激活，再切换到迁移数据")
                }
            }
        }
        switch try loaded.transaction().resume() {
        case .committed: break
        case .rolledBack: throw MigrationError.phaseConflict("事务已撤回，不能切换")
        }
        let preferencesStore = NativePreferencesStore(directory: target.appendingPathComponent("Settings"))
        let preferences: NativePreferences
        do { preferences = try await preferencesStore.load(); await preferencesStore.close() }
        catch { await preferencesStore.close(); throw error }
        let limits = try HistoryLimits(entries: preferences.historyEntries, bytes: preferences.historyPayloadBytes)
        try NativeRuntimeLocationStore.validateImportedHistory(target: target, limits: limits)
        try NativeRuntimeLocationStore.select(target, base: base, expectedCurrent: current,
                                             planFingerprint: expectedPlan)
    }

    @concurrent public static func useOriginal(base: URL, current: URL) async throws {
        try NativeRuntimeLocationStore.useOriginal(base: base, expectedCurrent: current)
    }

    @concurrent public static func usePrevious(base: URL, current: URL) async throws -> URL {
        try NativeRuntimeLocationStore.usePrevious(base: base, expectedCurrent: current)
    }

    @concurrent public static func localIdentity() async throws -> String {
        try NativeIdentity.loadOrCreate(fileURL: NativeAppIdentity.identityKeyFileURL()).deviceID.fingerprint
    }

    private static func validate(target: URL, identity: String, expectedTarget: URL, expectedIdentity: String) throws {
        guard try MigrationPaths.canonicalCandidate(target) == MigrationPaths.canonicalCandidate(expectedTarget),
              identity.lowercased() == expectedIdentity.lowercased() else {
            throw MigrationError.phaseConflict("App 入口只接受当前本机身份与所选受管目标目录的迁移计划；其他目标请使用离线 CLI")
        }
    }
    private static func checkedPlan(_ bundle: URL, target: URL, identity: String) throws -> NativeMigrationLoadedPlan {
        let loaded = try NativeMigrationPlanBundle.load(from: bundle)
        try validate(target: loaded.paths.resolvedTargetRoot, identity: loaded.report.identity.localDeviceID,
                     expectedTarget: target, expectedIdentity: identity)
        return loaded
    }
    private static func snapshot(_ loaded: NativeMigrationLoadedPlan, extra: String) throws -> NativeMigrationAppSnapshot {
        let status = try loaded.status()
        var lines = [extra, "", "计划：\(loaded.planFingerprint)", "输入：\(loaded.inputFingerprint)",
            "事务：\(loaded.transactionID.rawValue)", "源：\(loaded.paths.resolvedSourceRoot.path)",
            "目标：\(loaded.paths.resolvedTargetRoot.path)", "备份：\(status.backupRoot.path)",
            "状态：\(status.phase ?? "未开始")；已提交 \(status.committed)；已撤回 \(status.rolledBack)",
            "输出：\(loaded.plan.items.flatMap(\.outputs).count)；问题：\(loaded.plan.issues.count)"]
        if let failure = status.failure { lines.append("失败：\(failure)") }
        lines += loaded.plan.items.flatMap(\.outputs).prefix(100).map { "  " + $0.relativePath.rawValue }
        lines += loaded.plan.issues.prefix(100).map { "[\($0.severity.rawValue)] \($0.field)：\($0.reason)" }
        lines.append("界面最多显示 100 个输出/问题；完整报告保留在计划目录。")
        return NativeMigrationAppSnapshot(planFingerprint: loaded.planFingerprint, inputFingerprint: loaded.inputFingerprint,
            text: String(lines.joined(separator: "\n").prefix(128 * 1024)), started: status.started,
            committed: status.committed, rolledBack: status.rolledBack)
    }
    private static func reviewText(_ report: NativeMigrationReviewReport) -> String {
        var lines = ["审核：可激活 \(report.canApply)；实际已激活 \(report.applied)",
                     "journal：\(report.journalState ?? "无")", "备份：\(report.backupPath.path)"]
        lines += report.changes.prefix(200).map { "[\($0.action)] \($0.section)/\($0.identifier)：\($0.detail)" }
        lines += report.blocked.prefix(100).map { "[\($0.severity)] \($0.source)：\($0.reason)" }
        if !report.requiredFlags.isEmpty { lines.append("仍需显式选择：" + report.requiredFlags.joined(separator: ", ")) }
        lines.append("界面最多显示 200 个差异和 100 个阻断；完整细节可通过 CLI JSON 输出查看。")
        return lines.joined(separator: "\n")
    }
}
