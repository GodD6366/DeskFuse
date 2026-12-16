@testable import DeskFuseAppSupport
import Foundation
import Testing

struct DockHoverPreviewTests {
    @Test func coldOpenAndEarlyCancelBehavior() {
        var sm = DockHoverPreviewStateMachine<String>()
        let point = DockHoverPoint(x: 200, y: 120)

        let entered = sm.pointerEnteredCard("A", at: point, nowMs: 1_000)
        #expect(entered == .scheduleTimer(afterMs: 420))
        #expect(sm.phase == .pendingOpen(id: "A", deadlineMs: 1_420))
        #expect(sm.activeEntryID == nil)

        // Firing before deadline reschedules for the remaining time so early timer wakeups never stall.
        #expect(sm.timerFired(nowMs: 1_419) == .scheduleTimer(afterMs: 1))
        #expect(sm.phase == .pendingOpen(id: "A", deadlineMs: 1_420))

        // Exiting before deadline cancels open cleanly.
        let exited = sm.pointerExitedCard("A", nowMs: 1_200)
        #expect(exited == .cancelTimer)
        #expect(sm.phase == .idle)

        // Re-entering and letting timer fire opens cold preview.
        #expect(sm.pointerEnteredCard("A", at: point, nowMs: 2_000) == .scheduleTimer(afterMs: 420))
        #expect(sm.timerFired(nowMs: 2_420) == .show(id: "A"))
        #expect(sm.phase == .visible(id: "A"))
        #expect(sm.activeEntryID == "A")
    }

    @Test func movingBetweenCardsBeforeColdOpenRestartsTimer() {
        var sm = DockHoverPreviewStateMachine<String>()
        #expect(sm.pointerEnteredCard("A", at: DockHoverPoint(x: 100, y: 100), nowMs: 1_000) == .scheduleTimer(afterMs: 420))
        // Re-entering same pending card is a no-op.
        #expect(sm.pointerEnteredCard("A", at: DockHoverPoint(x: 104, y: 100), nowMs: 1_100) == .none)
        // Moving to B before A opens restarts timer for B.
        #expect(sm.pointerEnteredCard("B", at: DockHoverPoint(x: 360, y: 100), nowMs: 1_200) == .scheduleTimer(afterMs: 420))
        #expect(sm.phase == .pendingOpen(id: "B", deadlineMs: 1_620))
        #expect(sm.timerFired(nowMs: 1_620) == .show(id: "B"))
        #expect(sm.phase == .visible(id: "B"))
    }

    @Test func immediateZeroMsSwitchWhileVisibleAndDuringCloseGrace() {
        var sm = DockHoverPreviewStateMachine<String>()
        _ = sm.pointerEnteredCard("A", at: DockHoverPoint(x: 100, y: 100), nowMs: 1_000)
        #expect(sm.timerFired(nowMs: 1_420) == .show(id: "A"))

        // Immediate 0ms switch A -> B while visible.
        let switchedDirect = sm.pointerEnteredCard("B", at: DockHoverPoint(x: 360, y: 100), nowMs: 1_500)
        #expect(switchedDirect == .switchTo(id: "B"))
        #expect(sm.phase == .visible(id: "B"))
        #expect(sm.activeEntryID == "B")

        // Leave B into grace period, then enter C -> immediate 0ms switch!
        let grace = sm.pointerExitedCard("B", nowMs: 1_600)
        #expect(grace == .scheduleTimer(afterMs: 180))
        #expect(sm.phase == .pendingClose(id: "B", deadlineMs: 1_780))
        #expect(sm.activeEntryID == "B")

        let switchedFromGrace = sm.pointerEnteredCard("C", at: DockHoverPoint(x: 620, y: 100), nowMs: 1_650)
        #expect(switchedFromGrace == .switchTo(id: "C"))
        #expect(sm.phase == .visible(id: "C"))

        // Leave C into grace, then re-enter C -> cancel close timer without re-switching.
        _ = sm.pointerExitedCard("C", nowMs: 1_700)
        let reenteredSame = sm.pointerEnteredCard("C", at: DockHoverPoint(x: 625, y: 100), nowMs: 1_740)
        #expect(reenteredSame == .cancelTimer)
        #expect(sm.phase == .visible(id: "C"))
    }

    @Test func hoveringPreviewSurfaceKeepsPreviewOpenAndWarmWindowReopens() {
        var sm = DockHoverPreviewStateMachine<String>()
        _ = sm.pointerEnteredCard("A", at: DockHoverPoint(x: 150, y: 120), nowMs: 1_000)
        _ = sm.timerFired(nowMs: 1_420)

        // Move mouse across gap from card A toward preview window.
        #expect(sm.pointerExitedCard("A", nowMs: 2_000) == .scheduleTimer(afterMs: 180))
        #expect(sm.pointerEnteredPreview() == .cancelTimer)
        #expect(sm.phase == .hoveringPreview(id: "A"))
        #expect(sm.activeEntryID == "A")

        // Exiting preview starts close grace, firing closes and records lastClosedAtMs.
        #expect(sm.pointerExitedPreview(nowMs: 2_500) == .scheduleTimer(afterMs: 180))
        #expect(sm.phase == .pendingClose(id: "A", deadlineMs: 2_680))
        #expect(sm.timerFired(nowMs: 2_680) == .hide)
        #expect(sm.phase == .idle)
        #expect(sm.activeEntryID == nil)

        // Re-entering another card within warmWindowMs (350ms) opens immediately!
        #expect(sm.pointerEnteredCard("B", at: DockHoverPoint(x: 420, y: 120), nowMs: 2_900) == .show(id: "B"))
        #expect(sm.phase == .visible(id: "B"))

        // Close again and wait past warmWindowMs -> cold open delay applies.
        _ = sm.pointerExitedCard("B", nowMs: 3_000)
        #expect(sm.timerFired(nowMs: 3_180) == .hide)
        #expect(sm.pointerEnteredCard("C", at: DockHoverPoint(x: 680, y: 120), nowMs: 3_600) == .scheduleTimer(afterMs: 420))
    }

    @Test func stationaryPointerHoverGateSuppressesAccidentalTriggerUntilMoved() {
        var sm = DockHoverPreviewStateMachine<String>()
        let stationary = DockHoverPoint(x: 400, y: 140)
        _ = sm.pointerEnteredCard("A", at: stationary, nowMs: 1_000)
        _ = sm.timerFired(nowMs: 1_420)

        // Dismiss via scroll/Esc/Space and suppress stationary pointer.
        #expect(sm.dismissAndSuppress(at: stationary, nowMs: 2_000) == .hide)
        #expect(sm.phase == .idle)
        #expect(sm.suppressedPointer == stationary)

        // Scrolling brings card B under the exact same cursor (or <= 3pt jitter) -> suppressed!
        #expect(sm.pointerEnteredCard("B", at: DockHoverPoint(x: 402, y: 142), nowMs: 2_100) == .none)
        #expect(sm.phase == .idle)
        #expect(sm.suppressedPointer == stationary)

        // Moving pointer past gateMoveThreshold (> 3pt) clears gate and schedules open.
        #expect(sm.pointerEnteredCard("B", at: DockHoverPoint(x: 404, y: 140), nowMs: 2_200) == .scheduleTimer(afterMs: 420))
        #expect(sm.suppressedPointer == nil)
        #expect(sm.phase == .pendingOpen(id: "B", deadlineMs: 2_620))

        // Dismiss while pendingOpen cancels timer.
        #expect(sm.dismissAndSuppress(at: DockHoverPoint(x: 404, y: 140), nowMs: 2_300) == .cancelTimer)
        #expect(sm.dismissAndSuppress(at: nil, nowMs: 2_400) == .none)

        // Reset clears suppression and warm window.
        sm.reset()
        #expect(sm.suppressedPointer == nil)
        #expect(sm.phase == .idle)
    }

    @Test func frameAboveDockNeverOverlapsDockAndClampsToVisibleScreen() {
        let screen = DockHoverRect(minX: 0, minY: 0, width: 1440, height: 900)
        let dock = DockHoverRect(minX: 8, minY: 0, width: 1424, height: 320)

        // Centered card: preview centers over card and sits strictly above dock + gap.
        let centerCard = DockHoverRect(minX: 600, minY: 14, width: 252, height: 234)
        let centered = DockHoverPreviewLayout.frameAboveDock(
            cardRect: centerCard,
            dockRect: dock,
            visibleScreen: screen,
            preferredSize: (width: 500, height: 340)
        )
        #expect(centered.minY >= dock.maxY + 10)
        #expect(centered.minY == 330)
        #expect(centered.maxY <= screen.maxY - 12)
        #expect(abs(centered.midX - centerCard.midX) < 0.001)
        #expect(centered.width == 500)
        #expect(centered.height == 340)

        // Leftmost card: clamped to left margin without overlapping dock.
        let leftCard = DockHoverRect(minX: 20, minY: 14, width: 252, height: 234)
        let leftFrame = DockHoverPreviewLayout.frameAboveDock(
            cardRect: leftCard,
            dockRect: dock,
            visibleScreen: screen,
            preferredSize: (width: 600, height: 420)
        )
        #expect(leftFrame.minX == screen.minX + 12)
        #expect(leftFrame.minY >= dock.maxY + 10)

        // Rightmost card with oversized preferred dimensions: clamped to right margin and available height above dock.
        let rightCard = DockHoverRect(minX: 1180, minY: 14, width: 252, height: 234)
        let rightFrame = DockHoverPreviewLayout.frameAboveDock(
            cardRect: rightCard,
            dockRect: dock,
            visibleScreen: screen,
            preferredSize: (width: 2400, height: 1800)
        )
        #expect(rightFrame.minY >= dock.maxY + 10)
        #expect(rightFrame.maxX <= screen.maxX - 12 + 0.001)
        #expect(rightFrame.minX >= screen.minX + 12 - 0.001)
        #expect(rightFrame.maxY <= screen.maxY - 12 + 0.001)

        // Secondary display with non-zero origin.
        let secondScreen = DockHoverRect(minX: 1440, minY: 120, width: 1280, height: 800)
        let secondDock = DockHoverRect(minX: 1448, minY: 120, width: 1264, height: 320)
        let secondCard = DockHoverRect(minX: 1460, minY: 134, width: 252, height: 234)
        let secondFrame = DockHoverPreviewLayout.frameAboveDock(
            cardRect: secondCard,
            dockRect: secondDock,
            visibleScreen: secondScreen,
            preferredSize: (width: 480, height: 300)
        )
        #expect(secondFrame.minX == secondScreen.minX + 12)
        #expect(secondFrame.minY == secondDock.maxY + 10)
        #expect(secondFrame.maxY <= secondScreen.maxY - 12)
    }

    @Test func fittedImageSizePreservesAspectRatioWithoutCropping() {
        // 16:9 landscape screenshot.
        let landscape = DockHoverPreviewLayout.fittedImageSize(
            pixelWidth: 1920,
            pixelHeight: 1080,
            availableWidth: 1416,
            availableHeight: 558
        )
        #expect(landscape.width <= 960 + 0.001)
        #expect(landscape.height <= 558 + 0.001)
        let landscapeImageHeight = landscape.height - 32
        #expect(abs((landscape.width / landscapeImageHeight) - (1920.0 / 1080.0)) < 0.01)

        // Portrait 1:2 image constrained by height.
        let portrait = DockHoverPreviewLayout.fittedImageSize(
            pixelWidth: 800,
            pixelHeight: 1600,
            availableWidth: 1416,
            availableHeight: 558
        )
        #expect(portrait.width >= 280)
        #expect(portrait.height <= 558 + 0.001)

        // Small image stays crisp (no upscaling) and obeys minimum dimensions.
        let small = DockHoverPreviewLayout.fittedImageSize(
            pixelWidth: 320,
            pixelHeight: 200,
            availableWidth: 1416,
            availableHeight: 558
        )
        #expect(abs(small.width - 320) < 0.01)
        #expect(abs(small.height - 232) < 0.01)

        let tiny = DockHoverPreviewLayout.fittedImageSize(
            pixelWidth: 80,
            pixelHeight: 60,
            availableWidth: 1416,
            availableHeight: 558
        )
        #expect(tiny.width == 280)
        #expect(tiny.height == 160)

        let invalid = DockHoverPreviewLayout.fittedImageSize(
            pixelWidth: 0,
            pixelHeight: 0,
            availableWidth: 1416,
            availableHeight: 558
        )
        #expect(invalid.width == 280)
        #expect(invalid.height == 160)
    }

    @Test func enteringNonPreviewCardCancelsPendingHidesVisibleAndPreservesWarmWindow() {
        var sm = DockHoverPreviewStateMachine<String>()
        let point = DockHoverPoint(x: 200, y: 120)

        // From idle, hovering a fully-displayed text card does nothing.
        #expect(sm.pointerEnteredNonPreviewCard(nowMs: 500) == .none)
        #expect(sm.phase == .idle)

        // From pendingOpen, moving onto a fully-displayed text card cancels the open timer.
        #expect(sm.pointerEnteredCard("A", at: point, nowMs: 1_000) == .scheduleTimer(afterMs: 420))
        #expect(sm.pointerEnteredNonPreviewCard(nowMs: 1_100) == .cancelTimer)
        #expect(sm.phase == .idle)
        #expect(sm.activeEntryID == nil)

        // From visible, moving onto a fully-displayed text card hides immediately and keeps the warm window.
        #expect(sm.pointerEnteredCard("A", at: point, nowMs: 2_000) == .scheduleTimer(afterMs: 420))
        #expect(sm.timerFired(nowMs: 2_420) == .show(id: "A"))
        #expect(sm.pointerEnteredNonPreviewCard(nowMs: 2_600) == .hide)
        #expect(sm.phase == .idle)
        #expect(sm.activeEntryID == nil)

        // Sliding across a short text card to another previewable card within warmWindowMs reopens immediately.
        #expect(sm.pointerEnteredCard("C", at: DockHoverPoint(x: 700, y: 120), nowMs: 2_850) == .show(id: "C"))
        #expect(sm.phase == .visible(id: "C"))

        // From pendingClose, entering a non-preview card also hides immediately without waiting for closeGraceMs.
        #expect(sm.pointerExitedCard("C", nowMs: 3_000) == .scheduleTimer(afterMs: 180))
        #expect(sm.pointerEnteredNonPreviewCard(nowMs: 3_050) == .hide)
        #expect(sm.phase == .idle)

        // After warmWindowMs expires, next previewable card uses cold delay again.
        #expect(sm.pointerEnteredCard("D", at: DockHoverPoint(x: 960, y: 120), nowMs: 3_500) == .scheduleTimer(afterMs: 420))
    }

    @Test func dockRailScrollPolicyShowsJumpToStartOnlyWhenScrolledPastThreshold() {
        #expect(!DockRailScrollPolicy.shouldShowJumpToStart(horizontalOffset: 0, hasItems: true))
        #expect(!DockRailScrollPolicy.shouldShowJumpToStart(horizontalOffset: -18, hasItems: true))
        #expect(!DockRailScrollPolicy.shouldShowJumpToStart(horizontalOffset: 12, hasItems: true))
        #expect(DockRailScrollPolicy.shouldShowJumpToStart(horizontalOffset: 12.5, hasItems: true))
        #expect(DockRailScrollPolicy.shouldShowJumpToStart(horizontalOffset: 260, hasItems: true))
        #expect(!DockRailScrollPolicy.shouldShowJumpToStart(horizontalOffset: 260, hasItems: false))
        #expect(!DockRailScrollPolicy.shouldShowJumpToStart(horizontalOffset: .nan, hasItems: true))
    }

    @Test func dockHoverTextPolicyHandlesCompleteAndTruncatedTexts() {
        // Non-text cards (image/link/file) always allow hover preview.
        #expect(DockHoverPreviewTextPolicy.shouldAllowHoverPreview(
            isTextCard: false,
            isDefinitelyTruncated: false,
            isVisuallyTruncated: false
        ))

        // Short text fitting inside 6 lines is not definitely truncated; hover is suppressed when not visually truncated.
        let shortText = "brew install deskfuse"
        let shortDefTrunc = DockHoverPreviewTextPolicy.isDefinitelyTruncated(
            preview: shortText,
            textByteCount: shortText.utf8.count,
            maxLines: 6
        )
        #expect(!shortDefTrunc)
        #expect(!DockHoverPreviewTextPolicy.shouldAllowHoverPreview(
            isTextCard: true,
            isDefinitelyTruncated: shortDefTrunc,
            isVisuallyTruncated: false
        ))
        // If layout reports visual wrapping truncation (e.g. narrow box or long wrapped line), hover is enabled.
        #expect(DockHoverPreviewTextPolicy.shouldAllowHoverPreview(
            isTextCard: true,
            isDefinitelyTruncated: shortDefTrunc,
            isVisuallyTruncated: true
        ))

        // Exactly 6 lines with a trailing newline still delegates to visual measurement (not definitely truncated).
        let sixLinesTrailingNewline = "1\n2\n3\n4\n5\n6\n"
        #expect(!DockHoverPreviewTextPolicy.explicitLineCountExceeds(sixLinesTrailingNewline, maxLines: 6))
        #expect(DockHoverPreviewTextPolicy.trimmingTrailingNewlines(sixLinesTrailingNewline) == "1\n2\n3\n4\n5\n6")

        // 7 lines exceeds 6-line card; 6 lines exceeds 5-line custom-title card.
        #expect(DockHoverPreviewTextPolicy.explicitLineCountExceeds("1\n2\n3\n4\n5\n6\n7", maxLines: 6))
        #expect(DockHoverPreviewTextPolicy.explicitLineCountExceeds("1\n2\n3\n4\n5\n6", maxLines: 5))
        #expect(DockHoverPreviewTextPolicy.explicitLineCountExceeds("1\r\n2\r\n3\r\n4\r\n5\r\n6\r\n7", maxLines: 6))

        // Stored preview shorter than full textByteCount is definitely truncated.
        #expect(DockHoverPreviewTextPolicy.isDefinitelyTruncated(
            preview: shortText,
            textByteCount: shortText.utf8.count + 20,
            maxLines: 6
        ))

        // Over byte upper bound or empty/remote-unknown text is definitely truncated.
        let longText = String(repeating: "a", count: DockHoverPreviewTextPolicy.maxInlineMeasurementUTF8Bytes + 1)
        #expect(DockHoverPreviewTextPolicy.isDefinitelyTruncated(
            preview: longText,
            textByteCount: longText.utf8.count,
            maxLines: 6
        ))
        #expect(DockHoverPreviewTextPolicy.isDefinitelyTruncated(preview: "   ", textByteCount: 0, maxLines: 6))
        #expect(DockHoverPreviewTextPolicy.isDefinitelyTruncated(
            preview: shortText,
            textByteCount: 0,
            maxLines: 6,
            isLocal: false
        ))
    }
}
