using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Text.Json;
using System.Threading;
using System.Threading.Tasks;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using NAudio.CoreAudioApi;

namespace DeskFuse.Windows;

internal sealed class MicrophonePage : UserControl, IRefreshablePage
{
    private readonly ComboBox _direction = new() { Header = "使用方式", Items = { "共享本机麦克风", "使用远端麦克风" } };
    private readonly ComboBox _route = new() { Header = "传输方式", Items = { "自动（优先局域网）", "仅蓝牙", "仅局域网" } };
    private readonly ComboBox _peer = new() { Header = "已配对的设备", PlaceholderText = "请先在设备页配对" };
    private readonly TextBox _address = new() { Header = "提供端局域网地址", PlaceholderText = "选填，默认使用设备地址" };
    private readonly ComboBox _input = new() { Header = "虚拟声卡的播放端（如 CABLE Input）" };
    private readonly ComboBox _output = new() { Header = "虚拟声卡的录音端（如 CABLE Output）" };
    private readonly TextBlock _status = new() { Text = "未开启", TextWrapping = TextWrapping.Wrap };
    private readonly BluetoothPairingGuide _pairing = new();
    private readonly Button _probeButton = new() { Content = "开始测试" };
    private readonly TextBlock _probeStatus = new() { TextWrapping = TextWrapping.Wrap };
    private CancellationTokenSource? _probe;
    private string _probePeer = "";
    private readonly Button _toggle = new() { Content = "开启共享" };
    private readonly Button _refresh = new() { Content = "刷新声卡" };
    private readonly StackPanel _receiver = new() { Spacing = 10 };
    private readonly ContentControl _options = new() { HorizontalContentAlignment = HorizontalAlignment.Stretch };
    private readonly string _directory;
    private readonly bool _preview;
    private EngineState _state;
    private CancellationTokenSource? _running;
    private MicSettings? _active;
    private string _lastHost = "";
    private bool _locked;
    private bool _sleeping;
    private string SettingsPath => Path.Combine(_directory, "microphone.json");

    public MicrophonePage(EngineState state, Action openPairDialog, bool preview, bool locked)
    {
        _preview = preview;
        _locked = locked;
        _directory = state.DataDirectory;
        _state = state;
        var panel = new StackPanel { Spacing = 16, MaxWidth = 640, Margin = new Thickness(22) };
        panel.Children.Add(new TextBlock { Text = "蓝牙配对与测试", FontWeight = Microsoft.UI.Text.FontWeights.SemiBold });
        var pair = new Button { Content = "1. 在 DeskFuse 添加电脑", IsEnabled = !preview, Style = DFTheme.Style("DFGlassPillButton") };
        pair.Click += (_, _) => openPairDialog();
        panel.Children.Add(pair);
        _pairing.IsEnabled = !preview && !locked;
        panel.Children.Add(_pairing);
        panel.Children.Add(new TextBlock
        {
            Text = "3. 在下方选择已配对的 DeskFuse 设备，一端共享，另一端接收。先在共享端点击「开始测试」，再在接收端点击。测试仅用蓝牙，不开麦、无需虚拟声卡。",
            TextWrapping = TextWrapping.Wrap,
        });
        panel.Children.Add(_direction);
        panel.Children.Add(_peer);
        panel.Children.Add(_probeButton);
        panel.Children.Add(_probeStatus);
        _probeButton.Style = DFTheme.Style("DFGlassPillButton");
        _probeButton.IsEnabled = !preview && _directory.Length > 0;
        if (!_probeButton.IsEnabled) _probeStatus.Text = "当前会话无法监听锁屏或读取身份，无法测试";
        _probeButton.Click += async (_, _) =>
        {
            if (_probe != null) CancelProbe("测试已取消");
            else await RunProbeAsync();
        };
        _peer.SelectionChanged += (_, _) => { if (_probeButton.IsEnabled && _probe == null) _probeStatus.Text = ""; };
        panel.Children.Add(new TextBlock { Text = "常驻连接", FontWeight = Microsoft.UI.Text.FontWeights.SemiBold });
        var choices = new StackPanel { Spacing = 12 };
        _options.Content = choices;
        panel.Children.Add(_options);
        foreach (var combo in new[] { _direction, _peer, _route, _input, _output })
            combo.HorizontalAlignment = HorizontalAlignment.Stretch;
        choices.Children.Add(_route);
        choices.Children.Add(_receiver);
        _receiver.Children.Add(_address);
        _receiver.Children.Add(new TextBlock
        {
            Text = "需先安装虚拟声卡。选择同一条虚拟音频线的两端，在通话软件选择该录音端。应用读取时才请求远端采集。",
            TextWrapping = TextWrapping.Wrap,
        });
        _receiver.Children.Add(_input);
        _receiver.Children.Add(_output);
        _receiver.Children.Add(_refresh);
        panel.Children.Add(new TextBlock
        {
            Text = "开启后在托盘待命，下次启动自动恢复。共享端仅在对方请求时采集系统默认麦克风。锁屏或休眠时暂停。",
            TextWrapping = TextWrapping.Wrap,
        });
        panel.Children.Add(_toggle);
        panel.Children.Add(_status);
        Content = new ScrollViewer { Content = panel };
        _toggle.Style = DFTheme.Style("DFGlassPillButton");
        _refresh.Style = DFTheme.Style("DFGlassPillButton");
        _toggle.Click += (_, _) =>
        {
            if (_active != null) Disable("已关闭");
            else Enable();
        };
        _refresh.Click += (_, _) => RefreshCables();
        _direction.SelectionChanged += (_, _) =>
        {
            if (_probeButton.IsEnabled) _probeStatus.Text = "";
            _receiver.Visibility = _direction.SelectedIndex == 1 ? Visibility.Visible : Visibility.Collapsed;
            if (_direction.SelectedIndex == 1 && !_preview) RefreshCables();
        };
        _route.SelectionChanged += (_, _) => _address.Visibility =
            _route.SelectedIndex == (int)MicRoute.Bluetooth ? Visibility.Collapsed : Visibility.Visible;
        _direction.SelectedIndex = _route.SelectedIndex = 0;
        _toggle.IsEnabled = !preview && _directory.Length > 0;
        if (!_toggle.IsEnabled) _status.Text = "当前会话无法监听锁屏或读取身份，未开启共享";
        RefreshPeers();
        if (!_toggle.IsEnabled || !File.Exists(SettingsPath)) return;
        try
        {
            var saved = JsonSerializer.Deserialize<MicSettings>(File.ReadAllText(SettingsPath));
            if (saved == null || !Enum.IsDefined(saved.Route)) return;
            Select(_peer, saved.Peer);
            _direction.SelectedIndex = saved.Provider ? 0 : 1;
            _route.SelectedIndex = (int)saved.Route;
            _address.Text = saved.Host;
            RefreshCablesIfNeeded(saved);
            Enable();
        }
        catch { _status.Text = "无法恢复设置，请重新选择设备"; }
    }

    private static string Selected(ComboBox combo) => (combo.SelectedItem as ComboBoxItem)?.Tag as string ?? "";

    private static void Select(ComboBox combo, string key) =>
        combo.SelectedItem = combo.Items.OfType<ComboBoxItem>().FirstOrDefault(x => (string)x.Tag == key);

    private void RefreshPeers()
    {
        string previous = Selected(_peer);
        _peer.Items.Clear();
        foreach (var peer in _state.Peers)
            _peer.Items.Add(new ComboBoxItem { Tag = peer.DeviceKey, Content = peer.DisplayName });
        Select(_peer, previous);
    }

    private void RefreshCablesIfNeeded(MicSettings settings)
    {
        if (settings.Provider) return;
        RefreshCables();
        Select(_input, settings.CableInput);
        Select(_output, settings.CableOutput);
    }

    private void RefreshCables()
    {
        static void Refresh(ComboBox combo, Dictionary<string, string> cables)
        {
            string previous = Selected(combo);
            combo.Items.Clear();
            foreach (var device in cables)
                combo.Items.Add(new ComboBoxItem { Tag = device.Key, Content = device.Value });
            Select(combo, previous);
        }
        try
        {
            Refresh(_input, MicAudio.Cables(DataFlow.Render));
            Refresh(_output, MicAudio.Cables(DataFlow.Capture));
        }
        catch { _status.Text = "无法读取虚拟声卡，请检查系统声音设置"; }
    }

    private void CancelProbe(string message)
    {
        if (_probe == null || _probe.IsCancellationRequested) return;
        _probeStatus.Text = message;
        _probe.Cancel();
    }

    private async Task RunProbeAsync()
    {
        if (_locked || _sleeping) { _probeStatus.Text = "请先解锁电脑再测试"; return; }
        var peer = _state.Peers.FirstOrDefault(p => p.DeviceKey == Selected(_peer));
        if (peer == null) { _probeStatus.Text = "请先在 DeskFuse 中添加并选择对方电脑"; return; }
        var settings = new MicSettings(_direction.SelectedIndex == 0, MicRoute.Bluetooth, peer.DeviceKey, "", "", "");
        using var run = new CancellationTokenSource();
        using var deadline = CancellationTokenSource.CreateLinkedTokenSource(run.Token);
        deadline.CancelAfter(TimeSpan.FromSeconds(60));
        _probe = run;
        _probePeer = peer.DeviceKey;
        _probeButton.Content = "取消测试";
        _direction.IsEnabled = _peer.IsEnabled = false;
        _toggle.IsEnabled = _active != null;
        _probeStatus.Text = settings.Provider ? "等待接收端开始测试（60 秒）…" : "正在查找共享端的蓝牙服务（60 秒）…";
        var dispatcher = DispatcherQueue;
        var link = new BluetoothMicLink(settings, _directory, text => dispatcher.TryEnqueue(() =>
        {
            if (_probe == run && !run.IsCancellationRequested) _probeStatus.Text = text;
        }));
        try
        {
            string result = await Task.Run(() => link.ProbeAsync(deadline.Token));
            deadline.Token.ThrowIfCancellationRequested();
            _probeStatus.Text = result;
        }
        catch (Exception) when (run.IsCancellationRequested) { }
        catch (Exception) when (deadline.IsCancellationRequested)
        {
            _probeStatus.Text = "测试超时。请检查两端系统蓝牙配对、方向及设备选择，并在两端重新开始测试。";
        }
        catch
        {
            _probeStatus.Text = "蓝牙测试失败，请确认蓝牙已开启、允许 DeskFuse 访问蓝牙且对方已开始测试。";
        }
        finally
        {
            _probe = null;
            _probePeer = "";
            _probeButton.Content = "开始测试";
            _direction.IsEnabled = _peer.IsEnabled = _active == null;
            _toggle.IsEnabled = true;
        }
    }

    private void Enable()
    {
        var peer = _state.Peers.FirstOrDefault(p => p.DeviceKey == Selected(_peer));
        if (peer == null) { _status.Text = "请先选择已配对设备"; return; }
        var settings = new MicSettings(_direction.SelectedIndex == 0, (MicRoute)_route.SelectedIndex,
            peer.DeviceKey, _address.Text.Trim(), Selected(_input), Selected(_output));
        if (!settings.Provider && (settings.CableInput.Length == 0 || settings.CableOutput.Length == 0))
        {
            _status.Text = "请安装并选择虚拟声卡的两端";
            return;
        }
        if (!settings.Provider && settings.Route == MicRoute.Lan && settings.Host.Length == 0 && peer.Host.Length == 0)
        {
            _status.Text = "请填写提供端的局域网地址";
            return;
        }
        try { File.WriteAllText(SettingsPath, JsonSerializer.Serialize(settings)); }
        catch { _status.Text = "无法保存麦克风设置，未开启"; return; }
        _active = settings;
        _direction.IsEnabled = _peer.IsEnabled = _options.IsEnabled = false;
        _toggle.Content = "关闭共享";
        Reconcile();
    }

    private void Disable(string message)
    {
        _active = null;
        Shutdown();
        _direction.IsEnabled = _peer.IsEnabled = _options.IsEnabled = true;
        _toggle.Content = "开启共享";
        _status.Text = message;
        try { File.Delete(SettingsPath); }
        catch { _status.Text = "本次已关闭，但无法移除启动设置，请检查目录权限"; }
    }

    public void ObserveTrust(EngineState state)
    {
        _state = state;
        if (_probe != null && !state.Peers.Any(p => p.DeviceKey == _probePeer))
            CancelProbe("已取消配对，测试已停止");
        if (_active == null) return;
        var peer = state.Peers.FirstOrDefault(p => p.DeviceKey == _active.Peer);
        if (peer == null) Disable("对端已取消配对，已关闭麦克风共享");
        else if (!_active.Provider && _active.Route != MicRoute.Bluetooth && _active.Host.Length == 0 &&
                 peer.Host.Length > 0 && peer.Host != _lastHost)
        {
            Shutdown();
            Reconcile();
        }
    }

    public void UpdateState(EngineState state, ClipboardHistoryData history)
    {
        ObserveTrust(state);
        if (!_peer.Items.OfType<ComboBoxItem>().Select(x => ((string)x.Tag, (string)x.Content))
            .SequenceEqual(state.Peers.Select(x => (x.DeviceKey, x.DisplayName)))) RefreshPeers();
    }

    public void OnThemeChanged() { }

    public void Shutdown()
    {
        _pairing.Stop();
        CancelProbe("测试已停止");
        var run = _running;
        _running = null;
        run?.Cancel();
    }

    public void SessionChanged(bool? locked = null, bool? sleeping = null)
    {
        if (locked.HasValue) _locked = locked.Value;
        if (sleeping.HasValue) _sleeping = sleeping.Value;
        _pairing.IsEnabled = !_preview && !_locked && !_sleeping;
        if (_locked || _sleeping)
        {
            _pairing.Stop();
            CancelProbe("电脑已锁屏或休眠，测试已停止");
        }
        Reconcile();
    }

    private void Reconcile()
    {
        if (_active == null) return;
        if (_locked || _sleeping)
        {
            Shutdown();
            _status.Text = "已暂停";
            return;
        }
        if (_running != null) return;
        var settings = _active;
        var peer = _state.Peers.FirstOrDefault(p => p.DeviceKey == settings.Peer);
        if (peer == null) return;
        if (settings.Host.Length == 0) settings = settings with { Host = peer.Host };
        _lastHost = settings.Host;
        var run = _running = new CancellationTokenSource();
        var dispatcher = DispatcherQueue;
        _status.Text = settings.Provider ? "等待连接" : "正在连接";
        var link = new BluetoothMicLink(settings, _directory, text => dispatcher.TryEnqueue(() =>
        {
            if (_running == run) _status.Text = text;
        }));
        _ = Task.Run(async () =>
        {
            try { await link.RunAsync(run.Token); }
            finally { run.Dispose(); }
        });
    }
}
