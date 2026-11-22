import DeskFuseCore
import Foundation

@MainActor
final class NativePeerSessionPool {
    static let maximumSessions = 8

    private var storage: [DeviceID: DevicesPeerSession] = [:]

    var count: Int { storage.count }
    var isFull: Bool { storage.count >= Self.maximumSessions }
    var isActive: Bool { !storage.isEmpty }

    var ordered: [DevicesPeerSession] {
        storage.values.sorted { lhs, rhs in
            let left = lhs.peer.name
            let right = rhs.peer.name
            if left != right { return left.localizedStandardCompare(right) == .orderedAscending }
            return lhs.peer.deviceID.fingerprint < rhs.peer.deviceID.fingerprint
        }
    }

    func session(for device: DeviceID) -> DevicesPeerSession? { storage[device] }

    @discardableResult
    func insert(_ session: DevicesPeerSession) -> Bool {
        let device = session.peer.deviceID
        guard storage[device] == nil, !isFull else { return false }
        storage[device] = session
        return true
    }

    func remove(_ device: DeviceID) -> DevicesPeerSession? { storage.removeValue(forKey: device) }
}
