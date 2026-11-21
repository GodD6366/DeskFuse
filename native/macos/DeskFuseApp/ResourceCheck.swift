import AppKit
import Darwin
import DeskFuseAppSupport
import DeskFuseCore
import Foundation
import Network

struct NativeMemorySample: Encodable {
    let phase: String
    let elapsedMilliseconds: Int64
    let residentBytes: UInt64
    let physicalFootprintBytes: UInt64
    let ownProcessOnly = true
    static func take(_ phase: String, started: ContinuousClock.Instant) throws -> Self {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let capacity = Int(count)
        let status = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: capacity) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        guard status == KERN_SUCCESS else { throw NSError(domain: "mach.task_info", code: Int(status)) }
        let duration = started.duration(to: .now).components
        return Self(phase: phase, elapsedMilliseconds: duration.seconds * 1000 + duration.attoseconds / 1_000_000_000_000_000,
                    residentBytes: info.resident_size, physicalFootprintBytes: info.phys_footprint)
    }
}

@MainActor
final class WeakHistoryWindow {
    weak var controller: HistoryWindowController?
    weak var model: HistoryModel?
    weak var window: NSWindow?
    init(_ controller: HistoryWindowController) { self.controller = controller; model = controller.model; window = controller.window }
    var released: Bool { controller == nil && model == nil && window == nil }
}

/// Loopback-only, ephemeral trusted endpoints held throughout resource samples.
/// Includes Network/Control timers in the SAME App process; not a peer machine.
@MainActor
final class ResourceNetwork {
    private let first: NativeIdentity
    private let second: NativeIdentity
    private var listener: NWListener?
    private var client: NativeControlPeer?
    private var server: NativeControlPeer?
    private(set) var failure: String?
    var isActive: Bool { client?.isActive == true && server?.isActive == true }
    var pongs: Int { (client?.receivedPongs ?? 0) + (server?.receivedPongs ?? 0) }
    init() throws { first = try .ephemeral(); second = try .ephemeral() }
    private func trust(_ peer: DeviceID) -> TrustedPeer { TrustedPeer(deviceID: peer, pairingContextID: Data(repeating: 2, count: 32), trustedAt: Date()) }
    func start() async throws {
        let parameters = try NativeTLS.parameters(transport: .tcp, purpose: .main, identity: second, peer: .pinned(first.deviceID))
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        let listener = try NWListener(using: parameters)
        self.listener = listener
        listener.newConnectionHandler = { [weak self] connection in
            Task { @MainActor in
                guard let self, self.server == nil else { connection.cancel(); return }
                do {
                    let peer = try NativeControlPeer(connection: connection, role: .server, local: self.second.deviceID, trust: self.trust(self.first.deviceID))
                    self.server = peer
                    peer.onClosed = { [weak self] reason in self?.failure = reason }
                    peer.start()
                } catch { self.failure = String(describing: error); connection.cancel() }
            }
        }
        listener.stateUpdateHandler = { [weak self] state in
            Task { @MainActor in
                guard let self else { return }
                if case let .failed(error) = state { self.failure = String(describing: error) }
                if case .ready = state, let port = self.listener?.port, self.client == nil {
                    do {
                        let parameters = try NativeTLS.parameters(transport: .tcp, purpose: .main, identity: self.first, peer: .pinned(self.second.deviceID))
                        let connection = NWConnection(host: .ipv4(.loopback), port: port, using: parameters)
                        let peer = try NativeControlPeer(connection: connection, role: .client, local: self.first.deviceID, trust: self.trust(self.second.deviceID))
                        self.client = peer
                        peer.onClosed = { [weak self] reason in self?.failure = reason }
                        peer.start()
                    } catch { self.failure = String(describing: error) }
                }
            }
        }
        listener.start(queue: DispatchQueue(label: "cc.godd.deskfuse.v2.resource-network"))
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while !isActive, failure == nil, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        guard isActive else { throw AppActionError.sessionUnavailable }
    }
    func stop() { client?.close(); server?.close(); listener?.cancel(); client = nil; server = nil; listener = nil }
}
