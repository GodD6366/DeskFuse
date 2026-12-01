import DeskFuseAppSupport
import DeskFuseCore
import IOKit.hid
import SwiftUI

@MainActor
final class MouseDeviceInventory: ObservableObject {
    @Published private(set) var options: [MouseDeviceOption] = []
    private var snapshot = MouseInventorySnapshot()

    func refresh(using hardware: MouseHardwareModel) async {
        var lastProbe: [UUID: ContinuousClock.Instant] = [:]
        while !Task.isCancelled {
            snapshot.updateDevices(Self.readDevices())
            let endpoints = hardware.manager.endpoints.filter(\.isOpen)
            let activeIDs = Set(endpoints.map(\.id))
            lastProbe = lastProbe.filter { activeIDs.contains($0.key) }
            publishOptions(openEndpoints: activeIDs)
            for endpoint in endpoints {
                guard !Task.isCancelled else { return }
                guard let deviceID = snapshot.deviceID(for: endpoint.identity),
                      endpoint.identity.product.localizedCaseInsensitiveContains("receiver")
                        || MouseInventorySnapshot.isKnownMouse(endpoint.identity.product),
                      lastProbe[endpoint.id].map({ ContinuousClock.now - $0 >= .seconds(15) }) ?? true
                else { continue }
                let names = await hardware.manager.mouseNames(endpointID: endpoint.id)
                guard !Task.isCancelled else { return }
                snapshot.updateDevices(Self.readDevices())
                let openIDs = Set(hardware.manager.endpoints.filter(\.isOpen).map(\.id))
                if openIDs.contains(endpoint.id) {
                    lastProbe[endpoint.id] = .now
                    snapshot.recordNames(names, for: deviceID, endpoint: endpoint.id)
                }
                publishOptions(openEndpoints: openIDs)
            }
            try? await Task.sleep(for: .seconds(1))
        }
    }

    func stop() {
        snapshot = MouseInventorySnapshot()
        if !options.isEmpty { options = [] }
    }

    private func publishOptions(openEndpoints: Set<UUID>) {
        let updated = snapshot.options(openEndpoints: openEndpoints)
        if options != updated { options = updated }
    }

    private static func readDevices() -> [MouseInventorySnapshot.PhysicalDevice]? {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOHIDDevice"), &iterator) == KERN_SUCCESS else {
            return nil
        }
        defer { IOObjectRelease(iterator) }
        var devices: [MouseInventorySnapshot.PhysicalDevice] = []
        while case let service = IOIteratorNext(iterator), service != 0 {
            defer { IOObjectRelease(service) }
            func property(_ key: String) -> Any? {
                IORegistryEntryCreateCFProperty(service, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
            }
            guard (property(kIOHIDPrimaryUsagePageKey) as? NSNumber)?.intValue == 1,
                  (property(kIOHIDPrimaryUsageKey) as? NSNumber)?.intValue == 2,
                  (property(kIOHIDBuiltInKey) as? NSNumber)?.boolValue != true else { continue }
            let name = property(kIOHIDProductKey) as? String ?? "未命名鼠标"
            guard !name.localizedCaseInsensitiveContains("trackpad"),
                  !name.localizedCaseInsensitiveContains("internal keyboard") else { continue }
            let vendor = (property(kIOHIDVendorIDKey) as? NSNumber)?.uint16Value ?? 0
            let product = (property(kIOHIDProductIDKey) as? NSNumber)?.uint16Value ?? 0
            let location = (property(kIOHIDLocationIDKey) as? NSNumber)?.uint32Value ?? 0
            let serial = (property(kIOHIDSerialNumberKey) as? String).flatMap { $0.isEmpty ? nil : $0 }
            var registryID: UInt64 = 0
            if serial == nil, location == 0 { _ = IORegistryEntryGetRegistryEntryID(service, &registryID) }
            let id = "\(vendor):\(product):\(serial ?? (location == 0 ? String(registryID) : String(location)))"
            devices.append(.init(id: id, name: name, vendor: vendor, product: product, location: location, serial: serial))
        }
        return IOIteratorIsValid(iterator) != 0 ? devices : nil
    }
}
