using System;
using System.Linq;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Windows.ApplicationModel.DataTransfer;

namespace DeskFuse.Windows;

public sealed class FilesPage : UserControl, IRefreshablePage
{
    private readonly MobileSharePanel _mobile;
    internal void StopMobileShare() => _mobile.Shutdown();

    private readonly IAppShell _shell;
    private EngineState _state = new();
    private bool _dragHighlighted;
    private string? _pendingPeer;

    private readonly StackPanel _alerts = new() { Spacing = 12 };
    private readonly Border _hub = new() { BorderThickness = new Thickness(1), CornerRadius = new CornerRadius(18) };
    private readonly Border _send = new();
    private readonly Border _split = new();
    private readonly Border _line = new() { Height = 1 };
    private readonly Border _queue = new();
    private ProgressBar? _progress;
    private TextBlock? _phase;
    private TextBlock? _bytes;
    private readonly StackPanel _history = new();
    private readonly TextBlock _queueCount = new() { FontSize = 12, HorizontalAlignment = HorizontalAlignment.Right };

    private void SendSelection(string peer, string[] paths)
    {
        if (paths.Length == 0) return;
        if (!CanSendNow || peer != _shell.Engine.GetState().ActivePeerKey)
        {
            _shell.ShowToast("连接或传输状态已变化，请重新选择");
            return;
        }
        if (paths.Length > 4096 || paths.Any(string.IsNullOrWhiteSpace))
        {
            _shell.ShowToast("请选择有本地路径的文件或文件夹，最多 4096 项");
            return;
        }
        _shell.Engine.SendFiles(paths, peer);
        _shell.ShowToast($"正在准备发送 {paths.Length} 个项目");
        _shell.RefreshNow();
    }

    public FilesPage(IAppShell shell)
    {
        _shell = shell;
        _mobile = new MobileSharePanel(shell);
        var top = new Grid();
        top.ColumnDefinitions.Add(new ColumnDefinition());
        top.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        top.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        top.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        top.Children.Add(_send);
        top.Children.Add(_mobile);
        top.Children.Add(_split);
        void Arrange(bool wide)
        {
            Grid.SetColumn(_mobile, wide ? 1 : 0);
            Grid.SetRow(_mobile, wide ? 0 : 1);
            _mobile.Width = wide ? 380 : double.NaN;
            _split.VerticalAlignment = wide ? VerticalAlignment.Stretch : VerticalAlignment.Bottom;
            _split.HorizontalAlignment = wide ? HorizontalAlignment.Right : HorizontalAlignment.Stretch;
            _split.Width = wide ? 1 : double.NaN;
            _split.Height = wide ? double.NaN : 1;
        }
        Arrange(false);
        top.SizeChanged += (_, e) =>
        {
            if ((e.NewSize.Width >= 750) != (e.PreviousSize.Width >= 750)) Arrange(e.NewSize.Width >= 750);
        };
        var hub = new StackPanel();
        hub.Children.Add(top);
        hub.Children.Add(_line);
        var tasks = new StackPanel { Spacing = 10, Padding = new Thickness(16) };
        var heading = new Grid();
        var title = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8 };
        title.Children.Add(DFIcons.Make(DFIconKind.ArrowUpDown, 14));
        title.Children.Add(new TextBlock { Text = "传输任务", FontSize = 13, FontWeight = FontWeights.SemiBold });
        heading.Children.Add(title);
        heading.Children.Add(_queueCount);
        tasks.Children.Add(heading);
        tasks.Children.Add(_mobile.Inbox);
        tasks.Children.Add(_queue);
        tasks.Children.Add(_history);
        hub.Children.Add(tasks);
        _hub.Child = hub;
        _mobile.InboxChanged += UpdateTaskCount;
        var sections = new StackPanel();
        sections.Children.Add(_alerts);
        sections.Children.Add(_hub);
        Content = new ScrollViewer
        {
            VerticalScrollBarVisibility = ScrollBarVisibility.Auto,
            HorizontalScrollBarVisibility = ScrollBarVisibility.Disabled,
            HorizontalScrollMode = ScrollMode.Disabled,
            Padding = new Thickness(20, 8, 20, 20),
            Content = sections,
        };
        OnThemeChanged();
    }

    public void UpdateState(EngineState state, ClipboardHistoryData history)
    {
        var previous = _state;
        _state = state;
        if (state.ActivePeerKey == _pendingPeer) _pendingPeer = null;
        _mobile.UpdateAddresses(state);
        var peerChanged = previous.ActivePeerKey != state.ActivePeerKey ||
            previous.Connected != state.Connected || previous.TransferAvailable != state.TransferAvailable ||
            previous.DisplayPeerName != state.DisplayPeerName ||
            !previous.Peers.Select(p => (p.DeviceKey, p.Name, p.Connected))
                .SequenceEqual(state.Peers.Select(p => (p.DeviceKey, p.Name, p.Connected)));
        var a = previous.Transfer;
        var b = state.Transfer;
        if (peerChanged || previous.HasTransferError != state.HasTransferError ||
            a.Phase != b.Phase || a.OfferId != b.OfferId || a.Error != b.Error ||
            a.Filename != b.Filename || a.TotalBytes != b.TotalBytes) Rebuild();
        else if (Active && a.TransferredBytes != b.TransferredBytes) UpdateProgress(b);

        if (peerChanged || a.Phase != b.Phase ||
            !previous.TransferHistory.Select(r => r.Id).SequenceEqual(state.TransferHistory.Select(r => r.Id)))
            BuildHistory();
    }

    public void OnThemeChanged()
    {
        _hub.Background = DFTheme.Brush("DFGlassBlockFillBrush");
        _hub.BorderBrush = DFTheme.Brush("DFGlassBlockBorderBrush");
        _line.Background = _split.Background = DFTheme.Brush("DFDividerBrush");
        _queueCount.Foreground = DFTheme.Brush("DFSecondaryTextBrush");
        _mobile.OnThemeChanged();
        Rebuild();
        BuildHistory();
    }

    private bool Active => _state.Transfer.Phase is "preparing" or "waitingForPeer" or "sending" or "receiving";

    private void UpdateTaskCount()
    {
        int count = _state.TransferHistory.Count + (Active || _state.Transfer.Phase == "offered" ? 1 : 0)
            + (_mobile.HasIncoming ? 1 : 0);
        _queueCount.Text = count > 0 ? $"{count} 项" : "";
        _queue.Visibility = Active || _state.Transfer.Phase == "offered" || count == 0 ? Visibility.Visible : Visibility.Collapsed;
        _history.Visibility = _state.TransferHistory.Count > 0 ? Visibility.Visible : Visibility.Collapsed;
    }

    private void BuildHistory()
    {
        _history.Children.Clear();
        foreach (var item in _state.TransferHistory) _history.Children.Add(BuildHistoryRow(item, _history.Children.Count == 0));
        UpdateTaskCount();
    }

    private bool CanSendNow =>
        _pendingPeer == null && !string.IsNullOrEmpty(_state.ActivePeerKey) && _state.TransferAvailable &&
        _state.Transfer.Phase is "idle" or "completed" or "declined" or "failed";

    private void SetPendingPeer(string? key)
    {
        _pendingPeer = key;
        _send.Child = BuildSendColumn();
        BuildHistory();
    }

    private void Rebuild()
    {
        _alerts.Children.Clear();

        // Error notice banner if last transfer failed
        if (_state.HasTransferError && !string.IsNullOrWhiteSpace(_state.Transfer.Error))
        {
            _alerts.Children.Add(BuildNoticeBanner("传输未完成", _state.Transfer.Error, isWarning: true));
        }

        _alerts.Margin = new Thickness(0, 0, 0, _alerts.Children.Count > 0 ? 12 : 0);
        _dragHighlighted = false;
        _send.Child = BuildSendColumn();
        _queue.Child = _state.Transfer.Phase == "offered" ? BuildIncomingOfferCard() :
            Active ? BuildActiveTransferRow(_state.Transfer) : EmptyQueue();
        UpdateTaskCount();
    }

    private UIElement BuildNoticeBanner(string title, string message, bool isWarning)
    {
        var box = new Border
        {
            Background = isWarning ? DFTheme.Brush("DFWarningSoftBrush") : DFTheme.Brush("DFAccentSoftBrush"),
            CornerRadius = new CornerRadius(12),
            Padding = new Thickness(16, 12, 16, 12),
        };
        var row = new Grid { ColumnSpacing = 10 };
        row.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        row.ColumnDefinitions.Add(new ColumnDefinition());
        row.Children.Add(DFIcons.Make(DFIconKind.AlertCircle, 16, isWarning ? DFTheme.Brush("DFWarningBrush") : DFTheme.Brush("DFAccentBrush")));
        var textCol = new StackPanel { Spacing = 2 };
        textCol.Children.Add(new TextBlock { Text = title, FontSize = 13, FontWeight = FontWeights.SemiBold, Foreground = DFTheme.Brush("DFPrimaryTextBrush") });
        textCol.Children.Add(new TextBlock { Text = message, FontSize = 12, Foreground = DFTheme.Brush("DFSecondaryTextBrush"), TextWrapping = TextWrapping.Wrap });
        Grid.SetColumn(textCol, 1);
        row.Children.Add(textCol);
        box.Child = row;
        return box;
    }

    private UIElement BuildIncomingOfferCard()
    {
        var t = _state.Transfer;
        var card = new Border
        {
            Background = DFTheme.Brush("DFCardBackgroundBrush"),
            BorderBrush = DFTheme.Brush("DFAccentBrush"),
            BorderThickness = new Thickness(1.5),
            CornerRadius = new CornerRadius(16),
            Padding = new Thickness(20, 16, 20, 16),
        };
        var grid = new Grid();
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });

        var iconBox = new Border
        {
            Width = 42,
            Height = 42,
            CornerRadius = new CornerRadius(12),
            Background = DFTheme.Brush("DFAccentSoftBrush"),
            Margin = new Thickness(0, 0, 14, 0),
            Child = DFIcons.Make(DFIconKind.Download, 20, DFTheme.Brush("DFAccentBrush")),
        };
        Grid.SetColumn(iconBox, 0);
        grid.Children.Add(iconBox);

        var info = new StackPanel { Spacing = 3, VerticalAlignment = VerticalAlignment.Center };
        info.Children.Add(new TextBlock
        {
            Text = $"收到来自 {_state.DisplayPeerName} 的文件",
            FontSize = 12,
            FontWeight = FontWeights.Medium,
            Foreground = DFTheme.Brush("DFAccentBrush"),
        });
        info.Children.Add(new TextBlock
        {
            Text = $"{t.Filename}  ·  {DFFormat.Bytes(t.TotalBytes)}",
            FontSize = 14,
            FontWeight = FontWeights.SemiBold,
            Foreground = DFTheme.Brush("DFPrimaryTextBrush"),
            TextTrimming = TextTrimming.CharacterEllipsis,
        });
        if (!string.IsNullOrWhiteSpace(t.Error))
        {
            info.Children.Add(new TextBlock
            {
                Text = t.Error,
                FontSize = 12,
                Foreground = DFTheme.Brush("DFWarningBrush"),
            });
        }
        Grid.SetColumn(info, 1);
        grid.Children.Add(info);

        var btns = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8, VerticalAlignment = VerticalAlignment.Center, Margin = new Thickness(12, 0, 0, 0) };
        var declineBtn = new Button { Style = DFTheme.Style("DFSecondaryButton"), Content = "拒绝接收" };
        declineBtn.Click += (_, _) =>
        {
            _shell.Engine.DeclineFile();
            _shell.ShowToast("已拒绝接收文件");
            _shell.RefreshNow();
        };
        var acceptBtn = new Button { Style = DFTheme.Style("DFAccentButton"), Content = "接收到下载" };
        acceptBtn.Click += (_, _) =>
        {
            acceptBtn.IsEnabled = declineBtn.IsEnabled = false;
            _shell.Engine.AcceptFileToDownloads(t.OfferId);
            _shell.RefreshNow();
        };
        btns.Children.Add(declineBtn);
        btns.Children.Add(acceptBtn);
        Grid.SetColumn(btns, 2);
        grid.Children.Add(btns);

        card.Child = grid;
        return card;
    }

    private UIElement BuildSendColumn()
    {
        var sendSection = new StackPanel { Padding = new Thickness(16), Spacing = 12 };
        var header = new Grid { MinHeight = 32, ColumnSpacing = 6 };
        header.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        header.ColumnDefinitions.Add(new ColumnDefinition());
        var leftTitle = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8, VerticalAlignment = VerticalAlignment.Center };
        leftTitle.Children.Add(DFIcons.Make(DFIconKind.Send, 14, DFTheme.Brush("DFAccentBrush")));
        leftTitle.Children.Add(new TextBlock
        {
            Text = "发送文件",
            FontSize = 14,
            FontWeight = FontWeights.SemiBold,
            Foreground = DFTheme.Brush("DFPrimaryTextBrush"),
        });
        header.Children.Add(leftTitle);

        var online = _state.Peers.Where(p => p.Connected).ToList();
        if (online.Count > 1 || (!_state.Connected && online.Count > 0))
        {
            var menu = new MenuFlyout();
            foreach (var peer in online)
            {
                var option = new MenuFlyoutItem { Text = peer.DisplayName, IsEnabled = !peer.IsPrimary };
                option.Click += async (_, _) =>
                {
                    if (_pendingPeer != null) return;
                    var current = _shell.Engine.GetState();
                    if (current.Controlling || current.ControlledByMac || current.RemoteViewOpen ||
                        current.Transfer.Phase is "preparing" or "waitingForPeer" or "sending" or "receiving" or "offered")
                    {
                        _shell.ShowToast("请先结束键鼠控制、远程窗口和文件传输，再切换当前设备。");
                        return;
                    }
                    SetPendingPeer(peer.DeviceKey);
                    _shell.Engine.SelectPeer(peer.DeviceKey);
                    _shell.RefreshNow();
                    await System.Threading.Tasks.Task.Delay(3000);
                    if (_pendingPeer != peer.DeviceKey) return;
                    SetPendingPeer(null);
                    if (Visibility == Visibility.Visible) _shell.ShowToast("设备切换尚未完成，请核对发送目标。");
                };
                menu.Items.Add(option);
            }
            var target = new DropDownButton
            {
                Content = new TextBlock { Text = _state.Connected ? _state.DisplayPeerName : "切换当前设备",
                    TextTrimming = TextTrimming.CharacterEllipsis, MaxWidth = 128, FontSize = 12 },
                Flyout = menu, HorizontalAlignment = HorizontalAlignment.Right, IsEnabled = _pendingPeer == null,
            };
            ToolTipService.SetToolTip(target, "切换当前设备，同时更改文件发送目标");
            AutomationProperties.SetName(target, "切换当前设备，同时更改文件发送目标");
            Grid.SetColumn(target, 1);
            header.Children.Add(target);
        }
        else if (_state.Connected)
        {
            var peerPill = DFTheme.MakeStatusPill(
                _state.DisplayPeerName,
                "DFSuccessBrush", "DFSubtleSurfaceBrush", "DFPrimaryTextBrush");
            peerPill.HorizontalAlignment = HorizontalAlignment.Right;
            Grid.SetColumn(peerPill, 1);
            if (peerPill.Child is StackPanel panel && panel.Children.Last() is TextBlock name)
            {
                name.MaxWidth = 156;
                name.TextTrimming = TextTrimming.CharacterEllipsis;
            }
            header.Children.Add(peerPill);
        }
        else
        {
            var goBtn = new Button
            {
                Style = DFTheme.Style("DFSecondaryButton"),
                Content = "前往设备",
                HorizontalAlignment = HorizontalAlignment.Right,
                Padding = new Thickness(12, 4, 12, 4),
                MinHeight = 28,
                FontSize = 12,
            };
            goBtn.Click += (_, _) => _shell.Navigate(NavPage.Devices);
            Grid.SetColumn(goBtn, 1);
            header.Children.Add(goBtn);
        }
        sendSection.Children.Add(header);

        // Drag-and-Drop Zone
        var peerKey = _state.ActivePeerKey;
        var dropTitle = new TextBlock { Text = "拖入文件或文件夹", FontSize = 13, FontWeight = FontWeights.SemiBold,
            HorizontalAlignment = HorizontalAlignment.Center };
        var dropZone = new Button
        {
            MinHeight = 164, HorizontalAlignment = HorizontalAlignment.Stretch,
            CornerRadius = new CornerRadius(14),
            Background = _dragHighlighted ? DFTheme.Brush("DFAccentSoftBrush") : DFTheme.Brush("DFStageBackgroundBrush"),
            BorderBrush = _dragHighlighted ? DFTheme.Brush("DFAccentBrush") : DFTheme.Brush("DFDashedBorderBrush"),
            BorderThickness = new Thickness(_dragHighlighted ? 2 : 1.5),
            AllowDrop = true, IsEnabled = _pendingPeer == null,
            Padding = new Thickness(16),
        };
        AutomationProperties.SetName(dropZone, CanSendNow ? "选择文件或拖入文件夹" : "前往设备");
        dropZone.Click += async (_, _) =>
        {
            if (CanSendNow) SendSelection(peerKey, await _shell.PickOpenFilesAsync());
            else _shell.Navigate(NavPage.Devices);
        };
        dropZone.DragOver += (_, e) =>
        {
            if (CanSendNow && e.DataView.Contains(StandardDataFormats.StorageItems))
            {
                e.AcceptedOperation = DataPackageOperation.Copy;
                e.DragUIOverride.Caption = $"发送到 {_state.DisplayPeerName}";
                if (!_dragHighlighted)
                {
                    _dragHighlighted = true;
                    dropTitle.Text = "松开即可发送";
                    dropZone.Background = DFTheme.Brush("DFAccentSoftBrush");
                    dropZone.BorderBrush = DFTheme.Brush("DFAccentBrush");
                }
            }
            else
            {
                e.AcceptedOperation = DataPackageOperation.None;
            }
        };
        dropZone.DragLeave += (_, _) =>
        {
            _dragHighlighted = false;
            dropTitle.Text = "拖入文件或文件夹";
            dropZone.Background = DFTheme.Brush("DFStageBackgroundBrush");
            dropZone.BorderBrush = DFTheme.Brush("DFDashedBorderBrush");
        };
        dropZone.Drop += async (_, e) =>
        {
            _dragHighlighted = false;
            dropTitle.Text = "拖入文件或文件夹";
            dropZone.Background = DFTheme.Brush("DFStageBackgroundBrush");
            dropZone.BorderBrush = DFTheme.Brush("DFDashedBorderBrush");
            if (!CanSendNow || !e.DataView.Contains(StandardDataFormats.StorageItems)) return;
            try
            {
                var items = await e.DataView.GetStorageItemsAsync();
                SendSelection(peerKey, items.Select(item => item.Path).ToArray());
            }
            catch (Exception) { _shell.ShowToast("无法读取拖入的项目，请改用选择文件。"); }
        };

        var dropStack = new StackPanel
        {
            HorizontalAlignment = HorizontalAlignment.Center,
            VerticalAlignment = VerticalAlignment.Center,
            Spacing = 10,
        };
        dropStack.Children.Add(DFIcons.Make(DFIconKind.Inbox, 32));
        dropStack.Children.Add(dropTitle);
        dropStack.Children.Add(new TextBlock
        {
            Text = _pendingPeer != null ? "正在切换当前设备…" :
                CanSendNow ? "点击或拖入 · 确认接收后保存到对方下载文件夹" :
                !_state.Connected ? "请先在设备页连接另一台电脑" :
                !_state.TransferAvailable ? "当前设备未开启文件传输" : "请先完成当前传输任务",
            FontSize = 12, Foreground = DFTheme.Brush("DFSecondaryTextBrush"),
            TextAlignment = TextAlignment.Center, TextWrapping = TextWrapping.Wrap,
        });
        dropZone.Content = dropStack;
        sendSection.Children.Add(dropZone);

        // Send footer bar
        var sendFooter = new Grid();
        sendFooter.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        sendFooter.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        sendFooter.Children.Add(new TextBlock
        {
            Text = "同名项目保留两份", TextWrapping = TextWrapping.Wrap,
            FontSize = 12,
            Foreground = DFTheme.Brush("DFSecondaryTextBrush"),
            VerticalAlignment = VerticalAlignment.Center,
        });

        var chooseBtn = new Button
        {
            Style = DFTheme.Style("DFPrimaryCtaButton"),
            IsEnabled = CanSendNow,
            HorizontalAlignment = HorizontalAlignment.Right,
            Padding = new Thickness(16, 7, 16, 7),
        };
        var chooseContent = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 7 };
        chooseContent.Children.Add(DFIcons.Make(DFIconKind.Upload, 13.5, DFTheme.Brush("DFPrimaryCtaFgBrush")));
        chooseContent.Children.Add(new TextBlock { Text = "选择文件", FontWeight = FontWeights.SemiBold, VerticalAlignment = VerticalAlignment.Center });
        chooseBtn.Content = chooseContent;
        chooseBtn.Click += async (_, _) =>
        {
            SendSelection(peerKey, await _shell.PickOpenFilesAsync());
        };
        var folderBtn = new Button
        {
            Style = DFTheme.Style("DFSecondaryButton"), Content = "选择文件夹", IsEnabled = CanSendNow,
        };
        folderBtn.Click += async (_, _) =>
        {
            var path = await _shell.PickFolderAsync();
            if (path is not null) SendSelection(peerKey, new[] { path });
        };
        var actions = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8 };
        actions.Children.Add(folderBtn);
        actions.Children.Add(chooseBtn);
        Grid.SetColumn(actions, 1);
        sendFooter.Children.Add(actions);
        sendSection.Children.Add(sendFooter);

        return sendSection;
    }

    private static Grid EmptyQueue()
    {
        var row = new Grid { ColumnSpacing = 12, Padding = new Thickness(0, 4, 0, 4) };
        row.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        row.ColumnDefinitions.Add(new ColumnDefinition());
        row.Children.Add(new Border
        {
            Width = 38, Height = 38, CornerRadius = new CornerRadius(12), Background = DFTheme.Brush("DFGlassBlockSubtleBrush"),
            Child = DFIcons.Make(DFIconKind.ArrowUpDown, 16),
        });
        var label = new StackPanel { Spacing = 2, VerticalAlignment = VerticalAlignment.Center };
        label.Children.Add(new TextBlock { Text = "暂无传输任务", FontSize = 13, FontWeight = FontWeights.Medium });
        label.Children.Add(new TextBlock
        {
            Text = "拖入文件或用手机扫码发送后，任务会显示在这里。", TextWrapping = TextWrapping.Wrap,
            FontSize = 12, Foreground = DFTheme.Brush("DFSecondaryTextBrush"),
        });
        Grid.SetColumn(label, 1);
        row.Children.Add(label);
        return row;
    }

    private UIElement BuildActiveTransferRow(TransferInfo t)
    {
        var box = new Border
        {
            Background = DFTheme.Brush("DFStageBackgroundBrush"),
            BorderBrush = DFTheme.Brush("DFBorderBrush"),
            BorderThickness = new Thickness(1),
            CornerRadius = new CornerRadius(12),
            Padding = new Thickness(14, 12, 14, 12),
        };
        var stack = new StackPanel { Spacing = 8 };

        var top = new Grid { ColumnSpacing = 8 };
        top.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        top.ColumnDefinitions.Add(new ColumnDefinition());
        top.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        top.Children.Add(DFIcons.Make(t.Outgoing ? DFIconKind.Upload : DFIconKind.Download, 14, DFTheme.Brush("DFAccentBrush")));
        var name = new TextBlock
        {
            Text = string.IsNullOrWhiteSpace(t.Filename) ? "正在传输…" : t.Filename,
            FontSize = 13.5,
            FontWeight = FontWeights.SemiBold,
            Foreground = DFTheme.Brush("DFPrimaryTextBrush"),
            TextTrimming = TextTrimming.CharacterEllipsis,
        };
        Grid.SetColumn(name, 1);
        top.Children.Add(name);

        _phase = new TextBlock
        {
            FontSize = 12, FontWeight = FontWeights.Medium, VerticalAlignment = VerticalAlignment.Center,
            Foreground = DFTheme.Brush("DFAccentBrush"), MaxWidth = 230, TextTrimming = TextTrimming.CharacterEllipsis,
        };
        Grid.SetColumn(_phase, 2);
        top.Children.Add(_phase);
        stack.Children.Add(top);

        _progress = new ProgressBar
        {
            Minimum = 0, Maximum = 100, IsIndeterminate = t.Phase is "preparing" or "waitingForPeer",
            Foreground = DFTheme.Brush("DFAccentBrush"),
        };
        stack.Children.Add(_progress);
        var footer = new Grid { ColumnSpacing = 8 };
        footer.ColumnDefinitions.Add(new ColumnDefinition());
        footer.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        _bytes = new TextBlock
        {
            FontSize = 11.5, VerticalAlignment = VerticalAlignment.Center, TextTrimming = TextTrimming.CharacterEllipsis,
            Foreground = DFTheme.Brush("DFSecondaryTextBrush"),
        };
        footer.Children.Add(_bytes);
        if (Guid.TryParse(t.OfferId, out var id) && id != Guid.Empty)
        {
            var cancel = new Button
            {
                Content = "取消传输", Style = DFTheme.Style("DFGlassPillButton"),
                MinHeight = 26, Padding = new Thickness(10, 3, 10, 3), FontSize = 12,
            };
            cancel.Click += (_, _) =>
            {
                _shell.Engine.CancelTransfer(t.OfferId);
                _shell.RefreshNow();
            };
            Grid.SetColumn(cancel, 1);
            footer.Children.Add(cancel);
        }
        stack.Children.Add(footer);
        UpdateProgress(t);
        box.Child = stack;
        return box;
    }

    // Keep the cancellation button and its target stable while byte counters advance.
    private void UpdateProgress(TransferInfo t)
    {
        if (_progress == null || _phase == null || _bytes == null) return;
        double pct = t.TotalBytes > 0 ? Math.Clamp((double)t.TransferredBytes / t.TotalBytes * 100.0, 0, 100) : 0;
        _phase.Text = t.Phase switch
        {
            "preparing" => "正在准备校验…",
            "waitingForPeer" => $"等待 {_state.DisplayPeerName} 确认…",
            "sending" => $"发送中 · {pct:0}%",
            "receiving" => $"接收中 · {pct:0}%",
            _ => t.Phase,
        };
        _progress.Value = pct;
        _bytes.Text = $"{(t.Outgoing ? "→" : "←")} {_state.DisplayPeerName} · {DFFormat.Bytes(t.TransferredBytes)} / {DFFormat.Bytes(t.TotalBytes)}";
    }

    private async void ConfirmHistoryAction(TransferHistoryRecord record, bool resend)
    {
        var peer = _state.ActivePeerKey;
        var dialog = new ContentDialog
        {
            XamlRoot = XamlRoot, Title = resend ? $"重新发送给「{_state.DisplayPeerName}」？" : "移除这条传输记录？",
            Content = resend ? $"将从原位置重新读取「{record.Filename}」。如果文件或文件夹已变化，会发送当前内容。" :
                $"仅从本机列表中移除「{record.Filename}」的记录，不删除已保存的文件。",
            PrimaryButtonText = resend ? "重新发送" : "移除记录", CloseButtonText = "取消",
            DefaultButton = ContentDialogButton.Close, RequestedTheme = ActualTheme,
        };
        try
        {
            if (await dialog.ShowAsync() != ContentDialogResult.Primary) return;
            if (resend)
            {
                if (!CanSendNow || _state.ActivePeerKey != peer || !_state.TransferHistory.Any(r => r.Id == record.Id && r.CanResend))
                {
                    _shell.ShowToast("设备或任务已变化，请重新选择文件。");
                    return;
                }
                _shell.Engine.ResendTransfer(record.Id, peer);
            }
            else _shell.Engine.RemoveTransferRecord(record.Id);
            _shell.RefreshNow();
        }
        catch (System.Runtime.InteropServices.COMException) { _shell.ShowToast("请先关闭其他对话框。"); }
    }

    private UIElement BuildHistoryRow(TransferHistoryRecord rec, bool first)
    {
        var wrap = new StackPanel();
        if (!first)
        {
            wrap.Children.Add(new Border { Height = 1, Background = DFTheme.Brush("DFDividerBrush") });
        }

        var row = new Grid { Padding = new Thickness(4, 11, 4, 11) };
        row.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        row.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        row.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });

        var badge = new Border
        {
            Width = 30,
            Height = 30,
            CornerRadius = new CornerRadius(8),
            Background = DFTheme.Brush("DFSubtleSurfaceBrush"),
            Margin = new Thickness(0, 0, 10, 0),
            Child = DFIcons.Make(
                rec.Outgoing ? DFIconKind.Upload : DFIconKind.Download,
                14,
                rec.Phase == "completed" ? DFTheme.Brush("DFSuccessBrush") : DFTheme.Brush("DFSecondaryTextBrush")),
        };
        Grid.SetColumn(badge, 0);
        row.Children.Add(badge);

        var info = new StackPanel { Spacing = 2, VerticalAlignment = VerticalAlignment.Center };
        info.Children.Add(new TextBlock
        {
            Text = rec.Filename,
            FontSize = 13,
            FontWeight = FontWeights.Medium,
            Foreground = DFTheme.Brush("DFPrimaryTextBrush"),
            TextTrimming = TextTrimming.CharacterEllipsis,
        });
        var sub = rec.Phase switch
        {
            "completed" => $"{(rec.Outgoing ? "已发送" : "已接收")} · {DFFormat.Bytes(rec.totalBytesOrZero())} · {DFFormat.RelativeTime(rec.CompletedAtMs)}",
            "declined" => $"已取消或拒绝 · {DFFormat.RelativeTime(rec.CompletedAtMs)}",
            _ => $"{(string.IsNullOrWhiteSpace(rec.Error) ? "传输失败" : rec.Error)} · {DFFormat.RelativeTime(rec.CompletedAtMs)}",
        };
        info.Children.Add(new TextBlock
        {
            Text = sub, TextWrapping = TextWrapping.Wrap,
            FontSize = 11.5,
            Foreground = rec.Phase == "failed" ? DFTheme.Brush("DFDangerBrush") : DFTheme.Brush("DFTertiaryTextBrush"),
        });
        Grid.SetColumn(info, 1);
        row.Children.Add(info);

        var right = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8, VerticalAlignment = VerticalAlignment.Center };
        if (rec.Phase == "completed" && !rec.Outgoing && !string.IsNullOrWhiteSpace(rec.SavedPath))
        {
            var openBtn = new Button
            {
                Style = DFTheme.Style("DFSecondaryButton"),
                Content = "在文件夹中显示",
                Padding = new Thickness(10, 4, 10, 4),
                MinHeight = 26,
                FontSize = 11.5,
            };
            var pathCopy = rec.SavedPath;
            openBtn.Click += (_, _) => _shell.OpenFolderInExplorer(pathCopy);
            right.Children.Add(openBtn);
        }
        else
        {
            var tag = rec.Phase == "completed" ? "已完成" : (rec.Phase == "declined" ? "已终止" : "未完成");
            right.Children.Add(new TextBlock
            {
                Text = tag,
                FontSize = 12,
                Foreground = rec.Phase == "completed" ? DFTheme.Brush("DFSuccessBrush") : DFTheme.Brush("DFTertiaryTextBrush"),
            });
        }
        if (rec.CanResend)
        {
            var retry = new Button { Content = "重发", Style = DFTheme.Style("DFGlassPillButton"), IsEnabled = CanSendNow };
            retry.Click += (_, _) => ConfirmHistoryAction(rec, true);
            right.Children.Add(retry);
        }
        var remove = new Button { Content = "清理", Style = DFTheme.Style("DFGlassPillButton") };
        remove.Click += (_, _) => ConfirmHistoryAction(rec, false);
        right.Children.Add(remove);
        Grid.SetColumn(right, 2);
        row.Children.Add(right);

        wrap.Children.Add(row);
        return wrap;
    }
}

internal static class TransferRecordExtensions
{
    public static long totalBytesOrZero(this TransferHistoryRecord rec) => rec.TotalBytes > 0 ? rec.TotalBytes : 0;
}
