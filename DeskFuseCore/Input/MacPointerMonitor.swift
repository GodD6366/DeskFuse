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
        /// Shared by a physical left-down and its subsequent drag samples.
        public let leftDragPress: UInt32?

        public init(location: CGPoint, deltaX: Double, deltaY: Double, buttonChanged: Bool = false, leftDragPress: UInt32? = nil) {
            self.buttonChanged = buttonChanged
            self.leftDragPress = leftDragPress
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
        let onLeftPress: (@MainActor @Sendable (UInt32) -> Void)?
        var leftPress = CGEventSource.counterForEventType(.hidSystemState, eventType: .leftMouseDown)
        init(
            _ continuation: AsyncStream<CGPoint>.Continuation,
            _ sampleContinuation: AsyncStream<PointerSample>.Continuation,
            onLeftPress: (@MainActor @Sendable (UInt32) -> Void)?
        ) {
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
            let context = Context(continuation, sampleContinuation, onLeftPress: onLeftPress)
            guard let tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .tailAppendEventTap, options: .listenOnly,
                                              eventsOfInterest: CGEventMask(1) << CGEventType.mouseMoved.rawValue
                                                | (includeLeftDrag ? (CGEventMask(1) << CGEventType.leftMouseDragged.rawValue)
                                                    | (CGEventMask(1) << CGEventType.leftMouseDown.rawValue)
                                                    | (CGEventMask(1) << CGEventType.leftMouseUp.rawValue) : 0),
                                              callback: { _, type, event, info in
                guard let info else { return Unmanaged.passUnretained(event) }
                let context = Unmanaged<Context>.fromOpaque(info).takeUnretainedValue()
                if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                    if let tap = context.tap { CGEvent.tapEnable(tap: tap, enable: true) }
                } else if !MacSyntheticInput.isSynthetic(
                    userData: event.getIntegerValueField(.eventSourceUserData),
                    sourcePID: event.getIntegerValueField(.eventSourceUnixProcessID)
                ) {
                    let location = event.location
                    let dx = event.getDoubleValueField(.mouseEventDeltaX)
                    let dy = event.getDoubleValueField(.mouseEventDeltaY)
                    if type == .leftMouseDown {
                        let press = CGEventSource.counterForEventType(.hidSystemState, eventType: .leftMouseDown)
                        context.leftPress = press
                        if let onLeftPress = context.onLeftPress {
                            DispatchQueue.main.async { onLeftPress(press) }
                        }
                    }
                    context.continuation.yield(location)
                    context.sampleContinuation.yield(PointerSample(location: location, deltaX: dx, deltaY: dy,
                        buttonChanged: type == .leftMouseDown || type == .leftMouseUp,
                        leftDragPress: type == .leftMouseDown || type == .leftMouseDragged ? context.leftPress : nil))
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
