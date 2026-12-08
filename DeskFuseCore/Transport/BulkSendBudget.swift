import Foundation

/// Bounds application enqueue rate independently of TCP/QUIC congestion control.
/// Burst credit is 10 ms of the current rate (at least 2 MiB, one 1 MiB file chunk plus framing): the ms clock and
/// ≥1 ms sleeps would otherwise cap a 4 GiB/s link near 1 GiB/s.
struct BulkSendBudget {
    static let burstBytes = 2 * 1024 * 1024
    private var credit = 0.0
    private var updated: UInt64?
    private var previousRate: UInt64 = 0

    /// Return zero after charging this send, otherwise a retry delay in ms.
    /// A retry does not charge until enough credit exists.
    mutating func admit(bytes: Int, now: UInt64, rate: UInt64) throws -> UInt64 {
        let burst = Double(max(UInt64(Self.burstBytes), rate / 100))
        guard bytes > 0, Double(bytes) <= burst, rate > 0 else { throw BulkProtocolError.tooLarge }
        if let updated {
            guard now >= updated else { throw BulkProtocolError.unexpected }
            let refillRate = min(previousRate, rate)
            credit = min(burst, credit + Double(now - updated) * Double(refillRate) / 1000)
        } else {
            credit = burst
        }
        updated = now; previousRate = rate
        if credit >= Double(bytes) { credit -= Double(bytes); return 0 }
        return max(1, UInt64(ceil((Double(bytes) - credit) * 1000 / Double(rate))))
    }
}
