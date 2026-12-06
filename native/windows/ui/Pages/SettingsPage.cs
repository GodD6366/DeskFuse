using System;
using System.Linq;
using Microsoft.UI;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using Windows.ApplicationModel.DataTransfer;

namespace DeskFuse.Windows;

public sealed class SettingsPage : UserControl, IRefreshablePage
{
    private readonly IAppShell _shell;
    private EngineState _state = new();
    private ClipboardHistoryData _history = new();
    private SettingsTab _tab = SettingsTab.General;

    private readonly StackPanel _subNavStack = new() { Spacing = 2 };
    private readonly StackPanel _contentStack = new()
    {
        Spacing = 16,
        MaxWidth = 720,
        HorizontalAlignment = HorizontalAlignment.Left,
    };
    private Border? _subNavBorder;

    public SettingsPage(IAppShell shell)
    {
        _shell = shell;
        BuildLayout();
    }

    public void UpdateState(EngineState state, ClipboardHistoryData history)
    {
        _state = state;
        _history = history;
        Rebuild();
    }

    public void OnThemeChanged()
    {
        if (_subNavBorder is not null) _subNavBorder.BorderBrush = DFTheme.Brush("DFDividerBrush");
        Rebuild();
    }

    private void BuildLayout()
    {
        var grid = new Grid();
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(176) });
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });

        _subNavBorder = new Border
        {
            BorderBrush = DFTheme.Brush("DFDividerBrush"),
            BorderThickness = new Thickness(0, 0, 1, 0),
            Padding = new Thickness(12, 16, 12, 16),
            Child = _subNavStack,
        };
        Grid.SetColumn(_subNavBorder, 0);
        grid.Children.Add(_subNavBorder);

        var contentWrapper = new Grid
        {
            Padding = new Thickness(28, 18, 28, 28),
            HorizontalAlignment = HorizontalAlignment.Stretch,
        };
        _contentStack.HorizontalAlignment = HorizontalAlignment.Stretch;
        contentWrapper.Children.Add(_contentStack);

        var scroll = new ScrollViewer
        {
            VerticalScrollBarVisibility = ScrollBarVisibility.Auto,
            HorizontalScrollBarVisibility = ScrollBarVisibility.Disabled,
            HorizontalScrollMode = ScrollMode.Disabled,
            Content = contentWrapper,
        };
        Grid.SetColumn(scroll, 1);
        grid.Children.Add(scroll);

        Content = grid;
    }

    private void Rebuild()
    {
        _subNavStack.Children.Clear();
        AddTabBtn(SettingsTab.General, "通用", DFIconKind.Settings);
        AddTabBtn(SettingsTab.Clipboard, "剪贴板", DFIconKind.Clipboard);
        AddTabBtn(SettingsTab.Logs, "诊断日志", DFIconKind.Terminal);
        AddTabBtn(SettingsTab.About, "关于", DFIconKind.Shield);

        _contentStack.Children.Clear();
        switch (_tab)
        {
            case SettingsTab.General: BuildGeneral(); break;
            case SettingsTab.Clipboard: BuildClipboard(); break;
            case SettingsTab.Logs: BuildLogs(); break;
            case SettingsTab.About: BuildAbout(); break;
        }
    }

    private void AddTabBtn(SettingsTab tab, string label, DFIconKind icon)
    {
        bool active = _tab == tab;
        var btn = new Button
        {
            Style = DFTheme.Style("DFNavItemButton"),
            Height = 34,
            Background = active ? DFTheme.Brush("DFCardBackgroundBrush") : new SolidColorBrush(Colors.Transparent),
            BorderBrush = active ? DFTheme.Brush("DFBorderBrush") : new SolidColorBrush(Colors.Transparent),
        };
        var row = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 9, VerticalAlignment = VerticalAlignment.Center };
        row.Children.Add(DFIcons.Make(icon, 14, active ? DFTheme.Brush("DFAccentBrush") : DFTheme.Brush("DFSecondaryTextBrush")));
        row.Children.Add(new TextBlock
        {
            Text = label,
            FontSize = 13,
            FontWeight = active ? FontWeights.SemiBold : FontWeights.Normal,
            Foreground = active ? DFTheme.Brush("DFPrimaryTextBrush") : DFTheme.Brush("DFSecondaryTextBrush"),
        });
        btn.Content = row;
        btn.Click += (_, _) =>
        {
            _tab = tab;
            _shell.SetSettingsBreadcrumb(tab);
            Rebuild();
        };
        _subNavStack.Children.Add(btn);
    }

    private void BuildGeneral()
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

        _contentStack.Children.Add(MakeSection("外观", new UIElement[]
        {
            MakeSettingRow("外观模式", "浅色与深色模式使用与 macOS DeskFuse 统一的设计令牌。", themeSeg),
        }));

        // Core feature toggles
        var clipToggle = MakeSwitch(_state.ClipboardEnabled, on =>
        {
            _shell.Engine.SetClipboardSync(on);
            _shell.ShowToast(on ? "已开启剪贴板跨设备同步" : "已关闭剪贴板跨设备同步");
            _shell.RefreshNow();
        });
        var roleSummary = _state.InputRoleState switch
        {
            "activeController" => "当前为主控端（边缘跨屏" + (_state.ScreenCrossingEnabled ? "已开启" : "已暂停") + "）",
            "controlled" => $"当前为被控端（由 {_state.DisplayPeerName} 主控）",
            "controlledPaused" => "已暂停接受远程键鼠控制",
            "controllerSuspended" => "主控已自动退让至其他设备",
            _ => "等待主控连接（可在键鼠共享页启用本机主控）",
        };
        var openInputBtn = new Button
        {
            Style = DFTheme.Style("DFSecondaryButton"),
            Content = "管理键鼠共享",
            MinHeight = 28,
            Padding = new Thickness(12, 4, 12, 4),
            FontSize = 12,
        };
        openInputBtn.Click += (_, _) => _shell.Navigate(NavPage.Input);

        _contentStack.Children.Add(MakeSection("功能", new UIElement[]
        {
            MakeSettingRow("剪贴板跨设备同步", "开启后，在 Windows 与已配对 Mac 间自动同步文本与图片。", clipToggle),
            MakeSettingRow("键鼠共享角色与屏幕排布", roleSummary, openInputBtn),
        }));

        // This Windows device info
        var openDirBtn = new Button { Style = DFTheme.Style("DFSecondaryButton"), Content = "打开目录", MinHeight = 28, Padding = new Thickness(10, 4, 10, 4), FontSize = 12 };
        openDirBtn.Click += (_, _) => _shell.OpenFolderInExplorer(_state.DataDirectory);

        _contentStack.Children.Add(MakeSection("这台 Windows", new UIElement[]
        {
            MakeValueRow("计算机名", _state.LocalDeviceName),
            MakeValueRow("系统架构", $"{Environment.OSVersion.VersionString} · x64"),
            MakeSettingRow("本地数据目录", _state.DataDirectory, openDirBtn, monoDetail: true),
        }));
    }

    private void BuildClipboard()
    {
        var clipToggle = MakeSwitch(_state.ClipboardEnabled, on =>
        {
            _shell.Engine.SetClipboardSync(on);
            _shell.RefreshNow();
        });

        var clearBtn = new Button { Style = DFTheme.Style("DFDangerButton"), Content = "清理非收藏记录", MinHeight = 30 };
        clearBtn.Click += async (_, _) =>
        {
            var dialog = new ContentDialog
            {
                XamlRoot = XamlRoot,
                Title = "清理未收藏的历史记录？",
                Content = "将删除所有未收藏且未归入自定义列表的剪贴板记录及本地图片缓存，收藏和列表内容会保留。",
                PrimaryButtonText = "清理",
                CloseButtonText = "取消",
                DefaultButton = ContentDialogButton.Close,
                RequestedTheme = DFTheme.IsDark ? ElementTheme.Dark : ElementTheme.Light,
            };
            if (await dialog.ShowAsync() == ContentDialogResult.Primary)
            {
                _shell.Engine.ClearHistory();
                _shell.ShowToast("已清理非收藏剪贴板历史");
                _shell.RefreshNow();
            }
        };

        _contentStack.Children.Add(MakeSection("剪贴板同步与历史", new UIElement[]
        {
            MakeSettingRow("跨设备同步文本与图片", "单次跨设备同步上限 1 MiB；本地历史记录仍会保留全部常规复制内容。", clipToggle),
            MakeValueRow("历史记录总数", $"{_history.Counts.Total:N0} 条（文字 {_history.Counts.Text} · 图片 {_history.Counts.Image} · 链接 {_history.Counts.Link}）"),
            MakeValueRow("收藏与列表", $"已收藏 {_history.Counts.Favorite} 条 · 自定义列表 {_history.Lists.Count} 个"),
            MakeSettingRow("清理本地历史缓存", "释放历史磁盘空间，不会删除已收藏或列表中的条目。", clearBtn),
        }));
    }

    private void BuildLogs()
    {
        var actionsRow = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8 };
        var copyLogBtn = new Button { Style = DFTheme.Style("DFPrimaryCtaButton"), Content = "复制全部日志" };
        copyLogBtn.Click += (_, _) =>
        {
            var pkg = new DataPackage();
            pkg.SetText(string.Join(Environment.NewLine, _state.Log));
            Clipboard.SetContent(pkg);
            _shell.ShowToast("已复制全部运行日志");
        };
        var openLogBtn = new Button { Style = DFTheme.Style("DFSecondaryButton"), Content = "打开日志目录" };
        openLogBtn.Click += (_, _) => _shell.OpenFolderInExplorer(_state.DataDirectory);
        actionsRow.Children.Add(copyLogBtn);
        actionsRow.Children.Add(openLogBtn);

        var logText = _state.Log.Count > 0
            ? string.Join(Environment.NewLine, _state.Log.AsEnumerable().Reverse())
            : "暂无运行日志。";

        var logBox = new Border
        {
            Background = DFTheme.Brush("DFStageBackgroundBrush"),
            BorderBrush = DFTheme.Brush("DFBorderBrush"),
            BorderThickness = new Thickness(1),
            CornerRadius = new CornerRadius(10),
            Padding = new Thickness(14),
            MaxHeight = 420,
            Child = new ScrollViewer
            {
                VerticalScrollBarVisibility = ScrollBarVisibility.Auto,
                Content = new TextBlock
                {
                    Text = logText,
                    FontFamily = new FontFamily("Cascadia Mono, Consolas, Courier New"),
                    FontSize = 11.5,
                    LineHeight = 19,
                    TextWrapping = TextWrapping.Wrap,
                    IsTextSelectionEnabled = true,
                    Foreground = DFTheme.Brush("DFSecondaryTextBrush"),
                },
            },
        };

        var card = new Border
        {
            Background = DFTheme.Brush("DFCardBackgroundBrush"),
            BorderBrush = DFTheme.Brush("DFBorderBrush"),
            BorderThickness = new Thickness(1),
            CornerRadius = new CornerRadius(14),
            Padding = new Thickness(18),
            Child = new StackPanel
            {
                Spacing = 12,
                Children =
                {
                    new Grid
                    {
                        Children =
                        {
                            new TextBlock
                            {
                                Text = "引擎运行日志（按最新倒序）",
                                FontSize = 14,
                                FontWeight = FontWeights.SemiBold,
                                VerticalAlignment = VerticalAlignment.Center,
                                Foreground = DFTheme.Brush("DFPrimaryTextBrush"),
                            },
                            new Border { HorizontalAlignment = HorizontalAlignment.Right, Child = actionsRow },
                        },
                    },
                    logBox,
                },
            },
        };
        _contentStack.Children.Add(card);
    }

    private void BuildAbout()
    {
        var hero = new Border
        {
            Background = DFTheme.Brush("DFCardBackgroundBrush"),
            BorderBrush = DFTheme.Brush("DFBorderBrush"),
            BorderThickness = new Thickness(1),
            CornerRadius = new CornerRadius(16),
            Padding = new Thickness(24),
        };
        var row = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 16, VerticalAlignment = VerticalAlignment.Center };
        row.Children.Add(new Border
        {
            Width = 54,
            Height = 54,
            CornerRadius = new CornerRadius(13),
            Child = new Image
            {
                Source = new Microsoft.UI.Xaml.Media.Imaging.BitmapImage(new Uri("ms-appx:///Assets/DeskFuse-icon.png")),
                Stretch = Stretch.UniformToFill,
            },
        });
        var txt = new StackPanel { Spacing = 4, VerticalAlignment = VerticalAlignment.Center };
        txt.Children.Add(new TextBlock { Text = "DeskFuse for Windows", FontSize = 17, FontWeight = FontWeights.SemiBold, Foreground = DFTheme.Brush("DFPrimaryTextBrush") });
        txt.Children.Add(new TextBlock { Text = "v2 原生预览版 · C++23 核心协议栈 + WinUI 3 界面", FontSize = 12.5, Foreground = DFTheme.Brush("DFSecondaryTextBrush") });
        row.Children.Add(txt);
        hero.Child = row;
        _contentStack.Children.Add(hero);

        _contentStack.Children.Add(MakeSection("协议与当前范围", new UIElement[]
        {
            MakeValueRow("传输与安全", "TLS 1.3 · 双向证书互信 · deskfuse/2-tcp"),
            MakeValueRow("已接入核心能力", "局域网自动发现与双向配对 · 剪贴板历史与同步 · 双向键鼠共享 · Mac 远程桌面 · 局域网文件传输"),
            MakeValueRow("当前已知边界", "暂未包含 QUIC 传输、Windows 桌面反向串流与文件夹传输"),
        }));
    }

    private UIElement MakeSection(string title, UIElement[] rows)
    {
        var stack = new StackPanel { Spacing = 8 };
        stack.Children.Add(new TextBlock
        {
            Text = title,
            FontSize = 12.5,
            FontWeight = FontWeights.SemiBold,
            Foreground = DFTheme.Brush("DFSecondaryTextBrush"),
            Margin = new Thickness(4, 0, 0, 0),
        });

        var list = new StackPanel { Spacing = 0 };
        for (int i = 0; i < rows.Length; i++)
        {
            if (i > 0) list.Children.Add(new Border { Height = 1, Background = DFTheme.Brush("DFDividerBrush") });
            list.Children.Add(rows[i]);
        }

        stack.Children.Add(new Border
        {
            Background = DFTheme.Brush("DFCardBackgroundBrush"),
            BorderBrush = DFTheme.Brush("DFBorderBrush"),
            BorderThickness = new Thickness(1),
            CornerRadius = new CornerRadius(14),
            Padding = new Thickness(18, 4, 18, 4),
            Child = list,
        });
        return stack;
    }

    private UIElement MakeSettingRow(string title, string detail, FrameworkElement control, bool monoDetail = false)
    {
        var grid = new Grid { Padding = new Thickness(0, 12, 0, 12), ColumnSpacing = 16 };
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });

        var left = new StackPanel { Spacing = 3, VerticalAlignment = VerticalAlignment.Center };
        left.Children.Add(new TextBlock
        {
            Text = title,
            FontSize = 13.5,
            FontWeight = FontWeights.Medium,
            Foreground = DFTheme.Brush("DFPrimaryTextBrush"),
        });
        if (!string.IsNullOrWhiteSpace(detail))
        {
            left.Children.Add(new TextBlock
            {
                Text = detail,
                FontSize = monoDetail ? 11.5 : 12,
                FontFamily = monoDetail ? new FontFamily("Cascadia Mono, Consolas, Courier New") : new FontFamily("Segoe UI Variable Text, Segoe UI, Microsoft YaHei UI"),
                Foreground = DFTheme.Brush("DFSecondaryTextBrush"),
                TextWrapping = TextWrapping.Wrap,
            });
        }
        Grid.SetColumn(left, 0);
        grid.Children.Add(left);

        if (control is FrameworkElement fe) fe.VerticalAlignment = VerticalAlignment.Center;
        Grid.SetColumn(control, 1);
        grid.Children.Add(control);
        return grid;
    }

    private UIElement MakeValueRow(string title, string value)
    {
        var grid = new Grid { Padding = new Thickness(0, 12, 0, 12), ColumnSpacing = 16 };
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
