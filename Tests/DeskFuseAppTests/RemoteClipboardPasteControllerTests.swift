import AppKit
import DeskFuseAppSupport
import DeskFuseCore
import Testing
@testable import DeskFuseApp

@MainActor
struct RemoteClipboardPasteControllerTests {
    /// 实机：主控复制、在被控上用主控键盘按 ⌘V 没反应——转发来的 ⌘V 带 DeskFuse 注入标记，被当成自己发的放过了。
    @Test func forwardedCommandVIsInterceptedButPasteReplayIsNot() {
        #expect(RemoteClipboardPasteController.isUserPaste(keycode: 9, flags: .maskCommand, autorepeat: 0, userData: 0))
        #expect(RemoteClipboardPasteController.isUserPaste(keycode: 9, flags: .maskCommand, autorepeat: 0, userData: MacSyntheticInput.marker))
        #expect(!RemoteClipboardPasteController.isUserPaste(keycode: 9, flags: .maskCommand, autorepeat: 0, userData: MacSyntheticInput.pasteReplayMarker))
        #expect(!RemoteClipboardPasteController.isUserPaste(keycode: 9, flags: [.maskCommand, .maskShift], autorepeat: 0, userData: 0))
        #expect(!RemoteClipboardPasteController.isUserPaste(keycode: 9, flags: .maskCommand, autorepeat: 1, userData: 0))
    }

    /// 实机：在 Finder 里按 ⌘V 等待跨设备文件，传完后总是回退成「请手动按 ⌘V」，因为 Finder 的 launchDate 为 nil。
    @Test func finderWithoutLaunchDateIsStillAValidPasteTarget() throws {
        let finder = try #require(NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.finder").first)
        let target = NativeWorkflowPasteTarget(
            processIdentifier: finder.processIdentifier,
            bundleIdentifier: finder.bundleIdentifier,
            localizedName: "访达",
            launchDate: finder.launchDate
        )
        #expect(NativeWorkflowPasteController.preflight(target) != .targetTerminated)
        let relaunched = NativeWorkflowPasteTarget(
            processIdentifier: finder.processIdentifier,
            bundleIdentifier: finder.bundleIdentifier,
            localizedName: "访达",
            launchDate: Date(timeIntervalSince1970: 1)
        )
        #expect(NativeWorkflowPasteController.preflight(relaunched) == .targetTerminated)
    }

    private func makeOffer(_ title: String, bytes: Int = 4 * 1024 * 1024) -> RemoteClipboardPasteController.Offer {
        RemoteClipboardPasteController.Offer(
            offerID: UUID(),
            historyID: UUID(),
            title: title,
            sourceName: "MBP",
            totalBytes: bytes,
            online: { true },
            ensureDownload: {},
            cancelDownload: {}
        )
    }

    private func committedController(
        _ board: NSPasteboard
    ) throws -> (controller: RemoteClipboardPasteController, offer: RemoteClipboardPasteController.Offer) {
        let controller = RemoteClipboardPasteController(board: board)
        let offer = makeOffer("大文件.zip")
        #expect(controller.publish(offer, expectedGeneration: board.changeCount) != nil)
        let target = NativeWorkflowPasteTarget(
            processIdentifier: 1, bundleIdentifier: "test.app", localizedName: "Test", launchDate: nil
        )
        #expect(controller.commitPaste(into: target))
        #expect(controller.active)
        return (controller, offer)
    }

    @Test func committedTransferSurvivesNewerCopiesUntilTheUserCancels() throws {
        _ = NSApplication.shared
        let board = NSPasteboard(name: .init("cc.godd.deskfuse.test.paste-controller.\(UUID().uuidString)"))
        defer { board.releaseGlobally() }
        board.clearContents()
        let (controller, offer) = try committedController(board)

        // Any app copies something newer, then DeskFuse copies a history entry.
        board.clearContents()
        #expect(board.setString("newer local copy", forType: .string))
        controller.refresh()
        controller.supersedeByLocalCopy()
        #expect(controller.active)
        #expect(controller.activeOfferID == offer.offerID)

        // The peer copies something newer too.
        #expect(controller.publish(makeOffer("newer remote item"), expectedGeneration: controller.incomingGeneration) == nil)
        #expect(controller.activeOfferID == offer.offerID)

        controller.updateProgress(offerID: offer.offerID, receivedBytes: 1024 * 1024, totalBytes: offer.totalBytes)
        #expect(controller.status?.contains("完成后存入剪贴板历史") == true)

        controller.cancel()
        #expect(!controller.active)
        #expect(controller.activeOfferID == nil)
    }

    @Test func transferThatFinishesAfterANewerCopyKeepsTheUsersCopy() throws {
        _ = NSApplication.shared
        let board = NSPasteboard(name: .init("cc.godd.deskfuse.test.paste-controller.\(UUID().uuidString)"))
        defer { board.releaseGlobally() }
        board.clearContents()
        let (controller, offer) = try committedController(board)

        board.clearContents()
        #expect(board.setString("newer local copy", forType: .string))
        controller.refresh()
        controller.didFinishWithoutPaste(offerID: offer.offerID)

        #expect(!controller.active)
        #expect(controller.finished)
        #expect(!controller.failed)
        #expect(controller.status?.contains("传输完成") == true)
        #expect(board.string(forType: .string) == "newer local copy")
        controller.cancel()
    }

    @Test func uncommittedPlaceholderStillYieldsToANewerCopy() throws {
        _ = NSApplication.shared
        let board = NSPasteboard(name: .init("cc.godd.deskfuse.test.paste-controller.\(UUID().uuidString)"))
        defer { board.releaseGlobally() }
        board.clearContents()
        let controller = RemoteClipboardPasteController(board: board)
        let offer = makeOffer("图片")
        #expect(controller.publish(offer, expectedGeneration: board.changeCount) != nil)

        board.clearContents()
        #expect(board.setString("newer local copy", forType: .string))
        controller.refresh()
        #expect(controller.activeOfferID == nil)
        #expect(!controller.active)
    }
}
