import Foundation
import Network

public enum DiscoveryPurpose: String, Sendable { case presence, pairing, main }

public struct DiscoveredDevice: Identifiable, Sendable {
    public let id: String
    public let name: String
    public let purpose: DiscoveryPurpose
    public let advertisedIdentity: DeviceID
    public let intendedPeer: DeviceID?
    public let endpoint: NWEndpoint
    /// Every local interface this advertisement was seen on, for route selection.
    public var interfaces: [String] = []
    /// Verified IPv4 source host when seen via LAN UDP beacon (used to wake `presence` peers).
    public var discoveryHost: String? = nil
    /// UDP beacon port on the remote peer (defaults to `NativeLanBeacon.defaultPort`).
    public var beaconPort: UInt16 = NativeLanBeacon.defaultPort

    public var isDiscoverableForPairing: Bool {
        purpose == .pairing || purpose == .presence
    }

    public init(
        id: String,
        name: String,
        purpose: DiscoveryPurpose,
        advertisedIdentity: DeviceID,
        intendedPeer: DeviceID?,
        endpoint: NWEndpoint,
        interfaces: [String] = [],
        discoveryHost: String? = nil,
        beaconPort: UInt16 = NativeLanBeacon.defaultPort
    ) {
        self.id = id
        self.name = name
        self.purpose = purpose
        self.advertisedIdentity = advertisedIdentity
        self.intendedPeer = intendedPeer
        self.endpoint = endpoint
        self.interfaces = interfaces
        self.discoveryHost = discoveryHost
        self.beaconPort = beaconPort
    }
}

public extension Sequence where Element == DiscoveredDevice {
    /// Nearby devices that are not yet paired and are discoverable (either
    /// advertising an open pairing window or online in presence mode).
    func nearbyAddable(excluding pairedIDs: Set<DeviceID>) -> [DiscoveredDevice] {
        filter { $0.isDiscoverableForPairing && !pairedIDs.contains($0.advertisedIdentity) }
    }
}

/// DNS-SD and LAN UDP discovery values are untrusted location/display hints.
/// The selected endpoint's real TLS certificate and locally saved pin remain authoritative.
@MainActor
public final class NativeDiscovery {
    public nonisolated static let serviceType = "_deskfuse2._tcp"
    public var onDevices: @MainActor ([DiscoveredDevice]) -> Void = { _ in }
    public var onReady: @MainActor () -> Void = {}
    public var onFailure: @MainActor (String) -> Void = { _ in }
    public private(set) var isRunning = false
    private var browser: NWBrowser?
    private var lanScanner: NativeLanScanner?
    private var bonjourDevices: [DiscoveredDevice] = []
    private var lanDevices: [DiscoveredDevice] = []
    private var bonjourReady = false
    private var lanReady = false
    private var bonjourFailure: String?
    private var lanFailure: String?
    private let local: DeviceID
    private let enableLanProbe: Bool
    private let lanBeaconPort: UInt16
    private let lanEnableSubnetSweep: Bool
    private let lanExtraTargets: [(host: String, port: UInt16)]

    public init(
        local: DeviceID,
        enableLanProbe: Bool = true,
        lanBeaconPort: UInt16 = NativeLanBeacon.defaultPort,
        lanEnableSubnetSweep: Bool = true,
        lanExtraTargets: [(host: String, port: UInt16)] = []
    ) {
        self.local = local
        self.enableLanProbe = enableLanProbe
        self.lanBeaconPort = lanBeaconPort
        self.lanEnableSubnetSweep = lanEnableSubnetSweep
        self.lanExtraTargets = lanExtraTargets
    }

    public nonisolated static func serviceName(identity: DeviceID, purpose: DiscoveryPurpose, intendedPeer: DeviceID? = nil) -> String {
        let base = "DeskFuse-" + String(identity.fingerprint.prefix(12)) + "-" + purpose.rawValue
        if purpose == .main, let intendedPeer {
            return base + "-" + String(intendedPeer.fingerprint.prefix(12))
        }
        return base
    }

    public static func service(identity: DeviceID, name: String, purpose: DiscoveryPurpose, intendedPeer: DeviceID? = nil) -> NWListener.Service {
        let safeName = PairingMessage.validDeviceName(name) ? name : "Mac"
        var record = NWTXTRecord(["v": "2", "id": identity.fingerprint, "name": safeName, "purpose": purpose.rawValue])
        if let intendedPeer { record["for"] = intendedPeer.fingerprint }
        return NWListener.Service(name: serviceName(identity: identity, purpose: purpose, intendedPeer: intendedPeer), type: serviceType, txtRecord: record)
    }

    public static func rawAdvertiseDescriptor(identity: DeviceID, name: String, purpose: DiscoveryPurpose, intendedPeer: DeviceID? = nil) -> nw_advertise_descriptor_t? {
        let safeName = PairingMessage.validDeviceName(name) ? name : "Mac"
        let serviceName = serviceName(identity: identity, purpose: purpose, intendedPeer: intendedPeer)
        guard let descriptor = nw_advertise_descriptor_create_bonjour_service(serviceName, serviceType, nil) else {
            return nil
        }
        var entries: [String: String] = ["v": "2", "id": identity.fingerprint, "name": safeName, "purpose": purpose.rawValue]
        if let intendedPeer { entries["for"] = intendedPeer.fingerprint }
        let txtBytes = NativeBonjourPresence.encodeTXTRecord(entries)
        txtBytes.withUnsafeBytes { raw in
            if let base = raw.baseAddress, raw.count > 0 {
                let txt = nw_txt_record_create_with_bytes(base.assumingMemoryBound(to: UInt8.self), raw.count)
                nw_advertise_descriptor_set_txt_record_object(descriptor, txt)
            }
        }
        return descriptor
    }

    public func start() {
        guard !isRunning else { return }
        isRunning = true
        bonjourReady = false
        lanReady = false
        bonjourFailure = nil
        lanFailure = nil
        bonjourDevices = []
        lanDevices = []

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
                    self.bonjourReady = true
                    self.bonjourFailure = nil
                    self.publishReadiness()
                case let .failed(error):
                    self.bonjourReady = false
                    self.bonjourFailure = String(describing: error)
                    self.browser?.cancel(); self.browser = nil
                    self.bonjourDevices = []
                    self.publishMergedDevices()
                    self.evaluateFailure()
                case let .waiting(error):
                    self.bonjourReady = false
                    self.bonjourFailure = String(describing: error)
                    self.evaluateFailure()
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
                self.bonjourDevices = devices
                self.publishMergedDevices()
            }
        }
        opened.start(queue: DispatchQueue(label: "cc.godd.deskfuse.v2.discovery"))

        if enableLanProbe {
            let scanner = NativeLanScanner(
                local: local,
                beaconPort: lanBeaconPort,
                enableSubnetSweep: lanEnableSubnetSweep,
                extraTargets: lanExtraTargets
            )
            lanScanner = scanner
            scanner.onReady = { [weak self, weak scanner] in
                guard let self, self.lanScanner === scanner, self.isRunning else { return }
                self.lanReady = true
                self.lanFailure = nil
                self.publishReadiness()
            }
            scanner.onDevices = { [weak self, weak scanner] devices in
                guard let self, self.lanScanner === scanner, self.isRunning else { return }
                self.lanDevices = devices
                self.publishMergedDevices()
            }
            scanner.onFailure = { [weak self, weak scanner] error in
                guard let self, self.lanScanner === scanner, self.isRunning else { return }
                self.lanReady = false
                self.lanFailure = error
                self.lanDevices = []
                self.publishMergedDevices()
                self.evaluateFailure()
            }
            scanner.start()
        }
    }

    /// Repeat the discovery query without restarting Bonjour or another subnet sweep.
    public func refreshReachability() {
        lanScanner?.probeKnownAndBroadcast()
    }

    public func probeHost(_ host: String, force: Bool = false) {
        lanScanner?.probeHost(host, force: force)
    }

    public func stop() {
        isRunning = false
        bonjourReady = false
        lanReady = false
        bonjourFailure = nil
        lanFailure = nil
        browser?.cancel(); browser = nil
        lanScanner?.stop(); lanScanner = nil
        bonjourDevices = []
        lanDevices = []
        onDevices([])
    }

    private func publishReadiness() {
        if bonjourReady || lanReady {
            onReady()
        }
    }

    private func evaluateFailure() {
        // Only surface discovery failure if every enabled channel has failed.
        if enableLanProbe {
            if lanReady || bonjourReady { return }
            if let bErr = bonjourFailure, let lErr = lanFailure {
                stop()
                onFailure("bonjour:\(bErr); lan:\(lErr)")
            }
        } else if let bErr = bonjourFailure {
            if browser == nil { stop() }
            onFailure(bErr)
        }
    }

    private func publishMergedDevices() {
        guard isRunning else { return }
        // Merge Bonjour and LAN UDP results.
        // 1. Combine same (fingerprint, purpose), keeping Bonjour endpoint when available
        //    for seamless reconnect while preserving LAN `discoveryHost` and interface hints.
        // 2. For the same peer, prefer `.pairing` over `.presence` so a peer never appears twice.
        var byKey: [String: DiscoveredDevice] = [:]
        var keyOrder: [String] = []

        func insert(_ incoming: DiscoveredDevice) {
            let key = "\(incoming.advertisedIdentity.fingerprint)|\(incoming.purpose.rawValue)"
            if var existing = byKey[key] {
                for iface in incoming.interfaces where !existing.interfaces.contains(iface) {
                    existing.interfaces.append(iface)
                }
                existing.interfaces.sort()
                if existing.discoveryHost == nil, let host = incoming.discoveryHost {
                    existing.discoveryHost = host
                    existing.beaconPort = incoming.beaconPort
                }
                byKey[key] = existing
            } else if keyOrder.count < 64 {
                keyOrder.append(key)
                byKey[key] = incoming
            }
        }

        // Bonjour first so Bonjour endpoints stay primary when mDNS works.
        for device in bonjourDevices { insert(device) }
        for device in lanDevices { insert(device) }

        // Deduplicate `.presence` when `.pairing` already exists for the same peer,
        // propagating any LAN `discoveryHost` and interfaces onto the `.pairing` entry first.
        let pairingPeers = Set(
            byKey.values
                .filter { $0.purpose == .pairing }
                .map(\.advertisedIdentity)
        )
        for key in keyOrder {
            guard let device = byKey[key],
                  device.purpose == .presence,
                  pairingPeers.contains(device.advertisedIdentity) else { continue }
            let pairingKey = "\(device.advertisedIdentity.fingerprint)|\(DiscoveryPurpose.pairing.rawValue)"
            if var paired = byKey[pairingKey] {
                if paired.discoveryHost == nil {
                    paired.discoveryHost = device.discoveryHost
                    paired.beaconPort = device.beaconPort
                }
                for iface in device.interfaces where !paired.interfaces.contains(iface) {
                    paired.interfaces.append(iface)
                }
                paired.interfaces.sort()
                byKey[pairingKey] = paired
            }
        }
        var merged: [DiscoveredDevice] = []
        for key in keyOrder {
            guard let device = byKey[key] else { continue }
            if device.purpose == .presence && pairingPeers.contains(device.advertisedIdentity) { continue }
            merged.append(device)
        }
        onDevices(merged.sorted { $0.name == $1.name ? $0.id < $1.id : $0.name < $1.name })
    }
}
