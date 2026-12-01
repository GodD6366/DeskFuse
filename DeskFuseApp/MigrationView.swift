import AppKit
import DeskFuseAppSupport
import SwiftUI

struct MigrationView: View {
    @ObservedObject var model: MigrationModel
    @State private var pending: NativeMigrationAppAction?
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: DFSpace.l) {
                DFPageHeader(title: "从旧版迁移",
                             subtitle: "首次启动会自动检测旧版 DeskFuse 数据并迁入独立目录；原旧版数据只读保留。",
                             symbol: "arrow.triangle.2.circlepath")
                quickImportCard
                if let error = model.error {
                    DFNotice(tone: .warning, title: "迁移没有完成", message: error)
                }
                if let quickStatus = model.quickStatus, model.error == nil {
                    DFNotice(tone: .success, title: "导入状态", message: quickStatus)
                }
                DFDisclosure("高级迁移工具（手动计划与审计）", icon: .sliders) {
                    VStack(alignment: .leading, spacing: DFSpace.l) {
                        DFNotice(tone: .accent,
                                 title: "迁入的工作流保持关闭",
                                 message: "迁移完成后需要重新绑定系统快捷指令并重新配对设备。")
                        pathsCard
                        planCard
                        actionCard
                        if model.snapshot != nil {
                            reviewCard
                        }
                        reportCard
                    }
                    .padding(.top, DFSpace.xs)
                }
                HStack {
                    Spacer()
                    Button("反馈迁移问题") { DeskFuseSupport.feedback() }
                        .buttonStyle(.dfSecondary)
                }
            }
            .frame(maxWidth: 760, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(DFMetrics.pageInset)
        }
        .scrollIndicators(.never)
        .dfWorkspace()
        .frame(minWidth: 760, minHeight: 600)
        .disabled(model.busy)
        .confirmationDialog(pending?.title ?? "迁移操作", isPresented: Binding(
            get: { pending != nil }, set: { if !$0 { pending = nil } }
        ), titleVisibility: .visible) {
            if let action = pending {
                Button("继续" + action.title, role: action == .rollback || action == .rollbackReview ? .destructive : nil) {
                    pending = nil; Task { await model.perform(action) }
                }.disabled(!model.v1Stopped && action != .original && action != .previous)
            }
            Button("取消", role: .cancel) { pending = nil }
        } message: {
            Text("会关闭本机全部运行会话并释放数据目录锁，操作完成后重新打开数据。请先检查计划、目标目录与所选覆盖策略。备份保留；中途不要强制退出。")
        }
    }

    private var quickImportCard: some View {
        DFSection("一键导入旧版数据", symbol: "sparkles") {
            VStack(alignment: .leading, spacing: DFSpace.m) {
                DFSettingRow(
                    title: "旧版数据目录",
                    detail: model.hasLegacySource
                        ? model.legacySource.path
                        : "未检测到旧版数据库（\(model.legacySource.path)）",
                    symbol: model.hasLegacySource ? "checkmark.circle.fill" : "folder",
                    badge: model.hasLegacySource ? "已检测到" : nil
                ) {
                    if model.busy {
                        ProgressView().controlSize(.small)
                    } else {
                        Button("一键导入旧版数据") {
                            Task { await model.runQuickImport() }
                        }
                        .buttonStyle(.df(.primary, compact: true))
                        .disabled(!model.hasLegacySource)
                    }
                }
                DFDivider()
                DFSettingRow(
                    title: "当前使用的数据目录",
                    detail: model.current.path,
                    symbol: "internaldrive",
                    badge: model.isUsingImportedData ? "已迁移" : "原生"
                ) {
                    if model.isUsingImportedData {
                        Button("切回原生旧目录…") { pending = .original }
                            .buttonStyle(.df(.secondary, compact: true))
                    }
                }
                Text("导入前请先退出旧版 DeskFuse。旧版剪贴板历史、收藏和设置会转换到新版独立目录；已配对设备需重新配对。")
                    .font(DFType.caption)
                    .dfSecondaryText()
            }
        }
    }

    private var pathsCard: some View {
        DFSection("数据位置", symbol: "folder") {
            VStack(spacing: 0) {
                pathRow("当前数据", path: model.current.path)
                DFDivider()
                pathRow("迁移目标", path: model.target.path)
                DFDivider()
                pathRow("本机身份", path: model.identity)
            }
        }
    }

    private func pathRow(_ title: String, path: String) -> some View {
        VStack(alignment: .leading, spacing: DFSpace.xxs) {
            Text(title).font(DFType.caption).dfSecondaryText()
            Text(path)
                .font(DFType.mono)
                .lineLimit(2)
                .truncationMode(.middle)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, DFSpace.s)
    }

    private var planCard: some View {
        DFSection("创建计划", symbol: "doc.badge.plus") {
            VStack(alignment: .leading, spacing: DFSpace.m) {
                sourceRow(title: "旧数据快照", path: model.source?.path, actionTitle: "选择…") {
                    model.selectSource()
                }
                DFDivider()
                sourceRow(title: "v1 实例锁", path: model.lockFile?.path, actionTitle: "选择…") {
                    model.selectLock()
                }
                DFDivider()
                sourceRow(title: "迁移工作目录", path: model.workFolder?.path, actionTitle: "选择…") {
                    model.selectWorkspace()
                }
                DFDivider()
                fieldRow("源内数据库相对路径", text: $model.database)
                DFToggleRow("转换设置与工作流", isOn: $model.includeSettings)
                DFToggleRow("转换历史、收藏和 Blob", isOn: $model.includeHistory)
                if model.includeHistory {
                    fieldRow("源内 Blob 目录相对路径", text: $model.blobs)
                }
                DFNotice(tone: .neutral,
                         title: "创建前会检查源库状态",
                         message: "数据库必须已停止并完成 checkpoint；存在 WAL/SHM/journal 时拒绝操作，不自动修改源库。设置未知项保留在完整数据库备份；已有目标历史不会被覆盖。")
                HStack {
                    Spacer()
                    Button("创建并保存迁移计划") { Task { await model.createPlan() } }
                        .buttonStyle(.dfPrimary)
                        .disabled(!model.readyToCreate)
                }
            }
        }
    }

    private var actionCard: some View {
        DFSection("执行与恢复", symbol: "play.circle") {
            VStack(alignment: .leading, spacing: DFSpace.m) {
                DFSettingRow(title: "确认旧版已退出",
                             detail: "勾选后才能执行会写入数据的步骤。",
                             symbol: "checkmark.shield",
                             badge: model.v1Stopped ? nil : "待确认") {
                    Toggle("", isOn: $model.v1Stopped)
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .controlSize(.small)
                        .accessibilityLabel("我已退出旧版并确认没有进程写入所选 v1 数据源")
                }
                DFDivider()
                HStack(spacing: DFSpace.s) {
                    Button("打开已有计划…") { Task { await model.openPlan() } }
                        .buttonStyle(.dfSecondary)
                    Button("重新读取计划状态") { Task { await model.reload() } }
                        .buttonStyle(.dfSecondary)
                        .disabled(model.bundle == nil)
                    if model.busy {
                        ProgressView().controlSize(.small)
                        Text("正在处理，请等待事务结束…")
                            .font(DFType.caption)
                            .dfSecondaryText()
                    }
                    Spacer()
                }
                if let bundle = model.bundle {
                    Text("计划：\(bundle.path)")
                        .font(DFType.mono)
                        .dfSecondaryText()
                        .textSelection(.enabled)
                        .lineLimit(2)
                }
                HStack(spacing: DFSpace.s) {
                    Button("切回原生旧目录…") { pending = .original }
                        .buttonStyle(.dfSecondary)
                    Button("切回上次数据目录…") { pending = .previous }
                        .buttonStyle(.dfSecondary)
                }
                if model.snapshot != nil {
                    DFDivider()
                    HStack(spacing: DFSpace.s) {
                        ForEach([NativeMigrationAppAction.precheck, .run, .resume, .rollback]) { action in
                            Button(action.title + "…") { pending = action }
                                .buttonStyle(.dfSecondary)
                                .disabled(action == .run && model.snapshot?.started == true)
                        }
                        Spacer()
                    }
                    if model.snapshot?.committed == true {
                        Button("使用已迁移数据…") { pending = .adopt }
                            .buttonStyle(.dfPrimary)
                            .disabled(model.snapshot?.rolledBack == true)
                    }
                }
            }
        }
    }

    private var reviewCard: some View {
        DFSection("配置审核激活", symbol: "checklist") {
            VStack(alignment: .leading, spacing: DFSpace.s) {
                DFToggleRow("接受报告中明确标注的部分转换", isOn: $model.allowPartial)
                DFToggleRow("覆盖冲突偏好", isOn: $model.overwritePreferences)
                DFToggleRow("覆盖冲突工作流定义", isOn: $model.overwriteDefinitions)
                DFToggleRow("覆盖冲突自动规则（迁入仍关闭）", isOn: $model.overwriteAutomation)
                DFToggleRow("覆盖冲突鼠标配置并提升版本", isOn: $model.overwriteMouseProfiles)
                HStack(spacing: DFSpace.s) {
                    ForEach([NativeMigrationAppAction.review, .activate, .rollbackReview]) { action in
                        Button(action.title + "…") { pending = action }
                            .buttonStyle(.dfSecondary)
                    }
                    Spacer()
                }
                .padding(.top, DFSpace.xs)
            }
        }
        .disabled(model.snapshot?.committed != true)
    }

    private var reportCard: some View {
        DFSection("迁移报告", symbol: "text.alignleft") {
            ScrollView {
                Text(model.report)
                    .font(DFType.mono)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(DFSpace.s)
            }
            .frame(minHeight: 120, maxHeight: 220)
            .background(DFPalette.control(scheme), in: RoundedRectangle(cornerRadius: DFRadius.badge, style: .continuous))
        }
    }

    private func sourceRow(title: String, path: String?, actionTitle: String,
                           action: @escaping () -> Void) -> some View {
        DFSettingRow(title: title,
                     detail: path ?? "未选择",
                     symbol: path == nil ? "questionmark.folder" : "folder.fill") {
            Button(actionTitle, action: action)
                .buttonStyle(.df(.secondary, compact: true))
        }
    }

    private func fieldRow(_ title: String, text: Binding<String>) -> some View {
        HStack(spacing: DFSpace.m) {
            Text(title).font(DFType.body).frame(width: 150, alignment: .leading)
            TextField(title, text: text)
                .textFieldStyle(.plain)
                .font(DFType.detail)
                .padding(.horizontal, DFSpace.s)
                .frame(height: 28)
                .dfControlSurface(radius: DFRadius.badge)
        }
        .frame(minHeight: 38)
    }
}

@MainActor
final class MigrationWindowController: NSWindowController, NSWindowDelegate {
    let model: MigrationModel
    var didClose: (() -> Void)?
    init(base: URL, current: URL, identity: String, begin: @escaping @MainActor () async throws -> Void,
         end: @escaping @MainActor () -> Void, mayStart: @escaping @MainActor () -> Bool) {
        model = MigrationModel(base: base, current: current, identity: identity, begin: begin, end: end, mayStart: mayStart)
        let window = NSWindow(contentViewController: NSHostingController(rootView: MigrationView(model: model)))
        window.title = "从旧版迁移"
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        window.setContentSize(NSSize(width: 820, height: 680))
        window.minSize = NSSize(width: 760, height: 600)
        window.isReleasedWhenClosed = false
        super.init(window: window); window.delegate = self
    }
    required init?(coder: NSCoder) { fatalError("Programmatic window") }
    func windowShouldClose(_ sender: NSWindow) -> Bool { !model.busy }
    func windowWillClose(_ notification: Notification) { didClose?() }
    func present() {
        window?.center()
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }
}
