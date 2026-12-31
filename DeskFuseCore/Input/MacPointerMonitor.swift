import CoreGraphics
import Foundation

/// Listen-only pointer feed for edge crossing. It never consumes or delays local
/// events; it reports each cursor move as it happens, so a crossing is decided
/// on the event that reaches the edge instead of on the next poll.
public final class MacPointerMonitor: Sendable {
    public struct PointerSample: Equatable, Sendable {
        public let location: CGPoint
        public let deltaX: Double
        public let deltaY: Double
        public let buttonChanged: Bool
        /// Physical press when sampled, including held motion reported as mouseMoved.
        public let leftDragPress: UInt32?
        /// Same-press origin survives coalescing a fast push into a stationary edge sample.
        public let leftDragOrigin: CGPoint?
        /// Distinguish a native drag sample from a held move in edge diagnostics.
        public let isDraggedEvent: Bool

        public init(location: CGPoint, deltaX: Double, deltaY: Double, buttonChanged: Bool = false,
                    leftDragPress: UInt32? = nil, isDraggedEvent: Bool = false, leftDragOrigin: CGPoint? = nil) {
            self.buttonChanged = buttonChanged
            self.isDraggedEvent = isDraggedEvent
            self.leftDragPress = leftDragPress
            self.leftDragOrigin = leftDragOrigin
            self.location = location
            self.deltaX = deltaX
            self.deltaY = deltaY
        }
    }

    public let locations: AsyncStream<CGPoint>
    public let samples: AsyncStream<PointerSample>
    /// CFRunLoopStop is safe from any thread.
    private struct Loop: @unchecked Sendable { let value: CFRunLoop }
    private struct State { var stopped = false; var loop: Loop? }
    private final class Shared: Sendable { let state = Mutex(State()) }
    private let shared = Shared()

    private final class Context {
        let continuation: AsyncStream<CGPoint>.Continuation
        let sampleContinuation: AsyncStream<PointerSample>.Continuation
        var tap: CFMachPort?
        var leftDown: (press: UInt32, location: CGPoint)?
        let includeLeftDrag: Bool
        let onLeftPress: (@MainActor @Sendable (UInt32) -> Void)?
        init(
            _ continuation: AsyncStream<CGPoint>.Continuation,
            _ sampleContinuation: AsyncStream<PointerSample>.Continuation,
            includeLeftDrag: Bool,
            onLeftPress: (@MainActor @Sendable (UInt32) -> Void)?
        ) {
            self.includeLeftDrag = includeLeftDrag
            self.onLeftPress = onLeftPress
            self.continuation = continuation
            self.sampleContinuation = sampleContinuation
        }
    }

    /// `includeLeftDrag`: also report motion while the left button is down. A Finder file drag moves the pointer as
    /// `leftMouseDragged` events, so edge crossing for a carried drag can only be seen with this on. Callers still
    /// gate the crossing itself (`FileDragGate`), so ordinary window drags and selections never cross.
    /// Deliver the press independently of the coalesced motion stream. A fast
    /// drag can replace the down sample before the main actor consumes it.
    public init(includeLeftDrag: Bool = false, onLeftPress: (@MainActor @Sendable (UInt32) -> Void)? = nil) {
        let (stream, continuation) = AsyncStream.makeStream(of: CGPoint.self, bufferingPolicy: .bufferingNewest(1))
        let (sampleStream, sampleContinuation) = AsyncStream.makeStream(of: PointerSample.self, bufferingPolicy: .bufferingNewest(1))
        locations = stream
        samples = sampleStream
        let shared = shared
        let thread = Thread {
            defer {
                continuation.finish()
                sampleContinuation.finish()
            }
            let context = Context(continuation, sampleContinuation, includeLeftDrag: includeLeftDrag, onLeftPress: onLeftPress)
            guard let tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .tailAppendEventTap, options: .listenOnly,
                                              eventsOfInterest: CGEventMask(1) << CGEventType.mouseMoved.rawValue
                                                | (includeLeftDrag ? (CGEventMask(1) << CGEventType.leftMouseDragged.rawValue)
                                                    | (CGEventMask(1) << CGEventType.leftMouseDown.rawValue)
                                                    | (CGEventMask(1) << CGEventType.leftMouseUp.rawValue) : 0),
                                              callback: { _, type, event, info in
                guard let info else { return Unmanaged.passUnretained(event) }
                let context = Unmanaged<Context>.fromOpaque(info).takeUnretainedValue()
                if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                    context.leftDown = nil
                    if let tap = context.tap { CGEvent.tapEnable(tap: tap, enable: true) }
                } else if !MacSyntheticInput.isSynthetic(
                    userData: event.getIntegerValueField(.eventSourceUserData),
                    sourcePID: event.getIntegerValueField(.eventSourceUnixProcessID)
                ) {
                    let location = event.location
                    let dx = event.getDoubleValueField(.mouseEventDeltaX)
                    let dy = event.getDoubleValueField(.mouseEventDeltaY)
                    // A missing down or a counter read too early in that callback
                    // must not mislabel every later drag sample with the previous press.
                    let heldMove = type == .mouseMoved && context.includeLeftDrag &&
                        CGEventSource.buttonState(.hidSystemState, button: .left)
                    let press = type == .leftMouseDown || type == .leftMouseDragged || heldMove
                        ? CGEventSource.counterForEventType(.hidSystemState, eventType: .leftMouseDown) : nil
                    if type == .leftMouseDown, let press {
                        context.leftDown = (press, location)
                        if let onLeftPress = context.onLeftPress {
                            DispatchQueue.main.async { onLeftPress(press) }
                        }
                    } else if press == nil || context.leftDown?.press != press {
                        context.leftDown = nil
                    }
                    context.continuation.yield(location)
                    context.sampleContinuation.yield(PointerSample(location: location, deltaX: dx, deltaY: dy,
                        buttonChanged: type == .leftMouseDown || type == .leftMouseUp,
                        leftDragPress: press, isDraggedEvent: type == .leftMouseDragged,
                        leftDragOrigin: context.leftDown?.location))
                }
                return Unmanaged.passUnretained(event)
            }, userInfo: Unmanaged.passUnretained(context).toOpaque()),
                  let source = CFMachPortCreateRunLoopSource(nil, tap, 0) else { return }
            context.tap = tap
            guard let loop = CFRunLoopGetCurrent() else { return }
            CFRunLoopAddSource(loop, source, .commonModes)
            CGEvent.tapEnable(tap: tap, enable: true)
            let stopped = shared.state.withLock { value in
                if !value.stopped { value.loop = Loop(value: loop) }
                return value.stopped
            }
            if !stopped { withExtendedLifetime(context) { CFRunLoopRun() } }
            CGEvent.tapEnable(tap: tap, enable: false)
            CFRunLoopRemoveSource(loop, source, .commonModes); CFMachPortInvalidate(tap)
        }
        thread.name = "DeskFuse v2 pointer monitor"; thread.qualityOfService = .userInteractive; thread.start()
    }

    deinit { stop() }

    public func stop() {
        let loop = shared.state.withLock { value in value.stopped = true; return value.loop }
        if let loop { CFRunLoopStop(loop.value) }
    }
}
