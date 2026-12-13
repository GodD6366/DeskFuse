import AVFoundation
import AppKit
import DeskFuseAppSupport
import DeskFuseCore
import Foundation
import Network
import Testing
@testable import DeskFuseApp

@MainActor
struct RemoteViewAppTests {
    @Test func desktopMenuGroupsRealActionsAndRespectsViewOnly() throws {
        let displays = [1, 2].map { id in
            RemoteDisplayInfo(displayID: UInt32(id), name: "Screen \(id)", width: 1920, height: 1080,
                              pixelWidth: 1920, pixelHeight: 1080, scaleFactor: 1, refreshHz: 60,
                              isMain: id == 1, isVirtual: false, originX: 0, originY: 0)
        }
        let model = RemoteDesktopWindowModel(peerName: "Peer", display: displays[0], allDisplays: displays)
        model.isFullScreen = true
        var switched: UInt32?
        var shortcuts: [RemoteSystemShortcut] = []
        var quality: RemoteQualityPreset?
        var closed = false
        let view = RemoteDesktopOverlayView(
            model: model, canvas: RemoteVideoCanvasView(mode: .desktop),
            onSwitchDisplay: { switched = $0 }, onSelectQuality: { quality = $0 },
            onSelectResolution: { _, _ in }, onToggleHiDPI: { _ in }, onRefreshKeyFrame: {},
            onSendShortcut: { shortcuts.append($0) }, onToggleFullScreen: {}, onReconnect: {},
            onDisconnect: { closed = true })
        let menu = view.makeControlMenu()
        func choose(_ menu: NSMenu, _ title: String) throws {
            let item = try #require(menu.item(withTitle: title))
            menu.performActionForItem(at: menu.index(of: item))
        }
        let window = try #require(menu.item(withTitle: "窗口")?.submenu)
        #expect(window.items.prefix(3).map(\.title) == ["自适应", "实际大小 1:1", "显示完整桌面"])
        #expect(window.items[0].state == .on)
        try choose(window, "实际大小 1:1")
        #expect(model.scaleMode == .actualSize)
        #expect(view.makeControlMenu().item(withTitle: "窗口")?.submenu?.items[1].state == .on)
        try choose(menu, "切换下一个屏幕")
        #expect(switched == 2)
        #expect(menu.item(withTitle: "画质") == nil)
        let picture = try #require(menu.item(withTitle: "分辨率")?.submenu)
        #expect(picture.items.prefix(4).map(\.title) == ["3840 × 2160 (4K)", "2560 × 1440", "1920 × 1080", "1440 × 810"])
        #expect(!picture.items[0].isEnabled)
        #expect(picture.items[1].state == .on)
        #expect(picture.item(withTitle: "被控端显示设置")?.submenu?.item(withTitle: "3840 × 2160") != nil)
        model.supports4K = true
        let upgraded = try #require(view.makeControlMenu().item(withTitle: "分辨率")?.submenu)
        #expect(upgraded.items[0].isEnabled)
        try choose(upgraded, "3840 × 2160 (4K)")
        #expect(quality == .uhd)
        model.supports4K = false
        try choose(picture, "1440 × 810")
        #expect(quality == .smooth)
        try choose(upgraded, "3840 × 2160 (4K)")
        #expect(quality == .smooth)
        view.canvas.enqueue(RemoteStreamFrame(sessionID: UUID(), sequence: 1, presentationNanos: 0,
                                              isKeyFrame: false, pixelWidth: 1920, pixelHeight: 1080,
                                              logicalWidth: 1920, logicalHeight: 1080, avccBytes: Data()))
        let current = try #require(view.makeControlMenu().item(withTitle: "分辨率")?.submenu?.items.first)
        #expect(current.title == "当前  1920 × 1080" && !current.isEnabled)
        let security = try #require(menu.item(withTitle: "安全")?.submenu)
        try choose(security, "仅查看")
        #expect(!model.canControl)
        try choose(security, "锁定远端屏幕")
        #expect(shortcuts.isEmpty)
        model.inputPermitted = false
        model.controlEnabled = true
        #expect(!model.canControl)
        let restricted = try #require(view.makeControlMenu().item(withTitle: "安全")?.submenu)
        #expect(restricted.items.allSatisfy { !$0.isEnabled })
        #expect(menu.item(withTitle: "退出全屏") != nil)
        try choose(menu, "退出远控")
        #expect(closed)
    }

    @Test func desktopFullScreenFillsByDefaultAndRestoresWindowScale() throws {
        let display = RemoteDisplayInfo(displayID: 1, name: "Desktop", width: 1920, height: 1080,
                                        pixelWidth: 1920, pixelHeight: 1080, scaleFactor: 1, refreshHz: 60,
                                        isMain: true, isVirtual: false, originX: 0, originY: 0, previewJPEG: nil)
        let model = RemoteDesktopWindowModel(peerName: "Peer", display: display, allDisplays: [display])
        let canvas = RemoteVideoCanvasView(mode: .desktop)
        canvas.setFrameSize(CGSize(width: 1512, height: 982))
        model.onScaleModeChanged = { canvas.scaleMode = $0 }
        // Only surface geometry is needed, before a decodable key frame arrives.
        canvas.enqueue(RemoteStreamFrame(sessionID: UUID(), sequence: 1, presentationNanos: 0,
                                         isKeyFrame: false, pixelWidth: 1920, pixelHeight: 1080,
                                         logicalWidth: 1920, logicalHeight: 1080, avccBytes: Data()))
        let video = try #require(canvas.layer?.sublayers?.compactMap { $0 as? AVSampleBufferDisplayLayer }.first)
        #expect(model.scaleMode == .fit)
        #expect(video.frame.height < canvas.bounds.height)
        model.scaleMode = .actualSize
        model.isFullScreen = true
        #expect(video.frame == CGRect(x: 0, y: 65.75, width: 1512, height: 850.5))
        #expect(video.videoGravity == .resizeAspect)
        canvas.setFrameSize(CGSize(width: 2560, height: 1080))
        canvas.layoutSubtreeIfNeeded()
        #expect(video.frame == CGRect(x: 0, y: -180, width: 2560, height: 1440))
        // A change of encoded aspect alone also refreshes the viewport.
        canvas.enqueue(RemoteStreamFrame(sessionID: UUID(), sequence: 2, presentationNanos: 1,
                                         isKeyFrame: false, pixelWidth: 1280, pixelHeight: 718,
                                         logicalWidth: 1920, logicalHeight: 1080, avccBytes: Data()))
        #expect(video.frame == CGRect(x: 0, y: -178, width: 2560, height: 1436))
        // Local Option-scroll can expose both edges even in a view-only session.
        canvas.isInputEnabled = false
        for delta: Int32 in [500, -500] {
            let wheel = try #require(CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1,
                                             wheel1: delta, wheel2: 0, wheel3: 0))
            wheel.flags = .maskAlternate
            canvas.scrollWheel(with: try #require(NSEvent(cgEvent: wheel)))
            #expect(delta > 0 ? video.frame.maxY == canvas.bounds.maxY : video.frame.minY == 0)
        }
        model.scaleMode = .fit
        model.isFullScreen = false
        #expect(canvas.scaleMode == .actualSize)
        model.isFullScreen = true
        #expect(canvas.scaleMode == .fit)
        #expect(video.frame.width < canvas.bounds.width)
    }

    private func wait(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !condition(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(condition())
    }

    @Test func sidebarPagesIncludeUnifiedRemoteControlAndMigrateLegacyKeys() {
        #expect(NativePage.primary == [.clipboard, .input, .remoteControl, .files])
        #expect(NativePage.extended == [.mouse, .microphone, .workflows, .ai])
        #expect(NativePage.remoteControl.title == "远程控制")
        #expect(NativePage.remoteControl.needsDevices)
        #expect(NativePage.remoteControl.feature == .remoteControl)
        #expect(NativeFeature.remoteControl.title == "远程控制")
        #expect(NativeFeature.remoteControl.icon == .monitor)
        #expect(!NativeFeature.remoteControl.summary.isEmpty)
        #expect(!NativeFeature.remoteControl.bullets.isEmpty)
        #expect(NativePage.fromStoredRawValue("remoteDesktop") == .remoteControl)
        #expect(NativePage.fromStoredRawValue("remoteApplications") == .remoteControl)
        #expect(NativePage.fromStoredRawValue("remoteControl") == .remoteControl)
        #expect(NativePage.mouse.title == "鼠标")
        #expect(!NativePage.mouse.isBeta)
        #expect(!NativeFeature.mouse.isBeta)
        #expect(NativeFeature.mouse.title == "鼠标")
    }

    @Test func remoteControlFeatureTogglePersistsInPreferences() throws {
        var prefs = NativePreferences()
        #expect(prefs.isFeatureEnabled(.remoteControl))

        prefs.setFeature(.remoteControl, enabled: false)
        #expect(!prefs.isFeatureEnabled(.remoteControl))
        #expect(prefs.disabledFeatures.contains(.remoteControl))

        let decoded = try JSONDecoder().decode(NativePreferences.self, from: JSONEncoder().encode(prefs))
        #expect(!decoded.isFeatureEnabled(.remoteControl))

        prefs.setFeature(.remoteControl, enabled: true)
        #expect(prefs.isFeatureEnabled(.remoteControl))
    }

    @Test(arguments: [NativeTransport.quic, .tcp])
    func disabledRemoteControlRejectsHostAndViewerRequestsWithoutDroppingMain(transport: NativeTransport) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }

        let first = try NativeIdentity.ephemeral()
        let second = try NativeIdentity.ephemeral()
        let firstDir = directory.appendingPathComponent("first")
        let secondDir = directory.appendingPathComponent("second")
        for (folder, identity) in [(firstDir, second), (secondDir, first)] {
            var trust = try PeerTrustStore(directory: folder)
            try trust.trust(TrustedPeer(deviceID: identity.deviceID, pairingContextID: Data(repeating: 9, count: 32), trustedAt: Date()))
        }

        let options = ControlSessionOptions(capabilities: [.heartbeat, .remoteView])
        let client = try await NativeMainNode.open(identity: first, peer: second.deviceID, directory: firstDir, options: options, transport: transport)
        let server = try await NativeMainNode.open(identity: second, peer: first.deviceID, directory: secondDir, options: options, transport: transport)
        defer { client.close(); server.close() }

        let port = try await server.startAccepting(bindHost: .ipv4(.loopback))
        try client.connect(host: .ipv4(.loopback), port: port)
        try await wait { client.isActive && server.isActive }

        let clientRemote = RemoteComputerSession(peerID: second.deviceID, peerName: "Mac B", main: client, featureEnabled: true)
        let serverRemote = RemoteComputerSession(peerID: first.deviceID, peerName: "Mac A", main: server, featureEnabled: false)
        defer {
            clientRemote.disconnect(parkVirtualDisplaysForReconnect: false)
            serverRemote.disconnect(parkVirtualDisplaysForReconnect: false)
        }
        try client.prepareView()
        try server.prepareView()
        try await wait { client.isViewOpen && server.isViewOpen }

        // Host disabled: listDisplays & listApplications return a clear disabled failure without dropping main.
        clientRemote.refreshDisplays()
        clientRemote.refreshApplications()
        try await wait { clientRemote.displaysNotice == "对方已关闭远程控制功能。" && clientRemote.applicationsNotice == "对方已关闭远程控制功能。" }
        #expect(client.isActive && server.isActive)

        // Host disabled: startDesktop fails cleanly with the disabled reason.
        var hostRejectedMessage: String?
        clientRemote.startDesktopSession(
            sessionID: UUID(),
            displayID: 1,
            quality: .balanced,
            callbacks: RemoteViewerCallbacks(
                onSurface: { _ in },
                onVideoFrame: { _ in },
                onCursor: { _ in },
                onCrossAppActivated: { _ in },
                onFailure: { message, _ in hostRejectedMessage = message },
                onStopped: {}
            )
        )
        try await wait { hostRejectedMessage == "对方已关闭远程控制功能。" }
        #expect(client.isActive && server.isActive)

        // Local viewer disabled: blocks local launch immediately and notifies any active viewer callbacks.
        clientRemote.setFeatureEnabled(false)
        var localRejectedMessage: String?
        clientRemote.startDesktopSession(
            sessionID: UUID(),
            displayID: 1,
            quality: .balanced,
            callbacks: RemoteViewerCallbacks(
                onSurface: { _ in },
                onVideoFrame: { _ in },
                onCursor: { _ in },
                onCrossAppActivated: { _ in },
                onFailure: { message, _ in localRejectedMessage = message },
                onStopped: {}
            )
        )
        #expect(localRejectedMessage == "远程控制功能已关闭，请在设置中开启。")

        // Re-enabling keeps main healthy and restores feature state.
        serverRemote.setFeatureEnabled(true)
        clientRemote.setFeatureEnabled(true)
        #expect(serverRemote.featureEnabled && clientRemote.featureEnabled)
        #expect(client.isActive && server.isActive)
    }

    @Test(arguments: [NativeTransport.quic, .tcp])
    func acceptorViewerCanListAndReceiveStreamWhenInitiatorOpensDF2VIEW1(transport: NativeTransport) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }

        let initiatorID = try NativeIdentity.ephemeral()
        let acceptorID = try NativeIdentity.ephemeral()
        let initiatorDir = directory.appendingPathComponent("initiator")
        let acceptorDir = directory.appendingPathComponent("acceptor")
        for (folder, identity) in [(initiatorDir, acceptorID), (acceptorDir, initiatorID)] {
            var trust = try PeerTrustStore(directory: folder)
            try trust.trust(TrustedPeer(deviceID: identity.deviceID, pairingContextID: Data(repeating: 7, count: 32), trustedAt: Date()))
        }

        let options = ControlSessionOptions(capabilities: [.heartbeat, .remoteView])
        let initiator = try await NativeMainNode.open(identity: initiatorID, peer: acceptorID.deviceID, directory: initiatorDir, options: options, transport: transport)
        let acceptor = try await NativeMainNode.open(identity: acceptorID, peer: initiatorID.deviceID, directory: acceptorDir, options: options, transport: transport)
        defer { initiator.close(); acceptor.close() }

        let port = try await acceptor.startAccepting(bindHost: .ipv4(.loopback))
        try initiator.connect(host: .ipv4(.loopback), port: port)
        try await wait { initiator.isActive && acceptor.isActive }

        // Initiator (e.g. Windows PC dialing Mac) proactively opens DF2VIEW1 and serves host requests.
        var hostDecoder = RemoteViewDecoder()
        let fakePreview = Data([0xFF, 0xD8, 0xFF, 0xD9])
        let winDisplay = RemoteDisplayInfo(
            displayID: 1,
            name: "RTX 5K Monitor",
            width: 2560,
            height: 1440,
            pixelWidth: 5120,
            pixelHeight: 2880,
            scaleFactor: 2.0,
            refreshHz: 59.0,
            isMain: true,
            isVirtual: false,
            originX: 0,
            originY: 0,
            previewJPEG: fakePreview
        )
        initiator.onViewReadable = {
            while true {
                let chunk = try initiator.readView()
                guard !chunk.isEmpty else { break }
                for packet in try hostDecoder.append(chunk) {
                    if case let .control(.listDisplays(requestID)) = packet {
                        try initiator.writeView(RemoteViewPacket.control(.displays(requestID: requestID, items: [winDisplay])).framed())
                    } else if case let .control(.updateQuality(sessionID, .uhd)) = packet {
                        let avcc = Data([0x00, 0x00, 0x00, 0x05, 0x65, 0x88, 0x84, 0x21, 0xA0])
                        let frame = RemoteStreamFrame(
                            sessionID: sessionID,
                            codec: .h264,
                            sequence: 1,
                            presentationNanos: 16_666_667,
                            isKeyFrame: true,
                            pixelWidth: 3840,
                            pixelHeight: 2160,
                            logicalWidth: 2560,
                            logicalHeight: 1440,
                            sps: Data([0x67, 0x4D, 0x00, 0x28]),
                            pps: Data([0x68, 0xEE, 0x3C]),
                            avccBytes: avcc
                        )
                        try initiator.writeView(RemoteViewPacket.video(frame).framed())
                    } else if case let .control(.startDesktop(sessionID, displayID, _)) = packet {
                        let meta = RemoteSurfaceMetadata(
                            sessionID: sessionID,
                            kind: .desktop,
                            title: winDisplay.name,
                            displayID: displayID,
                            logicalWidth: 2560,
                            logicalHeight: 1440,
                            pixelWidth: 2560,
                            pixelHeight: 1440,
                            scaleFactor: 2.0,
                            availableDisplays: [winDisplay],
                            inputPermitted: true,
                            isVirtualDisplay: false,
                            showsMenuBar: false,
                            hasMenuBar: false,
                            supports4K: true
                        )
                        try initiator.writeView(RemoteViewPacket.control(.surface(meta)).framed())
                    }
                }
            }
        }

        let acceptorRemote = RemoteComputerSession(peerID: initiatorID.deviceID, peerName: "PC", main: acceptor, featureEnabled: true)
        defer { acceptorRemote.disconnect(parkVirtualDisplaysForReconnect: false) }

        try initiator.prepareView()
        try acceptor.prepareView()
        try await wait { initiator.isViewOpen && acceptor.isViewOpen }

        acceptorRemote.refreshDisplays()
        try await wait { acceptorRemote.displays.count == 1 }
        #expect(acceptorRemote.displays[0].name == "RTX 5K Monitor")
        #expect(acceptorRemote.displays[0].previewJPEG == fakePreview)

        var gotSurfaceTitle: String?
        var gotKeyFrameSeq: UInt64 = 0
        let sid = UUID()
        acceptorRemote.startDesktopSession(
            sessionID: sid,
            displayID: 1,
            quality: .ultra,
            callbacks: RemoteViewerCallbacks(
                onSurface: { meta in
                    gotSurfaceTitle = meta.title
                    if meta.supports4K == true { acceptorRemote.updateQuality(sessionID: sid, quality: .uhd) }
                },
                onVideoFrame: { frame in
                    #expect(frame.pixelWidth == 3840 && frame.pixelHeight == 2160)
                    gotKeyFrameSeq = frame.sequence
                },
                onCursor: { _ in },
                onCrossAppActivated: { _ in },
                onFailure: { _, _ in },
                onStopped: {}
            )
        )
        try await wait { gotSurfaceTitle == "RTX 5K Monitor" && gotKeyFrameSeq == 1 }
        #expect(initiator.isActive && acceptor.isActive)
    }

    @Test func desktopOnlyStageEntriesHideVirtualDisplayActions() {
        let headless = RemoteDisplayStageEntry(
            id: "headless:pc",
            peerName: "PC",
            kind: .headless(virtualDesktopOpen: false, supportsVirtualDisplay: false)
        )
        #expect(headless.primaryLabel == "刷新")
        #expect(headless.secondaryLabel == nil)

        let errored = RemoteDisplayStageEntry(
            id: "error:pc",
            peerName: "PC",
            kind: .error("超时", supportsVirtualDisplay: false)
        )
        #expect(errored.primaryLabel == "重试")
        #expect(errored.secondaryLabel == nil)
    }

    @Test func remoteAppKeyNormalizesBundleIdentifierAndQualityPresetsAreOrdered() {
        let appA = RemoteAppInfo(
            id: UUID(),
            name: "WeChat",
            bundleIdentifier: "com.Tencent.xinWeChat",
            processID: 100,
            category: "public.app-category.social-networking",
            windowCount: 1,
            iconPNG: nil
        )
        let appB = RemoteAppInfo(
            id: UUID(),
            name: "微信",
            bundleIdentifier: "com.tencent.xinwechat",
            processID: 100,
            category: nil,
            windowCount: 2,
            iconPNG: nil
        )
        #expect(appA.appKey == appB.appKey)
        #expect(RemoteQualityPreset.ultra.maxLongEdge > RemoteQualityPreset.balanced.maxLongEdge)
        #expect(RemoteQualityPreset.balanced.maxLongEdge > RemoteQualityPreset.smooth.maxLongEdge)
        #expect(RemoteQualityPreset.ultra.targetFPS == 60)
        #expect(RemoteQualityPreset.smooth.targetFPS == 30)
    }
}
