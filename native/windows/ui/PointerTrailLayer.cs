using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;
using Windows.Graphics;

namespace DeskFuse.Windows;

internal sealed class PointerTrailLayer : ClickThroughLayer
{
    private const int MaxPixels = 2 * 1024 * 1024;

    internal unsafe void Draw(List<PointerTrail.Sample> points, long now, int duration, float scale, float fade)
    {
        var last = points[^1];
        int left = last.X, right = last.X, top = last.Y, bottom = last.Y;
        int first = points.Count - 1, margin = (int)Math.Ceiling(7 * scale);
        while (first > 0 && now - points[first].Time < duration)
        {
            var sample = points[first - 1];
            int l = Math.Min(left, sample.X), r = Math.Max(right, sample.X);
            int t = Math.Min(top, sample.Y), b = Math.Max(bottom, sample.Y);
            // Clip the oldest part of very large diagonal strokes instead of
            // allocating and copying an entire high-resolution desktop.
            if ((long)(r - l + margin * 2) * (b - t + margin * 2) > MaxPixels) break;
            left = l; right = r; top = t; bottom = b;
            first--;
        }
        if (first == points.Count - 1) { Hide(); return; }
        int width = right - left + margin * 2, height = bottom - top + margin * 2;
        left -= margin;
        top -= margin;
        if (!Prepare(width, height)) { Clear(); return; }
        var buffer = new Span<uint>((void*)_pixels, _stride * height);
        buffer.Clear();
        // Newest first. Bound the number of brush samples per frame when a
        // long trail folds repeatedly over itself on a high-DPI screen.
        int budget = (int)(14000 / (scale * scale));
        for (int i = points.Count - 1; i > first && budget > 0; --i)
        {
            var a = points[i - 1];
            var b = points[i];
            float dx = b.X - a.X, dy = b.Y - a.Y;
            int steps = Math.Max(1, (int)Math.Ceiling(MathF.Sqrt(dx * dx + dy * dy) / scale));
            for (int step = steps; step >= 0 && budget > 0; --step, --budget)
            {
                float t = (float)step / steps;
                float age = (now - a.Time) - (b.Time - a.Time) * t;
                float strength = 1f - age / duration;
                if (strength <= 0) continue;
                Stamp(buffer, width, height, a.X - left + dx * t, a.Y - top + dy * t, scale, strength, fade);
            }
        }
        Present(left, top, width, height);
    }

    private void Stamp(Span<uint> pixels, int width, int height, float x, float y, float scale, float strength, float fade)
    {
        float radius = (0.5f + strength * 2.5f) * scale;
        float edge = radius + 2.5f * scale;
        int x0 = Math.Max(0, (int)(x - edge)), x1 = Math.Min(width - 1, (int)(x + edge));
        int y0 = Math.Max(0, (int)(y - edge)), y1 = Math.Min(height - 1, (int)(y + edge));
        float opacity = strength * fade * 238f;
        for (int row = y0; row <= y1; row++)
        {
            float dy = row - y;
            for (int col = x0; col <= x1; col++)
            {
                float dx = col - x;
                float distance2 = dx * dx + dy * dy;
                if (distance2 >= edge * edge) continue;
                float distance = MathF.Sqrt(distance2);
                float core = Math.Clamp(radius + 0.5f - distance, 0f, 1f);
                float glow = (edge - distance) / edge;
                int alpha = (int)(opacity * (core + (1f - core) * glow * 0.45f));
                int index = row * _stride + col;
                // Keep the strongest sample, so slow pointer movement and
                // intersecting strokes cannot accumulate an opaque blob.
                if ((pixels[index] >> 24) >= alpha) continue;
                float highlight = Math.Max(0f, 1f - distance / (radius * 0.65f));
                int red = (int)(32 + highlight * 125) * alpha / 255;
                int green = (int)(125 + strength * 68 + highlight * 50) * alpha / 255;
                pixels[index] = (uint)alpha << 24 | (uint)red << 16 | (uint)green << 8 | (uint)alpha;
            }
        }
    }
}

// A small, topmost, click-through Win32 window. Only the visible content's
// bounding rectangle is composited. All handles belong to the UI thread.
internal abstract class ClickThroughLayer
{
    private const uint Layered = 0x00080000, Transparent = 0x20, NoActivate = 0x08000000, ToolWindow = 0x80;
    private const uint Popup = 0x80000000, Alpha = 2;
    private nint _window, _bitmap, _original;
    protected nint _dc, _pixels;
    protected int _stride;
    private int _rows;
    private bool _shown;

    protected void Present(int left, int top, int width, int height)
    {
        var location = new PointInt32(left, top);
        var size = new SizeInt32 { Width = width, Height = height };
        var origin = new PointInt32(0, 0);
        var blend = new Blend { Opacity = 255, Format = 1 }; // AC_SRC_OVER with AC_SRC_ALPHA
        if (!UpdateLayeredWindow(_window, 0, ref location, ref size, _dc, ref origin, 0, ref blend, Alpha))
        {
            Clear();
            return;
        }
        if (!_shown)
        {
            // HWND_TOPMOST, SWP_NOACTIVATE | SWP_SHOWWINDOW | SWP_NOMOVE | SWP_NOSIZE
            _shown = SetWindowPos(_window, -1, 0, 0, 0, 0, 0x0053);
        }
    }

    protected bool Prepare(int width, int height)
    {
        if (_window == 0)
        {
            _window = CreateWindowExW(Layered | Transparent | NoActivate | ToolWindow, "STATIC", "",
                Popup, 0, 0, 0, 0, 0, 0, 0, 0);
            if (_window == 0) return false;
            // Exclude the local effect from capture on supported Windows builds.
            if (OperatingSystem.IsWindowsVersionAtLeast(10, 0, 19041))
                SetWindowDisplayAffinity(_window, 0x11);
        }
        if (_dc == 0) _dc = CreateCompatibleDC(0);
        if (_dc == 0) return false;
        if (width <= _stride && height <= _rows) return true;
        ReleaseBitmap();
        _stride = (width + 63) & ~63;
        _rows = (height + 63) & ~63;
        var info = new BitmapInfo
        {
            HeaderSize = 40, Width = _stride, Height = -_rows, Planes = 1, Bits = 32,
        };
        _bitmap = CreateDIBSection(_dc, ref info, 0, out _pixels, 0, 0);
        if (_bitmap == 0 || _pixels == 0) return false;
        _original = SelectObject(_dc, _bitmap);
        return _original != 0 && _original != -1;
    }

    internal void Hide()
    {
        if (_shown) ShowWindow(_window, 0);
        _shown = false;
    }

    private void ReleaseBitmap()
    {
        if (_original != 0 && _original != -1) SelectObject(_dc, _original);
        if (_bitmap != 0) DeleteObject(_bitmap);
        _original = _bitmap = _pixels = 0;
        _stride = _rows = 0;
    }

    internal virtual void Clear()
    {
        Hide();
        ReleaseBitmap();
        if (_dc != 0) DeleteDC(_dc);
        if (_window != 0) DestroyWindow(_window);
        _window = _dc = 0;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct Blend { public byte Operation, Flags, Opacity, Format; }

    [StructLayout(LayoutKind.Sequential)]
    private struct BitmapInfo
    {
        public uint HeaderSize;
        public int Width, Height;
        public ushort Planes, Bits;
        public uint Compression, ImageSize;
        public int XResolution, YResolution;
        public uint ColorsUsed, ColorsImportant, Color;
    }

    [DllImport("user32.dll", CharSet = CharSet.Unicode, ExactSpelling = true)]
    private static extern nint CreateWindowExW(uint exStyle, string name, string title, uint style,
        int x, int y, int width, int height, nint owner, nint menu, nint instance, nint parameter);
    [DllImport("user32.dll")] private static extern bool DestroyWindow(nint window);
    [DllImport("user32.dll")] private static extern bool ShowWindow(nint window, int command);
    [DllImport("user32.dll")] private static extern bool SetWindowDisplayAffinity(nint window, uint affinity);
    [DllImport("user32.dll")] private static extern bool SetWindowPos(nint window, nint after,
        int x, int y, int width, int height, uint flags);
    [DllImport("user32.dll")] private static extern bool UpdateLayeredWindow(nint window, nint screen,
        ref PointInt32 location, ref SizeInt32 size, nint dc, ref PointInt32 origin, uint color, ref Blend blend, uint flags);
    [DllImport("gdi32.dll")] private static extern nint CreateCompatibleDC(nint dc);
    [DllImport("gdi32.dll")] private static extern bool DeleteDC(nint dc);
    [DllImport("gdi32.dll")] private static extern nint CreateDIBSection(nint dc, ref BitmapInfo info,
        uint usage, out nint bits, nint section, uint offset);
    [DllImport("gdi32.dll")] protected static extern nint SelectObject(nint dc, nint value);
    [DllImport("gdi32.dll")] protected static extern bool DeleteObject(nint value);
}
