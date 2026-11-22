import Foundation
import Synchronization

public enum HIDPPReprogNotification: Sendable, Equatable {
    /// `divertedButtonsEvent` (function 0): zero to four currently pressed
    /// diverted controls, packed from the beginning of the payload.
    case pressedControls([HIDPPControlID])
    /// `divertedRawMouseXYEvent` (function 1): signed deltas while a raw-XY
    /// control is held.
    case rawXY(dx: Int16, dy: Int16)
}

/// Decodes only unsolicited `0x1b04` notifications. HID++ 2.0 notifications
/// carry software ID zero; a response with any other software ID is never
/// treated as a notification.
public enum HIDPPReprogNotificationDecoder {
    public static func decode(
        _ report: HIDPPReport,
        deviceIndex: HIDPPDeviceIndex,
        featureIndex: HIDPPFeatureIndex
    ) -> HIDPPReprogNotification? {
        guard report.header.deviceIndex == deviceIndex,
              report.header.featureIndex == featureIndex,
              report.header.softwareID.isNotification
        else { return nil }

        switch report.header.function.rawValue {
        case 0:
            guard report.parameters.count >= 8 else { return nil }
            var controls: [HIDPPControlID] = []
            var sawPadding = false
            for offset in stride(from: 0, to: 8, by: 2) {
                let raw = UInt16(report.parameters[offset]) << 8
                    | UInt16(report.parameters[offset + 1])
                if raw == 0 {
                    sawPadding = true
                    continue
                }
                guard !sawPadding, let control = HIDPPControlID(rawValue: raw) else {
                    return nil
                }
                controls.append(control)
            }
            return .pressedControls(controls)
        case 1:
            guard report.parameters.count >= 4 else { return nil }
            let dx = Int16(
                bitPattern: UInt16(report.parameters[0]) << 8
                    | UInt16(report.parameters[1])
            )
            let dy = Int16(
                bitPattern: UInt16(report.parameters[2]) << 8
                    | UInt16(report.parameters[3])
            )
            return .rawXY(dx: dx, dy: dy)
        default:
            // Analytics key events (function 2) and raw wheel (function 4) are
            // not part of the pinned v2 evidence used for this phase.
            return nil
        }
    }
}

public struct HIDPPDivertBinding: Sendable, Equatable {
    public let endpointIdentity: HIDPPHIDEndpointIdentity
    public let deviceIndex: HIDPPDeviceIndex
    public let featureIndex: HIDPPFeatureIndex
    /// The exact controls this software recorded and armed. HID++ has no owner
    /// field in notifications, so this set is the software-side marker used to
    /// ignore controls diverted by another client.
    public let controlIDs: Set<HIDPPControlID>

    public init(
        endpointIdentity: HIDPPHIDEndpointIdentity,
        deviceIndex: HIDPPDeviceIndex,
        featureIndex: HIDPPFeatureIndex,
        controlIDs: Set<HIDPPControlID>
    ) {
        self.endpointIdentity = endpointIdentity
        self.deviceIndex = deviceIndex
        self.featureIndex = featureIndex
        self.controlIDs = controlIDs
    }

    public func matches(_ report: HIDPPReport) -> Bool {
        report.header.deviceIndex == deviceIndex
            && report.header.featureIndex == featureIndex
            && report.header.softwareID.isNotification
    }
}

public struct HIDPPDivertNotificationConfiguration: Sendable, Equatable {
    /// Button reports are tiny snapshots. A burst limit prevents a faulty
    /// device or driver from turning the callback path into an unbounded loop.
    public var maximumButtonReportsPerSecond: Double
    public var buttonBurst: Double
    /// Raw XY can arrive at pointer-report rates. This phase does not turn it
    /// into MouseIntentEvents, but the optional observer is still bounded.
    public var maximumRawXYReportsPerSecond: Double
    public var rawXYBurst: Double

    public init(
        maximumButtonReportsPerSecond: Double = 512,
        buttonBurst: Double = 64,
        maximumRawXYReportsPerSecond: Double = 256,
        rawXYBurst: Double = 32
    ) {
        self.maximumButtonReportsPerSecond = max(1, maximumButtonReportsPerSecond)
        self.buttonBurst = max(1, buttonBurst)
        self.maximumRawXYReportsPerSecond = max(1, maximumRawXYReportsPerSecond)
        self.rawXYBurst = max(1, rawXYBurst)
    }
}

public struct HIDPPDivertNotificationSnapshot: Sendable, Equatable {
    public let isActive: Bool
    public let pressedControls: Set<HIDPPControlID>
    public let buttonReports: UInt64
    public let rawXYReports: UInt64
    public let droppedRawXYReports: UInt64
    public let ignoredForeignControls: UInt64
    public let unsupportedFunctions: UInt64
    public let overflowed: Bool
    public let lastError: String?

    public init(
        isActive: Bool,
        pressedControls: Set<HIDPPControlID>,
        buttonReports: UInt64,
        rawXYReports: UInt64,
        droppedRawXYReports: UInt64,
        ignoredForeignControls: UInt64,
        unsupportedFunctions: UInt64,
        overflowed: Bool,
        lastError: String?
    ) {
        self.isActive = isActive
        self.pressedControls = pressedControls
        self.buttonReports = buttonReports
        self.rawXYReports = rawXYReports
        self.droppedRawXYReports = droppedRawXYReports
        self.ignoredForeignControls = ignoredForeignControls
        self.unsupportedFunctions = unsupportedFunctions
        self.overflowed = overflowed
        self.lastError = lastError
    }
}

public enum HIDPPDivertPhase: String, Sendable, Equatable {
    case down
    case up
    case cancel
}

/// Ordered, synchronous notification router.
///
/// The transaction channel invokes observers on its actor, one report at a
/// time, so this router preserves press/release order without an unbounded
/// queue. A `Mutex` protects the small state snapshot because activation and
/// stop can be requested from another isolation domain. Callbacks are invoked
/// after the lock is released and must not block or re-enter the router.
///
/// The event type is supplied by the caller. DeskFuse's AppSupport and helper
/// instantiate this with `MouseIntentEvent`; the HID++ layer stays independent
/// of profile semantics and can be compiled as a standalone protocol snapshot.
public final class HIDPPDivertNotificationRouter<Event: Sendable>: Sendable {
    public typealias IntentHandler = @Sendable (Event) -> Void
    public typealias RawXYHandler = @Sendable (Int16, Int16) -> Void
    public typealias OverflowHandler = @Sendable (String) -> Void
    public typealias EventBuilder = @Sendable (HIDPPControlID, HIDPPDivertPhase) -> Event?

    private struct TokenBucket: Sendable {
        var tokens: Double
        var lastRefill: Date
        let rate: Double
        let burst: Double

        mutating func allow(now: Date) -> Bool {
            let elapsed = max(0, now.timeIntervalSince(lastRefill))
            tokens = min(burst, tokens + elapsed * rate)
            lastRefill = now
            guard tokens >= 1 else { return false }
            tokens -= 1
            return true
        }
    }

    private struct State: Sendable {
        var isActive = false
        var pressed: Set<HIDPPControlID> = []
        var bucket: TokenBucket
        var rawXYBucket: TokenBucket
        var buttonReports: UInt64 = 0
        var rawXYReports: UInt64 = 0
        var droppedRawXYReports: UInt64 = 0
        var ignoredForeignControls: UInt64 = 0
        var unsupportedFunctions: UInt64 = 0
        var overflowed = false
        var lastError: String?
    }

    private struct Outcome: Sendable {
        var events: [Event] = []
        var rawXY: (Int16, Int16)?
        var overflow: String?
    }

    public let binding: HIDPPDivertBinding
    public let profileID: UUID
    public let profileVersion: UInt64
    public let configuration: HIDPPDivertNotificationConfiguration

    private let onIntent: IntentHandler
    private let onRawXY: RawXYHandler?
    private let onOverflow: OverflowHandler?
    private let eventBuilder: EventBuilder
    private let state: Mutex<State>

    public init(
        binding: HIDPPDivertBinding,
        profileID: UUID,
        profileVersion: UInt64,
        configuration: HIDPPDivertNotificationConfiguration = .init(),
        eventBuilder: @escaping EventBuilder,
        onIntent: @escaping IntentHandler,
        onRawXY: RawXYHandler? = nil,
        onOverflow: OverflowHandler? = nil
    ) throws {
        guard !binding.controlIDs.isEmpty else {
            throw HIDPPReprogError.malformedResponse(
                function: 0,
                detail: "notification binding has no controls"
            )
        }
        guard profileVersion > 0, profileVersion < .max else {
            throw HIDPPReprogError.malformedResponse(
                function: 0,
                detail: "invalid profile version"
            )
        }
        self.binding = binding
        self.profileID = profileID
        self.profileVersion = profileVersion
        self.configuration = configuration
        self.onIntent = onIntent
        self.onRawXY = onRawXY
        self.onOverflow = onOverflow
        self.eventBuilder = eventBuilder
        state = Mutex(
            State(
                bucket: TokenBucket(
                    tokens: configuration.buttonBurst,
                    lastRefill: Date(),
                    rate: configuration.maximumButtonReportsPerSecond,
                    burst: configuration.buttonBurst
                ),
                rawXYBucket: TokenBucket(
                    tokens: configuration.rawXYBurst,
                    lastRefill: Date(),
                    rate: configuration.maximumRawXYReportsPerSecond,
                    burst: configuration.rawXYBurst
                )
            )
        )
    }

    public var isActive: Bool {
        state.withLock { $0.isActive }
    }

    public func snapshot() -> HIDPPDivertNotificationSnapshot {
        state.withLock { state in
            HIDPPDivertNotificationSnapshot(
                isActive: state.isActive,
                pressedControls: state.pressed,
                buttonReports: state.buttonReports,
                rawXYReports: state.rawXYReports,
                droppedRawXYReports: state.droppedRawXYReports,
                ignoredForeignControls: state.ignoredForeignControls,
                unsupportedFunctions: state.unsupportedFunctions,
                overflowed: state.overflowed,
                lastError: state.lastError
            )
        }
    }

    /// Starts emitting intents and reports controls already held during the
    /// arming window. The observer may be installed before the first divert
    /// write so a press during arming is not lost.
    public func activate() {
        let events = state.withLock { state -> [Event] in
            guard !state.isActive else { return [] }
            state.isActive = true
            return state.pressed.sorted().compactMap { control in
                makeEvent(control: control, phase: .down)
            }
        }
        deliver(events)
    }

    /// Stops emitting intents. `.up` is for a verified explicit stop; `.cancel`
    /// is for an abnormal path where injected actions must be released without
    /// claiming the device was restored.
    public func deactivate(phase: HIDPPDivertPhase = .cancel) {
        let events = state.withLock { state -> [Event] in
            guard state.isActive || !state.pressed.isEmpty else {
                state.pressed.removeAll(keepingCapacity: false)
                return []
            }
            state.isActive = false
            let pressed = state.pressed
            state.pressed.removeAll(keepingCapacity: false)
            return pressed.sorted().compactMap { control in
                makeEvent(control: control, phase: phase)
            }
        }
        deliver(events)
    }

    public func receive(_ report: HIDPPReport) {
        guard binding.matches(report) else { return }
        guard let notification = HIDPPReprogNotificationDecoder.decode(
            report,
            deviceIndex: binding.deviceIndex,
            featureIndex: binding.featureIndex
        ) else {
            state.withLock { $0.unsupportedFunctions += 1 }
            return
        }

        switch notification {
        case let .pressedControls(controls):
            let owned = Set(controls.filter { binding.controlIDs.contains($0) })
            let ignored = controls.count - owned.count
            let outcome = state.withLock { state -> Outcome in
                state.buttonReports += 1
                state.ignoredForeignControls += UInt64(ignored)
                guard !state.overflowed else { return Outcome() }

                // While arming, remember the snapshot but emit nothing yet.
                guard state.isActive else {
                    state.pressed = owned
                    return Outcome()
                }

                guard state.bucket.allow(now: Date()) else {
                    let message = "HID++ divert button reports exceeded the bounded rate"
                    state.overflowed = true
                    state.lastError = message
                    let pressed = state.pressed
                    state.pressed.removeAll(keepingCapacity: false)
                    var outcome = Outcome(overflow: message)
                    outcome.events = pressed.sorted().compactMap { control in
                        makeEvent(control: control, phase: .cancel)
                    }
                    return outcome
                }

                let previous = state.pressed
                state.pressed = owned
                let released = previous.subtracting(owned).sorted()
                let pressed = owned.subtracting(previous).sorted()
                var outcome = Outcome()
                outcome.events = released.compactMap { control in
                    makeEvent(control: control, phase: .up)
                }
                outcome.events += pressed.compactMap { control in
                    makeEvent(control: control, phase: .down)
                }
                return outcome
            }
            deliver(outcome)

        case let .rawXY(dx, dy):
            let delivered = state.withLock { state -> Bool in
                state.rawXYReports += 1
                guard state.isActive, !state.overflowed else { return false }
                guard state.rawXYBucket.allow(now: Date()) else {
                    state.droppedRawXYReports += 1
                    return false
                }
                return true
            }
            if delivered {
                onRawXY?(dx, dy)
            }
        }
    }

    private func deliver(_ events: [Event]) {
        for event in events {
            onIntent(event)
        }
    }

    private func deliver(_ outcome: Outcome) {
        deliver(outcome.events)
        if let rawXY = outcome.rawXY {
            onRawXY?(rawXY.0, rawXY.1)
        }
        if let overflow = outcome.overflow {
            onOverflow?(overflow)
        }
    }

    private func makeEvent(
        control: HIDPPControlID,
        phase: HIDPPDivertPhase
    ) -> Event? {
        eventBuilder(control, phase)
    }
}
