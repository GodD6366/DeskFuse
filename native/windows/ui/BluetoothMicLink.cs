using System;
using System.IO;
using System.Linq;
using System.Net;
using System.Net.Sockets;
using System.Threading;
using System.Threading.Tasks;
using Windows.Devices.Bluetooth;
using Windows.Devices.Bluetooth.Rfcomm;
using Windows.Devices.Enumeration;
using Windows.Networking.Sockets;

namespace DeskFuse.Windows;

internal enum MicRoute { Automatic, Bluetooth, Lan }

internal sealed record MicSettings(bool Provider, MicRoute Route, string Peer, string Host,
    string CableInput, string CableOutput);

// Audio uses its own authenticated stream, including when the main LAN connection is offline.
internal sealed class BluetoothMicLink(MicSettings settings, string directory, Action<string> status)
{
    private const int Port = 49873;
    private static readonly Guid Service = new("7a6c85e3-6011-4a74-bde1-d6665ef78f93");
    private int _connected;
    private int _nextDevice;

    public async Task RunAsync(CancellationToken token)
    {
        try
        {
            if (settings.Provider && settings.Route == MicRoute.Automatic)
                await Task.WhenAll(RetryAsync(MicRoute.Lan, token), RetryAsync(MicRoute.Bluetooth, token));
            else
                await RetryAsync(settings.Route, token);
        }
        catch (OperationCanceledException) when (token.IsCancellationRequested) { }
    }

    private async Task RetryAsync(MicRoute route, CancellationToken token)
    {
        while (!token.IsCancellationRequested)
        {
            try
            {
                if (route == MicRoute.Automatic && settings.Host.Length > 0)
                {
                    try { await LanAsync(token); }
                    catch when (!token.IsCancellationRequested) { await BluetoothAsync(token); }
                }
                else if (route == MicRoute.Lan) await LanAsync(token);
                else await BluetoothAsync(token);
            }
            catch (Exception error) when (!token.IsCancellationRequested)
            {
                if (Volatile.Read(ref _connected) == 0)
                    status(error is MicEndpointException ? "音频设备不可用，请检查设备和权限 · 将重试" :
                        "连接未就绪，请检查两端配对、传输模式及权限 · 将重试");
            }
            catch when (token.IsCancellationRequested) { return; }
            await Task.Delay(2500, token);
        }
    }

    private async Task LanAsync(CancellationToken token)
    {
        using var socket = settings.Provider ? await AcceptAsync(token) : new TcpClient();
        if (!settings.Provider)
        {
            using var timeout = CancellationTokenSource.CreateLinkedTokenSource(token);
            timeout.CancelAfter(2000);
            await socket.ConnectAsync(settings.Host, Port, timeout.Token);
        }
        socket.NoDelay = true;
        using var stream = socket.GetStream();
        await SessionAsync(socket, stream, stream, "局域网", token);
    }

    private static async Task<TcpClient> AcceptAsync(CancellationToken token)
    {
        using var listener = new TcpListener(IPAddress.Any, Port);
        listener.Start(1);
        return await listener.AcceptTcpClientAsync(token);
    }

    private async Task BluetoothAsync(CancellationToken token)
    {
        var service = RfcommServiceId.FromUuid(Service);
        using var socket = settings.Provider
            ? await AcceptBluetoothAsync(service, token)
            : await DialBluetoothAsync(service, token);
        using var peer = await BluetoothDevice.FromHostNameAsync(socket.Information.RemoteHostName).AsTask(token);
        if (peer?.DeviceInformation.Pairing.IsPaired != true) throw new IOException();
        using var input = socket.InputStream.AsStreamForRead();
        using var output = socket.OutputStream.AsStreamForWrite();
        await SessionAsync(socket, input, output, "蓝牙", token);
    }

    private static async Task<StreamSocket> AcceptBluetoothAsync(RfcommServiceId id, CancellationToken token)
    {
        using var listener = new StreamSocketListener();
        var accepted = new TaskCompletionSource<StreamSocket>(TaskCreationOptions.RunContinuationsAsynchronously);
        listener.ConnectionReceived += (_, args) =>
        {
            if (!accepted.TrySetResult(args.Socket)) args.Socket.Dispose();
        };
        var provider = await RfcommServiceProvider.CreateAsync(id).AsTask(token);
        await listener.BindServiceNameAsync(id.AsString(), SocketProtectionLevel.BluetoothEncryptionWithAuthentication)
            .AsTask(token);
        provider.StartAdvertising(listener);
        using var registration = token.Register(() => accepted.TrySetCanceled(token));
        try { return await accepted.Task; }
        finally { provider.StopAdvertising(); }
    }

    private async Task<StreamSocket> DialBluetoothAsync(RfcommServiceId id, CancellationToken token)
    {
        var paired = await DeviceInformation.FindAllAsync(BluetoothDevice.GetDeviceSelectorFromPairingState(true))
            .AsTask(token);
        if (paired.Count == 0) throw new IOException();
        for (int i = 0; i < paired.Count; i++)
        {
            token.ThrowIfCancellationRequested();
            var device = paired[_nextDevice++ % paired.Count];
            using var timeout = CancellationTokenSource.CreateLinkedTokenSource(token);
            timeout.CancelAfter(5000);
            var socket = new StreamSocket();
            try
            {
                using var peer = await BluetoothDevice.FromIdAsync(device.Id).AsTask(timeout.Token);
                if (peer is null) throw new IOException();
                var result = await peer.GetRfcommServicesForIdAsync(id, BluetoothCacheMode.Uncached).AsTask(timeout.Token);
                using var service = result.Services.FirstOrDefault() ?? throw new IOException();
                await socket.ConnectAsync(service.ConnectionHostName, service.ConnectionServiceName,
                    SocketProtectionLevel.BluetoothEncryptionWithAuthentication).AsTask(timeout.Token);
                return socket;
            }
            catch { socket.Dispose(); }
        }
        throw new IOException();
    }

    private async Task SessionAsync(IDisposable socket, Stream input, Stream output, string route, CancellationToken token)
    {
        using var lifetime = CancellationTokenSource.CreateLinkedTokenSource(token);
        lifetime.CancelAfter(7000);
        // WinRT stream adapters can leave a read pending after cancellation.
        using var abort = lifetime.Token.Register(socket.Dispose);
        using var wire = await BluetoothMicWire.OpenAsync(input, output, settings.Provider,
            directory, settings.Peer, lifetime.Token);
        if (Interlocked.CompareExchange(ref _connected, 1, 0) != 0) throw new IOException();
        try
        {
            void Report(string text) => status($"{route} · {text}");
            using var audio = new MicAudio(settings, wire, Report);
            Report(settings.Provider ? "等待对方使用" : "等待应用使用");
            var incoming = wire.ReadAsync(lifetime.Token);
            var nextPing = Environment.TickCount64;
            var tick = Task.Delay(100, lifetime.Token);
            while (!lifetime.IsCancellationRequested)
            {
                var ready = await Task.WhenAny(incoming, tick, audio.NextFrame);
                if (ready == incoming)
                {
                    var message = await incoming;
                    lifetime.CancelAfter(7000);
                    await audio.ReceiveAsync(message, lifetime.Token);
                    incoming = wire.ReadAsync(lifetime.Token);
                }
                if (tick.IsCompleted)
                {
                    if (Environment.TickCount64 >= nextPing)
                    {
                        await wire.SendAsync(new byte[] { 0 }, lifetime.Token);
                        nextPing = Environment.TickCount64 + 2000;
                    }
                    await audio.CheckDemandAsync(lifetime.Token);
                    tick = Task.Delay(100, lifetime.Token);
                }
                if (audio.NextFrame.IsCompleted) await audio.SendFrameAsync(lifetime.Token);
            }
            throw new IOException();
        }
        finally
        {
            lifetime.Cancel();
            Interlocked.Exchange(ref _connected, 0);
        }
    }
}
