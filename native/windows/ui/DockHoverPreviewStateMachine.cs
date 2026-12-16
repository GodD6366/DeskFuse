using System;
using Windows.Graphics;

namespace DeskFuse.Windows;

internal readonly record struct DockHoverPoint(double X, double Y)
{
    public double DistanceSquared(DockHoverPoint other)
    {
        double dx = X - other.X;
        double dy = Y - other.Y;
        return dx * dx + dy * dy;
    }
}

internal sealed record DockHoverPreviewConfig(
    int OpenDelayMs = 420,
    int CloseGraceMs = 180,
    int WarmWindowMs = 350,
    double GateMoveThresholdPx = 3.0,
    double DockGapDip = 10.0,
    double ScreenMarginDip = 12.0)
{
    public static DockHoverPreviewConfig Default { get; } = new();
}

internal enum DockHoverPhaseKind
{
    Idle,
    PendingOpen,
    Visible,
    HoveringPreview,
    PendingClose,
}

internal enum DockHoverEffectKind
{
    None,
    ScheduleTimer,
    CancelTimer,
    Show,
    SwitchTo,
    Hide,
}

internal readonly record struct DockHoverEffect(
    DockHoverEffectKind Kind,
    string? ItemId = null,
    int DelayMs = 0);

/// <summary>
/// Pure state machine and strictly-above-dock geometry helper for horizontal dock hover preview.
/// Mirrors macOS <c>DockHoverPreviewStateMachine</c>: delayed initial open, 0ms instant A-&gt;B
/// switching once visible, close grace period for moving onto the preview, warm reopen window,
/// and stationary pointer suppression after keyboard/scroll/menu dismissal.
/// </summary>
internal sealed class DockHoverPreviewStateMachine
{
    private DockHoverPhaseKind _phase = DockHoverPhaseKind.Idle;
    private string? _phaseItemId;
    private long _deadlineMs;
    private long? _lastClosedAtMs;
    private DockHoverPoint? _suppressedPointer;

    public DockHoverPreviewConfig Config { get; }

    public DockHoverPhaseKind Phase => _phase;

    public bool IsSuppressed => _suppressedPointer is not null;

    public string? ActiveItemId =>
        _phase is DockHoverPhaseKind.Visible or DockHoverPhaseKind.HoveringPreview or DockHoverPhaseKind.PendingClose
            ? _phaseItemId
            : null;

    public DockHoverPreviewStateMachine(DockHoverPreviewConfig? config = null)
    {
        Config = config ?? DockHoverPreviewConfig.Default;
    }

    public DockHoverEffect PointerEnteredCard(string itemId, DockHoverPoint point, long nowMs, double dpiScale = 1.0)
    {
        if (string.IsNullOrEmpty(itemId))
        {
            return new DockHoverEffect(DockHoverEffectKind.None);
        }

        if (_suppressedPointer is { } suppressed)
        {
            double threshold = Config.GateMoveThresholdPx * Math.Max(1.0, dpiScale);
            if (point.DistanceSquared(suppressed) <= threshold * threshold)
            {
                return new DockHoverEffect(DockHoverEffectKind.None);
            }
            _suppressedPointer = null;
        }

        switch (_phase)
        {
            case DockHoverPhaseKind.Idle:
                if (_lastClosedAtMs is { } closedAt &&
                    nowMs >= closedAt &&
                    (nowMs - closedAt) <= Config.WarmWindowMs)
                {
                    _phase = DockHoverPhaseKind.Visible;
                    _phaseItemId = itemId;
                    _deadlineMs = 0;
                    _lastClosedAtMs = null;
                    return new DockHoverEffect(DockHoverEffectKind.Show, itemId);
                }

                _phase = DockHoverPhaseKind.PendingOpen;
                _phaseItemId = itemId;
                _deadlineMs = nowMs + Config.OpenDelayMs;
                return new DockHoverEffect(DockHoverEffectKind.ScheduleTimer, itemId, Config.OpenDelayMs);

            case DockHoverPhaseKind.PendingOpen:
                if (string.Equals(_phaseItemId, itemId, StringComparison.Ordinal))
                {
                    return new DockHoverEffect(DockHoverEffectKind.None);
                }

                _phaseItemId = itemId;
                _deadlineMs = nowMs + Config.OpenDelayMs;
                return new DockHoverEffect(DockHoverEffectKind.ScheduleTimer, itemId, Config.OpenDelayMs);

            case DockHoverPhaseKind.Visible:
            case DockHoverPhaseKind.HoveringPreview:
            case DockHoverPhaseKind.PendingClose:
                if (string.Equals(_phaseItemId, itemId, StringComparison.Ordinal))
                {
                    bool wasPendingClose = _phase == DockHoverPhaseKind.PendingClose;
                    _phase = DockHoverPhaseKind.Visible;
                    _deadlineMs = 0;
                    return new DockHoverEffect(wasPendingClose ? DockHoverEffectKind.CancelTimer : DockHoverEffectKind.None);
                }

                // Immediate 0ms smooth A->B switch once preview is already open.
                _phase = DockHoverPhaseKind.Visible;
                _phaseItemId = itemId;
                _deadlineMs = 0;
                return new DockHoverEffect(DockHoverEffectKind.SwitchTo, itemId);

            default:
                return new DockHoverEffect(DockHoverEffectKind.None);
        }
    }

    public DockHoverEffect PointerExitedCard(string itemId, long nowMs)
    {
        if (string.IsNullOrEmpty(itemId) || !string.Equals(_phaseItemId, itemId, StringComparison.Ordinal))
        {
            return new DockHoverEffect(DockHoverEffectKind.None);
        }

        if (_phase == DockHoverPhaseKind.PendingOpen)
        {
            _phase = DockHoverPhaseKind.Idle;
            _phaseItemId = null;
            _deadlineMs = 0;
            return new DockHoverEffect(DockHoverEffectKind.CancelTimer);
        }

        if (_phase == DockHoverPhaseKind.Visible)
        {
            _phase = DockHoverPhaseKind.PendingClose;
            _deadlineMs = nowMs + Config.CloseGraceMs;
            return new DockHoverEffect(DockHoverEffectKind.ScheduleTimer, itemId, Config.CloseGraceMs);
        }

        return new DockHoverEffect(DockHoverEffectKind.None);
    }

    public DockHoverEffect PointerEnteredNonPreviewCard(long nowMs)
    {
        switch (_phase)
        {
            case DockHoverPhaseKind.Idle:
                return new DockHoverEffect(DockHoverEffectKind.None);
            case DockHoverPhaseKind.PendingOpen:
                _phase = DockHoverPhaseKind.Idle;
                _phaseItemId = null;
                _deadlineMs = 0;
                return new DockHoverEffect(DockHoverEffectKind.CancelTimer);
            case DockHoverPhaseKind.Visible:
            case DockHoverPhaseKind.HoveringPreview:
            case DockHoverPhaseKind.PendingClose:
                _phase = DockHoverPhaseKind.Idle;
                _phaseItemId = null;
                _deadlineMs = 0;
                _lastClosedAtMs = nowMs;
                return new DockHoverEffect(DockHoverEffectKind.Hide);
            default:
                return new DockHoverEffect(DockHoverEffectKind.None);
        }
    }

    public DockHoverEffect PointerEnteredPreview()
    {
        if (_phase is DockHoverPhaseKind.Visible or DockHoverPhaseKind.PendingClose)
        {
            _phase = DockHoverPhaseKind.HoveringPreview;
            _deadlineMs = 0;
            return new DockHoverEffect(DockHoverEffectKind.CancelTimer);
        }

        return new DockHoverEffect(DockHoverEffectKind.None);
    }

    public DockHoverEffect PointerExitedPreview(long nowMs)
    {
        if (_phase == DockHoverPhaseKind.HoveringPreview && _phaseItemId is { } activeId)
        {
            _phase = DockHoverPhaseKind.PendingClose;
            _deadlineMs = nowMs + Config.CloseGraceMs;
            return new DockHoverEffect(DockHoverEffectKind.ScheduleTimer, activeId, Config.CloseGraceMs);
        }

        return new DockHoverEffect(DockHoverEffectKind.None);
    }

    public DockHoverEffect TimerFired(long nowMs)
    {
        if (_phase == DockHoverPhaseKind.PendingOpen && _phaseItemId is { } pendingId)
        {
            long remaining = _deadlineMs - nowMs;
            if (remaining > 0)
            {
                return new DockHoverEffect(
                    DockHoverEffectKind.ScheduleTimer,
                    pendingId,
                    (int)Math.Min(int.MaxValue, remaining));
            }

            _phase = DockHoverPhaseKind.Visible;
            _deadlineMs = 0;
            return new DockHoverEffect(DockHoverEffectKind.Show, pendingId);
        }

        if (_phase == DockHoverPhaseKind.PendingClose && _phaseItemId is { } closingId)
        {
            long remaining = _deadlineMs - nowMs;
            if (remaining > 0)
            {
                return new DockHoverEffect(
                    DockHoverEffectKind.ScheduleTimer,
                    closingId,
                    (int)Math.Min(int.MaxValue, remaining));
            }

            _phase = DockHoverPhaseKind.Idle;
            _phaseItemId = null;
            _deadlineMs = 0;
            _lastClosedAtMs = nowMs;
            return new DockHoverEffect(DockHoverEffectKind.Hide);
        }

        return new DockHoverEffect(DockHoverEffectKind.None);
    }

    public DockHoverEffect DismissAndSuppress(DockHoverPoint? point, long nowMs, bool preserveWarmWindow = false)
    {
        DockHoverEffectKind effectKind = _phase switch
        {
            DockHoverPhaseKind.Visible or DockHoverPhaseKind.HoveringPreview or DockHoverPhaseKind.PendingClose => DockHoverEffectKind.Hide,
            DockHoverPhaseKind.PendingOpen => DockHoverEffectKind.CancelTimer,
            _ => DockHoverEffectKind.None,
        };

        if (preserveWarmWindow)
        {
            if (effectKind == DockHoverEffectKind.Hide)
            {
                _lastClosedAtMs = nowMs;
            }
        }
        else
        {
            _lastClosedAtMs = null;
        }

        _phase = DockHoverPhaseKind.Idle;
        _phaseItemId = null;
        _deadlineMs = 0;
        if (point is { } suppressedPoint)
        {
            _suppressedPointer = suppressedPoint;
        }
        return new DockHoverEffect(effectKind);
    }

    public void Reset()
    {
        _phase = DockHoverPhaseKind.Idle;
        _phaseItemId = null;
        _deadlineMs = 0;
        _lastClosedAtMs = null;
        _suppressedPointer = null;
    }

    /// <summary>
    /// Computes the physical screen frame in the blank area strictly ABOVE the horizontal dock
    /// (Windows top-left coordinate system). Guaranteed <c>y + h &lt;= dockRect.Y - gapPx</c>,
    /// never overlapping the horizontal dock.
    /// </summary>
    public static RectInt32 ComputeFrameAboveDock(
        RectInt32 cardRect,
        RectInt32 dockRect,
        RectInt32 workArea,
        int preferredWidthPx,
        int preferredHeightPx,
        int gapPx,
        int marginPx)
    {
        int aboveTop = workArea.Y + marginPx;
        int aboveBottom = dockRect.Y - gapPx;
        int maxHeight = Math.Max(120, aboveBottom - aboveTop);
        int maxWidth = Math.Max(280, workArea.Width - marginPx * 2);

        int w = Math.Min(Math.Max(260, preferredWidthPx), maxWidth);
        int h = Math.Min(Math.Max(110, preferredHeightPx), maxHeight);

        int minX = workArea.X + marginPx;
        int maxX = Math.Max(minX, workArea.X + workArea.Width - marginPx - w);
        int x = Math.Clamp(cardRect.X + cardRect.Width / 2 - w / 2, minX, maxX);
        int y = aboveBottom - h;

        return new RectInt32(x, y, w, h);
    }

    public const double DockJumpToStartThresholdDip = 12.0;

    public static bool ShouldShowDockJumpToStart(
        double horizontalOffset,
        bool hasItems,
        double thresholdDip = DockJumpToStartThresholdDip)
        => hasItems && horizontalOffset > thresholdDip;

    public static string NormalizeTextForPreviewComparison(string text)
        => text.Replace("\r\n", "\n", StringComparison.Ordinal)
               .Replace('\r', '\n')
               .Trim();

    public static bool IsDockTextFullyDisplayed(
        string displayedText,
        string? fullText,
        bool isTextTrimmed,
        bool requireFullTextMatch = false)
    {
        if (isTextTrimmed || string.IsNullOrWhiteSpace(displayedText))
        {
            return false;
        }

        if (requireFullTextMatch && string.IsNullOrWhiteSpace(fullText))
        {
            return false;
        }

        if (fullText is not null &&
            !string.Equals(
                NormalizeTextForPreviewComparison(fullText),
                NormalizeTextForPreviewComparison(displayedText),
                StringComparison.Ordinal))
        {
            return false;
        }

        return true;
    }
}
