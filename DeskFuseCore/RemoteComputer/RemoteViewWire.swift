import CoreGraphics
import Foundation

public enum RemoteViewKind: String, Codable, Sendable {
    case desktop
    case application
}

public enum RemoteVideoCodec: UInt8, Codable, Sendable {
    case h264 = 1
    case hevc = 2

    public var label: String {
        switch self {
        case .h264: "H.264"
        case .hevc: "HEVC"
        }
    }
}

public enum RemoteQualityPreset: String, Codable, CaseIterable, Identifiable, Sendable {
    case uhd
    case ultra
    case balanced
    case smooth

    public var id: Self { self }

    public var title: String {
        switch self {
        case .uhd: "3840 × 2160 (4K)"
        case .ultra: "2560 × 1440"
        case .balanced: "1920 × 1080"
        case .smooth: "1440 × 810"
        }
    }

    public var maxLongEdge: Int {
        switch self {
        case .uhd: 3840
        case .ultra: 2560
        case .balanced: 1920
        case .smooth: 1440
        }
    }

    public var targetFPS: Int {
        switch self {
        case .uhd, .ultra, .balanced: 60
        case .smooth: 30
        }
    }

    public var targetBitrate: Int {
        switch self {
        case .uhd: 36_000_000
        case .ultra: 16_000_000
        case .balanced: 9_000_000
        case .smooth: 4_000_000
        }
    }
}

public struct RemoteDisplayInfo: Codable, Identifiable, Equatable, Sendable {
    public let displayID: UInt32
    public let name: String
    public let width: Int
    public let height: Int
    public let pixelWidth: Int
    public let pixelHeight: Int
    public let scaleFactor: Double
    public let refreshHz: Double
    public let isMain: Bool
    public let isVirtual: Bool
    public let originX: Double
    public let originY: Double
    public let previewJPEG: Data?

    public var id: UInt32 { displayID }

    public init(
        displayID: UInt32,
        name: String,
        width: Int,
        height: Int,
        pixelWidth: Int,
        pixelHeight: Int,
        scaleFactor: Double,
        refreshHz: Double,
        isMain: Bool,
        isVirtual: Bool = false,
        originX: Double,
        originY: Double,
        previewJPEG: Data? = nil
    ) {
        self.displayID = displayID
        self.name = name
        self.width = width
        self.height = height
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.scaleFactor = scaleFactor
        self.refreshHz = refreshHz
        self.isMain = isMain
        self.isVirtual = isVirtual
        self.originX = originX
        self.originY = originY
        self.previewJPEG = previewJPEG
    }
}

public struct RemoteAppInfo: Codable, Identifiable, Equatable, Sendable {
    public let id: UUID
    public let name: String
    public let bundleIdentifier: String?
    public let processID: Int32?
    public let category: String?
    public let windowCount: Int
    public let primaryWindowWidth: Double?
    public let primaryWindowHeight: Double?
    public let iconPNG: Data?

    public var appKey: String {
        if let bundleIdentifier, !bundleIdentifier.isEmpty {
            return "bundle:\(bundleIdentifier.lowercased())"
        }
        return "id:\(id.uuidString.lowercased())"
    }

    public var isRunning: Bool { processID != nil }

    public var primaryWindowSize: CGSize? {
        guard let w = primaryWindowWidth, let h = primaryWindowHeight,
              w.isFinite, h.isFinite, w >= 60, h >= 48 else {
            return nil
        }
        return CGSize(width: w, height: h)
    }

    public init(
        id: UUID,
        name: String,
        bundleIdentifier: String?,
        processID: Int32?,
        category: String?,
        windowCount: Int,
        primaryWindowWidth: Double? = nil,
        primaryWindowHeight: Double? = nil,
        iconPNG: Data?
    ) {
        self.id = id
        self.name = name
        self.bundleIdentifier = bundleIdentifier
        self.processID = processID
        self.category = category
        self.windowCount = windowCount
        self.primaryWindowWidth = primaryWindowWidth
        self.primaryWindowHeight = primaryWindowHeight
        self.iconPNG = iconPNG
    }
}

public struct RemoteAppWindowInfo: Codable, Identifiable, Equatable, Sendable {
    public let windowID: UInt32
    public let title: String
    public let width: Double
    public let height: Double

    public var id: UInt32 { windowID }

    public init(windowID: UInt32, title: String, width: Double, height: Double) {
        self.windowID = windowID
        self.title = title
        self.width = width
        self.height = height
    }
}

/// Sampled RGB color of the captured remote application's titlebar (sRGB 0...1).
public struct RemoteTitlebarTint: Codable, Equatable, Sendable {
    public let r: Double
    public let g: Double
    public let b: Double

    public init(r: Double, g: Double, b: Double) {
        self.r = r
        self.g = g
        self.b = b
    }

    public var isDark: Bool {
        func linear(_ value: Double) -> Double {
            value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linear(r) + 0.7152 * linear(g) + 0.0722 * linear(b) < 0.179
    }
}

public enum RemoteApplicationWindowState: String, Codable, Equatable, Sendable {
    case active
    case emptyWindows
}

public struct RemoteCrossAppHint: Codable, Equatable, Sendable {
    public let appName: String
    public let bundleIdentifier: String?
    public let appID: UUID?
    public let processID: Int32

    public init(
        appName: String,
        bundleIdentifier: String?,
        appID: UUID?,
        processID: Int32
    ) {
        self.appName = appName
        self.bundleIdentifier = bundleIdentifier
        self.appID = appID
        self.processID = processID
    }
}

public enum RemoteFailureCode: String, Codable, Equatable, Sendable {
    case generic
    case virtualDisplayUnavailable
    case concurrencyLimitReached
    case screenLocked
    case permissionDenied
    case appExited
}

public struct RemoteSurfaceMetadata: Codable, Equatable, Sendable {
    public let sessionID: UUID
    public let kind: RemoteViewKind
    public let title: String
    public let appName: String?
    public let bundleIdentifier: String?
    public let displayID: UInt32?
    public let windowID: UInt32?
    public let logicalWidth: Double
    public let logicalHeight: Double
    public let pixelWidth: Int
    public let pixelHeight: Int
    public let scaleFactor: Double
    public let titlebarTint: RemoteTitlebarTint?
    /// 被控端从采集画面量出的应用窗口圆角（逻辑点）；旧版本不发送时为 nil。
    public let windowCornerRadius: Double?
    public let availableWindows: [RemoteAppWindowInfo]?
    public let availableDisplays: [RemoteDisplayInfo]?
    public let inputPermitted: Bool
    public let isVirtualDisplay: Bool
    public let showsMenuBar: Bool
    public let hasMenuBar: Bool
    public let supports4K: Bool?
    public let applicationState: RemoteApplicationWindowState

    public init(
        sessionID: UUID,
        kind: RemoteViewKind,
        title: String,
        appName: String? = nil,
        bundleIdentifier: String? = nil,
        displayID: UInt32? = nil,
        windowID: UInt32? = nil,
        logicalWidth: Double,
        logicalHeight: Double,
        pixelWidth: Int,
        pixelHeight: Int,
        scaleFactor: Double,
        titlebarTint: RemoteTitlebarTint? = nil,
        windowCornerRadius: Double? = nil,
        availableWindows: [RemoteAppWindowInfo]? = nil,
        availableDisplays: [RemoteDisplayInfo]? = nil,
        inputPermitted: Bool = true,
        isVirtualDisplay: Bool = false,
        showsMenuBar: Bool = true,
        hasMenuBar: Bool = false,
        supports4K: Bool? = nil,
        applicationState: RemoteApplicationWindowState = .active
    ) {
        self.sessionID = sessionID
        self.kind = kind
        self.title = title
        self.appName = appName
        self.bundleIdentifier = bundleIdentifier
        self.displayID = displayID
        self.windowID = windowID
        self.logicalWidth = logicalWidth
        self.logicalHeight = logicalHeight
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.scaleFactor = scaleFactor
        self.titlebarTint = titlebarTint
        self.windowCornerRadius = windowCornerRadius
        self.availableWindows = availableWindows
        self.availableDisplays = availableDisplays
        self.inputPermitted = inputPermitted
        self.isVirtualDisplay = isVirtualDisplay
        self.showsMenuBar = showsMenuBar
        self.hasMenuBar = hasMenuBar
        self.supports4K = supports4K
        self.applicationState = applicationState
    }
}

public struct RemoteMouseEvent: Codable, Equatable, Sendable {
    public enum Action: UInt8, Codable, Sendable {
        case move = 0
        case down = 1
        case up = 2
        case drag = 3
    }

    public let x: Double
    public let y: Double
    public let action: Action
    public let button: UInt8
    public let clickCount: UInt8
    public let modifiers: UInt64

    public init(
        x: Double,
        y: Double,
        action: Action,
        button: UInt8 = 0,
        clickCount: UInt8 = 1,
        modifiers: UInt64 = 0
    ) {
        self.x = x
        self.y = y
        self.action = action
        self.button = button
        self.clickCount = clickCount
        self.modifiers = modifiers
    }
}

public struct RemoteScrollEvent: Codable, Equatable, Sendable {
    public let x: Double
    public let y: Double
    public let deltaX: Double
    public let deltaY: Double
    public let continuous: Bool
    public let scrollPhase: UInt32
    public let momentumPhase: UInt32
    public let modifiers: UInt64

    public init(
        x: Double,
        y: Double,
        deltaX: Double,
        deltaY: Double,
        continuous: Bool,
        scrollPhase: UInt32 = 0,
        momentumPhase: UInt32 = 0,
        modifiers: UInt64 = 0
    ) {
        self.x = x
        self.y = y
        self.deltaX = deltaX
        self.deltaY = deltaY
        self.continuous = continuous
        self.scrollPhase = scrollPhase
        self.momentumPhase = momentumPhase
        self.modifiers = modifiers
    }
}

public struct RemoteKeyEvent: Codable, Equatable, Sendable {
    public enum Action: UInt8, Codable, Sendable {
        case down = 0
        case up = 1
        case flags = 2
    }

    public let keyCode: UInt16
    public let action: Action
    public let isRepeat: Bool
    public let modifiers: UInt64

    public init(keyCode: UInt16, action: Action, isRepeat: Bool = false, modifiers: UInt64 = 0) {
        self.keyCode = keyCode
        self.action = action
        self.isRepeat = isRepeat
        self.modifiers = modifiers
    }
}

public enum RemoteSystemShortcut: String, Codable, CaseIterable, Identifiable, Sendable {
    case spotlight
    case appSwitcher
    case missionControl
    case hideApp
    case forceQuit
    case lockScreen

    public var id: Self { self }

    public var title: String {
        switch self {
        case .spotlight: "聚焦搜索（⌘ 空格）"
        case .appSwitcher: "切换应用（⌘ Tab）"
        case .missionControl: "调度中心（⌃ ↑）"
        case .hideApp: "隐藏前台应用（⌘ H）"
        case .forceQuit: "强制退出应用（⌥ ⌘ Esc）"
        case .lockScreen: "锁定远端屏幕（⌃ ⌘ Q）"
        }
    }
}

public enum RemoteCursorKind: String, Codable, Equatable, Sendable {
    case arrow
    case iBeam
    case pointingHand
    case openHand
    case closedHand
    case resizeLeftRight
    case resizeUpDown
    case crosshair
}

public struct RemoteStreamFrame: Equatable, Sendable {
    public static let headerBytes = 56
    public static let maximumParameterSetBytes = 65_535
    public static let maximumPayloadBytes = 3 * 1024 * 1024

    public let sessionID: UUID
    public let codec: RemoteVideoCodec
    public let sequence: UInt64
    public let presentationNanos: Int64
    public let isKeyFrame: Bool
    public let pixelWidth: UInt16
    public let pixelHeight: UInt16
    public let logicalWidth: Float
    public let logicalHeight: Float
    public let vps: Data
    public let sps: Data
    public let pps: Data
    public let avccBytes: Data

    public init(
        sessionID: UUID,
        codec: RemoteVideoCodec = .h264,
        sequence: UInt64,
        presentationNanos: Int64,
        isKeyFrame: Bool,
        pixelWidth: UInt16,
        pixelHeight: UInt16,
        logicalWidth: Float,
        logicalHeight: Float,
        vps: Data = Data(),
        sps: Data = Data(),
        pps: Data = Data(),
        avccBytes: Data
    ) {
        self.sessionID = sessionID
        self.codec = codec
        self.sequence = sequence
        self.presentationNanos = presentationNanos
        self.isKeyFrame = isKeyFrame
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.logicalWidth = logicalWidth
        self.logicalHeight = logicalHeight
        self.vps = vps
        self.sps = sps
        self.pps = pps
        self.avccBytes = avccBytes
    }

    public func validate() throws {
        guard sequence > 0,
              pixelWidth > 0, pixelHeight > 0,
              pixelWidth <= 7680, pixelHeight <= 4320,
              logicalWidth.isFinite, logicalWidth > 0,
              logicalHeight.isFinite, logicalHeight > 0,
              !avccBytes.isEmpty, avccBytes.count <= Self.maximumPayloadBytes,
              vps.count <= Self.maximumParameterSetBytes,
              sps.count <= Self.maximumParameterSetBytes,
              pps.count <= Self.maximumParameterSetBytes else {
            throw ControlProtocolError.malformed
        }
        if isKeyFrame {
            let validSets = codec == .hevc
                ? (!vps.isEmpty && !sps.isEmpty && !pps.isEmpty)
                : (vps.isEmpty && !sps.isEmpty && !pps.isEmpty)
            guard validSets else { throw ControlProtocolError.malformed }
        }
    }

    public func encodeBinary() throws -> Data {
        try validate()
        var out = Data()
        out.reserveCapacity(Self.headerBytes + vps.count + sps.count + pps.count + avccBytes.count)
        var rawUUID = sessionID.uuid
        withUnsafeBytes(of: &rawUUID) { out.append(contentsOf: $0) }
        out.append(codec.rawValue)
        out.append(isKeyFrame ? 1 : 0)
        out.appendLittleEndian(pixelWidth)
        out.appendLittleEndian(pixelHeight)
        out.appendLittleEndian(sequence)
        out.appendLittleEndian(UInt64(bitPattern: presentationNanos))
        out.appendLittleEndian(logicalWidth.bitPattern)
        out.appendLittleEndian(logicalHeight.bitPattern)
        out.appendLittleEndian(UInt16(vps.count))
        out.appendLittleEndian(UInt16(sps.count))
        out.appendLittleEndian(UInt16(pps.count))
        out.appendLittleEndian(UInt32(avccBytes.count))
        out.append(vps)
        out.append(sps)
        out.append(pps)
        out.append(avccBytes)
        return out
    }

    public static func decodeBinary(_ data: Data) throws -> Self {
        guard data.count >= headerBytes else { throw ControlProtocolError.malformed }
        let base = data.startIndex
        let uuid = UUID(uuid: (
            data[base], data[base + 1], data[base + 2], data[base + 3],
            data[base + 4], data[base + 5], data[base + 6], data[base + 7],
            data[base + 8], data[base + 9], data[base + 10], data[base + 11],
            data[base + 12], data[base + 13], data[base + 14], data[base + 15]
        ))
        guard let codec = RemoteVideoCodec(rawValue: data[base + 16]) else {
            throw ControlProtocolError.malformed
        }
        let flags = data[base + 17]
        let isKeyFrame = (flags & 1) != 0
        let pixelWidth = data.readLittleEndianUInt16(at: 18)
        let pixelHeight = data.readLittleEndianUInt16(at: 20)
        let sequence = data.readLittleEndianUInt64(at: 22)
        let presentationNanos = Int64(bitPattern: data.readLittleEndianUInt64(at: 30))
        let logicalWidth = Float(bitPattern: data.littleEndianUInt32(at: 38))
        let logicalHeight = Float(bitPattern: data.littleEndianUInt32(at: 42))
        let vpsLen = Int(data.readLittleEndianUInt16(at: 46))
        let spsLen = Int(data.readLittleEndianUInt16(at: 48))
        let ppsLen = Int(data.readLittleEndianUInt16(at: 50))
        let avccLen = Int(data.littleEndianUInt32(at: 52))
        let expectedTotal = headerBytes + vpsLen + spsLen + ppsLen + avccLen
        guard data.count == expectedTotal else { throw ControlProtocolError.malformed }

        var cursor = base + headerBytes
        let vps = Data(data[cursor..<(cursor + vpsLen)]); cursor += vpsLen
        let sps = Data(data[cursor..<(cursor + spsLen)]); cursor += spsLen
        let pps = Data(data[cursor..<(cursor + ppsLen)]); cursor += ppsLen
        let avccBytes = Data(data[cursor..<(cursor + avccLen)])

        let frame = Self(
            sessionID: uuid,
            codec: codec,
            sequence: sequence,
            presentationNanos: presentationNanos,
            isKeyFrame: isKeyFrame,
            pixelWidth: pixelWidth,
            pixelHeight: pixelHeight,
            logicalWidth: logicalWidth,
            logicalHeight: logicalHeight,
            vps: vps,
            sps: sps,
            pps: pps,
            avccBytes: avccBytes
        )
        try frame.validate()
        return frame
    }
}

public enum RemoteControlPacket: Codable, Equatable, Sendable {
    case listDisplays(requestID: UUID)
    case displays(requestID: UUID, items: [RemoteDisplayInfo])
    case listApplications(requestID: UUID)
    case applications(requestID: UUID, items: [RemoteAppInfo])

    case startDesktop(sessionID: UUID, displayID: UInt32, quality: RemoteQualityPreset)
    case startVirtualDesktop(sessionID: UUID, width: Int, height: Int, scaleFactor: Double, quality: RemoteQualityPreset)
    case startApplication(
        sessionID: UUID,
        appID: UUID,
        bundleIdentifier: String?,
        clientMaxWidth: Int,
        clientMaxHeight: Int,
        scaleFactor: Double,
        showsMenuBar: Bool,
        quality: RemoteQualityPreset
    )
    case switchDisplay(sessionID: UUID, displayID: UInt32)
    case focusAppWindow(sessionID: UUID, windowID: UInt32)
    case activateOrNewWindow(sessionID: UUID)
    case resizeVirtualDisplay(sessionID: UUID, width: Int, height: Int, scaleFactor: Double)
    case setMenuBarVisible(sessionID: UUID, visible: Bool)
    case setStreamPaused(sessionID: UUID, paused: Bool)
    case updateQuality(sessionID: UUID, quality: RemoteQualityPreset)
    case requestKeyFrame(sessionID: UUID)

    case focusWindow(sessionID: UUID)
    case mouse(sessionID: UUID, event: RemoteMouseEvent)
    case scroll(sessionID: UUID, event: RemoteScrollEvent)
    case key(sessionID: UUID, event: RemoteKeyEvent)
    case textCommit(sessionID: UUID, text: String)
    case systemShortcut(sessionID: UUID, shortcut: RemoteSystemShortcut)
    case releaseInput(sessionID: UUID)

    case surface(RemoteSurfaceMetadata)
    case crossAppActivated(sessionID: UUID, hint: RemoteCrossAppHint)
    /// The viewer's left drag moved the host app's window; the host put it back, and the viewer
    /// should move its own window for the rest of the drag instead.
    case appWindowDragged(sessionID: UUID)
    case cursor(sessionID: UUID, kind: RemoteCursorKind)
    case stop(sessionID: UUID)
    case failure(sessionID: UUID, message: String, code: RemoteFailureCode = .generic)
}

public enum RemoteViewPacket: Equatable, Sendable {
    case control(RemoteControlPacket)
    case video(RemoteStreamFrame)

    public static let limit = 4 * 1024 * 1024
    static let magic = Data("DF2VIEW1".utf8)
    private static let controlTag: UInt8 = 1
    private static let videoTag: UInt8 = 2

    static func header(_ binding: ControlBinding) -> Data {
        var uuid = binding.sessionID.uuid
        var generation = binding.generation.littleEndian
        let prefix = magic + withUnsafeBytes(of: &uuid) { Data($0) } + withUnsafeBytes(of: &generation) { Data($0) }
        return prefix + Data(repeating: 0, count: MainDataStreamHeader.encodedBytes - prefix.count)
    }

    public func framed() throws -> Data {
        let tag: UInt8
        let payload: Data
        switch self {
        case let .control(packet):
            tag = Self.controlTag
            payload = try JSONEncoder().encode(packet)
        case let .video(frame):
            tag = Self.videoTag
            payload = try frame.encodeBinary()
        }
        let bodySize = 1 + payload.count
        guard bodySize <= Self.limit else { throw ControlProtocolError.tooLarge }
        var data = Data()
        data.reserveCapacity(4 + bodySize)
        data.append(UInt32(bodySize).littleEndianData)
        data.append(tag)
        data.append(payload)
        return data
    }

    static func decodeBody(_ body: Data) throws -> Self {
        guard !body.isEmpty else { throw ControlProtocolError.malformed }
        let tag = body[body.startIndex]
        let payload = Data(body.dropFirst())
        switch tag {
        case controlTag:
            return .control(try JSONDecoder().decode(RemoteControlPacket.self, from: payload))
        case videoTag:
            return .video(try RemoteStreamFrame.decodeBinary(payload))
        default:
            throw ControlProtocolError.malformed
        }
    }
}

public struct RemoteViewDecoder: Sendable {
    private var buffer = Data()

    public init() {}

    public mutating func append(_ bytes: Data) throws -> [RemoteViewPacket] {
        guard bytes.count <= TCPFrame.maximumPayload else { throw ControlProtocolError.tooLarge }
        buffer.append(bytes)
        var packets: [RemoteViewPacket] = []
        var offset = 0
        while buffer.count - offset >= 4 {
            let size = Int(buffer.littleEndianUInt32(at: offset))
            guard size > 0, size <= RemoteViewPacket.limit else { throw ControlProtocolError.tooLarge }
            guard buffer.count - offset >= 4 + size else { break }
            guard packets.count < 64 else { throw ControlProtocolError.messageFlood }
            let start = buffer.startIndex + offset + 4
            let body = Data(buffer[start..<(start + size)])
            packets.append(try RemoteViewPacket.decodeBody(body))
            offset += 4 + size
        }
        if offset > 0 {
            if offset == buffer.count {
                buffer.removeAll(keepingCapacity: buffer.count <= 128 * 1024)
            } else {
                buffer = Data(buffer.dropFirst(offset))
            }
        }
        return packets
    }
}

private extension Data {
    mutating func appendLittleEndian(_ value: UInt16) {
        var le = value.littleEndian
        Swift.withUnsafeBytes(of: &le) { append(contentsOf: $0) }
    }

    mutating func appendLittleEndian(_ value: UInt32) {
        var le = value.littleEndian
        Swift.withUnsafeBytes(of: &le) { append(contentsOf: $0) }
    }

    mutating func appendLittleEndian(_ value: UInt64) {
        var le = value.littleEndian
        Swift.withUnsafeBytes(of: &le) { append(contentsOf: $0) }
    }

    func readLittleEndianUInt16(at offset: Int) -> UInt16 {
        let s = startIndex + offset
        return UInt16(self[s]) | (UInt16(self[s + 1]) << 8)
    }

    func readLittleEndianUInt64(at offset: Int) -> UInt64 {
        let s = startIndex + offset
        var value: UInt64 = 0
        for idx in 0..<8 {
            value |= UInt64(self[s + idx]) << (UInt64(idx) * 8)
        }
        return value
    }
}
