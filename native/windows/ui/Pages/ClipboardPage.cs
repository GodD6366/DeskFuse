using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.Linq;
using Microsoft.UI;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Media.Imaging;
using Microsoft.UI.Xaml.Shapes;

namespace DeskFuse.Windows;

public sealed class ClipboardPage : UserControl, IRefreshablePage
{
    private readonly IAppShell _shell;

    // Filter & presentation state
    private string? _kindFilter;       // null = all, or "text" / "image" / "rich" / "link"
    private bool _favoritesOnly;
    private string? _listFilterId;
    private string _searchQuery = "";
    private bool _gridMode = true;     // 2-column grid matches macOS screenshot default
    private string? _selectedItemId;

    private EngineState _state = new();
    private ClipboardHistoryData _history = new();
    private List<ClipboardItem> _filteredItems = new();

    // Rail UI
    private readonly StackPanel _railListPanel = new() { Spacing = 2 };

    // Middle column UI
    private readonly Ellipse _syncDot = new() { Width = 7, Height = 7, VerticalAlignment = VerticalAlignment.Center };
    private readonly TextBlock _syncSubtitle = new() { FontSize = 12 };
    private readonly TextBlock _countPillText = new() { FontSize = 12, FontWeight = FontWeights.Medium };
    private readonly Button _syncToggleBtn = new();
    private readonly TextBox _searchBox = new();
    private readonly StackPanel _filterChipsHost = new() { Orientation = Orientation.Horizontal, Spacing = 6, VerticalAlignment = VerticalAlignment.Center };
    private readonly Button _listModeBtn = new();
    private readonly Button _gridModeBtn = new();
    private readonly Grid _cardsHost = new();
    private readonly ScrollViewer _cardsScroll = new() { VerticalScrollBarVisibility = ScrollBarVisibility.Auto };

    // Right inspector UI
    private readonly Grid _inspectorRoot = new();
    private readonly StackPanel _inspectorEmpty = new();
    private readonly Grid _inspectorContent = new();
    private readonly TextBlock _metaSourcePill = new() { FontSize = 11.5 };
    private readonly TextBlock _metaSizePill = new() { FontSize = 11.5 };
    private readonly Border _metaAvailPill = new();
    private readonly ScrollViewer _previewTextScroll = new() { VerticalScrollBarVisibility = ScrollBarVisibility.Auto };
    private readonly TextBlock _previewBodyText = new();
    private readonly Button _openLinkBtn = new();
    private readonly Border _previewImageFrame = new();
    private readonly Image _previewImage = new();
    private readonly StackPanel _metaTableStack = new() { Spacing = 0 };
    private readonly Button _spacePreviewBtn = new();
    private readonly Button _favBtn = new();
    private readonly Button _eyeBtn = new();
    private readonly Button _moreBtn = new();
    private readonly Button _copyBtn = new();

    // Static theme-aware containers
    private Border? _railBorder;
    private Border? _midBorder;
    private Border? _countPill;
    private Border? _modeSwitchWrap;
    private Border? _metaWell;
    private Border? _footerBorder;
    private Border? _metaSourceWrap;
    private Border? _metaSizeWrap;
    private Border? _emptyIconBox;
    private TextBlock? _emptySubText;
    private Border? _previewCard;
    private Border? _searchShortcutKeycap;
    private Border? _searchIconWrap;

    public ClipboardItem? SelectedItem => _filteredItems.FirstOrDefault(i => i.Id == _selectedItemId);

    public ClipboardPage(IAppShell shell)
    {
        _shell = shell;
        BuildLayout();
        ApplyStaticBrushes();
    }

    public void FocusSearch() => _searchBox.Focus(FocusState.Programmatic);

    public void UpdateState(EngineState state, ClipboardHistoryData history)
    {
        _state = state;
        _history = history;
        RefreshAll();
    }

    public void OnThemeChanged()
    {
        ApplyStaticBrushes();
        RefreshAll();
    }

    private void ApplyStaticBrushes()
    {
        if (_railBorder is not null) _railBorder.BorderBrush = DFTheme.Brush("DFDividerBrush");
        if (_midBorder is not null) _midBorder.BorderBrush = DFTheme.Brush("DFDividerBrush");
        if (_countPill is not null)
        {
            _countPill.Background = DFTheme.Brush("DFControlPillBgBrush");
            _countPill.BorderBrush = DFTheme.Brush("DFBorderBrush");
        }
        if (_modeSwitchWrap is not null)
        {
            _modeSwitchWrap.Background = DFTheme.Brush("DFGlassLegibleTrackBrush");
            _modeSwitchWrap.BorderBrush = DFTheme.Brush("DFBorderBrush");
        }
        if (_metaWell is not null) _metaWell.Background = DFTheme.Brush("DFSubtleSurfaceBrush");
        if (_footerBorder is not null) _footerBorder.BorderBrush = DFTheme.Brush("DFDividerBrush");
        if (_metaSourceWrap is not null) _metaSourceWrap.Background = DFTheme.Brush("DFSubtleSurfaceBrush");
        if (_metaSizeWrap is not null) _metaSizeWrap.Background = DFTheme.Brush("DFSubtleSurfaceBrush");
        if (_emptyIconBox is not null) _emptyIconBox.Background = DFTheme.Brush("DFSubtleSurfaceBrush");
        if (_emptySubText is not null) _emptySubText.Foreground = DFTheme.Brush("DFTertiaryTextBrush");
        if (_previewCard is not null)
        {
            _previewCard.Background = DFTheme.Brush("DFCardBackgroundBrush");
            _previewCard.BorderBrush = DFTheme.Brush("DFBorderBrush");
        }
        if (_searchShortcutKeycap is not null) DFTheme.RethemeKeycap(_searchShortcutKeycap);
        if (_searchIconWrap is not null)
        {
            _searchIconWrap.Child = DFIcons.Make(DFIconKind.Search, 14, DFTheme.Brush("DFSecondaryTextBrush"));
        }
    }

    private void BuildLayout()
    {
        var root = new Grid();
        root.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(192) });
        root.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1.18, GridUnitType.Star), MinWidth = 340 });
        root.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1.0, GridUnitType.Star), MinWidth = 300 });

        // Column 0: Left Rail (分组与列表)
        var railBorder = new Border
        {
            BorderBrush = DFTheme.Brush("DFDividerBrush"),
            BorderThickness = new Thickness(0, 0, 1, 0),
        };
        _railBorder = railBorder;
        var railGrid = new Grid();
        railGrid.RowDefinitions.Add(new RowDefinition { Height = new GridLength(50) });
        railGrid.RowDefinitions.Add(new RowDefinition { Height = new GridLength(1, GridUnitType.Star) });

        var railHeader = new TextBlock
        {
            Text = "分组与列表",
            FontSize = 15,
            FontWeight = FontWeights.SemiBold,
            VerticalAlignment = VerticalAlignment.Center,
            Margin = new Thickness(18, 0, 14, 0),
        };
        Grid.SetRow(railHeader, 0);
        railGrid.Children.Add(railHeader);

        var railScroll = new ScrollViewer
        {
            VerticalScrollBarVisibility = ScrollBarVisibility.Hidden,
            Padding = new Thickness(10, 0, 10, 14),
            Content = _railListPanel,
        };
        Grid.SetRow(railScroll, 1);
        railGrid.Children.Add(railScroll);
        railBorder.Child = railGrid;
        Grid.SetColumn(railBorder, 0);
        root.Children.Add(railBorder);

        // Column 1: Middle History Stream
        var midBorder = new Border
        {
            BorderBrush = DFTheme.Brush("DFDividerBrush"),
            BorderThickness = new Thickness(0, 0, 1, 0),
        };
        _midBorder = midBorder;
        var midGrid = new Grid();
        midGrid.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        midGrid.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        midGrid.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        midGrid.RowDefinitions.Add(new RowDefinition { Height = new GridLength(1, GridUnitType.Star) });

        // Header: 历史记录 + sync dot + count pill + sync toggle
        var midHeader = new Grid { Padding = new Thickness(18, 12, 18, 10) };
        midHeader.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        midHeader.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });

        var midTitleStack = new StackPanel { Spacing = 3 };
        midTitleStack.Children.Add(new TextBlock
        {
            Text = "历史记录",
            FontSize = 15,
            FontWeight = FontWeights.SemiBold,
        });
        var syncRow = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 6, VerticalAlignment = VerticalAlignment.Center };
        syncRow.Children.Add(_syncDot);
        syncRow.Children.Add(_syncSubtitle);
        midTitleStack.Children.Add(syncRow);
        Grid.SetColumn(midTitleStack, 0);
        midHeader.Children.Add(midTitleStack);

        var midRight = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 6, VerticalAlignment = VerticalAlignment.Center };
        var countPill = new Border
        {
            CornerRadius = new CornerRadius(14),
            Padding = new Thickness(10, 4, 10, 4),
            BorderThickness = new Thickness(1),
            Background = DFTheme.Brush("DFControlPillBgBrush"),
            BorderBrush = DFTheme.Brush("DFBorderBrush"),
            Child = _countPillText,
        };
        _countPill = countPill;
        midRight.Children.Add(countPill);

        _syncToggleBtn.Style = DFTheme.Style("DFSecondaryButton");
        _syncToggleBtn.Padding = new Thickness(10, 4, 10, 4);
        _syncToggleBtn.MinHeight = 28;
        _syncToggleBtn.CornerRadius = new CornerRadius(14);
        _syncToggleBtn.FontSize = 11.5;
        _syncToggleBtn.Click += (_, _) =>
        {
            _shell.Engine.SetClipboardSync(!_state.ClipboardEnabled);
            _shell.ShowToast(_state.ClipboardEnabled ? "已暂停剪贴板跨设备同步" : "已开启剪贴板跨设备同步");
            _shell.RefreshNow();
        };
        midRight.Children.Add(_syncToggleBtn);
        Grid.SetColumn(midRight, 1);
        midHeader.Children.Add(midRight);
        Grid.SetRow(midHeader, 0);
        midGrid.Children.Add(midHeader);

        // Search box row (rounded macOS search field)
        var searchContainer = new Grid { Margin = new Thickness(18, 0, 18, 10) };
        _searchBox.Style = DFTheme.Style("DFSearchTextBox");
        _searchBox.PlaceholderText = "搜索剪贴板";
        _searchBox.TextChanged += (_, _) =>
        {
            _searchQuery = _searchBox.Text.Trim();
            RenderHistoryCards();
            RenderInspector();
        };
        searchContainer.Children.Add(_searchBox);

        var searchIconWrap = new Border
        {
            HorizontalAlignment = HorizontalAlignment.Left,
            VerticalAlignment = VerticalAlignment.Center,
            Margin = new Thickness(11, 0, 0, 0),
            IsHitTestVisible = false,
            Child = DFIcons.Make(DFIconKind.Search, 14),
        };
        _searchIconWrap = searchIconWrap;
        searchContainer.Children.Add(searchIconWrap);

        var shortcutHint = DFTheme.MakeKeycap("Ctrl F");
        shortcutHint.HorizontalAlignment = HorizontalAlignment.Right;
        shortcutHint.VerticalAlignment = VerticalAlignment.Center;
        shortcutHint.Margin = new Thickness(0, 0, 8, 0);
        shortcutHint.IsHitTestVisible = false;
        _searchShortcutKeycap = shortcutHint;
        searchContainer.Children.Add(shortcutHint);
        Grid.SetRow(searchContainer, 1);
        midGrid.Children.Add(searchContainer);

        // Filter chip + List/Grid toggle bar
        var toolbar = new Grid { Margin = new Thickness(18, 0, 18, 10) };
        toolbar.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        toolbar.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        Grid.SetColumn(_filterChipsHost, 0);
        toolbar.Children.Add(_filterChipsHost);

        var modeSwitchWrap = new Border
        {
            CornerRadius = new CornerRadius(9),
            Padding = new Thickness(3),
            BorderThickness = new Thickness(1),
            Background = DFTheme.Brush("DFGlassLegibleTrackBrush"),
            BorderBrush = DFTheme.Brush("DFBorderBrush"),
        };
        _modeSwitchWrap = modeSwitchWrap;
        var modeStack = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 2 };
        _listModeBtn.Style = DFTheme.Style("DFGhostIconButton");
        _listModeBtn.Width = 28;
        _listModeBtn.Height = 24;
        _listModeBtn.CornerRadius = new CornerRadius(6);
        _listModeBtn.Click += (_, _) => { _gridMode = false; RenderToolbar(); RenderHistoryCards(); };
        ToolTipService.SetToolTip(_listModeBtn, "列表视图");

        _gridModeBtn.Style = DFTheme.Style("DFGhostIconButton");
        _gridModeBtn.Width = 28;
        _gridModeBtn.Height = 24;
        _gridModeBtn.CornerRadius = new CornerRadius(6);
        _gridModeBtn.Click += (_, _) => { _gridMode = true; RenderToolbar(); RenderHistoryCards(); };
        ToolTipService.SetToolTip(_gridModeBtn, "卡片网格视图");

        modeStack.Children.Add(_listModeBtn);
        modeStack.Children.Add(_gridModeBtn);
        modeSwitchWrap.Child = modeStack;
        Grid.SetColumn(modeSwitchWrap, 1);
        toolbar.Children.Add(modeSwitchWrap);
        Grid.SetRow(toolbar, 2);
        midGrid.Children.Add(toolbar);

        // Cards ScrollViewer
        _cardsScroll.Padding = new Thickness(18, 2, 18, 18);
        _cardsScroll.Content = _cardsHost;
        Grid.SetRow(_cardsScroll, 3);
        midGrid.Children.Add(_cardsScroll);

        midBorder.Child = midGrid;
        Grid.SetColumn(midBorder, 1);
        root.Children.Add(midBorder);

        // Column 2: Right Preview Inspector
        BuildInspectorLayout();
        Grid.SetColumn(_inspectorRoot, 2);
        root.Children.Add(_inspectorRoot);

        Content = root;
    }

    private void BuildInspectorLayout()
    {
        // Empty state when nothing selected
        _inspectorEmpty.HorizontalAlignment = HorizontalAlignment.Center;
        _inspectorEmpty.VerticalAlignment = VerticalAlignment.Center;
        _inspectorEmpty.Spacing = 10;
        _emptyIconBox = new Border
        {
            Width = 48,
            Height = 48,
            CornerRadius = new CornerRadius(14),
            HorizontalAlignment = HorizontalAlignment.Center,
            Background = DFTheme.Brush("DFSubtleSurfaceBrush"),
            Child = DFIcons.Make(DFIconKind.Clipboard, 22),
        };
        _inspectorEmpty.Children.Add(_emptyIconBox);
        _inspectorEmpty.Children.Add(new TextBlock
        {
            Text = "选择一条剪贴板记录查看详情",
            FontSize = 13.5,
            FontWeight = FontWeights.Medium,
            HorizontalAlignment = HorizontalAlignment.Center,
        });
        _emptySubText = new TextBlock
        {
            Text = "复制文字、链接或图片后会自动出现在列表中",
            FontSize = 12,
            HorizontalAlignment = HorizontalAlignment.Center,
            Foreground = DFTheme.Brush("DFTertiaryTextBrush"),
        };
        _inspectorEmpty.Children.Add(_emptySubText);

        // Populated inspector layout
        _inspectorContent.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        _inspectorContent.RowDefinitions.Add(new RowDefinition { Height = new GridLength(1, GridUnitType.Star) });
        _inspectorContent.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });

        // Top metadata pills
        var topPills = new Grid { Padding = new Thickness(18, 14, 18, 10) };
        var leftPills = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 6, VerticalAlignment = VerticalAlignment.Center };
        _metaSourceWrap = WrapSubtlePill(_metaSourcePill);
        _metaSizeWrap = WrapSubtlePill(_metaSizePill);
        leftPills.Children.Add(_metaSourceWrap);
        leftPills.Children.Add(_metaSizeWrap);
        topPills.Children.Add(leftPills);

        _metaAvailPill.HorizontalAlignment = HorizontalAlignment.Right;
        _metaAvailPill.VerticalAlignment = VerticalAlignment.Center;
        topPills.Children.Add(_metaAvailPill);
        Grid.SetRow(topPills, 0);
        _inspectorContent.Children.Add(topPills);

        // Main white elevated preview card
        var card = new Border
        {
            Style = DFTheme.Style("DFCardBorder"),
            Background = DFTheme.Brush("DFCardBackgroundBrush"),
            BorderBrush = DFTheme.Brush("DFBorderBrush"),
            Margin = new Thickness(18, 2, 18, 14),
        };
        _previewCard = card;
        var cardGrid = new Grid();
        cardGrid.RowDefinitions.Add(new RowDefinition { Height = new GridLength(1, GridUnitType.Star) });
        cardGrid.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });

        // Content area inside card
        var contentHost = new Grid { Padding = new Thickness(16, 16, 16, 12) };

        var textStack = new StackPanel { Spacing = 10 };
        _previewBodyText.FontSize = 13.5;
        _previewBodyText.LineHeight = 21;
        _previewBodyText.TextWrapping = TextWrapping.Wrap;
        _previewBodyText.IsTextSelectionEnabled = true;
        textStack.Children.Add(_previewBodyText);

        _openLinkBtn.Style = DFTheme.Style("DFSecondaryButton");
        _openLinkBtn.HorizontalAlignment = HorizontalAlignment.Left;
        _openLinkBtn.Visibility = Visibility.Collapsed;
        _openLinkBtn.Click += (_, _) =>
        {
            var item = SelectedItem;
            if (item is null) return;
            var url = _shell.Engine.GetHistoryText(item.Id).Trim();
            if (Uri.TryCreate(url, UriKind.Absolute, out var uri) &&
                (uri.Scheme == Uri.UriSchemeHttp || uri.Scheme == Uri.UriSchemeHttps))
            {
                try { Process.Start(new ProcessStartInfo(uri.ToString()) { UseShellExecute = true }); }
                catch { }
            }
        };
        textStack.Children.Add(_openLinkBtn);
        _previewTextScroll.Content = textStack;
        contentHost.Children.Add(_previewTextScroll);

        _previewImage.Stretch = Stretch.Uniform;
        _previewImage.MaxHeight = 320;
        _previewImageFrame.CornerRadius = new CornerRadius(10);
        _previewImageFrame.VerticalAlignment = VerticalAlignment.Center;
        _previewImageFrame.HorizontalAlignment = HorizontalAlignment.Center;
        _previewImageFrame.Child = _previewImage;
        _previewImageFrame.Visibility = Visibility.Collapsed;
        _previewImageFrame.DoubleTapped += (_, _) =>
        {
            if (SelectedItem is not null) _shell.OpenQuickPreview(SelectedItem);
        };
        contentHost.Children.Add(_previewImageFrame);

        Grid.SetRow(contentHost, 0);
        cardGrid.Children.Add(contentHost);

        // Inset metadata table well (exact match to macOS screenshot!)
        var metaWell = new Border
        {
            Margin = new Thickness(14, 0, 14, 14),
            CornerRadius = new CornerRadius(10),
            Padding = new Thickness(14, 6, 14, 6),
            Background = DFTheme.Brush("DFSubtleSurfaceBrush"),
            Child = _metaTableStack,
        };
        _metaWell = metaWell;
        Grid.SetRow(metaWell, 1);
        cardGrid.Children.Add(metaWell);

        card.Child = cardGrid;
        Grid.SetRow(card, 1);
        _inspectorContent.Children.Add(card);

        // Bottom Action Bar
        var footer = new Border
        {
            BorderBrush = DFTheme.Brush("DFDividerBrush"),
            BorderThickness = new Thickness(0, 1, 0, 0),
            Padding = new Thickness(18, 10, 18, 12),
        };
        _footerBorder = footer;
        var footerGrid = new Grid();
        footerGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        footerGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        footerGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });

        _spacePreviewBtn.Style = DFTheme.Style("DFGhostIconButton");
        _spacePreviewBtn.Width = double.NaN;
        _spacePreviewBtn.Padding = new Thickness(8, 4, 8, 4);
        _spacePreviewBtn.Content = new TextBlock { Text = "Space 预览", FontSize = 12 };
        _spacePreviewBtn.Click += (_, _) =>
        {
            if (SelectedItem is not null) _shell.OpenQuickPreview(SelectedItem);
        };
        Grid.SetColumn(_spacePreviewBtn, 0);
        footerGrid.Children.Add(_spacePreviewBtn);

        var actions = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 6, VerticalAlignment = VerticalAlignment.Center };
        _favBtn.Style = DFTheme.Style("DFGhostIconButton");
        ToolTipService.SetToolTip(_favBtn, "收藏 / 取消收藏");
        _favBtn.Click += (_, _) =>
        {
            if (SelectedItem is null) return;
            _shell.Engine.ToggleFavorite(SelectedItem.Id);
            _shell.RefreshNow();
        };

        _eyeBtn.Style = DFTheme.Style("DFGhostIconButton");
        ToolTipService.SetToolTip(_eyeBtn, "大尺寸预览 (Space)");
        _eyeBtn.Click += (_, _) =>
        {
            if (SelectedItem is not null) _shell.OpenQuickPreview(SelectedItem);
        };

        _moreBtn.Style = DFTheme.Style("DFGhostIconButton");
        ToolTipService.SetToolTip(_moreBtn, "列表与删除");
        _moreBtn.Click += (_, _) => ShowItemMoreFlyout();

        _copyBtn.Style = DFTheme.Style("DFPrimaryCtaButton");
        _copyBtn.Padding = new Thickness(16, 7, 16, 7);
        _copyBtn.Click += (_, _) => CopySelectedItem();

        actions.Children.Add(_favBtn);
        actions.Children.Add(_eyeBtn);
        actions.Children.Add(_moreBtn);
        actions.Children.Add(_copyBtn);
        Grid.SetColumn(actions, 2);
        footerGrid.Children.Add(actions);

        footer.Child = footerGrid;
        Grid.SetRow(footer, 2);
        _inspectorContent.Children.Add(footer);

        _inspectorRoot.Children.Add(_inspectorEmpty);
        _inspectorRoot.Children.Add(_inspectorContent);
    }

    private Border WrapSubtlePill(TextBlock text) => new()
    {
        Background = DFTheme.Brush("DFSubtleSurfaceBrush"),
        CornerRadius = new CornerRadius(999),
        Padding = new Thickness(10, 4, 10, 4),
        Child = text,
    };

    private void RefreshAll()
    {
        UpdateSyncHeader();
        RenderRail();
        RenderToolbar();
        RenderHistoryCards();
        RenderInspector();
    }

    private void UpdateSyncHeader()
    {
        int onlineCount = _state.OnlinePeerCount > 0 ? _state.OnlinePeerCount : (_state.Connected ? 1 : 0);
        if (onlineCount > 0 && _state.ClipboardEnabled)
        {
            _syncDot.Fill = DFTheme.Brush("DFSuccessBrush");
            _syncSubtitle.Text = onlineCount > 1
                ? $"正在与 {onlineCount} 台设备实时同步"
                : $"正在与 {_state.DisplayPeerName} 实时同步";
            _syncSubtitle.Foreground = DFTheme.Brush("DFSecondaryTextBrush");
        }
        else if (!_state.ClipboardEnabled)
        {
            _syncDot.Fill = DFTheme.Brush("DFWarningBrush");
            _syncSubtitle.Text = "跨设备同步已暂停（仅本机记录）";
            _syncSubtitle.Foreground = DFTheme.Brush("DFSecondaryTextBrush");
        }
        else
        {
            _syncDot.Fill = DFTheme.Brush("DFTertiaryTextBrush");
            _syncSubtitle.Text = _state.Trusted
                ? $"{_state.DisplayPeerName} 离线 · 本机记录中"
                : "本机记录中 · 配对 Mac 后自动同步";
            _syncSubtitle.Foreground = DFTheme.Brush("DFSecondaryTextBrush");
        }

        _countPillText.Text = $"记录 {_history.Counts.Total:N0}";
        _countPillText.Foreground = DFTheme.Brush("DFPrimaryTextBrush");

        var togglePanel = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 5 };
        togglePanel.Children.Add(new Ellipse
        {
            Width = 6,
            Height = 6,
            Fill = _state.ClipboardEnabled ? DFTheme.Brush("DFSuccessBrush") : DFTheme.Brush("DFTertiaryTextBrush"),
            VerticalAlignment = VerticalAlignment.Center,
        });
        togglePanel.Children.Add(new TextBlock
        {
            Text = _state.ClipboardEnabled ? "同步开启" : "同步暂停",
            FontSize = 11.5,
            VerticalAlignment = VerticalAlignment.Center,
        });
        _syncToggleBtn.Content = togglePanel;
    }

    private void RenderRail()
    {
        _railListPanel.Children.Clear();
        var c = _history.Counts;

        _railListPanel.Children.Add(MakeRailRow("全部", DFIconKind.Inbox, c.Total,
            _kindFilter is null && !_favoritesOnly && _listFilterId is null,
            () => { _kindFilter = null; _favoritesOnly = false; _listFilterId = null; RefreshAll(); }));

        _railListPanel.Children.Add(MakeRailSection("类型"));
        _railListPanel.Children.Add(MakeRailRow("文字", DFIconKind.AlignLeft, c.Text,
            _kindFilter == "text",
            () => { _kindFilter = "text"; _favoritesOnly = false; _listFilterId = null; RefreshAll(); }));
        _railListPanel.Children.Add(MakeRailRow("图片", DFIconKind.Image, c.Image,
            _kindFilter == "image",
            () => { _kindFilter = "image"; _favoritesOnly = false; _listFilterId = null; RefreshAll(); }));
        _railListPanel.Children.Add(MakeRailRow("富文本", DFIconKind.FileText, c.Rich,
            _kindFilter == "rich",
            () => { _kindFilter = "rich"; _favoritesOnly = false; _listFilterId = null; RefreshAll(); }));
        _railListPanel.Children.Add(MakeRailRow("链接", DFIconKind.Link, c.Link,
            _kindFilter == "link",
            () => { _kindFilter = "link"; _favoritesOnly = false; _listFilterId = null; RefreshAll(); }));
        _railListPanel.Children.Add(MakeRailRow("收藏", DFIconKind.Star, c.Favorite,
            _favoritesOnly,
            () => { _kindFilter = null; _favoritesOnly = true; _listFilterId = null; RefreshAll(); }));

        _railListPanel.Children.Add(MakeRailSection("我的列表"));
        foreach (var list in _history.Lists)
        {
            var listCopy = list;
            var rowBtn = MakeRailRow(list.Name, DFIconKind.Folder, list.Count,
                _listFilterId == list.Id,
                () => { _kindFilter = null; _favoritesOnly = false; _listFilterId = listCopy.Id; RefreshAll(); });

            var ctx = new MenuFlyout();
            var delItem = new MenuFlyoutItem { Text = $"删除列表「{list.Name}」" };
            delItem.Click += (_, _) =>
            {
                if (_listFilterId == listCopy.Id) _listFilterId = null;
                _shell.Engine.DeleteList(listCopy.Id);
                _shell.ShowToast($"已删除列表「{listCopy.Name}」");
                _shell.RefreshNow();
            };
            ctx.Items.Add(delItem);
            rowBtn.ContextFlyout = ctx;
            _railListPanel.Children.Add(rowBtn);
        }

        // + 新建列表
        var addListBtn = new Button
        {
            Style = DFTheme.Style("DFNavItemButton"),
            Margin = new Thickness(0, 6, 0, 0),
        };
        var addPanel = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8, VerticalAlignment = VerticalAlignment.Center };
        addPanel.Children.Add(DFIcons.Make(DFIconKind.Plus, 14, DFTheme.Brush("DFAccentBrush")));
        addPanel.Children.Add(new TextBlock
        {
            Text = "新建列表",
            FontSize = 13,
            FontWeight = FontWeights.Medium,
            Foreground = DFTheme.Brush("DFAccentBrush"),
            VerticalAlignment = VerticalAlignment.Center,
        });
        addListBtn.Content = addPanel;
        addListBtn.Click += (_, _) => PromptCreateList();
        _railListPanel.Children.Add(addListBtn);
    }

    private TextBlock MakeRailSection(string text) => new()
    {
        Text = text,
        FontSize = 11.5,
        FontWeight = FontWeights.Medium,
        Foreground = DFTheme.Brush("DFTertiaryTextBrush"),
        Margin = new Thickness(10, 14, 8, 4),
    };

    private Button MakeRailRow(string label, DFIconKind icon, int count, bool active, Action onClick)
    {
        var btn = new Button
        {
            Style = DFTheme.Style("DFNavItemButton"),
            Height = 32,
            Background = active ? DFTheme.Brush("DFAccentSoftBrush") : new SolidColorBrush(Colors.Transparent),
            BorderBrush = new SolidColorBrush(Colors.Transparent),
        };

        var g = new Grid();
        g.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        g.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        g.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });

        var ic = DFIcons.Make(icon, 14, active ? DFTheme.Brush("DFAccentBrush") : DFTheme.Brush("DFSecondaryTextBrush"));
        if (ic is FrameworkElement fe) fe.Margin = new Thickness(0, 0, 9, 0);
        Grid.SetColumn(ic, 0);
        g.Children.Add(ic);

        var tb = new TextBlock
        {
            Text = label,
            FontSize = 13,
            FontWeight = active ? FontWeights.SemiBold : FontWeights.Normal,
            Foreground = active ? DFTheme.Brush("DFPrimaryTextBrush") : DFTheme.Brush("DFSecondaryTextBrush"),
            TextTrimming = TextTrimming.CharacterEllipsis,
            VerticalAlignment = VerticalAlignment.Center,
        };
        Grid.SetColumn(tb, 1);
        g.Children.Add(tb);

        if (count > 0)
        {
            var cnt = new TextBlock
            {
                Text = count.ToString("N0"),
                FontSize = 11.5,
                Foreground = active ? DFTheme.Brush("DFAccentBrush") : DFTheme.Brush("DFTertiaryTextBrush"),
                VerticalAlignment = VerticalAlignment.Center,
                Margin = new Thickness(6, 0, 0, 0),
            };
            Grid.SetColumn(cnt, 2);
            g.Children.Add(cnt);
        }

        btn.Content = g;
        btn.Click += (_, _) => onClick();
        return btn;
    }

    private void RenderToolbar()
    {
        _filterChipsHost.Children.Clear();

        string? chipLabel = null;
        DFIconKind chipIcon = DFIconKind.AlignLeft;
        if (_kindFilter is not null)
        {
            chipLabel = DFFormat.KindLabel(_kindFilter);
            chipIcon = DFFormat.KindIcon(_kindFilter);
        }
        else if (_favoritesOnly)
        {
            chipLabel = "收藏";
            chipIcon = DFIconKind.StarFilled;
        }
        else if (_listFilterId is not null)
        {
            chipLabel = _history.Lists.FirstOrDefault(l => l.Id == _listFilterId)?.Name ?? "列表";
            chipIcon = DFIconKind.Folder;
        }

        if (chipLabel is not null)
        {
            var chipBtn = new Button
            {
                Background = DFTheme.Brush("DFAccentSoftBrush"),
                BorderBrush = new SolidColorBrush(Colors.Transparent),
                BorderThickness = new Thickness(0),
                CornerRadius = new CornerRadius(14),
                Padding = new Thickness(10, 4, 8, 4),
                MinHeight = 26,
            };
            var chipRow = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 6, VerticalAlignment = VerticalAlignment.Center };
            chipRow.Children.Add(DFIcons.Make(chipIcon, 12.5, DFTheme.Brush("DFAccentBrush")));
            chipRow.Children.Add(new TextBlock
            {
                Text = chipLabel,
                FontSize = 12,
                FontWeight = FontWeights.Medium,
                Foreground = DFTheme.Brush("DFAccentBrush"),
                VerticalAlignment = VerticalAlignment.Center,
            });
            chipRow.Children.Add(DFIcons.Make(DFIconKind.X, 11.5, DFTheme.Brush("DFAccentBrush")));
            chipBtn.Content = chipRow;
            chipBtn.Click += (_, _) => { _kindFilter = null; _favoritesOnly = false; _listFilterId = null; RefreshAll(); };
            _filterChipsHost.Children.Add(chipBtn);
        }
        else
        {
            _filterChipsHost.Children.Add(new TextBlock
            {
                Text = "全部类型 · 按时间倒序",
                FontSize = 12,
                Foreground = DFTheme.Brush("DFTertiaryTextBrush"),
                VerticalAlignment = VerticalAlignment.Center,
            });
        }

        _listModeBtn.Background = !_gridMode ? DFTheme.Brush("DFCardBackgroundBrush") : new SolidColorBrush(Colors.Transparent);
        _gridModeBtn.Background = _gridMode ? DFTheme.Brush("DFCardBackgroundBrush") : new SolidColorBrush(Colors.Transparent);
        _listModeBtn.Content = DFIcons.Make(DFIconKind.List, 13.5, !_gridMode ? DFTheme.Brush("DFPrimaryTextBrush") : DFTheme.Brush("DFGlassLegibleTextBrush"));
        _gridModeBtn.Content = DFIcons.Make(DFIconKind.Grid, 13.5, _gridMode ? DFTheme.Brush("DFPrimaryTextBrush") : DFTheme.Brush("DFGlassLegibleTextBrush"));
    }

    private void ComputeFilteredItems()
    {
        IEnumerable<ClipboardItem> q = _history.Items;
        if (_kindFilter is not null) q = q.Where(i => i.Kind == _kindFilter);
        if (_favoritesOnly) q = q.Where(i => i.Favorite);
        if (_listFilterId is not null) q = q.Where(i => i.ListIds.Contains(_listFilterId));
        if (!string.IsNullOrWhiteSpace(_searchQuery))
        {
            var term = _searchQuery;
            q = q.Where(i =>
                i.Title.Contains(term, StringComparison.OrdinalIgnoreCase) ||
                i.Preview.Contains(term, StringComparison.OrdinalIgnoreCase) ||
                i.Source.Contains(term, StringComparison.OrdinalIgnoreCase) ||
                i.FormatLabel.Contains(term, StringComparison.OrdinalIgnoreCase));
        }
        _filteredItems = q.ToList();

        if (_filteredItems.Count == 0)
        {
            _selectedItemId = null;
        }
        else if (_selectedItemId is null || _filteredItems.All(i => i.Id != _selectedItemId))
        {
            _selectedItemId = _filteredItems[0].Id;
        }
    }

    private void RenderHistoryCards()
    {
        ComputeFilteredItems();
        _cardsHost.Children.Clear();
        _cardsHost.ColumnDefinitions.Clear();

        if (_filteredItems.Count == 0)
        {
            var empty = new StackPanel
            {
                HorizontalAlignment = HorizontalAlignment.Center,
                VerticalAlignment = VerticalAlignment.Center,
                Margin = new Thickness(0, 68, 0, 0),
                Spacing = 10,
            };
            empty.Children.Add(new Border
            {
                Width = 48,
                Height = 48,
                CornerRadius = new CornerRadius(14),
                Background = DFTheme.Brush("DFSubtleSurfaceBrush"),
                HorizontalAlignment = HorizontalAlignment.Center,
                Child = DFIcons.Make(DFIconKind.Clipboard, 22),
            });
            empty.Children.Add(new TextBlock
            {
                Text = _history.Items.Count == 0 ? "还没有剪贴板记录" : "没有找到匹配的记录",
                FontSize = 14,
                FontWeight = FontWeights.SemiBold,
                HorizontalAlignment = HorizontalAlignment.Center,
            });
            empty.Children.Add(new TextBlock
            {
                Text = _history.Items.Count == 0
                    ? "在 Windows 复制任意文字、链接或图片，都会自动出现在这里。"
                    : "尝试更换搜索关键词或清除左侧类型筛选。",
                FontSize = 12,
                Foreground = DFTheme.Brush("DFSecondaryTextBrush"),
                TextWrapping = TextWrapping.Wrap,
                TextAlignment = TextAlignment.Center,
                MaxWidth = 280,
            });
            _cardsHost.Children.Add(empty);
            return;
        }

        if (_gridMode)
        {
            // Two-column balanced masonry cards (exact macOS look!)
            _cardsHost.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
            _cardsHost.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(10) });
            _cardsHost.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });

            var colLeft = new StackPanel { Spacing = 10 };
            var colRight = new StackPanel { Spacing = 10 };
            int leftWeight = 0, rightWeight = 0;

            foreach (var item in _filteredItems.Take(120))
            {
                var card = BuildGridCard(item);
                int weight = item.Kind == "image" ? 5 : Math.Clamp(item.Preview.Length / 45 + 2, 2, 5);
                if (leftWeight <= rightWeight)
                {
                    colLeft.Children.Add(card);
                    leftWeight += weight;
                }
                else
                {
                    colRight.Children.Add(card);
                    rightWeight += weight;
                }
            }

            Grid.SetColumn(colLeft, 0);
            Grid.SetColumn(colRight, 2);
            _cardsHost.Children.Add(colLeft);
            _cardsHost.Children.Add(colRight);
        }
        else
        {
            var stack = new StackPanel { Spacing = 7 };
            foreach (var item in _filteredItems.Take(160))
            {
                stack.Children.Add(BuildListCard(item));
            }
            _cardsHost.Children.Add(stack);
        }
    }

    private Border BuildGridCard(ClipboardItem item)
    {
        bool selected = item.Id == _selectedItemId;
        var card = new Border
        {
            CornerRadius = new CornerRadius(12),
            Padding = new Thickness(13, 11, 13, 10),
            Background = selected ? DFTheme.Brush("DFCardBackgroundBrush") : DFTheme.Brush("DFCardBackgroundBrush"),
            BorderBrush = selected ? DFTheme.Brush("DFAccentBrush") : DFTheme.Brush("DFBorderBrush"),
            BorderThickness = new Thickness(selected ? 1.6 : 1),
        };

        var outer = new Grid();
        if (selected)
        {
            outer.Children.Add(new Border
            {
                Background = DFTheme.Brush("DFSelectionWashBrush"),
                CornerRadius = new CornerRadius(10),
                Margin = new Thickness(-13, -11, -13, -10),
                IsHitTestVisible = false,
            });
        }

        var stack = new StackPanel { Spacing = 8 };

        if (item.Kind == "image" && !string.IsNullOrWhiteSpace(item.ImagePath) && File.Exists(item.ImagePath))
        {
            var img = new Image
            {
                Stretch = Stretch.Uniform,
                MaxHeight = 132,
                HorizontalAlignment = HorizontalAlignment.Center,
                VerticalAlignment = VerticalAlignment.Center,
            };
            var bmp = new BitmapImage { DecodePixelWidth = 320 };
            bmp.UriSource = new Uri(item.ImagePath);
            img.Source = bmp;
            stack.Children.Add(new Border
            {
                Height = 132,
                CornerRadius = new CornerRadius(8),
                Padding = new Thickness(6),
                Background = DFTheme.Brush("DFSubtleSurfaceBrush"),
                BorderBrush = DFTheme.Brush("DFDividerBrush"),
                BorderThickness = new Thickness(1),
                Child = img,
            });
        }
        else
        {
            stack.Children.Add(new TextBlock
            {
                Text = string.IsNullOrWhiteSpace(item.Preview) ? item.Title : item.Preview,
                FontSize = 12.8,
                LineHeight = 19,
                MaxLines = 4,
                TextWrapping = TextWrapping.Wrap,
                TextTrimming = TextTrimming.CharacterEllipsis,
                Foreground = DFTheme.Brush("DFPrimaryTextBrush"),
            });
        }

        // Card footer row: kind icon + relative time + favorite/remote badge
        var foot = new Grid();
        var leftMeta = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 5, VerticalAlignment = VerticalAlignment.Center };
        leftMeta.Children.Add(DFIcons.Make(DFFormat.KindIcon(item.Kind), 11.5, DFTheme.Brush("DFAccentBrush")));
        leftMeta.Children.Add(new TextBlock
        {
            Text = DFFormat.RelativeTime(item.CreatedAtMs),
            FontSize = 11,
            Foreground = DFTheme.Brush("DFTertiaryTextBrush"),
            VerticalAlignment = VerticalAlignment.Center,
        });
        foot.Children.Add(leftMeta);

        var rightMeta = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 5, HorizontalAlignment = HorizontalAlignment.Right, VerticalAlignment = VerticalAlignment.Center };
        if (item.IsRemote)
        {
            rightMeta.Children.Add(new Border
            {
                Background = DFTheme.Brush("DFAccentSoftBrush"),
                CornerRadius = new CornerRadius(4),
                Padding = new Thickness(5, 1, 5, 1),
                Child = new TextBlock
                {
                    Text = item.Source,
                    FontSize = 10,
                    Foreground = DFTheme.Brush("DFAccentBrush"),
                },
            });
        }
        if (item.Favorite)
        {
            rightMeta.Children.Add(DFIcons.Make(DFIconKind.StarFilled, 11.5, DFTheme.Brush("DFStarGoldBrush")));
        }
        foot.Children.Add(rightMeta);
        stack.Children.Add(foot);

        outer.Children.Add(stack);
        card.Child = outer;
        AttachCardInteractions(card, item);
        return card;
    }

    private Border BuildListCard(ClipboardItem item)
    {
        bool selected = item.Id == _selectedItemId;
        var card = new Border
        {
            CornerRadius = new CornerRadius(10),
            Padding = new Thickness(12, 9, 12, 9),
            Background = selected ? DFTheme.Brush("DFSelectionWashBrush") : DFTheme.Brush("DFCardBackgroundBrush"),
            BorderBrush = selected ? DFTheme.Brush("DFAccentBrush") : DFTheme.Brush("DFBorderBrush"),
            BorderThickness = new Thickness(selected ? 1.5 : 1),
        };

        var g = new Grid();
        g.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        g.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        g.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });

        var badge = new Border
        {
            Width = 32,
            Height = 32,
            CornerRadius = new CornerRadius(8),
            Background = DFTheme.Brush("DFSubtleSurfaceBrush"),
            Margin = new Thickness(0, 0, 10, 0),
            Child = DFIcons.Make(DFFormat.KindIcon(item.Kind), 14, DFTheme.Brush("DFAccentBrush")),
        };
        Grid.SetColumn(badge, 0);
        g.Children.Add(badge);

        var textCol = new StackPanel { Spacing = 2, VerticalAlignment = VerticalAlignment.Center };
        textCol.Children.Add(new TextBlock
        {
            Text = string.IsNullOrWhiteSpace(item.Title) ? item.FormatLabel : item.Title,
            FontSize = 13,
            FontWeight = FontWeights.Medium,
            MaxLines = 1,
            TextTrimming = TextTrimming.CharacterEllipsis,
            Foreground = DFTheme.Brush("DFPrimaryTextBrush"),
        });
        textCol.Children.Add(new TextBlock
        {
            Text = $"{(item.IsRemote ? item.Source : "本机")} · {DFFormat.Bytes(item.ByteCount)}",
            FontSize = 11,
            Foreground = DFTheme.Brush("DFTertiaryTextBrush"),
        });
        Grid.SetColumn(textCol, 1);
        g.Children.Add(textCol);

        var rightCol = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 6, VerticalAlignment = VerticalAlignment.Center, Margin = new Thickness(8, 0, 0, 0) };
        if (item.Favorite) rightCol.Children.Add(DFIcons.Make(DFIconKind.StarFilled, 12, DFTheme.Brush("DFStarGoldBrush")));
        rightCol.Children.Add(new TextBlock
        {
            Text = DFFormat.RelativeTime(item.CreatedAtMs),
            FontSize = 11.5,
            Foreground = DFTheme.Brush("DFTertiaryTextBrush"),
        });
        Grid.SetColumn(rightCol, 2);
        g.Children.Add(rightCol);

        card.Child = g;
        AttachCardInteractions(card, item);
        return card;
    }

    private void AttachCardInteractions(Border card, ClipboardItem item)
    {
        var itemCopy = item;
        card.PointerPressed += (_, _) =>
        {
            if (_selectedItemId != itemCopy.Id)
            {
                _selectedItemId = itemCopy.Id;
                RenderHistoryCards();
                RenderInspector();
            }
        };
        card.DoubleTapped += (_, _) =>
        {
            _selectedItemId = itemCopy.Id;
            CopySelectedItem();
        };
        card.RightTapped += (_, e) =>
        {
            if (_selectedItemId != itemCopy.Id)
            {
                _selectedItemId = itemCopy.Id;
                RenderHistoryCards();
                RenderInspector();
            }
            var flyout = BuildItemContextFlyout(itemCopy);
            flyout.ShowAt(card, e.GetPosition(card));
            e.Handled = true;
        };
    }

    private void RenderInspector()
    {
        var item = SelectedItem;
        if (item is null)
        {
            _inspectorEmpty.Visibility = Visibility.Visible;
            _inspectorContent.Visibility = Visibility.Collapsed;
            return;
        }

        _inspectorEmpty.Visibility = Visibility.Collapsed;
        _inspectorContent.Visibility = Visibility.Visible;

        _metaSourcePill.Text = item.IsRemote ? $"来自 {item.Source}" : "本机历史";
        _metaSourcePill.Foreground = DFTheme.Brush("DFSecondaryTextBrush");
        _metaSizePill.Text = DFFormat.Bytes(item.ByteCount);
        _metaSizePill.Foreground = DFTheme.Brush("DFSecondaryTextBrush");

        var avail = DFTheme.MakeStatusPill("本机可用", "DFSuccessBrush", "DFSuccessSoftBrush", "DFSuccessBrush");
        _metaAvailPill.Child = avail;

        if (item.Kind == "image" && !string.IsNullOrWhiteSpace(item.ImagePath) && File.Exists(item.ImagePath))
        {
            _previewTextScroll.Visibility = Visibility.Collapsed;
            _previewImageFrame.Visibility = Visibility.Visible;
            var bmp = new BitmapImage();
            bmp.UriSource = new Uri(item.ImagePath);
            _previewImage.Source = bmp;
        }
        else
        {
            _previewImageFrame.Visibility = Visibility.Collapsed;
            _previewImage.Source = null;
            _previewTextScroll.Visibility = Visibility.Visible;
            var full = _shell.Engine.GetHistoryText(item.Id);
            _previewBodyText.Text = string.IsNullOrEmpty(full) ? item.Preview : full;
            _previewBodyText.Foreground = DFTheme.Brush("DFPrimaryTextBrush");

            if (item.Kind == "link")
            {
                var lp = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 6 };
                lp.Children.Add(DFIcons.Make(DFIconKind.ExternalLink, 13, DFTheme.Brush("DFAccentBrush")));
                lp.Children.Add(new TextBlock { Text = "在浏览器打开链接", FontSize = 12, Foreground = DFTheme.Brush("DFAccentBrush") });
                _openLinkBtn.Content = lp;
                _openLinkBtn.Visibility = Visibility.Visible;
            }
            else
            {
                _openLinkBtn.Visibility = Visibility.Collapsed;
            }
        }

        // Metadata table
        _metaTableStack.Children.Clear();
        AddMetaRow("类型", DFFormat.KindLabel(item.Kind), first: true);
        AddMetaRow("大小", item.Kind == "image" && item.ImageWidth > 0
            ? $"{item.ImageWidth} × {item.ImageHeight} · {DFFormat.Bytes(item.ByteCount)}"
            : DFFormat.Bytes(item.ByteCount));
        AddMetaRow("添加时间", DFFormat.FullTime(item.CreatedAtMs));
        AddMetaRow("格式", item.FormatLabel);
        AddMetaRow("来源", item.IsRemote ? item.Source : _state.LocalDeviceName);

        // Footer icons & Copy CTA
        _favBtn.Content = DFIcons.Make(
            item.Favorite ? DFIconKind.StarFilled : DFIconKind.Star,
            15,
            item.Favorite ? DFTheme.Brush("DFStarGoldBrush") : DFTheme.Brush("DFSecondaryTextBrush"));
        _eyeBtn.Content = DFIcons.Make(DFIconKind.Eye, 15, DFTheme.Brush("DFSecondaryTextBrush"));
        _moreBtn.Content = DFIcons.Make(DFIconKind.MoreHorizontal, 15, DFTheme.Brush("DFSecondaryTextBrush"));

        var copyPanel = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 7, VerticalAlignment = VerticalAlignment.Center };
        copyPanel.Children.Add(DFIcons.Make(DFIconKind.Copy, 13.5, DFTheme.Brush("DFPrimaryCtaFgBrush")));
        copyPanel.Children.Add(new TextBlock { Text = "复制", FontSize = 13, FontWeight = FontWeights.SemiBold, VerticalAlignment = VerticalAlignment.Center });
        copyPanel.Children.Add(new TextBlock { Text = "Ctrl+C", FontSize = 11, Opacity = 0.72, VerticalAlignment = VerticalAlignment.Center, Margin = new Thickness(2, 1, 0, 0) });
        _copyBtn.Content = copyPanel;
    }

    private void AddMetaRow(string label, string value, bool first = false)
    {
        if (!first)
        {
            _metaTableStack.Children.Add(new Border
            {
                Height = 1,
                Background = DFTheme.Brush("DFDividerBrush"),
            });
        }
        var row = new Grid { Padding = new Thickness(0, 7, 0, 7) };
        row.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(82) });
        row.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });

        var k = new TextBlock
        {
            Text = label,
            FontSize = 12,
            Foreground = DFTheme.Brush("DFSecondaryTextBrush"),
            VerticalAlignment = VerticalAlignment.Center,
        };
        var v = new TextBlock
        {
            Text = value,
            FontSize = 12,
            FontWeight = FontWeights.Medium,
            Foreground = DFTheme.Brush("DFPrimaryTextBrush"),
            HorizontalAlignment = HorizontalAlignment.Right,
            TextAlignment = TextAlignment.Right,
            TextWrapping = TextWrapping.Wrap,
            VerticalAlignment = VerticalAlignment.Center,
        };
        Grid.SetColumn(k, 0);
        Grid.SetColumn(v, 1);
        row.Children.Add(k);
        row.Children.Add(v);
        _metaTableStack.Children.Add(row);
    }

    private void CopySelectedItem()
    {
        var item = SelectedItem;
        if (item is null) return;
        _shell.Engine.CopyHistoryItem(item.Id);
        _shell.ShowToast("已复制到本机剪贴板");
    }

    private MenuFlyoutSubItem BuildAddToListSubMenu(ClipboardItem item)
    {
        var itemCopy = item;
        var sub = new MenuFlyoutSubItem { Text = "添加到列表" };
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
                _shell.Engine.ToggleItemList(itemCopy.Id, listCopy.Id);
                _shell.RefreshNow();
            };
            sub.Items.Add(toggle);
        }
        if (_history.Lists.Count > 0)
        {
            sub.Items.Add(new MenuFlyoutSeparator());
        }
        var createNew = new MenuFlyoutItem { Text = "新建列表…" };
        createNew.Click += (_, _) => PromptCreateList(itemCopy);
        sub.Items.Add(createNew);
        return sub;
    }

    private MenuFlyout BuildItemContextFlyout(ClipboardItem item)
    {
        var itemCopy = item;
        var flyout = new MenuFlyout();

        var copyItem = new MenuFlyoutItem { Text = "复制" };
        copyItem.Click += (_, _) =>
        {
            _shell.Engine.CopyHistoryItem(itemCopy.Id);
            _shell.ShowToast("已复制到本机剪贴板");
        };
        flyout.Items.Add(copyItem);

        var favItem = new MenuFlyoutItem { Text = itemCopy.Favorite ? "取消收藏" : "收藏" };
        favItem.Click += (_, _) =>
        {
            _shell.Engine.ToggleFavorite(itemCopy.Id);
            _shell.RefreshNow();
        };
        flyout.Items.Add(favItem);

        flyout.Items.Add(new MenuFlyoutSeparator());
        flyout.Items.Add(BuildAddToListSubMenu(itemCopy));
        flyout.Items.Add(new MenuFlyoutSeparator());

        var del = new MenuFlyoutItem { Text = "删除这条记录" };
        del.Click += (_, _) =>
        {
            _shell.Engine.DeleteHistoryItem(itemCopy.Id);
            _shell.ShowToast("已删除剪贴板记录");
            _shell.RefreshNow();
        };
        flyout.Items.Add(del);
        return flyout;
    }

    private void ShowItemMoreFlyout()
    {
        var item = SelectedItem;
        if (item is null) return;
        var flyout = new MenuFlyout();
        flyout.Items.Add(BuildAddToListSubMenu(item));
        flyout.Items.Add(new MenuFlyoutSeparator());

        var del = new MenuFlyoutItem { Text = "删除这条记录" };
        del.Click += (_, _) =>
        {
            _shell.Engine.DeleteHistoryItem(item.Id);
            _shell.ShowToast("已删除剪贴板记录");
            _shell.RefreshNow();
        };
        flyout.Items.Add(del);
        flyout.ShowAt(_moreBtn);
    }

    private async void PromptCreateList(ClipboardItem? addingItem = null)
    {
        var box = new TextBox { PlaceholderText = "例如：常用命令、工作资料", Width = 320 };
        var dialog = new ContentDialog
        {
            XamlRoot = XamlRoot,
            Title = addingItem is not null ? "新建列表并添加" : "新建剪贴板列表",
            Content = box,
            PrimaryButtonText = addingItem is not null ? "创建并添加" : "创建",
            CloseButtonText = "取消",
            DefaultButton = ContentDialogButton.Primary,
            RequestedTheme = DFTheme.IsDark ? ElementTheme.Dark : ElementTheme.Light,
        };
        dialog.PrimaryButtonClick += (_, args) =>
        {
            var name = box.Text.Trim();
            if (string.IsNullOrWhiteSpace(name))
            {
                args.Cancel = true;
                return;
            }
            if (addingItem is not null)
            {
                _shell.Engine.CreateListWithItem(name, addingItem.Id);
                _shell.ShowToast($"已创建列表「{name}」并加入当前记录");
            }
            else
            {
                _shell.Engine.CreateList(name);
                _shell.ShowToast($"已创建列表「{name}」");
            }
            _shell.RefreshNow();
        };
        await dialog.ShowAsync();
    }
}
