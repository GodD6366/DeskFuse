import AppKit
@preconcurrency import ApplicationServices
import Carbon.HIToolbox
import CoreGraphics
import DeskFuseCore
import Foundation

/// Host-side coordinator for an application running inside its dedicated virtual display:
/// snapshots original physical-display window frames before migration, fits only the primary
/// window to `visibleQuartzFrame`, pulls escaped same-PID windows/popups back into the virtual
/// display without enlarging them, and restores windows cleanly back to physical displays on close.
@MainActor
public final class RemoteAppVirtualSpaceCoordinator {
    public struct ReconcileSnapshot: Sendable {
        public let isProcessTerminated: Bool
        public let primaryWindowID: UInt32?
        public let primaryTitle: String
        public let availableWindows: [RemoteAppWindowInfo]
        public let visibleWindowCount: Int
        public let pinnedPrimaryFrame: CGRect?
        /// 主窗口及同屏弹窗实际占用的 Quartz 区域。没有可靠主窗口时保留整屏。
        let applicationFrame: CGRect?
    }

    private let pid: pid_t
    private let appName: String
    private let bundleIdentifier: String?
    private let displayID: CGDirectDisplayID
    private var savedPhysicalFrames: [CGWindowID: CGRect] = [:]
    private var primaryWindowID: CGWindowID?
    /// 用户切换焦点到弹窗时，仍以最后贴合虚拟屏的标准窗口为准。
    private var fittedWindowID: CGWindowID?
    private var canRetryFit = false
    /// 启动较晚的主窗口也要在第一次调整前记录原尺寸。
    private(set) var initialPrimarySize: CGSize?
    /// Where the primary window was fitted. It must stay there: the capture region is fixed, so a
    /// window dragged off this frame shows up cut off with the host's wallpaper beside it.
    private var pinnedFrame: CGRect?
    /// Frames applied by the last restore, re-asserted after the virtual display is torn down.
    private var restorePlacements: [(element: AXUIElement, frame: CGRect)] = []

    public init(
        pid: pid_t,
        appName: String,
        bundleIdentifier: String?,
        displayID: CGDirectDisplayID
    ) {
        self.pid = pid
        self.appName = appName
        self.bundleIdentifier = bundleIdentifier
        self.displayID = displayID
    }

    /// Reads the live logical size of `pid`'s primary window on the host Mac BEFORE migration,
    /// so the dedicated virtual display and client window open matching the original window size.
    public static func primaryWindowSize(for pid: pid_t) -> CGSize? {
        if AXIsProcessTrusted() {
            let windows = axWindows(for: pid)
            var bestStandard: CGSize?
            var bestAny: CGSize?
            for win in windows {
                guard let frame = RemoteAXWindowLookup.frame(of: win),
                      frame.width >= 60, frame.height >= 48 else { continue }
                if isStandardWindow(win) {
                    if let cur = bestStandard {
                        if frame.width * frame.height > cur.width * cur.height { bestStandard = frame.size }
                    } else {
                        bestStandard = frame.size
                    }
                } else {
                    if let cur = bestAny {
                        if frame.width * frame.height > cur.width * cur.height { bestAny = frame.size }
                    } else {
                        bestAny = frame.size
                    }
                }
            }
            if let best = bestStandard ?? bestAny {
                return best
            }
        }
        return visibleCGWindows(for: pid).first?.bounds.size
    }

    /// Snapshots existing physical-display windows of `pid`, migrates all windows into
    /// `visibleQuartzFrame`, and fits the primary window to fill `visibleQuartzFrame`.
    @discardableResult
    public func migrateAndFitInitialWindows(visibleQuartzFrame: CGRect) -> ReconcileSnapshot {
        let ownedVirtualIDs = RemoteVirtualDisplayManager.shared.ownedVirtualDisplayIDs
        let axWindows = Self.axWindows(for: pid)
        var standardCandidates: [(element: AXUIElement, wid: CGWindowID?, frame: CGRect, area: CGFloat)] = []
        var auxCandidates: [(element: AXUIElement, wid: CGWindowID?, frame: CGRect)] = []

        for win in axWindows {
            if Self.isMinimized(win) {
                AXUIElementSetAttributeValue(win, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
            }
            let wid = RemoteAXWindowLookup.windowID(of: win)
            let frame = RemoteAXWindowLookup.frame(of: win) ?? .zero
            guard frame.width >= 40, frame.height >= 40 else { continue }

            // Record original physical-display position once so we can restore it cleanly on close.
            if let wid, savedPhysicalFrames[wid] == nil, !Self.isPointOnDisplays(CGPoint(x: frame.midX, y: frame.midY), displayIDs: ownedVirtualIDs) {
                savedPhysicalFrames[wid] = frame
            }

            if Self.isStandardWindow(win) {
                standardCandidates.append((win, wid, frame, frame.width * frame.height))
            } else {
                auxCandidates.append((win, wid, frame))
            }
        }

        standardCandidates.sort { $0.area > $1.area }
        if let primary = standardCandidates.first {
            primaryWindowID = primary.wid
            if initialPrimarySize == nil { initialPrimarySize = primary.frame.size }
            fitPrimaryWindow(primary.element, to: visibleQuartzFrame)
            for secondary in standardCandidates.dropFirst() {
                let target = RemoteVirtualDisplayLayout.clampedChildWindowFrame(secondary.frame, into: visibleQuartzFrame)
                Self.placeWindow(secondary.element, to: target)
            }
        } else if let firstAux = auxCandidates.first {
            primaryWindowID = firstAux.wid
            let target = RemoteVirtualDisplayLayout.clampedChildWindowFrame(firstAux.frame, into: visibleQuartzFrame)
            Self.placeWindow(firstAux.element, to: target)
            pin(firstAux.element)
        }

        for aux in auxCandidates {
            if let primaryWindowID, aux.wid == primaryWindowID { continue }
            let target = RemoteVirtualDisplayLayout.clampedChildWindowFrame(aux.frame, into: visibleQuartzFrame)
            Self.placeWindow(aux.element, to: target)
        }

        if let running = NSRunningApplication(processIdentifier: pid) {
            running.activate(options: [])
        }
        return snapshot(visibleQuartzFrame: visibleQuartzFrame)
    }

    /// Fits ONLY the primary window to the updated virtual display `visibleQuartzFrame`,
    /// clamping any secondary/popup windows inside the new bounds without enlarging them.
    public func refitAfterDisplayResize(visibleQuartzFrame: CGRect) {
        guard AXIsProcessTrusted() else { return }
        let axWindows = Self.axWindows(for: pid)
        var matchedPrimary = false

        for win in axWindows {
            let wid = RemoteAXWindowLookup.windowID(of: win)
            if let primaryWindowID, let wid, wid == primaryWindowID, Self.isStandardWindow(win) {
                fitPrimaryWindow(win, to: visibleQuartzFrame)
                matchedPrimary = true
            }
        }

        if !matchedPrimary {
            let standard = axWindows
                .filter { Self.isStandardWindow($0) }
                .compactMap { win -> (AXUIElement, CGWindowID?, CGFloat)? in
                    guard let frame = RemoteAXWindowLookup.frame(of: win), frame.width >= 60, frame.height >= 48 else { return nil }
                    return (win, RemoteAXWindowLookup.windowID(of: win), frame.width * frame.height)
                }
                .sorted { $0.2 > $1.2 }
            if let first = standard.first {
                primaryWindowID = first.1
                fitPrimaryWindow(first.0, to: visibleQuartzFrame)
            }
        }

        // Clamp auxiliary / secondary windows only if they now spill past the resized bounds.
        for win in axWindows {
            let wid = RemoteAXWindowLookup.windowID(of: win)
            if let primaryWindowID, let wid, wid == primaryWindowID { continue }
            guard let frame = RemoteAXWindowLookup.frame(of: win), frame.width >= 40, frame.height >= 40 else { continue }
            if !visibleQuartzFrame.contains(frame) {
                let clamped = RemoteVirtualDisplayLayout.clampedChildWindowFrame(frame, into: visibleQuartzFrame)
                Self.placeWindow(win, to: clamped)
            }
        }
    }

    public enum QuickWindowCheckResult: Sendable, Equatable {
        case steady
        case needsReconcile
    }

    public var currentPinnedFrame: CGRect? { pinnedFrame }

    /// Background-safe WindowServer precheck using `CGWindowListCopyWindowInfo` (no AX Mach IPC
    /// to target app's main thread). Returns `.steady` only when the process is alive, every
    /// visible window stays inside `displayBounds`, the primary window has not moved off its
    /// pinned frame, and window IDs/titles match the last snapshot.
    public nonisolated static func quickWindowCheck(
        pid: pid_t,
        displayBounds: CGRect,
        expectedPrimaryID: UInt32?,
        expectedPrimaryTitle: String,
        expectedPrimaryPinnedFrame: CGRect?,
        expectedApplicationFrame: CGRect? = nil,
        expectedWindows: [RemoteAppWindowInfo]
    ) -> QuickWindowCheckResult {
        if kill(pid, 0) != 0 && errno == ESRCH { return .needsReconcile }
        guard let infoList = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
                as? [[String: Any]] else {
            return .needsReconcile
        }
        var foundIDs: Set<UInt32> = []
        var primaryFound = false
        var applicationFrame = CGRect.null
        for info in infoList {
            guard let ownerPID = (info[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value,
                  ownerPID == pid,
                  let layer = (info[kCGWindowLayer as String] as? NSNumber)?.intValue,
                  layer >= 0, layer <= 20,
                  let wid = (info[kCGWindowNumber as String] as? NSNumber)?.uint32Value,
                  let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: boundsDict),
                  bounds.width >= 60, bounds.height >= 48 else { continue }
            if let alpha = (info[kCGWindowAlpha as String] as? NSNumber)?.doubleValue, alpha <= 0.01 { continue }
            let center = CGPoint(x: bounds.midX, y: bounds.midY)
            if !displayBounds.contains(center) {
                return .needsReconcile
            }
            foundIDs.insert(wid)
            applicationFrame = applicationFrame.union(bounds)
            if let expectedPrimaryID, wid == expectedPrimaryID {
                primaryFound = true
                // 应用可能在跨屏迁移完成后自行收小窗口，单看原点移动会漏掉这次变化。
                if let previous = expectedWindows.first(where: { $0.windowID == wid }),
                   previous.width != bounds.width || previous.height != bounds.height {
                    return .needsReconcile
                }
                if let expectedPrimaryPinnedFrame, Self.isMove(from: expectedPrimaryPinnedFrame, to: bounds) {
                    return .needsReconcile
                }
                if let name = info[kCGWindowName as String] as? String, !name.isEmpty, name != expectedPrimaryTitle {
                    return .needsReconcile
                }
            }
        }
        guard primaryFound, foundIDs.count == expectedWindows.count else {
            return .needsReconcile
        }
        // 已有弹窗也可能移出当前采集区域，窗口列表不变时仍要重新计算。
        if let expectedApplicationFrame, applicationFrame != expectedApplicationFrame {
            return .needsReconcile
        }
        for win in expectedWindows where !foundIDs.contains(win.windowID) {
            return .needsReconcile
        }
        return .steady
    }

    /// Periodic AX escape-window watchdog: pulls any same-PID window/dialog/preview that
    /// escaped onto a physical or other virtual display back into this virtual display without
    /// enlarging popups/secondary windows.
    public func reconcileWindows(displayBounds: CGRect, visibleQuartzFrame: CGRect) -> ReconcileSnapshot {
        guard !Self.isTerminated(pid: pid) else {
            return ReconcileSnapshot(
                isProcessTerminated: true,
                primaryWindowID: nil,
                primaryTitle: appName,
                availableWindows: [],
                visibleWindowCount: 0,
                pinnedPrimaryFrame: nil,
                applicationFrame: nil
            )
        }

        if AXIsProcessTrusted() {
            let axWindows = Self.axWindows(for: pid)
            let hadPrimary = primaryWindowID != nil && axWindows.contains { RemoteAXWindowLookup.windowID(of: $0) == primaryWindowID }
            if !hadPrimary {
                primaryWindowID = nil
            }

            for win in axWindows {
                guard !Self.isMinimized(win),
                      let frame = RemoteAXWindowLookup.frame(of: win),
                      frame.width >= 40, frame.height >= 40 else { continue }

                let wid = RemoteAXWindowLookup.windowID(of: win)
                let center = CGPoint(x: frame.midX, y: frame.midY)
                let onThisDisplay = displayBounds.contains(center)

                if primaryWindowID == nil || fittedWindowID == nil, Self.isStandardWindow(win), frame.width >= 200, frame.height >= 160 {
                    primaryWindowID = wid
                    fitPrimaryWindow(win, to: visibleQuartzFrame)
                    continue
                }

                if wid != nil, wid == primaryWindowID {
                    // 跨屏后部分应用会异步恢复旧尺寸。只补一次贴合，仍然受限就按实测范围采集。
                    let retryFit = canRetryFit && wid == fittedWindowID
                        && (frame.width < visibleQuartzFrame.width - 2 || frame.height < visibleQuartzFrame.height - 2)
                    if !onThisDisplay || retryFit {
                        canRetryFit = false
                        Self.fitWindow(win, to: visibleQuartzFrame)
                        pin(win)
                    } else if wid == fittedWindowID, pinnedFrame?.size != frame.size {
                        pinnedFrame = frame
                    } else {
                        restoreIfMoved(win, frame: frame)
                    }
                    continue
                }

                if !onThisDisplay {
                    let clamped = RemoteVirtualDisplayLayout.clampedChildWindowFrame(frame, into: visibleQuartzFrame)
                    Self.placeWindow(win, to: clamped)
                }
            }
        }

        return snapshot(visibleQuartzFrame: visibleQuartzFrame)
    }

    /// Puts the primary window back on its pinned frame if a drag moved it, reading the live
    /// position from WindowServer because the app only learns its new frame when the drag ends.
    /// Returns whether it had moved, i.e. the viewer is dragging the window itself.
    public func restoreDraggedPrimaryWindow() -> Bool {
        guard let primaryWindowID, let pinnedFrame,
              let live = Self.visibleCGWindows(for: pid).first(where: { $0.windowID == primaryWindowID })?.bounds,
              Self.isMove(from: pinnedFrame, to: live),
              let element = Self.axWindows(for: pid).first(where: { RemoteAXWindowLookup.windowID(of: $0) == primaryWindowID })
        else { return false }
        RemoteAXWindowLookup.setPosition(pinnedFrame.origin, on: element)
        return true
    }

    private func fitPrimaryWindow(_ element: AXUIElement, to frame: CGRect) {
        if let wid = primaryWindowID, savedPhysicalFrames[wid] == nil,
           let original = RemoteAXWindowLookup.frame(of: element) {
            if initialPrimarySize == nil { initialPrimarySize = original.size }
            if !Self.isPointOnDisplays(CGPoint(x: original.midX, y: original.midY), displayIDs: RemoteVirtualDisplayManager.shared.ownedVirtualDisplayIDs) {
                savedPhysicalFrames[wid] = original
            }
        }
        fittedWindowID = primaryWindowID
        canRetryFit = true
        Self.fitWindow(element, to: frame)
        pin(element)
    }

    private func pin(_ element: AXUIElement) {
        pinnedFrame = RemoteAXWindowLookup.frame(of: element)
    }

    private func restoreIfMoved(_ element: AXUIElement, frame: CGRect) {
        guard let pinnedFrame, Self.isMove(from: pinnedFrame, to: frame) else { return }
        RemoteAXWindowLookup.setPosition(pinnedFrame.origin, on: element)
    }

    /// Same size, different origin. A resize from the left or top edge also moves the origin and is
    /// not a drag of the window.
    nonisolated static func isMove(from pinned: CGRect, to live: CGRect) -> Bool {
        abs(live.width - pinned.width) < 1 && abs(live.height - pinned.height) < 1
            && (abs(live.minX - pinned.minX) >= 1 || abs(live.minY - pinned.minY) >= 1)
    }

    /// Brings a specific window of this app to front inside its virtual display.
    public func focusWindow(windowID: UInt32) {
        if let running = NSRunningApplication(processIdentifier: pid) {
            running.activate(options: [])
        }
        guard AXIsProcessTrusted() else { return }
        if let axWin = RemoteAXWindowLookup.find(pid: pid, windowID: windowID, expectedFrame: nil) {
            AXUIElementSetAttributeValue(axWin, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
            AXUIElementSetAttributeValue(axWin, kAXMainAttribute as CFString, kCFBooleanTrue)
            AXUIElementSetAttributeValue(axWin, kAXFocusedAttribute as CFString, kCFBooleanTrue)
            AXUIElementPerformAction(axWin, kAXRaiseAction as CFString)
            primaryWindowID = windowID
            pin(axWin)
        }
    }

    /// Used by the 0-window empty-desktop card ("新建/唤起窗口") to reopen or spawn a fresh window
    /// for a running process that closed its last window.
    public func activateOrOpenNewWindow(visibleQuartzFrame: CGRect) async {
        guard !Self.isTerminated(pid: pid) else { return }
        if let running = NSRunningApplication(processIdentifier: pid) {
            running.activate(options: [])
            if let url = running.bundleURL {
                let config = NSWorkspace.OpenConfiguration()
                config.activates = true
                if bundleIdentifier == "com.apple.finder" {
                    let home = FileManager.default.homeDirectoryForCurrentUser
                    _ = try? await NSWorkspace.shared.open([home], withApplicationAt: url, configuration: config)
                } else {
                    _ = try? await NSWorkspace.shared.openApplication(at: url, configuration: config)
                }
            }
        }

        try? await Task.sleep(for: .milliseconds(250))
        let current = snapshot(visibleQuartzFrame: visibleQuartzFrame)
        if current.visibleWindowCount == 0, AXIsProcessTrusted() {
            // Send synthetic Cmd+N to ask the frontmost app to create a new document window.
            let source = CGEventSource(stateID: .privateState)
            source?.userData = MacSyntheticInput.marker
            if let down = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(kVK_ANSI_N), keyDown: true),
               let up = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(kVK_ANSI_N), keyDown: false) {
                down.flags = .maskCommand
                up.flags = .maskCommand
                down.post(tap: .cghidEventTap)
                try? await Task.sleep(for: .milliseconds(18))
                up.post(tap: .cghidEventTap)
            }
            try? await Task.sleep(for: .milliseconds(250))
        }

        _ = migrateAndFitInitialWindows(visibleQuartzFrame: visibleQuartzFrame)
    }

    /// Restores migrated windows back to their recorded physical-display positions (and moves
    /// any newly created windows onto a physical display if one exists) before tearing down
    /// the virtual display. Never terminates the remote application.
    public func restoreWindowsToPhysicalDisplays() {
        guard !Self.isTerminated(pid: pid), AXIsProcessTrusted() else { return }
        let physicalBounds = RemoteVirtualDisplayManager.shared.physicalDisplayBounds()
        guard let primaryPhysical = physicalBounds.first else {
            // Headless Mac with zero physical displays: leave app running in background.
            return
        }
        let fallbackVisible = CGRect(
            x: primaryPhysical.minX + 40,
            y: primaryPhysical.minY + 48,
            width: max(400, primaryPhysical.width - 80),
            height: max(300, primaryPhysical.height - 96)
        )

        let axWindows = Self.axWindows(for: pid)
        var placements: [(element: AXUIElement, frame: CGRect)] = []
        for win in axWindows {
            let wid = RemoteAXWindowLookup.windowID(of: win)
            if let wid, let original = savedPhysicalFrames[wid] {
                // Size twice around the cross-display move: apps (e.g. Electron) clamp a resize
                // against the display they are still on, which left restored windows small.
                Self.fitWindow(win, to: original)
                placements.append((win, original))
            } else if let frame = RemoteAXWindowLookup.frame(of: win), frame.width >= 40, frame.height >= 40 {
                let onPhysical = physicalBounds.contains { $0.contains(CGPoint(x: frame.midX, y: frame.midY)) }
                if !onPhysical {
                    let target = RemoteVirtualDisplayLayout.clampedChildWindowFrame(frame, into: fallbackVisible)
                    Self.placeWindow(win, to: target)
                    placements.append((win, target))
                }
            }
        }
        restorePlacements = placements
    }

    /// Re-applies restored frames once the virtual display is gone. Removing the display and the
    /// app's own display-change handling can re-clamp a window after the first restore; windows that
    /// have since been migrated into a (new) DeskFuse virtual display are left alone.
    public func reassertRestoredFrames() {
        guard !Self.isTerminated(pid: pid), AXIsProcessTrusted(), !restorePlacements.isEmpty else { return }
        let owned = RemoteVirtualDisplayManager.shared.ownedVirtualDisplayIDs
        for placement in restorePlacements {
            guard let current = RemoteAXWindowLookup.frame(of: placement.element) else { continue }
            if Self.isPointOnDisplays(CGPoint(x: current.midX, y: current.midY), displayIDs: owned) { continue }
            let target = placement.frame
            let drifted = abs(current.minX - target.minX) > 2 || abs(current.minY - target.minY) > 2
                || abs(current.width - target.width) > 2 || abs(current.height - target.height) > 2
            if drifted {
                Self.fitWindow(placement.element, to: target)
            }
        }
    }

    // MARK: - Internal Inspection & AX Helpers

    func snapshot(visibleQuartzFrame: CGRect) -> ReconcileSnapshot {
        let terminated = Self.isTerminated(pid: pid)
        guard !terminated else {
            return ReconcileSnapshot(
                isProcessTerminated: true,
                primaryWindowID: nil,
                primaryTitle: appName,
                availableWindows: [],
                visibleWindowCount: 0,
                pinnedPrimaryFrame: nil,
                applicationFrame: nil
            )
        }

        let displayBounds = CGDisplayBounds(displayID)
        let cgWindows = Self.visibleCGWindows(for: pid)
        let onVirtualWindows = cgWindows.filter { displayBounds.intersects($0.bounds) }
        let windowsForList = onVirtualWindows.isEmpty ? cgWindows : onVirtualWindows
        let applicationFrame: CGRect?
        if let main = onVirtualWindows.first(where: { $0.windowID == fittedWindowID }),
           visibleQuartzFrame.contains(main.bounds) {
            applicationFrame = onVirtualWindows.reduce(main.bounds) { $0.union($1.bounds) }
        } else {
            applicationFrame = nil
        }

        let infos = windowsForList.map { win in
            RemoteAppWindowInfo(
                windowID: win.windowID,
                title: win.title.isEmpty ? appName : win.title,
                width: Double(win.bounds.width),
                height: Double(win.bounds.height)
            )
        }
        let active = infos.first(where: { $0.windowID == primaryWindowID }) ?? infos.first
        let title = active?.title ?? appName
        return ReconcileSnapshot(
            isProcessTerminated: false,
            primaryWindowID: active?.windowID,
            primaryTitle: title,
            availableWindows: infos,
            visibleWindowCount: windowsForList.count,
            pinnedPrimaryFrame: pinnedFrame,
            applicationFrame: applicationFrame
        )
    }

    private struct CGWinRecord {
        let windowID: CGWindowID
        let title: String
        let bounds: CGRect
    }

    private static func visibleCGWindows(for pid: pid_t) -> [CGWinRecord] {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
                as? [[String: Any]] else {
            return []
        }
        var results: [CGWinRecord] = []
        for info in list {
            guard let owner = (info[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value, owner == pid else { continue }
            let layer = (info[kCGWindowLayer as String] as? NSNumber)?.intValue ?? -1
            guard layer >= 0 && layer <= 20 else { continue }
            if let alpha = (info[kCGWindowAlpha as String] as? NSNumber)?.doubleValue, alpha <= 0.01 { continue }
            guard let dict = info[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: dict),
                  bounds.width >= 60, bounds.height >= 48 else { continue }
            let wid = (info[kCGWindowNumber as String] as? NSNumber)?.uint32Value ?? 0
            guard wid != 0 else { continue }
            let title = (info[kCGWindowName as String] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            results.append(CGWinRecord(windowID: wid, title: title, bounds: bounds))
        }
        return results.sorted { ($0.bounds.width * $0.bounds.height) > ($1.bounds.width * $1.bounds.height) }
    }

    private static func axWindows(for pid: pid_t) -> [AXUIElement] {
        guard AXIsProcessTrusted() else { return [] }
        let appAX = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appAX, 0.25)
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appAX, kAXWindowsAttribute as CFString, &ref) == .success,
              let windows = ref as? [AXUIElement] else {
            return []
        }
        return windows
    }

    private static func isStandardWindow(_ element: AXUIElement) -> Bool {
        var subroleRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, kAXSubroleAttribute as CFString, &subroleRef) == .success,
           let subrole = subroleRef as? String {
            return subrole == (kAXStandardWindowSubrole as String)
        }
        return true
    }

    private static func isMinimized(_ element: AXUIElement) -> Bool {
        var ref: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, kAXMinimizedAttribute as CFString, &ref) == .success,
           let value = ref as? Bool {
            return value
        }
        return false
    }

    /// Move to target display first, then set size, then re-verify position (handles macOS
    /// per-display size clamping during cross-display moves).
    private static func fitWindow(_ element: AXUIElement, to frame: CGRect) {
        RemoteAXWindowLookup.setPosition(frame.origin, on: element)
        _ = RemoteAXWindowLookup.setSize(frame.size, on: element)
        RemoteAXWindowLookup.setPosition(frame.origin, on: element)
        _ = RemoteAXWindowLookup.setSize(frame.size, on: element)
    }

    private static func placeWindow(_ element: AXUIElement, to frame: CGRect) {
        RemoteAXWindowLookup.setPosition(frame.origin, on: element)
        _ = RemoteAXWindowLookup.setSize(frame.size, on: element)
        RemoteAXWindowLookup.setPosition(frame.origin, on: element)
    }

    private static func isPointOnDisplays(_ point: CGPoint, displayIDs: Set<UInt32>) -> Bool {
        for id in displayIDs {
            if CGDisplayBounds(id).contains(point) { return true }
        }
        return false
    }

    private static func isTerminated(pid: pid_t) -> Bool {
        if let app = NSRunningApplication(processIdentifier: pid) {
            return app.isTerminated
        }
        return kill(pid, 0) != 0 && errno == ESRCH
    }
}
