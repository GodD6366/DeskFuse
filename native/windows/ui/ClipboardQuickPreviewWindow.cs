using System;
using System.IO;
using System.Runtime.InteropServices;
using Microsoft.UI;
using Microsoft.UI.Input;
using Microsoft.UI.Text;
using Microsoft.UI.Windowing;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Media.Imaging;
using Windows.Graphics;
using Windows.System;
using WinRT.Interop;

namespace DeskFuse.Windows;

/// <summary>
/// Dedicated floating Quick Preview window owned by <see cref="ClipboardHistoryWindow"/>.
/// Mirrors macOS <c>HistoryPanelQuickPreviewController</c>: borderless rounded floating stage,
/// aspect-ratio full-bleed image preview with no sidebar, large selectable text/code view,
/// bottom 48pt action bar with primary Paste capsule, and Space/Esc/Arrow/Enter keyboard contract.
/// </summary>
internal sealed class ClipboardQuickPreviewWindow : Window
{
    private const int GwlExStyle = -20;
    private const nint WsExToolWindow = 0x00000080;
    private const nint WsExAppWindow = 0x00040000;
    private const uint DwmwaUseImmersiveDarkMode = 20;
    private const uint DwmwaWindowCornerPreference = 33;
    private const uint DwmwcpRound = 2;

    private readonly NativeBridge _engine;
    private readonly Action<VirtualKey> _onNavigate;
    private readonly Action<bool> _onCommit;
    private readonly Action _onClosedByUser;
    private readonly Action _onDeactivatedOutside;
    private readonly IntPtr _hwnd;

    private readonly Grid _root;
    private readonly Grid _contentHost;
    private readonly Image _previewImage;
    private readonly ScrollViewer _textScroll;
    private readonly Border _codeContainer;
    private readonly TextBlock _previewText;
    private readonly StackPanel _unavailablePanel;
    private readonly TextBlock _unavailableText;
    private readonly Border _footerDivider;
    private readonly StackPanel _footerLeft;
    private readonly Button _pasteButton;

    private ClipboardItem? _currentItem;
    private bool _visible;
    private bool _closing;
    private bool _isDark;

    public IntPtr Handle => _hwnd;
    public bool IsVisible => _visible;
    public string? CurrentItemId => _currentItem?.Id;
    public UIElement CaptureRoot => _root;

    public ClipboardQuickPreviewWindow(
        NativeBridge engine,
        Action<VirtualKey> onNavigate,
        Action<bool> onCommit,
        Action onClosedByUser,
        Action onDeactivatedOutside)
    {
        _engine = engine;
        _onNavigate = onNavigate;
        _onCommit = onCommit;
        _onClosedByUser = onClosedByUser;
        _onDeactivatedOutside = onDeactivatedOutside;

        _root = new Grid
        {
            Background = DFTheme.Brush("DFStageBackgroundBrush"),
        };
        _root.RowDefinitions.Add(new RowDefinition { Height = new GridLength(1, GridUnitType.Star) });
        _root.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        _root.RowDefinitions.Add(new RowDefinition { Height = new GridLength(48) });

        _contentHost = new Grid();
        Grid.SetRow(_contentHost, 0);

        _previewImage = new Image
        {
            Stretch = Stretch.Uniform,
            HorizontalAlignment = HorizontalAlignment.Center,
            VerticalAlignment = VerticalAlignment.Center,
            Visibility = Visibility.Collapsed,
        };
        _contentHost.Children.Add(_previewImage);

        _previewText = new TextBlock
        {
            FontSize = 15,
            LineHeight = 24,
            TextWrapping = TextWrapping.Wrap,
            IsTextSelectionEnabled = true,
            Foreground = DFTheme.Brush("DFPrimaryTextBrush"),
        };

        _codeContainer = new Border
        {
            CornerRadius = new CornerRadius(10),
            Padding = new Thickness(18, 16, 18, 16),
            Background = new SolidColorBrush(Colors.Transparent),
            Child = _previewText,
        };

        _textScroll = new ScrollViewer
        {
            VerticalScrollBarVisibility = ScrollBarVisibility.Auto,
            HorizontalScrollBarVisibility = ScrollBarVisibility.Disabled,
            Padding = new Thickness(20, 18, 20, 18),
            Content = _codeContainer,
            Visibility = Visibility.Collapsed,
        };
        _contentHost.Children.Add(_textScroll);

        _unavailableText = new TextBlock
        {
            FontSize = 13,
            Foreground = DFTheme.Brush("DFSecondaryTextBrush"),
            HorizontalAlignment = HorizontalAlignment.Center,
        };
        _unavailablePanel = new StackPanel
        {
            Spacing = 8,
            HorizontalAlignment = HorizontalAlignment.Center,
            VerticalAlignment = VerticalAlignment.Center,
            Visibility = Visibility.Collapsed,
        };
        _unavailablePanel.Children.Add(DFIcons.Make(DFIconKind.AlertCircle, 24, DFTheme.Brush("DFSecondaryTextBrush")));
        _unavailablePanel.Children.Add(_unavailableText);
        _contentHost.Children.Add(_unavailablePanel);

        _root.Children.Add(_contentHost);

        _footerDivider = new Border
        {
            Height = 1,
            Background = DFTheme.Brush("DFDividerBrush"),
        };
        Grid.SetRow(_footerDivider, 1);
        _root.Children.Add(_footerDivider);

        var footerGrid = new Grid
        {
            Padding = new Thickness(14, 0, 14, 0),
        };
        footerGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        footerGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });

        _footerLeft = new StackPanel
        {
            Orientation = Orientation.Horizontal,
            Spacing = 8,
            VerticalAlignment = VerticalAlignment.Center,
        };
        Grid.SetColumn(_footerLeft, 0);
        footerGrid.Children.Add(_footerLeft);

        _pasteButton = new Button
        {
            Style = DFTheme.Style("DFPrimaryCtaButton"),
            Height = 30,
            MinHeight = 30,
            Padding = new Thickness(14, 0, 14, 0),
            CornerRadius = new CornerRadius(15),
            VerticalAlignment = VerticalAlignment.Center,
        };
        _pasteButton.Click += (_, _) => _onCommit(true);
        Grid.SetColumn(_pasteButton, 1);
        footerGrid.Children.Add(_pasteButton);

        Grid.SetRow(footerGrid, 2);
        _root.Children.Add(footerGrid);

        Content = _root;
        Title = "剪贴板预览";

        _hwnd = WindowNative.GetWindowHandle(this);
        ConfigureBorderlessChrome();

        AppWindow.Closing += (_, args) =>
        {
            if (_closing) return;
            args.Cancel = true;
            HidePreview();
            _onClosedByUser();
        };

        Activated += (_, args) =>
        {
            if (args.WindowActivationState == WindowActivationState.Deactivated && _visible)
            {
                _onDeactivatedOutside();
            }
        };

        _root.PreviewKeyDown += OnPreviewKeyDown;
    }

    private void ConfigureBorderlessChrome()
    {
        var presenter = OverlappedPresenter.Create();
        presenter.IsResizable = false;
        presenter.IsMaximizable = false;
        presenter.IsMinimizable = false;
        presenter.IsAlwaysOnTop = true;
        presenter.SetBorderAndTitleBar(hasBorder: true, hasTitleBar: false);
        AppWindow.SetPresenter(presenter);
        AppWindow.IsShownInSwitchers = false;

        // Mark as tool window so it never flashes in taskbar or Alt+Tab.
        var exStyle = GetWindowLongPtr(_hwnd, GwlExStyle);
        exStyle = (exStyle | WsExToolWindow) & ~WsExAppWindow;
        SetWindowLongPtr(_hwnd, GwlExStyle, exStyle);

        uint cornerPref = DwmwcpRound;
        DwmSetWindowAttribute(_hwnd, DwmwaWindowCornerPreference, ref cornerPref, sizeof(uint));
    }

    public void ApplyTheme(bool isDark)
    {
        _isDark = isDark;
        DFTheme.IsDark = isDark;
        _root.RequestedTheme = isDark ? ElementTheme.Dark : ElementTheme.Light;
        _root.Background = DFTheme.Brush("DFStageBackgroundBrush");
        _footerDivider.Background = DFTheme.Brush("DFDividerBrush");
        _previewText.Foreground = DFTheme.Brush("DFPrimaryTextBrush");
        _unavailableText.Foreground = DFTheme.Brush("DFSecondaryTextBrush");

        uint darkFlag = isDark ? 1u : 0u;
        DwmSetWindowAttribute(_hwnd, DwmwaUseImmersiveDarkMode, ref darkFlag, sizeof(uint));

        RebuildPasteButtonContent();
        if (_currentItem is not null)
        {
            RenderItem(_currentItem);
        }
    }

    public void ShowItem(ClipboardItem item, RectInt32 anchorPanelRect, bool isDockMode, bool isDark, bool activateWindow = true)
    {
        _currentItem = item;
        ApplyTheme(isDark);
        PositionNearPanel(item, anchorPanelRect, isDockMode);
        _visible = true;
        AppWindow.Show();
        if (activateWindow)
        {
            Activate();
        }
    }

    public void FollowItem(ClipboardItem item, RectInt32 anchorPanelRect, bool isDockMode)
    {
        if (!_visible) return;
        _currentItem = item;
        RenderItem(item);
        PositionNearPanel(item, anchorPanelRect, isDockMode);
    }

    public void HidePreview()
    {
        if (!_visible) return;
        _visible = false;
        _currentItem = null;
        _previewImage.Source = null;
        AppWindow.Hide();
    }

    public new void Close()
    {
        _closing = true;
        _visible = false;
        base.Close();
    }

    private void RebuildPasteButtonContent()
    {
        var panel = new StackPanel
        {
            Orientation = Orientation.Horizontal,
            Spacing = 5,
            VerticalAlignment = VerticalAlignment.Center,
        };
        panel.Children.Add(new TextBlock
        {
            Text = "粘贴",
            FontSize = 12.5,
            FontWeight = FontWeights.SemiBold,
            Foreground = DFTheme.Brush("DFPrimaryCtaFgBrush"),
            VerticalAlignment = VerticalAlignment.Center,
        });
        panel.Children.Add(new TextBlock
        {
            Text = "↵",
            FontSize = 11.5,
            FontWeight = FontWeights.Medium,
            Foreground = DFTheme.Brush("DFPrimaryCtaFgBrush"),
            Opacity = 0.75,
            VerticalAlignment = VerticalAlignment.Center,
        });
        _pasteButton.Content = panel;
    }

    private void RenderItem(ClipboardItem item)
    {
        _footerLeft.Children.Clear();
        _unavailablePanel.Visibility = Visibility.Collapsed;

        bool isImage = item.Kind == "image";
        if (isImage)
        {
            _textScroll.Visibility = Visibility.Collapsed;
            if (!string.IsNullOrWhiteSpace(item.ImagePath) && File.Exists(item.ImagePath))
            {
                try
                {
                    var bmp = new BitmapImage();
                    bmp.UriSource = new Uri(item.ImagePath);
                    _previewImage.Source = bmp;
                    _previewImage.Visibility = Visibility.Visible;
                }
                catch
                {
                    _previewImage.Source = null;
                    _previewImage.Visibility = Visibility.Collapsed;
                    ShowUnavailable("无法解码此图片预览");
                }
            }
            else
            {
                _previewImage.Source = null;
                _previewImage.Visibility = Visibility.Collapsed;
                ShowUnavailable("图片缓存不可用");
            }

            if (item.ImageWidth > 0 && item.ImageHeight > 0)
            {
                _footerLeft.Children.Add(MakeMicroBadge($"{item.ImageWidth} × {item.ImageHeight}"));
            }
            if (item.ByteCount > 0)
            {
                _footerLeft.Children.Add(MakeMicroBadge(ClipboardPanelFormatting.ChineseSize(item.ByteCount)));
            }
            _footerLeft.Children.Add(MakeFooterHint("Space / Esc 关闭 · 方向键切换"));
            return;
        }

        _previewImage.Source = null;
        _previewImage.Visibility = Visibility.Collapsed;
        var fullText = _engine.GetHistoryText(item.Id);
        if (string.IsNullOrEmpty(fullText)) fullText = item.Preview;
        if (string.IsNullOrEmpty(fullText)) fullText = item.Title;

        if (string.IsNullOrEmpty(fullText))
        {
            _textScroll.Visibility = Visibility.Collapsed;
            ShowUnavailable("没有可预览的文本内容");
        }
        else
        {
            bool isCode = ClipboardPanelFormatting.LooksLikeCode(fullText);
            _previewText.Text = fullText;
            _previewText.FontFamily = isCode
                ? new FontFamily("Cascadia Mono, Consolas, Courier New")
                : new FontFamily("Segoe UI Variable Text, Segoe UI, Microsoft YaHei UI");
            _previewText.FontSize = isCode ? 13 : 15;
            _previewText.LineHeight = isCode ? 21 : 24;
            _codeContainer.Background = isCode
                ? DFTheme.Brush("DFSubtleSurfaceBrush")
                : new SolidColorBrush(Colors.Transparent);
            _codeContainer.Padding = isCode
                ? new Thickness(16, 14, 16, 14)
                : new Thickness(6, 4, 6, 4);
            _textScroll.ChangeView(null, 0, null, disableAnimation: true);
            _textScroll.Visibility = Visibility.Visible;
        }

        var meta = ClipboardPanelFormatting.MetaBadgeLabel(item);
        if (!string.IsNullOrEmpty(meta))
        {
            _footerLeft.Children.Add(MakeMicroBadge(meta));
        }
        _footerLeft.Children.Add(MakeMicroBadge(item.IsRemote ? item.Source : "本机"));
        _footerLeft.Children.Add(MakeFooterHint("Space / Esc 关闭 · 方向键切换"));
    }

    private void ShowUnavailable(string message)
    {
        _unavailableText.Text = message;
        _unavailablePanel.Visibility = Visibility.Visible;
    }

    private Border MakeMicroBadge(string text)
    {
        return new Border
        {
            Background = DFTheme.Brush("DFGlassMicroBadgeBgBrush"),
            CornerRadius = new CornerRadius(6),
            Padding = new Thickness(7, 2.5, 7, 2.5),
            VerticalAlignment = VerticalAlignment.Center,
            Child = new TextBlock
            {
                Text = text,
                FontSize = 11,
                FontWeight = FontWeights.SemiBold,
                Foreground = DFTheme.Brush("DFSecondaryTextBrush"),
                MaxLines = 1,
            },
        };
    }

    private TextBlock MakeFooterHint(string text)
    {
        return new TextBlock
        {
            Text = text,
            FontSize = 11.5,
            Foreground = DFTheme.Brush("DFTertiaryTextBrush"),
            VerticalAlignment = VerticalAlignment.Center,
            TextTrimming = TextTrimming.CharacterEllipsis,
        };
    }

    private void PositionNearPanel(ClipboardItem item, RectInt32 anchorRect, bool isDockMode)
    {
        var centerPoint = new PointInt32(
            anchorRect.X + anchorRect.Width / 2,
            anchorRect.Y + anchorRect.Height / 2);
        var area = DisplayArea.GetFromPoint(centerPoint, DisplayAreaFallback.Nearest).WorkArea;
        var dpiScale = Math.Max(1.0, GetDpiForWindow(_hwnd) / 96.0);
        var gap = (int)Math.Round(12 * dpiScale);
        var margin = (int)Math.Round(12 * dpiScale);

        double logicalW = 600;
        double logicalH = 440;
        if (item.Kind == "image" && item.ImageWidth > 0 && item.ImageHeight > 0)
        {
            double maxImgW = Math.Min(760, (area.Width / dpiScale) - 48);
            double maxImgH = Math.Min(540, (area.Height / dpiScale) - (isDockMode ? 380 : 80));
            maxImgW = Math.Max(400, maxImgW);
            maxImgH = Math.Max(280, maxImgH);

            double aspect = (double)item.ImageWidth / item.ImageHeight;
            double fitW = Math.Min(maxImgW, item.ImageWidth);
            double fitH = fitW / aspect;
            if (fitH > maxImgH)
            {
                fitH = maxImgH;
                fitW = fitH * aspect;
            }
            logicalW = Math.Clamp(fitW, 400, maxImgW);
            logicalH = Math.Clamp(fitH + 48, 300, maxImgH + 48);
        }

        int width = Math.Min((int)Math.Round(logicalW * dpiScale), Math.Max(320, area.Width - margin * 2));
        int height = Math.Min((int)Math.Round(logicalH * dpiScale), Math.Max(240, area.Height - margin * 2));

        int x, y;
        if (isDockMode)
        {
            x = area.X + (area.Width - width) / 2;
            y = anchorRect.Y - height - gap;
            if (y < area.Y + margin) y = area.Y + margin;
        }
        else
        {
            // Prefer left of vertical panel; if not enough space, place to the right; else center.
            if (anchorRect.X - gap - width >= area.X + margin)
            {
                x = anchorRect.X - gap - width;
            }
            else if (anchorRect.X + anchorRect.Width + gap + width <= area.X + area.Width - margin)
            {
                x = anchorRect.X + anchorRect.Width + gap;
            }
            else
            {
                x = area.X + (area.Width - width) / 2;
            }
            y = anchorRect.Y + (anchorRect.Height - height) / 2;
        }

        x = Math.Clamp(x, area.X + margin, Math.Max(area.X + margin, area.X + area.Width - width - margin));
        y = Math.Clamp(y, area.Y + margin, Math.Max(area.Y + margin, area.Y + area.Height - height - margin));
        AppWindow.MoveAndResize(new RectInt32(x, y, width, height));
    }

    private void OnPreviewKeyDown(object sender, KeyRoutedEventArgs e)
    {
        bool ctrl = IsKeyDown(VirtualKey.Control);
        bool alt = IsKeyDown(VirtualKey.Menu);
        bool shift = IsKeyDown(VirtualKey.Shift);

        if (e.Key is VirtualKey.Space or VirtualKey.Escape && !ctrl && !alt && !shift)
        {
            HidePreview();
            _onClosedByUser();
            e.Handled = true;
            return;
        }
        if (e.Key == VirtualKey.Enter && !ctrl && !shift)
        {
            _onCommit(!alt);
            e.Handled = true;
            return;
        }
        if (e.Key == VirtualKey.C && ctrl && !alt && string.IsNullOrEmpty(_previewText.SelectedText))
        {
            _onCommit(false);
            e.Handled = true;
            return;
        }
        if (e.Key is VirtualKey.Up or VirtualKey.Down or VirtualKey.Left or VirtualKey.Right && !ctrl && !alt && !shift)
        {
            _onNavigate(e.Key);
            e.Handled = true;
        }
    }

    private static bool IsKeyDown(VirtualKey key) =>
        (InputKeyboardSource.GetKeyStateForCurrentThread(key) & global::Windows.UI.Core.CoreVirtualKeyStates.Down) != 0;

    [DllImport("user32.dll")] private static extern uint GetDpiForWindow(IntPtr hwnd);
    [DllImport("user32.dll", EntryPoint = "GetWindowLongPtrW")] private static extern nint GetWindowLongPtr(IntPtr hWnd, int nIndex);
    [DllImport("user32.dll", EntryPoint = "SetWindowLongPtrW")] private static extern nint SetWindowLongPtr(IntPtr hWnd, int nIndex, nint dwNewLong);
    [DllImport("dwmapi.dll")] private static extern int DwmSetWindowAttribute(IntPtr hwnd, uint dwAttribute, ref uint pvAttribute, int cbAttribute);
}
