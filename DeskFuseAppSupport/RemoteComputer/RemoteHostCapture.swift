import AppKit
import CoreGraphics
import CoreMedia
import CoreVideo
import DeskFuseCore
import Dispatch
import Foundation
import ImageIO
@preconcurrency import ScreenCaptureKit
import UniformTypeIdentifiers

public enum RemoteHostCaptureError: LocalizedError, Sendable {
    case permissionDenied
    case screenLocked
    case displayUnavailable
    case virtualDisplayUnavailable(String)
    case concurrencyLimitReached(String)
    case appExited
    case streamFailed(String)

    public var errorDescription: String? {
        switch self {
        case .permissionDenied:
            "请在被控 Mac 的「系统设置 → 隐私与安全性 → 录屏与系统录音」中允许 DeskFuse。"
        case .screenLocked:
            "被控 Mac 当前已锁屏或不在前台用户会话，请先解锁。"
        case .displayUnavailable:
            "所选显示器当前不可用，请刷新列表或新建虚拟显示器。"
        case let .virtualDisplayUnavailable(reason):
            reason
        case let .concurrencyLimitReached(reason):
            reason
        case .appExited:
            "远程应用已退出。"
        case let .streamFailed(reason):
            "画面采集已中断：\(reason)"
        }
    }

    public var failureCode: RemoteFailureCode {
        switch self {
        case .permissionDenied: .permissionDenied
        case .screenLocked: .screenLocked
        case .virtualDisplayUnavailable: .virtualDisplayUnavailable
        case .concurrencyLimitReached: .concurrencyLimitReached
        case .appExited: .appExited
        case .displayUnavailable, .streamFailed: .generic
        }
    }
}

public enum RemoteCaptureTargetInfo: Sendable {
    case desktop(displayID: UInt32, quartzBounds: CGRect)
    case application(pid: Int32, bundleIdentifier: String?, appName: String, displayID: UInt32, quartzBounds: CGRect)
}

/// Host-side ScreenCaptureKit session for both Remote Desktop (physical or virtual display)
/// and Remote Application (dedicated per-app `CGVirtualDisplay` with whole-display capture).
/// Never uses single-window (`desktopIndependentWindow`) mirroring so popups, Quick Look
/// previews, Open/Save sheets, context menus, and IME windows are captured natively.
public final class RemoteCaptureStreamSession: @unchecked Sendable {
    public let sessionID: UUID
    public let kind: RemoteViewKind

    private let onFrame: @Sendable (RemoteStreamFrame) -> Void
    private let onSurface: @Sendable (RemoteSurfaceMetadata) -> Void
    private let onTargetChanged: @Sendable (RemoteCaptureTargetInfo) -> Void
    private let onFailure: @Sendable (String, RemoteFailureCode) -> Void

    private let sampleQueue = DispatchQueue(label: "cc.godd.deskfuse.v2.remote-capture", qos: .userInteractive)
    private let encoder: RemoteVideoEncoder
    private let stateLock = NSLock()
    private var configuring = false
    private var configurationWaiters: [CheckedContinuation<Void, Never>] = []

    private var stream: SCStream?
    private var output: StreamOutput?
    private var watcherTask: Task<Void, Never>?
    private var stopped = false
    private var streamPaused = false

    private var quality: RemoteQualityPreset
    private var currentDisplayID: UInt32?
    private var isVirtualDisplay = false
    private var originalPhysicalMode: (displayID: CGDirectDisplayID, mode: CGDisplayMode)?
    private var showsMenuBar = true
    private var hasMenuBar = false
    private var currentSourceRect: CGRect = .zero
    private var currentQuartzBounds: CGRect = .zero

    private var currentAppPID: Int32?
    private var currentAppBundleID: String?
    private var currentAppName: String?
    private var currentWindowID: UInt32?
    private var currentTitle = ""
    private var currentLogicalSize = CGSize(width: 1280, height: 800)
    private var currentPixelSize = CGSize(width: 1280, height: 800)
    private var currentScaleFactor: Double = 2.0
    private var currentApplicationState: RemoteApplicationWindowState = .active
    private var lastAvailableWindows: [RemoteAppWindowInfo] = []
    private var lastPinnedPrimaryFrame: CGRect?
    private var lastApplicationFrame: CGRect?
    private var needsApplicationLayoutCheck = true
    private var pendingAppClientSize: CGSize?
    private var emptyWindowsSince: ContinuousClock.Instant?
    private var lastTitlebarTint: RemoteTitlebarTint?
    private var lastCornerRadius: Double?
    private var lastTitlebarSampleAt: CFAbsoluteTime = 0

    @MainActor
    private var appCoordinator: RemoteAppVirtualSpaceCoordinator?

    private final class StreamOutput: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
        let onSample: @Sendable (CMSampleBuffer) -> Void
        let onStop: @Sendable (any Error) -> Void

        init(onSample: @escaping @Sendable (CMSampleBuffer) -> Void, onStop: @escaping @Sendable (any Error) -> Void) {
            self.onSample = onSample
            self.onStop = onStop
        }

        func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
            guard type == .screen, sampleBuffer.isValid else { return }
            onSample(sampleBuffer)
        }

        func stream(_ stream: SCStream, didStopWithError error: any Error) {
            onStop(error)
        }
    }

    public init(
        sessionID: UUID,
        kind: RemoteViewKind,
        quality: RemoteQualityPreset,
        onFrame: @escaping @Sendable (RemoteStreamFrame) -> Void,
        onSurface: @escaping @Sendable (RemoteSurfaceMetadata) -> Void,
        onTargetChanged: @escaping @Sendable (RemoteCaptureTargetInfo) -> Void,
        onFailure: @escaping @Sendable (String, RemoteFailureCode) -> Void
    ) {
        self.sessionID = sessionID
        self.kind = kind
        self.quality = quality
        self.showsMenuBar = (kind == .desktop)
        self.onFrame = onFrame
        self.onSurface = onSurface
        self.onTargetChanged = onTargetChanged
        self.onFailure = onFailure
        self.encoder = RemoteVideoEncoder(sessionID: sessionID, codec: .h264, quality: quality, onFrame: onFrame)
    }

    // MARK: - Remote Desktop (Physical & Virtual)

    public func startDesktop(displayID: UInt32) async throws {
        try Self.checkAccess()
        let content = try await Self.fetchShareableContent()
        let displays = await MainActor.run { Self.buildDesktopDisplayInfos(from: content.displays) }
        guard let scDisplay = content.displays.first(where: { $0.displayID == displayID }) ?? content.displays.first else {
            throw RemoteHostCaptureError.displayUnavailable
        }
        let info = displays.first(where: { $0.displayID == scDisplay.displayID })
        let scale = info?.scaleFactor ?? 2.0
        let logical = CGSize(width: Double(scDisplay.width), height: Double(scDisplay.height))
        let pixels = Self.computePixelSize(logicalSize: logical, scaleFactor: scale, maxLongEdge: quality.maxLongEdge)
        let bounds = CGDisplayBounds(scDisplay.displayID)
        let virtual = info?.isVirtual ?? false

        stateLock.withLock {
            currentDisplayID = scDisplay.displayID
            isVirtualDisplay = virtual
            showsMenuBar = true
            hasMenuBar = true
            currentSourceRect = CGRect(origin: .zero, size: logical)
            currentQuartzBounds = bounds
            currentTitle = info?.name ?? "显示器"
            currentLogicalSize = logical
            currentPixelSize = pixels
            currentScaleFactor = scale
        }

        let filter = SCContentFilter(display: scDisplay, excludingWindows: [])
        let config = makeStreamConfiguration(pixelSize: pixels, sourceRect: .zero)
        try await installAndStartStream(filter: filter, config: config)

        onTargetChanged(.desktop(displayID: scDisplay.displayID, quartzBounds: bounds))
        emitSurface(availableDisplays: displays, availableWindows: nil)
        startWatcher()
    }

    public func startVirtualDesktop(
        requestedWidth: Int,
        requestedHeight: Int,
        scaleFactor: Double
    ) async throws {
        try Self.checkAccess()
        let handle: RemoteVirtualDisplayHandle
        do {
            handle = try await RemoteVirtualDisplayManager.shared.createDisplay(
                sessionID: sessionID,
                kind: .desktop,
                name: "DeskFuse 虚拟桌面",
                requestedWidth: requestedWidth,
                requestedHeight: requestedHeight,
                scaleFactor: scaleFactor,
                onTerminated: { [weak self] in
                    guard let self else { return }
                    let alreadyStopped = self.stateLock.withLock { self.stopped }
                    guard !alreadyStopped else { return }
                    self.onFailure("虚拟显示器已被系统终止。", .virtualDisplayUnavailable)
                }
            )
        } catch let err as RemoteVirtualDisplayError {
            throw Self.mapVirtualDisplayError(err)
        }

        do {
            let scDisplay = try await waitForShareableDisplay(displayID: handle.displayID)
            let content = try await Self.fetchShareableContent()
            let displays = await MainActor.run { Self.buildDesktopDisplayInfos(from: content.displays) }
            let logical = CGSize(width: Double(scDisplay.width), height: Double(scDisplay.height))
            let scale = handle.scaleFactor
            let pixels = Self.computePixelSize(logicalSize: logical, scaleFactor: scale, maxLongEdge: quality.maxLongEdge)
            let bounds = CGDisplayBounds(handle.displayID)

            stateLock.withLock {
                currentDisplayID = handle.displayID
                isVirtualDisplay = true
                showsMenuBar = true
                hasMenuBar = true
                currentSourceRect = CGRect(origin: .zero, size: logical)
                currentQuartzBounds = bounds
                currentTitle = handle.name
                currentLogicalSize = logical
                currentPixelSize = pixels
                currentScaleFactor = scale
            }

            let filter = SCContentFilter(display: scDisplay, excludingWindows: [])
            let config = makeStreamConfiguration(pixelSize: pixels, sourceRect: .zero)
            try await installAndStartStream(filter: filter, config: config)

            onTargetChanged(.desktop(displayID: handle.displayID, quartzBounds: bounds))
            emitSurface(availableDisplays: displays, availableWindows: nil)
            startWatcher()
        } catch {
            await MainActor.run {
                RemoteVirtualDisplayManager.shared.destroyDisplay(sessionID: sessionID)
            }
            throw error
        }
    }

    public func switchDisplay(_ displayID: UInt32) async throws {
        guard kind == .desktop else { return }
        await beginConfiguration()
        defer { endConfiguration() }
        guard !stateLock.withLock({ stopped }) else { return }
        try Self.checkAccess()
        await restorePhysicalDisplayModeIfNeeded()
        let content = try await Self.fetchShareableContent()
        let displays = await MainActor.run { Self.buildDesktopDisplayInfos(from: content.displays) }
        guard let scDisplay = content.displays.first(where: { $0.displayID == displayID }) else {
            throw RemoteHostCaptureError.displayUnavailable
        }

        let previousWasVirtual = stateLock.withLock { isVirtualDisplay }
        let previousDisplayID = stateLock.withLock { currentDisplayID }
        let info = displays.first(where: { $0.displayID == scDisplay.displayID })
        let scale = info?.scaleFactor ?? 2.0
        let logical = CGSize(width: Double(scDisplay.width), height: Double(scDisplay.height))
        let preset = stateLock.withLock { quality }
        let pixels = Self.computePixelSize(logicalSize: logical, scaleFactor: scale, maxLongEdge: preset.maxLongEdge)
        let bounds = CGDisplayBounds(scDisplay.displayID)
        let nextIsVirtual = info?.isVirtual ?? false

        stateLock.withLock {
            currentDisplayID = scDisplay.displayID
            isVirtualDisplay = nextIsVirtual
            showsMenuBar = true
            hasMenuBar = true
            currentSourceRect = CGRect(origin: .zero, size: logical)
            currentQuartzBounds = bounds
            currentTitle = info?.name ?? "显示器"
            currentLogicalSize = logical
            currentPixelSize = pixels
            currentScaleFactor = scale
        }

        let filter = SCContentFilter(display: scDisplay, excludingWindows: [])
        let config = makeStreamConfiguration(pixelSize: pixels, sourceRect: .zero)
        if let active = stateLock.withLock({ stream }) {
            try await active.updateContentFilter(filter)
            try await active.updateConfiguration(config)
            encoder.requestKeyFrame()
        } else {
            try await installAndStartStream(filter: filter, config: config)
        }

        if previousWasVirtual, previousDisplayID != scDisplay.displayID {
            await MainActor.run {
                RemoteVirtualDisplayManager.shared.destroyDisplay(sessionID: sessionID)
            }
        }

        let updatedDisplays = await MainActor.run { Self.buildDesktopDisplayInfos(from: content.displays) }
        onTargetChanged(.desktop(displayID: scDisplay.displayID, quartzBounds: bounds))
        emitSurface(availableDisplays: updatedDisplays, availableWindows: nil)
    }

    // MARK: - Remote Application (Dedicated Per-App Virtual Display)

    public func startApplication(
        pid: Int32,
        bundleIdentifier: String?,
        appName: String,
        clientMaxWidth: Int,
        clientMaxHeight: Int,
        scaleFactor: Double,
        showsMenuBar: Bool
    ) async throws {
        try Self.checkAccess()

        // Measure the app's original window size on the host Mac BEFORE creating/migrating onto
        // the virtual display so the remote app opens matching its original size (or proportionally
        // upscaled with HiDPI if the original window is very small).
        var originalSize = await MainActor.run { RemoteAppVirtualSpaceCoordinator.primaryWindowSize(for: pid) }
        if originalSize == nil {
            // 把原来迁移后的 3.5 秒等待也用于测量。先拿到冷启动窗口的原始大小，
            // 避免它刚出现就被临时虚拟屏强制压成 1040 × 700。
            let deadline = ContinuousClock.now.advanced(by: .seconds(6))
            while ContinuousClock.now < deadline {
                try Task.checkCancellation()
                guard !stateLock.withLock({ stopped }) else { throw CancellationError() }
                try await Task.sleep(for: .milliseconds(120))
                if let measured = await MainActor.run(body: { RemoteAppVirtualSpaceCoordinator.primaryWindowSize(for: pid) }) {
                    originalSize = measured
                    break
                }
            }
        }

        let clientSize = CGSize(width: Double(clientMaxWidth), height: Double(clientMaxHeight))
        let targetLayout = RemoteWindowSizing.applicationTargetLayout(
            originalWindowSize: originalSize,
            clientVisibleSize: clientSize,
            clientScaleFactor: scaleFactor
        )

        // Pre-add standard macOS menu bar allowance when cropping the top menu bar so visibleFrame
        // matches targetLayout.logicalSize 1:1 once online.
        let estimatedTopInset = showsMenuBar ? 0 : 28
        var handle: RemoteVirtualDisplayHandle
        do {
            handle = try await RemoteVirtualDisplayManager.shared.createDisplay(
                sessionID: sessionID,
                kind: .application,
                name: "DeskFuse · \(appName)",
                requestedWidth: Int(targetLayout.logicalSize.width.rounded()),
                requestedHeight: Int(targetLayout.logicalSize.height.rounded()) + estimatedTopInset,
                scaleFactor: targetLayout.virtualDisplayScale,
                onTerminated: { [weak self] in
                    guard let self else { return }
                    let alreadyStopped = self.stateLock.withLock { self.stopped }
                    guard !alreadyStopped else { return }
                    self.onFailure("应用专属虚拟显示器已被系统终止，请重新打开或改用远程桌面。", .virtualDisplayUnavailable)
                }
            )
        } catch let err as RemoteVirtualDisplayError {
            throw Self.mapVirtualDisplayError(err)
        }

        do {
            // Reconcile exact menu bar inset on this macOS version (0pt when Separate Spaces is off,
            // ~24–38pt when on) so visibleQuartzFrame matches targetLayout.logicalSize pixel-exact.
            if !showsMenuBar {
                let measuredRegion = await MainActor.run {
                    RemoteVirtualDisplayManager.shared.captureRegion(for: handle.displayID, showsMenuBar: false)
                }
                let actualInset = max(0, Int((CGDisplayBounds(handle.displayID).height - measuredRegion.visibleQuartzFrame.height).rounded()))
                let exactDisplayH = Int(targetLayout.logicalSize.height.rounded()) + actualInset
                if abs(handle.logicalHeight - exactDisplayH) >= 2 {
                    if let adjusted = try? await RemoteVirtualDisplayManager.shared.resizeDisplay(
                        sessionID: sessionID,
                        requestedWidth: Int(targetLayout.logicalSize.width.rounded()),
                        requestedHeight: exactDisplayH,
                        scaleFactor: targetLayout.virtualDisplayScale
                    ) {
                        handle = adjusted
                    }
                }
            }

            let scDisplay = try await waitForShareableDisplay(displayID: handle.displayID)

            let (region, initialSnap) = await MainActor.run { () -> (RemoteVirtualCaptureRegion, RemoteAppVirtualSpaceCoordinator.ReconcileSnapshot) in
                let region = RemoteVirtualDisplayManager.shared.captureRegion(
                    for: handle.displayID,
                    showsMenuBar: showsMenuBar
                )
                let coordinator = RemoteAppVirtualSpaceCoordinator(
                    pid: pid,
                    appName: appName,
                    bundleIdentifier: bundleIdentifier,
                    displayID: handle.displayID
                )
                self.appCoordinator = coordinator
                let snap = coordinator.migrateAndFitInitialWindows(visibleQuartzFrame: region.visibleQuartzFrame)
                return (region, snap)
            }

            // If the app was freshly launched and still spawning its first window, give it a brief moment
            // to appear and migrate it into the virtual display before sending initial surface metadata.
            var resolvedSnap = initialSnap
            if originalSize != nil && resolvedSnap.visibleWindowCount == 0 {
                let deadline = ContinuousClock.now.advanced(by: .seconds(3.5))
                while ContinuousClock.now < deadline {
                    try Task.checkCancellation()
                    try await Task.sleep(for: .milliseconds(160))
                    let polled = await MainActor.run { () -> RemoteAppVirtualSpaceCoordinator.ReconcileSnapshot? in
                        guard let coordinator = self.appCoordinator else { return nil }
                        return coordinator.migrateAndFitInitialWindows(visibleQuartzFrame: region.visibleQuartzFrame)
                    }
                    if let polled, polled.visibleWindowCount > 0 || polled.isProcessTerminated {
                        resolvedSnap = polled
                        break
                    }
                }
            }

            var activeRegion = region
            if let expanded = RemoteVirtualDisplayLayout.expandedLogicalSizeIfWindowOverflowed(
                visibleSize: activeRegion.visibleQuartzFrame.size,
                actualWindowSize: resolvedSnap.pinnedPrimaryFrame?.size
            ) {
                let actualInset = showsMenuBar
                    ? 0
                    : max(0, Int((CGDisplayBounds(handle.displayID).height - activeRegion.visibleQuartzFrame.height).rounded()))
                if let adjusted = try? await RemoteVirtualDisplayManager.shared.resizeDisplay(
                    sessionID: sessionID,
                    requestedWidth: Int(expanded.width),
                    requestedHeight: Int(expanded.height) + actualInset,
                    scaleFactor: handle.scaleFactor
                ) {
                    handle = adjusted
                    let (expandedRegion, expandedSnap) = await MainActor.run { () -> (RemoteVirtualCaptureRegion, RemoteAppVirtualSpaceCoordinator.ReconcileSnapshot) in
                        let reg = RemoteVirtualDisplayManager.shared.captureRegion(
                            for: adjusted.displayID,
                            showsMenuBar: showsMenuBar
                        )
                        self.appCoordinator?.refitAfterDisplayResize(visibleQuartzFrame: reg.visibleQuartzFrame)
                        let snap = self.appCoordinator?.reconcileWindows(
                            displayBounds: CGDisplayBounds(adjusted.displayID),
                            visibleQuartzFrame: reg.visibleQuartzFrame
                        ) ?? resolvedSnap
                        return (reg, snap)
                    }
                    activeRegion = expandedRegion
                    resolvedSnap = expandedSnap
                }
            }

            if !showsMenuBar {
                activeRegion = activeRegion.fittedToApplication(resolvedSnap.applicationFrame)
            }
            let logical = activeRegion.sourceRect.size
            let preset = stateLock.withLock { quality }
            let pixels = Self.computePixelSize(
                logicalSize: logical,
                scaleFactor: handle.scaleFactor,
                maxLongEdge: preset.maxLongEdge
            )

            stateLock.withLock {
                currentDisplayID = handle.displayID
                isVirtualDisplay = true
                self.showsMenuBar = showsMenuBar
                hasMenuBar = activeRegion.hasMenuBar
                currentSourceRect = activeRegion.sourceRect
                currentQuartzBounds = activeRegion.quartzBounds
                currentAppPID = pid
                currentAppBundleID = bundleIdentifier
                currentAppName = appName
                currentWindowID = resolvedSnap.primaryWindowID
                currentTitle = resolvedSnap.primaryTitle
                currentLogicalSize = logical
                currentPixelSize = pixels
                currentScaleFactor = handle.scaleFactor
                currentApplicationState = resolvedSnap.visibleWindowCount == 0 ? .emptyWindows : .active
                lastAvailableWindows = resolvedSnap.availableWindows
                lastPinnedPrimaryFrame = resolvedSnap.pinnedPrimaryFrame
                lastApplicationFrame = resolvedSnap.applicationFrame
                pendingAppClientSize = originalSize == nil || resolvedSnap.pinnedPrimaryFrame == nil ? clientSize : nil
                emptyWindowsSince = resolvedSnap.visibleWindowCount == 0 ? ContinuousClock.now : nil
            }

            let filter = SCContentFilter(display: scDisplay, excludingWindows: [])
            let config = makeStreamConfiguration(
                pixelSize: pixels,
                sourceRect: activeRegion.sourceRect
            )
            try await installAndStartStream(filter: filter, config: config)

            onTargetChanged(.application(
                pid: pid,
                bundleIdentifier: bundleIdentifier,
                appName: appName,
                displayID: handle.displayID,
                quartzBounds: activeRegion.quartzBounds
            ))
            emitSurface(availableDisplays: nil, availableWindows: resolvedSnap.availableWindows)
            startWatcher()
        } catch {
            await MainActor.run {
                self.appCoordinator?.restoreWindowsToPhysicalDisplays()
                self.appCoordinator = nil
                RemoteVirtualDisplayManager.shared.destroyDisplay(sessionID: sessionID)
            }
            throw error
        }
    }

    // MARK: - Runtime Controls (Virtual Resize, Menu Bar Crop, Pause, Focus)

    // SCStream 的重配会挂起。让切档、调整窗口、菜单栏和巡检按顺序读取并应用最新配置，
    // 防止自动升档带着旧采集区域覆盖刚刚校正的画面。等待期间不持有 stateLock。
    private func beginConfiguration() async {
        await withCheckedContinuation { continuation in
            let ready = stateLock.withLock {
                if configuring {
                    configurationWaiters.append(continuation)
                    return false
                }
                configuring = true
                return true
            }
            if ready { continuation.resume() }
        }
    }

    private func endConfiguration() {
        let next = stateLock.withLock { () -> CheckedContinuation<Void, Never>? in
            guard configurationWaiters.isEmpty else { return configurationWaiters.removeFirst() }
            configuring = false
            return nil
        }
        next?.resume()
    }

    @MainActor
    private func refitWindows(on displayID: UInt32, showsMenuBar: Bool) -> (RemoteVirtualCaptureRegion, CGRect?) {
        let region = RemoteVirtualDisplayManager.shared.captureRegion(for: displayID, showsMenuBar: showsMenuBar)
        guard kind == .application, let appCoordinator else { return (region, nil) }
        appCoordinator.refitAfterDisplayResize(visibleQuartzFrame: region.visibleQuartzFrame)
        let snap = appCoordinator.snapshot(visibleQuartzFrame: region.visibleQuartzFrame)
        return (showsMenuBar ? region : region.fittedToApplication(snap.applicationFrame), snap.pinnedPrimaryFrame)
    }

    public func resizeVirtualDisplay(width: Int, height: Int, scaleFactor: Double) async {
        await beginConfiguration()
        defer { endConfiguration() }
        // 显式调整优先于尚未到达的首次测量。
        stateLock.withLock { pendingAppClientSize = nil }
        await applyDisplaySize(width: width, height: height, scaleFactor: scaleFactor)
    }

    private func applyDisplaySize(width: Int, height: Int, scaleFactor: Double) async {
        let (isVirtual, isStopped, showBar, displayID) = stateLock.withLock {
            (isVirtualDisplay, stopped, showsMenuBar, currentDisplayID)
        }
        guard !isStopped else { return }
        if !isVirtual {
            guard kind == .desktop, let displayID else { return }
            await resizePhysicalDesktopDisplay(
                displayID: displayID,
                width: width,
                height: height,
                scaleFactor: scaleFactor
            )
            return
        }
        guard width > 0, height > 0 else { return }

        // When cropping the remote menu bar in application mode, add the display's menu bar inset
        // so the resulting visibleFrame matches the client window's exact content height.
        var targetDisplayHeight = height
        if kind == .application, !showBar, let displayID {
            let currentRegion = await MainActor.run {
                RemoteVirtualDisplayManager.shared.captureRegion(for: displayID, showsMenuBar: false)
            }
            let inset = max(0, Int((CGDisplayBounds(displayID).height - currentRegion.visibleQuartzFrame.height).rounded()))
            targetDisplayHeight = height + inset
        }

        guard let updated = try? await RemoteVirtualDisplayManager.shared.resizeDisplay(
            sessionID: sessionID,
            requestedWidth: width,
            requestedHeight: targetDisplayHeight,
            scaleFactor: scaleFactor
        ) else {
            return
        }

        var resolvedHandle = updated
        var (region, updatedPinned) = await refitWindows(on: updated.displayID, showsMenuBar: showBar)

        if kind == .application,
           let expanded = RemoteVirtualDisplayLayout.expandedLogicalSizeIfWindowOverflowed(
               visibleSize: region.visibleQuartzFrame.size,
               actualWindowSize: updatedPinned?.size
           ) {
            let inset = showBar
                ? 0
                : max(0, Int((CGDisplayBounds(resolvedHandle.displayID).height - region.visibleQuartzFrame.height).rounded()))
            if let adjusted = try? await RemoteVirtualDisplayManager.shared.resizeDisplay(
                sessionID: sessionID,
                requestedWidth: Int(expanded.width),
                requestedHeight: Int(expanded.height) + inset,
                scaleFactor: resolvedHandle.scaleFactor
            ) {
                resolvedHandle = adjusted
                (region, updatedPinned) = await refitWindows(on: adjusted.displayID, showsMenuBar: showBar)
            }
        }

        stateLock.withLock { needsApplicationLayoutCheck = true }
        guard await applyVirtualRegion(
            region,
            displayID: resolvedHandle.displayID,
            showsMenuBar: showBar,
            scaleFactor: resolvedHandle.scaleFactor
        ) else { return }
        stateLock.withLock {
            lastPinnedPrimaryFrame = updatedPinned
            pendingAppClientSize = nil
        }
        emitSurface(availableDisplays: nil, availableWindows: nil)
    }

    /// Dynamically matches a physical desktop display's CoreGraphics mode to the viewer's
    /// target logical size & HiDPI preference (using `.forSession` so macOS automatically
    /// restores the original mode on stop/disconnect/exit). Passing `width <= 0 || height <= 0`
    /// restores the original display mode immediately.
    private func resizePhysicalDesktopDisplay(
        displayID: CGDirectDisplayID,
        width: Int,
        height: Int,
        scaleFactor: Double
    ) async {
        let didChange: Bool
        if width <= 0 || height <= 0 {
            didChange = await restorePhysicalDisplayModeIfNeeded()
        } else {
            didChange = await applyBestPhysicalDisplayMode(
                displayID: displayID,
                targetLogicalSize: CGSize(width: width, height: height),
                preferHiDPI: scaleFactor >= 1.5
            )
        }
        guard didChange else { return }
        await refreshPhysicalDesktopCaptureGeometry(displayID: displayID)
    }

    private func applyBestPhysicalDisplayMode(
        displayID: CGDirectDisplayID,
        targetLogicalSize: CGSize,
        preferHiDPI: Bool
    ) async -> Bool {
        let options = [kCGDisplayShowDuplicateLowResolutionModes: kCFBooleanTrue] as CFDictionary
        guard let rawModes = CGDisplayCopyAllDisplayModes(displayID, options) as? [CGDisplayMode],
              !rawModes.isEmpty else {
            return false
        }
        let usableModes = rawModes.filter { $0.isUsableForDesktopGUI() }
        let candidates = usableModes.enumerated().map { idx, mode in
            RemoteDisplayModeCandidate(
                index: idx,
                logicalWidth: mode.width,
                logicalHeight: mode.height,
                pixelWidth: mode.pixelWidth,
                pixelHeight: mode.pixelHeight,
                refreshRate: mode.refreshRate
            )
        }
        guard let picked = RemoteDisplayModeMatcher.bestMode(
            from: candidates,
            targetLogicalSize: targetLogicalSize,
            preferHiDPI: preferHiDPI
        ) else {
            return false
        }
        let chosenMode = usableModes[picked.index]
        let currentMode = CGDisplayCopyDisplayMode(displayID)
        if let currentMode,
           currentMode.width == chosenMode.width,
           currentMode.height == chosenMode.height,
           currentMode.pixelWidth == chosenMode.pixelWidth,
           currentMode.pixelHeight == chosenMode.pixelHeight {
            return false
        }

        stateLock.withLock {
            if originalPhysicalMode == nil, let currentMode {
                originalPhysicalMode = (displayID, currentMode)
            }
        }

        let applied = applyDisplayMode(chosenMode, to: displayID)
        guard applied else { return false }
        await waitForPhysicalDisplayBounds(
            displayID: displayID,
            expectedWidth: CGFloat(chosenMode.width),
            expectedHeight: CGFloat(chosenMode.height)
        )
        return true
    }

    @discardableResult
    private func restorePhysicalDisplayModeIfNeeded() async -> Bool {
        let saved = stateLock.withLock { () -> (displayID: CGDirectDisplayID, mode: CGDisplayMode)? in
            let current = originalPhysicalMode
            originalPhysicalMode = nil
            return current
        }
        guard let saved else { return false }
        let applied = applyDisplayMode(saved.mode, to: saved.displayID)
        guard applied else { return false }
        await waitForPhysicalDisplayBounds(
            displayID: saved.displayID,
            expectedWidth: CGFloat(saved.mode.width),
            expectedHeight: CGFloat(saved.mode.height)
        )
        return true
    }

    private func applyDisplayMode(_ mode: CGDisplayMode, to displayID: CGDirectDisplayID) -> Bool {
        var config: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&config) == .success, let config else { return false }
        guard CGConfigureDisplayWithDisplayMode(config, displayID, mode, nil) == .success else {
            CGCancelDisplayConfiguration(config)
            return false
        }
        return CGCompleteDisplayConfiguration(config, .forSession) == .success
    }

    private func waitForPhysicalDisplayBounds(
        displayID: CGDirectDisplayID,
        expectedWidth: CGFloat,
        expectedHeight: CGFloat
    ) async {
        let deadline = ContinuousClock.now.advanced(by: .milliseconds(500))
        while ContinuousClock.now < deadline {
            let bounds = CGDisplayBounds(displayID)
            if abs(bounds.width - expectedWidth) <= 2, abs(bounds.height - expectedHeight) <= 2 {
                return
            }
            try? await Task.sleep(for: .milliseconds(35))
        }
    }

    private func refreshPhysicalDesktopCaptureGeometry(displayID: CGDirectDisplayID) async {
        let bounds = CGDisplayBounds(displayID)
        guard bounds.width >= 2, bounds.height >= 2 else { return }
        let mode = CGDisplayCopyDisplayMode(displayID)
        let scale = mode.map { max(1.0, Double($0.pixelWidth) / max(1.0, Double($0.width))) } ?? 2.0
        let logical = bounds.size
        let preset = stateLock.withLock { quality }
        let pixels = Self.computePixelSize(
            logicalSize: logical,
            scaleFactor: scale,
            maxLongEdge: preset.maxLongEdge
        )

        let isStopped = stateLock.withLock { () -> Bool in
            guard !stopped else { return true }
            currentSourceRect = CGRect(origin: .zero, size: logical)
            currentQuartzBounds = bounds
            currentLogicalSize = logical
            currentPixelSize = pixels
            currentScaleFactor = scale
            return false
        }
        guard !isStopped else { return }

        let config = makeStreamConfiguration(pixelSize: pixels, sourceRect: .zero)
        if let active = stateLock.withLock({ stream }) {
            try? await active.updateConfiguration(config)
            encoder.requestKeyFrame()
        }
        onTargetChanged(.desktop(displayID: displayID, quartzBounds: bounds))
        emitSurface(availableDisplays: nil, availableWindows: nil)
    }

    public func setMenuBarVisible(_ visible: Bool) async {
        await beginConfiguration()
        defer { endConfiguration() }
        guard kind == .application, let displayID = activeDisplayID else { return }
        let region = await MainActor.run {
            let base = RemoteVirtualDisplayManager.shared.captureRegion(for: displayID, showsMenuBar: visible)
            guard !visible, let coordinator = self.appCoordinator else { return base }
            return base.fittedToApplication(coordinator.snapshot(visibleQuartzFrame: base.visibleQuartzFrame).applicationFrame)
        }
        if await applyVirtualRegion(region, displayID: displayID, showsMenuBar: visible) {
            emitSurface(availableDisplays: nil, availableWindows: nil)
        }
    }

    /// 采集配置成功后才切换输入映射，并以同一矩形上报窗口逻辑尺寸。
    private func applyVirtualRegion(
        _ region: RemoteVirtualCaptureRegion,
        displayID: UInt32,
        showsMenuBar visible: Bool,
        scaleFactor: Double? = nil
    ) async -> Bool {
        let (active, scale, preset) = stateLock.withLock {
            (stream, scaleFactor ?? currentScaleFactor, quality)
        }
        guard let active else { return false }
        let logical = region.sourceRect.size
        let pixels = Self.computePixelSize(
            logicalSize: logical,
            scaleFactor: scale,
            maxLongEdge: preset.maxLongEdge
        )
        let config = makeStreamConfiguration(pixelSize: pixels, sourceRect: kind == .application ? region.sourceRect : .zero)
        do {
            try await active.updateConfiguration(config)
        } catch {
            return false
        }

        let target: RemoteCaptureTargetInfo? = stateLock.withLock {
            guard !stopped, stream === active, currentDisplayID == displayID else { return nil }
            showsMenuBar = visible
            lastTitlebarSampleAt = 0
            hasMenuBar = region.hasMenuBar
            currentSourceRect = region.sourceRect
            currentQuartzBounds = region.quartzBounds
            currentLogicalSize = logical
            currentPixelSize = pixels
            currentScaleFactor = scale
            if kind == .desktop { return .desktop(displayID: displayID, quartzBounds: region.quartzBounds) }
            guard let pid = currentAppPID else { return nil }
            return .application(
                pid: pid,
                bundleIdentifier: currentAppBundleID,
                appName: currentAppName ?? "应用",
                displayID: displayID,
                quartzBounds: region.quartzBounds
            )
        }

        guard let target else { return false }
        onTargetChanged(target)
        encoder.requestKeyFrame()
        return true
    }

    public func setPaused(_ paused: Bool) async {
        await beginConfiguration()
        defer { endConfiguration() }
        let changed = stateLock.withLock { () -> Bool in
            guard !stopped, streamPaused != paused else { return false }
            streamPaused = paused
            return true
        }
        guard changed else { return }

        let (pixels, sourceRect) = stateLock.withLock {
            (currentPixelSize, kind == .application ? currentSourceRect : .zero)
        }
        let config = makeStreamConfiguration(pixelSize: pixels, sourceRect: sourceRect)
        if let active = stateLock.withLock({ stream }) {
            try? await active.updateConfiguration(config)
        }
        if !paused {
            encoder.requestKeyFrame()
        }
    }

    public func focusAppWindow(_ windowID: UInt32) async {
        guard kind == .application else { return }
        let updatedPinned = await MainActor.run { () -> CGRect? in
            self.appCoordinator?.focusWindow(windowID: windowID)
            return self.appCoordinator?.currentPinnedFrame
        }
        stateLock.withLock {
            currentWindowID = windowID
            lastPinnedPrimaryFrame = updatedPinned
        }
        emitSurface(availableDisplays: nil, availableWindows: nil)
    }

    /// See `RemoteAppVirtualSpaceCoordinator.restoreDraggedPrimaryWindow()`.
    public func restoreDraggedPrimaryWindow() async -> Bool {
        guard kind == .application else { return false }
        return await MainActor.run { self.appCoordinator?.restoreDraggedPrimaryWindow() ?? false }
    }

    public func activateOrNewWindow() async {
        guard kind == .application else { return }
        let (displayID, showBar) = stateLock.withLock { (currentDisplayID, showsMenuBar) }
        guard let displayID else { return }
        await MainActor.run {
            let region = RemoteVirtualDisplayManager.shared.captureRegion(for: displayID, showsMenuBar: showBar)
            let coordinator = self.appCoordinator
            Task { @MainActor in
                await coordinator?.activateOrOpenNewWindow(visibleQuartzFrame: region.visibleQuartzFrame)
            }
        }
    }

    public func updateQuality(_ preset: RemoteQualityPreset) async {
        await beginConfiguration()
        defer { endConfiguration() }
        guard !stateLock.withLock({ stopped }) else { return }
        let (logical, scale, sourceRect, previousPixels, previousQuality) = stateLock.withLock {
            (currentLogicalSize, currentScaleFactor, kind == .application ? currentSourceRect : .zero, currentPixelSize, quality)
        }
        let pixels = Self.computePixelSize(logicalSize: logical, scaleFactor: scale, maxLongEdge: preset.maxLongEdge)
        // 小于档位上限的应用仅需更新编码码率，无需重新配置采集区域。
        if pixels != previousPixels || preset.targetFPS != previousQuality.targetFPS {
            let config = makeStreamConfiguration(pixelSize: pixels, sourceRect: sourceRect, quality: preset)
            if let active = stateLock.withLock({ stream }) {
                do { try await active.updateConfiguration(config) } catch { return }
            }
        }
        stateLock.withLock {
            quality = preset
            currentPixelSize = pixels
        }
        encoder.updateQuality(preset)
        emitSurface(availableDisplays: nil, availableWindows: nil)
    }

    public func requestKeyFrame() {
        encoder.requestKeyFrame()
    }

    public func resumeAfterReconnect(
        quality preset: RemoteQualityPreset,
        showsMenuBar visible: Bool? = nil,
        width: Int? = nil,
        height: Int? = nil,
        scaleFactor: Double? = nil
    ) async {
        await setPaused(false)
        await updateQuality(preset)
        if let visible, kind == .application {
            await setMenuBarVisible(visible)
        }
        if let width, let height, let scaleFactor {
            await resizeVirtualDisplay(width: width, height: height, scaleFactor: scaleFactor)
        }
        let target: RemoteCaptureTargetInfo? = stateLock.withLock {
            guard !stopped, let displayID = currentDisplayID else { return nil }
            let bounds = currentQuartzBounds.isEmpty ? CGDisplayBounds(displayID) : currentQuartzBounds
            if kind == .application, let pid = currentAppPID {
                return .application(
                    pid: pid,
                    bundleIdentifier: currentAppBundleID,
                    appName: currentAppName ?? "应用",
                    displayID: displayID,
                    quartzBounds: bounds
                )
            }
            return .desktop(displayID: displayID, quartzBounds: bounds)
        }
        if let target {
            onTargetChanged(target)
        }
        encoder.requestKeyFrame()
        emitSurface(availableDisplays: nil, availableWindows: nil)
    }

    public func stop(restoreWindows: Bool = true) async {
        let (activeStream, watcher, hadVirtual) = stateLock.withLock { () -> (SCStream?, Task<Void, Never>?, Bool) in
            stopped = true
            let s = stream; stream = nil
            output = nil
            let w = watcherTask; watcherTask = nil
            return (s, w, isVirtualDisplay)
        }
        watcher?.cancel()
        if let activeStream {
            try? await activeStream.stopCapture()
        }
        encoder.invalidate()
        await restorePhysicalDisplayModeIfNeeded()

        let restorer = await MainActor.run { () -> RemoteAppVirtualSpaceCoordinator? in
            let coordinator = self.appCoordinator
            if restoreWindows {
                coordinator?.restoreWindowsToPhysicalDisplays()
            }
            self.appCoordinator = nil
            if hadVirtual {
                RemoteVirtualDisplayManager.shared.destroyDisplay(sessionID: self.sessionID)
            }
            return restoreWindows ? coordinator : nil
        }
        // Display removal and the app's display-change handling settle asynchronously; re-assert
        // the original frames so the app comes back at its pre-session size.
        if let restorer {
            for delay in [250, 900] {
                try? await Task.sleep(for: .milliseconds(delay))
                await MainActor.run { restorer.reassertRestoredFrames() }
            }
        }
    }

    /// Current target application PID for cross-app activation monitoring.
    public var applicationPID: Int32? {
        stateLock.withLock { currentAppPID }
    }

    /// Current virtual display ID (if virtual).
    public var activeDisplayID: UInt32? {
        stateLock.withLock { currentDisplayID }
    }

    // MARK: - Stream Internals

    private func makeStreamConfiguration(
        pixelSize: CGSize,
        sourceRect: CGRect,
        quality presetOverride: RemoteQualityPreset? = nil
    ) -> SCStreamConfiguration {
        let (preset, paused) = stateLock.withLock { (presetOverride ?? quality, streamPaused) }
        let fps = paused ? 1 : max(1, preset.targetFPS)
        let config = SCStreamConfiguration()
        config.width = max(2, Int(pixelSize.width) & ~1)
        config.height = max(2, Int(pixelSize.height) & ~1)
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(fps))
        config.queueDepth = 3
        // Always hide the remote pointer from captured video so the viewer operates with its
        // own zero-latency local cursor (shape synced via `.cursor` control packets).
        config.showsCursor = false
        config.scalesToFit = true
        if sourceRect.width >= 2 && sourceRect.height >= 2 {
            config.sourceRect = sourceRect
        }
        return config
    }

    private func installAndStartStream(filter: SCContentFilter, config: SCStreamConfiguration) async throws {
        let delegate = StreamOutput(
            onSample: { [weak self] sampleBuffer in
                self?.handleSample(sampleBuffer)
            },
            onStop: { [weak self] error in
                guard let self else { return }
                let wasStopped = self.stateLock.withLock { self.stopped }
                guard !wasStopped else { return }
                let mapped = Self.mapError(error)
                self.onFailure(mapped.localizedDescription, mapped.failureCode)
            }
        )
        let newStream = SCStream(filter: filter, configuration: config, delegate: delegate)
        do {
            try newStream.addStreamOutput(delegate, type: .screen, sampleHandlerQueue: sampleQueue)
            try await newStream.startCapture()
        } catch {
            throw Self.mapError(error)
        }
        stateLock.withLock {
            stream = newStream
            output = delegate
        }
    }

    private func handleSample(_ sampleBuffer: CMSampleBuffer) {
        let (isStopped, isPaused) = stateLock.withLock { (stopped, streamPaused) }
        guard !isStopped, !isPaused else { return }
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false)
                as? [[SCStreamFrameInfo: Any]],
              let rawStatus = attachments.first?[.status] as? Int,
              let status = SCFrameStatus(rawValue: rawStatus),
              status == .complete,
              let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else {
            return
        }

        let logicalSize = stateLock.withLock { currentLogicalSize }
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        encoder.encode(pixelBuffer: pixelBuffer, presentationTime: pts, logicalSize: logicalSize)

        if kind == .application {
            let now = CFAbsoluteTimeGetCurrent()
            let shouldSample = stateLock.withLock { () -> Bool in
                // 首帧可能早于 startCapture 返回。此时不提前发送分辨率协商需要的画面信息。
                guard stream != nil, !showsMenuBar, now - lastTitlebarSampleAt >= 1.25 else { return false }
                lastTitlebarSampleAt = now
                return true
            }
            if shouldSample, let pixels = RemoteTitlebarSampler.cornerRadiusPixels(buffer: pixelBuffer) {
                // 编码档位可能已把采集画面缩小，用实际采集宽度换算回远端逻辑点。
                let points = (pixels * Double(logicalSize.width) / Double(CVPixelBufferGetWidth(pixelBuffer))).rounded()
                let changed = stateLock.withLock { () -> Bool in
                    guard lastCornerRadius != points else { return false }
                    lastCornerRadius = points
                    return true
                }
                if changed { emitSurface(availableDisplays: nil, availableWindows: nil) }
            }
            if shouldSample, let tint = RemoteTitlebarSampler.sample(buffer: pixelBuffer) {
                let changed = stateLock.withLock { () -> Bool in
                    if let prev = lastTitlebarTint,
                       abs(prev.r - tint.r) < 0.03,
                       abs(prev.g - tint.g) < 0.03,
                       abs(prev.b - tint.b) < 0.03 {
                        return false
                    }
                    lastTitlebarTint = tint
                    return true
                }
                if changed {
                    emitSurface(availableDisplays: nil, availableWindows: nil)
                }
            }
        }
    }

    private func startWatcher() {
        let existing = stateLock.withLock { watcherTask }
        existing?.cancel()
        let task = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(350)) } catch { return }
                guard let self else { return }
                if self.stateLock.withLock({ self.stopped }) { return }
                await self.pollTargetState()
            }
        }
        stateLock.withLock { watcherTask = task }
    }

    private func pollTargetState() async {
        do {
            try Self.checkAccess()
        } catch let captureError as RemoteHostCaptureError {
            onFailure(captureError.localizedDescription, captureError.failureCode)
            await stop()
            return
        } catch {
            onFailure(error.localizedDescription, .generic)
            await stop()
            return
        }

        if kind == .application {
            await pollApplicationVirtualSpace()
        }
    }

    private func pollApplicationVirtualSpace() async {
        await beginConfiguration()
        defer { endConfiguration() }
        guard !stateLock.withLock({ stopped }) else { return }
        // 会话已显示空窗口时，稍后出现的首个主窗口仍应以迁移前的大小打开。
        let (clientSize, scale) = stateLock.withLock { (pendingAppClientSize, currentScaleFactor) }
        if let clientSize, let original = await MainActor.run(body: { self.appCoordinator?.initialPrimarySize }) {
            let layout = RemoteWindowSizing.applicationTargetLayout(
                originalWindowSize: original, clientVisibleSize: clientSize, clientScaleFactor: scale
            )
            await applyDisplaySize(
                width: Int(layout.logicalSize.width), height: Int(layout.logicalSize.height),
                scaleFactor: layout.virtualDisplayScale
            )
        }
        let (displayID, pid, showBar, prevTitle, prevWindows, prevState, prevWindowID, prevPinnedFrame, prevFrame) = stateLock.withLock {
            (currentDisplayID, currentAppPID, showsMenuBar, currentTitle, lastAvailableWindows, currentApplicationState, currentWindowID, lastPinnedPrimaryFrame, lastApplicationFrame)
        }
        guard let displayID else { return }

        let displayBounds = CGDisplayBounds(displayID)
        guard !displayBounds.isEmpty else { return }

        // Fast background WindowServer precheck: avoid synchronous cross-process AX Mach IPC
        // on @MainActor whenever the target app is alive, all its windows stay inside this
        // virtual display, the primary window hasn't moved off its pinned frame, and the window
        // list & titles are unchanged.
        // 首次迁移和虚拟屏改尺寸后，等系统完成布局再核对一次实际窗口边界。
        if !stateLock.withLock({ needsApplicationLayoutCheck }),
           let pid, prevWindowID != nil, !prevWindows.isEmpty, prevState == .active {
            let quick = RemoteAppVirtualSpaceCoordinator.quickWindowCheck(
                pid: pid,
                displayBounds: displayBounds,
                expectedPrimaryID: prevWindowID,
                expectedPrimaryTitle: prevTitle,
                expectedPrimaryPinnedFrame: prevPinnedFrame,
                expectedApplicationFrame: prevFrame,
                expectedWindows: prevWindows
            )
            if quick == .steady {
                return
            }
        }

        let result = await MainActor.run { () -> (RemoteAppVirtualSpaceCoordinator.ReconcileSnapshot, RemoteVirtualCaptureRegion)? in
            guard let coordinator = self.appCoordinator else { return nil }
            let region = RemoteVirtualDisplayManager.shared.captureRegion(for: displayID, showsMenuBar: showBar)
            let snap = coordinator.reconcileWindows(
                displayBounds: displayBounds,
                visibleQuartzFrame: region.visibleQuartzFrame
            )
            return (snap, region)
        }
        guard let (snap, region) = result else { return }

        if snap.isProcessTerminated {
            onFailure(RemoteHostCaptureError.appExited.localizedDescription, .appExited)
            await stop(restoreWindows: false)
            return
        }

        let nextState: RemoteApplicationWindowState = stateLock.withLock {
            if snap.visibleWindowCount == 0 {
                let since = emptyWindowsSince ?? ContinuousClock.now
                emptyWindowsSince = since
                if ContinuousClock.now - since >= .milliseconds(1500) {
                    return .emptyWindows
                }
                return currentApplicationState
            } else {
                emptyWindowsSince = nil
                return .active
            }
        }

        let changed = snap.primaryTitle != prevTitle
            || snap.availableWindows != prevWindows
            || nextState != prevState
            || snap.primaryWindowID != prevWindowID

        let fitted = region.fittedToApplication(snap.applicationFrame)
        let regionChanged = !showBar && snap.visibleWindowCount > 0 && stateLock.withLock {
            fitted.quartzBounds != currentQuartzBounds || fitted.sourceRect != currentSourceRect
        }
        if regionChanged {
            // 失败时保留旧快照，下一轮仍能检测到差异并重试。
            guard await applyVirtualRegion(fitted, displayID: displayID, showsMenuBar: false) else { return }
        }
        stateLock.withLock {
            needsApplicationLayoutCheck = false
            lastApplicationFrame = snap.applicationFrame
            lastPinnedPrimaryFrame = snap.pinnedPrimaryFrame
            if changed {
                currentTitle = snap.primaryTitle
                currentWindowID = snap.primaryWindowID
                currentApplicationState = nextState
                lastAvailableWindows = snap.availableWindows
            }
        }
        if changed || regionChanged {
            emitSurface(availableDisplays: nil, availableWindows: snap.availableWindows)
        }
    }

    private func emitSurface(
        availableDisplays: [RemoteDisplayInfo]?,
        availableWindows: [RemoteAppWindowInfo]?
    ) {
        let meta = stateLock.withLock {
            RemoteSurfaceMetadata(
                sessionID: sessionID,
                kind: kind,
                title: currentTitle,
                appName: currentAppName,
                bundleIdentifier: currentAppBundleID,
                displayID: currentDisplayID,
                windowID: currentWindowID,
                logicalWidth: currentLogicalSize.width,
                logicalHeight: currentLogicalSize.height,
                pixelWidth: Int(currentPixelSize.width),
                pixelHeight: Int(currentPixelSize.height),
                scaleFactor: currentScaleFactor,
                titlebarTint: lastTitlebarTint,
                windowCornerRadius: kind == .application ? lastCornerRadius : nil,
                availableWindows: availableWindows ?? (kind == .application ? lastAvailableWindows : nil),
                availableDisplays: availableDisplays,
                inputPermitted: AXIsProcessTrusted(),
                isVirtualDisplay: isVirtualDisplay,
                showsMenuBar: showsMenuBar,
                hasMenuBar: hasMenuBar,
                supports4K: true,
                applicationState: currentApplicationState
            )
        }
        onSurface(meta)
    }

    private func waitForShareableDisplay(displayID: UInt32) async throws -> SCDisplay {
        let deadline = ContinuousClock.now.advanced(by: .seconds(2.5))
        while ContinuousClock.now < deadline {
            try Task.checkCancellation()
            if let content = try? await Self.fetchShareableContent(),
               let match = content.displays.first(where: { $0.displayID == displayID }) {
                return match
            }
            try await Task.sleep(for: .milliseconds(80))
        }
        throw RemoteHostCaptureError.virtualDisplayUnavailable("虚拟显示器未在 ScreenCaptureKit 中就绪，请改用「远程桌面」连接物理显示器。")
    }

    // MARK: - Static Utilities

    /// Lists displays visible to Remote Desktop — explicitly hiding DeskFuse's per-app
    /// virtual displays so they never pollute the Remote Desktop display picker — and
    /// attaches a crisp JPEG screenshot preview thumbnail for each display.
    public static func listDisplays() async throws -> [RemoteDisplayInfo] {
        try checkAccess()
        let content = try await fetchShareableContent()
        let visibleDisplays = content.displays.filter { !RemoteVirtualDisplayManager.isApplicationDisplay($0.displayID) }
        let previews = await capturePreviewThumbnails(for: Array(visibleDisplays.prefix(16)))
        return await MainActor.run { buildDesktopDisplayInfos(from: visibleDisplays, previews: previews) }
    }

    private static func capturePreviewThumbnails(for displays: [SCDisplay]) async -> [UInt32: Data] {
        guard !displays.isEmpty else { return [:] }
        return await withTaskGroup(of: (UInt32, Data?).self, returning: [UInt32: Data].self) { group in
            for display in displays {
                group.addTask {
                    let jpeg = await capturePreviewJPEG(for: display)
                    return (display.displayID, jpeg)
                }
            }
            var result: [UInt32: Data] = [:]
            for await (id, jpeg) in group {
                if let jpeg {
                    result[id] = jpeg
                }
            }
            return result
        }
    }

    private static func capturePreviewJPEG(for display: SCDisplay) async -> Data? {
        let filter = SCContentFilter(display: display, excludingWindows: [])
        let config = SCStreamConfiguration()
        let thumb = computePixelSize(
            logicalSize: CGSize(width: Double(display.width), height: Double(display.height)),
            scaleFactor: 1.0,
            maxLongEdge: 960
        )
        config.width = Int(thumb.width)
        config.height = Int(thumb.height)
        config.showsCursor = false
        config.scalesToFit = true
        config.capturesAudio = false
        guard let cgImage = try? await SCScreenshotManager.captureImage(
            contentFilter: filter,
            configuration: config
        ) else {
            return nil
        }
        return encodePreviewJPEG(cgImage)
    }

    private static func encodePreviewJPEG(_ image: CGImage) -> Data? {
        let maxBytes = 256 * 1024
        for quality in [0.76, 0.58, 0.40] {
            let data = NSMutableData()
            guard let dest = CGImageDestinationCreateWithData(
                data,
                UTType.jpeg.identifier as CFString,
                1,
                nil
            ) else {
                return nil
            }
            let options: [CFString: Any] = [
                kCGImageDestinationLossyCompressionQuality: quality,
            ]
            CGImageDestinationAddImage(dest, image, options as CFDictionary)
            if CGImageDestinationFinalize(dest), data.length > 0, data.length <= maxBytes {
                return data as Data
            }
        }
        return nil
    }

    public static func checkAccess() throws {
        guard let state = CGSessionCopyCurrentDictionary() as? [String: Any],
              state[kCGSessionOnConsoleKey as String] as? Bool == true,
              state["CGSSessionScreenIsLocked"] as? Bool != true else {
            throw RemoteHostCaptureError.screenLocked
        }
        guard ScreenCaptureAccessState.isGranted else {
            throw RemoteHostCaptureError.permissionDenied
        }
    }

    private static func fetchShareableContent() async throws -> SCShareableContent {
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            ScreenCaptureAccessState.markLiveVerified(true)
            return content
        } catch {
            let mapped = mapError(error)
            if case .permissionDenied = mapped {
                ScreenCaptureAccessState.markLiveVerified(false)
            }
            throw mapped
        }
    }

    private static func mapVirtualDisplayError(_ err: RemoteVirtualDisplayError) -> RemoteHostCaptureError {
        switch err {
        case .concurrencyLimitReached:
            .concurrencyLimitReached(err.localizedDescription)
        case .apiUnavailable, .creationFailed, .displayNotFound, .resizeFailed:
            .virtualDisplayUnavailable(err.localizedDescription)
        }
    }

    private static func mapError(_ error: any Error) -> RemoteHostCaptureError {
        if let captureError = error as? RemoteHostCaptureError { return captureError }
        if let vdError = error as? RemoteVirtualDisplayError { return mapVirtualDisplayError(vdError) }
        let nsError = error as NSError
        if nsError.domain == "com.apple.ScreenCaptureKit.SCStreamErrorDomain" && nsError.code == -3801 {
            return .permissionDenied
        }
        return .streamFailed(error.localizedDescription)
    }

    @MainActor
    private static func buildDesktopDisplayInfos(
        from displays: [SCDisplay],
        previews: [UInt32: Data] = [:]
    ) -> [RemoteDisplayInfo] {
        let ownedVirtual = RemoteVirtualDisplayManager.shared.ownedVirtualDisplayIDs
        let mainID = CGMainDisplayID()
        let screensByID: [UInt32: NSScreen] = Dictionary(uniqueKeysWithValues: NSScreen.screens.compactMap { screen in
            guard let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { return nil }
            return (id.uint32Value, screen)
        })

        let filtered = displays.filter { !RemoteVirtualDisplayManager.isApplicationDisplay($0.displayID) }
        return filtered.prefix(16).enumerated().map { idx, display in
            let id = display.displayID
            let bounds = CGDisplayBounds(id)
            let screen = screensByID[id]
            let mode = CGDisplayCopyDisplayMode(id)
            let scale = Double(screen?.backingScaleFactor ?? (mode.map { Double($0.pixelWidth) / max(1, Double($0.width)) } ?? 2.0))
            let pixelW = mode?.pixelWidth ?? Int(Double(display.width) * scale)
            let pixelH = mode?.pixelHeight ?? Int(Double(display.height) * scale)
            let refresh = mode?.refreshRate ?? 60.0
            let isMain = id == mainID
            let isVirtual = ownedVirtual.contains(id)
            let rawName = screen?.localizedName.trimmingCharacters(in: .whitespacesAndNewlines)
            let name: String
            if let rawName, !rawName.isEmpty {
                name = rawName
            } else if isVirtual {
                name = "DeskFuse 虚拟桌面"
            } else {
                name = isMain ? "主显示器" : "显示器 \(idx + 1)"
            }
            return RemoteDisplayInfo(
                displayID: id,
                name: name,
                width: display.width,
                height: display.height,
                pixelWidth: pixelW,
                pixelHeight: pixelH,
                scaleFactor: max(1.0, scale),
                refreshHz: refresh > 1 ? refresh : 60.0,
                isMain: isMain,
                isVirtual: isVirtual,
                originX: bounds.origin.x,
                originY: bounds.origin.y,
                previewJPEG: previews[id]
            )
        }.sorted { lhs, rhs in
            if lhs.isVirtual != rhs.isVirtual { return !lhs.isVirtual }
            if lhs.isMain != rhs.isMain { return lhs.isMain }
            return lhs.displayID < rhs.displayID
        }
    }

    public static func computePixelSize(logicalSize: CGSize, scaleFactor: Double, maxLongEdge: Int) -> CGSize {
        let rawW = max(2.0, logicalSize.width * max(1.0, scaleFactor))
        let rawH = max(2.0, logicalSize.height * max(1.0, scaleFactor))
        let longEdge = max(rawW, rawH)
        let cap = Double(max(320, maxLongEdge))
        // Bound the decoded pixel count as well as the longest edge on tall or square displays.
        let pixelLimit = 3840.0 * 2160.0
        let edgeFactor = min(1.0, cap / longEdge)
        let areaFactor = sqrt(pixelLimit / (rawW * rawH))
        func even(_ length: Double) -> Int {
            let scaled = areaFactor < edgeFactor ? length * areaFactor : (length * edgeFactor).rounded()
            return max(2, Int(scaled) & ~1)
        }
        return CGSize(width: even(rawW), height: even(rawH))
    }
}
