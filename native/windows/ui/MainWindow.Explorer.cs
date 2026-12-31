using System;
using System.Diagnostics;
using System.IO;
using System.Linq;

namespace DeskFuse.Windows;

public sealed partial class MainWindow
{
    private readonly ExplorerMenu? _explorer;
    public bool PasteAsFileEnabled { get; private set; } = true;

    public void SetPasteAsFileEnabled(bool enabled)
    {
        bool previous = PasteAsFileEnabled;
        PasteAsFileEnabled = enabled;
        if (_explorer?.Update(CurrentState, _shelfEnabled, enabled) != false && SaveUiPreferences()) return;
        PasteAsFileEnabled = previous;
        _explorer?.Update(CurrentState, _shelfEnabled, previous);
        ShowToast("无法更新资源管理器菜单，请检查当前用户的设置权限。");
    }

    private void HandleExplorerAction(ExplorerMenu.Target target, string[] paths)
    {
        var state = _engine.GetState();
        if (target.Peer.Length == 0)
        {
            if (!_shelfEnabled || !state.FileShelfEnabled) return;
            _engine.ShelfAdd(paths);
            RevealLocalShelf();
            return;
        }
        var device = state.Peers.FirstOrDefault(p => p.Connected && p.DeviceKey == target.Peer);
        if (device == null || !device.TransferAvailable || (target.OpenAfter && !device.OpenFileAvailable))
        {
            NotifyClipboardAction("所选电脑已不可用，请重新选择。");
            return;
        }
        if (state.Transfer.Phase is "preparing" or "waitingForPeer" or "sending" or "receiving" or "offered" ||
            (!device.IsPrimary && (state.Controlling || state.ControlledByMac || state.RemoteViewOpen)))
        {
            NotifyClipboardAction("当前正在传输或控制其他电脑，请结束后重新发送。");
            return;
        }
        if (target.OpenAfter && (paths.Length != 1 || !File.Exists(paths[0])))
        {
            NotifyClipboardAction("只能在其他电脑打开单个文件。");
            return;
        }
        _engine.SendShellFiles(paths, target.Peer, target.OpenAfter);
        NotifyClipboardAction($"正在为「{device.DisplayName}」准备传输，请在局域网传输页查看进度。");
    }

    private void OpenReceivedDocument(string path)
    {
        // This path is produced by the native verified transfer completion
        // inside Downloads. No argument, URL or command comes from the peer.
        try
        {
            if (!Path.IsPathFullyQualified(path) || path.StartsWith('\\') ||
                path.AsSpan(2).Contains(':') || !File.Exists(path) ||
                (File.GetAttributes(path) & (FileAttributes.Directory | FileAttributes.ReparsePoint)) != 0)
            {
                NotifyClipboardAction("文件已接收，请在下载文件夹中查看。");
                return;
            }
            if (ExplorerMenu.CanOpen(path))
            {
                Process.Start(new ProcessStartInfo(path) { UseShellExecute = true, Verb = "open" });
                return;
            }
        }
        catch (Exception) { }
        OpenFolderInExplorer(path);
        NotifyClipboardAction("已在下载文件夹中定位文件，请确认后手动打开。");
    }
}
