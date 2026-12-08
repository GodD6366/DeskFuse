import Darwin

/// One rule for every global event tap that both observes physical input and
/// posts events of its own. Taps above the session stage also see DeskFuse's
/// own posts, and scroll processors may replace `eventSourceUserData` while
/// keeping the source process, so marker equality alone is not enough.
public enum MacSyntheticInput {
    /// "DFV2IN": DeskFuse v2 synthetic keyboard, pointer and scroll events.
    public static let marker: Int64 = 0x4446_5632_494E
    /// "DFV2PV": 自动粘贴补发的 ⌘V。跨设备粘贴拦截只排除它，键盘共享转发来的真实 ⌘V 仍要拦截。
    public static let pasteReplayMarker: Int64 = 0x4446_5632_5056

    public static func isSynthetic(userData: Int64, sourcePID: Int64,
                                   processPID: Int64 = Int64(getpid())) -> Bool {
        userData == marker || sourcePID == processPID
    }
}
