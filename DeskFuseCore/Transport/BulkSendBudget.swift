import Foundation

/// Bounds application enqueue rate independently of TCP/QUIC congestion control.
/// A delayed producer cannot accumulate more than 64KiB of burst credit.
struct BulkSendBudget {
    static let burstBytes = 1024 * 1024
    private var credit = Double(burstBytes)
    private var updated: UInt64?
    private var previousRate: UInt64 = 0

    /// Return zero after charging this send, otherwise a retry delay in ms.
    /// A retry does not charge until enough credit exists.
    mutating func admit(bytes: Int, now: UInt64, rate: UInt64) throws -> UInt64 {
        guard (1...Self.burstBytes).contains(bytes), rate > 0 else { throw BulkProtocolError.tooLarge }
        if let updated {
            guard now >= updated else { throw BulkProtocolError.unexpected }
            let refillRate = min(previousRate, rate)
            credit = min(Double(Self.burstBytes), credit + Double(now - updated) * Double(refillRate) / 1000)
        }
        updated = now; previousRate = rate
        if credit >= Double(bytes) { credit -= Double(bytes); return 0 }
        return max(1, UInt64(ceil((Double(bytes) - credit) * 1000 / Double(rate))))
    }
}
