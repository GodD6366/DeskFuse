using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using Microsoft.UI;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Controls.Primitives;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Media.Imaging;
using Microsoft.UI.Xaml.Shapes;
using Windows.Foundation;
using Windows.UI;

namespace DeskFuse.Windows;

public sealed class InputPage : Grid, IRefreshablePage
{
    private readonly IAppShell _shell;
    private EngineState _state = new();

    private readonly Dictionary<string, (long Rev, BitmapImage Img)> _wallpaperCache = new();
    private bool _isDragging;
    private bool _pendingRebuildAfterDrag;

    // Active drag state (lives only while pointer is captured on a remote display tile)
    private UIElement? _dragCaptureElement;
    private Point _dragStartPt;
    private double _dragScale = 0.2;
    private double _dragOriginX;
    private double _dragOriginY;
    private double _dragLastRawDx;
    private double _dragLastRawDy;
    private SnapPreviewResult _dragSnap = new();
    private readonly List<(FrameworkElement Tile, LayoutDisplayInfo Info)> _remoteTileRefs = new();
    private Canvas? _activeScreenCanvas;
    private Canvas? _activeGuideCanvas;
    private Canvas? _activeSeamCanvas;
    private TextBlock? _sessionBadge;
    private Border? _dragStatus;

    public InputPage(IAppShell shell)
    {
        _shell = shell;
        Rebuild();
    }

    public void UpdateState(EngineState state, ClipboardHistoryData history)
    {
        var previous = _state;
        _state = state;
        // Keep open popovers, keyboard focus and the wallpaper canvas intact on each ping.
        if (previous.InputRoleState == state.InputRoleState && previous.ActivePeerKey == state.ActivePeerKey &&
            previous.InputControllerName == state.InputControllerName && previous.DisplayPeerName == state.DisplayPeerName &&
            previous.LocalDeviceName == state.LocalDeviceName && previous.Trusted == state.Trusted &&
            previous.Connected == state.Connected && previous.Controlling == state.Controlling &&
            previous.ControlledByMac == state.ControlledByMac && previous.PeerIncludedInLayout == state.PeerIncludedInLayout &&
            previous.PeerReceiverPaused == state.PeerReceiverPaused && previous.ScreenCrossingEnabled == state.ScreenCrossingEnabled &&
            previous.LayoutRevision == state.LayoutRevision && previous.WallpaperRevision == state.WallpaperRevision &&
            previous.ActiveRemoteDisplayId == state.ActiveRemoteDisplayId && previous.PeerDisplays.Count == state.PeerDisplays.Count &&
            previous.LocalDisplays.Count == state.LocalDisplays.Count &&
            previous.Peers.Select(p => (p.DeviceKey, p.Name, p.Connected))
                .SequenceEqual(state.Peers.Select(p => (p.DeviceKey, p.Name, p.Connected))))
        {
            if (_sessionBadge != null) _sessionBadge.Text = SessionSummary();
            return;
        }
        if (_isDragging)
        {
            _pendingRebuildAfterDrag = true;
            return;
        }
        Rebuild();
    }

    public void OnThemeChanged()
    {
        if (!_isDragging) Rebuild();
        else _pendingRebuildAfterDrag = true;
    }

    private void Rebuild()
    {
        Children.Clear();
        _remoteTileRefs.Clear();
        _activeScreenCanvas = null;
        _activeGuideCanvas = null;
        _activeSeamCanvas = null;
        _sessionBadge = null;
        _dragStatus = null;

        if (_state.InputRoleState == "activeController")
        {
            Children.Add(BuildControllerView());
        }
        else
        {
            Children.Add(BuildReceiverOrWaitingView());
        }
    }

    // =========================================================================
    // MARK: - Waiting / Controlled / ControlledPaused / ControllerSuspended
    // =========================================================================

    private UIElement BuildReceiverOrWaitingView()
    {
        var role = _state.InputRoleState;
        bool isControlled = role is "controlled" or "controlledPaused";
        bool paused = role == "controlledPaused";
        bool suspended = role == "controllerSuspended";

        var cardStack = new StackPanel
        {
            Spacing = 16,
            HorizontalAlignment = HorizontalAlignment.Center,
        };

        if (isControlled)
        {
            cardStack.Children.Add(BuildControlledStageVisual(paused));
        }
        else
        {
            cardStack.Children.Add(BuildWaitingStageVisual(suspended));
        }

        // Title + compact status pill + optional hint
        var (title, statusText, statusTone) = role switch
        {
            "controlled" => ("被控状态", _state.ControlledByMac ? "正在接收键鼠" : "已就绪", "success"),
            "controlledPaused" => ("已关闭控制", "已暂停接收", "warning"),
            "controllerSuspended" => ("主控已自动暂停", "已切换至其他主控", "warning"),
            _ => ("等待主控", _state.Connected ? "已连接，等待主控端接管" : "等待主控连接", "neutral"),
        };

        var titleGroup = new StackPanel
        {
            Spacing = 10,
            HorizontalAlignment = HorizontalAlignment.Center,
        };
        titleGroup.Children.Add(new TextBlock
        {
            Text = title,
            FontSize = 20,
            FontWeight = FontWeights.SemiBold,
            Foreground = DFTheme.Brush("DFPrimaryTextBrush"),
            HorizontalAlignment = HorizontalAlignment.Center,
        });
        titleGroup.Children.Add(MakeStatusPill(statusText, statusTone));

        if (suspended)
        {
            titleGroup.Children.Add(new TextBlock
            {
                Text = "检测到已配对的 Mac 已成为当前主控，本机主控已自动退让。",
                FontSize = 12,
                Foreground = DFTheme.Brush("DFSecondaryTextBrush"),
                TextAlignment = TextAlignment.Center,
                TextWrapping = TextWrapping.Wrap,
                MaxWidth = 400,
                Margin = new Thickness(0, 2, 0, 0),
            });
        }
        else if (role == "waitingForController")
        {
            titleGroup.Children.Add(new TextBlock
            {
                Text = _state.Trusted
                    ? $"当 {_state.DisplayPeerName} 启用主控时，这台 Windows 会自动进入被控状态；你也可以直接在此启用主控来排布屏幕。"
                    : "可在任意一台已配对设备上启用主控，另一台设备会自动进入被控状态。",
                FontSize = 12,
                Foreground = DFTheme.Brush("DFSecondaryTextBrush"),
                TextAlignment = TextAlignment.Center,
                TextWrapping = TextWrapping.Wrap,
                MaxWidth = 420,
                Margin = new Thickness(0, 2, 0, 0),
            });
        }

        cardStack.Children.Add(titleGroup);
        cardStack.Children.Add(BuildReceiverActionButtons(role));

        var glassCard = new Border
        {
            MaxWidth = 580,
            Padding = new Thickness(32, 24, 32, 24),
            CornerRadius = new CornerRadius(18),
            Background = DFTheme.Brush("DFCardBackgroundBrush"),
            BorderBrush = DFTheme.Brush("DFBorderBrush"),
            BorderThickness = new Thickness(1),
            HorizontalAlignment = HorizontalAlignment.Center,
            VerticalAlignment = VerticalAlignment.Center,
            Child = cardStack,
        };

        var outer = new Grid
        {
            Padding = new Thickness(20, 8, 20, 16),
            HorizontalAlignment = HorizontalAlignment.Stretch,
            VerticalAlignment = VerticalAlignment.Stretch,
        };
        outer.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        outer.RowDefinitions.Add(new RowDefinition());
        outer.Children.Add(BuildNetworkPill());
        var scroll = new ScrollViewer
        {
            Content = glassCard, VerticalScrollBarVisibility = ScrollBarVisibility.Auto,
            VerticalContentAlignment = VerticalAlignment.Center,
        };
        Grid.SetRow(scroll, 1);
        outer.Children.Add(scroll);
        return outer;
    }

    private UIElement BuildWaitingStageVisual(bool suspended)
    {
        var accentColor = suspended
            ? (DFTheme.IsDark ? Color.FromArgb(44, 245, 158, 56) : Color.FromArgb(26, 237, 139, 35))
            : (DFTheme.IsDark ? Color.FromArgb(44, 92, 150, 255) : Color.FromArgb(22, 50, 118, 243));

        var stage = new Grid
        {
            Width = 164,
            Height = 164,
            HorizontalAlignment = HorizontalAlignment.Center,
        };
        stage.Children.Add(new Ellipse
        {
            Width = 160,
            Height = 160,
            Fill = new RadialGradientBrush
            {
                GradientStops =
                {
                    new GradientStop { Color = accentColor, Offset = 0.0 },
                    new GradientStop { Color = Color.FromArgb(0, accentColor.R, accentColor.G, accentColor.B), Offset = 1.0 },
                },
            },
        });
        stage.Children.Add(DFDeviceIcons.Create(_state.LocalDeviceName, 112, preferWindows: true));
        return stage;
    }

    private UIElement BuildControlledStageVisual(bool paused)
    {
        var row = new Grid
        {
            Width = 480,
            Height = 144,
            HorizontalAlignment = HorizontalAlignment.Center,
        };
        row.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(148) });
        row.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        row.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(148) });

        // Left: Mac controller (floating studio product icon matching macOS InputPage.swift:139-148)
        var leftCol = new StackPanel
        {
            Spacing = 6,
            HorizontalAlignment = HorizontalAlignment.Center,
            VerticalAlignment = VerticalAlignment.Center,
        };
        var controllerName = string.IsNullOrWhiteSpace(_state.InputControllerName) ? _state.DisplayPeerName : _state.InputControllerName;
        leftCol.Children.Add(DFDeviceIcons.Create(controllerName, 92));
        leftCol.Children.Add(new TextBlock
        {
            Text = controllerName,
            FontSize = 12,
            FontWeight = FontWeights.Medium,
            Foreground = DFTheme.Brush("DFSecondaryTextBrush"),
            MaxLines = 1,
            TextTrimming = TextTrimming.CharacterEllipsis,
            HorizontalAlignment = HorizontalAlignment.Center,
        });
        Grid.SetColumn(leftCol, 0);
        row.Children.Add(leftCol);

        // Center: Directional teal/green link line + floating glass badge
        var lineHost = new Grid
        {
            VerticalAlignment = VerticalAlignment.Center,
            Margin = new Thickness(0, 0, 0, 22),
        };
        var linkBrush = paused ? DFTheme.Brush("DFDashedBorderBrush") : DFTheme.Brush("DFTealLinkBrush");
        var line = new Line
        {
            X1 = 4,
            Y1 = 16,
            X2 = 168,
            Y2 = 16,
            Stroke = linkBrush,
            StrokeThickness = 2,
            StrokeDashArray = paused ? new DoubleCollection { 4, 4 } : new DoubleCollection { 5, 3 },
            HorizontalAlignment = HorizontalAlignment.Center,
            VerticalAlignment = VerticalAlignment.Center,
        };
        var badgeRow = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 4, VerticalAlignment = VerticalAlignment.Center };
        badgeRow.Children.Add(DFIcons.Make(
            DFIconKind.ArrowRight,
            11.5,
            paused ? DFTheme.Brush("DFSecondaryTextBrush") : DFTheme.Brush("DFTealLinkBrush"),
            2.1));
        badgeRow.Children.Add(new TextBlock
        {
            Text = paused ? "已关闭控制" : "局域网",
            FontSize = 11,
            FontWeight = FontWeights.Medium,
            Foreground = paused ? DFTheme.Brush("DFSecondaryTextBrush") : DFTheme.Brush("DFTealLinkBrush"),
        });
        var arrowChip = new Border
        {
            CornerRadius = new CornerRadius(12),
            Height = 24,
            Padding = new Thickness(9, 0, 10, 0),
            Background = DFTheme.Brush("DFCardBackgroundBrush"),
            BorderBrush = paused ? DFTheme.Brush("DFBorderBrush") : DFTheme.Brush("DFTealLinkBrush"),
            BorderThickness = new Thickness(1),
            HorizontalAlignment = HorizontalAlignment.Center,
            VerticalAlignment = VerticalAlignment.Center,
            Child = badgeRow,
        };
        lineHost.Children.Add(line);
        lineHost.Children.Add(arrowChip);
        Grid.SetColumn(lineHost, 1);
        row.Children.Add(lineHost);

        // Right: Local Windows receiver with subtle green glow + green status dot (exact macOS InputPage.swift:150-180)
        var rightStack = new StackPanel
        {
            Spacing = 6,
            HorizontalAlignment = HorizontalAlignment.Center,
            VerticalAlignment = VerticalAlignment.Center,
        };
        var iconStage = new Grid { Width = 128, Height = 96, HorizontalAlignment = HorizontalAlignment.Center };
        if (!paused)
        {
            var glowColor = DFTheme.IsDark
                ? Color.FromArgb(46, 52, 199, 89)
                : Color.FromArgb(26, 40, 167, 69);
            iconStage.Children.Add(new Ellipse
            {
                Width = 128,
                Height = 128,
                Fill = new RadialGradientBrush
                {
                    GradientStops =
                    {
                        new GradientStop { Color = glowColor, Offset = 0.0 },
                        new GradientStop { Color = Color.FromArgb(0, glowColor.R, glowColor.G, glowColor.B), Offset = 1.0 },
                    },
                },
            });
        }
        iconStage.Children.Add(DFDeviceIcons.Create(
            _state.LocalDeviceName,
            92,
            preferWindows: true,
            statusDotBrush: paused ? null : DFTheme.Brush("DFSuccessBrush")));
        rightStack.Children.Add(iconStage);
        rightStack.Children.Add(new TextBlock
        {
            Text = _state.LocalDeviceName,
            FontSize = 12,
            FontWeight = FontWeights.Medium,
            Foreground = DFTheme.Brush("DFPrimaryTextBrush"),
            MaxLines = 1,
            TextTrimming = TextTrimming.CharacterEllipsis,
            HorizontalAlignment = HorizontalAlignment.Center,
        });
        Grid.SetColumn(rightStack, 2);
        row.Children.Add(rightStack);

        return row;
    }

    private UIElement BuildReceiverActionButtons(string role)
    {
        var row = new StackPanel
        {
            Orientation = Orientation.Horizontal,
            Spacing = 10,
            HorizontalAlignment = HorizontalAlignment.Center,
        };

        switch (role)
        {
            case "controlled":
            {
                var closeBtn = new Button
                {
                    Style = DFTheme.Style("DFGlassPillButton"),
                    Content = "关闭控制",
                    MinHeight = 34,
                    Padding = new Thickness(20, 6, 20, 6),
                };
                closeBtn.Click += (_, _) =>
                {
                    _shell.Engine.CloseIncomingControl();
                    _shell.ShowToast("已关闭远程控制");
                    _shell.RefreshNow();
                };
                row.Children.Add(closeBtn);
                break;
            }
            case "controlledPaused":
            {
                var resumeBtn = new Button
                {
                    Style = DFTheme.Style("DFPrimaryCtaButton"),
                    Content = "恢复被控",
                    MinHeight = 34,
                    Padding = new Thickness(20, 6, 20, 6),
                };
                resumeBtn.Click += (_, _) =>
                {
                    _shell.Engine.ResumeIncomingControl();
                    _shell.ShowToast("已恢复接受远程控制");
                    _shell.RefreshNow();
                };
                var takeOverBtn = new Button
                {
                    Style = DFTheme.Style("DFGlassPillButton"),
                    Content = "改由这台 Windows 主控",
                    MinHeight = 34,
                    Padding = new Thickness(18, 6, 18, 6),
                };
                takeOverBtn.Click += (_, _) =>
                {
                    _shell.Engine.EnableLocalController();
                    _shell.ShowToast("已切换为本机主控");
                    _shell.RefreshNow();
                };
                row.Children.Add(resumeBtn);
                row.Children.Add(takeOverBtn);
                break;
            }
            case "controllerSuspended":
            {
                var reclaimBtn = new Button
                {
                    Style = DFTheme.Style("DFPrimaryCtaButton"),
                    Content = "使用此 Windows 作为主控",
                    MinHeight = 36,
                    Padding = new Thickness(20, 7, 20, 7),
                };
                reclaimBtn.Click += (_, _) =>
                {
                    _shell.Engine.EnableLocalController();
                    _shell.ShowToast("已恢复此 Windows 为主控");
                    _shell.RefreshNow();
                };
                row.Children.Add(reclaimBtn);
                break;
            }
            default:
            {
                var enableBtn = new Button
                {
                    Style = DFTheme.Style("DFPrimaryCtaButton"),
                    Content = "在此 Windows 启用主控",
                    MinHeight = 36,
                    Padding = new Thickness(20, 7, 20, 7),
                };
                enableBtn.Click += (_, _) =>
                {
                    _shell.Engine.EnableLocalController();
                    _shell.ShowToast("已在此 Windows 启用主控");
                    _shell.RefreshNow();
                };
                row.Children.Add(enableBtn);
                break;
            }
        }

        return row;
    }

    // =========================================================================
    // MARK: - Active Controller Mode (Header + Interactive 2D Screen Canvas)
    // =========================================================================

    private UIElement BuildControllerView()
    {
        var root = new Grid
        {
            Padding = new Thickness(20, 4, 20, 20),
            RowSpacing = 16,
        };
        root.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        root.RowDefinitions.Add(new RowDefinition { Height = new GridLength(1, GridUnitType.Star) });

        var header = BuildControllerHeader();
        Grid.SetRow(header, 0);
        root.Children.Add(header);

        var canvasCard = BuildScreenCanvasCard();
        Grid.SetRow(canvasCard, 1);
        root.Children.Add(canvasCard);

        return root;
    }

    private FrameworkElement BuildControllerHeader()
    {
        var header = new Grid { ColumnSpacing = 12 };
        header.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        header.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });

        var subtitle = _state.Controlling
            ? $"正在控制 {_state.DisplayPeerName}。将鼠标移回相接边缘或按 Ctrl+Alt+Esc 可返回本机。"
            : "拖动屏幕以匹配实际摆放位置；鼠标移出相接边缘即可无缝跨屏。";

        var left = new StackPanel { Spacing = 3, VerticalAlignment = VerticalAlignment.Center };
        left.Children.Add(new TextBlock
        {
            Text = "当前屏幕排布",
            FontSize = 15,
            FontWeight = FontWeights.SemiBold,
            Foreground = DFTheme.Brush("DFPrimaryTextBrush"),
        });
        left.Children.Add(new TextBlock
        {
            Text = subtitle,
            FontSize = 12,
            Foreground = DFTheme.Brush("DFSecondaryTextBrush"),
            MaxLines = 1,
            TextTrimming = TextTrimming.CharacterEllipsis,
        });
        Grid.SetColumn(left, 0);
        header.Children.Add(left);

        var actions = new StackPanel
        {
            Orientation = Orientation.Horizontal,
            Spacing = 8,
            VerticalAlignment = VerticalAlignment.Center,
        };

        if (_state.Controlling)
        {
            var returnBtn = new Button
            {
                Style = DFTheme.Style("DFGlassPillButton"),
                Content = "返回本机",
                MinHeight = 32,
                Padding = new Thickness(14, 5, 14, 5),
                FontSize = 12.5,
            };
            returnBtn.Click += (_, _) =>
            {
                _shell.Engine.ReturnToLocal();
                _shell.ShowToast("已返回本机");
                _shell.RefreshNow();
            };
            actions.Children.Add(returnBtn);
        }

        var stopBtn = new Button
        {
            Style = DFTheme.Style("DFGlassPillButton"),
            Content = "结束主控",
            MinHeight = 32,
            Padding = new Thickness(14, 5, 14, 5),
            FontSize = 12.5,
        };
        stopBtn.Click += (_, _) =>
        {
            _shell.Engine.StopLocalController();
            _shell.ShowToast("已结束本机主控");
            _shell.RefreshNow();
        };
        actions.Children.Add(stopBtn);
        actions.Children.Add(BuildNetworkPill());

        // "+ 添加屏幕" Primary pill with Flyout popover
        var addContent = new StackPanel
        {
            Orientation = Orientation.Horizontal,
            Spacing = 6,
            VerticalAlignment = VerticalAlignment.Center,
        };
        addContent.Children.Add(DFIcons.Make(DFIconKind.Plus, 13, DFTheme.Brush("DFPrimaryCtaFgBrush"), 2.1));
        addContent.Children.Add(new TextBlock
        {
            Text = "添加屏幕",
            FontSize = 12.5,
            FontWeight = FontWeights.Medium,
            Foreground = DFTheme.Brush("DFPrimaryCtaFgBrush"),
            VerticalAlignment = VerticalAlignment.Center,
        });

        var addBtn = new Button
        {
            Style = DFTheme.Style("DFPrimaryCtaButton"),
            Content = addContent,
            MinHeight = 32,
            Padding = new Thickness(14, 5, 14, 5),
            CornerRadius = new CornerRadius(16),
            Flyout = BuildAddScreenFlyout(),
        };
        actions.Children.Add(addBtn);

        Grid.SetColumn(actions, 1);
        header.Children.Add(actions);

        return header;
    }

    private Button BuildNetworkPill()
    {
        var flyout = new Flyout { Placement = FlyoutPlacementMode.BottomEdgeAlignedRight };
        var row = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 6 };
        row.Children.Add(DFIcons.Make(DFIconKind.Laptop, 14, DFTheme.Brush("DFSecondaryTextBrush")));
        var online = _state.Peers.Count(p => p.Connected);
        var count = _state.Peers.Count;
        row.Children.Add(new TextBlock
        {
            Text = count > 0 ? $"{online} / {count} 在线" : _state.Connected ? "已连接" : "设备状态",
            FontSize = 12, VerticalAlignment = VerticalAlignment.Center,
        });
        var pill = new Button
        {
            Content = row, Flyout = flyout, Style = DFTheme.Style("DFGlassPillButton"),
            HorizontalAlignment = HorizontalAlignment.Right, Padding = new Thickness(12, 4, 12, 4),
        };
        ToolTipService.SetToolTip(pill, "查看本机网络与已配对的电脑");
        var scroll = new ScrollViewer { MaxHeight = 390, VerticalScrollBarVisibility = ScrollBarVisibility.Auto };
        flyout.Content = scroll;
        flyout.Opening += (_, _) =>
        {
            var panel = new StackPanel { Spacing = 10, Width = 304, RequestedTheme = ActualTheme };
            panel.Children.Add(new TextBlock { Text = "本机网络", FontSize = 13, FontWeight = FontWeights.SemiBold });
            var addresses = _state.LocalAddresses.Select(a => $"{a.Label}  {a.Address}".Trim()).ToList();
            panel.Children.Add(new TextBlock
            {
                Text = addresses.Count > 0 ? string.Join("\n", addresses) : "暂无可用的局域网地址",
                FontSize = 12, Foreground = DFTheme.Brush("DFSecondaryTextBrush"),
                TextWrapping = TextWrapping.Wrap, IsTextSelectionEnabled = true,
            });
            panel.Children.Add(new Border { Height = 1, Background = DFTheme.Brush("DFDividerBrush") });
            panel.Children.Add(new TextBlock { Text = "已配对的电脑", FontSize = 13, FontWeight = FontWeights.SemiBold });
            if (_state.Peers.Count == 0)
                panel.Children.Add(new TextBlock { Text = "还没有已配对的电脑", FontSize = 12 });
            foreach (var peer in _state.Peers.OrderByDescending(p => p.IsPrimary))
            {
                var entry = new Grid { ColumnSpacing = 8 };
                entry.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
                entry.ColumnDefinitions.Add(new ColumnDefinition());
                entry.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
                entry.Children.Add(DFDeviceIcons.Create(peer.DisplayName, 28));
                var name = new TextBlock
                {
                    Text = peer.DisplayName, FontSize = 13, TextTrimming = TextTrimming.CharacterEllipsis,
                    VerticalAlignment = VerticalAlignment.Center,
                };
                Grid.SetColumn(name, 1);
                entry.Children.Add(name);
                var detail = !peer.Connected ? "离线" : peer.IsPrimary && _state.PeerIncludedInLayout
                    ? (_state.PeerReceiverPaused ? "已暂停接收" : "已加入排布") : "在线";
                var status = new TextBlock
                {
                    Text = detail, FontSize = 11, VerticalAlignment = VerticalAlignment.Center,
                    Foreground = DFTheme.Brush(peer.Connected ? "DFSuccessBrush" : "DFSecondaryTextBrush"),
                };
                Grid.SetColumn(status, 2);
                entry.Children.Add(status);
                panel.Children.Add(entry);
            }
            var devices = new Button
            {
                Style = DFTheme.Style("DFGlassPillButton"), Content = "管理设备",
                HorizontalAlignment = HorizontalAlignment.Stretch,
            };
            devices.Click += (_, _) => { flyout.Hide(); _shell.Navigate(NavPage.Devices); };
            panel.Children.Add(devices);
            scroll.Content = panel;
        };
        return pill;
    }

    private Flyout BuildAddScreenFlyout()
    {
        var flyout = new Flyout { Placement = FlyoutPlacementMode.BottomEdgeAlignedRight };
        var stack = new StackPanel
        {
            Width = 316,
            Spacing = 12,
            RequestedTheme = DFTheme.IsDark ? ElementTheme.Dark : ElementTheme.Light,
        };

        var intro = new StackPanel { Spacing = 3 };
        intro.Children.Add(new TextBlock
        {
            Text = "添加屏幕到排布",
            FontSize = 13.5,
            FontWeight = FontWeights.SemiBold,
            Foreground = DFTheme.Brush("DFPrimaryTextBrush"),
        });
        intro.Children.Add(new TextBlock
        {
            Text = "仅加入排布的设备参与边缘跨屏与键鼠控制，其余设备仍可同步剪贴板。",
            FontSize = 11.5,
            Foreground = DFTheme.Brush("DFSecondaryTextBrush"),
            TextWrapping = TextWrapping.Wrap,
        });
        stack.Children.Add(intro);

        if (!_state.Trusted)
        {
            var emptyRow = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8, Padding = new Thickness(0, 6, 0, 6) };
            emptyRow.Children.Add(DFIcons.Make(DFIconKind.Monitor, 14, DFTheme.Brush("DFSecondaryTextBrush")));
            emptyRow.Children.Add(new TextBlock
            {
                Text = "还没有已配对的设备",
                FontSize = 12.5,
                Foreground = DFTheme.Brush("DFSecondaryTextBrush"),
                VerticalAlignment = VerticalAlignment.Center,
            });
            stack.Children.Add(emptyRow);
        }
        else
        {
            var sectionLabel = _state.PeerIncludedInLayout
                ? (_state.Connected ? "已在排布中" : "已加入但离线")
                : "可添加到排布";
            stack.Children.Add(new TextBlock
            {
                Text = sectionLabel,
                FontSize = 11.5,
                Foreground = DFTheme.Brush("DFTertiaryTextBrush"),
            });

            var peerRow = new Grid { ColumnSpacing = 10, Padding = new Thickness(0, 2, 0, 2) };
            peerRow.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
            peerRow.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
            peerRow.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });

            var iconBox = new Border
            {
                Width = 30,
                Height = 30,
                CornerRadius = new CornerRadius(8),
                Background = _state.Connected ? DFTheme.Brush("DFSuccessSoftBrush") : DFTheme.Brush("DFSubtleSurfaceBrush"),
                Child = DFIcons.Make(DFIconKind.Laptop, 15, _state.Connected ? DFTheme.Brush("DFSuccessBrush") : DFTheme.Brush("DFSecondaryTextBrush")),
            };
            Grid.SetColumn(iconBox, 0);
            peerRow.Children.Add(iconBox);

            var info = new StackPanel { Spacing = 1, VerticalAlignment = VerticalAlignment.Center };
            info.Children.Add(new TextBlock
            {
                Text = _state.DisplayPeerName,
                FontSize = 13,
                FontWeight = FontWeights.Medium,
                Foreground = DFTheme.Brush("DFPrimaryTextBrush"),
                MaxLines = 1,
                TextTrimming = TextTrimming.CharacterEllipsis,
            });
            var statusDesc = _state.Connected
                ? (_state.PeerDisplays.Count > 0 ? $"在线 · {_state.PeerDisplays.Count} 个屏幕" : "在线")
                : "离线 · 上线后自动显示";
            info.Children.Add(new TextBlock
            {
                Text = statusDesc,
                FontSize = 11,
                Foreground = DFTheme.Brush("DFSecondaryTextBrush"),
            });
            Grid.SetColumn(info, 1);
            peerRow.Children.Add(info);

            bool included = _state.PeerIncludedInLayout;
            var toggleBtn = new Button
            {
                Style = DFTheme.Style(included ? "DFSecondaryButton" : "DFPrimaryCtaButton"),
                Content = included ? "移出" : "添加",
                MinHeight = 28,
                Padding = new Thickness(12, 3, 12, 3),
                FontSize = 12,
                VerticalAlignment = VerticalAlignment.Center,
            };
            toggleBtn.Click += (_, _) =>
            {
                _shell.Engine.SetPeerInLayout(!included);
                flyout.Hide();
                _shell.RefreshNow();
            };
            Grid.SetColumn(toggleBtn, 2);
            peerRow.Children.Add(toggleBtn);

            stack.Children.Add(peerRow);
        }

        stack.Children.Add(new Border { Height = 1, Background = DFTheme.Brush("DFDividerBrush") });

        var footerRow = new Grid();
        footerRow.Children.Add(new TextBlock
        {
            Text = "需要配对新电脑？",
            FontSize = 11.5,
            Foreground = DFTheme.Brush("DFSecondaryTextBrush"),
            VerticalAlignment = VerticalAlignment.Center,
        });
        var goDevBtn = new Button
        {
            Style = DFTheme.Style("DFGhostIconButton"),
            HorizontalAlignment = HorizontalAlignment.Right,
            Padding = new Thickness(8, 4, 8, 4),
            MinHeight = 26,
            Content = new TextBlock
            {
                Text = "前往设备页",
                FontSize = 12,
                FontWeight = FontWeights.Medium,
                Foreground = DFTheme.Brush("DFAccentBrush"),
            },
        };
        goDevBtn.Click += (_, _) =>
        {
            flyout.Hide();
            _shell.Navigate(NavPage.Devices);
        };
        footerRow.Children.Add(goDevBtn);
        stack.Children.Add(footerRow);

        flyout.Content = stack;
        return flyout;
    }

    private FrameworkElement BuildScreenCanvasCard()
    {
        var card = new Border
        {
            CornerRadius = new CornerRadius(16),
            Background = DFTheme.Brush("DFCanvasWellBrush"),
            BorderBrush = DFTheme.Brush("DFBorderBrush"),
            BorderThickness = new Thickness(1),
            HorizontalAlignment = HorizontalAlignment.Stretch,
            VerticalAlignment = VerticalAlignment.Stretch,
        };

        var cardGrid = new Grid();
        cardGrid.RowDefinitions.Add(new RowDefinition { Height = new GridLength(1, GridUnitType.Star) });
        cardGrid.RowDefinitions.Add(new RowDefinition { Height = new GridLength(1) });
        cardGrid.RowDefinitions.Add(new RowDefinition { Height = new GridLength(40) });

        // Interactive 2D stage area
        var stageHost = new Grid
        {
            HorizontalAlignment = HorizontalAlignment.Stretch,
            VerticalAlignment = VerticalAlignment.Stretch,
            MinHeight = 360,
        };

        var dotCanvas = new Canvas { IsHitTestVisible = false };
        var screenCanvas = new Canvas();
        var seamCanvas = new Canvas { IsHitTestVisible = false };
        var guideCanvas = new Canvas { IsHitTestVisible = false };

        _activeScreenCanvas = screenCanvas;
        _activeSeamCanvas = seamCanvas;
        _activeGuideCanvas = guideCanvas;

        stageHost.Children.Add(dotCanvas);
        stageHost.Children.Add(screenCanvas);
        stageHost.Children.Add(seamCanvas);
        stageHost.Children.Add(guideCanvas);

        // Top overlay pill (status pill on left)
        var overlayGrid = new Grid
        {
            Padding = new Thickness(14),
            HorizontalAlignment = HorizontalAlignment.Stretch,
            VerticalAlignment = VerticalAlignment.Stretch,
        };
        overlayGrid.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        overlayGrid.RowDefinitions.Add(new RowDefinition { Height = new GridLength(1, GridUnitType.Star) });
        overlayGrid.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });

        var topOverlay = BuildCanvasOverlayHeader();
        topOverlay.IsHitTestVisible = false;
        Grid.SetRow(topOverlay, 0);
        overlayGrid.Children.Add(topOverlay);

        var awaitingBanner = BuildAwaitingPeerBanner();
        if (awaitingBanner is not null)
        {
            Grid.SetRow(awaitingBanner, 2);
            overlayGrid.Children.Add(awaitingBanner);
        }

        stageHost.Children.Add(overlayGrid);

        stageHost.SizeChanged += (_, args) =>
        {
            if (!_isDragging && args.NewSize.Width > 60 && args.NewSize.Height > 60)
            {
                RenderDottedGrid(dotCanvas, args.NewSize.Width, args.NewSize.Height);
                RenderScreenTiles(screenCanvas, seamCanvas, guideCanvas, args.NewSize.Width, args.NewSize.Height, awaitingBanner is not null);
            }
        };

        stageHost.Loaded += (_, _) =>
        {
            if (!_isDragging && stageHost.ActualWidth > 60 && stageHost.ActualHeight > 60)
            {
                RenderDottedGrid(dotCanvas, stageHost.ActualWidth, stageHost.ActualHeight);
                RenderScreenTiles(screenCanvas, seamCanvas, guideCanvas, stageHost.ActualWidth, stageHost.ActualHeight, awaitingBanner is not null);
            }
        };

        Grid.SetRow(stageHost, 0);
        cardGrid.Children.Add(stageHost);

        var divider = new Border { Background = DFTheme.Brush("DFDividerBrush") };
        Grid.SetRow(divider, 1);
        cardGrid.Children.Add(divider);

        var footer = BuildCanvasFooter();
        Grid.SetRow(footer, 2);
        cardGrid.Children.Add(footer);

        card.Child = cardGrid;
        return card;
    }

    private FrameworkElement BuildCanvasOverlayHeader()
    {
        var displays = ResolveDisplays();
        bool hasOnlinePeer = _state.Connected && _state.PeerIncludedInLayout && _state.PeerDisplays.Count > 0;

        var row = new Grid();

        // Left: Status pill
        var pillContent = new StackPanel
        {
            Orientation = Orientation.Horizontal,
            Spacing = 8,
            VerticalAlignment = VerticalAlignment.Center,
        };

        if (hasOnlinePeer)
        {
            // Mini activity track (matching macOS 42x4 bar)
            var track = new Grid { Width = 42, Height = 4, VerticalAlignment = VerticalAlignment.Center };
            track.Children.Add(new Border
            {
                CornerRadius = new CornerRadius(2),
                Background = DFTheme.Brush("DFTrackBgBrush"),
            });
            track.Children.Add(new Border
            {
                Width = _state.Controlling ? 32 : 18,
                HorizontalAlignment = HorizontalAlignment.Left,
                CornerRadius = new CornerRadius(2),
                Background = _state.Controlling
                    ? DFTheme.Brush("DFAccentBrush")
                    : DFTheme.Brush("DFSuccessBrush"),
            });
            pillContent.Children.Add(track);

            pillContent.Children.Add(new TextBlock
            {
                Text = _state.Controlling ? "正在控制" : "键鼠在本机",
                FontSize = 11.5,
                FontWeight = FontWeights.SemiBold,
                Foreground = DFTheme.Brush("DFPrimaryTextBrush"),
                VerticalAlignment = VerticalAlignment.Center,
            });

            var detailDotColor = DFTheme.Brush(_state.Controlling ? "DFAccentBrush" :
                _state.PeerReceiverPaused || !_state.ScreenCrossingEnabled ? "DFWarningBrush" : "DFSuccessBrush");
            var detailRow = new StackPanel
            {
                Orientation = Orientation.Horizontal,
                Spacing = 5,
                VerticalAlignment = VerticalAlignment.Center,
            };
            detailRow.Children.Add(new Ellipse { Width = 6, Height = 6, Fill = detailDotColor });
            detailRow.Children.Add(new TextBlock
            {
                Text = _state.Controlling ? _state.DisplayPeerName :
                    _state.PeerReceiverPaused ? "对端已暂停" : _state.ScreenCrossingEnabled ? "跨屏已开启" : "跨屏已关闭",
                MaxWidth = 154,
                TextTrimming = TextTrimming.CharacterEllipsis,
                FontSize = 11.5,
                FontWeight = FontWeights.Medium,
                Foreground = detailDotColor,
                VerticalAlignment = VerticalAlignment.Center,
            });
            pillContent.Children.Add(detailRow);
        }
        else
        {
            pillContent.Children.Add(new Ellipse
            {
                Width = 6,
                Height = 6,
                Fill = DFTheme.Brush("DFAccentBrush"),
            });
            int onlineCount = Math.Max(1, displays.Count(d => !d.Offline));
            pillContent.Children.Add(new TextBlock
            {
                Text = $"{onlineCount} 个屏幕 · 本机",
                FontSize = 11.5,
                FontWeight = FontWeights.SemiBold,
                Foreground = DFTheme.Brush("DFPrimaryTextBrush"),
                VerticalAlignment = VerticalAlignment.Center,
            });
        }

        var leftPill = new Border
        {
            HorizontalAlignment = HorizontalAlignment.Left,
            Padding = new Thickness(12, 6, 12, 6),
            CornerRadius = new CornerRadius(14),
            Background = DFTheme.Brush("DFControlPillBgBrush"),
            BorderBrush = DFTheme.Brush("DFBorderBrush"),
            BorderThickness = new Thickness(1),
            Child = pillContent,
        };
        row.Children.Add(leftPill);
        var hint = new Border
        {
            Padding = new Thickness(12, 6, 12, 6), CornerRadius = new CornerRadius(14),
            HorizontalAlignment = HorizontalAlignment.Right, Background = DFTheme.Brush("DFControlPillBgBrush"),
            BorderThickness = new Thickness(1), BorderBrush = DFTheme.Brush("DFBorderBrush"),
            Child = new TextBlock
            {
                Text = "拖动远端屏幕以匹配实际摆放位置", FontSize = 11,
                Foreground = DFTheme.Brush("DFSecondaryTextBrush"),
            },
        };
        row.Children.Add(hint);
        row.SizeChanged += (_, e) => hint.Visibility = hasOnlinePeer && e.NewSize.Width >= 570
            ? Visibility.Visible : Visibility.Collapsed;

        return row;
    }

    private FrameworkElement? BuildAwaitingPeerBanner()
    {
        bool hasOnlineIncluded = _state.Connected && _state.PeerIncludedInLayout && _state.PeerDisplays.Count > 0;
        if (hasOnlineIncluded) return null;

        string message;
        string actionText;
        Action action;

        if (!_state.Trusted)
        {
            message = "还没有已配对的电脑，配对后即可添加屏幕";
            actionText = "前往设备";
            action = () => _shell.Navigate(NavPage.Devices);
        }
        else if (!_state.PeerIncludedInLayout)
        {
            message = $"将「{_state.DisplayPeerName}」加入屏幕排布";
            actionText = "添加屏幕";
            action = () =>
            {
                _shell.Engine.SetPeerInLayout(true);
                _shell.RefreshNow();
            };
        }
        else
        {
            message = _state.Connected ? $"正在等待「{_state.DisplayPeerName}」的屏幕信息" :
                $"「{_state.DisplayPeerName}」目前离线，连接后将显示屏幕";
            actionText = "前往设备";
            action = () => _shell.Navigate(NavPage.Devices);
        }

        var row = new StackPanel
        {
            Orientation = Orientation.Horizontal,
            Spacing = 10,
            VerticalAlignment = VerticalAlignment.Center,
        };
        row.Children.Add(DFIcons.Make(DFIconKind.Monitor, 14, DFTheme.Brush("DFSecondaryTextBrush")));
        row.Children.Add(new TextBlock
        {
            Text = message,
            MaxWidth = 340,
            TextTrimming = TextTrimming.CharacterEllipsis,
            FontSize = 12,
            Foreground = DFTheme.Brush("DFPrimaryTextBrush"),
            VerticalAlignment = VerticalAlignment.Center,
        });
        var btn = new Button
        {
            Style = DFTheme.Style("DFSecondaryButton"),
            Content = actionText,
            MinHeight = 26,
            Padding = new Thickness(11, 3, 11, 3),
            FontSize = 11.5,
        };
        btn.Click += (_, _) => action();
        row.Children.Add(btn);

        return new Border
        {
            HorizontalAlignment = HorizontalAlignment.Left,
            Padding = new Thickness(13, 8, 13, 8),
            CornerRadius = new CornerRadius(12),
            Background = DFTheme.Brush("DFControlPillBgBrush"),
            BorderBrush = DFTheme.Brush("DFBorderBrush"),
            BorderThickness = new Thickness(1),
            Child = row,
        };
    }

    private string SessionSummary() => !_state.Connected ? (_state.Trusted ? "未连接" : "未配对") :
        _state.PingRttMs < 0 ? "会话就绪" : _state.PingRttMs == 0 ? "会话就绪 · <1 ms" : $"会话就绪 · {_state.PingRttMs} ms";

    private FrameworkElement BuildCanvasFooter()
    {
        var footer = new Grid
        {
            Padding = new Thickness(16, 0, 16, 0),
            Background = DFTheme.Brush("DFCardBackgroundBrush"),
        };

        var left = new StackPanel
        {
            Orientation = Orientation.Horizontal,
            Spacing = 7,
            VerticalAlignment = VerticalAlignment.Center,
        };
        left.Children.Add(DFIcons.Make(DFIconKind.Keyboard, 13, DFTheme.Brush("DFSecondaryTextBrush")));
        left.Children.Add(new TextBlock
        {
            Text = _state.Controlling
                ? "返回本机：边缘移回 或 Ctrl+Alt+Esc"
                : "边缘相接处即为真实跨屏通道 · 紧急返回：Ctrl+Alt+Esc",
            FontSize = 11.5,
            Foreground = DFTheme.Brush("DFSecondaryTextBrush"),
            VerticalAlignment = VerticalAlignment.Center,
        });
        footer.Children.Add(left);

        var badge = new Border
        {
            HorizontalAlignment = HorizontalAlignment.Right,
            VerticalAlignment = VerticalAlignment.Center,
            Padding = new Thickness(9, 4, 9, 4),
            CornerRadius = new CornerRadius(10),
            Background = _state.Connected ? DFTheme.Brush("DFSuccessSoftBrush") : DFTheme.Brush("DFSubtleSurfaceBrush"),
            Child = _sessionBadge = new TextBlock
            {
                Text = SessionSummary(),
                FontSize = 11,
                FontWeight = FontWeights.Medium,
                Foreground = _state.Connected ? DFTheme.Brush("DFSuccessBrush") : DFTheme.Brush("DFSecondaryTextBrush"),
            },
        };
        footer.Children.Add(badge);

        return footer;
    }

    // =========================================================================
    // MARK: - 2D Dotted Canvas + Flush Edge-to-Edge Tiles + Magnetic Drag
    // =========================================================================

    private List<LayoutDisplayInfo> ResolveDisplays()
    {
        if (_state.ScreenLayout?.Displays is { Count: > 0 } layoutDisplays)
        {
            return layoutDisplays;
        }
        // Fallback when layout hasn't populated yet
        if (_state.LocalDisplays.Count > 0)
        {
            return _state.LocalDisplays.Select(d => new LayoutDisplayInfo
            {
                DeviceFingerprint = _state.LocalFingerprint,
                DisplayId = d.Id,
                Name = d.Name,
                DeviceLabel = _state.LocalDeviceName,
                IsLocal = true,
                X = d.X,
                Y = d.Y,
                Width = d.Width,
                Height = d.Height,
                NativeWidth = d.Width,
                NativeHeight = d.Height,
            }).ToList();
        }
        return new List<LayoutDisplayInfo>
        {
            new()
            {
                DeviceFingerprint = "local",
                DisplayId = "DISPLAY1",
                Name = "DISPLAY1",
                DeviceLabel = _state.LocalDeviceName,
                IsLocal = true,
                X = 0,
                Y = 0,
                Width = 1920,
                Height = 1080,
                NativeWidth = 1920,
                NativeHeight = 1080,
            },
        };
    }

    private static void RenderDottedGrid(Canvas canvas, double width, double height)
    {
        canvas.Children.Clear();
        const double step = 22.0;
        var brush = DFTheme.Brush("DFCanvasDotBrush");
        for (double y = 14; y < height - 6; y += step)
        {
            for (double x = 14; x < width - 6; x += step)
            {
                var dot = new Ellipse { Width = 2.2, Height = 2.2, Fill = brush };
                Canvas.SetLeft(dot, x);
                Canvas.SetTop(dot, y);
                canvas.Children.Add(dot);
            }
        }
    }

    private (double Scale, double OriginX, double OriginY) ComputeViewport(
        List<LayoutDisplayInfo> displays, double width, double height, bool hasBottomBanner)
    {
        double minX = displays.Min(d => d.X);
        double minY = displays.Min(d => d.Y);
        double maxX = displays.Max(d => d.X + d.Width);
        double maxY = displays.Max(d => d.Y + d.Height);
        double unionW = Math.Max(1.0, maxX - minX);
        double unionH = Math.Max(1.0, maxY - minY);

        double topInset = 56;
        double bottomInset = hasBottomBanner ? 68 : 28;
        double sideInset = 40;

        double availW = Math.Max(120, width - sideInset * 2);
        double availH = Math.Max(120, height - topInset - bottomInset);

        double rawScale = Math.Min(availW / unionW, availH / unionH);
        double maxSingleScale = displays.Count == 1 ? 0.24 : 0.40;
        double scale = Math.Max(0.02, Math.Min(rawScale, maxSingleScale));

        double renderedW = unionW * scale;
        double renderedH = unionH * scale;
        double originX = sideInset + (availW - renderedW) / 2.0 - minX * scale;
        double originY = topInset + (availH - renderedH) / 2.0 - minY * scale;
        return (scale, originX, originY);
    }

    private void RenderScreenTiles(
        Canvas screenCanvas,
        Canvas seamCanvas,
        Canvas guideCanvas,
        double width,
        double height,
        bool hasBottomBanner)
    {
        screenCanvas.Children.Clear();
        seamCanvas.Children.Clear();
        guideCanvas.Children.Clear();
        _remoteTileRefs.Clear();

        var displays = ResolveDisplays();
        if (displays.Count == 0) return;

        var (scale, originX, originY) = ComputeViewport(displays, width, height, hasBottomBanner);
        int localCount = displays.Count(d => d.IsLocal);
        int remoteCount = displays.Count(d => !d.IsLocal);

        foreach (var d in displays)
        {
            bool showDisplayName = d.IsLocal ? localCount > 1 : remoteCount > 1;
            var tile = BuildDisplayTile(d, scale, originX, originY, showDisplayName);
            double left = d.X * scale + originX;
            double top = d.Y * scale + originY;
            Canvas.SetLeft(tile, left);
            Canvas.SetTop(tile, top);
            Canvas.SetZIndex(tile, d.IsLocal ? 1 : 2);
            screenCanvas.Children.Add(tile);

            if (!d.IsLocal)
            {
                _remoteTileRefs.Add((tile, d));
            }
        }

        // Render glowing seam lines along every touching cross-device seam
        if (_state.ScreenLayout?.Seams is { Count: > 0 } seams)
        {
            var seamBrush = _state.Controlling || _state.Connected
                ? DFTheme.Brush("DFAccentBrush")
                : DFTheme.Brush("DFBorderBrush");

            foreach (var s in seams)
            {
                var glowColor = _state.Connected
                    ? Color.FromArgb(110, 50, 118, 243)
                    : Color.FromArgb(45, 130, 140, 160);

                if (s.Vertical)
                {
                    double x = s.SeamCoord * scale + originX;
                    double y1 = s.Low * scale + originY + 8;
                    double y2 = s.High * scale + originY - 8;
                    if (y2 <= y1) continue;

                    var halo = new Border
                    {
                        Width = 8,
                        Height = y2 - y1,
                        CornerRadius = new CornerRadius(4),
                        Background = new SolidColorBrush(glowColor),
                    };
                    Canvas.SetLeft(halo, x - 4);
                    Canvas.SetTop(halo, y1);
                    seamCanvas.Children.Add(halo);

                    var core = new Border
                    {
                        Width = 2.5,
                        Height = y2 - y1,
                        CornerRadius = new CornerRadius(1.25),
                        Background = seamBrush,
                    };
                    Canvas.SetLeft(core, x - 1.25);
                    Canvas.SetTop(core, y1);
                    seamCanvas.Children.Add(core);
                }
                else
                {
                    double y = s.SeamCoord * scale + originY;
                    double x1 = s.Low * scale + originX + 8;
                    double x2 = s.High * scale + originX - 8;
                    if (x2 <= x1) continue;

                    var halo = new Border
                    {
                        Width = x2 - x1,
                        Height = 8,
                        CornerRadius = new CornerRadius(4),
                        Background = new SolidColorBrush(glowColor),
                    };
                    Canvas.SetLeft(halo, x1);
                    Canvas.SetTop(halo, y - 4);
                    seamCanvas.Children.Add(halo);

                    var core = new Border
                    {
                        Width = x2 - x1,
                        Height = 2.5,
                        CornerRadius = new CornerRadius(1.25),
                        Background = seamBrush,
                    };
                    Canvas.SetLeft(core, x1);
                    Canvas.SetTop(core, y - 1.25);
                    seamCanvas.Children.Add(core);
                }
            }
        }
    }

    private FrameworkElement BuildDisplayTile(
        LayoutDisplayInfo d,
        double scale,
        double originX,
        double originY,
        bool showDisplayName)
    {
        double w = Math.Max(48, d.Width * scale);
        double h = Math.Max(36, d.Height * scale);
        bool dimmed = (_state.Controlling && d.IsLocal) || d.Offline;
        var innerCornerRadius = new CornerRadius(d.Controlling ? 8 : 9);

        var tileGrid = new Grid();

        // 1. Wallpaper or rich fallback macOS-style artwork gradient
        string? wallPath = d.IsLocal
            ? _state.LocalWallpaperPath
            : (_state.RemoteWallpapers.TryGetValue(d.DisplayId, out var rp) ? rp : null);
        var wallpaperImg = LoadWallpaperImage(wallPath, _state.WallpaperRevision);

        if (wallpaperImg is not null)
        {
            tileGrid.Children.Add(new Border
            {
                CornerRadius = innerCornerRadius,
                Background = new ImageBrush
                {
                    ImageSource = wallpaperImg,
                    Stretch = Stretch.UniformToFill,
                    AlignmentX = AlignmentX.Center,
                    AlignmentY = AlignmentY.Center,
                },
                IsHitTestVisible = false,
            });
        }
        else
        {
            tileGrid.Children.Add(BuildFallbackWallpaperArtwork(d.IsLocal, d.Offline, innerCornerRadius));
        }

        // Offline dim veil
        if (d.Offline)
        {
            tileGrid.Children.Add(new Border
            {
                CornerRadius = innerCornerRadius,
                Background = new SolidColorBrush(Color.FromArgb(95, 16, 18, 24)),
                IsHitTestVisible = false,
            });
        }

        // Bottom subtle readability scrim (matching InputPage.swift:1025)
        tileGrid.Children.Add(new Border
        {
            CornerRadius = innerCornerRadius,
            IsHitTestVisible = false,
            Background = new LinearGradientBrush
            {
                StartPoint = new Point(0.5, 0.45),
                EndPoint = new Point(0.5, 1.0),
                GradientStops =
                {
                    new GradientStop { Color = Color.FromArgb(0, 0, 0, 0), Offset = 0.0 },
                    new GradientStop { Color = Color.FromArgb(115, 0, 0, 0), Offset = 1.0 },
                },
            },
        });

        // Bottom-left frosted dark info pill (matching shipping macOS DisplayTile)
        var titleText = showDisplayName
            ? $"{d.DeviceLabel} · {d.Name}"
            : (d.IsLocal ? $"这台 Windows（{d.DeviceLabel}）" : d.DeviceLabel);
        if (w < 210 && d.IsLocal) titleText = "这台 Windows";

        var dotColor = d.IsLocal
            ? DFTheme.Brush("DFAccentBrush")
            : (d.Offline ? new SolidColorBrush(Color.FromArgb(180, 160, 168, 182)) : DFTheme.Brush("DFSuccessBrush"));

        var pillRow = new StackPanel
        {
            Orientation = Orientation.Horizontal,
            Spacing = 6,
            VerticalAlignment = VerticalAlignment.Center,
        };
        pillRow.Children.Add(DFIcons.Make(
            d.Width > 1800 ? DFIconKind.Monitor : DFIconKind.Laptop,
            12,
            new SolidColorBrush(Color.FromArgb(230, 255, 255, 255)),
            1.8));
        pillRow.Children.Add(new Ellipse { Width = 6, Height = 6, Fill = dotColor });

        var labelStack = new StackPanel { Spacing = 1 };
        labelStack.Children.Add(new TextBlock
        {
            Text = titleText,
            FontSize = 11.5,
            FontWeight = FontWeights.SemiBold,
            Foreground = new SolidColorBrush(Colors.White),
            MaxLines = 1,
            TextTrimming = TextTrimming.CharacterEllipsis,
            MaxWidth = Math.Max(60, w - 58),
        });
        labelStack.Children.Add(new TextBlock
        {
            Text = $"{Math.Round(d.Width):0} × {Math.Round(d.Height):0} pt",
            FontSize = 10,
            Foreground = new SolidColorBrush(Color.FromArgb(205, 232, 236, 244)),
        });
        pillRow.Children.Add(labelStack);

        tileGrid.Children.Add(new Border
        {
            HorizontalAlignment = HorizontalAlignment.Left,
            VerticalAlignment = VerticalAlignment.Bottom,
            Margin = new Thickness(9),
            Padding = new Thickness(9, 5, 10, 5),
            CornerRadius = new CornerRadius(9),
            Background = new SolidColorBrush(Color.FromArgb(158, 16, 18, 24)),
            BorderBrush = new SolidColorBrush(Color.FromArgb(46, 255, 255, 255)),
            BorderThickness = new Thickness(0.8),
            IsHitTestVisible = false,
            Child = pillRow,
        });

        // Top-right badge ("离线" or "控制中")
        if (d.Offline)
        {
            tileGrid.Children.Add(new Border
            {
                HorizontalAlignment = HorizontalAlignment.Right,
                VerticalAlignment = VerticalAlignment.Top,
                Margin = new Thickness(8),
                Padding = new Thickness(9, 4, 9, 4),
                CornerRadius = new CornerRadius(11),
                Background = new SolidColorBrush(Color.FromArgb(155, 16, 18, 24)),
                IsHitTestVisible = false,
                Child = new TextBlock
                {
                    Text = "离线",
                    FontSize = 10.5,
                    FontWeight = FontWeights.SemiBold,
                    Foreground = new SolidColorBrush(Color.FromArgb(230, 255, 255, 255)),
                },
            });
        }
        else if (d.Controlling)
        {
            tileGrid.Children.Add(new Border
            {
                HorizontalAlignment = HorizontalAlignment.Right,
                VerticalAlignment = VerticalAlignment.Top,
                Margin = new Thickness(8),
                Padding = new Thickness(9, 4, 9, 4),
                CornerRadius = new CornerRadius(11),
                Background = DFTheme.Brush("DFAccentBrush"),
                IsHitTestVisible = false,
                Child = new TextBlock
                {
                    Text = "控制中",
                    FontSize = 10.5,
                    FontWeight = FontWeights.SemiBold,
                    Foreground = new SolidColorBrush(Colors.White),
                },
            });
        }

        // Clip inside rounded frame with crisp border
        var outer = new Border
        {
            Width = w,
            Height = h,
            CornerRadius = new CornerRadius(10),
            BorderBrush = d.Controlling
                ? DFTheme.Brush("DFAccentBrush")
                : new SolidColorBrush(DFTheme.IsDark
                    ? Color.FromArgb(72, 255, 255, 255)
                    : Color.FromArgb(52, 20, 26, 38)),
            BorderThickness = new Thickness(d.Controlling ? 2.2 : 1.1),
            Background = new SolidColorBrush(Color.FromArgb(255, 24, 28, 38)),
            Opacity = dimmed ? 0.68 : 1.0,
            Child = tileGrid,
        };

        // Remote display tiles are draggable + right-clickable to remove from layout
        if (!d.IsLocal)
        {
            var menu = new MenuFlyout();
            var removeItem = new MenuFlyoutItem { Text = "移出屏幕排布" };
            removeItem.Click += (_, _) =>
            {
                _shell.Engine.SetPeerInLayout(false);
                _shell.ShowToast($"已将 {_state.DisplayPeerName} 移出屏幕排布");
                _shell.RefreshNow();
            };
            menu.Items.Add(removeItem);
            outer.ContextFlyout = menu;

            var peerKey = _state.ActivePeerKey;
            var layoutRevision = _state.LayoutRevision;
            outer.PointerPressed += (sender, e) =>
            {
                var pt = e.GetCurrentPoint(outer);
                if (!pt.Properties.IsLeftButtonPressed || _activeScreenCanvas is null) return;

                if (_isDragging || !outer.CapturePointer(e.Pointer)) return;
                _isDragging = true;
                _pendingRebuildAfterDrag = false;
                _dragCaptureElement = outer;
                _dragStartPt = e.GetCurrentPoint(_activeScreenCanvas).Position;
                _dragScale = scale;
                _dragOriginX = originX;
                _dragOriginY = originY;
                _dragLastRawDx = 0;
                _dragLastRawDy = 0;
                _dragSnap = new SnapPreviewResult();

                Canvas.SetZIndex(outer, 20);
                if (_activeSeamCanvas is not null) _activeSeamCanvas.Visibility = Visibility.Collapsed;
                e.Handled = true;
            };

            outer.PointerMoved += (sender, e) =>
            {
                if (!_isDragging || !ReferenceEquals(_dragCaptureElement, outer) || _activeScreenCanvas is null) return;
                var cur = e.GetCurrentPoint(_activeScreenCanvas).Position;
                double rawDx = (cur.X - _dragStartPt.X) / Math.Max(0.001, _dragScale);
                double rawDy = (cur.Y - _dragStartPt.Y) / Math.Max(0.001, _dragScale);
                _dragLastRawDx = rawDx;
                _dragLastRawDy = rawDy;

                double magnet = 16.0 / Math.Max(0.001, _dragScale);
                _dragSnap = _shell.Engine.PreviewMovePeer(rawDx, rawDy, magnet);

                double appliedDx = _dragSnap.Snapped ? _dragSnap.Dx : rawDx;
                double appliedDy = _dragSnap.Snapped ? _dragSnap.Dy : rawDy;

                foreach (var (rTile, rInfo) in _remoteTileRefs)
                {
                    Canvas.SetLeft(rTile, (rInfo.X + appliedDx) * _dragScale + _dragOriginX);
                    Canvas.SetTop(rTile, (rInfo.Y + appliedDy) * _dragScale + _dragOriginY);
                }

                RenderSnapGuides(_dragSnap);
                e.Handled = true;
            };

            void FinishDrag(PointerRoutedEventArgs e, bool commit)
            {
                if (!_isDragging || !ReferenceEquals(_dragCaptureElement, outer)) return;
                _isDragging = false;
                _dragCaptureElement = null;
                outer.ReleasePointerCapture(e.Pointer);
                _dragStatus = null;
                if (_activeGuideCanvas is not null) _activeGuideCanvas.Children.Clear();
                if (_activeSeamCanvas is not null) _activeSeamCanvas.Visibility = Visibility.Visible;

                double movedPx = double.Hypot(_dragLastRawDx * _dragScale, _dragLastRawDy * _dragScale);
                if (commit && movedPx >= 3.0 && _state.ActivePeerKey == peerKey &&
                    _state.LayoutRevision == layoutRevision && _state.InputRoleState == "activeController")
                {
                    double finalDx = _dragSnap.Snapped ? _dragSnap.Dx : _dragLastRawDx;
                    double finalDy = _dragSnap.Snapped ? _dragSnap.Dy : _dragLastRawDy;
                    _shell.Engine.MovePeerLayout(finalDx, finalDy);
                    _shell.RefreshNow();
                    if (_pendingRebuildAfterDrag) Rebuild();
                }
                else
                {
                    Rebuild();
                }
                _pendingRebuildAfterDrag = false;
                e.Handled = true;
            }

            outer.PointerReleased += (_, e) => FinishDrag(e, commit: true);
            outer.PointerCanceled += (_, e) => FinishDrag(e, commit: false);
            outer.PointerCaptureLost += (_, e) => FinishDrag(e, commit: false);
        }

        return outer;
    }

    private void RenderSnapGuides(SnapPreviewResult snap)
    {
        if (_activeGuideCanvas is null || _activeScreenCanvas is null) return;
        _activeGuideCanvas.Children.Clear();
        var message = snap.Snapped ? "已贴合边缘 · 松手保存位置" : "松手后自动贴合最近边缘";
        if (_dragStatus == null || (string)_dragStatus.Tag != message)
        {
            _dragStatus = DFTheme.MakeStatusPill(message, snap.Snapped ? "DFAccentBrush" : "DFWarningBrush",
                "DFControlPillBgBrush", "DFPrimaryTextBrush");
            _dragStatus.Tag = message;
            _dragStatus.Measure(new Size(double.PositiveInfinity, double.PositiveInfinity));
        }
        Canvas.SetLeft(_dragStatus, (_activeScreenCanvas.ActualWidth - _dragStatus.DesiredSize.Width) / 2);
        Canvas.SetTop(_dragStatus, _activeScreenCanvas.ActualHeight - _dragStatus.DesiredSize.Height - 14);
        Canvas.SetZIndex(_dragStatus, 1);
        _activeGuideCanvas.Children.Add(_dragStatus);
        if (!snap.Snapped) return;

        double w = _activeScreenCanvas.ActualWidth;
        double h = _activeScreenCanvas.ActualHeight;
        var brush = DFTheme.Brush("DFAccentBrush");

        if (snap.GuideX.HasValue)
        {
            double gx = snap.GuideX.Value * _dragScale + _dragOriginX;
            _activeGuideCanvas.Children.Add(new Line
            {
                X1 = gx,
                Y1 = 16,
                X2 = gx,
                Y2 = Math.Max(16, h - 16),
                Stroke = brush,
                StrokeThickness = 1.4,
                StrokeDashArray = new DoubleCollection { 4, 4 },
            });
        }
        if (snap.GuideY.HasValue)
        {
            double gy = snap.GuideY.Value * _dragScale + _dragOriginY;
            _activeGuideCanvas.Children.Add(new Line
            {
                X1 = 16,
                Y1 = gy,
                X2 = Math.Max(16, w - 16),
                Y2 = gy,
                Stroke = brush,
                StrokeThickness = 1.4,
                StrokeDashArray = new DoubleCollection { 4, 4 },
            });
        }
    }

    private static UIElement BuildFallbackWallpaperArtwork(
        bool isLocal,
        bool offline,
        CornerRadius cornerRadius)
    {
        var inner = new Grid { IsHitTestVisible = false };
        var bg = new Border
        {
            CornerRadius = cornerRadius,
            IsHitTestVisible = false,
        };
        if (offline)
        {
            bg.Background = new LinearGradientBrush
            {
                StartPoint = new Point(0, 0),
                EndPoint = new Point(1, 1),
                GradientStops =
                {
                    new GradientStop { Color = Color.FromArgb(255, 62, 68, 82), Offset = 0.0 },
                    new GradientStop { Color = Color.FromArgb(255, 38, 42, 52), Offset = 1.0 },
                },
            };
            return bg;
        }

        // Rich layered wallpaper gradient (blue-indigo bloom for Windows, macOS teal-violet sunset for Mac)
        bg.Background = isLocal
            ? new LinearGradientBrush
            {
                StartPoint = new Point(0, 0),
                EndPoint = new Point(1, 1),
                GradientStops =
                {
                    new GradientStop { Color = Color.FromArgb(255, 24, 58, 138), Offset = 0.0 },
                    new GradientStop { Color = Color.FromArgb(255, 42, 108, 224), Offset = 0.52 },
                    new GradientStop { Color = Color.FromArgb(255, 18, 34, 86), Offset = 1.0 },
                },
            }
            : new LinearGradientBrush
            {
                StartPoint = new Point(0, 0),
                EndPoint = new Point(1, 1),
                GradientStops =
                {
                    new GradientStop { Color = Color.FromArgb(255, 22, 82, 114), Offset = 0.0 },
                    new GradientStop { Color = Color.FromArgb(255, 48, 128, 152), Offset = 0.45 },
                    new GradientStop { Color = Color.FromArgb(255, 92, 62, 138), Offset = 0.82 },
                    new GradientStop { Color = Color.FromArgb(255, 34, 28, 66), Offset = 1.0 },
                },
            };
        inner.Children.Add(bg);

        var glowColor = isLocal
            ? Color.FromArgb(95, 132, 198, 255)
            : Color.FromArgb(95, 255, 196, 132);
        inner.Children.Add(new Border
        {
            CornerRadius = cornerRadius,
            Background = new RadialGradientBrush
            {
                Center = new Point(0.68, 0.34),
                GradientOrigin = new Point(0.68, 0.34),
                RadiusX = 0.65,
                RadiusY = 0.65,
                GradientStops =
                {
                    new GradientStop { Color = glowColor, Offset = 0.0 },
                    new GradientStop { Color = Color.FromArgb(0, glowColor.R, glowColor.G, glowColor.B), Offset = 1.0 },
                },
            },
        });
        return inner;
    }

    private BitmapImage? LoadWallpaperImage(string? path, long revision)
    {
        if (string.IsNullOrWhiteSpace(path) || !File.Exists(path)) return null;
        if (_wallpaperCache.TryGetValue(path, out var cached) && cached.Rev == revision)
        {
            return cached.Img;
        }
        try
        {
            var bmp = new BitmapImage
            {
                CreateOptions = BitmapCreateOptions.IgnoreImageCache,
                DecodePixelWidth = 480,
                UriSource = new Uri(path),
            };
            _wallpaperCache[path] = (revision, bmp);
            return bmp;
        }
        catch
        {
            return null;
        }
    }

    private static UIElement MakeStatusPill(string text, string tone)
    {
        var (bgKey, fgKey) = tone switch
        {
            "success" => ("DFSuccessSoftBrush", "DFSuccessBrush"),
            "warning" => ("DFWarningSoftBrush", "DFWarningBrush"),
            _ => ("DFSubtleSurfaceBrush", "DFSecondaryTextBrush"),
        };

        var row = new StackPanel
        {
            Orientation = Orientation.Horizontal,
            Spacing = 6,
            VerticalAlignment = VerticalAlignment.Center,
        };
        row.Children.Add(new Ellipse
        {
            Width = 6,
            Height = 6,
            Fill = DFTheme.Brush(fgKey),
        });
        row.Children.Add(new TextBlock
        {
            Text = text,
            FontSize = 12,
            FontWeight = FontWeights.Medium,
            Foreground = DFTheme.Brush(fgKey),
        });

        return new Border
        {
            HorizontalAlignment = HorizontalAlignment.Center,
            Padding = new Thickness(12, 5, 12, 5),
            CornerRadius = new CornerRadius(13),
            Background = DFTheme.Brush(bgKey),
            Child = row,
        };
    }
}
