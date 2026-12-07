import Foundation

/// Phase 0A model types, not a frozen wire format or an authentication implementation.
public struct DeviceID: Hashable, Sendable {
    public let spkiSHA256: [UInt8]

    public init(spkiSHA256: [UInt8]) throws {
        guard spkiSHA256.count == 32 else { throw InputFault.invalidIdentity }
        self.spkiSHA256 = spkiSHA256
    }
}

public struct InputSession: Equatable, Sendable {
    public let id: UUID
    public let generation: UInt64
    public let controller: DeviceID
    public let target: DeviceID

    public init(id: UUID, generation: UInt64, controller: DeviceID, target: DeviceID) {
        self.id = id
        self.generation = generation
        self.controller = controller
        self.target = target
    }
}

public struct InputLease: Equatable, Sendable {
    public let id: UUID
    public let session: InputSession
    public let displayID: String
    public let topologyGeneration: UInt64

    public init(id: UUID, session: InputSession, displayID: String, topologyGeneration: UInt64) {
        self.id = id
        self.session = session
        self.displayID = displayID
        self.topologyGeneration = topologyGeneration
    }
}

public struct MotionTotals: Equatable, Sendable {
    public var dx: Double
    public var dy: Double
    public var scrollX: Double
    public var scrollY: Double

    public init(dx: Double = 0, dy: Double = 0, scrollX: Double = 0, scrollY: Double = 0) {
        self.dx = dx
        self.dy = dy
        self.scrollX = scrollX
        self.scrollY = scrollY
    }

    public static let zero = MotionTotals()

    // Provisional PoC safety bounds; units and production limits belong to Phase 0B.
    var isValid: Bool {
        [dx, dy, scrollX, scrollY].allSatisfy { $0.isFinite && abs($0) <= 1_000_000_000 }
    }

    func subtracting(_ other: Self) -> Self {
        Self(dx: dx - other.dx, dy: dy - other.dy,
             scrollX: scrollX - other.scrollX, scrollY: scrollY - other.scrollY)
    }
}

public struct InputAnchor: Equatable, Sendable {
    public let x: Double
    public let y: Double

    public init(x: Double, y: Double) {
        self.x = x
        self.y = y
    }

    var isValid: Bool { x.isFinite && y.isFinite && abs(x) <= 1_000_000 && abs(y) <= 1_000_000 }
}

/// Includes USB HID keyboard usages (modifiers are ordinary usages) and mouse buttons.
public enum InputControl: Hashable, Sendable {
    case key(page: UInt16, usage: UInt16)
    case button(UInt8)

    static let macAuxPage: UInt16 = 0xFF01
    static let appleFn = Self.key(page: 0xFF, usage: 0x03)

    var isValid: Bool {
        if self == Self.appleFn { return true }
        switch self {
        case let .key(page, usage): return (page == Self.macAuxPage && usage <= 23) || page == 0x07 && (0x04...0xE7).contains(usage)
        case let .button(index): return index < 32
        }
    }

    var sortKey: UInt32 {
        switch self {
        case let .key(page, usage): UInt32(page) << 16 | UInt32(usage)
        case let .button(index): 0xFFFF_0000 | UInt32(index)
        }
    }

    var isModifier: Bool {
        if self == Self.appleFn { return true }
        guard case let .key(page, usage) = self else { return false }
        return page == 7 && (0xE0...0xE7).contains(usage)
    }
}

/// What the trackpad did, as recognized on the source Mac. The receiver decides
/// how its own OS performs it; nothing here names a shortcut.
public enum TrackpadEvent: Equatable, Sendable {
    public enum Direction: UInt8, Sendable { case left = 1, right, up, down }
    public enum Phase: UInt8, Sendable { case began = 1, changed, ended }
    /// Brackets the continuous scroll deltas of one two-finger scroll or its momentum.
    public enum ScrollPhase: UInt8, Sendable { case began = 1, ended, momentumBegan, momentumEnded }
    /// Three/four-finger swipe, by the direction the fingers travelled.
    case swipe(Direction)
    /// Thumb and three fingers moving apart / together.
    case spread, pinch
    case swipeFromRightEdge
    case threeFingerTap
    /// Two-finger double tap.
    case smartMagnify
    /// Two-finger pinch; delta is the magnification change (+ grows).
    case magnify(Phase, Double)
    case scrollPhase(ScrollPhase)

    var isValid: Bool {
        if case let .magnify(_, delta) = self { return delta.isFinite && abs(delta) <= 10 }
        return true
    }
}

public enum SemanticInput: Equatable, Sendable {
    case press(InputControl)
    case release(InputControl)
    case keyRepeat(InputControl)
    case discreteScroll(x: Double, y: Double)
    case mouseIntent(MouseIntentEvent)
    case trackpad(TrackpadEvent)

    var isValid: Bool {
        switch self {
        case let .press(control), let .release(control): control.isValid
        case let .keyRepeat(control):
            if case .key = control { control.isValid && control != .appleFn } else { false }
        case let .discreteScroll(x, y):
            x.isFinite && y.isFinite && abs(x) <= 1_000_000 && abs(y) <= 1_000_000
        case let .mouseIntent(event): (try? event.validate()) != nil
        case let .trackpad(event): event.isValid
        }
    }
}

public struct MotionSample: Equatable, Sendable {
    public let epoch: UInt64
    public let sequence: UInt64
    public let totals: MotionTotals

    public init(epoch: UInt64, sequence: UInt64, totals: MotionTotals) {
        self.epoch = epoch
        self.sequence = sequence
        self.totals = totals
    }

    var isValid: Bool { epoch > 0 && epoch < UInt64.max && sequence > 0 && sequence < UInt64.max && totals.isValid }
}

public enum ReliableInput: Equatable, Sendable {
    case enter(epoch: UInt64, anchor: InputAnchor, held: Set<InputControl>)
    case transition(final: MotionSample, nextEpoch: UInt64, anchor: InputAnchor, event: SemanticInput)
    case snapshot(MotionSample)
    case leave(final: MotionSample, anchor: InputAnchor)
    case reset
}

/// One ordered, indivisible batch. A future native sink must either apply the entire
/// batch on its input thread, or revoke and release; never silently drop a KeyUp.
public enum InputInjection: Equatable, Sendable {
    case motion(MotionTotals)
    case anchor(InputAnchor)
    case semantic(SemanticInput)
}

public enum InputFault: String, Error, Sendable {
    case invalidIdentity, invalidSession, invalidLease, permissionDenied, controllerBusy
    case leaseReused, sessionExhausted, invalidTTL, clockRegression
    case bindingMismatch, inactiveLease, invalidPayload, invalidSequence, invalidState
    case inconsistentFinalSample, futureMotionLimit, futureMotionExpired
}

public enum InputRevocation: String, Sendable {
    case expired, disconnected, permissionRevoked, agentDied, emergency
    case pathChanged, topologyChanged, queueOverflow, protocolViolation, reset, leave, clockRegression
    /// A temporary macOS Secure Event Input gate (password fields). The lease
    /// must end, but the device session and authorization stay intact.
    case secureInput
}

public enum InputDisposition: Equatable, Sendable {
    case accepted
    case ignored
    case buffered
    case rejected(InputFault)
    case revoked(InputRevocation)
}

public struct InputResult: Equatable, Sendable {
    public let disposition: InputDisposition
    public let injections: [InputInjection]
    public let requestsSnapshot: Bool

    public init(_ disposition: InputDisposition, injections: [InputInjection] = [], requestsSnapshot: Bool = false) {
        self.disposition = disposition
        self.injections = injections
        self.requestsSnapshot = requestsSnapshot
    }
}
