using System;
using System.IO;
using System.Runtime.InteropServices;

namespace DeskFuse.Windows;

internal static class ExplorerDownloads
{
    // Same known folder as Win32Platform::downloadsDirectory, including redirects.
    private static readonly Guid Downloads = new("374DE290-123F-4565-9164-39C4925E467B");

    internal static bool Select(string[] paths, Func<bool> interactive)
    {
        if (!interactive()) return true;
        if (CoInitializeEx(0, 2) < 0) return false; // COINIT_APARTMENTTHREADED
        nint location = 0, folder = 0;
        var items = new nint[paths.Length];
        try
        {
            if (SHGetKnownFolderPath(in Downloads, 0, 0, out location) < 0 ||
                Marshal.PtrToStringUni(location) is not { Length: > 0 } downloads) return false;
            string directory = Path.TrimEndingDirectorySeparator(Path.GetFullPath(downloads));
            if (SHParseDisplayName(directory, 0, out folder, 0, out _) < 0 || folder == 0) return false;

            // Use the published names, including collision suffixes. Each child PIDL
            // borrows storage from its absolute PIDL until the single selection call.
            var children = new nint[paths.Length];
            int count = 0;
            for (int i = 0; i < paths.Length; i++)
            {
                string path = paths[i];
                if (string.IsNullOrEmpty(path) || !Path.IsPathFullyQualified(path)) continue;
                path = Path.GetFullPath(path);
                if (!string.Equals(Path.GetDirectoryName(path), directory, StringComparison.OrdinalIgnoreCase) ||
                    Path.GetFileName(path).Contains(':') || !Path.Exists(path) ||
                    SHParseDisplayName(path, 0, out items[i], 0, out _) < 0 || items[i] == 0 ||
                    !ILIsParent(folder, items[i], true)) continue;
                var child = ILFindLastID(items[i]);
                if (child != 0) children[count++] = child;
            }
            // A zero count would select Downloads itself. Never invoke a file verb,
            // even on failure or when the only selected item is a directory.
            if (!interactive()) return true;
            return count > 0 && SHOpenFolderAndSelectItems(folder, (uint)count, children, 0) >= 0;
        }
        catch (Exception error) when (error is IOException or ArgumentException or UnauthorizedAccessException or
                                      System.Security.SecurityException or COMException)
        {
            return false;
        }
        finally
        {
            foreach (var item in items) Marshal.FreeCoTaskMem(item);
            Marshal.FreeCoTaskMem(folder);
            Marshal.FreeCoTaskMem(location);
            CoUninitialize();
        }
    }

    [DllImport("ole32.dll")] private static extern int CoInitializeEx(nint reserved, uint flags);
    [DllImport("ole32.dll")] private static extern void CoUninitialize();
    [DllImport("shell32.dll")] private static extern int SHGetKnownFolderPath(in Guid id, uint flags, nint token, out nint path);
    [DllImport("shell32.dll", CharSet = CharSet.Unicode, ExactSpelling = true)]
    private static extern int SHParseDisplayName(string path, nint context, out nint id, uint input, out uint attributes);
    [DllImport("shell32.dll")] private static extern bool ILIsParent(nint parent, nint child, bool immediate);
    [DllImport("shell32.dll")] private static extern nint ILFindLastID(nint id);
    [DllImport("shell32.dll")] private static extern int SHOpenFolderAndSelectItems(nint folder, uint count, [In] nint[] children, uint flags);
}
