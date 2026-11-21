import Foundation

public enum InputExecutionCommand: Sendable {
    case bind(InputSession)
    case permission(Bool)
    case grant(InputLease, ttl: UInt64)
    case renew(InputLease, ttl: UInt64)
    case motion(MotionSample, InputLease)
    case reliable(ReliableInput, sequence: UInt64, InputLease)
    case revoke(InputRevocation)
}

/// Created and accessed only on the execution thread. The sink must track
/// potentially submitted downs independently of the model, since a batch can
/// fail after a press but before its release. Emergency release is best-effort
/// at the OS boundary and MUST report failure rather than claim delivery.
public protocol InputBatchSink: AnyObject {
    func apply(_ injections: [InputInjection]) throws
    func emergencyRelease() -> String?
    func fenceMotion()
}
public extension InputBatchSink { func fenceMotion() {} }

public struct InputExecutionObservation: Sendable {
    public let result: InputResult
    public let sinkAcceptedInjections: Int
    public let failure: String?
    public let uptimeMilliseconds: UInt64
}

/// One dedicated Thread owns model AND sink. Producers enqueue only value
/// commands; no OS call/network/actor wait is performed while the queue is locked.
/// Timer uses a monotonic DispatchTime timeout, independent of wall-clock jumps.
public final class InputExecutionThread: @unchecked Sendable {
    public static let maximumQueuedCommands = 128
    private let state = ExecutionQueue()
    private let thread: Thread

    public init(localTarget: DeviceID, makeSink: @escaping @Sendable () throws -> any InputBatchSink) {
        let state = state
        thread = Thread {
            var receiver = InputReceiver(localTarget: localTarget)
            let sink: any InputBatchSink
            do { sink = try makeSink() }
            catch {
                state.finish(failure: "sink setup: \(error)")
                return
            }
            defer {
                let result = receiver.revoke(.agentDied)
                var failure: String?
                do { try sink.apply(result.injections) } catch { failure = "shutdown release: \(error)" }
                if let emergency = sink.emergencyRelease() { failure = [failure, emergency].compactMap { $0 }.joined(separator: "; ") }
                state.observe(result, submitted: failure == nil ? result.injections.count : 0, failure: failure)
                state.finish(failure: failure)
            }
            while true {
                _ = state.wake.wait(timeout: .now() + .milliseconds(10))
                let batch = state.take()
                if let reason = batch.stop {
                    let result = receiver.revoke(reason)
                    do { try sink.apply(result.injections); state.observe(result, submitted: result.injections.count, failure: nil) }
                    catch { state.observe(result, submitted: 0, failure: "revoke: \(error)") }
                    return
                }
                for command in batch.commands {
                    if state.isStopping { break }
                    let now = Self.now
                    let result: InputResult
                    switch command {
                    case let .bind(session): result = receiver.bindAuthenticatedSession(session, now: now)
                    case let .permission(granted): result = receiver.setPermission(granted, now: now)
                    case let .grant(lease, ttl): result = receiver.grant(lease, ttl: ttl, now: now)
                    case let .renew(lease, ttl): result = receiver.renew(lease, ttl: ttl, now: now)
                    case let .motion(sample, lease): result = receiver.receiveMotion(sample, binding: lease, now: now)
                    case let .reliable(input, sequence, lease): result = receiver.receiveReliable(input, sequence: sequence, binding: lease, now: now)
                    case let .revoke(reason): result = receiver.revoke(reason)
                    }
                    do {
                        if result.disposition == .accepted {
                            switch command { case .bind, .grant: sink.fenceMotion(); default: break }
                        }
                        try sink.apply(result.injections)
                        if case .revoked = result.disposition { sink.fenceMotion() }
                        state.observe(result, submitted: result.injections.count, failure: nil)
                    }
                    catch {
                        let revoked = receiver.revoke(.emergency)
                        let emergency = sink.emergencyRelease()
                        state.observe(revoked, submitted: 0, failure: ["sink failure: \(error)", emergency].compactMap { $0 }.joined(separator: "; "))
                        state.stop(.emergency)
                        return
                    }
                }
                let tick = receiver.tick(now: Self.now)
                do {
                    try sink.apply(tick.injections)
                    if case .revoked = tick.disposition { sink.fenceMotion() }
                    if !tick.injections.isEmpty || tick.disposition != .ignored { state.observe(tick, submitted: tick.injections.count, failure: nil) }
                } catch {
                    state.observe(receiver.revoke(.emergency), submitted: 0, failure: "timer sink failure: \(error)")
                    state.stop(.emergency)
                    return
                }
            }
        }
        thread.name = "DeskFuse v2 input execution"
        thread.qualityOfService = .userInteractive
        thread.start()
    }
    deinit { state.stop(.agentDied) }
    @discardableResult public func submit(_ command: InputExecutionCommand) -> Bool { state.submit(command) }
    public func stop() { state.stop(.agentDied) }
    public var isStopped: Bool { state.finished }
    public var terminalFailure: String? { state.terminalFailure }
    public var peakQueuedCommands: Int { state.peak }
    public var droppedObservations: Int { state.dropped }
    public func drainObservations() -> [InputExecutionObservation] { state.drain() }
    public func waitUntilStopped() async {
        while !state.finished { try? await Task.sleep(for: .milliseconds(10)) }
    }
    private static var now: UInt64 { DispatchTime.now().uptimeNanoseconds / 1_000_000 }
}

private final class ExecutionQueue: @unchecked Sendable {
    let wake = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var commands: [InputExecutionCommand] = []
    private var observations: [InputExecutionObservation] = []
    private var stopping: InputRevocation?
    private var done = false
    private var failure: String?
    private var highWater = 0
    private var lost = 0
    private var signalled = false
    var finished: Bool { lock.withLock { done } }
    var isStopping: Bool { lock.withLock { stopping != nil } }
    var terminalFailure: String? { lock.withLock { failure } }
    var peak: Int { lock.withLock { highWater } }
    var dropped: Int { lock.withLock { lost } }
    func submit(_ command: InputExecutionCommand) -> Bool {
        lock.withLock {
            guard !done, stopping == nil else { return false }
            guard commands.count < InputExecutionThread.maximumQueuedCommands else {
                commands.removeAll(); stopping = .queueOverflow; failure = "input command queue overflow"
                signal()
                return false
            }
            commands.append(command)
            highWater = max(highWater, commands.count)
            signal()
            return true
        }
    }
    func take() -> (commands: [InputExecutionCommand], stop: InputRevocation?) {
        lock.withLock {
            let pending = commands
            commands = []
            signalled = false
            return (pending, stopping)
        }
    }
    func stop(_ reason: InputRevocation) {
        lock.withLock {
            guard !done else { return }
            stopping = stopping ?? reason
            commands.removeAll()
            signal()
        }
    }
    func finish(failure: String?) {
        lock.withLock { done = true; commands.removeAll(); self.failure = failure ?? self.failure }
    }
    func observe(_ result: InputResult, submitted: Int, failure: String?) {
        lock.withLock {
            if observations.count == 128 { observations.removeFirst(); lost += 1 }
            observations.append(InputExecutionObservation(result: result, sinkAcceptedInjections: submitted, failure: failure,
                                                          uptimeMilliseconds: DispatchTime.now().uptimeNanoseconds / 1_000_000))
            if let failure { self.failure = failure }
        }
    }
    func drain() -> [InputExecutionObservation] { lock.withLock { let result = observations; observations.removeAll(); return result } }
    private func signal() { if !signalled { signalled = true; wake.signal() } }
}
