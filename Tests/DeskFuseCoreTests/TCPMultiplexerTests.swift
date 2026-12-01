import Foundation
import Testing
@testable import DeskFuseCore

private func transfer(_ sender: inout TCPMultiplexer, _ receiver: inout TCPMultiplexer, now: UInt64 = 0) throws -> [TCPMuxEvent] {
    var events: [TCPMuxEvent] = []
    for _ in 0..<1024 {
        guard let frame = try sender.nextFrame(now: now) else { return events }
        events += try receiver.receive(frame, now: now)
    }
    throw TCPMuxError.controlFlood
}

private func connected(_ channel: TCPChannel = .data) throws -> (TCPMultiplexer, TCPMultiplexer, UInt32) {
    var a = TCPMultiplexer(role: .client, localSessionInitiator: true)
    var b = TCPMultiplexer(role: .server, localSessionInitiator: false)
    let id = try a.open(channel)
    _ = try transfer(&a, &b)
    _ = try transfer(&b, &a)
    return (a, b, id)
}

@Suite("TCP candidate framing and multiplexing")
struct TCPMultiplexerTests {
    @Test func arbitraryReadBoundariesAndMultipleFrames() throws {
        let frames = try [TCPFrame(channel: .control, operation: .open, streamID: 1, payload: Data([0, 0, 0, 2, 0])),
                          TCPFrame(channel: .data, operation: .data, streamID: 3, payload: Data(repeating: 87, count: 32_768)),
                          TCPFrame(channel: .data, operation: .fin, streamID: 3)]
        let encoded = frames.reduce(Data()) { $0 + $1.encoded }
        for chunkSize in [1, 2, 3, 7, 11, 12, 13, 1024, 32768, 65536] {
            var decoder = TCPFrameDecoder()
            var decoded: [TCPFrame] = []
            for offset in stride(from: 0, to: encoded.count, by: chunkSize) {
                decoded += try decoder.append(encoded.subdata(in: offset..<min(offset + chunkSize, encoded.count)))
                #expect(decoder.bufferedBytes <= TCPFrame.maximumPayload + TCPFrame.headerBytes)
            }
            #expect(decoded == frames)
            try decoder.endOfStream()
        }
    }

    @Test(arguments: [0, 1, 2, 3, 4, 8]) func malformedHeaderFailsBeforePayloadAllocation(offset: Int) throws {
        var bytes = try TCPFrame(channel: .data, operation: .data, streamID: 1).encoded
        if offset == 4 { bytes[4] = 0 }
        else if offset == 8 { bytes.replaceSubrange(8..<12, with: UInt32.max.littleEndianData) }
        else { bytes[offset] = 255 }
        var decoder = TCPFrameDecoder()
        #expect(throws: (any Error).self) { try decoder.append(bytes) }
        #expect(decoder.isClosed)
        #expect(decoder.bufferedBytes == 0)
        #expect(throws: TCPMuxError.closed) { try decoder.append(Data()) }
    }

    @Test func incompleteEndOfStreamIsNeverSuccessful() throws {
        var decoder = TCPFrameDecoder()
        _ = try decoder.append(Data([1, 2]))
        #expect(throws: TCPMuxError.truncatedFrame) { try decoder.endOfStream() }
        #expect(decoder.isClosed)
    }

    @Test func oppositeIDParityAndBidirectionalOpenCredit() throws {
        var a = TCPMultiplexer(role: .client, localSessionInitiator: true)
        var b = TCPMultiplexer(role: .server, localSessionInitiator: false)
        let aID = try a.open(.data, header: Data([9]))
        let bID = try b.open(.data)
        #expect(aID == 1 && bID == 2)
        try a.enqueue(Data([1]), on: aID)
        try b.enqueue(Data([2]), on: bID)
        let opened = try transfer(&a, &b)
        #expect(opened == [.opened(aID, .data, Data([9]))])
        #expect(b.receivedBytes == 0) // queued data cannot overtake acceptance.
        let reverseEvents = try transfer(&b, &a)
        #expect(reverseEvents.contains(.opened(bID, .data, Data())))
        #expect(reverseEvents.contains(.accepted(aID)))
        try b.enqueue(Data([3]), on: aID)
        _ = try transfer(&a, &b)
        _ = try transfer(&b, &a)
        #expect(try b.consume(aID, maximum: 1) == Data([1]))
        #expect(try a.consume(bID, maximum: 1) == Data([2]))
        #expect(try a.consume(aID, maximum: 1) == Data([3]))
    }

    @Test func senderStopsAtCreditAndResumesOnlyAfterActualConsumption() throws {
        var (a, b, id) = try connected()
        for _ in 0..<8 { try a.enqueue(Data(repeating: 42, count: 32768), on: id) }
        _ = try transfer(&a, &b)
        #expect(b.receivedBytes == TCPMultiplexer.defaultWindow)
        #expect(a.queuedSendBytes == TCPMultiplexer.defaultWindow)
        #expect(try a.nextFrame(now: 0) == nil)
        #expect(try b.nextFrame(now: 0) == nil)
        #expect(try b.consume(id, maximum: 50000).count == 50000)
        _ = try transfer(&b, &a)
        _ = try transfer(&a, &b)
        #expect(b.receivedBytes == TCPMultiplexer.defaultWindow)
        #expect(a.queuedSendBytes == TCPMultiplexer.defaultWindow - 50000)
    }

    @Test func dataReservationsLeaveSpaceForAllFourSingletons() throws {
        var a = TCPMultiplexer(role: .client, localSessionInitiator: true)
        for _ in 0..<60 { _ = try a.open(.data) }
        #expect(throws: TCPMuxError.resourceLimit) { try a.open(.data) }
        for channel in [TCPChannel.control, .inputControl, .motion, .audio] { _ = try a.open(channel) }
        #expect(a.activeStreamCount == 64)
        #expect(a.reservedReceiveBytes == TCPMultiplexer.bufferLimit)
        #expect(throws: TCPMuxError.invalidState) { try a.open(.control) }
    }

    @Test func largerWindowsReserveBytesBeforeGrantingCredit() throws {
        var a = TCPMultiplexer(role: .client, localSessionInitiator: true)
        for _ in 0..<30 { _ = try a.open(.data, window: TCPMultiplexer.maximumWindow) }
        #expect(a.reservedReceiveBytes == TCPMultiplexer.dataReservationLimit)
        #expect(throws: TCPMuxError.resourceLimit) { try a.open(.data) }
    }

    @Test func allApplicationSendBuffersAreBounded() throws {
        var a = TCPMultiplexer(role: .client, localSessionInitiator: true)
        for _ in 0..<30 {
            let id = try a.open(.data)
            for _ in 0..<8 { try a.enqueue(Data(repeating: 1, count: 32768), on: id) }
        }
        #expect(a.queuedSendBytes == TCPMultiplexer.dataReservationLimit)
        let data = try a.open(.data)
        #expect(throws: TCPMuxError.backpressure) { try a.enqueue(Data([1]), on: data) }
        for channel in [TCPChannel.control, .inputControl, .motion, .audio] {
            let id = try a.open(channel)
            for _ in 0..<4 { try a.enqueue(Data(repeating: 2, count: 32768), on: id) }
        }
        #expect(a.queuedSendBytes == TCPMultiplexer.bufferLimit)
    }

    @Test func weightedSchedulingNeverStarvesControlOrData() throws {
        var a = TCPMultiplexer(role: .client, localSessionInitiator: true)
        var b = TCPMultiplexer(role: .server, localSessionInitiator: false)
        for channel in TCPChannel.allCases {
            let id = try a.open(channel)
            for _ in 0..<8 { try a.enqueue(Data([channel.rawValue]), on: id) }
        }
        _ = try transfer(&a, &b)
        _ = try transfer(&b, &a)
        var channels: [TCPChannel] = []
        for _ in 0..<7 {
            let frame = try #require(try a.nextFrame(now: 0))
            channels.append(frame.channel)
        }
        #expect(channels == [.inputControl, .audio, .control, .motion, .inputControl, .audio, .data])
    }

    @Test func FINWaitsForBytesAndFinalCreditBeforeReclaim() throws {
        var (a, b, id) = try connected()
        try a.enqueue(Data([1, 2, 3]), on: id)
        try a.finish(id)
        try b.finish(id)
        _ = try transfer(&a, &b)
        _ = try transfer(&b, &a)
        #expect(a.activeStreamCount == 1)
        #expect(b.activeStreamCount == 1)
        #expect(try b.consume(id, maximum: 3) == Data([1, 2, 3]))
        _ = try transfer(&b, &a)
        #expect(a.activeStreamCount == 0 && b.activeStreamCount == 0)
        #expect(try a.open(.data) > id)
    }

    @Test func resetFencesDataAlreadySentInOppositeDirection() throws {
        var (a, b, id) = try connected()
        try b.enqueue(Data([1, 2, 3]), on: id)
        let inFlight = try #require(try b.nextFrame(now: 0))
        try a.cancel(id, now: 1)
        let reset = try #require(try a.nextFrame(now: 1))
        #expect(try a.receive(inFlight, now: 2).isEmpty)
        #expect(a.receivedBytes == 0 && a.activeStreamCount == 1)
        #expect(try b.receive(reset, now: 2).contains(.reset(id, .cancelled)))
        _ = try transfer(&b, &a, now: 3)
        #expect(a.activeStreamCount == 0 && b.activeStreamCount == 0)
        #expect(!a.isClosed && !b.isClosed)
    }

    @Test func simultaneousResetMustCompleteBothAcknowledgements() throws {
        var (a, b, id) = try connected()
        try a.cancel(id, reason: .cancelled, now: 1)
        try b.cancel(id, reason: .failed, now: 1)
        let requestA = try #require(try a.nextFrame(now: 1))
        let requestB = try #require(try b.nextFrame(now: 1))
        _ = try a.receive(requestB, now: 2)
        _ = try b.receive(requestA, now: 2)
        let ackA = try #require(try a.nextFrame(now: 2))
        let ackB = try #require(try b.nextFrame(now: 2))
        #expect(a.activeStreamCount == 1 && b.activeStreamCount == 1)
        _ = try a.receive(ackB, now: 3)
        _ = try b.receive(ackA, now: 3)
        #expect(a.activeStreamCount == 0 && b.activeStreamCount == 0)
    }

    @Test func cancelBeforeOpenIsSubmittedDoesNotSendUnknownReset() throws {
        var a = TCPMultiplexer(role: .client, localSessionInitiator: true)
        let id = try a.open(.data)
        try a.cancel(id, now: 0)
        #expect(try a.nextFrame(now: 0) == nil)
        #expect(a.activeStreamCount == 0)
        #expect(try a.open(.data) == id + 2)
    }

    @Test func resetTimeoutClosesConnectionInsteadOfLeakingTombstones() throws {
        var (a, _, id) = try connected()
        try a.cancel(id, now: 1)
        try a.tick(now: 1000)
        #expect(throws: TCPMuxError.resetTimeout) { try a.tick(now: 1001) }
        #expect(a.isClosed && a.activeStreamCount == 0)
    }

    @Test func validDataResetDoesNotCloseOtherChannels() throws {
        var (a, b, id) = try connected()
        let controlID = try a.open(.control)
        _ = try transfer(&a, &b)
        _ = try transfer(&b, &a)

        try a.cancel(id, now: 1)
        #expect(try transfer(&a, &b, now: 1) == [.reset(id, .cancelled)])
        #expect(try transfer(&b, &a, now: 1) == [.closed(id)])
        #expect(!a.contains(id) && !b.contains(id))

        try a.enqueue(Data([7]), on: controlID)
        #expect(try transfer(&a, &b, now: 1) == [.readable(controlID)])
        #expect(try b.consume(controlID, maximum: 1) == Data([7]))
    }

    @Test(arguments: [TCPChannel.control, .inputControl]) func lossOfCriticalStreamEndsSession(channel: TCPChannel) throws {
        var (a, _, id) = try connected(channel)
        #expect(throws: TCPMuxError.criticalStreamClosed) { try a.cancel(id, now: 1) }
        #expect(a.isClosed)
    }

    @Test func fabricatedCreditsCannotIncreaseWindow() throws {
        var (a, _, id) = try connected()
        let frame = try TCPFrame(channel: .data, operation: .windowUpdate, streamID: id, payload: UInt32(1).littleEndianData)
        #expect(throws: TCPMuxError.invalidCredit) { try a.receive(frame, now: 0) }
        #expect(a.isClosed)
    }

    @Test func duplicateIDWrongParityAndSingletonOwnerAreRejected() throws {
        let payload = Data([0]) + UInt32(TCPMultiplexer.defaultWindow).littleEndianData
        for (id, channel) in [(UInt32(2), TCPChannel.data), (UInt32(1), .control)] {
            var a = TCPMultiplexer(role: .server, localSessionInitiator: true)
            let frame = try TCPFrame(channel: channel, operation: .open, streamID: id, payload: payload)
            #expect(throws: TCPMuxError.invalidStream) { try a.receive(frame, now: 0) }
            #expect(a.isClosed)
        }
        var b = TCPMultiplexer(role: .server, localSessionInitiator: false)
        let frame = try TCPFrame(channel: .data, operation: .open, streamID: 1, payload: payload)
        _ = try b.receive(frame, now: 0)
        #expect(throws: TCPMuxError.invalidStream) { try b.receive(frame, now: 0) }
        #expect(b.isClosed)
    }

    @Test func retiredDataIDCannotBeReopened() throws {
        var (a, b, id) = try connected()
        try a.finish(id)
        try b.finish(id)
        _ = try transfer(&a, &b)
        _ = try transfer(&b, &a)
        #expect(!b.contains(id))

        let payload = Data([0]) + UInt32(TCPMultiplexer.defaultWindow).littleEndianData
        let replay = try TCPFrame(channel: .data, operation: .open, streamID: id, payload: payload)
        #expect(throws: TCPMuxError.invalidStream) { try b.receive(replay, now: 0) }
        #expect(b.isClosed)
    }

    @Test func unknownOrMismatchedDataStreamFailsClosed() throws {
        for isUnknown in [true, false] {
            var (a, _, controlID) = try connected(.control)
            let id = isUnknown ? controlID + 2 : controlID
            let frame = try TCPFrame(channel: .data, operation: .data, streamID: id, payload: Data([7]))
            #expect(throws: TCPMuxError.invalidStream) { try a.receive(frame, now: 0) }
            #expect(a.isClosed)
        }
    }

    @Test func resourceRefusalHasExplicitResponseAndDoesNotKillSession() throws {
        var b = TCPMultiplexer(role: .server, localSessionInitiator: false)
        let payload = Data([0]) + UInt32(TCPMultiplexer.defaultWindow).littleEndianData
        for id: UInt32 in stride(from: 1, through: 121, by: 2) {
            let events = try b.receive(TCPFrame(channel: .data, operation: .open, streamID: id, payload: payload), now: 0)
            if id == 121 { #expect(events == [.rejected(id, .noResources)]) }
        }
        let refusal = try #require(try b.nextFrame(now: 0))
        #expect(refusal.streamID == 121 && refusal.payload.first == 2)
        #expect(!b.isClosed && b.activeStreamCount == 60)
    }

    @Test func cancellationRacingOpenRefusalDoesNotSendUnknownReset() throws {
        var a = TCPMultiplexer(role: .client, localSessionInitiator: true)
        var b = TCPMultiplexer(role: .server, localSessionInitiator: false)
        for _ in 0..<60 { _ = try b.open(.data) }
        let id = try a.open(.data)

        #expect(try transfer(&a, &b) == [.rejected(id, .noResources)])
        try a.cancel(id, now: 1)
        #expect(try a.nextFrame(now: 1) == nil)
        let refusal = try #require(try b.nextFrame(now: 1))
        #expect(try a.receive(refusal, now: 1) == [.rejected(id, .noResources)])
        #expect(try a.nextFrame(now: 1) == nil)
        #expect(!a.contains(id) && !a.isClosed && !b.isClosed)
    }

    @Test func audioOpenTimeoutRemainsIsolatedAndAllowsRenegotiation() throws {
        var (a, b, controlID) = try connected(.control)
        let audioID = try a.open(.audio)
        try b.enqueue(Data([9]), on: controlID)
        let controlFrame = try #require(try b.nextFrame(now: 0))
        _ = try transfer(&a, &b)
        let lateAccept = try #require(try b.nextFrame(now: 0))
        #expect(try a.receive(controlFrame, now: TCPMultiplexer.openDeadline) == [.closed(audioID), .readable(controlID)])
        #expect(try a.receive(lateAccept, now: TCPMultiplexer.openDeadline).isEmpty)
        #expect(try a.open(.audio) > audioID)
        #expect(!a.isClosed && a.contains(controlID))
    }

    @Test func tinyQueuedFramesCannotExhaustHeapMetadata() throws {
        var a = TCPMultiplexer(role: .client, localSessionInitiator: true)
        let id = try a.open(.data)
        for _ in 0..<64 { try a.enqueue(Data([1]), on: id) }
        #expect(throws: TCPMuxError.backpressure) { try a.enqueue(Data([1]), on: id) }
        #expect(a.queuedSendBytes == 64)
    }

    @Test func unacknowledgedOpenHasBoundedLifetime() throws {
        var a = TCPMultiplexer(role: .client, localSessionInitiator: true)
        _ = try a.open(.data)
        _ = try a.nextFrame(now: 100)
        try a.tick(now: 5099)
        #expect(throws: TCPMuxError.streamOpenTimeout) { try a.tick(now: 5100) }
        #expect(a.activeStreamCount == 0 && a.isClosed)
    }

    @Test func dataAfterFINOrBeyondGrantedCreditFailsClosed() throws {
        for afterFIN in [true, false] {
            var (a, b, id) = try connected()
            if afterFIN { try a.finish(id); _ = try transfer(&a, &b) }
            else {
                for _ in 0..<4 { try a.enqueue(Data(repeating: 1, count: 32768), on: id) }
                _ = try transfer(&a, &b)
            }
            let data = try TCPFrame(channel: .data, operation: .data, streamID: id, payload: Data([1]))
            #expect(throws: TCPMuxError.invalidCredit) { try b.receive(data, now: 1) }
            #expect(b.isClosed)
        }
    }

    @Test func seededInterleavingTransfersAndClosesWithoutLeakingCredit() throws {
        for seed in 1...100 {
            var a = TCPMultiplexer(role: .client, localSessionInitiator: true)
            var b = TCPMultiplexer(role: .server, localSessionInitiator: false)
            let ids = try (0..<8).map { _ in try a.open(.data) }
            var expected: [UInt32: Data] = [:]
            var received: [UInt32: Data] = [:]
            for id in ids {
                let bytes = Data(repeating: UInt8((Int(id) + seed) % 251), count: 65536)
                expected[id] = bytes
                try a.enqueue(Data(bytes.prefix(32768)), on: id)
                try a.enqueue(Data(bytes.suffix(32768)), on: id)
                try a.finish(id)
            }
            var random = UInt64(seed)
            for _ in 0..<2000 {
                random = random &* 6364136223846793005 &+ 1
                let direction = (random >> 32) & 1 == 0
                if direction, let frame = try a.nextFrame(now: 0) {
                    let events = try b.receive(frame, now: 0)
                    for event in events {
                        if case let .readable(id) = event { received[id, default: Data()].append(try b.consume(id, maximum: 32768)) }
                        if case let .remoteFinished(id) = event { try b.finish(id) }
                    }
                } else if let frame = try b.nextFrame(now: 0) { _ = try a.receive(frame, now: 0) }
                if a.activeStreamCount == 0 && b.activeStreamCount == 0 { break }
            }
            #expect(received == expected)
            #expect(a.activeStreamCount == 0 && b.activeStreamCount == 0)
            #expect(a.receivedBytes == 0 && b.receivedBytes == 0)
        }
    }
}
