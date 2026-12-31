using System;
using System.Collections.Generic;
using System.Linq;
using System.IO;
using Microsoft.UI;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Automation;
using Windows.System;
using Windows.ApplicationModel.DataTransfer;

namespace DeskFuse.Windows;

public sealed class SettingsPage : UserControl, IRefreshablePage
{
    private readonly IAppShell _shell;
    private EngineState _state = new();
    private ClipboardHistoryData _history = new();
    private SettingsTab _tab = SettingsTab.General;
    private enum GeneralGroup { Regular, Input, Clipboard, Files, Features }
    private static readonly string[] GroupTitles = ["常规", "键鼠与跨屏", "剪贴板", "文件与暂存", "功能管理"];
    private GeneralGroup _group;
    private string[] _terms = [];
    private bool Searching => _terms.Length != 0;
    private sealed record SearchRow(string Text, string? Destination);
    private readonly HashSet<string> _searchDestinations = new();

    private readonly StackPanel _contentStack = new() { Spacing = 16, MaxWidth = 720 };
    private readonly StackPanel _compactTabs = new()
    {
        Orientation = Orientation.Horizontal, Spacing = 2, Padding = new Thickness(3),
        CornerRadius = new CornerRadius(18), HorizontalAlignment = HorizontalAlignment.Center,
        Visibility = Visibility.Collapsed,
    };
    private readonly ScrollViewer _scroll = new()
    {
        VerticalScrollBarVisibility = ScrollBarVisibility.Auto,
        HorizontalScrollBarVisibility = ScrollBarVisibility.Disabled,
        HorizontalScrollMode = ScrollMode.Disabled,
        HorizontalContentAlignment = HorizontalAlignment.Stretch,
        Padding = new Thickness(20, 8, 20, 28),
    };
    private readonly StackPanel _generalHeader = new()
    {
        MaxWidth = 720, Spacing = 8, Margin = new Thickness(20, 8, 20, 8),
    };
    private readonly Grid _groups = new()
    {
        Padding = new Thickness(3), CornerRadius = new CornerRadius(12), ColumnSpacing = 2, RowSpacing = 2,
    };
    private readonly TextBox _generalSearch = new() { PlaceholderText = "搜索设置" };
    private readonly Border _searchIcon = new()
    {
        Margin = new Thickness(11, 0, 0, 0), IsHitTestVisible = false,
        HorizontalAlignment = HorizontalAlignment.Left, VerticalAlignment = VerticalAlignment.Center,
    };
    private TextBlock? _logText;
    private Border? _updateSection;

    public SettingsPage(IAppShell shell)
    {
        _shell = shell;
        var layout = new Grid();
        layout.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        layout.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        layout.RowDefinitions.Add(new RowDefinition());
        layout.Children.Add(_compactTabs);
        var searchBar = new Grid();
        _generalSearch.Style = DFTheme.Style("DFSearchTextBox");
        AutomationProperties.SetName(_generalSearch, _generalSearch.PlaceholderText);
        AutomationProperties.SetAutomationId(_generalSearch, "SettingsSearch");
        searchBar.Children.Add(_generalSearch);
        searchBar.Children.Add(_searchIcon);
        _generalHeader.Children.Add(searchBar);
        _generalHeader.Children.Add(_groups);
        Grid.SetRow(_generalHeader, 1);
        layout.Children.Add(_generalHeader);
        BuildGroupNavigation();
        PreviewKeyDown += (_, args) =>
        {
            if (args.OriginalKey == VirtualKey.F && IsKeyDown(VirtualKey.Control))
                args.Handled = FocusSearch();
        };
        _generalSearch.PreviewKeyDown += (_, args) =>
        {
            if (args.OriginalKey != VirtualKey.Escape || _generalSearch.Text.Length == 0) return;
            _generalSearch.Text = "";
            args.Handled = true;
        };
        _generalSearch.TextChanged += (_, _) =>
        {
            if (_tab != SettingsTab.General) return;
            Rebuild();
            if (_scroll.IsLoaded) _scroll.ChangeView(null, 0, null, true);
        };
        _scroll.Content = _contentStack;
        Grid.SetRow(_scroll, 2);
        layout.Children.Add(_scroll);
        Content = layout;
    }

    private static bool IsKeyDown(VirtualKey key) =>
        (Microsoft.UI.Input.InputKeyboardSource.GetKeyStateForCurrentThread(key) &
            global::Windows.UI.Core.CoreVirtualKeyStates.Down) != 0;

    public bool FocusSearch()
    {
        if (_tab != SettingsTab.General || IsKeyDown(VirtualKey.Menu) || IsKeyDown(VirtualKey.Shift)) return false;
        if (!_generalSearch.Focus(FocusState.Keyboard)) return false;
        _generalSearch.SelectAll();
        return true;
    }

    public void ShowClipboardSettings() => SelectGroup(GeneralGroup.Clipboard);

    private void SelectGroup(GeneralGroup group)
    {
        _group = group;
        if (_generalSearch.Text.Length != 0) _generalSearch.Text = "";
        else Rebuild();
        if (_scroll.IsLoaded) _scroll.ChangeView(null, 0, null, true);
    }

    private void BuildGroupNavigation()
    {
        foreach (var group in Enum.GetValues<GeneralGroup>())
        {
            var button = new Button
            {
                Content = GroupTitles[(int)group], FontSize = 13,
                HorizontalAlignment = HorizontalAlignment.Stretch, HorizontalContentAlignment = HorizontalAlignment.Center,
                CornerRadius = new CornerRadius(9), Padding = new Thickness(6, 4, 6, 4),
                MinWidth = 0, MinHeight = 32, BorderThickness = new Thickness(1),
            };
            AutomationProperties.SetAutomationId(button, $"SettingsGroup{group}");
            button.Click += (_, _) => SelectGroup(group);
            button.PreviewKeyDown += (_, args) =>
            {
                if (IsKeyDown(VirtualKey.Menu) || IsKeyDown(VirtualKey.Control) || IsKeyDown(VirtualKey.Shift) ||
                    IsKeyDown(VirtualKey.LeftWindows) || IsKeyDown(VirtualKey.RightWindows)) return;
                var index = (int)group;
                var count = GroupTitles.Length;
                var next = args.OriginalKey switch
                {
                    VirtualKey.Left => (index + count - 1) % count,
                    VirtualKey.Right => (index + 1) % count,
                    VirtualKey.Home => 0,
                    VirtualKey.End => count - 1,
                    _ => -1,
                };
                if (next < 0) return;
                args.Handled = true;
                SelectGroup((GeneralGroup)next);
                ((Button)_groups.Children[next]).Focus(FocusState.Keyboard);
            };
            _groups.Children.Add(button);
        }
        ArrangeGroups(false);
        _groups.SizeChanged += (_, args) => ArrangeGroups(args.NewSize.Width < 480);
    }

    private void ArrangeGroups(bool compact)
    {
        // Compact windows keep every destination visible in two balanced rows.
        var columns = compact ? 6 : GroupTitles.Length;
        if (_groups.ColumnDefinitions.Count == columns) return;
        _groups.ColumnDefinitions.Clear();
        _groups.RowDefinitions.Clear();
        for (var i = 0; i < columns; i++) _groups.ColumnDefinitions.Add(new ColumnDefinition());
        _groups.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        if (compact) _groups.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        for (var i = 0; i < _groups.Children.Count; i++)
        {
            var lower = compact && i >= 3;
            var span = !compact ? 1 : lower ? 3 : 2;
            var button = (Button)_groups.Children[i];
            Grid.SetRow(button, lower ? 1 : 0);
            Grid.SetColumn(button, (lower ? i - 3 : i) * span);
            Grid.SetColumnSpan(button, span);
        }
    }

    public void SelectTab(SettingsTab tab, bool showTabs)
    {
        _compactTabs.Visibility = showTabs ? Visibility.Visible : Visibility.Collapsed;
        if (_tab == tab && _contentStack.Children.Count != 0) return;
        _tab = tab;
        if (tab != SettingsTab.General)
        {
            _terms = [];
            _generalSearch.Text = "";
        }
        _contentStack.Children.Clear();
        if (_scroll.IsLoaded) _scroll.ChangeView(null, 0, null, true);
    }

    public void UpdateState(EngineState state, ClipboardHistoryData history)
    {
        var peerChanged = _state.ActivePeerKey != state.ActivePeerKey || _state.DisplayPeerName != state.DisplayPeerName ||
            _state.Trusted != state.Trusted || _state.PeerFingerprint != state.PeerFingerprint ||
            _state.ClipboardEnabled != state.ClipboardEnabled || _state.ClipboardFilesEnabled != state.ClipboardFilesEnabled;
        var refresh = _tab switch
        {
            SettingsTab.General => peerChanged || _state.Controlling != state.Controlling ||
                _state.FreeHandoff != state.FreeHandoff || _state.ControlledByMac != state.ControlledByMac ||
                _state.InputEmergencyPaused != state.InputEmergencyPaused || _state.InputControllerName != state.InputControllerName ||
                _state.PeerIncludedInLayout != state.PeerIncludedInLayout || _state.PeerReceiverPaused != state.PeerReceiverPaused ||
                _state.Connected != state.Connected || _state.OnlinePeerCount != state.OnlinePeerCount ||
                _state.ShareLocalMouse != state.ShareLocalMouse || _state.ShareLocalKeyboard != state.ShareLocalKeyboard ||
                _state.NewPairingPaused != state.NewPairingPaused ||
                _state.PointerFullScreenGuard != state.PointerFullScreenGuard ||
                _state.PointerShortcuts != state.PointerShortcuts || _state.PointerLocked != state.PointerLocked ||
                _state.PointerGain != state.PointerGain || _state.PointerPollLimit != state.PointerPollLimit ||
                _state.PointerResistance != state.PointerResistance || _state.PointerCorners != state.PointerCorners ||
                _state.PointerSwapModifiers != state.PointerSwapModifiers || _state.FileShelfEnabled != state.FileShelfEnabled ||
                _state.InputRoleState != state.InputRoleState || _state.ScreenCrossingEnabled != state.ScreenCrossingEnabled ||
                ((Searching || _group == GeneralGroup.Clipboard) && !ReferenceEquals(_history, history)),
            SettingsTab.Permissions => peerChanged || _state.InputAllowed != state.InputAllowed ||
                _state.Connected != state.Connected ||
                _state.DiscoveryReady != state.DiscoveryReady || _state.TotalPeerCount != state.TotalPeerCount,
            SettingsTab.About => _state.LocalDeviceName != state.LocalDeviceName || _state.DataDirectory != state.DataDirectory,
            _ => false,
        };
        if (_logText != null && !_state.Log.SequenceEqual(state.Log)) _logText.Text = LogContent(state);
        _state = state;
        _history = history;
        if (refresh || _contentStack.Children.Count == 0) Rebuild();
    }

    public void OnThemeChanged() => Rebuild();

    public void RefreshUpdates()
    {
        if (_updateSection != null) _updateSection.Child = BuildUpdateSection();
    }

    private void Rebuild()
    {
        _compactTabs.Background = DFTheme.Brush("DFGlassPanelTrackBrush");
        _compactTabs.Children.Clear();
        foreach (var tab in Enum.GetValues<SettingsTab>())
        {
            var selected = _tab == tab;
            var button = new Button
            {
                Content = TabTitle(tab), FontSize = 13, Padding = new Thickness(18, 5, 18, 5),
                CornerRadius = new CornerRadius(15), BorderThickness = new Thickness(0),
                Background = selected ? DFTheme.Brush("DFGlassActivePillBrush") : new SolidColorBrush(Colors.Transparent),
                Foreground = DFTheme.Brush(selected ? "DFPrimaryTextBrush" : "DFSecondaryTextBrush"),
            };
            button.Click += (_, _) => _shell.NavigateSettings(tab);
            _compactTabs.Children.Add(button);
        }
        _contentStack.Children.Clear();
        _logText = null;
        _updateSection = null;
        _generalHeader.Visibility = _tab == SettingsTab.General ? Visibility.Visible : Visibility.Collapsed;
        _searchIcon.Child = DFIcons.Make(DFIconKind.Search, 14, DFTheme.Brush("DFSecondaryTextBrush"));
        switch (_tab)
        {
            case SettingsTab.General: BuildGeneral(); break;
            case SettingsTab.Permissions: BuildPermissions(); break;
            case SettingsTab.About: BuildAbout(); break;
        }
    }

    public static string TabTitle(SettingsTab tab) => tab switch
    {
        SettingsTab.Permissions => "权限",
        SettingsTab.About => "关于",
        _ => "通用",
    };

    private void BuildGeneral()
    {
        _terms = _generalSearch.Text.Split((char[]?)null, StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries);
        _groups.Background = DFTheme.Brush("DFGlassPanelTrackBrush");
        for (var i = 0; i < _groups.Children.Count; i++)
        {
            var button = (Button)_groups.Children[i];
            var selected = !Searching && (int)_group == i;
            button.Background = selected ? DFTheme.Brush("DFGlassActivePillBrush") : new SolidColorBrush(Colors.Transparent);
            button.BorderBrush = selected ? DFTheme.Brush("DFGlassBlockBorderBrush") : new SolidColorBrush(Colors.Transparent);
            button.Foreground = DFTheme.Brush(selected ? "DFPrimaryTextBrush" : "DFSecondaryTextBrush");
            button.FontWeight = selected ? FontWeights.SemiBold : FontWeights.Normal;
            button.IsTabStop = i == (int)_group;
            AutomationProperties.SetItemStatus(button, selected ? "已选中" : "");
        }
        _searchDestinations.Clear();
        if (Searching)
            GeneralSection(null, "其他设置",
                MakeSettingRow("权限", "管理当前设备的剪贴板、文件和键鼠控制权限。", OpenSettings("查看权限", SettingsTab.Permissions),
                    keywords: "授权 隐私"),
                MakeSettingRow("关于", "检查软件更新、查看或导出诊断日志、反馈问题。", OpenSettings("前往关于", SettingsTab.About),
                    keywords: "版本 协议 许可 隐私 支持 帮助"));
        if (Searching || _group == GeneralGroup.Regular) BuildRegular();
        if (Searching || _group == GeneralGroup.Input) BuildPointerControls();
        if (Searching || _group == GeneralGroup.Clipboard)
        {
            BuildClipboardShortcuts();
            BuildHistory();
        }
        if (Searching || _group == GeneralGroup.Files) BuildFiles();
        if (Searching || _group == GeneralGroup.Features) BuildFeatures();
        if (_contentStack.Children.Count > 0) return;
        var empty = new StackPanel { Spacing = 12, Margin = new Thickness(0, 24, 0, 0) };
        empty.Children.Add(new TextBlock
        {
            Text = "没有找到匹配的设置。试试“跨屏”“快捷键”或“暂存”。",
            FontSize = 13, Foreground = DFTheme.Brush("DFSecondaryTextBrush"),
            TextAlignment = TextAlignment.Center, TextWrapping = TextWrapping.Wrap,
        });
        var clear = new Button { Content = "清除搜索", Style = DFTheme.Style("DFSecondaryButton"), HorizontalAlignment = HorizontalAlignment.Center };
        clear.Click += (_, _) =>
        {
            _generalSearch.Text = "";
            _generalSearch.Focus(FocusState.Programmatic);
        };
        empty.Children.Add(clear);
        _contentStack.Children.Add(empty);
    }

    // Search the actual editable rows, with group and section context attached.
    private void GeneralSection(GeneralGroup? group, string title, params FrameworkElement[] rows)
    {
        var groupTitle = group.HasValue ? GroupTitles[(int)group.Value] : null;
        if (Searching)
        {
            var aliases = group == GeneralGroup.Input ? "键鼠输入 跨屏与指针" : "";
            rows = rows.Where(row =>
            {
                var index = row.Tag as SearchRow;
                var text = $"{groupTitle} {title} {aliases} {index?.Text ?? (row.Tag as string)}";
                return _terms.All(term => text.Contains(term, StringComparison.OrdinalIgnoreCase)) &&
                    (index?.Destination is not string target || _searchDestinations.Add(target));
            }).ToArray();
        }
        if (rows.Length > 0) _contentStack.Children.Add(MakeSection(title, rows, Searching ? groupTitle : null));
    }

    private void BuildRegular()
    {
        // Appearance Card
        var themeSeg = new Border
        {
            Background = DFTheme.Brush("DFSubtleSurfaceBrush"),
            CornerRadius = new CornerRadius(9),
            Padding = new Thickness(3),
        };
        var segStack = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 2 };
        foreach (var (mode, label) in new[] { ("system", "跟随系统"), ("light", "浅色"), ("dark", "深色") })
        {
            bool selected = _shell.ThemePreference == mode;
            var mCopy = mode;
            var b = new Button
            {
                Background = selected ? DFTheme.Brush("DFCardBackgroundBrush") : new SolidColorBrush(Colors.Transparent),
                BorderBrush = selected ? DFTheme.Brush("DFBorderBrush") : new SolidColorBrush(Colors.Transparent),
                BorderThickness = new Thickness(1),
                CornerRadius = new CornerRadius(7),
                Padding = new Thickness(12, 4, 12, 4),
                MinHeight = 26,
                Content = new TextBlock
                {
                    Text = label,
                    FontSize = 12,
                    FontWeight = selected ? FontWeights.SemiBold : FontWeights.Normal,
                    Foreground = selected ? DFTheme.Brush("DFPrimaryTextBrush") : DFTheme.Brush("DFSecondaryTextBrush"),
                },
            };
            b.Click += (_, _) => _shell.ApplyThemePreference(mCopy);
            segStack.Children.Add(b);
        }
        themeSeg.Child = segStack;

        var startup = LoginStartup.Read();
        var loginSwitch = MakeSwitch(startup == true, enabled =>
        {
            var saved = LoginStartup.Set(enabled);
            _shell.Engine.LogEvent("settings", enabled ? "login-enable" : "login-disable", !saved);
            if (saved) return;
            _shell.ShowToast("无法保存登录启动设置，请检查系统启动项权限");
            Rebuild();
        });
        loginSwitch.IsEnabled = startup.HasValue;
        AutomationProperties.SetName(loginSwitch, "登录时启动");
        var awake = new ComboBox
        {
            ItemsSource = new[] { "关闭", "控制时", "永久开启" },
            SelectedIndex = _shell.KeepAwakeMode,
            MinWidth = 116,
        };
        AutomationProperties.SetName(awake, "保持唤醒");
        awake.SelectionChanged += (_, _) =>
        {
            if (awake.SelectedIndex < 0 || awake.SelectedIndex == _shell.KeepAwakeMode) return;
            var saved = _shell.SetKeepAwakeMode(awake.SelectedIndex);
            _shell.Engine.LogEvent("settings", "keep-awake", !saved);
            if (saved) return;
            awake.SelectedIndex = _shell.KeepAwakeMode;
            _shell.ShowToast("无法应用保持唤醒设置，已恢复原选项");
        };
        GeneralSection(GeneralGroup.Regular, "外观与启动",
            MakeSettingRow("外观模式", "", themeSeg, keywords: "主题 深色 浅色 跟随系统"),
            MakeSettingRow("登录时启动", startup.HasValue ? "登录 Windows 时自动打开 DeskFuse。" : "无法读取系统启动项。",
                loginSwitch, keywords: "开机 自动启动"));
        GeneralSection(GeneralGroup.Regular, "运行与发现",
            MakeSettingRow("保持唤醒", "选择「控制时」后，发送或接收键鼠输入期间会阻止自动休眠。退出应用即解除。",
                awake, keywords: "常亮 睡眠"),
            MakeSettingRow("暂停新配对", "暂停接受附近设备的新配对请求。已配对设备仍可发现和自动重连。",
                MakeSwitch(_state.NewPairingPaused, _shell.Engine.SetNewPairingPaused), keywords: "隐私"));
    }

    private void BuildFeatures()
    {
        GeneralSection(GeneralGroup.Features, "共享与控制",
            MakeSettingRow("键鼠共享", InputSummary(), OpenPage("管理键鼠共享", NavPage.Input), keywords: "跨屏 自由接管 屏幕排布"),
            MakeSettingRow("剪贴板同步", ClipboardScope, OpenSettings("管理权限", SettingsTab.Permissions), keywords: "管理权限"),
            MakeSettingRow("局域网传输", "管理文件传输与手机扫码快传。", OpenPage("打开传输", NavPage.Files)),
            MakeSettingRow("远程控制", "查看可用屏幕和应用。", OpenPage("查看屏幕与应用", NavPage.RemoteControl), keywords: "远程桌面"));
    }

    private string InputSummary()
    {
        if (_state.InputEmergencyPaused) return "键鼠共享已暂停，可在键鼠共享页恢复。";
        if (_state.ControlledByMac)
            return string.IsNullOrWhiteSpace(_state.InputControllerName)
                ? "正在接收其他设备的键鼠输入。" : $"正在接收「{_state.InputControllerName}」的键鼠输入。";
        if (_state.Controlling) return $"键鼠去向 · 本机 → 「{_state.DisplayPeerName}」";
        if (!_state.FreeHandoff) return _state.InputRoleState switch
        {
            "activeController" => _state.ScreenCrossingEnabled ? "可沿屏幕边缘将键鼠移到对端。" : "边缘跨屏已暂停。",
            "controlled" => $"等待「{_state.DisplayPeerName}」发送键鼠输入。",
            "controlledPaused" => "本机已暂停接收键鼠输入。",
            "controllerSuspended" => "本机已暂停发送，其他设备正在共享键鼠。",
            _ => "等待对端连接，可在键鼠共享中选择使用本机键鼠。",
        };
        if (_state.InputRoleState == "controlledPaused") return "本机已暂停接收键鼠输入。";
        if (!_state.Connected && _state.OnlinePeerCount == 0)
            return _state.Trusted ? "等待已配对设备上线。" : "添加电脑后即可安排屏幕位置。";
        if (_state.Connected && _state.PeerReceiverPaused) return $"「{_state.DisplayPeerName}」已暂停接收。";
        if (_state.Connected && !_state.PeerIncludedInLayout) return $"可将「{_state.DisplayPeerName}」加入屏幕排布。";
        if (!_state.ShareLocalMouse) return _state.ShareLocalKeyboard ? "本机仅共享键盘。" : "本机已关闭键鼠发送。";
        return _state.ScreenCrossingEnabled ? "自由接管 · 按屏幕排布移过边缘即可切换。" : "自由接管 · 边缘跨屏已暂停。";
    }

    private void BuildPointerControls()
    {
        const double pickerWidth = 132;
        ComboBox Pick(string name, NativeBridge.PointerOption option, int value, int[] choices, string[] labels)
        {
            var control = new ComboBox { ItemsSource = labels, SelectedIndex = Array.IndexOf(choices, value), MinWidth = pickerWidth };
            AutomationProperties.SetName(control, name);
            control.SelectionChanged += (_, _) =>
            {
                if (control.SelectedIndex >= 0) _shell.Engine.SetPointerOption(option, choices[control.SelectedIndex]);
            };
            return control;
        }
        ToggleSwitch Toggle(string name, NativeBridge.PointerOption option, bool value)
        {
            var control = MakeSwitch(value, enabled => _shell.Engine.SetPointerOption(option, enabled ? 1 : 0));
            AutomationProperties.SetName(control, name);
            return control;
        }
        var jumps = string.Join("、", _state.Peers.OrderBy(p => p.DeviceKey, StringComparer.Ordinal).Take(9)
            .Select((peer, i) => $"{i + 1} {peer.DisplayName}"));
        var shortcuts = (_state.FreeHandoff ? "本机可跨屏时" : "使用本机键鼠时") +
            "按住 Ctrl + Alt + Shift，再按 L 锁定或解锁，P 放行 5 秒，H 召回，0 切换本机与对方。" +
            "\n数字键可直达已加入排布的在线设备。" + (jumps.Length == 0 ? "" : "\n" + jumps);
        var swap = Toggle("交换 Windows 和 Ctrl", NativeBridge.PointerOption.SwapModifiers, _state.PointerSwapModifiers);
        swap.IsEnabled = !_state.Controlling;
        var trail = new ComboBox
        {
            ItemsSource = new[] { "关闭", "晃动时显示", "始终显示" },
            SelectedIndex = _shell.PointerTrailMode, MinWidth = pickerWidth,
        };
        var duration = new ComboBox
        {
            ItemsSource = Enumerable.Range(1, 10).Select(i => $"{i * 100} 毫秒").ToArray(),
            SelectedIndex = _shell.PointerTrailDurationMs / 100 - 1, MinWidth = pickerWidth,
        };
        AutomationProperties.SetName(trail, "指针尾迹");
        AutomationProperties.SetName(duration, "尾迹时长");
        var durationRow = new StackPanel();
        durationRow.Children.Add(new Border { Height = 1, Background = DFTheme.Brush("DFDividerBrush") });
        durationRow.Children.Add(MakeSettingRow("尾迹时长", "每段轨迹从出现到消失的时间。", duration));
        durationRow.Visibility = trail.SelectedIndex == 0 ? Visibility.Collapsed : Visibility.Visible;
        void SaveTrail()
        {
            if (trail.SelectedIndex < 0 || duration.SelectedIndex < 0) return;
            if (!_shell.SetPointerTrail(trail.SelectedIndex, (duration.SelectedIndex + 1) * 100))
            {
                _shell.ShowToast("无法保存指针尾迹设置，已恢复原选项");
                Rebuild();
                return;
            }
            durationRow.Visibility = trail.SelectedIndex == 0 ? Visibility.Collapsed : Visibility.Visible;
        }
        trail.SelectionChanged += (_, _) => SaveTrail();
        duration.SelectionChanged += (_, _) => SaveTrail();
        var trailSettings = new StackPanel
        {
            Tag = "指针尾迹 尾迹时长 鼠标轨迹 鼠标晃动轨迹 快速晃动 来回晃动 拖尾 毫秒",
        };
        trailSettings.Children.Add(MakeSettingRow("指针尾迹", "快速连续晃动 3 个来回后显示约 2 秒。拖动时隐藏。", trail));
        trailSettings.Children.Add(durationRow);
        GeneralSection(GeneralGroup.Input, "屏幕排布",
            MakeSettingRow("键鼠共享", InputSummary(), OpenPage("排列屏幕", NavPage.Input), keywords: "自由接管 排列屏幕"));
        GeneralSection(GeneralGroup.Input, "跨屏保护",
            MakeSettingRow("跨屏阻力", "继续向外推，或在 0.4 秒内再碰一次边缘。文件直拖不受影响。",
                Pick("跨屏阻力", NativeBridge.PointerOption.Resistance, _state.PointerResistance, [0, 1, 2], ["无", "中", "高"])),
            MakeSettingRow("角落保护", "从每条边的两端留出保护区，短接缝仍保留通道。",
                Pick("角落保护", NativeBridge.PointerOption.Corners, _state.PointerCorners, [0, 3, 5, 10, 15, 20], ["关闭", "3%", "5%", "10%", "15%", "20%"]),
                keywords: "边缘"),
            MakeSettingRow("全屏防误触", "全屏游戏或演示时阻止本机指针越界，可用快捷键临时放行。",
                Toggle("全屏防误触", NativeBridge.PointerOption.FullScreenGuard, _state.PointerFullScreenGuard)),
            MakeSettingRow("锁定指针", "临时停留在当前设备，Ctrl + Alt + Esc 仍可紧急返回。",
                Toggle("锁定指针", NativeBridge.PointerOption.Locked, _state.PointerLocked)));
        GeneralSection(GeneralGroup.Input, "指针移动",
            trailSettings,
            MakeSettingRow("远程指针速度", "仅在使用本机鼠标控制其他设备时生效。",
                Pick("远程指针速度", NativeBridge.PointerOption.Gain, _state.PointerGain, [50, 75, 100, 125, 150, 200], ["50%", "75%", "100%", "125%", "150%", "200%"])),
            MakeSettingRow("指针发送频率", "正常移动时的发送上限，实际频率取决于输入设备和链路。",
                Pick("指针发送频率", NativeBridge.PointerOption.PollLimit, _state.PointerPollLimit, [0, 125, 250, 500], ["默认", "125 Hz", "250 Hz", "500 Hz"])));
        GeneralSection(GeneralGroup.Input, "键盘与设备切换",
            MakeSettingRow("指针快捷键", shortcuts,
                Toggle("指针快捷键", NativeBridge.PointerOption.Shortcuts, _state.PointerShortcuts), keywords: "跳转"),
            MakeSettingRow("交换 Windows 和 Ctrl", "控制其他设备时交换左右两侧修饰键，返回本机后可更改。", swap));
    }

    private Button OpenSettings(string title, SettingsTab tab)
    {
        var button = new Button { Content = title, Tag = $"settings-{tab}", Style = DFTheme.Style("DFGlassPillButton") };
        button.Click += (_, _) => _shell.NavigateSettings(tab);
        return button;
    }

    private Button OpenPage(string title, NavPage page)
    {
        var button = new Button { Content = title, Tag = $"page-{page}", Style = DFTheme.Style("DFGlassPillButton") };
        button.Click += (_, _) =>
        {
            _shell.Navigate(page);
            if (Searching) _generalSearch.Text = "";
        };
        return button;
    }

    private string ClipboardScope => _state.Trusted
        ? $"与「{_state.DisplayPeerName}」的文本和图片同步{(_state.ClipboardEnabled ? "已开启" : "已暂停")}。" : "请先在设备页配对电脑。";

    private ToggleSwitch ClipboardSwitch()
    {
        var toggle = MakeSwitch(_state.ClipboardEnabled, enabled =>
        {
            _shell.Engine.SetClipboardSync(enabled);
            _shell.RefreshNow();
        });
        toggle.IsEnabled = _state.Trusted;
        AutomationProperties.SetName(toggle, "剪贴板同步");
        return toggle;
    }

    private void BuildPermissions()
    {
        var peer = _state.PeerFingerprint;
        var files = MakeSwitch(_state.ClipboardFilesEnabled, on => _shell.Engine.SetClipboardFilesEnabled(peer, on));
        files.IsEnabled = _state.ClipboardEnabled && !string.IsNullOrEmpty(peer);
        AutomationProperties.SetName(files, "跨设备复制文件");
        var deviceActions = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8 };
        deviceActions.Children.Add(_state.Connected
            ? DFTheme.MakeStatusPill("已连接", "DFSuccessBrush", "DFSuccessSoftBrush", "DFSuccessBrush")
            : DFTheme.MakeStatusPill(_state.Trusted ? "未连接" : "未配对", "DFSecondaryTextBrush", "DFSubtleSurfaceBrush", "DFSecondaryTextBrush"));
        deviceActions.Children.Add(OpenPage("管理设备", NavPage.Devices));
        _contentStack.Children.Add(MakeSection("当前设备", new UIElement[]
        {
            MakeSettingRow(_state.Trusted ? _state.DisplayPeerName : "配对电脑",
                _state.Trusted ? $"已信任 {Math.Max(1, _state.TotalPeerCount)} 台电脑，可在设备页切换或解除配对。" :
                "配对后可设置与这台电脑共享的内容。", deviceActions),
        }));
        _contentStack.Children.Add(MakeSection("剪贴板与文件", new UIElement[]
        {
            MakeSettingRow("剪贴板同步", _state.Trusted ? "与当前电脑同步复制的文本和图片。" : "请先配对设备。", ClipboardSwitch()),
            MakeSettingRow("跨设备复制文件", string.IsNullOrEmpty(peer) ? "请先配对设备。" :
                !_state.ClipboardEnabled ? "请先开启剪贴板同步。" :
                "共享复制的本机文件和文件夹，接收完成后可粘贴。缓存上限 1 GiB。", files),
        }));
        _contentStack.Children.Add(MakeSection("控制与发现", new UIElement[]
        {
            MakeSettingRow("接受键鼠控制", !_state.Connected ? "尚未连接电脑。" :
                _state.InputAllowed ? "当前允许对端控制本机键鼠。" : "当前未接受对端键鼠控制。", OpenPage("管理键鼠共享", NavPage.Input)),
            MakeSettingRow("局域网发现", _state.DiscoveryReady ? "发现服务已就绪。" : "发现服务尚未就绪，可在设备页检查连接。",
                DFTheme.MakeStatusPill(_state.DiscoveryReady ? "就绪" : "未就绪",
                    _state.DiscoveryReady ? "DFSuccessBrush" : "DFWarningBrush",
                    _state.DiscoveryReady ? "DFSuccessSoftBrush" : "DFWarningSoftBrush",
                    _state.DiscoveryReady ? "DFSuccessBrush" : "DFWarningBrush")),
        }));
    }

    private void BuildHistory()
    {
        var clearBtn = new Button { Style = DFTheme.Style("DFDangerButton"), Content = "清理剪贴板历史", MinHeight = 30 };
        clearBtn.Click += async (_, _) => await _shell.ConfirmHistoryCleanupAsync(XamlRoot);

        var policy = new Button { Style = DFTheme.Style("DFSecondaryButton"), Content = "设置保留与识别…" };
        policy.Click += ShowHistoryPolicy;
        var days = _shell.HistoryDays == 0 ? "不限天数" : $"保留 {_shell.HistoryDays} 天";
        var capacity = _shell.HistoryCapacityMiB == 0 ? "不限容量" : $"{_shell.HistoryCapacityMiB} MiB";
        var ocr = _shell.ImageOcrEnabled ? "已开启图片文字搜索" : "未开启图片文字搜索";

        GeneralSection(GeneralGroup.Clipboard, "剪贴板历史",
            MakeSettingRow("历史保留与图片识别", $"{days} · {capacity} · {ocr}", policy, keywords: "OCR 容量 大小 天数 搜索 识别 收集"),
            MakeValueRow("历史记录总数", $"{_history.Counts.Total:N0} 条（文字 {_history.Counts.Text} · 图片 {_history.Counts.Image} · 链接 {_history.Counts.Link}）"),
            MakeValueRow("收藏与列表", $"已收藏 {_history.Counts.Favorite} 条 · 自定义列表 {_history.Lists.Count} 个"),
            MakeSettingRow("清理本地历史缓存", "释放历史磁盘空间，不会删除已收藏或列表中的条目。", clearBtn, keywords: "清理剪贴板历史 内容"));
    }

    private void BuildClipboardShortcuts()
    {
        var shortcutError = new TextBlock
        {
            Foreground = DFTheme.Brush("DFWarningBrush"),
            TextWrapping = TextWrapping.Wrap,
            Visibility = Visibility.Collapsed,
        };
        void ReportShortcutResult(string? message)
        {
            _shell.Engine.LogEvent("settings", "history-shortcut", message is not null);
            if (message is null) { Rebuild(); return; }
            shortcutError.Text = message;
            shortcutError.Visibility = Visibility.Visible;
        }

        var shortcutSwitch = new ToggleSwitch { IsOn = _shell.HistoryHotkeyEnabled, OnContent = "", OffContent = "", MinWidth = 0 };
        AutomationProperties.SetName(shortcutSwitch, "启用剪贴板历史快捷键");
        shortcutSwitch.Toggled += OnShortcutToggled;
        void OnShortcutToggled(object sender, RoutedEventArgs args)
        {
            var result = _shell.SetHistoryHotkeyEnabled(shortcutSwitch.IsOn);
            if (result is not null)
            {
                shortcutSwitch.Toggled -= OnShortcutToggled;
                shortcutSwitch.IsOn = _shell.HistoryHotkeyEnabled;
                shortcutSwitch.Toggled += OnShortcutToggled;
            }
            ReportShortcutResult(result);
        }

        var shortcutButton = new Button { Style = DFTheme.Style("DFSecondaryButton"), Content = _shell.HistoryHotkeyLabel };
        AutomationProperties.SetName(shortcutButton, "录制剪贴板历史快捷键");
        shortcutButton.Click += async (_, _) =>
        {
            var error = await RecordHistoryHotkeyAsync();
            if (error is not null) ReportShortcutResult(error);
            else Rebuild();
        };
        var shortcutActions = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8 };
        shortcutActions.Children.Add(shortcutButton);
        if (!_shell.HistoryHotkeyIsDefault)
        {
            var reset = new Button { Style = DFTheme.Style("DFSecondaryButton"), Content = "恢复默认" };
            reset.Click += (_, _) => ReportShortcutResult(_shell.ResetHistoryHotkey());
            shortcutActions.Children.Add(reset);
        }

        var tools = MakeRows([
            MakeSettingRow("剪贴板浮窗快捷键", "在其他应用中打开剪贴板历史。", shortcutSwitch),
            MakeSettingRow("唤出快捷键", _shell.HistoryHotkeyEnabled && !_shell.HistoryHotkeyRegistered
                ? "当前组合键无法使用，请换一个。" : "点击组合键重新录制。", shortcutActions),
        ]);
        tools.Tag = $"常用工具 剪贴板浮窗快捷键 剪贴板历史快捷键 唤出快捷键 组合键 录制 恢复默认 {_shell.HistoryHotkeyLabel}";
        tools.Children.Add(shortcutError);
        GeneralSection(GeneralGroup.Clipboard, "浮窗与快捷键", tools);
    }

    private void BuildFiles()
    {
        var paste = MakeSwitch(_shell.PasteAsFileEnabled, _shell.SetPasteAsFileEnabled);
        AutomationProperties.SetName(paste, "粘贴为文件");
        GeneralSection(GeneralGroup.Files, "资源管理器右键菜单",
            MakeSettingRow("粘贴为文件", "在文件夹中右键选择 DeskFuse，将剪贴板内容保存到这里。Windows 11 可在“显示更多选项”中找到。",
                paste, keywords: "右键 菜单 图片 另存为"),
            MakeSettingRow("发送到其他电脑", "右键选中的文件或文件夹，展开 DeskFuse 后选择在线电脑。接收方确认后可打开支持的文件。",
                OpenPage("查看传输", NavPage.Files), keywords: "右键 在其他电脑打开"));
        GeneralSection(GeneralGroup.Files, "跨设备传递",
            MakeSettingRow("文件直拖", "在键鼠共享中对齐两台电脑的屏幕边缘。双方支持直拖时，可按住文件拖过边缘。",
                OpenPage("查看屏幕排布", NavPage.Input), keywords: "跨屏拖放 跨屏拖动 跨屏拖拽 文件拖拽 文件拖动 文件拖放"),
            MakeSettingRow("跨设备复制文件", "在权限中为当前电脑管理文件和文件夹的复制与粘贴。",
                OpenSettings("管理复制权限", SettingsTab.Permissions), keywords: "剪贴板同步"));
        var shelfToggle = MakeSwitch(_state.FileShelfEnabled, _shell.SetFileShelfEnabled);
        AutomationProperties.SetName(shelfToggle, "文件暂存抽屉");
        AutomationProperties.SetAutomationId(shelfToggle, "FileShelfEnabled");
        GeneralSection(GeneralGroup.Files, "文件暂存",
            MakeSettingRow("文件暂存抽屉", "开启后可通过右键菜单添加到暂存区，或拖住文件快速左右晃动 3 个来回。关闭后仍可直接跨屏拖放。",
                shelfToggle, keywords: "常用工具 暂存区 文件暂存区 拖动 鼠标"));
    }

    private async void ShowHistoryPolicy(object sender, RoutedEventArgs args)
    {
        uint[] days = { 0, 7, 14, 30, 90, 180, 365 };
        uint[] capacity = { 0, 256, 512, 1024, 2048, 4096 };
        var age = new ComboBox
        {
            Header = "保留时间",
            ItemsSource = days.Select(d => d == 0 ? "不限时间" : $"{d} 天").ToArray(),
            SelectedIndex = Array.IndexOf(days, _shell.HistoryDays),
        };
        var size = new ComboBox
        {
            Header = "普通记录容量",
            ItemsSource = capacity.Select(n => n == 0 ? "不限容量" : $"{n} MiB").ToArray(),
            SelectedIndex = Array.IndexOf(capacity, _shell.HistoryCapacityMiB),
        };
        var ocr = new ToggleSwitch { Header = "本机识别图片文字并加入搜索", IsOn = _shell.ImageOcrEnabled };
        var content = new StackPanel { Spacing = 12 };
        content.Children.Add(ocr);
        content.Children.Add(new TextBlock
        {
            Text = "识别不超过 1600 万像素的图片中的简体中文和英文。索引只在本机内存中保留，关闭后清除。",
            TextWrapping = TextWrapping.Wrap,
        });
        content.Children.Add(age);
        content.Children.Add(size);
        content.Children.Add(new TextBlock
        {
            Text = "应用后立即从最早的记录开始清理，无法撤销。普通记录最多保留 500 条。收藏、命名、列表、待同步和正在使用的记录不参与自动清理。",
            TextWrapping = TextWrapping.Wrap,
        });
        var dialog = new ContentDialog
        {
            Title = "历史保留与图片识别", XamlRoot = XamlRoot, Content = content,
            PrimaryButtonText = "应用", CloseButtonText = "取消", DefaultButton = ContentDialogButton.Close,
        };
        try
        {
            if (await dialog.ShowAsync() != ContentDialogResult.Primary || age.SelectedIndex < 0 || size.SelectedIndex < 0) return;
            var saved = _shell.SetHistoryPolicy(days[age.SelectedIndex], capacity[size.SelectedIndex], ocr.IsOn);
            _shell.Engine.LogEvent("settings", "history-policy", !saved);
            if (saved) Rebuild();
        }
        catch (System.Runtime.InteropServices.COMException) { _shell.ShowToast("请先关闭其他对话框。"); }
    }

    private async System.Threading.Tasks.Task<string?> RecordHistoryHotkeyAsync()
    {
        uint modifiers = 0;
        VirtualKey key = VirtualKey.None;
        var prompt = new Button { Content = "按下新的组合键", HorizontalAlignment = HorizontalAlignment.Stretch };
        var dialog = new ContentDialog
        {
            XamlRoot = XamlRoot,
            Title = "录制剪贴板历史快捷键",
            Content = prompt,
            PrimaryButtonText = "保存",
            CloseButtonText = "取消",
            IsPrimaryButtonEnabled = false,
            RequestedTheme = DFTheme.IsDark ? ElementTheme.Dark : ElementTheme.Light,
        };
        dialog.Opened += (_, _) => prompt.Focus(FocusState.Programmatic);
        static bool Down(VirtualKey value) => (Microsoft.UI.Input.InputKeyboardSource.GetKeyStateForCurrentThread(value) &
            global::Windows.UI.Core.CoreVirtualKeyStates.Down) != 0;
        prompt.PreviewKeyDown += (_, args) =>
        {
            var pressed = args.OriginalKey;
            if (pressed is VirtualKey.Escape or VirtualKey.Tab or VirtualKey.Enter) return;
            var mods = (Down(VirtualKey.Control) ? MainWindow.ModControl : 0) |
                       (Down(VirtualKey.Menu) ? MainWindow.ModAlt : 0) |
                       (Down(VirtualKey.Shift) ? MainWindow.ModShift : 0) |
                       (Down(VirtualKey.LeftWindows) || Down(VirtualKey.RightWindows) ? MainWindow.ModWindows : 0);
            args.Handled = true;
            if (!MainWindow.IsHistoryHotkeyValid(mods, pressed)) return;
            (modifiers, key) = (mods, pressed);
            prompt.Content = MainWindow.DescribeHistoryHotkey(mods, pressed);
            dialog.IsPrimaryButtonEnabled = true;
        };
        _shell.SetHistoryHotkeyRecording(true);
        ContentDialogResult result;
        try { result = await dialog.ShowAsync(); }
        finally { _shell.SetHistoryHotkeyRecording(false); }
        return result == ContentDialogResult.Primary ? _shell.SetHistoryHotkey(modifiers, key) : null;
    }

    private static string LogContent(EngineState state) => state.Log.Count > 0
        ? string.Join(Environment.NewLine, state.Log.AsEnumerable().Reverse()) : "暂无运行日志。";

    private bool _exporting;

    public async void ExportLogs(XamlRoot dialogRoot)
    {
        if (_exporting) return;
        _exporting = true;
        try
        {
            var ranges = new (string Label, TimeSpan? Duration)[]
            {
                ("最近 5 分钟", TimeSpan.FromMinutes(5)),
                ("最近 30 分钟", TimeSpan.FromMinutes(30)),
                ("最近 1 小时", TimeSpan.FromHours(1)),
                ("今天（本地零点起）", TimeSpan.Zero),
                ("近 7 天保留日志", null),
            };
            var picker = new ComboBox { Header = "日志范围", HorizontalAlignment = HorizontalAlignment.Stretch };
            foreach (var range in ranges) picker.Items.Add(range.Label);
            picker.SelectedIndex = 1;
            var dialog = new ContentDialog
            {
                XamlRoot = dialogRoot, Title = "导出诊断日志", Content = picker,
                PrimaryButtonText = "导出 ZIP", CloseButtonText = "取消",
                DefaultButton = ContentDialogButton.Primary,
            };
            if (await dialog.ShowAsync() != ContentDialogResult.Primary || picker.SelectedIndex < 0) return;

            var state = _shell.CurrentState;
            var root = state.DataDirectory;
            if (string.IsNullOrWhiteSpace(root)) { _shell.ShowToast("日志目录尚未就绪"); return; }
            var folder = Path.Combine(root, "Diagnostics");
            var now = DateTimeOffset.Now;
            var duration = ranges[picker.SelectedIndex].Duration;
            DateTimeOffset? since = duration switch
            {
                null => null,
                { } span when span == TimeSpan.Zero => new DateTimeOffset(now.LocalDateTime.Date),
                { } span => now - span,
            };
            var summary = $"DeskFuse {_shell.Updates.GetSnapshot().CurrentRelease.DisplayLabel}\n{Environment.OSVersion.VersionString}\n" +
                $"phase={state.Phase}\nonline_peers={state.OnlinePeerCount}\nwaiting_for_peer={state.WaitingForPeerConnection}\n" +
                $"input_role={state.InputRoleState}\ninput_allowed={state.InputAllowed}\ncontrolling={state.Controlling}\n" +
                $"controlled={state.ControlledByMac}\nreceiver_paused={state.PeerReceiverPaused}";
            await System.Threading.Tasks.Task.Run(() => DiagnosticArchive.Export(root, folder, since, now, summary));
            _shell.Engine.LogEvent("diagnostics", "exported");
            _shell.OpenFolderInExplorer(folder);
            _shell.ShowToast("已导出诊断日志，可将压缩包发给支持人员");
        }
        catch (Exception)
        {
            _shell.Engine.LogEvent("diagnostics", "export-failed", true);
            _shell.ShowToast("导出失败，请打开日志目录复制 deskfuse.log");
        }
        finally { _exporting = false; }
    }

    private UIElement BuildLogs()
    {
        var actionsRow = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8 };
        var copyLogBtn = new Button { Style = DFTheme.Style("DFPrimaryCtaButton"), Content = "复制最近日志" };
        copyLogBtn.Click += (_, _) =>
        {
            var pkg = new DataPackage();
            pkg.SetText(string.Join(Environment.NewLine, _state.Log));
            Clipboard.SetContent(pkg);
            _shell.ShowToast("已复制最近运行日志");
        };
        var openLogBtn = new Button { Style = DFTheme.Style("DFSecondaryButton"), Content = "打开日志目录" };
        openLogBtn.Click += (_, _) => _shell.OpenFolderInExplorer(_state.DataDirectory);
        actionsRow.Children.Add(copyLogBtn);
        actionsRow.Children.Add(openLogBtn);
        _logText = new TextBlock
        {
            Text = LogContent(_state), FontFamily = new FontFamily("Cascadia Mono, Consolas, Courier New"),
            FontSize = 11.5, LineHeight = 19, TextWrapping = TextWrapping.Wrap, IsTextSelectionEnabled = true,
            Foreground = DFTheme.Brush("DFSecondaryTextBrush"),
        };
        var logs = new StackPanel { Spacing = 12 };
        logs.Children.Add(actionsRow);
        logs.Children.Add(new ScrollViewer
        {
            VerticalScrollBarVisibility = ScrollBarVisibility.Auto, HorizontalScrollMode = ScrollMode.Disabled,
            MaxHeight = 320, Content = _logText,
        });
        return logs;
    }

    private async void ShowLogs(object sender, RoutedEventArgs args)
    {
        var dialog = new ContentDialog
        {
            XamlRoot = XamlRoot, Title = "最近运行日志", Content = BuildLogs(), CloseButtonText = "关闭",
        };
        try { await dialog.ShowAsync(); }
        catch (System.Runtime.InteropServices.COMException) { _shell.ShowToast("请先关闭其他对话框。"); }
        finally { _logText = null; }
    }

    private void BuildAbout()
    {
        var hero = new Border
        {
            Background = DFTheme.Brush("DFGlassBlockFillBrush"),
            BorderBrush = DFTheme.Brush("DFGlassBlockBorderBrush"),
            BorderThickness = new Thickness(1),
            CornerRadius = new CornerRadius(16),
            Padding = new Thickness(16),
        };
        var row = new Grid { ColumnSpacing = 16, VerticalAlignment = VerticalAlignment.Center };
        row.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        row.ColumnDefinitions.Add(new ColumnDefinition());
        row.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        row.Children.Add(new Image
        {
            Width = 54,
            Height = 54,
            Source = new Microsoft.UI.Xaml.Media.Imaging.BitmapImage(
                new Uri(DFTheme.IsDark ? "ms-appx:///Assets/DeskFuse-icon-dark.png" : "ms-appx:///Assets/DeskFuse-icon-light.png")),
            Stretch = Stretch.Uniform,
        });
        var txt = new StackPanel { Spacing = 4, VerticalAlignment = VerticalAlignment.Center };
        txt.Children.Add(new TextBlock { Text = "DeskFuse", FontSize = 18, FontWeight = FontWeights.SemiBold, Foreground = DFTheme.Brush("DFPrimaryTextBrush") });
        var version = _shell.Updates.GetSnapshot().CurrentRelease;
        txt.Children.Add(new TextBlock
        {
            Text = $"Windows Beta · 版本 {version.DisplayLabel}", FontSize = 12, IsTextSelectionEnabled = true, TextWrapping = TextWrapping.Wrap,
            Foreground = DFTheme.Brush("DFSecondaryTextBrush"),
        });
        Grid.SetColumn(txt, 1);
        row.Children.Add(txt);
        var links = new Button { Content = "支持链接", Style = DFTheme.Style("DFGlassPillButton"), VerticalAlignment = VerticalAlignment.Center };
        links.Click += (_, _) => _shell.ShowSupportLinks(links);
        Grid.SetColumn(links, 2);
        row.Children.Add(links);
        hero.Child = row;
        _contentStack.Children.Add(hero);
        _updateSection = new Border { Child = BuildUpdateSection() };
        _contentStack.Children.Add(_updateSection);

        var feedback = new Button { Content = "反馈问题…", Style = DFTheme.Style("DFGlassPillButton") };
        feedback.Click += (_, _) => DeskFuseSupport.OpenFeedback(_shell);
        var diagnostics = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8 };
        var viewLogs = new Button { Style = DFTheme.Style("DFSecondaryButton"), Content = "查看最近日志" };
        viewLogs.Click += ShowLogs;
        var exportBtn = new Button { Style = DFTheme.Style("DFSecondaryButton"), Content = "导出诊断日志…" };
        exportBtn.Click += (_, _) => ExportLogs(XamlRoot);
        diagnostics.Children.Add(viewLogs);
        diagnostics.Children.Add(exportBtn);
        _contentStack.Children.Add(MakeSection("帮助与诊断", new UIElement[]
        {
            MakeSettingRow("反馈问题", "打开 GitHub 问题页面。", feedback),
            MakeSettingRow("诊断日志", "查看、复制或打开日志目录。最多保留 7 天，可按时段导出 ZIP。", diagnostics),
        }));

        var openDirBtn = new Button { Style = DFTheme.Style("DFSecondaryButton"), Content = "打开目录" };
        openDirBtn.Click += (_, _) => _shell.OpenFolderInExplorer(_state.DataDirectory);
        _contentStack.Children.Add(MakeSection("这台 Windows", new UIElement[]
        {
            MakeValueRow("计算机名", _state.LocalDeviceName),
            MakeValueRow("系统架构", $"{Environment.OSVersion.VersionString} · x64"),
            MakeSettingRow("本地数据目录", _state.DataDirectory, openDirBtn, monoDetail: true),
        }));
        _contentStack.Children.Add(MakeSection("协议与兼容性", new UIElement[]
        {
            MakeValueRow("传输与安全", "TLS 1.3 · 双向证书互信 · 主动连接优先 QUIC，可回退 TCP"),
            MakeValueRow("远程控制", "Windows 作为被控端支持物理桌面。虚拟屏和独立应用窗口需连接支持这些功能的 Mac。"),
        }));

        Button Document(string label, string name)
        {
            var button = new Button { Content = label, Style = DFTheme.Style("DFSecondaryButton") };
            button.Click += (_, _) =>
            {
                try
                {
                    var file = Path.Combine(AppContext.BaseDirectory, name);
                    if (!File.Exists(file)) { _shell.ShowToast("安装包中缺少该文件"); return; }
                    var editor = new System.Diagnostics.ProcessStartInfo(Path.Combine(Environment.SystemDirectory, "notepad.exe"))
                        { UseShellExecute = false };
                    editor.ArgumentList.Add(file);
                    System.Diagnostics.Process.Start(editor)?.Dispose();
                }
                catch (System.ComponentModel.Win32Exception) { _shell.OpenFolderInExplorer(AppContext.BaseDirectory); }
            };
            return button;
        }
        var notices = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8 };
        notices.Children.Add(Document("许可", "LICENSE"));
        notices.Children.Add(Document("第三方声明", "THIRD_PARTY_NOTICES.md"));
        notices.Children.Add(Document("隐私说明", "PRIVACY.md"));
        _contentStack.Children.Add(MakeSection("许可与隐私", new UIElement[]
        {
            MakeSettingRow("MITNC-1.1", "© 2026 GodD6366", notices),
        }));
    }

    private UIElement BuildUpdateSection()
    {
        var snap = _shell.Updates.GetSnapshot();
        var rows = new System.Collections.Generic.List<UIElement>();

        if (snap.Phase == WindowsUpdatePhase.Downloading)
        {
            var fraction = snap.TotalBytes > 0 ? Math.Clamp((double)snap.ReceivedBytes / snap.TotalBytes, 0, 1) : 0;
            var pct = (int)Math.Round(fraction * 100);
            var dlStack = new StackPanel { Spacing = 8, Padding = new Thickness(0, 12, 0, 12) };
            var head = new Grid();
            head.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
            head.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
            var left = new TextBlock
            {
                Text = $"正在下载更新… {pct}%",
                FontSize = 13.5,
                FontWeight = FontWeights.Medium,
                Foreground = DFTheme.Brush("DFPrimaryTextBrush"),
                VerticalAlignment = VerticalAlignment.Center,
            };
            Grid.SetColumn(left, 0);
            head.Children.Add(left);

            var rightRow = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8, VerticalAlignment = VerticalAlignment.Center };
            rightRow.Children.Add(new TextBlock
            {
                Text = $"{DFFormat.Bytes((long)snap.ReceivedBytes)} / {DFFormat.Bytes((long)snap.TotalBytes)}",
                FontSize = 12,
                Foreground = DFTheme.Brush("DFSecondaryTextBrush"),
                VerticalAlignment = VerticalAlignment.Center,
            });
            var cancelBtn = new Button { Style = DFTheme.Style("DFSecondaryButton"), Content = "取消", MinHeight = 28, Padding = new Thickness(10, 4, 10, 4), FontSize = 12 };
            cancelBtn.Click += (_, _) => _shell.Updates.CancelActiveUpdate();
            rightRow.Children.Add(cancelBtn);
            Grid.SetColumn(rightRow, 1);
            head.Children.Add(rightRow);
            dlStack.Children.Add(head);
            dlStack.Children.Add(new ProgressBar { Minimum = 0, Maximum = 100, Value = pct, Height = 5, Foreground = DFTheme.Brush("DFAccentBrush") });
            rows.Add(dlStack);
        }
        else if (snap.Phase is WindowsUpdatePhase.Verifying or WindowsUpdatePhase.LaunchingInstaller)
        {
            var statusStack = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 10, Padding = new Thickness(0, 12, 0, 12), VerticalAlignment = VerticalAlignment.Center };
            statusStack.Children.Add(new ProgressRing { Width = 16, Height = 16, IsActive = true });
            statusStack.Children.Add(new TextBlock
            {
                Text = snap.Phase == WindowsUpdatePhase.Verifying ? "正在校验安装包 SHA-256…" : "正在启动安装程序…",
                FontSize = 13,
                Foreground = DFTheme.Brush("DFPrimaryTextBrush"),
                VerticalAlignment = VerticalAlignment.Center,
            });
            rows.Add(statusStack);
        }
        else if (snap.HasAvailableUpdate && snap.Offer is { } offer)
        {
            var actions = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8 };
            var notesBtn = new Button { Style = DFTheme.Style("DFSecondaryButton"), Content = "查看更新内容", MinHeight = 28, Padding = new Thickness(12, 4, 12, 4), FontSize = 12 };
            notesBtn.Click += (_, _) => _shell.OpenUpdateSheet();
            var installBtn = new Button { Style = DFTheme.Style("DFPrimaryCtaButton"), Content = "立即更新", MinHeight = 28, Padding = new Thickness(12, 4, 12, 4), FontSize = 12 };
            installBtn.Click += (_, _) => _shell.StartAvailableUpdate();
            actions.Children.Add(notesBtn);
            actions.Children.Add(installBtn);

            rows.Add(MakeSettingRow(
                $"发现新版本 {offer.VersionText}",
                $"大小 {DFFormat.Bytes((long)offer.Size)}，校验 SHA-256 通过后启动安装程序完成更新。",
                actions));
        }
        else
        {
            var statusTitle = snap.Phase == WindowsUpdatePhase.Failed && !string.IsNullOrWhiteSpace(snap.ErrorMessage)
                ? "检查更新失败"
                : (!string.IsNullOrWhiteSpace(snap.StatusNote) ? snap.StatusNote! : "自动更新已就绪");
            var statusDetail = snap.Phase == WindowsUpdatePhase.Failed && !string.IsNullOrWhiteSpace(snap.ErrorMessage)
                ? snap.ErrorMessage!
                : (snap.LastCheckedAt is { } checkedAt
                    ? $"每 12 小时自动检查一次更新 · 上次检查：{checkedAt:HH:mm}"
                    : "每 12 小时自动从 GitHub Releases 检查更新，失败时回退独立站点镜像。");

            var checkBtn = new Button
            {
                Style = DFTheme.Style("DFSecondaryButton"),
                Content = snap.Phase == WindowsUpdatePhase.Checking ? "检查中…" : "检查更新",
                IsEnabled = !snap.IsBusy,
                MinHeight = 28,
                Padding = new Thickness(12, 4, 12, 4),
                FontSize = 12,
            };
            checkBtn.Click += (_, _) => _ = _shell.Updates.CheckForUpdatesAsync(userInitiated: true);
            rows.Add(MakeSettingRow(statusTitle, statusDetail, checkBtn));
        }

        return MakeSection("软件更新", rows.ToArray());
    }

    private UIElement MakeSection(string title, UIElement[] rows, string? group = null)
    {
        var stack = new StackPanel { Spacing = 8 };
        var header = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 6, Margin = new Thickness(4, 0, 0, 0) };
        var icon = title switch
        {
            "外观与启动" => DFIconKind.Monitor,
            "运行与发现" => DFIconKind.Settings,
            "跨屏保护" or "共享与控制" or "协议与兼容性" => DFIconKind.Shield,
            "其他设置" => DFIconKind.Settings,
            "屏幕排布" or "指针移动" => DFIconKind.Monitor,
            "键盘与设备切换" or "浮窗与快捷键" => DFIconKind.Keyboard,
            "剪贴板历史" or "剪贴板与文件" => DFIconKind.Clipboard,
            "文件暂存" => DFIconKind.Inbox,
            "跨设备传递" => DFIconKind.Send,
            "软件更新" => DFIconKind.Download,
            "帮助与诊断" => DFIconKind.HelpCircle,
            "控制与发现" => DFIconKind.Wifi,
            "许可与隐私" => DFIconKind.FileText,
            _ => DFIconKind.Laptop,
        };
        header.Children.Add(DFIcons.Make(icon, 14, DFTheme.Brush("DFSecondaryTextBrush")));
        header.Children.Add(new TextBlock
        {
            Text = group == null ? title : $"{group}  /  {title}",
            FontSize = 12.5,
            FontWeight = FontWeights.SemiBold,
            Foreground = DFTheme.Brush("DFSecondaryTextBrush"),
        });
        stack.Children.Add(header);
        stack.Children.Add(new Border
        {
            Background = DFTheme.Brush("DFGlassBlockFillBrush"),
            BorderBrush = DFTheme.Brush("DFGlassBlockBorderBrush"),
            BorderThickness = new Thickness(1), CornerRadius = new CornerRadius(16),
            Padding = new Thickness(14, 4, 14, 4), Child = MakeRows(rows),
        });
        return stack;
    }

    private static StackPanel MakeRows(UIElement[] rows)
    {
        var list = new StackPanel();
        foreach (var row in rows)
        {
            if (list.Children.Count > 0) list.Children.Add(new Border { Height = 1, Background = DFTheme.Brush("DFDividerBrush") });
            list.Children.Add(row);
        }
        return list;
    }

    private FrameworkElement MakeSettingRow(string title, string detail, FrameworkElement control, bool monoDetail = false, string keywords = "")
    {
        var grid = new Grid
        {
            MinHeight = 48, Padding = new Thickness(0, 9, 0, 9), ColumnSpacing = 12,
            Tag = new SearchRow($"{title} {detail} {keywords}", control.Tag as string),
        };
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });

        var left = new StackPanel { Spacing = 3, VerticalAlignment = VerticalAlignment.Center };
        left.Children.Add(new TextBlock
        {
            Text = title,
            TextWrapping = TextWrapping.Wrap,
            FontSize = 13,
            FontWeight = FontWeights.Medium,
            Foreground = DFTheme.Brush("DFPrimaryTextBrush"),
        });
        if (!string.IsNullOrWhiteSpace(detail))
        {
            left.Children.Add(new TextBlock
            {
                Text = detail,
                IsTextSelectionEnabled = monoDetail,
                FontSize = monoDetail ? 11.5 : 12,
                FontFamily = monoDetail ? new FontFamily("Cascadia Mono, Consolas, Courier New") : new FontFamily("Segoe UI Variable Text, Segoe UI, Microsoft YaHei UI"),
                Foreground = DFTheme.Brush("DFSecondaryTextBrush"),
                TextWrapping = TextWrapping.Wrap,
            });
        }
        Grid.SetColumn(left, 0);
        grid.Children.Add(left);

        control.VerticalAlignment = VerticalAlignment.Center;
        Grid.SetColumn(control, 1);
        grid.Children.Add(control);
        if (control is ToggleSwitch && string.IsNullOrEmpty(AutomationProperties.GetName(control)))
            AutomationProperties.SetName(control, title);
        if (control is not ToggleSwitch)
        {
            // Keep grouped actions together without squeezing the description into a narrow strip.
            var breakpoint = (control is StackPanel or Border) || monoDetail ? 500 : 400;
            grid.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
            grid.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
            grid.SizeChanged += (sender, args) =>
            {
                var row = (Grid)sender;
                var action = (FrameworkElement)row.Children[1];
                var stack = args.NewSize.Width < breakpoint;
                if (stack == (Grid.GetRow(action) == 1)) return;
                Grid.SetColumnSpan((FrameworkElement)row.Children[0], stack ? 2 : 1);
                Grid.SetRow(action, stack ? 1 : 0);
                Grid.SetColumn(action, stack ? 0 : 1);
                Grid.SetColumnSpan(action, stack ? 2 : 1);
                action.HorizontalAlignment = stack ? HorizontalAlignment.Left : HorizontalAlignment.Stretch;
                row.RowSpacing = stack ? 8 : 0;
            };
        }
        return grid;
    }

    private FrameworkElement MakeValueRow(string title, string value)
    {
        var grid = new Grid { Padding = new Thickness(0, 12, 0, 12), ColumnSpacing = 16, Tag = $"{title} {value}" };
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });

        var left = new TextBlock
        {
            Text = title,
            FontSize = 13.5,
            FontWeight = FontWeights.Medium,
            Foreground = DFTheme.Brush("DFPrimaryTextBrush"),
            VerticalAlignment = VerticalAlignment.Center,
        };
        var right = new TextBlock
        {
            Text = value,
            FontSize = 12.5,
            Foreground = DFTheme.Brush("DFSecondaryTextBrush"),
            HorizontalAlignment = HorizontalAlignment.Right,
            TextAlignment = TextAlignment.Right,
            TextWrapping = TextWrapping.Wrap,
            VerticalAlignment = VerticalAlignment.Center,
        };
        Grid.SetColumn(left, 0);
        Grid.SetColumn(right, 1);
        grid.Children.Add(left);
        grid.Children.Add(right);
        return grid;
    }

    private ToggleSwitch MakeSwitch(bool isOn, Action<bool> onChanged)
    {
        var sw = new ToggleSwitch
        {
            IsOn = isOn,
            OnContent = "",
            OffContent = "",
            MinWidth = 0,
        };
        sw.Toggled += (_, _) => onChanged(sw.IsOn);
        return sw;
    }
}
