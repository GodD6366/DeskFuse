import Foundation

/// Adaptive Bulk pacing while realtime traffic (input/audio) is active.
///
/// The congestion signal is the main connection's Control ping RTT rising above
/// its recent baseline. A link with headroom (e.g. Thunderbolt bridge) never
/// inflates RTT, so the cap climbs back to effectively unlimited within ~1 s;
/// a shared medium (Wi-Fi) that starts queueing inflates RTT and the cap is
/// halved until realtime traffic stops queueing behind file data.
struct BulkRateController {
    static let unlimited: UInt64 = 4 * 1024 * 1024 * 1024
    static let initialRealtime: UInt64 = 64 * 1024 * 1024
    static let minimumRealtime: UInt64 = 8 * 1024 * 1024
    /// Above any measured real throughput, low enough that halving bites quickly.
    static let realtimeCeiling: UInt64 = 2 * 1024 * 1024 * 1024
    static let slowLinkRTT: UInt64 = 150
    static let slowLinkRate: UInt64 = 16 * 1024 * 1024
    /// RTT within base + calm ms: grow ×1.5. Above base + congested ms: halve.
    static let calmMarginMilliseconds: UInt64 = 3
    static let congestedMarginMilliseconds: UInt64 = 12
    static let baselineWindow = 50
    /// Ping cadence requested while realtime traffic and Bulk sends overlap.
    static let probeMilliseconds: UInt64 = 100

    private(set) var realtimeRate = initialRealtime
    private var recent: [UInt64] = []
    private var lastSample: UInt64 = 0

    var baselineMilliseconds: UInt64? { recent.min() }

    /// `sample` increments once per completed ping; repeated reads of the same
    /// sample are ignored so per-chunk calls do not compound adjustments.
    mutating func observe(rtt: UInt64?, sample: UInt64, realtime: Bool) {
        guard let rtt, sample != lastSample else { return }
        lastSample = sample
        let base = recent.min() ?? rtt
        recent.append(rtt)
        if recent.count > Self.baselineWindow { recent.removeFirst(recent.count - Self.baselineWindow) }
        guard realtime else { return }
        if rtt > base + Self.congestedMarginMilliseconds {
            realtimeRate = max(Self.minimumRealtime, realtimeRate / 2)
        } else if rtt <= base + Self.calmMarginMilliseconds {
            realtimeRate = min(Self.realtimeCeiling, realtimeRate + realtimeRate / 2)
        }
    }

    func rate(rtt: UInt64?, realtime: Bool) -> UInt64 {
        if let rtt, rtt >= Self.slowLinkRTT { return Self.slowLinkRate }
        return realtime ? realtimeRate : Self.unlimited
    }
}
