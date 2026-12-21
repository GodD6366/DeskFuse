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
using Microsoft.UI.Xaml.Automation;
using Windows.UI;

namespace DeskFuse.Windows;

public sealed partial class RemoteControlPage : UserControl, IRefreshablePage
{
    private readonly IAppShell _shell;
    private EngineState _state = new();
    private RemoteCatalog? _catalog;
    private bool _loading;
    private int _generation;
    private uint? _selectedDisplay;
    private string _category = "全部";
    private string? _draggedPeer;
    private List<string>? _peerOrder;
    private TextBlock? _latency;
    private readonly Dictionary<Button, TextBlock?> _tiles = new();
    private static readonly string[] Categories = { "全部", "运行中", "效率", "开发", "社交", "创意", "工具", "其他" };

    private bool Available => _state.Trusted && _state.Connected && _state.RemoteViewAvailable;
    private string Latency => _state.PingRttMs >= 0 ? $"{_state.PingRttMs} ms" : "在线";

    public RemoteControlPage(IAppShell shell)
    {
        _shell = shell;
        InitializeComponent();
        Refresh.Click += (_, _) => RefreshCatalog();
        RetryCatalog.Click += (_, _) => RefreshCatalog();
        ResetFilters.Click += (_, _) => ClearFilters();
        CloseAll.Click += (_, _) =>
        {
            _shell.Engine.CloseRemoteDesktop();
            if (_loading)
            {
                ++_generation;
                _loading = false;
                // Keep the cancelled request idle until manual refresh or a peer change.
                _catalog ??= new RemoteCatalog();
                Stage.Child = null;
            }
            _shell.RefreshNow();
        };
        Search.TextChanged += (_, _) => FilterApplications();
        RegisterPropertyChangedCallback(VisibilityProperty, (_, _) =>
        {
            if (Visibility == Visibility.Collapsed) ResetCatalog();
        });
        Unloaded += (_, _) => ResetCatalog();
    }

    private void StopLoading()
    {
        ++_generation;
        if (_loading) _shell.Engine.CancelRemoteCatalog();
        _loading = false;
    }

    private void ResetCatalog()
    {
        StopLoading();
        _catalog = null;
        _selectedDisplay = null;
        _draggedPeer = null;
        _category = "全部";
        Search.Text = "";
        Stage.Child = null;
        RunningApps.ItemsSource = InstalledApps.ItemsSource = null;
        if (PageScroll.IsLoaded) PageScroll.ChangeView(null, 0, null, true);
    }

    public void UpdateState(EngineState state, ClipboardHistoryData history)
    {
        var changed = state.ActivePeerKey != _state.ActivePeerKey || state.RemoteViewAvailable != _state.RemoteViewAvailable ||
            state.Connected != _state.Connected || state.Trusted != _state.Trusted;
        var peersChanged = _state.DisplayPeerName != state.DisplayPeerName ||
            !_state.Peers.Select(p => (p.DeviceKey, p.Name, p.Connected, p.IsPrimary))
                .SequenceEqual(state.Peers.Select(p => (p.DeviceKey, p.Name, p.Connected, p.IsPrimary)));
        var displaysChanged = _state.RemoteVirtualOpen != state.RemoteVirtualOpen ||
            !_state.RemoteOpenDisplayIds.SequenceEqual(state.RemoteOpenDisplayIds);
        var appsChanged = !_state.RemoteOpenAppIds.SequenceEqual(state.RemoteOpenAppIds);
        _state = state;
        if (changed) ResetCatalog();
        if (Visibility != Visibility.Visible) return;
        if (Available && !_loading && _catalog == null)
        {
            RefreshCatalog();
            return;
        }
        if (changed || Stage.Child == null) Rebuild();
        else
        {
            // Keep search focus, selection and decoded previews across engine ticks.
            if (peersChanged) PeerTrack.Child = BuildPeerTabs();
            if (_latency != null) _latency.Text = Latency;
            CloseAll.Visibility = Visible(state.RemoteViewOpen);
            if (displaysChanged || peersChanged) BuildStage();
            if (appsChanged)
                foreach (var tile in _tiles.Keys) StyleTile(tile, (RemoteApplication)tile.Tag);
        }
    }

    public void OnThemeChanged()
    {
        if (Visibility == Visibility.Visible) Rebuild();
    }

    private static Visibility Visible(bool value) => value ? Visibility.Visible : Visibility.Collapsed;

    private void Rebuild()
    {
        Toolbar.Visibility = Visible(_state.Trusted);
        CloseAll.Visibility = Visible(_state.RemoteViewOpen);
        Refresh.IsEnabled = Available && !_loading;
        Refresh.Content = _loading ? new ProgressRing { IsActive = true, Width = 16, Height = 16 }
            : DFIcons.Make(DFIconKind.RefreshCw, 14, DFTheme.Brush("DFSecondaryTextBrush"));
        PeerTrack.Child = _state.Trusted ? BuildPeerTabs() : null;
        Notice.Text = _catalog?.Error ?? "";
        NoticeRow.Visibility = Visible(Available && !_loading && Notice.Text.Length > 0);
        BuildStage();
        // A single catalog request serves both panels. Avoid a second empty or loading panel on failure.
        Catalog.Visibility = Visible(Available && (_catalog?.Applications.Count > 0 || (!_loading && Notice.Text.Length == 0)));
        if (Available) BuildApplications();
    }

    private static StackPanel Row(double spacing = 6) => new()
    {
        Orientation = Orientation.Horizontal, Spacing = spacing, VerticalAlignment = VerticalAlignment.Center,
    };

    private static TextBlock Label(string text, double size = 12, string brush = "DFSecondaryTextBrush", bool bold = false) => new()
    {
        Text = text, FontSize = size, Foreground = DFTheme.Brush(brush),
        FontWeight = bold ? FontWeights.SemiBold : FontWeights.Normal,
        VerticalAlignment = VerticalAlignment.Center, TextTrimming = TextTrimming.CharacterEllipsis,
    };

    private static Ellipse Dot(string brush, double size = 7) => new()
    {
        Width = size, Height = size, Fill = DFTheme.Brush(brush), VerticalAlignment = VerticalAlignment.Center,
    };

    private static Button ActionButton(string title, Action action, bool primary = false)
    {
        var button = new Button
        {
            Content = title, Style = DFTheme.Style(primary ? "DFPrimaryCtaButton" : "DFGlassPillButton"),
            Padding = new Thickness(12, 5, 12, 5), MinHeight = 30, FontSize = 13,
            HorizontalAlignment = HorizontalAlignment.Stretch,
        };
        button.Click += (_, _) => action();
        return button;
    }

    private static void Describe(Button button, string name)
    {
        ToolTipService.SetToolTip(button, name);
        AutomationProperties.SetName(button, name);
    }

    private static Border Heading(string title, string detail, bool active)
    {
        var row = Row();
        row.Children.Add(Dot(active ? "DFSuccessBrush" : "DFTertiaryTextBrush"));
        row.Children.Add(Label(title, 13, "DFPrimaryTextBrush", true));
        if (detail.Length > 0) row.Children.Add(Label("·  " + detail));
        return new Border
        {
            Background = DFTheme.Brush("DFGlassBlockFillBrush"), CornerRadius = new CornerRadius(15),
            Padding = new Thickness(11, 5, 11, 5), Child = row,
        };
    }

    private static StackPanel Status(string title, string description, bool loading = false, DFIconKind icon = DFIconKind.Monitor)
    {
        var stack = new StackPanel
        {
            HorizontalAlignment = HorizontalAlignment.Center, VerticalAlignment = VerticalAlignment.Center,
            MaxWidth = 420, Spacing = 8,
        };
        stack.Children.Add(loading ? new ProgressRing { IsActive = true, Width = 24, Height = 24 }
            : DFIcons.Make(icon, 26, DFTheme.Brush("DFTertiaryTextBrush")));
        var text = Label(title, 15, "DFPrimaryTextBrush", true);
        text.TextAlignment = TextAlignment.Center;
        stack.Children.Add(text);
        if (description.Length != 0)
        {
            var detail = Label(description, 13);
            detail.TextWrapping = TextWrapping.Wrap;
            detail.TextAlignment = TextAlignment.Center;
            stack.Children.Add(detail);
        }
        return stack;
    }

    private static void Highlight(Button button, bool selected)
    {
        button.Background = selected ? DFTheme.Brush("DFGlassActivePillBrush") : new SolidColorBrush(Colors.Transparent);
        button.BorderBrush = selected ? DFTheme.Brush("DFGlassBlockBorderBrush") : new SolidColorBrush(Colors.Transparent);
        button.Foreground = DFTheme.Brush(selected ? "DFPrimaryTextBrush" : "DFSecondaryTextBrush");
        button.FontWeight = selected ? FontWeights.SemiBold : FontWeights.Normal;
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
        if (peers.Count == 0)
            peers.Add(new PeerStateInfo { Name = _state.DisplayPeerName, Connected = _state.Connected, IsPrimary = true });
        _latency = null;
        var tabs = Row(2);
        foreach (var peer in peers)
        {
            var row = Row();
            row.Children.Add(DFDeviceIcons.Create(peer.DisplayName, 20));
            row.Children.Add(Dot(peer.Connected ? "DFSuccessBrush" : "DFTertiaryTextBrush"));
            var name = Label(peer.DisplayName, 13, peer.IsPrimary ? "DFPrimaryTextBrush" : "DFSecondaryTextBrush", peer.IsPrimary);
            name.MaxWidth = 180;
            row.Children.Add(name);
            if (!peer.Connected) row.Children.Add(Label("离线", 11));
            else if (peers.Count == 1)
            {
                _latency = Label(Latency, 11);
                row.Children.Add(_latency);
            }
            var tab = new Button
            {
                Content = row, CornerRadius = new CornerRadius(15), Padding = new Thickness(10, 3, 10, 3),
                AllowDrop = peers.Count > 1, CanDrag = peers.Count > 1,
            };
            Highlight(tab, peer.IsPrimary);
            Describe(tab, peer.DisplayName + (peer.Connected ? " · 在线" : " · 离线"));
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
                if (_loading)
                {
                    // SelectPeer posts to the engine. The immediate poll can still describe the old peer.
                    StopLoading();
                    _catalog ??= new RemoteCatalog();
                    Rebuild();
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
                PeerTrack.Child = BuildPeerTabs();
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
        if (_loading || !Available || Visibility != Visibility.Visible) return;
        var peer = _state.ActivePeerKey;
        if (!_shell.Engine.RequestRemoteCatalog(peer))
        {
            _shell.Engine.LogEvent("remote", "catalog-request-failed", true);
            _catalog = new RemoteCatalog { Error = "请求失败，请检查设备连接后刷新。" };
            Rebuild();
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
            var failed = !string.IsNullOrEmpty(result.Error);
            _shell.Engine.LogEvent("remote", failed ? "catalog-failed" : "catalog-ready", failed);
            _catalog = result;
            _loading = false;
            Rebuild();
            return;
        }
        StopLoading();
        _shell.Engine.LogEvent("remote", "catalog-timeout", true);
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

    private static async void LoadPreview(Image image, FrameworkElement fallback, string? data, int width)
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
            fallback.Visibility = Visibility.Collapsed;
        }
        catch (Exception) { /* The text label remains usable when a preview is missing or corrupt. */ }
    }

    private void BuildStage()
    {
        Stage.MinHeight = 286;
        if (!Available)
        {
            var status = !_state.Trusted
                ? Status("还没有已配对的电脑", "在设备页配对另一台电脑后，就能打开它的桌面和应用。")
                : !_state.Connected
                    ? Status($"{_state.DisplayPeerName} 已离线", "连接设备后再查看远程桌面和应用。")
                    : Status("对端未开放远程控制", "请在对端检查远程控制设置。");
            var devices = ActionButton(!_state.Trusted ? "打开设备页配对" : "前往设备页",
                () => _shell.Navigate(NavPage.Devices), true);
            devices.HorizontalAlignment = HorizontalAlignment.Center;
            status.Children.Add(devices);
            Stage.Child = status;
            return;
        }

        var screens = _catalog?.Displays;
        var hasScreens = screens is { Count: > 0 };
        var stage = new Grid { ColumnSpacing = 12 };
        stage.ColumnDefinitions.Add(new ColumnDefinition());
        stage.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        stage.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        stage.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        var left = new Grid { Height = 260, RowSpacing = 8 };
        left.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        left.RowDefinitions.Add(new RowDefinition());
        var controls = Row(8);
        controls.Children.Add(Heading("远程桌面", hasScreens ? $"{screens!.Count} 台显示器" :
            _loading ? "正在读取" : "暂无预览", hasScreens));
        var virtualTitle = _state.RemoteVirtualOpen ? "切到虚拟显示器" : "新建虚拟显示器";
        var create = ActionButton(virtualTitle, () => OpenTarget(RemoteTargetKind.VirtualDesktop));
        var createLabel = Row(4);
        createLabel.Children.Add(DFIcons.Make(_state.RemoteVirtualOpen ? DFIconKind.ExternalLink : DFIconKind.Plus,
            12, DFTheme.Brush("DFSecondaryTextBrush")));
        createLabel.Children.Add(Label(virtualTitle, 12, "DFPrimaryTextBrush"));
        create.Content = createLabel;
        Describe(create, _state.RemoteVirtualOpen ? virtualTitle : "在支持虚拟显示器的 Mac 上打开虚拟桌面");
        controls.Children.Add(create);
        var hint = Label("点选查看，再点打开", 11, "DFTertiaryTextBrush");
        controls.Children.Add(hint);
        left.SizeChanged += (_, e) => hint.Visibility = Visible(hasScreens && e.NewSize.Width >= 440);
        left.Children.Add(controls);
        stage.Children.Add(left);
        if (screens is { Count: > 0 })
        {
            var details = new Border
            {
                Background = DFTheme.Brush("DFGlassBlockFillBrush"), BorderBrush = DFTheme.Brush("DFGlassBlockBorderBrush"),
                BorderThickness = new Thickness(1), CornerRadius = new CornerRadius(13), Padding = new Thickness(14),
            };
            void ArrangeStage(double width)
            {
                var compact = width is > 0 and < 630;
                Grid.SetColumn(details, compact ? 0 : 1);
                Grid.SetRow(details, compact ? 1 : 0);
                details.Width = compact ? double.NaN : 248;
                stage.ColumnSpacing = compact ? 0 : 12;
                stage.RowSpacing = compact ? 12 : 0;
            }
            ArrangeStage(Stage.ActualWidth - 26);
            stage.SizeChanged += (_, e) => ArrangeStage(e.NewSize.Width);
            stage.Children.Add(details);
            var layout = BuildLayout(screens, details);
            Grid.SetRow(layout, 1);
            left.Children.Add(layout);
        }
        else
        {
            var status = _loading ? Status("正在读取屏幕…", _state.DisplayPeerName, true)
                : Status("暂无可预览的屏幕", "可直接打开主屏，或在支持的 Mac 上新建虚拟显示器。");
            var open = ActionButton("打开主屏", () => OpenTarget(RemoteTargetKind.DefaultDesktop), true);
            open.HorizontalAlignment = HorizontalAlignment.Center;
            status.Children.Add(open);
            Grid.SetRow(status, 1);
            left.Children.Add(status);
        }
        Stage.Child = stage;
    }

    private static string ScreenName(RemoteDisplay display) =>
        string.IsNullOrWhiteSpace(display.Name) ? $"显示器 {display.DisplayID}" : display.Name;

    private static string Resolution(RemoteDisplay display) =>
        display.PixelWidth > 0 && display.PixelHeight > 0 ? $"{display.PixelWidth} × {display.PixelHeight} px" :
        $"{display.Width} × {display.Height}";

    private Canvas BuildLayout(List<RemoteDisplay> screens, Border details)
    {
        var left = screens.Min(d => d.OriginX);
        var top = screens.Min(d => d.OriginY);
        var width = screens.Max(d => d.OriginX + d.Width) - left;
        var height = screens.Max(d => d.OriginY + d.Height) - top;
        var canvas = new Canvas { Margin = new Thickness(3) };
        var buttons = new List<Button>();
        void Select(RemoteDisplay selected)
        {
            _selectedDisplay = selected.DisplayID;
            foreach (var button in buttons)
            {
                bool active = button.Tag == selected;
                button.BorderBrush = DFTheme.Brush(active ? "DFAccentBrush" : "DFGlassBlockHoverBorderBrush");
                Canvas.SetZIndex(button, active ? 1 : 0);
            }
            details.Child = DisplayDetails(selected);
        }
        foreach (var display in screens)
        {
            var preview = new Image { Stretch = Stretch.Uniform };
            var fallback = DFIcons.Make(DFIconKind.Monitor, 30, new SolidColorBrush(Colors.White));
            fallback.Opacity = 0.65;
            LoadPreview(preview, fallback, display.PreviewJPEG, 720);
            var name = (_state.RemoteOpenDisplayIds.Contains(display.DisplayID) ? "已打开 · " : "") +
                (display.IsMain ? "主屏 · " : "") + ScreenName(display);
            var caption = Label(name, 11);
            caption.Foreground = new SolidColorBrush(Colors.White);
            var badge = new Border
            {
                Background = new SolidColorBrush(Color.FromArgb(178, 12, 16, 28)),
                VerticalAlignment = VerticalAlignment.Bottom, HorizontalAlignment = HorizontalAlignment.Left,
                CornerRadius = new CornerRadius(7), Padding = new Thickness(7, 3, 7, 3),
                Margin = new Thickness(6), Child = caption,
            };
            var content = new Grid
            {
                CornerRadius = new CornerRadius(6), Background = new SolidColorBrush(Color.FromArgb(255, 36, 46, 68)),
            };
            content.Children.Add(fallback);
            content.Children.Add(preview);
            content.Children.Add(badge);
            var button = new Button
            {
                Content = content, Tag = display, Padding = new Thickness(0), MinWidth = 0, MinHeight = 0,
                CornerRadius = new CornerRadius(8), Background = content.Background,
                HorizontalContentAlignment = HorizontalAlignment.Stretch, VerticalContentAlignment = VerticalAlignment.Stretch,
                BorderThickness = new Thickness(2),
            };
            Describe(button, $"{name} · {Resolution(display)}");
            button.SizeChanged += (_, e) => badge.Visibility = Visible(e.NewSize.Width >= 80 && e.NewSize.Height >= 56);
            button.Click += (_, _) =>
            {
                if (_selectedDisplay == display.DisplayID) OpenTarget(RemoteTargetKind.Display, display.DisplayID);
                else Select(display);
            };
            canvas.Children.Add(button);
            buttons.Add(button);
        }
        // Fit real desktop coordinates to the available area, keeping all displays at the same scale.
        canvas.SizeChanged += (_, e) =>
        {
            var bounds = e.NewSize;
            var scale = Math.Min(bounds.Width / width, bounds.Height / height);
            foreach (var button in buttons)
            {
                var display = (RemoteDisplay)button.Tag;
                button.Width = Math.Max(1, display.Width * scale - 4);
                button.Height = Math.Max(1, display.Height * scale - 4);
                Canvas.SetLeft(button, (bounds.Width - width * scale) / 2 + (display.OriginX - left) * scale + 2);
                Canvas.SetTop(button, (bounds.Height - height * scale) / 2 + (display.OriginY - top) * scale + 2);
            }
        };
        Select(screens.FirstOrDefault(d => d.DisplayID == _selectedDisplay) ?? screens.FirstOrDefault(d => d.IsMain) ?? screens[0]);
        return canvas;
    }

    private UIElement DisplayDetails(RemoteDisplay display)
    {
        var info = new StackPanel { Spacing = 8, VerticalAlignment = VerticalAlignment.Center };
        var header = Row(10);
        header.Children.Add(new Border
        {
            Width = 38, Height = 38, CornerRadius = new CornerRadius(10), Background = DFTheme.Brush("DFAccentSoftBrush"),
            Child = DFIcons.Make(DFIconKind.Monitor, 19, DFTheme.Brush("DFAccentBrush")),
        });
        var names = new StackPanel { MaxWidth = 164 };
        names.Children.Add(Label(ScreenName(display), 15, "DFPrimaryTextBrush", true));
        names.Children.Add(Label(_state.DisplayPeerName, 12));
        header.Children.Add(names);
        info.Children.Add(header);
        info.Children.Add(new Border { Height = 1, Background = DFTheme.Brush("DFDividerBrush") });
        void AddLine(string name, string value)
        {
            var line = new Grid();
            line.Children.Add(Label(name));
            var text = Label(value, 12, "DFPrimaryTextBrush", true);
            text.HorizontalAlignment = HorizontalAlignment.Right;
            line.Children.Add(text);
            info.Children.Add(line);
        }
        var scale = display.ScaleFactor > 0 ? $"{display.ScaleFactor:0.##}×" : "—";
        var rate = display.RefreshHz > 0 ? $"{display.RefreshHz:0.#} Hz" : "—";
        AddLine("分辨率", Resolution(display));
        AddLine("缩放 · 刷新", $"{scale} · {rate}");
        AddLine("类型", display.IsMain ? "物理显示器 · 主屏" : "物理显示器");
        var isOpen = _state.RemoteOpenDisplayIds.Contains(display.DisplayID);
        info.Children.Add(ActionButton(isOpen ? "切到窗口" : "打开远程桌面",
            () => OpenTarget(RemoteTargetKind.Display, display.DisplayID), true));
        info.Children.Add(ActionButton("全屏打开", () => OpenTarget(RemoteTargetKind.FullScreenDisplay, display.DisplayID)));
        return info;
    }

    private static string Category(RemoteApplication app)
    {
        var raw = app.Category ?? "";
        if (raw.Contains("developer")) return "开发";
        if (raw.Contains("business") || raw.Contains("productivity") || raw.Contains("finance")) return "效率";
        if (raw.Contains("utilities")) return "工具";
        if (raw.Contains("social")) return "社交";
        if (raw.Contains("graphics") || raw.Contains("design") || raw.Contains("photography") || raw.Contains("video")) return "创意";
        return "其他";
    }

    private static bool Matches(RemoteApplication app, string category) => category switch
    {
        "全部" => true,
        "运行中" => app.ProcessID.HasValue,
        _ => Category(app) == category,
    };

    private void BuildApplications()
    {
        var apps = _catalog?.Applications ?? new List<RemoteApplication>();
        AppTools.Visibility = Visible(apps.Count > 0);
        SearchGlyph.Child = DFIcons.Make(DFIconKind.Search, 14, DFTheme.Brush("DFSecondaryTextBrush"));
        Filters.Children.Clear();
        foreach (var category in Categories)
        {
            var count = apps.Count(app => Matches(app, category));
            var chip = new Button
            {
                Content = $"{category}  {count}", FontSize = 12, Padding = new Thickness(9, 4, 9, 4),
                CornerRadius = new CornerRadius(14), Tag = category,
            };
            Highlight(chip, _category == category);
            chip.Click += (_, _) =>
            {
                if (_category == category) return;
                _category = category;
                foreach (Button item in Filters.Children) Highlight(item, (string)item.Tag == category);
                FilterApplications();
            };
            Filters.Children.Add(chip);
        }
        FilterApplications();
    }

    private void ClearFilters()
    {
        _category = "全部";
        Search.Text = "";
        BuildApplications();
        Search.Focus(FocusState.Programmatic);
    }

    private void FilterApplications()
    {
        var query = Search.Text.Trim();
        var apps = _catalog?.Applications;
        var matches = apps?.Where(app => Matches(app, _category) &&
            (app.Name.Contains(query, StringComparison.OrdinalIgnoreCase) ||
             app.BundleIdentifier?.Contains(query, StringComparison.OrdinalIgnoreCase) == true)).ToList() ?? new();
        var running = matches.Where(app => app.ProcessID.HasValue).ToList();
        var installed = matches.Where(app => !app.ProcessID.HasValue).ToList();
        var filtering = query.Length > 0 || _category != "全部";
        AppSummary.Text = filtering
            ? $"匹配 {matches.Count} / {apps?.Count ?? 0}"
            : $"{matches.Count} 个应用 · {running.Count} 个运行中";
        ResetFilters.Visibility = Visible(filtering && matches.Count > 0);
        RunningTitle.Text = $"运行中   {running.Count}";
        InstalledTitle.Text = $"已安装   {installed.Count}";
        RunningApps.ItemsSource = running;
        InstalledApps.ItemsSource = installed;
        RunningTitle.Visibility = RunningApps.Visibility = Visible(running.Count > 0);
        InstalledTitle.Visibility = InstalledApps.Visibility = Visible(installed.Count > 0);
        AppStatus.Visibility = Visible(matches.Count == 0);
        AppStatus.Child = null;
        if (matches.Count > 0) return;
        if (apps is { Count: > 0 })
        {
            var empty = Status("没有匹配的应用", "试试其他名称或分类，或清除筛选查看全部应用。", icon: DFIconKind.Search);
            var clear = ActionButton("清除筛选", ClearFilters, true);
            clear.HorizontalAlignment = HorizontalAlignment.Center;
            empty.Children.Add(clear);
            AppStatus.Child = empty;
        }
        else if (!_loading && Notice.Text.Length == 0)
        {
            var empty = Status("暂无可打开的远程应用", "在对方电脑上打开应用，再刷新列表。", icon: DFIconKind.Grid);
            var refresh = ActionButton("刷新列表", RefreshCatalog);
            refresh.HorizontalAlignment = HorizontalAlignment.Center;
            empty.Children.Add(refresh);
            AppStatus.Child = empty;
        }
    }

    private void OpenApplication(object sender, RoutedEventArgs e)
    {
        if (sender is Button { Tag: RemoteApplication app }) OpenTarget(RemoteTargetKind.Application, app: app);
    }

    // Recycled buttons get a fresh image so an earlier async decode cannot paint over the next app.
    private void PrepareTile(ItemsRepeater sender, ItemsRepeaterElementPreparedEventArgs args)
    {
        var tile = (Button)args.Element;
        var app = ((List<RemoteApplication>)sender.ItemsSource)[args.Index];
        tile.Tag = app;
        var running = app.ProcessID.HasValue;
        var body = new Grid { CornerRadius = new CornerRadius(10) };
        TextBlock? badge = null;
        if (running)
        {
            body.RowDefinitions.Add(new RowDefinition { Height = new GridLength(26) });
            body.RowDefinitions.Add(new RowDefinition());
            var title = new Grid
            {
                BorderThickness = new Thickness(0, 0, 0, 1), BorderBrush = DFTheme.Brush("DFDividerBrush"),
                Padding = new Thickness(10, 0, 10, 0),
            };
            var dots = Row(4);
            for (int i = 0; i < 3; i++) dots.Children.Add(Dot("DFGlassBlockHoverBorderBrush", 6));
            title.Children.Add(dots);
            badge = Label("", 11, "DFSuccessBrush", true);
            badge.HorizontalAlignment = HorizontalAlignment.Right;
            title.Children.Add(badge);
            body.Children.Add(title);
        }
        var center = new StackPanel { Spacing = 4, VerticalAlignment = VerticalAlignment.Center, Padding = new Thickness(5, 0, 5, 0) };
        var size = running ? 50 : 46;
        var icon = new Grid { Width = size, Height = size };
        var fallback = DFIcons.Make(DFIconKind.Grid, 30, DFTheme.Brush("DFTertiaryTextBrush"));
        var image = new Image { Stretch = Stretch.Uniform };
        icon.Children.Add(fallback);
        icon.Children.Add(image);
        LoadPreview(image, fallback, app.IconPNG, size * 2);
        center.Children.Add(icon);
        var name = Label(app.Name, running ? 13 : 12, "DFPrimaryTextBrush", running);
        name.TextAlignment = TextAlignment.Center;
        center.Children.Add(name);
        Grid.SetRow(center, running ? 1 : 0);
        body.Children.Add(center);
        tile.Content = body;
        _tiles[tile] = badge;
        StyleTile(tile, app);
    }

    private void StyleTile(Button tile, RemoteApplication app)
    {
        var open = _state.RemoteOpenAppIds.Contains(app.Id, StringComparer.OrdinalIgnoreCase);
        var running = app.ProcessID.HasValue;
        tile.BorderThickness = new Thickness(open ? 2 : 1);
        tile.BorderBrush = open ? DFTheme.Brush("DFAccentBrush") :
            running ? DFTheme.Brush("DFGlassBlockBorderBrush") : new SolidColorBrush(Colors.Transparent);
        tile.Background = running ? DFTheme.Brush("DFGlassBlockFillBrush") :
            open ? DFTheme.Brush("DFSelectionWashBrush") : new SolidColorBrush(Colors.Transparent);
        Describe(tile, (open ? "切到窗口 · " : "打开应用 · ") + app.Name);
        if (_tiles[tile] is { } badge)
        {
            badge.Text = open ? "已打开" : "运行中";
            badge.Foreground = DFTheme.Brush(open ? "DFAccentBrush" : "DFSuccessBrush");
        }
    }

    private void ClearTile(ItemsRepeater sender, ItemsRepeaterElementClearingEventArgs args)
    {
        var tile = (Button)args.Element;
        _tiles.Remove(tile);
        tile.Content = null;
        tile.Tag = null;
    }
}
