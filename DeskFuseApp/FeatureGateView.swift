import DeskFuseCore
import SwiftUI

extension NativeFeature {
    var title: String {
        switch self {
        case .clipboard: "剪贴板"
        case .input: "键鼠共享"
        case .remoteControl: "远程控制"
        case .files: "局域网传输"
        case .microphone: "麦克风共享"
        case .mouse: "鼠标"
        case .workflows: "工作流"
        }
    }

    var icon: DFLucideIcon {
        switch self {
        case .clipboard: .clipboard
        case .input: .keyboard
        case .remoteControl: .monitor
        case .files: .arrowUpDown
        case .microphone: .mic
        case .mouse: .mouse
        case .workflows: .workflow
        }
    }

    var isBeta: Bool { false }

    var summary: String {
        switch self {
        case .input: "鼠标移过去，键盘也跟过去"
        case .clipboard: "在这台复制，到另一台粘贴"
        case .remoteControl: "把另一台电脑的窗口带到眼前"
        case .files: "把文件直接发到身边的电脑"
        case .microphone: "借用另一台 Mac 的麦克风"
        case .mouse: "鼠标快捷键，设一次就够了"
        case .workflows: "把重复的步骤交给工作流"
        }
    }

    var bullets: [String] {
        switch self {
        case .input:
            ["按实际位置排好屏幕，用任一台电脑的键鼠跨屏操作，也能直接拖动文件。", "开启后，已配对且获准的电脑可以操作这台 Mac。"]
        case .clipboard:
            ["与已配对的电脑同步文本、图片和文件，还能搜索本机历史。", "带敏感标记的内容也可能同步，但不会写入历史。"]
        case .remoteControl:
            ["查看和操作远程桌面，或在两台 Mac 之间只打开一个应用。"]
        case .files:
            ["拖入文件或文件夹，选择在线电脑发送。手机也可以扫码传输。"]
        case .microphone:
            ["配对后，在本机应用里选择共享麦克风。应用使用时才传输声音。"]
        case .mouse:
            ["用两个侧键左右切换桌面。设置会自动同步到已配对的电脑。"]
        case .workflows:
            ["用模板压缩图片、清理文字，也可以自己组合步骤。", "重新开启会恢复之前启用的自动规则。"]
        }
    }

    var enableTitle: String {
        self == .mouse ? "开启鼠标自定义" : "开启\(title)"
    }

    var requiredDeskFusePermission: DeskFusePermission? {
        switch self {
        case .input: .accessibility
        case .mouse: .inputMonitoring
        default: nil
        }
    }
}

struct FeatureDisabledGateView: View {
    let feature: NativeFeature
    @ObservedObject var runtime: AppRuntime
    let openSettings: () -> Void
    @ObservedObject private var permissions = PermissionCoordinator.shared

    func enableFeature() {
        runtime.setFeature(feature, enabled: true)
    }

    var body: some View {
        GeometryReader { proxy in
            ScrollView {
                VStack(spacing: DFSpace.xl) {
                    DFFeatureDemo(feature: feature)
                        .id(feature)

                    VStack(spacing: DFSpace.m) {
                        Text(feature.summary)
                            .font(DFType.display)
                        VStack(spacing: DFSpace.xs) {
                            ForEach(feature.bullets, id: \.self) { bullet in
                                Text(bullet)
                            }
                        }
                        .font(DFType.body)
                        .dfSecondaryText()
                    }
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)

                    if let permission = feature.requiredDeskFusePermission,
                       !permissions.snapshot.isGranted(permission) {
                        HStack(spacing: DFSpace.s) {
                            DFIcon(.shield, size: 14)
                                .foregroundStyle(DFPalette.warning)
                            Text("需要「\(permission.settingsDisplayTitle())」权限")
                                .font(DFType.detail)
                            Button("前往授权") { permissions.requestPermission(permission) }
                                .buttonStyle(.dfGlassSecondary(compact: true))
                        }
                    }

                    HStack(spacing: DFSpace.m) {
                        DFGlassPrimaryActionPill(feature.enableTitle, keycap: nil,
                                                 disabled: !runtime.preferencesLoaded, action: enableFeature)
                        Button("功能管理", action: openSettings)
                            .buttonStyle(.df(.plain, compact: true))
                    }
                }
                .frame(maxWidth: DFFeatureDemo.size.width)
                .padding(.horizontal, DFMetrics.pageInset)
                .padding(.vertical, DFSpace.xxl)
                .frame(maxWidth: .infinity, minHeight: proxy.size.height, alignment: .center)
            }
            .scrollIndicators(.never)
        }
        .background(Color.clear)
        .onAppear { permissions.beginLiveObservation() }
        .onDisappear { permissions.endLiveObservation() }
    }
}
