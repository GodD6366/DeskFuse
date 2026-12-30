using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;
using Microsoft.UI.Dispatching;
using Windows.Graphics;

namespace DeskFuse.Windows;

public sealed partial class MainWindow
{
    private readonly PointerTrail? _pointerTrail;
    public int PointerTrailMode { get; private set; } = PointerTrail.OnShake;
    public int PointerTrailDurationMs { get; private set; } = 400;

    public bool SetPointerTrail(int mode, int durationMs)
    {
        if (!PointerTrail.IsValid(mode, durationMs)) return false;
        if (mode == PointerTrailMode && durationMs == PointerTrailDurationMs) return true;
        var previous = (PointerTrailMode, PointerTrailDurationMs);
        (PointerTrailMode, PointerTrailDurationMs) = (mode, durationMs);
        if (!SaveUiPreferences())
        {
            (PointerTrailMode, PointerTrailDurationMs) = previous;
            return false;
        }
        _pointerTrail?.Configure(mode, durationMs);
        return true;
    }
}

// Read the desktop cursor after Windows has applied local or injected input.
// No hook, coordinate persistence, or handoff/control traffic is involved.
internal sealed class PointerTrail : IDisposable
{
    internal const int OnShake = 1;
    private const int Always = 2;
    private const int GestureMs = 660;
    private const int IdleMs = 50;
    private const int ActiveMs = 16;
    private readonly DispatcherQueueTimer _timer;
    private readonly Func<bool> _blocked;
    private readonly List<Sample> _points = new(80);
    private readonly PointerTrailLayer _layer = new();
    private int _mode, _duration, _interval;
    private long _lastPoll, _visibleUntil;
    private nint _monitor;
    private float _scale = 1;
    private bool _locked, _disposed;

    internal readonly record struct Sample(int X, int Y, long Time);

    internal PointerTrail(DispatcherQueue queue, Func<bool> blocked, int mode, int durationMs)
    {
        _blocked = blocked;
        _timer = queue.CreateTimer();
        _timer.Tick += OnTick;
        Configure(mode, durationMs);
    }

    internal static bool IsValid(int mode, int durationMs) =>
        mode is >= 0 and <= Always && durationMs is >= 100 and <= 1000 && durationMs % 100 == 0;

    internal void Configure(int mode, int durationMs)
    {
        _mode = mode;
        _duration = durationMs;
        _timer.Stop();
        Reset();
        if (!_disposed && !_locked && _mode != 0) _timer.Start();
    }

    internal void SessionLocked(bool locked)
    {
        _locked = locked;
        Configure(_mode, _duration);
    }

    private void SetInterval(int ms)
    {
        if (_interval == ms) return;
        _interval = ms;
        _timer.Interval = TimeSpan.FromMilliseconds(ms);
    }

    private void Reset()
    {
        _points.Clear();
        _monitor = 0;
        _lastPoll = _visibleUntil = 0;
        _layer.Clear();
        SetInterval(IdleMs);
    }

    private void OnTick(DispatcherQueueTimer sender, object args)
    {
        if (_disposed || _locked || _mode == 0) return;
        var cursor = new CursorInfo { Size = Marshal.SizeOf<CursorInfo>() };
        // GetCursorPos also checks access to the current input desktop. Never
        // keep a trail over a secure desktop or compete with an OLE drag.
        if (_blocked() || !GetCursorInfo(ref cursor) || cursor.Flags != 1 || cursor.Cursor == 0 ||
            !GetCursorPos(out var point) || GetAsyncKeyState(1) < 0 || GetAsyncKeyState(2) < 0 ||
            GetAsyncKeyState(4) < 0 || GetAsyncKeyState(5) < 0 || GetAsyncKeyState(6) < 0)
        {
            if (_points.Count > 0) Reset();
            return;
        }

        long now = Environment.TickCount64;
        long gap = now - _lastPoll;
        _lastPoll = now;
        if (_points.Count > 0 && gap > 130) Reset();
        bool moved = _points.Count == 0 || point.X != _points[^1].X || point.Y != _points[^1].Y;
        if (moved)
        {
            nint monitor = MonitorFromPoint(point, 0);
            if (monitor == 0) { Reset(); return; }
            if (monitor != _monitor)
            {
                Reset();
                _monitor = monitor;
                _scale = Math.Clamp(FileShelfWindow.MonitorDpiForPoint(point) / 96f, 1f, 4f);
            }
            var next = new Sample(point.X, point.Y, now);
            if (_points.Count > 0)
            {
                var last = _points[^1];
                var jump = 460f * _scale;
                if (DistanceSquared(last, next) > jump * jump)
                {
                    _points.Clear();
                    _visibleUntil = 0;
                    _layer.Clear();
                }
                else if (now - last.Time > 150)
                {
                    // The cursor stood still. Restart the line at its old position
                    // without joining an expired stroke to the next one.
                    _points.Clear();
                    _points.Add(last with { Time = now - gap });
                }
            }
            _lastPoll = now;
            _points.Add(next);
            while (_points.Count > 80 || now - _points[0].Time > Math.Max(GestureMs, _duration) + 130)
                _points.RemoveAt(0);
            if (_mode == OnShake && now >= _visibleUntil && IsGesture(now))
                _visibleUntil = now + 2000;
        }

        long idle = now - _points[^1].Time;
        bool show = _mode == Always || now < _visibleUntil;
        if (show && _points.Count > 1 && idle < _duration)
        {
            float fade = _mode == Always ? 1f : Math.Min(1f, (_visibleUntil - now) / 280f);
            _layer.Draw(_points, now, _duration, _scale, fade);
        }
        else _layer.Hide();
        if (idle > Math.Max(_duration, GestureMs) && now >= _visibleUntil && _points.Count > 1)
        {
            var last = _points[^1];
            _points.Clear();
            _points.Add(last);
            _layer.Clear();
        }
        SetInterval(idle < 120 || (show && idle < _duration) ? ActiveMs : IdleMs);
    }

    private static float DistanceSquared(Sample a, Sample b)
    {
        float x = a.X - b.X, y = a.Y - b.Y;
        return x * x + y * y;
    }

    private bool IsGesture(long now)
    {
        if (_points.Count < 5) return false;
        var end = _points[^1];
        int minX = end.X, maxX = end.X, minY = end.Y, maxY = end.Y;
        float area2 = 0, travel = 0;
        int anchorX = end.X, anchorY = end.Y, dirX = 0, dirY = 0, turnsX = 0, turnsY = 0;
        // Try every suffix ending at the cursor. The approach to the gesture
        // must not distort its bounding box or its enclosed area.
        for (int i = _points.Count - 2; i >= 0 && now - _points[i].Time <= GestureMs; --i)
        {
            var p = _points[i];
            var q = _points[i + 1];
            minX = Math.Min(minX, p.X); maxX = Math.Max(maxX, p.X);
            minY = Math.Min(minY, p.Y); maxY = Math.Max(maxY, p.Y);
            travel += MathF.Sqrt(DistanceSquared(p, q));
            area2 += (p.X - end.X) * (float)(q.Y - end.Y) - (q.X - end.X) * (float)(p.Y - end.Y);
            CountTurn(p.X, ref anchorX, ref dirX, ref turnsX);
            CountTurn(p.Y, ref anchorY, ref dirY, ref turnsY);
            if (Math.Max(turnsX, turnsY) >= 3) return true;
            if (travel < 140 * _scale || _points.Count - i < 5) continue;
            float width = maxX - minX, height = maxY - minY;
            float span = Math.Max(width, height);
            if (Math.Min(width, height) >= 32 * _scale && DistanceSquared(p, end) < 0.36f * span * span &&
                Math.Abs(area2) >= width * height) return true;
        }
        return false;
    }

    private void CountTurn(int value, ref int extreme, ref int direction, ref int turns)
    {
        int delta = value - extreme;
        int sign = Math.Sign(delta);
        if (sign == direction) { extreme = value; return; }
        if (Math.Abs(delta) < 24 * _scale) return;
        if (direction != 0) turns++;
        direction = sign;
        extreme = value;
    }

    public void Dispose()
    {
        _disposed = true;
        _timer.Stop();
        _timer.Tick -= OnTick;
        Reset();
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct CursorInfo
    {
        public int Size, Flags;
        public nint Cursor;
        public PointInt32 ScreenPosition;
    }

    [DllImport("user32.dll")] private static extern bool GetCursorInfo(ref CursorInfo cursor);
    [DllImport("user32.dll")] private static extern bool GetCursorPos(out PointInt32 point);
    [DllImport("user32.dll")] private static extern short GetAsyncKeyState(int key);
    [DllImport("user32.dll")] private static extern nint MonitorFromPoint(PointInt32 point, uint flags);
}
