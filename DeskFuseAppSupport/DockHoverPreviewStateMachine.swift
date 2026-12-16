import Foundation

public struct DockHoverPoint: Equatable, Sendable {
    public var x: Double
    public var y: Double

    public init(x: Double, y: Double) {
        self.x = x
        self.y = y
    }

    public func distanceSquared(to other: DockHoverPoint) -> Double {
        let dx = x - other.x
        let dy = y - other.y
        return dx * dx + dy * dy
    }
}

public struct DockHoverRect: Equatable, Sendable {
    public var minX: Double
    public var minY: Double
    public var width: Double
    public var height: Double

    public init(minX: Double, minY: Double, width: Double, height: Double) {
        self.minX = minX
        self.minY = minY
        self.width = width
        self.height = height
    }

    public var maxX: Double { minX + width }
    public var maxY: Double { minY + height }
    public var midX: Double { minX + width / 2 }
    public var midY: Double { minY + height / 2 }
}

public struct DockHoverPreviewConfig: Equatable, Sendable {
    public var openDelayMs: Int
    public var closeGraceMs: Int
    public var warmWindowMs: Int
    public var gateMoveThreshold: Double
    public var dockGap: Double
    public var screenMargin: Double

    public init(
        openDelayMs: Int = 420,
        closeGraceMs: Int = 180,
        warmWindowMs: Int = 350,
        gateMoveThreshold: Double = 3.0,
        dockGap: Double = 10.0,
        screenMargin: Double = 12.0
    ) {
        self.openDelayMs = openDelayMs
        self.closeGraceMs = closeGraceMs
        self.warmWindowMs = warmWindowMs
        self.gateMoveThreshold = gateMoveThreshold
        self.dockGap = dockGap
        self.screenMargin = screenMargin
    }
}

public enum DockHoverPreviewPhase<ID: Hashable & Sendable>: Equatable, Sendable {
    case idle
    case pendingOpen(id: ID, deadlineMs: Int64)
    case visible(id: ID)
    case hoveringPreview(id: ID)
    case pendingClose(id: ID, deadlineMs: Int64)
}

public enum DockHoverPreviewEffect<ID: Hashable & Sendable>: Equatable, Sendable {
    case none
    case scheduleTimer(afterMs: Int)
    case cancelTimer
    case show(id: ID)
    case switchTo(id: ID)
    case hide
}

public struct DockHoverPreviewStateMachine<ID: Hashable & Sendable>: Equatable, Sendable {
    public let config: DockHoverPreviewConfig
    public private(set) var phase: DockHoverPreviewPhase<ID> = .idle
    public private(set) var suppressedPointer: DockHoverPoint? = nil
    private var lastClosedAtMs: Int64? = nil

    public init(config: DockHoverPreviewConfig = DockHoverPreviewConfig()) {
        self.config = config
    }

    public var activeEntryID: ID? {
        switch phase {
        case .visible(let id), .hoveringPreview(let id), .pendingClose(let id, _):
            id
        case .idle, .pendingOpen:
            nil
        }
    }

    public mutating func pointerEnteredCard(
        _ id: ID,
        at point: DockHoverPoint,
        nowMs: Int64
    ) -> DockHoverPreviewEffect<ID> {
        if let suppressed = suppressedPointer {
            let thresholdSq = config.gateMoveThreshold * config.gateMoveThreshold
            if point.distanceSquared(to: suppressed) <= thresholdSq {
                return .none
            }
            suppressedPointer = nil
        }

        switch phase {
        case .idle:
            if let closedAt = lastClosedAtMs,
               nowMs >= closedAt,
               nowMs - closedAt <= Int64(config.warmWindowMs) {
                phase = .visible(id: id)
                lastClosedAtMs = nil
                return .show(id: id)
            }
            phase = .pendingOpen(id: id, deadlineMs: nowMs + Int64(config.openDelayMs))
            return .scheduleTimer(afterMs: config.openDelayMs)

        case .pendingOpen(let current, _):
            if current == id {
                return .none
            }
            phase = .pendingOpen(id: id, deadlineMs: nowMs + Int64(config.openDelayMs))
            return .scheduleTimer(afterMs: config.openDelayMs)

        case .visible(let current), .hoveringPreview(let current):
            phase = .visible(id: id)
            if current == id {
                return .none
            }
            return .switchTo(id: id)

        case .pendingClose(let current, _):
            phase = .visible(id: id)
            if current == id {
                return .cancelTimer
            }
            return .switchTo(id: id)
        }
    }

    public mutating func pointerExitedCard(_ id: ID, nowMs: Int64) -> DockHoverPreviewEffect<ID> {
        switch phase {
        case .pendingOpen(let current, _) where current == id:
            phase = .idle
            return .cancelTimer
        case .visible(let current) where current == id:
            phase = .pendingClose(id: id, deadlineMs: nowMs + Int64(config.closeGraceMs))
            return .scheduleTimer(afterMs: config.closeGraceMs)
        default:
            return .none
        }
    }

    public mutating func pointerEnteredNonPreviewCard(nowMs: Int64) -> DockHoverPreviewEffect<ID> {
        switch phase {
        case .idle:
            return .none
        case .pendingOpen:
            phase = .idle
            return .cancelTimer
        case .visible, .hoveringPreview, .pendingClose:
            phase = .idle
            lastClosedAtMs = nowMs
            return .hide
        }
    }

    public mutating func pointerEnteredPreview() -> DockHoverPreviewEffect<ID> {
        switch phase {
        case .visible(let id), .pendingClose(let id, _):
            phase = .hoveringPreview(id: id)
            return .cancelTimer
        default:
            return .none
        }
    }

    public mutating func pointerExitedPreview(nowMs: Int64) -> DockHoverPreviewEffect<ID> {
        switch phase {
        case .hoveringPreview(let id):
            phase = .pendingClose(id: id, deadlineMs: nowMs + Int64(config.closeGraceMs))
            return .scheduleTimer(afterMs: config.closeGraceMs)
        default:
            return .none
        }
    }

    public mutating func timerFired(nowMs: Int64) -> DockHoverPreviewEffect<ID> {
        switch phase {
        case .pendingOpen(let id, let deadline):
            let remaining = deadline - nowMs
            if remaining > 0 {
                return .scheduleTimer(afterMs: Int(min(Int64(Int.max), remaining)))
            }
            phase = .visible(id: id)
            return .show(id: id)
        case .pendingClose(_, let deadline):
            let remaining = deadline - nowMs
            if remaining > 0 {
                return .scheduleTimer(afterMs: Int(min(Int64(Int.max), remaining)))
            }
            phase = .idle
            lastClosedAtMs = nowMs
            return .hide
        default:
            return .none
        }
    }

    public mutating func dismissAndSuppress(
        at point: DockHoverPoint?,
        nowMs: Int64,
        preserveWarmWindow: Bool = false
    ) -> DockHoverPreviewEffect<ID> {
        if let point {
            suppressedPointer = point
        }
        let wasVisible: Bool
        let hadTimer: Bool
        switch phase {
        case .visible, .hoveringPreview:
            wasVisible = true
            hadTimer = false
        case .pendingClose:
            wasVisible = true
            hadTimer = true
        case .pendingOpen:
            wasVisible = false
            hadTimer = true
        case .idle:
            wasVisible = false
            hadTimer = false
        }
        phase = .idle
        lastClosedAtMs = preserveWarmWindow ? nowMs : nil
        if wasVisible {
            return .hide
        }
        if hadTimer {
            return .cancelTimer
        }
        return .none
    }

    public mutating func reset() {
        phase = .idle
        suppressedPointer = nil
        lastClosedAtMs = nil
    }
}

public enum DockHoverPreviewLayout {
    public static func frameAboveDock(
        cardRect: DockHoverRect,
        dockRect: DockHoverRect,
        visibleScreen: DockHoverRect,
        preferredSize: (width: Double, height: Double),
        gap: Double = 10,
        margin: Double = 12
    ) -> DockHoverRect {
        let aboveMinY = dockRect.maxY + gap
        let aboveMaxY = visibleScreen.maxY - margin
        let maxHeight = max(120, aboveMaxY - aboveMinY)
        let maxWidth = max(280, visibleScreen.width - margin * 2)
        let width = min(max(260, preferredSize.width), maxWidth)
        let height = min(max(110, preferredSize.height), maxHeight)
        let minXBound = visibleScreen.minX + margin
        let maxXBound = max(minXBound, visibleScreen.maxX - margin - width)
        let x = min(max(cardRect.midX - width / 2, minXBound), maxXBound)
        let y = aboveMinY
        return DockHoverRect(minX: x, minY: y, width: width, height: height)
    }

    public static func fittedImageSize(
        pixelWidth: Double,
        pixelHeight: Double,
        availableWidth: Double,
        availableHeight: Double,
        footerHeight: Double = 32
    ) -> (width: Double, height: Double) {
        guard pixelWidth > 0, pixelHeight > 0 else {
            return (280, 160)
        }
        let maxImageWidth = max(1, min(availableWidth * 0.8, 960))
        let maxImageHeight = max(1, min(max(140, availableHeight - footerHeight), 720))
        let scale = min(1.0, min(maxImageWidth / pixelWidth, maxImageHeight / pixelHeight))
        let fitW = pixelWidth * scale
        let fitH = pixelHeight * scale
        return (max(280, fitW), max(160, fitH + footerHeight))
    }
}

public enum DockRailScrollPolicy {
    public static let jumpToStartThreshold: Double = 12.0

    public static func shouldShowJumpToStart(
        horizontalOffset: Double,
        hasItems: Bool,
        threshold: Double = jumpToStartThreshold
    ) -> Bool {
        hasItems && horizontalOffset > threshold
    }
}

public enum DockHoverPreviewTextPolicy {
    /// Upper bound on UTF-8 bytes for a text preview that could possibly fit inside a 252pt-wide
    /// 6-line dock card without truncating. Larger previews skip hidden layout measurement.
    public static let maxInlineMeasurementUTF8Bytes = 600

    public static func isDefinitelyTruncated(
        preview: String,
        textByteCount: Int,
        maxLines: Int,
        isLocal: Bool = true
    ) -> Bool {
        let trimmed = preview.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return true }
        if !isLocal && textByteCount == 0 { return true }
        if textByteCount > 0 && preview.utf8.count < textByteCount { return true }
        if preview.utf8.count > maxInlineMeasurementUTF8Bytes { return true }
        return explicitLineCountExceeds(preview, maxLines: maxLines)
    }

    /// Strips trailing newline characters so an invisible trailing `\n` does not cause
    /// a fully visible 6-line card to be misclassified as truncated.
    public static func trimmingTrailingNewlines(_ text: String) -> String {
        var end = text.endIndex
        while end > text.startIndex {
            let prev = text.index(before: end)
            let ch = text[prev]
            if ch == "\n" || ch == "\r" || ch == "\r\n" {
                end = prev
            } else {
                break
            }
        }
        return end == text.endIndex ? text : String(text[..<end])
    }

    /// Counts explicit lines ignoring trailing newlines so a short text copied with a trailing
    /// newline still goes through exact layout measurement.
    public static func explicitLineCountExceeds(_ text: String, maxLines: Int) -> Bool {
        let content = trimmingTrailingNewlines(text)
        guard maxLines > 0 else { return !content.isEmpty }
        var lineCount = 1
        for ch in content where ch == "\n" || ch == "\r" || ch == "\r\n" {
            lineCount += 1
            if lineCount > maxLines {
                return true
            }
        }
        return false
    }

    public static func shouldAllowHoverPreview(
        isTextCard: Bool,
        isDefinitelyTruncated: Bool,
        isVisuallyTruncated: Bool
    ) -> Bool {
        guard isTextCard else { return true }
        return isDefinitelyTruncated || isVisuallyTruncated
    }
}
