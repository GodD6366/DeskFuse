import CryptoKit
import DeskFuseCore
import Foundation

/// Local hardware settings never follow a shared mouse-button profile to another mouse.
@MainActor
final class WheelModeRecovery {
    struct Device: Hashable {
        let endpoint: UUID
        let index: HIDPPDeviceIndex
        let persistentID: String?

        init(endpoint: UUID, index: HIDPPDeviceIndex, unit: [UInt8]?, serial: String?) {
            self.endpoint = endpoint
            self.index = index
            let identifier: String?
            if let unit, unit.count == 4, !unit.allSatisfy({ $0 == 0 }), !unit.allSatisfy({ $0 == 255 }) {
                identifier = "unit-" + Data(unit).base64EncodedString()
            } else if !(1...6).contains(index.rawValue), let serial, !serial.isEmpty, !serial.allSatisfy({ $0 == "0" }) {
                // A receiver's serial number identifies the dongle, never its paired mouse.
                identifier = "direct-" + serial
            } else {
                identifier = nil
            }
            persistentID = identifier.map { Data(SHA256.hash(data: Data($0.utf8))).base64EncodedString() }
        }
    }

    enum Decision: Equatable {
        case leave, confirmLater, restore(HIDPPWheelMode)
    }

    private let defaults: UserDefaults
    private let key = "mouse.explicitWheelModes"
    private var temporary: [Device: HIDPPWheelMode] = [:]
    private var pending: [Device: ContinuousClock.Instant] = [:]
    private var observed: [Device: HIDPPSmartShiftConfiguration] = [:]

    init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    var hasSelection: Bool { !temporary.isEmpty || defaults.dictionary(forKey: key)?.isEmpty == false }

    func forget(endpoint: UUID? = nil) {
        temporary = temporary.filter { $0.key.endpoint != endpoint && endpoint != nil }
        pending = pending.filter { $0.key.endpoint != endpoint && endpoint != nil }
        observed = observed.filter { $0.key.endpoint != endpoint && endpoint != nil }
    }

    func record(_ config: HIDPPSmartShiftConfiguration, device: Device, explicit: Bool) {
        if observed[device] != config || explicit {
            pending[device] = nil
            DFLog.info("mouse-hardware", "滚轮 slot=\(device.index.rawValue) mode=\(config.wheelMode) auto=\(config.autoDisengage) explicit=\(explicit)")
        }
        observed[device] = config
        guard explicit else { return }
        if let id = device.persistentID {
            var modes = defaults.dictionary(forKey: key) ?? [:]
            modes[id] = Int(config.wheelMode.rawValue)
            defaults.set(modes, forKey: key)
        } else {
            temporary[device] = config.wheelMode
        }
    }

    func check(_ config: HIDPPSmartShiftConfiguration, device: Device,
               now: ContinuousClock.Instant = .now) -> Decision {
        record(config, device: device, explicit: false)
        let saved = device.persistentID.flatMap { defaults.dictionary(forKey: key)?[$0] as? Int }
        let mode = saved.flatMap(UInt8.init(exactly:)).flatMap(HIDPPWheelMode.init(rawValue:)) ?? temporary[device]
        guard let mode, mode != config.wheelMode else {
            pending[device] = nil
            return .leave
        }
        if config.autoDisengage < 255, config.wheelMode == .freeSpin {
            // Wait through a normal SmartShift fling before correcting persistent drift.
            let first = pending[device] ?? now
            pending[device] = first
            if now - first < .seconds(3) { return .confirmLater }
        }
        pending[device] = nil
        return .restore(mode)
    }
}
