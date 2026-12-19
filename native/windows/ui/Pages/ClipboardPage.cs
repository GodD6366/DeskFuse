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
using Windows.UI;
using Windows.ApplicationModel.DataTransfer;
using Windows.System;

namespace DeskFuse.Windows;

public sealed class ClipboardPage : UserControl, IRefreshablePage
{
    private readonly IAppShell _shell;
    private readonly HistoryCardOrder _cardOrder;
    private static Brush? _selectedCardBrush;
    private static bool _selectedCardBrushForDark;

    // Filter & presentation state
    private string? _kindFilter;       // null = all, or "text" / "image" / "rich" / "link"
    private bool _favoritesOnly;
    private string? _listFilterId;
    private string _searchQuery = "";
    private bool _imageGrid = true;
    private bool _textGrid = true;
    private bool GridMode => _kindFilter == "image" ? _imageGrid : _textGrid;
    private double CardSpacing => GridMode ? 10 : 7;
    private readonly ColumnDefinition _railColumn = new() { Width = new GridLength(196) };
    private readonly ColumnDefinition _historyColumn = new() { Width = new GridLength(330) };
    private readonly Flyout _groupsFlyout = new();
    private readonly Button _groupsButton = new() { Visibility = Visibility.Collapsed };
    private readonly Button _historyActions = new();
    private const int PageSize = 80;
    private int _renderLimit = PageSize;
    private readonly Dictionary<string, Border> _visibleCards = new();
    private List<ClipboardItem>[] _masonry = Array.Empty<List<ClipboardItem>>();
    private string? _selectedItemId;
    private bool _selectionMode;
    private readonly OrderedHistorySelection _selectedIds = new();
    private bool _deleteDialogOpen;

    private EngineState _state = new();
    private ClipboardHistoryData _history = new();
    private List<ClipboardItem> _filteredItems = new();
    private readonly DispatcherTimer _searchDebounceTimer = new() { Interval = TimeSpan.FromMilliseconds(140) };
    private readonly Dictionary<string, BitmapImage> _thumbnailCache = new(StringComparer.OrdinalIgnoreCase);

    // Rail UI
    private readonly StackPanel _railListPanel = new() { Spacing = 2 };

    // Middle column UI
    private readonly Ellipse _syncDot = new() { Width = 7, Height = 7, VerticalAlignment = VerticalAlignment.Center };
    private readonly TextBlock _syncSubtitle = new() { FontSize = 11, TextTrimming = TextTrimming.CharacterEllipsis };
    private readonly TextBlock _countPillText = new() { FontSize = 12, FontWeight = FontWeights.Medium };
    private readonly Button _syncToggleBtn = new();
    private readonly Button _downloadClipboard = new() { Visibility = Visibility.Collapsed };
    private readonly TextBox _searchBox = new();
    private readonly Grid _filterChipsHost = new() { VerticalAlignment = VerticalAlignment.Center, Margin = new Thickness(0, 0, 6, 0) };
    private readonly Button _selectModeBtn = new();
    private readonly Button _listModeBtn = new();
    private readonly Button _gridModeBtn = new();
    private readonly Grid _cardsHost = new();
    private readonly ScrollViewer _cardsScroll = new() { VerticalScrollBarVisibility = ScrollBarVisibility.Auto };
    private readonly Border _batchBar = new() { Visibility = Visibility.Collapsed };
    private readonly TextBlock _batchCountText = new() { FontSize = 12.5, FontWeight = FontWeights.SemiBold, VerticalAlignment = VerticalAlignment.Center };
    private readonly TextBlock _batchProtectedHint = new() { FontSize = 11.5, VerticalAlignment = VerticalAlignment.Center };
    private readonly Button _batchSelectAllBtn = new();
    private readonly Button _batchDeleteBtn = new();
    private readonly Button _batchCopyBtn = new();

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
    private readonly Expander _recognized = new() { HorizontalAlignment = HorizontalAlignment.Stretch, Visibility = Visibility.Collapsed };
    private readonly TextBlock _recognizedText = new() { TextWrapping = TextWrapping.Wrap, IsTextSelectionEnabled = true, FontSize = 13 };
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
    public bool IsSelectionMode => _selectionMode;

    public void ExitSelectionMode()
    {
        if (!_selectionMode && _selectedIds.Count == 0) return;
        _selectionMode = false;
        _selectedIds.Clear();
        RenderToolbar();
        RenderHistoryCards();
        UpdateBatchBar();
    }

    public void SelectAllVisible()
    {
        if (_filteredItems.Count == 0) return;
        _selectionMode = true;
        foreach (var item in _filteredItems)
        {
            _selectedIds.Add(item.Id);
        }
        RenderToolbar();
        RenderHistoryCards();
        UpdateBatchBar();
    }

    public void HandleDeleteShortcut()
    {
        if (_selectionMode)
        {
            var targets = _filteredItems.Where(i => _selectedIds.Contains(i.Id)).ToList();
            if (targets.Count > 0) RequestDeleteItems(targets);
            return;
        }
        if (SelectedItem is not null)
        {
            RequestDeleteItems(new[] { SelectedItem });
        }
    }

    internal ClipboardPage(IAppShell shell, HistoryCardOrder cardOrder)
    {
        _cardOrder = cardOrder;
        _shell = shell;
        _searchDebounceTimer.Tick += (_, _) =>
        {
            _searchDebounceTimer.Stop();
            ApplySearchFilterNow();
        };
        BuildLayout();
        ApplyStaticBrushes();
        Loaded += (_, _) => { if (Visibility == Visibility.Visible) FocusSearch(); };
        RegisterPropertyChangedCallback(VisibilityProperty, (_, _) =>
        {
            if (Visibility == Visibility.Visible)
                DispatcherQueue.TryEnqueue(() => { if (IsLoaded && Visibility == Visibility.Visible) FocusSearch(); });
            else _groupsFlyout.Hide();
        });
    }

    private void ApplySearchFilterNow()
    {
        var next = _searchBox.Text.Trim();
        if (next == _searchQuery) return;
        _searchQuery = next;
        ResetSelectionOnFilterChange();
        RenderToolbar();
        RenderHistoryCards();
        UpdateBatchBar();
        RenderInspector();
    }

    private BitmapImage GetOrCreateThumbnail(string imagePath)
    {
        if (_thumbnailCache.TryGetValue(imagePath, out var cached)) return cached;
        if (_thumbnailCache.Count >= 256) _thumbnailCache.Clear();
        var bmp = new BitmapImage { DecodePixelWidth = 320 };
        bmp.UriSource = new Uri(imagePath);
        _thumbnailCache[imagePath] = bmp;
        return bmp;
    }

    internal void RefreshOcrSearch()
    {
        if (!string.IsNullOrWhiteSpace(_searchQuery)) RefreshAll();
        else UpdateRecognizedText(SelectedItem);
    }

    public void FocusSearch() => _searchBox.Focus(FocusState.Programmatic);

    public void UpdateState(EngineState state, ClipboardHistoryData history)
    {
        var historyChanged = !ReferenceEquals(_history, history);
        var syncChanged = (_state.ClipboardEnabled, _state.Trusted, _state.Connected, _state.OnlinePeerCount, _state.DisplayPeerName) !=
            (state.ClipboardEnabled, state.Trusted, state.Connected, state.OnlinePeerCount, state.DisplayPeerName);
        syncChanged |= ClipboardPanelFormatting.SyncPeerCount(_state) != ClipboardPanelFormatting.SyncPeerCount(state);
        if (_state.PendingClipboardId != state.PendingClipboardId)
        {
            _downloadClipboard.Visibility = state.PendingClipboardId == 0 ? Visibility.Collapsed : Visibility.Visible;
            _downloadClipboard.Content = new TextBlock
            {
                Text = $"下载并复制 · {state.PendingClipboardLabel}",
                TextTrimming = TextTrimming.CharacterEllipsis,
            };
        }
        _state = state;
        _history = history;
        if (historyChanged && _listFilterId != null && !_history.Lists.Any(list => list.Id == _listFilterId))
        {
            _listFilterId = null;
            ResetSelectionOnFilterChange();
        }
        if (historyChanged) RefreshAll();
        else if (syncChanged) UpdateSyncHeader();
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
        _groupsButton.Content = DFIcons.Make(DFIconKind.Folder, 14);
        _historyActions.Content = DFIcons.Make(DFIconKind.MoreHorizontal, 15);
        _batchBar.Background = DFTheme.Brush("DFCardBackgroundBrush");
        _batchBar.BorderBrush = DFTheme.Brush("DFBorderBrush");
        _batchCountText.Foreground = DFTheme.Brush("DFPrimaryTextBrush");
        _batchProtectedHint.Foreground = DFTheme.Brush("DFSecondaryTextBrush");
    }

    private void AdaptColumns(double width)
    {
        if (width <= 0) return;
        var compact = width < 860;
        if (!compact && _groupsButton.Visibility == Visibility.Visible) _groupsFlyout.Hide();
        _railColumn.Width = new GridLength(compact ? 0 : 196);
        _railBorder!.Visibility = compact ? Visibility.Collapsed : Visibility.Visible;
        _groupsButton.Visibility = compact ? Visibility.Visible : Visibility.Collapsed;
        var historyWidth = GridMode ? Math.Clamp(width * .46, 320, 440) : Math.Clamp(width * .42, 290, 330);
        _historyColumn.Width = new GridLength(Math.Min(historyWidth, Math.Max(290, width - _railColumn.Width.Value - 288)));
    }

    private void SetPresentation(bool grid)
    {
        if (GridMode == grid) return;
        if (_kindFilter == "image") _imageGrid = grid;
        else _textGrid = grid;
        RenderToolbar();
        RenderHistoryCards();
        RevealSelection();
    }

    private void BuildLayout()
    {
        var root = new Grid();
        root.ColumnDefinitions.Add(_railColumn);
        root.ColumnDefinitions.Add(_historyColumn);
        root.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        root.SizeChanged += (_, e) => AdaptColumns(e.NewSize.Width);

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
        var midHeader = new Grid { Padding = new Thickness(14, 14, 14, 10) };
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
        _syncToggleBtn.Style = DFTheme.Style("DFGhostIconButton");
        _syncToggleBtn.Width = double.NaN;
        _syncToggleBtn.Height = 24;
        _syncToggleBtn.Padding = new Thickness(0);
        _syncToggleBtn.HorizontalAlignment = HorizontalAlignment.Left;
        syncRow.Children.Add(new TextBlock { Text = "⌄", FontSize = 12, VerticalAlignment = VerticalAlignment.Center });
        _syncToggleBtn.Content = syncRow;
        _syncToggleBtn.Click += (_, _) =>
        {
            var menu = new MenuFlyout();
            var toggle = new MenuFlyoutItem { Text = _state.ClipboardEnabled ? "暂停跨设备同步" : "开启跨设备同步" };
            toggle.Click += (_, _) =>
            {
                _shell.Engine.SetClipboardSync(!_state.ClipboardEnabled);
                _shell.ShowToast(_state.ClipboardEnabled ? "已暂停剪贴板跨设备同步" : "已开启剪贴板跨设备同步");
                _shell.RefreshNow();
            };
            menu.Items.Add(toggle);
            menu.ShowAt(_syncToggleBtn);
        };
        midTitleStack.Children.Add(_syncToggleBtn);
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

        _groupsButton.Style = DFTheme.Style("DFCircleIconButton");
        ToolTipService.SetToolTip(_groupsButton, "分组与列表");
        var groups = new StackPanel { Spacing = 2 };
        _groupsFlyout.Content = new ScrollViewer
        {
            Width = 196, MaxHeight = 420, VerticalScrollBarVisibility = ScrollBarVisibility.Auto, Content = groups,
        };
        _groupsFlyout.Opening += (_, _) => RenderRail(groups);
        _groupsButton.Flyout = _groupsFlyout;
        midRight.Children.Add(_groupsButton);
        _historyActions.Style = DFTheme.Style("DFCircleIconButton");
        ToolTipService.SetToolTip(_historyActions, "历史操作");
        _historyActions.Click += (_, _) => ShowHistoryActions();
        midRight.Children.Add(_historyActions);
        Grid.SetColumn(midRight, 1);
        midHeader.Children.Add(midRight);
        var headerStack = new StackPanel();
        headerStack.Children.Add(midHeader);
        _downloadClipboard.Style = DFTheme.Style("DFSecondaryButton");
        _downloadClipboard.HorizontalAlignment = HorizontalAlignment.Stretch;
        _downloadClipboard.Margin = new Thickness(14, 0, 14, 10);
        _downloadClipboard.Click += (_, _) => _shell.Engine.DownloadClipboard(_state.PendingClipboardId);
        headerStack.Children.Add(_downloadClipboard);
        midGrid.Children.Add(headerStack);

        // Search box row (rounded macOS search field)
        var searchContainer = new Grid { Margin = new Thickness(14, 0, 14, 10) };
        _searchBox.Style = DFTheme.Style("DFSearchTextBox");
        _searchBox.PlaceholderText = "搜索剪贴板";
        _searchBox.PreviewKeyDown += HistoryKeyDown;
        _searchBox.TextChanged += (_, _) =>
        {
            if (_searchShortcutKeycap != null)
                _searchShortcutKeycap.Visibility = _searchBox.Text.Length == 0 ? Visibility.Visible : Visibility.Collapsed;
            var next = _searchBox.Text.Trim();
            if (next == _searchQuery) return;
            if (string.IsNullOrEmpty(next))
            {
                _searchDebounceTimer.Stop();
                ApplySearchFilterNow();
                return;
            }
            _searchDebounceTimer.Stop();
            _searchDebounceTimer.Start();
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
        var toolbar = new Grid { Margin = new Thickness(14, 0, 14, 10) };
        toolbar.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        toolbar.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        Grid.SetColumn(_filterChipsHost, 0);
        toolbar.Children.Add(_filterChipsHost);

        var modeSwitchWrap = new Border
        {
            CornerRadius = new CornerRadius(17),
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
        _listModeBtn.CornerRadius = new CornerRadius(13);
        _listModeBtn.Click += (_, _) => SetPresentation(false);
        ToolTipService.SetToolTip(_listModeBtn, "列表视图");

        _gridModeBtn.Style = DFTheme.Style("DFGhostIconButton");
        _gridModeBtn.Width = 28;
        _gridModeBtn.Height = 24;
        _gridModeBtn.CornerRadius = new CornerRadius(13);
        _gridModeBtn.Click += (_, _) => SetPresentation(true);
        ToolTipService.SetToolTip(_gridModeBtn, "两列瀑布流");

        modeStack.Children.Add(_listModeBtn);
        modeStack.Children.Add(_gridModeBtn);
        modeSwitchWrap.Child = modeStack;

        _selectModeBtn.Style = DFTheme.Style("DFSecondaryButton");
        _selectModeBtn.Padding = new Thickness(10, 4, 10, 4);
        _selectModeBtn.MinHeight = 28;
        _selectModeBtn.CornerRadius = new CornerRadius(9);
        _selectModeBtn.FontSize = 12;
        _selectModeBtn.Click += (_, _) =>
        {
            if (_selectionMode)
            {
                ExitSelectionMode();
            }
            else
            {
                _selectionMode = true;
                _selectedIds.Clear();
                RenderToolbar();
                RenderHistoryCards();
                UpdateBatchBar();
            }
        };

        var toolbarRight = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 6, VerticalAlignment = VerticalAlignment.Center };
        toolbarRight.Children.Add(_selectModeBtn);
        toolbarRight.Children.Add(modeSwitchWrap);
        Grid.SetColumn(toolbarRight, 1);
        toolbar.Children.Add(toolbarRight);
        Grid.SetRow(toolbar, 2);
        midGrid.Children.Add(toolbar);

        // Cards ScrollViewer + floating batch action bar
        var cardsArea = new Grid();
        _cardsScroll.Padding = new Thickness(18, 2, 18, 18);
        _cardsScroll.IsTabStop = true;
        _cardsScroll.PreviewKeyDown += HistoryKeyDown;
        _cardsScroll.Content = _cardsHost;
        cardsArea.Children.Add(_cardsScroll);

        BuildBatchBar();
        cardsArea.Children.Add(_batchBar);

        Grid.SetRow(cardsArea, 3);
        midGrid.Children.Add(cardsArea);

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
        topPills.ColumnSpacing = 6;
        topPills.ColumnDefinitions.Add(new ColumnDefinition());
        topPills.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        topPills.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        _metaSourcePill.TextTrimming = TextTrimming.CharacterEllipsis;
        _metaSourceWrap = WrapSubtlePill(_metaSourcePill);
        _metaSizeWrap = WrapSubtlePill(_metaSizePill);
        _metaSourceWrap.HorizontalAlignment = HorizontalAlignment.Left;
        Grid.SetColumn(_metaSizeWrap, 1);
        Grid.SetColumn(_metaAvailPill, 2);
        topPills.Children.Add(_metaSourceWrap);
        topPills.Children.Add(_metaSizeWrap);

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
        _previewImage.MaxHeight = 380;
        _previewImageFrame.CornerRadius = new CornerRadius(10);
        _previewImageFrame.Child = _previewImage;
        _previewImageFrame.Visibility = Visibility.Collapsed;
        _previewImageFrame.DoubleTapped += (_, _) =>
        {
            if (SelectedItem is not null) _shell.OpenQuickPreview(SelectedItem);
        };
        contentHost.Children.Add(_previewImageFrame);

        Grid.SetRow(contentHost, 0);
        cardGrid.Children.Add(contentHost);
        var recognizedBody = new StackPanel { Spacing = 8 };
        recognizedBody.Children.Add(new ScrollViewer { Content = _recognizedText, MaxHeight = 110 });
        var copyText = new Button { Content = "复制文字", Style = DFTheme.Style("DFGlassPillButton") };
        copyText.Click += (_, _) =>
        {
            var item = SelectedItem;
            if (!_shell.ImageOcrEnabled || item == null || item.OcrText.Length == 0) return;
            try
            {
                var data = new DataPackage();
                data.SetText(item.OcrText);
                Clipboard.SetContent(data);
                _shell.ShowToast("已复制图片文字");
            }
            catch (Exception) { _shell.ShowToast("无法写入剪贴板，请重试。"); }
        };
        recognizedBody.Children.Add(copyText);
        _recognized.Content = recognizedBody;
        _recognized.Margin = new Thickness(14, 0, 14, 10);

        // Bound the details area so OCR and long metadata never displace the preview.
        var metaWell = new Border
        {
            Margin = new Thickness(14, 0, 14, 14),
            CornerRadius = new CornerRadius(10),
            Padding = new Thickness(14, 6, 14, 6),
            Background = DFTheme.Brush("DFSubtleSurfaceBrush"),
            Child = _metaTableStack,
        };
        _metaWell = metaWell;
        var details = new StackPanel();
        details.Children.Add(_recognized);
        details.Children.Add(metaWell);
        var detailsScroll = new ScrollViewer { Content = details, VerticalScrollBarVisibility = ScrollBarVisibility.Auto };
        cardGrid.SizeChanged += (_, e) => detailsScroll.MaxHeight = e.NewSize.Height * .62;
        Grid.SetRow(detailsScroll, 1);
        cardGrid.Children.Add(detailsScroll);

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

        footerGrid.SizeChanged += (_, e) =>
            _spacePreviewBtn.Visibility = e.NewSize.Width >= 336 ? Visibility.Visible : Visibility.Collapsed;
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

    private void BuildBatchBar()
    {
        _batchBar.CornerRadius = new CornerRadius(12);
        _batchBar.Padding = new Thickness(8);
        _batchBar.Margin = new Thickness(10, 0, 10, 12);
        _batchBar.BorderThickness = new Thickness(1);
        _batchBar.HorizontalAlignment = HorizontalAlignment.Stretch;
        _batchBar.VerticalAlignment = VerticalAlignment.Bottom;
        _batchBar.Background = DFTheme.Brush("DFCardBackgroundBrush");
        _batchBar.BorderBrush = DFTheme.Brush("DFBorderBrush");

        var barGrid = new Grid();
        barGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        barGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });

        var leftInfo = new StackPanel { Spacing = 2, VerticalAlignment = VerticalAlignment.Center };
        leftInfo.Children.Add(_batchCountText);
        _batchProtectedHint.TextTrimming = TextTrimming.CharacterEllipsis;
        leftInfo.Children.Add(_batchProtectedHint);
        Grid.SetColumn(leftInfo, 0);
        barGrid.Children.Add(leftInfo);

        var rightBtns = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 6, VerticalAlignment = VerticalAlignment.Center };

        _batchSelectAllBtn.Style = DFTheme.Style("DFSecondaryButton");
        _batchSelectAllBtn.Padding = new Thickness(7, 4, 7, 4);
        _batchSelectAllBtn.MinHeight = 28;
        _batchSelectAllBtn.FontSize = 12;
        _batchSelectAllBtn.Click += (_, _) =>
        {
            bool allSelected = _filteredItems.Count > 0 && _filteredItems.All(i => _selectedIds.Contains(i.Id));
            if (allSelected)
            {
                _selectedIds.Clear();
            }
            else
            {
                foreach (var item in _filteredItems) _selectedIds.Add(item.Id);
            }
            RenderHistoryCards();
            UpdateBatchBar();
        };

        _batchDeleteBtn.Style = DFTheme.Style("DFDangerSolidButton");
        _batchDeleteBtn.Padding = new Thickness(12, 4, 12, 4);
        _batchDeleteBtn.MinHeight = 28;
        _batchDeleteBtn.FontSize = 12;
        _batchDeleteBtn.Click += (_, _) =>
        {
            var targets = _filteredItems.Where(i => _selectedIds.Contains(i.Id)).ToList();
            if (targets.Count > 0) RequestDeleteItems(targets);
        };

        _batchCopyBtn.Style = DFTheme.Style("DFPrimaryCtaButton");
        _batchCopyBtn.Padding = new Thickness(7, 4, 7, 4);
        _batchCopyBtn.MinHeight = 28;
        _batchCopyBtn.FontSize = 12;
        _batchCopyBtn.Content = "按序复制";
        _batchCopyBtn.Click += (_, _) => CopySelectedItem();

        rightBtns.Children.Add(_batchSelectAllBtn);
        rightBtns.Children.Add(_batchCopyBtn);
        rightBtns.Children.Add(_batchDeleteBtn);
        Grid.SetColumn(rightBtns, 1);
        barGrid.Children.Add(rightBtns);

        _batchBar.Child = barGrid;
    }

    private void ClearFilters()
    {
        _kindFilter = _listFilterId = null;
        _favoritesOnly = false;
        _searchDebounceTimer.Stop();
        _searchQuery = "";
        _searchBox.Text = "";
        ResetSelectionOnFilterChange();
        RefreshAll();
    }

    private void ShowHistoryActions()
    {
        var flyout = new MenuFlyout();
        var selectAll = new MenuFlyoutItem { Text = "全选当前列表", IsEnabled = _filteredItems.Count > 0 };
        selectAll.Click += (_, _) => SelectAllVisible();
        flyout.Items.Add(selectAll);
        var refresh = new MenuFlyoutItem { Text = "刷新" };
        refresh.Click += (_, _) => _shell.RefreshNow();
        flyout.Items.Add(refresh);
        var clear = new MenuFlyoutItem
        {
            Text = "清除筛选",
            IsEnabled = _kindFilter != null || _listFilterId != null || _favoritesOnly || _searchBox.Text.Length > 0,
        };
        clear.Click += (_, _) => ClearFilters();
        flyout.Items.Add(clear);
        flyout.Items.Add(new MenuFlyoutSeparator());
        foreach (var days in new[] { 1, 7, 30 })
        {
            var item = new MenuFlyoutItem { Text = $"清理最近 {days} 天…" };
            item.Click += (_, _) => PromptRecentCleanup(days);
            flyout.Items.Add(item);
        }
        flyout.ShowAt(_historyActions);
    }

    private async void PromptRecentCleanup(int days)
    {
        if (_deleteDialogOpen || XamlRoot is null) return;
        _deleteDialogOpen = true;
        try
        {
            await _shell.ConfirmHistoryCleanupAsync(XamlRoot, days);
        }
        finally
        {
            _deleteDialogOpen = false;
        }
    }

    private void ResetSelectionOnFilterChange()
    {
        _groupsFlyout.Hide();
        _renderLimit = PageSize;
        _cardsScroll.ChangeView(null, 0, null, true);
        if (!_selectionMode && _selectedIds.Count == 0) return;
        _selectionMode = false;
        _selectedIds.Clear();
    }

    private static bool IsProtectedItem(ClipboardItem item) =>
        item.Favorite || !string.IsNullOrEmpty(item.CustomTitle) ||
        (item.ListIds is not null && item.ListIds.Count > 0);

    private void UpdateBatchBar()
    {
        _cardsScroll.Padding = _selectionMode
            ? new Thickness(18, 2, 18, 76)
            : new Thickness(18, 2, 18, 18);
        if (!_selectionMode)
        {
            _batchBar.Visibility = Visibility.Collapsed;
            return;
        }
        _batchBar.Visibility = Visibility.Visible;
        var selectedItems = _filteredItems.Where(i => _selectedIds.Contains(i.Id)).ToList();
        int count = selectedItems.Count;
        int protectedCount = selectedItems.Count(IsProtectedItem);

        _batchCountText.Text = $"已选 {count} 条";
        _batchCountText.Foreground = DFTheme.Brush("DFPrimaryTextBrush");
        _batchProtectedHint.Text = protectedCount > 0 ? $"含 {protectedCount} 条受保护" : "";
        _batchProtectedHint.Visibility = protectedCount > 0 ? Visibility.Visible : Visibility.Collapsed;
        _batchProtectedHint.Foreground = DFTheme.Brush("DFSecondaryTextBrush");

        bool allSelected = _filteredItems.Count > 0 && count == _filteredItems.Count;
        _batchSelectAllBtn.Content = allSelected ? "取消全选" : "全选";
        _batchSelectAllBtn.IsEnabled = _filteredItems.Count > 0;

        _batchDeleteBtn.Content = "删除";
        _batchDeleteBtn.IsEnabled = count > 0;
        _batchCopyBtn.IsEnabled = count > 0;
    }

    private void RefreshAll()
    {
        UpdateSyncHeader();
        RenderRail();
        RenderToolbar();
        RenderHistoryCards();
        UpdateBatchBar();
        RenderInspector();
    }

    private void UpdateSyncHeader()
    {
        int onlineCount = ClipboardPanelFormatting.SyncPeerCount(_state);
        if (onlineCount > 0 && _state.ClipboardEnabled)
        {
            _syncDot.Fill = DFTheme.Brush("DFSuccessBrush");
            _syncSubtitle.Text = $"{onlineCount} 台设备同步中";
            _syncSubtitle.Foreground = DFTheme.Brush("DFSecondaryTextBrush");
        }
        else if (!_state.ClipboardEnabled)
        {
            _syncDot.Fill = DFTheme.Brush("DFWarningBrush");
            _syncSubtitle.Text = "跨设备同步已暂停";
            _syncSubtitle.Foreground = DFTheme.Brush("DFSecondaryTextBrush");
        }
        else
        {
            _syncDot.Fill = DFTheme.Brush("DFTertiaryTextBrush");
            _syncSubtitle.Text = _state.Trusted && !_state.Connected ? "设备离线 · 仅本机" : "仅本机记录";
            _syncSubtitle.Foreground = DFTheme.Brush("DFSecondaryTextBrush");
        }

        _countPillText.Text = $"记录 {_history.Counts.Total:N0}";
        _countPillText.Foreground = DFTheme.Brush("DFPrimaryTextBrush");

        ToolTipService.SetToolTip(_syncToggleBtn, _state.ClipboardEnabled ? "暂停跨设备同步" : "开启跨设备同步");
    }

    private void RenderRail(StackPanel? panel = null)
    {
        panel ??= _railListPanel;
        panel.Children.Clear();
        var c = _history.Counts;

        panel.Children.Add(MakeRailRow("全部", DFIconKind.Inbox, c.Total,
            _kindFilter is null && !_favoritesOnly && _listFilterId is null,
            () => { _kindFilter = null; _favoritesOnly = false; _listFilterId = null; ResetSelectionOnFilterChange(); RefreshAll(); }));

        panel.Children.Add(MakeRailSection("类型"));
        panel.Children.Add(MakeRailRow("文字", DFIconKind.AlignLeft, c.Text,
            _kindFilter == "text",
            () => { _kindFilter = "text"; _favoritesOnly = false; _listFilterId = null; ResetSelectionOnFilterChange(); RefreshAll(); }));
        panel.Children.Add(MakeRailRow("图片", DFIconKind.Image, c.Image,
            _kindFilter == "image",
            () => { _kindFilter = "image"; _favoritesOnly = false; _listFilterId = null; ResetSelectionOnFilterChange(); RefreshAll(); }));
        panel.Children.Add(MakeRailRow("富文本", DFIconKind.FileText, c.Rich,
            _kindFilter == "rich",
            () => { _kindFilter = "rich"; _favoritesOnly = false; _listFilterId = null; ResetSelectionOnFilterChange(); RefreshAll(); }));
        panel.Children.Add(MakeRailRow("链接", DFIconKind.Link, c.Link,
            _kindFilter == "link",
            () => { _kindFilter = "link"; _favoritesOnly = false; _listFilterId = null; ResetSelectionOnFilterChange(); RefreshAll(); }));
        panel.Children.Add(MakeRailRow("收藏", DFIconKind.Star, c.Favorite,
            _favoritesOnly,
            () => { _kindFilter = null; _favoritesOnly = true; _listFilterId = null; ResetSelectionOnFilterChange(); RefreshAll(); }));

        panel.Children.Add(MakeRailSection("我的列表"));
        foreach (var list in _history.Lists)
        {
            var listCopy = list;
            var rowBtn = MakeRailRow(list.Name, DFIconKind.Folder, list.Count,
                _listFilterId == list.Id,
                () => { _kindFilter = null; _favoritesOnly = false; _listFilterId = listCopy.Id; ResetSelectionOnFilterChange(); RefreshAll(); });

            var ctx = new MenuFlyout();
            var renameItem = new MenuFlyoutItem { Text = "重命名列表…" };
            renameItem.Click += (_, _) => { _groupsFlyout.Hide(); PromptRenameList(listCopy); };
            ctx.Items.Add(renameItem);

            var delItem = new MenuFlyoutItem { Text = "删除列表…" };
            delItem.Click += async (_, _) =>
            {
                if (_deleteDialogOpen || XamlRoot is null) return;
                _groupsFlyout.Hide();
                _deleteDialogOpen = true;
                try
                {
                    var dialog = new ContentDialog
                    {
                        XamlRoot = XamlRoot,
                        Title = $"删除列表「{listCopy.Name}」？",
                        Content = "列表中的剪贴板记录会保留在历史记录中。",
                        PrimaryButtonText = "删除列表",
                        CloseButtonText = "取消",
                        DefaultButton = ContentDialogButton.Close,
                    };
                    if (await dialog.ShowAsync() != ContentDialogResult.Primary) return;
                    if (_listFilterId == listCopy.Id)
                    {
                        _listFilterId = null;
                        ResetSelectionOnFilterChange();
                    }
                    _shell.Engine.DeleteList(listCopy.Id);
                    _shell.RefreshNow();
                }
                finally { _deleteDialogOpen = false; }
            };
            ctx.Items.Add(delItem);
            rowBtn.ContextFlyout = ctx;
            panel.Children.Add(rowBtn);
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
        addListBtn.Click += (_, _) => { _groupsFlyout.Hide(); PromptCreateList(); };
        panel.Children.Add(addListBtn);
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

        AdaptColumns(ActualWidth);
        var active = chipLabel != null;
        var ink = DFTheme.Brush(active ? "DFAccentBrush" : "DFSecondaryTextBrush");
        var chipRow = new Grid { ColumnSpacing = 5 };
        chipRow.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        chipRow.ColumnDefinitions.Add(new ColumnDefinition());
        chipRow.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        chipRow.Children.Add(DFIcons.Make(active ? chipIcon : DFIconKind.Inbox, 13, ink));
        var label = new TextBlock
        {
            Text = chipLabel ?? "所有内容", Foreground = ink, FontSize = 12, FontWeight = FontWeights.Medium,
            TextTrimming = TextTrimming.CharacterEllipsis, VerticalAlignment = VerticalAlignment.Center,
        };
        Grid.SetColumn(label, 1);
        chipRow.Children.Add(label);
        var chip = new Button
        {
            Content = chipRow, HorizontalAlignment = HorizontalAlignment.Left,
            Background = DFTheme.Brush(active ? "DFAccentSoftBrush" : "DFGlassBlockFillBrush"),
            BorderBrush = DFTheme.Brush("DFGlassBlockBorderBrush"), CornerRadius = new CornerRadius(14),
            Padding = new Thickness(9, 4, 9, 4), MinHeight = 28,
        };
        if (active)
        {
            var close = DFIcons.Make(DFIconKind.XCircle, 12, ink);
            Grid.SetColumn(close, 2);
            chipRow.Children.Add(close);
            chip.Click += (_, _) => ClearFilters();
            ToolTipService.SetToolTip(chip, $"清除筛选 · {chipLabel}");
        }
        else
        {
            chip.Click += (_, _) => _groupsFlyout.ShowAt(chip);
            ToolTipService.SetToolTip(chip, "分组与列表");
        }
        _filterChipsHost.Children.Add(chip);

        _selectModeBtn.Content = _selectionMode ? "完成" : "多选";
        _selectModeBtn.IsEnabled = _history.Items.Count > 0 || _selectionMode;
        _listModeBtn.Background = !GridMode ? DFTheme.Brush("DFCardBackgroundBrush") : new SolidColorBrush(Colors.Transparent);
        _gridModeBtn.Background = GridMode ? DFTheme.Brush("DFCardBackgroundBrush") : new SolidColorBrush(Colors.Transparent);
        _listModeBtn.Content = DFIcons.Make(DFIconKind.List, 13.5, !GridMode ? DFTheme.Brush("DFPrimaryTextBrush") : DFTheme.Brush("DFGlassLegibleTextBrush"));
        _gridModeBtn.Content = DFIcons.Make(DFIconKind.Grid, 13.5, GridMode ? DFTheme.Brush("DFPrimaryTextBrush") : DFTheme.Brush("DFGlassLegibleTextBrush"));
    }

    internal void RefreshCardOrder() => RenderHistoryCards();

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
                i.OcrText.Contains(term, StringComparison.OrdinalIgnoreCase) ||
                i.Preview.Contains(term, StringComparison.OrdinalIgnoreCase) ||
                i.Source.Contains(term, StringComparison.OrdinalIgnoreCase) ||
                i.FormatLabel.Contains(term, StringComparison.OrdinalIgnoreCase));
        }
        _filteredItems = _cardOrder.Apply(q, _listFilterId).ToList();

        if (_filteredItems.Count == 0)
        {
            _selectedItemId = null;
            _selectedIds.Clear();
        }
        else
        {
            var visibleSet = new HashSet<string>(_filteredItems.Select(i => i.Id));
            _selectedIds.RemoveWhere(id => !visibleSet.Contains(id));
            if (_selectedItemId is null || !visibleSet.Contains(_selectedItemId))
            {
                _selectedItemId = _filteredItems[0].Id;
            }
        }
    }

    private void RenderHistoryCards()
    {
        ComputeFilteredItems();
        _cardsHost.Children.Clear();
        _cardsHost.ColumnDefinitions.Clear();
        _cardsHost.RowDefinitions.Clear();
        _visibleCards.Clear();
        _masonry = Array.Empty<List<ClipboardItem>>();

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
                    : "试试其他关键词，或清除筛选。",
                FontSize = 12,
                Foreground = DFTheme.Brush("DFSecondaryTextBrush"),
                TextWrapping = TextWrapping.Wrap,
                TextAlignment = TextAlignment.Center,
                MaxWidth = 280,
            });
            if (_history.Items.Count > 0)
            {
                var clear = new Button { Content = "清除筛选", Style = DFTheme.Style("DFGlassPillButton"),
                    HorizontalAlignment = HorizontalAlignment.Center };
                clear.Click += (_, _) => ClearFilters();
                empty.Children.Add(clear);
            }
            _cardsHost.Children.Add(empty);
            return;
        }

        var selectedIndex = _filteredItems.FindIndex(item => item.Id == _selectedItemId);
        _renderLimit = Math.Max(_renderLimit, selectedIndex + 1);
        var items = _filteredItems.Take(_renderLimit).ToList();
        _masonry = ClipboardPanelFormatting.BuildMasonryColumns(items, GridMode ? 2 : 1, CardSpacing);
        _cardsHost.ColumnSpacing = 10;
        _cardsHost.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        for (int column = 0; column < _masonry.Length; column++)
        {
            _cardsHost.ColumnDefinitions.Add(new ColumnDefinition());
            var stack = new StackPanel { Spacing = CardSpacing };
            foreach (var item in _masonry[column])
            {
                var card = GridMode ? BuildGridCard(item) : BuildListCard(item);
                _visibleCards[item.Id] = card;
                stack.Children.Add(card);
            }
            Grid.SetColumn(stack, column);
            _cardsHost.Children.Add(stack);
        }
        if (items.Count < _filteredItems.Count)
        {
            _cardsHost.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
            var more = new Button
            {
                Content = $"显示更多 · {items.Count} / {_filteredItems.Count}",
                HorizontalAlignment = HorizontalAlignment.Center, Margin = new Thickness(0, 12, 0, 0),
                Style = DFTheme.Style("DFGlassPillButton"),
            };
            more.Click += (_, _) => { _renderLimit += PageSize; RenderHistoryCards(); };
            Grid.SetRow(more, 1);
            Grid.SetColumnSpan(more, _masonry.Length);
            _cardsHost.Children.Add(more);
        }
    }

    private void RevealSelection()
    {
        if (_selectedItemId != null && _visibleCards.TryGetValue(_selectedItemId, out var card))
            card.StartBringIntoView();
    }

    private void SelectCard(ClipboardItem item)
    {
        if (item.Id == _selectedItemId) return;
        if (_selectedItemId != null && _visibleCards.TryGetValue(_selectedItemId, out var old))
        {
            old.Background = DFTheme.Brush("DFCardBackgroundBrush");
            old.BorderBrush = DFTheme.Brush("DFBorderBrush");
            old.BorderThickness = new Thickness(1);
        }
        _selectedItemId = item.Id;
        if (_visibleCards.TryGetValue(item.Id, out var current))
        {
            current.Background = SelectedCardBackgroundBrush();
            current.BorderBrush = DFTheme.Brush("DFAccentBrush");
            current.BorderThickness = new Thickness(1.5);
        }
        RenderInspector();
    }

    private void ExtendSelection(ClipboardItem target)
    {
        _selectedIds.Extend(_filteredItems, _selectedItemId, target.Id);
        _selectionMode = true;
        _selectedItemId = target.Id;
        RenderToolbar();
        RenderHistoryCards();
        UpdateBatchBar();
        RenderInspector();
    }

    private void HistoryKeyDown(object sender, KeyRoutedEventArgs e)
    {
        var fromSearch = sender == _searchBox;
        if ((!fromSearch && _filteredItems.Count == 0) || e.OriginalSource is Button) return;
        if ((Microsoft.UI.Input.InputKeyboardSource.GetKeyStateForCurrentThread(VirtualKey.Menu)
            & global::Windows.UI.Core.CoreVirtualKeyStates.Down) != 0) return;
        if (!fromSearch && e.Key == VirtualKey.C &&
            (Microsoft.UI.Input.InputKeyboardSource.GetKeyStateForCurrentThread(VirtualKey.Control)
                & global::Windows.UI.Core.CoreVirtualKeyStates.Down) != 0)
        {
            CopySelectedItem();
            e.Handled = true;
            return;
        }
        if (e.Key is not (VirtualKey.Left or VirtualKey.Right or VirtualKey.Up or VirtualKey.Down)) return;
        bool extending = (Microsoft.UI.Input.InputKeyboardSource.GetKeyStateForCurrentThread(VirtualKey.Shift)
            & global::Windows.UI.Core.CoreVirtualKeyStates.Down) != 0;
        if ((_selectionMode && !extending) || (fromSearch && (extending || e.Key != VirtualKey.Down))) return;
        if (!GridMode && e.Key is (VirtualKey.Left or VirtualKey.Right)) return;
        if (fromSearch)
        {
            _searchDebounceTimer.Stop();
            ApplySearchFilterNow();
            if (_filteredItems.Count == 0) return;
            _cardsScroll.Focus(FocusState.Keyboard);
        }
        else
        {
            var id = ClipboardPanelFormatting.NavigateMasonry(_masonry, _selectedItemId, e.Key, CardSpacing);
            if (id == _selectedItemId && e.Key == VirtualKey.Down && _renderLimit < _filteredItems.Count)
            {
                _renderLimit += PageSize;
                RenderHistoryCards();
                id = ClipboardPanelFormatting.NavigateMasonry(_masonry, _selectedItemId, e.Key, CardSpacing);
            }
            if (_filteredItems.FirstOrDefault(i => i.Id == id) is { } target)
            {
                if (extending) ExtendSelection(target);
                else SelectCard(target);
            }
        }
        RevealSelection();
        e.Handled = true;
    }

    /// <summary>
    /// Selection wash composited over the card surface, matching macOS
    /// `glassSelectedBlockFill` + `glassSelectionWash` layering.
    /// </summary>
    private static Brush SelectedCardBackgroundBrush()
    {
        if (_selectedCardBrush is not null && _selectedCardBrushForDark == DFTheme.IsDark)
            return _selectedCardBrush;

        var wash = DFTheme.Brush("DFSelectionWashBrush");
        var surface = DFTheme.Brush("DFCardBackgroundBrush");
        _selectedCardBrushForDark = DFTheme.IsDark;
        if (wash is SolidColorBrush washSolid && surface is SolidColorBrush surfaceSolid)
        {
            var alpha = washSolid.Color.A / 255.0;
            byte Blend(byte top, byte bottom) => (byte)Math.Round(top * alpha + bottom * (1 - alpha));
            var blended = Color.FromArgb(
                255,
                Blend(washSolid.Color.R, surfaceSolid.Color.R),
                Blend(washSolid.Color.G, surfaceSolid.Color.G),
                Blend(washSolid.Color.B, surfaceSolid.Color.B));
            _selectedCardBrush = new SolidColorBrush(blended);
        }
        else
        {
            _selectedCardBrush = surface;
        }
        return _selectedCardBrush;
    }

    private Border BuildSelectionBadge(string id)
    {
        int number = _selectedIds.Number(id);
        bool isChecked = number > 0;
        return new Border
        {
            Width = 18,
            Height = 18,
            CornerRadius = new CornerRadius(9),
            Background = isChecked ? DFTheme.Brush("DFAccentBrush") : DFTheme.Brush("DFCardBackgroundBrush"),
            BorderBrush = isChecked ? DFTheme.Brush("DFAccentBrush") : DFTheme.Brush("DFBorderBrush"),
            BorderThickness = new Thickness(1.5),
            Child = isChecked ? new TextBlock
            {
                Text = number.ToString(), FontSize = number < 100 ? 10 : 8, FontWeight = FontWeights.SemiBold,
                HorizontalAlignment = HorizontalAlignment.Center, VerticalAlignment = VerticalAlignment.Center,
                Foreground = new SolidColorBrush(Colors.White),
            } : null,
            IsHitTestVisible = false,
        };
    }

    private Border BuildGridCard(ClipboardItem item)
    {
        bool isMultiSelected = _selectionMode && _selectedIds.Contains(item.Id);
        bool selected = isMultiSelected || (!_selectionMode && item.Id == _selectedItemId);
        var card = new Border
        {
            CornerRadius = new CornerRadius(12),
            Padding = new Thickness(13, 11, 13, 10),
            // macOS paints the selection wash across the whole glass block; a padded
            // overlay would leave an inset rectangle inside the card.
            Background = selected ? SelectedCardBackgroundBrush() : DFTheme.Brush("DFCardBackgroundBrush"),
            BorderBrush = selected ? DFTheme.Brush("DFAccentBrush") : DFTheme.Brush("DFBorderBrush"),
            BorderThickness = new Thickness(selected ? 1.6 : 1),
        };

        var outer = new Grid();

        var stack = new StackPanel { Spacing = 8 };

        if (item.Kind == "image" && !string.IsNullOrWhiteSpace(item.ImagePath) && File.Exists(item.ImagePath))
        {
            var img = new Image
            {
                Stretch = Stretch.Uniform,
                MaxHeight = 164,
                HorizontalAlignment = HorizontalAlignment.Center,
                VerticalAlignment = VerticalAlignment.Center,
            };
            img.Source = GetOrCreateThumbnail(item.ImagePath);
            stack.Children.Add(new Border
            {
                MaxHeight = 166,
                CornerRadius = new CornerRadius(8),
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
        var foot = new Grid { ColumnSpacing = 4 };
        foot.ColumnDefinitions.Add(new ColumnDefinition());
        foot.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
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
                    MaxWidth = 28,
                    TextTrimming = TextTrimming.CharacterEllipsis,
                    FontSize = 10,
                    Foreground = DFTheme.Brush("DFAccentBrush"),
                },
            });
        }
        if (item.Favorite)
        {
            rightMeta.Children.Add(DFIcons.Make(DFIconKind.StarFilled, 11.5, DFTheme.Brush("DFStarGoldBrush")));
        }
        Grid.SetColumn(rightMeta, 1);
        foot.Children.Add(rightMeta);
        stack.Children.Add(foot);

        outer.Children.Add(stack);
        if (_selectionMode)
        {
            var badge = BuildSelectionBadge(item.Id);
            badge.HorizontalAlignment = HorizontalAlignment.Right;
            badge.VerticalAlignment = VerticalAlignment.Top;
            badge.Margin = new Thickness(0, -3, -3, 0);
            outer.Children.Add(badge);
        }
        card.Child = outer;
        AttachCardInteractions(card, item);
        return card;
    }

    private Border BuildListCard(ClipboardItem item)
    {
        bool isMultiSelected = _selectionMode && _selectedIds.Contains(item.Id);
        bool selected = isMultiSelected || (!_selectionMode && item.Id == _selectedItemId);
        var card = new Border
        {
            CornerRadius = new CornerRadius(10),
            Padding = new Thickness(12, 9, 12, 9),
            Background = selected ? SelectedCardBackgroundBrush() : DFTheme.Brush("DFCardBackgroundBrush"),
            BorderBrush = selected ? DFTheme.Brush("DFAccentBrush") : DFTheme.Brush("DFBorderBrush"),
            BorderThickness = new Thickness(selected ? 1.5 : 1),
        };

        var g = new Grid();
        g.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        g.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        g.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });

        var leading = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8, VerticalAlignment = VerticalAlignment.Center, Margin = new Thickness(0, 0, 10, 0) };
        if (_selectionMode)
        {
            leading.Children.Add(BuildSelectionBadge(item.Id));
        }
        var badge = new Border
        {
            Width = 32,
            Height = 32,
            CornerRadius = new CornerRadius(8),
            Background = DFTheme.Brush("DFSubtleSurfaceBrush"),
            Child = DFIcons.Make(DFFormat.KindIcon(item.Kind), 14, DFTheme.Brush("DFAccentBrush")),
        };
        if (item.Kind == "image" && !string.IsNullOrWhiteSpace(item.ImagePath) && File.Exists(item.ImagePath))
            badge.Child = new Image { Source = GetOrCreateThumbnail(item.ImagePath), Stretch = Stretch.Uniform };
        leading.Children.Add(badge);
        Grid.SetColumn(leading, 0);
        g.Children.Add(leading);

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
            TextTrimming = TextTrimming.CharacterEllipsis,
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
        _cardOrder.Attach(card, item.Id, _filteredItems, _listFilterId);
        // A drag must not toggle a check or rebuild its source on pointer down.
        card.Tapped += (_, _) =>
        {
            _cardsScroll.Focus(FocusState.Pointer);
            var ctrlDown = (Microsoft.UI.Input.InputKeyboardSource.GetKeyStateForCurrentThread(global::Windows.System.VirtualKey.Control)
                & global::Windows.UI.Core.CoreVirtualKeyStates.Down) != 0;
            var shiftDown = (Microsoft.UI.Input.InputKeyboardSource.GetKeyStateForCurrentThread(global::Windows.System.VirtualKey.Shift)
                & global::Windows.UI.Core.CoreVirtualKeyStates.Down) != 0;

            if (shiftDown)
            {
                ExtendSelection(itemCopy);
                return;
            }

            if (ctrlDown || _selectionMode)
            {
                if (!_selectionMode)
                {
                    _selectionMode = true;
                    _selectedIds.Clear();
                }
                if (!_selectedIds.Add(itemCopy.Id))
                {
                    _selectedIds.Remove(itemCopy.Id);
                }
                _selectedItemId = itemCopy.Id;
                RenderToolbar();
                RenderHistoryCards();
                UpdateBatchBar();
                RenderInspector();
                return;
            }

            SelectCard(itemCopy);
        };
        card.DoubleTapped += (_, _) =>
        {
            if (_selectionMode) return;
            _selectedItemId = itemCopy.Id;
            CopySelectedItem();
        };
        card.RightTapped += (_, e) =>
        {
            if (!_selectionMode) SelectCard(itemCopy);
            var flyout = BuildItemContextFlyout(itemCopy);
            flyout.ShowAt(card, e.GetPosition(card));
            e.Handled = true;
        };
    }

    private void UpdateRecognizedText(ClipboardItem? item)
    {
        var text = _shell.ImageOcrEnabled && item is { Kind: "image" } ? item.OcrText : "";
        if (_recognizedText.Text != text) _recognized.IsExpanded = false;
        _recognizedText.Text = text;
        _recognized.Header = $"图片文字 · {text.Length} 字";
        _recognized.Visibility = text.Length > 0 ? Visibility.Visible : Visibility.Collapsed;
    }

    private void RenderInspector()
    {
        var item = SelectedItem;
        UpdateRecognizedText(item);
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

        var image = item.Kind == "image";
        var available = !image || (!string.IsNullOrWhiteSpace(item.ImagePath) && File.Exists(item.ImagePath));
        _metaAvailPill.Child = available
            ? DFTheme.MakeStatusPill("本机可用", "DFSuccessBrush", "DFSuccessSoftBrush", "DFSuccessBrush")
            : DFTheme.MakeStatusPill("缓存不可用", "DFWarningBrush", "DFWarningSoftBrush", "DFWarningBrush");

        if (image && available)
        {
            _previewTextScroll.Visibility = Visibility.Collapsed;
            _previewImageFrame.Visibility = Visibility.Visible;
            var bmp = new BitmapImage();
            bmp.ImageFailed += (_, _) =>
            {
                if (_previewImage.Source != bmp) return;
                _previewImage.Source = null;
                _previewImageFrame.Visibility = Visibility.Collapsed;
                _openLinkBtn.Visibility = Visibility.Collapsed;
                _previewBodyText.Text = "无法解码此图片预览";
                _previewTextScroll.Visibility = Visibility.Visible;
                _metaAvailPill.Child = DFTheme.MakeStatusPill("预览不可用", "DFWarningBrush", "DFWarningSoftBrush", "DFWarningBrush");
            };
            _previewImage.Source = bmp;
            bmp.UriSource = new Uri(item.ImagePath);
        }
        else
        {
            _previewImageFrame.Visibility = Visibility.Collapsed;
            _previewImage.Source = null;
            _previewTextScroll.Visibility = Visibility.Visible;
            var full = image ? "图片缓存不可用" : _shell.Engine.GetHistoryText(item.Id);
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

    private async void CopySelectedItem()
    {
        if (_selectionMode && _selectedIds.Count == 0) return;
        if (_selectionMode && _selectedIds.Count > 1)
        {
            var items = _selectedIds.Resolve(_filteredItems);
            uint serial = await MainWindow.CopyOrderedAsync(_shell.WindowHandle, items);
            _shell.ShowToast(serial == 0
                ? "未能按序复制，请检查内容是否已下载、总计不超过 32 MB，且剪贴板未变化。"
                : $"已按顺序复制 {items.Length} 项");
            return;
        }
        var item = _selectionMode ? _selectedIds.Resolve(_filteredItems)[0] : SelectedItem;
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

        if (_selectionMode && _selectedIds.Contains(itemCopy.Id) && _selectedIds.Count > 1)
        {
            var targets = _filteredItems.Where(i => _selectedIds.Contains(i.Id)).ToList();
            var batchDel = new MenuFlyoutItem { Text = $"删除已选中的 {targets.Count} 条" };
            batchDel.Click += (_, _) => RequestDeleteItems(targets);
            flyout.Items.Add(batchDel);

            var exitSel = new MenuFlyoutItem { Text = "退出多选" };
            exitSel.Click += (_, _) => ExitSelectionMode();
            flyout.Items.Add(exitSel);
        }
        else
        {
            var multiSelect = new MenuFlyoutItem { Text = "批量选择" };
            multiSelect.Click += (_, _) =>
            {
                _selectionMode = true;
                _selectedIds.Clear();
                _selectedIds.Add(itemCopy.Id);
                RenderToolbar();
                RenderHistoryCards();
                UpdateBatchBar();
            };
            flyout.Items.Add(multiSelect);

            var del = new MenuFlyoutItem { Text = "删除这条记录" };
            del.Click += (_, _) => RequestDeleteItems(new[] { itemCopy });
            flyout.Items.Add(del);
        }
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
        del.Click += (_, _) => RequestDeleteItems(new[] { item });
        flyout.Items.Add(del);
        flyout.ShowAt(_moreBtn);
    }

    private async void RequestDeleteItems(IReadOnlyList<ClipboardItem> rawTargets)
    {
        var seen = new HashSet<string>();
        var targets = new List<ClipboardItem>();
        foreach (var item in rawTargets)
        {
            if (seen.Add(item.Id)) targets.Add(item);
        }
        if (targets.Count == 0) return;

        var protectedItems = targets.Where(IsProtectedItem).ToList();
        var unprotectedItems = targets.Where(i => !IsProtectedItem(i)).ToList();

        if (protectedItems.Count == 0)
        {
            var ids = targets.Select(i => i.Id).ToList();
            _shell.Engine.DeleteHistoryItems(ids, includeProtected: false);
            foreach (var id in ids) _selectedIds.Remove(id);
            if (_selectionMode && _selectedIds.Count == 0) ExitSelectionMode();
            _shell.ShowToast(ids.Count == 1 ? "已删除剪贴板记录" : $"已删除 {ids.Count} 条记录");
            _shell.RefreshNow();
            return;
        }

        if (_deleteDialogOpen || XamlRoot is null) return;
        _deleteDialogOpen = true;
        try
        {
            int favCount = protectedItems.Count(i => i.Favorite);
            int listCount = protectedItems.Count(i => i.ListIds is not null && i.ListIds.Count > 0);
            string detail;
            if (targets.Count == 1)
            {
                if (favCount > 0 && listCount > 0) detail = "这条记录已收藏且已加入自定义列表，删除后将从收藏和列表中移除并同步到已配对设备。";
                else if (favCount > 0) detail = "这条记录已收藏，删除后将从收藏中移除并同步到已配对设备。";
                else if (!string.IsNullOrEmpty(targets[0].CustomTitle)) detail = "这条记录已命名，删除后将清除名称并同步到已配对设备。";
                else detail = "这条记录已加入自定义列表，删除后将从所属列表移除并同步到已配对设备。";
            }
            else
            {
                detail = $"选中的 {targets.Count} 条记录中包含 {protectedItems.Count} 条已收藏、已命名或已加入列表的记录，删除后将一并移除并同步到已配对设备。";
            }

            var dialog = new ContentDialog
            {
                XamlRoot = XamlRoot,
                Title = targets.Count == 1 ? "确认删除受保护记录？" : $"确认删除 {targets.Count} 条记录？",
                Content = detail,
                PrimaryButtonText = targets.Count == 1 ? "仍要删除" : $"删除全部 {targets.Count} 条",
                CloseButtonText = "取消",
                DefaultButton = ContentDialogButton.Close,
                RequestedTheme = DFTheme.IsDark ? ElementTheme.Dark : ElementTheme.Light,
            };
            if (unprotectedItems.Count > 0)
            {
                dialog.SecondaryButtonText = $"仅删除未收藏、未命名和未分组的 {unprotectedItems.Count} 条";
            }

            var result = await dialog.ShowAsync();
            if (result == ContentDialogResult.Primary)
            {
                var ids = targets.Select(i => i.Id).ToList();
                _shell.Engine.DeleteHistoryItems(ids, includeProtected: true);
                foreach (var id in ids) _selectedIds.Remove(id);
                if (_selectionMode && _selectedIds.Count == 0) ExitSelectionMode();
                _shell.ShowToast(ids.Count == 1 ? "已删除剪贴板记录" : $"已删除 {ids.Count} 条记录");
                _shell.RefreshNow();
            }
            else if (result == ContentDialogResult.Secondary && unprotectedItems.Count > 0)
            {
                var ids = unprotectedItems.Select(i => i.Id).ToList();
                _shell.Engine.DeleteHistoryItems(ids, includeProtected: false);
                foreach (var id in ids) _selectedIds.Remove(id);
                if (_selectionMode && _selectedIds.Count == 0) ExitSelectionMode();
                _shell.ShowToast($"已删除 {ids.Count} 条未收藏和未分组记录");
                _shell.RefreshNow();
            }
        }
        finally
        {
            _deleteDialogOpen = false;
        }
    }

    private async void PromptRenameList(ClipboardListInfo list)
    {
        if (XamlRoot is null) return;
        var box = new TextBox { Text = list.Name, PlaceholderText = "输入新的列表名称", Width = 320 };
        var dialog = new ContentDialog
        {
            XamlRoot = XamlRoot,
            Title = "重命名列表",
            Content = box,
            PrimaryButtonText = "保存",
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
            _shell.Engine.RenameList(list.Id, name);
            _shell.ShowToast($"已重命名列表为「{name}」");
            _shell.RefreshNow();
        };
        await dialog.ShowAsync();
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
