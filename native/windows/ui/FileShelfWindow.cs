using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Runtime.InteropServices;
using System.Threading;
using System.Threading.Tasks;
using Microsoft.UI;
using Microsoft.UI.Windowing;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Media.Animation;
using Windows.ApplicationModel.DataTransfer;
using Windows.Graphics;
using Windows.System;
using WinRT.Interop;

namespace DeskFuse.Windows;

internal sealed class FileShelfCluster
{
    private readonly NativeBridge engine;
    private readonly Dictionary<ulong, FileShelfWindow> windows = new();
    private double anchorX = 0.5;
    private double anchorY = 0.5;
    private bool expanded;

    public FileShelfCluster(NativeBridge engine) => this.engine = engine;
    public bool Dragging => windows.Values.Any(window => window.Dragging);

    internal void RevealLocal(ShelfSnapshot state)
    {
        ShelfDragShakeMonitor.GetCursorPos(out var cursor);
        var display = DisplayArea.GetFromPoint(cursor, DisplayAreaFallback.Nearest);
        (anchorX, anchorY) = FileShelfWindow.ComputeAnchor(cursor, display, expanded);
        engine.ShelfReveal(anchorX, anchorY);
        ShowOnAllDisplays(state, anchorX, anchorY);
    }

    internal void RevealRemote(ShelfSnapshot state)
    {
        if (state.HasAnchor)
        {
            anchorX = Math.Clamp(state.AnchorX, 0.0, 1.0);
            anchorY = Math.Clamp(state.AnchorY, 0.0, 1.0);
        }
        ShowOnAllDisplays(state, anchorX, anchorY);
    }

    internal void HideLocal()
    {
        HideAll();
        engine.ShelfHide();
    }

    internal void HideRemote() => HideAll();

    internal void Update(ShelfSnapshot state)
    {
        foreach (var window in windows.Values) window.Update(state);
    }

    internal void ApplyTheme()
    {
        foreach (var window in windows.Values) window.ApplyTheme();
    }

    internal void Shutdown()
    {
        foreach (var window in windows.Values) window.Shutdown();
        windows.Clear();
    }

    private void HideAll()
    {
        foreach (var window in windows.Values) window.HideFromCluster();
    }

    private void SetExpanded(bool value)
    {
        expanded = value;
        var displays = DisplayArea.FindAll();
        for (int i = 0; i < displays.Count; i++)
        {
            var display = displays[i];
            if (windows.TryGetValue(display.DisplayId.Value, out var window))
                window.ApplyLayout(display, anchorX, anchorY, expanded);
        }
    }

    private void OnMoved(double rx, double ry)
    {
        anchorX = Math.Clamp(rx, 0.0, 1.0);
        anchorY = Math.Clamp(ry, 0.0, 1.0);
        engine.ShelfReveal(anchorX, anchorY);
        var displays = DisplayArea.FindAll();
        for (int i = 0; i < displays.Count; i++)
        {
            var display = displays[i];
            if (windows.TryGetValue(display.DisplayId.Value, out var window))
                window.ApplyLayout(display, anchorX, anchorY, expanded);
        }
    }

    private void ShowOnAllDisplays(ShelfSnapshot state, double rx, double ry)
    {
        var displays = DisplayArea.FindAll();
        var activeIds = new HashSet<ulong>();
        for (int i = 0; i < displays.Count; i++)
        {
            var display = displays[i];
            var id = display.DisplayId.Value;
            activeIds.Add(id);
            if (!windows.TryGetValue(id, out var window))
            {
                window = new FileShelfWindow(engine, HideLocal, SetExpanded, OnMoved);
                windows[id] = window;
            }
            window.ShowAt(state, display, rx, ry, expanded);
        }
        foreach (var stale in windows.Keys.Where(id => !activeIds.Contains(id)).ToArray())
        {
            windows[stale].Shutdown();
            windows.Remove(stale);
        }
    }
}

internal sealed class FileShelfWindow : Window
{
    private readonly NativeBridge engine;
    private readonly Action onLocalClose;
    private readonly Action<bool> onExpandedChanged;
    private readonly Action<double, double> onMoved;
    private readonly Border shell = new() { CornerRadius = new CornerRadius(12), BorderThickness = new Thickness(1) };
    private readonly Grid root = new() { AllowDrop = true, Padding = new Thickness(12), RowSpacing = 8 };
    private readonly Grid body = new() { IsTabStop = true };
    private readonly Dictionary<string, Border> tilesById = new();
    private string? selectedId;
    private FileShelfPreviewWindow? preview;
    private readonly StackPanel receiving = new() { Orientation = Orientation.Horizontal, Spacing = 8, Visibility = Visibility.Collapsed };
    private readonly ProgressRing receivingSpinner = new() { Width = 16, Height = 16 };
    private readonly TextBlock receivingLabel = new() { FontSize = 12, TextWrapping = TextWrapping.Wrap };
    private readonly TextBlock status = new() { TextWrapping = TextWrapping.Wrap, FontSize = 12, MaxLines = 3, Visibility = Visibility.Collapsed };
    private readonly Button send, expand, clear;
    private readonly nint hwnd;
    private readonly OverlappedPresenter presenter;
    private readonly global::Windows.UI.ViewManagement.AccessibilitySettings accessibility = new();
    private readonly SemaphoreSlim thumbnailSlots = new(4);
    private CancellationTokenSource visuals = new();
    private ShelfSnapshot snapshot = new();
    private bool expanded, closing, pendingHide, movingWindow, movedWindow;
    private PointInt32 moveStartCursor, moveStartPos;
    private double anchorX = 0.5, anchorY = 0.5;
    private DisplayArea? currentDisplay;
    public bool Dragging { get; private set; }

    public FileShelfWindow(NativeBridge engine, Action onLocalClose, Action<bool> onExpandedChanged, Action<double, double> onMoved)
    {
        this.engine = engine;
        this.onLocalClose = onLocalClose;
        this.onExpandedChanged = onExpandedChanged;
        this.onMoved = onMoved;
        Title = "文件暂存抽屉";
        hwnd = WindowNative.GetWindowHandle(this);
        presenter = OverlappedPresenter.Create();
        presenter.IsResizable = presenter.IsMinimizable = presenter.IsMaximizable = false;
        presenter.IsAlwaysOnTop = true;
        AppWindow.SetPresenter(presenter);
        AppWindow.IsShownInSwitchers = false;
        SetWindowLongPtrW(hwnd, -20, (GetWindowLongPtrW(hwnd, -20) | 0x00000080) & ~0x40000);
        uint rounded = 2;
        DwmSetWindowAttribute(hwnd, 33, ref rounded, sizeof(uint));
        SystemBackdrop = new DesktopAcrylicBackdrop();
        accessibility.HighContrastChanged += HighContrastChanged;
        root.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        root.RowDefinitions.Add(new RowDefinition());
        root.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        var header = new Grid { Background = new SolidColorBrush(Colors.Transparent) };
        var title = new TextBlock { Text = "暂存抽屉", FontSize = 13, FontWeight = Microsoft.UI.Text.FontWeights.SemiBold,
            VerticalAlignment = VerticalAlignment.Center, TextTrimming = TextTrimming.CharacterEllipsis };
        var grip = new Border { Background = new SolidColorBrush(Colors.Transparent), Child = title };
        AttachWindowMove(grip);
        header.ColumnDefinitions.Add(new ColumnDefinition());
        header.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        header.Children.Add(grip);
        var hide = Tool("关闭抽屉", "\uE711", () => onLocalClose());
        var actions = new StackPanel { Orientation = Orientation.Horizontal, HorizontalAlignment = HorizontalAlignment.Right, Spacing = 4 };
        send = Tool("发送到设备", "\uE724", OpenSendMenu);
        expand = Tool("展开或收起文件列表", "\uE740", () => onExpandedChanged(!expanded));
        clear = Tool("清空暂存抽屉", "\uE74D", ClearShelf);
        actions.Children.Add(send); actions.Children.Add(expand); actions.Children.Add(clear); actions.Children.Add(hide);
        Grid.SetColumn(actions, 1);
        header.Children.Add(actions);
        root.Children.Add(header); Grid.SetRow(body, 1); root.Children.Add(body);
        receiving.Children.Add(receivingSpinner); receiving.Children.Add(receivingLabel);
        var footer = new StackPanel { Spacing = 4 }; footer.Children.Add(receiving); footer.Children.Add(status);
        Grid.SetRow(footer, 2); root.Children.Add(footer);
        root.DragOver += (_, args) => { args.AcceptedOperation = Accepts(args) ? DataPackageOperation.Copy : DataPackageOperation.None; args.Handled = true; };
        root.Drop += Drop;
        body.PreviewKeyDown += (_, args) =>
        {
            if (Dragging || args.Key != VirtualKey.Space || !FileShelfPreviewWindow.PlainKey(args)) return;
            if (preview != null) { preview.Close(); return; }
            var item = snapshot.Items.FirstOrDefault(item => item.Id == selectedId);
            if (item == null) return;
            preview = new FileShelfPreviewWindow(item, currentDisplay ?? DisplayArea.Primary, FocusShelf);
            preview.Closed += (_, _) => preview = null;
            preview.Activate();
        };
        shell.Child = root;
        Content = shell;
        ApplyTheme();
        AppWindow.Closing += (_, args) => { if (!closing) { args.Cancel = true; onLocalClose(); } };
    }

    private void FocusShelf()
    {
        Activate();
        body.Focus(FocusState.Programmatic);
    }

    private void SelectItem(string? id)
    {
        if (selectedId == id) return;
        preview?.Close();
        if (selectedId != null && tilesById.TryGetValue(selectedId, out var previous)) previous.Background = null;
        selectedId = id;
        if (id != null && tilesById.TryGetValue(id, out var current)) current.Background = DFTheme.Brush("DFSelectionWashBrush");
    }

    private void HighContrastChanged(global::Windows.UI.ViewManagement.AccessibilitySettings sender, object args)
        => DispatcherQueue.TryEnqueue(() => { if (!closing) ApplyTheme(); });

    internal void ApplyTheme()
    {
        bool dark = DFTheme.IsDark;
        root.RequestedTheme = dark ? ElementTheme.Dark : ElementTheme.Light;
        presenter.SetBorderAndTitleBar(accessibility.HighContrast, false);
        const uint dwmBorderColor = 34, noBorder = 0xFFFFFFFE, systemBorder = 0xFFFFFFFF;
        uint border = accessibility.HighContrast ? systemBorder : noBorder;
        DwmSetWindowAttribute(hwnd, dwmBorderColor, ref border, sizeof(uint));
        if (accessibility.HighContrast)
        {
            shell.BorderBrush = new SolidColorBrush(new global::Windows.UI.ViewManagement.UISettings().GetColorValue(global::Windows.UI.ViewManagement.UIColorType.Foreground));
            shell.Background = new SolidColorBrush(new global::Windows.UI.ViewManagement.UISettings().GetColorValue(global::Windows.UI.ViewManagement.UIColorType.Background));
            root.Background = new SolidColorBrush(Colors.Transparent);
            return;
        }
        var rim = new LinearGradientBrush { StartPoint = new global::Windows.Foundation.Point(0, 0), EndPoint = new global::Windows.Foundation.Point(1, 1) };
        rim.GradientStops.Add(new GradientStop { Offset = 0, Color = dark ? global::Windows.UI.Color.FromArgb(0x52, 0xFF, 0xFF, 0xFF) : global::Windows.UI.Color.FromArgb(0xCC, 0xFF, 0xFF, 0xFF) });
        rim.GradientStops.Add(new GradientStop { Offset = 0.45, Color = dark ? global::Windows.UI.Color.FromArgb(0x18, 0xFF, 0xFF, 0xFF) : global::Windows.UI.Color.FromArgb(0x40, 0xFF, 0xFF, 0xFF) });
        rim.GradientStops.Add(new GradientStop { Offset = 1, Color = dark ? global::Windows.UI.Color.FromArgb(0x30, 0xFF, 0xFF, 0xFF) : global::Windows.UI.Color.FromArgb(0x66, 0xFF, 0xFF, 0xFF) });
        shell.BorderBrush = rim;
        var sheen = new LinearGradientBrush { StartPoint = new global::Windows.Foundation.Point(0.5, 0), EndPoint = new global::Windows.Foundation.Point(0.5, 1) };
        sheen.GradientStops.Add(new GradientStop { Offset = 0, Color = dark ? global::Windows.UI.Color.FromArgb(0x1C, 0xFF, 0xFF, 0xFF) : global::Windows.UI.Color.FromArgb(0x42, 0xFF, 0xFF, 0xFF) });
        sheen.GradientStops.Add(new GradientStop { Offset = 0.34, Color = Colors.Transparent });
        shell.Background = sheen;
        root.Background = new SolidColorBrush(Colors.Transparent);
    }

    private static Button Tool(string name, string glyph, Action act)
    {
        var button = new Button { Content = new FontIcon { Glyph = glyph, FontSize = 14 }, Background = new SolidColorBrush(Colors.Transparent), BorderThickness = new Thickness(0), Padding = new Thickness(0), Width = 28, Height = 28, MinWidth = 0, MinHeight = 0 };
        ToolTipService.SetToolTip(button, name); AutomationProperties.SetName(button, name);
        button.Click += (_, _) => act();
        return button;
    }

    private void ClearShelf()
    {
        var ids = snapshot.Items.Select(item => item.Id).ToArray();
        if (ids.Length == 0) return;
        engine.ShelfRemove(ids);
        Notice("");
    }

    private void AttachWindowMove(FrameworkElement handle)
    {
        handle.PointerPressed += (_, args) =>
        {
            if (Dragging) return;
            var point = args.GetCurrentPoint(handle);
            if (!point.Properties.IsLeftButtonPressed || !handle.CapturePointer(args.Pointer)) return;
            ShelfDragShakeMonitor.GetCursorPos(out moveStartCursor);
            moveStartPos = AppWindow.Position;
            movingWindow = true;
            movedWindow = false;
            args.Handled = true;
        };
        handle.PointerMoved += (_, args) =>
        {
            if (!movingWindow) return;
            ShelfDragShakeMonitor.GetCursorPos(out var now);
            int dx = now.X - moveStartCursor.X;
            int dy = now.Y - moveStartCursor.Y;
            if (Math.Abs(dx) >= 1 || Math.Abs(dy) >= 1) movedWindow = true;
            AppWindow.Move(new PointInt32(moveStartPos.X + dx, moveStartPos.Y + dy));
            args.Handled = true;
        };
        void finishMove(Microsoft.UI.Xaml.Input.PointerRoutedEventArgs args)
        {
            if (!movingWindow) return;
            movingWindow = false;
            handle.ReleasePointerCapture(args.Pointer);
            if (!movedWindow) return;
            movedWindow = false;
            var pos = AppWindow.Position;
            var size = AppWindow.Size;
            var center = new PointInt32(pos.X + size.Width / 2, pos.Y + size.Height / 2);
            var display = DisplayArea.GetFromPoint(center, DisplayAreaFallback.Nearest);
            var (rx, ry) = ComputeAnchorForRect(pos, size, display);
            onMoved(rx, ry);
        }
        handle.PointerReleased += (_, args) => finishMove(args);
        handle.PointerCaptureLost += (_, args) => finishMove(args);
    }

    internal static (double X, double Y) ComputeAnchorForRect(PointInt32 pos, SizeInt32 size, DisplayArea display)
    {
        var area = display.WorkArea;
        uint dpi = MonitorDpiForPoint(new PointInt32(area.X + area.Width / 2, area.Y + area.Height / 2));
        int inset = (int)(12 * dpi / 96);
        int left = area.X + inset;
        int top = area.Y + inset;
        int availW = Math.Max(0, area.Width - 2 * inset - size.Width);
        int availH = Math.Max(0, area.Height - 2 * inset - size.Height);
        int clampedX = Math.Clamp(pos.X, left, left + availW);
        int clampedY = Math.Clamp(pos.Y, top, top + availH);
        double rx = availW > 0 ? (double)(clampedX - left) / availW : 0.5;
        double ry = availH > 0 ? (double)(clampedY - top) / availH : 0.5;
        return (Math.Clamp(rx, 0.0, 1.0), Math.Clamp(ry, 0.0, 1.0));
    }

    internal static (double X, double Y) ComputeAnchor(PointInt32 cursor, DisplayArea display, bool isExpanded)
    {
        var area = display.WorkArea;
        uint dpi = MonitorDpiForPoint(new PointInt32(area.X + area.Width / 2, area.Y + area.Height / 2));
        int inset = (int)(12 * dpi / 96);
        int width = Math.Min(area.Width, (int)((isExpanded ? 480 : 240) * dpi / 96));
        int height = Math.Min(area.Height, (int)((isExpanded ? 420 : 240) * dpi / 96));
        int left = area.X + inset;
        int top = area.Y + inset;
        int availW = Math.Max(0, area.Width - 2 * inset - width);
        int availH = Math.Max(0, area.Height - 2 * inset - height);
        int x = Math.Clamp(cursor.X + inset, left, left + availW);
        int y = Math.Clamp(cursor.Y - height / 2, top, top + availH);
        double rx = availW > 0 ? (double)(x - left) / availW : 0.5;
        double ry = availH > 0 ? (double)(y - top) / availH : 0.5;
        return (Math.Clamp(rx, 0.0, 1.0), Math.Clamp(ry, 0.0, 1.0));
    }

    internal void ShowAt(ShelfSnapshot state, DisplayArea display, double rx, double ry, bool isExpanded)
    {
        pendingHide = false;
        currentDisplay = display;
        anchorX = Math.Clamp(rx, 0.0, 1.0);
        anchorY = Math.Clamp(ry, 0.0, 1.0);
        expanded = isExpanded;
        Update(state, force: true);
        Position();
        AppWindow.Show(false);
    }

    internal void ApplyLayout(DisplayArea display, double rx, double ry, bool isExpanded)
    {
        currentDisplay = display;
        anchorX = Math.Clamp(rx, 0.0, 1.0);
        anchorY = Math.Clamp(ry, 0.0, 1.0);
        expanded = isExpanded;
        Position();
        Render();
    }

    internal void HideFromCluster()
    {
        SelectItem(null);
        if (Dragging) { pendingHide = true; return; }
        AppWindow.Hide();
    }

    internal void Update(ShelfSnapshot state, bool force = false)
    {
        if (!force && snapshot.Revision == state.Revision) return;
        if (Dragging) return;
        bool errorChanged = snapshot.Error != state.Error;
        string? newest = state.Items.LastOrDefault()?.Id;
        bool added = !force && newest != null && !snapshot.Items.Any(item => item.Id == newest);
        snapshot = state;
        if (errorChanged || force) Notice(state.Error);
        Render(added && new global::Windows.UI.ViewManagement.UISettings().AnimationsEnabled);
    }

    private void Position()
    {
        var display = currentDisplay ?? DisplayArea.Primary;
        var area = display.WorkArea;
        uint dpi = MonitorDpiForPoint(new PointInt32(area.X + area.Width / 2, area.Y + area.Height / 2));
        int inset = (int)(12 * dpi / 96);
        int width = Math.Min(area.Width, (int)((expanded ? 480 : 240) * dpi / 96));
        int height = Math.Min(area.Height, (int)((expanded ? 420 : 240) * dpi / 96));
        int left = area.X + inset;
        int top = area.Y + inset;
        int availW = Math.Max(0, area.Width - 2 * inset - width);
        int availH = Math.Max(0, area.Height - 2 * inset - height);
        int x = left + (int)Math.Round(Math.Clamp(anchorX, 0.0, 1.0) * availW);
        int y = top + (int)Math.Round(Math.Clamp(anchorY, 0.0, 1.0) * availH);
        AppWindow.MoveAndResize(new RectInt32(x, y, width, height));
    }

    internal static uint MonitorDpiForPoint(PointInt32 point)
    {
        if (GetDpiForMonitor(MonitorFromPoint(point, 2), 0, out uint monitorDpi, out _) == 0 && monitorDpi > 0)
            return monitorDpi;
        return 96;
    }

    private bool Accepts(DragEventArgs args) => !closing && !Dragging && args.DataView.Contains(StandardDataFormats.StorageItems);

    private async void Drop(object sender, DragEventArgs args)
    {
        args.Handled = true;
        args.AcceptedOperation = DataPackageOperation.None;
        if (!Accepts(args)) return;
        var deferral = args.GetDeferral();
        try
        {
            var items = await args.DataView.GetStorageItemsAsync();
            if (items.Count == 0 || items.Any(item => string.IsNullOrWhiteSpace(item.Path))) { Notice("请拖入有本地路径的文件或文件夹。"); return; }
            if (closing || !engine.GetState().FileShelfEnabled) return;
            engine.ShelfAdd(items.Select(item => item.Path).ToArray());
            Update(engine.GetState().Shelf);
            SelectItem(snapshot.Items.LastOrDefault()?.Id);
            FocusShelf();
            args.AcceptedOperation = DataPackageOperation.Copy; Notice("");
        }
        catch (Exception ex) { Notice($"未能加入暂存抽屉：{ex.Message}"); }
        finally { deferral.Complete(); }
    }

    private void Render(bool animateAddition = false)
    {
        visuals.Cancel(); visuals.Dispose(); visuals = new();
        body.Children.Clear();
        tilesById.Clear();
        var entries = snapshot.Items;
        if (!expanded || !entries.Any(item => item.Id == selectedId)) SelectItem(entries.LastOrDefault()?.Id);
        bool pending = snapshot.ReceivingCount > 0;
        receiving.Visibility = pending ? Visibility.Visible : Visibility.Collapsed;
        receivingSpinner.IsActive = pending;
        receivingLabel.Text = pending ? $"正在接收 {snapshot.ReceivingCount} 项…" : "";
        send.Visibility = clear.Visibility = entries.Count == 0 ? Visibility.Collapsed : Visibility.Visible;
        expand.Visibility = entries.Count == 0 && !expanded ? Visibility.Collapsed : Visibility.Visible;
        ToolTipService.SetToolTip(expand, expanded ? "收起" : "展开全部");
        AutomationProperties.SetName(expand, expanded ? "收起" : "展开全部");
        send.IsEnabled = !pending && entries.Count > 0;
        expand.IsEnabled = expanded || entries.Count > 0;
        clear.IsEnabled = entries.Count > 0;
        ((FontIcon)expand.Content).Glyph = expanded ? "\uE73F" : "\uE740";
        if (entries.Count == 0)
        {
            var empty = new StackPanel { Spacing = 10, VerticalAlignment = VerticalAlignment.Center, HorizontalAlignment = HorizontalAlignment.Center, Background = new SolidColorBrush(Colors.Transparent) };
            empty.Children.Add(new FontIcon { Glyph = "\uE896", FontSize = 40, Opacity = .65 });
            empty.Children.Add(Label(pending ? "接收完成后即可拖出" : "拖入文件或文件夹", 14));
            var emptyHost = new Grid { Background = new SolidColorBrush(Colors.Transparent) };
            emptyHost.Children.Add(empty);
            AttachWindowMove(emptyHost);
            body.Children.Add(emptyHost); return;
        }
        if (expanded)
        {
            var tiles = new Grid { ColumnSpacing = 8, RowSpacing = 12 };
            for (int col = 0; col < 4; col++) tiles.ColumnDefinitions.Add(new ColumnDefinition());
            int index = 0;
            foreach (var entry in entries.AsEnumerable().Reverse())
            {
                if (index % 4 == 0) tiles.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
                var tile = new StackPanel { Spacing = 4, Padding = new Thickness(4, 12, 4, 4), Background = new SolidColorBrush(Colors.Transparent) };
                tile.Children.Add(Icon(entry, 48)); tile.Children.Add(Label(entry.Name, 11));
                AttachDrag(tile, [entry]); AutomationProperties.SetName(tile, entry.Name);
                var remove = Tool($"从暂存抽屉移除 {entry.Name}", "\uE738", () => engine.ShelfRemove([entry.Id]));
                remove.HorizontalAlignment = HorizontalAlignment.Right;
                remove.VerticalAlignment = VerticalAlignment.Top;
                var cell = new Grid();
                cell.Children.Add(tile);
                cell.Children.Add(remove);
                var border = new Border { Child = cell, CornerRadius = new CornerRadius(9) };
                tilesById[entry.Id] = border;
                if (entry.Id == selectedId) border.Background = DFTheme.Brush("DFSelectionWashBrush");
                Grid.SetColumn(border, index % 4); Grid.SetRow(border, index / 4); tiles.Children.Add(border); index++;
            }
            body.Children.Add(new ScrollViewer { Content = tiles, HorizontalScrollBarVisibility = ScrollBarVisibility.Disabled, VerticalScrollBarVisibility = ScrollBarVisibility.Auto });
            return;
        }
        var stack = new Grid { Background = new SolidColorBrush(Colors.Transparent) };
        stack.RowDefinitions.Add(new RowDefinition());
        stack.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        var face = entries.TakeLast(3).ToArray();
        for (int index = 0; index < face.Length; index++)
        {
            var image = Icon(face[index], 84);
            int depth = face.Length - 1 - index;
            image.RenderTransformOrigin = new global::Windows.Foundation.Point(.5, .7);
            image.RenderTransform = new CompositeTransform
            {
                Rotation = depth == 0 ? 0 : depth == 1 ? 12 : -13,
                TranslateX = depth == 0 ? 0 : depth == 1 ? 24 : -24,
                TranslateY = -4 * depth, ScaleX = 1 - .075 * depth, ScaleY = 1 - .075 * depth,
            };
            stack.Children.Add(image);
            if (animateAddition)
            {
                var transform = (CompositeTransform)image.RenderTransform;
                var settle = new DoubleAnimation { From = transform.TranslateY + (depth == 0 ? -12 : 3), To = transform.TranslateY,
                    Duration = new Duration(TimeSpan.FromMilliseconds(240)), EasingFunction = new CubicEase { EasingMode = EasingMode.EaseOut } };
                var motion = new Storyboard();
                Storyboard.SetTarget(settle, transform); Storyboard.SetTargetProperty(settle, nameof(transform.TranslateY));
                motion.Children.Add(settle); motion.Begin();
            }
        }
        var caption = new StackPanel { Spacing = 4 };
        var name = Label(entries[^1].Name, 13);
        name.MaxLines = 1;
        name.FontWeight = Microsoft.UI.Text.FontWeights.Medium;
        ToolTipService.SetToolTip(name, entries[^1].Name);
        caption.Children.Add(name);
        var hint = Label(pending ? "接收完成后即可拖出" : $"{entries.Count} 项 · 拖出全部 · 空格预览", 11);
        hint.Opacity = .75;
        caption.Children.Add(hint);
        Grid.SetRow(caption, 1);
        stack.Children.Add(caption);
        if (!pending) AttachDrag(stack, entries.ToArray());
        else stack.Tapped += (_, _) => FocusShelf();
        body.Children.Add(stack);
    }

    private static TextBlock Label(string text, int size) => new() { Text = text, FontSize = size, MaxLines = 2, TextTrimming = TextTrimming.CharacterEllipsis, TextAlignment = TextAlignment.Center, TextWrapping = TextWrapping.Wrap };

    private Grid Icon(ShelfEntry entry, int size)
    {
        var icon = new Grid { Width = size, Height = size, HorizontalAlignment = HorizontalAlignment.Center, VerticalAlignment = VerticalAlignment.Center };
        icon.Children.Add(new FontIcon { Glyph = entry.Folder ? "\uE8B7" : "\uE7C3", FontSize = size * .66 });
        _ = Thumbnail(icon, entry, size, visuals.Token); return icon;
    }

    private async Task Thumbnail(Grid icon, ShelfEntry entry, int size, CancellationToken token)
    {
        bool acquired = false;
        try
        {
            await thumbnailSlots.WaitAsync(token); acquired = true;
            var source = await FileShelfPreviewWindow.LoadImageAsync(entry, size * 2, token, allowIcon: true);
            if (source == null || token.IsCancellationRequested) return;
            icon.Children.Clear(); icon.Children.Add(new Image { Source = source, Stretch = Stretch.Uniform });
        }
        catch (Exception) { }
        finally { if (acquired) thumbnailSlots.Release(); }
    }

    private void AttachDrag(FrameworkElement grip, IReadOnlyList<ShelfEntry> selection)
    {
        global::Windows.Foundation.Point? start = null;
        grip.PointerPressed += (_, args) =>
        {
            var point = args.GetCurrentPoint(grip);
            if (point.Properties.IsLeftButtonPressed && grip.CapturePointer(args.Pointer)) start = point.Position;
        };
        grip.PointerReleased += (_, _) =>
        {
            if (start == null) return;
            start = null;
            SelectItem(selection[^1].Id);
            FocusShelf();
        };
        grip.PointerCaptureLost += (_, _) => start = null;
        grip.PointerMoved += (_, args) =>
        {
            if (start is not { } origin || Dragging) return;
            var point = args.GetCurrentPoint(grip);
            if (!point.Properties.IsLeftButtonPressed || Math.Max(Math.Abs(point.Position.X - origin.X), Math.Abs(point.Position.Y - origin.Y)) < 5) return;
            start = null; Dragging = true; grip.ReleasePointerCapture(args.Pointer);
            string? dropTempDir = null;
            bool delivered = false;
            try
            {
                var dragPaths = PrepareDropPaths(selection, out dropTempDir);
                delivered = ShelfShellDrag.Copy(dragPaths, () => closing) && !closing;
                if (delivered)
                    engine.ShelfRemove(selection.Select(item => item.Id).ToArray());
            }
            catch (Exception ex) { Notice($"拖出未完成，文件仍在抽屉里：{ex.Message}"); }
            finally
            {
                if (dropTempDir != null)
                {
                    if (delivered)
                    {
                        var cleanupDir = dropTempDir;
                        _ = Task.Run(async () => { await Task.Delay(TimeSpan.FromSeconds(120)); try { Directory.Delete(cleanupDir, true); } catch { } });
                    }
                    else
                    {
                        try { Directory.Delete(dropTempDir, true); } catch { }
                    }
                }
                Dragging = false;
                if (!closing)
                {
                    Update(engine.GetState().Shelf);
                    if (pendingHide) { pendingHide = false; AppWindow.Hide(); }
                }
            }
        };
    }

    private static string[] PrepareDropPaths(IReadOnlyList<ShelfEntry> selection, out string? tempDir)
    {
        tempDir = null;
        var results = new string[selection.Count];
        for (int i = 0; i < selection.Count; i++)
        {
            var entry = selection[i];
            var normalized = entry.Path.Replace('/', '\\');
            bool isRemoteCache = normalized.Contains("\\Shelf\\", StringComparison.OrdinalIgnoreCase);
            if (!isRemoteCache) { results[i] = entry.Path; continue; }
            try
            {
                tempDir ??= Path.Combine(Path.GetTempPath(), "DeskFuseShelfDrops", Guid.NewGuid().ToString("N"));
                Directory.CreateDirectory(tempDir);
                var dest = Path.Combine(tempDir, Path.GetFileName(entry.Path));
                if (entry.Folder) CopyDirectory(entry.Path, dest);
                else File.Copy(entry.Path, dest, overwrite: true);
                results[i] = dest;
            }
            catch { results[i] = entry.Path; }
        }
        return results;
    }

    private static void CopyDirectory(string source, string destination)
    {
        Directory.CreateDirectory(destination);
        foreach (var file in Directory.GetFiles(source))
            File.Copy(file, Path.Combine(destination, Path.GetFileName(file)), overwrite: true);
        foreach (var dir in Directory.GetDirectories(source))
            CopyDirectory(dir, Path.Combine(destination, Path.GetFileName(dir)));
    }

    private void OpenSendMenu()
    {
        var menu = new MenuFlyout();
        var ids = snapshot.Items.Select(item => item.Id).ToArray();
        foreach (var peer in engine.GetState().Peers.Where(item => item.Connected))
        {
            var destination = new MenuFlyoutItem { Text = peer.DisplayName };
            destination.Click += (_, _) => { engine.ShelfSend(peer.DeviceKey, ids); };
            menu.Items.Add(destination);
        }
        if (menu.Items.Count == 0) menu.Items.Add(new MenuFlyoutItem { Text = "没有在线设备", IsEnabled = false });
        menu.ShowAt(send);
    }

    private void Notice(string message) { status.Text = message; status.Visibility = string.IsNullOrEmpty(message) ? Visibility.Collapsed : Visibility.Visible; }
    internal void Shutdown() { closing = true; preview?.Close(); accessibility.HighContrastChanged -= HighContrastChanged; visuals.Cancel(); visuals.Dispose(); Close(); }

    [DllImport("user32.dll")] private static extern nint GetWindowLongPtrW(nint hwnd, int index);
    [DllImport("user32.dll")] private static extern nint SetWindowLongPtrW(nint hwnd, int index, nint value);
    [DllImport("dwmapi.dll")] private static extern int DwmSetWindowAttribute(nint hwnd, uint attribute, ref uint value, int size);
    [DllImport("user32.dll")] private static extern nint MonitorFromPoint(PointInt32 point, uint flags);
    [DllImport("shcore.dll")] private static extern int GetDpiForMonitor(nint monitor, int type, out uint x, out uint y);
}
