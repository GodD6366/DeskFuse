using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.IO.Pipes;
using System.Linq;
using System.Runtime.InteropServices;
using System.Threading;
using System.Threading.Tasks;
using Microsoft.UI.Dispatching;
using Microsoft.Win32;
using Microsoft.Win32.SafeHandles;

namespace DeskFuse.Windows;

// A single classic cascade per context. Only an opaque, per-run action id
// appears in the command line. Device ids and file lists never enter settings.
internal sealed class ExplorerMenu : IDisposable
{
    internal const string Argument = "--explorer-action";
    internal record Target(string Peer, bool OpenAfter);
    private record Device(string Id, string Name, bool OpenAfter);
    private const string Classes = @"Software\Classes\";
    private static readonly string Exe = Environment.ProcessPath!;
    private static readonly string PipeName = $"DeskFuse.Explorer.{Process.GetCurrentProcess().SessionId}";
    private readonly CancellationTokenSource _stop = new();
    private readonly Action<Target, string[]> _dispatch;
    private readonly Dictionary<string, Target> _targets = new();
    private readonly Dictionary<Target, HashSet<string>> _batches = new();
    private readonly DispatcherQueueTimer _batchTimer;
    private Device[]? _devices;
    private bool _shelf, _paste, _pasteEnabled, _canPaste;
    private uint? _clipboardSerial;

    internal ExplorerMenu(DispatcherQueue queue, Action<Target, string[]> dispatch)
    {
        _dispatch = dispatch;
        _batchTimer = queue.CreateTimer();
        _batchTimer.IsRepeating = false;
        _batchTimer.Interval = TimeSpan.FromMilliseconds(400);
        _batchTimer.Tick += (_, _) =>
        {
            var batches = _batches.ToArray();
            _batches.Clear();
            foreach (var (action, paths) in batches) _dispatch(action, paths.ToArray());
        };
        _ = Listen(queue, _stop.Token);
    }

    internal void RefreshClipboard(EngineState state, bool shelf, bool force = false)
    {
        if (_stop.IsCancellationRequested) return;
        if (force) _clipboardSerial = null;
        if (_pasteEnabled && _clipboardSerial != ExplorerPaste.Serial)
            Update(state, shelf, true);
    }

    internal bool Update(EngineState state, bool shelf, bool enabled, bool exiting = false)
    {
        _pasteEnabled = enabled;
        if (enabled && !exiting && _clipboardSerial != ExplorerPaste.Serial)
        {
            _clipboardSerial = ExplorerPaste.Serial;
            _canPaste = ExplorerPaste.HasSupportedType();
        }
        bool paste = enabled && (exiting || _canPaste);
        var devices = state.Peers.Where(p => p.Connected && p.TransferAvailable && p.DeviceKey.Length != 0)
            .Select(p => new Device(p.DeviceKey, p.DisplayName, p.OpenFileAvailable))
            .OrderBy(p => p.Id, StringComparer.Ordinal).ToArray();
        bool sameTargets = _devices != null && _devices.SequenceEqual(devices) && shelf == _shelf;
        if (sameTargets && paste == _paste) return true;
        if (!sameTargets)
        {
            // An already expanded cascade may outlive a rename or a different
            // device joining. Keep the opaque command for each still-live target.
            foreach (var (id, target) in _targets.ToArray())
            {
                bool available = target.Peer.Length == 0 ? shelf :
                    devices.Any(d => d.Id == target.Peer && (!target.OpenAfter || d.OpenAfter));
                if (!available) _targets.Remove(id);
            }
        }
        _devices = devices;
        _shelf = shelf;
        _paste = paste;
        try
        {
            WriteMenu("*", files: true, background: false);
            WriteMenu("Directory", files: false, background: false);
            WriteMenu(@"Directory\Background", files: false, background: true);
            SHChangeNotify(0x08000000, 0, 0, 0); // SHCNE_ASSOCCHANGED
            return true;
        }
        catch (Exception error) when (error is UnauthorizedAccessException or IOException or System.Security.SecurityException)
        {
            _devices = null;
            return false;
        }
    }

    private void WriteMenu(string location, bool files, bool background)
    {
        string key = Classes + location + @"\shell\DeskFuse";
        Registry.CurrentUser.DeleteSubKeyTree(key, false);
        if (!_paste && (background || (!_shelf && _devices!.Length == 0))) return;
        using var root = Registry.CurrentUser.CreateSubKey(key);
        root.SetValue("Icon", $"\"{Exe}\",0");
        using var entries = Cascade(root, "DeskFuse");
        if (_paste) AddCommand(entries, "10paste", "粘贴为文件", "paste", true, background);
        if (background) return;
        AddTargets(entries, "20send", "发送到其他电脑", false);
        if (files) AddTargets(entries, "30open", "在其他电脑打开", true);
        if (_shelf) AddCommand(entries, "40shelf", "添加到暂存区", Register(new("", false)), false);
    }

    private static RegistryKey Cascade(RegistryKey key, string label)
    {
        key.SetValue("MUIVerb", label);
        key.SetValue("SubCommands", "");
        return key.CreateSubKey("shell");
    }

    private void AddTargets(RegistryKey entries, string key, string title, bool open)
    {
        var devices = _devices!.Where(d => !open || d.OpenAfter).ToArray();
        if (devices.Length == 0) return;
        using var group = entries.CreateSubKey(key);
        if (open) group.SetValue("MultiSelectModel", "Single");
        using var items = Cascade(group, title);
        int index = 0;
        foreach (var device in devices)
        {
            string name = string.Concat(device.Name.Where(c => !char.IsControl(c))).Replace("&", "&&");
            if (devices.Count(d => d.Name == device.Name) > 1)
                name += " · " + device.Id[..Math.Min(6, device.Id.Length)];
            AddCommand(items, $"peer{index++:D3}", name, Register(new(device.Id, open)), open);
        }
    }

    private string Register(Target target)
    {
        foreach (var pair in _targets) if (pair.Value == target) return pair.Key;
        string id = Guid.NewGuid().ToString("N");
        _targets.Add(id, target);
        return id;
    }

    private static void AddCommand(RegistryKey items, string key, string title, string action, bool single, bool background = false)
    {
        using var item = items.CreateSubKey(key);
        item.SetValue("MUIVerb", title);
        // Document dispatches once per selected path. A background click
        // has no selected item so it must not use MultiSelectModel=Single.
        if (!background) item.SetValue("MultiSelectModel", single ? "Single" : "Document");
        using var command = item.CreateSubKey("command");
        string path = background ? @"%V\." : "%1";
        command.SetValue("", $"\"{Exe}\" {Argument} {action} \"{path}\"");
    }

    private static bool SameApp(uint pid)
    {
        using var proc = Process.GetProcessById(checked((int)pid));
        return proc.SessionId == Process.GetCurrentProcess().SessionId &&
            string.Equals(Exe, proc.MainModule?.FileName, StringComparison.OrdinalIgnoreCase);
    }

    // Executed by a short-lived second instance, before any state or engine is initialized.
    internal static void Invoke(string[] args)
    {
        if (args.Length != 4 || !Path.IsPathFullyQualified(args[3])) return;
        try
        {
            if (args[2] == "paste")
            {
                if (!ExplorerPaste.Save(args[3]))
                    MessageBoxW(0, "剪贴板中没有可保存的内容，请先复制图片、文本或文件。", "DeskFuse", 0x40);
                return;
            }
            if (!Guid.TryParseExact(args[2], "N", out _)) return;
            using var client = new NamedPipeClientStream(".", PipeName, PipeDirection.InOut,
                PipeOptions.CurrentUserOnly | PipeOptions.Asynchronous);
            using var timeout = new CancellationTokenSource(TimeSpan.FromSeconds(5));
            client.Connect(3000);
            if (!GetNamedPipeServerProcessId(client.SafePipeHandle, out uint pid) || !SameApp(pid)) return;
            var payload = System.Text.Encoding.UTF8.GetBytes(args[2] + args[3]);
            client.Write(BitConverter.GetBytes(payload.Length));
            client.Write(payload);
            byte[] ack = new byte[1];
            client.ReadExactlyAsync(ack.AsMemory(), timeout.Token).AsTask().GetAwaiter().GetResult();
            if (ack[0] != 1)
                MessageBoxW(0, "设备连接或菜单设置已变化，请重新选择。", "DeskFuse", 0x30);
        }
        catch (Exception)
        {
            MessageBoxW(0, args[2] == "paste" ? "无法粘贴为文件。请检查剪贴板内容和文件夹写入权限。" :
                "操作未送达，请启动 DeskFuse 后重新选择。", "DeskFuse", 0x30);
        }
    }

    private async Task Listen(DispatcherQueue queue, CancellationToken stop)
    {
        while (!stop.IsCancellationRequested)
        {
            try
            {
                using var server = new NamedPipeServerStream(PipeName, PipeDirection.InOut, 1,
                    PipeTransmissionMode.Byte, PipeOptions.CurrentUserOnly | PipeOptions.Asynchronous);
                await server.WaitForConnectionAsync(stop).ConfigureAwait(false);
                using var timeout = CancellationTokenSource.CreateLinkedTokenSource(stop);
                timeout.CancelAfter(3000);
                if (!GetNamedPipeClientProcessId(server.SafePipeHandle, out uint pid) || !SameApp(pid)) continue;
                byte[] header = new byte[4];
                await server.ReadExactlyAsync(header.AsMemory(), timeout.Token).ConfigureAwait(false);
                int length = BitConverter.ToInt32(header);
                if (length is <= 32 or > 131072) continue;
                byte[] body = new byte[length];
                await server.ReadExactlyAsync(body.AsMemory(), timeout.Token).ConfigureAwait(false);
                string request = System.Text.Encoding.UTF8.GetString(body);
                if (request.Length <= 32 || !Path.IsPathFullyQualified(request[32..])) continue;
                var accepted = new TaskCompletionSource<bool>(TaskCreationOptions.RunContinuationsAsynchronously);
                var token = timeout.Token;
                if (!queue.TryEnqueue(() =>
                {
                    if (token.IsCancellationRequested || !_targets.TryGetValue(request[..32], out var target))
                    {
                        accepted.TrySetResult(false);
                        return;
                    }
                    accepted.TrySetResult(true);
                    if (target.OpenAfter) { _dispatch(target, [request[32..]]); return; }
                    if (!_batches.TryGetValue(target, out var paths))
                        _batches[target] = paths = new(StringComparer.OrdinalIgnoreCase);
                    paths.Add(request[32..]);
                    _batchTimer.Stop();
                    _batchTimer.Start();
                })) break;
                bool ok = await accepted.Task.WaitAsync(token).ConfigureAwait(false);
                await server.WriteAsync(new byte[] { ok ? (byte)1 : (byte)0 }.AsMemory(), token).ConfigureAwait(false);
            }
            catch (Exception) when (!stop.IsCancellationRequested) { await Task.Delay(100).ConfigureAwait(false); }
            catch (Exception) { return; }
        }
    }

    internal static bool CanOpen(string filename) => Path.GetExtension(filename).ToLowerInvariant() is
        ".txt" or ".pdf" or ".png" or ".jpg" or ".jpeg" or ".gif" or ".bmp" or ".webp" or ".heic" or
        ".heif" or ".tiff" or ".tif" or ".avif" or ".mp3" or ".wav" or ".m4a" or ".mp4" or ".mov";

    public void Dispose()
    {
        _stop.Cancel();
        _batchTimer.Stop();
        Update(new EngineState(), false, _pasteEnabled, exiting: true);
        _stop.Dispose();
    }

    [DllImport("shell32.dll")] private static extern void SHChangeNotify(uint change, uint flags, nint a, nint b);
    [DllImport("kernel32.dll")] private static extern bool GetNamedPipeClientProcessId(SafePipeHandle pipe, out uint pid);
    [DllImport("kernel32.dll")] private static extern bool GetNamedPipeServerProcessId(SafePipeHandle pipe, out uint pid);
    [DllImport("user32.dll", CharSet = CharSet.Unicode, ExactSpelling = true)]
    private static extern int MessageBoxW(nint owner, string text, string title, uint type);
}
