using System;
using System.Runtime.InteropServices;
using Microsoft.Win32;

namespace DeskFuse.Windows;

public sealed partial class MainWindow
{
    private const uint Continuous = 0x80000000;
    private const uint SystemRequired = 0x00000001;
    private bool _awakeHeld;
    private bool _powerEnabled;
    public int KeepAwakeMode { get; private set; }

    // Execution state is thread-local. Acquire and release on the UI thread,
    // including when the main window is hidden in the tray.
    [DllImport("kernel32.dll")]
    private static extern uint SetThreadExecutionState(uint flags);

    private bool ApplyAwakeMode(int mode)
    {
        bool hold = _powerEnabled && (mode == 2 ||
            (mode == 1 && (CurrentState.Controlling || CurrentState.ControlledByMac)));
        if (hold == _awakeHeld) return true;
        if (SetThreadExecutionState(Continuous | (hold ? SystemRequired : 0u)) == 0) return false;
        _awakeHeld = hold;
        return true;
    }

    public bool SetKeepAwakeMode(int mode)
    {
        if (mode < 0 || mode > 2 || !ApplyAwakeMode(mode)) return false;
        int previous = KeepAwakeMode;
        KeepAwakeMode = mode;
        if (SaveUiPreferences()) return true;
        KeepAwakeMode = previous;
        ApplyAwakeMode(previous);
        return false;
    }
}

internal static class LoginStartup
{
    private const string RunKey = @"Software\Microsoft\Windows\CurrentVersion\Run";
    private const string ValueName = "DeskFuse";

    public static bool? Read()
    {
        try
        {
            using var key = Registry.CurrentUser.OpenSubKey(RunKey);
            return Environment.ProcessPath is { } exe &&
                string.Equals(key?.GetValue(ValueName) as string, $"\"{exe}\"", StringComparison.OrdinalIgnoreCase);
        }
        catch (Exception) { return null; }
    }

    public static bool Set(bool enabled)
    {
        if (Environment.ProcessPath is not { } exe) return false;
        try
        {
            using var key = Registry.CurrentUser.CreateSubKey(RunKey);
            if (enabled) key.SetValue(ValueName, $"\"{exe}\"", RegistryValueKind.String);
            else if (Read() == true) key.DeleteValue(ValueName, false);
            return Read() == enabled;
        }
        catch (Exception) { return false; }
    }
}
