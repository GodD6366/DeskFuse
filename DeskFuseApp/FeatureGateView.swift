import AppKit
import ApplicationServices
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
        case .input:
            "用一套键鼠控制多台电脑：把鼠标移出屏幕边缘，就进入相邻的设备。"
        case .clipboard:
            "复制过的内容都会留下，并在已配对的电脑之间同步。"
        case .remoteControl:
            "把另一台电脑的桌面或单个应用直接拉到当前屏幕查看和操作。"
        case .files:
            "用手机或电脑的浏览器，把图片和数据直接发到这台电脑，不经过云端。"
        case .microphone:
            "两台 Mac 可直接通过 DeskFuse 主连接共享麦克风。"
        case .mouse:
            "给鼠标侧键分配常用动作。"
        case .workflows:
            "把重复操作串成一条流水线，用快捷键或自动规则一键完成处理。"
        }
    }

    var bullets: [String] {
        switch self {
        case .input:
            [
                "鼠标穿越屏幕边缘切换设备，键盘随之跟随",
                "开启后此 Mac 可被主控控制；在键鼠所在的电脑上设为主控",
            ]
        case .clipboard:
            [
                "在一台电脑复制，另一台直接粘贴",
                "历史记录随时搜索、再次使用",
            ]
        case .remoteControl:
            [
                "可打开整块远程桌面，也能在 Mac 间单独拉出某个应用窗口",
                "支持原生键鼠、滚轮与系统快捷键直接作用于远端电脑",
            ]
        case .files:
            [
                "手机扫码，或在其他电脑的浏览器里打开访问地址",
                "电脑之间也能拖入文件，发给在线的电脑",
            ]
        case .microphone:
            [
                "应用读取麦克风时才传输，音频不会保存",
                "主连接常驻无需蓝牙配对，连接 Windows 可选独立通道",
            ]
        case .mouse:
            [
                "按一下侧键即可切换桌面等系统动作",
                "未适配的鼠标型号自动使用通用映射",
            ]
        case .workflows:
            [
                "支持串联裁剪、转换、重命名或复制等多个步骤",
                "可绑定全局快捷键或按来源自动触发",
            ]
        }
    }

    var requiredDeskFusePermission: DeskFusePermission? {
        switch self {
        case .input: .accessibility
        case .mouse: .inputMonitoring
        default: nil
        }
    }
}

/// 对应旧版 `FeatureGate.vue`：功能在「设置 › 通用 › 功能」中关闭后显示的矢量演示与引导页。
struct FeatureDisabledGateView: View {
    let feature: NativeFeature
    var microphoneDevices: DevicesModel? = nil
    let openSettings: () -> Void
    @ObservedObject private var permissions = PermissionCoordinator.shared

    var body: some View {
        GeometryReader { proxy in
            ScrollView {
                VStack(spacing: DFSpace.l) {
                    DFFeatureDemo(feature: feature)
                        .padding(.bottom, DFSpace.xs)

                    HStack(spacing: DFSpace.s) {
                        Text(feature.title)
                            .font(DFType.pageTitle)
                        DFStatusPill(text: "已关闭", tone: .neutral)
                    }

                    Text(feature.summary)
                        .font(DFType.detail)
                        .dfSecondaryText()
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)

                    VStack(alignment: .leading, spacing: DFSpace.s) {
                        ForEach(feature.bullets, id: \.self) { bullet in
                            HStack(alignment: .center, spacing: DFSpace.s) {
                                DFIcon(.check, size: 12, lineWidth: 2.0)
                                    .foregroundStyle(DFPalette.systemAccent)
                                Text(bullet)
                                    .font(DFType.detail)
                                    .dfSecondaryText()
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }
                    .padding(.vertical, DFSpace.xs)

                    if let permission = feature.requiredDeskFusePermission,
                       !permissions.snapshot.isGranted(permission) {
                        HStack(spacing: DFSpace.m) {
                            DFIcon(.shield, size: 14)
                                .foregroundStyle(DFPalette.warning)
                            Text(permission.title)
                                .font(DFType.detail)
                            Spacer()
                            Button {
                                permissions.requestPermission(permission)
                            } label: {
                                HStack(spacing: DFSpace.xs) {
                                    DFIcon(.external, size: 12)
                                    Text("前往授权")
                                }
                            }
                            .buttonStyle(.dfGlassSecondary(compact: true))
                        }
                        .padding(.horizontal, DFSpace.m)
                        .padding(.vertical, DFSpace.s)
                        .frame(maxWidth: 340)
                        .background(DFPalette.warning.opacity(0.08), in: Capsule())
                        .overlay {
                            Capsule().strokeBorder(DFPalette.warning.opacity(0.28), lineWidth: 0.75)
                        }
                    }

                    if let microphoneDevices { BluetoothPairingButton(model: microphoneDevices) }
                    DFGlassPrimaryActionPill("打开设置开启\(feature.title)", keycap: nil, action: openSettings)
                        .padding(.top, DFSpace.xs)
                }
                .frame(maxWidth: 480)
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
