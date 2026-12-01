import AppKit
import DeskFuseCore
import Foundation

@MainActor
final class LocalInputReceipt {
    struct Event: Encodable {
        let type: UInt32
        let keycode: Int64
        let shift: Bool
    }
    private(set) var events: [Event] = []
    func consumeMarked(_ event: NSEvent) -> Bool {
        guard let native = event.cgEvent, native.getIntegerValueField(.eventSourceUserData) == MacInputEventBuilder.syntheticMarker else { return false }
        if events.count < 32 {
            events.append(Event(type: native.type.rawValue, keycode: native.getIntegerValueField(.keyboardEventKeycode), shift: native.flags.contains(.maskShift)))
        }
        return true // Synthetic keys never reach a text field or trigger an App action.
    }
    var keyDown: Bool { events.contains { $0.type == CGEventType.keyDown.rawValue && $0.keycode == 0 && $0.shift } }
    var keyUp: Bool { events.contains { $0.type == CGEventType.keyUp.rawValue && $0.keycode == 0 } }
    var shiftDown: Bool { events.contains { $0.type == CGEventType.flagsChanged.rawValue && $0.keycode == 56 && $0.shift } }
    var shiftUp: Bool { events.contains { $0.type == CGEventType.flagsChanged.rawValue && $0.keycode == 56 && !$0.shift } }
    var ordered: Bool { events.map(\.type) == [12, 10, 11, 12] && events.map(\.keycode) == [56, 0, 0, 56] }
}

enum LocalInputReleaseScenario: String, CaseIterable { case disconnected, idleExpiry, ownerStopped }

// Only marked events in this App's queue are recorded and consumed. There is no
// global monitor, arbitrary target PID, clipboard access or network in this probe.
@MainActor
func runLocalInputDeliveryCheck(_ scenario: LocalInputReleaseScenario) async throws -> [String: Any] {
    guard CGPreflightPostEventAccess() else { throw MacInputError.permissionDenied }
    let receipt = LocalInputReceipt()
    guard let monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp, .flagsChanged], handler: { event in
        let consumed = MainActor.assumeIsolated { receipt.consumeMarked(event) }
        return consumed ? nil : event
    }) else { throw MacInputError.eventCreation }
    defer { NSEvent.removeMonitor(monitor) }
    let target = try DeviceID(spkiSHA256: Array(repeating: 31, count: 32))
    let controller = try DeviceID(spkiSHA256: Array(repeating: 32, count: 32))
    let executor = InputExecutionThread(localTarget: target) {
        try MacCGEventSink(bounds: CGRect(x: 0, y: 0, width: 100, height: 100), initialLocation: .zero, destination: .localProcessKeyboardProbe)
    }
    let session = InputSession(id: UUID(), generation: 1, controller: controller, target: target)
    let lease = InputLease(id: UUID(), session: session, displayID: "own-process-keyboard-probe", topologyGeneration: 1)
    executor.submit(.bind(session)); executor.submit(.permission(true)); executor.submit(.grant(lease, ttl: scenario == .idleExpiry ? 150 : 1000))
    executor.submit(.reliable(.enter(epoch: 1, anchor: .init(x: 0, y: 0), held: [.key(page: 7, usage: 225), .key(page: 7, usage: 4)]), sequence: 1, lease))
    let deadline = ContinuousClock.now.advanced(by: .seconds(4))
    var revoked = false
    while ContinuousClock.now < deadline, !executor.isStopped {
        if receipt.keyDown && !revoked {
            if scenario == .disconnected { executor.submit(.revoke(.disconnected)); revoked = true }
            if scenario == .ownerStopped { executor.stop(); revoked = true }
        }
        if receipt.keyUp && receipt.shiftUp { break }
        if Task.isCancelled { break }
        try? await Task.sleep(for: .milliseconds(10))
    }
    executor.stop()
    await executor.waitUntilStopped()
    // Keep monitoring while OS-queued releases drain, even on the failure path.
    try? await Task.sleep(for: .milliseconds(100))
    let observations = executor.drainObservations()
    let reason: InputRevocation = scenario == .disconnected ? .disconnected : scenario == .idleExpiry ? .expired : .agentDied
    let sawRevocation = observations.contains { $0.result.disposition == .revoked(reason) }
    return ["scenario": scenario.rawValue, "passed": receipt.keyDown && receipt.keyUp && receipt.shiftDown && receipt.shiftUp && receipt.ordered && sawRevocation && executor.terminalFailure == nil,
            "keyDownObserved": receipt.keyDown, "keyUpObserved": receipt.keyUp, "modifierDownObserved": receipt.shiftDown,
            "modifierUpObserved": receipt.shiftUp, "orderedPressAndRelease": receipt.ordered, "revocationObserved": sawRevocation,
            "events": try JSONSerialization.jsonObject(with: JSONEncoder().encode(receipt.events)),
            "executorStopped": executor.isStopped, "terminalFailure": executor.terminalFailure ?? "none",
            "osEventsPosted": true, "targetScope": "current-process-keyboard-only", "globalHIDPostingPerformed": false,
            "globalInputCaptured": false, "permissionPrompted": false, "cursorEventsPosted": false,
            "targetPID": getpid()]
}
