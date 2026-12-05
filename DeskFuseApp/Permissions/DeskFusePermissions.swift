import AppKit
import CoreGraphics
import DeskFuseAppSupport
import DeskFuseCore
import Foundation

/// All macOS system privacy permissions used by DeskFuse.
enum DeskFusePermission: String, CaseIterable, Identifiable, Hashable, Sendable {
    case accessibility
    case inputMonitoring
    case location
    case microphone
    case screenRecording

    var id: Self { self }

    /// Core permissions presented prominently in the fresh-install initialization flow.
    static let onboardingCore: [DeskFusePermission] = [.accessibility, .inputMonitoring]

    /// Optional permissions that can be granted during onboarding or on demand when features are used.
    static let onboardingOptional: [DeskFusePermission] = [.location, .microphone, .screenRecording]

    var title: String {
        switch self {
        case .accessibility: "辅助功能"
        case .inputMonitoring: "输入监控"
        case .location: "定位服务（Wi-Fi 名称）"
        case .microphone: "麦克风"
        case .screenRecording: "屏幕录制"
        }
    }

    /// Title displayed inside System Settings privacy lists and the floating drag guide.
    func settingsDisplayTitle(
        operatingSystemVersion: OperatingSystemVersion = ProcessInfo.processInfo.operatingSystemVersion
    ) -> String {
        switch self {
        case .accessibility:
            operatingSystemVersion.majorVersion >= 27 ? "设备控制与数据访问" : "辅助功能"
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
            "用于在键鼠共享画布中显示各显示器的真实桌面壁纸缩略图。"
        }
    }

    var featureTags: [String] {
        switch self {
        case .accessibility: ["键鼠接收", "自动粘贴", "鼠标改键"]
        case .inputMonitoring: ["键鼠主控", "鼠标改键"]
        case .location: ["Wi-Fi 场景记忆"]
        case .microphone: ["麦克风共享"]
        case .screenRecording: ["屏幕壁纸预览"]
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
        URL(string: "x-apple.systempreferences:com.apple.preference.security?\(settingsPane)")!
    }

    /// True for System Settings privacy panes that accept dragging the `.app` bundle
    /// into the permission list (PermissionFlow floating guide workflow).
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
    case notDetermined
    case denied
    case restricted
    case servicesDisabled

    var isGranted: Bool { self == .granted }

    var pillTitle: String {
        switch self {
        case .granted: "已允许"
        case .notDetermined: "未授权"
        case .denied: "已拒绝"
        case .restricted: "受系统限制"
        case .servicesDisabled: "定位已关闭"
        }
    }

    var tone: DFTone {
        isGranted ? .success : .warning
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

    /// Pure constructor from already-sampled system permission states.
    static func make(
        inputEnvironment: MacInputEnvironment,
        wifiPermission: NativeWifiPermissionState,
        microphonePermission: NativeAudioPermission,
        screenCaptureAllowed: Bool
    ) -> Self {
        let accessibility: DeskFusePermissionStatus =
            (inputEnvironment.accessibilityTrusted && inputEnvironment.postAccess) ? .granted : .notDetermined
        let monitoring: DeskFusePermissionStatus =
            inputEnvironment.listenAccess ? .granted : .notDetermined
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
        let screenRecording: DeskFusePermissionStatus =
            screenCaptureAllowed ? .granted : .notDetermined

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
    static func current() -> Self {
        make(
            inputEnvironment: .current(),
            wifiPermission: NativeWifiEnvironmentObserver.currentPermissionState(),
            microphonePermission: NativeAudioCapture.microphonePermission,
            screenCaptureAllowed: CGPreflightScreenCaptureAccess()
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
            return CGPreflightListenEventAccess()
        case .location:
            return NativeWifiEnvironmentObserver.currentPermissionState().isGranted
        case .microphone:
            return NativeAudioCapture.microphonePermission == .authorized
        case .screenRecording:
            return CGPreflightScreenCaptureAccess()
        }
    }

    /// Background-safe check for TCC preflight permissions (`AX` / `Listen` / `ScreenCapture` / `Audio`).
    static func isPreflightGrantedOffMain(_ permission: DeskFusePermission) -> Bool? {
        switch permission {
        case .accessibility:
            let env = MacInputEnvironment.current()
            return env.accessibilityTrusted && env.postAccess
        case .inputMonitoring:
            return CGPreflightListenEventAccess()
        case .microphone:
            return NativeAudioCapture.microphonePermission == .authorized
        case .screenRecording:
            return CGPreflightScreenCaptureAccess()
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
