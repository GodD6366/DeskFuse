using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Text;

namespace DeskFuse.Windows;

// Focus and layout can change without changing the user's paste order.
internal sealed class OrderedHistorySelection
{
    private readonly List<string> _ids = new();
    private readonly HashSet<string> _members = new();

    public int Count => _ids.Count;
    public bool Contains(string id) => _members.Contains(id);
    public int Number(string id) => Contains(id) ? _ids.IndexOf(id) + 1 : 0;

    public bool Add(string id)
    {
        if (!_members.Add(id)) return false;
        _ids.Add(id);
        return true;
    }

    public void Remove(string id)
    {
        if (_members.Remove(id)) _ids.Remove(id);
    }

    public void RemoveWhere(Predicate<string> predicate)
    {
        _members.RemoveWhere(predicate);
        _ids.RemoveAll(id => !_members.Contains(id));
    }

    public void Clear()
    {
        _ids.Clear();
        _members.Clear();
    }

    public ClipboardItem[] Resolve(IEnumerable<ClipboardItem> items)
    {
        var byId = items.ToDictionary(item => item.Id);
        return _ids.Select(id => byId[id]).ToArray();
    }
}

internal static class OrderedClipboard
{
    // The history text preview may be shortened. Read the actual blobs and
    // finish the entire payload before opening the clipboard.
    internal static (byte[] Data, bool Rich) Prepare(ClipboardItem[] items)
    {
        const int limit = 32 * 1024 * 1024;
        bool rich = items.Any(item => item.Kind == "image");
        var result = new StringBuilder();
        if (rich) result.Append(@"{\rtf1\ansi\uc1 ");
        long remaining = limit;
        for (var i = 0; i < items.Length; i++)
        {
            var item = items[i];
            bool image = item.Kind == "image";
            var path = image ? item.ImagePath : item.TextPath;
            if (string.IsNullOrEmpty(path)) throw new InvalidDataException();
            long length = new FileInfo(path).Length;
            if (length <= 0 || length > remaining) throw new InvalidDataException();
            remaining -= length;
            if (i > 0) result.Append(rich ? @"\par " : Environment.NewLine);
            if (image)
            {
                var bytes = File.ReadAllBytes(path);
                if (bytes.Length != length) throw new InvalidDataException();
                result.Append(@"{\pict\pngblip ").Append(Convert.ToHexString(bytes)).Append('}');
                continue;
            }
            var text = File.ReadAllText(path, new UTF8Encoding(false, true));
            if (text.Length == 0 || text.Contains('\0')) throw new InvalidDataException();
            if (!rich)
            {
                result.Append(text);
                continue;
            }
            foreach (char c in text.ReplaceLineEndings("\n"))
            {
                if (result.Length > 2 * limit) throw new InvalidDataException();
                if (c == '\n') result.Append(@"\line ");
                else if (c == '\t') result.Append(@"\tab ");
                else if (c is '{' or '}' or '\\') result.Append('\\').Append(c);
                else if (c is >= ' ' and <= '~') result.Append(c);
                else result.Append(@"\u").Append(unchecked((short)c)).Append('?');
            }
        }
        return rich
            ? (Encoding.ASCII.GetBytes(result.Append("}\0").ToString()), true)
            : (Encoding.Unicode.GetBytes(result.Append('\0').ToString()), false);
    }
}
