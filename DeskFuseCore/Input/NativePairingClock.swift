import Foundation

/// The single local monotonic millisecond clock. It must stay the same epoch as
/// the input tap, execution thread and transports (DispatchTime uptime): lease
/// deadlines cross those components, and a process-relative origin made every
/// capture start expire immediately. Remote timestamps never enter it.
public enum NativePairingClock {
    public static var milliseconds: UInt64 { DispatchTime.now().uptimeNanoseconds / 1_000_000 }
}
