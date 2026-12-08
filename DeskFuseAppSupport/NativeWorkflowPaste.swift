import AppKit
import ApplicationServices
import CoreGraphics
import DeskFuseCore
import Foundation

public struct NativeWorkflowPasteTarget: Equatable, Sendable {
    public let processIdentifier: pid_t
    public let bundleIdentifier: String?
    public let localizedName: String
    public let launchDate: Date?

    public init(
        processIdentifier: pid_t,
        bundleIdentifier: String?,
        localizedName: String,
        launchDate: Date?
    ) {
        self.processIdentifier = processIdentifier
        self.bundleIdentifier = bundleIdentifier
        self.localizedName = localizedName
        self.launchDate = launchDate
    }
}

public enum NativeWorkflowPasteFailure: Error, Equatable, Sendable {
    case targetNotCaptured
    case targetIsDeskFuse
    case targetTerminated
    case targetNotFrontmost
    case accessibilityDenied
    case clipboardChanged
    case pasteboardUnavailable
    case eventInjectionFailed
}

public enum NativeWorkflowPasteOutcome: Equatable, Sendable {
    case notRequested
    case pasted(NativeWorkflowPasteTarget)
    case unavailable(NativeWorkflowPasteFailure)
}

/// Frontmost-app capture and the only key event this module emits. Nothing here
/// asks for Accessibility permission: an ungranted process gets an explicit
/// failure and the workflow host keeps the copied result.
public enum NativeWorkflowPasteController {
    private static let pasteKeyCode: CGKeyCode = 0x09

    @MainActor
    public static func captureFrontmost() -> NativeWorkflowPasteTarget? {
        guard let application = NSWorkspace.shared.frontmostApplication else {
            return nil
        }
        return NativeWorkflowPasteTarget(
            processIdentifier: application.processIdentifier,
            bundleIdentifier: application.bundleIdentifier,
            localizedName: application.localizedName ?? application.bundleIdentifier ?? "未知应用",
            launchDate: application.launchDate
        )
    }

    @MainActor
    public static func isDeskFuse(_ target: NativeWorkflowPasteTarget) -> Bool {
        if target.processIdentifier == ProcessInfo.processInfo.processIdentifier {
            return true
        }
        if let ownBundle = Bundle.main.bundleIdentifier,
           target.bundleIdentifier == ownBundle {
            return true
        }
        return false
    }

    @MainActor
    public static func preflight(
        _ target: NativeWorkflowPasteTarget?
    ) -> NativeWorkflowPasteFailure? {
        guard let target else { return .targetNotCaptured }
        if isDeskFuse(target) {
            return .targetIsDeskFuse
        }
        guard let running = NSRunningApplication(
            processIdentifier: target.processIdentifier
        ), !running.isTerminated else {
            return .targetTerminated
        }
        if let expected = target.bundleIdentifier,
           running.bundleIdentifier != expected {
            return .targetTerminated
        }
        // Finder、Dock 等由系统拉起的进程 launchDate 为 nil：两边都为 nil 也算同一进程（pid 与 bundle 已匹配）。
        guard target.launchDate == running.launchDate else {
            return .targetTerminated
        }
        guard let frontmost = NSWorkspace.shared.frontmostApplication,
              frontmost.processIdentifier == target.processIdentifier else {
            return .targetNotFrontmost
        }
        guard AXIsProcessTrusted(), CGPreflightPostEventAccess() else {
            return .accessibilityDenied
        }
        return nil
    }

    /// Posts Command-V to the captured process only after rechecking that it is
    /// still frontmost, Accessibility is already granted, and our freshly copied
    /// pasteboard generation is still current.
    @MainActor
    public static func paste(
        into target: NativeWorkflowPasteTarget,
        expectedChangeCount: Int,
        pasteboard: NSPasteboard
    ) -> NativeWorkflowPasteFailure? {
        if let failure = preflight(target) { return failure }
        guard pasteboard.name == .general else {
            return .pasteboardUnavailable
        }
        guard pasteboard.changeCount == expectedChangeCount else {
            return .clipboardChanged
        }
        guard let source = CGEventSource(stateID: .combinedSessionState),
              let down = CGEvent(
                  keyboardEventSource: source,
                  virtualKey: pasteKeyCode,
                  keyDown: true
              ),
              let up = CGEvent(
                  keyboardEventSource: source,
                  virtualKey: pasteKeyCode,
                  keyDown: false
              ) else {
            return .eventInjectionFailed
        }
        down.flags = .maskCommand
        up.flags = .maskCommand
        down.setIntegerValueField(.eventSourceUserData, value: MacSyntheticInput.pasteReplayMarker)
        up.setIntegerValueField(.eventSourceUserData, value: MacSyntheticInput.pasteReplayMarker)
        down.postToPid(target.processIdentifier)
        up.postToPid(target.processIdentifier)
        return nil
    }
}
