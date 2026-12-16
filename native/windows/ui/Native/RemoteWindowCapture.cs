using System;
using System.Runtime.InteropServices;
using Windows.Graphics.Capture;
using Windows.Graphics.DirectX;
using Windows.Graphics.DirectX.Direct3D11;
using WinRT;

namespace DeskFuse.Windows;

// The Windows SDK projection lives in WinUI. All frame operations run on the
// native capture thread, on the same D3D11 device as the NV12 converter.
internal sealed class RemoteWindowCapture : IDisposable
{
    [ComImport, Guid("3628E81B-3CAC-4C60-B7F4-23CE0E0C3356"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    private interface IGraphicsCaptureItemInterop
    {
        nint CreateForWindow(nint hwnd, in Guid iid);
    }

    [ComImport, Guid("A9B3D012-3DF2-4EE3-B8D1-8695F457D3C1"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    private interface IDirect3DDxgiInterfaceAccess
    {
        nint GetInterface(in Guid iid);
    }

    [DllImport("d3d11.dll", ExactSpelling = true)]
    private static extern int CreateDirect3D11DeviceFromDXGIDevice(nint dxgiDevice, out nint device);

    [UnmanagedFunctionPointer(CallingConvention.Cdecl)]
    private delegate int CaptureCallback(int operation, nint hwnd, nint dxgiDevice, ref nint context,
                                          out nint texture, out int width, out int height);

    [DllImport("dfw_native.dll", CallingConvention = CallingConvention.Cdecl)]
    private static extern void dfw_set_window_capture(CaptureCallback callback);

    private static readonly CaptureCallback Callback = Dispatch;
    private static readonly Guid ItemId = new("79C3F95B-31F7-4EC2-A464-632EF5D30760");
    private static readonly Guid TextureId = new("6F15AAF2-D208-4E89-9AB4-489535D34F9C");

    internal static void Register()
    {
        try
        {
            if (OperatingSystem.IsWindowsVersionAtLeast(10, 0, 18362) && GraphicsCaptureSession.IsSupported())
                dfw_set_window_capture(Callback);
        }
        catch (COMException) { /* The desktop host can still run without WGC. */ }
        catch (EntryPointNotFoundException) { /* Older native bridge. */ }
    }

    private IDirect3DDevice? _device;
    private GraphicsCaptureItem? _item;
    private Direct3D11CaptureFramePool? _pool;
    private GraphicsCaptureSession? _session;
    private Direct3D11CaptureFrame? _frame;
    private volatile bool _closed;

    private void Open(nint hwnd, nint dxgiDevice)
    {
        var factory = GraphicsCaptureItem.As<IGraphicsCaptureItemInterop>();
        var raw = factory.CreateForWindow(hwnd, ItemId);
        try { _item = MarshalInterface<GraphicsCaptureItem>.FromAbi(raw); }
        finally { Marshal.Release(raw); }
        _item.Closed += OnClosed;
        Marshal.ThrowExceptionForHR(CreateDirect3D11DeviceFromDXGIDevice(dxgiDevice, out var native));
        try { _device = MarshalInterface<IDirect3DDevice>.FromAbi(native); }
        finally { Marshal.Release(native); }
        _pool = Direct3D11CaptureFramePool.CreateFreeThreaded(_device, DirectXPixelFormat.B8G8R8A8UIntNormalized, 2, _item.Size);
        _session = _pool.CreateCaptureSession(_item);
        if (OperatingSystem.IsWindowsVersionAtLeast(10, 0, 19041)) _session.IsCursorCaptureEnabled = false;
        _session.StartCapture();
    }

    private void OnClosed(GraphicsCaptureItem sender, object args) => _closed = true;

    // Keep the frame checked out through the native GPU copy. Native code
    // releases the returned texture reference before polling again.
    private static int Dispatch(int operation, nint hwnd, nint dxgiDevice, ref nint context,
                                out nint texture, out int width, out int height)
    {
        texture = 0;
        width = height = 0;
        try
        {
            if (operation == 0)
            {
                var capture = new RemoteWindowCapture();
                try
                {
                    capture.Open(hwnd, dxgiDevice);
                    width = capture._item!.Size.Width;
                    height = capture._item.Size.Height;
                    context = GCHandle.ToIntPtr(GCHandle.Alloc(capture));
                    return 1;
                }
                catch { capture.Dispose(); throw; }
            }
            var handle = GCHandle.FromIntPtr(context);
            var current = (RemoteWindowCapture)handle.Target!;
            if (operation == 2)
            {
                try { current.Dispose(); }
                finally { handle.Free(); context = 0; }
                return 0;
            }
            current._frame?.Dispose();
            current._frame = null;
            if (current._closed) return -1;
            var frame = current._frame = current._pool!.TryGetNextFrame();
            if (frame == null) return 0;
            width = frame.ContentSize.Width;
            height = frame.ContentSize.Height;
            texture = frame.Surface.As<IDirect3DDxgiInterfaceAccess>().GetInterface(TextureId);
            return 1;
        }
        catch (Exception) { return -1; }
    }

    public void Dispose()
    {
        if (_item != null) _item.Closed -= OnClosed;
        _frame?.Dispose();
        _session?.Dispose();
        _pool?.Dispose();
        _device?.Dispose();
    }
}
