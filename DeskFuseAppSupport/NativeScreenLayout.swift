import DeskFuseCore
import Foundation

/// App-facing bridge for the arbitrary screen layout model.
///
/// This file only composes geometry and exposes the private store. It does not
/// acquire the input stack, start capture, or create a lease.
public enum NativeScreenLayout {
    public static let fileName = ScreenLayoutStore.fileName

    /// Per-connection layout file under the app's private directory, optionally scoped to a Wi-Fi SSID.
    public static func store(directory: URL, wifiSSID: String? = nil) -> ScreenLayoutStore {
        let key: InputSceneKey = InputSharingEnvironmentRules.sanitizedSSID(wifiSSID).map { .wifi($0) } ?? .defaultScene
        return store(directory: directory, sceneKey: key)
    }

    /// Per-scene layout file under the app's private directory (Wi-Fi SSID, Thunderbolt direct link, or default).
    public static func store(directory: URL, sceneKey: InputSceneKey) -> ScreenLayoutStore {
        ScreenLayoutStore(directory: directory, sceneKey: sceneKey)
    }

    /// Combines the current local and peer display inventories with an optional
    /// saved layout. The first peer's group uses `legacy?.side` when it has no
    /// saved position, which keeps the old single-edge choice meaningful.
    public static func compose(
        localDevice: DeviceID,
        localDisplays: [InputDisplayDescriptor],
        peerDevice: DeviceID,
        peerDisplays: [InputDisplayDescriptor],
        saved: ScreenLayout?,
        legacy: PeerScreenLayout? = nil,
        anchor: ScreenLayoutDisplayKey? = nil
    ) throws -> ScreenLayout {
        let peer = try ScreenLayoutPeerDisplays(device: peerDevice, displays: peerDisplays)
        return try ScreenLayoutComposer.compose(
            localDevice: localDevice,
            localDisplays: localDisplays,
            peers: [peer],
            saved: saved,
            preferredSide: legacy?.side,
            anchor: anchor
        )
    }

    public static func compose(
        localDevice: DeviceID,
        localDisplays: [InputDisplayDescriptor],
        peers: [ScreenLayoutPeerDisplays],
        saved: ScreenLayout?,
        preferredSide: ScreenSide? = nil,
        anchor: ScreenLayoutDisplayKey? = nil
    ) throws -> ScreenLayout {
        try ScreenLayoutComposer.compose(
            localDevice: localDevice,
            localDisplays: localDisplays,
            peers: peers,
            saved: saved,
            preferredSide: preferredSide,
            anchor: anchor
        )
    }

    /// A local-only layout for opening the editor before a peer connects.
    public static func localLayout(
        localDevice: DeviceID,
        localDisplays: [InputDisplayDescriptor],
        saved: ScreenLayout? = nil
    ) throws -> ScreenLayout {
        try ScreenLayoutComposer.compose(
            localDevice: localDevice,
            localDisplays: localDisplays,
            peers: [],
            saved: saved
        )
    }

    /// Exact two-display fallback for the old `ScreenBoundary` selection.
    public static func companion(
        localDevice: DeviceID,
        localDisplay: InputDisplayDescriptor,
        peerDevice: DeviceID,
        peerDisplay: InputDisplayDescriptor,
        side: ScreenSide
    ) throws -> ScreenLayout {
        let peer = try ScreenLayoutPeerDisplays(device: peerDevice, displays: [peerDisplay])
        return try ScreenLayoutComposer.compose(
            localDevice: localDevice,
            localDisplays: [localDisplay],
            peers: [peer],
            saved: nil,
            preferredSide: side
        )
    }

    public static func message(for error: any Error) -> String {
        if let error = error as? ScreenLayoutStoreError {
            switch error {
            case let .tooLarge(bytes): return "布局文件超过大小上限（\(bytes) 字节），未读取或覆盖。"
            case .corrupt: return "布局文件无法解析，已保留原文件。请检查或删除后重新保存。"
            case .unsafeLocation: return "布局文件不是普通文件（可能是符号链接），已拒绝读写。"
            case let .invalidLayout(error): return message(for: error)
            case .io: return "无法读写布局文件。请检查应用数据目录权限。"
            }
        }
        if let error = error as? ScreenLayoutError {
            switch error {
            case .empty: return "布局没有显示器。"
            case let .unsupportedSchema(schema): return "布局版本 \(schema) 不受支持。"
            case let .tooManyDevices(limit): return "布局最多支持 \(limit) 台设备。"
            case let .tooManyDisplays(limit): return "布局最多支持 \(limit) 台显示器。"
            case let .tooManyDisplaysPerDevice(_, limit): return "单台设备最多支持 \(limit) 台显示器。"
            case let .duplicateDisplay(key): return "显示器标识重复：\(key.displayID)。"
            case .invalidDeviceFingerprint: return "设备指纹无效。"
            case .invalidDisplayID: return "显示器标识无效。"
            case .invalidName: return "显示器名称无效或过长。"
            case .invalidRevision: return "布局修订号无效。"
            case let .geometry(reason, key):
                switch reason {
                case .nonFinite: return "\(key.displayID) 的坐标不是有限数字。"
                case .outOfRange: return "\(key.displayID) 的坐标超出允许范围。"
                case .tooSmall: return "\(key.displayID) 的宽或高至少为 1。"
                }
            case .invalidNativeBounds: return "显示器原生边界无效。"
            case let .overlap(first, second):
                return "\(first.displayID) 与 \(second.displayID) 重叠，请移动其中一个或调整宽高。"
            case .missingLocalDisplay: return "布局必须包含至少一台本机显示器。"
            case .unexpectedLocalDevice: return "本机设备不能被当作对端设备。"
            case let .roleMismatch(key): return "\(key.displayID) 的本机/对端角色与设备不符。"
            case let .unknownDisplay(key): return "\(key.displayID) 不在当前布局中。"
            case .duplicatePeerDevice: return "同一对端设备被重复加入布局。"
            case .emptyPeerDisplays: return "对端没有可用显示器。"
            case .noAvailablePlacement: return "没有足够的空白位置放置新显示器，请先移动已有显示器。"
            }
        }
        if let error = error as? ScreenLayoutGeometryError {
            switch error {
            case .nonFinite: return "坐标必须是有限数字。"
            case .outOfRange: return "坐标超出允许范围。"
            case .tooSmall: return "宽和高至少为 1。"
            }
        }
        return "布局操作失败，请重试。"
    }
}
