using System;
using System.Collections.Generic;
using System.Text;
using System.Text.Json.Serialization;

namespace DeskFuse.Windows;

public sealed class DisplayInfo
{
    [JsonPropertyName("id")] public string Id { get; set; } = "";
    [JsonPropertyName("name")] public string Name { get; set; } = "";
    [JsonPropertyName("x")] public double X { get; set; }
    [JsonPropertyName("y")] public double Y { get; set; }
    [JsonPropertyName("width")] public double Width { get; set; }
    [JsonPropertyName("height")] public double Height { get; set; }
}

public sealed class LayoutDisplayInfo
{
    [JsonPropertyName("deviceFingerprint")] public string DeviceFingerprint { get; set; } = "";
    [JsonPropertyName("displayId")] public string DisplayId { get; set; } = "";
    [JsonPropertyName("name")] public string Name { get; set; } = "";
    [JsonPropertyName("deviceLabel")] public string DeviceLabel { get; set; } = "";
    [JsonPropertyName("isLocal")] public bool IsLocal { get; set; }
    [JsonPropertyName("offline")] public bool Offline { get; set; }
    [JsonPropertyName("controlling")] public bool Controlling { get; set; }
    [JsonPropertyName("x")] public double X { get; set; }
    [JsonPropertyName("y")] public double Y { get; set; }
    [JsonPropertyName("width")] public double Width { get; set; }
    [JsonPropertyName("height")] public double Height { get; set; }
    [JsonPropertyName("nativeWidth")] public double NativeWidth { get; set; }
    [JsonPropertyName("nativeHeight")] public double NativeHeight { get; set; }
    [JsonPropertyName("scale")] public double Scale { get; set; } = 1;
}

public sealed class LayoutSeamInfo
{
    [JsonPropertyName("sourceDisplayId")] public string SourceDisplayId { get; set; } = "";
    [JsonPropertyName("targetDisplayId")] public string TargetDisplayId { get; set; } = "";
    [JsonPropertyName("edge")] public string Edge { get; set; } = "right";
    [JsonPropertyName("vertical")] public bool Vertical { get; set; }
    [JsonPropertyName("seamCoord")] public double SeamCoord { get; set; }
    [JsonPropertyName("low")] public double Low { get; set; }
    [JsonPropertyName("high")] public double High { get; set; }
}

public sealed class ScreenLayoutInfo
{
    [JsonPropertyName("displays")] public List<LayoutDisplayInfo> Displays { get; set; } = new();
    [JsonPropertyName("seams")] public List<LayoutSeamInfo> Seams { get; set; } = new();
}

internal sealed class LayoutProjection
{
    public string Name { get; set; } = "";
    public List<ProjectionSegment> Segments { get; set; } = new();
}

// Bounds are local monitor pixels. The interval runs along the entire edge.
internal sealed class ProjectionSegment
{
    public string Edge { get; set; } = "";
    public double X { get; set; }
    public double Y { get; set; }
    public double Width { get; set; }
    public double Height { get; set; }
    public double From { get; set; }
    public double To { get; set; }
}

public sealed class SnapPreviewResult
{
    [JsonPropertyName("dx")] public double Dx { get; set; }
    [JsonPropertyName("dy")] public double Dy { get; set; }
    [JsonPropertyName("snapped")] public bool Snapped { get; set; }
    [JsonPropertyName("guideX")] public double? GuideX { get; set; }
    [JsonPropertyName("guideY")] public double? GuideY { get; set; }
    [JsonPropertyName("edge")] public string? Edge { get; set; }
}

public sealed class TransferInfo
{
    public string SenderName { get; set; } = "";
    public string OfferId { get; set; } = "";
    [JsonPropertyName("phase")] public string Phase { get; set; } = "disconnected";
    [JsonPropertyName("outgoing")] public bool Outgoing { get; set; }
    [JsonPropertyName("filename")] public string Filename { get; set; } = "";
    [JsonPropertyName("totalBytes")] public long TotalBytes { get; set; }
    [JsonPropertyName("transferredBytes")] public long TransferredBytes { get; set; }
    [JsonPropertyName("savedPath")] public string SavedPath { get; set; } = "";
    [JsonPropertyName("error")] public string Error { get; set; } = "";
}

public sealed class TransferHistoryRecord
{
    [JsonPropertyName("canResend")] public bool CanResend { get; set; }
    [JsonPropertyName("id")] public string Id { get; set; } = "";
    [JsonPropertyName("filename")] public string Filename { get; set; } = "";
    [JsonPropertyName("outgoing")] public bool Outgoing { get; set; }
    [JsonPropertyName("phase")] public string Phase { get; set; } = "";
    [JsonPropertyName("totalBytes")] public long TotalBytes { get; set; }
    [JsonPropertyName("savedPath")] public string SavedPath { get; set; } = "";
    [JsonPropertyName("error")] public string Error { get; set; } = "";
    [JsonPropertyName("completedAtMs")] public long CompletedAtMs { get; set; }
}

public sealed class PendingPairRequestInfo
{
    [JsonPropertyName("contextHex")] public string ContextHex { get; set; } = "";
    [JsonPropertyName("peerName")] public string PeerName { get; set; } = "";
}

public sealed class PeerStateInfo
{
    public bool TransferAvailable { get; set; }
    [JsonPropertyName("systemAudioAvailable")] public bool SystemAudioAvailable { get; set; }
    [JsonPropertyName("playbackVolume")] public int PlaybackVolume { get; set; } = 75;
    [JsonPropertyName("systemAudioMode")] public int SystemAudioMode { get; set; }
    [JsonPropertyName("systemAudioStatus")] public string SystemAudioStatus { get; set; } = "";
    [JsonPropertyName("screenLinkAvailable")] public bool ScreenLinkAvailable { get; set; }
    [JsonPropertyName("trendAvailable")] public bool TrendAvailable { get; set; }
    [JsonPropertyName("shareTrend")] public bool ShareTrend { get; set; }
    [JsonPropertyName("shortTrend")] public string ShortTrend { get; set; } = "";
    [JsonPropertyName("longTrend")] public string LongTrend { get; set; } = "";
    [JsonPropertyName("screenLinkEnabled")] public bool ScreenLinkEnabled { get; set; }
    [JsonPropertyName("screenLinkStatus")] public string ScreenLinkStatus { get; set; } = "";
    [JsonPropertyName("deviceKey")] public string DeviceKey { get; set; } = "";
    [JsonPropertyName("name")] public string Name { get; set; } = "";
    [JsonPropertyName("connected")] public bool Connected { get; set; }
    [JsonPropertyName("connecting")] public bool Connecting { get; set; }
    [JsonPropertyName("waitingForConnection")] public bool WaitingForConnection { get; set; }
    [JsonPropertyName("isPrimary")] public bool IsPrimary { get; set; }
    [JsonPropertyName("isNetworkIntroduced")] public bool IsNetworkIntroduced { get; set; }
    [JsonPropertyName("introducedByKey")] public string IntroducedByKey { get; set; } = "";
    [JsonPropertyName("introducedByName")] public string IntroducedByName { get; set; } = "";
    [JsonPropertyName("trustedAtEpochSeconds")] public long TrustedAtEpochSeconds { get; set; }
    [JsonPropertyName("pingRttMs")] public long PingRttMs { get; set; } = -1;
    [JsonPropertyName("mainCapabilities")] public long MainCapabilities { get; set; }
    [JsonPropertyName("host")] public string Host { get; set; } = "";
    [JsonPropertyName("mainPort")] public int MainPort { get; set; }
    [JsonPropertyName("listenPort")] public int ListenPort { get; set; }
    [JsonPropertyName("clipboardEnabled")] public bool ClipboardEnabled { get; set; } = true;
    [JsonPropertyName("clipboardSend")] public bool ClipboardSend { get; set; } = true;
    [JsonPropertyName("clipboardReceive")] public bool ClipboardReceive { get; set; } = true;
    [JsonPropertyName("inputAllowed")] public bool InputAllowed { get; set; }
    [JsonPropertyName("status")] public string Status { get; set; } = "";

    public string DisplayName => string.IsNullOrWhiteSpace(Name) ? "Mac" : Name;
}

public sealed class NearbyDeviceInfo
{
    [JsonPropertyName("id")] public string Id { get; set; } = "";
    [JsonPropertyName("deviceKey")] public string DeviceKey { get; set; } = "";
    [JsonPropertyName("name")] public string Name { get; set; } = "";
    [JsonPropertyName("purpose")] public string Purpose { get; set; } = "presence";
    [JsonPropertyName("host")] public string Host { get; set; } = "";
    [JsonPropertyName("tcpPort")] public int TcpPort { get; set; }
    [JsonPropertyName("beaconPort")] public int BeaconPort { get; set; } = 47652;
}

public sealed class LocalAddressInfo
{
    [JsonPropertyName("label")] public string Label { get; set; } = "";
    [JsonPropertyName("address")] public string Address { get; set; } = "";
}

public sealed class ShelfEntry
{
    public string Id { get; set; } = "";
    public string Name { get; set; } = "";
    public string Path { get; set; } = "";
    [JsonPropertyName("isDirectory")] public bool Folder { get; set; }
}

public sealed class ShelfSnapshot
{
    public ulong Revision { get; set; }
    public ulong RevealSerial { get; set; }
    public ulong HideSerial { get; set; }
    public bool HasAnchor { get; set; }
    public double AnchorX { get; set; } = 0.5;
    public double AnchorY { get; set; } = 0.5;
    public int ReceivingCount { get; set; }
    public string Error { get; set; } = "";
    [JsonPropertyName("entries")] public List<ShelfEntry> Items { get; set; } = new();
}

public enum RemoteTargetKind { DefaultDesktop, Display, VirtualDesktop, Application, FullScreenDisplay }

public sealed class RemoteCatalog
{
    public List<RemoteDisplay> Displays { get; set; } = new();
    public List<RemoteApplication> Applications { get; set; } = new();
    public string? Error { get; set; }
}

public sealed class RemoteDisplay
{
    public uint DisplayID { get; set; }
    public string Name { get; set; } = "";
    public bool IsMain { get; set; }
    public bool IsVirtual { get; set; }
    public double OriginX { get; set; }
    public double OriginY { get; set; }
    public int Width { get; set; }
    public int Height { get; set; }
    public int PixelWidth { get; set; }
    public int PixelHeight { get; set; }
    public double ScaleFactor { get; set; }
    public double RefreshHz { get; set; }
    public string? PreviewJPEG { get; set; }
}

public sealed class RemoteApplication
{
    public string Id { get; set; } = "";
    public string Name { get; set; } = "";
    public string? BundleIdentifier { get; set; }
    public string? Category { get; set; }
    public int? ProcessID { get; set; }
    public string? IconPNG { get; set; }
}

public sealed class EngineState
{
    public ShelfSnapshot Shelf { get; set; } = new();
    public bool ClipboardFilesEnabled { get; set; }
    public long ClipboardNoticeRevision { get; set; }
    public string ClipboardNotice { get; set; } = "";
    [JsonPropertyName("newPairingPaused")] public bool NewPairingPaused { get; set; }
    public bool FileShelfEnabled { get; set; }
    [JsonPropertyName("phase")] public string Phase { get; set; } = "idle";
    [JsonPropertyName("status")] public string Status { get; set; } = "";
    [JsonPropertyName("localDeviceName")] public string LocalDeviceName { get; set; } = "Windows PC";
    [JsonPropertyName("dataDirectory")] public string DataDirectory { get; set; } = "";
    [JsonPropertyName("peerName")] public string PeerName { get; set; } = "";
    [JsonPropertyName("peerFingerprint")] public string PeerFingerprint { get; set; } = "";
    [JsonPropertyName("localFingerprint")] public string LocalFingerprint { get; set; } = "";
    [JsonPropertyName("trusted")] public bool Trusted { get; set; }
    [JsonPropertyName("connected")] public bool Connected { get; set; }
    [JsonPropertyName("discoveryReady")] public bool DiscoveryReady { get; set; }
    [JsonPropertyName("pairingWindowOpen")] public bool PairingWindowOpen { get; set; }
    [JsonPropertyName("pairingListenPort")] public int PairingListenPort { get; set; }
    [JsonPropertyName("mainListenPort")] public int MainListenPort { get; set; }
    [JsonPropertyName("waitingForPeerConnection")] public bool WaitingForPeerConnection { get; set; }
    [JsonPropertyName("pendingPairRequest")] public PendingPairRequestInfo? PendingPairRequest { get; set; }
    [JsonPropertyName("nearbyDevices")] public List<NearbyDeviceInfo> NearbyDevices { get; set; } = new();
    [JsonPropertyName("localAddresses")] public List<LocalAddressInfo> LocalAddresses { get; set; } = new();
    [JsonPropertyName("clipboardEnabled")] public bool ClipboardEnabled { get; set; } = true;
    [JsonPropertyName("inputAllowed")] public bool InputAllowed { get; set; }
    [JsonPropertyName("canControl")] public bool CanControl { get; set; }
    [JsonPropertyName("gameActive")] public bool GameActive { get; set; }
    [JsonPropertyName("controlling")] public bool Controlling { get; set; }
    [JsonPropertyName("controlledByMac")] public bool ControlledByMac { get; set; }
    [JsonPropertyName("inputRoleState")] public string InputRoleState { get; set; } = "waitingForController";
    [JsonPropertyName("inputControllerName")] public string InputControllerName { get; set; } = "";
    [JsonPropertyName("groupPauseEnabled")] public bool GroupPauseEnabled { get; set; }
    [JsonPropertyName("inputEmergencyPaused")] public bool InputEmergencyPaused { get; set; }
    [JsonPropertyName("freeHandoff")] public bool FreeHandoff { get; set; } = true;
    [JsonPropertyName("handoffReady")] public bool HandoffReady { get; set; }
    [JsonPropertyName("fileDragAvailable")] public bool FileDragAvailable { get; set; }
    [JsonPropertyName("shareLocalKeyboard")] public bool ShareLocalKeyboard { get; set; } = true;
    [JsonPropertyName("shareLocalMouse")] public bool ShareLocalMouse { get; set; } = true;
    [JsonPropertyName("localControllerEnabled")] public bool LocalControllerEnabled { get; set; }
    [JsonPropertyName("pointerResistance")] public int PointerResistance { get; set; }
    [JsonPropertyName("pointerCorners")] public int PointerCorners { get; set; }
    [JsonPropertyName("pointerGain")] public int PointerGain { get; set; } = 100;
    [JsonPropertyName("pointerPollLimit")] public int PointerPollLimit { get; set; }
    [JsonPropertyName("pointerFullScreenGuard")] public bool PointerFullScreenGuard { get; set; }
    [JsonPropertyName("pointerShortcuts")] public bool PointerShortcuts { get; set; }
    [JsonPropertyName("pointerSwapModifiers")] public bool PointerSwapModifiers { get; set; }
    [JsonPropertyName("canUndoLayout")] public bool CanUndoLayout { get; set; }
    [JsonPropertyName("canRedoLayout")] public bool CanRedoLayout { get; set; }
    [JsonPropertyName("pointerLocked")] public bool PointerLocked { get; set; }
    [JsonPropertyName("screenCrossingEnabled")] public bool ScreenCrossingEnabled { get; set; } = true;
    [JsonPropertyName("peerIncludedInLayout")] public bool PeerIncludedInLayout { get; set; } = true;
    [JsonPropertyName("peerReceiverPaused")] public bool PeerReceiverPaused { get; set; }
    [JsonPropertyName("activeRemoteDisplayId")] public string ActiveRemoteDisplayId { get; set; } = "";
    [JsonPropertyName("localWallpaperPath")] public string LocalWallpaperPath { get; set; } = "";
    [JsonPropertyName("remoteWallpapers")] public Dictionary<string, string> RemoteWallpapers { get; set; } = new();
    [JsonPropertyName("wallpaperRevision")] public long WallpaperRevision { get; set; }
    [JsonPropertyName("layoutRevision")] public long LayoutRevision { get; set; }
    [JsonPropertyName("screenLayout")] public ScreenLayoutInfo ScreenLayout { get; set; } = new();
    [JsonPropertyName("remoteViewAvailable")] public bool RemoteViewAvailable { get; set; }
    [JsonPropertyName("remoteViewOpen")] public bool RemoteViewOpen { get; set; }
    [JsonPropertyName("remoteVirtualOpen")] public bool RemoteVirtualOpen { get; set; }
    [JsonPropertyName("remoteOpenAppIds")] public List<string> RemoteOpenAppIds { get; set; } = new();
    [JsonPropertyName("remoteOpenDisplayIds")] public List<uint> RemoteOpenDisplayIds { get; set; } = new();
    [JsonPropertyName("transferAvailable")] public bool TransferAvailable { get; set; }
    [JsonPropertyName("pingRttMs")] public long PingRttMs { get; set; } = -1;
    [JsonPropertyName("mainCapabilities")] public long MainCapabilities { get; set; }
    [JsonPropertyName("historyRevision")] public long HistoryRevision { get; set; }
    [JsonPropertyName("toggledFavoriteId")] public string ToggledFavoriteId { get; set; } = "";
    [JsonPropertyName("host")] public string Host { get; set; } = "";
    [JsonPropertyName("mainPort")] public int MainPort { get; set; }
    [JsonPropertyName("sentControl")] public long SentControl { get; set; }
    [JsonPropertyName("receivedControl")] public long ReceivedControl { get; set; }
    [JsonPropertyName("localDisplays")] public List<DisplayInfo> LocalDisplays { get; set; } = new();
    [JsonPropertyName("peerDisplays")] public List<DisplayInfo> PeerDisplays { get; set; } = new();
    [JsonPropertyName("transfer")] public TransferInfo Transfer { get; set; } = new();
    [JsonPropertyName("transferHistory")] public List<TransferHistoryRecord> TransferHistory { get; set; } = new();
    public bool HasTransferError => Transfer.Phase == "failed" && TransferHistory.Count > 0 &&
        TransferHistory[0].Phase == "failed" && TransferHistory[0].Error == Transfer.Error;
    [JsonPropertyName("peers")] public List<PeerStateInfo> Peers { get; set; } = new();
    [JsonPropertyName("activePeerKey")] public string ActivePeerKey { get; set; } = "";
    [JsonPropertyName("onlinePeerCount")] public int OnlinePeerCount { get; set; }
    [JsonPropertyName("totalPeerCount")] public int TotalPeerCount { get; set; }
    [JsonPropertyName("log")] public List<string> Log { get; set; } = new();

    public string DisplayPeerName => string.IsNullOrWhiteSpace(PeerName) ? "Mac" : PeerName;
}

public sealed class ClipboardCounts
{
    [JsonPropertyName("total")] public int Total { get; set; }
    [JsonPropertyName("text")] public int Text { get; set; }
    [JsonPropertyName("image")] public int Image { get; set; }
    [JsonPropertyName("rich")] public int Rich { get; set; }
    [JsonPropertyName("link")] public int Link { get; set; }
    [JsonPropertyName("favorite")] public int Favorite { get; set; }
}

public sealed class ClipboardListInfo
{
    [JsonPropertyName("id")] public string Id { get; set; } = "";
    [JsonPropertyName("name")] public string Name { get; set; } = "";
    [JsonPropertyName("count")] public int Count { get; set; }
}

public sealed class ClipboardItem
{
    [JsonPropertyName("id")] public string Id { get; set; } = "";
    [JsonPropertyName("kind")] public string Kind { get; set; } = "text";
    [JsonPropertyName("title")] public string Title { get; set; } = "";
    [JsonPropertyName("customTitle")] public string CustomTitle { get; set; } = "";
    [JsonPropertyName("otherTitles")] public string[] OtherTitles { get; set; } = [];
    [JsonPropertyName("hasFoldedText")] public bool HasFoldedText { get; set; }
    [JsonPropertyName("preview")] public string Preview { get; set; } = "";
    [JsonPropertyName("formatLabel")] public string FormatLabel { get; set; } = "纯文本";
    [JsonPropertyName("source")] public string Source { get; set; } = "本机";
    [JsonPropertyName("isRemote")] public bool IsRemote { get; set; }
    [JsonPropertyName("byteCount")] public long ByteCount { get; set; }
    [JsonPropertyName("createdAtMs")] public long CreatedAtMs { get; set; }
    [JsonPropertyName("favorite")] public bool Favorite { get; set; }
    [JsonPropertyName("imageWidth")] public int ImageWidth { get; set; }
    [JsonPropertyName("imageHeight")] public int ImageHeight { get; set; }
    [JsonIgnore] public string OcrText { get; set; } = "";
    [JsonPropertyName("textPath")] public string TextPath { get; set; } = "";
    [JsonPropertyName("richPath")] public string RichPath { get; set; } = "";
    [JsonPropertyName("imagePath")] public string ImagePath { get; set; } = "";
    [JsonPropertyName("listIds")] public List<string> ListIds { get; set; } = new();
    [JsonPropertyName("listPositions")] public Dictionary<string, long>? ListPositions { get; set; }
    [JsonIgnore] public bool IsCollectionProtected => Favorite || !string.IsNullOrEmpty(CustomTitle) || ListIds is { Count: > 0 };
    public bool MatchesTitle(string term) => Title.Contains(term, StringComparison.OrdinalIgnoreCase) ||
        Array.Exists(OtherTitles, title => title.Contains(term, StringComparison.OrdinalIgnoreCase));
}

public sealed class ClipboardHistoryData
{
    [JsonPropertyName("revision")] public long Revision { get; set; }
    [JsonPropertyName("counts")] public ClipboardCounts Counts { get; set; } = new();
    [JsonPropertyName("lists")] public List<ClipboardListInfo> Lists { get; set; } = new();
    [JsonPropertyName("items")] public List<ClipboardItem> Items { get; set; } = new();

    internal ClipboardHistoryData? ApplyFavoriteToggle(EngineState state)
    {
        if (state.HistoryRevision != Revision + 1 || string.IsNullOrEmpty(state.ToggledFavoriteId)) return null;
        var item = Items.Find(row => row.Id == state.ToggledFavoriteId);
        if (item is null) return null;
        item.Favorite = !item.Favorite;
        Counts.Favorite += item.Favorite ? 1 : -1;
        // Publish a new revision wrapper for both views, retaining the live OCR index.
        return new ClipboardHistoryData { Revision = state.HistoryRevision, Items = Items, Lists = Lists, Counts = Counts };
    }
}

public static class DFFormat
{
    public static string Bytes(long bytes)
    {
        if (bytes < 0) return "0 bytes";
        if (bytes < 1024) return $"{bytes} bytes";
        if (bytes < 1024 * 1024) return $"{bytes / 1024.0:0.#} KB";
        if (bytes < 1024L * 1024 * 1024) return $"{bytes / (1024.0 * 1024.0):0.##} MB";
        return $"{bytes / (1024.0 * 1024.0 * 1024.0):0.##} GB";
    }

    public static string RelativeTime(long epochMs)
    {
        if (epochMs <= 0) return "刚刚";
        var now = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();
        var diffSec = Math.Max(0, (now - epochMs) / 1000);
        if (diffSec < 45) return "刚刚";
        if (diffSec < 3600) return $"{Math.Max(1, diffSec / 60)} 分钟前";
        if (diffSec < 86400) return $"{diffSec / 3600} 小时前";
        var days = diffSec / 86400;
        if (days < 30) return $"{days} 天前";
        var dt = DateTimeOffset.FromUnixTimeMilliseconds(epochMs).ToLocalTime();
        return dt.ToString("yyyy/M/d");
    }

    public static string FullTime(long epochMs)
    {
        if (epochMs <= 0) return "—";
        var dt = DateTimeOffset.FromUnixTimeMilliseconds(epochMs).ToLocalTime();
        return dt.ToString("yyyy年M月d日 HH:mm");
    }

    public static string ShortDateFromSeconds(long epochSeconds)
    {
        if (epochSeconds <= 0) return "今天";
        var dt = DateTimeOffset.FromUnixTimeSeconds(epochSeconds).ToLocalTime();
        return dt.ToString("yyyy年M月d日");
    }

    public static string KindLabel(string kind) => kind switch
    {
        "image" => "图片",
        "rich" => "富文本",
        "link" => "链接",
        _ => "文字",
    };

    public static DFIconKind KindIcon(string kind) => kind switch
    {
        "image" => DFIconKind.Image,
        "rich" => DFIconKind.FileText,
        "link" => DFIconKind.Link,
        _ => DFIconKind.AlignLeft,
    };
}
