using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;
using System.Runtime.InteropServices.ComTypes;
using Microsoft.UI.Dispatching;
using Windows.Graphics;

namespace DeskFuse.Windows;

[ComVisible(true), Guid("00000122-0000-0000-C000-000000000046"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
public interface IShelfDropTarget
{
    [PreserveSig] int DragEnter([MarshalAs(UnmanagedType.Interface)] IDataObject data, uint keys, long point, ref uint effect);
    [PreserveSig] int DragOver(uint keys, long point, ref uint effect);
    [PreserveSig] int DragLeave();
    [PreserveSig] int Drop([MarshalAs(UnmanagedType.Interface)] IDataObject data, uint keys, long point, ref uint effect);
}

internal sealed class ShelfDragShakeMonitor : IDisposable
{
    private const int RequiredStrokes = 3 * 2; // Out and back per shake.
    private const int MinimumTravelDip = 24;
    private const int MaximumGapMs = 250;
    private const int GestureWindowMs = 800;

    private readonly DispatcherQueueTimer timer;
    private readonly DispatcherQueue dispatcher;
    private readonly Action reveal;
    private readonly Func<bool> draggingFromShelf;
    private readonly ProbeTarget target;
    private nint probe;
    private readonly bool oleInitialized;
    private bool held, fired, probing;
    private long hideAt;
    private int extreme, direction;
    private readonly List<long> strokes = new(RequiredStrokes);

    internal ShelfDragShakeMonitor(DispatcherQueue dispatcher, Action reveal, Func<bool> draggingFromShelf)
    {
        this.dispatcher = dispatcher;
        this.reveal = reveal;
        this.draggingFromShelf = draggingFromShelf;
        oleInitialized = OleInitialize(0) >= 0;
        target = new ProbeTarget(this);
        timer = dispatcher.CreateTimer();
        timer.Interval = TimeSpan.FromMilliseconds(90);
        timer.Tick += (_, _) => Sample();
        timer.Start();
    }

    private void Sample()
    {
        long now = Environment.TickCount64;
        bool down = (GetAsyncKeyState(1) & 0x8000) != 0;
        if (!down || draggingFromShelf())
        {
            if (probing) HideProbe();
            if (held) timer.Interval = TimeSpan.FromMilliseconds(90);
            held = fired = false;
            return;
        }
        if (probing && now >= hideAt)
        {
            HideProbe();
            held = fired = false;
        }
        if (fired || !GetCursorPos(out var point)) return;
        if (!held)
        {
            timer.Interval = TimeSpan.FromMilliseconds(16);
            held = true; extreme = point.X; direction = 0;
            strokes.Clear();
            return;
        }
        if (strokes.Count > 0 && now - strokes[^1] > MaximumGapMs)
        {
            strokes.Clear();
            direction = 0;
        }
        int delta = point.X - extreme;
        int sign = Math.Sign(delta);
        if (sign == direction) { extreme = point.X; return; }
        int travel = Math.Abs(delta);
        if (travel < MinimumTravelDip) return;
        if (travel < MinimumTravelDip * FileShelfWindow.MonitorDpiForPoint(point) / 96.0) return;
        extreme = point.X;
        direction = sign;
        while (strokes.Count > 0 && now - strokes[0] > GestureWindowMs) strokes.RemoveAt(0);
        strokes.Add(now);
        if (strokes.Count < RequiredStrokes) return;
        fired = true;
        if (probe == 0)
        {
            probe = CreateWindowExW(0x08080080, "STATIC", "", 0x80000100, 0, 0, 0, 0, 0, 0, 0, 0);
            if (probe == 0) return;
            if (!SetLayeredWindowAttributes(probe, 0, 1, 2) || RegisterDragDrop(probe, target) < 0)
            {
                DestroyWindow(probe); probe = 0; return;
            }
        }
        probing = true; hideAt = now + 240;
        SetWindowPos(probe, -1, point.X - 24, point.Y - 24, 49, 49, 0x0050);
    }

    private void Recognized()
    {
        dispatcher.TryEnqueue(() =>
        {
            if (!probing) return;
            HideProbe();
            if ((GetAsyncKeyState(1) & 0x8000) != 0 && !draggingFromShelf()) reveal();
        });
    }

    private void HideProbe() { probing = false; ShowWindow(probe, 0); }

    public void Dispose()
    {
        timer.Stop(); probing = false;
        if (probe != 0) { RevokeDragDrop(probe); DestroyWindow(probe); probe = 0; }
        if (oleInitialized) OleUninitialize();
    }

    [ComVisible(true), ClassInterface(ClassInterfaceType.None)]
    private sealed class ProbeTarget(ShelfDragShakeMonitor monitor) : IShelfDropTarget
    {
        public int DragEnter(IDataObject data, uint keys, long point, ref uint effect)
        {
            effect = 0;
            var files = new FORMATETC { cfFormat = 15, dwAspect = DVASPECT.DVASPECT_CONTENT, lindex = -1, tymed = TYMED.TYMED_HGLOBAL };
            if (data.QueryGetData(ref files) == 0) monitor.Recognized();
            return 0;
        }
        public int DragOver(uint keys, long point, ref uint effect) { effect = 0; return 0; }
        public int DragLeave() => 0;
        public int Drop(IDataObject data, uint keys, long point, ref uint effect) { effect = 0; return 0; }
    }

    [DllImport("user32.dll")] internal static extern bool GetCursorPos(out PointInt32 point);
    [DllImport("user32.dll")] private static extern short GetAsyncKeyState(int key);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] private static extern nint CreateWindowExW(uint exStyle, string name, string title, uint style, int x, int y, int width, int height, nint parent, nint menu, nint instance, nint param);
    [DllImport("user32.dll")] private static extern bool SetLayeredWindowAttributes(nint hwnd, uint color, byte alpha, uint flags);
    [DllImport("user32.dll")] private static extern bool SetWindowPos(nint hwnd, nint after, int x, int y, int width, int height, uint flags);
    [DllImport("user32.dll")] private static extern bool ShowWindow(nint hwnd, int show);
    [DllImport("user32.dll")] private static extern bool DestroyWindow(nint hwnd);
    [DllImport("ole32.dll")] private static extern int OleInitialize(nint reserved);
    [DllImport("ole32.dll")] private static extern void OleUninitialize();
    [DllImport("ole32.dll")] private static extern int RegisterDragDrop(nint hwnd, IShelfDropTarget target);
    [DllImport("ole32.dll")] private static extern int RevokeDragDrop(nint hwnd);
}
