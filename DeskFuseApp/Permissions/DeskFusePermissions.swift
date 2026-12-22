import AppKit
@preconcurrency import ApplicationServices
import CoreGraphics
import DeskFuseAppSupport
import DeskFuseCore
import Foundation

/// Fresh TCC preflight status read from a short-lived child process of `DeskFuse.app`.
/// macOS caches `CGPreflightPostEventAccess`, `CGPreflightListenEventAccess`, and
/// `CGPreflightScreenCaptureAccess` negatively for the lifetime of a running process;
/// probing from a fresh process reveals the real system TCC database without prompting.
struct FreshTCCProbeResult: Codable, Equatable, Sendable {
    let accessibility: Bool
    let post: Bool
    let listen: Bool
    let screenRecording: Bool
}

enum DeskFusePermissionProbe {
    /// Entry point for `deskfuse-app --probe-permissions` before AppKit initializes.
    static func runAndPrintJSON() -> Int32 {
        let result = FreshTCCProbeResult(
            accessibility: AXIsProcessTrusted(),
            post: CGPreflightPostEventAccess(),
            listen: CGPreflightListenEventAccess(),
            screenRecording: CGPreflightScreenCaptureAccess()
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(result) else { return 1 }
        FileHandle.standardOutput.write(data)
        FileHandle.standardOutput.write(Data([0x0A]))
        return 0
    }

    /// Spawns a fresh instance of the current `.app` bundle executable with `--probe-permissions`
    /// to read uncached TCC state off the main thread. Returns `nil` outside an `.app` bundle.
    static func probeViaFreshProcess() -> FreshTCCProbeResult? {
        let bundleURL = Bundle.main.bundleURL.standardizedFileURL
        guard bundleURL.pathExtension.lowercased() == "app",
              let executableURL = Bundle.main.executableURL,
              FileManager.default.isExecutableFile(atPath: executableURL.path) else {
            return nil
        }

        let process = Process()
        process.executableURL = executableURL
        process.arguments = ["--probe-permissions"]
        let outPipe = Pipe()
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = outPipe
        process.standardError = FileHandle.nullDevice

        do {
            try process.run()
        } catch {
            return nil
        }

        let outData = Mutex(Data())
        let group = DispatchGroup()
        DispatchQueue.global(qos: .utility).async(group: group) {
            let data = outPipe.fileHandleForReading.readDataToEndOfFile()
            outData.withLock { $0 = data }
        }

        let deadline = ContinuousClock.now + .seconds(2)
        while process.isRunning {
            if ContinuousClock.now >= deadline {
                process.terminate()
                break
            }
            Thread.sleep(forTimeInterval: 0.015)
        }
        process.waitUntilExit()
        _ = group.wait(timeout: .now() + .milliseconds(300))

        guard process.terminationStatus == 0 else { return nil }
        let bytes = outData.withLock { $0 }
        return try? JSONDecoder().decode(FreshTCCProbeResult.self, from: bytes)
    }
}

/// All macOS system privacy permissions used by DeskFuse.
enum DeskFusePermission: String, CaseIterable, Identifiable, Hashable, Sendable {
    case accessibility
    case inputMonitoring
    case screenRecording
    case location
    case microphone

    var id: Self { self }

    /// Core permissions presented prominently in the fresh-install initialization flow.
    static let onboardingCore: [DeskFusePermission] = [.accessibility, .inputMonitoring, .screenRecording]

    /// Optional permissions requested on demand when their features are used (Wi-Fi scene, Microphone).
    static let onboardingOptional: [DeskFusePermission] = [.location, .microphone]

    var title: String {
        switch self {
        case .accessibility: "辅助功能"
        case .inputMonitoring: "输入监控"
        case .location: "定位服务（Wi-Fi 名称）"
        case .microphone: "麦克风"
        case .screenRecording: "屏幕录制"
        }
    }

    /// Title displayed inside System Settings privacy lists and the floating guide.
    ///
    /// System Settings labels Accessibility as "辅助功能" before macOS 27,
    /// "设备控制和数据访问" on macOS 27.0 through 27.2, and
    /// "系统与App保护覆盖" on macOS 27.3 and later.
    func settingsDisplayTitle(
        operatingSystemVersion: OperatingSystemVersion = ProcessInfo.processInfo.operatingSystemVersion
    ) -> String {
        switch self {
        case .accessibility:
            if Self.usesSystemAndAppProtectionOverrideTitle(operatingSystemVersion: operatingSystemVersion) {
                "系统与App保护覆盖"
            } else if Self.usesDeviceControlAndDataAccessTitle(operatingSystemVersion: operatingSystemVersion) {
                "设备控制和数据访问"
            } else {
                "辅助功能"
            }
        case .inputMonitoring:
            "输入监控"
        case .location:
            "定位服务"
        case .microphone:
            "麦克风"
        case .screenRecording:
            "录屏与系统录音"
        }
    }

    static func usesDeviceControlAndDataAccessTitle(
        operatingSystemVersion version: OperatingSystemVersion = ProcessInfo.processInfo.operatingSystemVersion
    ) -> Bool {
        version.majorVersion == 27 && version.minorVersion < 3
    }

    static func usesSystemAndAppProtectionOverrideTitle(
        operatingSystemVersion version: OperatingSystemVersion = ProcessInfo.processInfo.operatingSystemVersion
    ) -> Bool {
        (version.majorVersion, version.minorVersion) >= (27, 3)
    }

    /// Summary shown in permission prompts and settings, appending the renamed
    /// System Settings page title on macOS 27+ when it differs from `title`.
    func displaySummary(
        operatingSystemVersion: OperatingSystemVersion = ProcessInfo.processInfo.operatingSystemVersion
    ) -> String {
        guard self == .accessibility else { return summary }
        let systemTitle = settingsDisplayTitle(operatingSystemVersion: operatingSystemVersion)
        guard systemTitle != title else { return summary }
        return "\(summary)在当前 macOS 系统设置中显示为「\(systemTitle)」。"
    }

    /// macOS 27.3+ app-picker guidance for privacy panes where System Settings
    /// no longer accepts dragging `.app` bundles into the permission list.
    struct PickerGuide: Equatable, Sendable {
        let template: String

        /// Replaces `%@` with the literal app name using strong emphasis so app
        /// names containing Markdown characters are never mangled.
        func instructions(appName: String) -> AttributedString {
            var text = AttributedString(template)
            if let placeholder = text.range(of: "%@") {
                var name = AttributedString(appName)
                name.inlinePresentationIntent = .stronglyEmphasized
                text.replaceSubrange(placeholder, with: name)
            }
            return text
        }
    }

    /// Returns picker guidance on macOS 27.3+ for panes that use the floating guide.
    /// A `nil` result keeps the drag-and-drop card on macOS < 27.3 (and system-prompt
    /// behavior for panes without a floating guide).
    func pickerGuide(
        operatingSystemVersion version: OperatingSystemVersion = ProcessInfo.processInfo.operatingSystemVersion
    ) -> PickerGuide? {
        guard (version.majorVersion, version.minorVersion) >= (27, 3) else { return nil }

        switch self {
        case .accessibility:
            return PickerGuide(
                template: "在“系统与App保护覆盖”中点按“+”。从“最近请求”中选择 %@，或点按“选取App…”。"
            )
        case .inputMonitoring:
            return PickerGuide(
                template: "在“输入监控”中打开 %@ 旁的开关。如果列表中没有此 App，请点按“+”添加。"
            )
        case .screenRecording:
            return PickerGuide(
                template: "在上方的录屏列表中打开 %@ 旁的开关。如果列表中没有此 App，请点按上方的“+”添加。"
            )
        case .location, .microphone:
            return nil
        }
    }

    func usesPickerGuide(
        operatingSystemVersion version: OperatingSystemVersion = ProcessInfo.processInfo.operatingSystemVersion
    ) -> Bool {
        pickerGuide(operatingSystemVersion: version) != nil
    }

    var summary: String {
        switch self {
        case .accessibility:
            "用于接收另一台 Mac 的键鼠控制，以及在剪贴板浮窗和工作流中自动粘贴。"
        case .inputMonitoring:
            "用于作为主控跨屏发送本机键鼠，以及全局响应鼠标侧键改键。"
        case .location:
            "仅用于读取当前 Wi-Fi 名称，按家里或公司网络记住主控与屏幕排布，绝不收集地理位置。"
        case .microphone:
            "仅在另一台 Mac 使用你的麦克风时采集声音，音频不会保存在本地。"
        case .screenRecording:
            "用于远程桌面与远程应用的屏幕共享，以及在键鼠共享画布中显示各显示器的真实桌面壁纸。"
        }
    }

    var featureTags: [String] {
        switch self {
        case .accessibility: ["键鼠接收", "自动粘贴", "鼠标改键"]
        case .inputMonitoring: ["键鼠主控", "鼠标改键"]
        case .location: ["Wi-Fi 场景记忆"]
        case .microphone: ["麦克风共享"]
        case .screenRecording: ["屏幕共享", "远程控制", "壁纸预览"]
        }
    }

    var icon: DFLucideIcon {
        switch self {
        case .accessibility: .shield
        case .inputMonitoring: .keyboard
        case .location: .wifi
        case .microphone: .mic
        case .screenRecording: .monitor
        }
    }

    var settingsPane: String {
        switch self {
        case .accessibility: "Privacy_Accessibility"
        case .inputMonitoring: "Privacy_ListenEvent"
        case .location: "Privacy_LocationServices"
        case .microphone: "Privacy_Microphone"
        case .screenRecording: "Privacy_ScreenCapture"
        }
    }

    var settingsURL: URL {
        URL(string: "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?\(settingsPane)")!
    }

    /// True for System Settings privacy panes that display the PermissionFlow
    /// floating authorization guide (drag-and-drop on macOS < 27.3, app-picker
    /// guidance with Copy App Path on macOS 27.3+).
    var supportsFloatingGuide: Bool {
        switch self {
        case .accessibility, .inputMonitoring, .screenRecording:
            true
        case .location, .microphone:
            false
        }
    }

    /// Whether macOS TCC may require relaunching DeskFuse after toggling this permission.
    var mayRequireRelaunch: Bool {
        switch self {
        case .accessibility, .inputMonitoring, .screenRecording:
            true
        case .location, .microphone:
            false
        }
    }

    var isCoreOnboarding: Bool {
        Self.onboardingCore.contains(self)
    }
}

/// Unified, non-prompting status for every DeskFuse permission.
enum DeskFusePermissionStatus: Equatable, Sendable {
    case granted
    /// Granted in macOS System Settings (verified via fresh TCC probe), but the current
    /// process still holds macOS's process-lifetime negative token until DeskFuse relaunches.
    case grantedPendingRelaunch
    case notDetermined
    case denied
    case restricted
    case servicesDisabled

    var isGranted: Bool { self == .granted }
    var isGrantedInSystemSettings: Bool { self == .granted || self == .grantedPendingRelaunch }
    var needsRelaunchToActivate: Bool { self == .grantedPendingRelaunch }

    var pillTitle: String {
        switch self {
        case .granted: "已允许"
        case .grantedPendingRelaunch: "已授权，需重启"
        case .notDetermined: "未授权"
        case .denied: "已拒绝"
        case .restricted: "受系统限制"
        case .servicesDisabled: "定位已关闭"
        }
    }

    var tone: DFTone {
        switch self {
        case .granted: .success
        case .grantedPendingRelaunch: .accent
        case .notDetermined, .denied, .restricted, .servicesDisabled: .warning
        }
    }
}

/// Non-prompting point-in-time snapshot of all DeskFuse permissions.
struct DeskFusePermissionSnapshot: Equatable, Sendable {
    let statuses: [DeskFusePermission: DeskFusePermissionStatus]
    let secureInput: Bool

    init(
        statuses: [DeskFusePermission: DeskFusePermissionStatus],
        secureInput: Bool = false
    ) {
        self.statuses = statuses
        self.secureInput = secureInput
    }

    init(
        accessibility: DeskFusePermissionStatus,
        inputMonitoring: DeskFusePermissionStatus,
        location: DeskFusePermissionStatus,
        microphone: DeskFusePermissionStatus,
        screenRecording: DeskFusePermissionStatus,
        secureInput: Bool = false
    ) {
        self.statuses = [
            .accessibility: accessibility,
            .inputMonitoring: inputMonitoring,
            .location: location,
            .microphone: microphone,
            .screenRecording: screenRecording,
        ]
        self.secureInput = secureInput
    }

    subscript(_ permission: DeskFusePermission) -> DeskFusePermissionStatus {
        statuses[permission] ?? .notDetermined
    }

    func isGranted(_ permission: DeskFusePermission) -> Bool {
        self[permission].isGranted
    }

    func missing(in permissions: [DeskFusePermission]) -> [DeskFusePermission] {
        permissions.filter { !isGranted($0) }
    }

    var missingCorePermissions: [DeskFusePermission] {
        missing(in: DeskFusePermission.onboardingCore)
    }

    var corePermissionsReady: Bool {
        missingCorePermissions.isEmpty
    }

    var coreGrantedCount: Int {
        DeskFusePermission.onboardingCore.filter { isGranted($0) }.count
    }

    var totalGrantedCount: Int {
        DeskFusePermission.allCases.filter { isGranted($0) }.count
    }

    var permissionsPendingRelaunch: [DeskFusePermission] {
        DeskFusePermission.allCases.filter { self[$0] == .grantedPendingRelaunch }
    }

    /// Pure constructor from already-sampled system permission states.
    static func make(
        inputEnvironment: MacInputEnvironment,
        wifiPermission: NativeWifiPermissionState,
        microphonePermission: NativeAudioPermission,
        screenCaptureAllowed: Bool,
        freshTCCProbe: FreshTCCProbeResult? = nil
    ) -> Self {
        let accessibility: DeskFusePermissionStatus
        if inputEnvironment.accessibilityTrusted && inputEnvironment.postAccess {
            accessibility = .granted
        } else if freshTCCProbe?.accessibility == true {
            accessibility = .grantedPendingRelaunch
        } else {
            accessibility = .notDetermined
        }

        let monitoring: DeskFusePermissionStatus
        if inputEnvironment.listenAccess {
            monitoring = .granted
        } else if freshTCCProbe?.listen == true {
            monitoring = .grantedPendingRelaunch
        } else {
            monitoring = .notDetermined
        }

        let location: DeskFusePermissionStatus = switch wifiPermission {
        case .granted: .granted
        case .notDetermined: .notDetermined
        case .denied: .denied
        case .restricted: .restricted
        case .servicesDisabled: .servicesDisabled
        }
        let microphone: DeskFusePermissionStatus = switch microphonePermission {
        case .authorized: .granted
        case .notDetermined: .notDetermined
        case .denied: .denied
        case .restricted: .restricted
        }

        let screenRecording: DeskFusePermissionStatus
        if screenCaptureAllowed {
            screenRecording = .granted
        } else if freshTCCProbe?.screenRecording == true {
            screenRecording = .grantedPendingRelaunch
        } else {
            screenRecording = .notDetermined
        }

        return Self(
            accessibility: accessibility,
            inputMonitoring: monitoring,
            location: location,
            microphone: microphone,
            screenRecording: screenRecording,
            secureInput: inputEnvironment.secureInput
        )
    }

    /// Reads current macOS permission state without triggering any system prompts.
    @MainActor
    static func current(
        wifiPermission: NativeWifiPermissionState? = nil,
        freshTCCProbe: FreshTCCProbeResult? = nil
    ) -> Self {
        make(
            inputEnvironment: .current(),
            wifiPermission: wifiPermission ?? NativeWifiEnvironmentObserver.currentPermissionState(),
            microphonePermission: NativeAudioCapture.microphonePermission,
            screenCaptureAllowed: ScreenCaptureAccessState.isGranted,
            freshTCCProbe: freshTCCProbe
        )
    }

    /// Lightweight check for a single permission, used while tracking live grant changes.
    @MainActor
    static func isGrantedNow(_ permission: DeskFusePermission) -> Bool {
        switch permission {
        case .accessibility:
            let env = MacInputEnvironment.current()
            return env.accessibilityTrusted && env.postAccess
        case .inputMonitoring:
            return MacInputEnvironment.current().listenAccess
        case .location:
            return NativeWifiEnvironmentObserver.currentPermissionState().isGranted
        case .microphone:
            return NativeAudioCapture.microphonePermission == .authorized
        case .screenRecording:
            return ScreenCaptureAccessState.isGranted
        }
    }

    /// Background-safe check for TCC preflight permissions (`AX` / `Listen` / `ScreenCapture` / `Audio`).
    static func isPreflightGrantedOffMain(_ permission: DeskFusePermission) -> Bool? {
        switch permission {
        case .accessibility:
            let env = MacInputEnvironment.current()
            return env.accessibilityTrusted && env.postAccess
        case .inputMonitoring:
            return MacInputEnvironment.current().listenAccess
        case .microphone:
            return NativeAudioCapture.microphonePermission == .authorized
        case .screenRecording:
            return ScreenCaptureAccessState.isGranted
        case .location:
            return nil
        }
    }
}

/// Context describing an in-flow runtime permission prompt.
struct PermissionPromptContext: Equatable, Sendable {
    let id: String
    let title: String
    let subtitle: String
    let permissions: [DeskFusePermission]
    let continueButtonTitle: String

    init(
        id: String,
        title: String,
        subtitle: String,
        permissions: [DeskFusePermission],
        continueButtonTitle: String = "完成并继续"
    ) {
        self.id = id
        self.title = title
        self.subtitle = subtitle
        self.permissions = permissions
        self.continueButtonTitle = continueButtonTitle
    }

    static let inputController = PermissionPromptContext(
        id: "input-controller",
        title: "启用键鼠主控需要系统权限",
        subtitle: "作为主控把鼠标与键盘跨屏发送到另一台 Mac，需要授予「辅助功能」和「输入监控」权限。",
        permissions: [.accessibility, .inputMonitoring]
    )

    static let inputCrossing = PermissionPromptContext(
        id: "input-crossing",
        title: "开启跨屏控制需要系统权限",
        subtitle: "检测屏幕边缘并无缝切换至相邻设备，需要授予「辅助功能」和「输入监控」权限。",
        permissions: [.accessibility, .inputMonitoring]
    )

    static let inputReceiver = PermissionPromptContext(
        id: "input-receiver",
        title: "接收远端键鼠需要辅助功能权限",
        subtitle: "允许后，主控电脑的鼠标和键盘才能操作这台 Mac。",
        permissions: [.accessibility]
    )

    static let mouseRemapping = PermissionPromptContext(
        id: "mouse-remapping",
        title: "启用鼠标按键改键需要系统权限",
        subtitle: "监听鼠标侧键并触发自定义动作，需要授予「辅助功能」和「输入监控」权限。",
        permissions: [.accessibility, .inputMonitoring]
    )

    static let clipboardAutoPaste = PermissionPromptContext(
        id: "clipboard-auto-paste",
        title: "自动粘贴需要辅助功能权限",
        subtitle: "内容已复制到剪贴板。授予「辅助功能」权限后，下次即可直接自动粘贴到原应用。",
        permissions: [.accessibility],
        continueButtonTitle: "完成"
    )

    static let workflowPaste = PermissionPromptContext(
        id: "workflow-paste",
        title: "工作流自动粘贴需要辅助功能权限",
        subtitle: "把工作流结果直接粘贴到当前前台应用，需要授予「辅助功能」权限。",
        permissions: [.accessibility],
        continueButtonTitle: "完成"
    )

    static let microphoneProvider = PermissionPromptContext(
        id: "microphone-provider",
        title: "共享本机麦克风需要麦克风权限",
        subtitle: "仅在另一台 Mac 使用你的麦克风时才会采集声音，音频不会保存在本地。",
        permissions: [.microphone]
    )

    static let wifiEnvironment = PermissionPromptContext(
        id: "wifi-environment",
        title: "识别 Wi-Fi 场景需要定位服务权限",
        subtitle: "macOS 需要定位授权才能读取当前 Wi-Fi 名称，用于按网络记住主控与屏幕排布，绝不收集地理位置。",
        permissions: [.location]
    )

    static let screenWallpaper = PermissionPromptContext(
        id: "screen-wallpaper",
        title: "显示真实桌面壁纸需要屏幕录制权限",
        subtitle: "仅用于读取各显示器的壁纸缩略图，让屏幕排布画布与真实显示器保持一致。",
        permissions: [.screenRecording]
    )

    static let remoteScreenShare = PermissionPromptContext(
        id: "remote-screen-share",
        title: "共享本机屏幕需要屏幕录制权限",
        subtitle: "允许后，已配对的另一台设备即可查看并操作这台 Mac 的远程桌面与远程应用。",
        permissions: [.screenRecording]
    )
}

/// Active modal request presented either in the main window sheet or a standalone dialog.
struct PermissionPromptRequest: Identifiable, Equatable {
    enum Kind: Equatable {
        case onboarding(manual: Bool)
        case contextual(PermissionPromptContext)
    }

    let id: UUID
    let kind: Kind

    init(id: UUID = UUID(), kind: Kind) {
        self.id = id
        self.kind = kind
    }

    var isOnboarding: Bool {
        if case .onboarding = kind { return true }
        return false
    }

    var requiredPermissions: [DeskFusePermission] {
        switch kind {
        case .onboarding:
            DeskFusePermission.onboardingCore
        case let .contextual(context):
            context.permissions
        }
    }

    var context: PermissionPromptContext? {
        if case let .contextual(context) = kind { return context }
        return nil
    }
}

/// Pure policy determining whether the fresh-install onboarding modal should open.
enum PermissionOnboardingPolicy {
    static func shouldPresentOnboarding(
        completed: Bool,
        snapshot: DeskFusePermissionSnapshot,
        isHeadlessCheck: Bool,
        migrationBlocking: Bool,
        hasStartupError: Bool
    ) -> Bool {
        guard !isHeadlessCheck, !migrationBlocking, !hasStartupError else { return false }
        guard !completed else { return false }
        return !snapshot.missingCorePermissions.isEmpty
    }

    static func shouldSilentlyMarkCompleted(
        completed: Bool,
        snapshot: DeskFusePermissionSnapshot,
        isHeadlessCheck: Bool,
        migrationBlocking: Bool,
        hasStartupError: Bool
    ) -> Bool {
        guard !isHeadlessCheck, !migrationBlocking, !hasStartupError else { return false }
        guard !completed else { return false }
        return snapshot.missingCorePermissions.isEmpty
    }
}
