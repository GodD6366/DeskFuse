using System;
using System.Buffers.Binary;
using System.Collections.Generic;
using System.IO;
using System.Security.Cryptography;
using System.Threading;
using System.Threading.Channels;
using System.Threading.Tasks;
using NAudio.CoreAudioApi;
using NAudio.Wave;

namespace DeskFuse.Windows;

internal sealed class MicEndpointException : IOException { }

internal sealed class MicAudio(MicSettings settings, BluetoothMicWire wire, Action<string> status) : IDisposable
{
    private static readonly Task Idle = Task.Delay(Timeout.Infinite);
    private WaveInEvent? _capture;
    private ChannelReader<short[]>? _frames;
    private BluetoothMicEncoder? _encoder;
    private BluetoothMicDecoder? _decoder;
    private BufferedWaveProvider? _buffer;
    private WasapiOut? _player;
    private MMDevice? _render;
    private long _retryAfter;
    private bool _receiving;
    public Task NextFrame => _ready ?? Idle;
    private Task<bool>? _ready;

    public async Task ReceiveAsync(byte[] message, CancellationToken token)
    {
        token.ThrowIfCancellationRequested();
        switch (message[0])
        {
            case 0 when message.Length == 1:
                return;
            case 1 when settings.Provider && message.Length == 9:
                ulong stream = BinaryPrimitives.ReadUInt64LittleEndian(message.AsSpan(1));
                if (stream == 0) throw new InvalidDataException();
                StopCapture();
                try
                {
                    StartCapture(stream);
                    status("正在共享本机默认录音设备");
                }
                catch
                {
                    await CaptureUnavailableAsync(token);
                }
                break;
            case 2 when settings.Provider && message.Length == 1:
                StopCapture();
                status("等待对方使用");
                break;
            case 3 when !settings.Provider:
                if (_decoder?.Decode(message) is { } pcm && _buffer != null)
                {
                    if (_buffer.BufferedBytes + pcm.Length > _buffer.BufferLength) _buffer.ClearBuffer();
                    _buffer.AddSamples(pcm, 0, pcm.Length);
                    if (!_receiving) status("正在接收声音");
                    _receiving = true;
                }
                break;
            case 4 when !settings.Provider && message.Length == 1:
                StopRender();
                _retryAfter = Environment.TickCount64 + 5000;
                status("对方暂时无法共享 · 将重试");
                break;
            default:
                throw new InvalidDataException();
        }
    }

    private void StartCapture(ulong stream)
    {
        _encoder = new BluetoothMicEncoder(stream);
        var frames = Channel.CreateBounded<short[]>(new BoundedChannelOptions(3)
        {
            FullMode = BoundedChannelFullMode.DropOldest,
            SingleReader = true,
        });
        _frames = frames.Reader;
        _capture = new WaveInEvent
        {
            DeviceNumber = -1, // WAVE_MAPPER follows the default input.
            WaveFormat = new WaveFormat(48000, 16, 1),
            BufferMilliseconds = 20,
            NumberOfBuffers = 3,
        };
        var frame = new short[960];
        int offset = 0;
        _capture.DataAvailable += (_, args) =>
        {
            int position = 0;
            while (position < args.BytesRecorded)
            {
                int length = Math.Min(1920 - offset, args.BytesRecorded - position);
                Buffer.BlockCopy(args.Buffer, position, frame, offset, length);
                offset += length;
                position += length;
                if (offset < 1920) continue;
                frames.Writer.TryWrite(frame);
                frame = new short[960];
                offset = 0;
            }
        };
        _capture.RecordingStopped += (_, _) => frames.Writer.TryComplete();
        _capture.StartRecording();
        _ready = _frames.WaitToReadAsync().AsTask();
    }

    public async Task SendFrameAsync(CancellationToken token)
    {
        if (_frames == null || _encoder == null) return;
        if (_ready == null || !await _ready)
        {
            await CaptureUnavailableAsync(token);
            return;
        }
        if (_frames.TryRead(out var pcm)) await wire.SendAsync(_encoder.Encode(pcm), token);
        _ready = _frames.WaitToReadAsync(token).AsTask();
    }

    private async Task CaptureUnavailableAsync(CancellationToken token)
    {
        StopCapture();
        status("连接保持中，采集已停止。请检查麦克风权限和默认录音设备。");
        await wire.SendAsync(new byte[] { 4 }, token);
    }

    private void StopCapture()
    {
        _ready = null;
        _encoder = null;
        _frames = null;
        _capture?.Dispose();
        _capture = null;
    }

    // Never fall back to regular speakers. Both ends must be selected explicitly.
    private static bool IsCable(MMDevice device) =>
        device.FriendlyName.Contains("CABLE", StringComparison.OrdinalIgnoreCase) ||
        device.FriendlyName.Contains("VoiceMeeter", StringComparison.OrdinalIgnoreCase) ||
        device.FriendlyName.Contains("Virtual Audio", StringComparison.OrdinalIgnoreCase);

    public static Dictionary<string, string> Cables(DataFlow flow)
    {
        using var devices = new MMDeviceEnumerator();
        var result = new Dictionary<string, string>();
        foreach (var device in devices.EnumerateAudioEndPoints(flow, DeviceState.Active))
        {
            using (device)
                if (IsCable(device)) result[device.ID] = device.FriendlyName;
        }
        return result;
    }

    private static bool InUse(MMDevice endpoint)
    {
        if (endpoint.State != DeviceState.Active || !IsCable(endpoint)) throw new MicEndpointException();
        var sessions = endpoint.AudioSessionManager.Sessions;
        for (int index = 0; index < sessions.Count; index++)
        {
            using var session = sessions[index];
            if ((int)session.State == 1) return true; // AudioSessionStateActive
        }
        return false;
    }

    public async Task CheckDemandAsync(CancellationToken token)
    {
        if (settings.Provider || Environment.TickCount64 < _retryAfter) return;
        token.ThrowIfCancellationRequested();
        bool wanted;
        try
        {
            using var devices = new MMDeviceEnumerator();
            using var endpoint = devices.GetDevice(settings.CableOutput);
            wanted = InUse(endpoint);
            if (wanted && _player == null)
            {
                _render = devices.GetDevice(settings.CableInput);
                if (_render.State != DeviceState.Active || !IsCable(_render)) throw new MicEndpointException();
                _buffer = new BufferedWaveProvider(new WaveFormat(48000, 16, 1))
                    { BufferDuration = TimeSpan.FromMilliseconds(120) };
                _player = new WasapiOut(_render, AudioClientShareMode.Shared, true, 40);
                _player.Init(_buffer);
                _player.Play();
            }
            if (wanted && _player?.PlaybackState != PlaybackState.Playing) throw new MicEndpointException();
        }
        catch
        {
            // A disappearing audio endpoint should release the remote microphone,
            // not retire the authenticated transport or force a new pairing.
            bool requested = _decoder != null;
            StopRender();
            if (requested) await wire.SendAsync(new byte[] { 2 }, token);
            _retryAfter = Environment.TickCount64 + 5000;
            status("连接保持中，虚拟声卡不可用。请检查录音和播放端点，5 秒后重试。");
            return;
        }

        if (wanted && _decoder == null)
        {
            byte[] request = RandomNumberGenerator.GetBytes(9);
            request[0] = 1;
            ulong stream = BinaryPrimitives.ReadUInt64LittleEndian(request.AsSpan(1));
            if (stream == 0) throw new InvalidDataException();
            _decoder = new BluetoothMicDecoder(stream);
            await wire.SendAsync(request, token);
            status("正在请求远端麦克风");
        }
        else if (!wanted && _decoder != null)
        {
            StopRender();
            await wire.SendAsync(new byte[] { 2 }, token);
            status("等待应用使用");
        }
    }

    private void StopRender()
    {
        _decoder = null;
        _receiving = false;
        _player?.Dispose();
        _player = null;
        _buffer = null;
        _render?.Dispose();
        _render = null;
    }

    public void Dispose()
    {
        StopCapture();
        StopRender();
    }
}
