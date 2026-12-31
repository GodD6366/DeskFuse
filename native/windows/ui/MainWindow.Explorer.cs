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
        if (device == null || !device.TransferAvailable)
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
        _engine.SendExplorerFiles(paths, target.Peer);
        NotifyClipboardAction($"正在为「{device.DisplayName}」准备传输，请在局域网传输页查看进度。");
    }
}
