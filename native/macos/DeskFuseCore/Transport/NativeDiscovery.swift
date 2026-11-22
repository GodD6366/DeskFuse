import Foundation
import Network

public enum DiscoveryPurpose: String, Sendable { case pairing, main }
public struct DiscoveredDevice: Identifiable, Sendable {
    public let id: String
    public let name: String
    public let purpose: DiscoveryPurpose
    public let advertisedIdentity: DeviceID
    public let intendedPeer: DeviceID?
    public let endpoint: NWEndpoint
}
/// DNS-SD values are untrusted location/display hints. The selected endpoint's
/// real TLS certificate and locally saved pin remain authoritative.
@MainActor
public final class NativeDiscovery {
    public static let serviceType = "_deskfuse2._tcp"
    public var onDevices: @MainActor ([DiscoveredDevice]) -> Void = { _ in }
    public var onFailure: @MainActor (String) -> Void = { _ in }
    public private(set) var isRunning = false
    private var browser: NWBrowser?
    private let local: DeviceID
    public init(local: DeviceID) { self.local = local }
    public static func service(identity: DeviceID, name: String, purpose: DiscoveryPurpose, intendedPeer: DeviceID? = nil) -> NWListener.Service {
        let safeName = PairingMessage.validDeviceName(name) ? name : "Mac"
        var record = NWTXTRecord(["v": "2", "id": identity.fingerprint, "name": safeName, "purpose": purpose.rawValue])
        if let intendedPeer { record["for"] = intendedPeer.fingerprint }
        return NWListener.Service(name: "DeskFuse-" + String(identity.fingerprint.prefix(12)) + "-" + purpose.rawValue, type: serviceType, txtRecord: record)
    }
    public func start() {
        guard !isRunning else { return }; isRunning = true
        let parameters = NWParameters.tcp; parameters.includePeerToPeer = true
        let opened = NWBrowser(for: .bonjour(type: Self.serviceType, domain: nil), using: parameters)
        browser = opened
        opened.stateUpdateHandler = { [weak self, weak opened] state in
            Task { @MainActor in
                guard let self, self.browser === opened else { return }
                if case let .failed(error) = state { self.stop(); self.onFailure(String(describing: error)) }
                else if case let .waiting(error) = state { self.onFailure(String(describing: error)) }
            }
        }
        opened.browseResultsChangedHandler = { [weak self, weak opened] results, _ in
            Task { @MainActor in
                guard let self, self.browser === opened, self.isRunning else { return }
                var devices: [DiscoveredDevice] = []
                for result in results {
                    guard devices.count < 64, case let .bonjour(record) = result.metadata,
                          record["v"] == "2", let value = record["id"], let identity = try? DeviceID(fullFingerprint: value), identity != self.local,
                          let rawPurpose = record["purpose"], let purpose = DiscoveryPurpose(rawValue: rawPurpose),
                          let name = record["name"], PairingMessage.validDeviceName(name) else { continue }
                    let intended = record["for"].flatMap { try? DeviceID(fullFingerprint: $0) }
                    if purpose == .main, intended != self.local { continue }
                    guard case let .service(service, type, domain, interface) = result.endpoint, type == Self.serviceType else { continue }
                    let key = "\(service)|\(domain)|\(interface?.index ?? 0)"
                    devices.append(DiscoveredDevice(id: key, name: name, purpose: purpose, advertisedIdentity: identity, intendedPeer: intended, endpoint: result.endpoint))
                }
                self.onDevices(devices.sorted { $0.name == $1.name ? $0.id < $1.id : $0.name < $1.name })
            }
        }
        opened.start(queue: DispatchQueue(label: "cc.godd.deskfuse.v2.discovery"))
    }
    public func stop() {
        isRunning = false; browser?.cancel(); browser = nil; onDevices([])
    }
}
