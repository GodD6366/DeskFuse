using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;
using System.Text;
using System.Text.Json;
using System.Threading;
using System.Threading.Tasks;

namespace DeskFuse.Windows;

public sealed class NativeBridge : IDisposable
{
    private const string DllName = "dfw_native.dll";
    private static readonly JsonSerializerOptions JsonOpts = new()
    {
        PropertyNameCaseInsensitive = true,
    };

    private IntPtr _handle;
    private bool _disposed;
    private readonly ClipboardCopyResult _clipboardCopyCallback;
    private TaskCompletionSource<uint>? _clipboardCopy;
    private readonly HistoryCleanupResult _historyCleanupCallback;
    private TaskCompletionSource<(int Count, ulong Revision, ulong ClipboardSerial)>? _historyCleanup;

    public NativeBridge(string? dataDir = null)
    {
        _clipboardCopyCallback = serial => Interlocked.Exchange(ref _clipboardCopy, null)?.TrySetResult(serial);
        _historyCleanupCallback = (count, revision, serial) =>
            Interlocked.Exchange(ref _historyCleanup, null)?.TrySetResult((count, revision, serial));
        RemoteWindowCapture.Register();
        _handle = InvokeWithUtf8(dataDir, ptr => dfw_create(ptr));
        if (_handle == IntPtr.Zero)
        {
            throw new InvalidOperationException("无法初始化 DeskFuse 原生核心引擎 (dfw_native.dll)。");
        }
    }

    public ulong GetStateRevision()
    {
        return _handle == IntPtr.Zero ? 0UL : dfw_get_state_revision(_handle);
    }

    public EngineState GetState()
    {
        if (_handle == IntPtr.Zero) return new EngineState();
        var json = TakeString(dfw_get_state_json(_handle));
        if (string.IsNullOrWhiteSpace(json)) return new EngineState();
        try
        {
            return JsonSerializer.Deserialize<EngineState>(json, JsonOpts) ?? new EngineState();
        }
        catch
        {
            return new EngineState();
        }
    }

    public ClipboardHistoryData GetHistory()
    {
        if (_handle == IntPtr.Zero) return new ClipboardHistoryData();
        var json = TakeString(dfw_get_history_json(_handle));
        if (string.IsNullOrWhiteSpace(json)) return new ClipboardHistoryData();
        try
        {
            return JsonSerializer.Deserialize<ClipboardHistoryData>(json, JsonOpts) ?? new ClipboardHistoryData();
        }
        catch
        {
            return new ClipboardHistoryData();
        }
    }

    [DllImport(DllName, CallingConvention = CallingConvention.Cdecl)]
    private static extern void dfw_apply_history_retention(IntPtr handle, uint days, ulong capacityBytes);

    public void ApplyHistoryRetention(uint days, uint capacityMiB)
    {
        if (_handle != IntPtr.Zero && (days != 0 || capacityMiB != 0))
            dfw_apply_history_retention(_handle, days, (ulong)capacityMiB << 20);
    }

    public string GetHistoryText(string itemId)
    {
        if (_handle == IntPtr.Zero || string.IsNullOrEmpty(itemId)) return "";
        return InvokeWithUtf8(itemId, ptr => TakeString(dfw_get_history_text(_handle, ptr)));
    }

    public void Pair(string host, ushort port)
    {
        if (_handle == IntPtr.Zero) return;
        InvokeWithUtf8(host, ptr => { dfw_pair(_handle, ptr, port); return 0; });
    }

    public void Connect(string? host, ushort mainPort)
    {
        if (_handle == IntPtr.Zero) return;
        InvokeWithUtf8(host ?? "", ptr => { dfw_connect(_handle, ptr, mainPort); return 0; });
    }

    public void Disconnect()
    {
        if (_handle != IntPtr.Zero) dfw_disconnect(_handle);
    }

    public void ForgetPairing()
    {
        if (_handle != IntPtr.Zero) dfw_forget_pairing(_handle);
    }

    public void RefreshDiscovery()
    {
        if (_handle != IntPtr.Zero) dfw_refresh_discovery(_handle);
    }

    public void PairDiscovered(string deviceKey)
    {
        if (_handle == IntPtr.Zero || string.IsNullOrWhiteSpace(deviceKey)) return;
        InvokeWithUtf8(deviceKey, ptr => { dfw_pair_discovered(_handle, ptr); return 0; });
    }

    public void StartPairingWindow()
    {
        if (_handle != IntPtr.Zero) dfw_start_pairing_window(_handle);
    }

    public void StopPairingWindow()
    {
        if (_handle != IntPtr.Zero) dfw_stop_pairing_window(_handle);
    }

    public void ApprovePairing(string contextHex)
    {
        if (_handle == IntPtr.Zero) return;
        InvokeWithUtf8(contextHex ?? "", ptr => { dfw_approve_pairing(_handle, ptr); return 0; });
    }

    public void RejectPairing(string contextHex)
    {
        if (_handle == IntPtr.Zero) return;
        InvokeWithUtf8(contextHex ?? "", ptr => { dfw_reject_pairing(_handle, ptr); return 0; });
    }

    public void WaitForConnection()
    {
        if (_handle != IntPtr.Zero) dfw_wait_for_connection(_handle);
    }

    public void SelectPeer(string deviceKey)
    {
        if (_handle == IntPtr.Zero || string.IsNullOrWhiteSpace(deviceKey)) return;
        InvokeWithUtf8(deviceKey, ptr => { dfw_select_peer(_handle, ptr); return 0; });
    }

    public void ConnectPeer(string deviceKey, string? host = null, ushort mainPort = 0)
    {
        if (_handle == IntPtr.Zero) return;
        InvokeWithUtf8(deviceKey ?? "", pKey =>
            InvokeWithUtf8(host ?? "", pHost => { dfw_connect_peer(_handle, pKey, pHost, mainPort); return 0; }));
    }

    public void DisconnectPeer(string deviceKey)
    {
        if (_handle == IntPtr.Zero) return;
        InvokeWithUtf8(deviceKey ?? "", ptr => { dfw_disconnect_peer(_handle, ptr); return 0; });
    }

    public void SetShareTrend(string deviceKey, bool enabled)
    {
        if (_handle == IntPtr.Zero || string.IsNullOrWhiteSpace(deviceKey)) return;
        InvokeWithUtf8(deviceKey, ptr => { dfw_set_share_trend(_handle, ptr, enabled ? 1 : 0); return 0; });
    }

    public void SetPlaybackVolume(string deviceKey, int volume)
    {
        if (_handle == IntPtr.Zero || string.IsNullOrWhiteSpace(deviceKey) || volume is < 0 or > 100) return;
        InvokeWithUtf8(deviceKey, ptr => { dfw_set_playback_volume(_handle, ptr, volume); return 0; });
    }

    public void SetSystemAudio(string deviceKey, int mode)
    {
        if (_handle == IntPtr.Zero || string.IsNullOrWhiteSpace(deviceKey) || mode is < 0 or > 2) return;
        InvokeWithUtf8(deviceKey, ptr => { dfw_set_system_audio(_handle, ptr, mode); return 0; });
    }

    public void SetScreenLink(string deviceKey, bool enabled)
    {
        if (_handle == IntPtr.Zero || string.IsNullOrWhiteSpace(deviceKey)) return;
        InvokeWithUtf8(deviceKey, ptr => { dfw_set_screen_link(_handle, ptr, enabled ? 1 : 0); return 0; });
    }

    public void RequestScreenAction(string deviceKey, bool requestLock)
    {
        if (_handle == IntPtr.Zero || string.IsNullOrWhiteSpace(deviceKey)) return;
        InvokeWithUtf8(deviceKey, ptr => { dfw_request_screen_action(_handle, ptr, requestLock ? 1 : 0); return 0; });
    }

    public void ScreenSessionChanged(bool locked)
    {
        if (_handle != IntPtr.Zero) dfw_screen_session_changed(_handle, locked ? 1 : 0);
    }

    public void ForgetPeer(string deviceKey)
    {
        if (_handle == IntPtr.Zero) return;
        InvokeWithUtf8(deviceKey ?? "", ptr => { dfw_forget_peer(_handle, ptr); return 0; });
    }

    public void ForgetAllPeers()
    {
        if (_handle != IntPtr.Zero) dfw_forget_all_peers(_handle);
    }

    public void WaitForPeerConnection(string deviceKey)
    {
        if (_handle == IntPtr.Zero) return;
        InvokeWithUtf8(deviceKey ?? "", ptr => { dfw_wait_for_peer_connection(_handle, ptr); return 0; });
    }

    // Use fixed codes or enum names only, never UI text, paths or exception messages.
    internal void LogEvent(string category, string eventName, bool failed = false)
    {
        if (_handle != IntPtr.Zero) dfw_log_event(_handle, category, eventName, failed ? 1 : 0);
    }

    [DllImport(DllName, CallingConvention = CallingConvention.Cdecl)]
    private static extern void dfw_log_event(IntPtr handle, [MarshalAs(UnmanagedType.LPUTF8Str)] string category,
        [MarshalAs(UnmanagedType.LPUTF8Str)] string eventName, int failed);

    public void SetClipboardSync(bool enabled)
    {
        if (_handle != IntPtr.Zero) dfw_set_clipboard_sync(_handle, enabled ? 1 : 0);
    }

    public void SetInputAllowed(bool enabled)
    {
        if (_handle != IntPtr.Zero) dfw_set_input_allowed(_handle, enabled ? 1 : 0);
    }

    public void ToggleControlMac()
    {
        if (_handle != IntPtr.Zero) dfw_toggle_control_mac(_handle);
    }

    public void SetLocalInputSharing(bool keyboard, bool enabled)
    {
        if (_handle != IntPtr.Zero) dfw_set_local_input_sharing(_handle, keyboard ? 1 : 0, enabled ? 1 : 0);
    }

    public void SetGroupPauseEnabled(bool enabled)
    {
        if (_handle != IntPtr.Zero) dfw_set_group_pause_enabled(_handle, enabled ? 1 : 0);
    }

    public void ResumeInputLocally()
    {
        if (_handle != IntPtr.Zero) dfw_resume_input_locally(_handle);
    }

    public void SetFreeHandoff(bool enabled)
    {
        if (_handle != IntPtr.Zero) dfw_set_free_handoff(_handle, enabled ? 1 : 0);
    }

    public void EnableLocalController()
    {
        if (_handle != IntPtr.Zero) dfw_enable_local_controller(_handle);
    }

    public void StopLocalController()
    {
        if (_handle != IntPtr.Zero) dfw_stop_local_controller(_handle);
    }

    public void CloseIncomingControl()
    {
        if (_handle != IntPtr.Zero) dfw_close_incoming_control(_handle);
    }

    public void ResumeIncomingControl()
    {
        if (_handle != IntPtr.Zero) dfw_resume_incoming_control(_handle);
    }

    public enum PointerOption { Resistance, Corners, Gain, PollLimit, Shortcuts, SwapModifiers, Locked, Action, RestoreLayout, FullScreenGuard }

    [DllImport(DllName, CallingConvention = CallingConvention.Cdecl)]
    private static extern void dfw_set_pointer_option(IntPtr handle, int option, int value);

    public void SetPointerOption(PointerOption option, int value)
    {
        if (_handle != IntPtr.Zero) dfw_set_pointer_option(_handle, (int)option, value);
    }

    public void SetScreenCrossing(bool enabled)
    {
        if (_handle != IntPtr.Zero) dfw_set_screen_crossing(_handle, enabled ? 1 : 0);
    }

    public void ReturnToLocal()
    {
        if (_handle != IntPtr.Zero) dfw_return_to_local(_handle);
    }

    public void SetPeerInLayout(bool included)
    {
        if (_handle != IntPtr.Zero) dfw_set_peer_in_layout(_handle, included ? 1 : 0);
    }

    public SnapPreviewResult PreviewMovePeer(double dx, double dy, double snapDistance = -1.0)
    {
        if (_handle == IntPtr.Zero) return new SnapPreviewResult { Dx = dx, Dy = dy };
        var json = TakeString(dfw_preview_move_peer_json(_handle, dx, dy, snapDistance));
        if (string.IsNullOrWhiteSpace(json)) return new SnapPreviewResult { Dx = dx, Dy = dy };
        try
        {
            return JsonSerializer.Deserialize<SnapPreviewResult>(json, JsonOpts)
                ?? new SnapPreviewResult { Dx = dx, Dy = dy };
        }
        catch
        {
            return new SnapPreviewResult { Dx = dx, Dy = dy };
        }
    }

    public void MovePeerLayout(double dx, double dy)
    {
        if (_handle != IntPtr.Zero) dfw_move_peer_layout(_handle, dx, dy);
    }

    public ScreenLayoutInfo? PreviewScaleLayout(bool local, double scale, int corner)
    {
        if (_handle == IntPtr.Zero) return null;
        var json = TakeString(dfw_preview_scale_layout(_handle, local ? 1 : 0, scale, corner));
        if (string.IsNullOrWhiteSpace(json)) return null;
        try
        {
            var result = JsonSerializer.Deserialize<ScreenLayoutInfo>(json, JsonOpts);
            return result is { Displays.Count: > 0, Seams.Count: > 0 } ? result : null;
        }
        catch (JsonException) { return null; }
    }

    public void ScaleLayout(bool local, double scale, int corner, long revision)
    {
        if (_handle != IntPtr.Zero && revision >= 0)
            dfw_scale_layout(_handle, local ? 1 : 0, scale, corner, (ulong)revision);
    }

    internal enum ProjectionKind { End = 0, Scale = 1, Move = 2, Linger = 3 }

    internal void ProjectLayout(ProjectionKind kind, bool local, double x, double y, int corner, long revision)
    {
        if (_handle != IntPtr.Zero && revision >= 0)
            dfw_project_layout(_handle, (int)kind, local ? 1 : 0, x, y, corner, (ulong)revision);
    }

    internal ulong ProjectionRevision => _handle == IntPtr.Zero ? 0 : dfw_layout_projection_revision(_handle);

    internal LayoutProjection? ReadProjection()
    {
        if (_handle == IntPtr.Zero) return null;
        var json = TakeString(dfw_layout_projection_json(_handle));
        if (string.IsNullOrWhiteSpace(json)) return null;
        try { return JsonSerializer.Deserialize<LayoutProjection>(json, JsonOpts); }
        catch (JsonException) { return null; }
    }

    public void RequestWallpapers()
    {
        if (_handle != IntPtr.Zero) dfw_request_wallpapers(_handle);
    }

    public bool OpenRemoteDesktop(IntPtr ownerHwnd)
    {
        if (_handle == IntPtr.Zero) return false;
        return dfw_open_remote_desktop(_handle, ownerHwnd) != 0;
    }

    public bool RequestRemoteCatalog(string peer) =>
        _handle != IntPtr.Zero && dfw_request_remote_catalog(_handle, peer) != 0;

    public void CancelRemoteCatalog()
    {
        if (_handle != IntPtr.Zero) dfw_cancel_remote_catalog(_handle);
    }

    public RemoteCatalog? TakeRemoteCatalog(string peer)
    {
        if (_handle == IntPtr.Zero) return null;
        var json = TakeString(dfw_take_remote_catalog(_handle, peer));
        if (json.Length == 0) return null;
        try { return JsonSerializer.Deserialize<RemoteCatalog>(json, JsonOpts); }
        catch (JsonException) { return new RemoteCatalog { Error = "远端目录数据无效，请刷新重试。" }; }
    }

    public bool OpenRemoteTarget(IntPtr ownerHwnd, string peer, RemoteTargetKind kind,
                                 uint display = 0, RemoteApplication? app = null)
    {
        var opened = _handle != IntPtr.Zero && dfw_open_remote_target(_handle, ownerHwnd, peer, kind, display,
            app?.Id ?? "", app?.BundleIdentifier ?? "", app?.Name ?? "") != 0;
        LogEvent("remote", opened ? $"window-open-{kind}" : $"window-failed-{kind}", !opened);
        return opened;
    }

    public void CloseRemoteDesktop()
    {
        if (_handle != IntPtr.Zero) dfw_close_remote_desktop(_handle);
    }

    public bool PumpRemoteDesktop()
    {
        if (_handle == IntPtr.Zero) return false;
        return dfw_pump_remote_desktop(_handle) != 0;
    }

    public void SetNewPairingPaused(bool paused) { if (_handle != IntPtr.Zero) dfw_set_new_pairing_paused(_handle, paused ? 1 : 0); }
    [DllImport(DllName, CallingConvention = CallingConvention.Cdecl)] private static extern void dfw_set_new_pairing_paused(IntPtr handle, int paused);
    public void SetFileShelfEnabled(bool enabled) { if (_handle != IntPtr.Zero) dfw_set_file_shelf_enabled(_handle, enabled ? 1 : 0); }
    [DllImport(DllName, CallingConvention = CallingConvention.Cdecl)] private static extern void dfw_set_file_shelf_enabled(IntPtr handle, int enabled);

    internal void ShelfReveal() { if (_handle != IntPtr.Zero) dfw_shelf_reveal(_handle); }
    internal void ShelfReveal(double anchorX, double anchorY) { if (_handle != IntPtr.Zero) dfw_shelf_reveal_at(_handle, anchorX, anchorY); }
    internal void ShelfHide() { if (_handle != IntPtr.Zero) dfw_shelf_hide(_handle); }
    internal void ShelfAdd(string[] paths) { if (_handle != IntPtr.Zero) dfw_shelf_add(_handle, JsonSerializer.Serialize(paths)); }
    internal void ShelfRemove(string[] ids) { if (_handle != IntPtr.Zero) dfw_shelf_remove(_handle, JsonSerializer.Serialize(ids)); }
    internal void ShelfSend(string peer, string[] ids) { if (_handle != IntPtr.Zero) dfw_shelf_send(_handle, peer, JsonSerializer.Serialize(ids)); }

    [DllImport(DllName, CallingConvention = CallingConvention.Cdecl)] private static extern void dfw_shelf_reveal(IntPtr handle);
    [DllImport(DllName, CallingConvention = CallingConvention.Cdecl)] private static extern void dfw_shelf_reveal_at(IntPtr handle, double anchorX, double anchorY);
    [DllImport(DllName, CallingConvention = CallingConvention.Cdecl)] private static extern void dfw_shelf_hide(IntPtr handle);
    [DllImport(DllName, CallingConvention = CallingConvention.Cdecl)] private static extern void dfw_shelf_add(IntPtr handle, [MarshalAs(UnmanagedType.LPUTF8Str)] string paths);
    [DllImport(DllName, CallingConvention = CallingConvention.Cdecl)] private static extern void dfw_shelf_remove(IntPtr handle, [MarshalAs(UnmanagedType.LPUTF8Str)] string ids);
    [DllImport(DllName, CallingConvention = CallingConvention.Cdecl)] private static extern void dfw_shelf_send(IntPtr handle, [MarshalAs(UnmanagedType.LPUTF8Str)] string peer, [MarshalAs(UnmanagedType.LPUTF8Str)] string ids);

    [DllImport(DllName, CallingConvention = CallingConvention.Cdecl)]
    private static extern void dfw_send_files_to(IntPtr handle, [MarshalAs(UnmanagedType.LPUTF8Str)] string paths,
        [MarshalAs(UnmanagedType.LPUTF8Str)] string peer);
    [DllImport(DllName, CallingConvention = CallingConvention.Cdecl)]
    private static extern void dfw_send_explorer_files(IntPtr handle, [MarshalAs(UnmanagedType.LPUTF8Str)] string paths,
        [MarshalAs(UnmanagedType.LPUTF8Str)] string peer);
    [DllImport(DllName, CallingConvention = CallingConvention.Cdecl)]
    private static extern IntPtr dfw_take_download_reveal(IntPtr handle);
    [DllImport(DllName, CallingConvention = CallingConvention.Cdecl)]
    private static extern void dfw_set_clipboard_files_enabled(IntPtr handle, [MarshalAs(UnmanagedType.LPUTF8Str)] string peer, int enabled);

    [DllImport(DllName, CallingConvention = CallingConvention.Cdecl)]
    private static extern void dfw_resend_transfer(IntPtr handle, [MarshalAs(UnmanagedType.LPUTF8Str)] string record,
        [MarshalAs(UnmanagedType.LPUTF8Str)] string peer);

    [DllImport(DllName, CallingConvention = CallingConvention.Cdecl)]
    private static extern void dfw_remove_transfer_record(IntPtr handle, [MarshalAs(UnmanagedType.LPUTF8Str)] string record);

    public void ResendTransfer(string record, string peer)
    {
        if (_handle != IntPtr.Zero) dfw_resend_transfer(_handle, record, peer);
    }

    public void RemoveTransferRecord(string record)
    {
        if (_handle != IntPtr.Zero) dfw_remove_transfer_record(_handle, record);
    }

    public void CancelTransfer(string offerId)
    {
        if (_handle != IntPtr.Zero && Guid.TryParse(offerId, out var id) && id != Guid.Empty)
            dfw_cancel_transfer(_handle, offerId);
    }

    [DllImport(DllName, CallingConvention = CallingConvention.Cdecl)]
    private static extern void dfw_cancel_transfer(IntPtr handle, [MarshalAs(UnmanagedType.LPUTF8Str)] string offerId);

    public void SendFiles(string[] paths, string expectedPeerKey)
    {
        if (_handle != IntPtr.Zero && paths.Length > 0 && !string.IsNullOrEmpty(expectedPeerKey))
            dfw_send_files_to(_handle, JsonSerializer.Serialize(paths), expectedPeerKey);
    }

    internal void SendExplorerFiles(string[] paths, string peer)
    {
        if (_handle != IntPtr.Zero && paths.Length > 0 && !string.IsNullOrEmpty(peer))
            dfw_send_explorer_files(_handle, JsonSerializer.Serialize(paths), peer);
    }

    internal string[]? TakeDownloadReveal()
    {
        if (_handle == IntPtr.Zero) return null;
        var json = TakeString(dfw_take_download_reveal(_handle));
        if (json.Length == 0) return null;
        try { return JsonSerializer.Deserialize<string[]>(json); }
        catch (JsonException) { return null; }
    }

    [DllImport(DllName, CallingConvention = CallingConvention.Cdecl)]
    private static extern void dfw_set_clipboard_direction(IntPtr handle, [MarshalAs(UnmanagedType.LPUTF8Str)] string peer, int sending, int receiving);

    public void SetClipboardDirection(string peer, bool sending, bool receiving)
    {
        if (_handle != IntPtr.Zero && !string.IsNullOrEmpty(peer))
            dfw_set_clipboard_direction(_handle, peer, sending ? 1 : 0, receiving ? 1 : 0);
    }

    public void SetClipboardFilesEnabled(string peer, bool enabled)
    {
        if (_handle != IntPtr.Zero) dfw_set_clipboard_files_enabled(_handle, peer, enabled ? 1 : 0);
    }

    public void SendFile(string sourcePath)
    {
        if (_handle == IntPtr.Zero || string.IsNullOrWhiteSpace(sourcePath)) return;
        InvokeWithUtf8(sourcePath, ptr => { dfw_send_file(_handle, ptr); return 0; });
    }

    public void AcceptFileToDownloads(string offerId)
    {
        if (_handle == IntPtr.Zero || string.IsNullOrEmpty(offerId)) return;
        dfw_respond_to_file_offer(_handle, offerId, 1);
    }

    public void DeclineFile(string offerId)
    {
        if (_handle == IntPtr.Zero || string.IsNullOrEmpty(offerId)) return;
        dfw_respond_to_file_offer(_handle, offerId, 0);
    }

    public void CopyHistoryItem(string itemId)
    {
        if (_handle == IntPtr.Zero || string.IsNullOrEmpty(itemId)) return;
        InvokeWithUtf8(itemId, ptr => { dfw_copy_history_item(_handle, ptr); return 0; });
    }

    public Task<uint> CopyHistoryItemWithResult(string itemId)
    {
        if (_handle == IntPtr.Zero || string.IsNullOrEmpty(itemId)) return Task.FromResult(0u);
        var completion = new TaskCompletionSource<uint>(TaskCreationOptions.RunContinuationsAsynchronously);
        if (Interlocked.CompareExchange(ref _clipboardCopy, completion, null) is not null) return Task.FromResult(0u);
        InvokeWithUtf8(itemId, ptr => { dfw_copy_history_item_with_result(_handle, ptr, _clipboardCopyCallback); return 0; });
        return completion.Task;
    }

    public void MarkHistoryItemUsed(string itemId)
    {
        InvokeWithUtf8(itemId, ptr => { dfw_mark_history_item_used(_handle, ptr); return 0; });
    }

    public void ToggleFavorite(string itemId)
    {
        if (_handle == IntPtr.Zero || string.IsNullOrEmpty(itemId)) return;
        InvokeWithUtf8(itemId, ptr => { dfw_toggle_favorite(_handle, ptr); return 0; });
    }

    public void DeleteHistoryItem(string itemId)
    {
        if (_handle == IntPtr.Zero || string.IsNullOrEmpty(itemId)) return;
        InvokeWithUtf8(itemId, ptr => { dfw_delete_history_item(_handle, ptr); return 0; });
    }

    public void DeleteHistoryItems(IEnumerable<string> itemIds, bool includeProtected)
    {
        if (_handle == IntPtr.Zero || itemIds is null) return;
        var list = new List<string>();
        foreach (var id in itemIds)
        {
            if (!string.IsNullOrWhiteSpace(id)) list.Add(id);
        }
        if (list.Count == 0) return;
        var json = JsonSerializer.Serialize(list);
        InvokeWithUtf8(json, ptr => { dfw_delete_history_items(_handle, ptr, includeProtected ? 1 : 0); return 0; });
    }

    public Task<(int Count, ulong Revision, ulong ClipboardSerial)> RequestHistoryCleanupAsync(
        ulong cutoffMs, bool execute = false, ulong revision = 0, ulong clipboardSerial = 0)
    {
        if (_handle == IntPtr.Zero) return Task.FromResult((-1, 0UL, 0UL));
        var completion = new TaskCompletionSource<(int, ulong, ulong)>(
            TaskCreationOptions.RunContinuationsAsynchronously);
        if (Interlocked.CompareExchange(ref _historyCleanup, completion, null) is not null)
            return Task.FromResult((-1, 0UL, 0UL));
        try
        {
            dfw_request_history_cleanup(
                _handle, cutoffMs, execute ? 1 : 0, revision, clipboardSerial, _historyCleanupCallback);
        }
        catch (EntryPointNotFoundException)
        {
            _historyCleanupCallback(-1, 0, 0);
        }
        return completion.Task;
    }

    public void CreateList(string name)
    {
        if (_handle == IntPtr.Zero || string.IsNullOrWhiteSpace(name)) return;
        InvokeWithUtf8(name, ptr => { dfw_create_list(_handle, ptr); return 0; });
    }

    public void CreateListWithItem(string name, string itemId)
    {
        if (_handle == IntPtr.Zero || string.IsNullOrWhiteSpace(name)) return;
        InvokeWithUtf8(name, pName =>
            InvokeWithUtf8(itemId ?? "", pItem => { dfw_create_list_with_item(_handle, pName, pItem); return 0; }));
    }

    public void RenameList(string listId, string name)
    {
        if (_handle == IntPtr.Zero || string.IsNullOrEmpty(listId) || string.IsNullOrWhiteSpace(name)) return;
        InvokeWithUtf8(listId, pId =>
            InvokeWithUtf8(name, pName => { dfw_rename_list(_handle, pId, pName); return 0; }));
    }

    public void DeleteList(string listId)
    {
        if (_handle == IntPtr.Zero || string.IsNullOrEmpty(listId)) return;
        InvokeWithUtf8(listId, ptr => { dfw_delete_list(_handle, ptr); return 0; });
    }

    public void ToggleItemList(string itemId, string listId)
    {
        if (_handle == IntPtr.Zero || string.IsNullOrEmpty(itemId) || string.IsNullOrEmpty(listId)) return;
        InvokeWithUtf8(itemId, p1 =>
            InvokeWithUtf8(listId, p2 => { dfw_toggle_item_list(_handle, p1, p2); return 0; }));
    }

    public void Dispose()
    {
        if (_disposed) return;
        _disposed = true;
        if (_handle != IntPtr.Zero)
        {
            dfw_destroy(_handle);
            _handle = IntPtr.Zero;
            Interlocked.Exchange(ref _clipboardCopy, null)?.TrySetResult(0);
            Interlocked.Exchange(ref _historyCleanup, null)?.TrySetResult((-1, 0, 0));
        }
    }

    private static string TakeString(IntPtr ptr)
    {
        if (ptr == IntPtr.Zero) return "";
        try
        {
            return Marshal.PtrToStringUTF8(ptr) ?? "";
        }
        finally
        {
            dfw_free_string(ptr);
        }
    }

    private static T InvokeWithUtf8<T>(string? text, Func<IntPtr, T> call)
    {
        if (text is null) return call(IntPtr.Zero);
        var bytes = Encoding.UTF8.GetBytes(text);
        var buf = Marshal.AllocHGlobal(bytes.Length + 1);
        try
        {
            Marshal.Copy(bytes, 0, buf, bytes.Length);
            Marshal.WriteByte(buf, bytes.Length, 0);
            return call(buf);
        }
        finally
        {
            Marshal.FreeHGlobal(buf);
        }
    }

    [DllImport(DllName, CallingConvention = CallingConvention.Cdecl)]
    private static extern IntPtr dfw_create(IntPtr dataDirUtf8);

    [DllImport(DllName, CallingConvention = CallingConvention.Cdecl)]
    private static extern void dfw_destroy(IntPtr handle);

    [DllImport(DllName, CallingConvention = CallingConvention.Cdecl)]
    private static extern ulong dfw_get_state_revision(IntPtr handle);

    [DllImport(DllName, CallingConvention = CallingConvention.Cdecl)]
    private static extern IntPtr dfw_get_state_json(IntPtr handle);

    [DllImport(DllName, CallingConvention = CallingConvention.Cdecl)]
    private static extern IntPtr dfw_get_history_json(IntPtr handle);

    [DllImport(DllName, CallingConvention = CallingConvention.Cdecl)]
    private static extern IntPtr dfw_get_history_text(IntPtr handle, IntPtr itemId);

    [DllImport(DllName, CallingConvention = CallingConvention.Cdecl)]
    private static extern void dfw_free_string(IntPtr str);

    [DllImport(DllName, CallingConvention = CallingConvention.Cdecl)]
    private static extern void dfw_pair(IntPtr handle, IntPtr hostUtf8, ushort port);

    [DllImport(DllName, CallingConvention = CallingConvention.Cdecl)]
    private static extern void dfw_connect(IntPtr handle, IntPtr hostUtf8, ushort mainPort);

    [DllImport(DllName, CallingConvention = CallingConvention.Cdecl)]
    private static extern void dfw_disconnect(IntPtr handle);

    [DllImport(DllName, CallingConvention = CallingConvention.Cdecl)]
    private static extern void dfw_forget_pairing(IntPtr handle);

    [DllImport(DllName, CallingConvention = CallingConvention.Cdecl)]
    private static extern void dfw_refresh_discovery(IntPtr handle);

    [DllImport(DllName, CallingConvention = CallingConvention.Cdecl)]
    private static extern void dfw_pair_discovered(IntPtr handle, IntPtr deviceKeyUtf8);

    [DllImport(DllName, CallingConvention = CallingConvention.Cdecl)]
    private static extern void dfw_start_pairing_window(IntPtr handle);

    [DllImport(DllName, CallingConvention = CallingConvention.Cdecl)]
    private static extern void dfw_stop_pairing_window(IntPtr handle);

    [DllImport(DllName, CallingConvention = CallingConvention.Cdecl)]
    private static extern void dfw_approve_pairing(IntPtr handle, IntPtr contextHex);

    [DllImport(DllName, CallingConvention = CallingConvention.Cdecl)]
    private static extern void dfw_reject_pairing(IntPtr handle, IntPtr contextHex);

    [DllImport(DllName, CallingConvention = CallingConvention.Cdecl)]
    private static extern void dfw_wait_for_connection(IntPtr handle);

    [DllImport(DllName, CallingConvention = CallingConvention.Cdecl)]
    private static extern void dfw_select_peer(IntPtr handle, IntPtr deviceKeyUtf8);

    [DllImport(DllName, CallingConvention = CallingConvention.Cdecl)]
    private static extern void dfw_connect_peer(IntPtr handle, IntPtr deviceKeyUtf8, IntPtr hostUtf8, ushort mainPort);

    [DllImport(DllName, CallingConvention = CallingConvention.Cdecl)]
    private static extern void dfw_disconnect_peer(IntPtr handle, IntPtr deviceKeyUtf8);

    [DllImport(DllName, CallingConvention = CallingConvention.Cdecl)]
    private static extern void dfw_set_share_trend(IntPtr handle, IntPtr key, int enabled);

    [DllImport(DllName, CallingConvention = CallingConvention.Cdecl)]
    private static extern void dfw_set_playback_volume(IntPtr handle, IntPtr key, int volume);

    [DllImport(DllName, CallingConvention = CallingConvention.Cdecl)]
    private static extern void dfw_set_system_audio(IntPtr handle, IntPtr key, int mode);

    [DllImport(DllName, CallingConvention = CallingConvention.Cdecl)]
    private static extern void dfw_set_screen_link(IntPtr handle, IntPtr key, int enabled);

    [DllImport(DllName, CallingConvention = CallingConvention.Cdecl)]
    private static extern void dfw_request_screen_action(IntPtr handle, IntPtr key, int requestLock);

    [DllImport(DllName, CallingConvention = CallingConvention.Cdecl)]
    private static extern void dfw_screen_session_changed(IntPtr handle, int locked);

    [DllImport(DllName, CallingConvention = CallingConvention.Cdecl)]
    private static extern void dfw_forget_peer(IntPtr handle, IntPtr deviceKeyUtf8);

    [DllImport(DllName, CallingConvention = CallingConvention.Cdecl)]
    private static extern void dfw_forget_all_peers(IntPtr handle);

    [DllImport(DllName, CallingConvention = CallingConvention.Cdecl)]
    private static extern void dfw_wait_for_peer_connection(IntPtr handle, IntPtr deviceKeyUtf8);

    [DllImport(DllName, CallingConvention = CallingConvention.Cdecl)]
    private static extern void dfw_set_clipboard_sync(IntPtr handle, int enabled);

    [DllImport(DllName, CallingConvention = CallingConvention.Cdecl)]
    private static extern void dfw_set_input_allowed(IntPtr handle, int enabled);

    [DllImport(DllName, CallingConvention = CallingConvention.Cdecl)]
    private static extern void dfw_toggle_control_mac(IntPtr handle);

    [DllImport(DllName, CallingConvention = CallingConvention.Cdecl)]
    private static extern void dfw_set_local_input_sharing(IntPtr handle, int keyboard, int enabled);

    [DllImport(DllName, CallingConvention = CallingConvention.Cdecl)]
    private static extern void dfw_set_group_pause_enabled(IntPtr handle, int enabled);

    [DllImport(DllName, CallingConvention = CallingConvention.Cdecl)]
    private static extern void dfw_resume_input_locally(IntPtr handle);

    [DllImport(DllName, CallingConvention = CallingConvention.Cdecl)]
    private static extern void dfw_set_free_handoff(IntPtr handle, int enabled);

    [DllImport(DllName, CallingConvention = CallingConvention.Cdecl)]
    private static extern void dfw_enable_local_controller(IntPtr handle);

    [DllImport(DllName, CallingConvention = CallingConvention.Cdecl)]
    private static extern void dfw_stop_local_controller(IntPtr handle);

    [DllImport(DllName, CallingConvention = CallingConvention.Cdecl)]
    private static extern void dfw_close_incoming_control(IntPtr handle);

    [DllImport(DllName, CallingConvention = CallingConvention.Cdecl)]
    private static extern void dfw_resume_incoming_control(IntPtr handle);

    [DllImport(DllName, CallingConvention = CallingConvention.Cdecl)]
    private static extern void dfw_set_screen_crossing(IntPtr handle, int enabled);

    [DllImport(DllName, CallingConvention = CallingConvention.Cdecl)]
    private static extern void dfw_return_to_local(IntPtr handle);

    [DllImport(DllName, CallingConvention = CallingConvention.Cdecl)]
    private static extern void dfw_set_peer_in_layout(IntPtr handle, int included);

    [DllImport(DllName, CallingConvention = CallingConvention.Cdecl)]
    private static extern IntPtr dfw_preview_move_peer_json(IntPtr handle, double dx, double dy, double snapDistance);

    [DllImport(DllName, CallingConvention = CallingConvention.Cdecl)]
    private static extern void dfw_move_peer_layout(IntPtr handle, double dx, double dy);

    [DllImport(DllName, CallingConvention = CallingConvention.Cdecl)]
    private static extern IntPtr dfw_preview_scale_layout(IntPtr handle, int local, double scale, int corner);

    [DllImport(DllName, CallingConvention = CallingConvention.Cdecl)]
    private static extern void dfw_scale_layout(IntPtr handle, int local, double scale, int corner, ulong revision);

    [DllImport(DllName, CallingConvention = CallingConvention.Cdecl)]
    private static extern void dfw_project_layout(IntPtr handle, int kind, int local, double x, double y, int corner, ulong revision);

    [DllImport(DllName, CallingConvention = CallingConvention.Cdecl)]
    private static extern ulong dfw_layout_projection_revision(IntPtr handle);

    [DllImport(DllName, CallingConvention = CallingConvention.Cdecl)]
    private static extern IntPtr dfw_layout_projection_json(IntPtr handle);

    [DllImport(DllName, CallingConvention = CallingConvention.Cdecl)]
    private static extern void dfw_request_wallpapers(IntPtr handle);

    [DllImport(DllName, CallingConvention = CallingConvention.Cdecl)]
    private static extern int dfw_open_remote_desktop(IntPtr handle, IntPtr ownerHwnd);

    [DllImport(DllName, CallingConvention = CallingConvention.Cdecl)]
    private static extern int dfw_request_remote_catalog(IntPtr handle, [MarshalAs(UnmanagedType.LPUTF8Str)] string peer);

    [DllImport(DllName, CallingConvention = CallingConvention.Cdecl)]
    private static extern IntPtr dfw_take_remote_catalog(IntPtr handle, [MarshalAs(UnmanagedType.LPUTF8Str)] string peer);

    [DllImport(DllName, CallingConvention = CallingConvention.Cdecl)]
    private static extern void dfw_cancel_remote_catalog(IntPtr handle);

    [DllImport(DllName, CallingConvention = CallingConvention.Cdecl)]
    private static extern int dfw_open_remote_target(IntPtr handle, IntPtr ownerHwnd,
        [MarshalAs(UnmanagedType.LPUTF8Str)] string peer, RemoteTargetKind kind, uint display,
        [MarshalAs(UnmanagedType.LPUTF8Str)] string appId, [MarshalAs(UnmanagedType.LPUTF8Str)] string bundle,
        [MarshalAs(UnmanagedType.LPUTF8Str)] string name);

    [DllImport(DllName, CallingConvention = CallingConvention.Cdecl)]
    private static extern void dfw_close_remote_desktop(IntPtr handle);

    [DllImport(DllName, CallingConvention = CallingConvention.Cdecl)]
    private static extern int dfw_pump_remote_desktop(IntPtr handle);

    [DllImport(DllName, CallingConvention = CallingConvention.Cdecl)]
    private static extern void dfw_send_file(IntPtr handle, IntPtr sourcePathUtf8);

    [DllImport(DllName, CallingConvention = CallingConvention.Cdecl)]
    private static extern void dfw_respond_to_file_offer(IntPtr handle, [MarshalAs(UnmanagedType.LPUTF8Str)] string offerId, int accept);

    [DllImport(DllName, CallingConvention = CallingConvention.Cdecl)]
    private static extern void dfw_copy_history_item(IntPtr handle, IntPtr itemId);

    [UnmanagedFunctionPointer(CallingConvention.Cdecl)]
    private delegate void ClipboardCopyResult(uint serial);

    [DllImport(DllName, CallingConvention = CallingConvention.Cdecl)]
    private static extern void dfw_copy_history_item_with_result(IntPtr handle, IntPtr itemId, ClipboardCopyResult completion);

    [DllImport(DllName, CallingConvention = CallingConvention.Cdecl)]
    private static extern void dfw_mark_history_item_used(IntPtr handle, IntPtr itemId);

    [DllImport(DllName, CallingConvention = CallingConvention.Cdecl)]
    private static extern void dfw_toggle_favorite(IntPtr handle, IntPtr itemId);

    [DllImport(DllName, CallingConvention = CallingConvention.Cdecl)]
    private static extern void dfw_delete_history_item(IntPtr handle, IntPtr itemId);

    [DllImport(DllName, CallingConvention = CallingConvention.Cdecl)]
    private static extern void dfw_delete_history_items(IntPtr handle, IntPtr itemIdsJsonUtf8, int includeProtected);

    [UnmanagedFunctionPointer(CallingConvention.Cdecl)]
    private delegate void HistoryCleanupResult(int count, ulong revision, ulong clipboardSerial);

    [DllImport(DllName, CallingConvention = CallingConvention.Cdecl)]
    private static extern void dfw_request_history_cleanup(
        IntPtr handle, ulong cutoffMs, int execute, ulong revision, ulong clipboardSerial,
        HistoryCleanupResult completion);

    [DllImport(DllName, CallingConvention = CallingConvention.Cdecl)]
    private static extern void dfw_create_list(IntPtr handle, IntPtr nameUtf8);

    [DllImport(DllName, CallingConvention = CallingConvention.Cdecl)]
    private static extern void dfw_create_list_with_item(IntPtr handle, IntPtr nameUtf8, IntPtr itemId);

    [DllImport(DllName, CallingConvention = CallingConvention.Cdecl)]
    private static extern void dfw_rename_list(IntPtr handle, IntPtr listId, IntPtr nameUtf8);

    [DllImport(DllName, CallingConvention = CallingConvention.Cdecl)]
    private static extern void dfw_delete_list(IntPtr handle, IntPtr listId);

    [DllImport(DllName, CallingConvention = CallingConvention.Cdecl)]
    private static extern void dfw_toggle_item_list(IntPtr handle, IntPtr itemId, IntPtr listId);
}
