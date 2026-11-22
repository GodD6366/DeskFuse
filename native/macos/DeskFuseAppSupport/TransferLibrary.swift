import DeskFuseCore
import Foundation

/// App-scoped stores survive main reconnects; connection owners never close a
/// shared store while another operation is still releasing a read token.
public actor TransferLibrary {
    public let source: TransferSourceStore
    public let receiver: TransferReceiveStore
    private init(directory: URL, quotaBytes: UInt64) throws {
        source = try TransferSourceStore(directory: directory.appendingPathComponent("Source"), quotaBytes: quotaBytes)
        receiver = try TransferReceiveStore(directory: directory.appendingPathComponent("Received"), quotaBytes: quotaBytes)
    }
    @concurrent public static func open(directory: URL, quotaBytes: UInt64 = 1_073_741_824) async throws -> TransferLibrary { try TransferLibrary(directory: directory, quotaBytes: quotaBytes) }
    public func close() async { await source.close(); await receiver.close() }
}
