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

    /// True when a connected peer currently holds an unexpired remote reference for this history entry.
    func canFetchClipboard(historyID: UUID) -> Bool {
        sessions.contains { session in
            session.clipboardAvailable && session.clipboardItems.contains {
                $0.historyID == historyID && !$0.locallyAvailable && !$0.expired
            }
        }
    }

    /// Automatic detail refreshes and selection changes are not download requests.
    func defersClipboardDownload(historyID: UUID) -> Bool {
        sessions.contains { session in
            session.isTailscaleRoute && session.clipboardItems.contains {
                $0.historyID == historyID && $0.hasNonText && !$0.locallyAvailable && !$0.expired
            }
        }
    }

    /// nil when no connected peer holds this reference.
    func fetchClipboard(historyID: UUID, allowPreempt: Bool = true) async -> Bool? {
        for session in sessions {
            if let fetched = await session.fetchClipboard(historyID: historyID, allowPreempt: allowPreempt) {
                return fetched
            }
        }
        return nil
    }

    func copyClipboard(_ item: IncomingClipboardItem) async {
        await primarySession?.copyClipboard(item)
    }
}
