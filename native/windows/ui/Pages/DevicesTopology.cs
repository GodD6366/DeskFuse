using System;
using System.Collections.Generic;
using System.Linq;

namespace DeskFuse.Windows;

/// <summary>
/// Link medium mirrors macOS DeviceLinkVisual.swift: the icon tells the medium,
/// the colour tells the speed.
/// </summary>
public enum DeviceLinkMedium
{
    Thunderbolt,
    Wired,
    Wifi,
    Offline,
    LocalNetwork,
    Tailscale,
}

public static class DeviceLinkMediumExtensions
{
    public static string Label(this DeviceLinkMedium medium) => medium switch
    {
        DeviceLinkMedium.Thunderbolt => "雷电",
        DeviceLinkMedium.Wired => "有线",
        DeviceLinkMedium.Wifi => "Wi-Fi",
        DeviceLinkMedium.LocalNetwork => "局域网",
        DeviceLinkMedium.Tailscale => "Tailscale",
        _ => "离线",
    };

    public static DFIconKind Icon(this DeviceLinkMedium medium) => medium switch
    {
        DeviceLinkMedium.Thunderbolt => DFIconKind.Zap,
        DeviceLinkMedium.Wired => DFIconKind.Cable,
        DeviceLinkMedium.Wifi => DFIconKind.Wifi,
        DeviceLinkMedium.LocalNetwork or DeviceLinkMedium.Tailscale => DFIconKind.Link,
        _ => DFIconKind.Unlink,
    };

    public static bool IsActive(this DeviceLinkMedium medium) => medium != DeviceLinkMedium.Offline;

    public static bool IsTailscaleIPv4(string host)
        => System.Net.IPAddress.TryParse(host, out var address) && address.ToString() == host
           && address.GetAddressBytes() is [100, >= 64 and <= 127, _, _];

    /// <summary>
    /// Identify the medium only when the adapter label exposes it. Link-local IPs alone are ambiguous.
    /// </summary>
    public static DeviceLinkMedium Classify(string? interfaceLabel)
    {
        var label = (interfaceLabel ?? "").ToLowerInvariant();
        if (label.Contains("wi-fi") || label.Contains("wifi") || label.Contains("wlan") || label.Contains("无线"))
            return DeviceLinkMedium.Wifi;
        if (label.Contains("以太网") || label.Contains("ethernet") || label.Contains("本地连接"))
            return DeviceLinkMedium.Wired;
        if (label.Contains("thunderbolt") || label.Contains("雷电"))
            return DeviceLinkMedium.Thunderbolt;
        return DeviceLinkMedium.LocalNetwork;
    }
}

/// <summary>Latency tiers shared with the macOS network map and legend.</summary>
public static class LinkLatency
{
    public static int Level(long? rtt)
    {
        if (rtt is not { } value) return 0;
        if (value <= 2) return 4;
        if (value <= 6) return 3;
        if (value <= 20) return 2;
        return 1;
    }

    public static string TintBrushKey(int level) => level switch
    {
        >= 3 => "DFSuccessBrush",
        2 => "DFCautionBrush",
        1 => "DFDangerBrush",
        _ => "DFTertiaryTextBrush",
    };
}

public readonly record struct TopologyPoint(double X, double Y);

public sealed class TopologyPeerDescriptor
{
    public string Id { get; init; } = "";
    public DeviceLinkMedium Medium { get; init; } = DeviceLinkMedium.Offline;
    public string? BadgeText { get; init; }
    public bool Reconnecting { get; init; }
    public long? RttMilliseconds { get; init; }
}

public sealed class TopologySegment
{
    public string Id { get; init; } = "";
    public TopologyPoint From { get; init; }
    public TopologyPoint To { get; init; }
    public DeviceLinkMedium Medium { get; init; } = DeviceLinkMedium.Offline;
    public string? BadgeText { get; init; }
    public bool Reconnecting { get; init; }
    public TopologyPoint Control1 { get; init; }
    public TopologyPoint Control2 { get; init; }
    public long? RttMilliseconds { get; init; }
    public bool Highlighted { get; set; }

    public string TintBrushKey => Medium.IsActive()
        ? LinkLatency.TintBrushKey(LinkLatency.Level(RttMilliseconds))
        : "DFTertiaryTextBrush";
}

public sealed class TopologyNode
{
    public string Id { get; init; } = "";
    public TopologyPoint Center { get; init; }
    public bool LabelAbove { get; init; }
    public TopologyPoint BadgeCenter { get; init; }
    public TopologySegment Segment { get; init; } = new();
}

public sealed class TopologyLayout
{
    public TopologyPoint HubCenter { get; init; }
    public TopologyPoint HubLabelCenter { get; init; }
    public List<TopologyNode> Nodes { get; init; } = new();
}

/// <summary>
/// Ring layout ported from DeskFuseApp/Pages/DevicesPage.swift (DevicesTopologyPlanner).
/// The hub sits in the middle, peers are spread around it, and the gap faces left so the
/// local device label never collides with a link.
/// </summary>
public static class DevicesTopologyPlanner
{
    public const int PageSize = 8;
    public const double NodeWidth = 120;
    public const double TileSize = 48;
    public const double SelectedTileSize = 56;
    public const double HubSize = 84;
    public const double HubLabelWidth = 132;
    public const double HubLabelHeight = 30;
    public const string AddNodeId = "__add__";

    private const double TopInset = 52;
    private const double NodeReach = 46;
    private const double TileClearance = 5;
    private const double BadgeT = 0.55;

    public static int PageCount(int peerCount) => Math.Max(1, (peerCount + PageSize - 1) / PageSize);

    public static int ClampedPage(int page, int peerCount) => Math.Min(Math.Max(0, page), PageCount(peerCount) - 1);

    public static List<T> PageSlice<T>(IReadOnlyList<T> peers, int page)
    {
        if (peers.Count == 0) return new List<T>();
        var safePage = ClampedPage(page, peers.Count);
        var start = safePage * PageSize;
        var end = Math.Min(peers.Count, start + PageSize);
        if (start >= end) return peers.Take(PageSize).ToList();
        return peers.Skip(start).Take(end - start).ToList();
    }

    public static int? PageIndex(string fingerprint, IReadOnlyList<string> ids)
    {
        for (var i = 0; i < ids.Count; i++)
        {
            if (ids[i] == fingerprint) return i / PageSize;
        }
        return null;
    }

    /// <summary>Screen-space ring angles; the widest gap faces left (π).</summary>
    public static double[] RingAngles(int count)
    {
        switch (count)
        {
            case 0:
            case 1:
                return new[] { 0d };
            case 2:
                return new[] { -Math.PI / 2, Math.PI / 2 };
            default:
                var step = 2 * Math.PI / count;
                return Enumerable.Range(0, count)
                    .Select(i => Math.PI + step / 2 + i * step)
                    .ToArray();
        }
    }

    public static TopologyLayout Layout(double width, double height, IReadOnlyList<TopologyPeerDescriptor> peers, double bottomInset = 40)
    {
        width = Math.Max(320, width);
        height = Math.Max(300, height);
        var hub = new TopologyPoint(width * 0.5, TopInset + (height - TopInset - bottomInset) * 0.5);
        var radiusX = Math.Max(60, width * 0.5 - NodeWidth * 0.5 - 8);
        var radiusY = Math.Max(60, (height - TopInset - bottomInset) * 0.5 - NodeReach);
        // Two peers sit straight above and below the hub; keep enough room for the badge
        // between the hub rim and the tile instead of letting the rings collapse.
        if (peers.Count == 2) radiusY = Math.Max(radiusY, 104);
        var hubLabelCenter = new TopologyPoint(
            hub.X - HubSize * 0.5 - 12 - HubLabelWidth * 0.5,
            hub.Y);

        var nodes = new List<TopologyNode>();
        var angles = RingAngles(peers.Count);
        for (var index = 0; index < peers.Count && index < angles.Length; index++)
        {
            var peer = peers[index];
            var angle = angles[index];
            var center = new TopologyPoint(
                hub.X + radiusX * Math.Cos(angle),
                hub.Y + radiusY * Math.Sin(angle));
            var dx = center.X - hub.X;
            var dy = center.Y - hub.Y;
            var length = Math.Max(1, Math.Sqrt(dx * dx + dy * dy));
            var ux = dx / length;
            var uy = dy / length;
            var to = new TopologyPoint(
                center.X - ux * (TileSize * 0.5 + TileClearance),
                center.Y - uy * (TileSize * 0.5 + TileClearance));
            // Bend away from the horizontal axis so links never run through the hub label.
            var px = -uy;
            var py = ux;
            if (py * uy < 0)
            {
                px = -px;
                py = -py;
            }
            var bend = length * 0.07;
            var control = new TopologyPoint(
                (hub.X + to.X) * 0.5 + px * bend,
                (hub.Y + to.Y) * 0.5 + py * bend);
            const double t = BadgeT;
            var u = 1 - t;
            var badgeCenter = new TopologyPoint(
                u * u * u * hub.X + 3 * u * t * control.X + t * t * t * to.X,
                u * u * u * hub.Y + 3 * u * t * control.Y + t * t * t * to.Y);
            // Keep the floating badge outside the hub rim so it never covers the local icon.
            var badgeDx = badgeCenter.X - hub.X;
            var badgeDy = badgeCenter.Y - hub.Y;
            var badgeDistance = Math.Sqrt(badgeDx * badgeDx + badgeDy * badgeDy);
            const double minBadgeDistance = HubSize * 0.5 + 14;
            if (badgeDistance > 0.5 && badgeDistance < minBadgeDistance)
            {
                badgeCenter = new TopologyPoint(
                    hub.X + badgeDx / badgeDistance * minBadgeDistance,
                    hub.Y + badgeDy / badgeDistance * minBadgeDistance);
            }

            var segment = new TopologySegment
            {
                Id = peer.Id,
                From = hub,
                To = to,
                Medium = peer.Medium,
                BadgeText = peer.BadgeText,
                Reconnecting = peer.Reconnecting,
                Control1 = control,
                Control2 = control,
                RttMilliseconds = peer.RttMilliseconds,
            };
            nodes.Add(new TopologyNode
            {
                Id = peer.Id,
                Center = center,
                LabelAbove = center.Y < hub.Y - 0.5,
                BadgeCenter = badgeCenter,
                Segment = segment,
            });
        }

        if (peers.Count == 0)
        {
            var center = new TopologyPoint(hub.X + radiusX, hub.Y);
            var segment = new TopologySegment
            {
                Id = AddNodeId,
                From = hub,
                To = new TopologyPoint(center.X - TileSize * 0.5 - TileClearance, center.Y),
                Medium = DeviceLinkMedium.Offline,
                Control1 = hub,
                Control2 = hub,
            };
            nodes.Add(new TopologyNode
            {
                Id = AddNodeId,
                Center = center,
                LabelAbove = false,
                BadgeCenter = center,
                Segment = segment,
            });
        }

        return new TopologyLayout
        {
            HubCenter = hub,
            HubLabelCenter = hubLabelCenter,
            Nodes = nodes,
        };
    }
}
