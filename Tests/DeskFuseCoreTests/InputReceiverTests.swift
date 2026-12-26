import Foundation
import Testing
@testable import DeskFuseCore

private let button = InputControl.button(0)
private let shift = InputControl.key(page: 7, usage: 0xE1)
private let keyA = InputControl.key(page: 7, usage: 4)
private let origin = InputAnchor(x: 0, y: 0)

private struct Fixture {
    let controller = try! DeviceID(spkiSHA256: Array(repeating: 1, count: 32))
    let target = try! DeviceID(spkiSHA256: Array(repeating: 2, count: 32))
    let sessionID = UUID()
    var session: InputSession { InputSession(id: sessionID, generation: 1, controller: controller, target: target) }
    let leaseID = UUID()
    var lease: InputLease { InputLease(id: leaseID, session: session, displayID: "main", topologyGeneration: 1) }

    func receiver(entered: Bool = true, held: Set<InputControl> = [], ttl: UInt64 = 1_000) -> InputReceiver {
        var receiver = InputReceiver(localTarget: target)
        #expect(receiver.bindAuthenticatedSession(session, now: 0).disposition == .accepted)
        _ = receiver.setPermission(true, now: 0)
        #expect(receiver.grant(lease, ttl: ttl, now: 0).disposition == .accepted)
        if entered {
            #expect(receiver.receiveReliable(.enter(epoch: 1, anchor: origin, held: held), sequence: 1,
                                             binding: lease, now: 0).disposition == .accepted)
        }
        return receiver
    }
}

private func sample(_ seq: UInt64, epoch: UInt64 = 1, dx: Double = 0, dy: Double = 0,
                    sx: Double = 0, sy: Double = 0) -> MotionSample {
    MotionSample(epoch: epoch, sequence: seq, totals: MotionTotals(dx: dx, dy: dy, scrollX: sx, scrollY: sy))
}

@Suite("Phase 0A cumulative input correctness")
struct InputReceiverTests {
    @Test func lossReorderAndDuplicateConvergeInAllFourDimensions() {
        let f = Fixture()
        var r = f.receiver()
        let first = sample(3, dx: 7, dy: -4, sx: 2, sy: -9)
        #expect(r.receiveMotion(first, binding: f.lease, now: 1).injections == [.motion(first.totals)])
        for packet in [sample(1, dx: 1), sample(2, dx: 2), first] {
            #expect(r.receiveMotion(packet, binding: f.lease, now: 2).injections.isEmpty)
        }
        let last = sample(9, dx: -2, dy: 1, sx: -8, sy: 11)
        #expect(r.receiveMotion(last, binding: f.lease, now: 3).injections == [
            .motion(MotionTotals(dx: -9, dy: 5, scrollX: -10, scrollY: 20)),
        ])
        #expect(r.appliedTotals == last.totals)
        #expect(r.motionSequence == 9)
    }

    @Test func reliableSnapshotRecoversLostFinalDatagramOnce() {
        let f = Fixture()
        var r = f.receiver()
        _ = r.receiveMotion(sample(1, dx: 4), binding: f.lease, now: 1)
        let snapshot = ReliableInput.snapshot(sample(3, dx: 20, sy: -2))
        #expect(r.receiveReliable(snapshot, sequence: 2, binding: f.lease, now: 2).injections == [
            .motion(MotionTotals(dx: 16, scrollY: -2)),
        ])
        #expect(r.receiveReliable(snapshot, sequence: 3, binding: f.lease, now: 3).injections.isEmpty)
        #expect(r.epoch == 1)
        #expect(r.receiveReliable(.snapshot(sample(1, dx: 4)), sequence: 4,
                                  binding: f.lease, now: 4).injections.isEmpty)
        #expect(r.appliedTotals.dx == 20)
    }

    @Test func futureDragWaitsForAtomicSettlementAnchorAndButton() {
        let f = Fixture()
        var r = f.receiver()
        _ = r.receiveMotion(sample(1, dx: 4), binding: f.lease, now: 1)
        #expect(r.receiveMotion(sample(3, epoch: 2, dx: 6), binding: f.lease, now: 2).disposition == .buffered)
        let anchor = InputAnchor(x: 100, y: 200)
        let transition = ReliableInput.transition(final: sample(2, dx: 10), nextEpoch: 2,
                                                  anchor: anchor, event: .press(button))
        #expect(r.receiveReliable(transition, sequence: 2, binding: f.lease, now: 3).injections == [
            .motion(MotionTotals(dx: 6)), .anchor(anchor), .semantic(.press(button)), .motion(MotionTotals(dx: 6)),
        ])
        #expect(r.held == [button])
        #expect(r.motionSequence == 3)
        #expect(r.receiveMotion(sample(99, dx: 1000), binding: f.lease, now: 4).injections.isEmpty)
        let release = ReliableInput.transition(final: sample(4, epoch: 2, dx: 9), nextEpoch: 3,
                                               anchor: InputAnchor(x: 109, y: 200), event: .release(button))
        #expect(r.receiveReliable(release, sequence: 3, binding: f.lease, now: 5).injections == [
            .motion(MotionTotals(dx: 3)), .anchor(InputAnchor(x: 109, y: 200)), .semantic(.release(button)),
        ])
        #expect(r.held.isEmpty)
        #expect(r.appliedTotals == .zero)
    }

    @Test func preEnterMotionIsBufferedAndCannotOpenGate() {
        let f = Fixture()
        var r = f.receiver(entered: false)
        #expect(r.receiveMotion(sample(4, dx: 9), binding: f.lease, now: 1).injections.isEmpty)
        #expect(!r.motionGateOpen)
        #expect(r.receiveReliable(.enter(epoch: 1, anchor: origin, held: []), sequence: 1,
                                  binding: f.lease, now: 2).injections == [.anchor(origin), .motion(MotionTotals(dx: 9))])
    }

    @Test func severalFutureEpochsRetainIndependentLatestSamples() {
        let f = Fixture()
        var r = f.receiver()
        _ = r.receiveMotion(sample(8, epoch: 3, dx: 30), binding: f.lease, now: 1)
        _ = r.receiveMotion(sample(4, epoch: 2, dx: 20), binding: f.lease, now: 2)
        _ = r.receiveMotion(sample(3, epoch: 2, dx: 900), binding: f.lease, now: 3)
        #expect(r.bufferedEpochCount == 2)
        let down = ReliableInput.transition(final: sample(1, dx: 1), nextEpoch: 2, anchor: origin, event: .press(button))
        #expect(r.receiveReliable(down, sequence: 2, binding: f.lease, now: 4).injections.last == .motion(MotionTotals(dx: 20)))
        let up = ReliableInput.transition(final: sample(5, epoch: 2, dx: 21), nextEpoch: 3, anchor: origin, event: .release(button))
        #expect(r.receiveReliable(up, sequence: 3, binding: f.lease, now: 5).injections.last == .motion(MotionTotals(dx: 30)))
        #expect(r.bufferedEpochCount == 0)
    }

    @Test func futureCacheIsBoundedAndPersistentFaultsRevoke() {
        let f = Fixture()
        var r = f.receiver(held: [shift])
        for epoch in 2...65 {
            _ = r.receiveMotion(sample(UInt64(epoch), epoch: UInt64(epoch)), binding: f.lease, now: 1)
        }
        #expect(r.bufferedEpochCount == 64)
        for index in 0..<2 {
            let result = r.receiveMotion(sample(100, epoch: 66), binding: f.lease, now: UInt64(2 + index))
            #expect(result.disposition == .rejected(.futureMotionLimit))
            #expect(result.requestsSnapshot)
        }
        let revoked = r.receiveMotion(sample(100, epoch: 66), binding: f.lease, now: 4)
        #expect(revoked.disposition == .revoked(.protocolViolation))
        #expect(revoked.injections == [.semantic(.release(shift))])
        #expect(r.bufferedEpochCount == 0)
    }

    @Test func replacingFutureSamplesDoesNotExtendBarrierDeadline() {
        let f = Fixture()
        var r = f.receiver()
        _ = r.receiveMotion(sample(2, epoch: 2, dx: 1), binding: f.lease, now: 1)
        _ = r.receiveMotion(sample(3, epoch: 2, dx: 2), binding: f.lease, now: 100)
        let expired = r.tick(now: 101)
        #expect(expired.requestsSnapshot)
        #expect(expired.disposition == .rejected(.futureMotionExpired))
        #expect(r.bufferedEpochCount == 0)
    }

    @Test(arguments: [InputRevocation.disconnected, .permissionRevoked, .agentDied, .emergency,
                      .pathChanged, .topologyChanged, .queueOverflow])
    func allFaultPathsReleaseEveryHeldControlAndFenceLatePackets(reason: InputRevocation) {
        let f = Fixture()
        var r = f.receiver(held: [button, shift, keyA, .appleFn])
        let released = r.revoke(reason)
        #expect(released.injections == [.semantic(.release(keyA)), .semantic(.release(shift)),
            .semantic(.release(.appleFn)), .semantic(.release(button))])
        #expect(r.held.isEmpty)
        #expect(!r.motionGateOpen)
        #expect(r.receiveMotion(sample(99, dx: 99), binding: f.lease, now: 1).injections.isEmpty)
        #expect(r.receiveReliable(.enter(epoch: 1, anchor: origin, held: [button]), sequence: 2,
                                  binding: f.lease, now: 2).injections.isEmpty)
        #expect(r.grant(f.lease, ttl: 100, now: 3).disposition == .rejected(
            reason == .permissionRevoked ? .permissionDenied : .leaseReused))
        #expect(r.revoke(reason).injections.isEmpty)
    }

    @Test func lockAndUnlockKeepPointerAndDeadlineButReleaseHeldInputsOnce() {
        let f = Fixture()
        var r = f.receiver(held: [keyA, button], ttl: 100)
        _ = r.receiveMotion(sample(1, dx: 7), binding: f.lease, now: 1)
        #expect(r.screenLockChanged(now: 2).injections == [
            .semantic(.release(keyA)), .semantic(.release(button)),
        ])
        #expect(r.screenLockChanged(now: 3).injections.isEmpty)
        #expect(r.lease == f.lease)
        #expect(r.receiveMotion(sample(2, dx: 10), binding: f.lease, now: 4).injections == [
            .motion(MotionTotals(dx: 3)),
        ])
        let events: [SemanticInput] = [.keyRepeat(keyA), .release(keyA), .release(button), .press(keyA)]
        for (index, event) in events.enumerated() {
            let epoch = UInt64(index + 1)
            let transition = ReliableInput.transition(
                final: sample(epoch + 2, epoch: epoch, dx: epoch == 1 ? 10 : 0),
                nextEpoch: epoch + 1, anchor: origin, event: event
            )
            let result = r.receiveReliable(transition, sequence: epoch + 1, binding: f.lease, now: 4 + epoch)
            #expect(result.disposition == .accepted)
            #expect(result.injections == (event == .press(keyA) ? [.anchor(origin), .semantic(event)] : [.anchor(origin)]))
        }
        let expired = r.tick(now: 100)
        #expect(expired.disposition == .revoked(.expired))
        #expect(expired.injections == [.semantic(.release(keyA))])
    }

    @Test func motionCannotRenewAndTTLExpiresAtExactDeadlineWithoutTraffic() {
        let f = Fixture()
        var r = f.receiver(held: [button], ttl: 100)
        #expect(r.receiveMotion(sample(1, dx: 4), binding: f.lease, now: 99).disposition == .accepted)
        #expect(r.tick(now: 100).injections == [.semantic(.release(button))])
        #expect(r.renew(f.lease, ttl: 100, now: 100).disposition == .rejected(.inactiveLease))
        #expect(r.lease == nil)
    }

    @Test func expiryReleasesAreNotLostOnPacketRejection() {
        let f = Fixture()
        var r = f.receiver(held: [shift], ttl: 100)
        let result = r.receiveMotion(sample(1), binding: f.lease, now: 100)
        #expect(result.disposition == .rejected(.inactiveLease))
        #expect(result.injections == [.semantic(.release(shift))])
    }

    @Test func renewalUsesReceiverClockAndCannotResurrectExpiredLease() {
        let f = Fixture()
        var r = f.receiver(ttl: 100)
        #expect(r.renew(f.lease, ttl: 100, now: 90).disposition == .accepted)
        #expect(r.tick(now: 100).disposition == .ignored)
        #expect(r.tick(now: 190).disposition == .revoked(.expired))
    }

    @Test func permissionIsLocalAndRegrantRequiresFreshLeaseAndEnter() {
        let f = Fixture()
        var r = f.receiver(held: [button])
        #expect(r.setPermission(false, now: 1).injections == [.semantic(.release(button))])
        let newLease = InputLease(id: UUID(), session: f.session, displayID: "main", topologyGeneration: 1)
        #expect(r.grant(newLease, ttl: 100, now: 2).disposition == .rejected(.permissionDenied))
        _ = r.setPermission(true, now: 3)
        #expect(r.grant(newLease, ttl: 100, now: 3).disposition == .accepted)
        #expect(!r.motionGateOpen)
        #expect(r.receiveReliable(.enter(epoch: 1, anchor: origin, held: []), sequence: 1,
                                  binding: newLease, now: 4).disposition == .accepted)
        #expect(r.held.isEmpty)
    }

    @Test func secondControllerCannotStealAnActiveTarget() throws {
        let f = Fixture()
        var r = f.receiver(held: [button])
        let other = try DeviceID(spkiSHA256: Array(repeating: 3, count: 32))
        let session = InputSession(id: UUID(), generation: 1, controller: other, target: f.target)
        #expect(r.bindAuthenticatedSession(session, now: 1).disposition == .rejected(.controllerBusy))
        #expect(r.held == [button])
        let lease = InputLease(id: UUID(), session: f.session, displayID: "main", topologyGeneration: 1)
        #expect(r.grant(lease, ttl: 100, now: 2).disposition == .rejected(.controllerBusy))
    }

    @Test func pathSwitchReleasesBeforeNewGenerationAndRejectsOldBindings() {
        let f = Fixture()
        var r = f.receiver(held: [button, shift])
        let session = InputSession(id: f.sessionID, generation: 2, controller: f.controller, target: f.target)
        #expect(r.bindAuthenticatedSession(session, now: 1).injections.count == 2)
        let lease = InputLease(id: UUID(), session: session, displayID: "main", topologyGeneration: 1)
        #expect(r.grant(lease, ttl: 100, now: 2).disposition == .accepted)
        #expect(r.receiveMotion(sample(1), binding: f.lease, now: 3).disposition == .rejected(.bindingMismatch))
        #expect(r.receiveReliable(.enter(epoch: 1, anchor: origin, held: []), sequence: 1,
                                  binding: lease, now: 4).disposition == .accepted)
        #expect(r.held.isEmpty)
        #expect(r.bindAuthenticatedSession(f.session, now: 5).disposition == .rejected(.invalidSession))
    }

    @Test func processRestartCannotAcceptOldSessionPackets() {
        let f = Fixture()
        var r = InputReceiver(localTarget: f.target)
        let session = InputSession(id: UUID(), generation: 1, controller: f.controller, target: f.target)
        _ = r.bindAuthenticatedSession(session, now: 0)
        _ = r.setPermission(true, now: 0)
        let lease = InputLease(id: UUID(), session: session, displayID: "main", topologyGeneration: 1)
        _ = r.grant(lease, ttl: 100, now: 0)
        #expect(r.receiveMotion(sample(100, dx: 100), binding: f.lease, now: 1).disposition == .rejected(.bindingMismatch))
        #expect(!r.motionGateOpen)
    }

    @Test(arguments: 0..<7) func everyBindingFieldIsChecked(field: Int) throws {
        let f = Fixture()
        var r = f.receiver(held: [button])
        let peer = try DeviceID(spkiSHA256: Array(repeating: 9, count: 32))
        let session = InputSession(id: field == 0 ? UUID() : f.sessionID, generation: field == 1 ? 2 : 1,
                                   controller: field == 2 ? peer : f.controller, target: field == 3 ? peer : f.target)
        let wrong = InputLease(id: field == 4 ? UUID() : f.leaseID, session: session,
                               displayID: field == 5 ? "other" : "main", topologyGeneration: field == 6 ? 2 : 1)
        #expect(r.receiveMotion(sample(1, dx: 100), binding: wrong, now: 1).disposition == .rejected(.bindingMismatch))
        #expect(r.held == [button])
        #expect(r.motionSequence == 0)
    }

    @Test(arguments: [Double.nan, .infinity, -.infinity, 1_000_000_001])
    func malformedMotionCannotPoisonWatermarks(value: Double) {
        let f = Fixture()
        var r = f.receiver()
        #expect(r.receiveMotion(sample(99, dx: value), binding: f.lease, now: 1).disposition == .rejected(.invalidPayload))
        #expect(r.motionSequence == 0)
        #expect(r.receiveMotion(sample(1, dx: 1), binding: f.lease, now: 2).disposition == .accepted)
    }

    @Test func contradictoryTransitionReleasesWithoutPartialMotionOrClick() {
        let f = Fixture()
        var r = f.receiver(held: [button])
        _ = r.receiveMotion(sample(8, dx: 80), binding: f.lease, now: 1)
        let invalid = ReliableInput.transition(final: sample(7, dx: 70), nextEpoch: 2,
                                               anchor: InputAnchor(x: 999, y: 999), event: .release(button))
        let result = r.receiveReliable(invalid, sequence: 2, binding: f.lease, now: 2)
        #expect(result.disposition == .rejected(.inconsistentFinalSample))
        #expect(result.injections == [.semantic(.release(button))])
        #expect(r.appliedTotals.dx == 80)
        #expect(r.lease == nil)
    }

    @Test func sameSequenceCannotChangeCumulativeTotals() {
        let f = Fixture()
        var r = f.receiver()
        _ = r.receiveMotion(sample(1, dx: 4), binding: f.lease, now: 1)
        #expect(r.receiveReliable(.snapshot(sample(1, dx: 5)), sequence: 2, binding: f.lease,
                                  now: 2).disposition == .rejected(.inconsistentFinalSample))
        #expect(r.appliedTotals.dx == 4)
    }

    @Test func resetAndLeaveReleaseAndCannotBeReopenedByEnter() {
        for reset in [false, true] {
            let f = Fixture()
            var r = f.receiver(held: [button])
            let input: ReliableInput = reset ? .reset : .leave(final: sample(2, dx: 7), anchor: origin)
            let result = r.receiveReliable(input, sequence: 2, binding: f.lease, now: 1)
            #expect(result.injections.last == .semantic(.release(button)))
            #expect(r.lease == nil)
            #expect(!r.motionGateOpen)
            #expect(r.receiveReliable(.enter(epoch: 1, anchor: origin, held: []), sequence: 3,
                                      binding: f.lease, now: 2).disposition == .rejected(.inactiveLease))
        }
    }

    @Test func emptyEpochCanTransitionWithoutInventingMotion() {
        let f = Fixture()
        var r = f.receiver()
        let transition = ReliableInput.transition(final: sample(0), nextEpoch: 2, anchor: origin, event: .press(button))
        #expect(r.receiveReliable(transition, sequence: 2, binding: f.lease, now: 1).injections == [
            .anchor(origin), .semantic(.press(button)),
        ])
    }

    @Test func idleSnapshotAcceptsTheZeroBaseline() {
        let f = Fixture()
        var r = f.receiver()
        #expect(r.receiveReliable(.snapshot(sample(0)), sequence: 2, binding: f.lease,
                                  now: 1).disposition == .accepted)
        #expect(r.motionGateOpen)
        #expect(r.motionSequence == 0)
    }

    @Test func reliableReplayFailsClosedAndSequenceExhaustionNeverWraps() {
        for sequence: UInt64 in [0, 1, UInt64.max] {
            let f = Fixture()
            var r = f.receiver(held: [shift])
            let result = r.receiveReliable(.reset, sequence: sequence, binding: f.lease, now: 1)
            #expect(result.disposition == .rejected(.invalidSequence))
            #expect(result.injections == [.semantic(.release(shift))])
        }
    }

    @Test func backwardsClockReleasesWithoutUnderflow() {
        let f = Fixture()
        var r = f.receiver(held: [shift])
        _ = r.tick(now: 10)
        #expect(r.tick(now: 9).disposition == .revoked(.clockRegression))
        #expect(r.held.isEmpty)
    }

    @Test func invalidTTLAndOverflowAreRejected() {
        for ttl: UInt64 in [0, 2_001, UInt64.max] {
            let f = Fixture()
            var r = f.receiver(entered: false)
            #expect(r.renew(f.lease, ttl: ttl, now: 1).disposition == .rejected(.invalidTTL))
        }
        let f = Fixture()
        var r = f.receiver()
        _ = r.revoke(.disconnected)
        let next = InputLease(id: UUID(), session: f.session, displayID: "main", topologyGeneration: 1)
        #expect(r.grant(next, ttl: 100, now: UInt64.max - 50).disposition == .rejected(.invalidTTL))
    }

    @Test func identityRequiresTheFullFingerprint() {
        #expect(throws: InputFault.invalidIdentity) { try DeviceID(spkiSHA256: [1, 2, 3]) }
    }

    @Test func currentMotionPreservesSnapshotRequestFromExpiredFutureSample() {
        let f = Fixture()
        var r = f.receiver()
        _ = r.receiveMotion(sample(2, epoch: 2), binding: f.lease, now: 1)
        let result = r.receiveMotion(sample(1, dx: 1), binding: f.lease, now: 101)
        #expect(result.disposition == .accepted)
        #expect(result.requestsSnapshot)
        #expect(result.injections == [.motion(MotionTotals(dx: 1))])
    }

    @Test func enterPressesModifiersFirstAndRevokeReleasesThemAfterKeys() {
        let f = Fixture()
        var r = f.receiver(entered: false)
        let result = r.receiveReliable(.enter(epoch: 1, anchor: origin, held: [keyA, shift, button]),
                                       sequence: 1, binding: f.lease, now: 1)
        #expect(result.injections == [.anchor(origin), .semantic(.press(shift)),
                                      .semantic(.press(keyA)), .semantic(.press(button))])
        #expect(r.revoke(.emergency).injections == [.semantic(.release(keyA)), .semantic(.release(shift)),
                                                   .semantic(.release(button))])
    }

    @Test(arguments: 0..<6) func invalidReliablePayloadNeverPartiallyExecutes(field: Int) {
        let f = Fixture()
        var r = f.receiver(held: [button])
        let event: SemanticInput = switch field {
        case 0: .press(button) // duplicate Down
        case 1: .release(keyA) // unmatched Up
        case 2: .keyRepeat(keyA) // repeat without Down
        case 3: .discreteScroll(x: .nan, y: 1)
        case 4: .press(.key(page: 0, usage: 4))
        default: .keyRepeat(button)
        }
        let transition = ReliableInput.transition(final: sample(5, dx: 500), nextEpoch: 2,
                                                  anchor: origin, event: event)
        let result = r.receiveReliable(transition, sequence: 2, binding: f.lease, now: 1)
        #expect(result.injections == [.semantic(.release(button))])
        #expect(r.appliedTotals == .zero)
        #expect(r.lease == nil)
    }

    @Test func leaseHistoryHasAHardResourceLimit() {
        let f = Fixture()
        var r = f.receiver()
        for _ in 1..<InputReceiver.maximumLeasesPerSession {
            _ = r.revoke(.emergency)
            let next = InputLease(id: UUID(), session: f.session, displayID: "main", topologyGeneration: 1)
            #expect(r.grant(next, ttl: 100, now: 0).disposition == .accepted)
        }
        _ = r.revoke(.emergency)
        let next = InputLease(id: UUID(), session: f.session, displayID: "main", topologyGeneration: 1)
        #expect(r.grant(next, ttl: 100, now: 0).disposition == .rejected(.sessionExhausted))
    }
}
