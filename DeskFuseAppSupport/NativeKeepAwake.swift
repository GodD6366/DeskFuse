import Combine
import DeskFuseCore
import Foundation
import IOKit.pwr_mgt

@MainActor
public final class NativeKeepAwake: ObservableObject {
    public enum Mode: Hashable, Sendable {
        case off
        case duringInput
        case manual(NativeKeepAwakeDuration)
    }

    @Published public private(set) var mode: Mode = .off
    @Published public private(set) var unavailable = false

    private var inputActive = false
    private var assertionID: IOPMAssertionID?
    private var expiry: Task<Void, Never>?
    private let acquire: @MainActor () -> IOPMAssertionID?
    private let release: @Sendable (IOPMAssertionID) -> Void
    private let now: @MainActor () -> ContinuousClock.Instant
    private let sleepUntil: @MainActor (ContinuousClock.Instant) async throws -> Void

    public convenience init() {
        self.init(acquire: Self.acquireIdleSleepAssertion, release: Self.releaseIdleSleepAssertion,
                  now: { ContinuousClock.now }, sleepUntil: { try await ContinuousClock().sleep(until: $0) })
    }

    init(acquire: @escaping @MainActor () -> IOPMAssertionID?,
         release: @escaping @Sendable (IOPMAssertionID) -> Void,
         now: @escaping @MainActor () -> ContinuousClock.Instant,
         sleepUntil: @escaping @MainActor (ContinuousClock.Instant) async throws -> Void) {
        self.acquire = acquire
        self.release = release
        self.now = now
        self.sleepUntil = sleepUntil
    }

    deinit {
        expiry?.cancel()
        if let assertionID { release(assertionID) }
    }

    public func select(_ mode: Mode) {
        expiry?.cancel()
        expiry = nil
        if self.mode != mode {
            self.mode = mode
            DFLog.info("system", "keep awake mode=\(mode)")
        }
        reconcileAssertion()
        if case let .manual(duration) = mode, let limit = duration.limit {
            let deadline = now().advanced(by: limit)
            expiry = Task { [weak self, sleepUntil] in
                do { try await sleepUntil(deadline) } catch { return }
                guard !Task.isCancelled else { return }
                self?.select(.off)
            }
        }
    }

    public func updateInput(isControlling: Bool, isBeingControlled: Bool) {
        let active = isControlling || isBeingControlled
        guard inputActive != active else { return }
        inputActive = active
        if mode == .duringInput { reconcileAssertion() }
    }

    private func reconcileAssertion() {
        let shouldHold = switch mode {
        case .off: false
        case .duringInput: inputActive
        case .manual: true
        }
        if shouldHold {
            if assertionID == nil { assertionID = acquire() }
        } else if let assertionID {
            self.assertionID = nil
            release(assertionID)
        }
        let failed = shouldHold && assertionID == nil
        if unavailable != failed { unavailable = failed }
    }

    private static func acquireIdleSleepAssertion() -> IOPMAssertionID? {
        var id = IOPMAssertionID()
        let result = IOPMAssertionCreateWithName(
            kIOPMAssertPreventUserIdleSystemSleep as CFString,
            IOPMAssertionLevel(kIOPMAssertionLevelOn),
            "DeskFuse 保持唤醒" as CFString,
            &id
        )
        guard result == kIOReturnSuccess else {
            DFLog.warning("system", "keep awake acquire failed code=\(result)")
            return nil
        }
        return id
    }

    private nonisolated static func releaseIdleSleepAssertion(_ id: IOPMAssertionID) {
        let result = IOPMAssertionRelease(id)
        if result != kIOReturnSuccess {
            DFLog.warning("system", "keep awake release failed code=\(result)")
        }
    }
}

private extension NativeKeepAwakeDuration {
    var limit: Duration? {
        switch self {
        case .thirtyMinutes: .seconds(30 * 60)
        case .oneHour: .seconds(60 * 60)
        case .twoHours: .seconds(2 * 60 * 60)
        case .untilOff: nil
        }
    }
}

extension NativePreferences {
    public var keepAwakeMode: NativeKeepAwake.Mode {
        get {
            if keepAwakeDuringInput { return .duringInput }
            return keepAwakeAlways ? .manual(.untilOff) : .off
        }
        set {
            keepAwakeDuringInput = newValue == .duringInput
            keepAwakeAlways = newValue == .manual(.untilOff)
        }
    }
}
