import DeskFuseCore
import Foundation

public enum PeerShelfEvent: Sendable {
    case participation(Bool)
    case show(ShelfAnchor?)
    case hide
    case offered(UUID, TransferManifest)
    case ready(UUID, URL)
    case failed(UUID, String)
    case consumed(UUID)
    case withdrawn(UUID)
    case closed
}

struct PeerShelfCache: Sendable {
    let directory: URL
    let source: TransferSourceStore
    let receiver: TransferReceiveStore

    init(parent: URL, quotaBytes: UInt64) throws {
        directory = parent.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        do {
            source = try TransferSourceStore(directory: directory.appendingPathComponent("Source"), quotaBytes: quotaBytes)
            receiver = try TransferReceiveStore(directory: directory.appendingPathComponent("Received"), quotaBytes: quotaBytes)
        } catch {
            try? FileManager.default.removeItem(at: directory)
            throw error
        }
    }

    func close() async {
        await source.close(); await receiver.close()
        try? FileManager.default.removeItem(at: directory)
    }
}
