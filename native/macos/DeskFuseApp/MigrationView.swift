import AppKit
import DeskFuseAppSupport
import SwiftUI

struct MigrationView: View {
    @ObservedObject var model: MigrationModel
    @State private var pending: NativeMigrationAppAction?
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text("从旧版迁移").font(.title2.weight(.semibold))
                Text("转换到当前原生版的独立数据目录，旧身份与可信列表不会变成新授权。迁入工作流保持关闭，需重新绑定系统快捷指令和配对设备。")
                    .foregroundStyle(.secondary)
                Text("当前数据：\(model.current.path)").textSelection(.enabled).font(.callout)
                Text("迁移目标：\(model.target.path)").textSelection(.enabled).font(.callout)
                Text("本机身份：\(model.identity)").textSelection(.enabled).font(.system(.caption, design: .monospaced))
                GroupBox("创建计划") {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack { Button("选择旧数据快照…") { model.selectSource() }; Text(model.source?.path ?? "未选择").lineLimit(2) }
                        HStack { Button("选择 v1 实例锁…") { model.selectLock() }; Text(model.lockFile?.path ?? "未选择").lineLimit(2) }
                        HStack { Button("选择迁移工作目录…") { model.selectWorkspace() }; Text(model.workFolder?.path ?? "未选择").lineLimit(2) }
                        TextField("源内数据库相对路径", text: $model.database).textFieldStyle(.roundedBorder)
                        Toggle("转换设置与工作流", isOn: $model.includeSettings)
                        Toggle("转换历史、收藏和 Blob", isOn: $model.includeHistory)
                        if model.includeHistory { TextField("源内 Blob 目录相对路径", text: $model.blobs).textFieldStyle(.roundedBorder) }
                        Text("数据库必须已停止并完成 checkpoint；存在 WAL/SHM/journal 时拒绝，不自动修改源库。设置未知项保留在完整数据库备份；已有目标历史不会被覆盖。")
                            .font(.caption).foregroundStyle(.secondary)
                        Button("创建并保存迁移计划") { Task { await model.createPlan() } }.disabled(!model.readyToCreate)
                    }.padding(8).frame(maxWidth: .infinity, alignment: .leading)
                }
                Toggle("我已退出旧版，并确认没有进程写入所选 v1 数据源", isOn: $model.v1Stopped)
                HStack {
                    Button("打开已有计划…") { Task { await model.openPlan() } }
                    Button("重新读取计划状态") { Task { await model.reload() } }.disabled(model.bundle == nil)
                    if model.busy { ProgressView().controlSize(.small); Text("正在处理，请等待事务结束…") }
                }
                if let bundle = model.bundle { Text("计划：\(bundle.path)").font(.caption).textSelection(.enabled) }
                HStack {
                    Button("切回原生旧目录…") { pending = .original }
                    Button("切回上次数据目录…") { pending = .previous }
                }
                if model.snapshot != nil {
                    GroupBox("执行与恢复") {
                        HStack {
                            ForEach([NativeMigrationAppAction.precheck, .run, .resume, .rollback]) { action in
                                Button(action.title + "…") { pending = action }
                                    .disabled(action == .run && model.snapshot?.started == true)
                            }
                        }.padding(8)
                    }
                    GroupBox("配置审核激活") {
                        VStack(alignment: .leading, spacing: 8) {
                            Toggle("接受报告中明确标注的部分转换", isOn: $model.allowPartial)
                            Toggle("覆盖冲突偏好", isOn: $model.overwritePreferences)
                            Toggle("覆盖冲突工作流定义", isOn: $model.overwriteDefinitions)
                            Toggle("覆盖冲突自动规则（迁入仍关闭）", isOn: $model.overwriteAutomation)
                            Toggle("覆盖冲突鼠标配置并提升版本", isOn: $model.overwriteMouseProfiles)
                            HStack {
                                ForEach([NativeMigrationAppAction.review, .activate, .rollbackReview]) { action in
                                    Button(action.title + "…") { pending = action }
                                }
                            }
                        }.padding(8).frame(maxWidth: .infinity, alignment: .leading)
                    }.disabled(model.snapshot?.committed != true)
                    Button("使用已迁移数据…") { pending = .adopt }
                        .disabled(model.snapshot?.committed != true || model.snapshot?.rolledBack == true)
                }
                if let error = model.error {
                    Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.orange).textSelection(.enabled)
                }
                Text(model.report).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button("反馈迁移问题") { HistoryView.feedback() }
            }.padding(20)
        }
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
}

@MainActor
final class MigrationWindowController: NSWindowController, NSWindowDelegate {
    let model: MigrationModel
    var didClose: (() -> Void)?
    init(base: URL, current: URL, identity: String, begin: @escaping @MainActor () async throws -> Void,
         end: @escaping @MainActor () -> Void) {
        model = MigrationModel(base: base, current: current, identity: identity, begin: begin, end: end)
        let window = NSWindow(contentViewController: NSHostingController(rootView: MigrationView(model: model)))
        window.title = "从旧版迁移"
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        window.isReleasedWhenClosed = false; window.center()
        super.init(window: window); window.delegate = self
    }
    required init?(coder: NSCoder) { fatalError("Programmatic window") }
    func windowShouldClose(_ sender: NSWindow) -> Bool { !model.busy }
    func windowWillClose(_ notification: Notification) { didClose?() }
    func present() { showWindow(nil); window?.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true) }
}
