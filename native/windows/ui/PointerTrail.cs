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
    private bool _paused, _disposed;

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
        if (!_disposed && !_paused && _mode != 0) _timer.Start();
    }

    internal void SetPaused(bool paused)
    {
        if (_paused == paused) return;
        _paused = paused;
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
        if (_disposed || _paused || _mode == 0) return;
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
                    // Discard the old gesture, keeping only the stationary
                    // position observed on the last uninterrupted poll.
                    _points.Clear();
                    _visibleUntil = 0;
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
        const int requiredStrokes = 6;
        if (_points.Count <= requiredStrokes) return false;
        var end = _points[^1];
        double minimum = 48 * _scale;
        double axisX = 0, axisY = 0, start = 0, extreme = 0, travel = 0, projected = 0;
        double low = double.NegativeInfinity, high = double.PositiveInfinity;
        long startTime = end.Time, extremeTime = end.Time;
        int direction = 0, strokes = 0;

        void FinishStroke()
        {
            projected += Math.Abs(extreme - start);
            low = Math.Max(low, Math.Min(start, extreme));
            high = Math.Min(high, Math.Max(start, extreme));
        }

        // Work backwards so the approach to a shake doesn't set its axis.
        for (int i = _points.Count - 2; i >= 0 && now - _points[i].Time <= GestureMs; --i)
        {
            var p = _points[i];
            travel += Math.Sqrt(DistanceSquared(p, _points[i + 1]));
            double dx = p.X - end.X, dy = p.Y - end.Y;
            if (direction == 0)
            {
                double distance = Math.Sqrt(dx * dx + dy * dy);
                if (distance < minimum) continue;
                axisX = dx / distance;
                axisY = dy / distance;
                extreme = distance;
                direction = 1;
                strokes = 1;
            }
            else
            {
                double position = dx * axisX + dy * axisY;
                double delta = (position - extreme) * direction;
                if (delta <= -minimum)
                {
                    FinishStroke();
                    start = extreme;
                    startTime = extremeTime;
                    direction = -direction;
                    strokes++;
                }
                else if (delta <= 0) continue;
                extreme = position;
            }
            extremeTime = p.Time;
            if (startTime - extremeTime > 160) return false;
            if (strokes == requiredStrokes)
            {
                FinishStroke();
                return projected >= 0.85 * travel && high - low >= minimum / 2;
            }
        }
        return false;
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
