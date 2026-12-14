using System;
using System.IO;
using System.Runtime.InteropServices;

namespace DeskFuse.Windows;

/// <summary>
/// Native Win32 system tray icon (Shell_NotifyIconW) matching macOS DeskFuse's
/// menu bar status item: adaptive light/dark taskbar icon, left-click to restore
/// the main window, right-click context menu, TaskbarCreated recovery, and clean
/// teardown on real exit.
/// </summary>
public sealed class TrayIconController : IDisposable
{
    public const uint WmTrayCallback = 0x8065; // WM_APP + 101
    private const uint WmNull = 0x0000;
    private const uint WmSettingChange = 0x001A;
    private const uint WmDpiChanged = 0x02E0;
    private const uint WmLButtonUp = 0x0202;
    private const uint WmLButtonDblClk = 0x0203;
    private const uint WmRButtonUp = 0x0205;
    private const uint WmContextMenu = 0x007B;

    private const uint NimAdd = 0x00000000;
    private const uint NimModify = 0x00000001;
    private const uint NimDelete = 0x00000002;
    private const uint NifMessage = 0x00000001;
    private const uint NifIcon = 0x00000002;
    private const uint NifTip = 0x00000004;
    private const uint NifInfo = 0x00000010;

    private const uint ImageIcon = 1;
    private const uint LrLoadFromFile = 0x00000010;
    private const int SmCxSmIcon = 49;

    private const uint MfString = 0x00000000;
    private const uint MfGrayed = 0x0001;
    private const uint MfSeparator = 0x00000800;
    private const uint TpmRightButton = 0x0002;
    private const uint TpmNoNotify = 0x0080;
    private const uint TpmReturnCmd = 0x0100;
    private const uint TpmBottomAlign = 0x0020;

    private const uint CmdOpen = 1001;
    private const uint CmdClipboard = 1002;
    private const uint CmdInput = 1003;
    private const uint CmdDevices = 1004;
    private const uint CmdSettings = 1005;
    private const uint CmdExit = 1006;
    private const uint CmdShelf = 1007;
    private const uint CmdRemote = 1008;
    private const uint CmdFiles = 1009;
    private const uint CmdFeedback = 1010;

    private const uint HkeyCurrentUser = 0x80000001;
    private const uint RrfRtRegDword = 0x00000010;

    private readonly IntPtr _hwnd;
    private readonly Action _onOpen;
    private readonly Action<NavPage> _onNavigate;
    private readonly Action _onFeedback;
    private readonly Action _onExit;
    private readonly Action _onShelf;
    internal bool FileShelfEnabled { get; set; } = true;
    private readonly Action<IntPtr> _onClipboardHistory;
    private readonly uint _taskbarCreatedMsg;

    private IntPtr _trayIconHandle = IntPtr.Zero;
    private bool _added;
    private bool _disposed;
    private string _tooltip = "DeskFuse";
    private bool _lastLightTaskbar;

    public TrayIconController(IntPtr hwnd, Action onOpen, Action<NavPage> onNavigate, Action<IntPtr> onClipboardHistory, Action onShelf, Action onFeedback, Action onExit)
    {
        _hwnd = hwnd;
        _onOpen = onOpen;
        _onNavigate = onNavigate;
        _onExit = onExit;
        _onShelf = onShelf;
        _onFeedback = onFeedback;
        _onClipboardHistory = onClipboardHistory;
        _taskbarCreatedMsg = RegisterWindowMessageW("TaskbarCreated");
        _lastLightTaskbar = IsSystemTaskbarLight();

        ReloadIcon();
        AddOrUpdate(add: true);
    }

    public void UpdateTooltip(string tooltip)
    {
        if (_disposed) return;
        var clean = string.IsNullOrWhiteSpace(tooltip) ? "DeskFuse" : tooltip.Trim();
        if (clean.Length > 120) clean = clean[..120];
        if (clean == _tooltip) return;
        _tooltip = clean;
        if (_added) AddOrUpdate(add: false);
    }

    public void ShowNotification(string message)
    {
        if (_disposed || !_added) return;
        var notification = new NOTIFYICONDATAW
        {
            cbSize = (uint)Marshal.SizeOf<NOTIFYICONDATAW>(),
            hWnd = _hwnd,
            uID = 1,
            uFlags = NifInfo,
            szInfo = message,
            szInfoTitle = "DeskFuse",
        };
        Shell_NotifyIconW(NimModify, ref notification);
    }

    public bool HandleWindowMessage(uint msg, IntPtr wParam, IntPtr lParam)
    {
        if (_disposed) return false;

        if (_taskbarCreatedMsg != 0 && msg == _taskbarCreatedMsg)
        {
            _added = false;
            ReloadIcon();
            AddOrUpdate(add: true);
            return false;
        }

        if (msg == WmSettingChange || msg == WmDpiChanged)
        {
            var isLight = IsSystemTaskbarLight();
            if (msg == WmDpiChanged || isLight != _lastLightTaskbar)
            {
                _lastLightTaskbar = isLight;
                ReloadIcon();
                if (_added) AddOrUpdate(add: false);
            }
            return false;
        }

        if (msg == WmTrayCallback)
        {
            var evt = unchecked((uint)(lParam.ToInt64() & 0xFFFF));
            if (evt == WmLButtonUp || evt == WmLButtonDblClk)
            {
                _onOpen();
                return true;
            }
            if (evt == WmRButtonUp || evt == WmContextMenu)
            {
                ShowContextMenu();
                return true;
            }
        }

        return false;
    }

    private void ReloadIcon()
    {
        var oldIcon = _trayIconHandle;
        _trayIconHandle = IntPtr.Zero;

        var dpi = GetDpiForWindow(_hwnd);
        if (dpi == 0) dpi = 96;
        var size = GetSystemMetricsForDpi(SmCxSmIcon, dpi);
        if (size <= 0) size = 16;

        var preferredName = _lastLightTaskbar ? "DeskFuse-tray-light.ico" : "DeskFuse-tray-dark.ico";
        var preferredPath = Path.Combine(AppContext.BaseDirectory, "Assets", preferredName);
        var fallbackPath = Path.Combine(AppContext.BaseDirectory, "Assets", "DeskFuse.ico");
        var iconPath = File.Exists(preferredPath) ? preferredPath : fallbackPath;

        if (File.Exists(iconPath))
        {
            _trayIconHandle = LoadImageW(IntPtr.Zero, iconPath, ImageIcon, size, size, LrLoadFromFile);
        }

        if (oldIcon != IntPtr.Zero)
        {
            DestroyIcon(oldIcon);
        }
    }

    private void AddOrUpdate(bool add)
    {
        if (_hwnd == IntPtr.Zero) return;
        var nid = new NOTIFYICONDATAW
        {
            cbSize = (uint)Marshal.SizeOf<NOTIFYICONDATAW>(),
            hWnd = _hwnd,
            uID = 1,
            uFlags = NifMessage | NifTip | (_trayIconHandle != IntPtr.Zero ? NifIcon : 0u),
            uCallbackMessage = WmTrayCallback,
            hIcon = _trayIconHandle,
            szTip = _tooltip,
        };
        if (Shell_NotifyIconW(add ? NimAdd : NimModify, ref nid))
        {
            _added = true;
        }
    }

    private void ShowContextMenu()
    {
        var menu = CreatePopupMenu();
        if (menu == IntPtr.Zero) return;
        try
        {
            AppendMenuW(menu, MfString, (UIntPtr)CmdOpen, "打开 DeskFuse");
            SetMenuDefaultItem(menu, CmdOpen, 0);
            AppendMenuW(menu, MfSeparator, UIntPtr.Zero, null);
            AppendMenuW(menu, MfString, (UIntPtr)CmdClipboard, "剪贴板历史");
            AppendMenuW(menu, FileShelfEnabled ? MfString : MfString | MfGrayed, (UIntPtr)CmdShelf, "文件暂存抽屉");
            AppendMenuW(menu, MfString, (UIntPtr)CmdInput, "键鼠共享");
            AppendMenuW(menu, MfString, (UIntPtr)CmdRemote, "远程控制");
            AppendMenuW(menu, MfString, (UIntPtr)CmdFiles, "局域网传输");
            AppendMenuW(menu, MfSeparator, UIntPtr.Zero, null);
            AppendMenuW(menu, MfString, (UIntPtr)CmdDevices, "设备");
            AppendMenuW(menu, MfString, (UIntPtr)CmdFeedback, "反馈问题…");
            AppendMenuW(menu, MfString, (UIntPtr)CmdSettings, "设置…");
            AppendMenuW(menu, MfSeparator, UIntPtr.Zero, null);
            AppendMenuW(menu, MfString, (UIntPtr)CmdExit, "退出 DeskFuse");

            GetCursorPos(out var pt);
            var previous = GetForegroundWindow();
            SetForegroundWindow(_hwnd);
            var cmd = TrackPopupMenuEx(
                menu,
                TpmRightButton | TpmReturnCmd | TpmNoNotify | TpmBottomAlign,
                pt.x,
                pt.y,
                _hwnd,
                IntPtr.Zero);
            PostMessageW(_hwnd, WmNull, IntPtr.Zero, IntPtr.Zero);

            switch (cmd)
            {
                case CmdOpen:
                    _onOpen();
                    break;
                case CmdClipboard:
                    _onClipboardHistory(previous);
                    break;
                case CmdShelf:
                    if (FileShelfEnabled) _onShelf();
                    break;
                case CmdInput:
                    _onOpen();
                    _onNavigate(NavPage.Input);
                    break;
                case CmdRemote:
                    _onOpen();
                    _onNavigate(NavPage.RemoteControl);
                    break;
                case CmdFiles:
                    _onOpen();
                    _onNavigate(NavPage.Files);
                    break;
                case CmdFeedback:
                    _onFeedback();
                    break;
                case CmdDevices:
                    _onOpen();
                    _onNavigate(NavPage.Devices);
                    break;
                case CmdSettings:
                    _onOpen();
                    _onNavigate(NavPage.Settings);
                    break;
                case CmdExit:
                    _onExit();
                    break;
            }
        }
        finally
        {
            DestroyMenu(menu);
        }
    }

    private static bool IsSystemTaskbarLight()
    {
        try
        {
            uint value = 1;
            uint size = sizeof(uint);
            var status = RegGetValueW(
                new IntPtr(unchecked((int)HkeyCurrentUser)),
                @"Software\Microsoft\Windows\CurrentVersion\Themes\Personalize",
                "SystemUsesLightTheme",
                RrfRtRegDword,
                IntPtr.Zero,
                ref value,
                ref size);
            if (status == 0) return value != 0;
        }
        catch { }
        return true;
    }

    public void Dispose()
    {
        if (_disposed) return;
        _disposed = true;
        if (_added && _hwnd != IntPtr.Zero)
        {
            var nid = new NOTIFYICONDATAW
            {
                cbSize = (uint)Marshal.SizeOf<NOTIFYICONDATAW>(),
                hWnd = _hwnd,
                uID = 1,
            };
            Shell_NotifyIconW(NimDelete, ref nid);
            _added = false;
        }
        if (_trayIconHandle != IntPtr.Zero)
        {
            DestroyIcon(_trayIconHandle);
            _trayIconHandle = IntPtr.Zero;
        }
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct POINT
    {
        public int x;
        public int y;
    }

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    private struct NOTIFYICONDATAW
    {
        public uint cbSize;
        public IntPtr hWnd;
        public uint uID;
        public uint uFlags;
        public uint uCallbackMessage;
        public IntPtr hIcon;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 128)]
        public string szTip;
        public uint dwState;
        public uint dwStateMask;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 256)]
        public string szInfo;
        public uint uTimeoutOrVersion;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 64)]
        public string szInfoTitle;
        public uint dwInfoFlags;
        public Guid guidItem;
        public IntPtr hBalloonIcon;
    }

    [DllImport("shell32.dll", CharSet = CharSet.Unicode)]
    private static extern bool Shell_NotifyIconW(uint dwMessage, ref NOTIFYICONDATAW lpData);

    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    private static extern uint RegisterWindowMessageW(string lpString);

    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    private static extern IntPtr LoadImageW(IntPtr hInst, string lpszName, uint uType, int cxDesired, int cyDesired, uint fuLoad);

    [DllImport("user32.dll")]
    private static extern bool DestroyIcon(IntPtr hIcon);

    [DllImport("user32.dll")]
    private static extern uint GetDpiForWindow(IntPtr hwnd);

    [DllImport("user32.dll")]
    private static extern int GetSystemMetricsForDpi(int nIndex, uint dpi);

    [DllImport("user32.dll")]
    private static extern IntPtr CreatePopupMenu();

    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    private static extern bool AppendMenuW(IntPtr hMenu, uint uFlags, UIntPtr uIDNewItem, string? lpNewItem);

    [DllImport("user32.dll")]
    private static extern bool SetMenuDefaultItem(IntPtr hMenu, uint uItem, uint fByPos);

    [DllImport("user32.dll")]
    private static extern uint TrackPopupMenuEx(IntPtr hMenu, uint uFlags, int x, int y, IntPtr hwnd, IntPtr lptpm);

    [DllImport("user32.dll")]
    private static extern bool DestroyMenu(IntPtr hMenu);

    [DllImport("user32.dll")]
    private static extern bool GetCursorPos(out POINT lpPoint);

    [DllImport("user32.dll")]
    private static extern bool SetForegroundWindow(IntPtr hWnd);

    [DllImport("user32.dll")]
    private static extern IntPtr GetForegroundWindow();

    [DllImport("user32.dll")]
    private static extern bool PostMessageW(IntPtr hWnd, uint Msg, IntPtr wParam, IntPtr lParam);

    [DllImport("advapi32.dll", CharSet = CharSet.Unicode)]
    private static extern int RegGetValueW(
        IntPtr hkey,
        string? lpSubKey,
        string? lpValue,
        uint dwFlags,
        IntPtr pdwType,
        ref uint pvData,
        ref uint pcbData);
}
