using System;
using System.Diagnostics;
using Microsoft.UI;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Documents;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Media.Imaging;
using Microsoft.UI.Xaml.Shapes;

namespace DeskFuse.Windows;

public sealed partial class MainWindow
{
    private const uint WmPowerBroadcast = 0x0218;
    private const int PbtApmResumeSuspend = 0x0007;
    private const int PbtApmResumeAutomatic = 0x0012;

    private readonly WindowsUpdateService _updates = new();
    private WindowsUpdateSnapshot _updateSnapshot = new(
        WindowsUpdatePhase.Idle,
        false,
        false,
        new ReleaseVersion { Version = "0.0.0", BuildNumber = 0, ReleaseId = "" },
        null,
        false,
        null,
        null,
        null,
        0,
        0,
        null);
    private bool _updateOverlayOpen;

    public WindowsUpdateService Updates => _updates;

    public void StartAvailableUpdate()
    {
        _updates.StartInstall(() => DispatcherQueue.TryEnqueue(RequestExit));
    }

    private void InitializeUpdater(bool isCaptureMode)
    {
        _updateSnapshot = _updates.GetSnapshot();
        _updates.StateChanged += OnUpdateStateChanged;
        if (!isCaptureMode)
        {
            _updates.Start();
        }
        RefreshUpdateChrome();
    }

    private void DisposeUpdater()
    {
        _updates.StateChanged -= OnUpdateStateChanged;
        _updates.Dispose();
    }

    private void OnUpdateStateChanged(WindowsUpdateSnapshot snapshot)
    {
        DispatcherQueue.TryEnqueue(() =>
        {
            if (_updateSnapshot.Phase != snapshot.Phase ||
                _updateSnapshot.IsBackgroundChecking != snapshot.IsBackgroundChecking)
            {
                var failed = snapshot.Phase == WindowsUpdatePhase.Failed || !string.IsNullOrEmpty(snapshot.ErrorMessage);
                var stage = snapshot.IsBackgroundChecking ? "background-check" :
                    snapshot.Phase == WindowsUpdatePhase.Idle && snapshot.HasAvailableUpdate ? "available" : snapshot.Phase.ToString();
                _engine.LogEvent("update", stage, failed);
            }
            _updateSnapshot = snapshot;
            RefreshHealthIndicator();
            RefreshUpdateChrome();
            if (_updateOverlayOpen)
            {
                RebuildUpdateOverlay();
            }
            if (_pages.TryGetValue(NavPage.Settings, out var page) && page is SettingsPage settingsPage)
            {
                settingsPage.RefreshUpdates();
            }
        });
    }

    public void OpenUpdateSheet()
    {
        if (_quickPreviewItem != null) CloseQuickPreview();
        _updateSnapshot = _updates.GetSnapshot();
        _updateOverlayOpen = true;
        RebuildUpdateOverlay();
        ShowOverlay(UpdateReleaseOverlay, UpdateOverlayCloseBtn);
    }

    private void CloseUpdateOverlay()
    {
        if (_updateSnapshot.Phase == WindowsUpdatePhase.LaunchingInstaller) return;
        _updateOverlayOpen = false;
        HideOverlay(UpdateReleaseOverlay);
    }

    private void UpdateOverlayBackdrop_Tapped(object sender, TappedRoutedEventArgs e) => CloseUpdateOverlay();
    private void UpdateOverlayCard_Tapped(object sender, TappedRoutedEventArgs e) => e.Handled = true;
    private void CloseUpdateOverlay_Click(object sender, RoutedEventArgs e) => CloseUpdateOverlay();
    private void TopBarUpdateButton_Click(object sender, RoutedEventArgs e) => OpenUpdateSheet();

    private void UpdateOverlayOpenReleasePage_Click(object sender, RoutedEventArgs e)
    {
        var url = _updateSnapshot.Offer?.ReleasePageUrl;
        if (!string.IsNullOrWhiteSpace(url) &&
            Uri.TryCreate(url, UriKind.Absolute, out var uri) &&
            string.Equals(uri.Scheme, Uri.UriSchemeHttps, StringComparison.OrdinalIgnoreCase))
        {
            try
            {
                Process.Start(new ProcessStartInfo { FileName = uri.AbsoluteUri, UseShellExecute = true });
            }
            catch { }
        }
    }

    private void RefreshUpdateChrome()
    {
        var snap = _updateSnapshot;
        bool showCard = snap.ShouldShowSidebarCard;

        // Compact title bar pill when sidebar is collapsed
        if (!_sidebarVisible && showCard)
        {
            bool isFailed = snap.Phase == WindowsUpdatePhase.Failed && snap.LastFailureWasInstall;
            var tint = DFTheme.Brush(isFailed ? "DFWarningBrush" : "DFAccentBrush");
            TopBarUpdatePill.Background = DFTheme.Brush(isFailed ? "DFWarningSoftBrush" : "DFAccentSoftBrush");
            TopBarUpdatePill.BorderBrush = tint;
            TopBarUpdateText.Foreground = tint;

            if (snap.Phase == WindowsUpdatePhase.Downloading)
            {
                var pct = snap.TotalBytes > 0 ? (int)Math.Round(snap.ReceivedBytes * 100.0 / snap.TotalBytes) : 0;
                TopBarUpdateIconHost.Content = DFIcons.Make(DFIconKind.Download, 12, tint);
                TopBarUpdateText.Text = $"更新 {pct}%";
            }
            else if (snap.IsUpdateInstallActive)
            {
                TopBarUpdateIconHost.Content = DFIcons.Make(DFIconKind.RefreshCw, 12, tint);
                TopBarUpdateText.Text = "更新中…";
            }
            else if (isFailed)
            {
                TopBarUpdateIconHost.Content = DFIcons.Make(DFIconKind.AlertCircle, 12, tint);
                TopBarUpdateText.Text = "更新失败";
            }
            else if (snap.Offer is { } offer)
            {
                TopBarUpdateIconHost.Content = DFIcons.Make(DFIconKind.Sparkles, 12, tint);
                TopBarUpdateText.Text = $"新版 {offer.VersionText}";
            }

            TopBarUpdateButton.Visibility = Visibility.Visible;
            ScheduleRefreshTitleBarRegions();
        }
        else if (TopBarUpdateButton.Visibility != Visibility.Collapsed)
        {
            TopBarUpdateButton.Visibility = Visibility.Collapsed;
            ScheduleRefreshTitleBarRegions();
        }

        // Bottom-left sidebar update card
        if (!showCard)
        {
            SidebarUpdateCardHost.Child = null;
            SidebarUpdateCardHost.Visibility = Visibility.Collapsed;
            return;
        }

        SidebarUpdateCardHost.Child = BuildSidebarUpdateCard(snap);
        SidebarUpdateCardHost.Visibility = Visibility.Visible;
    }

    private UIElement BuildSidebarUpdateCard(WindowsUpdateSnapshot snap)
    {
        bool isFailed = snap.Phase == WindowsUpdatePhase.Failed && snap.LastFailureWasInstall;
        var accentBrush = DFTheme.Brush(isFailed ? "DFWarningBrush" : "DFAccentBrush");
        var softBrush = DFTheme.Brush(isFailed ? "DFWarningSoftBrush" : "DFAccentSoftBrush");

        var root = new Grid();

        var bodyStack = new StackPanel { Spacing = 5 };
        if (snap.Phase == WindowsUpdatePhase.Downloading)
        {
            var fraction = snap.TotalBytes > 0 ? Math.Clamp((double)snap.ReceivedBytes / snap.TotalBytes, 0, 1) : 0;
            var pct = (int)Math.Round(fraction * 100);

            var topRow = new Grid { ColumnSpacing = 6 };
            topRow.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
            topRow.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
            topRow.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });

            var badge = MakeUpdateIconBadge(DFIconKind.Download, accentBrush, softBrush);
            Grid.SetColumn(badge, 0);
            topRow.Children.Add(badge);

            var title = new TextBlock
            {
                Text = "正在下载更新",
                FontSize = 11.5,
                FontWeight = FontWeights.SemiBold,
                Foreground = DFTheme.Brush("DFPrimaryTextBrush"),
                VerticalAlignment = VerticalAlignment.Center,
            };
            Grid.SetColumn(title, 1);
            topRow.Children.Add(title);

            var pctText = new TextBlock
            {
                Text = $"{pct}%",
                FontSize = 11.5,
                FontWeight = FontWeights.SemiBold,
                Foreground = accentBrush,
                VerticalAlignment = VerticalAlignment.Center,
            };
            Grid.SetColumn(pctText, 2);
            topRow.Children.Add(pctText);
            bodyStack.Children.Add(topRow);

            bodyStack.Children.Add(new ProgressBar
            {
                Minimum = 0,
                Maximum = 100,
                Value = pct,
                Height = 4,
                Foreground = accentBrush,
            });

            var metaRow = new Grid();
            metaRow.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
            metaRow.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
            var bytesTxt = new TextBlock
            {
                Text = $"{DFFormat.Bytes((long)snap.ReceivedBytes)} / {DFFormat.Bytes((long)snap.TotalBytes)}",
                FontSize = 10.5,
                Foreground = DFTheme.Brush("DFSecondaryTextBrush"),
                TextTrimming = TextTrimming.CharacterEllipsis,
            };
            Grid.SetColumn(bytesTxt, 0);
            metaRow.Children.Add(bytesTxt);
            var detailTxt = new TextBlock
            {
                Text = "详情",
                FontSize = 10.5,
                FontWeight = FontWeights.Medium,
                Foreground = accentBrush,
            };
            Grid.SetColumn(detailTxt, 1);
            metaRow.Children.Add(detailTxt);
            bodyStack.Children.Add(metaRow);
        }
        else if (snap.Phase is WindowsUpdatePhase.Verifying or WindowsUpdatePhase.LaunchingInstaller)
        {
            var topRow = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 7, VerticalAlignment = VerticalAlignment.Center };
            topRow.Children.Add(new ProgressRing { Width = 14, Height = 14, IsActive = true });
            topRow.Children.Add(new TextBlock
            {
                Text = snap.Phase == WindowsUpdatePhase.Verifying ? "正在校验安装包…" : "正在启动安装程序…",
                FontSize = 11.5,
                FontWeight = FontWeights.SemiBold,
                Foreground = DFTheme.Brush("DFPrimaryTextBrush"),
                VerticalAlignment = VerticalAlignment.Center,
            });
            bodyStack.Children.Add(topRow);
            bodyStack.Children.Add(new TextBlock
            {
                Text = "安装完成后将自动重启 DeskFuse",
                FontSize = 10.5,
                Foreground = DFTheme.Brush("DFSecondaryTextBrush"),
                TextTrimming = TextTrimming.CharacterEllipsis,
            });
        }
        else if (isFailed)
        {
            var topRow = new StackPanel
            {
                Orientation = Orientation.Horizontal,
                Spacing = 6,
                Margin = new Thickness(0, 0, 22, 0),
                VerticalAlignment = VerticalAlignment.Center,
            };
            topRow.Children.Add(MakeUpdateIconBadge(DFIconKind.AlertCircle, accentBrush, softBrush));
            topRow.Children.Add(new TextBlock
            {
                Text = "更新未能完成",
                FontSize = 11.5,
                FontWeight = FontWeights.SemiBold,
                Foreground = accentBrush,
                VerticalAlignment = VerticalAlignment.Center,
            });
            bodyStack.Children.Add(topRow);

            var bottomRow = new Grid();
            bottomRow.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
            bottomRow.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
            var sub = new TextBlock
            {
                Text = "点击查看原因并重试",
                FontSize = 11.5,
                Foreground = DFTheme.Brush("DFSecondaryTextBrush"),
                TextTrimming = TextTrimming.CharacterEllipsis,
                VerticalAlignment = VerticalAlignment.Center,
            };
            Grid.SetColumn(sub, 0);
            bottomRow.Children.Add(sub);
            var chev = DFIcons.Make(DFIconKind.ChevronRight, 11.5, DFTheme.Brush("DFSecondaryTextBrush"));
            Grid.SetColumn(chev, 1);
            bottomRow.Children.Add(chev);
            bodyStack.Children.Add(bottomRow);
        }
        else if (snap.Offer is { } offer)
        {
            var topRow = new StackPanel
            {
                Orientation = Orientation.Horizontal,
                Spacing = 6,
                Margin = new Thickness(0, 0, 22, 0),
                VerticalAlignment = VerticalAlignment.Center,
            };
            topRow.Children.Add(MakeUpdateIconBadge(DFIconKind.Sparkles, accentBrush, softBrush));
            topRow.Children.Add(new TextBlock
            {
                Text = "发现新版本",
                FontSize = 11.5,
                FontWeight = FontWeights.SemiBold,
                Foreground = accentBrush,
                VerticalAlignment = VerticalAlignment.Center,
            });
            bodyStack.Children.Add(topRow);

            var versionRow = new Grid();
            versionRow.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
            versionRow.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
            var verText = new TextBlock
            {
                Text = offer.VersionText,
                FontSize = 13,
                FontWeight = FontWeights.SemiBold,
                Foreground = DFTheme.Brush("DFPrimaryTextBrush"),
                VerticalAlignment = VerticalAlignment.Center,
            };
            Grid.SetColumn(verText, 0);
            versionRow.Children.Add(verText);
            var chev = DFIcons.Make(DFIconKind.ChevronRight, 11.5, DFTheme.Brush("DFSecondaryTextBrush"));
            Grid.SetColumn(chev, 1);
            versionRow.Children.Add(chev);
            bodyStack.Children.Add(versionRow);

            bodyStack.Children.Add(new TextBlock
            {
                Text = offer.CardHeadline,
                FontSize = 11,
                Foreground = DFTheme.Brush("DFSecondaryTextBrush"),
                TextTrimming = TextTrimming.CharacterEllipsis,
                MaxLines = 1,
            });
        }

        var cardBtn = new Button
        {
            HorizontalAlignment = HorizontalAlignment.Stretch,
            HorizontalContentAlignment = HorizontalAlignment.Stretch,
            Padding = new Thickness(11, 10, 11, 10),
            CornerRadius = new CornerRadius(12),
            Background = DFTheme.Brush("DFCardBackgroundBrush"),
            BorderBrush = accentBrush,
            BorderThickness = new Thickness(1),
            Content = bodyStack,
        };
        cardBtn.Click += (_, _) => OpenUpdateSheet();
        root.Children.Add(cardBtn);

        if (!snap.IsUpdateInstallActive)
        {
            var dismissBtn = new Button
            {
                Style = DFTheme.Style("DFGhostIconButton"),
                Width = 22,
                Height = 22,
                CornerRadius = new CornerRadius(11),
                HorizontalAlignment = HorizontalAlignment.Right,
                VerticalAlignment = VerticalAlignment.Top,
                Margin = new Thickness(0, 6, 6, 0),
                Content = DFIcons.Make(DFIconKind.X, 10.5, DFTheme.Brush("DFSecondaryTextBrush")),
            };
            ToolTipService.SetToolTip(dismissBtn, "暂时隐藏更新提示");
            dismissBtn.Click += (_, _) => _updates.DismissSidebarCard();
            root.Children.Add(dismissBtn);
        }

        return root;
    }

    private static Border MakeUpdateIconBadge(DFIconKind icon, Brush fg, Brush bg) => new()
    {
        Width = 18,
        Height = 18,
        CornerRadius = new CornerRadius(9),
        Background = bg,
        Child = DFIcons.Make(icon, 10.5, fg, 2.0),
    };

    private void RebuildUpdateOverlay()
    {
        var snap = _updateSnapshot;
        var offer = snap.Offer;

        UpdateOverlayBrandImage.Source = new BitmapImage(
            new Uri(DFTheme.IsDark ? "ms-appx:///Assets/DeskFuse-icon-dark.png" : "ms-appx:///Assets/DeskFuse-icon-light.png"));
        UpdateOverlayCloseBtn.Content = DFIcons.Make(DFIconKind.X, 14, DFTheme.Brush("DFSecondaryTextBrush"));
        UpdateOverlayCloseBtn.IsEnabled = snap.Phase != WindowsUpdatePhase.LaunchingInstaller;

        UpdateOverlayTitle.Text = snap.Phase switch
        {
            WindowsUpdatePhase.Downloading or WindowsUpdatePhase.Verifying or WindowsUpdatePhase.LaunchingInstaller => "正在更新 DeskFuse",
            WindowsUpdatePhase.Failed => "更新未能完成",
            _ => "发现新版本",
        };

        UpdateOverlayVersionRow.Children.Clear();
        if (offer is not null)
        {
            UpdateOverlayVersionRow.Children.Add(new TextBlock
            {
                Text = $"v{snap.CurrentRelease.Version}",
                FontFamily = new FontFamily("Cascadia Mono, Consolas, Courier New"),
                FontSize = 12,
                Foreground = DFTheme.Brush("DFSecondaryTextBrush"),
                VerticalAlignment = VerticalAlignment.Center,
            });
            UpdateOverlayVersionRow.Children.Add(DFIcons.Make(DFIconKind.ArrowRight, 11.5, DFTheme.Brush("DFSecondaryTextBrush")));
            UpdateOverlayVersionRow.Children.Add(new Border
            {
                Background = DFTheme.Brush("DFAccentSoftBrush"),
                CornerRadius = new CornerRadius(6),
                Padding = new Thickness(7, 2, 7, 2),
                Child = new TextBlock
                {
                    Text = offer.VersionText,
                    FontFamily = new FontFamily("Cascadia Mono, Consolas, Courier New"),
                    FontSize = 12,
                    FontWeight = FontWeights.SemiBold,
                    Foreground = DFTheme.Brush("DFAccentBrush"),
                },
            });

            var notes = offer.ParsedNotes;
            var metaParts = new System.Collections.Generic.List<string>();
            if (!string.IsNullOrWhiteSpace(notes.PublishedDate)) metaParts.Add(notes.PublishedDate!);
            if (offer.Size > 0) metaParts.Add(DFFormat.Bytes((long)offer.Size));
            metaParts.Add("GitHub 发行版");
            if (offer.Release.BuildNumber > 0) metaParts.Add($"Build {offer.Release.BuildNumber}");
            UpdateOverlayMeta.Text = string.Join(" · ", metaParts);
            UpdateOverlayMeta.Visibility = Visibility.Visible;
        }
        else
        {
            UpdateOverlayMeta.Text = $"当前版本 v{snap.CurrentRelease.Version}";
            UpdateOverlayMeta.Visibility = Visibility.Visible;
        }

        // Notices (error / unsigned SmartScreen note)
        UpdateOverlayNoticeHost.Children.Clear();
        if (snap.Phase == WindowsUpdatePhase.Failed && !string.IsNullOrWhiteSpace(snap.ErrorMessage))
        {
            UpdateOverlayNoticeHost.Children.Add(MakeUpdateNoticeBanner(
                "安装未能完成",
                snap.ErrorMessage!,
                isWarning: true));
        }
        else if (offer is not null && !offer.AuthenticodeSigned)
        {
            UpdateOverlayNoticeHost.Children.Add(MakeUpdateNoticeBanner(
                "关于 Windows 安装程序提示",
                "当前 Windows 安装包暂未做 Authenticode 签名，启动安装程序时如出现 SmartScreen 提示，请点击「更多信息 → 仍要运行」。",
                isWarning: false));
        }
        UpdateOverlayNoticeHost.Visibility = UpdateOverlayNoticeHost.Children.Count > 0
            ? Visibility.Visible
            : Visibility.Collapsed;

        // Live progress block
        if (snap.IsUpdateInstallActive)
        {
            var progStack = new StackPanel { Spacing = 8 };
            if (snap.Phase == WindowsUpdatePhase.Downloading)
            {
                var fraction = snap.TotalBytes > 0 ? Math.Clamp((double)snap.ReceivedBytes / snap.TotalBytes, 0, 1) : 0;
                var pct = (int)Math.Round(fraction * 100);
                var row = new Grid();
                row.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
                row.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
                var lbl = new TextBlock
                {
                    Text = "正在下载 Windows 安装包…",
                    FontSize = 13,
                    FontWeight = FontWeights.Medium,
                    Foreground = DFTheme.Brush("DFPrimaryTextBrush"),
                };
                Grid.SetColumn(lbl, 0);
                row.Children.Add(lbl);
                var detail = new TextBlock
                {
                    Text = $"{DFFormat.Bytes((long)snap.ReceivedBytes)} / {DFFormat.Bytes((long)snap.TotalBytes)} · {pct}%",
                    FontSize = 12,
                    Foreground = DFTheme.Brush("DFSecondaryTextBrush"),
                };
                Grid.SetColumn(detail, 1);
                row.Children.Add(detail);
                progStack.Children.Add(row);

                progStack.Children.Add(new ProgressBar
                {
                    Minimum = 0,
                    Maximum = 100,
                    Value = pct,
                    Height = 5,
                    Foreground = DFTheme.Brush("DFAccentBrush"),
                });
                progStack.Children.Add(new TextBlock
                {
                    Text = "下载完成后将自动校验 SHA-256，校验通过后启动安装程序完成更新。",
                    FontSize = 11.5,
                    Foreground = DFTheme.Brush("DFSecondaryTextBrush"),
                    TextWrapping = TextWrapping.Wrap,
                });
            }
            else
            {
                var row = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 10, VerticalAlignment = VerticalAlignment.Center };
                row.Children.Add(new ProgressRing { Width = 18, Height = 18, IsActive = true });
                var txt = new StackPanel { Spacing = 2 };
                txt.Children.Add(new TextBlock
                {
                    Text = snap.Phase == WindowsUpdatePhase.Verifying ? "正在校验安装包 SHA-256 完整性…" : "正在退出并启动安装程序…",
                    FontSize = 13,
                    FontWeight = FontWeights.Medium,
                    Foreground = DFTheme.Brush("DFPrimaryTextBrush"),
                });
                txt.Children.Add(new TextBlock
                {
                    Text = snap.Phase == WindowsUpdatePhase.Verifying
                        ? "校验通过后将自动启动安装向导替换到新版本。"
                        : "安装程序会保留你的剪贴板历史、配对与设置，安装结束后自动启动新版 DeskFuse。",
                    FontSize = 11.5,
                    Foreground = DFTheme.Brush("DFSecondaryTextBrush"),
                    TextWrapping = TextWrapping.Wrap,
                });
                row.Children.Add(txt);
                progStack.Children.Add(row);
            }

            UpdateOverlayProgressHost.Child = progStack;
            UpdateOverlayProgressHost.Visibility = Visibility.Visible;
        }
        else
        {
            UpdateOverlayProgressHost.Child = null;
            UpdateOverlayProgressHost.Visibility = Visibility.Collapsed;
        }

        // Release notes content
        UpdateOverlayNotesStack.Children.Clear();
        if (offer is not null)
        {
            var parsed = offer.ParsedNotes;
            if (!parsed.IsEmpty)
            {
                if (!string.IsNullOrWhiteSpace(parsed.Headline))
                {
                    UpdateOverlayNotesStack.Children.Add(new TextBlock
                    {
                        Text = parsed.Headline!,
                        FontSize = 14,
                        FontWeight = FontWeights.SemiBold,
                        Foreground = DFTheme.Brush("DFPrimaryTextBrush"),
                        TextWrapping = TextWrapping.Wrap,
                        IsTextSelectionEnabled = true,
                    });
                }

                for (int i = 0; i < parsed.Blocks.Count; i++)
                {
                    var block = parsed.Blocks[i];
                    switch (block.Kind)
                    {
                        case ReleaseNoteBlockKind.Heading:
                            UpdateOverlayNotesStack.Children.Add(new TextBlock
                            {
                                Text = block.Text,
                                FontSize = 13,
                                FontWeight = FontWeights.SemiBold,
                                Foreground = DFTheme.Brush("DFPrimaryTextBrush"),
                                Margin = new Thickness(0, i == 0 ? 0 : 6, 0, 0),
                                TextWrapping = TextWrapping.Wrap,
                                IsTextSelectionEnabled = true,
                            });
                            break;

                        case ReleaseNoteBlockKind.Bullet:
                        {
                            var bGrid = new Grid { ColumnSpacing = 9 };
                            bGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
                            bGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
                            var dot = new Ellipse
                            {
                                Width = 5,
                                Height = 5,
                                Fill = DFTheme.Brush("DFAccentBrush"),
                                VerticalAlignment = VerticalAlignment.Top,
                                Margin = new Thickness(0, 8, 0, 0),
                            };
                            Grid.SetColumn(dot, 0);
                            bGrid.Children.Add(dot);

                            var tb = new TextBlock
                            {
                                FontSize = 13,
                                LineHeight = 21,
                                Foreground = DFTheme.Brush("DFPrimaryTextBrush"),
                                TextWrapping = TextWrapping.Wrap,
                                IsTextSelectionEnabled = true,
                            };
                            PopulateInlineMarkdown(tb, block.Text);
                            Grid.SetColumn(tb, 1);
                            bGrid.Children.Add(tb);
                            UpdateOverlayNotesStack.Children.Add(bGrid);
                            break;
                        }

                        case ReleaseNoteBlockKind.Quote:
                        {
                            var qGrid = new Grid { ColumnSpacing = 10, Margin = new Thickness(0, 2, 0, 2) };
                            qGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
                            qGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
                            var bar = new Border
                            {
                                Width = 3,
                                CornerRadius = new CornerRadius(2),
                                Background = DFTheme.Brush("DFAccentBrush"),
                                Opacity = 0.55,
                            };
                            Grid.SetColumn(bar, 0);
                            qGrid.Children.Add(bar);

                            var tb = new TextBlock
                            {
                                FontSize = 12,
                                LineHeight = 19,
                                Foreground = DFTheme.Brush("DFSecondaryTextBrush"),
                                TextWrapping = TextWrapping.Wrap,
                                IsTextSelectionEnabled = true,
                            };
                            PopulateInlineMarkdown(tb, block.Text);
                            Grid.SetColumn(tb, 1);
                            qGrid.Children.Add(tb);
                            UpdateOverlayNotesStack.Children.Add(qGrid);
                            break;
                        }

                        case ReleaseNoteBlockKind.Paragraph:
                        {
                            var tb = new TextBlock
                            {
                                FontSize = 13,
                                LineHeight = 21,
                                Foreground = DFTheme.Brush("DFPrimaryTextBrush"),
                                TextWrapping = TextWrapping.Wrap,
                                IsTextSelectionEnabled = true,
                            };
                            PopulateInlineMarkdown(tb, block.Text);
                            UpdateOverlayNotesStack.Children.Add(tb);
                            break;
                        }
                    }
                }
            }
            else
            {
                UpdateOverlayNotesStack.Children.Add(new TextBlock
                {
                    Text = "该版本暂未附带详细更新说明，可点击左下角「完整发行说明」在浏览器中查看本次发布的全部变更。",
                    FontSize = 12.5,
                    LineHeight = 20,
                    Foreground = DFTheme.Brush("DFSecondaryTextBrush"),
                    TextWrapping = TextWrapping.Wrap,
                });
            }
        }
        else
        {
            UpdateOverlayNotesStack.Children.Add(new TextBlock
            {
                Text = "当前没有待安装的更新。",
                FontSize = 12.5,
                Foreground = DFTheme.Brush("DFSecondaryTextBrush"),
            });
        }

        // Footer link & action buttons
        UpdateOverlayLinkBtn.Visibility = !string.IsNullOrWhiteSpace(offer?.ReleasePageUrl)
            ? Visibility.Visible
            : Visibility.Collapsed;

        UpdateOverlayActions.Children.Clear();
        if (snap.Phase is WindowsUpdatePhase.Verifying or WindowsUpdatePhase.LaunchingInstaller)
        {
            UpdateOverlayActions.Children.Add(new Border
            {
                Background = DFTheme.Brush("DFAccentSoftBrush"),
                CornerRadius = new CornerRadius(12),
                Padding = new Thickness(12, 6, 12, 6),
                Child = new TextBlock
                {
                    Text = snap.Phase == WindowsUpdatePhase.Verifying ? "正在校验安装包…" : "正在启动安装程序…",
                    FontSize = 12,
                    FontWeight = FontWeights.SemiBold,
                    Foreground = DFTheme.Brush("DFAccentBrush"),
                },
            });
        }
        else if (snap.Phase == WindowsUpdatePhase.Downloading)
        {
            var cancelBtn = new Button { Style = DFTheme.Style("DFSecondaryButton"), Content = "取消更新" };
            cancelBtn.Click += (_, _) => _updates.CancelActiveUpdate();
            var bgBtn = new Button { Style = DFTheme.Style("DFPrimaryCtaButton"), Content = "后台继续" };
            bgBtn.Click += (_, _) => CloseUpdateOverlay();
            UpdateOverlayActions.Children.Add(cancelBtn);
            UpdateOverlayActions.Children.Add(bgBtn);
        }
        else if (snap.Phase == WindowsUpdatePhase.Failed)
        {
            var closeBtn = new Button { Style = DFTheme.Style("DFSecondaryButton"), Content = "关闭" };
            closeBtn.Click += (_, _) => CloseUpdateOverlay();
            UpdateOverlayActions.Children.Add(closeBtn);
            if (snap.HasAvailableUpdate)
            {
                var retryBtn = new Button { Style = DFTheme.Style("DFPrimaryCtaButton"), Content = "重试更新" };
                retryBtn.Click += (_, _) => _updates.StartInstall(() => DispatcherQueue.TryEnqueue(RequestExit));
                UpdateOverlayActions.Children.Add(retryBtn);
            }
        }
        else if (snap.HasAvailableUpdate)
        {
            var laterBtn = new Button { Style = DFTheme.Style("DFSecondaryButton"), Content = "稍后再说" };
            laterBtn.Click += (_, _) => CloseUpdateOverlay();
            var installBtn = new Button { Style = DFTheme.Style("DFPrimaryCtaButton"), Content = "立即更新" };
            installBtn.Click += (_, _) => _updates.StartInstall(() => DispatcherQueue.TryEnqueue(RequestExit));
            UpdateOverlayActions.Children.Add(laterBtn);
            UpdateOverlayActions.Children.Add(installBtn);
        }
        else
        {
            var closeBtn = new Button { Style = DFTheme.Style("DFSecondaryButton"), Content = "关闭" };
            closeBtn.Click += (_, _) => CloseUpdateOverlay();
            UpdateOverlayActions.Children.Add(closeBtn);
        }
    }

    private static Border MakeUpdateNoticeBanner(string title, string detail, bool isWarning)
    {
        var accent = DFTheme.Brush(isWarning ? "DFWarningBrush" : "DFAccentBrush");
        var bg = DFTheme.Brush(isWarning ? "DFWarningSoftBrush" : "DFAccentSoftBrush");

        var grid = new Grid { ColumnSpacing = 10 };
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });

        var icon = DFIcons.Make(DFIconKind.AlertCircle, 15, accent);
        if (icon is FrameworkElement fe)
        {
            fe.VerticalAlignment = VerticalAlignment.Top;
            fe.Margin = new Thickness(0, 2, 0, 0);
        }
        Grid.SetColumn(icon, 0);
        grid.Children.Add(icon);

        var stack = new StackPanel { Spacing = 2 };
        stack.Children.Add(new TextBlock
        {
            Text = title,
            FontSize = 12.5,
            FontWeight = FontWeights.SemiBold,
            Foreground = DFTheme.Brush("DFPrimaryTextBrush"),
        });
        stack.Children.Add(new TextBlock
        {
            Text = detail,
            FontSize = 12,
            Foreground = DFTheme.Brush("DFSecondaryTextBrush"),
            TextWrapping = TextWrapping.Wrap,
        });
        Grid.SetColumn(stack, 1);
        grid.Children.Add(stack);

        return new Border
        {
            Background = bg,
            BorderBrush = accent,
            BorderThickness = new Thickness(1),
            CornerRadius = new CornerRadius(10),
            Padding = new Thickness(12, 10, 12, 10),
            Child = grid,
        };
    }

    private static void PopulateInlineMarkdown(TextBlock target, string text)
    {
        target.Inlines.Clear();
        var monoFont = new FontFamily("Cascadia Mono, Consolas, Courier New");
        int i = 0;
        var plain = new System.Text.StringBuilder();

        void FlushPlain()
        {
            if (plain.Length == 0) return;
            target.Inlines.Add(new Run { Text = plain.ToString() });
            plain.Clear();
        }

        while (i < text.Length)
        {
            if (text[i] == '`')
            {
                var end = text.IndexOf('`', i + 1);
                if (end > i + 1)
                {
                    FlushPlain();
                    target.Inlines.Add(new Run
                    {
                        Text = text[(i + 1)..end],
                        FontFamily = monoFont,
                        FontSize = 12,
                    });
                    i = end + 1;
                    continue;
                }
            }
            else if (i + 1 < text.Length && text[i] == '*' && text[i + 1] == '*')
            {
                var end = text.IndexOf("**", i + 2, StringComparison.Ordinal);
                if (end > i + 2)
                {
                    FlushPlain();
                    var bold = new Bold();
                    bold.Inlines.Add(new Run { Text = text[(i + 2)..end] });
                    target.Inlines.Add(bold);
                    i = end + 2;
                    continue;
                }
            }
            plain.Append(text[i]);
            i++;
        }
        FlushPlain();
    }
}
