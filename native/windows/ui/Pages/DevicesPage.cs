using System;
using System.Collections.Generic;
using System.Linq;
using Microsoft.UI;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Shapes;
using Windows.Foundation;

namespace DeskFuse.Windows;

/// <summary>
/// Devices page aligned with macOS DeskFuseApp/Pages/DevicesPage.swift:
/// a liquid-glass stage with the local hub centred and paired peers on a ring (paginated
/// above 8), curved links tinted by latency with the medium shown by icon, a floating
/// latency badge per link, the 248 px inspector, and the same bottom selection strip
/// (three local cards, or route and sync status for a peer).
/// </summary>
public sealed class DevicesPage : UserControl, IRefreshablePage
{
    private readonly IAppShell _shell;
    private EngineState _state = new();
    private bool _selectPeer;
    private string? _selectedPeerKey;
    private int _topologyPage;

    private readonly StackPanel _rootStack = new() { Spacing = 12 };
    private string _hostDraft = "";
    private string _portDraft = "";
    private string _draftForPeerKey = "";
    private bool _addressDialogOpen;
    private bool _longTrend;
    private string? _trendPeerKey;
    private enum PeerSetting { Clipboard, Audio, Screen }
    private (Flyout View, PeerStateInfo Peer, PeerSetting Kind, bool ClipboardEnabled)? _settingsFlyout;
    private TextBlock? _audioDetail;
    private readonly Dictionary<string, (DateTimeOffset At, long Rtt)> _trendMarks = new();

    // macOS DFType sizes (DFTokens.swift) so both platforms share one type scale.
    private const double FontTiny = 10;
    private const double FontCaption = 11;
    private const double FontDetail = 12;
    private const double FontBody = 13;
    private const double FontSection = 12.5;
    private const double FontTitle = 15;
    private const double FontHeroMetric = 40;
    private const double FontMetricSmall = 17;

    private List<PeerStateInfo> AllPeers()
    {
        if (_state.Peers.Count > 0) return _state.Peers;
        if (_state.Trusted)
        {
            return new List<PeerStateInfo>
            {
                new()
                {
                    DeviceKey = _state.ActivePeerKey,
                    Name = _state.DisplayPeerName,
                    Connected = _state.Connected,
                    Connecting = _state.Phase == "connecting",
                    WaitingForConnection = _state.WaitingForPeerConnection,
                    IsPrimary = true,
                    PingRttMs = _state.PingRttMs,
                    MainCapabilities = _state.MainCapabilities,
                    Host = _state.Host,
                    MainPort = _state.MainPort,
                    ListenPort = _state.MainListenPort,
                    ClipboardEnabled = _state.ClipboardEnabled,
                    InputAllowed = _state.InputAllowed,
                    Status = _state.Status,
                },
            };
        }
        return new List<PeerStateInfo>();
    }

    private PeerStateInfo? SelectedPeer()
    {
        if (!_selectPeer) return null;
        var peers = AllPeers();
        if (peers.Count == 0) return null;
        if (!string.IsNullOrEmpty(_selectedPeerKey))
        {
            var found = peers.FirstOrDefault(p => p.DeviceKey == _selectedPeerKey);
            if (found is not null) return found;
        }
        var primary = peers.FirstOrDefault(p => p.IsPrimary) ?? peers[0];
        _selectedPeerKey = primary.DeviceKey;
        return primary;
    }

    public DevicesPage(IAppShell shell)
    {
        _shell = shell;
        Content = new ScrollViewer
        {
            VerticalScrollBarVisibility = ScrollBarVisibility.Auto,
            HorizontalScrollBarVisibility = ScrollBarVisibility.Disabled,
            HorizontalScrollMode = ScrollMode.Disabled,
            Padding = new Thickness(20, 12, 20, 24),
            Content = _rootStack,
        };
    }

    private int OnlineCount() => AllPeers().Count(p => p.Connected);

    public void UpdateState(EngineState state, ClipboardHistoryData history)
    {
        if (_state.PendingPairRequest?.ContextHex != state.PendingPairRequest?.ContextHex) CloseSettings();
        _state = state;
        var peers = AllPeers();
        foreach (var key in _trendMarks.Keys.ToArray())
            if (!peers.Any(p => p.Connected && p.DeviceKey == key)) _trendMarks.Remove(key);
        if (peers.Count == 0)
        {
            _selectPeer = false;
            _selectedPeerKey = null;
        }
        else if (_selectPeer && (string.IsNullOrEmpty(_selectedPeerKey) || peers.All(p => p.DeviceKey != _selectedPeerKey)))
        {
            _selectPeer = false;
            _selectedPeerKey = null;
        }
        _topologyPage = DevicesTopologyPlanner.ClampedPage(_topologyPage, peers.Count);

        var sel = SelectedPeer();
        if (sel is not null && _draftForPeerKey != sel.DeviceKey)
        {
            _hostDraft = sel.Host;
            _portDraft = sel.MainPort > 0 ? sel.MainPort.ToString() : "";
            _draftForPeerKey = sel.DeviceKey;
        }
        else if (sel is not null)
        {
            if (string.IsNullOrWhiteSpace(_hostDraft) && !string.IsNullOrWhiteSpace(sel.Host))
                _hostDraft = sel.Host;
            if (string.IsNullOrWhiteSpace(_portDraft) && sel.MainPort > 0)
                _portDraft = sel.MainPort.ToString();
        }
        Rebuild();
    }

    public void OnThemeChanged()
    {
        CloseSettings();
        Rebuild();
    }

    private void Rebuild()
    {
        var selected = SelectedPeer();
        if (selected?.Connected != true || _trendPeerKey != selected.DeviceKey) _trendPeerKey = null;
        // RTT ticks replace the whole visual tree. Keep the flyout anchored until dismissal,
        // but invalidate its actions immediately if the peer or connection changed.
        if (_settingsFlyout is { } open)
        {
            var peer = open.Peer;
            if (selected is not null && selected.DeviceKey == peer.DeviceKey && selected.Connected == peer.Connected &&
                (open.Kind switch
                {
                    PeerSetting.Clipboard => selected.IsPrimary == peer.IsPrimary && _state.ClipboardEnabled == open.ClipboardEnabled &&
                        selected.ClipboardSend == peer.ClipboardSend && selected.ClipboardReceive == peer.ClipboardReceive,
                    PeerSetting.Audio => selected.SystemAudioAvailable == peer.SystemAudioAvailable &&
                        selected.SystemAudioMode == peer.SystemAudioMode && selected.PlaybackVolume == peer.PlaybackVolume &&
                        AudioWarning(selected) == AudioWarning(peer),
                    PeerSetting.Screen => selected.ScreenLinkAvailable == peer.ScreenLinkAvailable &&
                        selected.ScreenLinkEnabled == peer.ScreenLinkEnabled && selected.ScreenLinkStatus == peer.ScreenLinkStatus,
                    _ => false,
                }))
            {
                if (_audioDetail is not null)
                {
                    _audioDetail.Text = selected.SystemAudioStatus;
                    _audioDetail.Visibility = string.IsNullOrWhiteSpace(_audioDetail.Text) ? Visibility.Collapsed : Visibility.Visible;
                }
                return;
            }
            CloseSettings();
        }
        _topologyPage = DevicesTopologyPlanner.ClampedPage(_topologyPage, AllPeers().Count);
        _rootStack.Children.Clear();

        // 1. Incoming pairing approval card (receiverConfirmation)
        if (_state.PendingPairRequest is { } pending && !string.IsNullOrEmpty(pending.ContextHex))
        {
            _rootStack.Children.Add(BuildIncomingPairBanner(pending));
        }

        // 2. Error / transient status banner
        if (_state.Phase == "error" && !string.IsNullOrWhiteSpace(_state.Status))
        {
            _rootStack.Children.Add(BuildBanner(_state.Status, isWarning: true));
        }
        else if (_state.PendingPairRequest is null &&
                 _state.Phase is "pairing" or "connecting" &&
                 !string.IsNullOrWhiteSpace(_state.Status))
        {
            _rootStack.Children.Add(BuildBanner(_state.Status, isWarning: false));
        }

        // 3. Liquid-glass topology stage + right inspector
        _rootStack.Children.Add(BuildNetworkWell());

        // 4. Bottom selection strip (local cards or peer detail cards)
        _rootStack.Children.Add(BuildBottomSection());
    }

    private UIElement BuildIncomingPairBanner(PendingPairRequestInfo req)
    {
        var reqCopy = req;
        var grid = new Grid { ColumnSpacing = 12 };
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });

        var shield = DFIcons.Make(DFIconKind.Shield, 18, DFTheme.Brush("DFAccentBrush"));
        shield.VerticalAlignment = VerticalAlignment.Center;
        Grid.SetColumn(shield, 0);
        grid.Children.Add(shield);

        var textStack = new StackPanel { Spacing = 2, VerticalAlignment = VerticalAlignment.Center };
        textStack.Children.Add(new TextBlock
        {
            Text = $"「{reqCopy.PeerName}」请求加入网络",
            FontSize = 13.5,
            FontWeight = FontWeights.SemiBold,
            Foreground = DFTheme.Brush("DFPrimaryTextBrush"),
        });
        textStack.Children.Add(new TextBlock
        {
            Text = "允许后将保存互信，并与网内已配对设备自动互联。",
            FontSize = FontDetail,
            Foreground = DFTheme.Brush("DFSecondaryTextBrush"),
        });
        Grid.SetColumn(textStack, 1);
        grid.Children.Add(textStack);

        var rejectBtn = new Button { Style = DFTheme.Style("DFGlassPillButton"), Content = "拒绝", MinHeight = 30, Padding = new Thickness(14, 4, 14, 4) };
        rejectBtn.Click += (_, _) =>
        {
            _shell.Engine.RejectPairing(reqCopy.ContextHex);
            _shell.ShowToast("已拒绝配对请求");
            _shell.RefreshNow();
        };
        Grid.SetColumn(rejectBtn, 2);
        grid.Children.Add(rejectBtn);

        var allowBtn = new Button { Style = DFTheme.Style("DFPrimaryCtaButton"), Content = "允许", MinHeight = 30, Padding = new Thickness(16, 4, 16, 4) };
        allowBtn.Click += (_, _) =>
        {
            _shell.Engine.ApprovePairing(reqCopy.ContextHex);
            _shell.ShowToast($"已允许与「{reqCopy.PeerName}」配对");
            _shell.RefreshNow();
        };
        Grid.SetColumn(allowBtn, 3);
        grid.Children.Add(allowBtn);

        return new Border
        {
            Background = DFTheme.Brush("DFAccentSoftBrush"),
            BorderBrush = DFTheme.Brush("DFAccentBrush"),
            BorderThickness = new Thickness(1),
            CornerRadius = new CornerRadius(14),
            Padding = new Thickness(16, 12, 16, 12),
            Child = grid,
        };
    }

    private UIElement BuildBanner(string text, bool isWarning)
    {
        var box = new Border
        {
            Background = isWarning ? DFTheme.Brush("DFWarningSoftBrush") : DFTheme.Brush("DFAccentSoftBrush"),
            CornerRadius = new CornerRadius(12),
            Padding = new Thickness(16, 10, 16, 10),
        };
        var row = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 10, VerticalAlignment = VerticalAlignment.Center };
        row.Children.Add(DFIcons.Make(
            isWarning ? DFIconKind.AlertCircle : DFIconKind.RefreshCw,
            15,
            isWarning ? DFTheme.Brush("DFWarningBrush") : DFTheme.Brush("DFAccentBrush")));
        row.Children.Add(new TextBlock
        {
            Text = text,
            FontSize = FontDetail,
            Foreground = DFTheme.Brush("DFPrimaryTextBrush"),
            TextWrapping = TextWrapping.Wrap,
        });
        box.Child = row;
        return box;
    }

    // =========================================================================
    // MARK: - Network stage (macOS networkWell)
    // =========================================================================

    private UIElement BuildNetworkWell()
    {
        var peers = AllPeers();
        var pageCount = DevicesTopologyPlanner.PageCount(peers.Count);
        var visible = DevicesTopologyPlanner.PageSlice(peers, _topologyPage);

        var well = new Border
        {
            Background = DFTheme.Brush("DFCanvasWellBrush"),
            BorderBrush = DFTheme.Brush("DFBorderBrush"),
            BorderThickness = new Thickness(1),
            CornerRadius = new CornerRadius(16),
            MinHeight = visible.Count > 6 || pageCount > 1 ? 420 : 340,
        };

        var outerGrid = new Grid();
        outerGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        outerGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        outerGrid.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        outerGrid.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });

        // Left: dot lattice + curved links + ring nodes
        var mapArea = new Grid { MinHeight = well.MinHeight };
        var dotCanvas = new Canvas { IsHitTestVisible = false };
        dotCanvas.SizeChanged += (_, e) => DFTheme.PopulateDotLattice(dotCanvas, e.NewSize.Width, e.NewSize.Height);
        mapArea.Children.Add(dotCanvas);

        var stage = new Canvas { Background = new SolidColorBrush(Colors.Transparent) };
        mapArea.Children.Add(stage);

        var selectedKey = SelectedPeer()?.DeviceKey;
        stage.SizeChanged += (_, e) =>
        {
            if (e.NewSize.Width > 40 && e.NewSize.Height > 40)
                RenderStage(stage, visible, selectedKey, pageCount);
        };

        // Top-left floating glass controls (online pill / refresh / 添加电脑)
        mapArea.Children.Add(BuildWellControls());
        // Bottom-left pagination + latency legend
        var bottomLeft = new StackPanel
        {
            Spacing = 6,
            HorizontalAlignment = HorizontalAlignment.Left,
            VerticalAlignment = VerticalAlignment.Bottom,
            Margin = new Thickness(18, 0, 0, 14),
        };
        if (pageCount > 1) bottomLeft.Children.Add(BuildPaginationBar(pageCount, peers.Count));
        bottomLeft.Children.Add(BuildMapLegend(visible));
        mapArea.Children.Add(bottomLeft);

        Grid.SetColumn(mapArea, 0);
        outerGrid.Children.Add(mapArea);

        // Right inspector
        var inspector = BuildInspectorCard();
        inspector.Width = 248;
        inspector.Margin = new Thickness(0, 12, 12, 12);
        Grid.SetColumn(inspector, 1);
        outerGrid.Children.Add(inspector);
        outerGrid.SizeChanged += (_, e) =>
        {
            // Keep room for the complete ring when the window uses large text or a narrow split.
            bool stacked = e.NewSize.Width < (visible.Count > 4 ? 744 : 644);
            Grid.SetColumn(inspector, stacked ? 0 : 1);
            Grid.SetRow(inspector, stacked ? 1 : 0);
            inspector.Width = stacked ? double.NaN : 248;
            inspector.Margin = stacked ? new Thickness(12, 0, 12, 12) : new Thickness(0, 12, 12, 12);
        };

        well.Child = outerGrid;
        return well;
    }

    private UIElement BuildWellControls()
    {
        var bar = new StackPanel
        {
            Orientation = Orientation.Horizontal,
            Spacing = 8,
            HorizontalAlignment = HorizontalAlignment.Left,
            VerticalAlignment = VerticalAlignment.Top,
            Margin = new Thickness(16, 14, 0, 0),
        };

        var peers = AllPeers();
        var online = peers.Count(p => p.Connected);

        var pillRow = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 5, VerticalAlignment = VerticalAlignment.Center };
        var dotColor = peers.Count == 0
            ? DFTheme.Brush("DFTertiaryTextBrush")
            : (online > 0 ? DFTheme.Brush("DFSuccessBrush") : DFTheme.Brush("DFWarningBrush"));
        pillRow.Children.Add(new Ellipse { Width = 7, Height = 7, Fill = dotColor, VerticalAlignment = VerticalAlignment.Center });
        if (peers.Count == 0)
        {
            pillRow.Children.Add(new TextBlock
            {
                Text = "尚无配对设备",
                FontSize = FontCaption,
                FontWeight = FontWeights.Medium,
                Foreground = DFTheme.Brush("DFSecondaryTextBrush"),
                VerticalAlignment = VerticalAlignment.Center,
            });
        }
        else
        {
            pillRow.Children.Add(new TextBlock
            {
                Text = online.ToString(),
                FontSize = FontCaption,
                FontWeight = FontWeights.SemiBold,
                FontFamily = new FontFamily("Cascadia Mono, Consolas, Segoe UI"),
                Foreground = DFTheme.Brush("DFPrimaryTextBrush"),
                VerticalAlignment = VerticalAlignment.Center,
            });
            pillRow.Children.Add(new TextBlock
            {
                Text = $"/ {peers.Count} 在线",
                FontSize = FontCaption,
                Foreground = DFTheme.Brush("DFSecondaryTextBrush"),
                VerticalAlignment = VerticalAlignment.Center,
            });
        }

        bar.Children.Add(new Border
        {
            Background = DFTheme.Brush("DFControlPillBgBrush"),
            BorderBrush = DFTheme.Brush("DFBorderBrush"),
            BorderThickness = new Thickness(1),
            CornerRadius = new CornerRadius(15),
            Height = 30,
            Padding = new Thickness(12, 0, 12, 0),
            Child = pillRow,
        });

        var refreshBtn = new Button
        {
            Style = DFTheme.Style("DFCircleIconButton"),
            Width = 30,
            Height = 30,
            CornerRadius = new CornerRadius(15),
            Content = DFIcons.Make(DFIconKind.RefreshCw, 13.5, DFTheme.Brush("DFSecondaryTextBrush")),
        };
        ToolTipService.SetToolTip(refreshBtn, "刷新设备");
        refreshBtn.Click += (_, _) => RefreshDevices();
        bar.Children.Add(refreshBtn);

        var addBtn = new Button
        {
            Style = DFTheme.Style(peers.Count == 0 ? "DFPrimaryCtaButton" : "DFGlassPillButton"),
            Height = 30,
            MinHeight = 30,
            CornerRadius = new CornerRadius(15),
            Padding = new Thickness(13, 0, 14, 0),
        };
        var addFg = peers.Count == 0 ? DFTheme.Brush("DFPrimaryCtaFgBrush") : DFTheme.Brush("DFPrimaryTextBrush");
        var addRow = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 5, VerticalAlignment = VerticalAlignment.Center };
        addRow.Children.Add(DFIcons.Make(DFIconKind.Plus, 12, addFg, 2.1));
        addRow.Children.Add(new TextBlock { Text = "添加电脑", FontSize = 12, FontWeight = FontWeights.SemiBold, Foreground = addFg });
        addBtn.Content = addRow;
        addBtn.Click += (_, _) => _shell.OpenPairDialog();
        bar.Children.Add(addBtn);

        return bar;
    }

    private void RefreshDevices()
    {
        _shell.Engine.RefreshDiscovery();
        _shell.RefreshNow();
    }

    private UIElement BuildMapLegend(IReadOnlyList<PeerStateInfo> peers)
    {
        var legend = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 12 };
        if (peers.Count == 0) return legend;

        var infos = peers.Select(peer => new
        {
            Medium = MediumFor(peer),
            Rtt = RttFor(peer),
        }).ToList();

        var tiers = new (int Level, string Label)[]
        {
            (3, "≤ 6 ms"),
            (2, "≤ 20 ms"),
            (1, "> 20 ms"),
        };
        foreach (var (level, label) in tiers)
        {
            var present = infos.Any(info => info.Medium.IsActive() &&
                Math.Min(3, LinkLatency.Level(info.Rtt)) == level);
            if (!present) continue;
            var item = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 5, VerticalAlignment = VerticalAlignment.Center };
            item.Children.Add(new Border
            {
                Width = 14,
                Height = 3,
                CornerRadius = new CornerRadius(1.5),
                Background = DFTheme.Brush(LinkLatency.TintBrushKey(level)),
            });
            item.Children.Add(new TextBlock
            {
                Text = label,
                FontSize = FontTiny,
                Foreground = DFTheme.Brush("DFSecondaryTextBrush"),
            });
            legend.Children.Add(item);
        }

        if (infos.Any(info => !info.Medium.IsActive()))
        {
            var item = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 5, VerticalAlignment = VerticalAlignment.Center };
            item.Children.Add(new Border
            {
                Width = 14,
                Height = 3,
                CornerRadius = new CornerRadius(1.5),
                BorderBrush = DFTheme.Brush("DFTertiaryTextBrush"),
                BorderThickness = new Thickness(1.5),
                Background = new SolidColorBrush(Colors.Transparent),
            });
            item.Children.Add(new TextBlock
            {
                Text = "离线",
                FontSize = FontTiny,
                Foreground = DFTheme.Brush("DFSecondaryTextBrush"),
            });
            legend.Children.Add(item);
        }

        return legend;
    }

    private UIElement BuildPaginationBar(int pageCount, int totalPeers)
    {
        var page = _topologyPage;
        var track = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 4, VerticalAlignment = VerticalAlignment.Center };

        var prev = GlassIconButton(DFIconKind.ChevronLeft, 12.5, 24);
        prev.IsEnabled = page > 0;
        prev.Click += (_, _) =>
        {
            if (_topologyPage > 0) _topologyPage--;
            Rebuild();
        };
        track.Children.Add(prev);

        var dots = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 4, VerticalAlignment = VerticalAlignment.Center, Margin = new Thickness(4, 0, 4, 0) };
        for (var index = 0; index < pageCount; index++)
        {
            var target = index;
            var active = index == page;
            var dotButton = new Button
            {
                Background = new SolidColorBrush(Colors.Transparent),
                BorderThickness = new Thickness(0),
                Padding = new Thickness(2, 6, 2, 6),
                MinHeight = 0,
                MinWidth = 0,
            };
            dotButton.Content = new Border
            {
                Width = active ? 18 : 6,
                Height = 6,
                CornerRadius = new CornerRadius(3),
                Background = active ? DFTheme.Brush("DFAccentBrush") : WithOpacity(DFTheme.Brush("DFTertiaryTextBrush"), 0.38),
            };
            dotButton.Click += (_, _) =>
            {
                _topologyPage = target;
                Rebuild();
            };
            dots.Children.Add(dotButton);
        }
        track.Children.Add(dots);

        track.Children.Add(new TextBlock
        {
            Text = $"第 {page + 1}/{pageCount} 页 · 共 {totalPeers} 台",
            FontSize = FontTiny,
            FontWeight = FontWeights.Medium,
            FontFamily = new FontFamily("Cascadia Mono, Consolas, Segoe UI"),
            Foreground = DFTheme.Brush("DFSecondaryTextBrush"),
            VerticalAlignment = VerticalAlignment.Center,
            Margin = new Thickness(0, 0, 4, 0),
        });

        var next = GlassIconButton(DFIconKind.ChevronRight, 12.5, 24);
        next.IsEnabled = page < pageCount - 1;
        next.Click += (_, _) =>
        {
            if (_topologyPage < pageCount - 1) _topologyPage++;
            Rebuild();
        };
        track.Children.Add(next);

        return new Border
        {
            Background = DFTheme.Brush("DFControlPillBgBrush"),
            BorderBrush = DFTheme.Brush("DFBorderBrush"),
            BorderThickness = new Thickness(1),
            CornerRadius = new CornerRadius(15),
            Padding = new Thickness(3),
            HorizontalAlignment = HorizontalAlignment.Left,
            Child = track,
        };
    }

    private Button GlassIconButton(DFIconKind icon, double size, double box)
    {
        return new Button
        {
            Style = DFTheme.Style("DFCircleIconButton"),
            Width = box,
            Height = box,
            CornerRadius = new CornerRadius(box / 2),
            Content = DFIcons.Make(icon, size, DFTheme.Brush("DFSecondaryTextBrush")),
        };
    }

    // =========================================================================
    // MARK: - Ring rendering (links, badges, hub, peer tiles)
    // =========================================================================

    private void RenderStage(Canvas stage, IReadOnlyList<PeerStateInfo> peers, string? focusedKey, int pageCount)
    {
        stage.Children.Clear();
        var width = stage.ActualWidth;
        var height = stage.ActualHeight;
        if (width < 40 || height < 40) return;

        var descriptors = peers.Select(peer => new TopologyPeerDescriptor
        {
            Id = peer.DeviceKey,
            Medium = MediumFor(peer),
            BadgeText = BadgeFor(peer),
            Reconnecting = peer.Connecting,
            RttMilliseconds = RttFor(peer),
        }).ToList();

        var layout = DevicesTopologyPlanner.Layout(width, height, descriptors, pageCount > 1 ? 72 : 40);
        foreach (var node in layout.Nodes) node.Segment.Highlighted = node.Id == focusedKey;

        foreach (var node in layout.Nodes) AddLink(stage, node.Segment);
        foreach (var node in layout.Nodes)
        {
            if (!string.IsNullOrEmpty(node.Segment.BadgeText))
                AddLinkBadge(stage, node);
        }

        AddHubLabel(stage, layout.HubLabelCenter);
        AddHub(stage, layout.HubCenter);

        if (peers.Count == 0)
        {
            AddAddNode(stage, layout.Nodes[0].Center);
            return;
        }

        foreach (var node in layout.Nodes)
        {
            var peer = peers.FirstOrDefault(p => p.DeviceKey == node.Id);
            if (peer is null) continue;
            AddPeerNode(stage, peer, node, focusedKey == node.Id);
        }
    }

    private void AddLink(Canvas stage, TopologySegment segment)
    {
        var tint = DFTheme.Brush(segment.TintBrushKey);
        var active = segment.Medium.IsActive();
        var emphasized = segment.Highlighted && active;
        var weight = emphasized ? 1.6 : 1.0;

        if (emphasized)
        {
            stage.Children.Add(MakePath(segment, WithOpacity(tint, 0.24), 11));
        }

        switch (segment.Medium)
        {
            case DeviceLinkMedium.Thunderbolt:
                stage.Children.Add(MakePath(segment, WithOpacity(tint, DFTheme.IsDark ? 0.24 : 0.16), 6.0 * weight));
                stage.Children.Add(MakePath(segment, WithOpacity(tint, DFTheme.IsDark ? 0.88 : 0.82), 2.0 * weight));
                AddTerminalNode(stage, segment.From, tint);
                AddTerminalNode(stage, segment.To, tint);
                break;
            case DeviceLinkMedium.LocalNetwork:
            case DeviceLinkMedium.Wired:
                stage.Children.Add(MakePath(segment, WithOpacity(tint, DFTheme.IsDark ? 0.22 : 0.14), 5.2 * weight));
                stage.Children.Add(MakePath(segment, WithOpacity(tint, DFTheme.IsDark ? 0.84 : 0.78), 1.85 * weight));
                AddTerminalNode(stage, segment.From, tint);
                AddTerminalNode(stage, segment.To, tint);
                break;
            case DeviceLinkMedium.Wifi:
                stage.Children.Add(MakePath(segment, WithOpacity(tint, DFTheme.IsDark ? 0.16 : 0.10), 4.4 * weight));
                stage.Children.Add(MakePath(
                    segment,
                    WithOpacity(tint, 0.68),
                    1.9 * weight,
                    new DoubleCollection { 5, 6 }));
                AddTerminalNode(stage, segment.From, tint);
                AddTerminalNode(stage, segment.To, tint);
                break;
            default:
                var tertiary = DFTheme.Brush("DFTertiaryTextBrush");
                stage.Children.Add(MakePath(
                    segment,
                    WithOpacity(tertiary, DFTheme.IsDark ? 0.56 : 0.46),
                    1.65,
                    new DoubleCollection { 4.5, 5 }));
                AddTerminalNode(stage, segment.From, tertiary);
                AddTerminalNode(stage, segment.To, tertiary);
                break;
        }
    }

    private static Path MakePath(TopologySegment segment, Brush brush, double thickness, DoubleCollection? dash = null)
    {
        var geometry = new PathGeometry();
        var figure = new PathFigure { StartPoint = ToPoint(segment.From), IsClosed = false, IsFilled = false };
        figure.Segments.Add(new BezierSegment
        {
            Point1 = ToPoint(segment.Control1),
            Point2 = ToPoint(segment.Control2),
            Point3 = ToPoint(segment.To),
        });
        geometry.Figures.Add(figure);
        return new Path
        {
            Data = geometry,
            Stroke = brush,
            StrokeThickness = thickness,
            StrokeStartLineCap = PenLineCap.Round,
            StrokeEndLineCap = PenLineCap.Round,
            StrokeLineJoin = PenLineJoin.Round,
            StrokeDashArray = dash,
            IsHitTestVisible = false,
        };
    }

    private void AddTerminalNode(Canvas stage, TopologyPoint point, Brush tint)
    {
        var outer = new Ellipse
        {
            Width = 8.4,
            Height = 8.4,
            Fill = DFTheme.Brush("DFCardBackgroundBrush"),
            Stroke = WithOpacity(tint, 0.86),
            StrokeThickness = 1.5,
            IsHitTestVisible = false,
        };
        Canvas.SetLeft(outer, point.X - 4.2);
        Canvas.SetTop(outer, point.Y - 4.2);
        stage.Children.Add(outer);

        var inner = new Ellipse
        {
            Width = 3.4,
            Height = 3.4,
            Fill = tint,
            IsHitTestVisible = false,
        };
        Canvas.SetLeft(inner, point.X - 1.7);
        Canvas.SetTop(inner, point.Y - 1.7);
        stage.Children.Add(inner);
    }

    private void AddLinkBadge(Canvas stage, TopologyNode node)
    {
        var segment = node.Segment;
        var active = segment.Medium.IsActive();
        var tint = DFTheme.Brush(segment.TintBrushKey);
        var row = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 4, VerticalAlignment = VerticalAlignment.Center };
        row.Children.Add(DFIcons.Make(
            segment.Medium.Icon(),
            11,
            active ? tint : DFTheme.Brush("DFSecondaryTextBrush"),
            1.9));
        row.Children.Add(new TextBlock
        {
            Text = segment.BadgeText,
            FontSize = FontTiny,
            FontWeight = FontWeights.SemiBold,
            FontFamily = new FontFamily("Cascadia Mono, Consolas, Segoe UI"),
            Foreground = segment.Highlighted ? tint : DFTheme.Brush("DFPrimaryTextBrush"),
            MaxLines = 1,
        });

        var badge = new Border
        {
            Background = DFTheme.Brush(segment.Highlighted ? "DFGlassSelectedBlockFillBrush" : "DFCardBackgroundBrush"),
            BorderBrush = segment.Highlighted
                ? WithOpacity(tint, DFTheme.IsDark ? 0.62 : 0.5)
                : (active ? WithOpacity(tint, DFTheme.IsDark ? 0.42 : 0.34) : DFTheme.Brush("DFBorderBrush")),
            BorderThickness = new Thickness(0.75),
            CornerRadius = new CornerRadius(12),
            Padding = new Thickness(9, 3.5, 9, 3.5),
            Child = row,
            IsHitTestVisible = false,
        };
        badge.Measure(new Size(double.PositiveInfinity, double.PositiveInfinity));
        var w = badge.DesiredSize.Width;
        var h = badge.DesiredSize.Height;
        Canvas.SetLeft(badge, node.BadgeCenter.X - w / 2);
        Canvas.SetTop(badge, node.BadgeCenter.Y - h / 2);
        stage.Children.Add(badge);
    }

    private void AddHubLabel(Canvas stage, TopologyPoint center)
    {
        var stack = new StackPanel
        {
            Width = DevicesTopologyPlanner.HubLabelWidth,
            Spacing = 1,
        };
        stack.Children.Add(new TextBlock
        {
            Text = "本机",
            FontSize = FontTiny,
            Foreground = DFTheme.Brush("DFSecondaryTextBrush"),
            HorizontalAlignment = HorizontalAlignment.Right,
        });
        stack.Children.Add(new TextBlock
        {
            Text = _state.LocalDeviceName,
            FontSize = FontDetail,
            FontWeight = FontWeights.SemiBold,
            Foreground = DFTheme.Brush("DFPrimaryTextBrush"),
            HorizontalAlignment = HorizontalAlignment.Right,
            MaxLines = 1,
            TextTrimming = TextTrimming.CharacterEllipsis,
        });
        stack.Measure(new Size(double.PositiveInfinity, double.PositiveInfinity));
        Canvas.SetLeft(stack, center.X - DevicesTopologyPlanner.HubLabelWidth);
        Canvas.SetTop(stack, center.Y - stack.DesiredSize.Height / 2);
        stage.Children.Add(stack);
    }

    private static Button NodeButton(UIElement content, string name, Action select)
    {
        var button = new Button
        {
            Content = content,
            Background = new SolidColorBrush(Colors.Transparent),
            Padding = new Thickness(0), BorderThickness = new Thickness(0),
            CornerRadius = new CornerRadius(12),
        };
        AutomationProperties.SetName(button, name);
        ToolTipService.SetToolTip(button, name);
        button.Click += (_, _) => select();
        return button;
    }

    private void AddHub(Canvas stage, TopologyPoint center)
    {
        var size = 96.0;
        var host = new Grid
        {
            Width = size,
            Height = size,
            Background = new SolidColorBrush(Colors.Transparent),
        };
        host.Children.Add(DFDeviceIcons.Create(_state.LocalDeviceName, DevicesTopologyPlanner.HubSize, preferWindows: true));
        var button = NodeButton(host, _state.LocalDeviceName + " · 本机", () =>
        {
            _selectPeer = false;
            _selectedPeerKey = null;
            Rebuild();
        });
        Canvas.SetLeft(button, center.X - size / 2);
        Canvas.SetTop(button, center.Y - size / 2);
        stage.Children.Add(button);
    }

    private void AddPeerNode(Canvas stage, PeerStateInfo peer, TopologyNode node, bool selected)
    {
        var tile = selected ? DevicesTopologyPlanner.SelectedTileSize : DevicesTopologyPlanner.TileSize;
        var name = new TextBlock
        {
            Text = peer.DisplayName,
            FontSize = FontCaption,
            FontWeight = FontWeights.SemiBold,
            Foreground = peer.Connected ? DFTheme.Brush("DFPrimaryTextBrush") : DFTheme.Brush("DFSecondaryTextBrush"),
            HorizontalAlignment = HorizontalAlignment.Center,
            TextTrimming = TextTrimming.CharacterEllipsis,
            MaxLines = 1,
            MaxWidth = DevicesTopologyPlanner.NodeWidth,
        };

        var tileGrid = new Grid
        {
            Width = tile + 6,
            Height = tile + 6,
            HorizontalAlignment = HorizontalAlignment.Center,
        };
        tileGrid.Children.Add(DFDeviceIcons.Create(
            peer.DisplayName,
            tile,
            statusDotBrush: peer.Connected ? DFTheme.Brush("DFSuccessBrush") : null));

        var stack = new StackPanel
        {
            Width = DevicesTopologyPlanner.NodeWidth,
            Spacing = 6,
            Background = new SolidColorBrush(Colors.Transparent),
        };
        if (node.LabelAbove) stack.Children.Add(name);
        stack.Children.Add(tileGrid);
        if (!node.LabelAbove) stack.Children.Add(name);

        var button = NodeButton(stack, peer.DisplayName + " · " + BadgeFor(peer), () => SelectPeer(peer));
        const double nameHeight = 18;
        var topOffset = (tile + 6) / 2 + (node.LabelAbove ? nameHeight + 6 : 0);
        Canvas.SetLeft(button, node.Center.X - DevicesTopologyPlanner.NodeWidth / 2);
        Canvas.SetTop(button, node.Center.Y - topOffset);
        stage.Children.Add(button);
    }

    private void AddAddNode(Canvas stage, TopologyPoint center)
    {
        var stack = new StackPanel
        {
            Width = DevicesTopologyPlanner.NodeWidth,
            Spacing = 7,
            Background = new SolidColorBrush(Colors.Transparent),
        };
        var host = new Grid
        {
            Width = DevicesTopologyPlanner.TileSize,
            Height = DevicesTopologyPlanner.TileSize,
            HorizontalAlignment = HorizontalAlignment.Center,
        };
        host.Children.Add(new Border
        {
            Width = DevicesTopologyPlanner.TileSize,
            Height = DevicesTopologyPlanner.TileSize,
            CornerRadius = new CornerRadius(12),
            Background = DFTheme.Brush("DFCardBackgroundBrush"),
            BorderBrush = DFTheme.Brush("DFDashedBorderBrush"),
            BorderThickness = new Thickness(1),
        });
        host.Children.Add(DFIcons.Make(DFIconKind.Plus, 20, DFTheme.Brush("DFAccentBrush"), 1.8));
        stack.Children.Add(host);
        stack.Children.Add(new TextBlock
        {
            Text = "添加电脑",
            FontSize = FontCaption,
            FontWeight = FontWeights.SemiBold,
            Foreground = DFTheme.Brush("DFPrimaryTextBrush"),
            HorizontalAlignment = HorizontalAlignment.Center,
        });
        var button = NodeButton(stack, "添加电脑", _shell.OpenPairDialog);
        Canvas.SetLeft(button, center.X - DevicesTopologyPlanner.NodeWidth / 2);
        Canvas.SetTop(button, center.Y - (DevicesTopologyPlanner.TileSize + 6) / 2 - 4);
        stage.Children.Add(button);
    }

    private bool CanSwitchTo(PeerStateInfo peer)
    {
        if (peer.IsPrimary) return true;
        if (!_state.RemoteViewOpen && !_state.Controlling && !_state.ControlledByMac &&
            _state.Transfer.Phase is not ("preparing" or "waitingForPeer" or "sending" or "receiving" or "offered"))
            return true;
        _shell.ShowToast("请先关闭远程窗口、结束键鼠控制并完成文件传输，再切换设备。");
        return false;
    }

    private void SelectPeer(PeerStateInfo peer)
    {
        if (!CanSwitchTo(peer)) return;
        _selectPeer = true;
        _selectedPeerKey = peer.DeviceKey;
        _draftForPeerKey = peer.DeviceKey;
        _hostDraft = peer.Host;
        _portDraft = peer.MainPort > 0 ? peer.MainPort.ToString() : "";
        if (!peer.IsPrimary && !string.IsNullOrEmpty(peer.DeviceKey))
        {
            _shell.Engine.SelectPeer(peer.DeviceKey);
        }
        var ids = AllPeers().Select(p => p.DeviceKey).ToList();
        var page = DevicesTopologyPlanner.PageIndex(peer.DeviceKey, ids);
        if (page is { } target) _topologyPage = target;
        Rebuild();
    }

    // =========================================================================
    // MARK: - Inspector (macOS inspector / peerInspector / localInspector)
    // =========================================================================

    private Border BuildInspectorCard()
    {
        var card = new Border
        {
            Background = DFTheme.Brush("DFCardBackgroundBrush"),
            BorderBrush = DFTheme.Brush("DFBorderBrush"),
            BorderThickness = new Thickness(1),
            CornerRadius = new CornerRadius(16),
            Padding = new Thickness(16),
        };

        var outer = new Grid();
        outer.RowDefinitions.Add(new RowDefinition { Height = new GridLength(1, GridUnitType.Star) });
        outer.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });

        var topStack = new StackPanel { Spacing = 0 };
        var actions = new StackPanel { Spacing = 8, Margin = new Thickness(0, 12, 0, 0) };

        var selectedPeer = SelectedPeer();
        if (selectedPeer is not null)
        {
            BuildPeerInspector(selectedPeer, topStack, actions);
        }
        else
        {
            BuildLocalInspector(topStack);
        }

        Grid.SetRow(topStack, 0);
        Grid.SetRow(actions, 1);
        outer.Children.Add(topStack);
        outer.Children.Add(actions);

        card.Child = outer;
        return card;
    }

    private void BuildPeerInspector(PeerStateInfo peer, StackPanel topStack, StackPanel actions)
    {
        topStack.Children.Add(DFDeviceIcons.Create(peer.DisplayName, 104));
        topStack.Children.Add(new TextBlock
        {
            Text = peer.DisplayName,
            FontSize = FontTitle,
            FontWeight = FontWeights.SemiBold,
            Foreground = DFTheme.Brush("DFPrimaryTextBrush"),
            HorizontalAlignment = HorizontalAlignment.Center,
            TextAlignment = TextAlignment.Center,
            TextWrapping = TextWrapping.Wrap,
            MaxLines = 2,
            Margin = new Thickness(0, 8, 0, 0),
        });
        bool pending = peer.Connecting || peer.WaitingForConnection;
        var status = peer.Connected ? "已连接" : pending ? BadgeFor(peer) ?? "连接中" : "已配对 · 未连接";
        var tint = peer.Connected ? "DFSuccessBrush" : pending ? "DFAccentBrush" : "DFSecondaryTextBrush";
        var fill = peer.Connected ? "DFSuccessSoftBrush" : pending ? "DFAccentSoftBrush" : "DFSubtleSurfaceBrush";
        var pill = DFTheme.MakeStatusPill(status, tint, fill, tint);
        pill.HorizontalAlignment = HorizontalAlignment.Center;
        pill.Margin = new Thickness(0, 4, 0, 0);
        topStack.Children.Add(pill);
        topStack.Children.Add(Divider(new Thickness(0, 12, 0, 12)));

        if (!peer.Connected)
        {
            bool hasAddress = !string.IsNullOrWhiteSpace(_hostDraft) && ushort.TryParse(_portDraft, out var port) && port > 0;
            topStack.Children.Add(new TextBlock
            {
                Text = peer.Connecting ? "正在连接对方，请稍候。" :
                    peer.WaitingForConnection ? "请在对方的设备页选中这台电脑，发起连接。" :
                    hasAddress ? "请确认对方已打开 DeskFuse。地址有变时，可在下方「链路」中更改地址。" :
                    "请输入对方的地址和端口，或等待对方发起连接。",
                FontSize = FontDetail,
                Foreground = DFTheme.Brush("DFSecondaryTextBrush"),
                TextWrapping = TextWrapping.Wrap,
            });
            if (!peer.Connecting)
            {
                actions.Children.Add(hasAddress
                    ? ActionButton("重新连接", primary: true, () => ConnectWithDraft(peer))
                    : ActionButton("输入地址连接…", primary: true, () => EditAddress(peer)));
            }
            if (!pending)
            {
                actions.Children.Add(ActionButton("等待对方连接", primary: false, () =>
                {
                    _shell.Engine.WaitForPeerConnection(peer.DeviceKey);
                    _shell.ShowToast("已开启主会话等待端口");
                    _shell.RefreshNow();
                }));
            }
            return;
        }

        var rtt = RttFor(peer);
        topStack.Children.Add(new TextBlock
        {
            Text = "延迟",
            FontSize = FontCaption,
            Foreground = DFTheme.Brush("DFSecondaryTextBrush"),
        });

        var metricGrid = new Grid { Margin = new Thickness(0, 2, 0, 0) };
        metricGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        metricGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });

        var rttRow = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 4, VerticalAlignment = VerticalAlignment.Bottom };
        rttRow.Children.Add(new TextBlock
        {
            Text = rtt is { } value ? (value == 0 ? "<1" : value.ToString()) : "—",
            FontSize = rtt is null ? FontMetricSmall : FontHeroMetric,
            FontWeight = FontWeights.SemiBold,
            FontFamily = new FontFamily("Cascadia Mono, Consolas, Segoe UI"),
            Foreground = DFTheme.Brush(LinkLatency.TintBrushKey(LinkLatency.Level(rtt))),
        });
        if (rtt is not null)
        {
            rttRow.Children.Add(new TextBlock
            {
                Text = "ms",
                FontSize = 14,
                Foreground = DFTheme.Brush("DFSecondaryTextBrush"),
                VerticalAlignment = VerticalAlignment.Bottom,
                Margin = new Thickness(0, 0, 0, 5),
            });
        }
        Grid.SetColumn(rttRow, 0);
        metricGrid.Children.Add(rttRow);

        var bars = DFDeviceIcons.CreateLatencyBars(rtt, peer.Connected, 1.6);
        bars.Margin = new Thickness(0, 0, 0, 5);
        Grid.SetColumn(bars, 1);
        metricGrid.Children.Add(bars);
        topStack.Children.Add(metricGrid);

        topStack.Children.Add(new TextBlock
        {
            Text = MediumFor(peer).Label(),
            FontSize = FontDetail,
            Foreground = DFTheme.Brush("DFSecondaryTextBrush"),
            TextWrapping = TextWrapping.Wrap,
            Margin = new Thickness(0, 6, 0, 0),
        });

        var remote = ActionButton("远程控制", primary: false,
            () => _shell.Navigate(NavPage.RemoteControl), DFIconKind.Monitor);
        remote.IsEnabled = peer.IsPrimary && _state.RemoteViewAvailable;
        actions.Children.Add(remote);

        actions.Children.Add(ActionButton("断开连接", primary: false, () =>
        {
            _shell.Engine.DisconnectPeer(peer.DeviceKey);
            _shell.ShowToast($"已断开与 {peer.DisplayName} 的连接");
            _shell.RefreshNow();
        }));
    }

    private void BuildLocalInspector(StackPanel topStack)
    {
        topStack.Children.Add(DFDeviceIcons.Create(_state.LocalDeviceName, 104, preferWindows: true));
        topStack.Children.Add(new TextBlock
        {
            Text = _state.LocalDeviceName,
            FontSize = FontTitle,
            FontWeight = FontWeights.SemiBold,
            Foreground = DFTheme.Brush("DFPrimaryTextBrush"),
            HorizontalAlignment = HorizontalAlignment.Center,
            TextAlignment = TextAlignment.Center,
            TextWrapping = TextWrapping.Wrap,
            MaxLines = 2,
            Margin = new Thickness(0, 8, 0, 0),
        });
        topStack.Children.Add(new TextBlock
        {
            Text = "本机 · Windows x64",
            FontSize = FontCaption,
            FontWeight = FontWeights.Medium,
            Foreground = DFTheme.Brush("DFSuccessBrush"),
            HorizontalAlignment = HorizontalAlignment.Center,
            Margin = new Thickness(0, 2, 0, 0),
        });
        topStack.Children.Add(Divider(new Thickness(0, 12, 0, 12)));

        var (headline, detail) = LocalInputSummary();
        topStack.Children.Add(InspectorSection("键鼠协同", headline, detail));
        topStack.Children.Add(Divider(new Thickness(0, 12, 0, 12)));
        topStack.Children.Add(InspectorSection("局域网发现", DiscoveryHeadline(), "在「添加电脑」中查找附近设备"));
    }

    private UIElement InspectorSection(string caption, string headline, string detail)
    {
        var stack = new StackPanel { Spacing = 2 };
        stack.Children.Add(new TextBlock
        {
            Text = caption,
            FontSize = FontCaption,
            Foreground = DFTheme.Brush("DFSecondaryTextBrush"),
        });
        stack.Children.Add(new TextBlock
        {
            Text = headline,
            FontSize = FontBody,
            FontWeight = FontWeights.Medium,
            Foreground = DFTheme.Brush("DFPrimaryTextBrush"),
            MaxLines = 1,
            TextTrimming = TextTrimming.CharacterEllipsis,
        });
        stack.Children.Add(new TextBlock
        {
            Text = detail,
            FontSize = FontCaption,
            Foreground = DFTheme.Brush("DFSecondaryTextBrush"),
            TextWrapping = TextWrapping.Wrap,
        });
        return stack;
    }

    private static Border Divider(Thickness margin) => new()
    {
        Height = 1,
        Background = DFTheme.Brush("DFDividerBrush"),
        Margin = margin,
    };

    private Button ActionButton(string text, bool primary, Action onClick, DFIconKind? icon = null)
    {
        var button = new Button
        {
            Style = DFTheme.Style(primary ? "DFPrimaryCtaButton" : "DFGlassPillButton"),
            HorizontalAlignment = HorizontalAlignment.Stretch,
            Height = 28,
            MinHeight = 28,
            FontSize = 12,
            Padding = new Thickness(12, 0, 12, 0),
        };
        if (icon is { } kind)
        {
            var row = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 6, VerticalAlignment = VerticalAlignment.Center };
            row.Children.Add(DFIcons.Make(
                kind,
                13.5,
                DFTheme.Brush(primary ? "DFPrimaryCtaFgBrush" : "DFPrimaryTextBrush")));
            row.Children.Add(new TextBlock { Text = text, FontSize = 12, FontWeight = FontWeights.Medium });
            button.Content = row;
        }
        else
        {
            button.Content = text;
        }
        button.Click += (_, _) => onClick();
        return button;
    }

    private (string Headline, string Detail) LocalInputSummary()
    {
        var peer = _state.DisplayPeerName;
        if (_state.FreeHandoff)
        {
            if (_state.InputEmergencyPaused || _state.InputRoleState == "controlledPaused")
                return ("键鼠已暂停", "可在键鼠共享页恢复。");
            if (_state.Controlling) return ("正在发送键鼠", $"正在操作「{peer}」。");
            if (_state.ControlledByMac) return ("正在接收键鼠", $"正在使用「{_state.InputControllerName}」的键鼠。");
            return ("键鼠在本机", "在键鼠共享页排列屏幕，沿相接的边缘跨屏。");
        }
        return _state.InputRoleState switch
        {
            "activeController" => ($"控制 {peer}", "当前正将本机键鼠输入发送至对端设备。"),
            "controlled" => ($"接收 {peer}", "当前正接收来自远端设备的键鼠控制。"),
            "controlledPaused" => ("键鼠在本机", "暂不接受远端设备的键鼠控制。"),
            "controllerSuspended" => ("键鼠在本机", "其他设备已接管当前主控。"),
            _ => ("键鼠在本机", _state.ScreenCrossingEnabled
                ? "光标移出屏幕边缘时自动切换设备。"
                : "配对并排列屏幕位置后即可跨屏控制。"),
        };
    }

    private string DiscoveryHeadline()
    {
        if (_state.DiscoveryReady) return "正在监听局域网";
        if (_state.Phase is "pairing" or "connecting") return "正在扫描…";
        return "未开启";
    }

    // =========================================================================
    // MARK: - Bottom strip (local cards or peer detail)
    // =========================================================================

    private UIElement BuildBottomSection()
    {
        var peer = SelectedPeer();
        return peer is null ? BuildLocalBento() : BuildPeerDetail(peer);
    }

    private UIElement BuildLocalBento()
    {
        var grid = new Grid { ColumnSpacing = 12 };
        for (var i = 0; i < 3; i++)
            grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });

        var peers = AllPeers();
        var online = peers.Count(p => p.Connected);

        // Card 1: paired devices
        var paired = new StackPanel { Spacing = 8 };
        paired.Children.Add(CardHeader(DFIconKind.Laptop, "已配对设备"));
        var metric = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 4, VerticalAlignment = VerticalAlignment.Bottom };
        metric.Children.Add(new TextBlock
        {
            Text = online.ToString(),
            FontSize = 24,
            FontWeight = FontWeights.SemiBold,
            FontFamily = new FontFamily("Cascadia Mono, Consolas, Segoe UI"),
            Foreground = DFTheme.Brush("DFPrimaryTextBrush"),
        });
        metric.Children.Add(new TextBlock
        {
            Text = $"/ {peers.Count} 台在线",
            FontSize = FontCaption,
            Foreground = DFTheme.Brush("DFSecondaryTextBrush"),
            VerticalAlignment = VerticalAlignment.Bottom,
            Margin = new Thickness(0, 0, 0, 3),
        });
        paired.Children.Add(metric);

        if (peers.Count == 0)
        {
            var addSmall = new Button
            {
                Style = DFTheme.Style("DFGlassPillButton"),
                Content = "添加电脑",
                Height = 28,
                MinHeight = 28,
                FontSize = 12,
                Padding = new Thickness(12, 0, 12, 0),
                HorizontalAlignment = HorizontalAlignment.Left,
            };
            addSmall.Click += (_, _) => _shell.OpenPairDialog();
            paired.Children.Add(addSmall);
        }
        else
        {
            var list = new StackPanel { Spacing = 4 };
            foreach (var peer in peers)
            {
                var peerCopy = peer;
                var row = new Grid { ColumnSpacing = 6, VerticalAlignment = VerticalAlignment.Center };
                row.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
                row.ColumnDefinitions.Add(new ColumnDefinition());
                row.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
                row.Children.Add(new Ellipse
                {
                    Width = 6,
                    Height = 6,
                    Fill = peerCopy.Connected ? DFTheme.Brush("DFSuccessBrush") : DFTheme.Brush("DFTertiaryTextBrush"),
                    VerticalAlignment = VerticalAlignment.Center,
                });
                var peerLabel = new TextBlock
                {
                    Text = peerCopy.DisplayName,
                    FontSize = FontCaption,
                    Foreground = DFTheme.Brush("DFPrimaryTextBrush"),
                    MaxLines = 1,
                    TextTrimming = TextTrimming.CharacterEllipsis,
                    VerticalAlignment = VerticalAlignment.Center,
                };
                Grid.SetColumn(peerLabel, 1);
                row.Children.Add(peerLabel);
                var peerChevron = DFIcons.Make(DFIconKind.ChevronRight, 11, DFTheme.Brush("DFSecondaryTextBrush"));
                Grid.SetColumn(peerChevron, 2);
                row.Children.Add(peerChevron);
                var rowButton = new Button
                {
                    Content = row,
                    Background = new SolidColorBrush(Colors.Transparent),
                    BorderThickness = new Thickness(0),
                    Padding = new Thickness(0, 2, 0, 2),
                    HorizontalAlignment = HorizontalAlignment.Stretch,
                    HorizontalContentAlignment = HorizontalAlignment.Stretch,
                    MinHeight = 26,
                };
                rowButton.Click += (_, _) => SelectPeer(peerCopy);
                list.Children.Add(rowButton);
            }
            paired.Children.Add(new ScrollViewer
            {
                Content = list,
                VerticalScrollBarVisibility = ScrollBarVisibility.Auto,
                HorizontalScrollBarVisibility = ScrollBarVisibility.Disabled,
                MaxHeight = 84,
            });
            if (peers.Count > 3)
            {
                paired.Children.Add(new TextBlock
                {
                    Text = $"共 {peers.Count} 台 · 向下滚动查看全部",
                    FontSize = FontTiny,
                    Foreground = DFTheme.Brush("DFSecondaryTextBrush"),
                });
            }
        }
        var pairedCard = Card(paired);
        Grid.SetColumn(pairedCard, 0);
        grid.Children.Add(pairedCard);

        // Card 2: keyboard & mouse
        var (headline, detail) = LocalInputSummary();
        var input = new StackPanel { Spacing = 8 };
        input.Children.Add(CardHeader(DFIconKind.Keyboard, "键鼠协同"));
        input.Children.Add(new TextBlock
        {
            Text = headline,
            FontSize = FontTitle,
            FontWeight = FontWeights.SemiBold,
            Foreground = DFTheme.Brush("DFPrimaryTextBrush"),
            MaxLines = 1,
            TextTrimming = TextTrimming.CharacterEllipsis,
        });
        input.Children.Add(new TextBlock
        {
            Text = detail,
            FontSize = FontCaption,
            Foreground = DFTheme.Brush("DFSecondaryTextBrush"),
            TextWrapping = TextWrapping.Wrap,
        });
        var inputCard = Card(input);
        Grid.SetColumn(inputCard, 1);
        grid.Children.Add(inputCard);

        // Card 3: LAN discovery
        var lan = new StackPanel { Spacing = 8 };
        var lanHeader = new Grid();
        lanHeader.Children.Add(CardHeader(DFIconKind.Wifi, "局域网发现"));
        var rescan = GlassIconButton(DFIconKind.RefreshCw, 12, 26);
        rescan.HorizontalAlignment = HorizontalAlignment.Right;
        rescan.VerticalAlignment = VerticalAlignment.Center;
        ToolTipService.SetToolTip(rescan, "重新扫描局域网设备");
        rescan.Click += (_, _) => RefreshDevices();
        lanHeader.Children.Add(rescan);
        lan.Children.Add(lanHeader);
        lan.Children.Add(new TextBlock
        {
            Text = DiscoveryHeadline(),
            FontSize = FontTitle,
            FontWeight = FontWeights.SemiBold,
            Foreground = DFTheme.Brush("DFPrimaryTextBrush"),
            MaxLines = 1,
        });
        var chips = new StackPanel { Orientation = Orientation.Vertical, Spacing = 4, HorizontalAlignment = HorizontalAlignment.Left };
        var labels = _state.LocalAddresses
            .Select(a => a.Label)
            .Where(l => !string.IsNullOrWhiteSpace(l))
            .Distinct()
            .Take(2)
            .ToList();
        if (labels.Count == 0)
        {
            chips.Children.Add(new TextBlock
            {
                Text = "在「添加电脑」中查找附近设备",
                FontSize = FontCaption,
                Foreground = DFTheme.Brush("DFSecondaryTextBrush"),
                TextWrapping = TextWrapping.Wrap,
            });
        }
        else
        {
            foreach (var label in labels) chips.Children.Add(MicroBadge(label));
        }
        lan.Children.Add(chips);
        var lanCard = Card(lan);
        Grid.SetColumn(lanCard, 2);
        grid.Children.Add(lanCard);

        return grid;
    }

    private StackPanel CardHeader(DFIconKind icon, string title)
    {
        var row = new StackPanel
        {
            Orientation = Orientation.Horizontal,
            Spacing = 6,
            VerticalAlignment = VerticalAlignment.Center,
            Height = 26,
        };
        row.Children.Add(DFIcons.Make(icon, 13, DFTheme.Brush("DFSecondaryTextBrush")));
        row.Children.Add(new TextBlock
        {
            Text = title,
            FontSize = FontCaption,
            FontWeight = FontWeights.Medium,
            Foreground = DFTheme.Brush("DFSecondaryTextBrush"),
            VerticalAlignment = VerticalAlignment.Center,
        });
        return row;
    }

    private Border Card(UIElement child) => new()
    {
        Background = DFTheme.Brush("DFCardBackgroundBrush"),
        BorderBrush = DFTheme.Brush("DFBorderBrush"),
        BorderThickness = new Thickness(1),
        CornerRadius = new CornerRadius(16),
        Padding = new Thickness(12),
        MinHeight = 136,
        VerticalAlignment = VerticalAlignment.Stretch,
        Child = new Grid { Children = { child } },
    };

    private Border MicroBadge(string text, Brush? tint = null)
    {
        var fg = tint ?? DFTheme.Brush("DFSecondaryTextBrush");
        return new Border
        {
            Background = DFTheme.Brush("DFControlPillBgBrush"),
            BorderBrush = DFTheme.Brush("DFBorderBrush"),
            BorderThickness = new Thickness(0.75),
            CornerRadius = new CornerRadius(6),
            Padding = new Thickness(7, 2, 7, 2),
            VerticalAlignment = VerticalAlignment.Center,
            Child = new TextBlock
            {
                Text = text,
                FontSize = 10.5,
                FontWeight = FontWeights.Medium,
                Foreground = fg,
                MaxLines = 1,
                TextTrimming = TextTrimming.CharacterEllipsis,
            },
        };
    }

    private async System.Threading.Tasks.Task ExportLatencyAsync()
    {
        var minutes = _longTrend ? 5 : 1;
        var now = DateTimeOffset.Now;
        var text = new System.Text.StringBuilder();
        text.AppendLine($"DeskFuse · 连接延迟 · 最近 {minutes} 分钟").AppendLine(now.ToString("O"));
        text.AppendLine("按设备页顺序匿名编号，统计当前连接内的往返时间。对方数据需对方开启共享。");
        int index = 0;
        foreach (var peer in AllPeers())
        {
            text.AppendLine().AppendLine($"设备 {++index} · {(peer.Connected ? "在线" : "离线")}");
            var summary = _longTrend ? peer.LongTrend : peer.ShortTrend;
            text.AppendLine(string.IsNullOrEmpty(summary) ? "本机 · 暂无样本" : summary);
            if (!summary.Contains("对方", StringComparison.Ordinal)) text.AppendLine("对方 · 暂无样本");
            if (_trendMarks.TryGetValue(peer.DeviceKey, out var mark) && (now - mark.At).TotalMinutes <= minutes)
                text.AppendLine($"标记卡顿 {mark.At:O} · 本机 {(mark.Rtt >= 0 ? mark.Rtt + " ms" : "暂无样本")}");
        }
        try
        {
            var path = await _shell.PickSaveFileAsync("DeskFuse-连接延迟.txt");
            if (string.IsNullOrWhiteSpace(path)) return;
            await System.IO.File.WriteAllTextAsync(path, text.ToString(), System.Text.Encoding.UTF8);
            _shell.ShowToast("已保存匿名摘要");
        }
        catch (Exception) { _shell.ShowToast("保存失败，请检查文件夹权限"); }
    }

    private UIElement BuildPeerDetail(PeerStateInfo peer)
    {
        var grid = new Grid { ColumnSpacing = 12 };
        grid.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        grid.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1.65, GridUnitType.Star) });
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1.0, GridUnitType.Star) });

        var routeCard = BuildRouteCard(peer);
        Grid.SetColumn(routeCard, 0);
        grid.Children.Add(routeCard);

        var sideCard = BuildPeerSideCard(peer);
        Grid.SetColumn(sideCard, 1);
        grid.Children.Add(sideCard);
        grid.SizeChanged += (_, e) =>
        {
            bool stacked = e.NewSize.Width < 684;
            grid.RowSpacing = stacked ? 12 : 0;
            Grid.SetColumnSpan(routeCard, stacked ? 2 : 1);
            Grid.SetColumnSpan(sideCard, stacked ? 2 : 1);
            Grid.SetColumn(sideCard, stacked ? 0 : 1);
            Grid.SetRow(sideCard, stacked ? 1 : 0);
        };

        return grid;
    }

    private Border BuildRouteCard(PeerStateInfo peer)
    {
        var medium = MediumFor(peer);
        var rtt = RttFor(peer);
        var stack = new StackPanel { Spacing = 12 };

        var header = new Grid();
        var headerLeft = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 6, VerticalAlignment = VerticalAlignment.Center };
        headerLeft.Children.Add(DFIcons.Make(DFIconKind.ArrowUpDown, 12, DFTheme.Brush("DFSecondaryTextBrush")));
        headerLeft.Children.Add(new TextBlock
        {
            Text = "链路",
            FontSize = FontSection,
            FontWeight = FontWeights.SemiBold,
            Foreground = DFTheme.Brush("DFSecondaryTextBrush"),
            VerticalAlignment = VerticalAlignment.Center,
        });
        if (peer.Connected)
        {
            headerLeft.Children.Add(MicroBadge("1 条可达", DFTheme.Brush("DFSuccessBrush")));
        }
        header.Children.Add(headerLeft);

        var refresh = GlassIconButton(DFIconKind.RefreshCw, 13, 28);
        refresh.HorizontalAlignment = HorizontalAlignment.Right;
        refresh.VerticalAlignment = VerticalAlignment.Center;
        ToolTipService.SetToolTip(refresh, "刷新链路");
        refresh.Click += (_, _) => RefreshDevices();
        header.Children.Add(refresh);
        stack.Children.Add(header);

        var rows = new StackPanel { Spacing = 6 };
        if (peer.Connected)
        {
            rows.Children.Add(RouteRow(new RouteRowItem
            {
                Title = medium.Label(),
                Subtitle = string.IsNullOrWhiteSpace(peer.Host) ? "局域网直连" : peer.Host,
                Active = true,
                Badge = "当前",
                Rtt = rtt,
                Medium = medium,
            }));
        }

        foreach (var address in _state.LocalAddresses)
        {
            if (peer.Connected && !string.IsNullOrWhiteSpace(peer.Host) && SameSubnet24(peer.Host, address.Address))
                continue;
            rows.Children.Add(RouteRow(new RouteRowItem
            {
                Title = string.IsNullOrWhiteSpace(address.Label) ? "局域网" : address.Label,
                Subtitle = address.Address,
                Badge = "本机 IPv4",
                Medium = DeviceLinkMediumExtensions.Classify(address.Label),
            }));
        }

        if (rows.Children.Count == 0)
        {
            rows.Children.Add(new TextBlock
            {
                Text = "暂未发现连接地址",
                FontSize = FontDetail,
                Foreground = DFTheme.Brush("DFSecondaryTextBrush"),
                Margin = new Thickness(0, 4, 0, 4),
            });
        }
        stack.Children.Add(rows);

        stack.Children.Add(BuildManualAddressSection(peer));
        if (peer.Connected)
        {
            stack.Children.Add(Divider(new Thickness(0)));
            stack.Children.Add(BuildTrendSection(peer));
        }

        return new Border
        {
            Background = DFTheme.Brush("DFCardBackgroundBrush"),
            BorderBrush = DFTheme.Brush("DFBorderBrush"),
            BorderThickness = new Thickness(1),
            CornerRadius = new CornerRadius(18),
            Padding = new Thickness(14),
            VerticalAlignment = VerticalAlignment.Stretch,
            Child = stack,
        };
    }

    private sealed class RouteRowItem
    {
        public string Title { get; init; } = "";
        public string Subtitle { get; init; } = "";
        public string? Badge { get; init; }
        public bool Active { get; init; }
        public long? Rtt { get; init; }
        public DeviceLinkMedium Medium { get; init; } = DeviceLinkMedium.Offline;
    }

    private UIElement RouteRow(RouteRowItem item)
    {
        // macOS route rows keep the glyph neutral; only the latency read-out and bars carry
        // the green/yellow/red quality colour.
        var tint = DFTheme.Brush("DFSecondaryTextBrush");
        var iconBox = new Border
        {
            Width = 28,
            Height = 28,
            CornerRadius = new CornerRadius(8),
            Background = WithOpacity(tint, DFTheme.IsDark ? 0.22 : 0.14),
            Child = DFIcons.Make(item.Medium.Icon(), 14, tint),
        };

        var textStack = new StackPanel { Spacing = 1, VerticalAlignment = VerticalAlignment.Center };
        var titleRow = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 6, VerticalAlignment = VerticalAlignment.Center };
        titleRow.Children.Add(new TextBlock
        {
            Text = item.Title,
            FontSize = FontBody,
            Foreground = DFTheme.Brush("DFPrimaryTextBrush"),
            MaxLines = 1,
            TextTrimming = TextTrimming.CharacterEllipsis,
            VerticalAlignment = VerticalAlignment.Center,
        });
        if (!string.IsNullOrEmpty(item.Badge))
        {
            titleRow.Children.Add(MicroBadge(
                item.Badge,
                item.Active ? DFTheme.Brush("DFAccentBrush") : DFTheme.Brush("DFSecondaryTextBrush")));
        }
        textStack.Children.Add(titleRow);
        if (!string.IsNullOrWhiteSpace(item.Subtitle))
        {
            textStack.Children.Add(new TextBlock
            {
                Text = item.Subtitle,
                FontSize = FontCaption,
                FontFamily = new FontFamily("Cascadia Mono, Consolas, Segoe UI"),
                Foreground = DFTheme.Brush("DFSecondaryTextBrush"),
                MaxLines = 1,
                TextTrimming = TextTrimming.CharacterEllipsis,
            });
        }

        var right = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8, VerticalAlignment = VerticalAlignment.Center };
        if (item.Rtt is { } value)
        {
            right.Children.Add(new TextBlock
            {
                Text = value == 0 ? "<1 ms" : $"{value} ms",
                FontSize = FontDetail,
                FontFamily = new FontFamily("Cascadia Mono, Consolas, Segoe UI"),
                Foreground = DFTheme.Brush(LinkLatency.TintBrushKey(LinkLatency.Level(value))),
                VerticalAlignment = VerticalAlignment.Center,
                MinWidth = 44,
                TextAlignment = TextAlignment.Right,
            });
        }
        right.Children.Add(DFDeviceIcons.CreateLatencyBars(item.Rtt, item.Active, 1.0));

        var content = new Grid { ColumnSpacing = 8 };
        content.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        content.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        content.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        Grid.SetColumn(iconBox, 0);
        Grid.SetColumn(textStack, 1);
        Grid.SetColumn(right, 2);
        content.Children.Add(iconBox);
        content.Children.Add(textStack);
        content.Children.Add(right);

        return new Border
        {
            Background = item.Active ? DFTheme.Brush("DFSelectionWashBrush") : new SolidColorBrush(Colors.Transparent),
            BorderBrush = item.Active ? WithOpacity(DFTheme.Brush("DFAccentBrush"), 0.24) : new SolidColorBrush(Colors.Transparent),
            BorderThickness = new Thickness(0.75),
            CornerRadius = new CornerRadius(9),
            Padding = new Thickness(8, 6, 8, 6),
            Child = content,
        };
    }

    private UIElement BuildManualAddressSection(PeerStateInfo peer)
    {
        var edit = ActionButton("更改地址…", false, () => EditAddress(peer), DFIconKind.Link);
        edit.HorizontalAlignment = HorizontalAlignment.Left;
        return edit;
    }

    // The inspector updates on every RTT change. Keep the editor outside that visual tree.
    private async void EditAddress(PeerStateInfo peer)
    {
        if (_addressDialogOpen || XamlRoot is null) return;
        var host = new TextBox { Header = "对端 IPv4 或主机名", PlaceholderText = "例如 192.168.1.42", Text = _hostDraft };
        var port = new TextBox { Header = "端口", PlaceholderText = "1–65535", Text = _portDraft };
        var fields = new StackPanel { Spacing = 12 };
        fields.Children.Add(host);
        fields.Children.Add(port);
        var dialog = new ContentDialog
        {
            XamlRoot = XamlRoot, RequestedTheme = ActualTheme,
            Title = $"连接「{peer.DisplayName}」", Content = fields,
            PrimaryButtonText = "连接", CloseButtonText = "取消", DefaultButton = ContentDialogButton.Primary,
        };
        void Validate() => dialog.IsPrimaryButtonEnabled = !string.IsNullOrWhiteSpace(host.Text)
            && ushort.TryParse(port.Text.Trim(), out var number) && number > 0;
        host.TextChanged += (_, _) => Validate();
        port.TextChanged += (_, _) => Validate();
        Validate();
        _addressDialogOpen = true;
        try
        {
            if (await dialog.ShowAsync() != ContentDialogResult.Primary) return;
        }
        catch (System.Runtime.InteropServices.COMException)
        {
            _shell.ShowToast("请先关闭其他对话框。");
            return;
        }
        finally { _addressDialogOpen = false; }
        if (SelectedPeer()?.DeviceKey != peer.DeviceKey) return;
        _hostDraft = host.Text.Trim();
        _portDraft = port.Text.Trim();
        ConnectWithDraft(peer);
    }

    private static TextBlock DetailNote(string text, bool inline = false, bool warning = false) => new()
    {
        Text = text, FontSize = FontDetail, TextWrapping = TextWrapping.Wrap,
        Foreground = DFTheme.Brush(warning ? "DFWarningBrush" : "DFSecondaryTextBrush"),
        Margin = inline ? new Thickness(30, 0, 6, 8) : new Thickness(0),
        Visibility = string.IsNullOrWhiteSpace(text) ? Visibility.Collapsed : Visibility.Visible,
    };

    private static Button DetailRow(FrameworkElement icon, string title, string value,
        bool enabled = true, bool expanded = false)
    {
        var grid = new Grid { ColumnSpacing = 8, VerticalAlignment = VerticalAlignment.Center };
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        icon.VerticalAlignment = VerticalAlignment.Center;
        grid.Children.Add(icon);
        var label = new TextBlock
        {
            Text = title, FontSize = FontBody, FontWeight = FontWeights.Medium,
            VerticalAlignment = VerticalAlignment.Center, Foreground = DFTheme.Brush("DFPrimaryTextBrush"),
        };
        Grid.SetColumn(label, 1);
        grid.Children.Add(label);
        var summary = new TextBlock
        {
            Text = value, FontSize = FontDetail, VerticalAlignment = VerticalAlignment.Center,
            TextAlignment = TextAlignment.Right, TextTrimming = TextTrimming.CharacterEllipsis,
            Foreground = DFTheme.Brush("DFSecondaryTextBrush"),
        };
        Grid.SetColumn(summary, 2);
        grid.Children.Add(summary);
        var chevron = new FontIcon
        {
            Glyph = expanded ? "\uE70D" : "\uE76C", FontSize = FontCaption,
            Foreground = DFTheme.Brush("DFSecondaryTextBrush"), Visibility = enabled ? Visibility.Visible : Visibility.Collapsed,
        };
        Grid.SetColumn(chevron, 3);
        grid.Children.Add(chevron);
        var button = new Button
        {
            Style = DFTheme.Style("DFNavItemButton"), Content = grid,
            Height = double.NaN, MinHeight = 40, Padding = new Thickness(6, 4, 6, 4),
            IsEnabled = enabled, Opacity = enabled ? 1 : 0.7,
        };
        AutomationProperties.SetName(button, $"{title}，{value}");
        return button;
    }

    private UIElement BuildTrendSection(PeerStateInfo peer)
    {
        var section = new StackPanel { Spacing = 8 };
        var expanded = _trendPeerKey == peer.DeviceKey;
        var toggle = DetailRow(DFIcons.Make(DFIconKind.Zap, 15, DFTheme.Brush("DFSecondaryTextBrush")),
            "连接延迟", _longTrend ? "最近 5 分钟" : "最近 1 分钟", expanded: expanded);
        toggle.Click += (_, _) =>
        {
            if (SelectedPeer()?.DeviceKey != peer.DeviceKey) return;
            _trendPeerKey = expanded ? null : peer.DeviceKey;
            Rebuild();
        };
        section.Children.Add(toggle);
        if (!expanded) return section;

        section.Children.Add(DetailNote(_longTrend ? peer.LongTrend : peer.ShortTrend));
        var diagnostics = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 6 };
        diagnostics.Children.Add(ActionButton(_longTrend ? "切到 1 分钟" : "切到 5 分钟",
            false, () => { _longTrend = !_longTrend; Rebuild(); }));
        diagnostics.Children.Add(ActionButton("标记卡顿", false, () =>
        {
            if (SelectedPeer() is not { Connected: true } current || current.DeviceKey != peer.DeviceKey) return;
            _trendMarks[current.DeviceKey] = (DateTimeOffset.Now, current.PingRttMs);
            _shell.ShowToast("已标记当前时刻和最近延迟");
        }));
        diagnostics.Children.Add(ActionButton("导出全部设备摘要", false, () => { _ = ExportLatencyAsync(); }));
        diagnostics.SizeChanged += (_, args) =>
            diagnostics.Orientation = args.NewSize.Width < 330 ? Orientation.Vertical : Orientation.Horizontal;
        section.Children.Add(diagnostics);
        var share = new CheckBox
        {
            IsChecked = peer.ShareTrend, IsEnabled = peer.TrendAvailable,
            Content = "共享本次连接的往返延迟（仅毫秒数）", FontSize = FontBody,
            Foreground = DFTheme.Brush("DFPrimaryTextBrush"),
        };
        share.Click += (_, _) =>
        {
            if (SelectedPeer() is { Connected: true, TrendAvailable: true } current && current.DeviceKey == peer.DeviceKey)
                _shell.Engine.SetShareTrend(current.DeviceKey, share.IsChecked == true);
        };
        section.Children.Add(share);
        return section;
    }

    private void CloseSettings()
    {
        if (_settingsFlyout is not { } open) return;
        _settingsFlyout = null;
        _audioDetail = null;
        open.View.Hide();
    }

    private void AttachSettings(Button row, PeerStateInfo peer, PeerSetting kind, Func<Flyout, UIElement> build)
    {
        if (!row.IsEnabled) return;
        var flyout = new Flyout();
        var host = new ScrollViewer
        {
            Width = 252, MaxHeight = 380, VerticalScrollBarVisibility = ScrollBarVisibility.Auto,
            HorizontalScrollMode = ScrollMode.Disabled, HorizontalScrollBarVisibility = ScrollBarVisibility.Disabled,
            HorizontalContentAlignment = HorizontalAlignment.Stretch,
        };
        flyout.Content = host;
        flyout.Opening += (_, _) =>
        {
            _settingsFlyout = (flyout, peer, kind, _state.ClipboardEnabled);
            host.RequestedTheme = row.ActualTheme;
            host.Content = build(flyout);
        };
        flyout.Closed += (_, _) =>
        {
            if (_settingsFlyout?.View != flyout) return;
            _settingsFlyout = null;
            _audioDetail = null;
            DispatcherQueue.TryEnqueue(() => { if (IsLoaded && _settingsFlyout is null) Rebuild(); });
        };
        row.Flyout = flyout;
    }

    private void ApplySetting(Flyout flyout, Action<PeerStateInfo> apply)
    {
        if (_settingsFlyout is not { } open || open.View != flyout ||
            SelectedPeer() is not { } current || current.DeviceKey != open.Peer.DeviceKey) return;
        flyout.Hide();
        apply(current);
        _shell.RefreshNow();
    }

    private static StackPanel ChoicePanel(string[] labels, int selected, Action<int> choose)
    {
        var panel = new StackPanel { Spacing = 6 };
        for (int i = 0; i < labels.Length; i++)
        {
            int index = i;
            var item = new RadioButton
            {
                Content = labels[i], IsChecked = i == selected, FontSize = FontBody,
                HorizontalAlignment = HorizontalAlignment.Stretch, MinHeight = 32,
                Foreground = DFTheme.Brush("DFPrimaryTextBrush"),
            };
            item.Click += (_, _) => choose(index);
            panel.Children.Add(item);
        }
        return panel;
    }

    private UIElement ClipboardSettings(Flyout flyout, PeerStateInfo peer, string[] labels, int selected)
    {
        var panel = ChoicePanel(labels, selected, index => ApplySetting(flyout, current =>
            _shell.Engine.SetClipboardDirection(current.DeviceKey, index is 0 or 1, index is 0 or 2)));
        panel.Children.Add(DetailNote("方向以本机为准。收藏列表仅在双向模式下同步。"));
        if (peer.IsPrimary && peer.DeviceKey == _state.ActivePeerKey)
        {
            var enabled = _state.ClipboardEnabled;
            panel.Children.Add(Divider(new Thickness(0, 6, 0, 6)));
            panel.Children.Add(ActionButton(enabled ? "查看剪贴板" : "恢复跨设备同步", false,
                () => ApplySetting(flyout, current =>
                {
                    if (!current.IsPrimary || _shell.CurrentState.ActivePeerKey != current.DeviceKey) return;
                    if (enabled) _shell.Navigate(NavPage.Clipboard);
                    else _shell.Engine.SetClipboardSync(true);
                })));
        }
        return panel;
    }

    // The engine also reports normal playback progress through this field. Keep unknown
    // messages visible on the card so a new error never disappears into the flyout.
    private static string AudioWarning(PeerStateInfo peer) => peer.SystemAudioStatus switch
    {
        "正在共享本机系统声音" or "正在接收对方的系统声音" or "正在启动音频设备…" or
        "等待对方选择播放本机声音" or "已订阅，等待对方分享并播放声音" => "",
        _ => peer.SystemAudioStatus,
    };

    private UIElement AudioSettings(Flyout flyout, PeerStateInfo peer)
    {
        var panel = ChoicePanel(new[] { "关闭", "发送本机系统声音", "播放对方系统声音" }, peer.SystemAudioMode,
            mode => ApplySetting(flyout, current =>
            {
                if (current.SystemAudioAvailable && current.SystemAudioMode != mode)
                    _shell.Engine.SetSystemAudio(current.DeviceKey, mode);
            }));
        panel.Children.Add(DetailNote("一台选择发送，另一台选择播放。发送会共享所有应用的声音，锁屏或断开连接后自动关闭。"));
        _audioDetail = DetailNote(peer.SystemAudioStatus, warning: !string.IsNullOrWhiteSpace(AudioWarning(peer)));
        panel.Children.Add(_audioDetail);
        if (peer.SystemAudioMode == 2)
        {
            var volume = new ComboBox
            {
                Header = "播放音量", ItemsSource = new[] { "静音", "25%", "50%", "75%", "100%" },
                SelectedIndex = peer.PlaybackVolume / 25, HorizontalAlignment = HorizontalAlignment.Stretch,
                FontSize = FontBody, Margin = new Thickness(0, 4, 0, 0),
            };
            volume.SelectionChanged += (_, _) =>
            {
                if (volume.SelectedIndex < 0 || volume.SelectedIndex == peer.PlaybackVolume / 25) return;
                ApplySetting(flyout, current =>
                {
                    if (current.SystemAudioAvailable && current.SystemAudioMode == 2)
                        _shell.Engine.SetPlaybackVolume(current.DeviceKey, volume.SelectedIndex * 25);
                });
            };
            panel.Children.Add(volume);
        }
        return panel;
    }

    private UIElement ScreenSettings(Flyout flyout, PeerStateInfo peer)
    {
        var panel = new StackPanel { Spacing = 8 };
        var link = new CheckBox
        {
            Content = "与此设备联动锁屏和唤醒", IsChecked = peer.ScreenLinkEnabled, FontSize = FontBody,
            Foreground = DFTheme.Brush("DFPrimaryTextBrush"),
        };
        link.Click += (_, _) => ApplySetting(flyout, current =>
        {
            if (current.ScreenLinkAvailable || current.ScreenLinkEnabled)
                _shell.Engine.SetScreenLink(current.DeviceKey, link.IsChecked == true);
        });
        panel.Children.Add(link);
        panel.Children.Add(DetailNote("仅本次运行有效。双方开启后，锁定本机会请求锁定对方。将指针移入对方屏幕或解锁本机时，会请求对方唤醒并由系统验证身份。"));
        if (peer.ScreenLinkEnabled)
        {
            var actions = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 6 };
            void Request(bool lockPeer) => ApplySetting(flyout, current =>
            {
                if (current.Connected && current.ScreenLinkEnabled && current.ScreenLinkAvailable)
                    _shell.Engine.RequestScreenAction(current.DeviceKey, lockPeer);
            });
            var requestLock = ActionButton("锁定对方", false, () => Request(true));
            var wake = ActionButton("唤醒验证", false, () => Request(false));
            requestLock.IsEnabled = wake.IsEnabled = peer.ScreenLinkAvailable;
            actions.Children.Add(requestLock);
            actions.Children.Add(wake);
            panel.Children.Add(actions);
            panel.Children.Add(new HyperlinkButton
            {
                Content = "设置 Windows Hello", NavigateUri = new Uri("ms-settings:signinoptions"),
                FontSize = FontBody, Padding = new Thickness(0, 4, 0, 4),
            });
        }
        return panel;
    }

    private Border BuildPeerSideCard(PeerStateInfo peer)
    {
        var outer = new Grid();
        outer.RowDefinitions.Add(new RowDefinition { Height = new GridLength(1, GridUnitType.Star) });
        outer.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });

        var sync = new StackPanel { Padding = new Thickness(8, 6, 8, 6) };
        var tint = DFTheme.Brush("DFSecondaryTextBrush");
        var directions = new[] { "双向", "仅发送", "仅接收", "关闭" };
        var direction = peer.ClipboardSend ? (peer.ClipboardReceive ? 0 : 1) : (peer.ClipboardReceive ? 2 : 3);
        var clipboard = DetailRow(DFIcons.Make(DFIconKind.Clipboard, 15, tint), "剪贴板同步",
            _state.ClipboardEnabled ? directions[direction] : "已暂停");
        AttachSettings(clipboard, peer, PeerSetting.Clipboard, flyout => ClipboardSettings(flyout, peer, directions, direction));
        sync.Children.Add(clipboard);

        sync.Children.Add(Divider(new Thickness(6, 0, 6, 0)));
        var unavailable = peer.Connected ? "不支持" : "连接后可用";
        var audioValue = peer.SystemAudioMode switch
        {
            1 => "发送",
            2 => peer.PlaybackVolume == 0 ? "播放 · 静音" : $"播放 · {peer.PlaybackVolume}%",
            _ => "关闭",
        };
        var audio = DetailRow(new FontIcon { Glyph = "\uE767", FontSize = 15, Foreground = tint }, "系统声音",
            peer.SystemAudioAvailable ? audioValue : unavailable, peer.SystemAudioAvailable);
        AttachSettings(audio, peer, PeerSetting.Audio, flyout => AudioSettings(flyout, peer));
        sync.Children.Add(audio);
        if (!string.IsNullOrWhiteSpace(AudioWarning(peer)))
            sync.Children.Add(DetailNote(peer.SystemAudioStatus, inline: true, warning: true));

        sync.Children.Add(Divider(new Thickness(6, 0, 6, 0)));
        var screen = DetailRow(DFIcons.Make(DFIconKind.Shield, 15, tint), "锁屏与唤醒",
            peer.ScreenLinkEnabled ? "已开启" : peer.ScreenLinkAvailable ? "关闭" : unavailable,
            peer.ScreenLinkAvailable || peer.ScreenLinkEnabled);
        AttachSettings(screen, peer, PeerSetting.Screen, flyout => ScreenSettings(flyout, peer));
        sync.Children.Add(screen);
        if (peer.ScreenLinkEnabled && !string.IsNullOrWhiteSpace(peer.ScreenLinkStatus))
            sync.Children.Add(DetailNote(peer.ScreenLinkStatus, inline: true));

        var footer = new Grid { ColumnSpacing = 8, Margin = new Thickness(14, 6, 8, 6) };
        footer.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        footer.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        footer.Children.Add(new TextBlock
        {
            Text = TrustProvenanceLabel(peer),
            FontSize = FontCaption,
            Foreground = DFTheme.Brush("DFSecondaryTextBrush"),
            VerticalAlignment = VerticalAlignment.Center,
            TextTrimming = TextTrimming.CharacterEllipsis,
            MaxLines = 1,
        });
        var unpair = new Button
        {
            Style = DFTheme.Style("DFDangerButton"),
            Content = "解除配对…",
            Height = 30,
            MinHeight = 30,
            FontSize = 12,
            Padding = new Thickness(10, 0, 10, 0),
            VerticalAlignment = VerticalAlignment.Center,
        };
        unpair.Click += (_, _) => ConfirmUnpair(peer);
        Grid.SetColumn(unpair, 1);
        footer.Children.Add(unpair);

        var footerHost = new StackPanel();
        footerHost.Children.Add(Divider(new Thickness(0)));
        footerHost.Children.Add(footer);

        Grid.SetRow(sync, 0);
        Grid.SetRow(footerHost, 1);
        outer.Children.Add(sync);
        outer.Children.Add(footerHost);

        return new Border
        {
            Background = DFTheme.Brush("DFCardBackgroundBrush"),
            BorderBrush = DFTheme.Brush("DFBorderBrush"),
            BorderThickness = new Thickness(1),
            CornerRadius = new CornerRadius(18),
            VerticalAlignment = VerticalAlignment.Stretch,
            Child = outer,
        };
    }

    private string TrustProvenanceLabel(PeerStateInfo peer)
    {
        var date = DFFormat.ShortDateFromSeconds(peer.TrustedAtEpochSeconds);
        if (peer.IsNetworkIntroduced)
        {
            if (!string.IsNullOrWhiteSpace(peer.IntroducedByName))
                return $"经由「{peer.IntroducedByName}」自动加入 · {date}";
            return $"自动加入网络 · {date}";
        }
        return peer.TrustedAtEpochSeconds > 0 ? $"配对于 {date}" : "双向证书已互信";
    }

    // =========================================================================
    // MARK: - Link state helpers
    // =========================================================================

    private DeviceLinkMedium MediumFor(PeerStateInfo peer)
    {
        if (!peer.Connected) return DeviceLinkMedium.Offline;
        var host = peer.Host ?? "";
        string? label = null;
        if (host.Contains('.'))
        {
            label = _state.LocalAddresses
                .FirstOrDefault(a => !string.IsNullOrWhiteSpace(a.Address) && SameSubnet24(host, a.Address))?.Label;
        }
        return DeviceLinkMediumExtensions.Classify(label);
    }

    private long? RttFor(PeerStateInfo peer)
        => peer.Connected && peer.PingRttMs >= 0 ? peer.PingRttMs : null;

    private string? BadgeFor(PeerStateInfo peer)
    {
        if (peer.Connected)
        {
            if (peer.PingRttMs >= 0)
                return peer.PingRttMs == 0 ? "<1 ms" : $"{peer.PingRttMs} ms";
            return MediumFor(peer).Label();
        }
        if (peer.Connecting) return "连接中";
        if (peer.WaitingForConnection) return "等待接入";
        return "未连接";
    }

    private static bool SameSubnet24(string left, string right)
    {
        var a = left.Split('.');
        var b = right.Split('.');
        if (a.Length != 4 || b.Length != 4) return false;
        return a[0] == b[0] && a[1] == b[1] && a[2] == b[2];
    }

    private static Point ToPoint(TopologyPoint point) => new(point.X, point.Y);

    private static Brush WithOpacity(Brush brush, double opacity)
    {
        if (brush is SolidColorBrush solid)
            return new SolidColorBrush(solid.Color) { Opacity = opacity };
        return brush;
    }

    // =========================================================================
    // MARK: - Manual connect / unpair
    // =========================================================================

    private void ConnectWithDraft(PeerStateInfo peer)
    {
        var host = string.IsNullOrWhiteSpace(_hostDraft) ? peer.Host : _hostDraft;
        ushort port = (ushort)peer.MainPort;
        if (ushort.TryParse(_portDraft, out var parsed) && parsed > 0) port = parsed;
        if (string.IsNullOrWhiteSpace(host) || port == 0)
        {
            _shell.ShowToast("请先填写有效的对端地址与端口");
            return;
        }
        _shell.Engine.ConnectPeer(peer.DeviceKey, host, port);
        _shell.ShowToast($"正在连接 {host}:{port}…");
        _shell.RefreshNow();
    }

    private async void ConfirmUnpair(PeerStateInfo peer)
    {
        if (SelectedPeer()?.DeviceKey != peer.DeviceKey) return;
        var dialog = new ContentDialog
        {
            XamlRoot = XamlRoot,
            Title = $"解除本机与「{peer.DisplayName}」的配对？",
            Content = "本机将移除信任记录并关闭当前会话，且不会再自动重新加入这台设备。若需彻底断开，请在对端单独移除。",
            PrimaryButtonText = "解除配对",
            CloseButtonText = "取消",
            DefaultButton = ContentDialogButton.Close,
            RequestedTheme = DFTheme.IsDark ? ElementTheme.Dark : ElementTheme.Light,
        };
        try
        {
            if (await dialog.ShowAsync() != ContentDialogResult.Primary) return;
        }
        catch (System.Runtime.InteropServices.COMException)
        {
            _shell.ShowToast("请先关闭其他对话框。");
            return;
        }
        if (SelectedPeer()?.DeviceKey == peer.DeviceKey)
        {
            _shell.Engine.ForgetPeer(peer.DeviceKey);
            _selectPeer = false;
            _selectedPeerKey = null;
            _shell.ShowToast($"已解除与「{peer.DisplayName}」的配对");
            _shell.RefreshNow();
        }
    }
}
