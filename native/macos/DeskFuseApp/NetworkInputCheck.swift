import AppKit
import DeskFuseCore
import Foundation
import Network

// This probe has no global capture or HID target. It posts ONLY marked keyboard
// events to this same App PID, whose local monitor consumes them before UI use.
@MainActor
func runNetworkInputTargetCheck(_ scenario: NetworkInputScenario) async throws -> [String: Any] {
    guard CGPreflightPostEventAccess() else { throw MacInputError.permissionDenied }
    let receipt = LocalInputReceipt()
    guard let monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp, .flagsChanged], handler: { event in
        MainActor.assumeIsolated { receipt.consumeMarked(event) } ? nil : event
    }) else { throw MacInputError.eventCreation }
    defer { NSEvent.removeMonitor(monitor) }
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("deskfuse-network-input-check-\(UUID())")
    defer { try? FileManager.default.removeItem(at: directory) }
    let controller = try NativeIdentity.ephemeral(), targetIdentity = try NativeIdentity.ephemeral()
    let firstDirectory = directory.appendingPathComponent("first"), secondDirectory = directory.appendingPathComponent("second")
    var firstTrust = try PeerTrustStore(directory: firstDirectory), secondTrust = try PeerTrustStore(directory: secondDirectory)
    try firstTrust.trust(.init(deviceID: targetIdentity.deviceID, pairingContextID: Data(repeating: 12, count: 32), trustedAt: Date()))
    try secondTrust.trust(.init(deviceID: controller.deviceID, pairingContextID: Data(repeating: 12, count: 32), trustedAt: Date()))
    let client = try await NativeMainNode.open(identity: controller, peer: targetIdentity.deviceID, directory: firstDirectory, options: .init(capabilities: [.heartbeat, .input]))
    let server = try await NativeMainNode.open(identity: targetIdentity, peer: controller.deviceID, directory: secondDirectory, options: .init(capabilities: [.heartbeat, .input]))
    defer { client.close(); server.close() }
    let port = try await server.startAccepting(bindHost: .ipv4(.loopback))
    try client.connect(host: .ipv4(.loopback), port: port)
    var target: NativeInputTarget?
    var failure: (any Error)?
    var result: [String: Any] = [:]
    do {
        try await networkInputWait { client.isActive && server.isActive }
        let owner = try NativeInputTarget(main: server, local: targetIdentity.deviceID, displayID: "own-process-keyboard-probe", topologyGeneration: 1) {
            try MacCGEventSink(bounds: CGRect(x: 0, y: 0, width: 100, height: 100), initialLocation: .zero, destination: .localProcessKeyboardProbe)
        }
        target = owner
        server.onInputLease = { [weak owner] in try owner?.receiveLease($0) }
        server.onInputEnvelope = { [weak owner] in try owner?.receive($0) }
        server.onClosed = { [weak owner] _ in owner?.stop() }
        var denied = false, granted: InputLease?, revoked = false
        client.onInputLease = { message in
            switch message {
            case .denied(_, .permissionDenied): denied = true
            case let .grant(_, leaseID, display, topology, _):
                guard let binding = client.snapshot.binding else { throw ControlProtocolError.notReady }
                granted = InputLease(id: leaseID, session: .init(id: binding.sessionID, generation: binding.generation, controller: controller.deviceID, target: targetIdentity.deviceID), displayID: display, topologyGeneration: topology)
            case .revoked: revoked = true
            default: break
            }
        }
        try await client.sendInputLease(.request(requestID: UUID(), displayID: "own-process-keyboard-probe", topologyGeneration: 1, ttl: 500))
        try await networkInputWait { denied }
        let deniedWithoutLease = owner.lease == nil && receipt.events.isEmpty
        try owner.setAllowed(true)
        try await client.sendInputLease(.request(requestID: UUID(), displayID: "own-process-keyboard-probe", topologyGeneration: 1, ttl: scenario == .idleExpiry ? 250 : 1_000))
        try await networkInputWait { granted != nil && client.inputChannelsReady && server.inputChannelsReady }
        guard let granted else { throw InputTargetError.unavailable }
        try client.sendInput(.init(lease: granted, payload: .reliable(.enter(epoch: 1, anchor: .init(x: 0, y: 0), held: [.key(page: 7, usage: 225), .key(page: 7, usage: 4)]), sequence: 1)))
        try await networkInputWait { receipt.keyDown && receipt.shiftDown }
        let pinnedReady = granted.session.id == client.snapshot.binding?.sessionID && client.snapshot.binding == server.snapshot.binding && client.isActive && server.isActive
        switch scenario {
        case .permissionWithdrawal: try owner.setAllowed(false)
        case .disconnected: client.close(reason: "probe-controller-disconnect")
        case .idleExpiry: break
        }
        try await networkInputWait { receipt.keyUp && receipt.shiftUp && owner.lease == nil }
        if scenario != .disconnected { try await networkInputWait { revoked } }
        let gateClosed = owner.lease == nil
        await owner.close()
        result = ["scenario": scenario.rawValue, "passed": deniedWithoutLease && receipt.ordered && gateClosed && owner.failure == nil && pinnedReady,
                  "defaultDenyWithoutLeaseOrPost": deniedWithoutLease, "orderedPressAndRelease": receipt.ordered,
                  "keyDownObserved": receipt.keyDown, "keyUpObserved": receipt.keyUp,
                  "modifierDownObserved": receipt.shiftDown, "modifierUpObserved": receipt.shiftUp,
                  "targetGateClosed": gateClosed, "revokedControlObserved": revoked,
                  "executorDrained": owner.isStopped, "targetFailure": owner.failure ?? "none",
                  "events": try JSONSerialization.jsonObject(with: JSONEncoder().encode(receipt.events)),
                  "targetScope": "current-process-keyboard-only", "targetPID": getpid(),
                  "pinnedMainMutualReady": pinnedReady]
    } catch { failure = error }
    client.close(); server.close()
    await target?.close()
    if let failure { throw failure }
    return result
}

enum NetworkInputScenario: String, CaseIterable { case disconnected, idleExpiry, permissionWithdrawal }
@MainActor
private func networkInputWait(_ predicate: () -> Bool) async throws {
    let deadline = ContinuousClock.now.advanced(by: .seconds(4))
    while !predicate(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
    guard predicate() else { throw InputTargetError.unavailable }
}
