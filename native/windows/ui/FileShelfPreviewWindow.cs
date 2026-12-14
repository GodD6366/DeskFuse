using System;
using System.IO;
using System.Threading;
using System.Threading.Tasks;
using Microsoft.UI.Input;
using Microsoft.UI.Windowing;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Media.Imaging;
using Windows.Graphics;
using Windows.Storage;
using Windows.Storage.FileProperties;
using Windows.System;

namespace DeskFuse.Windows;

internal sealed class FileShelfPreviewWindow : Window
{
    private readonly CancellationTokenSource loading = new();
    private readonly Grid stage = new() { IsTabStop = true, Background = DFTheme.Brush("DFStageBackgroundBrush") };

    internal FileShelfPreviewWindow(ShelfEntry item, DisplayArea display, Action returnFocus)
    {
        Title = item.Name;
        Content = stage;
        stage.RequestedTheme = DFTheme.IsDark ? ElementTheme.Dark : ElementTheme.Light;
        var presenter = OverlappedPresenter.Create();
        presenter.IsAlwaysOnTop = true;
        AppWindow.SetPresenter(presenter);
        AppWindow.IsShownInSwitchers = false;
        var area = display.WorkArea;
        int width = (int)(area.Width * .88), height = (int)(area.Height * .88);
        AppWindow.MoveAndResize(new RectInt32(area.X + (area.Width - width) / 2, area.Y + (area.Height - height) / 2, width, height));
        stage.Loaded += (_, _) => stage.Focus(FocusState.Programmatic);
        stage.PreviewKeyDown += (_, args) =>
        {
            if (args.Key is not (VirtualKey.Space or VirtualKey.Escape) || !PlainKey(args)) return;
            Close();
            returnFocus();
        };
        Closed += (_, _) => { loading.Cancel(); loading.Dispose(); };
        stage.Children.Add(new ProgressRing { IsActive = true });
        _ = LoadAsync(item, Math.Max(width, height), loading.Token);
    }

    internal static bool PlainKey(KeyRoutedEventArgs args)
    {
        static bool Down(VirtualKey key) =>
            (InputKeyboardSource.GetKeyStateForCurrentThread(key) & global::Windows.UI.Core.CoreVirtualKeyStates.Down) != 0;
        if (Down(VirtualKey.Control) || Down(VirtualKey.Menu) || Down(VirtualKey.Shift)
            || Down(VirtualKey.LeftWindows) || Down(VirtualKey.RightWindows)) return false;
        args.Handled = true;
        return !args.KeyStatus.WasKeyDown;
    }

    private async Task LoadAsync(ShelfEntry item, int pixels, CancellationToken token)
    {
        try
        {
            if (!item.Folder && Path.GetExtension(item.Path).ToLowerInvariant() is ".txt" or ".md" or ".log" or ".csv" or ".json" or ".xml" or ".yaml" or ".yml")
            {
                var file = await StorageFile.GetFileFromPathAsync(item.Path).AsTask(token);
                using var stream = await file.OpenReadAsync().AsTask(token);
                using var reader = new StreamReader(stream.AsStreamForRead());
                var buffer = new char[128 * 1024];
                int count = await reader.ReadBlockAsync(buffer.AsMemory(), token);
                token.ThrowIfCancellationRequested();
                var text = new TextBlock { Text = new string(buffer, 0, count), TextWrapping = TextWrapping.Wrap,
                    IsTextSelectionEnabled = true, FontSize = 16, Foreground = DFTheme.Brush("DFPrimaryTextBrush") };
                stage.Children.Clear();
                stage.Children.Add(new ScrollViewer
                {
                    Content = text, Padding = new Thickness(32), MaxWidth = 960,
                    HorizontalContentAlignment = HorizontalAlignment.Stretch, HorizontalAlignment = HorizontalAlignment.Stretch,
                    VerticalContentAlignment = VerticalAlignment.Center,
                });
                if (count == buffer.Length) Title += " · 仅预览开头";
                return;
            }
            var image = await LoadImageAsync(item, pixels, token);
            token.ThrowIfCancellationRequested();
            stage.Children.Clear();
            if (image != null)
                stage.Children.Add(new Image { Source = image, Stretch = Stretch.Uniform });
            else
                Message(item.Name + (item.Folder ? "\n文件夹" : "\n此文件没有可用预览"), item.Folder ? DFIconKind.Folder : DFIconKind.File);
        }
        catch (Exception)
        {
            if (!token.IsCancellationRequested) Message("无法预览，请确认原文件仍可访问。");
        }
    }

    private void Message(string text, DFIconKind icon = DFIconKind.AlertCircle)
    {
        stage.Children.Clear();
        var caption = new StackPanel { Spacing = 12, MaxWidth = 520, VerticalAlignment = VerticalAlignment.Center };
        caption.Children.Add(DFIcons.Make(icon, 40, DFTheme.Brush("DFTertiaryTextBrush")));
        caption.Children.Add(new TextBlock { Text = text, TextAlignment = TextAlignment.Center,
            TextWrapping = TextWrapping.Wrap, Foreground = DFTheme.Brush("DFSecondaryTextBrush") });
        stage.Children.Add(caption);
    }

    internal static async Task<BitmapImage?> LoadImageAsync(ShelfEntry item, int pixels, CancellationToken token, bool allowIcon = false)
    {
        var file = item.Folder ? null : await StorageFile.GetFileFromPathAsync(item.Path).AsTask(token);
        if (file != null && file.ContentType.StartsWith("image/", StringComparison.OrdinalIgnoreCase))
        {
            try
            {
                using var stream = await file.OpenReadAsync().AsTask(token);
                var properties = await file.Properties.GetImagePropertiesAsync().AsTask(token);
                var bitmap = new BitmapImage();
                if (properties.Height > properties.Width) bitmap.DecodePixelHeight = pixels;
                else bitmap.DecodePixelWidth = pixels;
                await bitmap.SetSourceAsync(stream).AsTask(token);
                return bitmap;
            }
            catch (Exception) when (!token.IsCancellationRequested) { /* Fall back to the shell provider. */ }
        }
        using var thumbnail = file != null
            ? await file.GetThumbnailAsync(ThumbnailMode.SingleItem, (uint)pixels).AsTask(token)
            : await (await StorageFolder.GetFolderFromPathAsync(item.Path).AsTask(token)).GetThumbnailAsync(ThumbnailMode.SingleItem, (uint)pixels).AsTask(token);
        if (thumbnail == null || (!allowIcon && thumbnail.Type == ThumbnailType.Icon)) return null;
        var source = new BitmapImage();
        await source.SetSourceAsync(thumbnail).AsTask(token);
        return source;
    }
}
