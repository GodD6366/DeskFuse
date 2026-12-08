import AppKit
import CoreGraphics
import DeskFuseCore
import Dispatch
import Foundation
import IOKit.pwr_mgt
import ObjectiveC
import os

public enum RemoteVirtualDisplayError: LocalizedError, Sendable {
    case apiUnavailable
    case creationFailed(String)
    case concurrencyLimitReached(limit: Int)
    case displayNotFound
    case resizeFailed

    public var errorDescription: String? {
        switch self {
        case .apiUnavailable:
            "当前 macOS 版本不支持虚拟显示器接口，请改用「远程桌面」连接物理显示器。"
        case let .creationFailed(reason):
            "无法创建虚拟显示器（\(reason)），请改用「远程桌面」连接物理显示器。"
        case let .concurrencyLimitReached(limit):
            "同时打开的远程应用虚拟屏已达上限（\(limit) 个），请先关闭一个已打开的远程应用窗口。"
        case .displayNotFound:
            "目标虚拟显示器不存在或已释放。"
        case .resizeFailed:
            "无法调整虚拟显示器分辨率。"
        }
    }

    public var failureCode: RemoteFailureCode {
        switch self {
        case .apiUnavailable, .creationFailed:
            .virtualDisplayUnavailable
        case .concurrencyLimitReached:
            .concurrencyLimitReached
        case .displayNotFound, .resizeFailed:
            .generic
        }
    }
}

public struct RemoteVirtualDisplayHandle: Equatable, Sendable {
    public let sessionID: UUID
    public let displayID: UInt32
    public let kind: RemoteViewKind
    public let name: String
    public let logicalWidth: Int
    public let logicalHeight: Int
    public let scaleFactor: Double

    public var logicalSize: CGSize {
        CGSize(width: Double(logicalWidth), height: Double(logicalHeight))
    }
}

/// Reference-counted `IOPMAssertion` guard preventing idle display/system sleep while
/// any remote desktop or remote application host session is active.
@MainActor
public final class RemoteHostSleepGuard {
    private var activeSessions: Set<UUID> = []
    private var assertionID: IOPMAssertionID?
    private let logger = Logger(subsystem: "cc.godd.deskfuse.v2", category: "RemoteSleepGuard")

    public init() {}

    deinit {
        if let id = assertionID {
            IOPMAssertionRelease(id)
        }
    }

    public var isHoldingAssertion: Bool { assertionID != nil }

    public func beginSession(_ sessionID: UUID) {
        activeSessions.insert(sessionID)
        reconcile()
    }

    public func endSession(_ sessionID: UUID) {
        activeSessions.remove(sessionID)
        reconcile()
    }

    public func endAll() {
        activeSessions.removeAll()
        reconcile()
    }

    private func reconcile() {
        if !activeSessions.isEmpty {
            guard assertionID == nil else { return }
            var id = IOPMAssertionID()
            let status = IOPMAssertionCreateWithName(
                kIOPMAssertPreventUserIdleDisplaySleep as CFString,
                IOPMAssertionLevel(kIOPMAssertionLevelOn),
                "DeskFuse 远程控制会话活跃中" as CFString,
                &id
            )
            if status == kIOReturnSuccess {
                assertionID = id
            } else {
                logger.error("Failed to acquire display sleep assertion: \(status)")
            }
        } else if let id = assertionID {
            assertionID = nil
            IOPMAssertionRelease(id)
        }
    }
}

/// Pure-Swift dynamic Objective-C runtime bridge around macOS CoreGraphics's
/// `CGVirtualDisplay` classes so DeskFuse never links private symbols statically
/// and degrades gracefully if Apple ever alters the private runtime classes.
final class DynamicCGVirtualDisplay: @unchecked Sendable {
    private struct RuntimeBindings {
        let displayClass: AnyClass
        let descriptorClass: AnyClass
        let settingsClass: AnyClass
        let modeClass: AnyClass

        static func load() -> RuntimeBindings? {
            guard let displayClass = NSClassFromString("CGVirtualDisplay"),
                  let descriptorClass = NSClassFromString("CGVirtualDisplayDescriptor"),
                  let settingsClass = NSClassFromString("CGVirtualDisplaySettings"),
                  let modeClass = NSClassFromString("CGVirtualDisplayMode") else {
                return nil
            }
            let requiredDisplaySels = ["initWithDescriptor:", "applySettings:", "displayID"]
            let requiredDescSels = [
                "setName:", "setVendorID:", "setProductID:", "setSerialNum:",
                "setMaxPixelsWide:", "setMaxPixelsHigh:", "setSizeInMillimeters:",
                "setRedPrimary:", "setGreenPrimary:", "setBluePrimary:", "setWhitePoint:",
                "setQueue:", "setTerminationHandler:",
            ]
            let requiredSettingsSels = ["setHiDPI:", "setModes:"]
            let requiredModeSels = ["initWithWidth:height:refreshRate:"]

            guard requiredDisplaySels.allSatisfy({ class_getInstanceMethod(displayClass, NSSelectorFromString($0)) != nil }),
                  requiredDescSels.allSatisfy({ class_getInstanceMethod(descriptorClass, NSSelectorFromString($0)) != nil }),
                  requiredSettingsSels.allSatisfy({ class_getInstanceMethod(settingsClass, NSSelectorFromString($0)) != nil }),
                  requiredModeSels.allSatisfy({ class_getInstanceMethod(modeClass, NSSelectorFromString($0)) != nil }) else {
                return nil
            }
            return RuntimeBindings(
                displayClass: displayClass,
                descriptorClass: descriptorClass,
                settingsClass: settingsClass,
                modeClass: modeClass
            )
        }
    }

    private typealias AllocFn = @convention(c) (AnyClass, Selector) -> UnsafeMutableRawPointer
    private typealias InitFn = @convention(c) (UnsafeMutableRawPointer, Selector) -> UnsafeMutableRawPointer?
    private typealias InitWithObjectFn = @convention(c) (UnsafeMutableRawPointer, Selector, AnyObject) -> UnsafeMutableRawPointer?
    private typealias InitModeFn = @convention(c) (UnsafeMutableRawPointer, Selector, UInt32, UInt32, Double) -> UnsafeMutableRawPointer?
    private typealias SetObjectFn = @convention(c) (AnyObject, Selector, AnyObject) -> Void
    private typealias SetUInt32Fn = @convention(c) (AnyObject, Selector, UInt32) -> Void
    private typealias SetSizeFn = @convention(c) (AnyObject, Selector, CGSize) -> Void
    private typealias SetPointFn = @convention(c) (AnyObject, Selector, CGPoint) -> Void
    private typealias TerminationBlock = @convention(block) (AnyObject, AnyObject?) -> Void
    private typealias SetTerminationFn = @convention(c) (AnyObject, Selector, TerminationBlock) -> Void
    private typealias ApplySettingsFn = @convention(c) (AnyObject, Selector, AnyObject) -> Bool
    private typealias UInt32GetterFn = @convention(c) (AnyObject, Selector) -> UInt32

    private static let bindings: RuntimeBindings? = RuntimeBindings.load()

    static var isSupported: Bool { bindings != nil }

    let displayID: CGDirectDisplayID
    private let bindings: RuntimeBindings
    private let rawDisplay: AnyObject

    init(
        name: String,
        vendorID: UInt32,
        productID: UInt32,
        serialNumber: UInt32,
        logicalWidth: Int,
        logicalHeight: Int,
        scaleFactor: Double,
        queue: DispatchQueue,
        onTerminated: @escaping @Sendable () -> Void
    ) throws {
        guard let bindings = Self.bindings else {
            throw RemoteVirtualDisplayError.apiUnavailable
        }
        self.bindings = bindings

        guard let descriptor = Self.allocAndInit(bindings.descriptorClass) else {
            throw RemoteVirtualDisplayError.creationFailed("无法初始化显示器描述符")
        }

        let maxPixelW = UInt32(RemoteVirtualDisplayLayout.maxLogicalWidth * 2)
        let maxPixelH = UInt32(RemoteVirtualDisplayLayout.maxLogicalHeight * 2)
        let mmWidth = max(240.0, Double(logicalWidth) / 110.0 * 25.4)
        let mmHeight = max(160.0, Double(logicalHeight) / 110.0 * 25.4)

        Self.callSetObject(descriptor, selector: "setName:", value: name as NSString)
        Self.callSetUInt32(descriptor, selector: "setVendorID:", value: vendorID)
        Self.callSetUInt32(descriptor, selector: "setProductID:", value: productID)
        Self.callSetUInt32(descriptor, selector: "setSerialNum:", value: serialNumber)
        Self.callSetUInt32(descriptor, selector: "setMaxPixelsWide:", value: maxPixelW)
        Self.callSetUInt32(descriptor, selector: "setMaxPixelsHigh:", value: maxPixelH)
        Self.callSetSize(descriptor, selector: "setSizeInMillimeters:", value: CGSize(width: mmWidth, height: mmHeight))
        Self.callSetPoint(descriptor, selector: "setRedPrimary:", value: CGPoint(x: 0.6400, y: 0.3300))
        Self.callSetPoint(descriptor, selector: "setGreenPrimary:", value: CGPoint(x: 0.3000, y: 0.6000))
        Self.callSetPoint(descriptor, selector: "setBluePrimary:", value: CGPoint(x: 0.1500, y: 0.0600))
        Self.callSetPoint(descriptor, selector: "setWhitePoint:", value: CGPoint(x: 0.3127, y: 0.3290))
        Self.callSetObject(descriptor, selector: "setQueue:", value: queue)

        let block: TerminationBlock = { _, _ in
            onTerminated()
        }
        Self.callSetTermination(descriptor, selector: "setTerminationHandler:", block: block)

        guard let rawDisplay = Self.allocAndInit(bindings.displayClass, selector: "initWithDescriptor:", arg: descriptor) else {
            throw RemoteVirtualDisplayError.creationFailed("WindowServer 拒绝创建虚拟显示器")
        }

        let did = Self.callUInt32Getter(rawDisplay, selector: "displayID")
        guard did != 0 else {
            throw RemoteVirtualDisplayError.creationFailed("虚拟显示器未分配有效 displayID")
        }

        self.rawDisplay = rawDisplay
        self.displayID = did

        guard applyMode(logicalWidth: logicalWidth, logicalHeight: logicalHeight, scaleFactor: scaleFactor) else {
            throw RemoteVirtualDisplayError.creationFailed("无法应用初始分辨率 \(logicalWidth)×\(logicalHeight)")
        }
    }

    func applyMode(logicalWidth: Int, logicalHeight: Int, scaleFactor: Double) -> Bool {
        guard let settings = Self.allocAndInit(bindings.settingsClass),
              let mode = Self.allocAndInitMode(
                bindings.modeClass,
                width: UInt32(max(2, logicalWidth)),
                height: UInt32(max(2, logicalHeight)),
                refreshRate: 60.0
              ) else {
            return false
        }
        let hiDPI: UInt32 = scaleFactor >= 1.5 ? 1 : 0
        Self.callSetUInt32(settings, selector: "setHiDPI:", value: hiDPI)
        Self.callSetObject(settings, selector: "setModes:", value: [mode] as NSArray)

        let sel = NSSelectorFromString("applySettings:")
        guard let method = class_getInstanceMethod(type(of: rawDisplay), sel) else { return false }
        let imp = method_getImplementation(method)
        let fn = unsafeBitCast(imp, to: ApplySettingsFn.self)
        return fn(rawDisplay, sel, settings)
    }

    // MARK: - Runtime Invocation Helpers

    private static func allocRaw(_ cls: AnyClass) -> UnsafeMutableRawPointer? {
        let sel = NSSelectorFromString("alloc")
        guard let meta = object_getClass(cls),
              let method = class_getInstanceMethod(meta, sel) else { return nil }
        let imp = method_getImplementation(method)
        let fn = unsafeBitCast(imp, to: AllocFn.self)
        return fn(cls, sel)
    }

    private static func allocAndInit(_ cls: AnyClass) -> AnyObject? {
        guard let raw = allocRaw(cls) else { return nil }
        let sel = NSSelectorFromString("init")
        guard let method = class_getInstanceMethod(cls, sel) else {
            Unmanaged<AnyObject>.fromOpaque(raw).release()
            return nil
        }
        let imp = method_getImplementation(method)
        let fn = unsafeBitCast(imp, to: InitFn.self)
        guard let initialized = fn(raw, sel) else { return nil }
        return Unmanaged<AnyObject>.fromOpaque(initialized).takeRetainedValue()
    }

    private static func allocAndInit(_ cls: AnyClass, selector: String, arg: AnyObject) -> AnyObject? {
        guard let raw = allocRaw(cls) else { return nil }
        let sel = NSSelectorFromString(selector)
        guard let method = class_getInstanceMethod(cls, sel) else {
            Unmanaged<AnyObject>.fromOpaque(raw).release()
            return nil
        }
        let imp = method_getImplementation(method)
        let fn = unsafeBitCast(imp, to: InitWithObjectFn.self)
        guard let initialized = fn(raw, sel, arg) else { return nil }
        return Unmanaged<AnyObject>.fromOpaque(initialized).takeRetainedValue()
    }

    private static func allocAndInitMode(
        _ cls: AnyClass,
        width: UInt32,
        height: UInt32,
        refreshRate: Double
    ) -> AnyObject? {
        guard let raw = allocRaw(cls) else { return nil }
        let sel = NSSelectorFromString("initWithWidth:height:refreshRate:")
        guard let method = class_getInstanceMethod(cls, sel) else {
            Unmanaged<AnyObject>.fromOpaque(raw).release()
            return nil
        }
        let imp = method_getImplementation(method)
        let fn = unsafeBitCast(imp, to: InitModeFn.self)
        guard let initialized = fn(raw, sel, width, height, refreshRate) else { return nil }
        return Unmanaged<AnyObject>.fromOpaque(initialized).takeRetainedValue()
    }

    private static func callSetObject(_ target: AnyObject, selector: String, value: AnyObject) {
        let sel = NSSelectorFromString(selector)
        guard let method = class_getInstanceMethod(type(of: target), sel) else { return }
        let fn = unsafeBitCast(method_getImplementation(method), to: SetObjectFn.self)
        fn(target, sel, value)
    }

    private static func callSetUInt32(_ target: AnyObject, selector: String, value: UInt32) {
        let sel = NSSelectorFromString(selector)
        guard let method = class_getInstanceMethod(type(of: target), sel) else { return }
        let fn = unsafeBitCast(method_getImplementation(method), to: SetUInt32Fn.self)
        fn(target, sel, value)
    }

    private static func callSetSize(_ target: AnyObject, selector: String, value: CGSize) {
        let sel = NSSelectorFromString(selector)
        guard let method = class_getInstanceMethod(type(of: target), sel) else { return }
        let fn = unsafeBitCast(method_getImplementation(method), to: SetSizeFn.self)
        fn(target, sel, value)
    }

    private static func callSetPoint(_ target: AnyObject, selector: String, value: CGPoint) {
        let sel = NSSelectorFromString(selector)
        guard let method = class_getInstanceMethod(type(of: target), sel) else { return }
        let fn = unsafeBitCast(method_getImplementation(method), to: SetPointFn.self)
        fn(target, sel, value)
    }

    private static func callSetTermination(_ target: AnyObject, selector: String, block: @escaping TerminationBlock) {
        let sel = NSSelectorFromString(selector)
        guard let method = class_getInstanceMethod(type(of: target), sel) else { return }
        let fn = unsafeBitCast(method_getImplementation(method), to: SetTerminationFn.self)
        fn(target, sel, block)
    }

    private static func callUInt32Getter(_ target: AnyObject, selector: String) -> UInt32 {
        let sel = NSSelectorFromString(selector)
        guard let method = class_getInstanceMethod(type(of: target), sel) else { return 0 }
        let fn = unsafeBitCast(method_getImplementation(method), to: UInt32GetterFn.self)
        return fn(target, sel)
    }
}

/// Process-wide coordinator for DeskFuse host virtual displays.
/// Owns all application-dedicated and desktop virtual displays, keeps app displays hidden
/// from Remote Desktop's monitor list, enforces concurrency limits, and places virtual
/// displays diagonally off physical screens to prevent accidental cursor drift.
@MainActor
public final class RemoteVirtualDisplayManager {
    public static let shared = RemoteVirtualDisplayManager()

    private struct Entry {
        let display: DynamicCGVirtualDisplay
        var handle: RemoteVirtualDisplayHandle
        let slotIndex: Int
    }

    private let callbackQueue = DispatchQueue(label: "cc.godd.deskfuse.v2.virtual-display", qos: .userInitiated)
    private let logger = Logger(subsystem: "cc.godd.deskfuse.v2", category: "RemoteVirtualDisplay")
    private var entriesBySession: [UUID: Entry] = [:]
    private var nextSerial: UInt32 = 100

    private init() {}

    public static var isSupported: Bool { DynamicCGVirtualDisplay.isSupported }

    nonisolated private static let vendorID: UInt32 = 0xDF02
    nonisolated private static let applicationProductID: UInt32 = 0x2001
    private static let desktopProductID: UInt32 = 0x2002

    /// Matches by EDID identity, not bookkeeping: WindowServer keeps a released display alive briefly,
    /// and it must never surface as a shareable screen in that window.
    nonisolated public static func isApplicationDisplay(_ displayID: UInt32) -> Bool {
        CGDisplayVendorNumber(displayID) == vendorID && CGDisplayModelNumber(displayID) == applicationProductID
    }

    /// 远程应用/远程桌面为对端建的虚拟屏：本机用户看不见，不能参与键鼠共享的屏幕布局。
    nonisolated public static func isDeskFuseVirtualDisplay(_ displayID: UInt32) -> Bool {
        CGDisplayVendorNumber(displayID) == vendorID
    }

    public var ownedVirtualDisplayIDs: Set<UInt32> {
        Set(entriesBySession.values.map(\.handle.displayID))
    }

    public var activeApplicationDisplayCount: Int {
        entriesBySession.values.filter { $0.handle.kind == .application }.count
    }

    public func handle(for sessionID: UUID) -> RemoteVirtualDisplayHandle? {
        entriesBySession[sessionID]?.handle
    }

    public func createDisplay(
        sessionID: UUID,
        kind: RemoteViewKind,
        name: String,
        requestedWidth: Int,
        requestedHeight: Int,
        scaleFactor: Double,
        onTerminated: @escaping @Sendable () -> Void
    ) async throws -> RemoteVirtualDisplayHandle {
        destroyDisplay(sessionID: sessionID)

        guard Self.isSupported else {
            throw RemoteVirtualDisplayError.apiUnavailable
        }
        if kind == .application, activeApplicationDisplayCount >= RemoteVirtualDisplayLayout.maxConcurrentAppDisplays {
            throw RemoteVirtualDisplayError.concurrencyLimitReached(
                limit: RemoteVirtualDisplayLayout.maxConcurrentAppDisplays
            )
        }

        let normalized = RemoteVirtualDisplayLayout.normalizedLogicalSize(
            requestedWidth: requestedWidth,
            requestedHeight: requestedHeight,
            kind: kind
        )
        let resolvedScale = RemoteVirtualDisplayLayout.normalizedScaleFactor(scaleFactor)

        let slotIndex = allocateSlotIndex()
        nextSerial &+= 1
        let serial = nextSerial
        let productID = kind == .application ? Self.applicationProductID : Self.desktopProductID

        let display = try DynamicCGVirtualDisplay(
            name: name,
            vendorID: Self.vendorID,
            productID: productID,
            serialNumber: serial,
            logicalWidth: normalized.width,
            logicalHeight: normalized.height,
            scaleFactor: resolvedScale,
            queue: callbackQueue,
            onTerminated: onTerminated
        )

        let handle = RemoteVirtualDisplayHandle(
            sessionID: sessionID,
            displayID: display.displayID,
            kind: kind,
            name: name,
            logicalWidth: normalized.width,
            logicalHeight: normalized.height,
            scaleFactor: resolvedScale
        )
        entriesBySession[sessionID] = Entry(display: display, handle: handle, slotIndex: slotIndex)

        do {
            try await waitUntilOnline(displayID: display.displayID)
            positionDisplayDiagonally(
                displayID: display.displayID,
                slotIndex: slotIndex,
                size: handle.logicalSize
            )
            // Brief settle for WindowServer / NSScreen to propagate updated origin.
            try await Task.sleep(for: .milliseconds(60))
        } catch {
            destroyDisplay(sessionID: sessionID)
            throw error
        }

        logger.notice("Created virtual display \(display.displayID) (\(name, privacy: .public), \(normalized.width)x\(normalized.height) @\(resolvedScale)x)")
        return handle
    }

    public func resizeDisplay(
        sessionID: UUID,
        requestedWidth: Int,
        requestedHeight: Int,
        scaleFactor: Double
    ) async throws -> RemoteVirtualDisplayHandle {
        guard var entry = entriesBySession[sessionID] else {
            throw RemoteVirtualDisplayError.displayNotFound
        }
        let normalized = RemoteVirtualDisplayLayout.normalizedLogicalSize(
            requestedWidth: requestedWidth,
            requestedHeight: requestedHeight,
            kind: entry.handle.kind
        )
        let resolvedScale = RemoteVirtualDisplayLayout.normalizedScaleFactor(scaleFactor)

        if entry.handle.logicalWidth == normalized.width,
           entry.handle.logicalHeight == normalized.height,
           abs(entry.handle.scaleFactor - resolvedScale) < 0.05 {
            return entry.handle
        }

        guard entry.display.applyMode(
            logicalWidth: normalized.width,
            logicalHeight: normalized.height,
            scaleFactor: resolvedScale
        ) else {
            throw RemoteVirtualDisplayError.resizeFailed
        }

        let updated = RemoteVirtualDisplayHandle(
            sessionID: sessionID,
            displayID: entry.handle.displayID,
            kind: entry.handle.kind,
            name: entry.handle.name,
            logicalWidth: normalized.width,
            logicalHeight: normalized.height,
            scaleFactor: resolvedScale
        )
        entry.handle = updated
        entriesBySession[sessionID] = entry

        await waitForBounds(
            displayID: updated.displayID,
            expectedWidth: CGFloat(normalized.width),
            expectedHeight: CGFloat(normalized.height)
        )
        return updated
    }

    public func destroyDisplay(sessionID: UUID) {
        if let removed = entriesBySession.removeValue(forKey: sessionID) {
            logger.notice("Destroying virtual display \(removed.handle.displayID) (\(removed.handle.name, privacy: .public))")
        }
    }

    public func destroyAll() {
        let count = entriesBySession.count
        entriesBySession.removeAll()
        if count > 0 {
            logger.notice("Destroyed all \(count) virtual display(s)")
        }
    }

    /// Returns physical display Quartz bounds (excluding all DeskFuse-owned virtual displays).
    public func physicalDisplayBounds() -> [CGRect] {
        let owned = ownedVirtualDisplayIDs
        var ids = [CGDirectDisplayID](repeating: 0, count: 32)
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(UInt32(ids.count), &ids, &count) == .success else {
            return []
        }
        return ids.prefix(Int(count))
            .filter { !owned.contains($0) }
            .map { CGDisplayBounds($0) }
            .filter { !$0.isEmpty }
    }

    /// Resolves the live capture region (sourceRect + Quartz bounds + visible frame) for a display.
    public func captureRegion(for displayID: UInt32, showsMenuBar: Bool) -> RemoteVirtualCaptureRegion {
        let bounds = CGDisplayBounds(displayID)
        let screen = Self.screen(for: displayID)
        return RemoteVirtualDisplayLayout.captureRegion(
            displayBounds: bounds,
            cocoaScreenFrame: screen?.frame,
            cocoaVisibleFrame: screen?.visibleFrame,
            showsMenuBar: showsMenuBar
        )
    }

    public static func screen(for displayID: UInt32) -> NSScreen? {
        NSScreen.screens.first { screen in
            (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == displayID
        }
    }

    // MARK: - Helpers

    private func allocateSlotIndex() -> Int {
        let used = Set(entriesBySession.values.map(\.slotIndex))
        var slot = 0
        while used.contains(slot) { slot += 1 }
        return slot
    }

    private func waitUntilOnline(displayID: CGDirectDisplayID) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(2.5))
        while ContinuousClock.now < deadline {
            try Task.checkCancellation()
            let bounds = CGDisplayBounds(displayID)
            if CGDisplayIsOnline(displayID) != 0, bounds.width >= 320, bounds.height >= 240,
               Self.screen(for: displayID) != nil {
                return
            }
            try await Task.sleep(for: .milliseconds(40))
        }
        let bounds = CGDisplayBounds(displayID)
        guard CGDisplayIsOnline(displayID) != 0, !bounds.isEmpty else {
            throw RemoteVirtualDisplayError.creationFailed("等待虚拟显示器上线超时")
        }
    }

    private func waitForBounds(displayID: CGDirectDisplayID, expectedWidth: CGFloat, expectedHeight: CGFloat) async {
        let deadline = ContinuousClock.now.advanced(by: .milliseconds(450))
        while ContinuousClock.now < deadline {
            let bounds = CGDisplayBounds(displayID)
            if abs(bounds.width - expectedWidth) <= 2, abs(bounds.height - expectedHeight) <= 2 {
                return
            }
            try? await Task.sleep(for: .milliseconds(35))
        }
    }

    private func positionDisplayDiagonally(displayID: CGDirectDisplayID, slotIndex: Int, size: CGSize) {
        let physical = physicalDisplayBounds()
        guard !physical.isEmpty else { return }
        let origin = RemoteVirtualDisplayLayout.diagonalOrigin(
            existingDisplayBounds: physical,
            slotIndex: slotIndex,
            size: size
        )
        var config: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&config) == .success, let config else { return }
        let configureResult = CGConfigureDisplayOrigin(config, displayID, Int32(origin.x), Int32(origin.y))
        if configureResult == .success {
            CGCompleteDisplayConfiguration(config, .forSession)
        } else {
            CGCancelDisplayConfiguration(config)
        }
    }
}
