using System;
using System.Linq;
using System.Threading;
using System.Threading.Tasks;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Windows.Devices.Bluetooth;
using Windows.Devices.Bluetooth.Rfcomm;
using Windows.Devices.Enumeration;
using Windows.Networking.Sockets;

namespace DeskFuse.Windows;

// Windows handles the confirmation ceremony. A Bluetooth bond alone never
// authorizes a DeskFuse peer or enables microphone access.
internal sealed class BluetoothPairingGuide : UserControl
{
    private readonly Button _scan = new() { Content = "搜索蓝牙设备", Style = DFTheme.Style("DFGlassPillButton") };
    private readonly Button _pair = new() { Content = "配对", IsEnabled = false, Style = DFTheme.Style("DFGlassPillButton") };
    private readonly ComboBox _devices = new() { PlaceholderText = "选择对方电脑", HorizontalAlignment = HorizontalAlignment.Stretch };
    private readonly TextBlock _status = new() { TextWrapping = TextWrapping.Wrap };
    private CancellationTokenSource? _scanning;
    private CancellationTokenSource? _pairing;

    public BluetoothPairingGuide()
    {
        var row = new Grid { ColumnSpacing = 8 };
        row.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        row.ColumnDefinitions.Add(new ColumnDefinition());
        row.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        Grid.SetColumn(_devices, 1);
        Grid.SetColumn(_pair, 2);
        row.Children.Add(_scan);
        row.Children.Add(_devices);
        row.Children.Add(_pair);
        Content = new StackPanel
        {
            Spacing = 8,
            Children =
            {
                new TextBlock
                {
                    Text = "2. 两端搜索蓝牙设备，搜索期间本机可被发现（60 秒）。只需一端选择对方并发起配对，双方核对系统提示。已配对可跳过。",
                    TextWrapping = TextWrapping.Wrap,
                },
                row,
                _status,
            },
        };
        _scan.Click += async (_, _) =>
        {
            if (_scanning != null) _scanning.Cancel();
            else await ScanAsync();
        };
        _pair.Click += async (_, _) =>
        {
            if (_pairing != null) _pairing.Cancel();
            else if (_devices.SelectedItem is ComboBoxItem { Tag: DeviceInformation device }) await PairAsync(device);
        };
        _devices.SelectionChanged += (_, _) => UpdatePairButton();
        Unloaded += (_, _) => Stop();
    }

    public void Stop()
    {
        _scanning?.Cancel();
        _pairing?.Cancel();
    }

    private void UpdatePairButton()
    {
        if (_pairing != null) return;
        var selected = (_devices.SelectedItem as ComboBoxItem)?.Tag as DeviceInformation;
        _pair.Content = selected?.Pairing.IsPaired == true ? "已配对" : "配对";
        _pair.IsEnabled = selected != null && !selected.Pairing.IsPaired;
    }

    private void ShowDevice(DeviceInformation device)
    {
        if (string.IsNullOrWhiteSpace(device.Name)) return;
        var item = _devices.Items.OfType<ComboBoxItem>().FirstOrDefault(
            row => row.Tag is DeviceInformation current && current.Id == device.Id);
        bool added = item == null;
        item ??= new ComboBoxItem();
        item.Tag = device;
        item.Content = device.Name + (device.Pairing.IsPaired ? " · 已配对" : "");
        if (added) _devices.Items.Add(item);
        UpdatePairButton();
    }

    private async Task ScanAsync()
    {
        using var run = new CancellationTokenSource();
        _scanning = run;
        _scan.Content = "停止搜索";
        _devices.Items.Clear();
        _status.Text = "正在查找附近电脑…";
        DeviceWatcher? watcher = null;
        RfcommServiceProvider? beacon = null;
        using var listener = new StreamSocketListener();
        using var deadline = CancellationTokenSource.CreateLinkedTokenSource(run.Token);
        deadline.CancelAfter(TimeSpan.FromSeconds(60));
        var token = deadline.Token;
        var dispatcher = DispatcherQueue;
        try
        {
            // The pairing beacon only makes the radio discoverable temporarily.
            // No app data or identity ever travels through it.
            listener.ConnectionReceived += (_, args) => args.Socket.Dispose();
            var id = RfcommServiceId.FromUuid(Guid.NewGuid());
            try
            {
                var provider = await RfcommServiceProvider.CreateAsync(id).AsTask(token);
                await listener.BindServiceNameAsync(id.AsString(), SocketProtectionLevel.BluetoothEncryptionWithAuthentication).AsTask(token);
                token.ThrowIfCancellationRequested();
                provider.StartAdvertising(listener, true);
                beacon = provider;
            }
            catch when (!token.IsCancellationRequested)
            {
                _status.Text = "本机无法被发现，仍在搜索。请从本机向对方发起配对。";
            }

            var paired = await DeviceInformation.FindAllAsync(BluetoothDevice.GetDeviceSelectorFromPairingState(true)).AsTask(token);
            token.ThrowIfCancellationRequested();
            foreach (var device in paired) ShowDevice(device);
            var devices = new System.Collections.Generic.Dictionary<string, DeviceInformation>();
            watcher = DeviceInformation.CreateWatcher(BluetoothDevice.GetDeviceSelectorFromPairingState(false),
                Array.Empty<string>(), DeviceInformationKind.AssociationEndpoint);
            watcher.Added += (_, device) => dispatcher.TryEnqueue(() =>
            {
                if (_scanning != run || token.IsCancellationRequested) return;
                devices[device.Id] = device;
                ShowDevice(device);
            });
            watcher.Updated += (_, update) => dispatcher.TryEnqueue(() =>
            {
                if (_scanning != run || token.IsCancellationRequested) return;
                if (!devices.TryGetValue(update.Id, out var device)) return;
                device.Update(update);
                ShowDevice(device);
            });
            watcher.Removed += (_, update) => dispatcher.TryEnqueue(() =>
            {
                if (_scanning != run || token.IsCancellationRequested) return;
                devices.Remove(update.Id);
                var item = _devices.Items.OfType<ComboBoxItem>().FirstOrDefault(
                    row => row.Tag is DeviceInformation current && current.Id == update.Id);
                if (item != null) _devices.Items.Remove(item);
            });
            watcher.Start();
            await Task.Delay(Timeout.Infinite, token);
        }
        catch (Exception) when (token.IsCancellationRequested)
        {
            if (_pairing == null) _status.Text = _devices.Items.Count == 0
                ? "未找到设备，请确认双方蓝牙已开启并重新搜索。" : "已停止搜索，可选择对方电脑配对。";
        }
        catch { _status.Text = "搜索失败，请检查本机蓝牙和访问权限后重试。"; }
        finally
        {
            try
            {
                if (watcher?.Status is DeviceWatcherStatus.Started or DeviceWatcherStatus.EnumerationCompleted) watcher.Stop();
            }
            catch (InvalidOperationException) { } // The radio may already have stopped the watcher.
            try { beacon?.StopAdvertising(); }
            catch (Exception) { /* Disposing the listener below also withdraws the service. */ }
            _scanning = null;
            _scan.Content = "搜索蓝牙设备";
        }
    }

    private async Task PairAsync(DeviceInformation device)
    {
        if (device.Pairing.IsPaired) { UpdatePairButton(); return; }
        using var run = new CancellationTokenSource();
        _pairing = run;
        _scanning?.Cancel();
        _scan.IsEnabled = _devices.IsEnabled = false;
        _pair.Content = "取消配对请求";
        _status.Text = "请在两台电脑上核对系统配对提示。";
        using var deadline = CancellationTokenSource.CreateLinkedTokenSource(run.Token);
        deadline.CancelAfter(TimeSpan.FromSeconds(60));
        try
        {
            var result = await device.Pairing.PairAsync().AsTask(deadline.Token);
            deadline.Token.ThrowIfCancellationRequested();
            if (result.Status is DevicePairingResultStatus.Paired or DevicePairingResultStatus.AlreadyPaired)
            {
                ShowDevice(device);
                _status.Text = "蓝牙配对成功。请在两端选择彼此并开始测试。";
            }
            else _status.Text = $"配对未完成（{result.Status}），请让对端重新搜索后重试。";
        }
        catch (Exception) when (deadline.IsCancellationRequested)
        {
            _status.Text = run.IsCancellationRequested ? "已取消配对请求" : "配对超时，请重新搜索并在两端确认。";
        }
        catch { _status.Text = "配对失败，请确认对端可被发现并重新搜索。"; }
        finally
        {
            _pairing = null;
            _scan.IsEnabled = _devices.IsEnabled = true;
            UpdatePairButton();
        }
    }
}
