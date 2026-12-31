using System;
using System.Buffers.Binary;
using System.IO;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;
using System.Threading.Tasks;
using Windows.Graphics.Imaging;
using Windows.Storage.Streams;

namespace DeskFuse.Windows;

// Runs only in the invoked helper instance. Snapshot under the clipboard lock,
// then release the owner before converting images or copying any file content.
internal static class ExplorerPaste
{
    private const uint UnicodeText = 13, FileDrop = 15, Dib = 8, DibV5 = 17, Bitmap = 2, Tiff = 6;
    private static readonly (string Extension, string[] Names)[] Images =
    [
        ("jpg", ["JPEG", "JFIF", "image/jpeg"]), ("gif", ["GIF", "image/gif"]),
        ("webp", ["WebP", "image/webp"]), ("heic", ["HEIC", "image/heic"]),
        ("heif", ["HEIF", "image/heif"]), ("png", ["PNG", "image/png"]),
        ("avif", ["AVIF", "image/avif"]), ("bmp", ["BMP", "image/bmp"]),
        ("jp2", ["image/jp2"]), ("icns", ["image/icns"]), ("svg", ["image/svg+xml"]),
        ("ico", ["image/x-icon"]),
        ("tiff", ["TIFF", "image/tiff"]),
    ];

    internal static uint Serial => GetClipboardSequenceNumber();

    // A format probe never forces a delayed clipboard owner to supply bytes.
    internal static bool HasSupportedType()
    {
        foreach (uint id in new[] { UnicodeText, FileDrop, Dib, DibV5, Bitmap, Tiff })
            if (IsClipboardFormatAvailable(id)) return true;
        foreach (string name in new[] { "Rich Text Format", "HTML Format", "FileGroupDescriptorW", "FileGroupDescriptor" })
            if (IsClipboardFormatAvailable(RegisterClipboardFormatW(name))) return true;
        foreach (var (_, names) in Images)
        foreach (string name in names)
            if (IsClipboardFormatAvailable(RegisterClipboardFormatW(name))) return true;
        return false;
    }

    internal static bool Save(string clicked)
    {
        string full = Path.GetFullPath(clicked);
        string directory = Directory.Exists(full) ? full : File.Exists(full) ? Path.GetDirectoryName(full)! :
            throw new DirectoryNotFoundException();
        for (int n = 0; !OpenClipboard(0); n++)
        {
            if (n >= 8) throw new IOException();
            Thread.Sleep(25);
        }
        string[]? paths = null;
        uint promised = 0;
        byte[] bytes = [];
        string extension = "";
        try
        {
            if (IsClipboardFormatAvailable(FileDrop)) paths = Files();
            else if (IsClipboardFormatAvailable(RegisterClipboardFormatW("FileGroupDescriptorW")) ||
                     IsClipboardFormatAvailable(RegisterClipboardFormatW("FileGroupDescriptor")))
                promised = GetClipboardSequenceNumber();
            else (bytes, extension) = Data();
        }
        finally { CloseClipboard(); }

        if (promised != 0)
        {
            CopyPromisedFiles(directory, promised);
            return true;
        }
        if (paths != null)
        {
            foreach (string path in paths)
            {
                if (!Directory.Exists(path)) continue;
                string relative = Path.GetRelativePath(path, directory);
                if (relative != ".." && !relative.StartsWith(@"..\", StringComparison.Ordinal) &&
                    !Path.IsPathRooted(relative)) throw new IOException();
            }
            foreach (string path in paths)
            {
                bool folder = Directory.Exists(path);
                string leaf = Path.GetFileName(Path.TrimEndingDirectorySeparator(path));
                if (string.IsNullOrEmpty(leaf)) throw new IOException();
                Publish(directory, leaf, folder, temp => CopyTree(path, temp, 0));
            }
            return true;
        }
        if (bytes.Length == 0) return false;
        if (extension == "dib")
        {
            bytes = Task.Run(() => ToPng(bytes)).GetAwaiter().GetResult();
            extension = "png";
        }
        string kind = extension switch { "txt" => "文本", "rtf" or "html" => "富文本", _ => "图片" };
        string name = $"粘贴的{kind} {DateTime.Now:yyyy-MM-dd HH.mm.ss}.{extension}";
        Publish(directory, name, false, temp =>
        {
            using var file = new FileStream(temp, FileMode.CreateNew, FileAccess.Write, FileShare.None);
            file.Write(bytes);
        });
        return true;
    }

    // OLE sources (mail attachments, lazy remote files) provide a descriptor
    // and streams instead of paths. Let Explorer materialize its own IDataObject,
    // preserving shell progress, cancel and rename-on-collision semantics.
    private static void CopyPromisedFiles(string directory, uint sequence)
    {
        Marshal.ThrowExceptionForHR(OleInitialize(0));
        nint data = 0, destination = 0;
        IFileOperation? operation = null;
        try
        {
            Marshal.ThrowExceptionForHR(OleGetClipboard(out data));
            if (sequence != GetClipboardSequenceNumber()) throw new IOException();
            var item = new Guid("43826D1E-E718-42EE-BC55-A1E261C37BFE");
            Marshal.ThrowExceptionForHR(SHCreateItemFromParsingName(directory, 0, ref item, out destination));
            var type = Type.GetTypeFromCLSID(new Guid("3AD05575-8857-4850-9277-11B85BDB8E09"), true)!;
            operation = (IFileOperation)Activator.CreateInstance(type)!;
            operation.SetOperationFlags(0x8); // FOF_RENAMEONCOLLISION
            operation.CopyItems(data, destination);
            operation.PerformOperations();
        }
        finally
        {
            if (operation != null) Marshal.ReleaseComObject(operation);
            if (destination != 0) Marshal.Release(destination);
            if (data != 0) Marshal.Release(data);
            OleUninitialize();
        }
    }

    [ComImport, Guid("947AAB5F-0A5C-4C13-B4D6-4BF7836FC9F8"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    private interface IFileOperation
    {
        // Preserve the native vtable order. Only SetOperationFlags, CopyItems
        // and PerformOperations are called.
        void Advise(); void Unadvise();
        void SetOperationFlags(uint flags);
        void SetProgressMessage(); void SetProgressDialog(); void SetProperties(); void SetOwnerWindow();
        void ApplyPropertiesToItem(); void ApplyPropertiesToItems(); void RenameItem(); void RenameItems();
        void MoveItem(); void MoveItems(); void CopyItem();
        void CopyItems(nint items, nint destination);
        void DeleteItem(); void DeleteItems(); void NewItem();
        void PerformOperations();
    }

    private static string[] Files()
    {
        var drop = GetClipboardData(FileDrop);
        uint count = DragQueryFileW(drop, uint.MaxValue, null, 0);
        if (count is 0 or > 4096) throw new InvalidDataException();
        var paths = new string[count];
        for (uint i = 0; i < count; i++)
        {
            uint length = DragQueryFileW(drop, i, null, 0);
            if (length is 0 or > 32767) throw new InvalidDataException();
            var path = new StringBuilder((int)length + 1);
            if (DragQueryFileW(drop, i, path, length + 1) != length) throw new IOException();
            string value = path.ToString();
            if (!Path.IsPathFullyQualified(value) || value.StartsWith('\\') || value.AsSpan(2).Contains(':'))
                throw new InvalidDataException();
            paths[i] = Path.GetFullPath(value);
        }
        return paths;
    }

    private static (byte[], string) Data()
    {
        foreach (var (extension, formats) in Images)
        foreach (string name in formats)
        {
            byte[] original = Read(RegisterClipboardFormatW(name));
            if (original.Length != 0) return (original, extension);
        }
        var tiff = Read(Tiff);
        if (tiff.Length != 0) return (tiff, "tiff");
        foreach (var format in new[] { DibV5, Dib })
        {
            byte[] bitmap = Read(format);
            if (bitmap.Length != 0) return (bitmap, "dib");
        }
        var rtf = Read(RegisterClipboardFormatW("Rich Text Format")).AsSpan().TrimEnd((byte)0);
        if (!rtf.IsEmpty) return (rtf.ToArray(), "rtf");
        byte[] html = Read(RegisterClipboardFormatW("HTML Format"));
        if (html.Length != 0)
        {
            // CF_HTML offsets are byte positions, even with multibyte text.
            string header = Encoding.ASCII.GetString(html, 0, Math.Min(html.Length, 4096));
            int Offset(string field)
            {
                int start = header.IndexOf(field, StringComparison.OrdinalIgnoreCase);
                if (start < 0) return -1;
                string line = header[(start + field.Length)..].Split('\r', '\n')[0];
                return int.TryParse(line, out int n) ? n : -1;
            }
            int a = Offset("StartHTML:"), b = Offset("EndHTML:");
            if (a < 0 || b <= a || b > html.Length)
                (a, b) = (Offset("StartFragment:"), Offset("EndFragment:"));
            if (a >= 0 && b > a && b <= html.Length) return (html[a..b], "html");
            if (header.TrimStart().StartsWith('<')) return (html.AsSpan().TrimEnd((byte)0).ToArray(), "html");
        }
        var text = Read(UnicodeText);
        string s = Encoding.Unicode.GetString(text, 0, text.Length & ~1);
        int end = s.IndexOf('\0');
        if (end >= 0) s = s[..end];
        return (Encoding.UTF8.GetBytes(s.ReplaceLineEndings("\r\n")), "txt");
    }

    private static byte[] Read(uint format)
    {
        // Request the system-synthesized DIB for CF_BITMAP. Its raw HBITMAP
        // is a GDI object and must never be treated as global memory.
        if (format == 0 || (!IsClipboardFormatAvailable(format) &&
            !(format == Dib && IsClipboardFormatAvailable(Bitmap)))) return [];
        var handle = GetClipboardData(format);
        if (handle == 0) return [];
        nuint length = GlobalSize(handle);
        if (length > 256 * 1024 * 1024) throw new InvalidDataException();
        var src = GlobalLock(handle);
        if (src == 0) return [];
        try
        {
            var bytes = new byte[(int)length];
            Marshal.Copy(src, bytes, 0, bytes.Length);
            return bytes;
        }
        finally { GlobalUnlock(handle); }
    }

    private static async Task<byte[]> ToPng(byte[] dib)
    {
        // CF_DIB lacks the 14-byte file header expected by the Windows decoder.
        if (dib.Length < 40) throw new InvalidDataException();
        uint header = BitConverter.ToUInt32(dib);
        uint bits = BitConverter.ToUInt16(dib, 14);
        uint compression = BitConverter.ToUInt32(dib, 16);
        uint colors = BitConverter.ToUInt32(dib, 32);
        if (colors == 0 && bits <= 8) colors = 1u << (int)bits;
        uint masks = header == 40 && compression == 3 ? 12u : 0u;
        uint offset = checked(header + masks + colors * 4);
        if (header < 40 || offset >= dib.Length) throw new InvalidDataException();
        byte[] bmp = new byte[14];
        bmp[0] = (byte)'B'; bmp[1] = (byte)'M';
        BinaryPrimitives.WriteUInt32LittleEndian(bmp.AsSpan(2), (uint)(dib.Length + 14));
        BinaryPrimitives.WriteUInt32LittleEndian(bmp.AsSpan(10), offset + 14);
        using var input = new InMemoryRandomAccessStream();
        using var writer = new DataWriter(input);
        writer.WriteBytes(bmp);
        writer.WriteBytes(dib);
        await writer.StoreAsync();
        writer.DetachStream();
        input.Seek(0);
        var decoder = await BitmapDecoder.CreateAsync(input);
        if ((ulong)decoder.PixelWidth * decoder.PixelHeight > 64 * 1024 * 1024) throw new InvalidDataException();
        using var bitmap = await decoder.GetSoftwareBitmapAsync();
        using var output = new InMemoryRandomAccessStream();
        var encoder = await BitmapEncoder.CreateAsync(BitmapEncoder.PngEncoderId, output);
        encoder.SetSoftwareBitmap(bitmap);
        await encoder.FlushAsync();
        output.Seek(0);
        using var saved = new MemoryStream();
        await output.AsStreamForRead().CopyToAsync(saved);
        return saved.ToArray();
    }

    private static void CopyTree(string source, string target, int depth)
    {
        var attributes = File.GetAttributes(source);
        if (depth > 256 || attributes.HasFlag(FileAttributes.ReparsePoint)) throw new IOException();
        if (!attributes.HasFlag(FileAttributes.Directory)) { File.Copy(source, target); return; }
        Directory.CreateDirectory(target);
        foreach (string child in Directory.EnumerateFileSystemEntries(source))
            CopyTree(child, Path.Combine(target, Path.GetFileName(child)), depth + 1);
    }

    private static void Publish(string directory, string leaf, bool folder, Action<string> write)
    {
        string temp = Path.Combine(directory, $".deskfuse-{Guid.NewGuid():N}.tmp");
        string stem = folder ? leaf : Path.GetFileNameWithoutExtension(leaf);
        string suffix = folder ? "" : Path.GetExtension(leaf);
        try
        {
            write(temp);
            for (int index = 1; ; index++)
            {
                string target = Path.Combine(directory, index == 1 ? leaf : $"{stem} ({index}){suffix}");
                try
                {
                    if (folder) Directory.Move(temp, target);
                    else File.Move(temp, target, false);
                    return;
                }
                catch (IOException) when (File.Exists(target) || Directory.Exists(target)) { }
            }
        }
        catch
        {
            if (folder && Directory.Exists(temp)) Directory.Delete(temp, true);
            else File.Delete(temp);
            throw;
        }
    }

    [DllImport("ole32.dll")] private static extern int OleInitialize(nint reserved);
    [DllImport("ole32.dll")] private static extern void OleUninitialize();
    [DllImport("ole32.dll")] private static extern int OleGetClipboard(out nint data);
    [DllImport("shell32.dll", CharSet = CharSet.Unicode, ExactSpelling = true)]
    private static extern int SHCreateItemFromParsingName(string path, nint context, ref Guid iid, out nint item);
    [DllImport("user32.dll")] private static extern uint GetClipboardSequenceNumber();
    [DllImport("user32.dll")] private static extern bool OpenClipboard(nint hwnd);
    [DllImport("user32.dll")] private static extern bool CloseClipboard();
    [DllImport("user32.dll")] private static extern bool IsClipboardFormatAvailable(uint format);
    [DllImport("user32.dll")] private static extern nint GetClipboardData(uint format);
    [DllImport("user32.dll", CharSet = CharSet.Unicode, ExactSpelling = true)]
    private static extern uint RegisterClipboardFormatW(string name);
    [DllImport("kernel32.dll")] private static extern nuint GlobalSize(nint handle);
    [DllImport("kernel32.dll")] private static extern nint GlobalLock(nint handle);
    [DllImport("kernel32.dll")] private static extern bool GlobalUnlock(nint handle);
    [DllImport("shell32.dll", CharSet = CharSet.Unicode, ExactSpelling = true)]
    private static extern uint DragQueryFileW(nint drop, uint index, StringBuilder? value, uint count);
}
