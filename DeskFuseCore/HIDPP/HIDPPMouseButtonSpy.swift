import Foundation

public enum HIDPPMouseButtonSpyError: Error, Sendable, Equatable {
    case featureUnavailable
    case invalidButtonCount(UInt8)
    case noMonitoredControls
    case malformedResponse(function: UInt8, detail: String)
}

/// HID++ 2.0 `MOUSE_BUTTON_SPY` (`0x8110`) feature.
///
/// Unlike `REPROG_CONTROLS_V4` (`0x1b04`), button spy does not divert or
/// suppress hardware buttons. It emits unsolicited 16-bit pressed-button
/// bitmask reports on function 0 while preserving native mouse behavior.
public struct HIDPPMouseButtonSpyFeature: Sendable {
    public static let controlIDBase: UInt16 = 208
    public static let maximumButtonCount = 16

    public let channel: HIDPPTransactionChannel
    public let deviceIndex: HIDPPDeviceIndex
    public let info: HIDPPFeatureInfo

    public init?(
        channel: HIDPPTransactionChannel,
        deviceIndex: HIDPPDeviceIndex,
        capabilities: HIDPPCapabilities
    ) {
        guard let info = capabilities.mouseButtonSpy, info.id == .mouseButtonSpy else { return nil }
        self.channel = channel
        self.deviceIndex = deviceIndex
        self.info = info
    }

    public init?(
        channel: HIDPPTransactionChannel,
        deviceIndex: HIDPPDeviceIndex,
        feature: HIDPPFeatureInfo
    ) {
        guard feature.id == .mouseButtonSpy, feature.index.rawValue != 0 else { return nil }
        self.channel = channel
        self.deviceIndex = deviceIndex
        self.info = feature
    }

    public static func controlIDs(count: Int) -> Set<UInt16>? {
        guard (1...maximumButtonCount).contains(count) else { return nil }
        return Set((0..<count).map { controlIDBase + UInt16($0) })
    }

    /// Function 0 (`getMouseButtonCount`).
    public func buttonCount() async throws -> Int {
        let response = try await channel.request(
            deviceIndex: deviceIndex,
            feature: info.index,
            function: try HIDPPFunction(0)
        )
        guard let raw = response.parameters.first else {
            throw HIDPPMouseButtonSpyError.malformedResponse(
                function: 0,
                detail: "missing button count byte"
            )
        }
        guard (1...UInt8(Self.maximumButtonCount)).contains(raw) else {
            throw HIDPPMouseButtonSpyError.invalidButtonCount(raw)
        }
        return Int(raw)
    }

    /// Function 1 (`startMouseButtonSpy`).
    public func start(
        beforeWrite: @Sendable () async throws -> Void = {}
    ) async throws {
        try Task.checkCancellation()
        try await beforeWrite()
        _ = try await channel.request(
            deviceIndex: deviceIndex,
            feature: info.index,
            function: try HIDPPFunction(1)
        )
    }

    /// Function 2 (`stopMouseButtonSpy`).
    public func stop() async throws {
        _ = try await channel.request(
            deviceIndex: deviceIndex,
            feature: info.index,
            function: try HIDPPFunction(2)
        )
    }
}

/// Decodes unsolicited `0x8110` function 0 button-spy notifications into
/// DeskFuse's `208..<(208 + count)` physical spy control ID namespace.
public enum HIDPPMouseButtonSpyNotificationDecoder {
    public static func decode(
        _ report: HIDPPReport,
        deviceIndex: HIDPPDeviceIndex,
        featureIndex: HIDPPFeatureIndex,
        buttonCount: Int
    ) -> Set<UInt16>? {
        guard report.header.deviceIndex == deviceIndex,
              report.header.featureIndex == featureIndex,
              report.header.softwareID.isNotification,
              report.header.function.rawValue == 0,
              report.parameters.count >= 2,
              let available = HIDPPMouseButtonSpyFeature.controlIDs(count: buttonCount)
        else { return nil }

        let bitmap = UInt16(report.parameters[0]) << 8 | UInt16(report.parameters[1])
        return Set(available.filter { controlID in
            let bit = Int(controlID - HIDPPMouseButtonSpyFeature.controlIDBase)
            return bitmap & (UInt16(1) << bit) != 0
        })
    }
}

/// Ordered notification session for `MOUSE_BUTTON_SPY` (`0x8110`).
///
/// Mirrors the backpressure and synchronous cancel guarantees of
/// `HIDPPDivertSession`, without requiring divert recovery manifests because
/// button spy never suppresses physical button behavior.
public final class HIDPPMouseButtonSpySession<Event: Sendable>: Sendable {
    public typealias EventBuilder = @Sendable (UInt16, HIDPPDivertPhase) -> Event?
    public typealias EventHandler = @Sendable (Event) -> Void
    public typealias OverflowHandler = @Sendable (String) -> Void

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
        var buttonCount = 0
        var monitoredControls: Set<UInt16> = []
        var pressed: Set<UInt16> = []
        var observerID: UUID?
        var bucket: TokenBucket
        var overflowed = false
    }

    public let sessionID: UUID
    public let feature: HIDPPMouseButtonSpyFeature
    public let requestedControls: Set<UInt16>
    private let eventBuilder: EventBuilder
    private let onEvent: EventHandler
    private let onOverflow: OverflowHandler?
    private let state: Mutex<State>

    public init(
        sessionID: UUID = UUID(),
        feature: HIDPPMouseButtonSpyFeature,
        controlIDs: Set<UInt16>,
        configuration: HIDPPDivertNotificationConfiguration = .init(),
        eventBuilder: @escaping EventBuilder,
        onEvent: @escaping EventHandler,
        onOverflow: OverflowHandler? = nil
    ) throws {
        guard !controlIDs.isEmpty else {
            throw HIDPPMouseButtonSpyError.noMonitoredControls
        }
        self.sessionID = sessionID
        self.feature = feature
        self.requestedControls = controlIDs
        self.eventBuilder = eventBuilder
        self.onEvent = onEvent
        self.onOverflow = onOverflow
        state = Mutex(
            State(
                bucket: TokenBucket(
                    tokens: configuration.buttonBurst,
                    lastRefill: Date(),
                    rate: configuration.maximumButtonReportsPerSecond,
                    burst: configuration.buttonBurst
                )
            )
        )
    }

    public var isActive: Bool {
        state.withLock { $0.isActive }
    }

    public var monitoredControls: Set<UInt16> {
        state.withLock { $0.monitoredControls }
    }

    public func start(
        beforeDeviceWrite: @Sendable () async throws -> Void = {}
    ) async throws -> Int {
        let count = try await feature.buttonCount()
        guard let available = HIDPPMouseButtonSpyFeature.controlIDs(count: count) else {
            throw HIDPPMouseButtonSpyError.invalidButtonCount(UInt8(clamping: count))
        }
        let monitored = requestedControls.intersection(available)
        guard !monitored.isEmpty else {
            throw HIDPPMouseButtonSpyError.noMonitoredControls
        }

        let observerID = await feature.channel.addNotificationObserver { [weak self] report in
            self?.receive(report)
        }
        state.withLock { state in
            state.buttonCount = count
            state.monitoredControls = monitored
            state.pressed.removeAll()
            state.observerID = observerID
            state.overflowed = false
            state.isActive = true
        }

        do {
            try await feature.start(beforeWrite: beforeDeviceWrite)
            return count
        } catch {
            let cancelEvents = deactivateForCleanup()
            await feature.channel.removeNotificationObserver(observerID)
            for event in cancelEvents { onEvent(event) }
            throw error
        }
    }

    public func stop() async throws {
        let (observerID, cancelEvents) = state.withLock { state -> (UUID?, [Event]) in
            let wasActive = state.isActive
            state.isActive = false
            let observer = state.observerID
            state.observerID = nil
            let held = state.pressed.sorted()
            state.pressed.removeAll()
            let events = wasActive ? held.compactMap { eventBuilder($0, .cancel) } : []
            return (observer, events)
        }
        if let observerID {
            await feature.channel.removeNotificationObserver(observerID)
        }
        for event in cancelEvents { onEvent(event) }
        try await feature.stop()
    }

    public func abandonSynchronously() {
        let cancelEvents = deactivateForCleanup()
        for event in cancelEvents { onEvent(event) }
    }

    private func deactivateForCleanup() -> [Event] {
        state.withLock { state in
            let wasActive = state.isActive
            state.isActive = false
            state.observerID = nil
            let held = state.pressed.sorted()
            state.pressed.removeAll()
            return wasActive ? held.compactMap { eventBuilder($0, .cancel) } : []
        }
    }

    private func receive(_ report: HIDPPReport) {
        let now = Date()
        let outcome = state.withLock { state -> (events: [Event], overflow: String?) in
            guard state.isActive, !state.overflowed else { return ([], nil) }
            guard let allPressed = HIDPPMouseButtonSpyNotificationDecoder.decode(
                report,
                deviceIndex: feature.deviceIndex,
                featureIndex: feature.info.index,
                buttonCount: state.buttonCount
            ) else {
                return ([], nil)
            }
            guard state.bucket.allow(now: now) else {
                state.overflowed = true
                state.isActive = false
                let held = state.pressed.sorted()
                state.pressed.removeAll()
                let cancelEvents = held.compactMap { eventBuilder($0, .cancel) }
                return (cancelEvents, "mouse button spy notification rate exceeded")
            }

            let next = allPressed.intersection(state.monitoredControls)
            guard next != state.pressed else { return ([], nil) }
            let released = state.pressed.subtracting(next).sorted()
            let pressed = next.subtracting(state.pressed).sorted()
            state.pressed = next
            let events = released.compactMap { eventBuilder($0, .up) }
                + pressed.compactMap { eventBuilder($0, .down) }
            return (events, nil)
        }

        for event in outcome.events {
            onEvent(event)
        }
        if let overflow = outcome.overflow {
            onOverflow?(overflow)
        }
    }
}
