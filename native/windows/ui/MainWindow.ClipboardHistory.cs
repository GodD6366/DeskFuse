using System;
using System.IO;
using System.Runtime.InteropServices;
using System.Text.Json;
using System.Threading.Tasks;
using Windows.System;

namespace DeskFuse.Windows;

public sealed partial class MainWindow
{
    private const uint WmHotkey = 0x0312;
    private const int HistoryHotkeyId = 0x4446;
    private const uint ModNoRepeat = 0x4000;
    internal const uint ModAlt = 1, ModControl = 2, ModShift = 4, ModWindows = 8;
    private const uint DefaultHistoryModifiers = ModControl | ModAlt;
    private const VirtualKey DefaultHistoryKey = VirtualKey.V;

    private string _uiPreferencesFile = "";
    private ClipboardHistoryWindow? _historyWindow;
    private uint _historyModifiers = DefaultHistoryModifiers;
    private VirtualKey _historyKey = DefaultHistoryKey;
    private bool _historyHotkeyEnabled = true;
    private bool _historyHotkeyRegistered;
    private bool _recordingHistoryHotkey;
    private bool _clipboardActionPending;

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

    private void LoadUiPreferences(string? dataDirOverride)
    {
        var directory = dataDirOverride ?? CurrentState.DataDirectory;
        if (string.IsNullOrWhiteSpace(directory))
            directory = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.ApplicationData), "DeskFuse");
        _uiPreferencesFile = Path.Combine(directory, "ui-prefs.json");
        try
        {
            if (!File.Exists(_uiPreferencesFile)) return;
            using var doc = JsonDocument.Parse(File.ReadAllText(_uiPreferencesFile));
            var root = doc.RootElement;
            if (root.TryGetProperty("theme", out var theme) && theme.ValueKind == JsonValueKind.String &&
                theme.GetString() is "light" or "dark" or "system") _themePreference = theme.GetString()!;
            if (root.TryGetProperty("historyHotkeyEnabled", out var enabled) && enabled.ValueKind is JsonValueKind.True or JsonValueKind.False)
                _historyHotkeyEnabled = enabled.GetBoolean();
            if (root.TryGetProperty("historyModifiers", out var mods) && mods.ValueKind == JsonValueKind.Number && mods.TryGetUInt32(out var modifiers) &&
                root.TryGetProperty("historyKey", out var key) && key.ValueKind == JsonValueKind.Number && key.TryGetUInt32(out var keyCode) &&
                IsHistoryHotkeyValid(modifiers, (VirtualKey)keyCode))
            {
                _historyModifiers = modifiers;
                _historyKey = (VirtualKey)keyCode;
            }
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException or JsonException or InvalidOperationException) { }
    }

    private bool SaveUiPreferences()
    {
        try
        {
            Directory.CreateDirectory(Path.GetDirectoryName(_uiPreferencesFile)!);
            var staged = _uiPreferencesFile + ".tmp";
            File.WriteAllText(staged, JsonSerializer.Serialize(new
            {
                theme = _themePreference,
                historyHotkeyEnabled = _historyHotkeyEnabled,
                historyModifiers = _historyModifiers,
                historyKey = (uint)_historyKey,
            }));
            File.Move(staged, _uiPreferencesFile, overwrite: true);
            return true;
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException) { return false; }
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
        else ApplyHistoryHotkey();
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
        if (registered && SaveUiPreferences()) return null;
        UnregisterHistoryHotkey();
        (_historyHotkeyEnabled, _historyModifiers, _historyKey) = previous;
        ApplyHistoryHotkey();
        return registered ? "快捷键设置未保存，请重试。" : "此快捷键无法使用，请换一个组合。";
    }

    private void ToggleClipboardHistory(IntPtr previous = default)
    {
        if (_clipboardActionPending) return;
        _historyWindow ??= new ClipboardHistoryWindow(_engine, CommitClipboardHistory);
        _historyWindow.Toggle(CurrentHistory, _themePreference, previous);
    }

    private async void CommitClipboardHistory(ClipboardItem item, bool paste, IntPtr target)
    {
        if (_clipboardActionPending) return;
        _clipboardActionPending = true;
        try
        {
            if (paste && target != IntPtr.Zero && IsWindow(target)) SetForegroundWindow(target);
            var serial = await _engine.CopyHistoryItemWithResult(item.Id);
            if (serial == 0)
            {
                NotifyClipboardAction("此条记录无法复制，请从历史记录重试。");
                return;
            }
            if (!paste) return;

            for (var i = 0; i < 25 && PasteKeysHeld(); i++) await Task.Delay(20);
            if (target == IntPtr.Zero || !IsWindow(target) || GetForegroundWindow() != target || PasteKeysHeld() ||
                GetClipboardSequenceNumber() != serial || !SendClipboardPaste())
                NotifyClipboardAction("未自动粘贴，请回到原窗口按 Ctrl + V。");
        }
        finally { _clipboardActionPending = false; }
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
    [DllImport("user32.dll")] private static extern uint GetClipboardSequenceNumber();
    [DllImport("user32.dll")] private static extern uint SendInput(uint count, Input[] input, int size);
}
