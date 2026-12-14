import Foundation

/// A location hint for an already trusted peer. This record carries no pin,
/// lease, receive permission, microphone consent or workflow authorization.
public struct NativePeerConnectionPreference: Codable, Equatable, Sendable {
    public enum Endpoint: Codable, Equatable, Sendable {
        case listener(host: String?, port: UInt16)
        case hostPort(host: String, port: UInt16)
        case bonjour(name: String, domain: String)
    }
    public var endpoint: Endpoint
    public var transport: MainTransportMode
    public var automaticReconnect: Bool
    public var restoreOnLaunch: Bool
    /// Addresses supplied by the pairing handshake are hints, not user-pinned hosts.
    /// Absent on older bookmarks, which keep their existing address semantics.
    public var automaticAddress: Bool?

    public init(endpoint: Endpoint, transport: MainTransportMode,
                automaticReconnect: Bool = true, restoreOnLaunch: Bool = true) {
        self.endpoint = endpoint
        self.transport = transport
        self.automaticReconnect = automaticReconnect
        self.restoreOnLaunch = restoreOnLaunch
    }

    public func validate() throws {
        func hostValid(_ value: String) -> Bool {
            !value.isEmpty && value.utf8.count <= 253
                && !value.unicodeScalars.contains { CharacterSet.whitespacesAndNewlines.union(.controlCharacters).contains($0) }
                && !value.contains { "/\\?#@:".contains($0) }
        }
        switch endpoint {
        case let .listener(host, port):
            guard port > 0, host.map(hostValid) ?? true else { throw HistoryError.invalidData }
        case let .hostPort(host, port):
            guard port > 0, hostValid(host) else { throw HistoryError.invalidData }
        case let .bonjour(name, domain):
            guard name.hasPrefix("DeskFuse-"), name.utf8.count <= 63,
                  !name.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }),
                  hostValid(domain) else { throw HistoryError.invalidData }
        }
    }
}
