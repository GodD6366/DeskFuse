import DeskFuseAppSupport
import SwiftUI

enum KeepAwakeMenu {
    static let options: [(value: NativeKeepAwake.Mode, title: String)] = [
        (.off, "关闭"), (.duringInput, "控制时"), (.manual(.untilOff), "永久开启")
    ]
}

struct KeepAwakeSettingsRow: View {
    @ObservedObject var keepAwake: NativeKeepAwake
    let canChange: Bool
    let select: @MainActor @Sendable (NativeKeepAwake.Mode) -> Void

    var body: some View {
        VStack(spacing: 0) {
            DFSettingRow(title: "保持唤醒", detail: "“控制时”包括发送和接收键鼠。仅阻止自动休眠。") {
                DFMenuPicker(
                    accessibilityLabel: "保持唤醒",
                    options: KeepAwakeMenu.options,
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
