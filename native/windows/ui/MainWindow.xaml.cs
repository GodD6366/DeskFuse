using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.Linq;
using System.Runtime.InteropServices;
using System.Text.Json;
using System.Threading.Tasks;
using Microsoft.UI;
using Microsoft.UI.Dispatching;
using Microsoft.UI.Windowing;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Media.Imaging;
using Windows.ApplicationModel.DataTransfer;
using Windows.Graphics;
using Windows.Graphics.Imaging;
using Windows.Storage;
using Windows.Storage.Pickers;
using Windows.System;
using Windows.UI;
using WinRT.Interop;
using DispatcherQueuePriority = Microsoft.UI.Dispatching.DispatcherQueuePriority;

namespace DeskFuse.Windows;

public sealed partial class MainWindow : Window, IAppShell
{
    private const uint WmQueryEndSession = 0x0011;
    private const uint WmEndSession = 0x0016;
    private const uint WmSetIcon = 0x0080;
    private const uint ImageIcon = 1;
    private const uint LrLoadFromFile = 0x00000010;
    private const int SmCxIcon = 11;
    private const int SmCxSmIcon = 49;
    private const int GwlWndProc = -4;

    // Logical (DIP) minimum window bounds: accommodates 212 DIP sidebar + titlebar controls
    // + >=48 DIP drag region + truncated title while fitting within 1080p@200% (960x492 DIP work area).
    private const int MinWindowLogicalWidth = 780;
    private const int MinWindowLogicalHeight = 480;

    private readonly NativeBridge _engine;
    private readonly LayoutProjectionOverlay? _layoutProjection;
    private readonly IntPtr _hwnd;
    private readonly AppWindow _appWindow;
    private readonly Microsoft.UI.Dispatching.DispatcherQueueTimer _pollTimer;
    private readonly Microsoft.UI.Dispatching.DispatcherQueueTimer _remoteTimer;
    private readonly Microsoft.UI.Dispatching.DispatcherQueueTimer _toastTimer;
    private readonly string? _captureDir;
    private readonly string? _capturePanelDir;
    private readonly Dictionary<NavPage, FrameworkElement> _pages = new();
    private readonly Dictionary<NavPage, (bool Active, bool Dark, string? Detail)> _navAppearance = new();
    private readonly List<(NavPage Page, SettingsTab Tab)> _backStack = new();
    private readonly List<(NavPage Page, SettingsTab Tab)> _forwardStack = new();

    private WndProcDelegate? _wndProcDelegate;
    private IntPtr _prevWndProc = IntPtr.Zero;
    private IntPtr _hIconBig = IntPtr.Zero;
    private IntPtr _hIconSmall = IntPtr.Zero;
    private FileShelfCluster? _shelf;
    private ShelfDragShakeMonitor? _shake;
    private ulong _shelfRevealSerial;
    private ulong _shelfHideSerial;
    private bool _shelfEnabled;
    private bool? _pendingShelfEnabled;
    private TrayIconController? _trayIcon;
    private volatile bool _allowRealClose;

    private NavPage _currentPage = NavPage.Clipboard;
    private readonly Microsoft.UI.Dispatching.DispatcherQueueTimer _retentionTimer;
    private SettingsTab _settingsTab = SettingsTab.General;
    private bool _sidebarVisible = true;
    private bool _isNavigatingHistory;
    private string _themePreference = "system";
    private ulong _lastStateRevision;
    private string _lastStateSignature = "";
    private long _lastHistoryRevision = -1;
    private ClipboardItem? _quickPreviewItem;
    private Control? _beforeOverlay;
    private Action<EngineState>? _pairDialogStateListener;
    private ContentDialog? _activePairDialog;
    private bool _incomingPairDialogOpen;
    private bool _historyCleanupOpen;
    private string _promptedPairContextHex = "";
    private XamlRoot? _trackedXamlRoot;
    private double _lastRasterizationScale;
    private bool _titleBarRegionRefreshQueued;

    public NativeBridge Engine => _engine;
    public EngineState CurrentState { get; private set; } = new();
    public ClipboardHistoryData CurrentHistory { get; private set; } = new();
    public IntPtr WindowHandle => _hwnd;
    public string ThemePreference => _themePreference;

    public MainWindow(string[] cmdArgs, bool integrateExplorer = true)
    {
        InitializeComponent();

        string? dataDirOverride = null;
        foreach (var arg in cmdArgs)
        {
            if (arg.StartsWith("--data-dir=", StringComparison.OrdinalIgnoreCase))
                dataDirOverride = arg["--data-dir=".Length..].Trim('"');
            else if (arg.StartsWith("--capture-dir=", StringComparison.OrdinalIgnoreCase))
                _captureDir = arg["--capture-dir=".Length..].Trim('"');
            else if (arg.StartsWith("--capture-panel-dir=", StringComparison.OrdinalIgnoreCase))
                _capturePanelDir = arg["--capture-panel-dir=".Length..].Trim('"');
        }

        var effectiveDataDir = ResolveEffectiveDataDirectory(dataDirOverride);
        bool hadExistingInstall = HasExistingInstallState(effectiveDataDir);

        _engine = new NativeBridge(dataDirOverride);

        _hwnd = WindowNative.GetWindowHandle(this);
        var windowId = Win32Interop.GetWindowIdFromWindow(_hwnd);
        _appWindow = AppWindow.GetFromWindowId(windowId);

        Title = "DeskFuse";
        TrySetWindowIcon();
        ConfigureTitleBar();
        ConfigureInitialBounds();
        InstallWndProcHook();
        _appWindow.Closing += OnAppWindowClosing;
        bool isCaptureMode = !string.IsNullOrWhiteSpace(_captureDir) || !string.IsNullOrWhiteSpace(_capturePanelDir);
        if (!isCaptureMode)
        {
            _trayIcon = new TrayIconController(
                _hwnd,
                onOpen: () => DispatcherQueue.TryEnqueue(BringToFront),
                onNavigate: page => DispatcherQueue.TryEnqueue(() => Navigate(page)),
                onClipboardHistory: previous => DispatcherQueue.TryEnqueue(() => ToggleClipboardHistory(previous)),
                onShelf: () => DispatcherQueue.TryEnqueue(RevealLocalShelf),
                onFeedback: () => DispatcherQueue.TryEnqueue(() => DeskFuseSupport.OpenFeedback(this)),
                onExit: () => DispatcherQueue.TryEnqueue(RequestExit));
        }

        CurrentState = _engine.GetState();
        ApplyFileShelfAvailability(CurrentState.FileShelfEnabled, CurrentState.GameActive);
        _cardOrder = new HistoryCardOrder(() => CurrentHistory, HistoryOrderChanged);
        LoadUiPreferences(dataDirOverride, hadExistingInstall, persistInitialDefault: !isCaptureMode);
        if (integrateExplorer && !isCaptureMode && string.IsNullOrEmpty(dataDirOverride) &&
            string.IsNullOrWhiteSpace(Environment.GetEnvironmentVariable("DESKFUSE_DATA_DIR")))
        {
            _explorer = new ExplorerMenu(DispatcherQueue, HandleExplorerAction);
            _explorer.Update(CurrentState, _shelfEnabled, PasteAsFileEnabled);
            _observingClipboard = _prevWndProc != 0 && AddClipboardFormatListener(_hwnd);
        }
        if (!isCaptureMode)
        {
            _pointerTrail = new PointerTrail(DispatcherQueue,
                () => CurrentState.Controlling || _shelf?.Dragging == true, PointerTrailMode, PointerTrailDurationMs);
            _pointerTrail.SetPaused(CurrentState.GameActive);
            _layoutProjection = new LayoutProjectionOverlay(DispatcherQueue, _engine);
            _layoutProjection.UpdateState(CurrentState);
            ApplyHistoryHotkey();
        }
        ApplyThemeVisuals();
        BuildPages();
        Activated += (_, args) =>
        {
            if (args.WindowActivationState == WindowActivationState.Deactivated) CancelLayoutEdit();
        };
        BuildPageMenus();
        InitializeUpdater(isCaptureMode);
        NavigateInternal(NavPage.Clipboard, recordHistory: false);

        _retentionTimer = DispatcherQueue.CreateTimer();
        _retentionTimer.Interval = TimeSpan.FromHours(1);
        _retentionTimer.Tick += (_, _) => _engine.ApplyHistoryRetention(HistoryDays, HistoryCapacityMiB);
        if (!isCaptureMode) _retentionTimer.Start();

        _pollTimer = DispatcherQueue.CreateTimer();
        _pollTimer.Interval = TimeSpan.FromMilliseconds(250);
        _pollTimer.Tick += (_, _) => PollEngine();
        _pollTimer.Start();

        _remoteTimer = DispatcherQueue.CreateTimer();
        _remoteTimer.Interval = TimeSpan.FromMilliseconds(16);
        _remoteTimer.Tick += (_, _) =>
        {
            if (!_engine.PumpRemoteDesktop())
            {
                _remoteTimer.Stop();
            }
        };

        _toastTimer = DispatcherQueue.CreateTimer();
        _toastTimer.Interval = TimeSpan.FromMilliseconds(2200);
        _toastTimer.Tick += (_, _) =>
        {
            _toastTimer.Stop();
            ToastBanner.Visibility = Visibility.Collapsed;
        };

        RootGrid.ActualThemeChanged += RootThemeChanged;
        Closed += OnWindowClosed;
        RootGrid.Loaded += OnRootLoaded;
        _powerEnabled = !isCaptureMode;
        if (!ApplyAwakeMode(KeepAwakeMode)) ShowToast("保持唤醒失败，请检查系统电源设置");

        PollEngine();
    }

    private void OnRootLoaded(object sender, RoutedEventArgs e)
    {
        RootGrid.Loaded -= OnRootLoaded;

        if (RootGrid.XamlRoot is { } xamlRoot)
        {
            _trackedXamlRoot = xamlRoot;
            _lastRasterizationScale = xamlRoot.RasterizationScale;
            xamlRoot.Changed += OnXamlRootChanged;
        }

        UpdateMinimumWindowSize();
        SyncTitleBarPaddingAndRegions();
        DispatcherQueue.TryEnqueue(DispatcherQueuePriority.Low, SyncTitleBarPaddingAndRegions);

        if (!string.IsNullOrWhiteSpace(_captureDir))
        {
            _ = RunCaptureSuiteAsync(_captureDir);
        }
        else if (!string.IsNullOrWhiteSpace(_capturePanelDir))
        {
            _ = RunCapturePanelSuiteAsync(_capturePanelDir);
        }
    }

    private void OnXamlRootChanged(XamlRoot sender, XamlRootChangedEventArgs args)
    {
        var scale = sender.RasterizationScale;
        if (Math.Abs(scale - _lastRasterizationScale) > 0.001)
        {
            _lastRasterizationScale = scale;
            UpdateMinimumWindowSize();
            SyncTitleBarPaddingAndRegions();
            DispatcherQueue.TryEnqueue(DispatcherQueuePriority.Low, SyncTitleBarPaddingAndRegions);
        }
    }

    private void TrySetWindowIcon()
    {
        try
        {
            var icoPath = Path.Combine(AppContext.BaseDirectory, "Assets", "DeskFuse.ico");
            if (!File.Exists(icoPath)) return;

            _appWindow.SetIcon(icoPath);

            var dpi = GetDpiForWindow(_hwnd);
            if (dpi == 0) dpi = 96;
            var bigSize = GetSystemMetricsForDpi(SmCxIcon, dpi);
            var smallSize = GetSystemMetricsForDpi(SmCxSmIcon, dpi);
            if (bigSize <= 0) bigSize = 32;
            if (smallSize <= 0) smallSize = 16;

            var oldBig = _hIconBig;
            var oldSmall = _hIconSmall;
            _hIconBig = LoadImageW(IntPtr.Zero, icoPath, ImageIcon, bigSize, bigSize, LrLoadFromFile);
            _hIconSmall = LoadImageW(IntPtr.Zero, icoPath, ImageIcon, smallSize, smallSize, LrLoadFromFile);

            if (_hIconBig != IntPtr.Zero) SendMessageW(_hwnd, WmSetIcon, (IntPtr)1, _hIconBig);
            if (_hIconSmall != IntPtr.Zero) SendMessageW(_hwnd, WmSetIcon, IntPtr.Zero, _hIconSmall);

            if (oldBig != IntPtr.Zero) DestroyIcon(oldBig);
            if (oldSmall != IntPtr.Zero) DestroyIcon(oldSmall);
        }
        catch { }
    }

    private double GetWindowDpiScale()
    {
        var dpi = GetDpiForWindow(_hwnd);
        return dpi > 0 ? dpi / 96.0 : 1.0;
    }

    private void ConfigureTitleBar()
    {
        ExtendsContentIntoTitleBar = true;
        SetTitleBar(AppTitleBar);
        if (AppWindowTitleBar.IsCustomizationSupported())
        {
            var tb = _appWindow.TitleBar;
            tb.ExtendsContentIntoTitleBar = true;
            tb.PreferredHeightOption = TitleBarHeightOption.Tall;
            tb.ButtonBackgroundColor = Colors.Transparent;
            tb.ButtonInactiveBackgroundColor = Colors.Transparent;
        }
    }

    private void UpdateMinimumWindowSize()
    {
        if (_appWindow.Presenter is OverlappedPresenter presenter)
        {
            var scale = GetWindowDpiScale();
            presenter.PreferredMinimumWidth = (int)Math.Round(MinWindowLogicalWidth * scale);
            presenter.PreferredMinimumHeight = (int)Math.Round(MinWindowLogicalHeight * scale);
        }
    }

    private void SyncTitleBarPaddingAndRegions()
    {
        if (AppTitleBar.XamlRoot is null) return;
        if (_appWindow.Presenter is OverlappedPresenter presenter &&
            presenter.State == OverlappedPresenterState.Minimized)
        {
            return;
        }

        if (AppWindowTitleBar.IsCustomizationSupported() &&
            VisualTreeHelper.GetChildrenCount(AppTitleBar) > 0 &&
            VisualTreeHelper.GetChild(AppTitleBar, 0) is Grid layoutRoot)
        {
            var scale = AppTitleBar.XamlRoot.RasterizationScale;
            if (scale <= 0) scale = GetWindowDpiScale();
            if (scale <= 0) scale = 1.0;

            var tb = _appWindow.TitleBar;
            bool rtl = AppTitleBar.FlowDirection == FlowDirection.RightToLeft;
            int leftInsetPx = rtl ? tb.RightInset : tb.LeftInset;
            int rightInsetPx = rtl ? tb.LeftInset : tb.RightInset;

            // Workaround for WinUI TitleBar Issue #10344: UpdatePadding() writes physical RightInset/LeftInset
            // directly into XAML DIP columns and does not update on cross-monitor DPI changes.
            var leftCol = layoutRoot.FindName("LeftPaddingColumn") as ColumnDefinition
                ?? (layoutRoot.ColumnDefinitions.Count >= 12 ? layoutRoot.ColumnDefinitions[0] : null);
            var rightCol = layoutRoot.FindName("RightPaddingColumn") as ColumnDefinition
                ?? (layoutRoot.ColumnDefinitions.Count >= 12 ? layoutRoot.ColumnDefinitions[11] : null);

            if (leftCol is not null && leftInsetPx >= 0)
            {
                leftCol.Width = new GridLength(leftInsetPx / scale);
            }
            if (rightCol is not null && rightInsetPx > 0)
            {
                rightCol.Width = new GridLength(rightInsetPx / scale);
            }
        }

        RefreshTitleBarInteractableRegions();
    }

    private void RefreshTitleBarInteractableRegions()
    {
        if (AppTitleBar.XamlRoot is null) return;
        AppTitleBar.UpdateLayout();
        // IsBackButtonVisible is false, so toggling IsBackButtonEnabled has no visual effect while
        // prompting the native TitleBar control to recompute its internal passthrough/drag rects.
        AppTitleBar.IsBackButtonEnabled = !AppTitleBar.IsBackButtonEnabled;
    }

    private void ScheduleRefreshTitleBarRegions()
    {
        if (AppTitleBar.XamlRoot is null || _titleBarRegionRefreshQueued) return;
        _titleBarRegionRefreshQueued = true;
        DispatcherQueue.TryEnqueue(DispatcherQueuePriority.Low, () =>
        {
            _titleBarRegionRefreshQueued = false;
            RefreshTitleBarInteractableRegions();
        });
    }

    private void ConfigureInitialBounds()
    {
        var scale = GetWindowDpiScale();
        UpdateMinimumWindowSize();

        var minW = (int)Math.Round(MinWindowLogicalWidth * scale);
        var minH = (int)Math.Round(MinWindowLogicalHeight * scale);
        var targetW = (int)Math.Round(1180 * scale);
        var targetH = (int)Math.Round(820 * scale);
        var marginPx = (int)Math.Round(48 * scale);
        var area = DisplayArea.GetFromWindowId(_appWindow.Id, DisplayAreaFallback.Primary).WorkArea;
        var fitW = Math.Min(area.Width, Math.Max(minW, area.Width - marginPx));
        var fitH = Math.Min(area.Height, Math.Max(minH, area.Height - marginPx));
        var w = Math.Min(targetW, fitW);
        var h = Math.Min(targetH, fitH);
        var x = area.X + Math.Max(0, (area.Width - w) / 2);
        var y = area.Y + Math.Max(0, (area.Height - h) / 2);
        _appWindow.MoveAndResize(new RectInt32(x, y, w, h));
    }

    private bool _observingSession;
    private readonly bool _observingClipboard;
    [DllImport("user32.dll")] private static extern bool AddClipboardFormatListener(nint window);
    [DllImport("user32.dll")] private static extern bool RemoveClipboardFormatListener(nint window);
    private const uint WmWtsSessionChange = 0x02B1;
    private const int WtsSessionLock = 7;
    private const int WtsSessionUnlock = 8;
    [DllImport("Wtsapi32.dll")] private static extern bool WTSRegisterSessionNotification(IntPtr hwnd, uint flags);
    [DllImport("Wtsapi32.dll")] private static extern bool WTSUnRegisterSessionNotification(IntPtr hwnd);

    private void InstallWndProcHook()
    {
        _wndProcDelegate = WindowProc;
        var ptr = Marshal.GetFunctionPointerForDelegate(_wndProcDelegate);
        _prevWndProc = SetWindowLongPtr(_hwnd, GwlWndProc, ptr);
        // NOTIFY_FOR_THIS_SESSION only.
        _observingSession = _prevWndProc != IntPtr.Zero && WTSRegisterSessionNotification(_hwnd, 0);
    }

    private IntPtr WindowProc(IntPtr hwnd, uint msg, IntPtr wParam, IntPtr lParam)
    {
        if (_observingClipboard && msg == 0x031D) // WM_CLIPBOARDUPDATE, including delayed formats
            DispatcherQueue.TryEnqueue(() => _explorer?.RefreshClipboard(CurrentState, _shelfEnabled, force: true));
        if (_observingSession && msg == WmWtsSessionChange && wParam.ToInt32() is WtsSessionLock or WtsSessionUnlock)
        {
            bool locked = wParam.ToInt32() == WtsSessionLock;
            _sessionLocked = locked;
            if (locked) CancelLayoutEdit();
            _layoutProjection?.SessionLocked(locked);
            _pointerTrail?.SetPaused(locked || CurrentState.GameActive);
            _engine.ScreenSessionChanged(locked);
        }
        if (msg == WmQueryEndSession || msg == WmEndSession)
        {
            _allowRealClose = true;
        }
        if (msg == WmPowerBroadcast)
        {
            var eventId = wParam.ToInt32();
            if (eventId == PbtApmResumeAutomatic || eventId == PbtApmResumeSuspend)
            {
                _updates.NotifySystemResume();
            }
        }
        if (msg == WmHotkey && _pointerHotkeysEnabled && wParam.ToInt64() >= PointerHotkeyBase &&
            wParam.ToInt64() < PointerHotkeyBase + 13)
        {
            _engine.SetPointerOption(NativeBridge.PointerOption.Action, wParam.ToInt32() - PointerHotkeyBase);
            return IntPtr.Zero;
        }
        if (msg == WmHotkey && wParam.ToInt64() == HistoryHotkeyId && _historyHotkeyRegistered)
        {
            DispatcherQueue.TryEnqueue(() => ToggleClipboardHistory());
            return IntPtr.Zero;
        }
        if (_trayIcon is not null && _trayIcon.HandleWindowMessage(msg, wParam, lParam))
        {
            return IntPtr.Zero;
        }
        return CallWindowProc(_prevWndProc, hwnd, msg, wParam, lParam);
    }

    private const int PointerHotkeyBase = 0x4450;
    private bool _pointerHotkeysEnabled;

    private void ApplyPointerHotkeys(bool enabled)
    {
        if (_pointerHotkeysEnabled == enabled) return;
        _pointerHotkeysEnabled = enabled;
        uint[] keys = ['L', 'P', '0', 'H', '1', '2', '3', '4', '5', '6', '7', '8', '9'];
        for (var index = 0; index < keys.Length; ++index)
        {
            if (!enabled) UnregisterHotKey(_hwnd, PointerHotkeyBase + index);
            else if (!RegisterHotKey(_hwnd, PointerHotkeyBase + index, ModControl | ModAlt | ModShift | ModNoRepeat, keys[index]))
                ShowToast($"无法注册指针快捷键 Ctrl + Alt + Shift + {(char)keys[index]}，组合键可能已被占用");
        }
    }

    private void CancelLayoutEdit()
    {
        if (_pages.TryGetValue(NavPage.Input, out var page) && page is InputPage input)
            input.CancelLayoutEdit();
    }

    private void OnAppWindowClosing(AppWindow sender, AppWindowClosingEventArgs args)
    {
        CancelLayoutEdit();
        if (!_allowRealClose && _trayIcon is not null)
        {
            args.Cancel = true;
            _appWindow.Hide();
        }
    }

    public void RequestExit()
    {
        _allowRealClose = true;
        Close();
    }

    private void OnWindowClosed(object sender, WindowEventArgs args)
    {
        if (_trackedXamlRoot is not null)
        {
            _trackedXamlRoot.Changed -= OnXamlRootChanged;
            _trackedXamlRoot = null;
        }
        RootGrid.ActualThemeChanged -= RootThemeChanged;
        if (_observingClipboard) RemoveClipboardFormatListener(_hwnd);
        _explorer?.Dispose();
        CancelLayoutEdit();
        _layoutProjection?.Dispose();
        _pointerTrail?.Dispose();
        _shake?.Dispose();
        _shelf?.Shutdown();
        _powerEnabled = false;
        ApplyAwakeMode(0);
        _historyWindow?.Close();
        ApplyPointerHotkeys(false);
        UnregisterHistoryHotkey();
        if (_pages[NavPage.Files] is FilesPage files) files.StopMobileShare();
        _retentionTimer.Stop();
        _imageIndex.Dispose();
        _pollTimer.Stop();
        _remoteTimer.Stop();
        _toastTimer.Stop();
        DisposeUpdater();
        _trayIcon?.Dispose();
        _trayIcon = null;
        if (_hIconBig != IntPtr.Zero) { DestroyIcon(_hIconBig); _hIconBig = IntPtr.Zero; }
        if (_hIconSmall != IntPtr.Zero) { DestroyIcon(_hIconSmall); _hIconSmall = IntPtr.Zero; }
        if (_observingSession)
        {
            WTSUnRegisterSessionNotification(_hwnd);
            _observingSession = false;
        }
        if (_prevWndProc != IntPtr.Zero)
        {
            SetWindowLongPtr(_hwnd, GwlWndProc, _prevWndProc);
            _prevWndProc = IntPtr.Zero;
        }
        _engine.CloseRemoteDesktop();
        _engine.Dispose();
    }

    public void BringToFront()
    {
        try { _appWindow.Show(); } catch { }
        ShowWindow(_hwnd, 9); // SW_RESTORE
        SetForegroundWindow(_hwnd);
        Activate();
    }

    private void BuildPages()
    {
        _pages[NavPage.Clipboard] = new ClipboardPage(this, _cardOrder);
        _pages[NavPage.Input] = new InputPage(this);
        _pages[NavPage.RemoteControl] = new RemoteControlPage(this);
        _pages[NavPage.Files] = new FilesPage(this);
        _pages[NavPage.Devices] = new DevicesPage(this);
        _pages[NavPage.Settings] = new SettingsPage(this);

        foreach (var page in _pages.Values)
        {
            page.Visibility = Visibility.Collapsed;
            PageHost.Children.Add(page);
        }
    }

    public void StartRemotePump()
    {
        if (!_remoteTimer.IsRunning) _remoteTimer.Start();
    }

    public void Navigate(NavPage page) => NavigateInternal(page, recordHistory: true);

    public void NavigateSettings(SettingsTab tab) => NavigateInternal(NavPage.Settings, true, tab);

    private void NavigateClipboardSettings()
    {
        NavigateSettings(SettingsTab.General);
        ((SettingsPage)_pages[NavPage.Settings]).ShowClipboardSettings();
    }

    private void NavigateInternal(NavPage page, bool recordHistory, SettingsTab? tab = null)
    {
        var destination = tab ?? _settingsTab;
        if (recordHistory && !_isNavigatingHistory &&
            (page != _currentPage || (page == NavPage.Settings && destination != _settingsTab)))
        {
            _backStack.Add((_currentPage, _settingsTab));
            if (_backStack.Count > 50) _backStack.RemoveAt(0);
            _forwardStack.Clear();
        }
        if (_currentPage == NavPage.Input && page != NavPage.Input) CancelLayoutEdit();
        _currentPage = page;
        if (page == NavPage.Settings)
        {
            _settingsTab = destination;
            ((SettingsPage)_pages[page]).SelectTab(destination, !_sidebarVisible);
        }
        foreach (var kv in _pages)
        {
            kv.Value.Visibility = kv.Key == page ? Visibility.Visible : Visibility.Collapsed;
        }
        UpdateNavigationVisuals();
        UpdateTopBarVisuals();
        if (_pages[page] is IRefreshablePage rp)
        {
            rp.UpdateState(CurrentState, CurrentHistory);
        }
    }

    public void RefreshNow() => PollEngine(force: true);

    public void SetFileShelfEnabled(bool enabled)
    {
        _pendingShelfEnabled = enabled;
        ApplyFileShelfAvailability(enabled, CurrentState.GameActive);
        _explorer?.Update(CurrentState, enabled, PasteAsFileEnabled);
        _engine.SetFileShelfEnabled(enabled);
    }

    private void ApplyFileShelfAvailability(bool enabled, bool gameActive)
    {
        _shelfEnabled = enabled;
        if (_trayIcon != null) _trayIcon.FileShelfEnabled = enabled;
        if (enabled && !gameActive && _trayIcon != null)
            _shake ??= new ShelfDragShakeMonitor(DispatcherQueue, RevealLocalShelf, () => _shelf?.Dragging == true);
        else
        {
            _shake?.Dispose(); _shake = null;
            if (!enabled) { _shelf?.Shutdown(); _shelf = null; }
            else if (!CurrentState.GameActive) _shelf?.HideRemote();
        }
    }

    private void RevealLocalShelf()
    {
        if (!_shelfEnabled) return;
        var state = _engine.GetState();
        if (state.FileShelfEnabled && !state.GameActive) (_shelf ??= new FileShelfCluster(_engine)).RevealLocal(state.Shelf);
    }

    private void PollEngine(bool force = false)
    {
        PollDownloadReveal();
        if (!_observingClipboard) _explorer?.RefreshClipboard(CurrentState, _shelfEnabled);
        var rev = _engine.GetStateRevision();
        if (!force && rev != 0 && rev == _lastStateRevision) return;
        var state = _engine.GetState();
        _layoutProjection?.UpdateState(state);
        _lastStateRevision = rev;
        if (_pendingShelfEnabled == state.FileShelfEnabled) _pendingShelfEnabled = null;
        ApplyFileShelfAvailability(_pendingShelfEnabled ?? state.FileShelfEnabled, state.GameActive);
        _explorer?.Update(state, _shelfEnabled, PasteAsFileEnabled);
        if (!_shelfEnabled || state.GameActive)
        {
            _shelfRevealSerial = state.Shelf.RevealSerial;
            _shelfHideSerial = state.Shelf.HideSerial;
        }
        if (_shake != null && state.Shelf.HideSerial != _shelfHideSerial)
        {
            _shelfHideSerial = state.Shelf.HideSerial;
            _shelf?.HideRemote();
        }
        if (_shake != null && state.Shelf.RevealSerial != _shelfRevealSerial)
        {
            _shelfRevealSerial = state.Shelf.RevealSerial;
            (_shelf ??= new FileShelfCluster(_engine)).RevealRemote(state.Shelf);
        }
        else _shelf?.Update(state.Shelf);
        var nearbySig = string.Join(",", state.NearbyDevices.Select(d => $"{d.Id}:{d.Purpose}:{d.Host}:{d.TcpPort}"));
        var localAddrSig = string.Join(",", state.LocalAddresses.Select(a => $"{a.Label}:{a.Address}"));
        var pendingSig = state.PendingPairRequest is { } pr ? $"{pr.ContextHex}:{pr.PeerName}" : "";
        var stateSig = $"{state.Phase}|{state.Status}|{state.Connected}|{state.Trusted}|{state.DiscoveryReady}|{state.NewPairingPaused}|{state.PairingWindowOpen}|{state.PairingListenPort}|{state.MainListenPort}|{state.WaitingForPeerConnection}|{pendingSig}|{nearbySig}|{localAddrSig}|{state.PeerName}|{state.OnlinePeerCount}|{state.Host}|{state.MainPort}|{state.FileShelfEnabled}|{state.PeerFingerprint}|{state.ClipboardFilesEnabled}|{state.ClipboardNoticeRevision}|{state.ClipboardEnabled}|{state.InputAllowed}|{state.CanControl}|{state.Controlling}|{state.ControlledByMac}|{state.InputRoleState}|{state.LocalControllerEnabled}|{state.ScreenCrossingEnabled}|{state.PeerIncludedInLayout}|{state.PeerReceiverPaused}|{state.ActiveRemoteDisplayId}|{state.WallpaperRevision}|{state.LayoutRevision}|{state.RemoteViewAvailable}|{state.RemoteViewOpen}|{state.TransferAvailable}|{state.PingRttMs}|{state.HistoryRevision}|{state.Transfer.Phase}|{state.Transfer.OfferId}|{state.Transfer.TransferredBytes}|{state.Transfer.Filename}|{state.Transfer.Error}|{state.TransferHistory.Count}|{state.LocalDisplays.Count}|{state.PeerDisplays.Count}|{state.Log.Count}";

        // A forced state poll can run before the command queue commits a toggle.
        // Only advance from the actual history revision held by the UI.
        bool historyChanged = state.HistoryRevision > _lastHistoryRevision;
        if (historyChanged)
        {
            CurrentHistory = CurrentHistory.ApplyFavoriteToggle(state) ?? _engine.GetHistory();
            _lastHistoryRevision = CurrentHistory.Revision;
            if (_quickPreviewItem is { } preview)
            {
                _quickPreviewItem = CurrentHistory.Items.Find(i => i.Id == preview.Id);
                if (_quickPreviewItem is null) CloseQuickPreview();
                else UpdateQuickPreviewButtons();
            }
            if (_retentionTimer.IsRunning) RefreshHistoryPolicy();
            _historyWindow?.UpdateHistory(CurrentHistory);
        }

        stateSig += $"|{state.Transfer.SenderName}";
        if (state.Transfer.Phase == "offered" && state.Transfer.OfferId != CurrentState.Transfer.OfferId)
            NotifyClipboardAction("收到文件，请到局域网传输页确认。");
        if (state.ClipboardNoticeRevision > CurrentState.ClipboardNoticeRevision)
            ShowToast(state.ClipboardNotice);
        stateSig += $"|{state.PointerFullScreenGuard}|{state.PointerLocked}|{state.PointerShortcuts}|{state.PointerGain}|{state.PointerSwapModifiers}|{state.PointerResistance}|{state.PointerPollLimit}|{state.PointerCorners}";
        stateSig += $"|{state.GroupPauseEnabled}|{state.InputEmergencyPaused}|{state.FreeHandoff}|{state.ShareLocalMouse}|{state.ShareLocalKeyboard}|{state.HandoffReady}|{state.FileDragAvailable}";
        if (!force && !historyChanged && state.GameActive == CurrentState.GameActive && stateSig == _lastStateSignature &&
            state.Peers.Select(p => p.TransferAvailable)
                .SequenceEqual(CurrentState.Peers.Select(p => p.TransferAvailable)) &&
            state.Peers.Select(p => (p.PlaybackVolume, p.ShareTrend, p.TrendAvailable, p.ShortTrend, p.LongTrend, p.ClipboardSend, p.ClipboardReceive))
                .SequenceEqual(CurrentState.Peers.Select(p => (p.PlaybackVolume, p.ShareTrend, p.TrendAvailable, p.ShortTrend, p.LongTrend, p.ClipboardSend, p.ClipboardReceive))) &&
            state.Log.LastOrDefault() == CurrentState.Log.LastOrDefault() &&
            state.InputControllerName == CurrentState.InputControllerName &&
            state.ActivePeerKey == CurrentState.ActivePeerKey &&
            state.TransferHistory.FirstOrDefault()?.Id == CurrentState.TransferHistory.FirstOrDefault()?.Id &&
            state.RemoteVirtualOpen == CurrentState.RemoteVirtualOpen &&
            state.RemoteOpenAppIds.SequenceEqual(CurrentState.RemoteOpenAppIds) &&
            state.RemoteOpenDisplayIds.SequenceEqual(CurrentState.RemoteOpenDisplayIds) &&
            state.Peers.Select(p => (p.DeviceKey, p.Name, p.Connected, p.ScreenLinkAvailable, p.ScreenLinkEnabled, p.ScreenLinkStatus, p.SystemAudioAvailable, p.SystemAudioMode, p.SystemAudioStatus))
                .SequenceEqual(CurrentState.Peers.Select(p => (p.DeviceKey, p.Name, p.Connected, p.ScreenLinkAvailable, p.ScreenLinkEnabled, p.ScreenLinkStatus, p.SystemAudioAvailable, p.SystemAudioMode, p.SystemAudioStatus)))) return;
        _lastStateSignature = stateSig;
        _pointerTrail?.SetPaused(_sessionLocked || state.GameActive);
        ApplyPointerHotkeys(!state.GameActive && _powerEnabled && state.PointerShortcuts && state.Connected && state.ScreenCrossingEnabled &&
            state.InputRoleState == "activeController");
        CurrentState = state;
        if (!ApplyAwakeMode(KeepAwakeMode)) ShowToast("无法更改保持唤醒状态，请检查系统电源设置");
        _historyWindow?.UpdateState(CurrentState);

        if (state.RemoteViewOpen && !_remoteTimer.IsRunning) _remoteTimer.Start();

        UpdateStatusIndicators();
        UpdateNavigationVisuals();
        _trayIcon?.UpdateTooltip(
            CurrentState.OnlinePeerCount > 0
                ? $"DeskFuse · 已连接 {CurrentState.OnlinePeerCount} 台设备"
                : (CurrentState.Trusted ? "DeskFuse · 等待连接" : "DeskFuse"));

        if (_pages.TryGetValue(_currentPage, out var active) && active is IRefreshablePage rp)
        {
            rp.UpdateState(CurrentState, CurrentHistory);
        }

        _pairDialogStateListener?.Invoke(CurrentState);

        if (CurrentState.PendingPairRequest is { } req && !string.IsNullOrEmpty(req.ContextHex))
        {
            if (_activePairDialog is null && !_incomingPairDialogOpen && !_historyCleanupOpen &&
                _promptedPairContextHex != req.ContextHex)
            {
                _promptedPairContextHex = req.ContextHex;
                _ = ShowIncomingPairRequestDialogAsync(req);
            }
        }
        else
        {
            _promptedPairContextHex = "";
        }
    }

    private void UpdateStatusIndicators()
    {
        // Always show connection status entry on the right side of the unified TitleBar.
        TopBarStatusButton.Visibility = Visibility.Visible;
        var prevText = TopBarStatusText.Text;

        if (CurrentState.PendingPairRequest is { } pr)
        {
            TopBarStatusDot.Fill = DFTheme.Brush("DFAccentBrush");
            TopBarStatusText.Text = $"「{pr.PeerName}」请求加入网络";
            TopBarStatusText.Foreground = DFTheme.Brush("DFAccentBrush");
            TopBarStatusPill.Background = DFTheme.Brush("DFAccentSoftBrush");
            TopBarStatusPill.BorderBrush = new SolidColorBrush(Colors.Transparent);
        }
        else if (CurrentState.Phase is "pairing" or "connecting")
        {
            TopBarStatusDot.Fill = DFTheme.Brush("DFWarningBrush");
            TopBarStatusText.Text = CurrentState.Phase == "pairing" ? "正在配对…" : "正在连接…";
            TopBarStatusText.Foreground = DFTheme.Brush("DFWarningBrush");
            TopBarStatusPill.Background = DFTheme.Brush("DFWarningSoftBrush");
            TopBarStatusPill.BorderBrush = new SolidColorBrush(Colors.Transparent);
        }
        else if (CurrentState.Connected || CurrentState.OnlinePeerCount > 0)
        {
            TopBarStatusDot.Fill = DFTheme.Brush("DFSuccessBrush");
            TopBarStatusText.Text = CurrentState.OnlinePeerCount > 1
                ? $"已连接 {CurrentState.OnlinePeerCount} 台"
                : "已连接";
            TopBarStatusText.Foreground = DFTheme.Brush("DFPrimaryTextBrush");
            TopBarStatusPill.Background = DFTheme.Brush("DFControlPillBgBrush");
            TopBarStatusPill.BorderBrush = DFTheme.Brush("DFBorderBrush");
        }
        else if (CurrentState.Trusted)
        {
            TopBarStatusDot.Fill = DFTheme.Brush("DFWarningBrush");
            TopBarStatusText.Text = "等待连接";
            TopBarStatusText.Foreground = DFTheme.Brush("DFSecondaryTextBrush");
            TopBarStatusPill.Background = DFTheme.Brush("DFControlPillBgBrush");
            TopBarStatusPill.BorderBrush = DFTheme.Brush("DFBorderBrush");
        }
        else
        {
            TopBarStatusDot.Fill = DFTheme.Brush("DFTertiaryTextBrush");
            TopBarStatusText.Text = "未连接";
            TopBarStatusText.Foreground = DFTheme.Brush("DFSecondaryTextBrush");
            TopBarStatusPill.Background = DFTheme.Brush("DFControlPillBgBrush");
            TopBarStatusPill.BorderBrush = DFTheme.Brush("DFBorderBrush");
        }

        RefreshHealthIndicator();
        if (TopBarStatusText.Text != prevText)
        {
            ScheduleRefreshTitleBarRegions();
        }
    }

    private void RebuildShellIcons()
    {
        var secondary = DFTheme.Brush("DFSecondaryTextBrush");
        SidebarToggleButton.Content = DFIcons.Make(DFIconKind.PanelLeft, 15, secondary);
        BackButton.Content = DFIcons.Make(DFIconKind.ChevronLeft, 13.5, secondary);
        ForwardButton.Content = DFIcons.Make(DFIconKind.ChevronRight, 13.5, secondary);
        OverflowMenuButton.Content = DFIcons.Make(DFIconKind.MoreHorizontal, 14, secondary);
        ThemeToggleButton.Content = DFIcons.Make(_themePreference switch
        {
            "light" => DFIconKind.Sun, "dark" => DFIconKind.Moon, _ => DFIconKind.Monitor,
        }, 15, secondary);
        HelpButton.Content = DFIcons.Make(DFIconKind.HelpCircle, 15, secondary);
        QuickPreviewCloseBtn.Content = DFIcons.Make(DFIconKind.X, 15, secondary);
        TopBarChevronHost.Content = DFIcons.Make(DFIconKind.ChevronRight, 11.5, DFTheme.Brush("DFTertiaryTextBrush"));
    }

    private void UpdateNavigationVisuals()
    {
        int totalPeers = CurrentState.TotalPeerCount > 0
            ? CurrentState.TotalPeerCount
            : (CurrentState.Trusted ? 1 : 0);
        string? devicesTrail = totalPeers > 0
            ? $"{totalPeers} 台"
            : (CurrentState.NearbyDevices.Count > 0 ? $"发现 {CurrentState.NearbyDevices.Count} 台" : "未添加");

        string? inputTrail = CurrentState.Controlling
            ? "发送中"
            : CurrentState.ControlledByMac
                ? "接收中"
                : CurrentState.GameActive || CurrentState.InputRoleState == "controlledPaused"
                    ? "已暂停"
                    : ((CurrentState.InputRoleState == "activeController" || CurrentState.HandoffReady) && CurrentState.Connected &&
                       CurrentState.ScreenCrossingEnabled && CurrentState.PeerIncludedInLayout)
                        ? "跨屏就绪"
                        : null;

        ConfigureNavButton(NavClipboard, NavPage.Clipboard, DFIconKind.Clipboard, "剪贴板", null);
        ConfigureNavButton(NavInput, NavPage.Input, DFIconKind.Keyboard, "键鼠共享", inputTrail);
        ConfigureNavButton(NavRemoteControl, NavPage.RemoteControl, DFIconKind.Monitor, "远程控制",
            CurrentState.RemoteViewOpen ? "运行中" : null);
        ConfigureNavButton(NavFiles, NavPage.Files, DFIconKind.ArrowUpDown, "局域网传输",
            CurrentState.Transfer.Phase switch
            {
                "offered" => "待接收",
                "preparing" or "waitingForPeer" => "等待中",
                "sending" or "receiving" => "传输中",
                _ => null,
            });
        ConfigureNavButton(NavDevices, NavPage.Devices, DFIconKind.Laptop, "设备", devicesTrail);
        ConfigureNavButton(NavSettings, NavPage.Settings, DFIconKind.Settings, "设置", null);

        SettingsNavigation.Visibility = _currentPage == NavPage.Settings ? Visibility.Visible : Visibility.Collapsed;
        if (_currentPage == NavPage.Settings)
        {
            foreach (Button item in SettingsNavigation.Children)
            {
                var active = (SettingsTab)item.Tag == _settingsTab;
                item.Background = active ? DFTheme.Brush("DFSidebarActiveBgBrush") : new SolidColorBrush(Colors.Transparent);
                item.BorderBrush = active ? DFTheme.Brush("DFGlassBlockBorderBrush") : new SolidColorBrush(Colors.Transparent);
                item.Foreground = DFTheme.Brush(active ? "DFPrimaryTextBrush" : "DFSecondaryTextBrush");
                item.FontWeight = active ? Microsoft.UI.Text.FontWeights.SemiBold : Microsoft.UI.Text.FontWeights.Normal;
            }
        }
        BackButton.IsEnabled = _backStack.Count > 0;
        ForwardButton.IsEnabled = _forwardStack.Count > 0;
    }

    private void ConfigureNavButton(Button btn, NavPage page, DFIconKind icon, string label, string? trailing)
    {
        var active = _currentPage == page;
        var appearance = (active, DFTheme.IsDark, trailing);
        if (_navAppearance.TryGetValue(page, out var previous) && previous == appearance) return;
        _navAppearance[page] = appearance;
        btn.Background = active ? DFTheme.Brush("DFSidebarActiveBgBrush") : new SolidColorBrush(Colors.Transparent);
        btn.BorderBrush = active ? DFTheme.Brush("DFBorderBrush") : new SolidColorBrush(Colors.Transparent);

        var grid = new Grid();
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });

        var iconEl = DFIcons.Make(icon, 15, active ? DFTheme.Brush("DFAccentBrush") : DFTheme.Brush("DFSecondaryTextBrush"));
        if (iconEl is FrameworkElement fe) fe.Margin = new Thickness(0, 0, 10, 0);
        Grid.SetColumn(iconEl, 0);
        grid.Children.Add(iconEl);

        var text = new TextBlock
        {
            Text = label,
            FontSize = 13,
            FontWeight = active ? Microsoft.UI.Text.FontWeights.SemiBold : Microsoft.UI.Text.FontWeights.Normal,
            Foreground = active ? DFTheme.Brush("DFPrimaryTextBrush") : DFTheme.Brush("DFSecondaryTextBrush"),
            VerticalAlignment = VerticalAlignment.Center,
        };
        Grid.SetColumn(text, 1);
        grid.Children.Add(text);

        if (!string.IsNullOrEmpty(trailing))
        {
            var trail = new TextBlock
            {
                Text = trailing,
                FontSize = 11.5,
                Foreground = trailing is "传输中" or "控制中" or "跨屏就绪" or "运行中" or "待接收"
                    ? DFTheme.Brush("DFAccentBrush")
                    : DFTheme.Brush("DFTertiaryTextBrush"),
                VerticalAlignment = VerticalAlignment.Center,
                Margin = new Thickness(6, 0, 0, 0),
            };
            Grid.SetColumn(trail, 2);
            grid.Children.Add(trail);
        }

        btn.Content = grid;
    }

    private void UpdateTopBarVisuals()
    {
        var (icon, title) = _currentPage switch
        {
            NavPage.Clipboard => (DFIconKind.Clipboard, "剪贴板"),
            NavPage.Input => (DFIconKind.Keyboard, "键鼠共享"),
            NavPage.RemoteControl => (DFIconKind.Monitor, "远程控制"),
            NavPage.Files => (DFIconKind.ArrowUpDown, "局域网传输"),
            NavPage.Devices => (DFIconKind.Laptop, "设备"),
            NavPage.Settings => (DFIconKind.Settings, "设置"),
            _ => (DFIconKind.Clipboard, "剪贴板"),
        };

        TopBarIconHost.Content = DFIcons.Make(icon, 15, DFTheme.Brush("DFAccentBrush"), 1.9);
        TopBarTitle.Text = title;

        if (_currentPage == NavPage.Settings)
        {
            TopBarTitleColumn.Width = GridLength.Auto;
            TopBarSubColumn.Width = new GridLength(1, GridUnitType.Star);
            TopBarSubPanel.Visibility = Visibility.Visible;
            TopBarSubtitle.Text = SettingsPage.TabTitle(_settingsTab);
        }
        else
        {
            TopBarTitleColumn.Width = new GridLength(1, GridUnitType.Star);
            TopBarSubColumn.Width = new GridLength(0);
            TopBarSubPanel.Visibility = Visibility.Collapsed;
        }

        ScheduleRefreshTitleBarRegions();
    }

    // MARK: - Theme Management

    private string ThemePrefFilePath()
    {
        var baseDir = CurrentState.DataDirectory;
        if (string.IsNullOrWhiteSpace(baseDir))
        {
            baseDir = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.ApplicationData), "DeskFuse");
        }
        return Path.Combine(baseDir, "ui-prefs.json");
    }

    private void LoadThemePreference()
    {
        try
        {
            var path = ThemePrefFilePath();
            if (File.Exists(path))
            {
                using var doc = JsonDocument.Parse(File.ReadAllText(path));
                if (doc.RootElement.TryGetProperty("theme", out var prop))
                {
                    var v = prop.GetString();
                    if (v is "light" or "dark" or "system") _themePreference = v;
                }
            }
        }
        catch { }
    }

    public void ApplyThemePreference(string mode)
    {
        if (mode is not ("light" or "dark" or "system")) mode = "light";
        _themePreference = mode;
        SaveUiPreferences();
        ApplyThemeVisuals();
    }

    private void RootThemeChanged(FrameworkElement sender, object args)
    {
        if (_themePreference == "system" && (sender.ActualTheme == ElementTheme.Dark) != DFTheme.IsDark)
            ApplyThemeVisuals();
    }

    private void ApplyThemeVisuals()
    {
        RootGrid.RequestedTheme = _themePreference switch
        {
            "dark" => ElementTheme.Dark,
            "light" => ElementTheme.Light,
            _ => ElementTheme.Default,
        };
        bool useDark = RootGrid.RequestedTheme == ElementTheme.Dark ||
            (RootGrid.RequestedTheme == ElementTheme.Default && RootGrid.ActualTheme == ElementTheme.Dark);
        DFTheme.IsDark = useDark;
        _shelf?.ApplyTheme();
        _historyWindow?.ApplyTheme(_themePreference);
        BrandMarkImage.Source = new BitmapImage(
            new Uri(useDark ? "ms-appx:///Assets/DeskFuse-icon-dark.png" : "ms-appx:///Assets/DeskFuse-icon-light.png"));

        if (AppWindowTitleBar.IsCustomizationSupported())
        {
            var tb = _appWindow.TitleBar;
            tb.PreferredTheme = useDark ? TitleBarTheme.Dark : TitleBarTheme.Light;
            tb.ButtonBackgroundColor = Colors.Transparent;
            tb.ButtonInactiveBackgroundColor = Colors.Transparent;
            tb.ButtonForegroundColor = useDark ? Color.FromArgb(255, 240, 242, 248) : Color.FromArgb(255, 24, 26, 31);
            tb.ButtonHoverForegroundColor = useDark ? Colors.White : Colors.Black;
            tb.ButtonHoverBackgroundColor = useDark ? Color.FromArgb(30, 255, 255, 255) : Color.FromArgb(18, 0, 0, 0);
            tb.ButtonPressedForegroundColor = useDark ? Color.FromArgb(220, 255, 255, 255) : Color.FromArgb(220, 0, 0, 0);
            tb.ButtonPressedBackgroundColor = useDark ? Color.FromArgb(46, 255, 255, 255) : Color.FromArgb(30, 0, 0, 0);
            tb.ButtonInactiveForegroundColor = useDark ? Color.FromArgb(140, 240, 242, 248) : Color.FromArgb(120, 24, 26, 31);
        }

        RebuildShellIcons();
        UpdateNavigationVisuals();
        UpdateTopBarVisuals();
        UpdateStatusIndicators();
        RefreshUpdateChrome();
        if (_updateOverlayOpen) RebuildUpdateOverlay();

        foreach (var page in _pages.Values)
        {
            if (page is IRefreshablePage rp) rp.OnThemeChanged();
        }
    }

    // MARK: - Quick Preview (Space)

    private void ShowOverlay(Grid overlay, Control initialFocus)
    {
        if (overlay.Visibility != Visibility.Visible)
            _beforeOverlay = FocusManager.GetFocusedElement(RootGrid.XamlRoot) as Control;
        overlay.Visibility = Visibility.Visible;
        initialFocus.Focus(FocusState.Programmatic);
    }

    private void HideOverlay(Grid overlay)
    {
        overlay.Visibility = Visibility.Collapsed;
        if (_beforeOverlay is { IsLoaded: true, IsEnabled: true }) _beforeOverlay.Focus(FocusState.Programmatic);
        _beforeOverlay = null;
    }

    public void OpenQuickPreview(ClipboardItem item)
    {
        if (_updateOverlayOpen) return;
        _quickPreviewItem = item;
        QuickPreviewTitle.Text = item.Kind == "image"
            ? (item.ImageWidth > 0 ? $"图片 · {item.ImageWidth} × {item.ImageHeight}" : "图片预览")
            : DFFormat.KindLabel(item.Kind);
        QuickPreviewMeta.Text = $"{DFFormat.Bytes(item.ByteCount)} · {item.FormatLabel} · {(item.IsRemote ? item.Source : "本机")}";

        if (item.Kind == "image" && !string.IsNullOrWhiteSpace(item.ImagePath) && File.Exists(item.ImagePath))
        {
            QuickPreviewTextScroll.Visibility = Visibility.Collapsed;
            QuickPreviewImage.Visibility = Visibility.Visible;
            var bmp = new BitmapImage(new Uri(item.ImagePath));
            QuickPreviewImage.Source = bmp;
        }
        else
        {
            QuickPreviewImage.Visibility = Visibility.Collapsed;
            QuickPreviewTextScroll.Visibility = Visibility.Visible;
            var fullText = _engine.GetHistoryText(item.Id);
            QuickPreviewText.Text = string.IsNullOrEmpty(fullText) ? item.Preview : fullText;
        }

        UpdateQuickPreviewButtons();
        ShowOverlay(QuickPreviewOverlay, QuickPreviewCloseBtn);
        QuickPreviewTextScroll.ChangeView(null, 0, null, true);
    }

    private void UpdateQuickPreviewButtons()
    {
        if (_quickPreviewItem is null) return;
        var favPanel = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 6 };
        favPanel.Children.Add(DFIcons.Make(
            _quickPreviewItem.Favorite ? DFIconKind.StarFilled : DFIconKind.Star,
            13.5,
            _quickPreviewItem.Favorite ? DFTheme.Brush("DFStarGoldBrush") : DFTheme.Brush("DFSecondaryTextBrush")));
        favPanel.Children.Add(new TextBlock
        {
            Text = _quickPreviewItem.Favorite ? "已收藏" : "收藏",
            VerticalAlignment = VerticalAlignment.Center,
        });
        QuickPreviewFavBtn.Content = favPanel;

        var copyPanel = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 7 };
        copyPanel.Children.Add(DFIcons.Make(DFIconKind.Copy, 13.5, DFTheme.Brush("DFPrimaryCtaFgBrush")));
        copyPanel.Children.Add(new TextBlock
        {
            Text = "复制到剪贴板",
            VerticalAlignment = VerticalAlignment.Center,
        });
        QuickPreviewCopyBtn.Content = copyPanel;
    }

    private void CloseQuickPreview()
    {
        HideOverlay(QuickPreviewOverlay);
        QuickPreviewImage.Source = null;
        QuickPreviewText.Text = "";
        _quickPreviewItem = null;
    }

    private void QuickPreviewBackdrop_Tapped(object sender, TappedRoutedEventArgs e) => CloseQuickPreview();
    private void QuickPreviewCard_Tapped(object sender, TappedRoutedEventArgs e) => e.Handled = true;
    private void CloseQuickPreview_Click(object sender, RoutedEventArgs e) => CloseQuickPreview();

    private void QuickPreviewFav_Click(object sender, RoutedEventArgs e)
    {
        if (_quickPreviewItem is null) return;
        _engine.ToggleFavorite(_quickPreviewItem.Id);
        PollEngine(force: true);
    }

    private void QuickPreviewCopy_Click(object sender, RoutedEventArgs e)
    {
        if (_quickPreviewItem is null) return;
        _engine.CopyHistoryItem(_quickPreviewItem.Id);
        ShowToast("已复制到剪贴板");
        CloseQuickPreview();
    }

    // MARK: - Pairing Dialog (Strict macOS AddDeviceSheet Parity)

    public async void OpenPairDialog()
    {
        if (CurrentState.NewPairingPaused)
        {
            ShowToast("请先在「设置 → 通用」关闭「暂停新配对」");
            return;
        }
        if (_activePairDialog is not null || _incomingPairDialogOpen || _historyCleanupOpen) return;

        // Opening "添加电脑" opens a local pairing window AND triggers active LAN discovery (matches macOS AddDeviceSheet).
        _engine.StartPairingWindow();
        _engine.RefreshDiscovery();

        var statusDot = new Microsoft.UI.Xaml.Shapes.Ellipse { Width = 7, Height = 7, VerticalAlignment = VerticalAlignment.Center };
        var statusText = new TextBlock { FontSize = 12.5, Foreground = DFTheme.Brush("DFPrimaryTextBrush"), VerticalAlignment = VerticalAlignment.Center, TextWrapping = TextWrapping.Wrap };
        var statusActionBtn = new Button
        {
            Style = DFTheme.Style("DFSecondaryButton"),
            MinHeight = 28,
            Padding = new Thickness(10, 4, 10, 4),
            FontSize = 12,
            VerticalAlignment = VerticalAlignment.Center,
        };

        var statusBarGrid = new Grid { ColumnSpacing = 8 };
        statusBarGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        statusBarGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        statusBarGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        Grid.SetColumn(statusDot, 0);
        Grid.SetColumn(statusText, 1);
        Grid.SetColumn(statusActionBtn, 2);
        statusBarGrid.Children.Add(statusDot);
        statusBarGrid.Children.Add(statusText);
        statusBarGrid.Children.Add(statusActionBtn);

        var statusBar = new Border
        {
            Background = DFTheme.Brush("DFSubtleSurfaceBrush"),
            BorderBrush = DFTheme.Brush("DFBorderBrush"),
            BorderThickness = new Thickness(1),
            CornerRadius = new CornerRadius(10),
            Padding = new Thickness(12, 8, 10, 8),
            Child = statusBarGrid,
        };

        var incomingRequestHost = new StackPanel { Spacing = 0 };
        var nearbyHost = new StackPanel { Spacing = 8 };
        var localEndpointsHost = new StackPanel { Spacing = 6 };
        var noticeHost = new StackPanel { Spacing = 0 };

        var hostBox = new TextBox
        {
            PlaceholderText = "对端 IPv4 或主机名",
            Text = CurrentState.Host,
        };
        var portBox = new TextBox
        {
            PlaceholderText = "端口",
            Width = 92,
        };
        var manualErrText = new TextBlock
        {
            Foreground = DFTheme.Brush("DFDangerBrush"),
            FontSize = 12,
            Visibility = Visibility.Collapsed,
            TextWrapping = TextWrapping.Wrap,
        };
        var manualConnectBtn = new Button
        {
            Style = DFTheme.Style("DFSecondaryButton"),
            Content = "连接",
            MinHeight = 32,
            Padding = new Thickness(14, 4, 14, 4),
            VerticalAlignment = VerticalAlignment.Center,
        };
        manualConnectBtn.Click += (_, _) =>
        {
            var host = hostBox.Text.Trim();
            if (string.IsNullOrWhiteSpace(host) || !ushort.TryParse(portBox.Text.Trim(), out var port) || port == 0)
            {
                manualErrText.Text = "请输入对端的 IPv4 地址或主机名和 1–65535 端口。";
                manualErrText.Visibility = Visibility.Visible;
                return;
            }
            manualErrText.Visibility = Visibility.Collapsed;
            _engine.Pair(host, port);
            ShowToast($"正在连接 {host}:{port}，请在对端允许请求");
            PollEngine(force: true);
        };

        var manualInputRow = new Grid { ColumnSpacing = 8 };
        manualInputRow.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        manualInputRow.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        manualInputRow.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        Grid.SetColumn(hostBox, 0);
        Grid.SetColumn(portBox, 1);
        Grid.SetColumn(manualConnectBtn, 2);
        manualInputRow.Children.Add(hostBox);
        manualInputRow.Children.Add(portBox);
        manualInputRow.Children.Add(manualConnectBtn);

        var manualBody = new StackPanel { Spacing = 10, Padding = new Thickness(0, 4, 0, 2) };
        manualBody.Children.Add(localEndpointsHost);
        manualBody.Children.Add(manualInputRow);
        manualBody.Children.Add(manualErrText);

        var manualExpander = new Expander
        {
            Header = "无法发现时，手动输入地址",
            HorizontalAlignment = HorizontalAlignment.Stretch,
            HorizontalContentAlignment = HorizontalAlignment.Stretch,
            IsExpanded = false,
            Content = manualBody,
        };

        var subtitle = new TextBlock
        {
            Text = "在另一台电脑上打开 DeskFuse 即可发现。加入同一网络后，已配对的电脑会自动互联，无需逐一配对。",
            FontSize = 12.5,
            Foreground = DFTheme.Brush("DFSecondaryTextBrush"),
            TextWrapping = TextWrapping.Wrap,
        };

        var nearbyCard = new Border
        {
            Background = DFTheme.Brush("DFCardBackgroundBrush"),
            BorderBrush = DFTheme.Brush("DFBorderBrush"),
            BorderThickness = new Thickness(1),
            CornerRadius = new CornerRadius(12),
            Padding = new Thickness(14),
            MinHeight = 160,
            Child = nearbyHost,
        };

        var rootPanel = new StackPanel { Spacing = 12, MaxWidth = 480 };
        rootPanel.Children.Add(subtitle);
        rootPanel.Children.Add(statusBar);
        rootPanel.Children.Add(incomingRequestHost);
        rootPanel.Children.Add(nearbyCard);
        rootPanel.Children.Add(manualExpander);
        rootPanel.Children.Add(noticeHost);

        var scroll = new ScrollViewer
        {
            VerticalScrollBarVisibility = ScrollBarVisibility.Auto,
            HorizontalScrollBarVisibility = ScrollBarVisibility.Disabled,
            MaxHeight = Math.Clamp(RootGrid.ActualHeight - 200, 200, 520),
            HorizontalContentAlignment = HorizontalAlignment.Stretch,
            Content = rootPanel,
        };

        var dialog = new ContentDialog
        {
            XamlRoot = RootGrid.XamlRoot,
            Title = "添加电脑",
            Content = scroll,
            CloseButtonText = "完成",
            DefaultButton = ContentDialogButton.Close,
            RequestedTheme = RootGrid.RequestedTheme,
        };

        int initialPeerCount = CurrentState.TotalPeerCount;
        string initialActiveKey = CurrentState.ActivePeerKey;

        void RefreshDialog(EngineState st)
        {
            // Auto-close dialog only when a newly paired peer joins & connects (so adding a 2nd/3rd peer works while already connected).
            bool addedNewPeer = st.TotalPeerCount > initialPeerCount ||
                                (!string.IsNullOrEmpty(st.ActivePeerKey) &&
                                 st.ActivePeerKey != initialActiveKey &&
                                 st.Connected);
            if (addedNewPeer && st.Connected && _activePairDialog == dialog)
            {
                ShowToast($"已连接 {st.DisplayPeerName}");
                Navigate(NavPage.Devices);
                dialog.Hide();
                return;
            }

            // Status bar
            if (st.PendingPairRequest is { } pending)
            {
                statusDot.Fill = DFTheme.Brush("DFAccentBrush");
                statusText.Text = $"「{pending.PeerName}」请求加入网络，请在下方选择允许或拒绝";
                statusActionBtn.Content = "重新查找";
                statusActionBtn.Tag = "scan";
            }
            else if (st.Phase == "pairing")
            {
                statusDot.Fill = st.PairingWindowOpen ? DFTheme.Brush("DFSuccessBrush") : DFTheme.Brush("DFWarningBrush");
                statusText.Text = st.PairingWindowOpen
                    ? "正在查找附近设备，同时本机已可被发现"
                    : (string.IsNullOrWhiteSpace(st.Status) ? "正在等待对方允许配对…" : st.Status);
                statusActionBtn.Content = "重新查找";
                statusActionBtn.Tag = "scan";
            }
            else if (st.Phase == "connecting")
            {
                statusDot.Fill = DFTheme.Brush("DFWarningBrush");
                statusText.Text = string.IsNullOrWhiteSpace(st.Status) ? "正在建立安全连接…" : st.Status;
                statusActionBtn.Content = "重新查找";
                statusActionBtn.Tag = "scan";
            }
            else if (st.DiscoveryReady)
            {
                statusDot.Fill = DFTheme.Brush("DFSuccessBrush");
                statusText.Text = st.NearbyDevices.Count > 0
                    ? $"已发现 {st.NearbyDevices.Count} 台附近设备"
                    : "正在查找同一局域网内的 DeskFuse 设备…";
                statusActionBtn.Content = st.PairingWindowOpen ? "重新查找" : "重新开启";
                statusActionBtn.Tag = st.PairingWindowOpen ? "scan" : "reopen";
            }
            else
            {
                statusDot.Fill = DFTheme.Brush("DFWarningBrush");
                statusText.Text = "正在准备局域网发现…";
                statusActionBtn.Content = "重新查找";
                statusActionBtn.Tag = "scan";
            }

            // Incoming pairing request inline approval card (exact macOS AddDeviceSheet pattern)
            incomingRequestHost.Children.Clear();
            if (st.PendingPairRequest is { } req && !string.IsNullOrEmpty(req.ContextHex))
            {
                var reqCopy = req;
                var reqGrid = new Grid { ColumnSpacing = 10 };
                reqGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
                reqGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
                reqGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
                reqGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });

                var shield = DFIcons.Make(DFIconKind.Shield, 18, DFTheme.Brush("DFAccentBrush"));
                shield.VerticalAlignment = VerticalAlignment.Center;
                Grid.SetColumn(shield, 0);
                reqGrid.Children.Add(shield);

                var info = new StackPanel { Spacing = 2, VerticalAlignment = VerticalAlignment.Center };
                info.Children.Add(new TextBlock
                {
                    Text = $"「{reqCopy.PeerName}」请求加入网络",
                    FontSize = 13.5,
                    FontWeight = Microsoft.UI.Text.FontWeights.SemiBold,
                    Foreground = DFTheme.Brush("DFPrimaryTextBrush"),
                });
                info.Children.Add(new TextBlock
                {
                    Text = "允许后将保存互信，并与网内已配对设备自动互联。",
                    FontSize = 12,
                    Foreground = DFTheme.Brush("DFSecondaryTextBrush"),
                });
                Grid.SetColumn(info, 1);
                reqGrid.Children.Add(info);

                var rejectBtn = new Button { Style = DFTheme.Style("DFSecondaryButton"), Content = "拒绝", MinHeight = 30, Padding = new Thickness(12, 4, 12, 4) };
                rejectBtn.Click += (_, _) =>
                {
                    _engine.RejectPairing(reqCopy.ContextHex);
                    PollEngine(force: true);
                };
                Grid.SetColumn(rejectBtn, 2);
                reqGrid.Children.Add(rejectBtn);

                var approveBtn = new Button { Style = DFTheme.Style("DFPrimaryCtaButton"), Content = "允许", MinHeight = 30, Padding = new Thickness(14, 4, 14, 4) };
                approveBtn.Click += (_, _) =>
                {
                    _engine.ApprovePairing(reqCopy.ContextHex);
                    PollEngine(force: true);
                };
                Grid.SetColumn(approveBtn, 3);
                reqGrid.Children.Add(approveBtn);

                incomingRequestHost.Children.Add(new Border
                {
                    Background = DFTheme.Brush("DFAccentSoftBrush"),
                    BorderBrush = DFTheme.Brush("DFAccentBrush"),
                    BorderThickness = new Thickness(1),
                    CornerRadius = new CornerRadius(10),
                    Padding = new Thickness(12, 10, 12, 10),
                    Child = reqGrid,
                });
            }

            // Nearby discovered devices list
            nearbyHost.Children.Clear();
            if (st.NearbyDevices.Count == 0)
            {
                var empty = new StackPanel
                {
                    Spacing = 8,
                    HorizontalAlignment = HorizontalAlignment.Center,
                    VerticalAlignment = VerticalAlignment.Center,
                    Margin = new Thickness(0, 18, 0, 18),
                };
                var iconBadge = new Border
                {
                    Width = 40,
                    Height = 40,
                    CornerRadius = new CornerRadius(20),
                    Background = DFTheme.Brush("DFSubtleSurfaceBrush"),
                    HorizontalAlignment = HorizontalAlignment.Center,
                    Child = DFIcons.Make(DFIconKind.Wifi, 18, DFTheme.Brush("DFSecondaryTextBrush")),
                };
                empty.Children.Add(iconBadge);
                empty.Children.Add(new TextBlock
                {
                    Text = "还没有发现电脑",
                    FontSize = 13.5,
                    FontWeight = Microsoft.UI.Text.FontWeights.SemiBold,
                    HorizontalAlignment = HorizontalAlignment.Center,
                    Foreground = DFTheme.Brush("DFPrimaryTextBrush"),
                });
                empty.Children.Add(new TextBlock
                {
                    Text = "确保两台电脑连接到同一局域网，并都打开了 DeskFuse。",
                    FontSize = 12,
                    Foreground = DFTheme.Brush("DFSecondaryTextBrush"),
                    HorizontalAlignment = HorizontalAlignment.Center,
                    TextAlignment = TextAlignment.Center,
                    TextWrapping = TextWrapping.Wrap,
                });
                var rescanBtn = new Button
                {
                    Style = DFTheme.Style("DFSecondaryButton"),
                    Content = "重新扫描",
                    HorizontalAlignment = HorizontalAlignment.Center,
                    MinHeight = 30,
                    Padding = new Thickness(14, 4, 14, 4),
                    Margin = new Thickness(0, 4, 0, 0),
                };
                rescanBtn.Click += (_, _) =>
                {
                    _engine.RefreshDiscovery();
                    PollEngine(force: true);
                };
                empty.Children.Add(rescanBtn);
                nearbyHost.Children.Add(empty);
            }
            else
            {
                foreach (var dev in st.NearbyDevices)
                {
                    var dCopy = dev;
                    var rowGrid = new Grid { ColumnSpacing = 12 };
                    rowGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
                    rowGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
                    rowGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });

                    var iconTile = DFDeviceIcons.Create(dCopy.Name, 38);
                    Grid.SetColumn(iconTile, 0);
                    rowGrid.Children.Add(iconTile);

                    var meta = new StackPanel { Spacing = 2, VerticalAlignment = VerticalAlignment.Center };
                    meta.Children.Add(new TextBlock
                    {
                        Text = string.IsNullOrWhiteSpace(dCopy.Name) ? "Mac" : dCopy.Name,
                        FontSize = 13.5,
                        FontWeight = Microsoft.UI.Text.FontWeights.SemiBold,
                        Foreground = DFTheme.Brush("DFPrimaryTextBrush"),
                    });
                    var subLabel = dCopy.Purpose == "pairing" ? "可配对" : "在线 · 可配对";
                    meta.Children.Add(new TextBlock
                    {
                        Text = string.IsNullOrWhiteSpace(dCopy.Host) ? subLabel : $"{subLabel} · {dCopy.Host}",
                        FontSize = 11.5,
                        Foreground = DFTheme.Brush("DFSecondaryTextBrush"),
                    });
                    Grid.SetColumn(meta, 1);
                    rowGrid.Children.Add(meta);

                    var addBtn = new Button
                    {
                        Style = DFTheme.Style("DFPrimaryCtaButton"),
                        Content = "添加",
                        MinHeight = 30,
                        Padding = new Thickness(16, 4, 16, 4),
                        VerticalAlignment = VerticalAlignment.Center,
                    };
                    addBtn.Click += (_, _) =>
                    {
                        _engine.PairDiscovered(dCopy.DeviceKey);
                        ShowToast($"正在向 {dCopy.Name} 发起配对，请在对端点击允许");
                        PollEngine(force: true);
                    };
                    Grid.SetColumn(addBtn, 2);
                    rowGrid.Children.Add(addBtn);

                    nearbyHost.Children.Add(new Border
                    {
                        Background = DFTheme.Brush("DFSubtleSurfaceBrush"),
                        BorderBrush = DFTheme.Brush("DFBorderBrush"),
                        BorderThickness = new Thickness(1),
                        CornerRadius = new CornerRadius(10),
                        Padding = new Thickness(12, 9, 12, 9),
                        Child = rowGrid,
                    });
                }
            }

            // Local pairing endpoints inside the collapsed manual Expander (matching macOS model.pairingAddresses)
            localEndpointsHost.Children.Clear();
            if (st.PairingListenPort > 0)
            {
                if (st.LocalAddresses.Count > 0)
                {
                    foreach (var addr in st.LocalAddresses)
                    {
                        var endpoint = $"{addr.Address}:{st.PairingListenPort}";
                        var row = new Grid { ColumnSpacing = 8 };
                        row.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
                        row.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
                        row.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });

                        var lbl = new TextBlock
                        {
                            Text = addr.Label,
                            FontSize = 12,
                            Foreground = DFTheme.Brush("DFSecondaryTextBrush"),
                            VerticalAlignment = VerticalAlignment.Center,
                        };
                        var epText = new TextBlock
                        {
                            Text = endpoint,
                            FontSize = 12.5,
                            FontFamily = new FontFamily("Cascadia Mono, Consolas, Courier New"),
                            FontWeight = Microsoft.UI.Text.FontWeights.SemiBold,
                            Foreground = DFTheme.Brush("DFPrimaryTextBrush"),
                            IsTextSelectionEnabled = true,
                            VerticalAlignment = VerticalAlignment.Center,
                        };
                        var copyBtn = new Button
                        {
                            Style = DFTheme.Style("DFSecondaryButton"),
                            Content = "复制",
                            MinHeight = 26,
                            Padding = new Thickness(10, 2, 10, 2),
                            FontSize = 11.5,
                        };
                        copyBtn.Click += (_, _) =>
                        {
                            var pkg = new DataPackage();
                            pkg.SetText(endpoint);
                            Clipboard.SetContent(pkg);
                            ShowToast($"已复制 {endpoint}");
                        };
                        Grid.SetColumn(lbl, 0);
                        Grid.SetColumn(epText, 1);
                        Grid.SetColumn(copyBtn, 2);
                        row.Children.Add(lbl);
                        row.Children.Add(epText);
                        row.Children.Add(copyBtn);
                        localEndpointsHost.Children.Add(row);
                    }
                }
                else
                {
                    localEndpointsHost.Children.Add(new TextBlock
                    {
                        Text = $"本机等待端口：{st.PairingListenPort}",
                        FontSize = 12,
                        Foreground = DFTheme.Brush("DFSecondaryTextBrush"),
                    });
                }
            }

            // Error notice if pairing failed
            noticeHost.Children.Clear();
            if (st.Phase == "error" && !string.IsNullOrWhiteSpace(st.Status))
            {
                var warnRow = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8 };
                warnRow.Children.Add(DFIcons.Make(DFIconKind.AlertCircle, 15, DFTheme.Brush("DFWarningBrush")));
                warnRow.Children.Add(new TextBlock
                {
                    Text = st.Status,
                    FontSize = 12.5,
                    Foreground = DFTheme.Brush("DFPrimaryTextBrush"),
                    TextWrapping = TextWrapping.Wrap,
                });
                noticeHost.Children.Add(new Border
                {
                    Background = DFTheme.Brush("DFWarningSoftBrush"),
                    CornerRadius = new CornerRadius(10),
                    Padding = new Thickness(12, 9, 12, 9),
                    Child = warnRow,
                });
            }
        }

        statusActionBtn.Click += (_, _) =>
        {
            if (statusActionBtn.Tag as string == "reopen")
            {
                _engine.StartPairingWindow();
            }
            _engine.RefreshDiscovery();
            PollEngine(force: true);
        };

        _activePairDialog = dialog;
        _pairDialogStateListener = RefreshDialog;
        RefreshDialog(CurrentState);
        PollEngine(force: true);

        try
        {
            await dialog.ShowAsync();
        }
        finally
        {
            _pairDialogStateListener = null;
            _activePairDialog = null;
            if (!CurrentState.Connected && CurrentState.PairingWindowOpen)
            {
                _engine.StopPairingWindow();
            }
            PollEngine(force: true);
        }
    }

    private async Task ShowIncomingPairRequestDialogAsync(PendingPairRequestInfo request)
    {
        if (_incomingPairDialogOpen || _activePairDialog is not null) return;
        _incomingPairDialogOpen = true;
        try
        {
            var dialog = new ContentDialog
            {
                XamlRoot = RootGrid.XamlRoot,
                Title = "允许新电脑加入网络？",
                Content = $"“{request.PeerName}”请求加入设备网络。允许后，同一网络内已配对的设备会自动互联。",
                PrimaryButtonText = "允许",
                CloseButtonText = "拒绝",
                DefaultButton = ContentDialogButton.Primary,
                RequestedTheme = RootGrid.RequestedTheme,
            };
            var result = await dialog.ShowAsync();
            if (result == ContentDialogResult.Primary)
            {
                _engine.ApprovePairing(request.ContextHex);
                Navigate(NavPage.Devices);
                ShowToast($"已允许与「{request.PeerName}」配对");
            }
            else
            {
                _engine.RejectPairing(request.ContextHex);
                ShowToast("已拒绝配对请求");
            }
            PollEngine(force: true);
        }
        catch
        {
            // Another modal dialog may already be open; the inline approval card on DevicesPage remains available.
        }
        finally
        {
            _incomingPairDialogOpen = false;
        }
    }

    // MARK: - Pickers & Utilities

    public async Task<string?> PickOpenFileAsync()
    {
        var picker = new FileOpenPicker();
        picker.FileTypeFilter.Add("*");
        InitializeWithWindow.Initialize(picker, _hwnd);
        var file = await picker.PickSingleFileAsync();
        return file?.Path;
    }

    public async Task<string[]> PickOpenFilesAsync()
    {
        var picker = new FileOpenPicker();
        picker.FileTypeFilter.Add("*");
        InitializeWithWindow.Initialize(picker, _hwnd);
        var files = await picker.PickMultipleFilesAsync();
        return files?.Select(file => file.Path).ToArray() ?? Array.Empty<string>();
    }

    public async Task<string?> PickFolderAsync()
    {
        var picker = new FolderPicker();
        picker.FileTypeFilter.Add("*");
        InitializeWithWindow.Initialize(picker, _hwnd);
        return (await picker.PickSingleFolderAsync())?.Path;
    }

    public async Task<string?> PickSaveFileAsync(string suggestedFileName)
    {
        var picker = new FileSavePicker
        {
            SuggestedStartLocation = PickerLocationId.Downloads,
            SuggestedFileName = string.IsNullOrWhiteSpace(suggestedFileName) ? "DeskFuse-file" : suggestedFileName,
        };
        var ext = Path.GetExtension(suggestedFileName);
        if (!string.IsNullOrWhiteSpace(ext) && ext.StartsWith('.') && ext.Length <= 12)
        {
            picker.FileTypeChoices.Add("原始文件格式", new List<string> { ext });
        }
        picker.FileTypeChoices.Add("所有文件", new List<string> { "." });
        InitializeWithWindow.Initialize(picker, _hwnd);
        var file = await picker.PickSaveFileAsync();
        return file?.Path;
    }

    public void OpenFolderInExplorer(string path)
    {
        try
        {
            if (File.Exists(path))
            {
                Process.Start(new ProcessStartInfo("explorer.exe", $"/select,\"{path}\"") { UseShellExecute = true });
            }
            else if (Directory.Exists(path))
            {
                Process.Start(new ProcessStartInfo("explorer.exe", $"\"{path}\"") { UseShellExecute = true });
            }
        }
        catch { }
    }

    public void ShowToast(string message)
    {
        ToastText.Text = message;
        ToastBanner.Visibility = Visibility.Visible;
        _toastTimer.Stop();
        _toastTimer.Start();
    }

    public async Task ConfirmHistoryCleanupAsync(XamlRoot? root, int? days = null)
    {
        if (root is null || root != _trackedXamlRoot || _historyCleanupOpen ||
            _incomingPairDialogOpen || _activePairDialog is not null) return;
        _historyCleanupOpen = true;
        try
        {
            ulong cutoff = days is int window
                ? (ulong)DateTimeOffset.UtcNow.AddDays(-window).ToUnixTimeMilliseconds()
                : 0;
            var preview = await _engine.RequestHistoryCleanupAsync(cutoff);
            if (root != _trackedXamlRoot) return;
            if (preview.Count <= 0)
            {
                ShowToast(preview.Count < 0
                    ? "无法预览剪贴板清理，请稍后重试"
                    : "没有可清理的剪贴板记录");
                return;
            }
            var dialog = new ContentDialog
            {
                XamlRoot = root,
                Title = days is int count ? $"清理最近 {count} 天内的记录？" : "清理剪贴板历史？",
                Content = $"将清理 {preview.Count} 条记录。收藏、已命名、已加入列表、正在使用和同步保留的记录会保留，清理后无法恢复。",
                PrimaryButtonText = "清理",
                CloseButtonText = "取消",
                DefaultButton = ContentDialogButton.Close,
                RequestedTheme = DFTheme.IsDark ? ElementTheme.Dark : ElementTheme.Light,
            };
            ContentDialogResult confirmation;
            try
            {
                confirmation = await dialog.ShowAsync();
            }
            catch (COMException)
            {
                if (root == _trackedXamlRoot) ShowToast("无法显示清理确认，请关闭当前弹窗后重试");
                return;
            }
            if (confirmation != ContentDialogResult.Primary || root != _trackedXamlRoot) return;

            var result = await _engine.RequestHistoryCleanupAsync(
                cutoff, true, preview.Revision, preview.ClipboardSerial);
            if (root != _trackedXamlRoot) return;
            ShowToast(result.Count switch
            {
                -2 => "剪贴板历史已变化，请重新确认清理范围",
                < 0 => "无法清理剪贴板历史，请检查数据目录后重试",
                0 => "没有可清理的剪贴板记录",
                _ => $"已清理 {result.Count} 条剪贴板记录",
            });
        }
        finally
        {
            _historyCleanupOpen = false;
            // Resume any pairing prompt deferred during cleanup.
            if (root == _trackedXamlRoot) RefreshNow();
        }
    }

    // MARK: - Event Handlers

    private void NavButton_Click(object sender, RoutedEventArgs e)
    {
        if (sender is Button { Tag: string tag } && Enum.TryParse<NavPage>(tag, out var page))
        {
            Navigate(page);
        }
    }

    private void BackButton_Click(object sender, RoutedEventArgs e)
    {
        if (_backStack.Count == 0) return;
        var target = _backStack[^1];
        _backStack.RemoveAt(_backStack.Count - 1);
        _forwardStack.Add((_currentPage, _settingsTab));
        _isNavigatingHistory = true;
        try { NavigateInternal(target.Page, false, target.Tab); }
        finally { _isNavigatingHistory = false; }
    }

    private void ForwardButton_Click(object sender, RoutedEventArgs e)
    {
        if (_forwardStack.Count == 0) return;
        var target = _forwardStack[^1];
        _forwardStack.RemoveAt(_forwardStack.Count - 1);
        _backStack.Add((_currentPage, _settingsTab));
        _isNavigatingHistory = true;
        try { NavigateInternal(target.Page, false, target.Tab); }
        finally { _isNavigatingHistory = false; }
    }

    private void ToggleSidebar_Click(object sender, RoutedEventArgs e)
    {
        _sidebarVisible = !_sidebarVisible;
        SidebarColumn.Width = _sidebarVisible ? new GridLength(212) : new GridLength(0);
        SidebarContainer.Visibility = _sidebarVisible ? Visibility.Visible : Visibility.Collapsed;
        TitleBarLeftBrandHost.Width = _sidebarVisible ? 198 : double.NaN;
        MainStageCard.Margin = new Thickness(_sidebarVisible ? 0 : 8, 0, 8, 8);
        if (_currentPage == NavPage.Settings) ((SettingsPage)_pages[NavPage.Settings]).SelectTab(_settingsTab, !_sidebarVisible);
        ToolTipService.SetToolTip(SidebarToggleButton, _sidebarVisible ? "收起侧栏" : "显示侧栏");
        MenuToggleSidebar.Text = _sidebarVisible ? "隐藏侧栏" : "显示侧栏";
        RefreshUpdateChrome();
        ScheduleRefreshTitleBarRegions();
    }

    private void StatusPill_Click(object sender, RoutedEventArgs e) => Navigate(NavPage.Devices);
    private void OpenPairDialogMenu_Click(object sender, RoutedEventArgs e) => OpenPairDialog();

    private void OpenDataDir_Click(object sender, RoutedEventArgs e)
    {
        if (!string.IsNullOrWhiteSpace(CurrentState.DataDirectory))
        {
            OpenFolderInExplorer(CurrentState.DataDirectory);
        }
    }

    private async void ShowShortcutHelp()
    {
        var rows = new (string Keys, string Desc)[]
        {
            ("Ctrl + 1 ~ 6", "快速切换 剪贴板 / 键鼠共享 / 远程控制 / 局域网传输 / 设备 / 设置"),
            (HistoryHotkeyEnabled && _historyHotkeyRegistered ? HistoryHotkeyLabel : "可设置", "全局打开剪贴板历史弹窗（设置 → 通用 → 剪贴板）"),
            ("Alt + ← / →", "后退或前进，也可在设置分类间切换"),
            ("Alt + M", "在远程窗口打开控制菜单"),
            ("Alt + Enter", "在远程窗口切换全屏"),
            ("Ctrl + F", "聚焦剪贴板或通用设置的搜索框"),
            ("Space", "快速预览选中的剪贴板文字或原比例图片"),
            ("Ctrl + Alt + F11", "全局切换将本机键鼠共享到 Mac"),
            ("Ctrl + Alt + Esc", "紧急退出键鼠共享，立即交还本机控制权"),
        };

        var stack = new StackPanel { Spacing = 10, Width = 420 };
        foreach (var (keys, desc) in rows)
        {
            var row = new Grid();
            row.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(132) });
            row.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });

            var cap = DFTheme.MakeKeycap(keys);
            cap.HorizontalAlignment = HorizontalAlignment.Left;
            Grid.SetColumn(cap, 0);
            row.Children.Add(cap);

            var txt = new TextBlock
            {
                Text = desc,
                FontSize = 12.5,
                Foreground = DFTheme.Brush("DFSecondaryTextBrush"),
                TextWrapping = TextWrapping.Wrap,
                VerticalAlignment = VerticalAlignment.Center,
            };
            Grid.SetColumn(txt, 1);
            row.Children.Add(txt);
            stack.Children.Add(row);
        }

        var dialog = new ContentDialog
        {
            XamlRoot = RootGrid.XamlRoot,
            Title = "快捷键与操作说明",
            Content = stack,
            CloseButtonText = "知道了",
            RequestedTheme = RootGrid.RequestedTheme,
        };
        await dialog.ShowAsync();
    }

    private void RootGrid_KeyDown(object sender, KeyRoutedEventArgs e)
    {
        if (UpdateReleaseOverlay.Visibility == Visibility.Visible)
        {
            if (e.Key == VirtualKey.Escape)
            {
                CloseUpdateOverlay();
                e.Handled = true;
            }
            return;
        }
        if (QuickPreviewOverlay.Visibility == Visibility.Visible)
        {
            if (e.Key is VirtualKey.Escape or VirtualKey.Space)
            {
                CloseQuickPreview();
                e.Handled = true;
            }
            return;
        }

        var ctrlDown = (Microsoft.UI.Input.InputKeyboardSource.GetKeyStateForCurrentThread(VirtualKey.Control)
            & global::Windows.UI.Core.CoreVirtualKeyStates.Down) != 0;

        var altDown = (Microsoft.UI.Input.InputKeyboardSource.GetKeyStateForCurrentThread(VirtualKey.Menu)
            & global::Windows.UI.Core.CoreVirtualKeyStates.Down) != 0;
        if (altDown && !ctrlDown && e.Key is VirtualKey.Left or VirtualKey.Right)
        {
            if (e.Key == VirtualKey.Left) BackButton_Click(BackButton, e);
            else ForwardButton_Click(ForwardButton, e);
            e.Handled = true;
            return;
        }

        if (ctrlDown)
        {
            switch (e.Key)
            {
                case VirtualKey.Number1: Navigate(NavPage.Clipboard); e.Handled = true; return;
                case VirtualKey.Number2: Navigate(NavPage.Input); e.Handled = true; return;
                case VirtualKey.Number3: Navigate(NavPage.RemoteControl); e.Handled = true; return;
                case VirtualKey.Number4: Navigate(NavPage.Files); e.Handled = true; return;
                case VirtualKey.Number5: Navigate(NavPage.Devices); e.Handled = true; return;
                case VirtualKey.Number6: Navigate(NavPage.Settings); e.Handled = true; return;
                case VirtualKey.F:
                    if (_currentPage == NavPage.Clipboard && _pages[NavPage.Clipboard] is ClipboardPage cp)
                    {
                        cp.FocusSearch();
                        e.Handled = true;
                    }
                    else if (_currentPage == NavPage.Settings && _settingsTab == SettingsTab.General)
                    {
                        e.Handled = ((SettingsPage)_pages[NavPage.Settings]).FocusSearch();
                    }
                    return;
                case VirtualKey.A:
                    if (_currentPage == NavPage.Clipboard &&
                        FocusManager.GetFocusedElement(RootGrid.XamlRoot) is not TextBox &&
                        _pages[NavPage.Clipboard] is ClipboardPage cpAll)
                    {
                        cpAll.SelectAllVisible();
                        e.Handled = true;
                    }
                    return;
            }
        }

        if (_currentPage == NavPage.Clipboard &&
            FocusManager.GetFocusedElement(RootGrid.XamlRoot) is not TextBox &&
            _pages[NavPage.Clipboard] is ClipboardPage clipboardPage)
        {
            if (e.Key == VirtualKey.Escape && clipboardPage.IsSelectionMode)
            {
                clipboardPage.ExitSelectionMode();
                e.Handled = true;
                return;
            }
            if (e.Key is VirtualKey.Delete or VirtualKey.Back)
            {
                clipboardPage.HandleDeleteShortcut();
                e.Handled = true;
                return;
            }
            if (e.Key == VirtualKey.Space && clipboardPage.SelectedItem is not null)
            {
                OpenQuickPreview(clipboardPage.SelectedItem);
                e.Handled = true;
            }
        }
    }

    // MARK: - Automated Visual Verification Capture (only active with --capture-dir)

    private async Task RunCaptureSuiteAsync(string outDir)
    {
        try
        {
            Directory.CreateDirectory(outDir);
            await Task.Delay(500);
            PollEngine(force: true);

            var shots = new (string Name, NavPage Page, string Theme)[]
            {
                ("01-clipboard-light.png", NavPage.Clipboard, "light"),
                ("02a-input-waiting-light.png", NavPage.Input, "light"),
                ("03-remote-light.png", NavPage.RemoteControl, "light"),
                ("04-files-light.png", NavPage.Files, "light"),
                ("05-devices-light.png", NavPage.Devices, "light"),
                ("06-settings-light.png", NavPage.Settings, "light"),
                ("07-clipboard-dark.png", NavPage.Clipboard, "dark"),
            };

            foreach (var (name, page, theme) in shots)
            {
                _themePreference = theme;
                ApplyThemeVisuals();
                NavigateInternal(page, recordHistory: false);
                await Task.Delay(350);
                await SaveVisualPngAsync(Path.Combine(outDir, name));
            }

            // Capture AddDeviceDialog (macOS AddDeviceSheet parity)
            _themePreference = "light";
            ApplyThemeVisuals();
            NavigateInternal(NavPage.Devices, recordHistory: false);
            await Task.Delay(300);
            OpenPairDialog();
            await Task.Delay(500);
            PollEngine(force: true);
            await Task.Delay(250);
            if (_activePairDialog is not null)
            {
                await SaveVisualPngAsync(_activePairDialog, Path.Combine(outDir, "05b-add-device-dialog-light.png"));
                _activePairDialog.Hide();
                await Task.Delay(250);
            }

            // Also capture InputPage in Active Controller 2D screen canvas mode (light & dark)
            _engine.EnableLocalController();
            await Task.Delay(350);
            PollEngine(force: true);
            _themePreference = "light";
            ApplyThemeVisuals();
            NavigateInternal(NavPage.Input, recordHistory: false);
            await Task.Delay(450);
            await SaveVisualPngAsync(Path.Combine(outDir, "02b-input-controller-light.png"));

            _themePreference = "dark";
            ApplyThemeVisuals();
            NavigateInternal(NavPage.Input, recordHistory: false);
            await Task.Delay(450);
            await SaveVisualPngAsync(Path.Combine(outDir, "02c-input-controller-dark.png"));
        }
        catch (Exception ex)
        {
            try { File.WriteAllText(Path.Combine(outDir, "capture-error.txt"), ex.ToString()); } catch { }
        }
        finally
        {
            RequestExit();
        }
    }

    private async Task RunCapturePanelSuiteAsync(string outDir)
    {
        try
        {
            Directory.CreateDirectory(outDir);
            await Task.Delay(500);
            PollEngine(force: true);
            var panel = EnsureHistoryWindow();

            await panel.ShowForCaptureAsync(CurrentHistory, CurrentState, "light", dockMode: false, gridMode: false);
            await Task.Delay(350);
            await SaveVisualPngAsync(panel.CaptureRoot, Path.Combine(outDir, "panel-vertical-list-light.png"));

            await panel.ShowForCaptureAsync(CurrentHistory, CurrentState, "light", dockMode: false, gridMode: true);
            await Task.Delay(350);
            await SaveVisualPngAsync(panel.CaptureRoot, Path.Combine(outDir, "panel-vertical-grid-light.png"));

            await panel.ShowForCaptureAsync(CurrentHistory, CurrentState, "light", dockMode: true, gridMode: false);
            await Task.Delay(350);
            await SaveVisualPngAsync(panel.CaptureRoot, Path.Combine(outDir, "panel-dock-light.png"));

            if (panel.OpenPreviewForCapture() is { } previewLightRoot)
            {
                await Task.Delay(350);
                await SaveVisualPngAsync(previewLightRoot, Path.Combine(outDir, "panel-quick-preview-light.png"));
            }

            await panel.ShowForCaptureAsync(CurrentHistory, CurrentState, "dark", dockMode: false, gridMode: false);
            await Task.Delay(350);
            await SaveVisualPngAsync(panel.CaptureRoot, Path.Combine(outDir, "panel-vertical-list-dark.png"));

            await panel.ShowForCaptureAsync(CurrentHistory, CurrentState, "dark", dockMode: true, gridMode: false);
            await Task.Delay(350);
            await SaveVisualPngAsync(panel.CaptureRoot, Path.Combine(outDir, "panel-dock-dark.png"));

            if (panel.OpenPreviewForCapture() is { } previewRoot)
            {
                await Task.Delay(350);
                await SaveVisualPngAsync(previewRoot, Path.Combine(outDir, "panel-quick-preview-dark.png"));
            }

            panel.Dismiss();
        }
        catch (Exception ex)
        {
            try { File.WriteAllText(Path.Combine(outDir, "capture-error.txt"), ex.ToString()); } catch { }
        }
        finally
        {
            RequestExit();
        }
    }

    private Task SaveVisualPngAsync(string filePath) => SaveVisualPngAsync(RootGrid, filePath);

    private async Task SaveVisualPngAsync(UIElement target, string filePath)
    {
        var rtb = new RenderTargetBitmap();
        await rtb.RenderAsync(target);
        var pixels = await rtb.GetPixelsAsync();
        using var stream = new global::Windows.Storage.Streams.InMemoryRandomAccessStream();
        var encoder = await BitmapEncoder.CreateAsync(BitmapEncoder.PngEncoderId, stream);
        byte[] bytes = new byte[pixels.Length];
        System.Runtime.InteropServices.WindowsRuntime.WindowsRuntimeBufferExtensions.CopyTo(pixels, bytes);
        encoder.SetPixelData(
            BitmapPixelFormat.Bgra8,
            BitmapAlphaMode.Premultiplied,
            (uint)rtb.PixelWidth,
            (uint)rtb.PixelHeight,
            96, 96, bytes);
        await encoder.FlushAsync();

        stream.Seek(0);
        using var fileStream = File.Create(filePath);
        await stream.AsStreamForRead().CopyToAsync(fileStream);
    }

    // MARK: - Win32 Interop

    private delegate IntPtr WndProcDelegate(IntPtr hwnd, uint msg, IntPtr wParam, IntPtr lParam);

    [DllImport("user32.dll")] private static extern uint GetDpiForWindow(IntPtr hwnd);
    [DllImport("user32.dll")] private static extern int GetSystemMetricsForDpi(int nIndex, uint dpi);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] private static extern IntPtr LoadImageW(IntPtr hInst, string lpszName, uint uType, int cxDesired, int cyDesired, uint fuLoad);
    [DllImport("user32.dll")] private static extern bool DestroyIcon(IntPtr hIcon);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] private static extern IntPtr SendMessageW(IntPtr hWnd, uint msg, IntPtr wParam, IntPtr lParam);
    [DllImport("user32.dll")] private static extern IntPtr SetWindowLongPtr(IntPtr hWnd, int nIndex, IntPtr dwNewLong);
    [DllImport("user32.dll")] private static extern IntPtr CallWindowProc(IntPtr lpPrevWndFunc, IntPtr hWnd, uint Msg, IntPtr wParam, IntPtr lParam);
    [DllImport("user32.dll")] private static extern bool ShowWindow(IntPtr hWnd, int nCmdShow);
    [DllImport("user32.dll")] private static extern bool SetForegroundWindow(IntPtr hWnd);
}
