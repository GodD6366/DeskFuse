using System;
using System.IO;
using System.Linq;
using Microsoft.UI;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Shapes;
using Windows.ApplicationModel.DataTransfer;
using Windows.Storage;

namespace DeskFuse.Windows;

public sealed class FilesPage : UserControl, IRefreshablePage
{
    private readonly MobileSharePanel _mobile;
    internal void StopMobileShare() => _mobile.Stop();

    private readonly IAppShell _shell;
    private EngineState _state = new();
    private bool _dragHighlighted;

    private readonly StackPanel _rootStack = new() { Spacing = 14, MaxWidth = 1040 };

    private void SendSelection(string[] paths)
    {
        if (paths.Length == 0) return;
        if (!CanSendNow) { _shell.ShowToast("连接或传输状态已变化，请重新选择"); return; }
        if (paths.Length > 4096 || paths.Any(string.IsNullOrWhiteSpace))
        {
            _shell.ShowToast("请选择有本地路径的文件或文件夹，最多 4096 项");
            return;
        }
        _shell.Engine.SendFiles(paths);
        _shell.ShowToast($"正在准备发送 {paths.Length} 个项目");
        _shell.RefreshNow();
    }

    public FilesPage(IAppShell shell)
    {
        _shell = shell;
        _mobile = new MobileSharePanel(shell);
        var sections = new StackPanel { Spacing = 14, MaxWidth = 1040 };
        sections.Children.Add(_rootStack);
        sections.Children.Add(_mobile);
        Content = new ScrollViewer
        {
            VerticalScrollBarVisibility = ScrollBarVisibility.Auto,
            HorizontalScrollBarVisibility = ScrollBarVisibility.Disabled,
            HorizontalScrollMode = ScrollMode.Disabled,
            Padding = new Thickness(24, 16, 24, 24),
            Content = sections,
        };
    }

    public void UpdateState(EngineState state, ClipboardHistoryData history)
    {
        _state = state;
        _mobile.UpdateAddresses(state);
        Rebuild();
    }

    public void OnThemeChanged() => Rebuild();

    private bool CanSendNow =>
        _state.TransferAvailable &&
        _state.Transfer.Phase is "idle" or "completed" or "declined" or "failed";

    private void Rebuild()
    {
        _rootStack.Children.Clear();

        // Error notice banner if last transfer failed
        if (_state.Transfer.Phase == "failed" && !string.IsNullOrWhiteSpace(_state.Transfer.Error))
        {
            _rootStack.Children.Add(BuildNoticeBanner("传输未完成", _state.Transfer.Error, isWarning: true));
        }

        // Incoming File Offer Authorization Banner (prominent when Mac sends a file!)
        if (_state.Transfer.Phase == "offered")
        {
            _rootStack.Children.Add(BuildIncomingOfferCard());
        }

        // Unified Transfer Hub Card (matching macOS FilesPage transferHubCard)
        _rootStack.Children.Add(BuildTransferHubCard());
    }

    private UIElement BuildNoticeBanner(string title, string message, bool isWarning)
    {
        var box = new Border
        {
            Background = isWarning ? DFTheme.Brush("DFWarningSoftBrush") : DFTheme.Brush("DFAccentSoftBrush"),
            CornerRadius = new CornerRadius(12),
            Padding = new Thickness(16, 12, 16, 12),
        };
        var row = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 10, VerticalAlignment = VerticalAlignment.Center };
        row.Children.Add(DFIcons.Make(DFIconKind.AlertCircle, 16, isWarning ? DFTheme.Brush("DFWarningBrush") : DFTheme.Brush("DFAccentBrush")));
        var textCol = new StackPanel { Spacing = 2 };
        textCol.Children.Add(new TextBlock { Text = title, FontSize = 13, FontWeight = FontWeights.SemiBold, Foreground = DFTheme.Brush("DFPrimaryTextBrush") });
        textCol.Children.Add(new TextBlock { Text = message, FontSize = 12, Foreground = DFTheme.Brush("DFSecondaryTextBrush"), TextWrapping = TextWrapping.Wrap });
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

    private UIElement BuildTransferHubCard()
    {
        var hub = new Border
        {
            Background = DFTheme.Brush("DFCardBackgroundBrush"),
            BorderBrush = DFTheme.Brush("DFBorderBrush"),
            BorderThickness = new Thickness(1),
            CornerRadius = new CornerRadius(18),
        };
        var mainStack = new StackPanel();

        // Top Send Section
        var sendSection = new StackPanel { Padding = new Thickness(20), Spacing = 14 };

        // Header row: icon + title + target peer pill
        var header = new Grid();
        var leftTitle = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8, VerticalAlignment = VerticalAlignment.Center };
        leftTitle.Children.Add(DFIcons.Make(DFIconKind.Send, 14, DFTheme.Brush("DFAccentBrush")));
        leftTitle.Children.Add(new TextBlock
        {
            Text = "发送文件给 Mac",
            FontSize = 14,
            FontWeight = FontWeights.SemiBold,
            Foreground = DFTheme.Brush("DFPrimaryTextBrush"),
        });
        header.Children.Add(leftTitle);

        if (_state.Connected)
        {
            var peerPill = DFTheme.MakeStatusPill(
                _state.DisplayPeerName,
                "DFSuccessBrush", "DFSubtleSurfaceBrush", "DFPrimaryTextBrush");
            peerPill.HorizontalAlignment = HorizontalAlignment.Right;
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
            header.Children.Add(goBtn);
        }
        sendSection.Children.Add(header);

        // Drag-and-Drop Zone
        var dropZone = new Border
        {
            MinHeight = 166,
            CornerRadius = new CornerRadius(14),
            Background = _dragHighlighted ? DFTheme.Brush("DFAccentSoftBrush") : DFTheme.Brush("DFStageBackgroundBrush"),
            BorderBrush = _dragHighlighted ? DFTheme.Brush("DFAccentBrush") : DFTheme.Brush("DFDashedBorderBrush"),
            BorderThickness = new Thickness(_dragHighlighted ? 2 : 1.5),
            AllowDrop = true,
            Padding = new Thickness(24),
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
            dropZone.Background = DFTheme.Brush("DFStageBackgroundBrush");
            dropZone.BorderBrush = DFTheme.Brush("DFDashedBorderBrush");
        };
        dropZone.Drop += async (_, e) =>
        {
            _dragHighlighted = false;
            dropZone.Background = DFTheme.Brush("DFStageBackgroundBrush");
            dropZone.BorderBrush = DFTheme.Brush("DFDashedBorderBrush");
            if (!CanSendNow || !e.DataView.Contains(StandardDataFormats.StorageItems)) return;
            var items = await e.DataView.GetStorageItemsAsync();
            SendSelection(items.Select(item => item.Path).ToArray());
        };

        var dropStack = new StackPanel
        {
            HorizontalAlignment = HorizontalAlignment.Center,
            VerticalAlignment = VerticalAlignment.Center,
            Spacing = 10,
        };
        dropStack.Children.Add(new Border
        {
            Width = 44,
            Height = 44,
            CornerRadius = new CornerRadius(12),
            Background = DFTheme.Brush("DFCardBackgroundBrush"),
            BorderBrush = DFTheme.Brush("DFBorderBrush"),
            BorderThickness = new Thickness(1),
            HorizontalAlignment = HorizontalAlignment.Center,
            Child = DFIcons.Make(DFIconKind.Upload, 20, _state.TransferAvailable ? DFTheme.Brush("DFAccentBrush") : DFTheme.Brush("DFTertiaryTextBrush")),
        });
        dropStack.Children.Add(new TextBlock
        {
            Text = CanSendNow
                ? $"拖入文件或文件夹，发送给 {_state.DisplayPeerName}"
                : (_state.Connected ? "当前有一条传输任务进行中，或对端版本不支持文件传输" : "连接已配对的 Mac 后即可直接拖拽收发文件"),
            FontSize = 13.5,
            FontWeight = FontWeights.Medium,
            Foreground = DFTheme.Brush("DFPrimaryTextBrush"),
            HorizontalAlignment = HorizontalAlignment.Center,
            TextAlignment = TextAlignment.Center,
        });
        dropStack.Children.Add(new TextBlock
        {
            Text = "确认接收后保存到下载目录，同名文件或文件夹会保留两份。",
            FontSize = 12,
            Foreground = DFTheme.Brush("DFTertiaryTextBrush"),
            HorizontalAlignment = HorizontalAlignment.Center,
        });
        dropZone.Child = dropStack;
        sendSection.Children.Add(dropZone);

        // Send footer bar
        var sendFooter = new Grid();
        sendFooter.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        sendFooter.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        sendFooter.Children.Add(new TextBlock
        {
            Text = "支持多选文件，也可拖入文件夹",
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
        chooseContent.Children.Add(new TextBlock { Text = "选择文件…", FontWeight = FontWeights.SemiBold, VerticalAlignment = VerticalAlignment.Center });
        chooseBtn.Content = chooseContent;
        chooseBtn.Click += async (_, _) =>
        {
            SendSelection(await _shell.PickOpenFilesAsync());
        };
        var folderBtn = new Button
        {
            Style = DFTheme.Style("DFSecondaryButton"), Content = "选择文件夹…", IsEnabled = CanSendNow,
        };
        folderBtn.Click += async (_, _) =>
        {
            var path = await _shell.PickFolderAsync();
            if (path is not null) SendSelection(new[] { path });
        };
        var actions = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8 };
        actions.Children.Add(folderBtn);
        actions.Children.Add(chooseBtn);
        Grid.SetColumn(actions, 1);
        sendFooter.Children.Add(actions);
        sendSection.Children.Add(sendFooter);

        mainStack.Children.Add(sendSection);

        // Hairline Divider
        mainStack.Children.Add(new Border { Height = 1, Background = DFTheme.Brush("DFDividerBrush") });

        // Bottom Queue & History Section
        var queueSection = new StackPanel { Padding = new Thickness(20, 16, 20, 18), Spacing = 12 };
        var queueHeader = new Grid();
        queueHeader.Children.Add(new TextBlock
        {
            Text = "传输队列与记录",
            FontSize = 13.5,
            FontWeight = FontWeights.SemiBold,
            Foreground = DFTheme.Brush("DFPrimaryTextBrush"),
        });

        var t = _state.Transfer;
        bool hasActive = t.Phase is "preparing" or "waitingForPeer" or "sending" or "receiving";
        var countLabel = hasActive
            ? "1 项进行中"
            : (_state.TransferHistory.Count > 0 ? $"最近 {_state.TransferHistory.Count} 条" : "暂无任务");
        queueHeader.Children.Add(new TextBlock
        {
            Text = countLabel,
            FontSize = 12,
            HorizontalAlignment = HorizontalAlignment.Right,
            Foreground = DFTheme.Brush("DFTertiaryTextBrush"),
        });
        queueSection.Children.Add(queueHeader);

        if (hasActive)
        {
            queueSection.Children.Add(BuildActiveTransferRow(t));
        }

        if (_state.TransferHistory.Count > 0)
        {
            var histList = new StackPanel { Spacing = 0 };
            for (int i = 0; i < _state.TransferHistory.Count; i++)
            {
                histList.Children.Add(BuildHistoryRow(_state.TransferHistory[i], first: i == 0));
            }
            queueSection.Children.Add(histList);
        }
        else if (!hasActive)
        {
            queueSection.Children.Add(new Border
            {
                Background = DFTheme.Brush("DFStageBackgroundBrush"),
                CornerRadius = new CornerRadius(12),
                Padding = new Thickness(16, 24, 16, 24),
                Child = new TextBlock
                {
                    Text = "本次会话还没有传输记录。拖拽或选择文件即可开始局域网直传。",
                    FontSize = 12.5,
                    Foreground = DFTheme.Brush("DFTertiaryTextBrush"),
                    HorizontalAlignment = HorizontalAlignment.Center,
                },
            });
        }

        mainStack.Children.Add(queueSection);
        hub.Child = mainStack;
        return hub;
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

        var top = new Grid();
        var left = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8, VerticalAlignment = VerticalAlignment.Center };
        left.Children.Add(DFIcons.Make(t.Outgoing ? DFIconKind.Upload : DFIconKind.Download, 14, DFTheme.Brush("DFAccentBrush")));
        left.Children.Add(new TextBlock
        {
            Text = string.IsNullOrWhiteSpace(t.Filename) ? "正在传输…" : t.Filename,
            FontSize = 13.5,
            FontWeight = FontWeights.SemiBold,
            Foreground = DFTheme.Brush("DFPrimaryTextBrush"),
        });
        top.Children.Add(left);

        double pct = t.TotalBytes > 0 ? Math.Clamp((double)t.TransferredBytes / t.TotalBytes * 100.0, 0, 100) : 0;
        var phaseLabel = t.Phase switch
        {
            "preparing" => "正在准备校验…",
            "waitingForPeer" => $"等待 {_state.DisplayPeerName} 确认…",
            "sending" => $"发送中 · {pct:0}%",
            "receiving" => $"接收中 · {pct:0}%",
            _ => t.Phase,
        };
        top.Children.Add(new TextBlock
        {
            Text = phaseLabel,
            FontSize = 12,
            FontWeight = FontWeights.Medium,
            HorizontalAlignment = HorizontalAlignment.Right,
            Foreground = DFTheme.Brush("DFAccentBrush"),
        });
        stack.Children.Add(top);

        var pb = new ProgressBar
        {
            Minimum = 0,
            Maximum = 100,
            Value = pct,
            IsIndeterminate = t.Phase is "preparing" or "waitingForPeer",
            Foreground = DFTheme.Brush("DFAccentBrush"),
        };
        stack.Children.Add(pb);

        var dirLabel = t.Outgoing ? $"→ {_state.DisplayPeerName}" : $"← {_state.DisplayPeerName}";
        stack.Children.Add(new TextBlock
        {
            Text = $"{dirLabel} · {DFFormat.Bytes(t.TransferredBytes)} / {DFFormat.Bytes(t.TotalBytes)}",
            FontSize = 11.5,
            Foreground = DFTheme.Brush("DFSecondaryTextBrush"),
        });

        box.Child = stack;
        return box;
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
            "declined" => $"已拒绝 · {DFFormat.RelativeTime(rec.CompletedAtMs)}",
            _ => $"{(string.IsNullOrWhiteSpace(rec.Error) ? "传输失败" : rec.Error)} · {DFFormat.RelativeTime(rec.CompletedAtMs)}",
        };
        info.Children.Add(new TextBlock
        {
            Text = sub,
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
            var tag = rec.Phase == "completed" ? "已完成" : (rec.Phase == "declined" ? "已拒绝" : "未完成");
            right.Children.Add(new TextBlock
            {
                Text = tag,
                FontSize = 12,
                Foreground = rec.Phase == "completed" ? DFTheme.Brush("DFSuccessBrush") : DFTheme.Brush("DFTertiaryTextBrush"),
            });
        }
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
