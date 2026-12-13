import DeskFuseCore
import Foundation
import Testing

struct RemoteDesktopGeometryTests {
    @Test func letterboxMapsRetinaVideoToQuartzPointsAndRejectsBars() throws {
        let geometry = try #require(RemoteDesktopGeometry(
            displayBounds: CGRect(x: -1600, y: -720, width: 1600, height: 900),
            encodedSize: CGSize(width: 3200, height: 1800),
            viewerSize: CGSize(width: 800, height: 600), generation: 1
        ))

        #expect(geometry.anchor(at: CGPoint(x: 0, y: 75), generation: 1) == InputAnchor(x: -1600, y: -720))
        let fractional = try #require(geometry.anchor(at: CGPoint(x: 400.25, y: 300.25), generation: 1))
        #expect(abs(fractional.x - (-799.5)) < 0.000_001)
        #expect(abs(fractional.y - (-269.5)) < 0.000_001)
        #expect(geometry.anchor(at: CGPoint(x: 799.75, y: 524.75), generation: 1) == InputAnchor(x: -1, y: 179))

        for point in [CGPoint(x: 400, y: 74.75), CGPoint(x: 400, y: 525),
                      CGPoint(x: -0.25, y: 300), CGPoint(x: 800, y: 300)] {
            #expect(geometry.anchor(at: point, generation: 1) == nil)
        }
    }

    @Test func pillarboxUsesEncodedAspectAndIndependentLogicalAxes() throws {
        let geometry = try #require(RemoteDesktopGeometry(
            displayBounds: CGRect(x: 1600, y: -1200, width: 1000, height: 1200),
            encodedSize: CGSize(width: 1200, height: 1600),
            viewerSize: CGSize(width: 1000, height: 600), generation: 2
        ))

        #expect(geometry.anchor(at: CGPoint(x: 275, y: 0), generation: 2) == InputAnchor(x: 1600, y: -1200))
        #expect(geometry.anchor(at: CGPoint(x: 387.5, y: 450), generation: 2) == InputAnchor(x: 1850, y: -300))
        #expect(geometry.anchor(at: CGPoint(x: 274.75, y: 300), generation: 2) == nil)
        #expect(geometry.anchor(at: CGPoint(x: 725, y: 300), generation: 2) == nil)
        #expect(geometry.anchor(at: CGPoint(x: 500, y: 600), generation: 2) == nil)
    }

    @Test func onePointDisplayRejectsStaleAndNonfiniteInput() throws {
        let geometry = try #require(RemoteDesktopGeometry(
            displayBounds: CGRect(x: -1, y: 0, width: 1, height: 1),
            encodedSize: CGSize(width: 2, height: 2),
            viewerSize: CGSize(width: 8, height: 8), generation: 42
        ))

        let point = CGPoint(x: 7.75, y: 7.75)
        #expect(geometry.anchor(at: point, generation: 42) == InputAnchor(x: -1, y: 0))
        #expect(geometry.anchor(at: point, generation: 41) == nil)
        #expect(geometry.anchor(at: point, generation: 43) == nil)
        #expect(geometry.anchor(at: CGPoint(x: CGFloat.nan, y: 0), generation: 42) == nil)
        #expect(geometry.anchor(at: CGPoint(x: 0, y: CGFloat.infinity), generation: 42) == nil)
    }

    @Test func rejectsMalformedGeometry() {
        let display = CGRect(x: 0, y: 0, width: 1920, height: 1080)
        let encoded = CGSize(width: 1920, height: 1080)
        let viewer = CGSize(width: 800, height: 600)

        for bounds in [CGRect.zero, .null, .infinite,
                       CGRect(x: 0, y: 0, width: -1920, height: 1080),
                       CGRect(x: CGFloat.nan, y: 0, width: 1920, height: 1080),
                       CGRect(x: 999_000, y: 0, width: 1920, height: 1080)] {
            #expect(RemoteDesktopGeometry(displayBounds: bounds, encodedSize: encoded,
                                          viewerSize: viewer, generation: 1) == nil)
        }
        for size in [CGSize.zero, CGSize(width: 100, height: -1),
                     CGSize(width: CGFloat.infinity, height: 100), CGSize(width: 100, height: CGFloat.nan)] {
            #expect(RemoteDesktopGeometry(displayBounds: display, encodedSize: size,
                                          viewerSize: viewer, generation: 1) == nil)
            #expect(RemoteDesktopGeometry(displayBounds: display, encodedSize: encoded,
                                          viewerSize: size, generation: 1) == nil)
        }
        let unrepresentable = CGSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.leastNonzeroMagnitude)
        #expect(RemoteDesktopGeometry(displayBounds: display, encodedSize: unrepresentable,
                                      viewerSize: viewer, generation: 1) == nil)
    }

    @Test func desktopMatchesLongEdgeWithoutStretchingAndMapsVisiblePixels() throws {
        let screen = CGSize(width: 1512, height: 982)
        for source in [CGSize(width: 1920, height: 1080), CGSize(width: 800, height: 600),
                       CGSize(width: 1080, height: 1920)] {
            let rect = RemoteVideoViewport.contentRect(logicalSize: source, containerSize: screen, scaleMode: .fill)
            #expect(rect.midX == screen.width / 2 && rect.midY == screen.height / 2)
            #expect(abs(rect.width / rect.height - source.width / source.height) < 0.000001)
            #expect(source.width > source.height ? rect.width == screen.width : rect.height == screen.height)
            let local = CGPoint(x: rect.minX + rect.width / 4, y: rect.minY + rect.height / 4)
            let point = try #require(RemoteVideoViewport.normalizedPoint(viewPoint: local, in: rect))
            #expect(point == CGPoint(x: 0.25, y: 0.75))
        }
        let wide = RemoteVideoViewport.contentRect(logicalSize: CGSize(width: 1920, height: 1080),
                                                   containerSize: screen, scaleMode: .fill)
        #expect(RemoteVideoViewport.normalizedPoint(viewPoint: CGPoint(x: 700, y: 30), in: wide) == nil)
        let shifted = RemoteVideoViewport.contentRect(logicalSize: CGSize(width: 800, height: 600),
                                                      containerSize: screen, scaleMode: .fill,
                                                      panOffset: CGPoint(x: 500, y: 500))
        #expect(shifted.minX == 0 && shifted.minY == 0)
        #expect(shifted.size == CGSize(width: 1512, height: 1134))
        #expect(RemoteVideoViewport.normalizedPoint(viewPoint: .zero, in: shifted) == CGPoint(x: 0, y: 1))
        #expect(RemoteVideoViewport.contentRect(logicalSize: .zero, containerSize: screen, scaleMode: .fill) == .zero)
    }

    @Test func videoViewportMapsFitAndActualSizeAndRejectsLetterbox() throws {
        let fit = RemoteVideoViewport.contentRect(
            logicalSize: CGSize(width: 1920, height: 1080),
            containerSize: CGSize(width: 1000, height: 1000),
            scaleMode: .fit
        )
        #expect(abs(fit.width - 1000) < 0.01)
        #expect(abs(fit.height - 562.5) < 0.01)
        #expect(abs(fit.minY - 218.75) < 0.01)

        // Clicks inside letterbox bars are rejected unless clamping is requested (during drags).
        #expect(RemoteVideoViewport.normalizedPoint(viewPoint: CGPoint(x: 500, y: 100), in: fit, clamp: false) == nil)
        let clamped = try #require(RemoteVideoViewport.normalizedPoint(viewPoint: CGPoint(x: 500, y: 100), in: fit, clamp: true))
        #expect(abs(clamped.x - 0.5) < 0.001 && abs(clamped.y - 1.0) < 0.001)

        // Top-left in Cocoa (minX, maxY) maps to (0, 0) in Quartz top-left space.
        let topLeft = try #require(RemoteVideoViewport.normalizedPoint(viewPoint: CGPoint(x: fit.minX, y: fit.maxY - 0.001), in: fit))
        #expect(topLeft.x < 0.001 && topLeft.y < 0.001)

        let quartz = try #require(RemoteVideoViewport.quartzPoint(
            normalized: CGPoint(x: 0.5, y: 0.25),
            in: CGRect(x: -1600, y: 0, width: 1600, height: 1000)
        ))
        #expect(abs(quartz.x - (-800)) < 0.001 && abs(quartz.y - 250) < 0.001)

        // 1:1 mode clamps pan offset to overflow bounds.
        let panned = RemoteVideoViewport.contentRect(
            logicalSize: CGSize(width: 2000, height: 1200),
            containerSize: CGSize(width: 1000, height: 800),
            scaleMode: .actualSize,
            panOffset: CGPoint(x: 9999, y: -9999)
        )
        #expect(abs(panned.minX - 0) < 0.01)
        #expect(abs(panned.maxY - 800) < 0.01)
    }

    @Test func binaryVideoFrameAndControlPacketsRoundTripAndRejectMalformed() throws {
        let sid = UUID()
        let frame = RemoteStreamFrame(
            sessionID: sid,
            codec: .h264,
            sequence: 7,
            presentationNanos: 123_456_789,
            isKeyFrame: true,
            pixelWidth: 2560,
            pixelHeight: 1600,
            logicalWidth: 1280,
            logicalHeight: 800,
            sps: Data([0x67, 0x64, 0x00, 0x28]),
            pps: Data([0x68, 0xEE, 0x3C, 0x80]),
            avccBytes: Data([0x00, 0x00, 0x00, 0x04, 0x65, 0x88, 0x84, 0x21])
        )
        let encodedVideo = try RemoteViewPacket.video(frame).framed()
        let encodedControl = try RemoteViewPacket.control(.textCommit(sessionID: sid, text: "你好 DeskFuse")).framed()

        var decoder = RemoteViewDecoder()
        let combined = encodedVideo + encodedControl
        var received: [RemoteViewPacket] = []
        var offset = 0
        while offset < combined.count {
            let end = min(offset + 17, combined.count)
            received.append(contentsOf: try decoder.append(combined.subdata(in: offset..<end)))
            offset = end
        }
        #expect(received == [.video(frame), .control(.textCommit(sessionID: sid, text: "你好 DeskFuse"))])

        // Keyframe missing SPS/PPS is rejected.
        let invalidFrame = RemoteStreamFrame(
            sessionID: sid,
            codec: .h264,
            sequence: 1,
            presentationNanos: 0,
            isKeyFrame: true,
            pixelWidth: 1280,
            pixelHeight: 720,
            logicalWidth: 640,
            logicalHeight: 360,
            avccBytes: Data([1, 2, 3, 4])
        )
        #expect(throws: ControlProtocolError.malformed) {
            _ = try invalidFrame.encodeBinary()
        }
    }

    @Test func virtualDisplayLayoutEnforcesMinMaxEvenSizesAndScaleNormalization() {
        // Application virtual display enforces safe >= 400x320 even dimensions while allowing exact original small windows.
        let smallApp = RemoteVirtualDisplayLayout.normalizedLogicalSize(requestedWidth: 220, requestedHeight: 180, kind: .application)
        #expect(smallApp.width == 400 && smallApp.height == 320)

        let oddApp = RemoteVirtualDisplayLayout.normalizedLogicalSize(requestedWidth: 1111, requestedHeight: 777, kind: .application)
        #expect(oddApp.width == 1110 && oddApp.height == 776)

        let hugeDesktop = RemoteVirtualDisplayLayout.normalizedLogicalSize(requestedWidth: 9999, requestedHeight: 5000, kind: .desktop)
        #expect(hugeDesktop.width == 3840 && hugeDesktop.height == 2400)

        let smallDesktop = RemoteVirtualDisplayLayout.normalizedLogicalSize(requestedWidth: 640, requestedHeight: 400, kind: .desktop)
        #expect(smallDesktop.width == 1024 && smallDesktop.height == 640)

        #expect(RemoteVirtualDisplayLayout.normalizedScaleFactor(2.0) == 2.0)
        #expect(RemoteVirtualDisplayLayout.normalizedScaleFactor(1.5) == 2.0)
        #expect(RemoteVirtualDisplayLayout.normalizedScaleFactor(1.0) == 1.0)
        #expect(RemoteVirtualDisplayLayout.normalizedScaleFactor(.nan) == 2.0)
    }

    @Test func desktopInitialWindowFrameMatchesPhysicalAspectWithoutBlackBars() {
        let screen16x10 = CGRect(x: 0, y: 0, width: 1512, height: 982)
        let visible16x10 = CGRect(x: 0, y: 36, width: 1512, height: 908)

        // 16:9 physical desktop on 16:10 MacBook screen fits content to exact 16:9 (no top/bottom or side letterbox).
        let frame16x9 = RemoteWindowSizing.desktopInitialWindowFrame(
            remoteLogicalSize: CGSize(width: 1920, height: 1080),
            clientScreenFrame: screen16x10,
            clientVisibleFrame: visible16x10,
            isVirtual: false,
            titlebarHeight: 28
        )
        #expect(visible16x10.contains(frame16x9))
        let content16x9Aspect = frame16x9.width / (frame16x9.height - 28)
        #expect(abs(content16x9Aspect - (1920.0 / 1080.0)) < 0.01)

        // 16:10 MBP 14 (1512x982) on external 16:9 2048x1152 screen shrinks width to match 16:10 content (no side black bars).
        let screenExternal = CGRect(x: 0, y: 0, width: 2048, height: 1152)
        let visibleExternal = CGRect(x: 0, y: 74, width: 2048, height: 1048)
        let frameExternal = RemoteWindowSizing.desktopInitialWindowFrame(
            remoteLogicalSize: CGSize(width: 1512, height: 982),
            clientScreenFrame: screenExternal,
            clientVisibleFrame: visibleExternal,
            isVirtual: false,
            titlebarHeight: 28
        )
        #expect(visibleExternal.contains(frameExternal))
        let contentExternalAspect = frameExternal.width / (frameExternal.height - 28)
        #expect(abs(contentExternalAspect - (1512.0 / 982.0)) < 0.01)
        #expect(frameExternal.width < 1600)

        // Virtual desktop on 27" 5K screen opens windowed at 88% x 88% (2252x1266) because the virtual display matches the window.
        let screen5K = CGRect(x: 0, y: 0, width: 2560, height: 1440)
        let visible5K = CGRect(x: 0, y: 40, width: 2560, height: 1366)
        let frameVirtual = RemoteWindowSizing.desktopInitialWindowFrame(
            remoteLogicalSize: CGSize(width: 1920, height: 1080),
            clientScreenFrame: screen5K,
            clientVisibleFrame: visible5K,
            isVirtual: true
        )
        #expect(visible5K.contains(frameVirtual))
        #expect(abs(frameVirtual.width - 2252) <= 2)
        #expect(abs(frameVirtual.height - 1266) <= 2)
    }

    @Test func expandedLogicalSizePreventsCroppingWhenAppRefusesToShrink() {
        // Window fits inside visible virtual display -> no expansion needed.
        #expect(RemoteVirtualDisplayLayout.expandedLogicalSizeIfWindowOverflowed(
            visibleSize: CGSize(width: 1200, height: 800),
            actualWindowSize: CGSize(width: 1200, height: 800)
        ) == nil)

        // Surge-style wide window refuses to shrink below 1450pt inside a 1040x700 display -> expand width to even 1450.
        let expanded = RemoteVirtualDisplayLayout.expandedLogicalSizeIfWindowOverflowed(
            visibleSize: CGSize(width: 1040, height: 700),
            actualWindowSize: CGSize(width: 1449.2, height: 700)
        )
        #expect(expanded == CGSize(width: 1450, height: 700))

        // Overflow clamped to maxLogicalWidth / maxLogicalHeight.
        let clamped = RemoteVirtualDisplayLayout.expandedLogicalSizeIfWindowOverflowed(
            visibleSize: CGSize(width: 1920, height: 1080),
            actualWindowSize: CGSize(width: 5000, height: 3000)
        )
        #expect(clamped == CGSize(
            width: RemoteVirtualDisplayLayout.maxLogicalWidth,
            height: RemoteVirtualDisplayLayout.maxLogicalHeight
        ))
    }

    @Test func dynamicDisplayModeMatcherPrefersMatchingAspectSizeAndHiDPI() {
        let modes = [
            RemoteDisplayModeCandidate(index: 0, logicalWidth: 640, logicalHeight: 480, pixelWidth: 640, pixelHeight: 480, refreshRate: 60),
            RemoteDisplayModeCandidate(index: 1, logicalWidth: 1512, logicalHeight: 982, pixelWidth: 3024, pixelHeight: 1964, refreshRate: 120),
            RemoteDisplayModeCandidate(index: 2, logicalWidth: 1920, logicalHeight: 1080, pixelWidth: 1920, pixelHeight: 1080, refreshRate: 60),
            RemoteDisplayModeCandidate(index: 3, logicalWidth: 1920, logicalHeight: 1080, pixelWidth: 3840, pixelHeight: 2160, refreshRate: 60),
            RemoteDisplayModeCandidate(index: 4, logicalWidth: 2560, logicalHeight: 1440, pixelWidth: 5120, pixelHeight: 2880, refreshRate: 60),
        ]

        let hiDPI1080 = RemoteDisplayModeMatcher.bestMode(
            from: modes,
            targetLogicalSize: CGSize(width: 1920, height: 1080),
            preferHiDPI: true
        )
        #expect(hiDPI1080?.index == 3)

        let loDPI1080 = RemoteDisplayModeMatcher.bestMode(
            from: modes,
            targetLogicalSize: CGSize(width: 1920, height: 1080),
            preferHiDPI: false
        )
        #expect(loDPI1080?.index == 2)

        let mbp16x10 = RemoteDisplayModeMatcher.bestMode(
            from: modes,
            targetLogicalSize: CGSize(width: 1512, height: 982),
            preferHiDPI: true
        )
        #expect(mbp16x10?.index == 1)
    }

    @Test func applicationSizingMatchesOriginalSizeAndUpscalesTinyWindowsWithHiDPI() {
        let clientVisible = CGSize(width: 1512, height: 908)

        // Normal window opens at exact original logical size (1:1).
        let normal = RemoteWindowSizing.applicationTargetLayout(
            originalWindowSize: CGSize(width: 920, height: 660),
            clientVisibleSize: clientVisible,
            clientScaleFactor: 2.0
        )
        #expect(normal.logicalSize == CGSize(width: 920, height: 660))
        #expect(normal.scaleApplied == 1.0)
        #expect(normal.virtualDisplayScale == 2.0)

        // Normal window on 1x client keeps 1x scale without unnecessary upscaling.
        let normal1x = RemoteWindowSizing.applicationTargetLayout(
            originalWindowSize: CGSize(width: 840, height: 600),
            clientVisibleSize: clientVisible,
            clientScaleFactor: 1.0
        )
        #expect(normal1x.logicalSize == CGSize(width: 840, height: 600))
        #expect(normal1x.virtualDisplayScale == 1.0)

        // Very small landscape window upscales proportionally (preserving 7:5 aspect) and forces 2x HiDPI.
        let tiny = RemoteWindowSizing.applicationTargetLayout(
            originalWindowSize: CGSize(width: 420, height: 300),
            clientVisibleSize: clientVisible,
            clientScaleFactor: 2.0
        )
        #expect(tiny.scaleApplied > 1.4 && tiny.scaleApplied <= 1.75)
        #expect(tiny.virtualDisplayScale == 2.0)
        let originalAspect = 420.0 / 300.0
        let upscaledAspect = Double(tiny.logicalSize.width / tiny.logicalSize.height)
        #expect(abs(upscaledAspect - originalAspect) < 0.03)

        // Very small window on 1x client still requests 2x HiDPI supersampling so upscaled UI stays crisp.
        let tinyOn1x = RemoteWindowSizing.applicationTargetLayout(
            originalWindowSize: CGSize(width: 400, height: 300),
            clientVisibleSize: clientVisible,
            clientScaleFactor: 1.0
        )
        #expect(tinyOn1x.scaleApplied > 1.5 && tinyOn1x.scaleApplied <= 2.0)
        #expect(tinyOn1x.virtualDisplayScale == 2.0)

        // Oversized window from a larger host monitor keeps its original logical size on the host
        // (no relayout/squeeze) and is only scaled down on the client via viewScale.
        let huge = RemoteWindowSizing.applicationTargetLayout(
            originalWindowSize: CGSize(width: 2400, height: 1400),
            clientVisibleSize: CGSize(width: 1440, height: 860),
            clientScaleFactor: 2.0
        )
        #expect(huge.logicalSize == CGSize(width: 2400, height: 1400))
        #expect(huge.scaleApplied == 1.0)
        #expect(huge.viewScale < 1.0)
        #expect(huge.clientContentSize.width <= 1408 && huge.clientContentSize.height <= 828)
        let hugeAspect = Double(huge.clientContentSize.width / huge.clientContentSize.height)
        #expect(abs(hugeAspect - (2400.0 / 1400.0)) < 0.03)

        // Maximized Feishu on a 2048x1152 host viewed from a 1512x944 MacBook client: host window
        // stays 2048x1120, the client window shrinks proportionally.
        let maximized = RemoteWindowSizing.applicationTargetLayout(
            originalWindowSize: CGSize(width: 2048, height: 1120),
            clientVisibleSize: CGSize(width: 1512, height: 944),
            clientScaleFactor: 2.0
        )
        #expect(maximized.logicalSize == CGSize(width: 2048, height: 1120))
        #expect(maximized.viewScale < 1.0)
        #expect(normal.viewScale == 1.0)
        #expect(tiny.viewScale == 1.0)
    }

    @Test func virtualDisplayDiagonalPlacementAndMenuBarCropMapQuartzExact() {
        let physical = [CGRect(x: 0, y: 0, width: 1920, height: 1080)]
        let slot0 = RemoteVirtualDisplayLayout.diagonalOrigin(
            existingDisplayBounds: physical,
            slotIndex: 0,
            size: CGSize(width: 1280, height: 800)
        )
        let slot1 = RemoteVirtualDisplayLayout.diagonalOrigin(
            existingDisplayBounds: physical,
            slotIndex: 1,
            size: CGSize(width: 1280, height: 800)
        )
        #expect(slot0 == CGPoint(x: 1920, y: 1080))
        #expect(slot1 == CGPoint(x: 3200, y: 1080))

        // Virtual display positioned at Quartz (1920, 1080, 1280, 800) with a 28pt top menu bar.
        // In Cocoa coordinates, top menu bar reduces visibleFrame.maxY by 28.
        let displayBounds = CGRect(x: 1920, y: 1080, width: 1280, height: 800)
        let cocoaScreen = CGRect(x: 1920, y: -800, width: 1280, height: 800)
        let cocoaVisible = CGRect(x: 1920, y: -800, width: 1280, height: 772)

        let cropped = RemoteVirtualDisplayLayout.captureRegion(
            displayBounds: displayBounds,
            cocoaScreenFrame: cocoaScreen,
            cocoaVisibleFrame: cocoaVisible,
            showsMenuBar: false
        )
        #expect(cropped.hasMenuBar)
        #expect(cropped.sourceRect == CGRect(x: 0, y: 28, width: 1280, height: 772))
        #expect(cropped.quartzBounds == CGRect(x: 1920, y: 1108, width: 1280, height: 772))
        #expect(cropped.visibleQuartzFrame == cropped.quartzBounds)

        let full = RemoteVirtualDisplayLayout.captureRegion(
            displayBounds: displayBounds,
            cocoaScreenFrame: cocoaScreen,
            cocoaVisibleFrame: cocoaVisible,
            showsMenuBar: true
        )
        #expect(full.hasMenuBar)
        #expect(full.sourceRect == CGRect(x: 0, y: 0, width: 1280, height: 800))
        #expect(full.quartzBounds == displayBounds)
        #expect(full.visibleQuartzFrame == CGRect(x: 1920, y: 1108, width: 1280, height: 772))
    }

    @Test func escapedChildWindowPullsBackWithoutEnlargingPopups() {
        let visible = CGRect(x: 1920, y: 1108, width: 1280, height: 772)

        // Small popup that escaped onto physical main display (0, 0) gets centered in virtual screen
        // with its exact original 360x240 size preserved.
        let escapedPopup = CGRect(x: 300, y: 200, width: 360, height: 240)
        let pulled = RemoteVirtualDisplayLayout.clampedChildWindowFrame(escapedPopup, into: visible)
        #expect(pulled.width == 360 && pulled.height == 240)
        #expect(visible.contains(pulled))

        // Oversized dialog gets clamped to fit inside visibleQuartzFrame.
        let hugeDialog = CGRect(x: 100, y: 100, width: 1800, height: 1200)
        let fitted = RemoteVirtualDisplayLayout.clampedChildWindowFrame(hugeDialog, into: visible)
        #expect(fitted.width == 1280 && fitted.height == 772)
        #expect(fitted.origin == visible.origin)
    }

    @Test func virtualDisplayControlPacketsRoundTripOverWire() throws {
        let sid = UUID()
        let appID = UUID()
        let packets: [RemoteControlPacket] = [
            .displays(requestID: sid, items: [
                RemoteDisplayInfo(
                    displayID: 7,
                    name: "Built-in Retina Display",
                    width: 1512,
                    height: 982,
                    pixelWidth: 3024,
                    pixelHeight: 1964,
                    scaleFactor: 2.0,
                    refreshHz: 120.0,
                    isMain: true,
                    isVirtual: false,
                    originX: 0,
                    originY: 0,
                    previewJPEG: Data([0xFF, 0xD8, 0xFF, 0xD9])
                ),
            ]),
            .startVirtualDesktop(sessionID: sid, width: 1920, height: 1080, scaleFactor: 2.0, quality: .ultra),
            .updateQuality(sessionID: sid, quality: .uhd),
            .appWindowDragged(sessionID: sid),
            .startApplication(
                sessionID: sid,
                appID: appID,
                bundleIdentifier: "com.apple.finder",
                clientMaxWidth: 1512,
                clientMaxHeight: 908,
                scaleFactor: 2.0,
                showsMenuBar: false,
                quality: .balanced
            ),
            .resizeVirtualDisplay(sessionID: sid, width: 1280, height: 800, scaleFactor: 2.0),
            .setMenuBarVisible(sessionID: sid, visible: true),
            .setStreamPaused(sessionID: sid, paused: true),
            .focusAppWindow(sessionID: sid, windowID: 42),
            .activateOrNewWindow(sessionID: sid),
            .crossAppActivated(
                sessionID: sid,
                hint: RemoteCrossAppHint(
                    appName: "Google Chrome",
                    bundleIdentifier: "com.google.Chrome",
                    appID: nil,
                    processID: 888
                )
            ),
            .surface(RemoteSurfaceMetadata(
                sessionID: sid,
                kind: .application,
                title: "访达",
                appName: "访达",
                bundleIdentifier: "com.apple.finder",
                displayID: 99,
                windowID: 42,
                logicalWidth: 1120,
                logicalHeight: 712,
                pixelWidth: 2240,
                pixelHeight: 1424,
                scaleFactor: 2.0,
                isVirtualDisplay: true,
                showsMenuBar: false,
                hasMenuBar: true,
                applicationState: .emptyWindows
            )),
            .failure(sessionID: sid, message: "虚拟屏创建失败", code: .virtualDisplayUnavailable),
        ]

        var combined = Data()
        for packet in packets {
            combined.append(try RemoteViewPacket.control(packet).framed())
        }
        var decoder = RemoteViewDecoder()
        let decoded = try decoder.append(combined)
        #expect(decoded == packets.map { RemoteViewPacket.control($0) })
    }
}
