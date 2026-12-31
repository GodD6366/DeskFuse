import CryptoKit
import DeskFuseAppSupport
import DeskFuseCore
import Foundation

/// Links a tool invocation to the specific immutable manifest offered to its peer.
@MainActor
final class AITransferStore {
    private static let ttlMs = 86_400_000
    private static let limit = 1_024
    private weak var runtime: AppRuntime?
    private let archiveURL: URL
    private var owner: Data?
    private var records: [UUID: Record] = [:]
    private var lastWrite: Task<Bool, Never>?

    /// Delivery of this offer, independent of the RPC or MCP task status.
    private enum Phase: String, Codable, Sendable {
        case pending, accepted, transferring, complete, denied, unavailable, failed, cancelled, unknown

        init(_ state: OutgoingTransferState?) {
            switch state {
            case .awaitingReceipt: self = .pending
            case .transferring: self = .transferring
            case .receipt(.accepted): self = .accepted
            case .receipt(.complete): self = .complete
            case .receipt(.denied): self = .denied
            case .receipt(.unavailable): self = .unavailable
            case .receipt(.failed): self = .failed
            case .receipt(.cancelled): self = .cancelled
            case nil: self = .unknown
            }
        }

        var active: Bool { self == .pending || self == .accepted || self == .transferring }

        var message: String {
            switch self {
            case .pending: "已提交发送请求，等待对端接收。"
            case .accepted: "对端已接受，尚未确认保存。"
            case .transferring: "正在传输，等待完成回执。"
            case .complete: "已收到对端的文件接收完成回执。"
            case .denied: "对端拒绝接收。"
            case .unavailable: "对端暂时无法接收。"
            case .failed: "对端报告文件接收失败。"
            case .cancelled: "已停止本次传输。已保存到对端的文件不会被撤回。"
            case .unknown: "未能取得最终回执，接收结果未知。请先核对对端，避免重复发送。"
            }
        }
    }

    /// Persist only correlation and delivery metadata, never paths, credentials or file contents.
    private struct Record: Codable, Sendable {
        let transferID: UUID
        let taskID: UUID?
        let deviceID: String
        let count: Int
        let created: Date
        var updated: Date
        var phase: Phase

        var delivery: CLITransferStatusResult {
            CLITransferStatusResult(transferId: transferID.uuidString, deviceID: deviceID, count: count,
                                    status: phase.rawValue, message: phase.message)
        }

        /// Both CreateTaskResult and GetTaskResult use flat task fields in 2026-07-28.
        func taskResult(creating: Bool, ttlMs: Int) throws -> MCPObject {
            guard let taskID else { throw TransferError.missingTransfer }
            var payload: MCPObject = [
                "resultType": creating ? "task" : "complete",
                "_meta": ["cc.godd.deskfuse/transferId": transferID.uuidString],
                "taskId": taskID.uuidString,
                "createdAt": created.ISO8601Format(),
                "lastUpdatedAt": updated.ISO8601Format(),
                "ttlMs": ttlMs,
                "pollIntervalMs": 1_000,
                "statusMessage": phase.message
            ]
            if phase.active {
                payload["status"] = "working"
            } else if phase == .cancelled {
                payload["status"] = "cancelled"
            } else {
                // A refusal or a missing receipt is a tool error, not an RPC failure.
                payload["status"] = "completed"
                if !creating {
                    let data = try JSONSerialization.data(withJSONObject: delivery.object, options: .sortedKeys)
                    payload["result"] = [
                        "resultType": "complete",
                        "structuredContent": delivery.object,
                        "content": [["type": "text", "text": String(decoding: data, as: UTF8.self)]],
                        "isError": phase != .complete
                    ] as MCPObject
                }
            }
            return payload
        }
    }

    private struct Archive: Codable, Sendable {
        let owner: Data
        let entries: [Record]
    }

    init(runtime: AppRuntime) {
        self.runtime = runtime
        archiveURL = runtime.directory.appendingPathComponent("ai-transfer-receipts.json")
    }

    func revokeAll() {
        owner = nil
        records.removeAll()
        persist()
    }

    func drain() async {
        _ = await lastWrite?.value
    }

    /// Load on first use, after the runtime has opened the active data directory and its key.
    private func load() throws {
        guard let runtime, !runtime.isStopping else { throw TransferError.closed }
        let credential = Data(SHA256.hash(data: Data(runtime.aiIntegration.currentAPIKey.utf8)))
        let now = Date()
        var changed = false
        if credential != owner {
            records.removeAll()
            owner = credential
            if let data = try? Data(contentsOf: archiveURL), data.count <= 1_048_576,
               let archive = try? JSONDecoder().decode(Archive.self, from: data), archive.owner == credential {
                for var entry in archive.entries.prefix(Self.limit) {
                    // A process restart loses the live connection. Never resend on restore.
                    if entry.phase.active {
                        entry.phase = .unknown
                        entry.updated = now
                        changed = true
                    }
                    records[entry.transferID] = entry
                }
            }
        }
        let cutoff = now.addingTimeInterval(-Double(Self.ttlMs) / 1_000)
        for (id, entry) in records where entry.created <= cutoff {
            records.removeValue(forKey: id)
            changed = true
        }
        if changed { persist() }
    }

    /// Serialize writes off the UI thread. A reset cannot be overtaken by an older snapshot.
    @discardableResult
    private func persist() -> Task<Bool, Never> {
        let archive = owner.map { Archive(owner: $0, entries: Array(records.values)) }
        let url = archiveURL
        let previous = lastWrite
        let operation = Task.detached(priority: .utility) {
            _ = await previous?.value
            do {
                if let archive {
                    try JSONEncoder().encode(archive).write(to: url, options: .atomic)
                    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
                } else if FileManager.default.fileExists(atPath: url.path) {
                    try FileManager.default.removeItem(at: url)
                }
                return true
            } catch {
                DFLog.warning("cli", "transfer receipt persistence failed")
                return false
            }
        }
        lastWrite = operation
        return operation
    }

    func observe(peer: String, previous: [UUID: OutgoingTransferState], current: [UUID: OutgoingTransferState]) {
        for id in previous.keys where previous[id] != current[id] {
            guard records[id]?.deviceID == peer else { continue }
            update(id, phase: Phase(current[id]))
        }
    }

    private func update(_ id: UUID, phase: Phase) {
        guard var record = records[id], record.phase.active, record.phase != phase else { return }
        record.phase = phase
        record.updated = Date()
        records[id] = record
        if !phase.active { persist() }
    }

    private func currentRecord(_ id: UUID) -> Record? {
        // The file channel can stop independently of the main connection.
        if let entry = records[id], entry.phase.active,
           runtime?.peerSession(forFingerprint: entry.deviceID)?.filesAvailable != true {
            update(id, phase: .unknown)
        }
        return records[id]
    }

    private func submit(urls: [URL], target: DevicesPeerSession, asTask: Bool,
                        admitted: @escaping @MainActor () -> Bool = { true }) async throws -> Record {
        try load()
        let credential = owner
        let canSend: @MainActor () -> Bool = {
            self.owner == credential && self.runtime?.isStopping == false && admitted()
        }
        guard canSend() else { throw TransferError.closed }
        var transferID: UUID?
        target.trackedTransfers = self
        do {
            try await target.sendFiles(urls, revealInDownloads: false, admitted: canSend) { id in
                guard canSend() else { throw TransferError.closed }
                guard self.records.count < Self.limit else { throw TransferError.announcementLimit }
                let now = Date()
                transferID = id
                self.records[id] = Record(transferID: id, taskID: asTask ? UUID() : nil,
                                          deviceID: target.id.fingerprint, count: urls.count,
                                          created: now, updated: now, phase: .pending)
                // Do not send a task-backed offer unless its handle is already durable.
                let saved = await self.persist().value
                guard canSend() else { throw TransferError.closed }
                guard saved else { throw CocoaError(.fileWriteUnknown) }
            }
        } catch {
            if let transferID {
                records.removeValue(forKey: transferID)
                persist()
            }
            throw error
        }
        guard let transferID, let record = records[transferID], owner == credential else { throw TransferError.closed }
        return record
    }

    func send(urls: [URL], target: DevicesPeerSession, asTask: Bool,
              admitted: @escaping @MainActor () -> Bool = { true }) async throws -> MCPObject {
        let record = try await submit(urls: urls, target: target, asTask: asTask, admitted: admitted)
        if asTask { return try record.taskResult(creating: true, ttlMs: Self.ttlMs) }
        return record.delivery.object
    }

    func sendCLI(urls: [URL], target: DevicesPeerSession) async throws -> CLISendResult {
        let record = try await submit(urls: urls, target: target, asTask: false)
        let id = record.transferID.uuidString
        return CLISendResult(deviceID: record.deviceID, deviceName: target.peer.name, paths: urls.map(\.path),
                             message: "\(target.peer.name) · \(record.count) 项 · \(record.phase.message) 传输编号 \(id)",
                             transferId: id, status: record.phase.rawValue)
    }

    func status(id: String) -> CLITransferStatusResult? {
        guard let transferID = UUID(uuidString: id) else { return nil }
        do { try load() } catch { return nil }
        return currentRecord(transferID)?.delivery
    }

    func task(method: String, params: MCPObject) async -> MCPAppReply {
        do {
            try load()
            guard let id = params["taskId"] as? String,
                  let transferID = records.values.first(where: { $0.taskID?.uuidString == id })?.transferID,
                  let record = currentRecord(transferID) else {
                return .invalid("找不到该任务，或任务已过期。")
            }
            switch method {
            case "tasks/get":
                return .json(try record.taskResult(creating: false, ttlMs: Self.ttlMs))
            case "tasks/update":
                // All confirmations precede the send. Ignore keys that are not outstanding.
                guard params["inputResponses"] is MCPObject else {
                    return .invalid("需要 inputResponses 对象。")
                }
                return .json(["resultType": "complete"])
            case "tasks/cancel":
                if record.phase.active {
                    if let session = runtime?.peerSession(forFingerprint: record.deviceID) {
                        do { try await session.cancelTrackedTransfer(record.transferID) }
                        catch { update(record.transferID, phase: .unknown) }
                    } else {
                        update(record.transferID, phase: .unknown)
                    }
                }
                // Acknowledges intent only. Poll tasks/get for the actual outcome.
                return .json(["resultType": "complete"])
            default:
                return .error(code: -32601, message: "未知任务方法。", data: nil)
            }
        } catch {
            return .error(code: -32603, message: "未能读取传输任务。", data: nil)
        }
    }
}

extension CLITransferStatusResult {
    var object: MCPObject {
        ["transferId": transferId, "deviceID": deviceID, "count": count, "status": status, "message": message]
    }
}
