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
    /// Every local interface this advertisement was seen on, for route selection.
    public var interfaces: [String] = []
    public init(id: String, name: String, purpose: DiscoveryPurpose, advertisedIdentity: DeviceID, intendedPeer: DeviceID?, endpoint: NWEndpoint, interfaces: [String] = []) {
        self.id = id
        self.name = name
        self.purpose = purpose
        self.advertisedIdentity = advertisedIdentity
        self.intendedPeer = intendedPeer
        self.endpoint = endpoint
        self.interfaces = interfaces
    }
}

public extension Sequence where Element == DiscoveredDevice {
    /// Nearby devices that are not yet paired and are advertising a pairing window.
    func nearbyAddable(excluding pairedIDs: Set<DeviceID>) -> [DiscoveredDevice] {
        filter { $0.purpose == .pairing && !pairedIDs.contains($0.advertisedIdentity) }
    }
}
/// DNS-SD values are untrusted location/display hints. The selected endpoint's
/// real TLS certificate and locally saved pin remain authoritative.
@MainActor
public final class NativeDiscovery {
    public static let serviceType = "_deskfuse2._tcp"
    public var onDevices: @MainActor ([DiscoveredDevice]) -> Void = { _ in }
    public var onReady: @MainActor () -> Void = {}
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
        let parameters = NWParameters.tcp
        parameters.includePeerToPeer = true
        NativeTLS.enforceIPv4(parameters)
        let opened = NWBrowser(for: .bonjourWithTXTRecord(type: Self.serviceType, domain: nil), using: parameters)
        browser = opened
        opened.stateUpdateHandler = { [weak self, weak opened] state in
            Task { @MainActor in
                guard let self, self.browser === opened else { return }
                switch state {
                case .ready:
                    self.onReady()
                case let .failed(error):
                    self.stop(); self.onFailure(String(describing: error))
                case let .waiting(error):
                    self.onFailure(String(describing: error))
                default:
                    break
                }
            }
        }
        opened.browseResultsChangedHandler = { [weak self, weak opened] results, _ in
            Task { @MainActor in
                guard let self, self.browser === opened, self.isRunning else { return }
                let candidates: [(key: String, dedupeKey: String, hasInterface: Bool, device: DiscoveredDevice)] = results.compactMap { result in
                    guard case let .bonjour(record) = result.metadata,
                          record["v"] == "2", let value = record["id"], let identity = try? DeviceID(fullFingerprint: value), identity != self.local,
                          let rawPurpose = record["purpose"], let purpose = DiscoveryPurpose(rawValue: rawPurpose),
                          let name = record["name"], PairingMessage.validDeviceName(name) else { return nil }
                    let intended = record["for"].flatMap { try? DeviceID(fullFingerprint: $0) }
                    if purpose == .main, intended != self.local { return nil }
                    guard case let .service(service, type, domain, interface) = result.endpoint,
                          type == Self.serviceType || type == Self.serviceType + "." else { return nil }
                    let key = "\(service)|\(domain)|\(interface?.index ?? 0)"
                    let dedupeKey = "\(identity.fingerprint)|\(purpose.rawValue)"
                    var device = DiscoveredDevice(id: key, name: name, purpose: purpose, advertisedIdentity: identity, intendedPeer: intended, endpoint: result.endpoint)
                    device.interfaces = Array(Set(result.interfaces.map(\.name) + [interface?.name].compactMap { $0 })).sorted()
                    return (key: key, dedupeKey: dedupeKey, hasInterface: interface != nil, device: device)
                }.sorted { lhs, rhs in
                    if lhs.hasInterface != rhs.hasInterface { return !lhs.hasInterface }
                    return lhs.key < rhs.key
                }
                var devices: [DiscoveredDevice] = []
                var seen: [String: Int] = [:]
                for candidate in candidates {
                    if let index = seen[candidate.dedupeKey] {
                        for name in candidate.device.interfaces where !devices[index].interfaces.contains(name) {
                            devices[index].interfaces.append(name)
                        }
                        continue
                    }
                    guard devices.count < 64 else { break }
                    seen[candidate.dedupeKey] = devices.count
                    devices.append(candidate.device)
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
