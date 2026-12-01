import AppKit
@preconcurrency import CoreGraphics
import DeskFuseAppSupport
import DeskFuseCore
import SwiftUI

@MainActor
final class FinderPasteController: ObservableObject {
    struct Offer {
        let manifest: TransferManifest
        let source: DeviceID
        let online: @MainActor () -> Bool
        let download: @MainActor (@MainActor (Double) -> Void) async throws -> Void

        var summary: String {
            let names = manifest.entries.filter { !$0.path.contains("/") }.map(\.path)
            let shown = names.prefix(3).joined(separator: "、")
            return names.count > 3 ? "\(shown) 等 \(names.count) 项" : shown
        }
    }

    private struct Placeholder {
        let offer: Offer
        let marker: FinderPasteMarker
        let precedingGeneration: Int
    }

    private static let unavailableShortcut = "暂时无法在 Finder 中直接粘贴。可在「剪贴板」页下载并复制实际文件。"
    @Published private(set) var summary: String?
    @Published private(set) var status: String?
    @Published private(set) var progress: Double?
    @Published private(set) var active = false
    @Published private(set) var canDownload = false
    private let board: NSPasteboard
    private let resolve: @MainActor () async throws -> URL
    private let save: @MainActor (Offer, TransferDeliveryTarget) async throws -> Void
    private let copy: @MainActor (Offer, Int) async throws -> Void
    private var placeholder: Placeholder?
    private var job: Task<Void, Never>?
    private var panel: NSPanel?
    private var tap: CFMachPort?
    private var tapSource: CFRunLoopSource?
    private var automationDenied = false
    private var stopped = false

    init(board: NSPasteboard, resolve: @escaping @MainActor () async throws -> URL,
         save: @escaping @MainActor (Offer, TransferDeliveryTarget) async throws -> Void,
         copy: @escaping @MainActor (Offer, Int) async throws -> Void) {
        self.board = board
        self.resolve = resolve
        self.save = save
        self.copy = copy
    }

    func publish(_ offer: Offer, expectedGeneration: Int) {
        guard !stopped, incomingGeneration == expectedGeneration,
              let marker = FinderPasteMarker.writePlaceholder(to: board) else { return }
        placeholder = Placeholder(offer: offer, marker: marker, precedingGeneration: expectedGeneration)
        automationDenied = false
        summary = offer.summary
        if !active { status = nil }
        refresh()
    }

    var ownsClipboard: Bool { placeholder?.marker.changeCount == board.changeCount }
    var incomingGeneration: Int { ownsClipboard ? (placeholder?.precedingGeneration ?? board.changeCount) : board.changeCount }

    func refresh() {
        if placeholder != nil, !ownsClipboard {
            placeholder = nil; summary = nil
            if status == Self.unavailableShortcut { status = nil }
        }
        let available = placeholder?.offer.online() == true
        if placeholder != nil, !available, !active, status == nil || status == Self.unavailableShortcut {
            status = FinderPasteFailure.offline.localizedDescription
        }
        if available, status == FinderPasteFailure.offline.localizedDescription { status = nil }
        if canDownload != (available && !active) { canDownload = available && !active }
        guard available, !active, !automationDenied else {
            stopTap()
            return
        }
        if MacInputEnvironment.current().canCapture {
            if tap == nil { startTap() }
        } else {
            stopTap()
        }
        if tap == nil, status == nil {
            status = Self.unavailableShortcut
        } else if tap != nil, status == Self.unavailableShortcut {
            status = nil
        }
    }

    func downloadAndCopy() {
        guard !active, let placeholder, ownsClipboard, placeholder.offer.online() else { return }
        start(placeholder, finder: false)
    }

    func cancel() {
        guard let job, !job.isCancelled else { return }
        status = "正在取消…"; progress = nil
        job.cancel()
    }

    func stop() async {
        stopped = true; placeholder = nil; canDownload = false
        stopTap(); job?.cancel(); dismissPanel()
        await job?.value
    }

    func resumeAfterCancelledQuit() { stopped = false }

    private func startTap() {
        let mask = CGEventMask(1) << CGEventType.keyDown.rawValue
        guard let tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .tailAppendEventTap, options: .defaultTap,
                                         eventsOfInterest: mask, callback: { _, type, event, context in
            guard let context else { return Unmanaged.passUnretained(event) }
            let modifiers: CGEventFlags = [.maskCommand, .maskShift, .maskControl, .maskAlternate, .maskSecondaryFn]
            let intendedPaste = type == .keyDown && event.getIntegerValueField(.keyboardEventKeycode) == 9
                && event.flags.intersection(modifiers) == .maskCommand && event.getIntegerValueField(.keyboardEventAutorepeat) == 0
                && !MacSyntheticInput.isSynthetic(userData: event.getIntegerValueField(.eventSourceUserData),
                                                 sourcePID: event.getIntegerValueField(.eventSourceUnixProcessID))
            let targetPID = event.getIntegerValueField(.eventTargetUnixProcessID)
            let consumed = MainActor.assumeIsolated {
                let owner = Unmanaged<FinderPasteController>.fromOpaque(context).takeUnretainedValue()
                return owner.intercepts(type, intendedPaste: intendedPaste, targetPID: targetPID)
            }
            return consumed ? nil : Unmanaged.passUnretained(event)
        }, userInfo: Unmanaged.passUnretained(self).toOpaque()), let source = CFMachPortCreateRunLoopSource(nil, tap, 0) else { return }
        self.tap = tap; tapSource = source
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
    }

    private func stopTap() {
        if let tapSource { CFRunLoopRemoveSource(CFRunLoopGetMain(), tapSource, .commonModes) }
        if let tap { CFMachPortInvalidate(tap) }
        tapSource = nil; tap = nil
    }

    private func intercepts(_ type: CGEventType, intendedPaste: Bool, targetPID: Int64) -> Bool {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap, MacInputEnvironment.current().canCapture { CGEvent.tapEnable(tap: tap, enable: true) }
            return false
        }
        guard intendedPaste, !active, !stopped, !automationDenied, let placeholder else { return false }
        guard let app = NSWorkspace.shared.frontmostApplication,
              targetPID <= 0 || targetPID == Int64(app.processIdentifier) else { return false }
        let frontmost = app.bundleIdentifier
        let generation = board.changeCount
        guard frontmost == FinderPasteMarker.bundleID, generation == placeholder.marker.changeCount, placeholder.offer.online() else { return false }
        let marker = FinderPasteMarker.readPlaceholder(from: board)
        guard placeholder.marker.shouldIntercept(frontmost: frontmost, changeCount: board.changeCount, marker: marker,
                                                 online: placeholder.offer.online()) else { return false }
        active = true
        Task { [weak self] in
            guard let self, !self.stopped else { return }
            self.start(placeholder, finder: true)
        }
        return true
    }

    private func start(_ placeholder: Placeholder, finder: Bool) {
        active = true; canDownload = false; stopTap()
        progress = nil; status = finder ? "正在读取 Finder 目录…" : "正在准备下载…"
        if finder { showPanel() }
        job = Task {
            let offer = placeholder.offer
            defer {
                self.job = nil; self.active = false; self.progress = nil
                if !self.stopped { self.refresh() }
            }
            do {
                if finder {
                    let outcome = try await FinderPasteWorkflow.run(resolve: resolve) { destination in
                        let target = try await Self.prepareTarget(destination, manifest: offer.manifest)
                        try await download(offer)
                        try Task.checkCancellation()
                        self.status = "正在保存到 Finder…"; self.progress = nil
                        try await self.save(offer, target)
                    }
                    if outcome == .useManualCopy {
                        automationDenied = self.placeholder?.marker.id == placeholder.marker.id
                        status = FinderPasteFailure.automationDenied.localizedDescription
                        return
                    }
                    status = "已保存到 Finder"
                } else {
                    try await download(offer)
                    try Task.checkCancellation()
                    status = "正在复制文件…"; progress = nil
                    try await copy(offer, placeholder.marker.changeCount)
                    status = "已复制文件，可在 Finder 粘贴"
                }
                dismissPanel()
            } catch {
                status = Task.isCancelled ? FinderPasteFailure.cancelled.localizedDescription
                    : error as? AppActionError == .clipboardChanged
                    ? "下载期间剪贴板已改变，未覆盖你的新内容。下载的文件可在「局域网传输」中复制。"
                    : FinderPasteFailure.message(error)
            }
        }
    }

    private func download(_ offer: Offer) async throws {
        try Task.checkCancellation()
        guard offer.online() else { throw FinderPasteFailure.offline }
        status = "正在下载文件…"; progress = 0
        try await offer.download { [weak self] progress in
            self?.status = progress >= 1 ? "正在校验文件…" : "正在下载文件…"
            self?.progress = progress
        }
    }

    @concurrent private static func prepareTarget(_ url: URL, manifest: TransferManifest) async throws -> TransferDeliveryTarget {
        try TransferDeliveryTarget(url, for: manifest)
    }

    func dismissPanel() { panel?.orderOut(nil); panel = nil }

    private func showPanel() {
        dismissPanel()
        let rect = NSRect(x: 0, y: 0, width: 340, height: 168)
        let panel = NSPanel(contentRect: rect, styleMask: [.titled, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.title = "粘贴即传"
        panel.level = .floating
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.contentView = NSHostingView(rootView: FinderPasteControls(model: self, floating: true).padding(DFSpace.m))
        if let screen = NSScreen.screens.first(where: { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) }) ?? NSScreen.main {
            panel.setFrameTopLeftPoint(.init(x: screen.visibleFrame.maxX - rect.width - DFSpace.m,
                                           y: screen.visibleFrame.maxY - DFSpace.m))
        }
        panel.orderFrontRegardless()
        self.panel = panel
    }
}

struct FinderPasteControls: View {
    @ObservedObject var model: FinderPasteController
    var floating = false

    var body: some View {
        if floating || model.summary != nil || model.active || model.status != nil {
            VStack(alignment: .leading, spacing: DFSpace.s) {
                if let summary = model.summary {
                    Text("远端文件：\(summary)").font(DFType.bodyMedium).lineLimit(1)
                }
                if let status = model.status { Text(status).font(DFType.detail).dfSecondaryText() }
                if let progress = model.progress { ProgressView(value: progress) }
                else if model.active { ProgressView().controlSize(.small) }
                HStack {
                    if model.active { Button("取消", action: model.cancel).buttonStyle(.df(.secondary, compact: true)) }
                    else if model.canDownload && !floating { Button("下载并复制", action: model.downloadAndCopy).buttonStyle(.df(.secondary, compact: true)) }
                    if floating && !model.active { Button("关闭", action: model.dismissPanel).buttonStyle(.df(.secondary, compact: true)) }
                    Spacer()
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}
