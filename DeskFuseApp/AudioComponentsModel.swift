import AppKit
import CoreAudio
import CryptoKit
import DeskFuseAppSupport
import DeskFuseCore
import Foundation
import Security

@MainActor
final class AudioComponentsModel: ObservableObject {
    enum InstallState: Equatable {
        case checking, notInstalled, installedCurrent, upgradeAvailable, needsRepair, needsAudioRestart
    }

    enum Action {
        case install, uninstall, restartAudio
    }

    private struct Snapshot: Sendable {
        let state: InstallState
        let canInstall: Bool
        let installBlockReason: String?
        let diagnostics: String
        let ready: Bool
        let deviceVisible: Bool
        let usesDefaultInput: Bool
        let usesLegacyDefaultInput: Bool
    }

    nonisolated private static let installedBrokerPath = "/Library/PrivilegedHelperTools/com.deskfuse.v2.audio.broker"
    nonisolated private static let installedPlistPath = "/Library/LaunchDaemons/com.deskfuse.v2.audio.broker.plist"
    nonisolated private static let installedDriverPath = "/Library/Audio/Plug-Ins/HAL/DeskFuseV2AudioDriver.driver"
    nonisolated private static let installedDriverBinaryPath = "/Library/Audio/Plug-Ins/HAL/DeskFuseV2AudioDriver.driver/Contents/MacOS/DeskFuseV2AudioDriver"
    nonisolated private static let installedMetadataPath = "/Library/Application Support/DeskFuseV2Audio/installed.build.json"
    nonisolated private static let driverInfoPath = "Contents/Info.plist"
    nonisolated private static let journalPath = "/Library/Application Support/DeskFuseV2Audio/journal.json"

    @Published private(set) var state: InstallState = .checking
    @Published private(set) var busy = false
    @Published private(set) var busyMessage = "正在处理…"
    @Published private(set) var canInstall = false
    @Published private(set) var installBlockReason: String?
    @Published private(set) var successMessage: String?
    @Published private(set) var errorMessage: String?
    @Published private(set) var errorDetail: String? {
        didSet {
            if errorDetail != nil, errorDetail != oldValue { DFLog.warning("audio-components", "component operation failed") }
        }
    }
    @Published private(set) var diagnostics = "正在检测本机虚拟麦克风组件状态…"
    @Published private(set) var ready = false
    @Published private(set) var usesDefaultInput = false
    @Published private(set) var usesLegacyDefaultInput = false

    private let mayStart: @MainActor () -> Bool
    private let onChange: @MainActor () -> Void

    init(mayStart: @escaping @MainActor () -> Bool, onChange: @escaping @MainActor () -> Void) {
        self.mayStart = mayStart
        self.onChange = onChange
    }

    var primaryInstallTitle: String {
        switch state {
        case .checking, .notInstalled: "安装虚拟麦克风"
        case .upgradeAvailable: "升级虚拟麦克风"
        case .needsRepair: "修复虚拟麦克风"
        case .installedCurrent, .needsAudioRestart: "重新安装"
        }
    }

    func setDefaultInput() async {
        guard ready, !busy else { return }
        successMessage = nil
        errorMessage = nil
        errorDetail = nil
        if !NativeVirtualMicrophoneUsageObserver.setAsDefaultInput() {
            errorMessage = "无法将 DeskFuse Mic 设为默认输入，请在系统声音设置中重试。"
        }
        await refresh()
    }

    func refresh() async {
        guard !busy else { return }
        let snapshot = await inspectSystem()
        guard !busy, !Task.isCancelled else { return }
        apply(snapshot)
    }

    private func inspectSystem() async -> Snapshot {
        await Self.inspectSystem(bundleURL: Bundle.main.bundleURL,
            toolsURL: Bundle.main.resourceURL?.appendingPathComponent("AudioTools"))
    }

    private func apply(_ snapshot: Snapshot) {
        state = snapshot.state
        canInstall = snapshot.canInstall
        installBlockReason = snapshot.installBlockReason
        diagnostics = snapshot.diagnostics
        ready = snapshot.ready
        usesDefaultInput = snapshot.usesDefaultInput
        usesLegacyDefaultInput = snapshot.usesLegacyDefaultInput
    }

    func perform(_ action: Action) async {
        guard !busy else { return }
        errorMessage = nil
        errorDetail = nil
        successMessage = nil
        guard mayStart() else {
            errorMessage = "DeskFuse 正在维护数据或更新，请完成后再试。"
            return
        }
        if action == .install, !canInstall {
            errorMessage = installBlockReason ?? "当前应用包不包含可安装的虚拟麦克风组件。"
            return
        }
        guard let tools = Bundle.main.resourceURL?.appendingPathComponent("AudioTools") else {
            errorMessage = "当前应用包缺少虚拟麦克风安装程序，请重新下载正式版 DeskFuse。"
            return
        }
        let script = tools.appendingPathComponent("manage-v2-audio.sh")
        guard FileManager.default.isReadableFile(atPath: script.path) else {
            errorMessage = "当前应用包缺少虚拟麦克风安装程序，请重新下载正式版 DeskFuse。"
            return
        }

        let scriptArgs: [String]
        switch action {
        case .install:
            let broker = tools.appendingPathComponent("DeskFuseAudioBroker")
            let plist = tools.appendingPathComponent("com.deskfuse.v2.audio.broker.plist")
            let driver = tools.appendingPathComponent("DeskFuseV2AudioDriver.driver")
            scriptArgs = [script.path, "install", broker.path, plist.path, driver.path, "restart-audio"]
        case .uninstall:
            scriptArgs = [script.path, "uninstall", "restart-audio"]
        case .restartAudio:
            scriptArgs = [script.path, "restart-audio"]
        }

        DFLog.info("audio-components", "action=\(action) awaiting authorization")
        busyMessage = "请在系统弹出的管理员授权窗口中完成授权。"
        busy = true
        defer { busy = false }
        do {
            let adminArgs = try NativeMaintenanceTool.administratorArguments(
                executable: URL(fileURLWithPath: "/bin/bash"), arguments: scriptArgs)
            let result = try await NativeMaintenanceTool.run(
                executable: URL(fileURLWithPath: "/usr/bin/osascript"), arguments: adminArgs)
            let message = result.diagnostic.trimmingCharacters(in: .whitespacesAndNewlines)
            DFLog.info("audio-components", "action=\(action) exitCode=\(result.status)")
            if result.status != 0 {
                if message.contains("(-128)") || message.localizedCaseInsensitiveContains("User canceled") { return }
                errorDetail = message.isEmpty ? "退出码 \(result.status)" : message
                errorMessage = "请重试。若仍未完成，可展开诊断信息或反馈问题。"
                apply(await inspectSystem())
            } else {
                busyMessage = "正在检查系统音频设备…"
                var snapshot = await inspectSystem()
                let deadline = ContinuousClock.now + .seconds(6)
                while (action == .uninstall ? snapshot.deviceVisible : !snapshot.ready), ContinuousClock.now < deadline {
                    try await Task.sleep(for: .milliseconds(250))
                    snapshot = await inspectSystem()
                }
                apply(snapshot)
                DFLog.info("audio-components", "action=\(action) state=\(snapshot.state) ready=\(snapshot.ready)")
                if action == .uninstall, snapshot.state == .notInstalled, !snapshot.deviceVisible {
                    successMessage = "虚拟麦克风已卸载。"
                } else if action != .uninstall, snapshot.ready {
                    successMessage = "现在可以在通话或录音应用中选择 DeskFuse Mic。"
                } else {
                    errorMessage = "系统尚未完成更新，请重启 Mac 后重新检测。"
                    errorDetail = String(decoding: result.output, as: UTF8.self)
                }
            }
        } catch {
            errorMessage = "未能完成虚拟麦克风操作，请重试。"
            errorDetail = error.localizedDescription
            apply(await inspectSystem())
        }
        onChange()
    }

    @concurrent private static func inspectSystem(bundleURL: URL, toolsURL: URL?) async -> Snapshot {
        let fm = FileManager.default
        let hasBroker = fm.fileExists(atPath: installedBrokerPath)
        let hasPlist = fm.fileExists(atPath: installedPlistPath)
        let hasDriver = fm.fileExists(atPath: installedDriverPath)
        let hasJournal = fm.fileExists(atPath: journalPath)

        let service = hasPlist ? try? await NativeMaintenanceTool.run(executable: URL(fileURLWithPath: "/bin/launchctl"),
            arguments: ["print", "system/com.deskfuse.v2.audio.broker"]) : nil
        let serviceLoaded = service?.status == 0
        let device = NativeVirtualMicrophoneUsageObserver.deviceID()
        let deviceVisible = device != kAudioObjectUnknown
        let installedInfo = URL(fileURLWithPath: installedDriverPath).appendingPathComponent(driverInfoPath)
        let hasReaderService = declaresReaderService(at: installedInfo)
        let ready = !hasJournal && hasBroker && hasPlist && hasDriver && hasReaderService && serviceLoaded && deviceVisible
        let currentState: InstallState = !serviceLoaded || !hasReaderService
            ? .needsRepair : (deviceVisible ? .installedCurrent : .needsAudioRestart)

        var lines: [String] = []
        lines.append("音频服务：\(serviceLoaded ? "已加载" : "未加载")")
        lines.append("系统输入设备：\(deviceVisible ? "已注册" : "未注册")")
        lines.append("已安装组件检查：")
        lines.append("  Broker: \(hasBroker ? "已安装" : "未安装") (\(installedBrokerPath))")
        lines.append("  LaunchDaemon: \(hasPlist ? "已安装" : "未安装") (\(installedPlistPath))")
        lines.append("  HAL 驱动: \(hasDriver ? "已安装" : "未安装") (\(installedDriverPath))")
        if hasDriver && !hasReaderService { lines.append("  HAL 驱动未正确声明音频读取服务，须修复或升级。") }
        if hasJournal {
            lines.append("  事务日志: 存在未完成记录 (\(journalPath))")
        }

        var canInstall = false
        var blockReason: String?
        var bundledBroker: URL?
        var bundledPlist: URL?
        var bundledDriverBinary: URL?
        var bundledDriverInfo: URL?
        var bundledMeta: NativeAudioBuildMetadata?

        if let toolsURL {
            let script = toolsURL.appendingPathComponent("manage-v2-audio.sh")
            let broker = toolsURL.appendingPathComponent("DeskFuseAudioBroker")
            let plist = toolsURL.appendingPathComponent("com.deskfuse.v2.audio.broker.plist")
            let driver = toolsURL.appendingPathComponent("DeskFuseV2AudioDriver.driver")
            let driverBin = driver.appendingPathComponent("Contents/MacOS/DeskFuseV2AudioDriver")
            let driverInfo = driver.appendingPathComponent(driverInfoPath)
            let meta = toolsURL.appendingPathComponent("DeskFuseAudioBroker.build.json")

            if !fm.isReadableFile(atPath: script.path) {
                blockReason = "当前应用包缺少虚拟麦克风安装程序，请重新下载正式版 DeskFuse。"
                lines.append("随包组件：缺少 manage-v2-audio.sh")
            } else if !fm.isReadableFile(atPath: broker.path) || !fm.isReadableFile(atPath: plist.path) || !fm.isReadableFile(atPath: driverBin.path) {
                blockReason = "当前为未签名的开发测试包，请使用正式签名版 DeskFuse 安装虚拟麦克风。"
                lines.append("随包组件：未内置已签名 Broker / HAL 驱动（开发包）")
            } else if !declaresReaderService(at: driverInfo) {
                blockReason = "当前应用包的虚拟麦克风组件不完整，请更新 DeskFuse 后再安装。"
                lines.append("随包组件：HAL 驱动未正确声明音频读取服务")
            } else {
                bundledBroker = broker
                bundledPlist = plist
                bundledDriverBinary = driverBin
                bundledDriverInfo = driverInfo
                bundledMeta = NativeAudioBuildMetadata.load(from: meta)
                let requirement = bundledMeta?.appRequirement
                if let requirement, !requirement.isEmpty {
                    if matchesApp(bundleURL: bundleURL, requirement: requirement) {
                        canInstall = true
                        lines.append("随包组件：已内置且与当前应用签名匹配")
                    } else {
                        blockReason = "当前应用签名与内置音频组件不匹配，请重新下载正式版 DeskFuse。"
                        lines.append("随包组件：签名不匹配（\(requirement)）")
                    }
                } else {
                    canInstall = true
                    lines.append("随包组件：已内置")
                }
            }
        } else {
            blockReason = "当前应用包缺少虚拟麦克风安装资源，请重新下载正式版 DeskFuse。"
            lines.append("随包组件：Resources/AudioTools 不存在")
        }

        let state: InstallState
        if hasJournal {
            state = .needsRepair
        } else if !hasBroker && !hasPlist && !hasDriver {
            state = .notInstalled
        } else if hasBroker && hasPlist && hasDriver {
            if let bundledBroker, let bundledPlist, let bundledDriverBinary, let bundledDriverInfo {
                let installedBrokerURL = URL(fileURLWithPath: installedBrokerPath)
                let installedDriverURL = URL(fileURLWithPath: installedDriverPath)
                let installedMeta = NativeAudioBuildMetadata.load(from: URL(fileURLWithPath: installedMetadataPath))
                let signaturesValid = hasValidCodeSignature(at: installedBrokerURL, nested: false)
                    && hasValidCodeSignature(at: installedDriverURL, nested: true)
                let match = NativeAudioComponentVersion.evaluate(
                    installedBrokerSHA256: NativeAudioComponentVersion.sha256Hex(of: installedBrokerURL),
                    bundledBrokerSHA256: NativeAudioComponentVersion.sha256Hex(of: bundledBroker),
                    installedPlistMatches: sameContents(URL(fileURLWithPath: installedPlistPath), bundledPlist),
                    installedDriverBinarySHA256: NativeAudioComponentVersion.sha256Hex(of: URL(fileURLWithPath: installedDriverBinaryPath)),
                    bundledDriverBinarySHA256: NativeAudioComponentVersion.sha256Hex(of: bundledDriverBinary),
                    installedDriverInfoMatches: sameContents(installedInfo, bundledDriverInfo),
                    installedMetadata: installedMeta,
                    bundledMetadata: bundledMeta,
                    installedCodeSignaturesValid: signaturesValid
                )
                switch match {
                case .exactBytes:
                    state = currentState
                    lines.append("版本校验：系统已安装组件与当前应用版本一致")
                case .contentFingerprint:
                    state = currentState
                    lines.append("版本校验：系统已安装组件与当前应用内容指纹一致（跳过因重签名导致的误报）")
                case let .upgradeAvailable(brokerMatches, plistMatches, driverMatches):
                    state = .upgradeAvailable
                    lines.append("版本校验：检测到随包组件有更新（broker=\(brokerMatches), plist=\(plistMatches), driver=\(driverMatches)）")
                }
            } else {
                state = currentState
            }
        } else {
            state = .needsRepair
        }

        return Snapshot(
            state: state,
            canInstall: canInstall,
            installBlockReason: blockReason,
            diagnostics: lines.joined(separator: "\n"),
            ready: ready, deviceVisible: deviceVisible,
            usesDefaultInput: NativeVirtualMicrophoneUsageObserver.isDefaultInput(device),
            usesLegacyDefaultInput: NativeVirtualMicrophoneUsageObserver.usesLegacyDefaultInput()
        )
    }

    nonisolated private static func hasValidCodeSignature(at url: URL, nested: Bool) -> Bool {
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess,
              let code else {
            return false
        }
        let flags: SecCSFlags = nested ? SecCSFlags(rawValue: kSecCSCheckNestedCode) : []
        return SecStaticCodeCheckValidity(code, flags, nil) == errSecSuccess
    }

    nonisolated private static func declaresReaderService(at url: URL) -> Bool {
        guard let data = try? Data(contentsOf: url),
              let info = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else {
            return false
        }
        return info["AudioServerPlugIn_MachServices"] as? [String] == ["com.deskfuse.v2.audio.broker.coreaudio"]
    }

    nonisolated private static func sameContents(_ installed: URL, _ bundled: URL) -> Bool {
        guard let installedData = try? Data(contentsOf: installed), let bundledData = try? Data(contentsOf: bundled) else {
            return false
        }
        return SHA256.hash(data: installedData) == SHA256.hash(data: bundledData)
    }

    nonisolated private static func matchesApp(bundleURL: URL, requirement: String) -> Bool {
        var code: SecStaticCode?
        var rule: SecRequirement?
        guard SecStaticCodeCreateWithPath(bundleURL as CFURL, [], &code) == errSecSuccess,
              SecRequirementCreateWithString(requirement as CFString, [], &rule) == errSecSuccess,
              let code, let rule else {
            return false
        }
        return SecStaticCodeCheckValidity(code, [], rule) == errSecSuccess
    }
}
