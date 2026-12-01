import DeskFuseCore
import Foundation

package struct MouseDeviceOption: Identifiable, Equatable {
    package struct Address: Equatable, Hashable {
        package let endpoint: UUID
        package let index: HIDPPDeviceIndex
        package let name: String
    }

    package let id: String
    package let name: String
    package var address: Address? = nil
    package var model: MousePhotoModel? { MousePhotoModel(name: name) }
}

package struct MouseInventorySnapshot {
    package struct PhysicalDevice {
        package let id: String
        package let name: String
        package let vendor: UInt16
        package let product: UInt16
        package let location: UInt32
        package let serial: String?
        package var isReceiver: Bool { name.localizedCaseInsensitiveContains("receiver") }

        package init(id: String, name: String, vendor: UInt16, product: UInt16, location: UInt32, serial: String?) {
            self.id = id
            self.name = name
            self.vendor = vendor
            self.product = product
            self.location = location
            self.serial = serial
        }
    }

    private var devices: [String: PhysicalDevice] = [:]
    private var namesByDevice: [String: [UInt8: MouseDeviceOption.Address]] = [:]

    package init() {}

    package mutating func updateDevices(_ snapshot: [PhysicalDevice]?) {
        guard let snapshot else { return }
        devices = Dictionary(snapshot.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        namesByDevice = namesByDevice.filter { devices[$0.key] != nil }
    }

    package func deviceID(for endpoint: HIDPPHIDEndpointIdentity) -> String? {
        let matches = devices.values.filter {
            $0.vendor == endpoint.vendorID && $0.product == endpoint.productID && $0.location == endpoint.locationID
                && ($0.serial == nil || endpoint.serialNumber == nil || $0.serial == endpoint.serialNumber)
        }
        return matches.count == 1 ? matches.first?.id : nil
    }

    package mutating func recordNames(_ names: [(index: UInt8, name: String)], for id: String, endpoint: UUID) {
        guard let device = devices[id], !names.isEmpty else { return }
        if !device.isReceiver { namesByDevice[id] = [:] }
        for (index, name) in names {
            guard Self.isKnownMouse(name) else {
                namesByDevice[id]?[index] = nil
                continue
            }
            namesByDevice[id, default: [:]][index] = MouseDeviceOption.Address(
                endpoint: endpoint, index: HIDPPDeviceIndex(index), name: name
            )
        }
    }

    package func options(openEndpoints: Set<UUID>) -> [MouseDeviceOption] {
        devices.values.flatMap { device -> [MouseDeviceOption] in
            let label = MousePhotoModel.receiverLabel(vendor: device.vendor, product: device.product) ?? device.name
            let names = (namesByDevice[device.id] ?? [:]).values.sorted { $0.index.rawValue < $1.index.rawValue }
            let namedDevice = !device.isReceiver || label != device.name
            if namedDevice || names.isEmpty {
                let primary = names.first { openEndpoints.contains($0.endpoint) } ?? names.first
                return [MouseDeviceOption(id: device.id, name: primary?.name ?? label,
                                          address: primary.flatMap { openEndpoints.contains($0.endpoint) ? $0 : nil })]
            }
            return names.map { mouse in
                MouseDeviceOption(id: "\(device.id):\(mouse.index.rawValue)", name: mouse.name,
                                  address: openEndpoints.contains(mouse.endpoint) ? mouse : nil)
            }
        }.sorted { left, right in
            if (left.model != nil) != (right.model != nil) { return left.model != nil }
            let comparison = left.name.localizedStandardCompare(right.name)
            return comparison == .orderedSame ? left.id < right.id : comparison == .orderedAscending
        }
    }

    package static func isKnownMouse(_ name: String) -> Bool {
        let name = name.lowercased()
        return MousePhotoModel(name: name) != nil || ["mx anywhere", "mx ergo", "mx vertical"].contains(where: name.contains)
    }
}
