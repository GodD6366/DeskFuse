using System;
using System.Threading.Tasks;
using Microsoft.UI.Xaml;
using Windows.System;

namespace DeskFuse.Windows;

public enum NavPage
{
    Clipboard,
    Input,
    RemoteControl,
    Files,
    Devices,
    Settings,
}

public enum SettingsTab
{
    General,
    Permissions,
    About,
}

public interface IAppShell
{
    NativeBridge Engine { get; }
    WindowsUpdateService Updates { get; }
    EngineState CurrentState { get; }
    ClipboardHistoryData CurrentHistory { get; }
    IntPtr WindowHandle { get; }

    void Navigate(NavPage page);
    void SetFileShelfEnabled(bool enabled);
    bool PasteAsFileEnabled { get; }
    void SetPasteAsFileEnabled(bool enabled);
    void NavigateSettings(SettingsTab tab);
    void ShowSupportLinks(FrameworkElement anchor);
    void ShowToast(string message);
    uint HistoryDays { get; }
    uint HistoryCapacityMiB { get; }
    bool ImageOcrEnabled { get; }
    bool SetHistoryPolicy(uint days, uint capacityMiB, bool ocr);
    Task ConfirmHistoryCleanupAsync(XamlRoot? root, int? days = null);
    void OpenQuickPreview(ClipboardItem item);
    void OpenUpdateSheet();
    void StartAvailableUpdate();
    void OpenPairDialog();
    void ApplyThemePreference(string mode); // "system", "light", "dark"
    string ThemePreference { get; }
    int KeepAwakeMode { get; }
    bool SetKeepAwakeMode(int mode);
    int PointerTrailMode { get; }
    int PointerTrailDurationMs { get; }
    bool SetPointerTrail(int mode, int durationMs);
    bool HistoryHotkeyEnabled { get; }
    bool HistoryHotkeyRegistered { get; }
    bool HistoryHotkeyIsDefault { get; }
    string HistoryHotkeyLabel { get; }
    string? SetHistoryHotkeyEnabled(bool enabled);
    string? SetHistoryHotkey(uint modifiers, VirtualKey key);
    string? ResetHistoryHotkey();
    void SetHistoryHotkeyRecording(bool recording);
    Task<string?> PickOpenFileAsync();
    Task<string[]> PickOpenFilesAsync();
    Task<string?> PickFolderAsync();
    Task<string?> PickSaveFileAsync(string suggestedFileName);
    void OpenFolderInExplorer(string path);
    void RefreshNow();
}

public interface IRefreshablePage
{
    void UpdateState(EngineState state, ClipboardHistoryData history);
    void OnThemeChanged();
}
