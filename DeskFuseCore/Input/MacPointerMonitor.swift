import CoreGraphics
import Foundation
import Synchronization

/// Listen-only pointer feed for edge crossing. It never consumes or delays local
/// events; it reports each cursor move as it happens, so a crossing is decided
/// on the event that reaches the edge instead of on the next poll.
public final class MacPointerMonitor: Sendable {
    public let locations: AsyncStream<CGPoint>
    /// CFRunLoopStop is safe from any thread.
    private struct Loop: @unchecked Sendable { let value: CFRunLoop }
    private struct State { var stopped = false; var loop: Loop? }
    private final class Shared: Sendable { let state = Mutex(State()) }
    private let shared = Shared()

    private final class Context {
        let continuation: AsyncStream<CGPoint>.Continuation
        var tap: CFMachPort?
        init(_ continuation: AsyncStream<CGPoint>.Continuation) { self.continuation = continuation }
    }

    public init() {
        let (stream, continuation) = AsyncStream.makeStream(of: CGPoint.self, bufferingPolicy: .bufferingNewest(1))
        locations = stream
        let shared = shared
        let thread = Thread {
            defer { continuation.finish() }
            let context = Context(continuation)
            guard let tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .tailAppendEventTap, options: .listenOnly,
                                              eventsOfInterest: CGEventMask(1) << CGEventType.mouseMoved.rawValue,
                                              callback: { _, type, event, info in
                guard let info else { return Unmanaged.passUnretained(event) }
                let context = Unmanaged<Context>.fromOpaque(info).takeUnretainedValue()
                if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                    if let tap = context.tap { CGEvent.tapEnable(tap: tap, enable: true) }
                } else {
                    context.continuation.yield(event.location)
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
