using System;
using System.IO;
using System.Runtime.InteropServices;
using Microsoft.UI;
using Microsoft.UI.Text;
using Microsoft.UI.Windowing;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Media.Imaging;
using Windows.Graphics;
using WinRT.Interop;

namespace DeskFuse.Windows;

/// <summary>
/// Non-activating borderless hover preview window owned by <see cref="ClipboardHistoryWindow"/>
/// for horizontal dock mode. Always positioned strictly in the blank space ABOVE the horizontal
/// dock via <see cref="DockHoverPreviewStateMachine.ComputeFrameAboveDock"/>, using
/// <c>WS_EX_NOACTIVATE</c> + <c>AppWindow.Show(false)</c> so hovering never steals keyboard focus
/// from the dock panel.
/// </summary>
internal sealed class ClipboardHoverPreviewWindow : Window
{
    private const double FooterHeightDip = 32;

    private static readonly IntPtr HwndTopmost = new(-1);
    private const uint SwpNoSize = 0x0001;
    private const uint SwpNoMove = 0x0002;
    private const uint SwpNoActivate = 0x0010;

    private const int GwlExStyle = -20;
    private const nint WsExToolWindow = 0x00000080;
    private const nint WsExAppWindow = 0x00040000;
    private const nint WsExNoActivate = 0x08000000;
    private const uint DwmwaUseImmersiveDarkMode = 20;
    private const uint DwmwaWindowCornerPreference = 33;
    private const uint DwmwcpRound = 2;

    private readonly NativeBridge _engine;
    private readonly Action<bool> _onPointerHoverChanged;
    private readonly IntPtr _hwnd;

    private readonly Grid _root;
    private readonly Grid _contentHost;
    private readonly Image _previewImage;
    private readonly ScrollViewer _textScroll;
    private readonly Border _codeContainer;
    private readonly TextBlock _previewText;
    private readonly ScrollViewer _linkScroll;
    private readonly Border _linkIconBadge;
    private readonly TextBlock _linkHostText;
    private readonly Border _linkUrlBox;
    private readonly TextBlock _linkUrlText;
    private readonly StackPanel _unavailablePanel;
    private readonly Border _unavailableIconHost;
    private readonly TextBlock _unavailableText;
    private readonly Border _footerDivider;
    private readonly StackPanel _footerLeft;
    private readonly TextBlock _footerHint;

    private ClipboardItem? _currentItem;
    private string _currentFullText = "";
    private bool _visible;
    private bool _closing;
    private bool _isDark;
    private bool _themeApplied;

    public IntPtr Handle => _hwnd;
    public bool IsVisible => _visible;
    public string? CurrentItemId => _currentItem?.Id;

    public ClipboardHoverPreviewWindow(NativeBridge engine, Action<bool> onPointerHoverChanged)
    {
        _engine = engine;
        _onPointerHoverChanged = onPointerHoverChanged;

        _root = new Grid
        {
            Background = DFTheme.Brush("DFStageBackgroundBrush"),
        };
        _root.RowDefinitions.Add(new RowDefinition { Height = new GridLength(1, GridUnitType.Star) });
        _root.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        _root.RowDefinitions.Add(new RowDefinition { Height = new GridLength(FooterHeightDip) });

        _contentHost = new Grid();
        Grid.SetRow(_contentHost, 0);

        // 1. Aspect-ratio full-bleed image stage (no crop, no sidebar).
        _previewImage = new Image
        {
            Stretch = Stretch.Uniform,
            Visibility = Visibility.Collapsed,
        };
        _contentHost.Children.Add(_previewImage);

        // 2. Scrollable selectable text / code view.
        _previewText = new TextBlock
        {
            FontSize = 13.5,
            LineHeight = 21,
            TextWrapping = TextWrapping.Wrap,
            IsTextSelectionEnabled = true,
            Foreground = DFTheme.Brush("DFPrimaryTextBrush"),
        };

        _codeContainer = new Border
        {
            CornerRadius = new CornerRadius(8),
            Padding = new Thickness(14, 12, 14, 12),
            Background = new SolidColorBrush(Colors.Transparent),
            Child = _previewText,
        };

        _textScroll = new ScrollViewer
        {
            VerticalScrollBarVisibility = ScrollBarVisibility.Auto,
            HorizontalScrollBarVisibility = ScrollBarVisibility.Disabled,
            Padding = new Thickness(16, 14, 16, 14),
            Content = _codeContainer,
            Visibility = Visibility.Collapsed,
        };
        _contentHost.Children.Add(_textScroll);

        // 3. Dedicated wrapped full-URL link view (selectable).
        _linkIconBadge = new Border
        {
            Width = 28,
            Height = 28,
            CornerRadius = new CornerRadius(7),
            Background = DFTheme.ClipTintSoftBrush("link"),
            VerticalAlignment = VerticalAlignment.Center,
            Child = DFIcons.Make(DFIconKind.Link, 13, DFTheme.ClipTintBrush("link"), strokeWidth: 2.0),
        };
        _linkHostText = new TextBlock
        {
            FontSize = 13.5,
            FontWeight = FontWeights.SemiBold,
            Foreground = DFTheme.Brush("DFPrimaryTextBrush"),
            VerticalAlignment = VerticalAlignment.Center,
            MaxLines = 1,
            TextTrimming = TextTrimming.CharacterEllipsis,
        };
        var linkHeader = new Grid { ColumnSpacing = 8 };
        linkHeader.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        linkHeader.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        Grid.SetColumn(_linkIconBadge, 0);
        Grid.SetColumn(_linkHostText, 1);
        linkHeader.Children.Add(_linkIconBadge);
        linkHeader.Children.Add(_linkHostText);

        _linkUrlText = new TextBlock
        {
            FontFamily = new FontFamily("Cascadia Mono, Consolas, Courier New"),
            FontSize = 12.5,
            LineHeight = 19,
            TextWrapping = TextWrapping.Wrap,
            IsTextSelectionEnabled = true,
            Foreground = DFTheme.ClipTintBrush("link"),
        };
        _linkUrlBox = new Border
        {
            CornerRadius = new CornerRadius(8),
            Padding = new Thickness(12, 10, 12, 10),
            Background = DFTheme.Brush("DFSubtleSurfaceBrush"),
            Child = _linkUrlText,
        };

        var linkStack = new StackPanel { Spacing = 10 };
        linkStack.Children.Add(linkHeader);
        linkStack.Children.Add(_linkUrlBox);

        _linkScroll = new ScrollViewer
        {
            VerticalScrollBarVisibility = ScrollBarVisibility.Auto,
            HorizontalScrollBarVisibility = ScrollBarVisibility.Disabled,
            Padding = new Thickness(16, 14, 16, 14),
            Content = linkStack,
            Visibility = Visibility.Collapsed,
        };
        _contentHost.Children.Add(_linkScroll);

        // 4. Unavailable placeholder.
        _unavailableIconHost = new Border
        {
            HorizontalAlignment = HorizontalAlignment.Center,
            Child = DFIcons.Make(DFIconKind.AlertCircle, 22, DFTheme.Brush("DFSecondaryTextBrush")),
        };
        _unavailableText = new TextBlock
        {
            FontSize = 12.5,
            Foreground = DFTheme.Brush("DFSecondaryTextBrush"),
            HorizontalAlignment = HorizontalAlignment.Center,
        };
        _unavailablePanel = new StackPanel
        {
            Spacing = 6,
            HorizontalAlignment = HorizontalAlignment.Center,
            VerticalAlignment = VerticalAlignment.Center,
            Visibility = Visibility.Collapsed,
        };
        _unavailablePanel.Children.Add(_unavailableIconHost);
        _unavailablePanel.Children.Add(_unavailableText);
        _contentHost.Children.Add(_unavailablePanel);

        _root.Children.Add(_contentHost);

        // Footer divider + compact 32pt footer bar.
        _footerDivider = new Border
        {
            Height = 1,
            Background = DFTheme.Brush("DFDividerBrush"),
        };
        Grid.SetRow(_footerDivider, 1);
        _root.Children.Add(_footerDivider);

        var footerGrid = new Grid
        {
            Padding = new Thickness(12, 0, 12, 0),
            ColumnSpacing = 8,
        };
        footerGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        footerGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });

        _footerLeft = new StackPanel
        {
            Orientation = Orientation.Horizontal,
            Spacing = 6,
            VerticalAlignment = VerticalAlignment.Center,
        };
        Grid.SetColumn(_footerLeft, 0);
        footerGrid.Children.Add(_footerLeft);

        _footerHint = new TextBlock
        {
            Text = "Space 大图预览",
            FontSize = 11,
            Foreground = DFTheme.Brush("DFTertiaryTextBrush"),
            VerticalAlignment = VerticalAlignment.Center,
            MaxLines = 1,
        };
        Grid.SetColumn(_footerHint, 1);
        footerGrid.Children.Add(_footerHint);
        footerGrid.SizeChanged += (_, e) =>
        {
            _footerHint.Visibility = e.NewSize.Width >= 380 ? Visibility.Visible : Visibility.Collapsed;
            _footerLeft.Visibility = e.NewSize.Width >= 240 ? Visibility.Visible : Visibility.Collapsed;
        };

        Grid.SetRow(footerGrid, 2);
        _root.Children.Add(footerGrid);

        Content = _root;
        Title = "剪贴板悬停预览";

        _hwnd = WindowNative.GetWindowHandle(this);
        ConfigureBorderlessNoActivateChrome();

        AppWindow.Closing += (_, args) =>
        {
            if (_closing) return;
            args.Cancel = true;
            HidePreview();
        };

        _root.PointerEntered += (_, _) =>
        {
            if (_visible) _onPointerHoverChanged(true);
        };
        _root.PointerExited += (_, _) =>
        {
            if (_visible) _onPointerHoverChanged(false);
        };
    }

    private void ConfigureBorderlessNoActivateChrome()
    {
        var presenter = OverlappedPresenter.Create();
        presenter.IsResizable = false;
        presenter.IsMaximizable = false;
        presenter.IsMinimizable = false;
        presenter.IsAlwaysOnTop = true;
        presenter.SetBorderAndTitleBar(hasBorder: true, hasTitleBar: false);
        AppWindow.SetPresenter(presenter);
        AppWindow.IsShownInSwitchers = false;

        var exStyle = GetWindowLongPtr(_hwnd, GwlExStyle);
        exStyle = (exStyle | WsExToolWindow | WsExNoActivate) & ~WsExAppWindow;
        SetWindowLongPtr(_hwnd, GwlExStyle, exStyle);

        uint cornerPref = DwmwcpRound;
        DwmSetWindowAttribute(_hwnd, DwmwaWindowCornerPreference, ref cornerPref, sizeof(uint));
    }

    public void ApplyTheme(bool isDark)
    {
        _isDark = isDark;
        _themeApplied = true;
        _root.RequestedTheme = isDark ? ElementTheme.Dark : ElementTheme.Light;
        _root.Background = DFTheme.Brush("DFStageBackgroundBrush");
        _footerDivider.Background = DFTheme.Brush("DFDividerBrush");
        _previewText.Foreground = DFTheme.Brush("DFPrimaryTextBrush");
        _linkIconBadge.Background = DFTheme.ClipTintSoftBrush("link");
        _linkIconBadge.Child = DFIcons.Make(DFIconKind.Link, 13, DFTheme.ClipTintBrush("link"), strokeWidth: 2.0);
        _linkHostText.Foreground = DFTheme.Brush("DFPrimaryTextBrush");
        _linkUrlBox.Background = DFTheme.Brush("DFSubtleSurfaceBrush");
        _linkUrlText.Foreground = DFTheme.ClipTintBrush("link");
        _unavailableIconHost.Child = DFIcons.Make(DFIconKind.AlertCircle, 22, DFTheme.Brush("DFSecondaryTextBrush"));
        _unavailableText.Foreground = DFTheme.Brush("DFSecondaryTextBrush");
        _footerHint.Foreground = DFTheme.Brush("DFTertiaryTextBrush");

        uint darkFlag = isDark ? 1u : 0u;
        DwmSetWindowAttribute(_hwnd, DwmwaUseImmersiveDarkMode, ref darkFlag, sizeof(uint));

        if (_currentItem is not null)
        {
            RenderItem(_currentItem, _currentFullText);
        }
    }

    public void ShowOrSwitch(
        ClipboardItem item,
        RectInt32 cardRect,
        RectInt32 dockRect,
        bool isDark,
        double dpiScale = 0)
    {
        _currentItem = item;
        _currentFullText = ResolveFullText(item);

        if (!_themeApplied || _isDark != isDark)
        {
            ApplyTheme(isDark);
        }
        else
        {
            RenderItem(item, _currentFullText);
        }

        var frame = ComputeFrameAboveDock(item, _currentFullText, cardRect, dockRect, dpiScale);
        bool wasVisible = _visible;
        _visible = true;
        AppWindow.MoveAndResize(frame);
        if (!wasVisible)
        {
            AppWindow.Show(false);
        }
        SetWindowPos(_hwnd, HwndTopmost, 0, 0, 0, 0, SwpNoMove | SwpNoSize | SwpNoActivate);
    }

    public void HidePreview()
    {
        if (!_visible) return;
        _visible = false;
        _currentItem = null;
        _currentFullText = "";
        _previewImage.Source = null;
        AppWindow.Hide();
    }

    public new void Close()
    {
        _closing = true;
        _visible = false;
        _currentItem = null;
        _currentFullText = "";
        _previewImage.Source = null;
        base.Close();
    }

    private string ResolveFullText(ClipboardItem item)
    {
        if (item.Kind == "image") return "";
        var fullText = _engine.GetHistoryText(item.Id);
        if (string.IsNullOrEmpty(fullText)) fullText = item.Preview;
        if (string.IsNullOrEmpty(fullText)) fullText = item.Title;
        return fullText;
    }

    private void RenderItem(ClipboardItem item, string fullText)
    {
        _footerLeft.Children.Clear();
        _unavailablePanel.Visibility = Visibility.Collapsed;
        _previewImage.Visibility = Visibility.Collapsed;
        _textScroll.Visibility = Visibility.Collapsed;
        _linkScroll.Visibility = Visibility.Collapsed;

        var effectiveKind = ClipboardPanelFormatting.EffectiveKind(item);
        if (effectiveKind == "image")
        {
            if (!string.IsNullOrWhiteSpace(item.ImagePath) && File.Exists(item.ImagePath))
            {
                try
                {
                    var bmp = new BitmapImage();
                    bmp.ImageFailed += (_, _) =>
                    {
                        if (_previewImage.Source != bmp) return;
                        _previewImage.Source = null;
                        _previewImage.Visibility = Visibility.Collapsed;
                        ShowUnavailable("无法解码此图片预览");
                    };
                    _previewImage.Source = bmp;
                    _previewImage.Visibility = Visibility.Visible;
                    bmp.UriSource = new Uri(item.ImagePath);
                }
                catch
                {
                    _previewImage.Source = null;
                    ShowUnavailable("无法解码此图片预览");
                }
            }
            else
            {
                _previewImage.Source = null;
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
            _footerLeft.Children.Add(MakeMicroBadge(item.IsRemote ? item.Source : "本机"));
            return;
        }

        _previewImage.Source = null;

        if (effectiveKind == "link")
        {
            var urlText = string.IsNullOrWhiteSpace(fullText) ? item.Preview : fullText.Trim();
            if (string.IsNullOrEmpty(urlText))
            {
                ShowUnavailable("没有可预览的链接内容");
            }
            else
            {
                var parts = ClipboardPanelFormatting.LinkParts(urlText);
                _linkHostText.Text = parts?.Host ?? ClipboardPanelFormatting.PanelTitle(item);
                _linkUrlText.Text = urlText;
                _linkScroll.ChangeView(null, 0, null, disableAnimation: true);
                _linkScroll.Visibility = Visibility.Visible;
            }
        }
        else if (string.IsNullOrEmpty(fullText))
        {
            ShowUnavailable("没有可预览的文本内容");
        }
        else
        {
            bool isCode = ClipboardPanelFormatting.LooksLikeCode(fullText);
            _previewText.Text = fullText;
            _previewText.FontFamily = isCode
                ? new FontFamily("Cascadia Mono, Consolas, Courier New")
                : new FontFamily("Segoe UI Variable Text, Segoe UI, Microsoft YaHei UI");
            _previewText.FontSize = isCode ? 12.5 : 13.5;
            _previewText.LineHeight = isCode ? 19.5 : 21;
            _codeContainer.Background = isCode
                ? DFTheme.Brush("DFSubtleSurfaceBrush")
                : new SolidColorBrush(Colors.Transparent);
            _codeContainer.Padding = isCode
                ? new Thickness(14, 12, 14, 12)
                : new Thickness(2, 0, 2, 0);
            _textScroll.ChangeView(null, 0, null, disableAnimation: true);
            _textScroll.Visibility = Visibility.Visible;
        }

        var meta = ClipboardPanelFormatting.MetaBadgeLabel(item);
        if (!string.IsNullOrEmpty(meta))
        {
            _footerLeft.Children.Add(MakeMicroBadge(meta));
        }
        _footerLeft.Children.Add(MakeMicroBadge(item.IsRemote ? item.Source : "本机"));
    }

    private RectInt32 ComputeFrameAboveDock(
        ClipboardItem item,
        string fullText,
        RectInt32 cardRect,
        RectInt32 dockRect,
        double dpiScale)
    {
        var anchorPoint = new PointInt32(
            dockRect.X + dockRect.Width / 2,
            dockRect.Y + dockRect.Height / 2);
        var workArea = DisplayArea.GetFromPoint(anchorPoint, DisplayAreaFallback.Nearest).WorkArea;

        double scale = dpiScale > 0 ? dpiScale : Math.Max(1.0, GetDpiForWindow(_hwnd) / 96.0);
        var config = DockHoverPreviewConfig.Default;
        int gapPx = (int)Math.Round(config.DockGapDip * scale);
        int marginPx = (int)Math.Round(config.ScreenMarginDip * scale);

        double availableW = Math.Max(280, (workArea.Width - marginPx * 2) / scale);
        double availableH = Math.Max(120, ((dockRect.Y - gapPx) - (workArea.Y + marginPx)) / scale);

        double logicalW;
        double logicalH;

        var effectiveKind = ClipboardPanelFormatting.EffectiveKind(item);
        if (effectiveKind == "image")
        {
            double maxImgW = Math.Max(260, Math.Min(960, availableW * 0.8));
            double maxImgH = Math.Max(78, Math.Min(720, availableH - FooterHeightDip));
            double maxTotalH = maxImgH + FooterHeightDip;

            if (item.ImageWidth > 0 && item.ImageHeight > 0)
            {
                double aspect = (double)item.ImageWidth / item.ImageHeight;
                double fitW = maxImgW;
                double fitH = fitW / aspect;
                if (fitH > maxImgH)
                {
                    fitH = maxImgH;
                    fitW = fitH * aspect;
                }
                logicalW = ClampSafe(fitW, 120, maxImgW);
                logicalH = ClampSafe(fitH + FooterHeightDip, 84, maxTotalH);
            }
            else
            {
                logicalW = Math.Min(480, maxImgW);
                logicalH = Math.Min(320, maxTotalH);
            }
        }
        else if (effectiveKind == "link")
        {
            var urlText = string.IsNullOrWhiteSpace(fullText) ? item.Preview : fullText.Trim();
            int estLines = Math.Clamp((int)Math.Ceiling(Math.Max(1, urlText.Length) / 50.0), 1, 8);
            logicalW = ClampSafe(urlText.Length > 70 ? 620 : 520, 380, Math.Min(720, availableW));
            logicalH = ClampSafe(86 + estLines * 20 + FooterHeightDip, 170, Math.Min(380, availableH));
        }
        else if (ClipboardPanelFormatting.LooksLikeCode(fullText))
        {
            int estLines = EstimateWrappedLines(fullText, charsPerLine: 80, maxLines: 28);
            logicalW = ClampSafe(720, 400, Math.Min(820, availableW));
            logicalH = ClampSafe(56 + estLines * 20 + FooterHeightDip, 200, Math.Min(600, availableH));
        }
        else
        {
            int estLines = EstimateWrappedLines(fullText, charsPerLine: 54, maxLines: 24);
            logicalW = ClampSafe(fullText.Length > 180 || estLines > 4 ? 640 : 500, 340, Math.Min(720, availableW));
            logicalH = ClampSafe(38 + estLines * 21.5 + FooterHeightDip, 160, Math.Min(560, availableH));
        }

        int preferredWidthPx = (int)Math.Round(logicalW * scale);
        int preferredHeightPx = (int)Math.Round(logicalH * scale);

        return DockHoverPreviewStateMachine.ComputeFrameAboveDock(
            cardRect,
            dockRect,
            workArea,
            preferredWidthPx,
            preferredHeightPx,
            gapPx,
            marginPx);
    }

    private static double ClampSafe(double value, double min, double max)
    {
        if (max <= min) return max;
        return Math.Clamp(value, min, max);
    }

    private static int EstimateWrappedLines(string text, int charsPerLine, int maxLines)
    {
        if (string.IsNullOrEmpty(text)) return 1;
        int limit = Math.Min(text.Length, 4096);
        int lines = 1;
        int col = 0;

        for (int i = 0; i < limit; i++)
        {
            char c = text[i];
            if (c == '\n')
            {
                lines++;
                col = 0;
            }
            else if (c != '\r')
            {
                // Approximate wide CJK glyphs as 2 narrow columns.
                col += c > 0x7F ? 2 : 1;
                if (col >= charsPerLine)
                {
                    lines++;
                    col = 0;
                }
            }

            if (lines >= maxLines) return maxLines;
        }

        return Math.Max(1, lines);
    }

    private void ShowUnavailable(string message)
    {
        _unavailableText.Text = message;
        _unavailablePanel.Visibility = Visibility.Visible;
    }

    private static Border MakeMicroBadge(string text)
    {
        return new Border
        {
            Background = DFTheme.Brush("DFGlassMicroBadgeBgBrush"),
            CornerRadius = new CornerRadius(6),
            Padding = new Thickness(6.5, 2, 6.5, 2),
            VerticalAlignment = VerticalAlignment.Center,
            Child = new TextBlock
            {
                Text = text,
                FontSize = 10.5,
                FontWeight = FontWeights.SemiBold,
                Foreground = DFTheme.Brush("DFSecondaryTextBrush"),
                MaxLines = 1,
                TextTrimming = TextTrimming.CharacterEllipsis,
                MaxWidth = 140,
            },
        };
    }

    [DllImport("user32.dll", SetLastError = true)]
    private static extern bool SetWindowPos(
        IntPtr hWnd,
        IntPtr hWndInsertAfter,
        int x,
        int y,
        int cx,
        int cy,
        uint uFlags);

    [DllImport("user32.dll")] private static extern uint GetDpiForWindow(IntPtr hwnd);
    [DllImport("user32.dll", EntryPoint = "GetWindowLongPtrW")] private static extern nint GetWindowLongPtr(IntPtr hWnd, int nIndex);
    [DllImport("user32.dll", EntryPoint = "SetWindowLongPtrW")] private static extern nint SetWindowLongPtr(IntPtr hWnd, int nIndex, nint dwNewLong);
    [DllImport("dwmapi.dll")] private static extern int DwmSetWindowAttribute(IntPtr hwnd, uint dwAttribute, ref uint pvAttribute, int cbAttribute);
}
