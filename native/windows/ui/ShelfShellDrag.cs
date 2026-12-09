using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;
using System.Runtime.InteropServices.ComTypes;

namespace DeskFuse.Windows;

[ComVisible(true), Guid("00000121-0000-0000-C000-000000000046"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
public interface IShelfDropSource
{
    [PreserveSig] int QueryContinueDrag([MarshalAs(UnmanagedType.Bool)] bool escape, uint keys);
    [PreserveSig] int GiveFeedback(uint effect);
}

[ComVisible(true), ClassInterface(ClassInterfaceType.None)]
internal sealed class ShelfShellDrag : IShelfDropSource
{
    [ComImport, Guid("B63EA76D-1F85-456F-A19C-48159EFA858B"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    private interface IShellItemArray
    {
        void BindToHandler(nint context, ref Guid handler, ref Guid iid, [MarshalAs(UnmanagedType.Interface)] out IDataObject data);
    }

    [ComImport, Guid("3D8B0590-F691-11D2-8EA9-006097DF5BD4"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    private interface IDataObjectAsyncCapability
    {
        void SetAsyncMode([MarshalAs(UnmanagedType.Bool)] bool enabled);
    }

    private readonly Func<bool> cancelled;
    private ShelfShellDrag(Func<bool> cancelled) => this.cancelled = cancelled;

    internal static bool Copy(IReadOnlyList<string> paths, Func<bool> cancelled)
    {
        var ids = new nint[paths.Count];
        IShellItemArray? items = null;
        IDataObject? data = null;
        try
        {
            for (int index = 0; index < ids.Length; index++)
                Marshal.ThrowExceptionForHR(SHParseDisplayName(paths[index], 0, out ids[index], 0, out _));
            Marshal.ThrowExceptionForHR(SHCreateShellItemArrayFromIDLists((uint)ids.Length, ids, out items));
            var handler = new Guid("B8C0BD9F-ED24-455C-83E6-D5390C4FE8C4");
            var iid = typeof(IDataObject).GUID;
            items.BindToHandler(0, ref handler, ref iid, out data);
            if (data is IDataObjectAsyncCapability operation) operation.SetAsyncMode(false);
            int result = DoDragDrop(data, new ShelfShellDrag(cancelled), 5, out uint effect);
            Marshal.ThrowExceptionForHR(result);
            return result == 0x40100 && (effect & 5) != 0 && !ReportedFailure(data);
        }
        finally
        {
            if (data != null) Marshal.ReleaseComObject(data);
            if (items != null) Marshal.ReleaseComObject(items);
            foreach (var id in ids) if (id != 0) Marshal.FreeCoTaskMem(id);
        }
    }

    private static bool ReportedFailure(IDataObject data)
    {
        foreach (string name in new[] { "Paste Succeeded", "Performed DropEffect" })
        {
            var format = new FORMATETC { cfFormat = unchecked((short)RegisterClipboardFormatW(name)), dwAspect = DVASPECT.DVASPECT_CONTENT, lindex = -1, tymed = TYMED.TYMED_HGLOBAL };
            if (data.QueryGetData(ref format) != 0) continue;
            data.GetData(ref format, out var medium);
            try
            {
                nint pointer = GlobalLock(medium.unionmember);
                if (pointer == 0) return true;
                try { if ((Marshal.ReadInt32(pointer) & 5) == 0) return true; }
                finally { GlobalUnlock(medium.unionmember); }
            }
            finally { ReleaseStgMedium(ref medium); }
        }
        return false;
    }

    public int QueryContinueDrag(bool escape, uint keys) => (escape || cancelled()) ? 0x40101 : (keys & 1) == 0 ? 0x40100 : 0;
    public int GiveFeedback(uint effect) => 0x40102;

    [DllImport("ole32.dll")] private static extern int DoDragDrop(IDataObject data, IShelfDropSource source, uint allowed, out uint effect);
    [DllImport("shell32.dll", CharSet = CharSet.Unicode)] private static extern int SHParseDisplayName(string path, nint context, out nint id, uint input, out uint attributes);
    [DllImport("shell32.dll")] private static extern int SHCreateShellItemArrayFromIDLists(uint count, [In] nint[] ids, out IShellItemArray items);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] private static extern uint RegisterClipboardFormatW(string format);
    [DllImport("kernel32.dll")] private static extern nint GlobalLock(nint memory);
    [DllImport("kernel32.dll")] private static extern bool GlobalUnlock(nint memory);
    [DllImport("ole32.dll")] private static extern void ReleaseStgMedium(ref STGMEDIUM medium);
}
