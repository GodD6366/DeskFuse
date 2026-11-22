import AppKit
import DeskFuseAppSupport
import Foundation
import Security

@MainActor
final class AudioComponentsModel: ObservableObject {
    enum Action: String, Identifiable, CaseIterable {
        case install, uninstall, rollback, recover
        var id: String { rawValue }
        var title: String {
            switch self {
            case .install: "安装或升级"
            case .uninstall: "卸载 v2 组件"
            case .rollback: "回退组件"
            case .recover: "恢复中断事务"
            }
        }
    }
    @Published private(set) var busy = false
    @Published private(set) var report = "点击“检查已安装组件”读取状态；不会启动 broker 或加载驱动。"
    @Published private(set) var error: String?
    @Published private(set) var planReady = false
    @Published private(set) var appIdentityMatches = false
    @Published private(set) var broker: URL?
    @Published private(set) var driver: URL?
    @Published var activateServices = false { didSet { invalidatePlan() } }
    private let beginMaintenance: @MainActor () async throws -> Void
    private let endMaintenance: @MainActor () -> Void
    private var planRequirement: String?
    private var planOptions: [String]?

    init(begin: @escaping @MainActor () async throws -> Void, end: @escaping @MainActor () -> Void) {
        beginMaintenance = begin; endMaintenance = end
    }
    private var tools: URL? { Bundle.main.resourceURL?.appendingPathComponent("AudioTools") }
    private func arguments(_ command: String) throws -> [String] {
        guard let tools, FileManager.default.isReadableFile(atPath: tools.appendingPathComponent("scripts/v2-audio.py").path) else {
            throw NSError(domain: "DeskFuse.AudioTools", code: 1, userInfo: [NSLocalizedDescriptionKey: "安装工具未随 App 打包，请重新构建完整开发包。"])
        }
        var result = [tools.appendingPathComponent("scripts/v2-audio.py").path, command, "--json"]
        if command == "plan" || command == "install" {
            guard let broker, let driver else {
                throw NSError(domain: "DeskFuse.AudioTools", code: 2, userInfo: [NSLocalizedDescriptionKey: "请先选择已签名的 broker 和 HAL driver。"])
            }
            result += ["--broker-source", broker.path, "--driver-source", driver.path,
                "--build-info", broker.deletingLastPathComponent().appendingPathComponent("DeskFuseAudioBroker.build.json").path,
                "--broker-plist", tools.appendingPathComponent("native/macos/AudioBroker/com.deskfuse.v2.audio.broker.plist").path]
        }
        return result
    }
    private func invalidatePlan() { planReady = false; appIdentityMatches = false; planRequirement = nil; planOptions = nil }
    func chooseBroker() {
        let panel = NSOpenPanel(); panel.canChooseDirectories = false
        panel.message = "选择完成签名并刷新 build metadata 的 DeskFuseAudioBroker。"
        if panel.runModal() == .OK { broker = panel.url; invalidatePlan() }
    }
    func chooseDriver() {
        let panel = NSOpenPanel(); panel.canChooseDirectories = true; panel.canChooseFiles = false
        panel.treatsFilePackagesAsDirectories = true
        panel.message = "选择已签名的 DeskFuseV2AudioDriver.driver bundle。"
        if panel.runModal() == .OK { driver = panel.url; invalidatePlan() }
    }
    func inspect(plan: Bool) async {
        guard !busy else { return }
        busy = true; error = nil
        defer { busy = false }
        if plan { invalidatePlan() }
        do {
            var args = try arguments(plan ? "plan" : "status")
            if plan, activateServices { args.append("--apply") }
            let result = try await NativeMaintenanceTool.run(executable: URL(fileURLWithPath: "/usr/bin/python3"), arguments: args)
            let document = try JSONSerialization.jsonObject(with: result.output) as? [String: Any]
            guard let document, document["schema"] as? Int == 1, document["tool"] as? String == "deskfuse-v2-audio" else {
                throw NSError(domain: "DeskFuse.AudioTools", code: 3, userInfo: [NSLocalizedDescriptionKey: "工具未返回可识别报告：\(result.diagnostic)"])
            }
            report = String(decoding: result.output, as: UTF8.self)
            if plan {
                planReady = result.status == 0 && (document["blockers"] as? [Any])?.isEmpty == true
                let requirement = (document["requirements"] as? [String: Any])?["app"] as? String
                if planReady, let requirement, !requirement.isEmpty {
                    appIdentityMatches = await Self.matchesCurrentApp(requirement)
                    planRequirement = requirement; planOptions = args
                }
                if planReady, !appIdentityMatches {
                    error = "组件静态检查通过，但当前 App 签名不匹配 broker 的 App requirement。请使用匹配 Team 签名的 com.deskfuse.app 验收包。"
                } else if !planReady { error = "安装预检未通过，请查看报告中的 blockers 并修正来源组件。" }
            } else if result.status != 0 { error = "已安装组件需要处理，请查看报告并使用对应恢复入口。" }
        } catch { self.error = "检查失败：\(error.localizedDescription)。维护工具需要可用的 /usr/bin/python3。" }
    }
    func apply(_ action: Action) async {
        guard !busy else { return }
        guard action != .install || (planReady && appIdentityMatches) else { return }
        busy = true; error = nil
        defer { busy = false; invalidatePlan() }
        var suspended = false
        do {
            var args = try arguments(action.rawValue)
            if action == .install {
                var checked = try arguments("plan")
                if activateServices { checked.append("--apply") }
                guard checked == planOptions, let requirement = planRequirement,
                      await Self.matchesCurrentApp(requirement) else {
                    throw NSError(domain: "DeskFuse.AudioTools", code: 4, userInfo: [NSLocalizedDescriptionKey: "来源、选项或 App 身份变化，请重新预检。"])
                }
            }
            args.append("--confirm")
            if activateServices { args.append("--apply") }
            try await beginMaintenance(); suspended = true
            let admin = try NativeMaintenanceTool.administratorArguments(executable: URL(fileURLWithPath: "/usr/bin/python3"), arguments: args)
            let result = try await NativeMaintenanceTool.run(executable: URL(fileURLWithPath: "/usr/bin/osascript"), arguments: admin)
            report = String(decoding: result.output, as: UTF8.self)
            if result.status != 0 {
                error = "操作未确认成功（\(result.status)）：\(result.diagnostic)。请先检查状态；若事务中断，使用恢复入口。"
            } else {
                // A successful process is still required to return the actual
                // installer result; do not infer driver readiness from exit 0.
                guard let resultJSON = try JSONSerialization.jsonObject(with: result.output) as? [String: Any],
                      resultJSON["action"] != nil || resultJSON["changed"] != nil else {
                    throw NSError(domain: "DeskFuse.AudioTools", code: 5, userInfo: [NSLocalizedDescriptionKey: "维护工具未返回事务结果，请检查状态确认结果。"])
                }
            }
        } catch { self.error = error.localizedDescription }
        if suspended { endMaintenance() }
    }
    @concurrent private static func matchesCurrentApp(_ requirement: String) async -> Bool {
        var code: SecStaticCode?, rule: SecRequirement?
        guard SecStaticCodeCreateWithPath(Bundle.main.bundleURL as CFURL, [], &code) == errSecSuccess,
              SecRequirementCreateWithString(requirement as CFString, [], &rule) == errSecSuccess,
              let code, let rule else { return false }
        return SecStaticCodeCheckValidity(code, [], rule) == errSecSuccess
    }
}
