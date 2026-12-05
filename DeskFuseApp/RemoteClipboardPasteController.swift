import AppKit
@preconcurrency import CoreGraphics
import DeskFuseAppSupport
import DeskFuseCore
import SwiftUI

/// Owns the private-UTI pasteboard placeholder while a remote non-inline
/// clipboard entry (such as a screenshot) is transferring, intercepts physical
/// Command-V to display a non-activating progress HUD, and replays Command-V
/// once the verified payload has been written to the local pasteboard.
@MainActor
final class RemoteClipboardPasteController: ObservableObject {
    struct Offer {
        let offerID: UUID
        let historyID: UUID
        let title: String
        let sourceName: String
        let totalBytes: Int
        let online: @MainActor () -> Bool
        let ensureDownload: @MainActor () -> Void
        let cancelDownload: @MainActor () async -> Void
    }

    private struct Placeholder {
        let offer: Offer
        let marker: RemoteClipboardPasteMarker
        let precedingGeneration: Int
    }

    @Published private(set) var title: String?
    @Published private(set) var sourceName: String?
    @Published private(set) var status: String?
    @Published private(set) var receivedBytes = 0
    @Published private(set) var totalBytes = 0
    @Published private(set) var progress: Double?
    @Published private(set) var active = false
    @Published private(set) var failed = false

    private let board: NSPasteboard
    private let isInputControlling: @MainActor () -> Bool
    private var placeholder: Placeholder?
    private var pendingPasteTarget: NativeWorkflowPasteTarget?
    private var panel: NSPanel?
    private var dismissTask: Task<Void, Never>?
    private var tap: CFMachPort?
    private var tapSource: CFRunLoopSource?
    private var stopped = false

    init(board: NSPasteboard, isInputControlling: @escaping @MainActor () -> Bool = { false }) {
        self.board = board
        self.isInputControlling = isInputControlling
    }

    var ownsClipboard: Bool {
        placeholder?.marker.changeCount == board.changeCount
    }

    var incomingGeneration: Int {
        ownsClipboard ? (placeholder?.precedingGeneration ?? board.changeCount) : board.changeCount
    }

    var activeOfferID: UUID? {
        placeholder?.offer.offerID
    }

    /// Immediately clears the previous system clipboard and publishes a
    /// private-UTI marker so pressing Paste before transfer finishes can never
    /// paste stale content or metadata text.
    @discardableResult
    func publish(_ offer: Offer, expectedGeneration: Int) -> Int? {
        guard !stopped, incomingGeneration == expectedGeneration else { return nil }
        let markerID = UUID()
        let payload = RemoteClipboardPasteMarker.Payload(
            id: markerID,
            offerID: offer.offerID,
            historyID: offer.historyID,
            title: offer.title,
            byteCount: offer.totalBytes
        )
        guard let generation = RemoteClipboardPasteMarker.writePlaceholder(payload: payload, to: board) else {
            return nil
        }
        dismissTask?.cancel()
        dismissTask = nil
        let marker = RemoteClipboardPasteMarker(
            id: markerID,
            offerID: offer.offerID,
            historyID: offer.historyID,
            changeCount: generation
        )
        placeholder = Placeholder(offer: offer, marker: marker, precedingGeneration: expectedGeneration)
        title = offer.title
        sourceName = offer.sourceName
        totalBytes = offer.totalBytes
        receivedBytes = 0
        progress = nil
        failed = false
        if active {
            status = progressStatus(received: 0, total: offer.totalBytes)
            showPanel()
        } else {
            status = nil
            dismissPanel()
        }
        refresh()
        return generation
    }

    func updateProgress(offerID: UUID, receivedBytes: Int, totalBytes: Int) {
        guard placeholder?.offer.offerID == offerID else { return }
        let clampedTotal = max(0, totalBytes)
        let clampedReceived = min(clampedTotal, max(0, receivedBytes))
        self.receivedBytes = clampedReceived
        self.totalBytes = clampedTotal
        progress = RemoteClipboardPasteMarker.fraction(receivedBytes: clampedReceived, totalBytes: clampedTotal)
        if active {
            status = progressStatus(received: clampedReceived, total: clampedTotal)
        }
    }

    /// Called once the verified payload has been written onto `board`.
    /// If the user already pressed Command-V, closes the HUD and replays paste.
    func didPublish(offerID: UUID, copiedGeneration: Int) {
        guard placeholder?.offer.offerID == offerID else { return }
        let target = pendingPasteTarget
        let shouldPaste = active && target != nil
        placeholder = nil
        pendingPasteTarget = nil
        active = false
        failed = false
        stopTap()
        guard shouldPaste, let target else {
            dismissPanel()
            return
        }
        dismissPanel()
        let failure = NativeWorkflowPasteController.paste(
            into: target,
            expectedChangeCount: copiedGeneration,
            pasteboard: board
        )
        guard let failure else { return }
        switch failure {
        case .clipboardChanged:
            return
        case .targetNotFrontmost:
            showTransientNotice("已下载到剪贴板，切回「\(target.localizedName)」后按 ⌘V 粘贴。", isFailure: false)
        case .accessibilityDenied:
            showTransientNotice("已下载到剪贴板，请再按一次 ⌘V 粘贴。", isFailure: false)
            if board.name == .general {
                PermissionCoordinator.shared.ensurePermissions(.clipboardAutoPaste, preferInWindow: false)
            }
        case .targetTerminated, .targetNotCaptured, .targetIsDeskFuse, .pasteboardUnavailable, .eventInjectionFailed:
            showTransientNotice("内容已写入剪贴板，请手动按 ⌘V 粘贴。", isFailure: false)
        }
    }

    func didFail(offerID: UUID, message: String) {
        guard placeholder?.offer.offerID == offerID else { return }
        let wasActive = active
        placeholder = nil
        pendingPasteTarget = nil
        active = false
        progress = nil
        stopTap()
        if wasActive {
            showTransientNotice(message, isFailure: true)
        } else {
            dismissPanel()
        }
    }

    func clearIfOwned(offerID: UUID? = nil) {
        guard let current = placeholder else { return }
        if let offerID, current.offer.offerID != offerID { return }
        let wasActive = active
        placeholder = nil
        pendingPasteTarget = nil
        active = false
        progress = nil
        stopTap()
        if wasActive {
            showTransientNotice("连接已断开，未能完成跨设备传输。", isFailure: true)
        } else {
            dismissPanel()
        }
    }

    func refresh() {
        if let current = placeholder, !ownsClipboard {
            placeholder = nil
            pendingPasteTarget = nil
            active = false
            progress = nil
            stopTap()
            dismissPanel()
            _ = current
            return
        }
        guard let current = placeholder else {
            stopTap()
            return
        }
        let available = current.offer.online()
        if !available {
            didFail(offerID: current.offer.offerID, message: "来源设备已离线或暂停同步，未能完成传输。")
            return
        }
        guard MacInputEnvironment.cached().canCapture else {
            stopTap()
            return
        }
        if tap == nil { startTap() }
    }

    func cancel() {
        let currentOffer = placeholder?.offer
        placeholder = nil
        pendingPasteTarget = nil
        active = false
        failed = false
        progress = nil
        status = nil
        stopTap()
        dismissPanel()
        if let currentOffer {
            Task { await currentOffer.cancelDownload() }
        }
    }

    /// Immediately retires any remote-transfer placeholder HUD and pending
    /// Command-V replay when the user explicitly copies/pastes another history
    /// entry locally, while letting the background history download finish into
    /// SQLite without overwriting the user's new clipboard.
    func supersedeByLocalCopy() {
        placeholder = nil
        pendingPasteTarget = nil
        active = false
        failed = false
        progress = nil
        status = nil
        dismissTask?.cancel()
        dismissTask = nil
        stopTap()
        dismissPanel()
    }

    func stop() async {
        stopped = true
        placeholder = nil
        pendingPasteTarget = nil
        active = false
        failed = false
        progress = nil
        dismissTask?.cancel()
        dismissTask = nil
        stopTap()
        dismissPanel()
    }

    func resumeAfterCancelledQuit() {
        stopped = false
    }

    func dismissPanel() {
        dismissTask?.cancel()
        dismissTask = nil
        panel?.orderOut(nil)
        panel = nil
    }

    private func showTransientNotice(_ message: String, isFailure: Bool) {
        failed = isFailure
        status = message
        progress = nil
        showPanel()
        dismissTask?.cancel()
        dismissTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(isFailure ? 4 : 2.5)) } catch { return }
            guard let self, !self.active else { return }
            self.dismissPanel()
        }
    }

    private func progressStatus(received: Int, total: Int) -> String {
        guard total > 0 else { return "正在获取内容，完成后自动粘贴…" }
        if received >= total {
            return "正在校验并写入剪贴板…"
        }
        let receivedText = ByteCountFormatter.string(fromByteCount: Int64(received), countStyle: .file)
        let totalText = ByteCountFormatter.string(fromByteCount: Int64(total), countStyle: .file)
        return "正在传输 \(receivedText) / \(totalText)，完成后自动粘贴"
    }

    private func startTap() {
        let mask = CGEventMask(1) << CGEventType.keyDown.rawValue
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .tailAppendEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: { _, type, event, context in
                guard let context else { return Unmanaged.passUnretained(event) }
                let modifiers: CGEventFlags = [.maskCommand, .maskShift, .maskControl, .maskAlternate, .maskSecondaryFn]
                let intendedPaste = type == .keyDown
                    && event.getIntegerValueField(.keyboardEventKeycode) == 9
                    && event.flags.intersection(modifiers) == .maskCommand
                    && event.getIntegerValueField(.keyboardEventAutorepeat) == 0
                    && !MacSyntheticInput.isSynthetic(
                        userData: event.getIntegerValueField(.eventSourceUserData),
                        sourcePID: event.getIntegerValueField(.eventSourceUnixProcessID)
                    )
                let targetPID = event.getIntegerValueField(.eventTargetUnixProcessID)
                let consumed = MainActor.assumeIsolated {
                    let owner = Unmanaged<RemoteClipboardPasteController>.fromOpaque(context).takeUnretainedValue()
                    return owner.intercepts(type, intendedPaste: intendedPaste, targetPID: targetPID)
                }
                return consumed ? nil : Unmanaged.passUnretained(event)
            },
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        ), let source = CFMachPortCreateRunLoopSource(nil, tap, 0) else { return }
        self.tap = tap
        tapSource = source
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
    }

    private func stopTap() {
        if let tapSource { CFRunLoopRemoveSource(CFRunLoopGetMain(), tapSource, .commonModes) }
        if let tap { CFMachPortInvalidate(tap) }
        tapSource = nil
        tap = nil
    }

    private func intercepts(_ type: CGEventType, intendedPaste: Bool, targetPID: Int64) -> Bool {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap, MacInputEnvironment.cached().canCapture {
                CGEvent.tapEnable(tap: tap, enable: true)
            }
            return false
        }
        guard intendedPaste, !isInputControlling(), !stopped, let placeholder else { return false }
        guard let target = NativeWorkflowPasteController.captureFrontmost(),
              !NativeWorkflowPasteController.isDeskFuse(target),
              targetPID <= 0 || targetPID == Int64(target.processIdentifier) else {
            return false
        }
        let payload = RemoteClipboardPasteMarker.readPlaceholder(from: board)
        guard placeholder.marker.shouldIntercept(
            changeCount: board.changeCount,
            payload: payload,
            online: placeholder.offer.online()
        ) else {
            return false
        }
        if active {
            pendingPasteTarget = target
            showPanel()
            return true
        }
        dismissTask?.cancel()
        dismissTask = nil
        active = true
        failed = false
        pendingPasteTarget = target
        status = progressStatus(received: receivedBytes, total: totalBytes)
        showPanel()
        placeholder.offer.ensureDownload()
        return true
    }

    private func showPanel() {
        if let existing = panel {
            existing.orderFrontRegardless()
            return
        }
        let rect = NSRect(x: 0, y: 0, width: 340, height: 148)
        let panel = NSPanel(
            contentRect: rect,
            styleMask: [.titled, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.title = "跨设备粘贴"
        panel.level = .floating
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.contentView = NSHostingView(
            rootView: RemoteClipboardPasteHUD(model: self).padding(DFSpace.m)
        )
        if let screen = NSScreen.screens.first(where: { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) }) ?? NSScreen.main {
            panel.setFrameTopLeftPoint(.init(
                x: screen.visibleFrame.maxX - rect.width - DFSpace.m,
                y: screen.visibleFrame.maxY - DFSpace.m
            ))
        }
        panel.orderFrontRegardless()
        self.panel = panel
    }
}

private struct RemoteClipboardPasteHUD: View {
    @ObservedObject var model: RemoteClipboardPasteController

    var body: some View {
        VStack(alignment: .leading, spacing: DFSpace.s) {
            HStack(spacing: DFSpace.xs) {
                Text("正在接收\(model.title ?? "剪贴板内容")")
                    .font(DFType.bodyMedium)
                    .lineLimit(1)
                Spacer()
                if let source = model.sourceName, !source.isEmpty {
                    Text(source)
                        .font(DFType.caption)
                        .dfSecondaryText()
                        .lineLimit(1)
                }
            }
            if let status = model.status {
                Text(status)
                    .font(DFType.detail)
                    .foregroundStyle(model.failed ? DFPalette.warning : Color.secondary)
                    .lineLimit(2)
            }
            if model.active {
                if let progress = model.progress {
                    ProgressView(value: progress)
                } else {
                    ProgressView().controlSize(.small)
                }
            }
            HStack {
                if model.active {
                    Button("取消", action: model.cancel)
                        .buttonStyle(.df(.secondary, compact: true))
                } else {
                    Button("关闭", action: model.dismissPanel)
                        .buttonStyle(.df(.secondary, compact: true))
                }
                Spacer()
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
