using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Threading.Tasks;
using Microsoft.UI.Xaml.Media.Imaging;
using Windows.ApplicationModel.DataTransfer;
using Windows.Storage.Streams;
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
    private RemoteCatalog? _catalog;
    private bool _loading;
    private int _generation;
    private string _search = "";
    private string? _draggedPeer;
    private List<string>? _peerOrder;

    private readonly StackPanel _rootStack = new() { Spacing = 16, MaxWidth = 1040 };

    public RemoteControlPage(IAppShell shell)
    {
        _shell = shell;
        Unloaded += (_, _) =>
        {
            ++_generation;
            _catalog = null;
            _loading = false;
            _search = "";
            _draggedPeer = null;
            _rootStack.Children.Clear();
        };
        Loaded += (_, _) => Rebuild();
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
        var changed = state.ActivePeerKey != _state.ActivePeerKey || state.RemoteViewAvailable != _state.RemoteViewAvailable;
        if (changed)
        {
            ++_generation;
            _loading = false;
            _catalog = null;
            _search = "";
        }
        // Keep focus, text selection and previews stable while ping and traffic counters update.
        var redraw = changed || _state.Trusted != state.Trusted || _state.Connected != state.Connected ||
            _state.RemoteViewOpen != state.RemoteViewOpen || _state.DisplayPeerName != state.DisplayPeerName ||
            _state.LayoutRevision != state.LayoutRevision ||
            !_state.Peers.Select(p => (p.DeviceKey, p.Name, p.Connected))
                .SequenceEqual(state.Peers.Select(p => (p.DeviceKey, p.Name, p.Connected)));
        _state = state;
        if (redraw || _rootStack.Children.Count == 0) Rebuild();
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

        if (_state.Peers.Count > 1) _rootStack.Children.Add(BuildPeerTabs());
        _rootStack.Children.Add(BuildPeerToolbar());

        // Main Workstation Stage Card
        _rootStack.Children.Add(BuildWorkstationCard());

        if (_catalog?.Error is { Length: > 0 } error)
            _rootStack.Children.Add(new TextBlock { Text = error, Foreground = DFTheme.Brush("DFWarningBrush"), TextWrapping = TextWrapping.Wrap });
        if (_catalog?.Applications.Count > 0) _rootStack.Children.Add(BuildApplications(_catalog.Applications));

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
            Text = "还没有已配对的电脑",
            FontSize = 17,
            FontWeight = FontWeights.SemiBold,
            HorizontalAlignment = HorizontalAlignment.Center,
            Foreground = DFTheme.Brush("DFPrimaryTextBrush"),
        });
        stack.Children.Add(new TextBlock
        {
            Text = "先在设备页完成配对并连接另一台电脑，即可在这里打开远程桌面。",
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

    private UIElement BuildPeerTabs()
    {
        var path = System.IO.Path.Combine(_state.DataDirectory, "remote-peer-order.txt");
        if (_peerOrder == null)
        {
            try { _peerOrder = File.ReadLines(path).Take(128).ToList(); }
            catch (Exception ex) when (ex is IOException or UnauthorizedAccessException) { _peerOrder = new(); }
        }
        var peers = _state.Peers.OrderBy(p =>
        {
            int index = _peerOrder.IndexOf(p.DeviceKey);
            return index >= 0 ? index : int.MaxValue;
        }).ToList();
        var tabs = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8 };
        foreach (var peer in peers)
        {
            var tab = new Button
            {
                Content = peer.DisplayName + (peer.Connected ? "" : " · 离线"),
                Style = DFTheme.Style(peer.IsPrimary ? "DFPrimaryCtaButton" : "DFSecondaryButton"),
                AllowDrop = true, CanDrag = true,
            };
            tab.Click += (_, _) =>
            {
                if (peer.IsPrimary) return;
                if (!peer.Connected) { _shell.Navigate(NavPage.Devices); return; }
                if (_state.RemoteViewOpen || _state.Controlling || _state.ControlledByMac ||
                    _state.Transfer.Phase is "preparing" or "waitingForPeer" or "sending" or "receiving" or "offered")
                {
                    _shell.ShowToast("请先关闭远程窗口、结束键鼠控制并完成文件传输，再切换设备。");
                    return;
                }
                _shell.Engine.SelectPeer(peer.DeviceKey);
                _shell.RefreshNow();
            };
            tab.DragStarting += (_, e) =>
            {
                _draggedPeer = peer.DeviceKey;
                e.Data.SetText(peer.DisplayName);
                e.Data.RequestedOperation = DataPackageOperation.Move;
            };
            tab.DropCompleted += (_, _) => _draggedPeer = null;
            tab.DragOver += (_, e) =>
            {
                if (_draggedPeer != null) e.AcceptedOperation = DataPackageOperation.Move;
            };
            tab.Drop += (_, _) =>
            {
                if (_draggedPeer == null || _draggedPeer == peer.DeviceKey) return;
                var keys = peers.Select(p => p.DeviceKey).ToList();
                int index = keys.IndexOf(peer.DeviceKey);
                if (index < 0 || !keys.Remove(_draggedPeer)) return;
                keys.Insert(index, _draggedPeer);
                _draggedPeer = null;
                _peerOrder = keys;
                try { File.WriteAllLines(path, keys); }
                catch (Exception ex) when (ex is IOException or UnauthorizedAccessException)
                { _shell.ShowToast("设备顺序已调整，但未能保存。"); }
                Rebuild();
            };
            tabs.Children.Add(tab);
        }
        return new ScrollViewer
        {
            Content = tabs, HorizontalScrollMode = ScrollMode.Enabled, VerticalScrollMode = ScrollMode.Disabled,
            HorizontalScrollBarVisibility = ScrollBarVisibility.Auto, VerticalScrollBarVisibility = ScrollBarVisibility.Disabled,
        };
    }

    private async void RefreshCatalog()
    {
        if (_loading || !_state.RemoteViewAvailable) return;
        var peer = _state.ActivePeerKey;
        if (!_shell.Engine.RequestRemoteCatalog(peer))
        {
            _shell.ShowToast("请求失败，请检查对端连接。");
            return;
        }
        if (_shell is MainWindow window) window.StartRemotePump();
        int generation = ++_generation;
        _loading = true;
        Rebuild();
        for (int i = 0; i < 165; ++i)
        {
            await Task.Delay(100);
            if (_generation != generation || peer != _state.ActivePeerKey) return;
            if (_shell.Engine.TakeRemoteCatalog(peer) is not { } result) continue;
            result.Displays = result.Displays.Where(d => d != null && !d.IsVirtual &&
                d.Width is > 0 and <= 32768 && d.Height is > 0 and <= 32768 &&
                Math.Abs(d.OriginX) < 100000 && Math.Abs(d.OriginY) < 100000).Take(32).ToList();
            result.Applications = result.Applications.Where(a => a != null && !string.IsNullOrWhiteSpace(a.Name) &&
                a.Name.Length <= 256 && Guid.TryParse(a.Id, out _)).OrderByDescending(a => a.ProcessID.HasValue)
                .ThenBy(a => a.Name).Take(2048).ToList();
            _catalog = result;
            _loading = false;
            Rebuild();
            return;
        }
        _loading = false;
        _catalog = new RemoteCatalog { Error = "未收到远端回复，请检查连接并刷新。" };
        Rebuild();
    }

    private void OpenTarget(RemoteTargetKind kind, uint display = 0, RemoteApplication? app = null)
    {
        if (_shell.Engine.OpenRemoteTarget(_shell.WindowHandle, _state.ActivePeerKey, kind, display, app))
        {
            if (_shell is MainWindow window) window.StartRemotePump();
            _shell.RefreshNow();
        }
        else _shell.ShowToast("无法打开远程窗口，请检查设备连接。最多同时打开 4 个窗口。");
    }

    private static async void LoadPreview(Image image, string? data, int width)
    {
        if (string.IsNullOrWhiteSpace(data) || data.Length > 512 * 1024) return;
        try
        {
            using var stream = new InMemoryRandomAccessStream();
            using var writer = new DataWriter(stream);
            writer.WriteBytes(Convert.FromBase64String(data));
            await writer.StoreAsync();
            writer.DetachStream();
            stream.Seek(0);
            var bitmap = new BitmapImage { DecodePixelWidth = width };
            await bitmap.SetSourceAsync(stream);
            image.Source = bitmap;
        }
        catch (Exception) { /* The text label remains usable when a preview is missing or corrupt. */ }
    }

    private UIElement BuildLayout(List<RemoteDisplay> screens)
    {
        var left = screens.Min(d => d.OriginX);
        var top = screens.Min(d => d.OriginY);
        var width = screens.Max(d => d.OriginX + d.Width) - left;
        var height = screens.Max(d => d.OriginY + d.Height) - top;
        var scale = Math.Min(800 / width, 265 / height);
        var canvas = new Canvas { Width = width * scale, Height = height * scale };
        foreach (var display in screens)
        {
            var preview = new Image { Stretch = Stretch.Uniform };
            LoadPreview(preview, display.PreviewJPEG, 480);
            var name = (display.IsMain ? "主屏 · " : "") + display.Name;
            var size = $"{display.PixelWidth} × {display.PixelHeight}";
            var label = new Border
            {
                Background = new SolidColorBrush(Color.FromArgb(165, 12, 16, 28)),
                VerticalAlignment = VerticalAlignment.Bottom, Padding = new Thickness(6),
                Child = new TextBlock { Text = $"{name}  {size}", Foreground = new SolidColorBrush(Colors.White),
                    FontSize = 12, TextTrimming = TextTrimming.CharacterEllipsis },
            };
            var content = new Grid();
            content.Children.Add(preview);
            content.Children.Add(label);
            var button = new Button
            {
                Content = content, Padding = new Thickness(0), Width = display.Width * scale,
                Height = display.Height * scale, HorizontalContentAlignment = HorizontalAlignment.Stretch,
                VerticalContentAlignment = VerticalAlignment.Stretch, BorderThickness = new Thickness(2),
                BorderBrush = DFTheme.Brush(display.IsMain ? "DFAccentBrush" : "DFBorderBrush"),
            };
            ToolTipService.SetToolTip(button, $"打开 {name} · {size} · {display.RefreshHz:0.#} Hz");
            button.Click += (_, _) => OpenTarget(RemoteTargetKind.Display, display.DisplayID);
            Canvas.SetLeft(button, (display.OriginX - left) * scale);
            Canvas.SetTop(button, (display.OriginY - top) * scale);
            canvas.Children.Add(button);
        }
        return new Viewbox { Child = canvas, Stretch = Stretch.Uniform, Height = 265, Margin = new Thickness(12) };
    }

    private UIElement BuildApplications(List<RemoteApplication> applications)
    {
        var stack = new StackPanel { Spacing = 8 };
        var search = new TextBox { PlaceholderText = "搜索远程应用，点击应用打开独立窗口", Text = _search };
        var list = new StackPanel { Spacing = 5 };
        int offset = 0;
        void Reload()
        {
            list.Children.Clear();
            var query = _search.Trim();
            var apps = applications.Where(a => a.Name.Contains(query, StringComparison.OrdinalIgnoreCase) ||
                a.BundleIdentifier?.Contains(query, StringComparison.OrdinalIgnoreCase) == true).ToList();
            foreach (var app in apps.Skip(offset).Take(10))
            {
                var row = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 10 };
                var icon = new Image { Width = 26, Height = 26 };
                LoadPreview(icon, app.IconPNG, 52);
                row.Children.Add(icon);
                row.Children.Add(new TextBlock { Text = app.Name, VerticalAlignment = VerticalAlignment.Center });
                if (app.ProcessID.HasValue)
                    row.Children.Add(new TextBlock { Text = "运行中", Foreground = DFTheme.Brush("DFSuccessBrush"),
                        VerticalAlignment = VerticalAlignment.Center });
                var button = new Button { Content = row, HorizontalAlignment = HorizontalAlignment.Stretch,
                    HorizontalContentAlignment = HorizontalAlignment.Left, Style = DFTheme.Style("DFSecondaryButton") };
                button.Click += (_, _) => OpenTarget(RemoteTargetKind.Application, app: app);
                list.Children.Add(button);
            }
            var pager = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8 };
            var previous = new Button { Content = "上一页", IsEnabled = offset > 0 };
            previous.Click += (_, _) => { offset -= 10; Reload(); };
            var next = new Button { Content = "下一页", IsEnabled = offset + 10 < apps.Count };
            next.Click += (_, _) => { offset += 10; Reload(); };
            pager.Children.Add(previous);
            pager.Children.Add(new TextBlock { Text = apps.Count == 0 ? "没有匹配的应用" :
                $"{offset + 1}–{Math.Min(offset + 10, apps.Count)} / {apps.Count}", VerticalAlignment = VerticalAlignment.Center });
            pager.Children.Add(next);
            list.Children.Add(pager);
        }
        search.TextChanged += (_, _) => { _search = search.Text; offset = 0; Reload(); };
        stack.Children.Add(search);
        stack.Children.Add(list);
        Reload();
        return stack;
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
            rightPanel.Children.Add(DFTheme.MakeStatusPill("远程窗口运行中", "DFSuccessBrush", "DFSuccessSoftBrush", "DFSuccessBrush"));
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
                ? $"已连接 {_state.DisplayPeerName}"
                : (_state.RemoteViewAvailable
                    ? $"查看并控制 {_state.DisplayPeerName}"
                    : (_state.Connected ? "对端未开放远程桌面" : $"{_state.DisplayPeerName} 当前离线")),
            FontSize = 16,
            FontWeight = FontWeights.SemiBold,
            Foreground = new SolidColorBrush(Colors.White),
            HorizontalAlignment = HorizontalAlignment.Center,
        });
        centerStack.Children.Add(new TextBlock
        {
            Text = _state.RemoteViewAvailable
                ? "打开主屏或获取屏幕与应用列表，选择需要的远程窗口。"
                : "请先连接已配对的设备并在对端开启远程控制。",
            FontSize = 12.5,
            Foreground = new SolidColorBrush(Color.FromArgb(205, 224, 234, 252)),
            HorizontalAlignment = HorizontalAlignment.Center,
            TextAlignment = TextAlignment.Center,
            TextWrapping = TextWrapping.Wrap,
            MaxWidth = 440,
        });
        screenGrid.Children.Add(centerStack);

        screenPreview.Child = _catalog?.Displays.Count > 0 ? BuildLayout(_catalog.Displays) : screenGrid;
        stack.Children.Add(screenPreview);

        // Action Bar below stage
        var actionBar = new Grid();
        actionBar.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        actionBar.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });

        var hintStack = new StackPanel { Spacing = 2, VerticalAlignment = VerticalAlignment.Center };
        hintStack.Children.Add(new TextBlock
        {
            Text = _catalog?.Displays.Count > 0 ? "点选屏幕打开独立窗口" : "远程桌面",
            FontSize = 14,
            FontWeight = FontWeights.SemiBold,
            Foreground = DFTheme.Brush("DFPrimaryTextBrush"),
        });
        hintStack.Children.Add(new TextBlock
        {
            Text = "Alt+M 打开远控菜单",
            TextWrapping = TextWrapping.Wrap,
            FontSize = 12,
            Foreground = DFTheme.Brush("DFSecondaryTextBrush"),
        });
        Grid.SetColumn(hintStack, 0);
        actionBar.Children.Add(hintStack);

        var btns = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8, VerticalAlignment = VerticalAlignment.Center };
        if (_state.RemoteViewAvailable)
        {
            var refresh = new Button
            {
                Content = _loading ? "正在刷新…" : (_catalog == null ? "获取屏幕与应用" : "刷新列表"),
                Style = DFTheme.Style("DFSecondaryButton"), IsEnabled = !_loading,
            };
            refresh.Click += (_, _) => RefreshCatalog();
            btns.Children.Add(refresh);
            var virtualScreen = new Button { Content = "打开虚拟屏", Style = DFTheme.Style("DFSecondaryButton") };
            virtualScreen.Click += (_, _) => OpenTarget(RemoteTargetKind.VirtualDesktop);
            btns.Children.Add(virtualScreen);
        }
        if (_state.RemoteViewOpen)
        {
            var closeBtn = new Button { Style = DFTheme.Style("DFDangerButton"), Content = "全部关闭" };
            closeBtn.Click += (_, _) =>
            {
                _shell.Engine.CloseRemoteDesktop();
                ++_generation;
                _loading = false;
                _shell.ShowToast("已关闭全部远程窗口");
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
                Text = "打开主屏",
                FontWeight = FontWeights.SemiBold,
                VerticalAlignment = VerticalAlignment.Center,
            });
            openBtn.Content = bp;
            openBtn.Click += (_, _) => OpenTarget(RemoteTargetKind.DefaultDesktop);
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
            Text = "Windows 和 Mac 可互控普通物理桌面。独立应用及虚拟屏需连接支持此能力的 Mac。切换设备前请关闭远程窗口。",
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
