using System;
using System.IO;
using System.Linq;
using System.Net;
using System.Text;
using System.Threading.Tasks;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media.Imaging;
using QRCoder;
using Windows.ApplicationModel.DataTransfer;
using Windows.Storage.Streams;

namespace DeskFuse.Windows;

internal sealed class MobileSharePanel : UserControl
{
    private readonly IAppShell _shell;
    private readonly ComboBox _address = new() { MinWidth = 154, PlaceholderText = "暂无局域网地址" };
    private readonly ToggleSwitch _toggle = new() { OnContent = "", OffContent = "", MinWidth = 0, IsEnabled = false };
    private readonly ProgressRing _busy = new() { Width = 16, Height = 16, IsActive = false };
    private readonly StackPanel _idle = new() { Spacing = 8, VerticalAlignment = VerticalAlignment.Center };
    private readonly TextBlock _policy = new() { TextWrapping = TextWrapping.Wrap, FontSize = 11.5 };
    private readonly TextBlock _instructions = new() { FontSize = 12, TextAlignment = TextAlignment.Center };
    private readonly Button _refresh = new() { Style = DFTheme.Style("DFCircleIconButton") };
    private Uri? _link;
    internal StackPanel Inbox => _inbox;
    internal bool HasIncoming => _inbox.Children.Count > 0;
    internal event Action? InboxChanged;
    private readonly StackPanel _active = new() { Spacing = 10, Visibility = Visibility.Collapsed };
    private readonly Image _code = new() { Width = 112, Height = 112, HorizontalAlignment = HorizontalAlignment.Left };
    private readonly TextBox _message = new() { PlaceholderText = "输入想要分享的文字", MaxLength = 16000 };
    private readonly TextBlock _status = new() { FontSize = 12, TextWrapping = TextWrapping.Wrap, Visibility = Visibility.Collapsed };
    private readonly StackPanel _inbox = new() { Spacing = 8, Padding = new Thickness(12), CornerRadius = new CornerRadius(12), Visibility = Visibility.Collapsed };
    private readonly DispatcherTimer _expiry = new() { Interval = TimeSpan.FromMinutes(15) };
    private MobileShareSession? _session;
    private bool _starting;
    private bool _stopping;
    private bool _refreshDialogOpen;
    private bool _closed;
    private bool CanToggle => !_closed && !_starting && !_stopping && _address.SelectedItem != null;

    public MobileSharePanel(IAppShell shell)
    {
        _shell = shell;
        var stack = new StackPanel { Spacing = 12, Padding = new Thickness(16) };
        Content = stack;
        var header = new Grid { MinHeight = 32 };
        var title = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8, VerticalAlignment = VerticalAlignment.Center };
        title.Children.Add(new FontIcon { Glyph = "\uED14", FontSize = 15 });
        title.Children.Add(new TextBlock { Text = "手机扫码传输", FontSize = 13, FontWeight = FontWeights.SemiBold });
        title.Children.Add(_busy);
        header.Children.Add(title);
        AutomationProperties.SetName(_toggle, "开启或关闭手机扫码传输");
        _toggle.HorizontalAlignment = HorizontalAlignment.Right;
        header.Children.Add(_toggle);
        stack.Children.Add(header);
        _idle.Children.Add(new FontIcon { Glyph = "\uED14", FontSize = 30 });
        _idle.Children.Add(new TextBlock { Text = "扫码互传文件与文字", FontSize = 13, FontWeight = FontWeights.Medium,
            TextAlignment = TextAlignment.Center });
        _idle.Children.Add(_instructions);
        _address.HorizontalAlignment = HorizontalAlignment.Center;
        AutomationProperties.SetName(_address, "局域网访问地址");
        _idle.Children.Add(_address);
        _idle.MinHeight = 164;
        _idle.Padding = new Thickness(0, 16, 0, 0);
        stack.Children.Add(_idle);
        stack.Children.Add(_active);
        var qrRow = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 12, HorizontalAlignment = HorizontalAlignment.Center };
        AutomationProperties.SetName(_code, "用手机相机扫码打开局域网传输网页");
        qrRow.Children.Add(new Border { Child = _code, Background = new Microsoft.UI.Xaml.Media.SolidColorBrush(Microsoft.UI.Colors.White),
            Padding = new Thickness(6), CornerRadius = new CornerRadius(12) });
        var info = new StackPanel { Spacing = 8, VerticalAlignment = VerticalAlignment.Center };
        info.Children.Add(new TextBlock { Text = "手机相机扫码互传", FontSize = 13, FontWeight = FontWeights.Medium });
        var addressLabel = new TextBlock { FontSize = 12, MaxWidth = 175, TextTrimming = TextTrimming.CharacterEllipsis };
        _address.SelectionChanged += (_, _) => addressLabel.Text = _address.SelectedItem as string ?? "";
        info.Children.Add(addressLabel);
        var controls = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 6 };
        var copy = new Button { Content = "复制", Style = DFTheme.Style("DFGlassPillButton"), Padding = new Thickness(10, 4, 10, 4) };
        AutomationProperties.SetName(copy, "复制临时访问链接");
        ToolTipService.SetToolTip(copy, "链接包含临时访问凭据，仅分享给可信设备");
        copy.Click += (_, _) =>
        {
            if (_link == null) return;
            try
            {
                var package = new DataPackage();
                package.SetText(_link.AbsoluteUri);
                // Match the native clipboard origin marker to avoid broadcasting this bearer link.
                package.SetData("cc.godd.deskfuse.origin", "1");
                var local = new ClipboardContentOptions { IsAllowedInHistory = false, IsRoamable = false };
                if (Clipboard.SetContentWithOptions(package, local))
                {
                    _shell.ShowToast("已复制临时访问链接，请仅分享给可信设备。");
                    return;
                }
            }
            catch (Exception) { }
            _shell.ShowToast("无法复制链接，请直接扫码。");
        };
        controls.Children.Add(copy);
        var open = new Button { Content = "打开", Style = DFTheme.Style("DFGlassPillButton"), Padding = new Thickness(10, 4, 10, 4) };
        open.Click += async (_, _) =>
        {
            if (_link == null) return;
            try { if (await global::Windows.System.Launcher.LaunchUriAsync(_link)) return; }
            catch (Exception) { }
            _shell.ShowToast("无法打开网页，请直接扫码。");
        };
        controls.Children.Add(open);
        AutomationProperties.SetName(_refresh, "重新生成二维码");
        ToolTipService.SetToolTip(_refresh, "重新生成二维码，旧链接和共享内容将失效");
        _refresh.Click += async (_, _) =>
        {
            if (_session == null || HasIncoming || _starting || _refreshDialogOpen || XamlRoot is null) return;
            var session = _session;
            var dialog = new ContentDialog { XamlRoot = XamlRoot, RequestedTheme = ActualTheme, Title = "重新生成二维码？",
                Content = "旧链接和本次分享会失效。", PrimaryButtonText = "重新生成", CloseButtonText = "取消" };
            _refreshDialogOpen = true;
            try
            {
                if (await dialog.ShowAsync() != ContentDialogResult.Primary) return;
            }
            catch (System.Runtime.InteropServices.COMException)
            {
                _shell.ShowToast("请先关闭其他对话框。");
                return;
            }
            finally { _refreshDialogOpen = false; }
            if (_session != session || HasIncoming || _address.SelectedItem is not string address) return;
            if (await StopAsync() && CanToggle && (_address.SelectedItem as string) == address)
                _toggle.IsOn = true;
        };
        controls.Children.Add(_refresh);
        info.Children.Add(controls);
        qrRow.Children.Add(info);
        _active.Children.Add(qrRow);
        _active.Children.Add(_message);
        var send = new StackPanel { Spacing = 10, Orientation = Orientation.Horizontal };
        var text = new Button { Content = "分享文字", Style = DFTheme.Style("DFPrimaryCtaButton") };
        text.Click += (_, _) =>
        {
            if (_session == null || string.IsNullOrWhiteSpace(_message.Text)) return;
            _session.Publish(new(null, Encoding.UTF8.GetBytes(_message.Text)));
            Status("已分享文字，请在手机上点“接收电脑分享”。");
        };
        var file = new Button { Content = "选择文件分享…", Style = DFTheme.Style("DFGlassPillButton") };
        file.Click += async (_, _) =>
        {
            text.IsEnabled = file.IsEnabled = false;
            try { await ShareFileAsync(); }
            catch (Exception) { _shell.ShowToast("无法读取文件，请检查文件位置和访问权限。"); }
            finally { text.IsEnabled = file.IsEnabled = true; }
        };
        send.Children.Add(text);
        send.Children.Add(file);
        _active.Children.Add(send);
        stack.Children.Add(_status);
        _policy.Text = "仅限可信局域网 · HTTP 未加密 · 扫码者可读写本次分享 · 15 分钟后关闭 · 单文件 ≤ 64 MiB";
        stack.Children.Add(_policy);
        _toggle.Toggled += async (_, _) =>
        {
            if (!_toggle.IsOn) { if (_session != null) await StopAsync(); }
            else if (_session == null) await StartAsync();
        };
        _expiry.Tick += async (_, _) => await StopAsync("扫码已过期，未保存的收件已清除。");
    }

    public void OnThemeChanged()
    {
        _refresh.Content = DFIcons.Make(DFIconKind.RefreshCw, 14);
        _policy.Foreground = _instructions.Foreground = DFTheme.Brush("DFSecondaryTextBrush");
        _inbox.Background = DFTheme.Brush("DFAccentSoftBrush");
    }

    private void Status(string text)
    {
        _status.Text = text;
        _status.Visibility = text.Length == 0 ? Visibility.Collapsed : Visibility.Visible;
    }

    private void UpdateInbox()
    {
        _refresh.IsEnabled = !HasIncoming;
        _inbox.Visibility = HasIncoming ? Visibility.Visible : Visibility.Collapsed;
        InboxChanged?.Invoke();
    }

    public void UpdateAddresses(EngineState state)
    {
        var list = state.LocalAddresses.Select(a => a.Address)
            .Where(a => IPAddress.TryParse(a, out var ip) && MobileShareSession.IsPrivate(ip))
            .Distinct().ToArray();
        var selected = _address.SelectedItem as string;
        if (_session != null && (selected == null || !list.Contains(selected))) _ = StopAsync("局域网地址已变更，请重新开启扫码。");
        if (_address.ItemsSource is string[] previous && previous.SequenceEqual(list)) return;
        _address.ItemsSource = list;
        _address.SelectedItem = selected != null && list.Contains(selected) ? selected : list.FirstOrDefault();
        _instructions.Text = list.Length == 0 ? "请先连接可信局域网" : "选择地址，打开右上角开关即可扫码。";
        _toggle.IsEnabled = CanToggle;
    }

    private async Task StartAsync()
    {
        if (!CanToggle || _address.SelectedItem is not string address) return;
        _busy.IsActive = _starting = true;
        _toggle.IsEnabled = _address.IsEnabled = false;
        try
        {
            var queue = DispatcherQueue;
            MobileShareSession? session = null;
            session = new MobileShareSession(IPAddress.Parse(address), item =>
            {
                if (!queue.TryEnqueue(() =>
                {
                    if (session != null && session == _session) ShowIncoming(session, item);
                })) throw new OperationCanceledException();
            });
            _session = session;
            var url = await session.OpenAsync();
            var png = PngByteQRCodeHelper.GetQRCode(url, QRCodeGenerator.ECCLevel.M, 8);
            using var stream = new InMemoryRandomAccessStream();
            using var writer = new DataWriter(stream);
            writer.WriteBytes(png);
            await writer.StoreAsync();
            writer.DetachStream();
            stream.Seek(0);
            var bitmap = new BitmapImage();
            await bitmap.SetSourceAsync(stream);
            if (_session != session) return;
            _code.Source = bitmap;
            _active.Visibility = Visibility.Visible;
            _link = new Uri(url);
            _idle.Visibility = Visibility.Collapsed;
            Status("用手机相机扫码。离开此页后仍可传输，新分享会替换上一次的内容。");
            _expiry.Start();
            _shell.Engine.LogEvent("mobile-share", "started");
        }
        catch (Exception)
        {
            _shell.Engine.LogEvent("mobile-share", "start-failed", true);
            await StopAsync("无法启动扫码，请确认所选地址仍然可用，并检查局域网访问权限。");
        }
        finally
        {
            _busy.IsActive = _starting = false;
            _toggle.IsEnabled = CanToggle;
        }
    }

    private async Task ShareFileAsync()
    {
        var session = _session;
        if (session == null) return;
        var path = await _shell.PickOpenFileAsync();
        if (string.IsNullOrEmpty(path) || _session != session) return;
        await using var source = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.Read, 65536, true);
        if (source.Length is <= 0 or > MobileShareSession.MaxBytes)
        {
            _shell.ShowToast("请选择非空且不超过 64 MiB 的文件。");
            return;
        }
        var data = new byte[(int)source.Length];
        await source.ReadExactlyAsync(data.AsMemory());
        if (session != _session) return;
        var name = Path.GetFileName(path);
        session.Publish(new(name, data));
        Status($"已分享 {name}，请在手机上点“接收电脑分享”。");
    }

    private void ShowIncoming(MobileShareSession session, MobileShareSession.Item item)
    {
        _inbox.Children.Clear();
        string? message = item.Filename == null ? Encoding.UTF8.GetString(item.Data) : null;
        _inbox.Children.Add(new TextBlock
        {
            Text = message == null ? $"手机发来 {item.Filename} · {DFFormat.Bytes(item.Data.Length)}" : $"手机发来文字\n{message}",
            TextWrapping = TextWrapping.Wrap, MaxLines = 5, TextTrimming = TextTrimming.CharacterEllipsis,
        });
        var row = new StackPanel { Spacing = 10, Orientation = Orientation.Horizontal };
        var accept = new Button { Content = message == null ? "另存为…" : "复制文字" };
        var decline = new Button { Content = "丢弃" };
        void Finish()
        {
            if (session != _session) return;
            _inbox.Children.Clear();
            UpdateInbox();
            session.ClearIncoming();
        }
        decline.Click += (_, _) => Finish();
        accept.Click += async (_, _) =>
        {
            accept.IsEnabled = decline.IsEnabled = false;
            try
            {
                if (message != null)
                {
                    var package = new DataPackage();
                    package.SetText(message);
                    Clipboard.SetContent(package);
                }
                else
                {
                    var path = await _shell.PickSaveFileAsync(item.Filename!);
                    if (string.IsNullOrWhiteSpace(path) || _session != session) return;
                    await File.WriteAllBytesAsync(path, item.Data);
                }
                Finish();
                _shell.Engine.LogEvent("mobile-share", "received");
                _shell.ShowToast(message == null ? "已保存手机文件" : "已复制手机文字");
            }
            catch (Exception)
            {
                _shell.Engine.LogEvent("mobile-share", "receive-failed", true);
                _shell.ShowToast("接收未完成，请重试或选择其他保存位置。");
            }
            finally { accept.IsEnabled = decline.IsEnabled = true; }
        };
        row.Children.Add(accept);
        row.Children.Add(decline);
        _inbox.Children.Add(row);
        UpdateInbox();
        _shell.ShowToast("手机已发送内容，请在局域网传输页确认接收。");
    }

    public void Shutdown()
    {
        _closed = true;
        _ = StopAsync();
    }

    private async Task<bool> StopAsync(string status = "")
    {
        if (_stopping) return false;
        _stopping = true;
        _toggle.IsEnabled = false;
        var session = _session;
        _session = null;
        _expiry.Stop();
        _code.Source = null;
        _message.Text = "";
        _active.Visibility = Visibility.Collapsed;
        _toggle.IsOn = false;
        _link = null;
        _idle.Visibility = Visibility.Visible;
        _inbox.Children.Clear();
        UpdateInbox();
        Status(status);
        try
        {
            if (session != null)
            {
                await session.DisposeAsync();
                _shell.Engine.LogEvent("mobile-share", "stopped");
            }
            return true;
        }
        catch (Exception)
        {
            _shell.Engine.LogEvent("mobile-share", "stop-failed", true);
            Status("扫码服务未正常退出，请重启 DeskFuse。");
            return false;
        }
        finally
        {
            _stopping = false;
            _address.IsEnabled = true;
            _toggle.IsEnabled = CanToggle;
        }
    }
}
