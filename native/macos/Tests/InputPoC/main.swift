import DeskFuseCore
import Foundation

private struct ScenarioResult: Encodable {
    let name: String
    let passed: Bool
    let detail: String
}

private struct Report: Encodable {
    let phase = "0A"
    let scope = "deterministic-input-model-only"
    let protocolFrozen = false
    let osInjectionPerformed = false
    let scenarios: [ScenarioResult]
    let unverified = [
        "CGEvent/HID capture and injection, permissions, input-thread scheduling",
        "Real process death, two-device disconnect and path switching",
        "QUIC/TCP, pairing/mTLS and Swift/C++ interoperability",
        "End-to-end latency, concurrent Bulk throughput and memory budgets",
    ]
}

private enum CheckFailure: Error, CustomStringConvertible {
    case failed(String)
    var description: String { switch self { case let .failed(message): message } }
}

private func require(_ condition: Bool, _ message: String) throws {
    if !condition { throw CheckFailure.failed(message) }
}

private let button = InputControl.button(0)
private let shift = InputControl.key(page: 7, usage: 0xE1)
private let origin = InputAnchor(x: 0, y: 0)

private struct Fixture {
    let session: InputSession
    let lease: InputLease
    var receiver: InputReceiver

    init(held: Set<InputControl> = [], ttl: UInt64 = 1_000) throws {
        let controller = try DeviceID(spkiSHA256: Array(repeating: 1, count: 32))
        let target = try DeviceID(spkiSHA256: Array(repeating: 2, count: 32))
        // Fixed IDs make the model run reproducible; real grants MUST use CSPRNG IDs.
        session = InputSession(id: UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1)),
                               generation: 1, controller: controller, target: target)
        lease = InputLease(id: UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 2)),
                           session: session, displayID: "main", topologyGeneration: 1)
        receiver = InputReceiver(localTarget: target)
        try require(receiver.bindAuthenticatedSession(session, now: 0).disposition == .accepted, "session bind failed")
        _ = receiver.setPermission(true, now: 0)
        try require(receiver.grant(lease, ttl: ttl, now: 0).disposition == .accepted, "grant failed")
        try require(receiver.receiveReliable(.enter(epoch: 1, anchor: origin, held: held), sequence: 1,
                                             binding: lease, now: 0).disposition == .accepted, "Enter failed")
    }
}

private func sample(_ seq: UInt64, epoch: UInt64 = 1, dx: Double = 0, sy: Double = 0) -> MotionSample {
    MotionSample(epoch: epoch, sequence: seq, totals: MotionTotals(dx: dx, scrollY: sy))
}

private struct Random {
    var state: UInt64
    mutating func next(_ limit: Int) -> Int {
        state ^= state << 13
        state ^= state >> 7
        state ^= state << 17
        return Int(state % UInt64(limit))
    }
}

/// Independent output oracle: integrates deltas and tracks injected held state.
private struct Sink {
    var totals = MotionTotals.zero
    var held: Set<InputControl> = []
    var batches = 0

    mutating func apply(_ result: InputResult) throws {
        batches += 1
        for injection in result.injections {
            switch injection {
            case let .motion(delta):
                totals.dx += delta.dx
                totals.dy += delta.dy
                totals.scrollX += delta.scrollX
                totals.scrollY += delta.scrollY
            case let .semantic(.press(control)):
                try require(held.insert(control).inserted, "duplicate injected press")
            case let .semantic(.release(control)):
                try require(held.remove(control) != nil, "release of non-held control")
            case .anchor, .semantic(.keyRepeat), .semantic(.discreteScroll): break
            case .semantic(.mouseIntent): try require(false, "raw mouse intent requires the target-side resolver")
            }
        }
    }
}

private func randomizedConvergence() throws -> String {
    var batches = 0
    // 1,000 reproducible schedules, 8 epochs, 32 samples per epoch.
    // Withhold the final datagram in EVERY epoch. Reliable boundaries must recover it.
    for seed in 1...1_000 {
        var random = Random(state: UInt64(seed))
        var f = try Fixture()
        var sink = Sink()
        var expected = MotionTotals.zero
        var epochs: [[MotionSample]] = []
        var sequence: UInt64 = 0
        for epoch in 1...8 {
            var totals = MotionTotals.zero
            var packets: [MotionSample] = []
            for _ in 0..<32 {
                sequence += 1
                totals.dx += Double(random.next(21) - 10)
                totals.dy += Double(random.next(21) - 10)
                totals.scrollX += Double(random.next(7) - 3)
                totals.scrollY += Double(random.next(7) - 3)
                packets.append(MotionSample(epoch: UInt64(epoch), sequence: sequence, totals: totals))
            }
            expected.dx += totals.dx
            expected.dy += totals.dy
            expected.scrollX += totals.scrollX
            expected.scrollY += totals.scrollY
            epochs.append(packets)
        }
        for index in 0..<8 {
            let now = UInt64(index * 10 + 1)
            // Random subset, reordering and duplicates; never deliver index 31.
            for _ in 0..<40 {
                let packet = epochs[index][random.next(31)]
                try sink.apply(f.receiver.receiveMotion(packet, binding: f.lease, now: now))
            }
            if index < 7 {
                // Future-epoch motion may overtake a reliable button boundary.
                let future = epochs[index + 1][random.next(31)]
                try sink.apply(f.receiver.receiveMotion(future, binding: f.lease, now: now))
                let event: SemanticInput = index.isMultiple(of: 2) ? .press(button) : .release(button)
                let transition = ReliableInput.transition(final: epochs[index][31], nextEpoch: UInt64(index + 2),
                                                         anchor: origin, event: event)
                let result = f.receiver.receiveReliable(transition, sequence: UInt64(index + 2), binding: f.lease, now: now)
                try require(result.disposition == .accepted, "seed \(seed): transition rejected")
                try sink.apply(result)
            } else {
                let final = epochs[index][31]
                try sink.apply(f.receiver.receiveReliable(.snapshot(final), sequence: 9, binding: f.lease, now: now))
                try sink.apply(f.receiver.receiveReliable(.leave(final: final, anchor: origin), sequence: 10,
                                                         binding: f.lease, now: now))
            }
        }
        try require(sink.totals == expected, "seed \(seed): cumulative delta diverged")
        try require(sink.held.isEmpty && !f.receiver.motionGateOpen, "seed \(seed): stuck input after Leave")
        batches += sink.batches
    }
    return "seeds=1...1000; epochs=8000; source_samples=256000; batches=\(batches); all four totals and held-state matched independent sink"
}

private func scenarios() -> [ScenarioResult] {
    var results: [ScenarioResult] = []
    func run(_ name: String, _ body: () throws -> String) {
        do { results.append(ScenarioResult(name: name, passed: true, detail: try body())) }
        catch { results.append(ScenarioResult(name: name, passed: false, detail: String(describing: error))) }
    }
    run("lost-final-datagram-and-duplicate-snapshot") {
        var f = try Fixture()
        var sink = Sink()
        try sink.apply(f.receiver.receiveMotion(sample(1, dx: 4), binding: f.lease, now: 1))
        for seq: UInt64 in [2, 3] {
            try sink.apply(f.receiver.receiveReliable(.snapshot(sample(3, dx: 20, sy: -2)), sequence: seq,
                                                     binding: f.lease, now: seq))
        }
        try require(sink.totals == MotionTotals(dx: 20, scrollY: -2), "snapshot duplicated or lost displacement")
        return "final dx=20 scrollY=-2; snapshot replay added zero; epoch remained 1"
    }
    run("atomic-click-barrier-with-future-motion") {
        var f = try Fixture()
        _ = f.receiver.receiveMotion(sample(1, dx: 4), binding: f.lease, now: 1)
        _ = f.receiver.receiveMotion(sample(3, epoch: 2, dx: 6), binding: f.lease, now: 2)
        let transition = ReliableInput.transition(final: sample(2, dx: 10), nextEpoch: 2, anchor: origin, event: .press(button))
        let result = f.receiver.receiveReliable(transition, sequence: 2, binding: f.lease, now: 3)
        try require(result.injections == [.motion(MotionTotals(dx: 6)), .anchor(origin), .semantic(.press(button)),
                                         .motion(MotionTotals(dx: 6))], "click/anchor/motion batch ordering mismatch")
        return "settle old totals -> anchor -> ButtonDown -> future epoch delta"
    }
    run("lease-expiry-without-traffic") {
        var f = try Fixture(held: [button, shift], ttl: 100)
        _ = f.receiver.receiveMotion(sample(1, dx: 1), binding: f.lease, now: 99)
        let result = f.receiver.tick(now: 100)
        try require(result.disposition == .revoked(.expired) && result.injections.count == 2, "TTL did not release both controls")
        try require(f.receiver.receiveMotion(sample(2, dx: 2), binding: f.lease, now: 101).injections.isEmpty, "expired lease injected")
        return "motion at 99ms did not renew; receiver timer released key+button at 100ms"
    }
    run("generation-switch-and-stale-lease") {
        var f = try Fixture(held: [button])
        let session = InputSession(id: f.session.id, generation: 2, controller: f.session.controller, target: f.session.target)
        let result = f.receiver.bindAuthenticatedSession(session, now: 1)
        try require(result.injections == [.semantic(.release(button))], "path switch did not release held button")
        try require(f.receiver.receiveMotion(sample(100, dx: 100), binding: f.lease, now: 2).injections.isEmpty, "old generation injected")
        try require(!f.receiver.motionGateOpen, "path switch reopened motion gate")
        return "old button released, old generation fenced, drag was not replayed"
    }
    run("future-motion-bounds-and-timeout") {
        var f = try Fixture()
        _ = f.receiver.receiveMotion(sample(2, epoch: 2), binding: f.lease, now: 1)
        _ = f.receiver.receiveMotion(sample(3, epoch: 2), binding: f.lease, now: 100)
        let result = f.receiver.tick(now: 101)
        try require(result.requestsSnapshot && f.receiver.bufferedEpochCount == 0, "replacement extended future sample TTL")
        let exceeded = f.receiver.receiveMotion(sample(100, epoch: 66), binding: f.lease, now: 102)
        try require(exceeded.disposition == .rejected(.futureMotionLimit), "epoch distance limit was not enforced")
        return "100ms TTL anchored to first arrival; future epoch distance >64 rejected with snapshot request"
    }
    run("seeded-loss-reorder-duplicate-and-future-barriers", randomizedConvergence)
    return results
}

private let report = Report(scenarios: scenarios())
let encoder = JSONEncoder()
encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
let data = try encoder.encode(report)
FileHandle.standardOutput.write(data)
FileHandle.standardOutput.write(Data([0x0A]))
if report.scenarios.contains(where: { !$0.passed }) { exit(1) }
