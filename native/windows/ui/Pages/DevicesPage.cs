using System;
using System.Collections.Generic;
using System.Linq;
using Microsoft.UI;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Shapes;
using Windows.ApplicationModel.DataTransfer;
using Windows.UI;

namespace DeskFuse.Windows;

/// <summary>
/// Devices page closely mirroring macOS DeskFuseApp/Pages/DevicesPage.swift:
/// studio hardware product icons, floating dot-lattice topology hub & squircle peer tiles,
/// teal wired link & floating latency badge, right hero-metric inspector with 5-bar signal indicator,
/// and 2-column peer detail strip with bottom-right solid red unpair pill.
/// </summary>
public sealed class DevicesPage : UserControl, IRefreshablePage
{
    private readonly IAppShell _shell;
    private EngineState _state = new();
    private bool _selectPeer = true;
    private string? _selectedPeerKey;

    private readonly StackPanel _rootStack = new() { Spacing = 14, MaxWidth = 1080 };
    private string _hostDraft = "";
    private string _portDraft = "";
    private string _draftForPeerKey = "";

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

    public DevicesPage(IAppShell shell)
    {
        _shell = shell;
        Content = new ScrollViewer
        {
            VerticalScrollBarVisibility = ScrollBarVisibility.Auto,
            HorizontalScrollBarVisibility = ScrollBarVisibility.Disabled,
            HorizontalScrollMode = ScrollMode.Disabled,
            Padding = new Thickness(20, 14, 20, 22),
            Content = _rootStack,
        };
    }

    public void UpdateState(EngineState state, ClipboardHistoryData history)
    {
        _state = state;
        var peers = AllPeers();
        if (peers.Count == 0)
        {
            _selectPeer = false;
            _selectedPeerKey = null;
        }
        else if (_selectPeer && (string.IsNullOrEmpty(_selectedPeerKey) || peers.All(p => p.DeviceKey != _selectedPeerKey)))
        {
            var primary = peers.FirstOrDefault(p => p.IsPrimary) ?? peers[0];
            _selectedPeerKey = primary.DeviceKey;
        }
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

    public void OnThemeChanged() => Rebuild();

    private void Rebuild()
    {
        _rootStack.Children.Clear();

        // 1. Incoming pairing approval card (receiverConfirmation)
        if (_state.PendingPairRequest is { } pending && !string.IsNullOrEmpty(pending.ContextHex))
        {
            _rootStack.Children.Add(BuildIncomingPairBanner(pending));
        }

        // 2. Discovered unpaired nearby devices banner (exact macOS nearbyBanner)
        if (_state.NearbyDevices.Count > 0)
        {
            _rootStack.Children.Add(BuildNearbyBanner());
        }

        // 3. Error / transient status banner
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

        // 4. Network Topology Well + Right Inspector Card (matching macOS DevicesPage)
        _rootStack.Children.Add(BuildNetworkWell());

        // 5. Bottom Selection Strip (Local 3-card bento OR macOS 2-column Peer detail strip)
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
            FontSize = 12,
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

    private UIElement BuildNearbyBanner()
    {
        var strip = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 10 };
        foreach (var dev in _state.NearbyDevices)
        {
            var dCopy = dev;
            var row = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 10, VerticalAlignment = VerticalAlignment.Center };
            row.Children.Add(DFDeviceIcons.Create(dCopy.Name, 28));

            var textCol = new StackPanel { Spacing = 1, VerticalAlignment = VerticalAlignment.Center };
            textCol.Children.Add(new TextBlock
            {
                Text = string.IsNullOrWhiteSpace(dCopy.Name) ? "Mac" : dCopy.Name,
                FontSize = 12.5,
                FontWeight = FontWeights.SemiBold,
                Foreground = DFTheme.Brush("DFPrimaryTextBrush"),
                MaxLines = 1,
            });
            textCol.Children.Add(new TextBlock
            {
                Text = dCopy.Purpose == "pairing" ? "同一网络 · 可配对" : "同一网络 · 在线",
                FontSize = 11,
                Foreground = DFTheme.Brush("DFSecondaryTextBrush"),
            });
            row.Children.Add(textCol);

            var addBtn = new Button
            {
                Style = DFTheme.Style("DFPrimaryCtaButton"),
                Content = "添加",
                MinHeight = 28,
                CornerRadius = new CornerRadius(14),
                Padding = new Thickness(14, 3, 14, 3),
                FontSize = 12,
                VerticalAlignment = VerticalAlignment.Center,
            };
            addBtn.Click += (_, _) =>
            {
                _shell.Engine.PairDiscovered(dCopy.DeviceKey);
                _shell.ShowToast($"正在向 {dCopy.Name} 发起配对，请在对端点击允许");
                _shell.RefreshNow();
            };
            row.Children.Add(addBtn);

            strip.Children.Add(new Border
            {
                Background = DFTheme.Brush("DFCardBackgroundBrush"),
                BorderBrush = DFTheme.Brush("DFAccentSoftBrush"),
                BorderThickness = new Thickness(1),
                CornerRadius = new CornerRadius(14),
                Padding = new Thickness(12, 8, 10, 8),
                Child = row,
            });
        }

        return new ScrollViewer
        {
            HorizontalScrollBarVisibility = ScrollBarVisibility.Auto,
            VerticalScrollBarVisibility = ScrollBarVisibility.Disabled,
            Content = strip,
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
            FontSize = 12.5,
            Foreground = DFTheme.Brush("DFPrimaryTextBrush"),
            TextWrapping = TextWrapping.Wrap,
        });
        box.Child = row;
        return box;
    }

    // =========================================================================
    // MARK: - Network Topology Well (macOS DevicesPage.swift exact structure)
    // =========================================================================

    private UIElement BuildNetworkWell()
    {
        var well = new Border
        {
            Background = DFTheme.Brush("DFCanvasWellBrush"),
            BorderBrush = DFTheme.Brush("DFBorderBrush"),
            BorderThickness = new Thickness(1),
            CornerRadius = new CornerRadius(20),
            MinHeight = 376,
        };

        var outerGrid = new Grid();
        outerGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        outerGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(268) });

        // Left: Dot Lattice Topology Map
        var mapArea = new Grid();
        var dotCanvas = new Canvas { IsHitTestVisible = false };
        dotCanvas.SizeChanged += (_, e) => DFTheme.PopulateDotLattice(dotCanvas, e.NewSize.Width, e.NewSize.Height);
        mapArea.Children.Add(dotCanvas);

        // Top-left floating glass control cluster (matches macOS wellControls!)
        mapArea.Children.Add(BuildWellControls());

        // Center Hub (borderless floating Windows PC product icon) + Teal Link + Peer Squircle Tile
        mapArea.Children.Add(BuildTopologyNodes());

        // Bottom-left minimal medium legend (matches macOS mapLegend!)
        mapArea.Children.Add(BuildMapLegend());

        Grid.SetColumn(mapArea, 0);
        outerGrid.Children.Add(mapArea);

        // Right Inspector Card
        var inspector = BuildInspectorCard();
        inspector.Margin = new Thickness(0, 12, 12, 12);
        Grid.SetColumn(inspector, 1);
        outerGrid.Children.Add(inspector);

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
            Margin = new Thickness(18, 16, 0, 0),
        };

        // 1. Online summary glass capsule ("● 2 / 3 在线" / "● 未配对")
        var peers = AllPeers();
        int totalPeers = peers.Count;
        int onlinePeers = peers.Count(p => p.Connected);
        var pillRow = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 6, VerticalAlignment = VerticalAlignment.Center };
        var dotColor = totalPeers == 0
            ? DFTheme.Brush("DFTertiaryTextBrush")
            : (onlinePeers > 0 ? DFTheme.Brush("DFSuccessBrush") : DFTheme.Brush("DFWarningBrush"));
        pillRow.Children.Add(new Ellipse { Width = 7, Height = 7, Fill = dotColor, VerticalAlignment = VerticalAlignment.Center });
        if (totalPeers > 0)
        {
            pillRow.Children.Add(new TextBlock
            {
                Text = onlinePeers.ToString(),
                FontSize = 12.5,
                FontWeight = FontWeights.SemiBold,
                Foreground = DFTheme.Brush("DFPrimaryTextBrush"),
                VerticalAlignment = VerticalAlignment.Center,
            });
            pillRow.Children.Add(new TextBlock
            {
                Text = onlinePeers > 0 ? $"/ {totalPeers} 在线" : $"/ {totalPeers} 离线",
                FontSize = 12,
                Foreground = DFTheme.Brush("DFSecondaryTextBrush"),
                VerticalAlignment = VerticalAlignment.Center,
            });
        }
        else
        {
            pillRow.Children.Add(new TextBlock
            {
                Text = _state.NearbyDevices.Count > 0 ? $"发现 {_state.NearbyDevices.Count} 台" : "未配对",
                FontSize = 12,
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

        // 2. Circular refresh glass icon button (30x30)
        var refreshBtn = new Button
        {
            Style = DFTheme.Style("DFCircleIconButton"),
            Width = 30,
            Height = 30,
            CornerRadius = new CornerRadius(15),
            Content = DFIcons.Make(DFIconKind.RefreshCw, 13, DFTheme.Brush("DFSecondaryTextBrush")),
        };
        ToolTipService.SetToolTip(refreshBtn, "刷新附近设备");
        refreshBtn.Click += (_, _) =>
        {
            _shell.Engine.RefreshDiscovery();
            _shell.ShowToast("正在刷新局域网发现…");
            _shell.RefreshNow();
        };
        bar.Children.Add(refreshBtn);

        // 3. "+ 添加电脑" pill (macOS rule: solid dark CTA when empty, soft white glass pill when paired!)
        var addBtn = new Button
        {
            Style = DFTheme.Style(_state.Trusted ? "DFGlassPillButton" : "DFPrimaryCtaButton"),
            Height = 30,
            MinHeight = 30,
            CornerRadius = new CornerRadius(15),
            Padding = new Thickness(13, 0, 14, 0),
        };
        var addFg = _state.Trusted ? DFTheme.Brush("DFPrimaryTextBrush") : DFTheme.Brush("DFPrimaryCtaFgBrush");
        var addRow = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 5, VerticalAlignment = VerticalAlignment.Center };
        addRow.Children.Add(DFIcons.Make(DFIconKind.Plus, 12, addFg, 2.1));
        addRow.Children.Add(new TextBlock { Text = "添加电脑", FontSize = 12, FontWeight = FontWeights.SemiBold, Foreground = addFg });
        addBtn.Content = addRow;
        addBtn.Click += (_, _) => _shell.OpenPairDialog();
        bar.Children.Add(addBtn);

        return bar;
    }

    private UIElement BuildTopologyNodes()
    {
        var peers = AllPeers();
        var selectedPeer = SelectedPeer();
        bool localSelected = selectedPeer is null;
        bool multiPeer = peers.Count > 1;

        var nodesGrid = new Grid
        {
            HorizontalAlignment = HorizontalAlignment.Center,
            VerticalAlignment = VerticalAlignment.Center,
            Margin = multiPeer ? new Thickness(16, 46, 16, 18) : new Thickness(20, 26, 20, 20),
        };
        nodesGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto }); // Hub label ("本机 / PC")
        nodesGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(multiPeer ? 96 : 104) }); // Floating Hub Icon
        nodesGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = multiPeer ? GridLength.Auto : new GridLength(168) }); // Teal Link + Floating Pill
        nodesGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = multiPeer ? GridLength.Auto : new GridLength(136) }); // Peer Tile(s)

        // 0. Hub Label cleanly on the left (exact macOS DevicesPage.swift hubLabel!)
        var hubLabel = new StackPanel
        {
            Spacing = 1,
            VerticalAlignment = VerticalAlignment.Center,
            HorizontalAlignment = HorizontalAlignment.Right,
            Margin = new Thickness(0, 0, 10, 0),
        };
        hubLabel.Children.Add(new TextBlock
        {
            Text = "本机",
            FontSize = 11,
            Foreground = DFTheme.Brush("DFSecondaryTextBrush"),
            HorizontalAlignment = HorizontalAlignment.Right,
        });
        hubLabel.Children.Add(new TextBlock
        {
            Text = _state.LocalDeviceName,
            FontSize = 13,
            FontWeight = FontWeights.SemiBold,
            Foreground = DFTheme.Brush("DFPrimaryTextBrush"),
            HorizontalAlignment = HorizontalAlignment.Right,
            MaxLines = 1,
        });
        Grid.SetColumn(hubLabel, 0);
        nodesGrid.Children.Add(hubLabel);

        // 1. Hub Node — floating studio Windows PC icon directly on dot lattice (circular halo only when selected!)
        var hubHost = new Grid
        {
            Width = 98,
            Height = 98,
            HorizontalAlignment = HorizontalAlignment.Center,
            VerticalAlignment = VerticalAlignment.Center,
            Background = new SolidColorBrush(Colors.Transparent),
        };
        if (localSelected)
        {
            hubHost.Children.Add(new Ellipse
            {
                Width = 94,
                Height = 94,
                Fill = DFTheme.Brush("DFSelectionWashBrush"),
                Stroke = DFTheme.Brush("DFAccentBrush"),
                StrokeThickness = 1.6,
            });
        }
        hubHost.Children.Add(DFDeviceIcons.Create(_state.LocalDeviceName, 82, preferWindows: true));
        hubHost.PointerPressed += (_, _) => { _selectPeer = false; Rebuild(); };
        Grid.SetColumn(hubHost, 1);
        nodesGrid.Children.Add(hubHost);

        FrameworkElement BuildLinkElement(PeerStateInfo? peer, double lineLength)
        {
            bool connected = peer?.Connected ?? false;
            bool connecting = peer?.Connecting ?? (_state.Phase is "pairing" or "connecting");
            bool waiting = peer?.WaitingForConnection ?? false;
            long rtt = peer?.PingRttMs ?? -1;

            var linkGrid = new Grid
            {
                HorizontalAlignment = HorizontalAlignment.Stretch,
                VerticalAlignment = VerticalAlignment.Center,
            };
            var lineStroke = connected ? DFTheme.Brush("DFTealLinkBrush") : DFTheme.Brush("DFDashedBorderBrush");
            linkGrid.Children.Add(new Line
            {
                X1 = 0,
                Y1 = 14,
                X2 = lineLength,
                Y2 = 14,
                Stroke = lineStroke,
                StrokeThickness = connected ? 2.2 : 1.6,
                StrokeDashArray = connected ? null : new DoubleCollection { 4, 4 },
                HorizontalAlignment = HorizontalAlignment.Center,
                VerticalAlignment = VerticalAlignment.Center,
            });

            var badgeContent = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 5, VerticalAlignment = VerticalAlignment.Center };
            if (connected)
            {
                badgeContent.Children.Add(DFIcons.Make(DFIconKind.Link, 11.5, DFTheme.Brush("DFTealLinkBrush"), 2.0));
                badgeContent.Children.Add(new TextBlock
                {
                    Text = rtt >= 0 ? (rtt == 0 ? "<1 ms" : $"{rtt} ms") : "已连接",
                    FontSize = 11.5,
                    FontWeight = FontWeights.SemiBold,
                    Foreground = DFTheme.Brush("DFPrimaryTextBrush"),
                    VerticalAlignment = VerticalAlignment.Center,
                });
            }
            else
            {
                var badgeLabel = peer is null
                    ? (_state.Phase == "pairing" ? "配对中" : "未配对")
                    : (connecting ? "连接中" : (waiting ? "等待连接" : "离线"));
                badgeContent.Children.Add(new Ellipse
                {
                    Width = 6,
                    Height = 6,
                    Fill = connecting ? DFTheme.Brush("DFWarningBrush") : DFTheme.Brush("DFTertiaryTextBrush"),
                    VerticalAlignment = VerticalAlignment.Center,
                });
                badgeContent.Children.Add(new TextBlock
                {
                    Text = badgeLabel,
                    FontSize = 11.5,
                    FontWeight = FontWeights.Medium,
                    Foreground = DFTheme.Brush("DFSecondaryTextBrush"),
                    VerticalAlignment = VerticalAlignment.Center,
                });
            }

            linkGrid.Children.Add(new Border
            {
                Background = DFTheme.Brush("DFCardBackgroundBrush"),
                BorderBrush = connected ? DFTheme.Brush("DFTealSoftBrush") : DFTheme.Brush("DFBorderBrush"),
                BorderThickness = new Thickness(1),
                CornerRadius = new CornerRadius(13),
                Height = 26,
                Padding = new Thickness(10, 0, 10, 0),
                HorizontalAlignment = HorizontalAlignment.Center,
                VerticalAlignment = VerticalAlignment.Center,
                Child = badgeContent,
            });
            return linkGrid;
        }

        FrameworkElement BuildPeerTile(PeerStateInfo peer, bool compact)
        {
            var peerCopy = peer;
            bool peerSelected = selectedPeer?.DeviceKey == peerCopy.DeviceKey;

            void OnSelectPeer()
            {
                _selectPeer = true;
                _selectedPeerKey = peerCopy.DeviceKey;
                _draftForPeerKey = peerCopy.DeviceKey;
                _hostDraft = peerCopy.Host;
                _portDraft = peerCopy.MainPort > 0 ? peerCopy.MainPort.ToString() : "";
                if (!peerCopy.IsPrimary && !string.IsNullOrEmpty(peerCopy.DeviceKey))
                {
                    _shell.Engine.SelectPeer(peerCopy.DeviceKey);
                }
                Rebuild();
            }

            if (compact)
            {
                // Horizontal compact peer pill card for multi-peer mesh (fits 4+ peers cleanly inside well)
                var row = new StackPanel
                {
                    Orientation = Orientation.Horizontal,
                    Spacing = 10,
                    VerticalAlignment = VerticalAlignment.Center,
                };
                row.Children.Add(DFDeviceIcons.Create(
                    peerCopy.DisplayName,
                    38,
                    preferWindows: false,
                    statusDotBrush: peerCopy.Connected ? DFTheme.Brush("DFSuccessBrush") : null));

                var textCol = new StackPanel { Spacing = 1, VerticalAlignment = VerticalAlignment.Center, MaxWidth = 152 };
                textCol.Children.Add(new TextBlock
                {
                    Text = peerCopy.DisplayName,
                    FontSize = 12,
                    FontWeight = FontWeights.SemiBold,
                    Foreground = peerCopy.Connected ? DFTheme.Brush("DFPrimaryTextBrush") : DFTheme.Brush("DFSecondaryTextBrush"),
                    TextTrimming = TextTrimming.CharacterEllipsis,
                    MaxLines = 1,
                });
                textCol.Children.Add(new TextBlock
                {
                    Text = peerCopy.IsNetworkIntroduced ? "网内自动加入" : "直接配对",
                    FontSize = 10.5,
                    Foreground = DFTheme.Brush("DFTertiaryTextBrush"),
                    TextTrimming = TextTrimming.CharacterEllipsis,
                    MaxLines = 1,
                });
                row.Children.Add(textCol);

                var card = new Border
                {
                    Width = 216,
                    Padding = new Thickness(10, 7, 12, 7),
                    CornerRadius = new CornerRadius(14),
                    Background = peerSelected ? DFTheme.Brush("DFSelectionWashBrush") : DFTheme.Brush("DFCardBackgroundBrush"),
                    BorderBrush = peerSelected ? DFTheme.Brush("DFAccentBrush") : DFTheme.Brush("DFBorderBrush"),
                    BorderThickness = new Thickness(peerSelected ? 1.6 : 1),
                    Child = row,
                };
                card.PointerPressed += (_, _) => OnSelectPeer();
                return card;
            }

            double tileSize = peerSelected ? 82 : 74;
            var outerTile = new StackPanel
            {
                Spacing = 7,
                HorizontalAlignment = HorizontalAlignment.Center,
                VerticalAlignment = VerticalAlignment.Center,
                Background = new SolidColorBrush(Colors.Transparent),
            };

            var tileHost = new Grid
            {
                Width = tileSize + 10,
                Height = tileSize + 10,
                HorizontalAlignment = HorizontalAlignment.Center,
            };
            if (peerSelected)
            {
                tileHost.Children.Add(new Border
                {
                    Width = tileSize + 8,
                    Height = tileSize + 8,
                    CornerRadius = new CornerRadius(22),
                    Background = DFTheme.Brush("DFSelectionWashBrush"),
                });
            }
            tileHost.Children.Add(new Border
            {
                Width = tileSize,
                Height = tileSize,
                CornerRadius = new CornerRadius(peerSelected ? 18 : 16),
                Background = DFTheme.Brush("DFCardBackgroundBrush"),
                BorderBrush = peerSelected ? DFTheme.Brush("DFAccentBrush") : DFTheme.Brush("DFBorderBrush"),
                BorderThickness = new Thickness(peerSelected ? 1.8 : 1),
                Child = DFDeviceIcons.Create(
                    peerCopy.DisplayName,
                    tileSize - 14,
                    preferWindows: false,
                    statusDotBrush: peerCopy.Connected ? DFTheme.Brush("DFSuccessBrush") : null),
            });
            outerTile.Children.Add(tileHost);
            outerTile.Children.Add(new TextBlock
            {
                Text = peerCopy.DisplayName,
                FontSize = 12,
                FontWeight = FontWeights.SemiBold,
                Foreground = peerCopy.Connected ? DFTheme.Brush("DFPrimaryTextBrush") : DFTheme.Brush("DFSecondaryTextBrush"),
                HorizontalAlignment = HorizontalAlignment.Center,
                TextTrimming = TextTrimming.CharacterEllipsis,
                MaxLines = 1,
                MaxWidth = 140,
            });
            outerTile.PointerPressed += (_, _) => OnSelectPeer();
            return outerTile;
        }

        if (peers.Count == 0)
        {
            var linkEl = BuildLinkElement(null, 166);
            Grid.SetColumn(linkEl, 2);
            nodesGrid.Children.Add(linkEl);

            var addStack = new StackPanel
            {
                Spacing = 7,
                HorizontalAlignment = HorizontalAlignment.Center,
                VerticalAlignment = VerticalAlignment.Center,
                Background = new SolidColorBrush(Colors.Transparent),
            };
            var dashedHost = new Grid { Width = 74, Height = 74, HorizontalAlignment = HorizontalAlignment.Center };
            dashedHost.Children.Add(new Rectangle
            {
                Width = 74,
                Height = 74,
                RadiusX = 16,
                RadiusY = 16,
                Fill = DFTheme.Brush("DFCardBackgroundBrush"),
                Stroke = DFTheme.Brush("DFDashedBorderBrush"),
                StrokeThickness = 1.2,
                StrokeDashArray = new DoubleCollection { 4, 3 },
            });
            dashedHost.Children.Add(DFIcons.Make(DFIconKind.Plus, 22, DFTheme.Brush("DFAccentBrush"), 1.9));
            addStack.Children.Add(dashedHost);
            addStack.Children.Add(new TextBlock
            {
                Text = "添加电脑",
                FontSize = 12,
                FontWeight = FontWeights.SemiBold,
                Foreground = DFTheme.Brush("DFPrimaryTextBrush"),
                HorizontalAlignment = HorizontalAlignment.Center,
            });
            addStack.PointerPressed += (_, _) => _shell.OpenPairDialog();
            Grid.SetColumn(addStack, 3);
            nodesGrid.Children.Add(addStack);
        }
        else if (peers.Count == 1)
        {
            var linkEl = BuildLinkElement(peers[0], 166);
            Grid.SetColumn(linkEl, 2);
            nodesGrid.Children.Add(linkEl);

            var rightNode = BuildPeerTile(peers[0], compact: false);
            Grid.SetColumn(rightNode, 3);
            nodesGrid.Children.Add(rightNode);
        }
        else
        {
            var multiStack = new StackPanel
            {
                Spacing = 9,
                VerticalAlignment = VerticalAlignment.Center,
                HorizontalAlignment = HorizontalAlignment.Left,
            };
            foreach (var p in peers)
            {
                var rowGrid = new Grid { ColumnSpacing = 8 };
                rowGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(108) });
                rowGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
                var linkEl = BuildLinkElement(p, 102);
                Grid.SetColumn(linkEl, 0);
                rowGrid.Children.Add(linkEl);
                var tile = BuildPeerTile(p, compact: true);
                Grid.SetColumn(tile, 1);
                rowGrid.Children.Add(tile);
                multiStack.Children.Add(rowGrid);
            }
            Grid.SetColumn(multiStack, 2);
            Grid.SetColumnSpan(multiStack, 2);
            nodesGrid.Children.Add(multiStack);
        }

        return nodesGrid;
    }

    private UIElement BuildMapLegend()
    {
        var legend = new StackPanel
        {
            Orientation = Orientation.Horizontal,
            Spacing = 14,
            HorizontalAlignment = HorizontalAlignment.Left,
            VerticalAlignment = VerticalAlignment.Bottom,
            Margin = new Thickness(18, 0, 0, 14),
        };

        bool anyOnline = AllPeers().Any(p => p.Connected);
        var activeBar = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 5, VerticalAlignment = VerticalAlignment.Center };
        activeBar.Children.Add(new Border
        {
            Width = 14,
            Height = 3,
            CornerRadius = new CornerRadius(1.5),
            Background = anyOnline ? DFTheme.Brush("DFTealLinkBrush") : DFTheme.Brush("DFTertiaryTextBrush"),
            VerticalAlignment = VerticalAlignment.Center,
        });
        activeBar.Children.Add(new TextBlock
        {
            Text = anyOnline ? "局域网" : "离线",
            FontSize = 11,
            Foreground = DFTheme.Brush("DFSecondaryTextBrush"),
        });
        legend.Children.Add(activeBar);

        return legend;
    }

    // =========================================================================
    // MARK: - Right Inspector Panel (exact match to macOS Image 4!)
    // =========================================================================

    private Border BuildInspectorCard()
    {
        var card = new Border
        {
            Background = DFTheme.Brush("DFCardBackgroundBrush"),
            BorderBrush = DFTheme.Brush("DFBorderBrush"),
            BorderThickness = new Thickness(1),
            CornerRadius = new CornerRadius(16),
            Padding = new Thickness(18, 18, 18, 16),
        };

        var outer = new Grid();
        outer.RowDefinitions.Add(new RowDefinition { Height = new GridLength(1, GridUnitType.Star) });
        outer.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });

        var topStack = new StackPanel { Spacing = 0 };
        var actions = new StackPanel { Spacing = 8, Margin = new Thickness(0, 14, 0, 0) };

        var selectedPeer = SelectedPeer();
        if (selectedPeer is not null)
        {
            var peerCopy = selectedPeer;
            // Peer Inspector — exact visual match to macOS right card!
            topStack.Children.Add(DFDeviceIcons.Create(peerCopy.DisplayName, 102));

            topStack.Children.Add(new TextBlock
            {
                Text = peerCopy.DisplayName,
                FontSize = 16,
                FontWeight = FontWeights.SemiBold,
                Foreground = DFTheme.Brush("DFPrimaryTextBrush"),
                HorizontalAlignment = HorizontalAlignment.Center,
                TextAlignment = TextAlignment.Center,
                TextWrapping = TextWrapping.Wrap,
                Margin = new Thickness(0, 10, 0, 0),
            });

            var statusLabel = peerCopy.Connected
                ? "在线 · 已连接"
                : peerCopy.Connecting
                    ? "正在连接…"
                    : peerCopy.WaitingForConnection
                        ? "等待对方连接"
                        : "离线";
            topStack.Children.Add(new TextBlock
            {
                Text = statusLabel,
                FontSize = 12,
                FontWeight = FontWeights.Medium,
                Foreground = peerCopy.Connected
                    ? DFTheme.Brush("DFSuccessBrush")
                    : (peerCopy.Connecting ? DFTheme.Brush("DFWarningBrush") : DFTheme.Brush("DFSecondaryTextBrush")),
                HorizontalAlignment = HorizontalAlignment.Center,
                Margin = new Thickness(0, 2, 0, 0),
            });

            topStack.Children.Add(new Border
            {
                Height = 1,
                Background = DFTheme.Brush("DFDividerBrush"),
                Margin = new Thickness(0, 14, 0, 12),
            });

            topStack.Children.Add(new TextBlock
            {
                Text = "延迟",
                FontSize = 11.5,
                Foreground = DFTheme.Brush("DFSecondaryTextBrush"),
            });

            // Hero RTT metric on left + 5-bar signal strength on right (exact macOS RouteLatencyBars!)
            var metricGrid = new Grid { Margin = new Thickness(0, 2, 0, 0) };
            metricGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
            metricGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });

            var rttRow = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 4 };
            bool hasRtt = peerCopy.Connected && peerCopy.PingRttMs >= 0;
            rttRow.Children.Add(new TextBlock
            {
                Text = hasRtt ? (peerCopy.PingRttMs == 0 ? "<1" : peerCopy.PingRttMs.ToString()) : "—",
                FontSize = hasRtt ? 32 : 20,
                FontWeight = FontWeights.SemiBold,
                FontFamily = new FontFamily("Segoe UI Variable Display, Segoe UI, Microsoft YaHei UI"),
                Foreground = DFTheme.Brush("DFPrimaryTextBrush"),
            });
            if (hasRtt)
            {
                rttRow.Children.Add(new TextBlock
                {
                    Text = "ms",
                    FontSize = 14,
                    Foreground = DFTheme.Brush("DFSecondaryTextBrush"),
                    VerticalAlignment = VerticalAlignment.Bottom,
                    Margin = new Thickness(0, 0, 0, 6),
                });
            }
            Grid.SetColumn(rttRow, 0);
            metricGrid.Children.Add(rttRow);

            var bars = DFDeviceIcons.CreateLatencyBars(
                peerCopy.PingRttMs,
                peerCopy.Connected,
                DFTheme.Brush("DFTealLinkBrush"),
                scale: 1.55);
            bars.Margin = new Thickness(0, 0, 0, 6);
            Grid.SetColumn(bars, 1);
            metricGrid.Children.Add(bars);
            topStack.Children.Add(metricGrid);

            topStack.Children.Add(new TextBlock
            {
                Text = peerCopy.Connected
                    ? "局域网 · TCP"
                    : (peerCopy.WaitingForConnection ? "已开启主连接端口，等待接入" : "未连接"),
                FontSize = 12,
                Foreground = DFTheme.Brush("DFSecondaryTextBrush"),
                Margin = new Thickness(0, 4, 0, 0),
                TextWrapping = TextWrapping.Wrap,
            });

            // Actions — soft macOS glass pills (unpair button moved cleanly to bottom-right strip!)
            if (peerCopy.Connected)
            {
                var remoteBtn = new Button { Style = DFTheme.Style("DFGlassPillButton"), HorizontalAlignment = HorizontalAlignment.Stretch, Height = 34 };
                var remoteRow = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 6, VerticalAlignment = VerticalAlignment.Center };
                remoteRow.Children.Add(DFIcons.Make(DFIconKind.Monitor, 13.5, DFTheme.Brush("DFPrimaryTextBrush")));
                remoteRow.Children.Add(new TextBlock { Text = "远程控制", FontSize = 12.5, FontWeight = FontWeights.Medium });
                remoteBtn.Content = remoteRow;
                remoteBtn.Click += (_, _) =>
                {
                    if (!peerCopy.IsPrimary && !string.IsNullOrEmpty(peerCopy.DeviceKey))
                        _shell.Engine.SelectPeer(peerCopy.DeviceKey);
                    _shell.Navigate(NavPage.RemoteControl);
                };
                actions.Children.Add(remoteBtn);

                var discBtn = new Button { Style = DFTheme.Style("DFGlassPillButton"), Content = "断开", HorizontalAlignment = HorizontalAlignment.Stretch, Height = 34 };
                discBtn.Click += (_, _) =>
                {
                    _shell.Engine.DisconnectPeer(peerCopy.DeviceKey);
                    _shell.ShowToast($"已断开与 {peerCopy.DisplayName} 的连接");
                    _shell.RefreshNow();
                };
                actions.Children.Add(discBtn);
            }
            else
            {
                var connBtn = new Button { Style = DFTheme.Style("DFPrimaryCtaButton"), Content = "重新连接", HorizontalAlignment = HorizontalAlignment.Stretch, Height = 34 };
                connBtn.Click += (_, _) =>
                {
                    _shell.Engine.ConnectPeer(peerCopy.DeviceKey, _hostDraft, ushort.TryParse(_portDraft, out var p) ? p : (ushort)0);
                    _shell.ShowToast($"正在查找并连接 {peerCopy.DisplayName}…");
                    _shell.RefreshNow();
                };
                actions.Children.Add(connBtn);

                if (!peerCopy.WaitingForConnection)
                {
                    var waitBtn = new Button { Style = DFTheme.Style("DFGlassPillButton"), Content = "等待对方连接", HorizontalAlignment = HorizontalAlignment.Stretch, Height = 34 };
                    waitBtn.Click += (_, _) =>
                    {
                        _shell.Engine.WaitForPeerConnection(peerCopy.DeviceKey);
                        _shell.ShowToast("已开启主会话等待端口");
                        _shell.RefreshNow();
                    };
                    actions.Children.Add(waitBtn);
                }
            }
        }
        else
        {
            // Local Inspector — exact match to macOS localInspector!
            topStack.Children.Add(DFDeviceIcons.Create(_state.LocalDeviceName, 102, preferWindows: true));

            topStack.Children.Add(new TextBlock
            {
                Text = _state.LocalDeviceName,
                FontSize = 16,
                FontWeight = FontWeights.SemiBold,
                Foreground = DFTheme.Brush("DFPrimaryTextBrush"),
                HorizontalAlignment = HorizontalAlignment.Center,
                TextAlignment = TextAlignment.Center,
                TextWrapping = TextWrapping.Wrap,
                Margin = new Thickness(0, 10, 0, 0),
            });

            topStack.Children.Add(new TextBlock
            {
                Text = "本机 · Windows x64",
                FontSize = 12,
                FontWeight = FontWeights.Medium,
                Foreground = DFTheme.Brush("DFSuccessBrush"),
                HorizontalAlignment = HorizontalAlignment.Center,
                Margin = new Thickness(0, 2, 0, 0),
            });

            topStack.Children.Add(new Border
            {
                Height = 1,
                Background = DFTheme.Brush("DFDividerBrush"),
                Margin = new Thickness(0, 14, 0, 12),
            });

            var (inputHeadline, inputDetail) = LocalInputSummary();
            topStack.Children.Add(MakeInspectorSection("键鼠协同", inputHeadline, inputDetail));

            topStack.Children.Add(new Border
            {
                Height = 1,
                Background = DFTheme.Brush("DFDividerBrush"),
                Margin = new Thickness(0, 12, 0, 12),
            });

            var discHeadline = _state.DiscoveryReady ? "局域网发现已开启" : "正在准备局域网发现";
            var discDetail = _state.NearbyDevices.Count > 0
                ? $"发现 {_state.NearbyDevices.Count} 台附近设备"
                : "同一局域网设备会自动显示";
            topStack.Children.Add(MakeInspectorSection("局域网发现", discHeadline, discDetail));

            var addCta = new Button { Style = DFTheme.Style("DFGlassPillButton"), HorizontalAlignment = HorizontalAlignment.Stretch, Height = 34 };
            var addCtaRow = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 5, VerticalAlignment = VerticalAlignment.Center };
            addCtaRow.Children.Add(DFIcons.Make(DFIconKind.Plus, 12, DFTheme.Brush("DFPrimaryTextBrush"), 2.1));
            addCtaRow.Children.Add(new TextBlock { Text = "添加电脑", FontSize = 12.5, FontWeight = FontWeights.Medium });
            addCta.Content = addCtaRow;
            addCta.Click += (_, _) => _shell.OpenPairDialog();
            actions.Children.Add(addCta);
        }

        Grid.SetRow(topStack, 0);
        Grid.SetRow(actions, 1);
        outer.Children.Add(topStack);
        outer.Children.Add(actions);

        card.Child = outer;
        return card;
    }

    private (string Headline, string Detail) LocalInputSummary()
    {
        return _state.InputRoleState switch
        {
            "activeController" => ("本机主控", _state.ScreenCrossingEnabled ? "移到屏幕边缘即可进入对端" : "已暂停边缘跨屏"),
            "controlled" => ("由对端主控", _state.Connected ? $"正由 {_state.DisplayPeerName} 共享键鼠" : "连接后接受主控端键鼠"),
            "controlledPaused" => ("已关闭被控", "暂不接受远程键鼠输入"),
            "controllerSuspended" => ("主控已退让", "其他设备已接管当前主控"),
            _ => ("等待主控", "可在键鼠共享页启用本机主控"),
        };
    }

    private UIElement MakeInspectorSection(string caption, string headline, string detail)
    {
        var stack = new StackPanel { Spacing = 2 };
        stack.Children.Add(new TextBlock { Text = caption, FontSize = 11.5, Foreground = DFTheme.Brush("DFTertiaryTextBrush") });
        stack.Children.Add(new TextBlock { Text = headline, FontSize = 13.5, FontWeight = FontWeights.SemiBold, Foreground = DFTheme.Brush("DFPrimaryTextBrush") });
        stack.Children.Add(new TextBlock { Text = detail, FontSize = 11.5, Foreground = DFTheme.Brush("DFSecondaryTextBrush"), TextWrapping = TextWrapping.Wrap });
        return stack;
    }

    // =========================================================================
    // MARK: - Bottom Strip (Local 3-Card Bento OR macOS 2-Column Peer Cards)
    // =========================================================================

    private UIElement BuildBottomSection()
    {
        var peer = SelectedPeer();
        if (peer is null)
        {
            return BuildLocalBentoGrid();
        }
        return BuildPeerDetailsRow(peer);
    }

    private UIElement BuildLocalBentoGrid()
    {
        var grid = new Grid { ColumnSpacing = 14 };
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });

        var peers = AllPeers();
        int totalPeers = peers.Count;
        int onlinePeers = peers.Count(p => p.Connected);
        var pairedCard = BuildBentoCard(
            "设备网络",
            totalPeers > 0 ? $"{totalPeers} 台已配对" : "尚未配对设备",
            totalPeers > 0
                ? (onlinePeers > 0 ? $"当前有 {onlinePeers} / {totalPeers} 台网内设备在线互联。" : $"已记住 {totalPeers} 台网内设备，打开对端后将自动重连。")
                : "在另一台电脑上打开 DeskFuse 即可发现。加入同一网络后，已配对的电脑会自动互联。",
            "添加电脑",
            () => _shell.OpenPairDialog());
        Grid.SetColumn(pairedCard, 0);
        grid.Children.Add(pairedCard);

        var (roleTitle, roleDesc) = LocalInputSummary();
        var inputCard = BuildBentoCard(
            "键鼠协同",
            roleTitle,
            roleDesc,
            "打开键鼠共享",
            () => _shell.Navigate(NavPage.Input));
        Grid.SetColumn(inputCard, 1);
        grid.Children.Add(inputCard);

        // Card 3: LAN discovery + Local IPv4 addresses
        var lanStack = new StackPanel { Spacing = 8 };
        var lanHeader = new Grid();
        lanHeader.Children.Add(new TextBlock
        {
            Text = "局域网发现",
            FontSize = 12,
            Foreground = DFTheme.Brush("DFTertiaryTextBrush"),
            VerticalAlignment = VerticalAlignment.Center,
        });
        var refreshBtn = new Button
        {
            Style = DFTheme.Style("DFGlassPillButton"),
            Content = "刷新",
            MinHeight = 26,
            Height = 26,
            CornerRadius = new CornerRadius(13),
            Padding = new Thickness(10, 0, 10, 0),
            FontSize = 11.5,
            HorizontalAlignment = HorizontalAlignment.Right,
        };
        refreshBtn.Click += (_, _) =>
        {
            _shell.Engine.RefreshDiscovery();
            _shell.ShowToast("正在刷新局域网发现…");
            _shell.RefreshNow();
        };
        lanHeader.Children.Add(refreshBtn);
        lanStack.Children.Add(lanHeader);

        lanStack.Children.Add(new TextBlock
        {
            Text = _state.DiscoveryReady ? "自动发现已就绪" : "正在初始化发现服务",
            FontSize = 15,
            FontWeight = FontWeights.SemiBold,
            Foreground = DFTheme.Brush("DFPrimaryTextBrush"),
        });

        if (_state.LocalAddresses.Count > 0)
        {
            var addrList = new StackPanel { Spacing = 5 };
            foreach (var addr in _state.LocalAddresses)
            {
                var ip = addr.Address;
                var row = new Grid { ColumnSpacing = 8 };
                row.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
                row.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });

                var lbl = new TextBlock
                {
                    Text = $"{addr.Label} · {ip}",
                    FontSize = 12,
                    FontFamily = new FontFamily("Cascadia Mono, Consolas, Segoe UI"),
                    Foreground = DFTheme.Brush("DFSecondaryTextBrush"),
                    TextTrimming = TextTrimming.CharacterEllipsis,
                    VerticalAlignment = VerticalAlignment.Center,
                };
                var copyBtn = new Button
                {
                    Style = DFTheme.Style("DFGlassPillButton"),
                    Content = "复制",
                    MinHeight = 24,
                    Height = 24,
                    CornerRadius = new CornerRadius(12),
                    Padding = new Thickness(10, 0, 10, 0),
                    FontSize = 11,
                };
                copyBtn.Click += (_, _) =>
                {
                    var pkg = new DataPackage();
                    pkg.SetText(ip);
                    Clipboard.SetContent(pkg);
                    _shell.ShowToast($"已复制本机地址 {ip}");
                };
                Grid.SetColumn(lbl, 0);
                Grid.SetColumn(copyBtn, 1);
                row.Children.Add(lbl);
                row.Children.Add(copyBtn);
                addrList.Children.Add(row);
            }
            lanStack.Children.Add(addrList);
        }
        else
        {
            lanStack.Children.Add(new TextBlock
            {
                Text = "未检测到可用的局域网 IPv4 接口。",
                FontSize = 12,
                Foreground = DFTheme.Brush("DFSecondaryTextBrush"),
                TextWrapping = TextWrapping.Wrap,
            });
        }

        var lanCard = new Border
        {
            Background = DFTheme.Brush("DFCardBackgroundBrush"),
            BorderBrush = DFTheme.Brush("DFBorderBrush"),
            BorderThickness = new Thickness(1),
            CornerRadius = new CornerRadius(16),
            Padding = new Thickness(16),
            Child = lanStack,
        };
        Grid.SetColumn(lanCard, 2);
        grid.Children.Add(lanCard);

        return grid;
    }

    private Border BuildBentoCard(string caption, string title, string detail, string actionLabel, Action onAction)
    {
        var outer = new Grid();
        outer.RowDefinitions.Add(new RowDefinition { Height = new GridLength(1, GridUnitType.Star) });
        outer.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });

        var stack = new StackPanel { Spacing = 6 };
        stack.Children.Add(new TextBlock { Text = caption, FontSize = 12, Foreground = DFTheme.Brush("DFTertiaryTextBrush") });
        stack.Children.Add(new TextBlock { Text = title, FontSize = 15, FontWeight = FontWeights.SemiBold, Foreground = DFTheme.Brush("DFPrimaryTextBrush") });
        stack.Children.Add(new TextBlock { Text = detail, FontSize = 12, LineHeight = 18, Foreground = DFTheme.Brush("DFSecondaryTextBrush"), TextWrapping = TextWrapping.Wrap });

        var btn = new Button
        {
            Style = DFTheme.Style("DFGlassPillButton"),
            Content = actionLabel,
            Height = 30,
            MinHeight = 30,
            CornerRadius = new CornerRadius(15),
            Padding = new Thickness(14, 0, 14, 0),
            HorizontalAlignment = HorizontalAlignment.Left,
            Margin = new Thickness(0, 12, 0, 0),
        };
        btn.Click += (_, _) => onAction();

        Grid.SetRow(stack, 0);
        Grid.SetRow(btn, 1);
        outer.Children.Add(stack);
        outer.Children.Add(btn);

        return new Border
        {
            Background = DFTheme.Brush("DFCardBackgroundBrush"),
            BorderBrush = DFTheme.Brush("DFBorderBrush"),
            BorderThickness = new Thickness(1),
            CornerRadius = new CornerRadius(16),
            Padding = new Thickness(16),
            Child = outer,
        };
    }

    /// <summary>
    /// 2-column peer detail strip matching macOS Image 4 bottom row:
    /// Left wide "链路" card + Right compact "设备与互信" card with solid red "解除配对…" pill.
    /// </summary>
    private UIElement BuildPeerDetailsRow(PeerStateInfo peer)
    {
        var peerCopy = peer;
        var grid = new Grid { ColumnSpacing = 14 };
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1.65, GridUnitType.Star) });
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1.0, GridUnitType.Star) });

        // ---- Left Card: 链路 & 能力 ----
        var linkStack = new StackPanel { Spacing = 12 };

        var headerGrid = new Grid();
        var titleRow = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 7, VerticalAlignment = VerticalAlignment.Center };
        titleRow.Children.Add(DFIcons.Make(DFIconKind.ArrowUpDown, 14, DFTheme.Brush("DFSecondaryTextBrush")));
        titleRow.Children.Add(new TextBlock { Text = "链路", FontSize = 14, FontWeight = FontWeights.SemiBold, Foreground = DFTheme.Brush("DFPrimaryTextBrush") });
        headerGrid.Children.Add(titleRow);

        var pillText = peerCopy.Connected ? "在线 · TCP" : (peerCopy.WaitingForConnection ? "等待接入" : "当前离线");
        headerGrid.Children.Add(new Border
        {
            Background = peerCopy.Connected ? DFTheme.Brush("DFSuccessSoftBrush") : DFTheme.Brush("DFSubtleSurfaceBrush"),
            CornerRadius = new CornerRadius(11),
            Padding = new Thickness(10, 3, 10, 3),
            HorizontalAlignment = HorizontalAlignment.Right,
            VerticalAlignment = VerticalAlignment.Center,
            Child = new TextBlock
            {
                Text = pillText,
                FontSize = 11.5,
                FontWeight = FontWeights.SemiBold,
                Foreground = peerCopy.Connected ? DFTheme.Brush("DFSuccessBrush") : DFTheme.Brush("DFSecondaryTextBrush"),
            },
        });
        linkStack.Children.Add(headerGrid);

        // Active route highlight row
        var caps = new List<string>();
        if ((peerCopy.MainCapabilities & 4) != 0) caps.Add("剪贴板");
        if ((peerCopy.MainCapabilities & 8) != 0) caps.Add("键鼠共享");
        if ((peerCopy.MainCapabilities & (1L << 22)) != 0) caps.Add("远程桌面");
        if ((peerCopy.MainCapabilities & 32) != 0) caps.Add("局域网传输");
        if ((peerCopy.MainCapabilities & (1L << 23)) != 0) caps.Add("网内互联");
        var capSummary = peerCopy.Connected
            ? (caps.Count > 0 ? string.Join(" · ", caps) : "基础心跳")
            : "连接后自动协商能力";

        var routeGrid = new Grid { ColumnSpacing = 10 };
        routeGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        routeGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        routeGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });

        var routeIcon = new Border
        {
            Width = 30,
            Height = 30,
            CornerRadius = new CornerRadius(9),
            Background = peerCopy.Connected ? DFTheme.Brush("DFTealSoftBrush") : DFTheme.Brush("DFSubtleSurfaceBrush"),
            Child = DFIcons.Make(DFIconKind.Link, 14, peerCopy.Connected ? DFTheme.Brush("DFTealLinkBrush") : DFTheme.Brush("DFTertiaryTextBrush")),
        };
        Grid.SetColumn(routeIcon, 0);
        routeGrid.Children.Add(routeIcon);

        var routeMeta = new StackPanel { Spacing = 2, VerticalAlignment = VerticalAlignment.Center };
        var routeTop = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 6 };
        routeTop.Children.Add(new TextBlock
        {
            Text = string.IsNullOrWhiteSpace(peerCopy.Host) ? "局域网 TCP" : $"局域网 · {peerCopy.Host}",
            FontSize = 13,
            FontWeight = FontWeights.SemiBold,
            Foreground = DFTheme.Brush("DFPrimaryTextBrush"),
        });
        if (peerCopy.Connected)
        {
            routeTop.Children.Add(new Border
            {
                Background = DFTheme.Brush("DFTealSoftBrush"),
                CornerRadius = new CornerRadius(6),
                Padding = new Thickness(6, 1, 6, 1),
                VerticalAlignment = VerticalAlignment.Center,
                Child = new TextBlock { Text = "当前", FontSize = 10.5, FontWeight = FontWeights.SemiBold, Foreground = DFTheme.Brush("DFTealLinkBrush") },
            });
        }
        routeMeta.Children.Add(routeTop);
        routeMeta.Children.Add(new TextBlock
        {
            Text = $"已协商：{capSummary}",
            FontSize = 11.5,
            Foreground = DFTheme.Brush("DFSecondaryTextBrush"),
            TextTrimming = TextTrimming.CharacterEllipsis,
        });
        Grid.SetColumn(routeMeta, 1);
        routeGrid.Children.Add(routeMeta);

        var routeRight = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8, VerticalAlignment = VerticalAlignment.Center };
        if (peerCopy.Connected && peerCopy.PingRttMs >= 0)
        {
            routeRight.Children.Add(new TextBlock
            {
                Text = peerCopy.PingRttMs == 0 ? "<1 ms" : $"{peerCopy.PingRttMs} ms",
                FontSize = 12.5,
                FontWeight = FontWeights.Medium,
                Foreground = DFTheme.Brush("DFTealLinkBrush"),
                VerticalAlignment = VerticalAlignment.Center,
            });
        }
        routeRight.Children.Add(DFDeviceIcons.CreateLatencyBars(peerCopy.PingRttMs, peerCopy.Connected, DFTheme.Brush("DFTealLinkBrush"), scale: 1.0));
        Grid.SetColumn(routeRight, 2);
        routeGrid.Children.Add(routeRight);

        linkStack.Children.Add(new Border
        {
            Background = peerCopy.Connected ? DFTheme.Brush("DFTealSoftBrush") : DFTheme.Brush("DFSubtleSurfaceBrush"),
            CornerRadius = new CornerRadius(12),
            Padding = new Thickness(12, 10, 14, 10),
            Child = routeGrid,
        });

        // Collapsed manual address override
        var addrGrid = new Grid { ColumnSpacing = 10 };
        addrGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        addrGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(108) });
        addrGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });

        var hostBox = new TextBox { Header = "对端 IPv4 或主机名", PlaceholderText = "例如 192.168.1.42", Text = _hostDraft };
        hostBox.TextChanged += (_, _) => _hostDraft = hostBox.Text.Trim();
        Grid.SetColumn(hostBox, 0);
        addrGrid.Children.Add(hostBox);

        var portBox = new TextBox { Header = "主连接端口", PlaceholderText = "端口", Text = _portDraft };
        portBox.TextChanged += (_, _) => _portDraft = portBox.Text.Trim();
        Grid.SetColumn(portBox, 1);
        addrGrid.Children.Add(portBox);

        var applyBtn = new Button
        {
            Style = DFTheme.Style("DFPrimaryCtaButton"),
            Content = "连接",
            VerticalAlignment = VerticalAlignment.Bottom,
            Height = 34,
        };
        applyBtn.Click += (_, _) => ConnectWithDraft(peerCopy);
        Grid.SetColumn(applyBtn, 2);
        addrGrid.Children.Add(applyBtn);

        linkStack.Children.Add(new Expander
        {
            Header = "无法自动重连时，手动输入地址",
            HorizontalAlignment = HorizontalAlignment.Stretch,
            HorizontalContentAlignment = HorizontalAlignment.Stretch,
            IsExpanded = false,
            Content = addrGrid,
        });

        var leftCard = new Border
        {
            Background = DFTheme.Brush("DFCardBackgroundBrush"),
            BorderBrush = DFTheme.Brush("DFBorderBrush"),
            BorderThickness = new Thickness(1),
            CornerRadius = new CornerRadius(16),
            Padding = new Thickness(18, 16, 18, 16),
            Child = linkStack,
        };
        Grid.SetColumn(leftCard, 0);
        grid.Children.Add(leftCard);

        // ---- Right Card: 加密互信 + trustProvenanceLabel + solid red 解除配对… pill ----
        var rightOuter = new Grid();
        rightOuter.RowDefinitions.Add(new RowDefinition { Height = new GridLength(1, GridUnitType.Star) });
        rightOuter.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });

        var rightTop = new StackPanel { Spacing = 10 };
        var secHeader = new Grid();
        var secTitle = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 7, VerticalAlignment = VerticalAlignment.Center };
        secTitle.Children.Add(DFIcons.Make(DFIconKind.Shield, 14, DFTheme.Brush("DFSecondaryTextBrush")));
        secTitle.Children.Add(new TextBlock { Text = "加密互信", FontSize = 14, FontWeight = FontWeights.SemiBold, Foreground = DFTheme.Brush("DFPrimaryTextBrush") });
        secHeader.Children.Add(secTitle);
        secHeader.Children.Add(new Border
        {
            Background = DFTheme.Brush("DFSuccessSoftBrush"),
            CornerRadius = new CornerRadius(11),
            Padding = new Thickness(9, 3, 9, 3),
            HorizontalAlignment = HorizontalAlignment.Right,
            Child = new TextBlock { Text = "TLS 1.3", FontSize = 11, FontWeight = FontWeights.SemiBold, Foreground = DFTheme.Brush("DFSuccessBrush") },
        });
        rightTop.Children.Add(secHeader);

        // Two compact info tiles (本机 / 对方)
        var pairBox = new Border
        {
            Background = DFTheme.Brush("DFSubtleSurfaceBrush"),
            CornerRadius = new CornerRadius(11),
            Padding = new Thickness(12, 10, 12, 10),
        };
        var pairCols = new Grid { ColumnSpacing = 8 };
        pairCols.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        pairCols.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        pairCols.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });

        var colA = new StackPanel { Spacing = 2 };
        colA.Children.Add(new TextBlock { Text = "本机", FontSize = 11, Foreground = DFTheme.Brush("DFTertiaryTextBrush") });
        colA.Children.Add(new TextBlock { Text = _state.LocalDeviceName, FontSize = 12.5, FontWeight = FontWeights.SemiBold, Foreground = DFTheme.Brush("DFPrimaryTextBrush"), TextTrimming = TextTrimming.CharacterEllipsis });
        Grid.SetColumn(colA, 0);
        pairCols.Children.Add(colA);

        var checkIcon = DFIcons.Make(DFIconKind.Check, 13, DFTheme.Brush("DFSuccessBrush"), 2.2);
        checkIcon.VerticalAlignment = VerticalAlignment.Center;
        Grid.SetColumn(checkIcon, 1);
        pairCols.Children.Add(checkIcon);

        var colB = new StackPanel { Spacing = 2 };
        colB.Children.Add(new TextBlock { Text = "对方", FontSize = 11, Foreground = DFTheme.Brush("DFTertiaryTextBrush") });
        colB.Children.Add(new TextBlock { Text = peerCopy.DisplayName, FontSize = 12.5, FontWeight = FontWeights.SemiBold, Foreground = DFTheme.Brush("DFPrimaryTextBrush"), TextTrimming = TextTrimming.CharacterEllipsis });
        Grid.SetColumn(colB, 2);
        pairCols.Children.Add(colB);

        pairBox.Child = pairCols;
        rightTop.Children.Add(pairBox);

        if (peerCopy.WaitingForConnection && peerCopy.ListenPort > 0)
        {
            var waitText = _state.LocalAddresses.Count > 0
                ? $"等待接入：{_state.LocalAddresses[0].Address}:{peerCopy.ListenPort}"
                : $"本机等待端口：{peerCopy.ListenPort}";
            rightTop.Children.Add(new TextBlock { Text = waitText, FontSize = 11.5, Foreground = DFTheme.Brush("DFSecondaryTextBrush") });
        }

        // Bottom footer: trust provenance label + solid red "解除配对..." capsule button (matching macOS DevicesPage.swift!)
        var footerStack = new StackPanel { Spacing = 10, Margin = new Thickness(0, 12, 0, 0) };
        footerStack.Children.Add(new Border { Height = 1, Background = DFTheme.Brush("DFDividerBrush") });
        var footerGrid = new Grid { ColumnSpacing = 8 };
        footerGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        footerGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });

        var provenanceText = new TextBlock
        {
            Text = TrustProvenanceLabel(peerCopy),
            FontSize = 11.5,
            Foreground = DFTheme.Brush("DFSecondaryTextBrush"),
            VerticalAlignment = VerticalAlignment.Center,
            TextTrimming = TextTrimming.CharacterEllipsis,
            MaxLines = 1,
        };
        Grid.SetColumn(provenanceText, 0);
        footerGrid.Children.Add(provenanceText);

        var footerActions = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 6, VerticalAlignment = VerticalAlignment.Center };
        if (AllPeers().Count >= 2)
        {
            var leaveBtn = new Button
            {
                Style = DFTheme.Style("DFGlassPillButton"),
                Content = "退出网络…",
                Height = 32,
                MinHeight = 32,
                FontSize = 11.5,
                Padding = new Thickness(10, 0, 10, 0),
            };
            leaveBtn.Click += (_, _) => ConfirmLeaveNetwork();
            footerActions.Children.Add(leaveBtn);
        }
        var unpairBtn = new Button
        {
            Style = DFTheme.Style("DFDangerSolidButton"),
            Content = "解除配对...",
            Height = 32,
            MinHeight = 32,
        };
        unpairBtn.Click += (_, _) => ConfirmUnpair(peerCopy);
        footerActions.Children.Add(unpairBtn);

        Grid.SetColumn(footerActions, 1);
        footerGrid.Children.Add(footerActions);
        footerStack.Children.Add(footerGrid);

        Grid.SetRow(rightTop, 0);
        Grid.SetRow(footerStack, 1);
        rightOuter.Children.Add(rightTop);
        rightOuter.Children.Add(footerStack);

        var rightCard = new Border
        {
            Background = DFTheme.Brush("DFCardBackgroundBrush"),
            BorderBrush = DFTheme.Brush("DFBorderBrush"),
            BorderThickness = new Thickness(1),
            CornerRadius = new CornerRadius(16),
            Padding = new Thickness(18, 16, 18, 16),
            Child = rightOuter,
        };
        Grid.SetColumn(rightCard, 1);
        grid.Children.Add(rightCard);

        return grid;
    }

    private void ConnectWithDraft(PeerStateInfo peer)
    {
        var host = string.IsNullOrWhiteSpace(_hostDraft) ? peer.Host : _hostDraft;
        ushort port = (ushort)peer.MainPort;
        if (ushort.TryParse(_portDraft, out var parsed) && parsed > 0) port = parsed;
        if (string.IsNullOrWhiteSpace(host) || port == 0)
        {
            _shell.ShowToast("请先填写有效的对端地址与主连接端口");
            return;
        }
        _shell.Engine.ConnectPeer(peer.DeviceKey, host, port);
        _shell.ShowToast($"正在连接 {host}:{port}…");
        _shell.RefreshNow();
    }

    private async void ConfirmUnpair(PeerStateInfo peer)
    {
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
        var res = await dialog.ShowAsync();
        if (res == ContentDialogResult.Primary)
        {
            _shell.Engine.ForgetPeer(peer.DeviceKey);
            _selectedPeerKey = null;
            _shell.ShowToast($"已解除与「{peer.DisplayName}」的配对");
            _shell.RefreshNow();
        }
    }

    private async void ConfirmLeaveNetwork()
    {
        var dialog = new ContentDialog
        {
            XamlRoot = XamlRoot,
            Title = "退出当前设备网络？",
            Content = "本机将移除所有已配对设备的信任记录并关闭全部会话，同时清除排除记录；之后重新配对任意设备即可加入新网络。",
            PrimaryButtonText = "退出网络",
            CloseButtonText = "取消",
            DefaultButton = ContentDialogButton.Close,
            RequestedTheme = DFTheme.IsDark ? ElementTheme.Dark : ElementTheme.Light,
        };
        var res = await dialog.ShowAsync();
        if (res == ContentDialogResult.Primary)
        {
            _shell.Engine.ForgetAllPeers();
            _selectPeer = false;
            _selectedPeerKey = null;
            _shell.ShowToast("已退出当前设备网络");
            _shell.RefreshNow();
        }
    }
}
