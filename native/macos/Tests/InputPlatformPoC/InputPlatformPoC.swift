import CoreGraphics
import DeskFuseCore
import Foundation
import Synchronization

private final class InspectionLog: Sendable {
    struct Storage {
        var held: Set<InputControl> = []
        var nativeEvents = 0
        var marked = true
        var presses = 0
        var releases = 0
        var emergencyCalls = 0
        var threads: Set<UInt64> = []
    }
    let storage = Mutex(Storage())
    let pause: Bool
    let resume = DispatchSemaphore(value: 0)
    init(pause: Bool) { self.pause = pause }
}
private final class NativeInspectionSink: InputBatchSink {
    private let builder: MacInputEventBuilder
    private let log: InspectionLog
    init(_ log: InspectionLog) throws {
        self.log = log
        builder = try MacInputEventBuilder(bounds: CGRect(x: -100, y: 0, width: 200, height: 100), initialLocation: .zero)
    }
    func apply(_ injections: [InputInjection]) throws {
        guard !injections.isEmpty else { return }
        log.storage.withLock {
            var thread: UInt64 = 0; pthread_threadid_np(nil, &thread); $0.threads.insert(thread)
        }
        let events = try builder.prepare(injections)
        var pressed = false
        log.storage.withLock {
            $0.nativeEvents += events.count
            $0.marked = $0.marked && events.allSatisfy { $0.event.getIntegerValueField(.eventSourceUserData) == MacInputEventBuilder.syntheticMarker }
            for event in events {
                if case let .press(control) = event.mutation { $0.held.insert(control); $0.presses += 1; pressed = true }
                if case let .release(control) = event.mutation { $0.held.remove(control); $0.releases += 1 }
            }
        }
        if pressed, log.pause { _ = log.resume.wait(timeout: .now() + .seconds(2)) }
        // Intentionally never CGEvent.post: no user input or desktop side effect.
    }
    func emergencyRelease() -> String? { log.storage.withLock { $0.held.removeAll(); $0.emergencyCalls += 1 }; return nil }
    func fenceMotion() { builder.fenceMotion() }
}
private struct TrialReport: Encodable {
    let scenario: String
    let passed: Bool
    let nativeEventsConstructed: Int
    let workerThreads: Int
    let releasesConstructed: Int
    let peakQueuedCommands: Int
    let stopped: Bool
    let allEventsMarked: Bool
    let terminalFailure: String?
    let dispositions: [String]
}

@main
private struct InputPlatformPoC {
    static func main() async throws {
        let target = try DeviceID(spkiSHA256: Array(repeating: 21, count: 32))
        let controller = try DeviceID(spkiSHA256: Array(repeating: 22, count: 32))
        var reports: [TrialReport] = []
        for scenario in ["idleExpiry", "disconnect", "queueOverflow", "unsupportedKey"] {
            let log = InspectionLog(pause: scenario == "queueOverflow")
            let executor = InputExecutionThread(localTarget: target) { try NativeInspectionSink(log) }
            let session = InputSession(id: UUID(), generation: 1, controller: controller, target: target)
            let lease = InputLease(id: UUID(), session: session, displayID: "platform-construction-probe", topologyGeneration: 1)
            executor.submit(.bind(session)); executor.submit(.permission(true)); executor.submit(.grant(lease, ttl: scenario == "idleExpiry" ? 80 : 2000))
            let key = InputControl.key(page: 7, usage: scenario == "unsupportedKey" ? 0xA0 : 4)
            executor.submit(.reliable(.enter(epoch: 1, anchor: .init(x: 10, y: 10), held: [.key(page: 7, usage: 225), key]), sequence: 1, lease))
            if scenario != "unsupportedKey" {
                let deadline = ContinuousClock.now.advanced(by: .seconds(2))
                while log.storage.withLock({ $0.presses == 0 }), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
            }
            if scenario == "disconnect" { executor.submit(.revoke(.disconnected)) }
            if scenario == "queueOverflow" {
                for _ in 0...InputExecutionThread.maximumQueuedCommands { executor.submit(.renew(lease, ttl: 2000)) }
                log.resume.signal()
            }
            let deadline = ContinuousClock.now.advanced(by: .seconds(2))
            while !executor.isStopped && log.storage.withLock({ $0.releases < 2 }), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
            executor.stop()
            await executor.waitUntilStopped()
            let logResult = log.storage.withLock { $0 }
            let dispositions = executor.drainObservations().map { String(describing: $0.result.disposition) }
            let valid: Bool
            switch scenario {
            case "idleExpiry": valid = dispositions.contains { $0.contains("expired") } && logResult.releases == 2
            case "disconnect": valid = dispositions.contains { $0.contains("disconnected") } && logResult.releases == 2
            case "queueOverflow": valid = executor.terminalFailure?.contains("overflow") == true && logResult.releases == 2
            default: valid = executor.terminalFailure?.contains("unsupportedKey") == true && logResult.nativeEvents == 0
            }
            reports.append(TrialReport(scenario: scenario, passed: valid && logResult.held.isEmpty && logResult.threads.count == 1 && logResult.marked,
                                       nativeEventsConstructed: logResult.nativeEvents, workerThreads: logResult.threads.count,
                                       releasesConstructed: logResult.releases, peakQueuedCommands: executor.peakQueuedCommands,
                                       stopped: executor.isStopped, allEventsMarked: logResult.marked,
                                       terminalFailure: executor.terminalFailure, dispositions: dispositions))
        }
        let output: [String: Any] = ["scope": "native-CGEvent-construction-and-input-thread", "passed": reports.allSatisfy(\.passed),
                                     "scenarios": try JSONSerialization.jsonObject(with: JSONEncoder().encode(reports)),
                                     "osEventsPosted": false, "globalInputCaptured": false, "accessibilityPrompted": false,
                                     "realTargetDeliveryVerified": false, "protocolFrozen": false,
                                     "postEventPermissionPreflight": CGPreflightPostEventAccess()]
        FileHandle.standardOutput.write(try JSONSerialization.data(withJSONObject: output, options: [.prettyPrinted, .sortedKeys]))
        FileHandle.standardOutput.write(Data([10]))
        if !reports.allSatisfy(\.passed) { exit(1) }
    }
}
