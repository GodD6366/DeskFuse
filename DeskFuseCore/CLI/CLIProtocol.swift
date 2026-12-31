import Foundation

public enum CLIProtocol {
    public static let version = 1
    public static let maxFrameBytes = 16 * 1024 * 1024
}

public enum CLIErrorCode: String, Codable, Sendable, Equatable {
    case invalidRequest = "invalid_request"
    case disabled
    case notReady = "not_ready"
    case notFound = "not_found"
    case ambiguous
    case unavailable
    case ioError = "io_error"
    case internalError = "internal_error"
}

public struct CLIErrorPayload: Codable, Sendable, Equatable {
    public let code: CLIErrorCode
    public let message: String

    public init(code: CLIErrorCode, message: String) {
        self.code = code
        self.message = message
    }
}

public enum CLIAction: Codable, Sendable, Equatable {
    case status
    case doctor
    case devicesList
    case clipList(query: String?, limit: Int, offset: Int, kind: String?, favoritesOnly: Bool, listID: String?)
    case clipCategories
    case clipGet(id: String, includeOCR: Bool)
    case clipCopy(id: String)
    case clipPush(text: String, copyToClipboard: Bool)
    case clipExport(id: String, outputPath: String)
    case sendFiles(paths: [String], device: String)
    case transferStatus(id: String)
    case shelfList
    case shelfAdd(paths: [String])
    case shelfRemove(paths: [String])
    case shelfClear
    case shelfSend(device: String)
    case shareStatus
    case shareStart
    case shareStop
    case updateStatus
    case updatePush(device: String?)
    case updateAuto(enabled: Bool)
}

public struct CLIRequest: Codable, Sendable, Equatable {
    public let version: Int
    public let action: CLIAction

    public init(version: Int = CLIProtocol.version, action: CLIAction) {
        self.version = version
        self.action = action
    }
}

public struct CLIStatusResult: Codable, Sendable, Equatable {
    public let appName: String
    public let bundleID: String
    public let appVersion: String
    public let ready: Bool
    public let dataDirectory: String
    public let mcpURL: String
    public let historyEntries: Int
    public let historyBytes: Int64
    public let pairedDevices: Int
    public let onlineDevices: Int
    public let lanShareRunning: Bool
    public let lanShareAddress: String?
    public let shelfCount: Int

    public init(
        appName: String,
        bundleID: String,
        appVersion: String,
        ready: Bool,
        dataDirectory: String,
        mcpURL: String,
        historyEntries: Int,
        historyBytes: Int64,
        pairedDevices: Int,
        onlineDevices: Int,
        lanShareRunning: Bool,
        lanShareAddress: String?,
        shelfCount: Int
    ) {
        self.appName = appName
        self.bundleID = bundleID
        self.appVersion = appVersion
        self.ready = ready
        self.dataDirectory = dataDirectory
        self.mcpURL = mcpURL
        self.historyEntries = historyEntries
        self.historyBytes = historyBytes
        self.pairedDevices = pairedDevices
        self.onlineDevices = onlineDevices
        self.lanShareRunning = lanShareRunning
        self.lanShareAddress = lanShareAddress
        self.shelfCount = shelfCount
    }
}

public struct CLIDoctorCheck: Codable, Sendable, Equatable {
    public enum Severity: String, Codable, Sendable, Equatable {
        case ok
        case info
        case warning
        case error
    }

    public let id: String
    public let severity: Severity
    public let title: String
    public let detail: String

    public init(id: String, severity: Severity, title: String, detail: String) {
        self.id = id
        self.severity = severity
        self.title = title
        self.detail = detail
    }
}

public struct CLIDoctorResult: Codable, Sendable, Equatable {
    public let healthy: Bool
    public let appVersion: String
    public let osVersion: String
    public let checks: [CLIDoctorCheck]

    public init(healthy: Bool, appVersion: String, osVersion: String, checks: [CLIDoctorCheck]) {
        self.healthy = healthy
        self.appVersion = appVersion
        self.osVersion = osVersion
        self.checks = checks
    }
}

public struct CLIDeviceSummary: Codable, Sendable, Equatable {
    public let id: String
    public let name: String
    public let online: Bool
    public let status: String
    public let transport: String?
    public let routeKind: String?
    public let remoteEndpoint: String?
    public let rttMs: UInt64?
    public let clipboardSync: String
    public let filesAvailable: Bool
    public let error: String?

    public init(
        id: String,
        name: String,
        online: Bool,
        status: String,
        transport: String?,
        routeKind: String?,
        remoteEndpoint: String?,
        rttMs: UInt64?,
        clipboardSync: String,
        filesAvailable: Bool,
        error: String?
    ) {
        self.id = id
        self.name = name
        self.online = online
        self.status = status
        self.transport = transport
        self.routeKind = routeKind
        self.remoteEndpoint = remoteEndpoint
        self.rttMs = rttMs
        self.clipboardSync = clipboardSync
        self.filesAvailable = filesAvailable
        self.error = error
    }
}

public struct CLIDevicesListResult: Codable, Sendable, Equatable {
    public let localDeviceID: String
    public let devices: [CLIDeviceSummary]

    public init(localDeviceID: String, devices: [CLIDeviceSummary]) {
        self.localDeviceID = localDeviceID
        self.devices = devices
    }
}

public struct CLIClipEntrySummary: Codable, Sendable, Equatable {
    public let id: String
    public let title: String
    public let preview: String
    public let kind: String
    public let formats: [String]
    public let favorite: Bool
    public let availability: String
    public let lastUsedMilliseconds: Int64
    public let sourceAppID: String?
    public let sourceDeviceID: String?
    public let byteCount: Int
    public let textByteCount: Int
    public let recognizedPreview: String?
    public let ocrMatched: Bool
    public let listIDs: [String]

    public init(
        id: String,
        title: String,
        preview: String,
        kind: String,
        formats: [String],
        favorite: Bool,
        availability: String,
        lastUsedMilliseconds: Int64,
        sourceAppID: String?,
        sourceDeviceID: String?,
        byteCount: Int,
        textByteCount: Int,
        recognizedPreview: String?,
        ocrMatched: Bool,
        listIDs: [String]
    ) {
        self.id = id
        self.title = title
        self.preview = preview
        self.kind = kind
        self.formats = formats
        self.favorite = favorite
        self.availability = availability
        self.lastUsedMilliseconds = lastUsedMilliseconds
        self.sourceAppID = sourceAppID
        self.sourceDeviceID = sourceDeviceID
        self.byteCount = byteCount
        self.textByteCount = textByteCount
        self.recognizedPreview = recognizedPreview
        self.ocrMatched = ocrMatched
        self.listIDs = listIDs
    }
}

public struct CLIClipListResult: Codable, Sendable, Equatable {
    public let total: Int
    public let limit: Int
    public let offset: Int
    public let page: Int
    public let hasMore: Bool
    public let category: String?
    public let entries: [CLIClipEntrySummary]

    public init(
        total: Int,
        limit: Int = 20,
        offset: Int = 0,
        category: String? = nil,
        entries: [CLIClipEntrySummary]
    ) {
        let safeLimit = max(1, limit)
        let safeOffset = max(0, offset)
        self.total = total
        self.limit = safeLimit
        self.offset = safeOffset
        self.page = (safeOffset / safeLimit) + 1
        self.hasMore = safeOffset + entries.count < total
        self.category = category
        self.entries = entries
    }
}

public struct CLIClipCategoryCount: Codable, Sendable, Equatable {
    public let id: String
    public let title: String
    public let count: Int

    public init(id: String, title: String, count: Int) {
        self.id = id
        self.title = title
        self.count = count
    }
}

public struct CLIClipListSummary: Codable, Sendable, Equatable {
    public let id: String
    public let name: String
    public let count: Int

    public init(id: String, name: String, count: Int) {
        self.id = id
        self.name = name
        self.count = count
    }
}

public struct CLIClipCategoriesResult: Codable, Sendable, Equatable {
    public let total: Int
    public let categories: [CLIClipCategoryCount]
    public let lists: [CLIClipListSummary]

    public init(total: Int, categories: [CLIClipCategoryCount], lists: [CLIClipListSummary]) {
        self.total = total
        self.categories = categories
        self.lists = lists
    }
}

public struct CLIClipDetailResult: Codable, Sendable, Equatable {
    public let id: String
    public let title: String
    public let kind: String
    public let formats: [String]
    public let favorite: Bool
    public let lastUsedMilliseconds: Int64
    public let sourceAppID: String?
    public let sourceDeviceID: String?
    public let byteCount: Int
    public let text: String?
    public let textTruncated: Bool
    public let recognizedText: String?
    public let recognizedTruncated: Bool
    public let filePaths: [String]

    public init(
        id: String,
        title: String,
        kind: String,
        formats: [String],
        favorite: Bool,
        lastUsedMilliseconds: Int64,
        sourceAppID: String?,
        sourceDeviceID: String?,
        byteCount: Int,
        text: String?,
        textTruncated: Bool,
        recognizedText: String?,
        recognizedTruncated: Bool,
        filePaths: [String]
    ) {
        self.id = id
        self.title = title
        self.kind = kind
        self.formats = formats
        self.favorite = favorite
        self.lastUsedMilliseconds = lastUsedMilliseconds
        self.sourceAppID = sourceAppID
        self.sourceDeviceID = sourceDeviceID
        self.byteCount = byteCount
        self.text = text
        self.textTruncated = textTruncated
        self.recognizedText = recognizedText
        self.recognizedTruncated = recognizedTruncated
        self.filePaths = filePaths
    }
}

public struct CLIClipActionResult: Codable, Sendable, Equatable {
    public let id: String
    public let copied: Bool
    public let outputPath: String?
    public let byteCount: Int?
    public let message: String

    public init(id: String, copied: Bool, outputPath: String? = nil, byteCount: Int? = nil, message: String) {
        self.id = id
        self.copied = copied
        self.outputPath = outputPath
        self.byteCount = byteCount
        self.message = message
    }
}

public struct CLISendResult: Codable, Sendable, Equatable {
    public let deviceID: String
    public let deviceName: String
    public let paths: [String]
    public let message: String
    /// The manifest identifier, absent in replies from older versions.
    public let transferId: String?
    /// Delivery state at the time of this reply, independent of CLI request success.
    public let status: String?

    public init(deviceID: String, deviceName: String, paths: [String], message: String,
                transferId: String? = nil, status: String? = nil) {
        self.deviceID = deviceID
        self.deviceName = deviceName
        self.paths = paths
        self.message = message
        self.transferId = transferId
        self.status = status
    }
}

/// Receipt for one offer. This intentionally omits file paths and file contents.
public struct CLITransferStatusResult: Codable, Sendable, Equatable {
    /// Identifier returned when the offer was created.
    public let transferId: String
    /// Peer associated with this manifest.
    public let deviceID: String
    /// Number of top-level items in the offer.
    public let count: Int
    /// Only "complete" represents a positive delivery receipt.
    public let status: String
    /// Human-readable description of the latest known state.
    public let message: String

    public init(transferId: String, deviceID: String, count: Int, status: String, message: String) {
        self.transferId = transferId
        self.deviceID = deviceID
        self.count = count
        self.status = status
        self.message = message
    }
}

public struct CLIShelfEntry: Codable, Sendable, Equatable {
    public let path: String
    public let name: String
    public let isDirectory: Bool
    public let isAvailable: Bool

    public init(path: String, name: String, isDirectory: Bool, isAvailable: Bool) {
        self.path = path
        self.name = name
        self.isDirectory = isDirectory
        self.isAvailable = isAvailable
    }
}

public struct CLIShelfResult: Codable, Sendable, Equatable {
    public let entries: [CLIShelfEntry]
    public let message: String?

    public init(entries: [CLIShelfEntry], message: String? = nil) {
        self.entries = entries
        self.message = message
    }
}

public struct CLIShareStatusResult: Codable, Sendable, Equatable {
    public let enabled: Bool
    public let running: Bool
    public let selectedAddress: String?
    public let addresses: [String]
    public let activeTasks: Int
    public let error: String?

    public init(
        enabled: Bool,
        running: Bool,
        selectedAddress: String?,
        addresses: [String],
        activeTasks: Int,
        error: String?
    ) {
        self.enabled = enabled
        self.running = running
        self.selectedAddress = selectedAddress
        self.addresses = addresses
        self.activeTasks = activeTasks
        self.error = error
    }
}

public struct CLIUpdatePeerStatus: Codable, Sendable, Equatable {
    public let id: String
    public let name: String
    public let online: Bool
    public let version: String?
    public let relation: String
    public let pushing: Bool
    public let message: String?

    public init(
        id: String,
        name: String,
        online: Bool,
        version: String?,
        relation: String,
        pushing: Bool,
        message: String?
    ) {
        self.id = id
        self.name = name
        self.online = online
        self.version = version
        self.relation = relation
        self.pushing = pushing
        self.message = message
    }
}

public struct CLIUpdateStatusResult: Codable, Sendable, Equatable {
    public let localVersion: String
    public let channel: String
    public let allowsPeerSharing: Bool
    public let automaticPeerUpdate: Bool
    public let olderPeerCount: Int
    public let peers: [CLIUpdatePeerStatus]

    public init(
        localVersion: String,
        channel: String,
        allowsPeerSharing: Bool,
        automaticPeerUpdate: Bool,
        olderPeerCount: Int,
        peers: [CLIUpdatePeerStatus]
    ) {
        self.localVersion = localVersion
        self.channel = channel
        self.allowsPeerSharing = allowsPeerSharing
        self.automaticPeerUpdate = automaticPeerUpdate
        self.olderPeerCount = olderPeerCount
        self.peers = peers
    }
}

public struct CLIUpdatePushResult: Codable, Sendable, Equatable {
    public let triggeredDevices: [String]
    public let message: String

    public init(triggeredDevices: [String], message: String) {
        self.triggeredDevices = triggeredDevices
        self.message = message
    }
}

public enum CLIResult: Codable, Sendable, Equatable {
    case status(CLIStatusResult)
    case doctor(CLIDoctorResult)
    case devicesList(CLIDevicesListResult)
    case clipList(CLIClipListResult)
    case clipCategories(CLIClipCategoriesResult)
    case clipDetail(CLIClipDetailResult)
    case clipAction(CLIClipActionResult)
    case send(CLISendResult)
    case transferStatus(CLITransferStatusResult)
    case shelf(CLIShelfResult)
    case share(CLIShareStatusResult)
    case updateStatus(CLIUpdateStatusResult)
    case updatePush(CLIUpdatePushResult)
}

public struct CLIResponse: Codable, Sendable, Equatable {
    public let ok: Bool
    public let result: CLIResult?
    public let error: CLIErrorPayload?

    public static func success(_ result: CLIResult) -> CLIResponse {
        CLIResponse(ok: true, result: result, error: nil)
    }

    public static func failure(_ code: CLIErrorCode, message: String) -> CLIResponse {
        CLIResponse(ok: false, result: nil, error: CLIErrorPayload(code: code, message: message))
    }
}
