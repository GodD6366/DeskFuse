import DeskFuseCore
import Foundation

/// App-scoped stores survive main reconnects; connection owners never close a
/// shared store while another operation is still releasing a read token.
public actor TransferLibrary {
    public let source: TransferSourceStore
    public let receiver: TransferReceiveStore
    private init(directory: URL) throws {
        source = try TransferSourceStore(directory: directory.appendingPathComponent("Source"))
        receiver = try TransferReceiveStore(directory: directory.appendingPathComponent("Received"))
    }
    @concurrent public static func open(directory: URL) async throws -> TransferLibrary { try TransferLibrary(directory: directory) }
    public func close() async { await source.close(); await receiver.close() }
}
