import Foundation
import Network

/// Session/business logic sees logical channels. TCP implements them with the
/// bounded mux; QUIC implements them with independent native streams/Datagram.
@MainActor
protocol MainBusinessTransport: AnyObject {
    var onTransportReady: @MainActor () throws -> Void { get set }
    var onEvent: @MainActor (TCPMuxEvent) throws -> Void { get set }
    var onWriteProgress: @MainActor () throws -> Void { get set }
    var onFailure: @MainActor (String) -> Void { get set }
    var usesDatagrams: Bool { get }
    var supportsDataStreams: Bool { get }
    var isInitiator: Bool { get }
    var remoteHost: NWEndpoint.Host? { get }
    var connectionRoute: NativeConnectionRoute? { get }
    func authenticatedPeer(expected: DeviceID) throws -> DeviceID
    func start()
    func open(_ channel: TCPChannel, header: Data) throws -> UInt32
    func enqueue(_ bytes: Data, on id: UInt32) throws
    func consume(_ id: UInt32, maximum: Int) throws -> Data
    func containsChannel(_ id: UInt32) -> Bool
    /// Closes exactly one non-critical logical channel. Audio uses this so a
    /// stalled or failed media channel never tears down Control or Input.
    func closeChannel(_ id: UInt32) throws
    /// One independent, bounded main `.data` stream. The caller supplies the
    /// fixed binding/request header; the transport must never reuse an ID after
    /// close, and a stream failure must not stop Control/Input.
    func openDataStream(header: Data) throws -> UInt32
    func enqueueDataStream(_ bytes: Data, on id: UInt32) throws
    func consumeDataStream(_ id: UInt32, maximum: Int) throws -> Data
    func closeDataStream(_ id: UInt32) throws
    func containsDataStream(_ id: UInt32) -> Bool
    func stop()
}

extension NativeTCPPeer: MainBusinessTransport {
    var usesDatagrams: Bool { false }
    var supportsDataStreams: Bool { !pairingOnly }
    var isInitiator: Bool { isSessionInitiator }
    var remoteHost: NWEndpoint.Host? {
        if case let .hostPort(host, _) = connection.currentPath?.remoteEndpoint ?? connection.endpoint,
           !NativeConnectionRoute.isIPv6Host(host) {
            return host
        }
        return nil
    }
    func authenticatedPeer(expected: DeviceID) throws -> DeviceID { try NativeTLS.authenticatedTCPPeer(connection, expected: expected) }
}
