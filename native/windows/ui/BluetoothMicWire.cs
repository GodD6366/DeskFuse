using System;
using System.Buffers.Binary;
using System.IO;
using System.Security.Cryptography;
using System.Threading;
using System.Threading.Tasks;
using Concentus.Enums;
using Concentus.Structs;

namespace DeskFuse.Windows;

/// DFBM1 authenticates the selected DeskFuse peer independently of OS pairing.
/// One reader and serialized writes. Any framing, authentication or I/O failure
/// is terminal: the caller closes both streams before starting a fresh handshake.
internal sealed class BluetoothMicWire : IDisposable
{
    private const int PublicKeySize = 91; // P-256 SubjectPublicKeyInfo
    private const int MaxFrame = 2048;
    private const int TagSize = 16;
    private readonly Stream _input;
    private readonly Stream _output;
    private readonly SemaphoreSlim _writer = new(1, 1);
    private readonly AesGcm _sender;
    private readonly AesGcm _receiver;
    private ulong _sent;
    private ulong _received;

    private BluetoothMicWire(Stream input, Stream output, byte[] secret, byte[] transcript, byte local, byte remote)
    {
        _input = input;
        _output = output;
        byte[] salt = SHA256.HashData(transcript);
        _sender = Derive(local);
        _receiver = Derive(remote);

        AesGcm Derive(byte role)
        {
            byte[] key = HKDF.DeriveKey(HashAlgorithmName.SHA256, secret, 32, salt, new byte[] { role });
            try { return new AesGcm(key, TagSize); }
            finally { CryptographicOperations.ZeroMemory(key); }
        }
    }

    public static async Task<BluetoothMicWire> OpenAsync(Stream input, Stream output, bool provider,
        string dataDirectory, string peerKey, CancellationToken token)
    {
        if (string.IsNullOrWhiteSpace(dataDirectory)) throw new InvalidDataException();
        using var identity = ECDsa.Create();
        byte[] pem = await File.ReadAllBytesAsync(Path.Combine(dataDirectory, "identity", "identity.pem"), token);
        try { ImportIdentity(identity, pem); }
        finally { CryptographicOperations.ZeroMemory(pem); }

        using var ephemeral = ECDiffieHellman.Create(ECCurve.NamedCurves.nistP256);
        byte[] hello = [.. identity.ExportSubjectPublicKeyInfo(), .. ephemeral.ExportSubjectPublicKeyInfo()];
        if (hello.Length != 2 * PublicKeySize) throw new CryptographicException();
        await WriteFrameAsync(output, hello, token);
        byte[] other = await ReadFrameAsync(input, token);
        if (other.Length != hello.Length || !CryptographicOperations.FixedTimeEquals(
                SHA256.HashData(other.AsSpan(0, PublicKeySize)), Convert.FromHexString(peerKey)))
            throw new CryptographicException();

        using var signer = ECDsa.Create();
        signer.ImportSubjectPublicKeyInfo(other.AsSpan(0, PublicKeySize), out int signingBytes);
        using var exchange = ECDiffieHellman.Create();
        exchange.ImportSubjectPublicKeyInfo(other.AsSpan(PublicKeySize), out int exchangeBytes);
        if (signingBytes != PublicKeySize || exchangeBytes != PublicKeySize) throw new CryptographicException();

        byte local = provider ? (byte)1 : (byte)2;
        byte remote = provider ? (byte)2 : (byte)1;
        byte[] transcript = [.. System.Text.Encoding.ASCII.GetBytes("DFBM1"),
            .. (provider ? hello : other), .. (provider ? other : hello)];
        byte[] proof = [.. transcript, local];
        const DSASignatureFormat format = DSASignatureFormat.Rfc3279DerSequence;
        await WriteFrameAsync(output, identity.SignData(proof, HashAlgorithmName.SHA256, format), token);
        byte[] signature = await ReadFrameAsync(input, token);
        proof[^1] = remote;
        if (!signer.VerifyData(proof, signature, HashAlgorithmName.SHA256, format)) throw new CryptographicException();

        using var peerPublicKey = exchange.PublicKey;
        byte[] secret = ephemeral.DeriveRawSecretAgreement(peerPublicKey);
        try { return new BluetoothMicWire(input, output, secret, transcript, local, remote); }
        finally { CryptographicOperations.ZeroMemory(secret); }
    }

    private static void ImportIdentity(ECDsa identity, byte[] pem)
    {
        if (pem.Length > 16 * 1024) throw new InvalidDataException();
        Span<char> chars = new char[pem.Length];
        try
        {
            System.Text.Encoding.ASCII.GetChars(pem, chars);
            identity.ImportFromPem(chars);
        }
        finally { chars.Clear(); }
    }

    public async Task SendAsync(byte[] plaintext, CancellationToken token)
    {
        if (plaintext.Length == 0 || plaintext.Length > MaxFrame - TagSize) throw new InvalidDataException();
        await _writer.WaitAsync(token);
        try
        {
            byte[] frame = new byte[plaintext.Length + TagSize];
            _sender.Encrypt(Nonce(ref _sent), plaintext, frame.AsSpan(0, plaintext.Length), frame.AsSpan(plaintext.Length));
            await WriteFrameAsync(_output, frame, token);
        }
        finally { _writer.Release(); }
    }

    public async Task<byte[]> ReadAsync(CancellationToken token)
    {
        byte[] frame = await ReadFrameAsync(_input, token);
        if (frame.Length <= TagSize) throw new InvalidDataException();
        byte[] plaintext = new byte[frame.Length - TagSize];
        _receiver.Decrypt(Nonce(ref _received), frame.AsSpan(0, plaintext.Length), frame.AsSpan(plaintext.Length), plaintext);
        return plaintext;
    }

    private static byte[] Nonce(ref ulong counter)
    {
        byte[] nonce = new byte[12];
        BinaryPrimitives.WriteUInt64BigEndian(nonce.AsSpan(4), counter);
        counter = checked(counter + 1);
        return nonce;
    }

    private static async Task WriteFrameAsync(Stream output, byte[] payload, CancellationToken token)
    {
        byte[] frame = new byte[2 + payload.Length];
        BinaryPrimitives.WriteUInt16LittleEndian(frame, checked((ushort)payload.Length));
        payload.CopyTo(frame, 2);
        await output.WriteAsync(frame, token);
        await output.FlushAsync(token);
    }

    private static async Task<byte[]> ReadFrameAsync(Stream input, CancellationToken token)
    {
        byte[] prefix = new byte[2];
        await input.ReadExactlyAsync(prefix, token);
        int length = BinaryPrimitives.ReadUInt16LittleEndian(prefix);
        if (length is 0 or > MaxFrame) throw new InvalidDataException();
        byte[] frame = new byte[length];
        await input.ReadExactlyAsync(frame, token);
        return frame;
    }

    public void Dispose()
    {
        _sender.Dispose();
        _receiver.Dispose();
        _writer.Dispose();
    }
}

/// A stream starts with a fresh Opus state and a 48 kHz sample clock at zero.
internal sealed class BluetoothMicEncoder(ulong streamId)
{
    private readonly OpusEncoder _encoder = CreateEncoder();
    private uint _sequence;
    private ulong _timestamp;

    private static OpusEncoder CreateEncoder()
    {
        var encoder = OpusEncoder.Create(48000, 1, OpusApplication.OPUS_APPLICATION_VOIP);
        encoder.Bitrate = 32000;
        return encoder;
    }

    public byte[] Encode(short[] samples)
    {
        if (samples.Length != 960) throw new InvalidDataException();
        byte[] message = new byte[1 + 32 + 1275];
        message[0] = 3;
        var packet = message.AsSpan(1);
        "DFA1"u8.CopyTo(packet);
        packet[4] = 1;
        packet[5] = 1;
        BinaryPrimitives.WriteUInt64LittleEndian(packet[8..], streamId);
        BinaryPrimitives.WriteUInt32LittleEndian(packet[16..], _sequence++);
        BinaryPrimitives.WriteUInt64LittleEndian(packet[20..], _timestamp);
        _timestamp += 960;
        int length = _encoder.Encode(samples, 0, 960, message, 33, 1275);
        if (length is <= 0 or > 1275) throw new InvalidDataException();
        BinaryPrimitives.WriteUInt16LittleEndian(packet[28..], (ushort)length);
        return message[..(33 + length)];
    }
}

internal sealed class BluetoothMicDecoder(ulong streamId)
{
    private OpusDecoder _decoder = OpusDecoder.Create(48000, 1);

    public byte[]? Decode(byte[] message)
    {
        if (message.Length is < 33 or > 1401 || message[0] != 3) throw new InvalidDataException();
        var packet = message.AsSpan(1);
        if (!packet[..4].SequenceEqual("DFA1"u8) || packet[4] != 1 || packet[6] > 1 ||
            packet[7] != 0 || packet[30] != 0 || packet[31] != 0 ||
            BinaryPrimitives.ReadUInt64LittleEndian(packet[20..]) > (1UL << 42) ||
            BinaryPrimitives.ReadUInt16LittleEndian(packet[28..]) != packet.Length - 32)
            throw new InvalidDataException();
        if (BinaryPrimitives.ReadUInt64LittleEndian(packet[8..]) != streamId) return null;
        if (packet[5] is 2 or 3 && packet.Length == 32)
        {
            if (packet[5] == 3) _decoder = OpusDecoder.Create(48000, 1);
            return new byte[1920];
        }
        if (packet[5] != 1 || packet.Length == 32 || (packet[32] & 4) != 0) throw new InvalidDataException();
        short[] samples = new short[960];
        if (_decoder.Decode(message, 33, packet.Length - 32, samples, 0, 960, false) != 960)
            throw new InvalidDataException();
        byte[] pcm = new byte[1920];
        Buffer.BlockCopy(samples, 0, pcm, 0, pcm.Length);
        return pcm;
    }
}
