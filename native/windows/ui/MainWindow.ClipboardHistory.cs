using System;
using System.Collections.Generic;
using System.IO;
using System.Runtime.InteropServices;
using System.Text.Json;
using System.Threading.Tasks;
using Windows.System;

namespace DeskFuse.Windows;

internal sealed class ClipboardHistoryHost
{
    public required Action<ClipboardItem, bool, bool, IntPtr> Commit { get; init; }
    public required Action<ClipboardItem[], bool, IntPtr> CommitBatch { get; init; }
    public required Action OpenMainWindow { get; init; }
    public required Action OpenSettings { get; init; }
    public required Action<string> SetTheme { get; init; }
    public required Func<string> GetTheme { get; init; }
    public required Action<bool, bool> SavePanelLayout { get; init; }
    public required HistoryCardOrder CardOrder { get; init; }
    public required Action RefreshNow { get; init; }
    public required Func<string, Task<string?>> PickSaveFileAsync { get; init; }
    public required Action<string> ShowNotification { get; init; }
    public required Action Quit { get; init; }
}

public sealed partial class MainWindow
{
    private const uint WmHotkey = 0x0312;
    private const int HistoryHotkeyId = 0x4446;
    private const uint ModNoRepeat = 0x4000;
    internal const uint ModAlt = 1, ModControl = 2, ModShift = 4, ModWindows = 8;
    private const uint DefaultHistoryModifiers = ModControl | ModAlt;
    private const VirtualKey DefaultHistoryKey = VirtualKey.V;
    private const uint CfUnicodeText = 13;
    private const uint GmemMoveable = 0x0002;

    private string _uiPreferencesFile = "";
    private ClipboardHistoryWindow? _historyWindow;
    private readonly HistoryCardOrder _cardOrder;
    private uint _historyModifiers = DefaultHistoryModifiers;
    private VirtualKey _historyKey = DefaultHistoryKey;
    private bool _historyHotkeyEnabled = true;
    private bool _historyHotkeyRegistered;
    private bool _recordingHistoryHotkey;
    private bool _historyPanelHorizontal;
    private bool _historyPanelGridMode;
    private bool _clipboardActionPending;

    public uint HistoryDays { get; private set; }
    public uint HistoryCapacityMiB { get; private set; }
    public bool ImageOcrEnabled { get; private set; }
    private readonly ClipboardOcrIndex _imageIndex = new();

    public bool SetHistoryPolicy(uint days, uint capacityMiB, bool ocr)
    {
        var previous = (HistoryDays, HistoryCapacityMiB, ImageOcrEnabled);
        (HistoryDays, HistoryCapacityMiB, ImageOcrEnabled) = (days, capacityMiB, ocr);
        if (!SaveUiPreferences())
        {
            (HistoryDays, HistoryCapacityMiB, ImageOcrEnabled) = previous;
            ShowToast("无法保存历史设置，请检查数据目录。");
            return false;
        }
        RefreshHistoryPolicy();
        if (!ocr) RefreshOcrSearch();
        return true;
    }

    private void RefreshHistoryPolicy()
    {
        _engine.ApplyHistoryRetention(HistoryDays, HistoryCapacityMiB);
        _imageIndex.Update(CurrentHistory, ImageOcrEnabled, RefreshOcrSearch, ShowToast,
            (code, failed) => _engine.LogEvent("ocr", code, failed));
    }

    private void HistoryOrderChanged()
    {
        if (!SaveUiPreferences()) NotifyClipboardAction("剪贴板顺序已调整，但未能保存。");
        if (_pages[NavPage.Clipboard] is ClipboardPage page) page.RefreshCardOrder();
        _historyWindow?.RefreshCardOrder();
    }

    private void RefreshOcrSearch()
    {
        if (_pages[NavPage.Clipboard] is ClipboardPage page)
            page.RefreshOcrSearch();
        _historyWindow?.RefreshOcrSearch();
    }

    public bool HistoryHotkeyEnabled => _historyHotkeyEnabled;
    public bool HistoryHotkeyRegistered => _historyHotkeyRegistered;
    public string HistoryHotkeyLabel => DescribeHistoryHotkey(_historyModifiers, _historyKey);
    public bool HistoryHotkeyIsDefault => _historyModifiers == DefaultHistoryModifiers && _historyKey == DefaultHistoryKey;

    internal static bool IsHistoryHotkeyValid(uint modifiers, VirtualKey key) =>
        (modifiers & (ModControl | ModAlt | ModWindows)) != 0 && (modifiers & ~15u) == 0 &&
        (key is >= VirtualKey.A and <= VirtualKey.Z or >= VirtualKey.Number0 and <= VirtualKey.Number9
            or >= VirtualKey.F1 and <= VirtualKey.F24 or >= VirtualKey.NumberPad0 and <= VirtualKey.NumberPad9
            or VirtualKey.Space or VirtualKey.Insert or VirtualKey.Home or VirtualKey.End
            or VirtualKey.PageUp or VirtualKey.PageDown or VirtualKey.Left or VirtualKey.Right or VirtualKey.Up or VirtualKey.Down
            || (uint)key is >= 0xBA and <= 0xC0 or >= 0xDB and <= 0xDE);

    internal static string DescribeHistoryHotkey(uint modifiers, VirtualKey key)
    {
        var prefix = ((modifiers & ModControl) != 0 ? "Ctrl + " : "") +
                     ((modifiers & ModAlt) != 0 ? "Alt + " : "") +
                     ((modifiers & ModShift) != 0 ? "Shift + " : "") +
                     ((modifiers & ModWindows) != 0 ? "Win + " : "");
        return prefix + (key is >= VirtualKey.Number0 and <= VirtualKey.Number9
            ? ((uint)key - (uint)VirtualKey.Number0).ToString()
            : (uint)key switch { 0xBA => ";", 0xBB => "=", 0xBC => ",", 0xBD => "-", 0xBE => ".", 0xBF => "/",
                0xC0 => "grave", 0xDB => "[", 0xDC => "\\", 0xDD => "]", 0xDE => "'", _ => key.ToString() });
    }

    internal static string ResolveEffectiveDataDirectory(string? dataDirOverride)
    {
        if (!string.IsNullOrWhiteSpace(dataDirOverride)) return dataDirOverride;
        var envDir = Environment.GetEnvironmentVariable("DESKFUSE_DATA_DIR");
        if (!string.IsNullOrWhiteSpace(envDir)) return envDir;
        return Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.ApplicationData), "DeskFuse");
    }

    internal static bool HasExistingInstallState(string dataDir)
    {
        if (string.IsNullOrWhiteSpace(dataDir) || !Directory.Exists(dataDir)) return false;
        try
        {
            if (File.Exists(Path.Combine(dataDir, "ui-prefs.json"))) return true;
            if (File.Exists(Path.Combine(dataDir, "config.json"))) return true;
            if (File.Exists(Path.Combine(dataDir, "peer.json"))) return true;
            if (File.Exists(Path.Combine(dataDir, "history.db"))) return true;

            var identityPath = Path.Combine(dataDir, "identity");
            if (Directory.Exists(identityPath) || File.Exists(identityPath)) return true;

            var historyDir = Path.Combine(dataDir, "history");
            if (Directory.Exists(historyDir)) return true;

            var clipboardPath = Path.Combine(dataDir, "clipboard");
            if (Directory.Exists(clipboardPath) || File.Exists(clipboardPath)) return true;
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException)
        {
            return true;
        }
        return false;
    }

    private void LoadUiPreferences(string? dataDirOverride, bool hadExistingInstall, bool persistInitialDefault)
    {
        var directory = !string.IsNullOrWhiteSpace(dataDirOverride) ? dataDirOverride : CurrentState.DataDirectory;
        if (string.IsNullOrWhiteSpace(directory))
            directory = ResolveEffectiveDataDirectory(dataDirOverride);
        _uiPreferencesFile = Path.Combine(directory, "ui-prefs.json");

        bool prefsFileExisted = File.Exists(_uiPreferencesFile);
        bool hasStoredHorizontalPref = false;

        if (prefsFileExisted)
        {
            try
            {
                using var doc = JsonDocument.Parse(File.ReadAllText(_uiPreferencesFile));
                var root = doc.RootElement;
                if (root.TryGetProperty("keepAwakeMode", out var awake) && awake.ValueKind == JsonValueKind.Number &&
                    awake.TryGetInt32(out int awakeMode) && awakeMode is >= 0 and <= 2) KeepAwakeMode = awakeMode;
                if (root.TryGetProperty("pointerTrailMode", out var trailMode) && trailMode.ValueKind == JsonValueKind.Number &&
                    trailMode.TryGetInt32(out int trailChoice) && PointerTrail.IsValid(trailChoice, PointerTrailDurationMs)) PointerTrailMode = trailChoice;
                if (root.TryGetProperty("pointerTrailDurationMs", out var trailDuration) && trailDuration.ValueKind == JsonValueKind.Number &&
                    trailDuration.TryGetInt32(out int duration) && PointerTrail.IsValid(PointerTrailMode, duration)) PointerTrailDurationMs = duration;
                if (root.TryGetProperty("theme", out var theme) && theme.ValueKind == JsonValueKind.String &&
                    theme.GetString() is "light" or "dark" or "system") _themePreference = theme.GetString()!;
                if (root.TryGetProperty("historyDays", out var days) && days.ValueKind == JsonValueKind.Number &&
                    days.TryGetUInt32(out var dayCount) && dayCount is 7 or 14 or 30 or 90 or 180 or 365)
                    HistoryDays = dayCount;
                if (root.TryGetProperty("historyCapacityMiB", out var cap) && cap.ValueKind == JsonValueKind.Number &&
                    cap.TryGetUInt32(out var capacity) && capacity is 256 or 512 or 1024 or 2048 or 4096)
                    HistoryCapacityMiB = capacity;
                ImageOcrEnabled = root.TryGetProperty("imageOcr", out var ocr) && ocr.ValueKind == JsonValueKind.True;
                PasteAsFileEnabled = !root.TryGetProperty("pasteAsFile", out var paste) || paste.ValueKind != JsonValueKind.False;
                if (root.TryGetProperty("historyHotkeyEnabled", out var enabled) && enabled.ValueKind is JsonValueKind.True or JsonValueKind.False)
                    _historyHotkeyEnabled = enabled.GetBoolean();
                if (root.TryGetProperty("historyModifiers", out var mods) && mods.ValueKind == JsonValueKind.Number && mods.TryGetUInt32(out var modifiers) &&
                    root.TryGetProperty("historyKey", out var key) && key.ValueKind == JsonValueKind.Number && key.TryGetUInt32(out var keyCode) &&
                    IsHistoryHotkeyValid(modifiers, (VirtualKey)keyCode))
                {
                    _historyModifiers = modifiers;
                    _historyKey = (VirtualKey)keyCode;
                }
                if (root.TryGetProperty("historyPanelHorizontal", out var horiz) && horiz.ValueKind is JsonValueKind.True or JsonValueKind.False)
                {
                    _historyPanelHorizontal = horiz.GetBoolean();
                    hasStoredHorizontalPref = true;
                }
                if (root.TryGetProperty("historyPanelDisplayMode", out var mode) && mode.ValueKind == JsonValueKind.String)
                    _historyPanelGridMode = string.Equals(mode.GetString(), "grid", StringComparison.OrdinalIgnoreCase);
                if (root.TryGetProperty("historyCardOrders", out var orders))
                    _cardOrder.Orders = orders.Deserialize<Dictionary<string, string[]>>() ?? new();
            }
            catch (Exception error) when (error is IOException or UnauthorizedAccessException or JsonException or InvalidOperationException) { }
        }

        if (!hasStoredHorizontalPref)
        {
            if (prefsFileExisted || hadExistingInstall)
            {
                _historyPanelHorizontal = false;
            }
            else
            {
                _historyPanelHorizontal = true;
                if (persistInitialDefault)
                {
                    SaveUiPreferences();
                }
            }
        }
    }

    private bool SaveUiPreferences()
    {
        try
        {
            if (string.IsNullOrWhiteSpace(_uiPreferencesFile)) return false;
            Directory.CreateDirectory(Path.GetDirectoryName(_uiPreferencesFile)!);
            var staged = _uiPreferencesFile + ".tmp";
            File.WriteAllText(staged, JsonSerializer.Serialize(new
            {
                theme = _themePreference,
                keepAwakeMode = KeepAwakeMode,
                pointerTrailMode = PointerTrailMode,
                pointerTrailDurationMs = PointerTrailDurationMs,
                historyHotkeyEnabled = _historyHotkeyEnabled,
                pasteAsFile = PasteAsFileEnabled,
                historyModifiers = _historyModifiers,
                historyKey = (uint)_historyKey,
                historyDays = HistoryDays,
                historyCapacityMiB = HistoryCapacityMiB,
                imageOcr = ImageOcrEnabled,
                historyCardOrders = _cardOrder.Orders,
                historyPanelHorizontal = _historyPanelHorizontal,
                historyPanelDisplayMode = _historyPanelGridMode ? "grid" : "list",
            }));
            File.Move(staged, _uiPreferencesFile, overwrite: true);
            _engine.LogEvent("settings", "saved");
            return true;
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException)
        {
            _engine.LogEvent("settings", "save-failed", true);
            return false;
        }
    }

    private bool ApplyHistoryHotkey() => !_historyHotkeyEnabled || _recordingHistoryHotkey ||
        (_historyHotkeyRegistered = RegisterHotKey(_hwnd, HistoryHotkeyId, _historyModifiers | ModNoRepeat, (uint)_historyKey));

    private void UnregisterHistoryHotkey()
    {
        if (!_historyHotkeyRegistered) return;
        UnregisterHotKey(_hwnd, HistoryHotkeyId);
        _historyHotkeyRegistered = false;
    }

    public void SetHistoryHotkeyRecording(bool recording)
    {
        _recordingHistoryHotkey = recording;
        if (recording) UnregisterHistoryHotkey();
        else
        {
            ApplyHistoryHotkey();
            RefreshHealthIndicator();
        }
    }

    public string? SetHistoryHotkeyEnabled(bool enabled) => ChangeHistoryHotkey(enabled, _historyModifiers, _historyKey);
    public string? SetHistoryHotkey(uint modifiers, VirtualKey key) => ChangeHistoryHotkey(true, modifiers, key);
    public string? ResetHistoryHotkey() => SetHistoryHotkey(DefaultHistoryModifiers, DefaultHistoryKey);

    private string? ChangeHistoryHotkey(bool enabled, uint modifiers, VirtualKey key)
    {
        if (!IsHistoryHotkeyValid(modifiers, key)) return "请使用 Ctrl、Alt 或 Win 与另一个键组合。";
        var previous = (_historyHotkeyEnabled, _historyModifiers, _historyKey);
        UnregisterHistoryHotkey();
        (_historyHotkeyEnabled, _historyModifiers, _historyKey) = (enabled, modifiers, key);
        var registered = ApplyHistoryHotkey();
        if (registered && SaveUiPreferences())
        {
            RefreshHealthIndicator();
            return null;
        }
        UnregisterHistoryHotkey();
        (_historyHotkeyEnabled, _historyModifiers, _historyKey) = previous;
        ApplyHistoryHotkey();
        RefreshHealthIndicator();
        return registered ? "快捷键设置未保存，请重试。" : "此快捷键无法使用，请换一个组合。";
    }

    private ClipboardHistoryWindow EnsureHistoryWindow()
    {
        _historyWindow ??= new ClipboardHistoryWindow(
            _engine,
            new ClipboardHistoryHost
            {
                Commit = CommitClipboardHistory,
                CommitBatch = CommitClipboardBatch,
                OpenMainWindow = () =>
                {
                    BringToFront();
                    Navigate(NavPage.Clipboard);
                },
                OpenSettings = () =>
                {
                    BringToFront();
                    NavigateClipboardSettings();
                },
                SetTheme = ApplyThemePreference,
                GetTheme = () => _themePreference,
                SavePanelLayout = (isDock, isGrid) =>
                {
                    _historyPanelHorizontal = isDock;
                    _historyPanelGridMode = isGrid;
                    SaveUiPreferences();
                },
                CardOrder = _cardOrder,
                RefreshNow = RefreshNow,
                PickSaveFileAsync = PickSaveFileAsync,
                ShowNotification = NotifyClipboardAction,
                Quit = RequestExit,
            },
            initialDockMode: _historyPanelHorizontal,
            initialGridMode: _historyPanelGridMode);
        return _historyWindow;
    }

    private void ToggleClipboardHistory(IntPtr previous = default)
    {
        if (_clipboardActionPending) return;
        EnsureHistoryWindow().Toggle(CurrentHistory, CurrentState, _themePreference, previous);
    }

    private async void CommitClipboardBatch(ClipboardItem[] items, bool paste, IntPtr target)
    {
        if (_clipboardActionPending) return;
        _clipboardActionPending = true;
        try
        {
            if (paste && target != IntPtr.Zero && IsWindow(target)) SetForegroundWindow(target);
            uint serial = await CopyOrderedAsync(_hwnd, items);
            _engine.LogEvent("history", serial == 0 ? "ordered-copy-failed" : "ordered-copy", serial == 0);
            if (serial == 0)
            {
                NotifyClipboardAction("未能按序复制，请检查内容是否已下载、总计不超过 32 MB，且剪贴板未变化。");
                return;
            }
            if (paste) await PasteHistoryAsync(target, serial);
        }
        finally { _clipboardActionPending = false; }
    }

    internal static async Task<uint> CopyOrderedAsync(IntPtr owner, ClipboardItem[] items)
    {
        if (items.Length == 0) return 0;
        uint expected = GetClipboardSequenceNumber();
        try
        {
            var (rtf, text) = await Task.Run(() => OrderedClipboard.Prepare(items));
            uint richFormat = rtf is null ? 0 : RegisterClipboardFormatW("Rich Text Format");
            uint origin = RegisterClipboardFormatW("cc.godd.deskfuse.origin");
            if ((rtf is not null && richFormat == 0) || origin == 0 || !IsWindow(owner)) return 0;
            // Match the native writer's retry window without blocking the UI thread.
            for (int attempt = 1; !OpenClipboard(owner); ++attempt)
            {
                if (attempt == 8) return 0;
                await Task.Delay(8);
            }
            bool closed;
            try
            {
                if (GetClipboardSequenceNumber() != expected || !EmptyClipboard()) return 0;
                if ((rtf is not null && !PutClipboardBytes(richFormat, rtf)) ||
                    (text is not null && !PutClipboardBytes(CfUnicodeText, text)) ||
                    !PutClipboardBytes(origin, new byte[] { 1 }))
                {
                    EmptyClipboard();
                    return 0;
                }
            }
            finally { closed = CloseClipboard(); }
            // Windows can synthesize more text formats when the clipboard closes.
            uint serial = GetClipboardSequenceNumber();
            return closed && GetClipboardOwner() == owner ? serial : 0;
        }
        catch (Exception) { return 0; }
    }

    private static bool PutClipboardBytes(uint format, byte[] bytes)
    {
        var memory = GlobalAlloc(GmemMoveable, (UIntPtr)bytes.Length);
        if (memory == IntPtr.Zero) return false;
        var ptr = GlobalLock(memory);
        if (ptr != IntPtr.Zero)
        {
            try { Marshal.Copy(bytes, 0, ptr, bytes.Length); }
            finally { GlobalUnlock(memory); }
            if (SetClipboardData(format, memory) != IntPtr.Zero) return true;
        }
        GlobalFree(memory);
        return false;
    }

    private async void CommitClipboardHistory(ClipboardItem item, bool paste, bool plainText, IntPtr target)
    {
        if (_clipboardActionPending) return;
        _clipboardActionPending = true;
        try
        {
            if (paste && target != IntPtr.Zero && IsWindow(target)) SetForegroundWindow(target);

            uint serial;
            if (plainText && item.Kind != "image")
            {
                // Read the full text blob and mark this as our own write.
                serial = await CopyOrderedAsync(_hwnd, new[] { item });
                if (serial != 0 && item.ListIds.Count > 0) _engine.MarkHistoryItemUsed(item.Id);
                _engine.LogEvent("history", serial == 0 ? "plain-copy-failed" : "plain-copy", serial == 0);
            }
            else
            {
                serial = await _engine.CopyHistoryItemWithResult(item.Id);
            }

            if (serial == 0)
            {
                NotifyClipboardAction("此条记录无法复制，请从历史记录重试。");
                return;
            }
            if (paste) await PasteHistoryAsync(target, serial);
        }
        finally { _clipboardActionPending = false; }
    }

    private async Task PasteHistoryAsync(IntPtr target, uint serial)
    {
        for (var i = 0; i < 25 && PasteKeysHeld(); i++) await Task.Delay(20);
        if (target == IntPtr.Zero || !IsWindow(target) || GetForegroundWindow() != target || PasteKeysHeld() ||
            GetClipboardSequenceNumber() != serial || !SendClipboardPaste())
        {
            _engine.LogEvent("history", "paste-not-sent", true);
            NotifyClipboardAction("未自动粘贴，请回到原窗口按 Ctrl + V。");
        }
        else _engine.LogEvent("history", "paste-sent");
    }

    private void NotifyClipboardAction(string message)
    {
        if (_appWindow.IsVisible) ShowToast(message);
        else _trayIcon?.ShowNotification(message);
    }

    private static bool PasteKeysHeld() =>
        GetAsyncKeyState(0x0D) < 0 || GetAsyncKeyState(0x10) < 0 || GetAsyncKeyState(0x11) < 0 ||
        GetAsyncKeyState(0x12) < 0 || GetAsyncKeyState(0x5B) < 0 || GetAsyncKeyState(0x5C) < 0 || GetAsyncKeyState(0x56) < 0;

    private static bool SendClipboardPaste()
    {
        const uint keyUp = 2;
        Input[] keys =
        {
            new() { Type = 1, Keyboard = new() { VirtualKey = 0x11 } },
            new() { Type = 1, Keyboard = new() { VirtualKey = 0x56 } },
            new() { Type = 1, Keyboard = new() { VirtualKey = 0x56, Flags = keyUp } },
            new() { Type = 1, Keyboard = new() { VirtualKey = 0x11, Flags = keyUp } },
        };
        var inserted = SendInput((uint)keys.Length, keys, Marshal.SizeOf<Input>());
        if (inserted is > 0 and < 4)
            SendInput(2, new[] { keys[2], keys[3] }, Marshal.SizeOf<Input>());
        return inserted == keys.Length;
    }

    // The largest member of the Win32 INPUT union is MOUSEINPUT on x64.
    [StructLayout(LayoutKind.Explicit, Size = 40)]
    private struct Input
    {
        [FieldOffset(0)] public uint Type;
        [FieldOffset(8)] public KeyboardInput Keyboard;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct KeyboardInput
    {
        public ushort VirtualKey;
        public ushort Scan;
        public uint Flags;
        public uint Time;
        public UIntPtr ExtraInfo;
    }

    [DllImport("user32.dll")] private static extern bool RegisterHotKey(IntPtr hwnd, int id, uint modifiers, uint key);
    [DllImport("user32.dll")] private static extern bool UnregisterHotKey(IntPtr hwnd, int id);
    [DllImport("user32.dll")] private static extern IntPtr GetForegroundWindow();
    [DllImport("user32.dll")] private static extern bool IsWindow(IntPtr hwnd);
    [DllImport("user32.dll")] private static extern short GetAsyncKeyState(int key);
    [DllImport("user32.dll", CharSet = CharSet.Unicode, ExactSpelling = true)]
    private static extern uint RegisterClipboardFormatW(string name);
    [DllImport("user32.dll")] private static extern uint GetClipboardSequenceNumber();
    [DllImport("user32.dll")] private static extern IntPtr GetClipboardOwner();
    [DllImport("user32.dll")] private static extern uint SendInput(uint count, Input[] input, int size);
    [DllImport("user32.dll")] private static extern bool OpenClipboard(IntPtr hWndNewOwner);
    [DllImport("user32.dll")] private static extern bool CloseClipboard();
    [DllImport("user32.dll")] private static extern bool EmptyClipboard();
    [DllImport("user32.dll")] private static extern IntPtr SetClipboardData(uint uFormat, IntPtr hMem);
    [DllImport("kernel32.dll")] private static extern IntPtr GlobalAlloc(uint uFlags, UIntPtr dwBytes);
    [DllImport("kernel32.dll")] private static extern IntPtr GlobalLock(IntPtr hMem);
    [DllImport("kernel32.dll")] private static extern bool GlobalUnlock(IntPtr hMem);
    [DllImport("kernel32.dll")] private static extern IntPtr GlobalFree(IntPtr hMem);
}
