using System;
using System.IO;
using System.Linq;
using System.Net;
using System.Text;
using System.Threading.Tasks;
using Microsoft.UI.Xaml;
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
    private readonly Button _toggle = new() { Content = "开启扫码" };
    private readonly StackPanel _active = new() { Spacing = 10, Visibility = Visibility.Collapsed };
    private readonly Image _code = new() { Width = 188, Height = 188, HorizontalAlignment = HorizontalAlignment.Left };
    private readonly TextBox _message = new() { PlaceholderText = "输入想要分享的文字", MaxLength = 16000 };
    private readonly TextBlock _status = new() { TextWrapping = TextWrapping.Wrap };
    private readonly StackPanel _inbox = new() { Spacing = 8 };
    private readonly DispatcherTimer _expiry = new() { Interval = TimeSpan.FromMinutes(15) };
    private MobileShareSession? _session;
    private bool _starting;

    public MobileSharePanel(IAppShell shell)
    {
        _shell = shell;
        var stack = new StackPanel { Spacing = 10 };
        Content = new Border
        {
            Background = DFTheme.Brush("DFCardBackgroundBrush"), CornerRadius = new CornerRadius(14),
            BorderBrush = DFTheme.Brush("DFBorderBrush"), BorderThickness = new Thickness(1),
            Padding = new Thickness(18), Child = stack,
        };
        stack.Children.Add(new TextBlock { Text = "手机扫码传输", FontSize = 16 });
        stack.Children.Add(new TextBlock
        {
            Text = "仅在可信局域网使用。扫码者可读写本次分享，HTTP 传输未加密。15 分钟后自动关闭，单个文件最大 64 MiB。",
            TextWrapping = TextWrapping.Wrap, Foreground = DFTheme.Brush("DFSecondaryTextBrush"),
        });
        var actions = new StackPanel { Spacing = 10, Orientation = Orientation.Horizontal };
        actions.Children.Add(_address);
        actions.Children.Add(_toggle);
        stack.Children.Add(actions);
        stack.Children.Add(_active);
        _active.Children.Add(_code);
        _active.Children.Add(_message);
        var send = new StackPanel { Spacing = 10, Orientation = Orientation.Horizontal };
        var text = new Button { Content = "分享文字" };
        text.Click += (_, _) =>
        {
            if (_session == null || string.IsNullOrWhiteSpace(_message.Text)) return;
            _session.Publish(new(null, Encoding.UTF8.GetBytes(_message.Text)));
            _status.Text = "已分享文字，请在手机上点“接收电脑分享”。";
        };
        var file = new Button { Content = "选择文件分享…" };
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
        _active.Children.Add(_inbox);
        stack.Children.Add(_status);
        _toggle.Click += async (_, _) =>
        {
            if (_session is not null) Stop();
            else await StartAsync();
        };
        _expiry.Tick += (_, _) => Stop("扫码已过期，未保存的收件已清除。");
    }

    public void UpdateAddresses(EngineState state)
    {
        var list = state.LocalAddresses.Select(a => a.Address)
            .Where(a => IPAddress.TryParse(a, out var ip) && MobileShareSession.IsPrivate(ip))
            .Distinct().ToArray();
        var selected = _address.SelectedItem as string;
        if (_session != null && (selected == null || !list.Contains(selected))) Stop("局域网地址已变更，请重新开启扫码。");
        if (_address.ItemsSource is string[] previous && previous.SequenceEqual(list)) return;
        _address.ItemsSource = list;
        _address.SelectedItem = selected != null && list.Contains(selected) ? selected : list.FirstOrDefault();
        _toggle.IsEnabled = list.Length > 0 && !_starting;
    }

    private async Task StartAsync()
    {
        if (_starting || _address.SelectedItem is not string address) return;
        _starting = true;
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
            _toggle.Content = "关闭扫码";
            _status.Text = "用手机相机扫码。离开此页后仍可传输，新分享会替换上一次的内容。";
            _expiry.Start();
        }
        catch (Exception) { Stop("无法启动扫码，请确认所选地址仍然可用，并检查局域网访问权限。"); }
        finally
        {
            _starting = false;
            _toggle.IsEnabled = _address.SelectedItem != null;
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
        _status.Text = $"已分享 {name}，请在手机上点“接收电脑分享”。";
    }

    private void ShowIncoming(MobileShareSession session, MobileShareSession.Item item)
    {
        _inbox.Children.Clear();
        string? message = item.Filename == null ? Encoding.UTF8.GetString(item.Data) : null;
        _inbox.Children.Add(new TextBlock
        {
            Text = message == null ? $"手机发来 {item.Filename} · {DFFormat.Bytes(item.Data.Length)}" : message,
            TextWrapping = TextWrapping.Wrap, MaxLines = 5, TextTrimming = TextTrimming.CharacterEllipsis,
        });
        var row = new StackPanel { Spacing = 10, Orientation = Orientation.Horizontal };
        var accept = new Button { Content = message == null ? "另存为…" : "复制文字" };
        var decline = new Button { Content = "丢弃" };
        void Finish()
        {
            if (session != _session) return;
            _inbox.Children.Clear();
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
                _shell.ShowToast(message == null ? "已保存手机文件" : "已复制手机文字");
            }
            catch (Exception) { _shell.ShowToast("接收未完成，请重试或选择其他保存位置。"); }
            finally { accept.IsEnabled = decline.IsEnabled = true; }
        };
        row.Children.Add(accept);
        row.Children.Add(decline);
        _inbox.Children.Add(row);
        _shell.ShowToast("手机已发送内容，请在局域网传输页确认接收。");
    }

    public async void Stop(string status = "")
    {
        var session = _session;
        _session = null;
        _expiry.Stop();
        _code.Source = null;
        _message.Text = "";
        _active.Visibility = Visibility.Collapsed;
        _toggle.Content = "开启扫码";
        _address.IsEnabled = true;
        _inbox.Children.Clear();
        _status.Text = status;
        if (session == null) return;
        try { await session.DisposeAsync(); }
        catch (Exception) { _status.Text = "扫码服务未正常退出，请重启 DeskFuse。"; }
    }
}
