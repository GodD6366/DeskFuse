using System;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Windows.ApplicationModel.DataTransfer;
using Windows.System;

namespace DeskFuse.Windows;

internal static class DeskFuseSupport
{
    public static void OpenFeedback(IAppShell shell) => Open(shell, "https://github.com/GodD6366/DeskFuse/issues/new/choose");

    public static async void Open(IAppShell shell, string url)
    {
        try
        {
            if (await Launcher.LaunchUriAsync(new Uri(url))) return;
        }
        catch (Exception) { }
        shell.ShowToast("无法打开网页，请检查默认浏览器设置。");
    }
}

public sealed partial class MainWindow
{
    private static MenuFlyoutItem MenuAction(string label, Action action)
    {
        var item = new MenuFlyoutItem { Text = label };
        item.Click += (_, _) => action();
        return item;
    }

    private void BuildPageMenus()
    {
        foreach (var (page, name) in new[]
        {
            (NavPage.Clipboard, "剪贴板"), (NavPage.Input, "键鼠共享"), (NavPage.RemoteControl, "远程控制"),
            (NavPage.Files, "局域网传输"), (NavPage.Devices, "设备"),
        })
            PageMenu.Items.Add(MenuAction(name, () => Navigate(page)));

        PageMenu.Items.Add(new MenuFlyoutSeparator());
        foreach (var tab in Enum.GetValues<SettingsTab>())
        {
            var title = SettingsPage.TabTitle(tab);
            var button = new Button
            {
                Style = DFTheme.Style("DFNavItemButton"), Tag = tab, Height = 29,
                Padding = new Thickness(14, 0, 10, 0), CornerRadius = new CornerRadius(7),
                FontSize = 13, Content = title, HorizontalContentAlignment = HorizontalAlignment.Left,
            };
            button.Click += (_, _) => NavigateSettings(tab);
            SettingsNavigation.Children.Add(button);
            PageMenu.Items.Add(MenuAction("设置 · " + title, () => NavigateSettings(tab)));
        }
    }

    private void ThemeToggle_Click(object sender, RoutedEventArgs e)
    {
        var menu = new MenuFlyout();
        foreach (var (mode, title) in new[] { ("system", "跟随系统"), ("light", "浅色"), ("dark", "深色") })
        {
            var item = new ToggleMenuFlyoutItem { Text = title, IsChecked = _themePreference == mode };
            item.Click += (_, _) => ApplyThemePreference(mode);
            menu.Items.Add(item);
        }
        menu.ShowAt(ThemeToggleButton);
    }

    private void Feedback_Click(object sender, RoutedEventArgs e) => DeskFuseSupport.OpenFeedback(this);

    private void ExportLogs_Click(object sender, RoutedEventArgs e) => ((SettingsPage)_pages[NavPage.Settings]).ExportLogs(RootGrid.XamlRoot);

    private void CopyDiagnostics_Click(object sender, RoutedEventArgs e) => CopyEnvironment();

    private void CopyEnvironment()
    {
        var version = Updates.GetSnapshot().CurrentRelease.DisplayLabel;
        var data = new DataPackage();
        data.SetText($"DeskFuse {version}\n{Environment.OSVersion.VersionString} · x64\n" +
            $"已连接 {CurrentState.OnlinePeerCount} 台 · 外观 {ThemePreference}");
        try
        {
            Clipboard.SetContent(data);
            ShowToast("已复制版本与环境信息");
        }
        catch (Exception) { ShowToast("剪贴板暂不可用，请稍后重试。"); }
    }

    private void HelpMenu_Click(object sender, RoutedEventArgs e) => ShowSupportLinks(HelpButton);

    public void ShowSupportLinks(FrameworkElement anchor)
    {
        var menu = new MenuFlyout();
        menu.Items.Add(MenuAction("快捷键与使用说明", ShowShortcutHelp));
        menu.Items.Add(MenuAction("反馈问题…", () => DeskFuseSupport.OpenFeedback(this)));
        menu.Items.Add(MenuAction("导出诊断日志…", () => ((SettingsPage)_pages[NavPage.Settings]).ExportLogs(RootGrid.XamlRoot)));
        menu.Items.Add(MenuAction("复制版本与环境信息", CopyEnvironment));
        menu.Items.Add(new MenuFlyoutSeparator());
        menu.Items.Add(MenuAction("官方网站", () => DeskFuseSupport.Open(this, "https://deskfuse.godd.cc")));
        menu.Items.Add(MenuAction("已报告的问题", () => DeskFuseSupport.Open(this, "https://github.com/GodD6366/DeskFuse/issues")));
        menu.Items.Add(MenuAction("发行说明", () => DeskFuseSupport.Open(this, "https://github.com/GodD6366/DeskFuse/releases")));
        menu.ShowAt(anchor);
    }

    private bool ShortcutUnavailable => HistoryHotkeyEnabled && !HistoryHotkeyRegistered && !_recordingHistoryHotkey;
    private bool NeedsAttention => CurrentState.Phase == "error" || CurrentState.HasTransferError ||
        ShortcutUnavailable || _updateSnapshot.Phase == WindowsUpdatePhase.Failed;

    private void RefreshHealthIndicator()
    {
        HealthText.Text = NeedsAttention ? "需要处理" : CurrentState.Trusted ? "运行状态" : "添加电脑";
        HealthDot.Fill = DFTheme.Brush(NeedsAttention ? "DFWarningBrush" :
            CurrentState.Connected ? "DFSuccessBrush" : "DFTertiaryTextBrush");
    }

    private void ShowHealth_Click(object sender, RoutedEventArgs e)
    {
        if (!CurrentState.Trusted && !NeedsAttention)
        {
            OpenPairDialog();
            return;
        }
        var menu = new MenuFlyout();
        menu.Items.Add(MenuAction(CurrentState.Phase == "error" ? "连接异常 · 查看设备" :
            CurrentState.Connected ? $"已连接 {CurrentState.OnlinePeerCount} 台 · 管理设备" : "未连接 · 查看设备",
            () => Navigate(NavPage.Devices)));
        if (CurrentState.HasTransferError)
            menu.Items.Add(MenuAction("传输失败 · 查看任务", () => Navigate(NavPage.Files)));
        if (ShortcutUnavailable)
            menu.Items.Add(MenuAction("快捷键不可用 · 重新设置", () => NavigateSettings(SettingsTab.General)));
        if (_updateSnapshot.Phase == WindowsUpdatePhase.Failed)
            menu.Items.Add(MenuAction("更新失败 · 查看详情", () => NavigateSettings(SettingsTab.About)));
        menu.Items.Add(MenuAction("检查共享权限", () => NavigateSettings(SettingsTab.Permissions)));
        menu.ShowAt(HealthButton);
    }
}
