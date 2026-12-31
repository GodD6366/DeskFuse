using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.Linq;
using System.Runtime.InteropServices;
using System.Threading.Tasks;
using Microsoft.UI;
using Microsoft.UI.Composition.SystemBackdrops;
using Microsoft.UI.Dispatching;
using Microsoft.UI.Input;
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

internal sealed partial class ClipboardHistoryWindow : Window
{
    private const double VerticalWidth = 440;
    private const double VerticalMaxHeight = 780;
    private const double VerticalMinHeight = 360;
    private const double DockHeight = 320;
    private const double DockCardWidth = 252;
    private const double DockCardHeight = 234;
    private const int CardPageSize = 120;
    private const int PanelStateLifetimeMs = 60 * 1000;
    private long? _dismissedAtMs;
    private long? _renderedHistoryHeadMs;
    private int _cardLimit = CardPageSize;

    private const int GwlExStyle = -20;
    private const nint WsExToolWindow = 0x00000080;
    private const nint WsExAppWindow = 0x00040000;
    private const uint DwmwaUseImmersiveDarkMode = 20;
    private const uint DwmwaWindowCornerPreference = 33;
    private const uint DwmwcpRound = 2;

    private static readonly Filter AllFilter = new("all", "全部", DFIconKind.Grid);
    private static readonly Filter ImageFilter = new("image", "图片", DFIconKind.Image, Kind: "image");
    private static readonly Filter FavoritesFilter = new("favorites", "收藏", DFIconKind.Star, FavoritesOnly: true);

    private readonly NativeBridge _engine;
    private readonly ClipboardHistoryHost _host;
    private readonly IntPtr _hwnd;
    private readonly bool _acrylicSupported;

    private ClipboardHistoryData _history = new();
    private EngineState _state = new();
    private List<ClipboardItem> _filteredItems = new();
    private readonly Dictionary<string, CardVisualHandle> _cardHandles = new();
    private readonly Dictionary<(string Path, int DecodeWidth), BitmapImage> _thumbnailCache = new();
    private List<ClipboardItem>[] _masonryColumns = Array.Empty<List<ClipboardItem>>();

    private ClipboardQuickPreviewWindow? _previewWindow;
    private readonly DockHoverPreviewStateMachine _hoverMachine = new();
    private readonly Microsoft.UI.Dispatching.DispatcherQueueTimer _hoverTimer;
    private ClipboardHoverPreviewWindow? _hoverPreviewWindow;
    private Filter _activeFilter = AllFilter;
    private string _query = "";
    private string? _selectedItemId;
    private bool _multiSelectByClick;
    private readonly OrderedHistorySelection _batch = new();
    private bool _isDockMode;
    private bool _isGridMode;
    private bool _isDockScrollingToStart;
    private DockDrag? _dockDrag;
    private long _lastDockDragScrollMs;
    private bool _isDark;
    private bool _ctrlHeld;
    private bool _searchFocused;
    private bool _visible;
    private bool _closing;
    private bool _syncingSearch;
    private bool _captureMode;
    private int _suppressAutoDismissCount;
    private IntPtr _pasteTarget;
    private string? _pasteTargetName;
    private string? _errorMessage;

    public UIElement CaptureRoot => Root;

    public ClipboardHistoryWindow(
        NativeBridge engine,
        ClipboardHistoryHost host,
        bool initialDockMode = false,
        bool initialGridMode = false)
    {
        _engine = engine;
        _host = host;
        _isDockMode = initialDockMode;
        _isGridMode = initialGridMode;

        InitializeComponent();
        Title = "剪贴板历史";
        _hwnd = WindowNative.GetWindowHandle(this);

        _acrylicSupported = DesktopAcrylicController.IsSupported();
        if (_acrylicSupported)
        {
            try { SystemBackdrop = new DesktopAcrylicBackdrop(); }
            catch { _acrylicSupported = false; }
        }

        ConfigureBorderlessChrome();
        _hoverTimer = DispatcherQueue.CreateTimer();
        _hoverTimer.IsRepeating = false;
        _hoverTimer.Tick += (_, _) => OnHoverPreviewTimerTick();
        WireEvents();
        ApplyTheme(_host.GetTheme());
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

        var exStyle = GetWindowLongPtr(_hwnd, GwlExStyle);
        exStyle = (exStyle | WsExToolWindow) & ~WsExAppWindow;
        SetWindowLongPtr(_hwnd, GwlExStyle, exStyle);

        uint cornerPref = DwmwcpRound;
        DwmSetWindowAttribute(_hwnd, DwmwaWindowCornerPreference, ref cornerPref, sizeof(uint));
    }

    private void WireEvents()
    {
        AppWindow.Closing += (_, args) =>
        {
            if (_closing) return;
            args.Cancel = true;
            Dismiss();
        };

        Activated += (_, args) =>
        {
            if (args.WindowActivationState == WindowActivationState.Deactivated)
            {
                EndDockDrag();
                ScheduleAutoDismissCheck();
            }
        };

        Root.PreviewKeyDown += OnPreviewKeyDown;
        Root.PreviewKeyUp += OnPreviewKeyUp;
        Root.CharacterReceived += OnCharacterReceived;

        ColumnSearchBox.TextChanged += (_, _) => OnSearchTextChanged(ColumnSearchBox);
        DockSearchBox.TextChanged += (_, _) => OnSearchTextChanged(DockSearchBox);
        ColumnSearchBox.GotFocus += (_, _) => SetSearchFocused(true);
        ColumnSearchBox.LostFocus += (_, _) => SetSearchFocused(false);
        DockSearchBox.GotFocus += (_, _) => SetSearchFocused(true);
        DockSearchBox.LostFocus += (_, _) => SetSearchFocused(false);

        ColumnSearchClearBtn.Click += (_, _) => ClearSearch();
        DockSearchClearBtn.Click += (_, _) => ClearSearch();

        ColumnBatchButton.Click += (_, _) => ToggleBatchMode();
        DockBatchButton.Click += (_, _) => ToggleBatchMode();
        ColumnPasteButton.Click += (_, _) => CommitSelected(paste: true, plainText: false);
        DockPasteButton.Click += (_, _) => CommitSelected(paste: true, plainText: false);

        // Forward vertical mouse wheel to horizontal scrolling in Dock rail and filter tab tracks.
        DockRailScroll.AddHandler(UIElement.PointerWheelChangedEvent, new PointerEventHandler(OnHorizontalWheelScroll), true);
        DockRailScroll.ViewChanged += (_, e) => OnDockRailScrollViewChanged(e);
        DockRailScroll.SizeChanged += (_, _) => UpdateDockJumpToStartVisibility();
        DockDropMarker.Width = DockCardWidth;
        DockDropMarker.Height = DockCardHeight;
        ColumnFilterScroll.AddHandler(UIElement.PointerWheelChangedEvent, new PointerEventHandler(OnHorizontalWheelScroll), true);
        DockFilterScroll.AddHandler(UIElement.PointerWheelChangedEvent, new PointerEventHandler(OnHorizontalWheelScroll), true);

        var dockStartShadow = new ThemeShadow();
        dockStartShadow.Receivers.Add(DockRailScroll);
        DockStartHost.Shadow = dockStartShadow;
        DockStartHost.Translation = new System.Numerics.Vector3(0, 0, 16);
    }

    public void Toggle(ClipboardHistoryData history, EngineState state, string theme, IntPtr target = default)
    {
        if (_visible && !_captureMode)
        {
            Dismiss();
            return;
        }

        bool resume = _dismissedAtMs is long dismissed && NowMonotonicMs() - dismissed < PanelStateLifetimeMs;
        _captureMode = false;
        _isDockScrollingToStart = false;
        DismissHoverPreview(suppressPointer: false);
        _pasteTarget = target != IntPtr.Zero ? target : GetForegroundWindow();
        if (_pasteTarget == _hwnd) _pasteTarget = IntPtr.Zero;
        _pasteTargetName = ResolveWindowAppName(_pasteTarget);

        _history = history;
        _state = state;
        _errorMessage = null;
        _ctrlHeld = false;
        if (resume) resume = ValidateActiveFilter() && !ShouldRevealRecalledCard();
        if (!resume)
        {
            _activeFilter = AllFilter;
            _multiSelectByClick = false;
            SetQueryInternal("");
        }

        // The hidden window retains its scroll offsets until its cards are rebuilt.
        var cards = _isDockMode ? DockRailScroll : ColumnScroll;
        var tabs = _isDockMode ? DockFilterScroll : ColumnFilterScroll;
        double cardOffset = resume ? (_isDockMode ? cards.HorizontalOffset : cards.VerticalOffset) : 0;
        double tabOffset = resume ? tabs.HorizontalOffset : 0;
        ApplyTheme(theme);
        SyncModeVisibility();
        RebuildAllViews(preserveSelection: resume);
        PositionWindow(atPointer: true);

        _visible = true;
        AppWindow.Show();
        Root.UpdateLayout();
        cards.ChangeView(_isDockMode ? cardOffset : 0, _isDockMode ? 0 : cardOffset, null, disableAnimation: true);
        tabs.ChangeView(tabOffset, 0, null, disableAnimation: true);
        UpdateDockJumpToStartVisibility(_isDockMode ? cardOffset : 0);
        DispatcherQueue.TryEnqueue(() => UpdateDockJumpToStartVisibility());
        Activate();
        ReleaseInitialSearchFocus();
    }

    public async Task ShowForCaptureAsync(
        ClipboardHistoryData history,
        EngineState state,
        string theme,
        bool dockMode,
        bool gridMode)
    {
        _captureMode = true;
        _dismissedAtMs = null;
        _multiSelectByClick = false;
        _previewWindow?.HidePreview();
        DismissHoverPreview(suppressPointer: false);
        _history = history;
        _state = state;
        _isDockMode = dockMode;
        _isGridMode = gridMode;
        _errorMessage = null;
        _ctrlHeld = false;
        _activeFilter = AllFilter;
        SetQueryInternal("");
        _pasteTargetName = "Visual Studio Code";

        ApplyTheme(theme);
        SyncModeVisibility();
        RebuildAllViews(preserveSelection: false);
        PositionWindow(atPointer: false, centerForCapture: true);

        _visible = true;
        AppWindow.Show();
        await Task.Delay(120);
    }

    public UIElement? OpenPreviewForCapture()
    {
        var item = SelectedItem ?? _filteredItems.FirstOrDefault();
        if (item is null) return null;
        EnsurePreviewWindow().ShowItem(item, GetCurrentWindowRect(), _isDark, activateWindow: false);
        return _previewWindow!.CaptureRoot;
    }

    private bool ShouldRevealRecalledCard() =>
        _activeFilter.Key == AllFilter.Key && string.IsNullOrWhiteSpace(_query) && !IsBatchMode &&
        _previewWindow?.IsVisible != true && _dockDrag == null && !_host.CardOrder.IsDragging &&
        _renderedHistoryHeadMs is long previous &&
        _history.Items.FirstOrDefault() is { IsCollectionProtected: true } first && first.CreatedAtMs > previous;

    public void UpdateHistory(ClipboardHistoryData history)
    {
        var changed = _history.Revision != history.Revision;
        _history = history;
        if (!changed) return;
        if (!_visible) return;
        bool preserveSelection = ValidateActiveFilter() && !ShouldRevealRecalledCard();
        if (!preserveSelection) DismissHoverPreview(suppressPointer: true);
        RebuildFilterTabs();
        RebuildCards(preserveSelection);
        RebuildFooterAndPeerPills();
    }

    public void UpdateState(EngineState state)
    {
        _state = state;
        if (!_visible) return;
        RebuildFooterAndPeerPills();
    }

    public void ApplyTheme(string theme)
    {
        _isDark = theme switch
        {
            "dark" => true,
            "light" => false,
            _ => DFTheme.IsDark,
        };
        Root.RequestedTheme = _isDark ? ElementTheme.Dark : ElementTheme.Light;
        Root.Background = _acrylicSupported
            ? DFTheme.Brush("DFGlassSurfaceScrimBrush")
            : DFTheme.Brush("DFGlassSurfaceOpaqueBrush");

        uint darkFlag = _isDark ? 1u : 0u;
        DwmSetWindowAttribute(_hwnd, DwmwaUseImmersiveDarkMode, ref darkFlag, sizeof(uint));

        StyleStaticChrome();
        _previewWindow?.ApplyTheme(_isDark);
        _hoverPreviewWindow?.ApplyTheme(_isDark);
        if (_visible)
        {
            RebuildAllViews(preserveSelection: true);
        }
    }

    public void Dismiss()
    {
        if (!_visible) return;
        _dismissedAtMs = _captureMode ? null : NowMonotonicMs();
        _batch.EndRange();
        EndDockDrag();
        _visible = false;
        _captureMode = false;
        _isDockScrollingToStart = false;
        _ctrlHeld = false;
        DismissHoverPreview(suppressPointer: true);
        _previewWindow?.HidePreview();
        AppWindow.Hide();
    }

    public new void Close()
    {
        EndDockDrag();
        _closing = true;
        _visible = false;
        DismissHoverPreview(suppressPointer: true);
        _hoverMachine.Reset();
        _hoverPreviewWindow?.Close();
        _hoverPreviewWindow = null;
        _previewWindow?.Close();
        _previewWindow = null;
        base.Close();
    }

    private ClipboardItem? SelectedItem =>
        _selectedItemId is null ? null : _filteredItems.FirstOrDefault(i => i.Id == _selectedItemId);

    private void SyncModeVisibility()
    {
        _isDockScrollingToStart = false;
        ColumnHost.Visibility = _isDockMode ? Visibility.Collapsed : Visibility.Visible;
        DockHost.Visibility = _isDockMode ? Visibility.Visible : Visibility.Collapsed;
        UpdateDockJumpToStartVisibility();
        UpdateDockStatusToast();
    }

    private void OnDockRailScrollViewChanged(ScrollViewerViewChangedEventArgs e)
    {
        if (_dockDrag is { Moved: true } drag) PreviewDockDrag(drag);
        if (_isDockScrollingToStart)
        {
            if (!e.IsIntermediate ||
                DockRailScroll.HorizontalOffset <= DockHoverPreviewStateMachine.DockJumpToStartThresholdDip)
            {
                _isDockScrollingToStart = false;
                UpdateDockJumpToStartVisibility();
            }
            return;
        }

        UpdateDockJumpToStartVisibility();
    }

    private void UpdateDockJumpToStartVisibility(double? horizontalOffsetOverride = null)
    {
        double offset = horizontalOffsetOverride ?? DockRailScroll.HorizontalOffset;
        bool visible = DockHoverPreviewStateMachine.ShouldShowDockJumpToStart(
            offset,
            hasItems: _isDockMode && _filteredItems.Count > 0 && _dockDrag?.Moved != true);
        DockStartHost.Visibility = visible ? Visibility.Visible : Visibility.Collapsed;
    }

    private void ScrollToStart()
    {
        DismissHoverPreview(suppressPointer: true);
        if (_filteredItems.Count > 0) SelectItem(_filteredItems[0].Id);
        var scroll = _isDockMode ? DockRailScroll : ColumnScroll;
        if (_isDockMode)
        {
            _isDockScrollingToStart = DockRailScroll.HorizontalOffset > DockHoverPreviewStateMachine.DockJumpToStartThresholdDip;
            UpdateDockJumpToStartVisibility(horizontalOffsetOverride: 0);
        }
        scroll.ChangeView(0, 0, null, disableAnimation: !_isDockMode);
        FocusPanelSink();
    }

    private void ToggleLayout()
    {
        _suppressAutoDismissCount++;
        try
        {
            DismissHoverPreview(suppressPointer: true);
            _previewWindow?.HidePreview();
            _isDockMode = !_isDockMode;
            _host.SavePanelLayout(_isDockMode, _isGridMode);
            SyncModeVisibility();
            SyncSearchBoxesFromQuery();
            RebuildAllViews(preserveSelection: true);
            PositionWindow(atPointer: false);
            Activate();
            FocusPanelSink();
            if (_selectedItemId is { } id) SelectItem(id, scrollIntoView: true, followPreview: false);
        }
        finally
        {
            DispatcherQueue.TryEnqueue(() => _suppressAutoDismissCount = Math.Max(0, _suppressAutoDismissCount - 1));
        }
    }

    private void SetGridMode(bool grid)
    {
        if (_isGridMode == grid) return;
        _isGridMode = grid;
        _host.SavePanelLayout(_isDockMode, _isGridMode);
        RebuildToolClusters();
        RebuildCards(preserveSelection: true);
        FocusPanelSink();
        if (_selectedItemId is { } id) SelectItem(id, scrollIntoView: true, followPreview: false);
    }

    private void SelectFilter(Filter next)
    {
        if (_activeFilter.Key == next.Key) return;
        _activeFilter = next;
        RebuildFilterTabs();
        RefreshFilterResults();
    }

    private void RefreshFilterResults()
    {
        DismissHoverPreview(suppressPointer: true);
        RebuildCards(preserveSelection: false);
        RebuildFooterAndPeerPills();
        if (_previewWindow?.IsVisible == true)
        {
            if (SelectedItem is { } sel)
                _previewWindow.FollowItem(sel, GetCurrentWindowRect());
            else
                _previewWindow.HidePreview();
        }
    }

    private bool ValidateActiveFilter()
    {
        if (_activeFilter.ListId is not null && !_history.Lists.Any(l => l.Id == _activeFilter.ListId))
        {
            _activeFilter = AllFilter;
            return false;
        }
        return true;
    }

    private void OnSearchTextChanged(TextBox source)
    {
        if (_syncingSearch || source.Text == _query) return;
        SetQueryInternal(source.Text ?? "", source);
        RefreshFilterResults();
    }

    private void SetQueryInternal(string value, TextBox? source = null)
    {
        _query = value;
        SyncSearchBoxesFromQuery(except: source);
        UpdateSearchDecorations();
    }

    private void SyncSearchBoxesFromQuery(TextBox? except = null)
    {
        _syncingSearch = true;
        try
        {
            if (!ReferenceEquals(except, ColumnSearchBox) && ColumnSearchBox.Text != _query)
                ColumnSearchBox.Text = _query;
            if (!ReferenceEquals(except, DockSearchBox) && DockSearchBox.Text != _query)
                DockSearchBox.Text = _query;
        }
        finally
        {
            _syncingSearch = false;
        }
    }

    private void ClearSearch(bool clearFilter = false)
    {
        if (clearFilter)
        {
            _activeFilter = AllFilter;
            RebuildFilterTabs();
        }
        SetQueryInternal("");
        RefreshFilterResults();
        FocusPanelSink();
    }

    private void SetSearchFocused(bool focused)
    {
        _searchFocused = focused;
        UpdateSearchBorders();
    }

    private TextBox ActiveSearchBox => _isDockMode ? DockSearchBox : ColumnSearchBox;

    private void FocusSearchBox()
    {
        DismissHoverPreview(suppressPointer: true);
        _previewWindow?.HidePreview();
        var box = ActiveSearchBox;
        box.Focus(FocusState.Keyboard);
        box.Select(box.Text.Length, 0);
    }

    private void FocusPanelSink()
    {
        FocusSink.Focus(FocusState.Programmatic);
    }

    private void ReleaseInitialSearchFocus()
    {
        FocusPanelSink();
        DispatcherQueue.TryEnqueue(Microsoft.UI.Dispatching.DispatcherQueuePriority.Low, FocusPanelSink);
    }

    private void SelectItem(string itemId, bool scrollIntoView = false, bool followPreview = true, bool extending = false)
    {
        var previousId = _selectedItemId;
        _selectedItemId = itemId;
        if (extending)
        {
            _batch.Extend(_filteredItems, previousId, itemId);
            RefreshBatch();
        }
        else
        {
            _batch.EndRange();
            if (previousId is not null && previousId != itemId && _cardHandles.TryGetValue(previousId, out var previous))
                ApplyCardSelectionVisual(previous, previousId);
            if (_cardHandles.TryGetValue(itemId, out var current))
                ApplyCardSelectionVisual(current, itemId);
        }
        if (scrollIntoView && _cardHandles.TryGetValue(itemId, out var nextHandle))
        {
            nextHandle.CardBorder.StartBringIntoView(new BringIntoViewOptions { AnimationDesired = false });
        }

        UpdatePasteButtonState();
        if (followPreview && _previewWindow?.IsVisible == true && SelectedItem is { } selected)
        {
            _previewWindow.FollowItem(selected, GetCurrentWindowRect());
        }
    }

    // Only the explicit button makes plain clicks toggle items.
    private bool IsBatchMode => _multiSelectByClick || _batch.Count > 0;

    private void ToggleBatchMode()
    {
        _multiSelectByClick = !IsBatchMode;
        _batch.Clear();
        DismissHoverPreview(suppressPointer: true);
        FocusPanelSink();
        RefreshBatch();
    }

    private void ToggleChecked(string id)
    {
        if (!_batch.Add(id)) _batch.Remove(id);
        RefreshBatch();
    }

    private void RefreshBatch()
    {
        foreach (var (id, handle) in _cardHandles)
        {
            ApplyCardSelectionVisual(handle, id);
            int number = _batch.Number(id);
            if (handle.ShortcutBadge is not null)
                handle.ShortcutBadge.Visibility = IsBatchMode ? Visibility.Collapsed : Visibility.Visible;
            handle.OrderBadge.Visibility = IsBatchMode ? Visibility.Visible : Visibility.Collapsed;
            handle.OrderBadge.Background = DFTheme.Brush(number > 0 ? "DFAccentBrush" : "DFCardBackgroundBrush");
            ((TextBlock)handle.OrderBadge.Child).Text = number > 0 ? number.ToString() : "";
        }
        ColumnBatchButton.Content = DockBatchButton.Content = IsBatchMode ? "取消" : "多选";
        ColumnPasteButton.Content = BuildPrimaryPasteContent();
        DockPasteButton.Content = BuildPrimaryPasteContent();
        UpdatePasteButtonState();
    }

    private void CommitSelected(bool paste, bool plainText)
    {
        if (IsBatchMode && _batch.Count == 0) return;
        if (_batch.Count > 1)
        {
            var items = _batch.Resolve(_filteredItems);
            var target = _pasteTarget;
            Dismiss();
            _host.CommitBatch(items, paste, target);
            return;
        }
        var item = IsBatchMode ? _batch.Resolve(_filteredItems)[0] : SelectedItem;
        if (item is null) return;
        CommitItem(item, paste, plainText);
    }

    private void CommitItem(ClipboardItem item, bool paste, bool plainText)
    {
        DismissHoverPreview(suppressPointer: true);
        var target = _pasteTarget;
        Dismiss();
        _host.Commit(item, paste, plainText, target);
    }

    private ClipboardQuickPreviewWindow EnsurePreviewWindow()
    {
        _previewWindow ??= new ClipboardQuickPreviewWindow(
            _engine,
            onNavigate: key => HandleNavigationKey(key),
            onCommit: paste => CommitSelected(paste, plainText: false),
            onClosedByUser: () =>
            {
                if (_visible)
                {
                    Activate();
                    FocusPanelSink();
                }
            },
            onDeactivatedOutside: ScheduleAutoDismissCheck);
        return _previewWindow;
    }

    private void ToggleQuickPreview()
    {
        if (_hoverMachine.ActiveItemId is { } hoveredId)
        {
            DismissHoverPreview(suppressPointer: true);
            SelectItem(hoveredId, scrollIntoView: false, followPreview: false);
        }
        else
        {
            DismissHoverPreview(suppressPointer: true);
        }

        var item = SelectedItem;
        if (item is null) return;
        var preview = EnsurePreviewWindow();
        if (preview.IsVisible && preview.CurrentItemId == item.Id)
        {
            preview.HidePreview();
            Activate();
            FocusPanelSink();
        }
        else
        {
            preview.ShowItem(item, GetCurrentWindowRect(), _isDark, activateWindow: true);
        }
    }

    private void OpenQuickPreviewForItem(ClipboardItem item)
    {
        DismissHoverPreview(suppressPointer: true);
        SelectItem(item.Id, scrollIntoView: false, followPreview: false);
        EnsurePreviewWindow().ShowItem(item, GetCurrentWindowRect(), _isDark, activateWindow: true);
    }

    private bool CanShowDockHoverPreview() =>
        _isDockMode
        && _visible
        && !IsBatchMode
        && _dockDrag == null
        && !_captureMode
        && _suppressAutoDismissCount == 0
        && _previewWindow?.IsVisible != true;

    private ClipboardHoverPreviewWindow EnsureHoverPreviewWindow()
    {
        _hoverPreviewWindow ??= new ClipboardHoverPreviewWindow(
            _engine,
            onPointerHoverChanged: entered =>
            {
                if (entered)
                {
                    if (!CanShowDockHoverPreview())
                    {
                        DismissHoverPreview(suppressPointer: false);
                        return;
                    }
                    ExecuteHoverEffect(_hoverMachine.PointerEnteredPreview());
                }
                else
                {
                    ExecuteHoverEffect(_hoverMachine.PointerExitedPreview(NowMonotonicMs()));
                }
            });
        return _hoverPreviewWindow;
    }

    private bool ShouldAllowDockHoverPreview(string itemId)
    {
        var item = _filteredItems.FirstOrDefault(i => i.Id == itemId);
        if (item is null) return false;
        var effectiveKind = ClipboardPanelFormatting.EffectiveKind(item);
        if (effectiveKind is "image" or "link" or "file")
        {
            return true;
        }

        if (!_cardHandles.TryGetValue(itemId, out var handle) || handle.DockBodyTextBlock is null)
        {
            return true;
        }

        if (handle.DockBodyTextBlock.IsTextTrimmed)
        {
            return true;
        }

        var displayed = handle.DockBodyText ?? "";
        if (string.IsNullOrWhiteSpace(item.Preview))
        {
            return true;
        }

        bool maybeTruncatedInStore = (item.IsRemote && item.ByteCount == 0) ||
            item.Preview.EndsWith("…", StringComparison.Ordinal) ||
            item.ByteCount > System.Text.Encoding.UTF8.GetByteCount(displayed);
        if (maybeTruncatedInStore)
        {
            handle.DockFullTextMatchesPreview ??= DockHoverPreviewStateMachine.IsDockTextFullyDisplayed(
                displayed,
                _engine.GetHistoryText(item.Id),
                isTextTrimmed: false,
                requireFullTextMatch: true);
            return !handle.DockFullTextMatchesPreview.Value;
        }

        return !DockHoverPreviewStateMachine.IsDockTextFullyDisplayed(
            displayed,
            fullText: null,
            isTextTrimmed: false);
    }

    private void OnDockCardPointerEntered(string itemId)
    {
        if (!CanShowDockHoverPreview()) return;
        if (!ShouldAllowDockHoverPreview(itemId))
        {
            ExecuteHoverEffect(_hoverMachine.PointerEnteredNonPreviewCard(NowMonotonicMs()));
            return;
        }
        if (!GetCursorPos(out var cursor)) return;
        var effect = _hoverMachine.PointerEnteredCard(
            itemId,
            new DockHoverPoint(cursor.X, cursor.Y),
            NowMonotonicMs(),
            GetWindowDpiScale());
        ExecuteHoverEffect(effect);
    }

    private void OnDockCardPointerExited(string itemId)
    {
        if (!_isDockMode) return;
        ExecuteHoverEffect(_hoverMachine.PointerExitedCard(itemId, NowMonotonicMs()));
    }

    private void OnHoverPreviewTimerTick()
    {
        _hoverTimer.Stop();
        if (!CanShowDockHoverPreview())
        {
            DismissHoverPreview(suppressPointer: false);
            return;
        }
        ExecuteHoverEffect(_hoverMachine.TimerFired(NowMonotonicMs()));
    }

    private void ExecuteHoverEffect(DockHoverEffect effect)
    {
        switch (effect.Kind)
        {
            case DockHoverEffectKind.None:
                break;

            case DockHoverEffectKind.CancelTimer:
                _hoverTimer.Stop();
                break;

            case DockHoverEffectKind.ScheduleTimer:
                _hoverTimer.Stop();
                if (effect.DelayMs > 0)
                {
                    _hoverTimer.Interval = TimeSpan.FromMilliseconds(effect.DelayMs);
                    _hoverTimer.Start();
                }
                break;

            case DockHoverEffectKind.Show:
            case DockHoverEffectKind.SwitchTo:
                _hoverTimer.Stop();
                if (effect.ItemId is { } itemId)
                {
                    ShowOrSwitchHoverPreview(itemId);
                }
                break;

            case DockHoverEffectKind.Hide:
                _hoverTimer.Stop();
                _hoverPreviewWindow?.HidePreview();
                break;
        }
    }

    private void ShowOrSwitchHoverPreview(string itemId)
    {
        if (!CanShowDockHoverPreview())
        {
            DismissHoverPreview(suppressPointer: false);
            return;
        }

        var item = _filteredItems.FirstOrDefault(i => i.Id == itemId);
        if (item is null ||
            !_cardHandles.TryGetValue(itemId, out var handle) ||
            !TryGetCardScreenRect(handle.CardBorder, out var cardRect))
        {
            DismissHoverPreview(suppressPointer: false);
            return;
        }

        var dockRect = GetCurrentWindowRect();
        if (dockRect.Width <= 0 || dockRect.Height <= 0)
        {
            DismissHoverPreview(suppressPointer: false);
            return;
        }

        EnsureHoverPreviewWindow().ShowOrSwitch(item, cardRect, dockRect, _isDark, GetWindowDpiScale());
    }

    private void DismissHoverPreview(bool suppressPointer, bool preserveWarmWindow = false)
    {
        _hoverTimer.Stop();
        if (suppressPointer)
        {
            DockHoverPoint? point = GetCursorPos(out var cursor)
                ? new DockHoverPoint(cursor.X, cursor.Y)
                : null;
            var effect = _hoverMachine.DismissAndSuppress(point, NowMonotonicMs(), preserveWarmWindow);
            if (effect.Kind == DockHoverEffectKind.Hide || _hoverPreviewWindow?.IsVisible == true)
            {
                _hoverPreviewWindow?.HidePreview();
            }
        }
        else
        {
            _hoverMachine.Reset();
            _hoverPreviewWindow?.HidePreview();
        }
    }

    private bool TryGetCardScreenRect(Border card, out RectInt32 rect)
    {
        rect = default;
        if (card.ActualWidth <= 0 || card.ActualHeight <= 0 || Root.XamlRoot is null) return false;
        try
        {
            var transform = card.TransformToVisual(Root);
            var topLeft = transform.TransformPoint(new global::Windows.Foundation.Point(0, 0));
            double dpiScale = GetWindowDpiScale();
            var winPos = AppWindow.Position;
            int x = winPos.X + (int)Math.Round(topLeft.X * dpiScale);
            int y = winPos.Y + (int)Math.Round(topLeft.Y * dpiScale);
            int w = Math.Max(1, (int)Math.Round(card.ActualWidth * dpiScale));
            int h = Math.Max(1, (int)Math.Round(card.ActualHeight * dpiScale));
            rect = new RectInt32(x, y, w, h);
            return true;
        }
        catch
        {
            return false;
        }
    }

    private double GetWindowDpiScale() => Math.Max(1.0, GetDpiForWindow(_hwnd) / 96.0);

    private static long NowMonotonicMs() => Environment.TickCount64;

    private void ScheduleAutoDismissCheck()
    {
        if (!_visible || _captureMode || _suppressAutoDismissCount > 0) return;
        _ = Task.Run(async () =>
        {
            await Task.Delay(55);
            DispatcherQueue.TryEnqueue(() =>
            {
                if (!_visible || _captureMode || _suppressAutoDismissCount > 0) return;
                if (_dockDrag != null) return;
                var fg = GetForegroundWindow();
                if (fg == _hwnd) return;
                if (_previewWindow is { IsVisible: true } && fg == _previewWindow.Handle) return;
                if (_hoverPreviewWindow is { IsVisible: true } && fg == _hoverPreviewWindow.Handle) return;
                Dismiss();
            });
        });
    }

    // MARK: - Keyboard Contract (macOS HistoryPanelController Parity)

    private void OnPreviewKeyDown(object sender, KeyRoutedEventArgs e)
    {
        if (_dockDrag != null)
        {
            if (e.Key == VirtualKey.Escape) EndDockDrag();
            e.Handled = true;
            return;
        }
        if (e.Key == VirtualKey.Control && !_ctrlHeld)
        {
            _ctrlHeld = true;
            RefreshShortcutBadgeOpacities();
        }

        if (_suppressAutoDismissCount > 0) return;

        var focused = FocusManager.GetFocusedElement(Root.XamlRoot);
        bool inSearch = ReferenceEquals(focused, ColumnSearchBox) || ReferenceEquals(focused, DockSearchBox);
        bool ctrl = IsKeyDown(VirtualKey.Control);
        bool alt = IsKeyDown(VirtualKey.Menu);
        bool shift = IsKeyDown(VirtualKey.Shift);

        // Ctrl + F focuses search box
        if (e.Key == VirtualKey.F && ctrl && !alt && !shift)
        {
            FocusSearchBox();
            e.Handled = true;
            return;
        }

        // Ctrl + 1..9 quick paste (matches macOS Cmd+1..9)
        if (ctrl && !alt && !shift && !IsBatchMode)
        {
            int digit = e.Key switch
            {
                >= VirtualKey.Number1 and <= VirtualKey.Number9 => (int)e.Key - (int)VirtualKey.Number1,
                >= VirtualKey.NumberPad1 and <= VirtualKey.NumberPad9 => (int)e.Key - (int)VirtualKey.NumberPad1,
                _ => -1,
            };
            if (digit >= 0 && digit < _filteredItems.Count)
            {
                var target = _filteredItems[digit];
                SelectItem(target.Id, scrollIntoView: false, followPreview: false);
                CommitItem(target, paste: true, plainText: false);
                e.Handled = true;
                return;
            }
        }

        // Ctrl + C copies selected item (unless user has selected text in Search box)
        if (e.Key == VirtualKey.C && ctrl && !alt && !shift)
        {
            if (inSearch && !string.IsNullOrEmpty(ActiveSearchBox.SelectedText)) return;
            if (SelectedItem is not null)
            {
                CommitSelected(paste: false, plainText: false);
                e.Handled = true;
                return;
            }
        }

        if (e.Key == VirtualKey.Enter && shift && !ctrl && !alt && !IsBatchMode &&
            SelectedItem is { } textItem && textItem.Kind != "image" && !string.IsNullOrEmpty(textItem.TextPath))
        {
            CommitItem(textItem, paste: true, plainText: true);
            e.Handled = true;
            return;
        }

        // Enter pastes; Alt+Enter copies without pasting
        if (e.Key == VirtualKey.Enter && !ctrl && !shift)
        {
            if (SelectedItem is not null)
            {
                CommitSelected(paste: !alt, plainText: false);
                e.Handled = true;
            }
            return;
        }

        if (shift && !ctrl && !alt && !inSearch &&
            e.Key is (VirtualKey.Up or VirtualKey.Down or VirtualKey.Left or VirtualKey.Right))
        {
            e.Handled = HandleNavigationKey(e.Key, extending: true);
            return;
        }
        if (ctrl || alt || shift) return;

        // Space toggles Quick Preview when search isn't focused
        if (e.Key == VirtualKey.Space)
        {
            if (inSearch) return;
            if (IsBatchMode && SelectedItem is { } current) ToggleChecked(current.Id);
            else ToggleQuickPreview();
            e.Handled = true;
            return;
        }

        // Esc layered dismiss: Quick Preview -> Hover Preview -> Search -> Filter -> Close panel
        if (e.Key == VirtualKey.Escape)
        {
            if (_previewWindow?.IsVisible == true)
            {
                _previewWindow.HidePreview();
                FocusPanelSink();
            }
            else if (_hoverPreviewWindow?.IsVisible == true || _hoverMachine.ActiveItemId is not null)
            {
                DismissHoverPreview(suppressPointer: true);
                FocusPanelSink();
            }
            else if (IsBatchMode)
            {
                ToggleBatchMode();
            }
            else if (!string.IsNullOrEmpty(_query))
            {
                ClearSearch();
            }
            else if (_activeFilter.Key != AllFilter.Key)
            {
                SelectFilter(AllFilter);
                FocusPanelSink();
            }
            else
            {
                Dismiss();
            }
            e.Handled = true;
            return;
        }

        // Backspace / Delete removes selected item (when not typing in search)
        if (e.Key is VirtualKey.Delete or VirtualKey.Back)
        {
            if (inSearch) return;
            if (SelectedItem is { } target)
            {
                _ = RequestDeleteItemAsync(target);
                e.Handled = true;
            }
            return;
        }

        // Arrow navigation
        if (e.Key is VirtualKey.Up or VirtualKey.Down or VirtualKey.Left or VirtualKey.Right)
        {
            if (inSearch && e.Key is VirtualKey.Left or VirtualKey.Right) return;
            if (HandleNavigationKey(e.Key))
            {
                if (inSearch) FocusPanelSink();
                e.Handled = true;
            }
        }
    }

    private void OnPreviewKeyUp(object sender, KeyRoutedEventArgs e)
    {
        if (e.Key == VirtualKey.Control && _ctrlHeld)
        {
            _ctrlHeld = false;
            RefreshShortcutBadgeOpacities();
        }
    }

    private void OnCharacterReceived(UIElement sender, CharacterReceivedRoutedEventArgs e)
    {
        if (_dockDrag != null || _suppressAutoDismissCount > 0) return;
        var focused = FocusManager.GetFocusedElement(Root.XamlRoot);
        if (ReferenceEquals(focused, ColumnSearchBox) || ReferenceEquals(focused, DockSearchBox)) return;
        if (IsKeyDown(VirtualKey.Control) || IsKeyDown(VirtualKey.Menu)) return;

        int ch = e.Character;
        if (ch < 0x21 || ch > 0x10ffff || ch is >= 0x7f and <= 0x9f or >= 0xd800 and <= 0xdfff) return;

        DismissHoverPreview(suppressPointer: true);
        _previewWindow?.HidePreview();
        var box = ActiveSearchBox;
        box.Focus(FocusState.Keyboard);
        box.Text += char.ConvertFromUtf32(ch);
        box.Select(box.Text.Length, 0);
        e.Handled = true;
    }

    private bool HandleNavigationKey(VirtualKey key, bool extending = false)
    {
        if (_filteredItems.Count == 0) return false;
        DismissHoverPreview(suppressPointer: true);

        if (_isDockMode)
        {
            if (key is not (VirtualKey.Left or VirtualKey.Right)) return false;
            int idx = _filteredItems.FindIndex(i => i.Id == _selectedItemId);
            int next = idx < 0 ? 0 : Math.Clamp(idx + (key == VirtualKey.Right ? 1 : -1), 0, _filteredItems.Count - 1);
            SelectItem(_filteredItems[next].Id, scrollIntoView: true, extending: extending);
            return true;
        }

        if (_isGridMode)
        {
            var nextId = ClipboardPanelFormatting.NavigateMasonry(_masonryColumns, _selectedItemId, key);
            if (nextId is not null)
            {
                SelectItem(nextId, scrollIntoView: true, extending: extending);
                return true;
            }
            return false;
        }

        if (key is not (VirtualKey.Up or VirtualKey.Down)) return false;
        int cur = _filteredItems.FindIndex(i => i.Id == _selectedItemId);
        int targetIdx = cur < 0 ? 0 : Math.Clamp(cur + (key == VirtualKey.Down ? 1 : -1), 0, _filteredItems.Count - 1);
        SelectItem(_filteredItems[targetIdx].Id, scrollIntoView: true, extending: extending);
        return true;
    }

    private sealed record DockDrag(Border Card, uint PointerId, int From, double StartX, double StartRowX)
    {
        public bool Moved { get; set; }
        public bool NeedsRefresh { get; set; }
        public int To { get; set; } = From;
        public global::Windows.Foundation.Point Position { get; set; }
    }

    private DockDrag? BeginDockDrag(Border card, int index, PointerRoutedEventArgs e)
    {
        var point = e.GetCurrentPoint(DockDropZone);
        if (_dockDrag != null || !point.Properties.IsLeftButtonPressed || !card.CapturePointer(e.Pointer))
            return null;
        _dockDrag = new DockDrag(card, e.Pointer.PointerId, index, point.Position.X,
            e.GetCurrentPoint(DockCardsRow).Position.X);
        e.Handled = true;
        DismissHoverPreview(suppressPointer: true);
        return _dockDrag;
    }

    private void TrackDockDrag(PointerRoutedEventArgs e, bool release)
    {
        if (_dockDrag is not { } drag || drag.PointerId != e.Pointer.PointerId) return;
        var point = e.GetCurrentPoint(DockDropZone);
        drag.Position = point.Position;
        if (!drag.Moved)
        {
            if (Math.Abs(drag.Position.X - drag.StartX) < 5)
            {
                if (release) EndDockDrag();
                return;
            }
            drag.Moved = true;
            Canvas.SetZIndex(drag.Card, 1);
            drag.Card.Opacity = 0.82;
            UpdateDockJumpToStartVisibility();
        }
        e.Handled = true;
        bool inside = PreviewDockDrag(drag);
        if (release)
        {
            EndDockDrag(commit: true);
            return;
        }

        if (!inside) return;
        double pointer = drag.Position.X;
        double width = DockDropZone.ActualWidth;
        double delta = pointer < 36 ? -24 : pointer > width - 36 ? 24 : 0;
        long now = NowMonotonicMs();
        if (delta != 0 && now - _lastDockDragScrollMs >= 30)
        {
            _lastDockDragScrollMs = now;
            DockRailScroll.ChangeView(Math.Clamp(DockRailScroll.HorizontalOffset + delta, 0,
                DockRailScroll.ScrollableWidth), null, null, disableAnimation: true);
        }
    }

    private bool PreviewDockDrag(DockDrag drag)
    {
        // Use the stationary row, not a card that has already moved under the pointer.
        var point = drag.Position;
        double x = DockDropZone.TransformToVisual(DockCardsRow).TransformPoint(point).X;
        double gap = DockCardsRow.Spacing;
        double step = DockCardWidth + gap;
        bool inside = point.X >= 0 && point.X <= DockDropZone.ActualWidth &&
            point.Y >= 0 && point.Y <= DockDropZone.ActualHeight;
        int to = inside ? Math.Clamp((int)((x + gap / 2) / step), 0, _filteredItems.Count - 1) : drag.From;
        ShiftDockCards(drag, to);
        drag.Card.Translation = new((float)(x - drag.StartRowX), -2, 0);
        DockDropMarker.Translation = new((float)(point.X - x + to * step), 0, 0);
        DockDropMarker.Visibility = inside ? Visibility.Visible : Visibility.Collapsed;
        return inside;
    }

    private void ShiftDockCards(DockDrag drag, int to)
    {
        if (drag.To == to) return;
        float step = (float)(DockCardWidth + DockCardsRow.Spacing);
        for (int i = Math.Min(drag.To, to); i <= Math.Max(drag.To, to); i++)
        {
            if (i == drag.From) continue;
            float dx = i < drag.From && i >= to ? step : i > drag.From && i <= to ? -step : 0;
            DockCardsRow.Children[i].Translation = new(dx, 0, 0);
        }
        drag.To = to;
    }

    private void CancelDockPointer(PointerRoutedEventArgs e)
    {
        if (_dockDrag?.PointerId == e.Pointer.PointerId) EndDockDrag();
    }

    private void EndDockDrag(bool commit = false)
    {
        if (_dockDrag is not { } drag) return;
        _dockDrag = null;
        drag.Card.ReleasePointerCaptures();
        var visible = _filteredItems;
        int to = drag.To;
        if (drag.Moved)
        {
            ShiftDockCards(drag, drag.From);
            drag.Card.Translation = default;
            drag.Card.Opacity = 1;
            Canvas.SetZIndex(drag.Card, 0);
            DockDropMarker.Visibility = Visibility.Collapsed;
            UpdateDockJumpToStartVisibility();
            DismissHoverPreview(suppressPointer: true);
        }
        if (commit && to != drag.From)
        {
            var id = visible[drag.From].Id;
            _host.CardOrder.Move(visible, drag.From, to, _activeFilter.ListId);
            SelectItem(id, scrollIntoView: true, followPreview: false);
            FocusPanelSink();
        }
        // A successful move already rebuilt both windows through HistoryOrderChanged.
        if (drag.NeedsRefresh && ReferenceEquals(visible, _filteredItems)) RebuildCards(preserveSelection: true);
    }

    private void OnHorizontalWheelScroll(object sender, PointerRoutedEventArgs e)
    {
        if (sender is not ScrollViewer sv || sv.ScrollableWidth <= 0.5) return;
        var props = e.GetCurrentPoint(sv).Properties;
        int delta = props.MouseWheelDelta;
        if (delta == 0) return;

        DismissHoverPreview(suppressPointer: true);
        if (ReferenceEquals(sv, DockRailScroll))
        {
            _isDockScrollingToStart = false;
        }

        // Vertical wheel translates cleanly to horizontal scroll (macOS forwardWheelToHorizontal parity).
        double step = props.IsHorizontalMouseWheel ? delta : -delta;
        double target = Math.Clamp(sv.HorizontalOffset + step * 0.85, 0, sv.ScrollableWidth);
        sv.ChangeView(target, null, null, disableAnimation: false);
        e.Handled = true;
    }

    // MARK: - Positioning (Vertical at Pointer / In-Place, Dock at Bottom Full-Width)

    private void PositionWindow(bool atPointer, bool centerForCapture = false)
    {
        PointInt32 anchorPoint;
        if (atPointer && GetCursorPos(out var cursor))
        {
            anchorPoint = cursor;
        }
        else
        {
            var rect = GetCurrentWindowRect();
            anchorPoint = rect.Width > 0
                ? new PointInt32(rect.X + rect.Width / 2, rect.Y + rect.Height / 2)
                : new PointInt32(100, 100);
        }

        var area = DisplayArea.GetFromPoint(anchorPoint, DisplayAreaFallback.Nearest).WorkArea;
        // Move briefly into target monitor so GetDpiForWindow returns the exact monitor DPI.
        AppWindow.Move(new PointInt32(area.X + 16, area.Y + 16));
        var dpiScale = Math.Max(1.0, GetDpiForWindow(_hwnd) / 96.0);
        var margin = (int)Math.Round(8 * dpiScale);

        if (_isDockMode)
        {
            int dockW = Math.Max(1, area.Width - margin * 2);
            int dockH = Math.Min((int)Math.Round(DockHeight * dpiScale), Math.Max(220, area.Height - margin * 2));
            int x = area.X + (area.Width - dockW) / 2;
            int y = area.Y + area.Height - dockH - margin;
            AppWindow.MoveAndResize(new RectInt32(x, Math.Max(area.Y + margin, y), dockW, dockH));
            return;
        }

        int width = Math.Min((int)Math.Round(VerticalWidth * dpiScale), Math.Max(1, area.Width - margin * 2));
        double logicalWorkH = area.Height / dpiScale;
        double logicalHeight = Math.Min(VerticalMaxHeight, Math.Max(VerticalMinHeight, logicalWorkH - 40));
        int height = Math.Min((int)Math.Round(logicalHeight * dpiScale), Math.Max(280, area.Height - margin * 2));

        int vx, vy;
        if (centerForCapture)
        {
            vx = area.X + (area.Width - width) / 2;
            vy = area.Y + (area.Height - height) / 2;
        }
        else if (atPointer)
        {
            int offset = (int)Math.Round(12 * dpiScale);
            vx = anchorPoint.X + offset + width <= area.X + area.Width - margin
                ? anchorPoint.X + offset
                : anchorPoint.X - width - offset;
            vy = anchorPoint.Y - (int)Math.Round(16 * dpiScale);
        }
        else
        {
            // Vertical in-place (switched from Dock): right edge of current monitor (macOS applyVerticalInPlaceFrame).
            vx = area.X + area.Width - width - margin;
            vy = area.Y + margin;
        }

        vx = Math.Clamp(vx, area.X + margin, Math.Max(area.X + margin, area.X + area.Width - width - margin));
        vy = Math.Clamp(vy, area.Y + margin, Math.Max(area.Y + margin, area.Y + area.Height - height - margin));
        AppWindow.MoveAndResize(new RectInt32(vx, vy, width, height));
    }

    private RectInt32 GetCurrentWindowRect()
    {
        var pos = AppWindow.Position;
        var size = AppWindow.Size;
        return new RectInt32(pos.X, pos.Y, size.Width, size.Height);
    }

    private static string? ResolveWindowAppName(IntPtr hwnd)
    {
        if (hwnd == IntPtr.Zero) return null;
        try
        {
            _ = GetWindowThreadProcessId(hwnd, out uint pid);
            if (pid == 0 || pid == (uint)Environment.ProcessId) return null;
            using var proc = Process.GetProcessById((int)pid);
            try
            {
                var desc = proc.MainModule?.FileVersionInfo?.FileDescription?.Trim();
                if (!string.IsNullOrWhiteSpace(desc) && desc.Length <= 32) return desc;
            }
            catch { }
            if (!string.IsNullOrWhiteSpace(proc.ProcessName)) return proc.ProcessName;
        }
        catch { }
        return null;
    }

    private static bool IsKeyDown(VirtualKey key) =>
        (InputKeyboardSource.GetKeyStateForCurrentThread(key) & global::Windows.UI.Core.CoreVirtualKeyStates.Down) != 0;

    private sealed record Filter(
        string Key,
        string Label,
        DFIconKind Icon,
        string? Kind = null,
        bool FavoritesOnly = false,
        string? ListId = null)
    {
        public bool Matches(ClipboardItem item) =>
            (Kind is null || item.Kind == Kind) &&
            (!FavoritesOnly || item.Favorite) &&
            (ListId is null || item.ListIds.Contains(ListId));
    }

    private sealed class CardVisualHandle
    {
        public required Border CardBorder { get; init; }
        public required Border SelectionWash { get; init; }
        public required Border OrderBadge { get; init; }
        public Border? ShortcutBadge { get; init; }
        public TextBlock? ShortcutText { get; init; }
        public TextBlock? DockBodyTextBlock { get; init; }
        public string? DockBodyText { get; init; }
        public bool? DockFullTextMatchesPreview { get; set; }
        public bool IsHovering { get; set; }
    }

    [DllImport("user32.dll")] private static extern IntPtr GetForegroundWindow();
    [DllImport("user32.dll")] private static extern bool GetCursorPos(out PointInt32 point);
    [DllImport("user32.dll")] private static extern uint GetDpiForWindow(IntPtr hwnd);
    [DllImport("user32.dll")] private static extern uint GetWindowThreadProcessId(IntPtr hWnd, out uint lpdwProcessId);
    [DllImport("user32.dll", EntryPoint = "GetWindowLongPtrW")] private static extern nint GetWindowLongPtr(IntPtr hWnd, int nIndex);
    [DllImport("user32.dll", EntryPoint = "SetWindowLongPtrW")] private static extern nint SetWindowLongPtr(IntPtr hWnd, int nIndex, nint dwNewLong);
    [DllImport("dwmapi.dll")] private static extern int DwmSetWindowAttribute(IntPtr hwnd, uint dwAttribute, ref uint pvAttribute, int cbAttribute);
}
