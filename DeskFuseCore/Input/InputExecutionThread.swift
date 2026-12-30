import Foundation

public enum InputExecutionCommand: Sendable {
    case bind(InputSession)
    case permission(Bool)
    case grant(InputLease, ttl: UInt64)
    case renew(InputLease, ttl: UInt64)
    case screenLockChanged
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
    public let reliableSequence: UInt64?
    public let leaseID: UUID?
}

struct InputExecutionLeaseSnapshot: Sendable {
    let lease: InputLease
    let deadline: UInt64
    let hasHeldInput: Bool
}

/// One dedicated Thread owns model AND sink. Producers enqueue only value
/// commands; no OS call/network/actor wait is performed while the queue is locked.
/// Timer uses a monotonic DispatchTime timeout, independent of wall-clock jumps.
public final class InputExecutionThread: @unchecked Sendable {
    public static let maximumQueuedCommands = 128
    private let state = ExecutionQueue()
    private let thread: Thread
    private let clock: @Sendable () -> UInt64

    public convenience init(localTarget: DeviceID, makeSink: @escaping @Sendable () throws -> any InputBatchSink) {
        self.init(localTarget: localTarget, clock: { NativePairingClock.milliseconds }, makeSink: makeSink)
    }

    init(localTarget: DeviceID, clock: @escaping @Sendable () -> UInt64, makeSink: @escaping @Sendable () throws -> any InputBatchSink) {
        self.clock = clock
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
                // Every acknowledged command settles even if stop, overflow
                // or a prior sink failure abandons the remainder of this batch.
                defer { for pending in batch.commands { pending.complete(nil) } }
                for pending in batch.commands {
                    if state.isStopping { break }
                    let command = pending.command
                    let (result, now) = state.leaseSnapshot.withLock { snapshot in
                        let now = clock()
                        let result: InputResult
                        switch command {
                        case let .bind(session): result = receiver.bindAuthenticatedSession(session, now: now)
                        case let .permission(granted): result = receiver.setPermission(granted, now: now)
                        case let .grant(lease, ttl): result = receiver.grant(lease, ttl: ttl, now: now)
                        case let .renew(lease, ttl): result = receiver.renew(lease, ttl: ttl, now: now)
                        case .screenLockChanged: result = receiver.screenLockChanged(now: now)
                        case let .motion(sample, lease): result = receiver.receiveMotion(sample, binding: lease, now: now)
                        case let .reliable(input, sequence, lease): result = receiver.receiveReliable(input, sequence: sequence, binding: lease, now: now)
                        case let .revoke(reason): result = receiver.revoke(reason)
                        }
                        snapshot = receiver.lease.map { .init(lease: $0, deadline: receiver.leaseDeadline, hasHeldInput: !receiver.held.isEmpty) }
                        return (result, now)
                    }
                    do {
                        if result.disposition == .accepted {
                            switch command { case .bind, .grant, .screenLockChanged: sink.fenceMotion(); default: break }
                        }
                        try sink.apply(result.injections)
                        if case .revoked = result.disposition { sink.fenceMotion() }
                        let reliable: (UInt64, UUID)?
                        if case let .reliable(_, sequence, lease) = command, result.disposition == .accepted { reliable = (sequence, lease.id) }
                        else { reliable = nil }
                        let receipt = state.observe(result, submitted: result.injections.count, failure: nil, at: now, reliable: reliable)
                        pending.complete(receipt)
                    }
                    catch {
                        let revoked = receiver.revoke(.emergency)
                        let emergency = sink.emergencyRelease()
                        let receipt = state.observe(revoked, submitted: 0, failure: ["sink failure: \(error)", emergency].compactMap { $0 }.joined(separator: "; "), at: now)
                        pending.complete(receipt)
                        state.stop(.emergency)
                        return
                    }
                }
                let tick = state.leaseSnapshot.withLock { snapshot in
                    let result = receiver.tick(now: clock())
                    if receiver.lease == nil { snapshot = nil }
                    return result
                }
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
    @discardableResult public func submit(_ command: InputExecutionCommand) -> Bool { state.submit(QueuedInputCommand(command)) }
    /// An internal thread/sink receipt, NOT an OS delivery acknowledgement.
    /// nil means setup/stop/overflow discarded the command. Cancellation does
    /// not undo a potentially executed grant; its owner must revoke/stop it.
    public func execute(_ command: InputExecutionCommand) async -> InputExecutionObservation? {
        guard !Task.isCancelled else { return nil }
        return await withCheckedContinuation { completion in
            let pending = QueuedInputCommand(command) { completion.resume(returning: $0) }
            _ = state.submit(pending)
        }
    }
    public func stop() { state.stop(.agentDied) }
    public var isStopped: Bool { state.finished }
    public var terminalFailure: String? { state.terminalFailure }
    public var peakQueuedCommands: Int { state.peak }
    public var droppedObservations: Int { state.dropped }
    public func drainObservations() -> [InputExecutionObservation] { state.drain() }
    public func waitUntilStopped() async {
        while !state.finished { try? await Task.sleep(for: .milliseconds(10)) }
    }
    var activeLeaseSnapshot: InputExecutionLeaseSnapshot? {
        guard !state.isStopping, !state.finished else { return nil }
        return state.leaseSnapshot.withLock { snapshot in
            guard let snapshot, clock() < snapshot.deadline else { return nil }
            return snapshot
        }
    }
}

private final class QueuedInputCommand: Sendable {
    let command: InputExecutionCommand
    private let completion: Mutex<(@Sendable (InputExecutionObservation?) -> Void)?>
    init(_ command: InputExecutionCommand, completion: (@Sendable (InputExecutionObservation?) -> Void)? = nil) {
        self.command = command; self.completion = Mutex(completion)
    }
    func complete(_ receipt: InputExecutionObservation?) {
        let callback = completion.withLock { value in let held = value; value = nil; return held }
        callback?(receipt)
    }
}

private final class ExecutionQueue: @unchecked Sendable {
    let wake = DispatchSemaphore(value: 0)
    let leaseSnapshot = Mutex<InputExecutionLeaseSnapshot?>(nil)
    private let lock = NSLock()
    private var commands: [QueuedInputCommand] = []
    private var observations: [InputExecutionObservation?] = Array(repeating: nil, count: 128)
    private var obsHead = 0
    private var obsCount = 0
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
    func submit(_ pending: QueuedInputCommand) -> Bool {
        var abandoned: [QueuedInputCommand] = []
        let accepted = lock.withLock {
            guard !done, stopping == nil else { return false }
            guard commands.count < InputExecutionThread.maximumQueuedCommands else {
                abandoned = commands; commands.removeAll(); stopping = .queueOverflow; failure = "input command queue overflow"
                signal()
                return false
            }
            commands.append(pending)
            highWater = max(highWater, commands.count)
            signal()
            return true
        }
        // Continuations/callbacks never run under the execution queue's lock.
        for pending in abandoned { pending.complete(nil) }
        if !accepted { pending.complete(nil) }
        return accepted
    }
    func take() -> (commands: [QueuedInputCommand], stop: InputRevocation?) {
        lock.withLock {
            let pending = commands
            commands = []
            signalled = false
            return (pending, stopping)
        }
    }
    func stop(_ reason: InputRevocation) {
        let abandoned: [QueuedInputCommand] = lock.withLock {
            guard !done else { return [] }
            stopping = stopping ?? reason
            let pending = commands; commands.removeAll()
            signal()
            return pending
        }
        for pending in abandoned { pending.complete(nil) }
    }
    func finish(failure: String?) {
        let abandoned = lock.withLock {
            done = true
            let pending = commands; commands.removeAll(); self.failure = failure ?? self.failure
            return pending
        }
        for pending in abandoned { pending.complete(nil) }
    }
    @discardableResult func observe(_ result: InputResult, submitted: Int, failure: String?, at instant: UInt64? = nil, reliable: (UInt64, UUID)? = nil) -> InputExecutionObservation {
        let observation = InputExecutionObservation(result: result, sinkAcceptedInjections: submitted, failure: failure,
                                                    uptimeMilliseconds: instant ?? NativePairingClock.milliseconds,
                                                    reliableSequence: reliable?.0, leaseID: reliable?.1)
        lock.withLock {
            if obsCount == 128 {
                observations[obsHead] = observation
                obsHead = (obsHead + 1) & 127
                lost += 1
            } else {
                observations[(obsHead + obsCount) & 127] = observation
                obsCount += 1
            }
            if let failure { self.failure = failure }
        }
        return observation
    }
    func drain() -> [InputExecutionObservation] {
        lock.withLock {
            guard obsCount > 0 else { return [] }
            var result: [InputExecutionObservation] = []
            result.reserveCapacity(obsCount)
            for i in 0..<obsCount {
                let idx = (obsHead + i) & 127
                if let item = observations[idx] {
                    result.append(item)
                    observations[idx] = nil
                }
            }
            obsHead = 0
            obsCount = 0
            return result
        }
    }
    private func signal() { if !signalled { signalled = true; wake.signal() } }
}
