import DeskFuseCore
import Foundation

@MainActor
extension DevicesModel {
    func sendCurrentClipboard() async {
        await primarySession?.sendCurrentClipboard()
    }

    func setClipboardReceiving(_ enabled: Bool) async {
        await primarySession?.setClipboardReceiving(enabled)
    }

    func prepareClipboard(_ item: IncomingClipboardItem) async {
        await primarySession?.prepareClipboard(item)
    }

    func copyClipboard(_ item: IncomingClipboardItem) async {
        await primarySession?.copyClipboard(item)
    }
}
