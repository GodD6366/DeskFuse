import AppKit
import Carbon.HIToolbox
import DeskFuseAppSupport
import DeskFuseCore
import SwiftUI

@MainActor
final class ForegroundShortcutCapture {
    private var monitor: Any?
    private var systemMode: UnsafeMutableRawPointer?

    func start(_ keyDown: @escaping @MainActor (NSEvent) -> Void) {
        guard monitor == nil else { return }
        NSApp.activate()
        NativeHistoryPanelHotKey.shared.setSuspended(true)
        NativeHistoryPanelHotKey.shelf.setSuspended(true)
        systemMode = PushSymbolicHotKeyMode(OptionBits(kHIHotKeyModeAllDisabled))
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            MainActor.assumeIsolated {
                if !event.isARepeat { keyDown(event) }
            }
            return nil
        }
    }

    func stop() {
        guard let monitor else { return }
        NSEvent.removeMonitor(monitor)
        self.monitor = nil
        if let systemMode { PopSymbolicHotKeyMode(systemMode) }
        systemMode = nil
        NativeHistoryPanelHotKey.shared.setSuspended(false)
        NativeHistoryPanelHotKey.shelf.setSuspended(false)
    }
}

/// Rounded keycap pills matching v1's `ShortcutKeycaps` vocabulary.
struct DFShortcutKeycaps: View {
    let binding: WorkflowHotKey
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        HStack(spacing: DFSpace.xs) {
            ForEach(Array(binding.keycapTokens.enumerated()), id: \.offset) { _, token in
                Text(token)
                    .font(DFType.keycap)
                    .foregroundStyle(Color.primary)
                    .frame(minWidth: 24, minHeight: 24)
                    .padding(.horizontal, token.count > 1 ? 6 : 4)
                    .background(DFPalette.glassSelectedBlockFill(scheme), in: RoundedRectangle(cornerRadius: DFRadius.badge, style: .continuous))
                    .overlay {
                        RoundedRectangle(cornerRadius: DFRadius.badge, style: .continuous)
                            .strokeBorder(DFPalette.glassBlockBorder(scheme), lineWidth: DFMetrics.hairline)
                    }
                    .shadow(color: DFPalette.glassAmbientShadow(scheme), radius: 2.5, y: 1)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(binding.displayName)
    }
}

/// Interactive keyboard shortcut recorder matching v1 `WorkflowShortcutRecorder`.
/// Captures a real keystroke via `NSEvent.addLocalMonitorForEvents`, temporarily
/// suspending the registered global hot key so pressing the existing combination
/// re-records instead of triggering the panel.
struct DFShortcutRecorder: View {
    let binding: WorkflowHotKey?
    let placeholder: String
    let isDisabled: Bool
    let startRecording: Bool
    let onRecord: (WorkflowHotKey) -> Void

    @State private var recording = false
    @State private var capture = ForegroundShortcutCapture()
    @State private var errorMessage: String?
    @Environment(\.colorScheme) private var scheme

    init(
        binding: WorkflowHotKey?,
        placeholder: String = "例如 ⌃⌥V，随时唤起剪贴板悬浮窗",
        isDisabled: Bool = false,
        startRecording: Bool = false,
        onRecord: @escaping (WorkflowHotKey) -> Void
    ) {
        self.binding = binding
        self.placeholder = placeholder
        self.isDisabled = isDisabled
        self.startRecording = startRecording
        self.onRecord = onRecord
    }

    var body: some View {
        VStack(alignment: .leading, spacing: DFSpace.s) {
            Button(action: toggleRecording) {
                HStack(spacing: DFSpace.m) {
                    Image(systemName: recording ? "record.circle" : "keyboard")
                        .font(DFType.icon(.medium))
                        .foregroundStyle(recording ? DFPalette.accent : DFPalette.secondaryText(scheme))
                        .frame(width: 24)

                    VStack(alignment: .leading, spacing: 2) {
                        Text(recording ? "现在按下组合键…" : (binding == nil ? "点击录制快捷键" : "已设置快捷键"))
                            .font(DFType.bodyMedium)
                            .foregroundStyle(Color.primary)
                        Text(recording ? "按 Esc 取消，原绑定保持不变" : (binding == nil ? placeholder : "点击此处重新录制"))
                            .font(DFType.caption)
                            .dfSecondaryText()
                    }

                    Spacer(minLength: DFSpace.s)

                    if recording {
                        Text("录制中")
                            .font(DFType.caption.weight(.medium))
                            .foregroundStyle(DFPalette.accent)
                            .padding(.horizontal, DFSpace.s)
                            .padding(.vertical, DFSpace.xs)
                            .background(DFPalette.accent.opacity(DFOpacity.soft), in: Capsule())
                    } else if let binding {
                        DFShortcutKeycaps(binding: binding)
                    }
                }
                .padding(.horizontal, DFSpace.m)
                .padding(.vertical, 10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    recording ? DFPalette.glassSelectionWash(scheme) : DFPalette.glassBlockSubtle(scheme).opacity(scheme == .dark ? 0.65 : 0.72),
                    in: RoundedRectangle(cornerRadius: DFRadius.card, style: .continuous)
                )
                .overlay {
                    RoundedRectangle(cornerRadius: DFRadius.card, style: .continuous)
                        .strokeBorder(
                            recording ? DFPalette.glassSelectionBorder(scheme) : DFPalette.glassDivider(scheme),
                            lineWidth: recording ? DFMetrics.selectionStroke : 0.75
                        )
                }
                .contentShape(RoundedRectangle(cornerRadius: DFRadius.card, style: .continuous))
            }
            .buttonStyle(.plain)
            .disabled(isDisabled)
            .accessibilityLabel(recording ? "正在录制快捷键，按 Esc 取消" : "录制全局快捷键")

            if let errorMessage {
                HStack(spacing: DFSpace.xs) {
                    DFIcon(.alert, size: 12)
                    Text(errorMessage)
                }
                .font(DFType.caption)
                .foregroundStyle(DFPalette.danger)
            } else {
                Text("包含 ⌘、⌥ 或 ⌃ 中至少一个修饰键，按下后立即生效。")
                    .font(DFType.caption)
                    .dfSecondaryText()
            }
        }
        .onAppear { if startRecording && !isDisabled { beginRecording() } }
        .onDisappear { stopRecording() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in
            stopRecording()
        }
    }

    private func toggleRecording() {
        if recording {
            stopRecording()
            errorMessage = nil
        } else {
            beginRecording()
        }
    }

    private func beginRecording() {
        stopRecording()
        recording = true
        errorMessage = nil
        capture.start(handleKeyDown)
    }

    private func handleKeyDown(_ event: NSEvent) {
        let modifiers = Self.modifiers(from: event.modifierFlags)
        let keyCode = UInt32(event.keyCode)
        // Bare Esc cancels recording cleanly without modifying the existing binding.
        if keyCode == 0x35 && modifiers.isEmpty {
            errorMessage = nil
            stopRecording()
            return
        }
        if let reason = WorkflowHotKey.recordedConflictReason(keyCode: keyCode, modifiers: modifiers) {
            errorMessage = reason
            return
        }
        do {
            let recorded = try WorkflowHotKey(keyCode: keyCode, modifiers: modifiers)
            errorMessage = nil
            stopRecording()
            onRecord(recorded)
        } catch {
            errorMessage = "这组按键无法作为全局快捷键，请换一组组合键。"
        }
    }

    private func stopRecording() {
        capture.stop()
        recording = false
    }

    private static func modifiers(from flags: NSEvent.ModifierFlags) -> WorkflowHotKeyModifiers {
        let relevant = flags.intersection([.command, .shift, .option, .control])
        var result = WorkflowHotKeyModifiers()
        if relevant.contains(.command) { result.insert(.command) }
        if relevant.contains(.shift) { result.insert(.shift) }
        if relevant.contains(.option) { result.insert(.option) }
        if relevant.contains(.control) { result.insert(.control) }
        return result
    }
}
