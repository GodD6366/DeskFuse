using System;
using System.Collections.Generic;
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
using Microsoft.UI.Xaml.Media.Imaging;
using Windows.ApplicationModel.DataTransfer;
using Windows.Graphics;
using Windows.Storage;
using Windows.Storage.FileProperties;
using WinRT.Interop;

namespace DeskFuse.Windows;

internal sealed class FileShelfWindow : Window
{
    private readonly NativeBridge engine;
    private readonly Grid root = new() { AllowDrop = true, Padding = new Thickness(12), RowSpacing = 8 };
    private readonly Grid body = new();
    private readonly StackPanel receiving = new() { Orientation = Orientation.Horizontal, Spacing = 8, Visibility = Visibility.Collapsed };
    private readonly ProgressRing receivingSpinner = new() { Width = 16, Height = 16 };
    private readonly TextBlock receivingLabel = new() { FontSize = 12, TextWrapping = TextWrapping.Wrap };
    private readonly TextBlock status = new() { TextWrapping = TextWrapping.Wrap, FontSize = 12, MaxLines = 3, Visibility = Visibility.Collapsed };
    private readonly Button send, expand;
    private readonly nint hwnd;
    private readonly OverlappedPresenter presenter;
    private readonly global::Windows.UI.ViewManagement.AccessibilitySettings accessibility = new();
    private readonly SemaphoreSlim thumbnailSlots = new(4);
    private CancellationTokenSource visuals = new();
    private ShelfSnapshot snapshot = new();
    private bool expanded, closing;
    private PointInt32 anchor;
    public bool Dragging { get; private set; }

    public FileShelfWindow(NativeBridge engine)
    {
        this.engine = engine;
        Title = "文件暂存抽屉";
        hwnd = WindowNative.GetWindowHandle(this);
        presenter = OverlappedPresenter.Create();
        presenter.IsResizable = presenter.IsMinimizable = presenter.IsMaximizable = false;
        presenter.IsAlwaysOnTop = true;
        AppWindow.SetPresenter(presenter);
        AppWindow.IsShownInSwitchers = false;
        SetWindowLongPtrW(hwnd, -20, (GetWindowLongPtrW(hwnd, -20) | 0x08000080) & ~0x40000);
        uint rounded = 2;
        DwmSetWindowAttribute(hwnd, 33, ref rounded, sizeof(uint));
        SystemBackdrop = new DesktopAcrylicBackdrop();
        accessibility.HighContrastChanged += HighContrastChanged;
        root.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        root.RowDefinitions.Add(new RowDefinition());
        root.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        var header = new Grid();
        var hide = Tool("收起暂存抽屉", "\uE711", () => AppWindow.Hide());
        hide.HorizontalAlignment = HorizontalAlignment.Left;
        header.Children.Add(hide);
        var actions = new StackPanel { Orientation = Orientation.Horizontal, HorizontalAlignment = HorizontalAlignment.Right, Spacing = 4 };
        send = Tool("发送到设备", "\uE724", OpenSendMenu);
        expand = Tool("展开或收起文件列表", "\uE740", () => { expanded = !expanded; Position(); Render(); });
        actions.Children.Add(send); actions.Children.Add(expand); header.Children.Add(actions);
        root.Children.Add(header); Grid.SetRow(body, 1); root.Children.Add(body);
        receiving.Children.Add(receivingSpinner); receiving.Children.Add(receivingLabel);
        var footer = new StackPanel { Spacing = 4 }; footer.Children.Add(receiving); footer.Children.Add(status);
        Grid.SetRow(footer, 2); root.Children.Add(footer);
        root.DragOver += (_, args) => { args.AcceptedOperation = Accepts(args) ? DataPackageOperation.Copy : DataPackageOperation.None; args.Handled = true; };
        root.Drop += Drop;
        Content = root;
        ApplyTheme();
        AppWindow.Closing += (_, args) => { if (!closing) { args.Cancel = true; AppWindow.Hide(); } };
    }

    private void HighContrastChanged(global::Windows.UI.ViewManagement.AccessibilitySettings sender, object args)
        => DispatcherQueue.TryEnqueue(() => { if (!closing) ApplyTheme(); });

    internal void ApplyTheme()
    {
        root.RequestedTheme = DFTheme.IsDark ? ElementTheme.Dark : ElementTheme.Light;
        presenter.SetBorderAndTitleBar(accessibility.HighContrast, false);
        const uint dwmBorderColor = 34, noBorder = 0xFFFFFFFE, systemBorder = 0xFFFFFFFF;
        uint border = accessibility.HighContrast ? systemBorder : noBorder;
        DwmSetWindowAttribute(hwnd, dwmBorderColor, ref border, sizeof(uint));
        root.Background = accessibility.HighContrast
            ? new SolidColorBrush(new global::Windows.UI.ViewManagement.UISettings().GetColorValue(global::Windows.UI.ViewManagement.UIColorType.Background))
            : new SolidColorBrush(Colors.Transparent);
    }

    private static Button Tool(string name, string glyph, Action act)
    {
        var button = new Button { Content = new FontIcon { Glyph = glyph, FontSize = 14 }, Background = new SolidColorBrush(Colors.Transparent), BorderThickness = new Thickness(0), Padding = new Thickness(0), Width = 32, Height = 32, MinWidth = 0, MinHeight = 0 };
        ToolTipService.SetToolTip(button, name); AutomationProperties.SetName(button, name);
        button.Click += (_, _) => act();
        return button;
    }

    internal void Reveal(ShelfSnapshot state)
    {
        Update(state, force: true);
        ShelfDragShakeMonitor.GetCursorPos(out anchor);
        Position(); AppWindow.Show(false);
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
        var area = DisplayArea.GetFromPoint(anchor, DisplayAreaFallback.Nearest).WorkArea;
        uint dpi = 96;
        if (GetDpiForMonitor(MonitorFromPoint(anchor, 2), 0, out uint monitorDpi, out _) == 0) dpi = monitorDpi;
        int width = Math.Min(area.Width, (int)((expanded ? 480 : 240) * dpi / 96));
        int height = Math.Min(area.Height, (int)((expanded ? 420 : 240) * dpi / 96));
        int x = Math.Clamp(anchor.X + 12, area.X, area.X + area.Width - width);
        int y = Math.Clamp(anchor.Y - height / 3, area.Y, area.Y + area.Height - height);
        AppWindow.MoveAndResize(new RectInt32(x, y, width, height));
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
            args.AcceptedOperation = DataPackageOperation.Copy; Notice("");
        }
        catch (Exception ex) { Notice($"未能加入暂存抽屉：{ex.Message}"); }
        finally { deferral.Complete(); }
    }

    private void Render(bool animateAddition = false)
    {
        visuals.Cancel(); visuals.Dispose(); visuals = new();
        body.Children.Clear();
        var entries = snapshot.Items;
        bool pending = snapshot.ReceivingCount > 0;
        receiving.Visibility = pending ? Visibility.Visible : Visibility.Collapsed;
        receivingSpinner.IsActive = pending;
        receivingLabel.Text = pending ? $"正在接收 {snapshot.ReceivingCount} 项…" : "";
        send.IsEnabled = !pending && entries.Count > 0;
        expand.IsEnabled = expanded || entries.Count > 0;
        ((FontIcon)expand.Content).Glyph = expanded ? "\uE73F" : "\uE740";
        if (entries.Count == 0)
        {
            var empty = new StackPanel { Spacing = 10, VerticalAlignment = VerticalAlignment.Center, HorizontalAlignment = HorizontalAlignment.Center };
            empty.Children.Add(new FontIcon { Glyph = "\uE896", FontSize = 40, Opacity = .65 });
            empty.Children.Add(Label(pending ? "接收完成后即可拖出" : "拖入文件或文件夹", 14)); body.Children.Add(empty); return;
        }
        if (expanded)
        {
            var tiles = new Grid { ColumnSpacing = 8, RowSpacing = 12 };
            for (int col = 0; col < 4; col++) tiles.ColumnDefinitions.Add(new ColumnDefinition());
            int index = 0;
            foreach (var entry in entries.AsEnumerable().Reverse())
            {
                if (index % 4 == 0) tiles.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
                var tile = new StackPanel { Spacing = 4, Background = new SolidColorBrush(Colors.Transparent) };
                tile.Children.Add(Icon(entry, 58)); tile.Children.Add(Label(entry.Name, 12));
                AttachDrag(tile, [entry]); AutomationProperties.SetName(tile, entry.Name);
                Grid.SetColumn(tile, index % 4); Grid.SetRow(tile, index / 4); tiles.Children.Add(tile); index++;
            }
            body.Children.Add(new ScrollViewer { Content = tiles, HorizontalScrollBarVisibility = ScrollBarVisibility.Disabled, VerticalScrollBarVisibility = ScrollBarVisibility.Auto });
            return;
        }
        var stack = new Grid { Background = new SolidColorBrush(Colors.Transparent) };
        var face = entries.TakeLast(3).ToArray();
        for (int index = 0; index < face.Length; index++)
        {
            var image = Icon(face[index], 84);
            int depth = face.Length - 1 - index;
            image.RenderTransformOrigin = new global::Windows.Foundation.Point(.5, .7);
            image.RenderTransform = new CompositeTransform { Rotation = -7 * depth, TranslateX = -7 * depth, TranslateY = -10 - 2 * depth };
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
        var caption = Label(entries.Count == 1 ? entries[0].Name : $"{entries.Count} 个项目 · 拖出全部", 14);
        caption.VerticalAlignment = VerticalAlignment.Bottom; stack.Children.Add(caption);
        if (!pending) AttachDrag(stack, entries.ToArray());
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
            using var thumbnail = entry.Folder
                ? await (await StorageFolder.GetFolderFromPathAsync(entry.Path).AsTask(token)).GetThumbnailAsync(ThumbnailMode.SingleItem, (uint)size).AsTask(token)
                : await (await StorageFile.GetFileFromPathAsync(entry.Path).AsTask(token)).GetThumbnailAsync(ThumbnailMode.SingleItem, (uint)size).AsTask(token);
            if (thumbnail == null) return;
            var source = new BitmapImage(); await source.SetSourceAsync(thumbnail).AsTask(token);
            if (token.IsCancellationRequested) return;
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
        grip.PointerReleased += (_, _) => start = null;
        grip.PointerCaptureLost += (_, _) => start = null;
        grip.PointerMoved += (_, args) =>
        {
            if (start is not { } origin || Dragging) return;
            var point = args.GetCurrentPoint(grip);
            if (!point.Properties.IsLeftButtonPressed || Math.Max(Math.Abs(point.Position.X - origin.X), Math.Abs(point.Position.Y - origin.Y)) < 5) return;
            start = null; Dragging = true; grip.ReleasePointerCapture(args.Pointer);
            try
            {
                if (ShelfShellDrag.Copy(selection.Select(item => item.Path).ToArray(), () => closing) && !closing)
                    engine.ShelfRemove(selection.Select(item => item.Id).ToArray());
            }
            catch (Exception ex) { Notice($"拖出未完成，文件仍在抽屉里：{ex.Message}"); }
            finally { Dragging = false; if (!closing) Update(engine.GetState().Shelf); }
        };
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
    internal void Shutdown() { closing = true; accessibility.HighContrastChanged -= HighContrastChanged; visuals.Cancel(); visuals.Dispose(); Close(); }

    [DllImport("user32.dll")] private static extern nint GetWindowLongPtrW(nint hwnd, int index);
    [DllImport("user32.dll")] private static extern nint SetWindowLongPtrW(nint hwnd, int index, nint value);
    [DllImport("dwmapi.dll")] private static extern int DwmSetWindowAttribute(nint hwnd, uint attribute, ref uint value, int size);
    [DllImport("user32.dll")] private static extern nint MonitorFromPoint(PointInt32 point, uint flags);
    [DllImport("shcore.dll")] private static extern int GetDpiForMonitor(nint monitor, int type, out uint x, out uint y);
}
