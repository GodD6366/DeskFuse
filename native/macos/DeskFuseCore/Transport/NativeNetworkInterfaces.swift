import Darwin
import Foundation
@preconcurrency import Network
import Synchronization

public enum NetworkInterfaceError: String, Error, Sendable { case unavailable }
public struct NativeNetworkInterface: Identifiable, Equatable, Sendable {
    public let name: String
    public let index: Int
    public let kind: String
    public var id: String { name }
    public var title: String { "\(kind) · \(name)" }
}

/// An exact, immutable interface constraint, not merely a source address or a
/// Wi-Fi/wired preference. Public Swift and C Network APIs use their own native
/// interface handles; never bridge private overlay objects.
@MainActor
public final class NativeInterfaceBinding {
    public let name: String
    public let index: Int
    private let swiftInterface: NWInterface
    private let rawInterface: nw_interface_t
    fileprivate init(swift: NWInterface, raw: nw_interface_t) {
        name = swift.name; index = swift.index; swiftInterface = swift; rawInterface = raw
    }
    public func validate() throws {
        guard if_nametoindex(name) == UInt32(index) else { throw NetworkInterfaceError.unavailable }
    }
    func apply(to parameters: NWParameters) throws {
        try validate(); parameters.requiredInterface = swiftInterface
    }
    func apply(to parameters: nw_parameters_t) throws {
        try validate(); nw_parameters_require_interface(parameters, rawInterface)
    }
}

/// Monitors live only while the device window is open. Active connection owners
/// retain immutable bindings after this inventory stops. Match both public API
/// inventories by name AND index before offering an exact interface to the UI.
@MainActor
public final class NativeNetworkInterfaces {
    public var onInterfaces: @MainActor ([NativeNetworkInterface]) -> Void = { _ in }
    public private(set) var interfaces: [NativeNetworkInterface] = []
    private var swiftMonitor: NWPathMonitor?
    private var rawMonitor: nw_path_monitor_t?
    private var swiftInterfaces: [NWInterface] = []
    private var rawInterfaces: [nw_interface_t] = []
    private var generation = 0
    private var lastRawUpdate: UInt64 = 0
    private let queue = DispatchQueue(label: "cc.godd.deskfuse.v2.interface-inventory")
    public init() {}
    public func start() {
        guard swiftMonitor == nil else { return }
        generation += 1; let token = generation
        let swift = NWPathMonitor(); swiftMonitor = swift
        swift.pathUpdateHandler = { [weak self, weak swift] _ in
            Task { @MainActor in
                guard let self, self.generation == token, self.swiftMonitor === swift, let swift else { return }
                self.swiftInterfaces = Array(swift.currentPath.availableInterfaces.prefix(64))
                self.publish()
            }
        }
        swift.start(queue: queue)
        let raw = nw_path_monitor_create(); rawMonitor = raw
        let sequence = Mutex<UInt64>(0)
        nw_path_monitor_set_update_handler(raw) { @Sendable [weak self] path in
            var found: [nw_interface_t] = []
            nw_path_enumerate_interfaces(path) { interface in
                guard found.count < 64 else { return false }
                found.append(interface); return true
            }
            let values = found
            let number = sequence.withLock { value in value += 1; return value }
            Task { @MainActor in
                guard let self, self.generation == token, self.rawMonitor != nil, number > self.lastRawUpdate else { return }
                self.lastRawUpdate = number; self.rawInterfaces = values; self.publish()
            }
        }
        nw_path_monitor_set_queue(raw, queue); nw_path_monitor_start(raw)
    }
    public func stop() {
        generation += 1; swiftMonitor?.cancel(); swiftMonitor = nil
        if let rawMonitor { nw_path_monitor_cancel(rawMonitor); self.rawMonitor = nil }
        swiftInterfaces.removeAll(); rawInterfaces.removeAll(); lastRawUpdate = 0
        interfaces.removeAll(); onInterfaces([])
    }
    public func binding(named name: String) throws -> NativeInterfaceBinding? {
        if name.isEmpty { return nil }
        guard let swift = swiftInterfaces.first(where: { $0.name == name }),
              let raw = rawInterfaces.first(where: { Self.matches($0, swift) }) else { throw NetworkInterfaceError.unavailable }
        let value = NativeInterfaceBinding(swift: swift, raw: raw)
        try value.validate(); return value
    }
    private static func matches(_ raw: nw_interface_t, _ swift: NWInterface) -> Bool {
        nw_interface_get_index(raw) == UInt32(swift.index) && String(cString: nw_interface_get_name(raw)) == swift.name
    }
    private func publish() {
        let values = swiftInterfaces.compactMap { value -> NativeNetworkInterface? in
            guard value.type != .loopback, rawInterfaces.contains(where: { Self.matches($0, value) }), if_nametoindex(value.name) == UInt32(value.index) else { return nil }
            let kind: String
            switch value.type {
            case .wifi: kind = "Wi-Fi"
            case .wiredEthernet: kind = "有线/Thunderbolt"
            case .cellular: kind = "蜂窝网络"
            default: kind = "其他网络"
            }
            return NativeNetworkInterface(name: value.name, index: value.index, kind: kind)
        }.sorted { $0.name < $1.name }
        if interfaces != values { interfaces = values; onInterfaces(values) }
    }
}
