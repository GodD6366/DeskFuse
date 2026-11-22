import Foundation

public enum HIDPPControlIDError: Error, Sendable, Equatable {
    case zero
}

/// A HID++ control ID. Zero is not a control; it is used as padding in the
/// diverted-buttons notification and as "keep current remap" in
/// `setCidReporting`.
public struct HIDPPControlID: Sendable, Hashable, Comparable, CustomStringConvertible, Codable {
    public let rawValue: UInt16

    public init?(rawValue: UInt16) {
        guard rawValue != 0 else { return nil }
        self.rawValue = rawValue
    }

    public init(_ rawValue: UInt16) throws {
        guard rawValue != 0 else { throw HIDPPControlIDError.zero }
        self.rawValue = rawValue
    }

    public static func < (lhs: Self, rhs: Self) -> Bool {
        lhs.rawValue < rhs.rawValue
    }

    public var description: String {
        String(format: "0x%04x", rawValue)
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        let value = try container.decode(UInt16.self)
        guard value != 0 else { throw HIDPPControlIDError.zero }
        rawValue = value
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

/// `getCidInfo` flags. The low byte is the v2 capability/classification byte;
/// the high byte is the v4 additional-flags byte. Unknown bits are retained:
/// callers must not guess a meaning for a bit this implementation does not
/// understand.
public struct HIDPPReprogControlFlags: OptionSet, Sendable, Hashable {
    public let rawValue: UInt16

    public init(rawValue: UInt16) {
        self.rawValue = rawValue
    }

    public static let mouse = Self(rawValue: 0x0001)
    public static let functionKey = Self(rawValue: 0x0002)
    public static let hotkey = Self(rawValue: 0x0004)
    public static let fnToggle = Self(rawValue: 0x0008)
    public static let reprogrammable = Self(rawValue: 0x0010)
    public static let divertable = Self(rawValue: 0x0020)
    public static let persistentlyDivertable = Self(rawValue: 0x0040)
    public static let virtual = Self(rawValue: 0x0080)
    public static let rawXY = Self(rawValue: 0x0100)
    public static let forceRawXY = Self(rawValue: 0x0200)
    public static let analyticsKeyEvents = Self(rawValue: 0x0400)
    public static let rawWheel = Self(rawValue: 0x0800)

    public static let known: Self = [
        .mouse,
        .functionKey,
        .hotkey,
        .fnToggle,
        .reprogrammable,
        .divertable,
        .persistentlyDivertable,
        .virtual,
        .rawXY,
        .forceRawXY,
        .analyticsKeyEvents,
        .rawWheel,
    ]

    public var isDivertable: Bool { contains(.divertable) }
    public var isPersistentlyDivertable: Bool { contains(.persistentlyDivertable) }
    public var isVirtual: Bool { contains(.virtual) }
    public var supportsRawXY: Bool { contains(.rawXY) }
    public var supportsForceRawXY: Bool { contains(.forceRawXY) }
    public var supportsAnalyticsKeyEvents: Bool { contains(.analyticsKeyEvents) }
    public var supportsRawWheel: Bool { contains(.rawWheel) }
    public var hasUnknownBits: Bool { !subtracting(.known).isEmpty }
}

/// Reporting state returned by `getCidReporting`. Only state bits are exposed;
/// the `*-valid` bits exist only in a `setCidReporting` request.
public struct HIDPPReprogReportingFlags: OptionSet, Sendable, Hashable {
    public let rawValue: UInt16

    public init(rawValue: UInt16) {
        self.rawValue = rawValue
    }

    public static let diverted = Self(rawValue: 0x0001)
    public static let persistentlyDiverted = Self(rawValue: 0x0004)
    public static let rawXY = Self(rawValue: 0x0010)
    public static let forceRawXY = Self(rawValue: 0x0040)
    public static let analyticsKeyEvents = Self(rawValue: 0x0100)
    public static let rawWheel = Self(rawValue: 0x0400)

    /// `*-valid` markers are request controls, not reporting state. Some
    /// devices echo them in `getCidReporting`; drop them before interpreting
    /// the remaining bits.
    public static let validity = Self(rawValue: 0x0aaa)

    public static let knownState: Self = [
        .diverted,
        .persistentlyDiverted,
        .rawXY,
        .forceRawXY,
        .analyticsKeyEvents,
        .rawWheel,
    ]

    public static let nonDivertState: Self = [
        .persistentlyDiverted,
        .rawXY,
        .forceRawXY,
        .analyticsKeyEvents,
        .rawWheel,
    ]

    public var isDiverted: Bool { contains(.diverted) }
    public var hasUnknownStateBits: Bool { !subtracting(.knownState).isEmpty }
}

public struct HIDPPReprogReportingState: Sendable, Equatable {
    public let controlID: HIDPPControlID
    public let flags: HIDPPReprogReportingFlags
    /// Nil means the device reports remap zero, which means "mapped to itself".
    public let remap: HIDPPControlID?

    public init(
        controlID: HIDPPControlID,
        flags: HIDPPReprogReportingFlags,
        remap: HIDPPControlID?
    ) {
        self.controlID = controlID
        self.flags = flags
        self.remap = remap
    }

    public var isDiverted: Bool { flags.isDiverted }

    /// This phase only changes the temporary divert bit. Arming is refused when
    /// any other reporting state is present, because that state belongs to
    /// another client or to a configuration this code does not restore.
    public var isCleanForTemporaryDivert: Bool {
        !flags.hasUnknownStateBits
            && flags.intersection(.nonDivertState).isEmpty
            && remap == nil
    }
}

public struct HIDPPReprogControlInfo: Sendable, Equatable {
    public let index: UInt8
    public let controlID: HIDPPControlID
    public let taskID: UInt16
    public let flags: HIDPPReprogControlFlags
    public let position: UInt8
    public let group: UInt8
    public let groupMask: UInt8

    public init(
        index: UInt8,
        controlID: HIDPPControlID,
        taskID: UInt16,
        flags: HIDPPReprogControlFlags,
        position: UInt8,
        group: UInt8,
        groupMask: UInt8
    ) {
        self.index = index
        self.controlID = controlID
        self.taskID = taskID
        self.flags = flags
        self.position = position
        self.group = group
        self.groupMask = groupMask
    }

    public var isDivertable: Bool {
        flags.isDivertable && !flags.isVirtual
    }
}

public struct HIDPPReprogWriteReceipt: Sendable, Equatable {
    public let controlID: HIDPPControlID
    public let requestedDiverted: Bool
    public let echo: [UInt8]
    public let readback: HIDPPReprogReportingState

    public init(
        controlID: HIDPPControlID,
        requestedDiverted: Bool,
        echo: [UInt8],
        readback: HIDPPReprogReportingState
    ) {
        self.controlID = controlID
        self.requestedDiverted = requestedDiverted
        self.echo = echo
        self.readback = readback
    }
}

public enum HIDPPReprogError: Error, Sendable, Equatable {
    case featureUnavailable
    case malformedResponse(function: UInt8, detail: String)
    case controlTableTooLarge(UInt8)
    case controlIndexOutOfRange(UInt8)
    case controlNotFound(HIDPPControlID)
    case controlNotDivertable(HIDPPControlID)
    case virtualControl(HIDPPControlID)
    case alreadyDiverted(HIDPPControlID)
    case unsupportedReportingState(
        controlID: HIDPPControlID,
        flags: HIDPPReprogReportingFlags
    )
    case echoMismatch(
        controlID: HIDPPControlID,
        expected: [UInt8],
        actual: [UInt8]
    )
    case readbackMismatch(
        controlID: HIDPPControlID,
        expected: Bool,
        actual: Bool
    )
    case unsupportedFunction(UInt8)
}

/// `REPROG_CONTROLS_V4` (`0x1b04`) control table and temporary-diversion
/// access.
///
/// Wire evidence:
/// - Logitech `SpecialKeysMseButtons` v2, tables 2/4/5/6/7 and the
///   `divertedButtonsEvent` packet.
/// - Solaar `hidpp20.py` at commit `e7304c4c451cc9bb4f206a914844525e67856a28`:
///   `getCount` function 0, `getCidInfo` function 1, `getCidReporting` function
///   2, `setCidReporting` function 3; `getCidInfo` returns bytes 4 and 8 as one
///   flags field and `getCidReporting` returns bytes 2 and 5 as one flags field.
/// - The repository's legacy `LogitechHIDProtocol`/`LogitechHIDDevice` path.
///
/// No feature-version gate is imposed: the pinned evidence does not define a
/// version range for `0x1b04`, so every reply is validated structurally, and
/// every write is checked by echo and readback. An unexpected layout is
/// reported as malformed rather than guessed.
public struct HIDPPReprogControlsFeature: Sendable {
    public static let maximumControls: UInt8 = 64

    public let channel: HIDPPTransactionChannel
    public let deviceIndex: HIDPPDeviceIndex
    public let info: HIDPPFeatureInfo

    public init?(
        channel: HIDPPTransactionChannel,
        deviceIndex: HIDPPDeviceIndex,
        capabilities: HIDPPCapabilities
    ) {
        guard let info = capabilities.reprogrammableControlsV4,
              info.id == .reprogrammableControlsV4
        else { return nil }
        self.channel = channel
        self.deviceIndex = deviceIndex
        self.info = info
    }

    public init(
        channel: HIDPPTransactionChannel,
        deviceIndex: HIDPPDeviceIndex,
        info: HIDPPFeatureInfo
    ) throws {
        guard info.id == .reprogrammableControlsV4, info.index.rawValue != 0 else {
            throw HIDPPReprogError.featureUnavailable
        }
        self.channel = channel
        self.deviceIndex = deviceIndex
        self.info = info
    }

    public var featureIndex: HIDPPFeatureIndex { info.index }
    public var featureVersion: UInt8 { info.version }

    /// `getCount` (function 0). The count is bounded before any table walk.
    public func controlCount() async throws -> UInt8 {
        // Use long reports for every REPROG_V4 call. Short reports are optional
        // on some HID++ endpoints, while 0x11 is required for this feature.
        let response = try await call(function: 0, reportID: .long)
        guard let count = response.parameters.first else {
            throw HIDPPReprogError.malformedResponse(
                function: 0,
                detail: "missing control count"
            )
        }
        guard count <= Self.maximumControls else {
            throw HIDPPReprogError.controlTableTooLarge(count)
        }
        return count
    }

    /// `getCidInfo` (function 1). The v4 reply is nine bytes: cid, task,
    /// primary flags, position, group, group mask, additional flags.
    public func controlInfo(index: UInt8) async throws -> HIDPPReprogControlInfo {
        let response = try await call(
            function: 1,
            parameters: [index],
            reportID: .long
        )
        guard response.parameters.count >= 9 else {
            throw HIDPPReprogError.malformedResponse(
                function: 1,
                detail: "expected at least 9 bytes, got \(response.parameters.count)"
            )
        }
        guard let controlID = HIDPPControlID(
            rawValue: Self.uint16(response.parameters[0...1])
        ) else {
            throw HIDPPReprogError.malformedResponse(
                function: 1,
                detail: "zero control ID at index \(index)"
            )
        }

        return HIDPPReprogControlInfo(
            index: index,
            controlID: controlID,
            taskID: Self.uint16(response.parameters[2...3]),
            flags: HIDPPReprogControlFlags(
                rawValue: UInt16(response.parameters[4])
                    | (UInt16(response.parameters[8]) << 8)
            ),
            position: response.parameters[5],
            group: response.parameters[6],
            groupMask: response.parameters[7]
        )
    }

    /// Reads the complete, bounded control table.
    public func controls() async throws -> [HIDPPReprogControlInfo] {
        let count = try await controlCount()
        guard count > 0 else { return [] }
        var result: [HIDPPReprogControlInfo] = []
        result.reserveCapacity(Int(count))
        for index in 0..<count {
            result.append(try await controlInfo(index: index))
        }
        return result
    }

    /// `getCidReporting` (function 2). The reply is five bytes
    /// (cid, primary flags, remap) and may include a sixth additional-flags
    /// byte on v4 devices.
    public func reporting(for controlID: HIDPPControlID) async throws -> HIDPPReprogReportingState {
        let cidBytes = Self.wireBytes(controlID)
        let cidHigh = cidBytes[0]
        let cidLow = cidBytes[1]
        let response = try await call(
            function: 2,
            parameters: [cidHigh, cidLow],
            reportID: .long
        )
        guard response.parameters.count >= 5 else {
            throw HIDPPReprogError.malformedResponse(
                function: 2,
                detail: "expected at least 5 bytes, got \(response.parameters.count)"
            )
        }
        let echoed = Self.uint16(response.parameters[0...1])
        guard echoed == controlID.rawValue else {
            throw HIDPPReprogError.malformedResponse(
                function: 2,
                detail: "cid echo \(String(format: "0x%04x", echoed)) != \(controlID)"
            )
        }
        let additional = response.parameters.count >= 6
            ? response.parameters[5]
            : 0
        let remapRaw = Self.uint16(response.parameters[3...4])
        let rawFlags = (
            UInt16(response.parameters[2])
                | (UInt16(additional) << 8)
        ) & ~HIDPPReprogReportingFlags.validity.rawValue
        return HIDPPReprogReportingState(
            controlID: controlID,
            flags: HIDPPReprogReportingFlags(rawValue: rawFlags),
            remap: HIDPPControlID(rawValue: remapRaw)
        )
    }

    /// Changes only the temporary divert bit. `dvalid` is always set; persist,
    /// raw XY, analytics, raw wheel and remap are sent as "unchanged".
    ///
    /// Enabling writes requires an open recovery gate. Clearing a temporary
    /// diversion is always allowed: it only returns the control to the device
    /// and is the recovery action.
    public func setTemporaryDivert(
        _ enabled: Bool,
        for controlID: HIDPPControlID,
        gate: HIDPPDivertWriteGate = .closed,
        beforeWrite: @Sendable () async throws -> Void = {}
    ) async throws -> HIDPPReprogWriteReceipt {
        if enabled {
            try gate.requireOpen()
        }

        let cidBytes = Self.wireBytes(controlID)
        let cidHigh = cidBytes[0]
        let cidLow = cidBytes[1]
        let flags: UInt8 = 0x02 | (enabled ? 0x01 : 0x00)
        let payload: [UInt8] = [cidHigh, cidLow, flags, 0, 0]

        try Task.checkCancellation()
        try await beforeWrite()
        let response = try await call(
            function: 3,
            parameters: payload,
            reportID: .long
        )
        guard response.parameters.count >= 3,
              response.parameters[0] == cidHigh,
              response.parameters[1] == cidLow,
              response.parameters[2] == flags
        else {
            throw HIDPPReprogError.echoMismatch(
                controlID: controlID,
                expected: payload,
                actual: Array(response.parameters.prefix(5))
            )
        }

        let readback = try await reporting(for: controlID)
        guard readback.isDiverted == enabled else {
            throw HIDPPReprogError.readbackMismatch(
                controlID: controlID,
                expected: enabled,
                actual: readback.isDiverted
            )
        }
        return HIDPPReprogWriteReceipt(
            controlID: controlID,
            requestedDiverted: enabled,
            echo: Array(response.parameters.prefix(5)),
            readback: readback
        )
    }

    public func validateDivertable(_ info: HIDPPReprogControlInfo) throws {
        guard !info.flags.isVirtual else {
            throw HIDPPReprogError.virtualControl(info.controlID)
        }
        guard info.flags.isDivertable else {
            throw HIDPPReprogError.controlNotDivertable(info.controlID)
        }
    }

    private func call(
        function: UInt8,
        parameters: [UInt8] = [],
        reportID: HIDPPReportID
    ) async throws -> HIDPPReport {
        do {
            return try await channel.request(
                deviceIndex: deviceIndex,
                feature: info.index,
                function: try HIDPPFunction(function),
                parameters: parameters,
                reportID: reportID
            )
        } catch let HIDPPTransactionError.deviceError(error)
            where error.code == HIDPPDeviceErrorCode.invalidFunction.rawValue
                || error.code == HIDPPDeviceErrorCode.unsupported.rawValue
        {
            throw HIDPPReprogError.unsupportedFunction(function)
        }
    }

    private static func wireBytes(_ controlID: HIDPPControlID) -> [UInt8] {
        [
            UInt8(controlID.rawValue >> 8),
            UInt8(controlID.rawValue & 0xff),
        ]
    }

    private static func uint16(_ bytes: ArraySlice<UInt8>) -> UInt16 {
        UInt16(bytes[bytes.startIndex]) << 8
            | UInt16(bytes[bytes.startIndex + 1])
    }
}
