using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using Microsoft.UI;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Controls.Primitives;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Media.Imaging;
using Microsoft.UI.Xaml.Shapes;
using Windows.Foundation;
using Windows.UI;
using ProjectionKind = DeskFuse.Windows.NativeBridge.ProjectionKind;
using VirtualKey = Windows.System.VirtualKey;

namespace DeskFuse.Windows;

public sealed class InputPage : Grid, IRefreshablePage
{
    private readonly IAppShell _shell;
    private EngineState _state = new();

    private readonly Dictionary<string, (long Rev, BitmapImage Img)> _wallpaperCache = new();
    private bool _isDragging;
    private bool _pendingRebuildAfterDrag;

    // Moving and resizing share one pointer capture and defer state-driven redraws.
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
    private bool _resizeLocal;
    private Canvas? _resizeHandles;
    private Button? _scalePicker;
    private TextBlock? _sessionBadge;
    private Border? _dragStatus;
    private readonly Microsoft.UI.Dispatching.DispatcherQueueTimer _projectionTimer;
    private readonly record struct PreviewFrame(ProjectionKind Kind, bool Local, double X, double Y, int Corner, long Revision);
    private PreviewFrame? _projection;
    private PreviewFrame? _lastSent;
    private long _nextRenewal;

    public InputPage(IAppShell shell)
    {
        _shell = shell;
        _projectionTimer = DispatcherQueue.CreateTimer();
        _projectionTimer.Interval = TimeSpan.FromMilliseconds(50);
        _projectionTimer.Tick += (_, _) => SendProjection();
        Unloaded += (_, _) => CancelLayoutEdit();
        Rebuild();
    }

    private void PreviewEdges(PreviewFrame frame)
    {
        if (!CanResizeLayout || _state.PeerReceiverPaused || _state.LayoutRevision != frame.Revision) return;
        _projection = frame;
        if (_projectionTimer.IsRunning) return;
        _lastSent = null;
        SendProjection();
        _projectionTimer.Start();
    }

    private void SendProjection()
    {
        if (_projection is not { } frame) return;
        // Only the latest frame survives a burst of pointer events. Renew a
        // stationary hold independently from the saved layout revision.
        long now = Environment.TickCount64;
        if (_lastSent == frame && now < _nextRenewal) return;
        _shell.Engine.ProjectLayout(frame.Kind, frame.Local, frame.X, frame.Y, frame.Corner, frame.Revision);
        _lastSent = frame;
        _nextRenewal = now + 500;
    }

    private void EndProjection(bool linger)
    {
        _projectionTimer.Stop();
        // Keep the last sent frame until leaving the editor so a navigation
        // or session lock can also revoke a just-released preview.
        if ((_projection ?? _lastSent) is not { } frame) return;
        if (linger) SendProjection();
        _shell.Engine.ProjectLayout(linger ? ProjectionKind.Linger : ProjectionKind.End, false, 0, 0, 0, frame.Revision);
        _projection = null;
        if (!linger) _lastSent = null;
    }

    internal void CancelLayoutEdit()
    {
        EndProjection(false);
        if (!_isDragging) return;
        _isDragging = false;
        var capture = _dragCaptureElement;
        _dragCaptureElement = null;
        capture?.ReleasePointerCaptures();
        _pendingRebuildAfterDrag = false;
        Rebuild();
    }

    public void UpdateState(EngineState state, ClipboardHistoryData history)
    {
        var previous = _state;
        _state = state;
        if (_projection != null && (!CanResizeLayout || state.PeerReceiverPaused ||
            previous.ActivePeerKey != state.ActivePeerKey || previous.LayoutRevision != state.LayoutRevision))
        {
            CancelLayoutEdit();
            return;
        }
        // Keep open popovers, keyboard focus and the wallpaper canvas intact on each ping.
        if (previous.CanControl == state.CanControl && previous.FileDragAvailable == state.FileDragAvailable &&
            previous.HandoffReady == state.HandoffReady &&
            previous.TransferAvailable == state.TransferAvailable &&
            previous.FreeHandoff == state.FreeHandoff && previous.GroupPauseEnabled == state.GroupPauseEnabled &&
            previous.InputEmergencyPaused == state.InputEmergencyPaused && previous.GameActive == state.GameActive &&
            previous.ShareLocalKeyboard == state.ShareLocalKeyboard && previous.ShareLocalMouse == state.ShareLocalMouse &&
            previous.InputRoleState == state.InputRoleState && previous.ActivePeerKey == state.ActivePeerKey &&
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
        Rebuild(focusScale: previous.ActivePeerKey == state.ActivePeerKey &&
            _scalePicker is { FocusState: not FocusState.Unfocused });
    }

    public void OnThemeChanged()
    {
        if (!_isDragging) Rebuild();
        else _pendingRebuildAfterDrag = true;
    }

    private bool ShowsLayout => _state.FreeHandoff || _state.InputRoleState == "activeController";

    private void Rebuild(bool focusScale = false)
    {
        Children.Clear();
        _remoteTileRefs.Clear();
        _activeScreenCanvas = null;
        _activeGuideCanvas = null;
        _activeSeamCanvas = null;
        _resizeHandles = null;
        _scalePicker = null;
        _sessionBadge = null;
        _dragStatus = null;

        if (_state.InputEmergencyPaused || _state.GameActive)
        {
            var pause = new StackPanel { Spacing = 10 };
            pause.Children.Add(DFIcons.Make(DFIconKind.AlertCircle, 26, DFTheme.Brush("DFWarningBrush")));
            pause.Children.Add(new TextBlock
            {
                Text = _state.InputEmergencyPaused ? "键鼠共享已紧急暂停" : "游戏期间已暂停键鼠共享",
                FontSize = 20, FontWeight = FontWeights.SemiBold,
                Foreground = DFTheme.Brush("DFPrimaryTextBrush"), TextAlignment = TextAlignment.Center,
            });
            pause.Children.Add(new TextBlock
            {
                Text = _state.InputEmergencyPaused ? "键鼠操作只在本机生效。其他设备需要分别恢复共享。" :
                    "切出或退出游戏后，将按原设置自动恢复。",
                Foreground = DFTheme.Brush("DFSecondaryTextBrush"), FontSize = 12,
                TextAlignment = TextAlignment.Center, TextWrapping = TextWrapping.Wrap,
            });
            if (_state.InputEmergencyPaused)
            {
                var resume = new Button
                {
                    Content = "恢复本机共享", Style = DFTheme.Style("DFPrimaryCtaButton"),
                    HorizontalAlignment = HorizontalAlignment.Center, Margin = new Thickness(0, 6, 0, 0),
                };
                resume.Click += (_, _) =>
                {
                    _shell.Engine.ResumeInputLocally();
                    _shell.RefreshNow();
                };
                pause.Children.Add(resume);
            }
            Children.Add(new Border
            {
                Style = DFTheme.Style("DFCardBorder"), MaxWidth = 420, Padding = new Thickness(24),
                HorizontalAlignment = HorizontalAlignment.Center, VerticalAlignment = VerticalAlignment.Center,
                Child = pause,
            });
        }
        else if (ShowsLayout)
        {
            var view = BuildControllerView();
            if (focusScale && _scalePicker is { } picker && IsLoaded)
            {
                void FocusPicker(object sender, RoutedEventArgs e)
                {
                    picker.Loaded -= FocusPicker;
                    if (_scalePicker == picker) picker.Focus(FocusState.Programmatic);
                }
                picker.Loaded += FocusPicker;
            }
            Children.Add(view);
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
        if (role is "controlled" or "controlledPaused") return BuildControlledView(role);
        bool suspended = role == "controllerSuspended";

        var cardStack = new StackPanel
        {
            Spacing = 16,
            HorizontalAlignment = HorizontalAlignment.Center,
        };

        cardStack.Children.Add(BuildWaitingStageVisual(suspended));

        var title = suspended ? "本机主控已自动暂停"
            : _state.Trusted ? "选择使用哪台电脑的键鼠" : "先配对另一台电脑";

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
        titleGroup.Children.Add(new TextBlock
        {
            Text = suspended
                ? "需要用这台电脑的键鼠时，可以恢复本机主控。"
                : _state.Trusted
                    ? "使用本机的键鼠，请启用本机主控。使用对方的键鼠，请在对方电脑上启用主控并添加本机屏幕。"
                    : "配对后，在连接键盘和鼠标的电脑上启用主控，再添加另一台电脑的屏幕。",
            FontSize = 12,
            Foreground = DFTheme.Brush("DFSecondaryTextBrush"),
            TextAlignment = TextAlignment.Center,
            TextWrapping = TextWrapping.Wrap,
            MaxWidth = 420,
        });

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

    private UIElement BuildControlledView(string role)
    {
        bool paused = role == "controlledPaused";
        bool receiving = !paused && _state.ControlledByMac;
        var status = paused ? "已暂停接收" : receiving ? "正在接收键鼠" : "等待鼠标移入";
        var tint = DFTheme.Brush(paused ? "DFWarningBrush" : receiving ? "DFSuccessBrush" : "DFAccentBrush");
        var handoff = _state.FreeHandoff && (_state.ShareLocalKeyboard || _state.ShareLocalMouse);
        var handoffHint = _state.ShareLocalMouse
            ? (_state.ShareLocalKeyboard ? "本机点击、滚动或按键可接管。" : "本机点击或滚动可接管。")
            : "本机按键可接管，随后可在共享菜单中切换键盘。";
        var hint = paused ? "可恢复接收，或改用本机的键鼠控制其他电脑。"
            : handoff ? handoffHint + "对方正在按键或拖动时请先松开。"
            : receiving ? "沿原路移回鼠标即可返回主控端。要切换主控，请先暂停接收。"
            : "从主控端将鼠标移过相接的屏幕边缘，即可操作这台电脑。";

        var root = new Grid { Padding = new Thickness(20, 8, 20, 20), RowSpacing = 16 };
        root.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        root.RowDefinitions.Add(new RowDefinition());
        var header = new Grid { ColumnSpacing = 12 };
        header.ColumnDefinitions.Add(new ColumnDefinition());
        header.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        var title = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 12, VerticalAlignment = VerticalAlignment.Center };
        title.Children.Add(new Border
        {
            Width = 18, Height = 18, CornerRadius = new CornerRadius(9),
            Background = DFTheme.Brush(paused ? "DFWarningSoftBrush" : receiving ? "DFSuccessSoftBrush" : "DFAccentSoftBrush"),
            Child = new Ellipse { Width = 9, Height = 9, Fill = tint },
        });
        title.Children.Add(new TextBlock
        {
            Text = status, FontSize = 20, FontWeight = FontWeights.SemiBold,
            Foreground = DFTheme.Brush("DFPrimaryTextBrush"),
        });
        header.Children.Add(title);
        AddHeaderActions(header, BuildReceiverActionButtons(role), paused ? 620 : 500);
        root.Children.Add(header);

        var panel = new Grid();
        panel.RowDefinitions.Add(new RowDefinition());
        panel.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        var stage = new Grid();
        var dots = new Canvas { IsHitTestVisible = false };
        stage.Children.Add(dots);
        stage.SizeChanged += (_, args) => RenderDottedGrid(dots, args.NewSize.Width, args.NewSize.Height);
        stage.Children.Add(new ScrollViewer
        {
            Content = BuildControlledStageVisual(paused, receiving),
            VerticalContentAlignment = VerticalAlignment.Center,
            HorizontalContentAlignment = HorizontalAlignment.Stretch,
            VerticalScrollBarVisibility = ScrollBarVisibility.Auto,
        });
        panel.Children.Add(stage);

        var footer = new Grid
        {
            Background = DFTheme.Brush("DFGlassBlockFillBrush"),
            BorderBrush = DFTheme.Brush("DFDividerBrush"), BorderThickness = new Thickness(0, 1, 0, 0),
            Padding = new Thickness(16, 12, 16, 12), ColumnSpacing = 10,
        };
        footer.ColumnDefinitions.Add(new ColumnDefinition());
        footer.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        footer.Children.Add(new TextBlock
        {
            Text = hint, FontSize = 12, Foreground = DFTheme.Brush("DFSecondaryTextBrush"),
            TextWrapping = TextWrapping.Wrap, VerticalAlignment = VerticalAlignment.Center,
        });
        var manage = new Button { Content = "管理设备", Style = DFTheme.Style("DFGlassPillButton") };
        manage.Click += (_, _) => _shell.Navigate(NavPage.Devices);
        Grid.SetColumn(manage, 1);
        footer.Children.Add(manage);
        Grid.SetRow(footer, 1);
        panel.Children.Add(footer);
        var card = new Border
        {
            CornerRadius = new CornerRadius(18),
            Background = DFTheme.Brush("DFCanvasWellBrush"),
            BorderBrush = DFTheme.Brush("DFBorderBrush"), BorderThickness = new Thickness(1),
            Child = panel,
        };
        Grid.SetRow(card, 1);
        root.Children.Add(card);
        return root;
    }

    private UIElement BuildControlledStageVisual(bool paused, bool receiving)
    {
        var row = new Grid { MaxWidth = 820, Margin = new Thickness(0, 24, 0, 24) };
        row.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(44, GridUnitType.Star) });
        row.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(12, GridUnitType.Star) });
        row.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(44, GridUnitType.Star) });

        var link = new Grid { Height = 172, VerticalAlignment = VerticalAlignment.Top };
        Grid.SetColumnSpan(link, 3);
        var stroke = DFTheme.Brush(receiving ? "DFAccentBrush" : "DFDashedBorderBrush");
        var line = new Line
        {
            X2 = 1, Stretch = Stretch.Fill, Stroke = stroke, StrokeThickness = 2,
            VerticalAlignment = VerticalAlignment.Center,
        };
        if (!receiving) line.StrokeDashArray = new DoubleCollection { 4, 4 };
        link.Children.Add(line);
        var badge = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 5 };
        badge.Children.Add(new TextBlock
        {
            Text = paused ? "已暂停" : receiving ? "键鼠输入" : "等待移入",
            FontSize = 12, FontWeight = FontWeights.Medium,
            Foreground = DFTheme.Brush("DFPrimaryTextBrush"),
        });
        if (receiving) badge.Children.Add(DFIcons.Make(DFIconKind.ArrowRight, 14, stroke));
        link.Children.Add(new Border
        {
            CornerRadius = new CornerRadius(14), Padding = new Thickness(10, 4, 10, 4),
            Background = DFTheme.Brush("DFCardBackgroundBrush"), BorderBrush = stroke, BorderThickness = new Thickness(1),
            HorizontalAlignment = HorizontalAlignment.Center, VerticalAlignment = VerticalAlignment.Center,
            Child = badge,
        });
        row.Children.Add(link);

        var (controller, sourceIcon) = ReceiverDevice(ControllerName, local: false);
        var (receiver, localIcon) = ReceiverDevice(_state.LocalDeviceName, local: true);
        Grid.SetColumn(receiver, 2);
        row.Children.Add(controller);
        row.Children.Add(receiver);
        row.SizeChanged += (_, args) =>
        {
            var width = args.NewSize.Width;
            if (width == args.PreviousSize.Width) return;
            var size = Math.Min(172, width * 0.22);
            var inset = width * 0.22 + size / 2 + 8;
            link.Margin = new Thickness(inset, 0, inset, 0);
            link.Height = size;
            sourceIcon.Width = sourceIcon.Height = size;
            localIcon.Width = localIcon.Height = size;
        };
        return row;
    }

    private static (StackPanel Device, Viewbox Icon) ReceiverDevice(string name, bool local)
    {
        var device = new StackPanel { Spacing = 8 };
        var icon = new Viewbox
        {
            Width = 172, Height = 172, HorizontalAlignment = HorizontalAlignment.Center,
            Child = DFDeviceIcons.Create(name, 172, preferWindows: local),
        };
        device.Children.Add(icon);
        device.Children.Add(new TextBlock
        {
            Text = name, FontSize = 15, FontWeight = FontWeights.SemiBold,
            Foreground = DFTheme.Brush("DFPrimaryTextBrush"), TextAlignment = TextAlignment.Center,
            MaxLines = 1, TextTrimming = TextTrimming.CharacterEllipsis,
        });
        var tint = DFTheme.Brush(local ? "DFAccentBrush" : "DFSecondaryTextBrush");
        var label = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 6, VerticalAlignment = VerticalAlignment.Center };
        label.Children.Add(DFIcons.Make(local ? DFIconKind.Monitor : DFIconKind.Keyboard, 14, tint));
        label.Children.Add(new TextBlock
        {
            Text = local ? "接收端 · 本机" : "主控端",
            FontSize = 12, FontWeight = FontWeights.Medium, Foreground = tint,
        });
        device.Children.Add(new Border
        {
            Background = DFTheme.Brush(local ? "DFAccentSoftBrush" : "DFCardBackgroundBrush"),
            CornerRadius = new CornerRadius(13), Height = 26, Padding = new Thickness(12, 0, 12, 0),
            HorizontalAlignment = HorizontalAlignment.Center, Child = label,
        });
        return (device, icon);
    }

    private Button BuildSharingMenu()
    {
        var menu = new MenuFlyout { Placement = FlyoutPlacementMode.BottomEdgeAlignedRight };
        var handoff = new ToggleMenuFlyoutItem { Text = "自由接管", IsChecked = _state.FreeHandoff };
        handoff.Click += (_, _) =>
        {
            _shell.Engine.SetFreeHandoff(handoff.IsChecked);
            _shell.RefreshNow();
        };
        menu.Items.Add(handoff);
        var crossing = new ToggleMenuFlyoutItem { Text = "允许边缘跨屏", IsChecked = _state.ScreenCrossingEnabled };
        crossing.Click += (_, _) =>
        {
            _shell.Engine.SetScreenCrossing(crossing.IsChecked);
            _shell.RefreshNow();
        };
        menu.Items.Add(crossing);
        var groupPause = new ToggleMenuFlyoutItem
        {
            Text = "长按 Esc 5 秒暂停同组键鼠（允许接收）",
            IsChecked = _state.GroupPauseEnabled,
        };
        groupPause.Click += (_, _) =>
        {
            _shell.Engine.SetGroupPauseEnabled(groupPause.IsChecked);
            _shell.RefreshNow();
        };
        menu.Items.Add(groupPause);
        menu.Items.Add(new MenuFlyoutSeparator());
        foreach (var keyboard in new[] { true, false })
        {
            var toggle = new ToggleMenuFlyoutItem
            {
                Text = keyboard ? "共享本机键盘" : "共享本机鼠标和触控板",
                IsChecked = keyboard ? _state.ShareLocalKeyboard : _state.ShareLocalMouse,
            };
            toggle.Click += (_, _) =>
            {
                _shell.Engine.SetLocalInputSharing(keyboard, toggle.IsChecked);
                _shell.RefreshNow();
            };
            menu.Items.Add(toggle);
        }
        if (ShowsLayout)
        {
            menu.Items.Add(new MenuFlyoutSeparator());
            foreach (var redo in new[] { false, true })
            {
                var edit = new MenuFlyoutItem
                {
                    Text = redo ? "重做屏幕调整" : "撤销屏幕调整",
                    IsEnabled = !_state.Controlling && (redo ? _state.CanRedoLayout : _state.CanUndoLayout),
                };
                edit.Click += (_, _) => _shell.Engine.SetPointerOption(NativeBridge.PointerOption.RestoreLayout, redo ? 1 : 0);
                menu.Items.Add(edit);
            }
        }
        if (ShowsLayout && _state.ShareLocalKeyboard && !_state.ShareLocalMouse && !_state.Controlling)
        {
            menu.Items.Add(new MenuFlyoutSeparator());
            var target = new MenuFlyoutItem
            {
                Text = "将键盘切换到 " + _state.DisplayPeerName,
                IsEnabled = (_state.CanControl || _state.HandoffReady) && _state.PeerIncludedInLayout && !_state.PeerReceiverPaused,
            };
            target.Click += (_, _) => _shell.Engine.ToggleControlMac();
            menu.Items.Add(target);
        }
        var title = _state.FreeHandoff ? "自由接管" : "键鼠共享";
        var content = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 6 };
        content.Children.Add(new TextBlock
        {
            Text = title, FontSize = 12.5, FontWeight = FontWeights.Medium,
            VerticalAlignment = VerticalAlignment.Center, Foreground = DFTheme.Brush("DFPrimaryTextBrush"),
        });
        content.Children.Add(new FontIcon
        {
            Glyph = "\uE70D", FontSize = 10, Foreground = DFTheme.Brush("DFSecondaryTextBrush"),
            VerticalAlignment = VerticalAlignment.Center,
        });
        var button = new Button
        {
            Style = DFTheme.Style("DFGlassPillButton"), Content = content, Flyout = menu,
            Padding = new Thickness(14, 5, 14, 5),
        };
        AutomationProperties.SetName(button, title + "菜单");
        ToolTipService.SetToolTip(button, "接管方式、跨屏与键鼠共享");
        return button;
    }

    private StackPanel BuildReceiverActionButtons(string role)
    {
        var row = new StackPanel
        {
            Orientation = Orientation.Horizontal,
            Spacing = 10,
            HorizontalAlignment = HorizontalAlignment.Center,
        };

        row.Children.Add(BuildSharingMenu());
        switch (role)
        {
            case "controlled":
            {
                var closeBtn = new Button
                {
                    Style = DFTheme.Style("DFGlassPillButton"),
                    Content = "暂停接收键鼠",
                    MinHeight = 34,
                    Padding = new Thickness(20, 6, 20, 6),
                };
                closeBtn.Click += (_, _) =>
                {
                    _shell.Engine.CloseIncomingControl();
                    _shell.ShowToast("已暂停接收键鼠");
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
                    Content = "恢复接收键鼠",
                    MinHeight = 34,
                    Padding = new Thickness(20, 6, 20, 6),
                };
                resumeBtn.Click += (_, _) =>
                {
                    _shell.Engine.ResumeIncomingControl();
                    _shell.ShowToast("已恢复接收键鼠");
                    _shell.RefreshNow();
                };
                var takeOverBtn = new Button
                {
                    Style = DFTheme.Style("DFGlassPillButton"),
                    Content = "改由本机主控",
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
                    Content = "恢复本机主控",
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
                if (!_state.Trusted)
                {
                    var pairBtn = new Button
                    {
                        Style = DFTheme.Style("DFPrimaryCtaButton"),
                        Content = "前往设备页配对",
                        MinHeight = 36,
                        Padding = new Thickness(20, 7, 20, 7),
                    };
                    pairBtn.Click += (_, _) => _shell.Navigate(NavPage.Devices);
                    row.Children.Add(pairBtn);
                }
                var enableBtn = new Button
                {
                    Style = DFTheme.Style(_state.Trusted ? "DFPrimaryCtaButton" : "DFGlassPillButton"),
                    Content = "启用本机主控",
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
            ? (_state.ShareLocalMouse ? "沿相接边缘移回，或按 Ctrl+Alt+Esc 返回" : "正在共享键盘，按 Ctrl+Alt+Esc 返回")
            : _state.ShareLocalMouse ? "拖动屏幕匹配实际位置，从相接边缘跨屏"
            : _state.ShareLocalKeyboard ? "仅共享键盘，从共享菜单选择目标设备" : "本机键盘和鼠标均已停止共享";

        var left = new StackPanel { Spacing = 3, VerticalAlignment = VerticalAlignment.Center };
        left.Children.Add(new TextBlock
        {
            Text = _state.FreeHandoff ? "屏幕排布" : "本机主控",
            FontSize = 15,
            FontWeight = FontWeights.SemiBold,
            Foreground = DFTheme.Brush("DFPrimaryTextBrush"),
        });
        left.Children.Add(new TextBlock
        {
            Text = _state.FreeHandoff && _state.InputRoleState == "controlledPaused" ? "已暂停接收键鼠" :
                _state.ControlledByMac ? $"正在使用「{ControllerName}」的键鼠" :
                !_state.Controlling && _state.ShareLocalMouse && !_state.ScreenCrossingEnabled ? "边缘跨屏已暂停，可继续调整屏幕位置" :
                CanResizeLayout ? "拖动屏幕调整位置，选中后拖动四角缩放。屏幕边缘亮线标出可跨区域。" :
                _state.FreeHandoff && !_state.Controlling && _state.ShareLocalMouse
                    ? "拖动屏幕匹配实际位置，任一台电脑都可接管" : subtitle,
            FontSize = 12,
            Foreground = DFTheme.Brush("DFSecondaryTextBrush"),
            TextWrapping = TextWrapping.Wrap,
            MaxLines = 2,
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

        actions.Children.Add(BuildSharingMenu());
        bool paused = _state.InputRoleState == "controlledPaused";
        bool receiving = _state.InputRoleState == "controlled" || paused;
        var stopBtn = new Button
        {
            Style = DFTheme.Style("DFGlassPillButton"),
            Content = !_state.FreeHandoff ? "结束主控" :
                receiving ? (paused ? "恢复接收" : "暂停接收") :
                _state.ScreenCrossingEnabled ? "暂停跨屏" : "恢复跨屏",
            MinHeight = 32,
            Padding = new Thickness(14, 5, 14, 5),
            FontSize = 12.5,
        };
        stopBtn.Click += (_, _) =>
        {
            if (!_state.FreeHandoff)
            {
                _shell.Engine.StopLocalController();
                _shell.ShowToast("已结束本机主控");
            }
            else if (receiving)
            {
                if (paused) _shell.Engine.ResumeIncomingControl();
                else _shell.Engine.CloseIncomingControl();
            }
            else _shell.Engine.SetScreenCrossing(!_state.ScreenCrossingEnabled);
            _shell.RefreshNow();
        };
        actions.Children.Add(stopBtn);

        var addForeground = DFTheme.Brush(_state.Controlling ? "DFPrimaryTextBrush" : "DFPrimaryCtaFgBrush");
        var addContent = new StackPanel
        {
            Orientation = Orientation.Horizontal,
            Spacing = 6,
            VerticalAlignment = VerticalAlignment.Center,
        };
        addContent.Children.Add(DFIcons.Make(DFIconKind.Plus, 13, addForeground, 2.1));
        addContent.Children.Add(new TextBlock
        {
            Text = "添加屏幕",
            FontSize = 12.5,
            FontWeight = FontWeights.Medium,
            Foreground = addForeground,
            VerticalAlignment = VerticalAlignment.Center,
        });

        var addBtn = new Button
        {
            Style = DFTheme.Style(_state.Controlling ? "DFGlassPillButton" : "DFPrimaryCtaButton"),
            Content = addContent,
            MinHeight = 32,
            Padding = new Thickness(14, 5, 14, 5),
            CornerRadius = new CornerRadius(16),
            Flyout = BuildAddScreenFlyout(),
        };
        actions.Children.Add(addBtn);

        if (_state.Controlling)
        {
            var returnBtn = new Button
            {
                Style = DFTheme.Style("DFPrimaryCtaButton"),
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

        AddHeaderActions(header, actions, _state.Controlling ? 740 : 650);
        return header;
    }

    private void AddHeaderActions(Grid header, StackPanel actions, double compactWidth)
    {
        var network = BuildNetworkPill();
        Grid.SetColumn(network, 1);
        header.Children.Add(network);
        actions.HorizontalAlignment = HorizontalAlignment.Right;
        header.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        header.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        header.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        Grid.SetColumn(actions, 2);
        header.Children.Add(actions);
        header.SizeChanged += (_, args) =>
        {
            bool stack = args.NewSize.Width < compactWidth;
            if (stack == (Grid.GetRow(actions) == 1)) return;
            Grid.SetRow(actions, stack ? 1 : 0);
            Grid.SetColumn(actions, stack ? 0 : 2);
            Grid.SetColumnSpan(actions, stack ? 3 : 1);
            Grid.SetColumnSpan(network, stack ? 2 : 1);
            header.RowSpacing = stack ? 8 : 0;
        };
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
        cardGrid.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto, MinHeight = 40 });

        // Interactive 2D stage area
        var stageHost = new Grid
        {
            HorizontalAlignment = HorizontalAlignment.Stretch,
            VerticalAlignment = VerticalAlignment.Stretch,
            MinHeight = 244, // 120 DIP for the layout plus the two overlay insets in ComputeViewport.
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

    // The active peer in the sidebar can differ from the keyboard controller.
    private string ControllerName => string.IsNullOrWhiteSpace(_state.InputControllerName)
        ? _state.DisplayPeerName : _state.InputControllerName;

    private FrameworkElement BuildCanvasOverlayHeader()
    {
        var displays = ResolveDisplays();
        bool hasOnlinePeer = _state.Connected && _state.PeerIncludedInLayout && _state.PeerDisplays.Count > 0;

        var row = new Grid();
        row.ColumnDefinitions.Add(new ColumnDefinition());
        row.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });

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
                Text = _state.Controlling ? "正在控制" : _state.ControlledByMac ? "正在接收键鼠" : "键鼠在本机",
                FontSize = 11.5,
                FontWeight = FontWeights.SemiBold,
                Foreground = DFTheme.Brush("DFPrimaryTextBrush"),
                VerticalAlignment = VerticalAlignment.Center,
            });

            var detailDotColor = DFTheme.Brush(_state.Controlling || _state.ControlledByMac ? "DFAccentBrush" :
                _state.InputRoleState == "controlledPaused" || _state.PeerReceiverPaused || !_state.ScreenCrossingEnabled ? "DFWarningBrush" : "DFSuccessBrush");
            var detailRow = new StackPanel
            {
                Orientation = Orientation.Horizontal,
                Spacing = 5,
                VerticalAlignment = VerticalAlignment.Center,
            };
            detailRow.Children.Add(new Ellipse { Width = 6, Height = 6, Fill = detailDotColor });
            detailRow.Children.Add(new TextBlock
            {
                Text = _state.Controlling ? _state.DisplayPeerName : _state.ControlledByMac ? ControllerName :
                    _state.InputRoleState == "controlledPaused" ? "已暂停接收" :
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
        if (CanResizeLayout)
        {
            var controls = BuildScaleControls();
            Grid.SetColumn(controls, 1);
            row.Children.Add(controls);
            return row;
        }
        var hint = new Border
        {
            Padding = new Thickness(12, 6, 12, 6), CornerRadius = new CornerRadius(14),
            HorizontalAlignment = HorizontalAlignment.Right, Background = DFTheme.Brush("DFControlPillBgBrush"),
            BorderThickness = new Thickness(1), BorderBrush = DFTheme.Brush("DFBorderBrush"),
            Child = new TextBlock
            {
                Text = "将屏幕边缘对齐以跨屏", FontSize = 11,
                Foreground = DFTheme.Brush("DFSecondaryTextBrush"),
            },
        };
        Grid.SetColumn(hint, 1);
        row.Children.Add(hint);
        row.SizeChanged += (_, e) => hint.Visibility = hasOnlinePeer && e.NewSize.Width >= 570
            ? Visibility.Visible : Visibility.Collapsed;

        return row;
    }

    private bool CanResizeLayout => ShowsLayout && !_state.InputEmergencyPaused && !_state.GameActive && !_state.Controlling &&
        _state.Connected && _state.PeerIncludedInLayout && _state.ScreenLayout is { Seams.Count: > 0 } layout &&
        layout.Displays.Any(d => d.IsLocal) && layout.Displays.Any(d => !d.IsLocal);

    private string ScaleLabel(double scale) => $"{(_resizeLocal ? "本机" : "对端")} · {scale * 100:0}%  ▾";

    private FrameworkElement BuildScaleControls()
    {
        var local = _resizeLocal;
        var scale = _state.ScreenLayout.Displays.First(d => d.IsLocal == local).Scale;
        var peer = _state.ActivePeerKey;
        var revision = _state.LayoutRevision;
        void Apply(double value)
        {
            if (_isDragging || !CanResizeLayout || _state.ActivePeerKey != peer || _state.LayoutRevision != revision ||
                Math.Abs(value - scale) < 0.0001) return;
            const int center = 4;
            if (_shell.Engine.PreviewScaleLayout(local, value, center) == null)
            {
                _shell.ShowToast("这个比例无法保持屏幕相接，请先调整位置");
                return;
            }
            PreviewEdges(new(ProjectionKind.Scale, local, value, 0, center, revision));
            EndProjection(true);
            _shell.Engine.ScaleLayout(local, value, center, revision);
            _shell.RefreshNow();
        }
        var menu = new MenuFlyout();
        var switchDevice = new MenuFlyoutItem { Text = local ? "选择对端屏幕" : "选择本机屏幕" };
        switchDevice.Click += (_, _) =>
        {
            if (_isDragging) return;
            _resizeLocal = !local;
            Rebuild(focusScale: true);
        };
        menu.Items.Add(switchDevice);
        menu.Items.Add(new MenuFlyoutSeparator());
        foreach (var value in new[] { 50, 75, 100, 125, 150, 200 })
        {
            var item = new MenuFlyoutItem { Text = $"{value}%" };
            item.Click += (_, _) => Apply(value / 100.0);
            menu.Items.Add(item);
        }
        var controls = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 6 };
        var picker = _scalePicker = new Button
        {
            Style = DFTheme.Style("DFGlassPillButton"), Content = ScaleLabel(scale), Flyout = menu,
        };
        AutomationProperties.SetName(picker, "选择电脑和屏幕布局比例");
        ToolTipService.SetToolTip(picker, "Ctrl + 方向键调整比例，按住 Shift 微调");
        // Scope shortcuts to the focused canvas picker, including after selecting a tile.
        picker.PreviewKeyDown += (_, e) =>
        {
            static bool Down(VirtualKey key) => (Microsoft.UI.Input.InputKeyboardSource.GetKeyStateForCurrentThread(key)
                & global::Windows.UI.Core.CoreVirtualKeyStates.Down) != 0;
            if (e.Handled || _isDragging || !Down(VirtualKey.Control) || Down(VirtualKey.Menu) ||
                Down(VirtualKey.LeftWindows) || Down(VirtualKey.RightWindows)) return;
            int direction = e.Key switch
            {
                VirtualKey.Up or VirtualKey.Right => 1,
                VirtualKey.Down or VirtualKey.Left => -1,
                _ => 0,
            };
            if (direction == 0) return;
            e.Handled = true;
            var amount = Down(VirtualKey.Shift) ? 1 : 10;
            Apply(Math.Clamp(Math.Round(scale * 100) + direction * amount, 50, 200) / 100.0);
        };
        controls.Children.Add(picker);
        var reset = new Button
        {
            Style = DFTheme.Style("DFGlassPillButton"), Content = "还原比例", IsEnabled = Math.Abs(scale - 1) > 0.0001,
        };
        reset.Click += (_, _) => Apply(1);
        controls.Children.Add(reset);
        return controls;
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

    private string DragHint()
    {
        if (_state.Controlling) return "沿屏幕边缘移回或按 Ctrl+Alt+Esc 返回本机";
        if (!_state.Connected) return "文件直拖 · 连接另一台电脑后可用";
        if (!_state.PeerIncludedInLayout) return "文件直拖 · 先将对方屏幕加入排布";
        if (_state.InputRoleState == "controlledPaused") return "文件直拖 · 已暂停接收键鼠";
        if (_state.PeerReceiverPaused) return "文件直拖 · 对方已暂停接收键鼠";
        if (!_state.ShareLocalMouse) return "文件直拖 · 请先开启本机鼠标共享";
        if (!_state.ScreenCrossingEnabled) return "文件直拖 · 请先恢复跨屏";
        if (!_state.TransferAvailable) return "文件直拖 · 文件传输通道未就绪";
        if (!_state.FileDragAvailable) return "文件直拖 · 请确认双方在同一桌面并支持直拖";
        if (!_state.CanControl && !_state.HandoffReady) return "文件直拖 · 等待键鼠共享就绪";
        if (_state.ScreenLayout.Seams.Count == 0) return "文件直拖 · 请先将两台电脑的屏幕边缘对齐";
        return "按住文件拖过相接的屏幕边缘，在对方文件夹中松开";
    }

    private FrameworkElement BuildCanvasFooter()
    {
        var footer = new Grid
        {
            Padding = new Thickness(16, 5, 16, 5), ColumnSpacing = 8,
            Background = DFTheme.Brush("DFCardBackgroundBrush"),
        };
        footer.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        footer.ColumnDefinitions.Add(new ColumnDefinition());
        footer.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        footer.Children.Add(DFIcons.Make(_state.Controlling ? DFIconKind.Keyboard : DFIconKind.Folder,
            13, DFTheme.Brush("DFSecondaryTextBrush")));
        var hint = new TextBlock
        {
            Text = DragHint(),
            FontSize = 12, TextWrapping = TextWrapping.Wrap,
            Foreground = DFTheme.Brush("DFSecondaryTextBrush"),
            VerticalAlignment = VerticalAlignment.Center,
        };
        Grid.SetColumn(hint, 1);
        footer.Children.Add(hint);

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
        Grid.SetColumn(badge, 2);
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
        double scale = Math.Min(rawScale, maxSingleScale);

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
        var tiles = new Dictionary<(bool Local, string Id), FrameworkElement>();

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
            tiles[(d.IsLocal, d.DisplayId)] = tile;

            if (!d.IsLocal)
            {
                _remoteTileRefs.Add((tile, d));
            }
        }

        RenderSeams(seamCanvas, _state.ScreenLayout, scale, originX, originY);
        if (CanResizeLayout)
            AddResizeHandles(screenCanvas, seamCanvas, tiles, width, height, hasBottomBanner);
    }

    private void AddResizeHandles(Canvas canvas, Canvas seams,
        Dictionary<(bool Local, string Id), FrameworkElement> tiles, double width, double height, bool hasBanner)
    {
        var local = _resizeLocal;
        var peer = _state.ActivePeerKey;
        var revision = _state.LayoutRevision;
        var handles = _resizeHandles = new Canvas { Width = width, Height = height };
        Canvas.SetZIndex(handles, 30);
        canvas.Children.Add(handles);
        bool StillCurrent() => CanResizeLayout && _state.ActivePeerKey == peer && _state.LayoutRevision == revision;

        // Keep the captured handle alive as the viewport refits, and use the
        // engine's projected seams instead of interpolating the old overlap.
        Size Position(ScreenLayoutInfo layout, bool preview)
        {
            var group = layout.Displays.Where(d => d.IsLocal == local).ToArray();
            var (zoom, ox, oy) = ComputeViewport(layout.Displays, width, height, hasBanner);
            double left = group.Min(d => d.X) * zoom + ox;
            double top = group.Min(d => d.Y) * zoom + oy;
            double right = group.Max(d => d.X + d.Width) * zoom + ox;
            double bottom = group.Max(d => d.Y + d.Height) * zoom + oy;
            var extent = new Size(right - left, bottom - top);
            if (preview)
            {
                foreach (var d in layout.Displays)
                {
                    var tile = tiles[(d.IsLocal, d.DisplayId)];
                    tile.Width = Math.Max(1, d.Width * zoom);
                    tile.Height = Math.Max(1, d.Height * zoom);
                    Canvas.SetLeft(tile, d.X * zoom + ox);
                    Canvas.SetTop(tile, d.Y * zoom + oy);
                }
                RenderSeams(seams, layout, zoom, ox, oy);
                if (_scalePicker != null) _scalePicker.Content = ScaleLabel(group[0].Scale);
            }
            // Separate the hit regions even on a narrow or portrait screen.
            double dx = Math.Max(0, 32 - extent.Width) / 2, dy = Math.Max(0, 32 - extent.Height) / 2;
            for (int i = 0; i < handles.Children.Count; i++)
            {
                Canvas.SetLeft(handles.Children[i], ((i & 1) == 0 ? left - dx : right + dx) - 12);
                Canvas.SetTop(handles.Children[i], (i < 2 ? top - dy : bottom + dy) - 12);
            }
            return extent;
        }

        var initial = _state.ScreenLayout.Displays.First(d => d.IsLocal == local).Scale;
        Size start = default;
        for (int i = 0; i < 4; i++)
        {
            int corner = i;
            var handle = new Border
            {
                Width = 24, Height = 24, Background = new SolidColorBrush(Colors.Transparent),
                Child = new Ellipse
                {
                    Width = 11, Height = 11, Fill = DFTheme.Brush("DFAccentBrush"),
                    Stroke = new SolidColorBrush(Colors.White), StrokeThickness = 2,
                }
            };
            handles.Children.Add(handle);
            double value = initial;
            uint pointerId = 0;
            bool Owns(PointerRoutedEventArgs e) => ReferenceEquals(_dragCaptureElement, handle) &&
                e.Pointer.PointerId == pointerId;
            handle.PointerPressed += (_, e) =>
            {
                if (_isDragging || !StillCurrent() || !e.GetCurrentPoint(handle).Properties.IsLeftButtonPressed ||
                    !handle.CapturePointer(e.Pointer)) return;
                _isDragging = true;
                _pendingRebuildAfterDrag = false;
                _dragCaptureElement = handle;
                pointerId = e.Pointer.PointerId;
                _dragStartPt = e.GetCurrentPoint(canvas).Position;
                PreviewEdges(new(ProjectionKind.Scale, local, initial, 0, corner, revision));
                e.Handled = true;
            };
            handle.PointerMoved += (_, e) =>
            {
                if (!Owns(e) || !StillCurrent()) return;
                var p = e.GetCurrentPoint(canvas).Position;
                // Project onto the original diagonal; viewport changes must not feed back into the gesture.
                double dx = (p.X - _dragStartPt.X) * ((corner & 1) == 0 ? -1 : 1);
                double dy = (p.Y - _dragStartPt.Y) * (corner < 2 ? -1 : 1);
                var factor = 1 + (dx * start.Width + dy * start.Height) /
                    Math.Max(1, start.Width * start.Width + start.Height * start.Height);
                var next = Math.Clamp(Math.Round(initial * factor, 2), 0.5, 2);
                if (next == value) return;
                var preview = _shell.Engine.PreviewScaleLayout(local, next, corner);
                if (preview == null || preview.Displays.Count != tiles.Count ||
                    preview.Displays.Any(d => !tiles.ContainsKey((d.IsLocal, d.DisplayId)))) return;
                Position(preview, true);
                value = next;
                PreviewEdges(new(ProjectionKind.Scale, local, value, 0, corner, revision));
                e.Handled = true;
            };
            void Finish(PointerRoutedEventArgs e, bool commit)
            {
                if (!Owns(e)) return;
                _isDragging = false;
                _dragCaptureElement = null;
                handle.ReleasePointerCapture(e.Pointer);
                EndProjection(commit && StillCurrent());
                if (commit && StillCurrent() && Math.Abs(value - initial) > 0.0001)
                    _shell.Engine.ScaleLayout(local, value, corner, revision);
                _pendingRebuildAfterDrag = false;
                Rebuild(focusScale: commit && StillCurrent());
                _shell.RefreshNow();
                e.Handled = true;
            }
            handle.PointerReleased += (_, e) => Finish(e, true);
            handle.PointerCanceled += (_, e) => Finish(e, false);
            handle.PointerCaptureLost += (_, e) => Finish(e, false);
        }
        start = Position(_state.ScreenLayout, false);
    }

    private void RenderSeams(Canvas seamCanvas, ScreenLayoutInfo? layout, double scale, double originX, double originY)
    {
        seamCanvas.Children.Clear();
        if (layout?.Seams is { Count: > 0 } seams)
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
                    double y1 = s.Low * scale + originY;
                    double y2 = s.High * scale + originY;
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
                    double x1 = s.Low * scale + originX;
                    double x2 = s.High * scale + originX;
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
        double w = Math.Max(1, d.Width * scale);
        double h = Math.Max(1, d.Height * scale);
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
            d.NativeWidth > 1800 ? DFIconKind.Monitor : DFIconKind.Laptop,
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
            Text = $"{d.NativeWidth:0} × {d.NativeHeight:0}",
            FontSize = 10,
            Foreground = new SolidColorBrush(Color.FromArgb(205, 232, 236, 244)),
        });
        pillRow.Children.Add(labelStack);

        var info = new Border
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
        };
        tileGrid.Children.Add(info);
        tileGrid.SizeChanged += (_, e) =>
        {
            info.Visibility = e.NewSize.Width >= 138 && e.NewSize.Height >= 65
                ? Visibility.Visible : Visibility.Collapsed;
        };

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

        if (d.IsLocal)
        {
            outer.Tapped += (_, e) =>
            {
                if (_isDragging || !CanResizeLayout) return;
                if (_resizeLocal) _scalePicker?.Focus(FocusState.Programmatic);
                else
                {
                    _resizeLocal = true;
                    Rebuild(focusScale: true);
                }
                e.Handled = true;
            };
        }
        else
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
                PreviewEdges(new(ProjectionKind.Move, false, 0, 0, 0, layoutRevision));

                Canvas.SetZIndex(outer, 20);
                if (_activeSeamCanvas is not null) _activeSeamCanvas.Visibility = Visibility.Collapsed;
                if (_resizeHandles is not null) _resizeHandles.Visibility = Visibility.Collapsed;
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
                PreviewEdges(new(ProjectionKind.Move, false, appliedDx, appliedDy, 0, layoutRevision));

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
                bool applyMove = commit && movedPx >= 3.0 && _state.ActivePeerKey == peerKey &&
                    _state.LayoutRevision == layoutRevision && ShowsLayout && !_state.InputEmergencyPaused && !_state.Controlling;
                EndProjection(applyMove && CanResizeLayout);
                if (applyMove)
                {
                    double finalDx = _dragSnap.Snapped ? _dragSnap.Dx : _dragLastRawDx;
                    double finalDy = _dragSnap.Snapped ? _dragSnap.Dy : _dragLastRawDy;
                    _shell.Engine.MovePeerLayout(finalDx, finalDy);
                    _shell.RefreshNow();
                    if (_pendingRebuildAfterDrag || _resizeHandles is not null) Rebuild();
                }
                else
                {
                    bool select = commit && movedPx < 3.0 && CanResizeLayout &&
                        _state.ActivePeerKey == peerKey && _state.LayoutRevision == layoutRevision;
                    if (select) _resizeLocal = false;
                    Rebuild(focusScale: select);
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
}
