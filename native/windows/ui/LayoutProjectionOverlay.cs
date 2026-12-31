using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;
using Microsoft.UI.Dispatching;
using Microsoft.UI.Xaml.Media;
using Windows.Graphics;
using Windows.UI;

namespace DeskFuse.Windows;

// Receive independently of the layout page. The other machine can be editing
// while this window is in the tray. Only changed frames cross the JSON bridge.
internal sealed class LayoutProjectionOverlay : IDisposable
{
    private readonly NativeBridge _engine;
    private readonly DispatcherQueueTimer _timer;
    private readonly List<ProjectionLayer> _layers = new();
    private ulong _revision = ulong.MaxValue;
    private bool _connected, _locked, _disposed;

    internal LayoutProjectionOverlay(DispatcherQueue queue, NativeBridge engine)
    {
        _engine = engine;
        _timer = queue.CreateTimer();
        _timer.Interval = TimeSpan.FromMilliseconds(40);
        _timer.Tick += OnTick;
    }

    internal void UpdateState(EngineState state)
    {
        _connected = state.Connected && state.PeerIncludedInLayout && !state.InputEmergencyPaused && !state.GameActive;
        UpdateTimer();
    }

    internal void SessionLocked(bool locked)
    {
        _locked = locked;
        UpdateTimer();
    }

    public void Dispose()
    {
        _disposed = true;
        _timer.Tick -= OnTick;
        UpdateTimer();
    }

    private void UpdateTimer()
    {
        if (_connected && !_locked && !_disposed)
        {
            if (!_timer.IsRunning) _timer.Start();
            return;
        }
        _timer.Stop();
        _revision = ulong.MaxValue;
        TrimLayers(0);
    }

    private void TrimLayers(int count)
    {
        while (_layers.Count > count)
        {
            _layers[^1].Clear();
            _layers.RemoveAt(_layers.Count - 1);
        }
    }

    private void OnTick(DispatcherQueueTimer sender, object args)
    {
        if (_disposed || !sender.IsRunning) return;
        var revision = _engine.ProjectionRevision;
        if (revision == _revision) return;
        _revision = revision;
        var frame = _engine.ReadProjection();
        int count = 0;
        if (frame?.Segments is { Count: > 0 } segments)
        {
            var color = (DFTheme.Brush("DFAccentBrush") as SolidColorBrush)?.Color ?? Microsoft.UI.Colors.DodgerBlue;
            foreach (var s in segments)
            {
                if (s.Edge is not ("left" or "right" or "above" or "below") ||
                    !(Math.Abs(s.X) <= 1000000 && Math.Abs(s.Y) <= 1000000 &&
                      s.Width is >= 1 and <= 32768 && s.Height is >= 1 and <= 32768 &&
                      s.From >= 0 && s.From < s.To && s.To <= 1)) continue;
                if (_layers.Count == count) _layers.Add(new ProjectionLayer());
                _layers[count++].Show(s, frame.Name, color);
            }
        }
        TrimLayers(count);
    }

    // Use separate thin and compact surfaces. A label on a long edge should
    // never require compositing a label-width strip across a whole monitor.
    private sealed class ProjectionLayer : ClickThroughLayer
    {
        private readonly Badge _badge = new();

        internal override void Clear()
        {
            _badge.Clear();
            base.Clear();
        }

        internal unsafe void Show(ProjectionSegment s, string name, Color color)
        {
            int x = (int)Math.Round(s.X), y = (int)Math.Round(s.Y);
            int w = (int)Math.Round(s.Width), h = (int)Math.Round(s.Height);
            var monitor = MonitorFromPoint(new PointInt32(x + w / 2, y + h / 2), 0);
            if (monitor == 0) { Clear(); return; }
            double scale = GetDpiForMonitor(monitor, 0, out uint dpi, out _) == 0
                ? Math.Clamp(dpi / 96.0, 1, 4) : 1;
            bool vertical = s.Edge is "left" or "right", reverse = s.Edge is "right" or "below";
            int span = vertical ? h : w;
            int start = Math.Min(span - 1, (int)Math.Round(s.From * span));
            int end = Math.Max(start + 1, (int)Math.Round(s.To * span));
            // Keep the inner ruler and label clear of the bottom taskbar.
            int length = end - start, ruler = (int)((s.Edge == "below" ? 58 : 16) * scale);
            int depth = Math.Min(vertical ? w : h, ruler + (int)(5 * scale));
            int width = vertical ? depth : length, height = vertical ? length : depth;
            int left = x + (vertical ? (reverse ? w - depth : 0) : start);
            int top = y + (vertical ? start : (reverse ? h - depth : 0));
            if (!Prepare(width, height)) { Clear(); return; }
            var pixels = new Span<uint>((void*)_pixels, _stride * height);
            uint solid = 0xff000000u | (uint)color.R << 16 | (uint)color.G << 8 | color.B;
            int cap = (int)Math.Round(scale), arrow = length >= 32 * scale ? (int)(8 * scale) : 0;
            for (int inset = 0; inset < depth; ++inset)
            {
                int d = reverse ? depth - inset - 1 : inset;
                int offset = Math.Abs(inset - ruler);
                uint alpha = (uint)(72 * (depth - inset) / depth);
                uint wash = alpha << 24 | (color.R * alpha / 255) << 16 |
                    (color.G * alpha / 255) << 8 | color.B * alpha / 255;
                for (int i = 0; i < length; ++i)
                {
                    int index = vertical ? i * _stride + d : d * _stride + i;
                    int tip = Math.Min(i, length - 1 - i);
                    bool line = inset < 3 * scale || offset < cap || tip < cap;
                    pixels[index] = line || (tip < arrow && 2 * offset <= tip) ? solid : wash;
                }
            }
            Present(left, top, width, height);
            _badge.Show(name, scale, x, y, w, h, vertical, reverse, (start + end) / 2);
        }

        [DllImport("user32.dll")] private static extern nint MonitorFromPoint(PointInt32 point, uint flags);
        [DllImport("shcore.dll")] private static extern int GetDpiForMonitor(nint monitor, int type, out uint x, out uint y);
    }

    private sealed class Badge : ClickThroughLayer
    {
        internal unsafe void Show(string name, double scale, int x, int y, int w, int h, bool vertical, bool reverse, int middle)
        {
            int pad = (int)(10 * scale), inset = (int)(26 * scale), height = (int)(26 * scale);
            int maxWidth = Math.Min((int)(224 * scale), w - 2 * inset);
            if (string.IsNullOrWhiteSpace(name) || maxWidth < 4 * pad || h < height + 2 * inset ||
                !Prepare(maxWidth, height)) { Clear(); return; }
            var pixels = new Span<uint>((void*)_pixels, _stride * height);
            pixels.Clear();
            var font = CreateFontW(-(int)(13 * scale), 0, 0, 0, 600, 0, 0, 0, 1, 0, 0, 4, 0, "Segoe UI");
            if (font == 0) { Clear(); return; }
            var original = SelectObject(_dc, font);
            int width;
            try
            {
                SetBkMode(_dc, 1);
                SetTextColor(_dc, 0xffffff);
                const uint format = 0x800 | 0x20; // DT_NOPREFIX | DT_SINGLELINE
                var rect = new Rect();
                DrawTextW(_dc, name, -1, ref rect, format | 0x400); // DT_CALCRECT
                width = Math.Clamp(rect.Right + 2 * pad, 3 * pad, maxWidth);
                rect = new Rect { Left = pad, Right = width - pad, Bottom = height };
                DrawTextW(_dc, name, -1, ref rect, format | 0x8000 | 5); // ellipsis, centered
                GdiFlush();
            }
            finally
            {
                SelectObject(_dc, original);
                DeleteObject(font);
            }

            // GDI paints RGB, not alpha. Treat the white glyphs as a mask
            // and composite them over a rounded, translucent dark background.
            int radius = (int)(8 * scale);
            for (int row = 0; row < height; ++row)
            for (int col = 0; col < width; ++col)
            {
                int dx = Math.Max(0, radius - Math.Min(col, width - 1 - col));
                int dy = Math.Max(0, radius - Math.Min(row, height - 1 - row));
                int i = row * _stride + col;
                uint glyph = pixels[i] & 255, bg = 255 - glyph;
                pixels[i] = dx * dx + dy * dy > radius * radius ? 0u :
                    (glyph + 230 * bg / 255) << 24 | (glyph + 22 * bg / 255) << 16 |
                    (glyph + 28 * bg / 255) << 8 | (glyph + 41 * bg / 255);
            }
            int left = vertical ? (reverse ? w - inset - width : inset) : Math.Clamp(middle - width / 2, pad, w - width - pad);
            int top = vertical ? Math.Clamp(middle - height / 2, pad, h - height - pad)
                : reverse ? Math.Max(pad, h - (int)(68 * scale) - height) : inset;
            Present(x + left, y + top, width, height);
        }

        [StructLayout(LayoutKind.Sequential)]
        private struct Rect { public int Left, Top, Right, Bottom; }

        [DllImport("gdi32.dll", CharSet = CharSet.Unicode, ExactSpelling = true)]
        private static extern nint CreateFontW(int height, int width, int angle, int orientation, int weight,
            uint italic, uint underline, uint strike, uint charset, uint output, uint clip, uint quality, uint pitch, string face);
        [DllImport("gdi32.dll")] private static extern int SetBkMode(nint dc, int mode);
        [DllImport("gdi32.dll")] private static extern uint SetTextColor(nint dc, uint color);
        [DllImport("gdi32.dll")] private static extern bool GdiFlush();
        [DllImport("user32.dll", CharSet = CharSet.Unicode, ExactSpelling = true)]
        private static extern int DrawTextW(nint dc, string text, int count, ref Rect rect, uint flags);
    }
}
