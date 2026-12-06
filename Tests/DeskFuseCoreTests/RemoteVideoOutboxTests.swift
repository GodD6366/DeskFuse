import DeskFuseCore
import Foundation
import Testing

struct RemoteVideoOutboxTests {
    private func frame(_ sid: UUID, _ sequence: UInt64, key: Bool) -> RemoteStreamFrame {
        RemoteStreamFrame(
            sessionID: sid, codec: .h264, sequence: sequence, presentationNanos: Int64(sequence),
            isKeyFrame: key, pixelWidth: 64, pixelHeight: 64, logicalWidth: 64, logicalHeight: 64,
            sps: key ? Data([0x67]) : Data(), pps: key ? Data([0x68]) : Data(), avccBytes: Data([0, 0, 0, 1, 0x41])
        )
    }

    /// Replays enqueue (`+n`/`+nK`, returns whether a key frame was requested) and writer pulls (`-`).
    private func run(_ outbox: inout RemoteVideoOutbox, _ sid: UUID, _ steps: [String]) -> [String] {
        steps.map { step in
            if step == "-" { return outbox.next().map { "\($0.sequence)" } ?? "nil" }
            let key = step.hasSuffix("K")
            let seq = UInt64(step.dropFirst().dropLast(key ? 1 : 0))!
            return outbox.enqueue(frame(sid, seq, key: key)) ? "key?" : "ok"
        }
    }

    @Test func congestionNeverSendsADeltaFrameWhoseReferenceWasShed() {
        var outbox = RemoteVideoOutbox()
        let log = run(&outbox, UUID(), [
            "+1K", "-",
            "+2", "+3", "+4", "-", "+5", "-",   // writer busy with #2: #3 onward shed until a key frame
            "+6K", "+7", "+8", "+9K", "-", "-",  // only a key frame may replace a pending frame
        ])
        #expect(log == [
            "ok", "1",
            "ok", "key?", "ok", "2", "ok", "nil",
            "ok", "key?", "ok", "ok", "9", "nil",
        ])
        #expect(outbox.isEmpty)
    }

    @Test func sheddingOneSessionLeavesOthersAndRemovalClearsIt() {
        let a = UUID(), b = UUID()
        var outbox = RemoteVideoOutbox()
        let start = run(&outbox, a, ["+1K", "+2"]) + run(&outbox, b, ["+1K"])
        #expect(start == ["ok", "key?", "ok"])
        let first = outbox.next(), second = outbox.next()
        #expect(first?.sessionID == a && second?.sessionID == b)
        #expect(run(&outbox, b, ["+2", "-"]) == ["ok", "2"])

        outbox.remove(sessionID: a)
        #expect(run(&outbox, a, ["+3", "-"]) == ["ok", "3"])
    }
}
