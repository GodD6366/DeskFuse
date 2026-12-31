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
    /// True once Command-V opened the HUD: the offer is committed, so only
    /// completion, a real failure, or the user's cancel may end the transfer.
    @Published private(set) var active = false
    @Published private(set) var failed = false
    @Published private(set) var finished = false

    private let board: NSPasteboard
    private let isInputControlling: @MainActor () -> Bool
    private var placeholder: Placeholder?
    private enum PendingPaste {
        case application(NativeWorkflowPasteTarget)
        case saveFile(@MainActor (Int) -> Void)
    }
    private var pendingPasteTarget: PendingPaste?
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
        guard !stopped, !active, incomingGeneration == expectedGeneration else { return nil }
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
        DFLog.info("clipboard", "waiting for remote payload offer=\(DFLog.tag(offer.offerID.uuidString))")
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
        finished = false
        status = nil
        dismissPanel()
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
        DFLog.info("clipboard", "remote payload ready offer=\(DFLog.tag(offerID.uuidString)) autoPaste=\(shouldPaste)")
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
        if case let .saveFile(save) = target {
            save(copiedGeneration)
            return
        }
        guard case let .application(application) = target else { return }
        let failure = NativeWorkflowPasteController.paste(
            into: application,
            expectedChangeCount: copiedGeneration,
            pasteboard: board
        )
        guard let failure else { return }
        DFLog.warning("clipboard", "remote paste skipped offer=\(DFLog.tag(offerID.uuidString)) reason=\(failure)")
        switch failure {
        case .clipboardChanged:
            return
        case .targetNotFrontmost:
            showTransientNotice("已下载到剪贴板，切回「\(application.localizedName)」后按 ⌘V 粘贴。", isFailure: false)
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
        finish(offerID: offerID, message: message, isFailure: true)
    }

    /// The committed transfer ran to the end, but a newer local copy now owns
    /// the clipboard: keep the user's copy and report completion instead of
    /// pasting over it.
    func didFinishWithoutPaste(offerID: UUID) {
        guard placeholder?.offer.offerID == offerID else { return }
        finished = true
        finish(
            offerID: offerID,
            message: "传输完成。你刚复制的内容已保留；这份内容可在剪贴板历史中取用。",
            isFailure: false
        )
    }

    func clearIfOwned(offerID: UUID? = nil) {
        guard let current = placeholder else { return }
        if let offerID, current.offer.offerID != offerID { return }
        finish(offerID: current.offer.offerID, message: "连接已断开，未能完成跨设备传输。", isFailure: true)
    }

    private func finish(offerID: UUID, message: String, isFailure: Bool) {
        guard placeholder?.offer.offerID == offerID else { return }
        let wasActive = active
        DFLog.info("clipboard", "remote paste finished offer=\(DFLog.tag(offerID.uuidString)) failed=\(isFailure)")
        placeholder = nil
        pendingPasteTarget = nil
        active = false
        progress = nil
        stopTap()
        if wasActive {
            showTransientNotice(message, isFailure: isFailure)
        } else {
            dismissPanel()
        }
    }

    func refresh() {
        guard let current = placeholder else {
            stopTap()
            return
        }
        if !ownsClipboard, !active {
            placeholder = nil
            pendingPasteTarget = nil
            progress = nil
            stopTap()
            dismissPanel()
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
            DFLog.info("clipboard", "remote download cancelled offer=\(DFLog.tag(currentOffer.offerID.uuidString))")
            Task { await currentOffer.cancelDownload() }
        }
    }

    /// Immediately retires any remote-transfer placeholder HUD and pending
    /// Command-V replay when the user explicitly copies/pastes another history
    /// entry locally, while letting the background history download finish into
    /// SQLite without overwriting the user's new clipboard. A committed HUD
    /// transfer keeps running; its paste is skipped at the end.
    func supersedeByLocalCopy() {
        guard !active else { return }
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
            do { try await Task.sleep(for: .seconds(4)) } catch { return }
            guard let self, !self.active else { return }
            self.dismissPanel()
        }
    }

    private func progressStatus(received: Int, total: Int) -> String {
        // 新复制的内容已占用剪贴板时，传完不会粘贴，这一点必须写明。
        let ending = ownsClipboard ? "" : " · 完成后存入剪贴板历史"
        guard total > 0 else { return "正在获取…" + ending }
        if received >= total {
            return ownsClipboard ? "正在校验并写入剪贴板…" : "正在校验…"
        }
        let receivedText = ByteCountFormatter.string(fromByteCount: Int64(received), countStyle: .file)
        let totalText = ByteCountFormatter.string(fromByteCount: Int64(total), countStyle: .file)
        return "\(receivedText) / \(totalText)" + ending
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
                let intendedPaste = type == .keyDown && RemoteClipboardPasteController.isUserPaste(
                    keycode: event.getIntegerValueField(.keyboardEventKeycode),
                    flags: event.flags,
                    autorepeat: event.getIntegerValueField(.keyboardEventAutorepeat),
                    userData: event.getIntegerValueField(.eventSourceUserData)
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

    /// 被控端上用户按的 ⌘V 是键盘共享由 DeskFuse 注入的（带 `MacSyntheticInput.marker`），同样要拦截；
    /// 只放过自动粘贴自己补发的那一下，否则会再次拦住自己。
    nonisolated static func isUserPaste(keycode: Int64, flags: CGEventFlags, autorepeat: Int64, userData: Int64) -> Bool {
        let modifiers: CGEventFlags = [.maskCommand, .maskShift, .maskControl, .maskAlternate, .maskSecondaryFn]
        return keycode == 9 && flags.intersection(modifiers) == .maskCommand && autorepeat == 0
            && userData != MacSyntheticInput.pasteReplayMarker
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
        return commitPaste(into: target)
    }

    /// Command-V on the placeholder commits the offer: the HUD opens, and from
    /// here only completion, a real failure, or the user's cancel ends it.
    @discardableResult
    func commitPaste(into target: NativeWorkflowPasteTarget) -> Bool {
        commit(.application(target))
    }

    /// Bind a Finder click to this particular remote offer, without replaying
    /// a keystroke into whichever window happens to be frontmost later.
    func commitFilePaste(_ save: @escaping @MainActor (Int) -> Void) -> Bool {
        guard !active, !stopped, let placeholder,
              placeholder.marker.shouldIntercept(changeCount: board.changeCount,
                  payload: RemoteClipboardPasteMarker.readPlaceholder(from: board),
                  online: placeholder.offer.online()) else { return false }
        return commit(.saveFile(save))
    }

    private func commit(_ target: PendingPaste) -> Bool {
        guard let placeholder else { return false }
        if active {
            if case .application = pendingPasteTarget { pendingPasteTarget = target }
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
        let rect = NSRect(x: 0, y: 0, width: 340, height: 64)
        let panel = NSPanel(
            contentRect: rect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.level = .floating
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.isMovable = false
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        let hud = RemoteClipboardPasteHUD(model: self)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(.horizontal, DFSpace.m)
        // Frame-based hosting keeps the panel at one size; content constraints would resize the window on every status change.
        if #available(macOS 26.0, *), !NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency {
            let hosting = NSHostingView(rootView: hud)
            hosting.autoresizingMask = [.width, .height]
            let glass = NSGlassEffectView(frame: rect)
            glass.style = .regular
            glass.cornerRadius = rect.height / 2
            glass.autoresizingMask = [.width, .height]
            glass.contentView = hosting
            panel.contentView = glass
        } else {
            let hosting = NSHostingView(rootView: hud.dfGlassFloatingSurface(cornerRadius: rect.height / 2))
            hosting.autoresizingMask = [.width, .height]
            panel.contentView = hosting
        }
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
    @Environment(\.colorScheme) private var scheme

    private var subtitle: String {
        [model.status, model.sourceName]
            .compactMap { $0?.isEmpty == false ? $0 : nil }
            .joined(separator: " · ")
    }

    private var subtitleColor: Color { model.failed ? DFPalette.warning : DFPalette.glassLegibleText(scheme) }
    private var badgeSymbol: DFLucideIcon { model.failed ? .x : (model.finished ? .check : .download) }

    var body: some View {
        HStack(spacing: DFSpace.s + DFSpace.xs) {
            badge
            VStack(alignment: .leading, spacing: DFSpace.xxs) {
                Text(model.title ?? "剪贴板内容")
                    .font(DFType.bodyMedium)
                    .lineLimit(1)
                    .truncationMode(.middle)
                if !subtitle.isEmpty {
                    Text(subtitle)
                        .font(DFType.caption)
                        .monospacedDigit()
                        .foregroundStyle(subtitleColor)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Button {
                if model.active { model.cancel() } else { model.dismissPanel() }
            } label: {
                DFIcon(.x, size: 11)
                    .foregroundStyle(DFPalette.glassLegibleText(scheme))
                    .frame(width: 26, height: 26)
                    .background(Circle().fill(DFPalette.glassLegibleTrack(scheme)))
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .contentShape(Circle())
            .accessibilityLabel(model.active ? "取消接收" : "关闭")
        }
    }

    /// 进度环包住状态图标：传输中显示比例，未知大小时转圈，完成/失败换成对应图标。
    @ViewBuilder private var badge: some View {
        let tint = model.failed ? DFPalette.warning : DFPalette.accent
        ZStack {
            Circle().stroke(DFPalette.glassLegibleTrack(scheme), lineWidth: 3)
            if model.active, let progress = model.progress {
                Circle()
                    .trim(from: 0, to: max(0.02, progress))
                    .stroke(tint, style: StrokeStyle(lineWidth: 3, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                    .animation(.easeOut(duration: 0.2), value: progress)
            } else if model.active {
                ProgressView().controlSize(.small)
            } else {
                Circle().stroke(tint, lineWidth: 3)
            }
            if !(model.active && model.progress == nil) {
                DFIcon(badgeSymbol, size: 13)
                    .foregroundStyle(tint)
            }
        }
        .frame(width: 34, height: 34)
    }
}
