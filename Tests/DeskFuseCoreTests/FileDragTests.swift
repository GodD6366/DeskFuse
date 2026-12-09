import CoreGraphics
import Foundation
import Testing
@testable import DeskFuseCore

// MARK: Crossing gate

@Suite("File drag crossing gate")
struct FileDragGateTests {
    private func probe(buttons: Set<UInt32> = [0], modifier: Bool = false, baseline: Int? = 5, count: Int = 6, files: Bool = true) -> FileDragProbe {
        FileDragProbe(heldButtons: buttons, modifierHeld: modifier, baselineChangeCount: baseline, changeCount: count, hasFileURLs: files)
    }

    @Test func aFinderFileDragWithTheLeftButtonCrosses() {
        #expect(FileDragGate.decide(probe(), peerSupportsFileDrag: true) == .fileDrag)
    }

    @Test func nothingHeldIsAnOrdinaryCrossingAndModifiersStillBlockIt() {
        #expect(FileDragGate.decide(probe(buttons: []), peerSupportsFileDrag: true) == .free)
        #expect(FileDragGate.decide(probe(buttons: []), peerSupportsFileDrag: false) == .free)
        #expect(FileDragGate.decide(probe(buttons: [], modifier: true), peerSupportsFileDrag: true) == .blocked)
    }

    @Test func windowDragsRubberBandsAndSelectionsStayLocal() {
        // A window drag / rubber band / text selection never writes the drag pasteboard: the count equals the baseline.
        #expect(FileDragGate.decide(probe(count: 5), peerSupportsFileDrag: true) == .blocked)
        // A stale file list from an older drag is not "this press".
        #expect(FileDragGate.decide(probe(baseline: nil), peerSupportsFileDrag: true) == .blocked)
        // Dragging text or an image the pasteboard carries without a file URL.
        #expect(FileDragGate.decide(probe(files: false), peerSupportsFileDrag: true) == .blocked)
    }

    @Test func otherButtonsAndModifiersAndUnnegotiatedPeersStillBlock() {
        #expect(FileDragGate.decide(probe(buttons: [1]), peerSupportsFileDrag: true) == .blocked)
        #expect(FileDragGate.decide(probe(buttons: [0, 1]), peerSupportsFileDrag: true) == .blocked)
        #expect(FileDragGate.decide(probe(buttons: [0, 2]), peerSupportsFileDrag: true) == .blocked)
        #expect(FileDragGate.decide(probe(modifier: true), peerSupportsFileDrag: true) == .blocked)
        #expect(FileDragGate.decide(probe(), peerSupportsFileDrag: false) == .blocked)
    }

    @Test func baselineFollowsThePasteboardOnlyWhileNoButtonIsDown() {
        var baseline = FileDragBaseline()
        #expect(baseline.changeCount == nil)
        baseline.observe(anyButtonDown: false, changeCount: 3)
        #expect(baseline.changeCount == 3)
        baseline.observe(anyButtonDown: true, changeCount: 4)   // the drag session wrote the pasteboard
        #expect(baseline.changeCount == 3)
        baseline.observe(anyButtonDown: false, changeCount: 4)
        #expect(baseline.changeCount == 4)
        baseline.reset()
        #expect(baseline.changeCount == nil)
    }

    @Test func captureAllowsOnlyTheNamedButtonsToBeHeldAtStart() {
        func blocking(flags: CGEventFlags = [], allowing: Set<UInt32> = [], down: Set<UInt32>) -> Bool {
            MacInputCapture.hasBlockingHeldControls(modifierFlags: flags, forwardsFn: true, allowingButtons: allowing, buttonIsDown: { down.contains($0) })
        }
        #expect(blocking(down: [0]))                              // unchanged default: any button blocks
        #expect(!blocking(allowing: [0], down: [0]))              // the carried drag's left button is allowed
        #expect(blocking(allowing: [0], down: [0, 1]))            // …but not together with another button
        #expect(blocking(allowing: [0], down: [2]))
        #expect(blocking(flags: .maskCommand, allowing: [0], down: [0]))
        #expect(!blocking(allowing: [0], down: []))
    }

    @Test func aCarriedButtonReleaseIsNotAProtocolFault() {
        let buffer = MacCaptureBuffer(deadline: 10_000) {}
        var carried = MacCaptureReducer(initiallyHeld: [.button(0)])
        let consumed = carried.append(.button(0, down: false), synthetic: false, to: buffer, now: 1)
        #expect(consumed)
        #expect(buffer.drain().events == [.semantic(.release(.button(0)))])
        // Without the seed the same release has no matching press: capture stops as unsupported.
        let strict = MacCaptureBuffer(deadline: 10_000) {}
        var ordinary = MacCaptureReducer()
        let strictConsumed = ordinary.append(.button(0, down: false), synthetic: false, to: strict, now: 1)
        #expect(!strictConsumed)
        #expect(strict.drain().stopped == .unsupported)
    }

    @Test func syntheticEscapeIsNeverForwardedToThePeer() {
        // The cancel Esc posted on the source machine carries the DeskFuse marker; capture must pass it through locally.
        let buffer = MacCaptureBuffer(deadline: 10_000) {}
        var reducer = MacCaptureReducer(initiallyHeld: [.button(0)])
        let consumed = reducer.append(.key(virtualKey: MacDragCancel.escapeVirtualKey.asUInt16, down: true, repeating: false), synthetic: true, to: buffer, now: 1)
        #expect(!consumed)
        #expect(buffer.drain().events.isEmpty)
    }
}

private extension CGKeyCode { var asUInt16: UInt16 { UInt16(self) } }

// MARK: Wire messages

@Suite("File drag wire messages")
struct FileDragMessageTests {
    private func summary(names: [String] = ["a.txt", "Folder"], id: UUID = UUID()) throws -> FileDragSummary {
        try FileDragSummary(dragID: id, items: names.enumerated().map { try FileDragItem(name: $1, byteCount: UInt64(100 + $0), isDirectory: $1 == "Folder") })
    }

    @Test func messagesRoundTripExactly() throws {
        let id = UUID()
        let manifest = try TransferManifest(entries: [TransferEntry(path: "a.txt", kind: .file, byteCount: 3, sha256: Data(repeating: 7, count: 32))])
        for message in [TransferControlMessage.dragBegin(try summary(id: id)),
                        .dragOffer(dragID: id, manifest: manifest),
                        .dragEnd(dragID: id, reason: .dropped)] {
            #expect(try TransferControlMessage.decode(message.encoded()) == message)
            #expect(message.requiresFileDrag)
        }
        for reason in FileDragEndReason.allCases {
            #expect(try TransferControlMessage.decode(TransferControlMessage.dragEnd(dragID: id, reason: reason).encoded()) == .dragEnd(dragID: id, reason: reason))
        }
        #expect(!TransferControlMessage.offer(manifest).requiresFileDrag)
        #expect(!TransferControlMessage.clipboardOffer(manifest).requiresFileDrag)
    }

    @Test func summaryTotalsAndLimitsAreEnforced() throws {
        #expect(try summary().totalBytes == 201)
        #expect(throws: TransferError.self) { try FileDragSummary(items: []) }
        let many = try (0..<17).map { try FileDragItem(name: "f\($0)", byteCount: 1, isDirectory: false) }
        #expect(throws: TransferError.self) { try FileDragSummary(items: many) }
        #expect(throws: TransferError.self) { try FileDragItem(name: "a/b", byteCount: 1, isDirectory: false) }
        #expect(throws: TransferError.self) { try FileDragItem(name: "..", byteCount: 1, isDirectory: false) }
    }

    @Test func malformedDragMessagesAreRejected() throws {
        let id = UUID()
        let good = try TransferControlMessage.dragBegin(summary(id: id)).encoded()
        #expect(throws: TransferError.self) { try TransferControlMessage.decode(good.dropLast()) }
        #expect(throws: TransferError.self) { try TransferControlMessage.decode(good + Data([0])) }
        var badEnd = try TransferControlMessage.dragEnd(dragID: id, reason: .cancelled).encoded()
        badEnd[badEnd.count - 1] = 99
        #expect(throws: TransferError.self) { try TransferControlMessage.decode(badEnd) }
        #expect(throws: TransferError.self) { try TransferControlMessage.decode(try TransferControlMessage.dragEnd(dragID: id, reason: .cancelled).encoded() + Data([1])) }
    }

    @Test func existingTransferMessagesDecodeUnchanged() throws {
        let manifest = try TransferManifest(entries: [TransferEntry(path: "a.txt", kind: .file, byteCount: 3, sha256: Data(repeating: 7, count: 32))])
        for message in [TransferControlMessage.offer(manifest), .clipboardOffer(manifest), .clipboardAvailability(true),
                        .receipt(transferID: manifest.transferID, manifestHash: manifest.sha256, status: .accepted),
                        .withdraw(transferID: manifest.transferID, manifestHash: manifest.sha256)] {
            #expect(try TransferControlMessage.decode(message.encoded()) == message)
        }
    }
}

@Suite("File drag capability negotiation")
struct FileDragCapabilityTests {
    private let first = try! DeviceID(spkiSHA256: Array(repeating: 1, count: 32))
    private let second = try! DeviceID(spkiSHA256: Array(repeating: 2, count: 32))
    private let binding = ControlBinding(sessionID: UUID(uuidString: "00112233-4455-6677-8899-AABBCCDDEEFF")!, generation: 1)
    private func record(_ peer: DeviceID) -> TrustedPeer { TrustedPeer(deviceID: peer, pairingContextID: Data(repeating: 3, count: 32), trustedAt: Date()) }
    private func handshake(_ firstOptions: ControlSessionOptions, _ secondOptions: ControlSessionOptions) throws -> (ControlSession, ControlSession) {
        var a = try ControlSession(local: first, authenticatedPeer: second, trust: record(second), initiator: true, options: firstOptions, initialBinding: binding)
        var b = try ControlSession(local: second, authenticatedPeer: first, trust: record(first), initiator: false, options: secondOptions)
        let hello = try #require(a.start(now: 100).outbound.first)
        _ = try b.start(now: 100)
        let reply = try b.receive(hello, now: 101).outbound
        let ready = try #require(a.receive(reply[0], now: 102).outbound.first)
        _ = try a.receive(reply[1], now: 103)
        _ = try b.receive(ready, now: 104)
        return (a, b)
    }
    private let base: ControlCapabilities = [.heartbeat, .input, .bulk, .transfer, .transferLink]

    @Test func dragMessagesTravelOnlyWhenBothSidesNegotiatedEverything() throws {
        var (a, b) = try handshake(.init(capabilities: base.union(.fileDrag)), .init(capabilities: base.union(.fileDrag)))
        let end = TransferControlMessage.dragEnd(dragID: UUID(), reason: .cancelled)
        #expect(try b.receive(a.transfer(end), now: 105).transfer == end)
    }

    @Test func anUnnegotiatedPeerNeverSeesDragMessagesAndRejectsThem() throws {
        // The peer (e.g. Windows, or an older build) does not advertise `.fileDrag`.
        var (a, b) = try handshake(.init(capabilities: base.union(.fileDrag)), .init(capabilities: base))
        let begin = TransferControlMessage.dragBegin(try FileDragSummary(items: [FileDragItem(name: "a", byteCount: 1, isDirectory: false)]))
        // Ordinary transfer traffic is unaffected.
        let manifest = try TransferManifest(entries: [TransferEntry(path: "d", kind: .directory)])
        #expect(try b.receive(a.transfer(.offer(manifest)), now: 105).transfer == .offer(manifest))
        // The sender refuses to emit a drag message; a receiver that is handed one anyway treats it as a protocol fault.
        #expect(throws: ControlProtocolError.unsupportedCapability) { try a.transfer(begin) }
        #expect(throws: ControlProtocolError.unsupportedCapability) { try b.receive(.transfer(binding, begin), now: 106) }
    }

    @Test func dragNeedsInputAndTheTransferLinkToo() throws {
        let withoutLink: ControlCapabilities = [.heartbeat, .input, .bulk, .transfer, .fileDrag]
        let (a, _) = try handshake(.init(capabilities: withoutLink), .init(capabilities: withoutLink))
        let end = TransferControlMessage.dragEnd(dragID: UUID(), reason: .cancelled)
        #expect(throws: ControlProtocolError.unsupportedCapability) { try a.transfer(end) }
    }

    @Test func capabilityBitIsTheNextFreeOneAndDoesNotCollide() {
        #expect(ControlCapabilities.fileDrag.rawValue == 1 << 28)
        #expect(ControlCapabilities.fileDrag.isDisjoint(with: [.transferLink, .largeTransferChunks, .inputTrackpad, .clipboardCollections]))
    }
}

// MARK: Source lifecycle

@Suite("File drag source machine")
struct FileDragSourceMachineTests {
    private func summary() throws -> FileDragSummary { try FileDragSummary(items: [FileDragItem(name: "a.txt", byteCount: 1, isDirectory: false)]) }

    @Test func crossingAnnouncesSnapshotsThenCancelsTheLocalDragOnceCaptured() throws {
        var machine = FileDragSourceMachine()
        let s = try summary()
        #expect(machine.handle(.crossed(s, now: 0)) == [.sendBegin(s), .prepareSnapshot(dragID: s.dragID)])
        #expect(machine.phase == .preparing(s.dragID))
        #expect(machine.handle(.captureStarted) == [.cancelLocalDrag])
        #expect(machine.handle(.snapshotReady(dragID: s.dragID, now: 10)).isEmpty)
        #expect(machine.phase == .offered(s.dragID))
        // Dropped at the target: peer reports, snapshot is released, nothing echoed back.
        #expect(machine.handle(.peerEnded(dragID: s.dragID, .dropped)) == [.releaseSnapshot(dragID: s.dragID)])
        #expect(!machine.isActive)
    }

    @Test func aSecondCrossingWhileOneIsActiveIsIgnored() throws {
        var machine = FileDragSourceMachine()
        let s = try summary()
        _ = machine.handle(.crossed(s, now: 0))
        #expect(machine.handle(.crossed(try summary(), now: 1)).isEmpty)
        #expect(machine.phase.dragID == s.dragID)
    }

    @Test func snapshotFailureOrPeerRefusalEndsTheDragAndTellsThePeer() throws {
        for phase in ["preparing", "offered"] {
            var machine = FileDragSourceMachine()
            let s = try summary()
            _ = machine.handle(.crossed(s, now: 0))
            if phase == "offered" { _ = machine.handle(.snapshotReady(dragID: s.dragID, now: 1)) }
            #expect(machine.handle(.snapshotFailed(dragID: s.dragID)) == [.sendEnd(dragID: s.dragID, .failed), .releaseSnapshot(dragID: s.dragID)])
            #expect(!machine.isActive)
        }
    }

    @Test func returnEmergencyAndDisconnectAllCleanUp() throws {
        let s = try summary()
        for (event, notifies) in [(FileDragSourceMachine.Event.returnedLocal, true), (.emergency, true), (.disconnected, false)] {
            var machine = FileDragSourceMachine()
            _ = machine.handle(.crossed(s, now: 0))
            _ = machine.handle(.snapshotReady(dragID: s.dragID, now: 1))
            let effects = machine.handle(event)
            #expect(effects.contains(.releaseSnapshot(dragID: s.dragID)))
            #expect(effects.contains(.sendEnd(dragID: s.dragID, .cancelled)) == notifies)
            #expect(!machine.isActive)
            #expect(machine.handle(.peerEnded(dragID: s.dragID, .dropped)).isEmpty)   // late peer report: nothing to do
        }
    }

    @Test func staleEventsForAnotherDragAreIgnored() throws {
        var machine = FileDragSourceMachine()
        let s = try summary()
        _ = machine.handle(.crossed(s, now: 0))
        #expect(machine.handle(.snapshotReady(dragID: UUID(), now: 1)).isEmpty)
        #expect(machine.handle(.peerEnded(dragID: UUID(), .dropped)).isEmpty)
        #expect(machine.phase == .preparing(s.dragID))
    }

    @Test func holdingWithoutReleasingTimesOutButHoldingWhileThePeerPullsDoesNot() throws {
        var machine = FileDragSourceMachine()
        let s = try summary()
        _ = machine.handle(.crossed(s, now: 0))
        _ = machine.handle(.snapshotReady(dragID: s.dragID, now: 1))
        #expect(machine.handle(.tick(now: FileDragSourceMachine.holdTimeoutMilliseconds - 1, pulling: false)).isEmpty)
        let effects = machine.handle(.tick(now: FileDragSourceMachine.holdTimeoutMilliseconds, pulling: false))
        #expect(effects == [.sendEnd(dragID: s.dragID, .timeout), .releaseSnapshot(dragID: s.dragID)])
    }

    @Test func afterTheReleaseThePeerHasALimitedTimeToStartAndPullingKeepsItAlive() throws {
        var machine = FileDragSourceMachine()
        let s = try summary()
        _ = machine.handle(.crossed(s, now: 0))
        _ = machine.handle(.snapshotReady(dragID: s.dragID, now: 1))
        _ = machine.handle(.buttonReleased(now: 1_000))
        #expect(machine.hasReleased)
        // A long pull: ticks report activity, the idle clock restarts every time.
        var now: UInt64 = 1_000
        for _ in 0..<10 {
            now += FileDragSourceMachine.releaseTimeoutMilliseconds - 1
            #expect(machine.handle(.tick(now: now, pulling: true)).isEmpty)
        }
        // Silence after the last pull: give up.
        #expect(machine.handle(.tick(now: now + FileDragSourceMachine.releaseTimeoutMilliseconds - 1, pulling: false)).isEmpty)
        let effects = machine.handle(.tick(now: now + FileDragSourceMachine.releaseTimeoutMilliseconds, pulling: false))
        #expect(effects.contains(.sendEnd(dragID: s.dragID, .timeout)))
    }

    @Test func aSnapshotThatNeverFinishesTimesOut() throws {
        var machine = FileDragSourceMachine()
        let s = try summary()
        _ = machine.handle(.crossed(s, now: 0))
        #expect(machine.handle(.tick(now: FileDragSourceMachine.snapshotTimeoutMilliseconds, pulling: false)).contains(.sendEnd(dragID: s.dragID, .timeout)))
    }
}

// MARK: Target lifecycle

@Suite("File drag target machine")
struct FileDragTargetMachineTests {
    private func summary(_ name: String = "a.txt") throws -> FileDragSummary { try FileDragSummary(items: [FileDragItem(name: name, byteCount: 1, isDirectory: false)]) }

    private func armed(_ s: FileDragSummary, offerAt: UInt64? = nil) -> FileDragTargetMachine {
        var machine = FileDragTargetMachine()
        _ = machine.handle(.begin(s, now: 0))
        if let offerAt { _ = machine.handle(.offer(dragID: s.dragID, transferID: s.dragID, now: offerAt)) }
        return machine
    }

    @Test func dropAcceptedByTheDestinationPullsAndFinishesAsDropped() throws {
        let s = try summary()
        var machine = FileDragTargetMachine()
        #expect(machine.handle(.begin(s, now: 0)) == [.showDragWindow(s)])
        #expect(machine.handle(.sessionBegan(now: 50)).isEmpty)
        #expect(machine.handle(.offer(dragID: s.dragID, transferID: s.dragID, now: 100)).isEmpty)   // not pulled before the drop
        #expect(machine.handle(.sessionEnded(accepted: true, escaped: false, now: 200)) == [.startPull(dragID: s.dragID, transferID: s.dragID, mode: .promise)])
        #expect(machine.handle(.promiseRequested(now: 210)).isEmpty)                                 // already pulling
        #expect(machine.handle(.pullFinished(.promise)) == [.dismissDragWindow, .sendEnd(dragID: s.dragID, .dropped)])
        #expect(!machine.isActive)
    }

    @Test func aDropBeforeTheSnapshotIsOfferedWaitsForTheOffer() throws {
        let s = try summary()
        var machine = armed(s)
        _ = machine.handle(.sessionBegan(now: 1))
        #expect(machine.handle(.promiseRequested(now: 50)).isEmpty)
        #expect(machine.phase == .dropped(s, .promise))
        #expect(machine.handle(.offer(dragID: s.dragID, transferID: s.dragID, now: 60)) == [.startPull(dragID: s.dragID, transferID: s.dragID, mode: .promise)])
    }

    @Test func aRefusedDropFallsBackToDownloads() throws {
        let s = try summary()
        var machine = armed(s, offerAt: 10)
        _ = machine.handle(.sessionBegan(now: 20))
        #expect(machine.handle(.sessionEnded(accepted: false, escaped: false, now: 100)) == [.startPull(dragID: s.dragID, transferID: s.dragID, mode: .downloads)])
        #expect(machine.handle(.pullFinished(.downloads)) == [.notifySavedToDownloads(s), .dismissDragWindow, .sendEnd(dragID: s.dragID, .savedToDownloads)])
    }

    @Test func aRefusedDropWithoutOfferYetStillFallsBackOnceOffered() throws {
        let s = try summary()
        var machine = armed(s)
        _ = machine.handle(.sessionBegan(now: 1))
        #expect(machine.handle(.sessionEnded(accepted: false, escaped: false, now: 2)).isEmpty)
        #expect(machine.phase == .dropped(s, .downloads))
        #expect(machine.handle(.offer(dragID: s.dragID, transferID: s.dragID, now: 3)) == [.startPull(dragID: s.dragID, transferID: s.dragID, mode: .downloads)])
    }

    @Test func escapeCancelsAndTransfersNothing() throws {
        let s = try summary()
        var machine = armed(s, offerAt: 10)
        _ = machine.handle(.sessionBegan(now: 20))
        let effects = machine.handle(.sessionEnded(accepted: false, escaped: true, now: 30))
        #expect(effects == [.cancelPull(dragID: s.dragID), .dismissDragWindow, .sendEnd(dragID: s.dragID, .cancelled)])
        #expect(!effects.contains { if case .startPull = $0 { true } else { false } })
        #expect(!machine.isActive)
    }

    @Test func aPromiseRacingARefusalWins() throws {
        let s = try summary()
        var machine = armed(s)
        _ = machine.handle(.sessionBegan(now: 1))
        _ = machine.handle(.sessionEnded(accepted: false, escaped: false, now: 2))   // looked refused…
        #expect(machine.phase == .dropped(s, .downloads))
        _ = machine.handle(.promiseRequested(now: 3))                                // …but the app did take the promise
        #expect(machine.phase == .dropped(s, .promise))
    }

    @Test func pullFailureReportsAndCleansUp() throws {
        let s = try summary()
        var machine = armed(s, offerAt: 1)
        _ = machine.handle(.sessionBegan(now: 2))
        _ = machine.handle(.sessionEnded(accepted: true, escaped: false, now: 3))
        let effects = machine.handle(.pullFailed("断开"))
        #expect(effects == [.cancelPull(dragID: s.dragID), .notifyFailure("断开"), .dismissDragWindow, .sendEnd(dragID: s.dragID, .failed)])
        #expect(!machine.isActive)
    }

    @Test func theSourceEndingOrDisconnectingCancelsEverythingWithoutEchoing() throws {
        let s = try summary()
        for event in [FileDragTargetMachine.Event.sourceEnded(dragID: s.dragID, .cancelled), .disconnected] {
            var machine = armed(s, offerAt: 1)
            _ = machine.handle(.sessionBegan(now: 2))
            let effects = machine.handle(event)
            #expect(effects == [.cancelPull(dragID: s.dragID), .cancelSession, .dismissDragWindow])
            #expect(!machine.isActive)
        }
        var machine = armed(s)
        #expect(machine.handle(.sourceEnded(dragID: UUID(), .cancelled)).isEmpty)   // another drag's report
        #expect(machine.isActive)
    }

    @Test func aSecondBeginWhileBusyIsRefusedAndNeverReplacesTheFirst() throws {
        let first = try summary("a"), second = try summary("b")
        var machine = armed(first)
        #expect(machine.handle(.begin(second, now: 5)) == [.sendEnd(dragID: second.dragID, .cancelled)])
        #expect(machine.phase.summary == first)
    }

    @Test func offersForAnotherDragAreIgnored() throws {
        let s = try summary()
        var machine = armed(s)
        #expect(machine.handle(.offer(dragID: UUID(), transferID: UUID(), now: 1)).isEmpty)
        #expect(machine.offered == nil)
    }

    @Test func theInjectedPressMustStartASessionPromptly() throws {
        let s = try summary()
        var machine = armed(s)
        #expect(machine.handle(.tick(now: FileDragTargetMachine.armTimeoutMilliseconds - 1, pullProgressed: false)).isEmpty)
        let effects = machine.handle(.tick(now: FileDragTargetMachine.armTimeoutMilliseconds, pullProgressed: false))
        #expect(effects.contains(.sendEnd(dragID: s.dragID, .failed)))
        #expect(effects.contains(.dismissDragWindow))
        #expect(!machine.isActive)
        var failed = armed(s)
        #expect(failed.handle(.sessionFailedToBegin).contains(.sendEnd(dragID: s.dragID, .failed)))
    }

    @Test func aHeldDragThatNeverEndsAndASilentPullBothTimeOut() throws {
        let s = try summary()
        var hold = armed(s)
        _ = hold.handle(.sessionBegan(now: 0))
        #expect(hold.handle(.tick(now: FileDragTargetMachine.holdTimeoutMilliseconds, pullProgressed: false)) == [.cancelSession, .dismissDragWindow, .sendEnd(dragID: s.dragID, .timeout)])
        var pull = armed(s, offerAt: 0)
        _ = pull.handle(.sessionBegan(now: 0))
        _ = pull.handle(.sessionEnded(accepted: true, escaped: false, now: 100))
        #expect(pull.handle(.tick(now: 100 + FileDragTargetMachine.pullTimeoutMilliseconds - 1, pullProgressed: true)).isEmpty)
        #expect(pull.handle(.tick(now: 100 + 2 * FileDragTargetMachine.pullTimeoutMilliseconds - 2, pullProgressed: false)).isEmpty)
        #expect(pull.handle(.tick(now: 100 + 2 * FileDragTargetMachine.pullTimeoutMilliseconds, pullProgressed: false)).contains(.sendEnd(dragID: s.dragID, .timeout)))
    }

    @Test func aDropWhoseSnapshotNeverArrivesTimesOut() throws {
        let s = try summary()
        var machine = armed(s)
        _ = machine.handle(.sessionBegan(now: 0))
        _ = machine.handle(.sessionEnded(accepted: true, escaped: false, now: 10))
        #expect(machine.phase == .dropped(s, .promise))
        let effects = machine.handle(.tick(now: 10 + FileDragTargetMachine.offerTimeoutMilliseconds, pullProgressed: false))
        #expect(effects.contains(.sendEnd(dragID: s.dragID, .timeout)))
        #expect(!machine.isActive)
    }
}
