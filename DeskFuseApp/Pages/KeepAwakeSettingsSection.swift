import DeskFuseAppSupport
import DeskFuseCore
import SwiftUI

struct KeepAwakeSettingsSection: View {
    @ObservedObject var keepAwake: NativeKeepAwake
    let canChange: Bool
    let select: @MainActor @Sendable (NativeKeepAwake.Mode) -> Void

    var body: some View {
        DFSection("电源", icon: .power) {
            DFSettingRow(title: "保持唤醒", detail: "只阻止自动休眠，不影响合盖或手动睡眠。") {
                DFMenuPicker(
                    accessibilityLabel: "保持唤醒",
                    options: [(.off, "关闭"), (.duringInput, "控制其他电脑或被控制时")]
                        + NativeKeepAwakeDuration.allCases.map { (.manual($0), $0.title) },
                    selection: Binding(get: { keepAwake.mode }, set: select)
                )
            }
            if keepAwake.unavailable {
                DFDivider()
                DFNotice(tone: .warning, title: "未能保持唤醒", message: "这台 Mac 仍会按系统设置休眠。",
                         actionTitle: "重试", action: { select(keepAwake.mode) })
            }
        }
        .disabled(!canChange)
    }
}

private extension NativeKeepAwakeDuration {
    var title: String {
        switch self {
        case .thirtyMinutes: "30 分钟"
        case .oneHour: "1 小时"
        case .twoHours: "2 小时"
        case .untilOff: "直到关闭"
        }
    }
}
