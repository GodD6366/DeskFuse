import AppKit
import SwiftUI

struct AudioComponentsView: View {
    @ObservedObject var model: AudioComponentsModel
    @State private var pending: AudioComponentsModel.Action?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("虚拟麦克风组件").font(.title2.weight(.semibold))
            Text("管理 v2 broker、系统服务和 HAL 驱动。旧版音频组件及用户数据保留。")
                .foregroundStyle(.secondary)
            HStack {
                Button("检查已安装组件") { Task { await model.inspect(plan: false) } }
                Spacer()
                if model.busy { ProgressView().controlSize(.small); Text("正在处理，请等待事务结束…") }
            }
            GroupBox("安装来源") {
                VStack(alignment: .leading, spacing: 10) {
                    HStack { Button("选择 broker…") { model.chooseBroker() }; Text(model.broker?.path ?? "未选择").lineLimit(2).textSelection(.enabled) }
                    HStack { Button("选择 HAL 驱动…") { model.chooseDriver() }; Text(model.driver?.path ?? "未选择").lineLimit(2).textSelection(.enabled) }
                    Button("预检安装或升级") { Task { await model.inspect(plan: true) } }
                    if model.planReady, model.appIdentityMatches {
                        Label("预检与当前 App 签名匹配，可以继续安装。", systemImage: "checkmark.shield")
                    }
                }.padding(8).frame(maxWidth: .infinity, alignment: .leading)
            }
            Toggle("同时启动或停止服务并重启系统音频", isOn: $model.activateServices)
            Text(model.activateServices
                 ? "操作会重启 coreaudiod，其他应用的音频也可能短暂中断。"
                 : "仅执行文件事务，运行中的系统音频服务不会随文件变更自动重载。")
                .font(.callout).foregroundStyle(.secondary)
            HStack {
                ForEach(AudioComponentsModel.Action.allCases) { action in
                    Button(action.title + "…") { pending = action }
                        .disabled(action == .install && (!model.planReady || !model.appIdentityMatches))
                }
            }
            if let error = model.error {
                Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                    .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            }
            DisclosureGroup("工具报告与诊断") {
                ScrollView { Text(model.report).font(.system(.caption, design: .monospaced)).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }
                    .frame(minHeight: 120, maxHeight: 230)
            }
            Spacer(minLength: 0)
            HStack {
                Text("系统管理员授权由 macOS 对话框处理；App 不读取密码。").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("反馈问题") { HistoryView.feedback() }
            }
        }
        .padding(20).frame(minWidth: 720, minHeight: 560)
        .disabled(model.busy)
        .confirmationDialog(pending?.title ?? "组件操作", isPresented: Binding(
            get: { pending != nil }, set: { if !$0 { pending = nil } }
        ), titleVisibility: .visible) {
            if let action = pending {
                Button("继续" + action.title, role: action == .uninstall ? .destructive : nil) {
                    pending = nil
                    Task { await model.apply(action) }
                }
            }
            Button("取消", role: .cancel) { pending = nil }
        } message: {
            Text("将先关闭本机所有设备和工作流会话，等待资源释放，再请求管理员授权。完成后重新打开本机数据，连接和业务许可需要重新开启。"
                 + (model.activateServices ? "本次还会重启系统音频服务。" : "本次只处理组件文件，不重启音频服务。"))
        }
    }
}

@MainActor
final class AudioComponentsWindowController: NSWindowController, NSWindowDelegate {
    let model: AudioComponentsModel
    var didClose: (() -> Void)?
    init(begin: @escaping @MainActor () async throws -> Void, end: @escaping @MainActor () -> Void) {
        model = AudioComponentsModel(begin: begin, end: end)
        let window = NSWindow(contentViewController: NSHostingController(rootView: AudioComponentsView(model: model)))
        window.title = "虚拟麦克风组件"
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        window.isReleasedWhenClosed = false
        window.center()
        super.init(window: window)
        window.delegate = self
    }
    required init?(coder: NSCoder) { fatalError("Programmatic window") }
    func windowShouldClose(_ sender: NSWindow) -> Bool { !model.busy }
    func windowWillClose(_ notification: Notification) { didClose?() }
    func present() { showWindow(nil); window?.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true) }
}
