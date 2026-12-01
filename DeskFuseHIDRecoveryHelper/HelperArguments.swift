import DeskFuseCore
import Foundation

enum HelperUsageError: Error, CustomStringConvertible, Sendable {
    case missingValue(String)
    case invalidValue(flag: String, value: String)
    case conflictingModes
    case missingRequired(String)

    var description: String {
        switch self {
        case let .missingValue(flag):
            return "missing value for \(flag)"
        case let .invalidValue(flag, value):
            return "invalid value for \(flag): \(value)"
        case .conflictingModes:
            return "choose only one of --inspect, --dev-apply, --recover"
        case let .missingRequired(what):
            return "missing required \(what)"
        }
    }
}

struct HelperArguments: Sendable {
    enum Mode: String, Sendable {
        case inspect
        case devApply
        case recover
    }

    var mode: Mode = .inspect
    var endpointRegistryID: UInt64?
    var endpointSerial: String?
    var expectedDeviceName: String?
    var deviceIndex: HIDPPDeviceIndex?
    var controlIDs: [HIDPPControlID] = []
    var profileID: UUID?
    var profileVersion: UInt64?
    var stateDirectory: URL
    var leaseDirectory: URL
    var leaseTimeout: TimeInterval = 10
    var discoveryTimeout: TimeInterval = 5
    var parentPID: Int32?
    var manifestPath: String?
    var showHelp = false

    static let usage = """
    DeskFuseHIDRecoveryHelper — explicit HID++ Divert inspection and recovery

    Default (no mode flag) is read-only inspection.

    INSPECT
      --inspect --device <0|1..6|255> [--endpoint-registry-id <id>|--endpoint-serial <serial>]
      Reads the control table and current reporting state. Never writes.

    DEVELOPMENT ACCEPTANCE (writes only after an explicit "arm" line on stdin)
      --dev-apply --device <0|1..6|255> --cid <cid> [--cid <cid>...]
                  --profile-id <uuid> --profile-version <n>
                  [--endpoint-registry-id <id>|--endpoint-serial <serial>]
      Opens a development-only gate, records a manifest and lease, then waits.
      Type "arm" to divert. "stop" or EOF restores and exits.
      This path is not recovery evidence and must not be used in production.

    RECOVERY
      --recover --manifest <path>
      --recover [--endpoint-registry-id <id>|--endpoint-serial <serial>]
      Clears only the temporary divert bits recorded in the manifest, verifies
      each readback, writes a receipt, and never claims an unverified restore.

    COMMON
      --state-dir <dir> --lease-dir <dir>
      --lease-timeout <seconds> --discovery-timeout <seconds>
      --parent-pid <pid>
      --help
    """

    static func parse(_ raw: [String]) throws -> Self {
        let defaults = makeDefaults()
        var arguments = defaults
        var index = 0
        var modeCount = 0

        while index < raw.count {
            let flag = raw[index]
            switch flag {
            case "--inspect":
                arguments.mode = .inspect
                modeCount += 1
            case "--dev-apply":
                arguments.mode = .devApply
                modeCount += 1
            case "--recover":
                arguments.mode = .recover
                modeCount += 1
            case "--endpoint-registry-id":
                let value = try nextValue(raw, &index, flag)
                guard let parsed = parseUInt64(value) else {
                    throw HelperUsageError.invalidValue(flag: flag, value: value)
                }
                arguments.endpointRegistryID = parsed
            case "--endpoint-serial":
                arguments.endpointSerial = try nextValue(raw, &index, flag)
            case "--expected-device-name":
                let name = try nextValue(raw, &index, flag)
                guard !name.isEmpty, name.utf8.count < 128 else {
                    throw HelperUsageError.invalidValue(flag: flag, value: name)
                }
                arguments.expectedDeviceName = name
            case "--device":
                let value = try nextValue(raw, &index, flag)
                guard let parsed = parseUInt64(value),
                      parsed <= 0xff,
                      parsed == 0 || parsed == 255 || (parsed >= 1 && parsed <= 6)
                else {
                    throw HelperUsageError.invalidValue(flag: flag, value: value)
                }
                arguments.deviceIndex = HIDPPDeviceIndex(UInt8(parsed))
            case "--cid":
                let value = try nextValue(raw, &index, flag)
                guard let parsed = parseUInt64(value),
                      parsed <= 0xffff,
                      let control = HIDPPControlID(rawValue: UInt16(parsed))
                else {
                    throw HelperUsageError.invalidValue(flag: flag, value: value)
                }
                arguments.controlIDs.append(control)
            case "--profile-id":
                let value = try nextValue(raw, &index, flag)
                guard let parsed = UUID(uuidString: value) else {
                    throw HelperUsageError.invalidValue(flag: flag, value: value)
                }
                arguments.profileID = parsed
            case "--profile-version":
                let value = try nextValue(raw, &index, flag)
                guard let parsed = parseUInt64(value), parsed > 0, parsed < .max else {
                    throw HelperUsageError.invalidValue(flag: flag, value: value)
                }
                arguments.profileVersion = parsed
            case "--state-dir":
                arguments.stateDirectory = URL(
                    fileURLWithPath: try nextValue(raw, &index, flag),
                    isDirectory: true
                )
            case "--lease-dir":
                arguments.leaseDirectory = URL(
                    fileURLWithPath: try nextValue(raw, &index, flag),
                    isDirectory: true
                )
            case "--lease-timeout":
                let value = try nextValue(raw, &index, flag)
                guard let parsed = Double(value), parsed >= 2, parsed <= 300 else {
                    throw HelperUsageError.invalidValue(flag: flag, value: value)
                }
                arguments.leaseTimeout = parsed
            case "--discovery-timeout":
                let value = try nextValue(raw, &index, flag)
                guard let parsed = Double(value), parsed >= 1, parsed <= 60 else {
                    throw HelperUsageError.invalidValue(flag: flag, value: value)
                }
                arguments.discoveryTimeout = parsed
            case "--parent-pid":
                let value = try nextValue(raw, &index, flag)
                guard let parsed = Int32(value), parsed > 1 else {
                    throw HelperUsageError.invalidValue(flag: flag, value: value)
                }
                arguments.parentPID = parsed
            case "--manifest":
                arguments.manifestPath = try nextValue(raw, &index, flag)
            case "-h", "--help":
                arguments.showHelp = true
            default:
                throw HelperUsageError.invalidValue(flag: "argument", value: flag)
            }
            index += 1
        }

        guard modeCount <= 1 else { throw HelperUsageError.conflictingModes }
        guard !arguments.showHelp else { return arguments }

        switch arguments.mode {
        case .inspect:
            guard arguments.deviceIndex != nil else {
                throw HelperUsageError.missingRequired("--device for inspection")
            }
        case .devApply:
            guard arguments.deviceIndex != nil else {
                throw HelperUsageError.missingRequired("--device for --dev-apply")
            }
            guard !arguments.controlIDs.isEmpty else {
                throw HelperUsageError.missingRequired("at least one --cid")
            }
            guard arguments.profileID != nil else {
                throw HelperUsageError.missingRequired("--profile-id")
            }
            guard arguments.profileVersion != nil else {
                throw HelperUsageError.missingRequired("--profile-version")
            }
        case .recover:
            if arguments.manifestPath == nil,
               arguments.endpointRegistryID == nil,
               arguments.endpointSerial == nil
            {
                throw HelperUsageError.missingRequired(
                    "--manifest or an exact endpoint selector for --recover"
                )
            }
        }
        return arguments
    }

    private static func makeDefaults() -> Self {
        let support = FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        let base = support.appendingPathComponent(
            "DeskFuse/HIDPPDivert",
            isDirectory: true
        )
        var state = base.appendingPathComponent("manifests", isDirectory: true)
        var leases = base.appendingPathComponent("leases", isDirectory: true)
        let environment = ProcessInfo.processInfo.environment
        if let override = environment["DESKFUSE_HIDPP_STATE_DIR"], !override.isEmpty {
            state = URL(fileURLWithPath: override, isDirectory: true)
        }
        if let override = environment["DESKFUSE_HIDPP_LEASE_DIR"], !override.isEmpty {
            leases = URL(fileURLWithPath: override, isDirectory: true)
        }
        return Self(
            stateDirectory: state,
            leaseDirectory: leases
        )
    }

    private static func nextValue(
        _ raw: [String],
        _ index: inout Int,
        _ flag: String
    ) throws -> String {
        let next = index + 1
        guard next < raw.count else {
            throw HelperUsageError.missingValue(flag)
        }
        index = next
        return raw[next]
    }

    private static func parseUInt64(_ value: String) -> UInt64? {
        if value.hasPrefix("0x") || value.hasPrefix("0X") {
            return UInt64(value.dropFirst(2), radix: 16)
        }
        return UInt64(value)
    }
}
