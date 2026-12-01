import AppKit
import CoreGraphics
import Foundation
import Synchronization
import Testing
@testable import DeskFuseCore

private let executionTarget = try! DeviceID(spkiSHA256: Array(repeating: 11, count: 32))
private let executionController = try! DeviceID(spkiSHA256: Array(repeating: 12, count: 32))
private let executionKey = InputControl.key(page: 7, usage: 4)
private let executionShift = InputControl.key(page: 7, usage: 225)
private struct ExecutionFixture {
    let session = InputSession(id: UUID(), generation: 1, controller: executionController, target: executionTarget)
    var lease: InputLease { InputLease(id: leaseID, session: session, displayID: "test-display", topologyGeneration: 1) }
    let leaseID = UUID()
    func begin(_ executor: InputExecutionThread, ttl: UInt64) {
        #expect(executor.submit(.bind(session)))
        #expect(executor.submit(.permission(true)))
        #expect(executor.submit(.grant(lease, ttl: ttl)))
        #expect(executor.submit(.reliable(.enter(epoch: 1, anchor: .init(x: 10, y: 10), held: [executionShift, executionKey]), sequence: 1, lease)))
    }
}
private final class SinkLog: Sendable {
    struct Storage {
        var held: Set<InputControl> = []
        var batches: [[InputInjection]] = []
        var threads: Set<UInt64> = []
        var emergencyReleases = 0
        var reachedPress = false
    }
    let storage = Mutex(Storage())
    let blocked = DispatchSemaphore(value: 0)
    let blockOnPress: Bool
    let failOnPress: Bool
    init(blockOnPress: Bool = false, failOnPress: Bool = false) { self.blockOnPress = blockOnPress; self.failOnPress = failOnPress }
}
private enum FakeSinkError: Error { case failedAfterPress }
private final class LoggedSink: InputBatchSink {
    let log: SinkLog
    init(_ log: SinkLog) { self.log = log }
    func apply(_ injections: [InputInjection]) throws {
        guard !injections.isEmpty else { return }
        var pressed = false
        log.storage.withLock {
            $0.batches.append(injections)
            var threadID: UInt64 = 0
            pthread_threadid_np(nil, &threadID)
            $0.threads.insert(threadID)
            for injection in injections {
                if case let .semantic(.press(control)) = injection { $0.held.insert(control); $0.reachedPress = true; pressed = true }
                if case let .semantic(.release(control)) = injection { $0.held.remove(control) }
            }
        }
        if pressed, log.blockOnPress { _ = log.blocked.wait(timeout: .now() + .seconds(2)) }
        if pressed, log.failOnPress { throw FakeSinkError.failedAfterPress }
    }
    func emergencyRelease() -> String? { log.storage.withLock { $0.held.removeAll(); $0.emergencyReleases += 1 }; return nil }
}

private func until(_ predicate: () -> Bool) async throws {
    let deadline = ContinuousClock.now.advanced(by: .seconds(2))
    while !predicate(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
    #expect(predicate())
}

@Suite("Native event construction and dedicated input execution")
struct NativeInputExecutionTests {
    @Test func missionControlArrowCarriesTheMacNativeArrowFlags() throws {
        let builder = try MacInputEventBuilder(bounds: CGRect(x: 0, y: 0, width: 1, height: 1), initialLocation: .zero)
        let control = InputControl.key(page: 7, usage: 224)
        let arrow = InputControl.key(page: 7, usage: 82)
        let events = try builder.prepare([.semantic(.press(control)), .semantic(.press(arrow)),
                                          .semantic(.release(arrow)), .semantic(.release(control))])
        #expect(events[1].event.flags.contains([.maskControl, .maskSecondaryFn, .maskNumericPad]))
        #expect(events[2].event.flags.contains([.maskControl, .maskSecondaryFn, .maskNumericPad]))
        #expect(!events[3].event.flags.contains(.maskControl))
    }
    @Test func selectedSecondaryDisplayCannotSilentlyFallBackToPrimary() throws {
        let primary = try InputDisplayDescriptor(id: "primary", name: "Primary", bounds: .init(x: 0, y: 0, width: 100, height: 100))
        let secondary = try InputDisplayDescriptor(id: "secondary", name: "Secondary", bounds: .init(x: 100, y: 0, width: 100, height: 100))
        #expect(InputDisplayDescriptor.controlTarget(in: [primary, secondary], requestedID: secondary.id, preferredID: primary.id) == secondary)
        #expect(InputDisplayDescriptor.controlTarget(in: [primary], requestedID: secondary.id, preferredID: primary.id) == nil)
        #expect(InputDisplayDescriptor.controlTarget(in: [primary, secondary], requestedID: nil, preferredID: secondary.id) == secondary)
    }

    @Test func renewalSnapshotIsAuthoritativeBeforeItsReceiptIsConsumed() async throws {
        let fixture = ExecutionFixture()
        let clock = Mutex<UInt64>(1_000)
        let log = SinkLog()
        let executor = InputExecutionThread(localTarget: executionTarget, clock: { clock.withLock { $0 } }) { LoggedSink(log) }
        defer { executor.stop() }
        fixture.begin(executor, ttl: 100)
        try await until { executor.activeLeaseSnapshot?.deadline == 1_100 }
        _ = executor.drainObservations()
        clock.withLock { $0 = 1_050 }
        #expect(executor.submit(.renew(fixture.lease, ttl: 100)))
        try await until { executor.activeLeaseSnapshot?.deadline == 1_150 }
        clock.withLock { $0 = 1_100 }
        #expect(executor.activeLeaseSnapshot?.lease == fixture.lease)
        #expect(executor.activeLeaseSnapshot?.deadline == 1_150)
        clock.withLock { $0 = 1_150 }
        let late = await executor.execute(.renew(fixture.lease, ttl: 100))
        #expect(late?.result.disposition == .rejected(.inactiveLease))
        #expect(executor.activeLeaseSnapshot == nil)
        #expect(log.storage.withLock { $0.held.isEmpty })
    }
    @Test func localKeyboardProbeRejectsPointerOrButtonCommandsBeforePosting() throws {
        let sink = try MacCGEventSink(bounds: CGRect(x: 0, y: 0, width: 100, height: 100), initialLocation: .zero, destination: .localProcessKeyboardProbe)
        for injection: InputInjection in [.motion(.init(dx: 1)), .semantic(.press(.button(0))), .semantic(.discreteScroll(x: 0, y: 1))] {
            #expect(throws: MacInputError.unsupportedProbeEvent) { try sink.apply([injection]) }
        }
        #expect(throws: MacInputError.invalidCoordinates) {
            try MacInputEventBuilder(bounds: CGRect(x: Double.greatestFiniteMagnitude, y: 0, width: Double.greatestFiniteMagnitude, height: 100), initialLocation: .zero)
        }
    }
    @Test func HIDMappingIsPhysicalAndUnsupportedKeysRejectWholeBatch() throws {
        #expect(try MacHIDKeyMap.virtualKey(page: 7, usage: 4) == 0)
        #expect(try MacHIDKeyMap.virtualKey(page: 7, usage: 227) == 55)
        #expect(throws: MacInputError.unsupportedKey) { try MacHIDKeyMap.virtualKey(page: 12, usage: 4) }
        let builder = try MacInputEventBuilder(bounds: CGRect(x: 0, y: 0, width: 100, height: 100), initialLocation: .zero)
        #expect(throws: MacInputError.unsupportedKey) {
            try builder.prepare([.semantic(.press(executionShift)), .semantic(.press(.key(page: 7, usage: 0xA0)))])
        }
        let events = try builder.prepare([.semantic(.press(executionKey))])
        #expect(events.count == 1)
        #expect(events[0].event.getIntegerValueField(.keyboardEventKeycode) == 0)
        #expect(!events[0].event.flags.contains(.maskShift))
    }
    @Test func fnIsPostedAsFlagsChangedAndOnlyMarksKeysWhileHeld() throws {
        let builder = try MacInputEventBuilder(bounds: CGRect(x: 0, y: 0, width: 100, height: 100), initialLocation: .zero)
        let events = try builder.prepare([.semantic(.press(.appleFn)), .semantic(.press(executionKey)),
            .semantic(.release(executionKey)), .semantic(.release(.appleFn)), .semantic(.press(executionKey))])
        #expect(events.map { $0.event.type } == [.flagsChanged, .keyDown, .keyUp, .flagsChanged, .keyDown])
        #expect(events.map { $0.event.flags.contains(.maskSecondaryFn) } == [true, true, true, false, false])
        #expect(events.filter { $0.event.type == .flagsChanged }.map { $0.event.getIntegerValueField(.keyboardEventKeycode) } == [63, 63])
    }
    @Test(arguments: [UInt8(0), 1, 2]) func stationaryReleaseAnchorIsNotADrag(button: UInt8) throws {
        let builder = try MacInputEventBuilder(bounds: CGRect(x: 0, y: 0, width: 100, height: 100), initialLocation: .zero)
        let anchor = InputAnchor(x: 99, y: 10)
        let down: CGEventType = button == 0 ? .leftMouseDown : button == 1 ? .rightMouseDown : .otherMouseDown
        let up: CGEventType = button == 0 ? .leftMouseUp : button == 1 ? .rightMouseUp : .otherMouseUp
        let press = try builder.prepare([.anchor(anchor), .semantic(.press(.button(button)))])
        #expect(press.map { $0.event.type } == [.mouseMoved, down])
        let release = try builder.prepare([.motion(.init(dx: 1, dy: 0)), .anchor(anchor), .semantic(.release(.button(button)))])
        #expect(release.map { $0.event.type } == [up])
    }

    @Test func ModifierFlagsDragCoordinatesAndFractionalScrollArePreserved() throws {
        let builder = try MacInputEventBuilder(bounds: CGRect(x: -100, y: 0, width: 200, height: 100), initialLocation: .zero)
        let events = try builder.prepare([.semantic(.press(executionShift)), .semantic(.press(executionKey)), .semantic(.press(.button(0))),
                                          .motion(.init(dx: 1000, dy: 200, scrollX: 0.25, scrollY: -1.5)),
                                          .semantic(.release(executionKey)), .semantic(.release(executionShift)), .semantic(.release(.button(0)))])
        #expect(events[0].event.type == .flagsChanged)
        #expect(events[1].event.flags.contains(.maskShift))
        let drag = try #require(events.first { $0.event.type == .leftMouseDragged })
        #expect(drag.event.location == CGPoint(x: 99, y: 99))
        let scroll = try #require(events.first { $0.event.type == .scrollWheel })
        #expect(scroll.event.getIntegerValueField(.scrollWheelEventPointDeltaAxis1) == -1)
        #expect(scroll.event.getIntegerValueField(.scrollWheelEventPointDeltaAxis2) == 0)
        #expect(abs(scroll.event.getDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1) - (-0.15)) < 0.0001)
        #expect(abs(scroll.event.getDoubleValueField(.scrollWheelEventFixedPtDeltaAxis2) - 0.025) < 0.0001)
        #expect(events.allSatisfy { $0.event.getIntegerValueField(.eventSourceUserData) == MacInputEventBuilder.syntheticMarker })
        #expect(events.last?.event.flags.contains(.maskShift) == false)
    }
    @Test func pointScrollRemainderPreservesNetMotionAndDoesNotCrossLeaseFence() throws {
        let builder = try MacInputEventBuilder(bounds: CGRect(x: 0, y: 0, width: 100, height: 100), initialLocation: .zero)
        var integral: Int64 = 0
        for _ in 0..<4 {
            let event = try #require(builder.prepare([.motion(.init(scrollX: 0.25, scrollY: 0))]).first)
            integral += event.event.getIntegerValueField(.scrollWheelEventPointDeltaAxis2)
        }
        #expect(integral == 1)
        _ = try builder.prepare([.motion(.init(scrollX: 0.75, scrollY: 0))])
        builder.fenceMotion()
        let after = try #require(builder.prepare([.motion(.init(scrollX: 0.25, scrollY: 0))]).first)
        #expect(after.event.getIntegerValueField(.scrollWheelEventPointDeltaAxis2) == 0)
        builder.fenceMotion()
        var fixedSum: Int64 = 0
        for _ in 0..<10 {
            let event = try #require(builder.prepare([.motion(.init(scrollX: 1.0, scrollY: 0))]).first)
            fixedSum += event.event.getIntegerValueField(.scrollWheelEventFixedPtDeltaAxis2)
        }
        #expect(fixedSum == 65536)
    }
    @Test func discreteScrollPreservesWholeLinesHiResSubLinesAndCaptureRoundTrip() throws {
        let builder = try MacInputEventBuilder(bounds: CGRect(x: 0, y: 0, width: 200, height: 200), initialLocation: .init(x: 50, y: 50))

        // Whole-line mouse wheel round trip.
        let rawLine = try #require(CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 2, wheel1: -3, wheel2: 0, wheel3: 0))
        let capturedLine = try #require(MacCaptureReducer.scrollInput(from: rawLine))
        guard case let .semantic(lineSemantic) = capturedLine else { Issue.record("Expected discrete line scroll"); return }
        let preparedLine = try #require(builder.prepare([.semantic(lineSemantic)]).first)
        #expect(preparedLine.event.getIntegerValueField(.scrollWheelEventIsContinuous) == 0)
        #expect(preparedLine.event.getIntegerValueField(.scrollWheelEventDeltaAxis1) == -3)
        #expect(preparedLine.event.getIntegerValueField(.scrollWheelEventPointDeltaAxis1) == -30)
        let nsLine = try #require(NSEvent(cgEvent: preparedLine.event))
        #expect(!nsLine.hasPreciseScrollingDeltas)
        #expect(nsLine.scrollingDeltaY == -3.0)

        // HiRes 1/8-line wheel ticks accumulate to -1 integer line, -10 points, and -1.0 fixed line over 8 ticks.
        var lineSum: Int64 = 0
        var pointSum: Int64 = 0
        var fixedSum: Int64 = 0
        for _ in 0..<8 {
            let prepared = try #require(builder.prepare([.semantic(.discreteScroll(x: 0, y: -0.125))]).first)
            #expect(prepared.event.getIntegerValueField(.scrollWheelEventIsContinuous) == 0)
            lineSum += prepared.event.getIntegerValueField(.scrollWheelEventDeltaAxis1)
            pointSum += prepared.event.getIntegerValueField(.scrollWheelEventPointDeltaAxis1)
            fixedSum += prepared.event.getIntegerValueField(.scrollWheelEventFixedPtDeltaAxis1)
            let nsSub = try #require(NSEvent(cgEvent: prepared.event))
            #expect(!nsSub.hasPreciseScrollingDeltas)
            #expect(abs(nsSub.scrollingDeltaY - (-0.125)) < 0.001)
        }
        #expect(lineSum == -1)
        #expect(pointSum == -10)
        #expect(fixedSum == -65536)

        // Continuous trackpad / smooth scroll round trip preserves full pixel magnitude (no 10x shrink).
        let rawPixel = try #require(CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2, wheel1: -15, wheel2: 4, wheel3: 0))
        let capturedPixel = try #require(MacCaptureReducer.scrollInput(from: rawPixel))
        guard case let .motion(pixelTotals) = capturedPixel else { Issue.record("Expected continuous pixel scroll"); return }
        let preparedPixel = try #require(builder.prepare([.motion(pixelTotals)]).first)
        #expect(preparedPixel.event.getIntegerValueField(.scrollWheelEventIsContinuous) == 1)
        #expect(preparedPixel.event.getIntegerValueField(.scrollWheelEventPointDeltaAxis1) == -15)
        #expect(preparedPixel.event.getIntegerValueField(.scrollWheelEventPointDeltaAxis2) == 4)
        let nsPixel = try #require(NSEvent(cgEvent: preparedPixel.event))
        #expect(nsPixel.hasPreciseScrollingDeltas)
        #expect(nsPixel.scrollingDeltaY == -15.0)
        #expect(nsPixel.scrollingDeltaX == 4.0)
        #expect(abs(nsPixel.deltaY - (-1.5)) < 0.001)

        // Discrete remainders do not leak across lease boundaries.
        _ = try builder.prepare([.semantic(.discreteScroll(x: 0, y: -0.05))])
        builder.fenceMotion()
        let afterFence = try #require(builder.prepare([.semantic(.discreteScroll(x: 0, y: -0.05))]).first)
        #expect(afterFence.event.getIntegerValueField(.scrollWheelEventPointDeltaAxis1) == 0)
    }

    @Test func scrollMarkerAllowsDownstreamProcessorsLikeMosToRetagCopies() throws {
        let builder = try MacInputEventBuilder(bounds: CGRect(x: 0, y: 0, width: 200, height: 200), initialLocation: .init(x: 50, y: 50))
        let discrete = try #require(builder.prepare([.semantic(.discreteScroll(x: 0, y: -1))]).first).event
        let continuous = try #require(builder.prepare([.motion(.init(scrollX: 0, scrollY: -12))]).first).event

        let downstreamMarker: Int64 = 0x1234_5678
        for event in [discrete, continuous] {
            #expect(event.getIntegerValueField(.eventSourceUserData) == MacInputEventBuilder.syntheticMarker)
            // Downstream scroll smoothers (such as Mos) clone incoming scroll events and
            // stamp their own recursion marker; a per-event override would lock Quartz's
            // field across `copy()` and cause Mos to swallow every derived scroll event.
            let copied = try #require(event.copy())
            copied.setIntegerValueField(.eventSourceUserData, value: downstreamMarker)
            #expect(copied.getIntegerValueField(.eventSourceUserData) == downstreamMarker)
        }
    }
    @Test func idleTimerExpiresLeaseAndReleasesOnOneWorkerThread() async throws {
        let fixture = ExecutionFixture()
        let log = SinkLog()
        let executor = InputExecutionThread(localTarget: executionTarget) { LoggedSink(log) }
        fixture.begin(executor, ttl: 60)
        try await until { log.storage.withLock { $0.reachedPress && $0.held.isEmpty } }
        #expect(log.storage.withLock { $0.threads.count == 1 })
        #expect(executor.drainObservations().contains { $0.result.disposition == .revoked(.expired) })
        executor.stop()
        await executor.waitUntilStopped()
    }
    @Test func queueOverflowStopsOwnerAndReleasesInsteadOfDroppingKeyUp() async throws {
        let fixture = ExecutionFixture()
        let log = SinkLog(blockOnPress: true)
        let executor = InputExecutionThread(localTarget: executionTarget) { LoggedSink(log) }
        fixture.begin(executor, ttl: 2000)
        try await until { log.storage.withLock { $0.reachedPress } }
        var rejected = false
        for _ in 0...InputExecutionThread.maximumQueuedCommands {
            if !executor.submit(.renew(fixture.lease, ttl: 2000)) { rejected = true }
        }
        #expect(rejected)
        log.blocked.signal()
        await executor.waitUntilStopped()
        #expect(log.storage.withLock { $0.held.isEmpty })
        #expect(executor.peakQueuedCommands == InputExecutionThread.maximumQueuedCommands)
        #expect(executor.terminalFailure?.contains("overflow") == true)
        #expect(!executor.submit(.permission(true)))
    }
    @Test func partialSinkFailureRunsIndependentEmergencyReleaseAndStops() async throws {
        let fixture = ExecutionFixture()
        let log = SinkLog(failOnPress: true)
        let executor = InputExecutionThread(localTarget: executionTarget) { LoggedSink(log) }
        fixture.begin(executor, ttl: 2000)
        await executor.waitUntilStopped()
        #expect(log.storage.withLock { $0.reachedPress && $0.held.isEmpty && $0.emergencyReleases > 0 })
        #expect(executor.terminalFailure?.contains("sink failure") == true)
    }
    @Test func explicitDisconnectReleasesBeforeStopping() async throws {
        let fixture = ExecutionFixture()
        let log = SinkLog()
        let executor = InputExecutionThread(localTarget: executionTarget) { LoggedSink(log) }
        fixture.begin(executor, ttl: 2000)
        try await until { log.storage.withLock { $0.reachedPress } }
        #expect(executor.submit(.revoke(.disconnected)))
        try await until { log.storage.withLock { $0.held.isEmpty } }
        executor.stop()
        await executor.waitUntilStopped()
    }
    @Test func executionReceiptWaitsForSinkCompletionAndDiscardedCommandsSettle() async throws {
        let log = SinkLog(blockOnPress: true), fixture = ExecutionFixture()
        let executor = InputExecutionThread(localTarget: executionTarget) { LoggedSink(log) }
        #expect(await executor.execute(.bind(fixture.session))?.result.disposition == .accepted)
        _ = await executor.execute(.permission(true))
        #expect(await executor.execute(.grant(fixture.lease, ttl: 1_000))?.result.disposition == .accepted)
        let completed = Mutex(false)
        let applying = Task {
            let receipt = await executor.execute(.reliable(.enter(epoch: 1, anchor: .init(x: 0, y: 0), held: [executionKey]), sequence: 1, fixture.lease))
            completed.withLock { $0 = true }
            return receipt
        }
        try await until { log.storage.withLock { $0.reachedPress } }
        #expect(!completed.withLock { $0 })
        let abandoned = Task { await executor.execute(.renew(fixture.lease, ttl: 1_000)) }
        await Task.yield()
        executor.stop()
        log.blocked.signal()
        #expect(await applying.value?.result.disposition == .accepted)
        #expect(await abandoned.value == nil)
        await executor.waitUntilStopped()
        #expect(log.storage.withLock { $0.held.isEmpty })
        #expect(await executor.execute(.permission(true)) == nil)
    }
    @Test func sinkFailureAndSetupFailureNeverProduceSuccessfulReceipt() async throws {
        let log = SinkLog(failOnPress: true), fixture = ExecutionFixture()
        let executor = InputExecutionThread(localTarget: executionTarget) { LoggedSink(log) }
        _ = await executor.execute(.bind(fixture.session)); _ = await executor.execute(.permission(true))
        _ = await executor.execute(.grant(fixture.lease, ttl: 1_000))
        let receipt = await executor.execute(.reliable(.enter(epoch: 1, anchor: .init(x: 0, y: 0), held: [executionKey]), sequence: 1, fixture.lease))
        #expect(receipt?.failure?.contains("sink failure") == true)
        #expect(receipt?.result.disposition == .revoked(.emergency))
        await executor.waitUntilStopped()
        let unavailable = InputExecutionThread(localTarget: executionTarget) { throw FakeSinkError.failedAfterPress }
        #expect(await unavailable.execute(.bind(fixture.session)) == nil)
        await unavailable.waitUntilStopped()
    }
    @Test func overflowCompletesAcknowledgedQueueInsteadOfStrandingContinuations() async throws {
        let log = SinkLog(blockOnPress: true), fixture = ExecutionFixture()
        let executor = InputExecutionThread(localTarget: executionTarget) { LoggedSink(log) }
        fixture.begin(executor, ttl: 1_000)
        try await until { log.storage.withLock { $0.reachedPress } }
        let receiptTask = Task { await executor.execute(.renew(fixture.lease, ttl: 1_000)) }
        await Task.yield()
        for _ in 0...InputExecutionThread.maximumQueuedCommands { _ = executor.submit(.renew(fixture.lease, ttl: 1_000)) }
        #expect(await receiptTask.value == nil)
        log.blocked.signal(); await executor.waitUntilStopped()
        #expect(executor.terminalFailure?.contains("overflow") == true)
        #expect(log.storage.withLock { $0.held.isEmpty })
    }

}
