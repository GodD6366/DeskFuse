using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.Linq;
using System.Threading.Tasks;
using Microsoft.UI;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Media.Imaging;
using Windows.System;

namespace DeskFuse.Windows;

internal sealed partial class ClipboardHistoryWindow
{
    private void RebuildAllViews(bool preserveSelection)
    {
        StyleStaticChrome();
        RebuildFilterTabs();
        RebuildToolClusters();
        RebuildCards(preserveSelection);
        RebuildFooterAndPeerPills();
        UpdateSearchDecorations();
    }

    private void StyleStaticChrome()
    {
        var trackBg = DFTheme.Brush("DFGlassPanelTrackBrush");
        var blockBorder = DFTheme.Brush("DFGlassBlockBorderBrush");

        ColumnFilterTrack.Background = trackBg;
        ColumnFilterTrack.BorderBrush = blockBorder;
        ColumnToolTrack.Background = trackBg;
        ColumnToolTrack.BorderBrush = blockBorder;
        DockFilterTrack.Background = trackBg;
        DockFilterTrack.BorderBrush = blockBorder;
        DockToolTrack.Background = trackBg;
        DockToolTrack.BorderBrush = blockBorder;
        DockStartHost.Background = DFTheme.Brush("DFGlassActivePillBrush");
        DockStartHost.BorderBrush = blockBorder;

        ColumnSearchIconHost.Child = DFIcons.Make(DFIconKind.Search, 13, DFTheme.Brush("DFTertiaryTextBrush"));
        DockSearchIconHost.Child = DFIcons.Make(DFIconKind.Search, 13, DFTheme.Brush("DFTertiaryTextBrush"));
        ColumnSearchClearBtn.Content = DFIcons.Make(DFIconKind.XCircle, 13, DFTheme.Brush("DFSecondaryTextBrush"));
        DockSearchClearBtn.Content = DFIcons.Make(DFIconKind.XCircle, 13, DFTheme.Brush("DFSecondaryTextBrush"));

        ColumnSearchKeycap.Background = DFTheme.Brush("DFGlassMicroBadgeBgBrush");
        ColumnSearchKeycapText.Foreground = DFTheme.Brush("DFTertiaryTextBrush");
        DockSearchKeycap.Background = DFTheme.Brush("DFGlassMicroBadgeBgBrush");
        DockSearchKeycapText.Foreground = DFTheme.Brush("DFTertiaryTextBrush");

        ColumnSearchBox.Foreground = DFTheme.Brush("DFPrimaryTextBrush");
        ColumnSearchBox.PlaceholderForeground = DFTheme.Brush("DFTertiaryTextBrush");
        DockSearchBox.Foreground = DFTheme.Brush("DFPrimaryTextBrush");
        DockSearchBox.PlaceholderForeground = DFTheme.Brush("DFTertiaryTextBrush");

        UpdateSearchBorders();

        ColumnPasteButton.Content = BuildPrimaryPasteContent();
        DockPasteButton.Content = BuildPrimaryPasteContent();

        DockStatusToast.Background = DFTheme.Brush("DFCardBackgroundBrush");
        DockStatusToast.BorderBrush = DFTheme.Brush("DFBorderBrush");
        DockStatusText.Foreground = DFTheme.Brush("DFPrimaryTextBrush");
    }

    private void UpdateSearchBorders()
    {
        var fill = DFTheme.Brush("DFGlassBlockFillBrush");
        var border = _searchFocused ? DFTheme.Brush("DFAccentBrush") : DFTheme.Brush("DFGlassBlockBorderBrush");
        var thickness = new Thickness(_searchFocused ? 1.5 : 1);

        ColumnSearchBorder.Background = fill;
        ColumnSearchBorder.BorderBrush = border;
        ColumnSearchBorder.BorderThickness = thickness;

        DockSearchBorder.Background = fill;
        DockSearchBorder.BorderBrush = border;
        DockSearchBorder.BorderThickness = thickness;
    }

    private void UpdateSearchDecorations()
    {
        bool empty = string.IsNullOrEmpty(_query);
        ColumnSearchKeycap.Visibility = empty ? Visibility.Visible : Visibility.Collapsed;
        ColumnSearchClearBtn.Visibility = empty ? Visibility.Collapsed : Visibility.Visible;
        DockSearchKeycap.Visibility = empty ? Visibility.Visible : Visibility.Collapsed;
        DockSearchClearBtn.Visibility = empty ? Visibility.Collapsed : Visibility.Visible;

        double hintOpacity = _ctrlHeld ? 1.0 : 0.72;
        ColumnSearchKeycap.Opacity = hintOpacity;
        DockSearchKeycap.Opacity = hintOpacity;
    }

    private UIElement BuildPrimaryPasteContent()
    {
        var panel = new StackPanel
        {
            Orientation = Orientation.Horizontal,
            Spacing = 5,
            VerticalAlignment = VerticalAlignment.Center,
        };
        panel.Children.Add(new TextBlock
        {
            Text = IsBatchMode ? $"按序粘贴 · {_batch.Count}" : "粘贴",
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
        return panel;
    }

    // MARK: - Filter Tabs & Tool Clusters

    private List<Filter> BuildFilterList()
    {
        var list = new List<Filter> { AllFilter, ImageFilter, FavoritesFilter };
        foreach (var custom in _history.Lists)
        {
            list.Add(new Filter($"list:{custom.Id}", custom.Name, DFIconKind.Folder, ListId: custom.Id));
        }
        return list;
    }

    private void RebuildFilterTabs()
    {
        var filters = BuildFilterList();
        PopulateFilterTabs(ColumnFilterTabs, filters, compact: true);
        PopulateFilterTabs(DockFilterTabs, filters, compact: false);
    }

    private void PopulateFilterTabs(StackPanel host, List<Filter> filters, bool compact)
    {
        host.Children.Clear();
        foreach (var filter in filters)
        {
            var copy = filter;
            bool active = _activeFilter.Key == filter.Key;
            bool isCustomList = filter.ListId is not null;
            bool showLabel = active || !compact || isCustomList;

            var content = new StackPanel
            {
                Orientation = Orientation.Horizontal,
                Spacing = 4,
                VerticalAlignment = VerticalAlignment.Center,
            };
            var fg = active ? DFTheme.Brush("DFPrimaryTextBrush") : DFTheme.Brush("DFGlassLegibleTextBrush");
            content.Children.Add(DFIcons.Make(filter.Icon, compact && !isCustomList ? 11.5 : 12, fg, strokeWidth: active ? 2.0 : 1.75));
            if (showLabel)
            {
                content.Children.Add(new TextBlock
                {
                    Text = filter.Label,
                    FontSize = 11.5,
                    FontWeight = active ? FontWeights.SemiBold : FontWeights.Medium,
                    Foreground = fg,
                    MaxLines = 1,
                    VerticalAlignment = VerticalAlignment.Center,
                });
            }

            double padH = active ? (compact ? 10 : 11) : (showLabel ? 9 : 8);
            var btn = new Button
            {
                Style = DFTheme.Style("DFGlassCapsuleButton"),
                Height = 26,
                CornerRadius = new CornerRadius(13),
                Padding = new Thickness(padH, 0, padH, 0),
                Background = active ? DFTheme.Brush("DFGlassActivePillBrush") : new SolidColorBrush(Colors.Transparent),
                BorderBrush = active ? DFTheme.Brush("DFGlassBlockBorderBrush") : new SolidColorBrush(Colors.Transparent),
                BorderThickness = new Thickness(active ? 1 : 0),
                Content = content,
            };
            if (!showLabel)
            {
                ToolTipService.SetToolTip(btn, filter.Label);
            }
            Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(btn, filter.Label);
            btn.Click += (_, _) => SelectFilter(copy);
            if (!active)
            {
                btn.PointerEntered += (_, _) => btn.Background = DFTheme.Brush("DFSidebarHoverBgBrush");
                btn.PointerExited += (_, _) => btn.Background = new SolidColorBrush(Colors.Transparent);
            }
            host.Children.Add(btn);
        }
    }

    private void RebuildToolClusters()
    {
        ColumnToolCluster.Children.Clear();
        ColumnToolCluster.Children.Add(BuildClusterActionButton(DFIconKind.ArrowUpToLine, "回到顶部", ScrollToStart));
        ColumnToolCluster.Children.Add(BuildModeIconButton(DFIconKind.List, "列表视图", active: !_isGridMode, () => SetGridMode(false)));
        ColumnToolCluster.Children.Add(BuildModeIconButton(DFIconKind.Grid, "两列瀑布流", active: _isGridMode, () => SetGridMode(true)));
        ColumnToolCluster.Children.Add(new Border
        {
            Width = 1,
            Height = 14,
            Margin = new Thickness(2, 0, 2, 0),
            Background = DFTheme.Brush("DFDividerBrush"),
            VerticalAlignment = VerticalAlignment.Center,
        });
        ColumnToolCluster.Children.Add(BuildClusterActionButton(DFIconKind.LayoutDock, "切换为横版面板", ToggleLayout));
        ColumnToolCluster.Children.Add(BuildMoreMenuButton());

        DockToolCluster.Children.Clear();
        DockStartHost.Child = BuildDockJumpToStartButton();
        DockToolCluster.Children.Add(BuildClusterActionButton(DFIconKind.LayoutVertical, "切换为竖版面板", ToggleLayout));
        DockToolCluster.Children.Add(BuildMoreMenuButton());
    }

    private Button BuildDockJumpToStartButton()
    {
        var icon = DFIcons.Make(DFIconKind.ArrowLeftToLine, 14, DFTheme.Brush("DFGlassLegibleTextBrush"), strokeWidth: 2.0);
        var btn = new Button
        {
            Style = DFTheme.Style("DFGlassCapsuleButton"),
            Width = 36,
            Height = 36,
            CornerRadius = new CornerRadius(18),
            Content = icon,
        };
        ToolTipService.SetToolTip(btn, "回到最左侧");
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(btn, "回到最左侧");
        btn.Click += (_, _) => ScrollToStart();
        btn.PointerEntered += (_, _) =>
        {
            DismissHoverPreview(suppressPointer: false);
            DockStartHost.Background = DFTheme.Brush("DFCardHoverBrush");
            DockStartHost.BorderBrush = DFTheme.Brush("DFGlassBlockHoverBorderBrush");
            btn.Content = DFIcons.Make(DFIconKind.ArrowLeftToLine, 14, DFTheme.Brush("DFPrimaryTextBrush"), strokeWidth: 2.0);
        };
        btn.PointerExited += (_, _) =>
        {
            DockStartHost.Background = DFTheme.Brush("DFGlassActivePillBrush");
            DockStartHost.BorderBrush = DFTheme.Brush("DFGlassBlockBorderBrush");
            btn.Content = DFIcons.Make(DFIconKind.ArrowLeftToLine, 14, DFTheme.Brush("DFGlassLegibleTextBrush"), strokeWidth: 2.0);
        };
        return btn;
    }

    private Button BuildModeIconButton(DFIconKind icon, string tooltip, bool active, Action onClick)
    {
        var fg = active ? DFTheme.Brush("DFPrimaryTextBrush") : DFTheme.Brush("DFGlassLegibleTextBrush");
        var btn = new Button
        {
            Style = DFTheme.Style("DFGlassCapsuleButton"),
            Width = 28,
            Height = 26,
            CornerRadius = new CornerRadius(13),
            Background = active ? DFTheme.Brush("DFGlassActivePillBrush") : new SolidColorBrush(Colors.Transparent),
            BorderBrush = active ? DFTheme.Brush("DFGlassBlockBorderBrush") : new SolidColorBrush(Colors.Transparent),
            BorderThickness = new Thickness(active ? 1 : 0),
            Content = DFIcons.Make(icon, 13, fg, strokeWidth: active ? 2.0 : 1.75),
        };
        ToolTipService.SetToolTip(btn, tooltip);
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(btn, tooltip);
        btn.Click += (_, _) => onClick();
        if (!active)
        {
            btn.PointerEntered += (_, _) => btn.Background = DFTheme.Brush("DFSidebarHoverBgBrush");
            btn.PointerExited += (_, _) => btn.Background = new SolidColorBrush(Colors.Transparent);
        }
        return btn;
    }

    private Button BuildClusterActionButton(DFIconKind icon, string tooltip, Action onClick)
    {
        var btn = new Button
        {
            Style = DFTheme.Style("DFGlassCapsuleButton"),
            Width = 28,
            Height = 26,
            CornerRadius = new CornerRadius(13),
            Content = DFIcons.Make(icon, 13, DFTheme.Brush("DFGlassLegibleTextBrush"), strokeWidth: 1.8),
        };
        ToolTipService.SetToolTip(btn, tooltip);
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(btn, tooltip);
        btn.Click += (_, _) => onClick();
        btn.PointerEntered += (_, _) => btn.Background = DFTheme.Brush("DFSidebarHoverBgBrush");
        btn.PointerExited += (_, _) => btn.Background = new SolidColorBrush(Colors.Transparent);
        return btn;
    }

    private Button BuildMoreMenuButton()
    {
        var btn = new Button
        {
            Style = DFTheme.Style("DFGlassCapsuleButton"),
            Width = 28,
            Height = 26,
            CornerRadius = new CornerRadius(13),
            Content = DFIcons.Make(DFIconKind.MoreHorizontal, 14, DFTheme.Brush("DFGlassLegibleTextBrush"), strokeWidth: 1.9),
        };
        ToolTipService.SetToolTip(btn, "更多操作");
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(btn, "更多操作");
        btn.PointerEntered += (_, _) => btn.Background = DFTheme.Brush("DFSidebarHoverBgBrush");
        btn.PointerExited += (_, _) => btn.Background = new SolidColorBrush(Colors.Transparent);
        btn.Click += (_, _) =>
        {
            var flyout = BuildMoreFlyout();
            flyout.ShowAt(btn);
        };
        return btn;
    }

    private MenuFlyout BuildMoreFlyout()
    {
        var flyout = new MenuFlyout();
        AttachFlyoutAutoDismissGuard(flyout);

        var viewAll = new MenuFlyoutItem { Text = "查看全部历史" };
        viewAll.Click += (_, _) => { Dismiss(); _host.OpenMainWindow(); };
        flyout.Items.Add(viewAll);

        flyout.Items.Add(new MenuFlyoutSeparator());

        var currentTheme = _host.GetTheme();
        var themeSub = new MenuFlyoutSubItem { Text = "外观" };
        foreach (var (mode, label) in new[] { ("system", "跟随系统"), ("light", "浅色"), ("dark", "深色") })
        {
            var mCopy = mode;
            var item = new ToggleMenuFlyoutItem
            {
                Text = label,
                IsChecked = string.Equals(currentTheme, mode, StringComparison.OrdinalIgnoreCase),
            };
            item.Click += (_, _) => _host.SetTheme(mCopy);
            themeSub.Items.Add(item);
        }
        flyout.Items.Add(themeSub);

        var settings = new MenuFlyoutItem { Text = "设置…" };
        settings.Click += (_, _) => { Dismiss(); _host.OpenSettings(); };
        flyout.Items.Add(settings);

        flyout.Items.Add(new MenuFlyoutSeparator());

        var quit = new MenuFlyoutItem { Text = "退出 DeskFuse" };
        quit.Click += (_, _) => { Dismiss(); _host.Quit(); };
        flyout.Items.Add(quit);

        return flyout;
    }

    private void AttachFlyoutAutoDismissGuard(MenuFlyout flyout)
    {
        flyout.Opening += (_, _) =>
        {
            _suppressAutoDismissCount++;
            DismissHoverPreview(suppressPointer: true);
        };
        flyout.Closed += (_, _) =>
        {
            DispatcherQueue.TryEnqueue(() =>
            {
                _suppressAutoDismissCount = Math.Max(0, _suppressAutoDismissCount - 1);
                if (_visible && !_captureMode && _previewWindow?.IsVisible != true)
                {
                    FocusPanelSink();
                }
            });
        };
    }

    // MARK: - Footer & Peer Stat Pills

    private void RebuildFooterAndPeerPills()
    {
        int onlinePeers = ClipboardPanelFormatting.SyncPeerCount(_state);

        // Vertical footer left
        ColumnFooterLeft.Children.Clear();
        if (!string.IsNullOrEmpty(_errorMessage))
        {
            var errContent = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 6, VerticalAlignment = VerticalAlignment.Center };
            errContent.Children.Add(DFIcons.Make(DFIconKind.AlertCircle, 12, DFTheme.Brush("DFWarningBrush")));
            errContent.Children.Add(new TextBlock
            {
                Text = _errorMessage,
                FontSize = 11.5,
                Foreground = DFTheme.Brush("DFWarningBrush"),
                MaxLines = 1,
                TextTrimming = TextTrimming.CharacterEllipsis,
            });
            ColumnFooterLeft.Children.Add(new Border
            {
                Height = 28,
                CornerRadius = new CornerRadius(14),
                Padding = new Thickness(10, 0, 10, 0),
                Background = DFTheme.Brush("DFWarningSoftBrush"),
                Child = errContent,
            });
        }
        else
        {
            ColumnFooterLeft.Children.Add(BuildStatPill("记录", _history.Counts.Total.ToString()));
            if (onlinePeers > 0)
            {
                ColumnFooterLeft.Children.Add(BuildStatPill("同步", $"{onlinePeers} 台"));
            }
        }

        UpdatePasteButtonState();
        UpdateDockStatusToast();
    }

    private Border BuildStatPill(string label, string value)
    {
        var panel = new StackPanel
        {
            Orientation = Orientation.Horizontal,
            Spacing = 5,
            VerticalAlignment = VerticalAlignment.Center,
        };
        panel.Children.Add(new TextBlock
        {
            Text = label,
            FontSize = 11.5,
            FontWeight = FontWeights.Medium,
            Foreground = DFTheme.Brush("DFSecondaryTextBrush"),
            VerticalAlignment = VerticalAlignment.Center,
        });
        panel.Children.Add(new TextBlock
        {
            Text = value,
            MaxWidth = 112,
            TextTrimming = TextTrimming.CharacterEllipsis,
            FontSize = 11.5,
            FontWeight = FontWeights.SemiBold,
            Foreground = DFTheme.Brush("DFPrimaryTextBrush"),
            VerticalAlignment = VerticalAlignment.Center,
            MaxLines = 1,
        });
        return new Border
        {
            Height = 28,
            CornerRadius = new CornerRadius(14),
            Padding = new Thickness(11, 0, 11, 0),
            Background = DFTheme.Brush("DFGlassStatPillBgBrush"),
            BorderBrush = DFTheme.Brush("DFGlassBlockBorderBrush"),
            BorderThickness = new Thickness(1),
            Child = panel,
        };
    }

    private void UpdatePasteButtonState()
    {
        bool enabled = IsBatchMode ? _batch.Count > 0 : SelectedItem is not null;
        ColumnPasteButton.IsEnabled = enabled;
        DockPasteButton.IsEnabled = enabled;
    }

    private void UpdateDockStatusToast()
    {
        if (_isDockMode && !string.IsNullOrEmpty(_errorMessage))
        {
            DockStatusIconHost.Child = DFIcons.Make(DFIconKind.AlertCircle, 12, DFTheme.Brush("DFWarningBrush"));
            DockStatusText.Text = _errorMessage;
            DockStatusToast.Visibility = Visibility.Visible;
        }
        else
        {
            DockStatusToast.Visibility = Visibility.Collapsed;
        }
    }

    // MARK: - Filtering & Card Stream Rendering

    private void RebuildCards(bool preserveSelection)
    {
        // History and OCR refreshes must not detach the card holding the pointer.
        if (_dockDrag is { } drag)
        {
            drag.NeedsRefresh = preserveSelection && _isDockMode;
            if (drag.NeedsRefresh) return;
            EndDockDrag();
        }
        _renderedHistoryHeadMs = _history.Items.FirstOrDefault()?.CreatedAtMs;
        if (!preserveSelection)
        {
            _cardLimit = CardPageSize;
            _batch.Clear();
            _isDockScrollingToStart = false;
        }
        var q = _query.Trim();
        var matches = _history.Items.Where(item => _activeFilter.Matches(item) && MatchesQuery(item, q));
        _filteredItems = _host.CardOrder.Apply(matches, _activeFilter.ListId)
            .Take(_cardLimit + 1)
            .ToList();
        bool hasMore = _filteredItems.Count > _cardLimit;
        if (hasMore) _filteredItems.RemoveAt(_cardLimit);

        if (!preserveSelection || _selectedItemId is null || !_filteredItems.Any(i => i.Id == _selectedItemId))
        {
            _selectedItemId = _filteredItems.FirstOrDefault()?.Id;
        }

        _cardHandles.Clear();
        _masonryColumns = Array.Empty<List<ClipboardItem>>();

        if (_isDockMode)
        {
            RenderDockCards();
        }
        else
        {
            RenderVerticalCards();
        }

        if (!preserveSelection)
        {
            var scroll = _isDockMode ? DockRailScroll : ColumnScroll;
            scroll.ChangeView(0, 0, null, disableAnimation: true);
            UpdateDockJumpToStartVisibility(horizontalOffsetOverride: 0);
        }

        if (hasMore)
        {
            var more = new Button
            {
                Content = "显示更多", Style = DFTheme.Style("DFGlassPillButton"), Margin = new Thickness(0, 10, 0, 0),
                HorizontalAlignment = HorizontalAlignment.Center, VerticalAlignment = VerticalAlignment.Center,
            };
            more.Click += (_, _) =>
            {
                _cardLimit += CardPageSize;
                RebuildCards(preserveSelection: true);
                FocusPanelSink();
            };
            if (_isDockMode) DockCardsRow.Children.Add(more);
            else
            {
                ColumnCardsHost.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
                ColumnCardsHost.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
                Grid.SetRow(more, 1);
                Grid.SetColumnSpan(more, _isGridMode ? 2 : 1);
                ColumnCardsHost.Children.Add(more);
            }
        }

        if (_hoverMachine.ActiveItemId is { } activeHoverId &&
            (!_isDockMode || !_filteredItems.Any(i => i.Id == activeHoverId)))
        {
            DismissHoverPreview(suppressPointer: false);
        }

        if (_batch.Count > 0)
        {
            var visible = _filteredItems.Select(item => item.Id).ToHashSet();
            _batch.RemoveWhere(id => !visible.Contains(id));
        }
        RefreshBatch();
    }

    internal void RefreshCardOrder()
    {
        if (_visible) RebuildCards(preserveSelection: true);
    }

    internal void RefreshOcrSearch()
    {
        if (_visible && !string.IsNullOrWhiteSpace(_query)) RebuildCards(preserveSelection: true);
    }

    private static bool MatchesQuery(ClipboardItem item, string query)
    {
        if (string.IsNullOrEmpty(query)) return true;
        return item.MatchesTitle(query)
            || item.OcrText.Contains(query, StringComparison.OrdinalIgnoreCase)
            || item.Preview.Contains(query, StringComparison.OrdinalIgnoreCase)
            || item.FormatLabel.Contains(query, StringComparison.OrdinalIgnoreCase)
            || item.Source.Contains(query, StringComparison.OrdinalIgnoreCase);
    }

    private void RenderVerticalCards()
    {
        ColumnCardsHost.Children.Clear();
        ColumnCardsHost.ColumnDefinitions.Clear();
        ColumnCardsHost.RowDefinitions.Clear();
        ColumnEmptyHost.Children.Clear();

        if (_filteredItems.Count == 0)
        {
            ColumnScroll.Visibility = Visibility.Collapsed;
            ColumnEmptyHost.Visibility = Visibility.Visible;
            ColumnEmptyHost.Children.Add(BuildEmptyState());
            return;
        }

        ColumnEmptyHost.Visibility = Visibility.Collapsed;
        ColumnScroll.Visibility = Visibility.Visible;

        if (_isGridMode)
        {
            ColumnCardsHost.ColumnSpacing = ClipboardPanelFormatting.PanelSpacing;
            ColumnCardsHost.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
            ColumnCardsHost.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });

            var indexLookup = new Dictionary<string, int>(_filteredItems.Count);
            for (int i = 0; i < _filteredItems.Count; i++) indexLookup[_filteredItems[i].Id] = i;

            _masonryColumns = ClipboardPanelFormatting.BuildMasonryColumns(_filteredItems, 2);
            for (int col = 0; col < 2; col++)
            {
                var stack = new StackPanel { Spacing = ClipboardPanelFormatting.PanelSpacing };
                foreach (var item in _masonryColumns[col])
                {
                    int idx = indexLookup[item.Id];
                    stack.Children.Add(BuildVerticalGridCard(item, idx));
                }
                Grid.SetColumn(stack, col);
                ColumnCardsHost.Children.Add(stack);
            }
        }
        else
        {
            var stack = new StackPanel { Spacing = 8 };
            for (int i = 0; i < _filteredItems.Count; i++)
            {
                stack.Children.Add(BuildVerticalRowCard(_filteredItems[i], i));
            }
            ColumnCardsHost.Children.Add(stack);
        }
    }

    private void RenderDockCards()
    {
        DockCardsRow.Children.Clear();
        DockEmptyHost.Children.Clear();

        if (_filteredItems.Count == 0)
        {
            DockStartHost.Visibility = DockRailScroll.Visibility = Visibility.Collapsed;
            DockEmptyHost.Visibility = Visibility.Visible;
            DockEmptyHost.Children.Add(BuildEmptyState());
            return;
        }

        DockEmptyHost.Visibility = Visibility.Collapsed;
        DockRailScroll.Visibility = Visibility.Visible;

        for (int i = 0; i < _filteredItems.Count; i++)
        {
            DockCardsRow.Children.Add(BuildDockCard(_filteredItems[i], i));
        }

        UpdateDockJumpToStartVisibility();
        DispatcherQueue.TryEnqueue(() => UpdateDockJumpToStartVisibility());
    }

    private UIElement BuildEmptyState()
    {
        bool hasFilter = !string.IsNullOrWhiteSpace(_query) || _activeFilter.Key != AllFilter.Key;
        var stack = new StackPanel
        {
            Spacing = 6,
            HorizontalAlignment = HorizontalAlignment.Center,
            VerticalAlignment = VerticalAlignment.Center,
        };
        stack.Children.Add(new Border
        {
            HorizontalAlignment = HorizontalAlignment.Center,
            Margin = new Thickness(0, 0, 0, 2),
            Child = DFIcons.Make(hasFilter ? DFIconKind.Search : DFIconKind.Clipboard, 28, DFTheme.Brush("DFSecondaryTextBrush"), strokeWidth: 1.4),
        });
        stack.Children.Add(new TextBlock
        {
            Text = hasFilter ? "没有匹配内容" : "还没有剪贴板记录",
            FontSize = 13,
            FontWeight = FontWeights.SemiBold,
            Foreground = DFTheme.Brush("DFPrimaryTextBrush"),
            HorizontalAlignment = HorizontalAlignment.Center,
        });
        stack.Children.Add(new TextBlock
        {
            Text = hasFilter ? "试试其他关键词，或清除筛选" : "复制文字、图片或链接后，会显示在这里",
            FontSize = 11.5,
            Foreground = DFTheme.Brush("DFSecondaryTextBrush"),
            HorizontalAlignment = HorizontalAlignment.Center,
        });
        if (hasFilter)
        {
            var clearBtn = new Button
            {
                Style = DFTheme.Style("DFSecondaryButton"),
                Content = "清除筛选",
                MinHeight = 28,
                Height = 28,
                FontSize = 12,
                Padding = new Thickness(12, 0, 12, 0),
                CornerRadius = new CornerRadius(14),
                Margin = new Thickness(0, 4, 0, 0),
                HorizontalAlignment = HorizontalAlignment.Center,
            };
            clearBtn.Click += (_, _) => ClearSearch(clearFilter: true);
            stack.Children.Add(clearBtn);
        }
        return stack;
    }

    // MARK: - Card 1: Vertical List Card (matches macOS HistoryPanelRow)

    private Border BuildVerticalRowCard(ClipboardItem item, int index)
    {
        bool selected = IsCardSelected(item.Id);
        var effectiveKind = ClipboardPanelFormatting.EffectiveKind(item);
        var tint = DFTheme.ClipTintBrush(effectiveKind);

        var (card, wash, bodyHost) = CreateCeramicCardShell(selected, cornerRadius: 15);

        var inner = new StackPanel
        {
            Spacing = 8,
            Padding = new Thickness(12, 11, 12, 10),
        };

        // Main content
        if (effectiveKind == "image")
        {
            inner.Children.Add(BuildCardImageElement(item, maxHeight: 96, decodeWidth: 420));
        }
        else if (effectiveKind == "link")
        {
            var parts = ClipboardPanelFormatting.LinkParts(item.Preview);
            var linkStack = new StackPanel { Spacing = 2 };
            linkStack.Children.Add(new TextBlock
            {
                Text = parts?.Host ?? ClipboardPanelFormatting.PanelTitle(item),
                FontSize = 13.5,
                FontWeight = FontWeights.SemiBold,
                Foreground = DFTheme.Brush("DFPrimaryTextBrush"),
                MaxLines = 1,
                TextTrimming = TextTrimming.CharacterEllipsis,
            });
            if (!string.IsNullOrEmpty(parts?.Path))
            {
                linkStack.Children.Add(new TextBlock
                {
                    Text = parts.Value.Path,
                    FontSize = 11.5,
                    Foreground = DFTheme.Brush("DFSecondaryTextBrush"),
                    MaxLines = 1,
                    TextTrimming = TextTrimming.CharacterEllipsis,
                });
            }
            inner.Children.Add(linkStack);
        }
        else
        {
            var bodyText = string.IsNullOrWhiteSpace(item.Preview)
                ? ClipboardPanelFormatting.PanelTitle(item)
                : item.Preview;
            inner.Children.Add(new TextBlock
            {
                Text = bodyText,
                FontSize = 13,
                LineHeight = 19,
                MaxLines = 2,
                TextWrapping = TextWrapping.Wrap,
                TextTrimming = TextTrimming.CharacterEllipsis,
                Foreground = DFTheme.Brush("DFPrimaryTextBrush"),
            });
        }

        // Footer row: kind icon · relative time · meta pill · source pill · star · [Ctrl 1..9]
        var footerGrid = new Grid { ColumnSpacing = 4 };
        footerGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        footerGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });

        var leftMeta = new StackPanel
        {
            Orientation = Orientation.Horizontal,
            Spacing = 6,
            VerticalAlignment = VerticalAlignment.Center,
        };
        leftMeta.Children.Add(DFIcons.Make(ClipboardPanelFormatting.KindIcon(effectiveKind), 11.5, tint, strokeWidth: 2.0));
        leftMeta.Children.Add(new TextBlock
        {
            Text = DFFormat.RelativeTime(item.CreatedAtMs),
            FontSize = 11,
            Foreground = DFTheme.Brush("DFTertiaryTextBrush"),
            VerticalAlignment = VerticalAlignment.Center,
            MaxLines = 1,
        });

        var metaLabel = ClipboardPanelFormatting.MetaBadgeLabel(item);
        if (!string.IsNullOrEmpty(metaLabel))
        {
            leftMeta.Children.Add(BuildMicroBadge(metaLabel));
        }
        leftMeta.Children.Add(BuildMicroBadge(item.IsRemote ? item.Source : "本机"));
        if (item.Favorite)
        {
            leftMeta.Children.Add(DFIcons.Make(DFIconKind.StarFilled, 10.5, DFTheme.Brush("DFStarGoldBrush")));
        }

        Grid.SetColumn(leftMeta, 0);
        footerGrid.Children.Add(leftMeta);

        inner.Children.Add(footerGrid);
        bodyHost.Children.Add(inner);

        RegisterAndWireCard(item, card, wash, footerGrid, index);
        return card;
    }

    // MARK: - Card 2: Vertical 2-Column Masonry Card (matches macOS HistoryPanelGridCard)

    private Border BuildVerticalGridCard(ClipboardItem item, int index)
    {
        bool selected = IsCardSelected(item.Id);
        var effectiveKind = ClipboardPanelFormatting.EffectiveKind(item);
        var tint = DFTheme.ClipTintBrush(effectiveKind);

        var (card, wash, bodyHost) = CreateCeramicCardShell(selected, cornerRadius: 15);

        var inner = new StackPanel
        {
            Spacing = 8,
            Padding = new Thickness(11),
        };

        if (effectiveKind == "image")
        {
            inner.Children.Add(BuildCardImageElement(item, maxHeight: 148, decodeWidth: 320));
        }
        else if (effectiveKind == "link")
        {
            var parts = ClipboardPanelFormatting.LinkParts(item.Preview);
            var linkStack = new StackPanel { Spacing = 3 };
            linkStack.Children.Add(new TextBlock
            {
                Text = parts?.Host ?? ClipboardPanelFormatting.PanelTitle(item),
                FontSize = 13,
                FontWeight = FontWeights.SemiBold,
                Foreground = DFTheme.Brush("DFPrimaryTextBrush"),
                MaxLines = 1,
                TextTrimming = TextTrimming.CharacterEllipsis,
            });
            if (!string.IsNullOrEmpty(parts?.Path))
            {
                linkStack.Children.Add(new TextBlock
                {
                    Text = parts.Value.Path,
                    FontSize = 11,
                    Foreground = DFTheme.Brush("DFSecondaryTextBrush"),
                    MaxLines = 2,
                    TextWrapping = TextWrapping.Wrap,
                    TextTrimming = TextTrimming.CharacterEllipsis,
                });
            }
            inner.Children.Add(linkStack);
        }
        else
        {
            inner.Children.Add(new TextBlock
            {
                Text = ClipboardPanelFormatting.PanelTitle(item),
                FontSize = 12,
                LineHeight = 17.5,
                MaxLines = 4,
                TextWrapping = TextWrapping.Wrap,
                TextTrimming = TextTrimming.CharacterEllipsis,
                Foreground = DFTheme.Brush("DFPrimaryTextBrush"),
            });
        }

        // Compact metadata footer: icon · HH:mm · meta · [remote] · star · [Ctrl 1..9]
        var footerGrid = new Grid { ColumnSpacing = 3 };
        footerGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        footerGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });

        var leftMeta = new StackPanel
        {
            Orientation = Orientation.Horizontal,
            Spacing = 4,
            VerticalAlignment = VerticalAlignment.Center,
        };
        leftMeta.Children.Add(DFIcons.Make(ClipboardPanelFormatting.KindIcon(effectiveKind), 10.5, tint, strokeWidth: 2.0));
        leftMeta.Children.Add(new TextBlock
        {
            Text = ClipboardPanelFormatting.ClockTime(item.CreatedAtMs),
            FontSize = 10,
            Foreground = DFTheme.Brush("DFTertiaryTextBrush"),
            VerticalAlignment = VerticalAlignment.Center,
            MaxLines = 1,
        });
        var metaLabel = ClipboardPanelFormatting.MetaBadgeLabel(item);
        if (!string.IsNullOrEmpty(metaLabel))
        {
            leftMeta.Children.Add(BuildMicroBadge(metaLabel, compact: true));
        }
        if (item.Favorite)
        {
            leftMeta.Children.Add(DFIcons.Make(DFIconKind.StarFilled, 10, DFTheme.Brush("DFStarGoldBrush")));
        }

        Grid.SetColumn(leftMeta, 0);
        footerGrid.Children.Add(leftMeta);

        inner.Children.Add(footerGrid);
        bodyHost.Children.Add(inner);

        RegisterAndWireCard(item, card, wash, footerGrid, index, compact: true);
        return card;
    }

    // MARK: - Card 3: Bottom Horizontal Dock Bento Card (252x234pt, matches macOS HistoryDockCard)

    private Border BuildDockCard(ClipboardItem item, int index)
    {
        bool selected = IsCardSelected(item.Id);
        var effectiveKind = ClipboardPanelFormatting.EffectiveKind(item);
        var tint = DFTheme.ClipTintBrush(effectiveKind);

        var (card, wash, bodyHost) = CreateCeramicCardShell(selected, cornerRadius: 16);
        card.Width = DockCardWidth;
        card.Height = DockCardHeight;
        // The entire card, including its text, preview and badges, is one pointer target.
        bodyHost.IsHitTestVisible = false;

        bool hasTitle = effectiveKind != "image" && !string.IsNullOrWhiteSpace(item.CustomTitle);
        var layout = new Grid
        {
            RowSpacing = 9,
            Padding = new Thickness(13, 12, 13, 11),
        };
        if (hasTitle)
        {
            bodyHost.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
            bodyHost.RowDefinitions.Add(new RowDefinition { Height = new GridLength(1, GridUnitType.Star) });
            Grid.SetRowSpan(wash, 2);
            Grid.SetRow(layout, 1);
            bodyHost.Children.Add(new Border
            {
                Background = DFTheme.Brush("DFGlassBlockSubtleBrush"),
                CornerRadius = new CornerRadius(14, 14, 0, 0),
                Padding = new Thickness(13, 8, 13, 8),
                Child = new TextBlock
                {
                    Text = item.CustomTitle, FontWeight = FontWeights.SemiBold, FontSize = 13,
                    Foreground = DFTheme.Brush("DFPrimaryTextBrush"), TextAlignment = TextAlignment.Center,
                    MaxLines = 1, TextTrimming = TextTrimming.CharacterEllipsis,
                },
            });
        }
        layout.RowDefinitions.Add(new RowDefinition { Height = new GridLength(1, GridUnitType.Star) });
        layout.RowDefinitions.Add(new RowDefinition { Height = new GridLength(22) });

        // Top content area
        FrameworkElement contentElement;
        TextBlock? dockBodyTextBlock = null;
        string? dockBodyText = null;
        if (effectiveKind == "image")
        {
            var img = BuildCardImageElement(item, maxHeight: 158, decodeWidth: 480);
            img.VerticalAlignment = VerticalAlignment.Center;
            contentElement = img;
        }
        else if (effectiveKind == "link")
        {
            var parts = ClipboardPanelFormatting.LinkParts(item.Preview);
            var linkStack = new StackPanel { Spacing = 6, Padding = new Thickness(0, 2, 0, 0) };
            linkStack.Children.Add(new Border
            {
                Width = 34,
                Height = 34,
                CornerRadius = new CornerRadius(8),
                Background = DFTheme.ClipTintSoftBrush("link"),
                HorizontalAlignment = HorizontalAlignment.Left,
                Child = DFIcons.Make(DFIconKind.Link, 14, tint, strokeWidth: 2.0),
            });
            linkStack.Children.Add(new TextBlock
            {
                Text = parts?.Host ?? ClipboardPanelFormatting.PanelTitle(item),
                FontSize = 14.5,
                FontWeight = FontWeights.SemiBold,
                Foreground = DFTheme.Brush("DFPrimaryTextBrush"),
                MaxLines = 1,
                TextTrimming = TextTrimming.CharacterEllipsis,
            });
            if (!string.IsNullOrEmpty(parts?.Path))
            {
                linkStack.Children.Add(new TextBlock
                {
                    Text = parts.Value.Path,
                    FontSize = 11.5,
                    LineHeight = 16.5,
                    Foreground = DFTheme.Brush("DFSecondaryTextBrush"),
                    MaxLines = 3,
                    TextWrapping = TextWrapping.Wrap,
                    TextTrimming = TextTrimming.CharacterEllipsis,
                });
            }
            contentElement = linkStack;
        }
        else
        {
            var bodyText = string.IsNullOrWhiteSpace(item.Preview)
                ? ClipboardPanelFormatting.PanelTitle(item)
                : item.Preview;
            var textBlock = new TextBlock
            {
                Text = bodyText,
                FontSize = 13,
                LineHeight = 20,
                MaxLines = hasTitle ? 5 : 6,
                TextWrapping = TextWrapping.Wrap,
                TextTrimming = TextTrimming.CharacterEllipsis,
                Foreground = DFTheme.Brush("DFPrimaryTextBrush"),
                VerticalAlignment = VerticalAlignment.Top,
            };
            dockBodyTextBlock = textBlock;
            dockBodyText = bodyText;
            contentElement = textBlock;
        }
        Grid.SetRow(contentElement, 0);
        layout.Children.Add(contentElement);

        // Footer row (height 22)
        var footerGrid = new Grid { ColumnSpacing = 4 };
        footerGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        footerGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });

        var leftMeta = new StackPanel
        {
            Orientation = Orientation.Horizontal,
            Spacing = 5,
            VerticalAlignment = VerticalAlignment.Center,
        };
        leftMeta.Children.Add(DFIcons.Make(ClipboardPanelFormatting.KindIcon(effectiveKind), 11.5, tint, strokeWidth: 2.0));
        leftMeta.Children.Add(new TextBlock
        {
            Text = DFFormat.RelativeTime(item.CreatedAtMs),
            FontSize = 11,
            Foreground = DFTheme.Brush("DFTertiaryTextBrush"),
            VerticalAlignment = VerticalAlignment.Center,
            MaxLines = 1,
        });
        var metaLabel = ClipboardPanelFormatting.MetaBadgeLabel(item);
        if (!string.IsNullOrEmpty(metaLabel))
        {
            leftMeta.Children.Add(BuildMicroBadge(metaLabel, compact: true));
        }
        leftMeta.Children.Add(BuildMicroBadge(item.IsRemote ? item.Source : "本机", compact: true));
        if (item.Favorite)
        {
            leftMeta.Children.Add(DFIcons.Make(DFIconKind.StarFilled, 10.5, DFTheme.Brush("DFStarGoldBrush")));
        }

        Grid.SetColumn(leftMeta, 0);
        footerGrid.Children.Add(leftMeta);

        Grid.SetRow(footerGrid, 1);
        layout.Children.Add(footerGrid);

        bodyHost.Children.Add(layout);

        RegisterAndWireCard(
            item,
            card,
            wash,
            footerGrid,
            index,
            compact: true,
            isDockCard: true,
            dockBodyTextBlock: dockBodyTextBlock,
            dockBodyText: dockBodyText);
        return card;
    }

    // MARK: - Shared Soft-Frosted Card Shell, Thumbnails, Badges & Selection Updates

    private (Border Card, Border Wash, Grid BodyHost) CreateCeramicCardShell(bool selected, double cornerRadius)
    {
        var card = new Border
        {
            CornerRadius = new CornerRadius(cornerRadius),
            Background = selected ? DFTheme.Brush("DFGlassSelectedBlockFillBrush") : DFTheme.Brush("DFGlassBlockFillBrush"),
            BorderBrush = selected ? DFTheme.Brush("DFAccentBrush") : DFTheme.Brush("DFGlassBlockBorderBrush"),
            BorderThickness = new Thickness(selected ? 2 : 1),
        };

        var bodyHost = new Grid();
        var wash = new Border
        {
            Background = DFTheme.Brush("DFSelectionWashBrush"),
            CornerRadius = new CornerRadius(Math.Max(0, cornerRadius - 2)),
            Visibility = selected ? Visibility.Visible : Visibility.Collapsed,
            IsHitTestVisible = false,
        };
        bodyHost.Children.Add(wash);
        card.Child = bodyHost;
        return (card, wash, bodyHost);
    }

    private FrameworkElement BuildCardImageElement(ClipboardItem item, double maxHeight, int decodeWidth)
    {
        if (!string.IsNullOrWhiteSpace(item.ImagePath) && File.Exists(item.ImagePath))
        {
            var bmp = GetOrLoadThumbnail(item.ImagePath, decodeWidth);
            if (bmp is not null)
            {
                return new Border
                {
                    CornerRadius = new CornerRadius(8),
                    BorderBrush = DFTheme.Brush("DFDividerBrush"),
                    BorderThickness = new Thickness(1),
                    HorizontalAlignment = HorizontalAlignment.Center,
                    Child = new Image
                    {
                        Source = bmp,
                        Stretch = Stretch.Uniform,
                        MaxHeight = maxHeight,
                        HorizontalAlignment = HorizontalAlignment.Center,
                        VerticalAlignment = VerticalAlignment.Center,
                    },
                };
            }
        }

        // Clean 16:10 unavailable placeholder (matches macOS HistoryPanelCardImage).
        var placeholder = new StackPanel
        {
            Orientation = Orientation.Horizontal,
            Spacing = 6,
            HorizontalAlignment = HorizontalAlignment.Center,
            VerticalAlignment = VerticalAlignment.Center,
        };
        placeholder.Children.Add(DFIcons.Make(DFIconKind.Image, 14, DFTheme.Brush("DFSecondaryTextBrush")));
        placeholder.Children.Add(new TextBlock
        {
            Text = "图片不可用",
            FontSize = 11.5,
            Foreground = DFTheme.Brush("DFSecondaryTextBrush"),
        });
        return new Border
        {
            Height = Math.Min(maxHeight, 84),
            CornerRadius = new CornerRadius(8),
            Background = DFTheme.Brush("DFGlassBlockSubtleBrush"),
            Child = placeholder,
        };
    }

    private BitmapImage? GetOrLoadThumbnail(string path, int decodeWidth)
    {
        var key = (path, decodeWidth);
        if (_thumbnailCache.TryGetValue(key, out var cached)) return cached;

        if (_thumbnailCache.Count >= 120)
        {
            _thumbnailCache.Clear();
        }
        try
        {
            var bmp = new BitmapImage
            {
                DecodePixelWidth = decodeWidth,
                DecodePixelType = DecodePixelType.Logical,
                UriSource = new Uri(path),
            };
            _thumbnailCache[key] = bmp;
            return bmp;
        }
        catch
        {
            return null;
        }
    }

    private Border BuildMicroBadge(string text, bool compact = false)
    {
        return new Border
        {
            Background = DFTheme.Brush("DFGlassMicroBadgeBgBrush"),
            CornerRadius = new CornerRadius(6),
            Padding = new Thickness(compact ? 5.5 : 6.5, 2, compact ? 5.5 : 6.5, 2),
            VerticalAlignment = VerticalAlignment.Center,
            Child = new TextBlock
            {
                Text = text,
                FontSize = 10,
                FontWeight = FontWeights.SemiBold,
                Foreground = DFTheme.Brush("DFSecondaryTextBrush"),
                MaxLines = 1,
                TextTrimming = TextTrimming.CharacterEllipsis,
                MaxWidth = compact ? 76 : 140,
            },
        };
    }

    private (Border Badge, TextBlock Label) BuildShortcutMicroBadge(int index, bool selected, bool compact = false)
    {
        var label = new TextBlock
        {
            Text = $"Ctrl {index + 1}",
            FontSize = compact ? 9.5 : 10,
            FontWeight = FontWeights.SemiBold,
            Foreground = selected ? new SolidColorBrush(Colors.White) : DFTheme.Brush("DFSecondaryTextBrush"),
            MaxLines = 1,
        };
        var badge = new Border
        {
            Background = selected ? DFTheme.Brush("DFAccentBrush") : DFTheme.Brush("DFGlassMicroBadgeBgBrush"),
            CornerRadius = new CornerRadius(6),
            Padding = new Thickness(compact ? 5 : 6.5, 2, compact ? 5 : 6.5, 2),
            VerticalAlignment = VerticalAlignment.Center,
            Opacity = (selected || _ctrlHeld) ? 1.0 : 0.72,
            Child = label,
        };
        return (badge, label);
    }

    private void RegisterAndWireCard(
        ClipboardItem item,
        Border card,
        Border wash,
        Grid footerGrid,
        int index,
        bool compact = false,
        bool isDockCard = false,
        TextBlock? dockBodyTextBlock = null,
        string? dockBodyText = null)
    {
        var itemCopy = item;
        Border? shortcutBadge = null;
        TextBlock? shortcutText = null;
        if (index < 9)
        {
            (shortcutBadge, shortcutText) = BuildShortcutMicroBadge(index, IsCardSelected(item.Id), compact);
            Grid.SetColumn(shortcutBadge, 1);
            footerGrid.Children.Add(shortcutBadge);
        }

        var order = new Border
        {
            HorizontalAlignment = HorizontalAlignment.Right, VerticalAlignment = VerticalAlignment.Center,
            CornerRadius = new CornerRadius(10), MinWidth = 20, Height = 20, Padding = new Thickness(3, 0, 3, 0),
            BorderThickness = new Thickness(1), BorderBrush = DFTheme.Brush("DFBorderBrush"),
            IsHitTestVisible = false, Visibility = Visibility.Collapsed,
            Child = new TextBlock
            {
                FontSize = 11, FontWeight = FontWeights.SemiBold, Foreground = new SolidColorBrush(Colors.White),
                HorizontalAlignment = HorizontalAlignment.Center, VerticalAlignment = VerticalAlignment.Center,
            },
        };
        Grid.SetColumn(order, 1);
        footerGrid.Children.Add(order);
        var handle = new CardVisualHandle
        {
            OrderBadge = order,
            CardBorder = card,
            SelectionWash = wash,
            ShortcutBadge = shortcutBadge,
            ShortcutText = shortcutText,
            DockBodyTextBlock = dockBodyTextBlock,
            DockBodyText = dockBodyText,
        };
        _cardHandles[item.Id] = handle;

        card.PointerEntered += (_, _) =>
        {
            handle.IsHovering = true;
            if (_selectedItemId != itemCopy.Id && !_batch.Contains(itemCopy.Id))
            {
                card.BorderBrush = DFTheme.Brush("DFGlassBlockHoverBorderBrush");
            }
            if (isDockCard)
            {
                OnDockCardPointerEntered(itemCopy.Id);
            }
        };
        card.PointerExited += (_, _) =>
        {
            handle.IsHovering = false;
            if (_selectedItemId != itemCopy.Id && !_batch.Contains(itemCopy.Id))
            {
                card.BorderBrush = DFTheme.Brush("DFGlassBlockBorderBrush");
            }
            if (isDockCard)
            {
                OnDockCardPointerExited(itemCopy.Id);
            }
        };
        DockDrag? press = null;
        if (isDockCard)
        {
            card.PointerPressed += (_, e) => press = BeginDockDrag(card, index, e);
            card.PointerMoved += (_, e) =>
            {
                if (_dockDrag != null) TrackDockDrag(e, release: false);
                else if (_hoverMachine.IsSuppressed) OnDockCardPointerEntered(itemCopy.Id);
            };
            card.PointerReleased += (_, e) => TrackDockDrag(e, release: true);
            card.PointerCanceled += (_, e) => CancelDockPointer(e);
            card.PointerCaptureLost += (_, e) => CancelDockPointer(e);
        }
        else _host.CardOrder.Attach(card, item.Id, _filteredItems, _activeFilter.ListId);
        card.Tapped += (_, _) =>
        {
            if (press?.Moved == true) return;
            FocusPanelSink();
            bool extending = IsKeyDown(VirtualKey.Shift);
            SelectItem(itemCopy.Id, extending: extending);
            if (extending) return;
            if (_multiSelectByClick || IsKeyDown(VirtualKey.Control))
            {
                ToggleChecked(itemCopy.Id);
            }
            else if (_batch.Count > 0)
            {
                _batch.Clear();
                RefreshBatch();
            }
        };
        card.DoubleTapped += (_, e) =>
        {
            if (press?.Moved == true || IsBatchMode || IsKeyDown(VirtualKey.Control) || IsKeyDown(VirtualKey.Shift))
            {
                e.Handled = true;
                return;
            }
            SelectItem(itemCopy.Id, scrollIntoView: false, followPreview: false);
            CommitItem(itemCopy, paste: true, plainText: false);
            e.Handled = true;
        };
        card.RightTapped += (_, e) =>
        {
            if (isDockCard)
            {
                DismissHoverPreview(suppressPointer: true);
            }
            FocusPanelSink();
            SelectItem(itemCopy.Id, scrollIntoView: false, followPreview: true);
            var flyout = BuildCardContextFlyout(itemCopy);
            flyout.ShowAt(card, e.GetPosition(card));
            e.Handled = true;
        };
    }

    private bool IsCardSelected(string id) => IsBatchMode ? _batch.Contains(id) : id == _selectedItemId;

    private void ApplyCardSelectionVisual(CardVisualHandle handle, string id)
    {
        bool selected = IsCardSelected(id);
        bool focused = id == _selectedItemId;
        handle.CardBorder.Background = selected
            ? DFTheme.Brush("DFGlassSelectedBlockFillBrush")
            : DFTheme.Brush("DFGlassBlockFillBrush");
        handle.CardBorder.BorderBrush = selected || focused
            ? DFTheme.Brush("DFAccentBrush")
            : (handle.IsHovering ? DFTheme.Brush("DFGlassBlockHoverBorderBrush") : DFTheme.Brush("DFGlassBlockBorderBrush"));
        handle.CardBorder.BorderThickness = new Thickness(focused ? 2 : selected ? 1.5 : 1);
        handle.SelectionWash.Visibility = selected ? Visibility.Visible : Visibility.Collapsed;

        if (handle.ShortcutBadge is not null && handle.ShortcutText is not null)
        {
            handle.ShortcutBadge.Background = selected
                ? DFTheme.Brush("DFAccentBrush")
                : DFTheme.Brush("DFGlassMicroBadgeBgBrush");
            handle.ShortcutText.Foreground = selected
                ? new SolidColorBrush(Colors.White)
                : DFTheme.Brush("DFSecondaryTextBrush");
            handle.ShortcutBadge.Opacity = (selected || _ctrlHeld) ? 1.0 : 0.72;
        }
    }

    private void RefreshShortcutBadgeOpacities()
    {
        foreach (var (id, handle) in _cardHandles)
        {
            if (handle.ShortcutBadge is not null)
            {
                bool selected = IsCardSelected(id);
                handle.ShortcutBadge.Opacity = (selected || _ctrlHeld) ? 1.0 : 0.72;
            }
        }
        UpdateSearchDecorations();
    }

    // MARK: - Card Right-Click Context Menu (matches macOS HistoryPanelContextMenu)

    private MenuFlyout BuildCardContextFlyout(ClipboardItem item)
    {
        var itemCopy = item;
        bool isImage = itemCopy.Kind == "image";
        bool isLink = ClipboardPanelFormatting.EffectiveKind(itemCopy) == "link";

        var flyout = new MenuFlyout();
        AttachFlyoutAutoDismissGuard(flyout);

        if (itemCopy.IsRemote)
        {
            flyout.Items.Add(new MenuFlyoutItem
            {
                Text = $"来自 {itemCopy.Source}（已获取）",
                IsEnabled = false,
            });
            flyout.Items.Add(new MenuFlyoutSeparator());
        }

        var pasteItem = new MenuFlyoutItem
        {
            Text = string.IsNullOrWhiteSpace(_pasteTargetName) ? "粘贴" : $"粘贴至“{_pasteTargetName}”",
        };
        pasteItem.Click += (_, _) => CommitItem(itemCopy, paste: true, plainText: false);
        flyout.Items.Add(pasteItem);

        if (!isImage && !string.IsNullOrEmpty(itemCopy.TextPath))
        {
            var pastePlain = new MenuFlyoutItem { Text = "粘贴为纯文本", KeyboardAcceleratorTextOverride = "Shift+Enter" };
            pastePlain.Click += (_, _) => CommitItem(itemCopy, paste: true, plainText: true);
            flyout.Items.Add(pastePlain);
        }

        var copyItem = new MenuFlyoutItem { Text = "复制" };
        copyItem.Click += (_, _) => CommitItem(itemCopy, paste: false, plainText: false);
        flyout.Items.Add(copyItem);

        flyout.Items.Add(new MenuFlyoutSeparator());

        var favItem = new MenuFlyoutItem { Text = itemCopy.Favorite ? "取消收藏" : "收藏" };
        favItem.Click += (_, _) =>
        {
            _engine.ToggleFavorite(itemCopy.Id);
            _host.RefreshNow();
        };
        flyout.Items.Add(favItem);

        if (isLink && ClipboardPanelFormatting.TryParseLinkUri(itemCopy.Preview, out var linkUri))
        {
            var openUrl = new MenuFlyoutItem { Text = "在浏览器中打开" };
            openUrl.Click += (_, _) =>
            {
                try { Process.Start(new ProcessStartInfo(linkUri!.AbsoluteUri) { UseShellExecute = true }); } catch { }
                Dismiss();
            };
            flyout.Items.Add(openUrl);
        }

        var saveItem = new MenuFlyoutItem { Text = isImage ? "保存图片…" : "保存文本…" };
        saveItem.Click += (_, _) => _ = SaveItemToFileAsync(itemCopy);
        flyout.Items.Add(saveItem);

        var addToList = new MenuFlyoutSubItem { Text = "添加到列表" };
        foreach (var list in _history.Lists)
        {
            var listCopy = list;
            var toggle = new ToggleMenuFlyoutItem
            {
                Text = list.Name,
                IsChecked = itemCopy.ListIds.Contains(list.Id),
            };
            toggle.Click += (_, _) =>
            {
                _engine.ToggleItemList(itemCopy.Id, listCopy.Id);
                _host.RefreshNow();
            };
            addToList.Items.Add(toggle);
        }
        if (_history.Lists.Count > 0)
        {
            addToList.Items.Add(new MenuFlyoutSeparator());
        }
        var createList = new MenuFlyoutItem { Text = "新建列表…" };
        createList.Click += (_, _) => _ = PromptCreateListAsync(itemCopy);
        addToList.Items.Add(createList);
        flyout.Items.Add(addToList);

        flyout.Items.Add(new MenuFlyoutSeparator());

        var previewItem = new MenuFlyoutItem { Text = "预览" };
        previewItem.Click += (_, _) => OpenQuickPreviewForItem(itemCopy);
        flyout.Items.Add(previewItem);

        var deleteItem = new MenuFlyoutItem { Text = itemCopy.IsCollectionProtected ? "删除…" : "删除" };
        deleteItem.Click += (_, _) => _ = RequestDeleteItemAsync(itemCopy);
        flyout.Items.Add(deleteItem);

        return flyout;
    }

    // MARK: - Save, Create List & Protected Delete Dialogs

    private async Task SaveItemToFileAsync(ClipboardItem item)
    {
        _suppressAutoDismissCount++;
        try
        {
            await SaveClipboardFileAsync(item, _host.PickSaveFileAsync, _host.ShowNotification);
        }
        finally
        {
            _suppressAutoDismissCount = Math.Max(0, _suppressAutoDismissCount - 1);
            if (_visible)
            {
                Activate();
                FocusPanelSink();
            }
        }
    }

    internal static async Task SaveClipboardFileAsync(ClipboardItem item,
        Func<string, Task<string?>> pickFile, Action<string> notify)
    {
        try
        {
            // GetHistoryText may return a truncated preview. Export the blob
            // itself to preserve full text, encoded image bytes or rich content.
            bool image = item.Kind == "image";
            var source = image ? item.ImagePath : string.IsNullOrWhiteSpace(item.TextPath) ? item.RichPath : item.TextPath;
            if (string.IsNullOrWhiteSpace(source) || !File.Exists(source))
            {
                notify("未取得完整内容，请连接来源设备或重新复制后重试");
                return;
            }
            var extension = image ? ".png" : Path.GetExtension(source) switch
            {
                ".rtf" => ".rtf",
                ".html" => ".html",
                _ => ".txt",
            };
            var destination = await pickFile((image ? "DeskFuse-image" : "DeskFuse-clip") + extension);
            if (string.IsNullOrWhiteSpace(destination)) return;
            await Task.Run(() => File.Copy(source, destination, overwrite: true));
            notify(image ? "图片已保存" : "文本已保存");
        }
        catch (FileNotFoundException)
        {
            notify("原始内容已不可用，请重新复制后重试");
        }
        catch
        {
            notify("保存失败，请检查目标文件夹的写入权限和可用空间");
        }
    }

    private async Task PromptCreateListAsync(ClipboardItem item)
    {
        _suppressAutoDismissCount++;
        try
        {
            var input = new TextBox
            {
                PlaceholderText = "列表名称",
                MinWidth = 280,
            };
            var content = new StackPanel { Spacing = 8 };
            content.Children.Add(input);
            content.Children.Add(new TextBlock
            {
                Text = "创建后会把这条内容加入新列表；列表只改变分组，不会复制或删除历史内容。",
                FontSize = 11.5,
                TextWrapping = TextWrapping.Wrap,
                Foreground = DFTheme.Brush("DFSecondaryTextBrush"),
            });

            var dialog = new ContentDialog
            {
                XamlRoot = Root.XamlRoot,
                Title = "新建列表",
                Content = content,
                PrimaryButtonText = "创建",
                CloseButtonText = "取消",
                DefaultButton = ContentDialogButton.Primary,
                RequestedTheme = _isDark ? ElementTheme.Dark : ElementTheme.Light,
            };
            if (await dialog.ShowAsync() == ContentDialogResult.Primary)
            {
                var name = input.Text.Trim();
                if (!string.IsNullOrEmpty(name))
                {
                    _engine.CreateListWithItem(name, item.Id);
                    _host.RefreshNow();
                }
            }
        }
        finally
        {
            _suppressAutoDismissCount = Math.Max(0, _suppressAutoDismissCount - 1);
            if (_visible)
            {
                Activate();
                FocusPanelSink();
            }
        }
    }

    private async Task RequestDeleteItemAsync(ClipboardItem item)
    {
        if (!item.IsCollectionProtected)
        {
            _engine.DeleteHistoryItem(item.Id);
            _host.RefreshNow();
            return;
        }

        _suppressAutoDismissCount++;
        try
        {
            var listNames = item.ListIds
                .Select(id => _history.Lists.FirstOrDefault(l => l.Id == id)?.Name)
                .Where(name => !string.IsNullOrWhiteSpace(name))
                .ToList();
            string listsText = listNames.Count > 0 ? $"列表「{string.Join("、", listNames)}」" : "自定义列表";

            string message = (item.Favorite, item.ListIds.Count > 0) switch
            {
                (true, true) => $"这条记录已收藏且属于{listsText}。删除后将同时取消收藏并移出列表，且无法恢复。",
                (true, false) => "这条记录已收藏。删除后将同时取消收藏，且无法恢复。",
                (false, true) => $"这条记录属于{listsText}。删除后将同时从列表中移除，且无法恢复。",
                _ => "这条记录已命名。删除后将同时清除标题，且无法恢复。",
            };
            if (item.HasFoldedText) message += "同一正文的其他格式和标题也会一起删除。";

            var dialog = new ContentDialog
            {
                XamlRoot = Root.XamlRoot,
                Title = "删除这条受保护的历史记录？",
                Content = message,
                PrimaryButtonText = "删除记录",
                CloseButtonText = "取消",
                DefaultButton = ContentDialogButton.Close,
                RequestedTheme = _isDark ? ElementTheme.Dark : ElementTheme.Light,
            };
            if (await dialog.ShowAsync() == ContentDialogResult.Primary)
            {
                _engine.DeleteHistoryItem(item.Id);
                _host.RefreshNow();
            }
        }
        finally
        {
            _suppressAutoDismissCount = Math.Max(0, _suppressAutoDismissCount - 1);
            if (_visible)
            {
                Activate();
                FocusPanelSink();
            }
        }
    }
}

/// <summary>
/// Formatting, classification, masonry balancing, and 4-way spatial navigation helpers
/// aligned with macOS <c>HistoryMasonryLayout</c> &amp; <c>HistoryMasonryNavigation</c>.
/// </summary>
internal static class ClipboardPanelFormatting
{
    public const double PanelSpacing = 9;

    public static int SyncPeerCount(EngineState state)
    {
        if (!state.ClipboardEnabled) return 0;
        return state.Peers.Count > 0 ? state.Peers.Count(p => p.Connected && p.ClipboardEnabled && (p.ClipboardSend || p.ClipboardReceive))
            : Math.Max(state.OnlinePeerCount, state.Connected ? 1 : 0);
    }

    public static string EffectiveKind(ClipboardItem item)
    {
        if (item.Kind == "image") return "image";
        if (item.Kind == "link" || LinkParts(item.Preview) is not null) return "link";
        if (item.Kind == "rich") return "rich";
        return "text";
    }

    public static DFIconKind KindIcon(string effectiveKind) => effectiveKind switch
    {
        "image" => DFIconKind.Image,
        "link" => DFIconKind.Link,
        "rich" => DFIconKind.FileText,
        "file" => DFIconKind.File,
        _ => DFIconKind.AlignLeft,
    };

    public static bool TryParseLinkUri(string text, out Uri? uri)
    {
        uri = null;
        if (string.IsNullOrWhiteSpace(text)) return false;
        var trimmed = text.Trim();
        if (trimmed.Any(char.IsWhiteSpace)) return false;
        if (!Uri.TryCreate(trimmed, UriKind.Absolute, out var parsed)) return false;
        if (!string.Equals(parsed.Scheme, "http", StringComparison.OrdinalIgnoreCase) &&
            !string.Equals(parsed.Scheme, "https", StringComparison.OrdinalIgnoreCase))
            return false;
        if (string.IsNullOrEmpty(parsed.Host)) return false;
        uri = parsed;
        return true;
    }

    public static (string Host, string Path)? LinkParts(string text)
    {
        if (!TryParseLinkUri(text, out var uri) || uri is null) return null;
        var path = Uri.UnescapeDataString(uri.AbsolutePath);
        if (path == "/") path = "";
        if (!string.IsNullOrEmpty(uri.Query)) path += uri.Query;
        return (uri.Host, path);
    }

    public static bool LooksLikeCode(string text)
    {
        var trimmed = text.Trim();
        if (trimmed.Length < 24) return false;
        var lines = trimmed.Split('\n');
        if (lines.Length < 2) return false;
        if ((trimmed.StartsWith("{") || trimmed.StartsWith("[")) && trimmed.Contains(':')) return true;

        var first = lines[0].TrimStart();
        string[] keywords =
        {
            "func ", "def ", "import ", "class ", "struct ", "enum ", "return ",
            "const ", "let ", "var ", "function ", "#include", "public ", "private ",
            "if let ", "for (", "await ", "using ", "namespace ",
        };
        if (keywords.Any(k => first.StartsWith(k, StringComparison.Ordinal))) return true;

        int kvLines = lines.Count(l =>
        {
            var s = l.TrimStart();
            return s.StartsWith("\"") && s.Contains("\":");
        });
        if (kvLines >= 2) return true;

        int indented = lines.Count(l => l.StartsWith("    ") || l.StartsWith("\t"));
        return indented >= 2 && trimmed.Contains('=');
    }

    public static string PanelTitle(ClipboardItem item)
    {
        var trimmed = item.Preview.Trim();
        bool isImage = item.Kind == "image";
        if (isImage && (trimmed.Length == 0 || trimmed is "图像" or "图片"))
        {
            return "剪贴板图片";
        }
        if (LinkParts(trimmed) is { } parts)
        {
            var combined = parts.Host + parts.Path;
            return combined.Length > 160 ? combined[..160] : combined;
        }
        if (!string.IsNullOrEmpty(trimmed))
        {
            return trimmed.Length > 160 ? trimmed[..160] : trimmed;
        }
        if (!string.IsNullOrWhiteSpace(item.Title)) return item.Title;
        return isImage ? "剪贴板图片" : "剪贴板文字";
    }

    public static string ChineseSize(long bytes)
    {
        if (bytes <= 0) return "";
        if (bytes < 1000) return $"{bytes} 字节";
        (string Unit, double Scale)[] units = { ("KB", 1_000d), ("MB", 1_000_000d), ("GB", 1_000_000_000d) };
        var chosen = units[0];
        foreach (var u in units)
        {
            if (bytes >= u.Scale) chosen = u;
        }
        double val = bytes / chosen.Scale;
        string num = val >= 100 ? val.ToString("0") : val.ToString("0.#");
        return $"{num} {chosen.Unit}";
    }

    public static string MetaBadgeLabel(ClipboardItem item)
    {
        if (item.Kind == "image")
        {
            return item.ByteCount > 0 ? ChineseSize(item.ByteCount) : "图片";
        }
        if (EffectiveKind(item) == "link")
        {
            return "URL";
        }
        if (!string.IsNullOrEmpty(item.Preview) && item.Preview.Length < 250 &&
            (item.ByteCount == 0 || item.ByteCount <= System.Text.Encoding.UTF8.GetByteCount(item.Preview) + 8))
        {
            return $"{item.Preview.Length} 字符";
        }
        if (item.ByteCount > 0) return ChineseSize(item.ByteCount);
        return string.IsNullOrEmpty(item.Preview) ? "" : $"{item.Preview.Length} 字符";
    }

    public static string ClockTime(long epochMs)
    {
        if (epochMs <= 0) return "";
        return DateTimeOffset.FromUnixTimeMilliseconds(epochMs).ToLocalTime().ToString("HH:mm");
    }

    public static double EstimatedGridHeight(ClipboardItem item)
    {
        if (item.Kind == "image")
            return item.ImageWidth > 0 && item.ImageHeight > 0
                ? 48 + Math.Min(150, 150.0 * item.ImageHeight / item.ImageWidth) : 128;
        int lines = Math.Clamp(Math.Max(1, item.Preview.Length / 32), 1, 4);
        return 70 + lines * 18;
    }

    public static List<ClipboardItem>[] BuildMasonryColumns(IReadOnlyList<ClipboardItem> items, int columnCount, double spacing = PanelSpacing)
    {
        int count = Math.Max(1, columnCount);
        var cols = new List<ClipboardItem>[count];
        var heights = new double[count];
        for (int c = 0; c < count; c++) cols[c] = new List<ClipboardItem>();

        foreach (var item in items)
        {
            int target = 0;
            for (int c = 1; c < count; c++)
            {
                if (heights[c] < heights[target]) target = c;
            }
            cols[target].Add(item);
            heights[target] += EstimatedGridHeight(item) + spacing;
        }
        return cols;
    }

    public static string? NavigateMasonry(List<ClipboardItem>[] cols, string? selectedId, VirtualKey direction, double spacing = PanelSpacing)
    {
        if (cols.Length == 0) return null;
        if (string.IsNullOrEmpty(selectedId))
        {
            return cols.SelectMany(c => c).FirstOrDefault()?.Id;
        }

        // Compute vertical centerY of every item in each column.
        var positions = new List<(string Id, int Col, int Row, double CenterY)>();
        (string Id, int Col, int Row, double CenterY)? current = null;

        for (int c = 0; c < cols.Length; c++)
        {
            double y = 0;
            for (int r = 0; r < cols[c].Count; r++)
            {
                double h = EstimatedGridHeight(cols[c][r]);
                var entry = (cols[c][r].Id, c, r, y + h / 2.0);
                positions.Add(entry);
                if (cols[c][r].Id == selectedId) current = entry;
                y += h + spacing;
            }
        }

        if (current is null) return positions.FirstOrDefault().Id;
        var cur = current.Value;

        if (direction == VirtualKey.Up)
        {
            return cur.Row > 0 ? cols[cur.Col][cur.Row - 1].Id : cur.Id;
        }
        if (direction == VirtualKey.Down)
        {
            return cur.Row + 1 < cols[cur.Col].Count ? cols[cur.Col][cur.Row + 1].Id : cur.Id;
        }

        int targetCol = direction == VirtualKey.Left ? cur.Col - 1 : cur.Col + 1;
        if (targetCol < 0 || targetCol >= cols.Length || cols[targetCol].Count == 0) return cur.Id;

        return positions
            .Where(p => p.Col == targetCol)
            .OrderBy(p => Math.Abs(p.CenterY - cur.CenterY))
            .First().Id;
    }
}
