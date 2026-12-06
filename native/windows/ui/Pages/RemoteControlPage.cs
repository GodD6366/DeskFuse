using System.Linq;
using Microsoft.UI;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Shapes;
using Windows.Foundation;
using Windows.UI;

namespace DeskFuse.Windows;

public sealed class RemoteControlPage : UserControl, IRefreshablePage
{
    private readonly IAppShell _shell;
    private EngineState _state = new();

    private readonly StackPanel _rootStack = new() { Spacing = 16, MaxWidth = 1040 };

    public RemoteControlPage(IAppShell shell)
    {
        _shell = shell;
        Content = new ScrollViewer
        {
            VerticalScrollBarVisibility = ScrollBarVisibility.Auto,
            HorizontalScrollBarVisibility = ScrollBarVisibility.Disabled,
            HorizontalScrollMode = ScrollMode.Disabled,
            Padding = new Thickness(24, 16, 24, 24),
            Content = _rootStack,
        };
    }

    public void UpdateState(EngineState state, ClipboardHistoryData history)
    {
        _state = state;
        Rebuild();
    }

    public void OnThemeChanged() => Rebuild();

    private void Rebuild()
    {
        _rootStack.Children.Clear();

        if (!_state.Trusted)
        {
            _rootStack.Children.Add(BuildUnpairedState());
            return;
        }

        // Top Peer Capsule Toolbar (matches macOS RemoteViewPage peerToolbar)
        _rootStack.Children.Add(BuildPeerToolbar());

        // Main Workstation Stage Card
        _rootStack.Children.Add(BuildWorkstationCard());

        // Notes & Capabilities Card
        _rootStack.Children.Add(BuildInfoCard());
    }

    private UIElement BuildUnpairedState()
    {
        var card = new Border
        {
            Background = DFTheme.Brush("DFCardBackgroundBrush"),
            BorderBrush = DFTheme.Brush("DFBorderBrush"),
            BorderThickness = new Thickness(1),
            CornerRadius = new CornerRadius(18),
            Padding = new Thickness(32, 56, 32, 56),
            Margin = new Thickness(0, 24, 0, 0),
        };
        var stack = new StackPanel { Spacing = 12, HorizontalAlignment = HorizontalAlignment.Center, MaxWidth = 420 };
        stack.Children.Add(new Border
        {
            Width = 56,
            Height = 56,
            CornerRadius = new CornerRadius(16),
            Background = DFTheme.Brush("DFSubtleSurfaceBrush"),
            HorizontalAlignment = HorizontalAlignment.Center,
            Child = DFIcons.Make(DFIconKind.Monitor, 26, DFTheme.Brush("DFAccentBrush")),
        });
        stack.Children.Add(new TextBlock
        {
            Text = "还没有已配对的 Mac",
            FontSize = 17,
            FontWeight = FontWeights.SemiBold,
            HorizontalAlignment = HorizontalAlignment.Center,
            Foreground = DFTheme.Brush("DFPrimaryTextBrush"),
        });
        stack.Children.Add(new TextBlock
        {
            Text = "先在设备页完成配对并连接另一台 Mac，即可在这里打开 Mac 远程桌面窗口，直接使用 Windows 鼠标和键盘操作对方屏幕。",
            FontSize = 13,
            LineHeight = 20,
            TextAlignment = TextAlignment.Center,
            TextWrapping = TextWrapping.Wrap,
            Foreground = DFTheme.Brush("DFSecondaryTextBrush"),
        });
        var goBtn = new Button
        {
            Style = DFTheme.Style("DFPrimaryCtaButton"),
            Content = "打开设备页配对",
            HorizontalAlignment = HorizontalAlignment.Center,
            Margin = new Thickness(0, 8, 0, 0),
        };
        goBtn.Click += (_, _) => _shell.Navigate(NavPage.Devices);
        stack.Children.Add(goBtn);
        card.Child = stack;
        return card;
    }

    private UIElement BuildPeerToolbar()
    {
        var bar = new Grid();
        bar.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        bar.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        bar.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });

        // Peer capsule track
        var pillContent = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8, VerticalAlignment = VerticalAlignment.Center };
        pillContent.Children.Add(DFIcons.Make(DFIconKind.Laptop, 14, DFTheme.Brush("DFPrimaryTextBrush")));
        pillContent.Children.Add(new Ellipse
        {
            Width = 7,
            Height = 7,
            Fill = _state.Connected ? DFTheme.Brush("DFSuccessBrush") : DFTheme.Brush("DFTertiaryTextBrush"),
        });
        pillContent.Children.Add(new TextBlock
        {
            Text = _state.DisplayPeerName,
            FontSize = 13,
            FontWeight = FontWeights.SemiBold,
            Foreground = DFTheme.Brush("DFPrimaryTextBrush"),
        });
        var metaText = _state.Connected
            ? (_state.PingRttMs >= 0 ? $"{_state.PingRttMs} ms" : "在线")
            : "离线";
        pillContent.Children.Add(new TextBlock
        {
            Text = metaText,
            FontSize = 11.5,
            Foreground = DFTheme.Brush("DFTertiaryTextBrush"),
            VerticalAlignment = VerticalAlignment.Center,
        });

        var activePill = new Border
        {
            Background = DFTheme.Brush("DFCardBackgroundBrush"),
            BorderBrush = DFTheme.Brush("DFBorderBrush"),
            BorderThickness = new Thickness(1),
            CornerRadius = new CornerRadius(14),
            Padding = new Thickness(14, 6, 14, 6),
            Child = pillContent,
        };
        var track = new Border
        {
            Background = DFTheme.Brush("DFSubtleSurfaceBrush"),
            CornerRadius = new CornerRadius(14),
            Padding = new Thickness(3),
            Child = activePill,
        };
        Grid.SetColumn(track, 0);
        bar.Children.Add(track);

        var rightPanel = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8, VerticalAlignment = VerticalAlignment.Center };
        if (_state.RemoteViewOpen)
        {
            rightPanel.Children.Add(DFTheme.MakeStatusPill("远程桌面窗口运行中", "DFSuccessBrush", "DFSuccessSoftBrush", "DFSuccessBrush"));
        }
        else if (_state.RemoteViewAvailable)
        {
            rightPanel.Children.Add(DFTheme.MakeStatusPill("可随时打开桌面", "DFAccentBrush", "DFAccentSoftBrush", "DFAccentBrush"));
        }
        else if (_state.Connected)
        {
            rightPanel.Children.Add(DFTheme.MakeStatusPill("对端未开放远程桌面能力", "DFWarningBrush", "DFWarningSoftBrush", "DFWarningBrush"));
        }
        Grid.SetColumn(rightPanel, 2);
        bar.Children.Add(rightPanel);
        return bar;
    }

    private UIElement BuildWorkstationCard()
    {
        var card = new Border
        {
            Background = DFTheme.Brush("DFCardBackgroundBrush"),
            BorderBrush = DFTheme.Brush("DFBorderBrush"),
            BorderThickness = new Thickness(1),
            CornerRadius = new CornerRadius(18),
            Padding = new Thickness(20),
        };
        var stack = new StackPanel { Spacing = 18 };

        // Mac Display Preview Stage (exact DFTokens remoteScreenPlaceholder gradient!)
        var screenGradient = new LinearGradientBrush
        {
            StartPoint = new Point(0, 0),
            EndPoint = new Point(0.3, 1),
            GradientStops =
            {
                new GradientStop { Color = Color.FromArgb(255, 31, 37, 55), Offset = 0.0 },
                new GradientStop { Color = Color.FromArgb(255, 38, 52, 84), Offset = 0.52 },
                new GradientStop { Color = Color.FromArgb(255, 51, 79, 138), Offset = 1.0 },
            },
        };

        var screenPreview = new Border
        {
            Height = 290,
            CornerRadius = new CornerRadius(14),
            Background = screenGradient,
            BorderBrush = new SolidColorBrush(Color.FromArgb(46, 255, 255, 255)),
            BorderThickness = new Thickness(1),
            Opacity = _state.Connected ? 1.0 : 0.72,
        };

        var screenGrid = new Grid { Padding = new Thickness(22) };

        // Top badges inside preview screen
        var topRow = new Grid { VerticalAlignment = VerticalAlignment.Top };
        var peerDisp = _state.PeerDisplays.FirstOrDefault();
        var dispLabel = peerDisp is not null
            ? $"{(string.IsNullOrWhiteSpace(peerDisp.Name) ? "主显示器" : peerDisp.Name)} · {(int)peerDisp.Width} × {(int)peerDisp.Height}"
            : $"{_state.DisplayPeerName} 物理显示器";

        topRow.Children.Add(new Border
        {
            HorizontalAlignment = HorizontalAlignment.Left,
            Background = new SolidColorBrush(Color.FromArgb(110, 12, 16, 28)),
            CornerRadius = new CornerRadius(14),
            Padding = new Thickness(12, 5, 12, 5),
            Child = new TextBlock
            {
                Text = dispLabel,
                FontSize = 12,
                FontWeight = FontWeights.Medium,
                Foreground = new SolidColorBrush(Colors.White),
            },
        });
        topRow.Children.Add(new Border
        {
            HorizontalAlignment = HorizontalAlignment.Right,
            Background = new SolidColorBrush(Color.FromArgb(110, 12, 16, 28)),
            CornerRadius = new CornerRadius(14),
            Padding = new Thickness(10, 5, 10, 5),
            Child = new TextBlock
            {
                Text = "H.264 · Media Foundation",
                FontSize = 11.5,
                Foreground = new SolidColorBrush(Color.FromArgb(220, 224, 234, 252)),
            },
        });
        screenGrid.Children.Add(topRow);

        // Center workstation launch prompt
        var centerStack = new StackPanel
        {
            HorizontalAlignment = HorizontalAlignment.Center,
            VerticalAlignment = VerticalAlignment.Center,
            Spacing = 12,
        };
        centerStack.Children.Add(new Border
        {
            Width = 58,
            Height = 58,
            CornerRadius = new CornerRadius(16),
            Background = new SolidColorBrush(Color.FromArgb(44, 255, 255, 255)),
            HorizontalAlignment = HorizontalAlignment.Center,
            Child = DFIcons.Make(DFIconKind.Monitor, 28, new SolidColorBrush(Colors.White), 1.7),
        });
        centerStack.Children.Add(new TextBlock
        {
            Text = _state.RemoteViewOpen
                ? $"正在查看 {_state.DisplayPeerName} 的桌面"
                : (_state.RemoteViewAvailable
                    ? $"查看并控制 {_state.DisplayPeerName}"
                    : (_state.Connected ? "当前 Mac 版本未开放远程桌面" : $"{_state.DisplayPeerName} 当前离线")),
            FontSize = 16,
            FontWeight = FontWeights.SemiBold,
            Foreground = new SolidColorBrush(Colors.White),
            HorizontalAlignment = HorizontalAlignment.Center,
        });
        centerStack.Children.Add(new TextBlock
        {
            Text = _state.RemoteViewAvailable
                ? "在独立窗口实时串流 Mac 物理桌面，支持鼠标点击、滚轮、拖拽与键盘输入。"
                : "连接配对的 Mac 并在 Mac 端授予屏幕录制与辅助功能权限后即可使用。",
            FontSize = 12.5,
            Foreground = new SolidColorBrush(Color.FromArgb(205, 224, 234, 252)),
            HorizontalAlignment = HorizontalAlignment.Center,
            TextAlignment = TextAlignment.Center,
            TextWrapping = TextWrapping.Wrap,
            MaxWidth = 440,
        });
        screenGrid.Children.Add(centerStack);

        screenPreview.Child = screenGrid;
        stack.Children.Add(screenPreview);

        // Action Bar below stage
        var actionBar = new Grid();
        actionBar.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        actionBar.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });

        var hintStack = new StackPanel { Spacing = 2, VerticalAlignment = VerticalAlignment.Center };
        hintStack.Children.Add(new TextBlock
        {
            Text = "物理桌面远程控制",
            FontSize = 14,
            FontWeight = FontWeights.SemiBold,
            Foreground = DFTheme.Brush("DFPrimaryTextBrush"),
        });
        hintStack.Children.Add(new TextBlock
        {
            Text = "关闭远程桌面窗口后，剪贴板同步与键鼠共享会继续保持在线。",
            FontSize = 12,
            Foreground = DFTheme.Brush("DFSecondaryTextBrush"),
        });
        Grid.SetColumn(hintStack, 0);
        actionBar.Children.Add(hintStack);

        var btns = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8, VerticalAlignment = VerticalAlignment.Center };
        if (_state.RemoteViewOpen)
        {
            var closeBtn = new Button { Style = DFTheme.Style("DFDangerButton"), Content = "关闭远程窗口" };
            closeBtn.Click += (_, _) =>
            {
                _shell.Engine.CloseRemoteDesktop();
                _shell.ShowToast("已关闭 Mac 远程桌面窗口");
                _shell.RefreshNow();
            };
            btns.Children.Add(closeBtn);
        }

        if (_state.Connected)
        {
            var openBtn = new Button
            {
                Style = DFTheme.Style("DFPrimaryCtaButton"),
                IsEnabled = _state.RemoteViewAvailable,
                Padding = new Thickness(18, 8, 18, 8),
            };
            var bp = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8 };
            bp.Children.Add(DFIcons.Make(DFIconKind.Monitor, 14, DFTheme.Brush("DFPrimaryCtaFgBrush")));
            bp.Children.Add(new TextBlock
            {
                Text = _state.RemoteViewOpen ? "置前远程桌面窗口" : "打开 Mac 桌面",
                FontWeight = FontWeights.SemiBold,
                VerticalAlignment = VerticalAlignment.Center,
            });
            openBtn.Content = bp;
            openBtn.Click += (_, _) =>
            {
                if (_shell.Engine.OpenRemoteDesktop(_shell.WindowHandle))
                {
                    if (_shell is MainWindow mw) mw.StartRemotePump();
                    _shell.ShowToast("已打开 Mac 远程桌面");
                }
                else
                {
                    _shell.ShowToast("当前无法打开远程桌面，请检查 Mac 连接状态");
                }
                _shell.RefreshNow();
            };
            btns.Children.Add(openBtn);
        }
        else
        {
            var reconnectBtn = new Button { Style = DFTheme.Style("DFPrimaryCtaButton"), Content = "前往设备重新连接" };
            reconnectBtn.Click += (_, _) => _shell.Navigate(NavPage.Devices);
            btns.Children.Add(reconnectBtn);
        }

        Grid.SetColumn(btns, 1);
        actionBar.Children.Add(btns);
        stack.Children.Add(actionBar);

        card.Child = stack;
        return card;
    }

    private UIElement BuildInfoCard()
    {
        var card = new Border
        {
            Background = DFTheme.Brush("DFCardBackgroundBrush"),
            BorderBrush = DFTheme.Brush("DFBorderBrush"),
            BorderThickness = new Thickness(1),
            CornerRadius = new CornerRadius(14),
            Padding = new Thickness(18, 14, 18, 14),
        };
        var grid = new Grid { ColumnSpacing = 20 };
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });

        var left = new StackPanel { Spacing = 4 };
        left.Children.Add(new TextBlock
        {
            Text = "子通道故障隔离",
            FontSize = 13,
            FontWeight = FontWeights.SemiBold,
            Foreground = DFTheme.Brush("DFPrimaryTextBrush"),
        });
        left.Children.Add(new TextBlock
        {
            Text = "视频串流复用独立 Data Stream，任意异常或手动关闭窗口均不会影响主会话的剪贴板和键鼠共享。",
            FontSize = 12,
            LineHeight = 18,
            TextWrapping = TextWrapping.Wrap,
            Foreground = DFTheme.Brush("DFSecondaryTextBrush"),
        });
        Grid.SetColumn(left, 0);
        grid.Children.Add(left);

        var right = new StackPanel { Spacing = 4 };
        right.Children.Add(new TextBlock
        {
            Text = "当前支持范围",
            FontSize = 13,
            FontWeight = FontWeights.SemiBold,
            Foreground = DFTheme.Brush("DFPrimaryTextBrush"),
        });
        right.Children.Add(new TextBlock
        {
            Text = "支持 Windows 查看并操作已配对 Mac 的物理桌面；反向 Windows 桌面串流与虚拟显示器暂未启用。",
            FontSize = 12,
            LineHeight = 18,
            TextWrapping = TextWrapping.Wrap,
            Foreground = DFTheme.Brush("DFSecondaryTextBrush"),
        });
        Grid.SetColumn(right, 1);
        grid.Children.Add(right);

        card.Child = grid;
        return card;
    }
}
