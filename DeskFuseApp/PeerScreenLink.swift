import AppKit
import ApplicationServices
import Carbon.HIToolbox
import DeskFuseCore
import IOKit.pwr_mgt
import SwiftUI

@MainActor
enum PeerScreenLink {
    private static var wakeID: IOPMAssertionID = 0

    /// Submit only the macOS Lock Screen shortcut. Delivery is not a lock confirmation.
    static func requestLock() -> Bool {
        guard AXIsProcessTrusted(),
              let source = CGEventSource(stateID: .privateState),
              let down = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(kVK_ANSI_Q), keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(kVK_ANSI_Q), keyDown: false)
        else { return false }
        down.flags = [.maskControl, .maskCommand]
        up.flags = down.flags
        for event in [down, up] {
            event.setIntegerValueField(.eventSourceUserData, value: MacSyntheticInput.marker)
            event.post(tap: .cghidEventTap)
        }
        return true
    }

    /// macOS chooses which credentials (including a nearby Apple Watch) are eligible.
    static func requestAuthentication() -> Bool {
        IOPMAssertionDeclareUserActivity("DeskFuse authenticated peer wake" as CFString,
                                         kIOPMUserActiveRemote, &wakeID) == kIOReturnSuccess
    }
}

struct PeerScreenLinkControls: View {
    @ObservedObject var session: DevicesPeerSession

    var body: some View {
        VStack(alignment: .leading, spacing: DFSpace.s) {
            HStack {
                Text("与此设备联动锁屏和唤醒").font(DFType.section)
                Spacer()
                Toggle("与此设备联动锁屏和唤醒", isOn: $session.screenLinkEnabled)
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .disabled(!session.screenLinkAvailable && !session.screenLinkEnabled)
            }
            Text(session.screenLinkAvailable || session.screenLinkEnabled
                 ? "本次运行有效。双方开启后，锁定本机也会请求锁定对方。移入指针或解锁时唤醒对方，由其系统验证身份。"
                 : "请连接支持联动的设备。")
                .font(DFType.caption)
                .dfSecondaryText()
                .fixedSize(horizontal: false, vertical: true)
            if session.screenLinkEnabled {
                HStack(spacing: DFSpace.s) {
                    Button("锁定对方") { session.requestScreenAction(.lock) }
                        .buttonStyle(.df(.secondary, compact: true))
                    Button("唤醒验证") { session.requestScreenAction(.wakeForAuthentication) }
                        .buttonStyle(.df(.secondary, compact: true))
                }
                .disabled(!session.screenLinkAvailable)
                if !session.screenLinkStatus.isEmpty {
                    Text(session.screenLinkStatus)
                        .font(DFType.caption)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let guide = URL(string: "https://support.apple.com/zh-cn/102442") {
                    Link("设置 Apple Watch 自动解锁", destination: guide)
                        .font(DFType.caption)
                }
            }
        }
    }
}
