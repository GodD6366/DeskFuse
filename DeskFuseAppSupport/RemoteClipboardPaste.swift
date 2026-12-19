import AppKit
import DeskFuseCore
import Foundation

/// Private pasteboard placeholder for remote clipboard offers whose payload is
/// not yet available. The metadata stays private. A mixed offer may also
/// expose its actual inline text while other representations are pending.
public struct RemoteClipboardPasteMarker: Equatable, Sendable {
    public static let pasteboardType = "cc.godd.deskfuse.remote-clipboard"
    private static let nsType = NSPasteboard.PasteboardType(pasteboardType)

    public struct Payload: Codable, Equatable, Sendable {
        public let id: UUID
        public let offerID: UUID
        public let historyID: UUID
        public let title: String
        public let byteCount: Int

        public init(id: UUID, offerID: UUID, historyID: UUID, title: String, byteCount: Int) {
            self.id = id
            self.offerID = offerID
            self.historyID = historyID
            self.title = title
            self.byteCount = byteCount
        }
    }

    public let id: UUID
    public let offerID: UUID
    public let historyID: UUID
    public let changeCount: Int

    public init(id: UUID, offerID: UUID, historyID: UUID, changeCount: Int) {
        self.id = id
        self.offerID = offerID
        self.historyID = historyID
        self.changeCount = changeCount
    }

    public func shouldIntercept(changeCount: Int, payload: Payload?, online: Bool) -> Bool {
        changeCount == self.changeCount
            && payload?.id == id
            && payload?.offerID == offerID
            && online
    }

    @MainActor
    public static func writePlaceholder(payload: Payload, to board: NSPasteboard, inlineText: String? = nil) -> Int? {
        guard let encoded = try? JSONEncoder().encode(payload) else { return nil }
        let item = NSPasteboardItem()
        guard item.setData(encoded, forType: nsType) else { return nil }
        if let inlineText { item.setString(inlineText, forType: .string) }
        board.prepareLocalContents()
        guard board.writeObjects([item]) else { return nil }
        return board.changeCount
    }

    @MainActor
    public static func readPlaceholder(from board: NSPasteboard) -> Payload? {
        guard let data = board.data(forType: nsType) else { return nil }
        return try? JSONDecoder().decode(Payload.self, from: data)
    }

    public static func fraction(receivedBytes: Int, totalBytes: Int) -> Double? {
        guard totalBytes > 0 else { return nil }
        let clamped = min(totalBytes, max(0, receivedBytes))
        return Double(clamped) / Double(totalBytes)
    }
}
