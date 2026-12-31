import CryptoKit
import Darwin
import Foundation

public enum TransferReceivePhase: String, Sendable { case receiving, verified, failed }
public struct TransferMaterialization: Sendable {
    public let transferID: UUID
    public let protection: UUID
    public let roots: [URL]
}
public struct TransferReceiveStatus: Sendable {
    public let transferID: UUID
    public let source: DeviceID
    public let manifestHash: Data
    public let phase: TransferReceivePhase
    public let receivedBytes: UInt64
    public let totalBytes: UInt64
    public let receivedChunks: Int
    public let totalChunks: Int
    public let lastFailure: String?
    public let materialized: Bool
    public let savedToDownloads: Bool
    public let protectedReferences: Int
}
/// Durable, flat private staging for an explicitly admitted immutable manifest.
/// The network owner must separately authorize this peer/main/transfer. No
/// receive API publishes a source path or an unfinished local file URL.
public actor TransferReceiveStore {
    public static let maximumJobs = 8
    public static let maximumMissingPage = 256
    private let root: TransferDirectory
    private let rootURL: URL
    private let quotaBytes: UInt64
    private var jobs: [UUID: ReceiveJob] = [:]
    private var closed = false
    private var nextOrder: UInt64 = 1
    private var evictedHistory: [UUID] = []

    public init(directory: URL, quotaBytes: UInt64 = 1_073_741_824) throws {
        guard quotaBytes > 0, quotaBytes <= TransferManifest.maximumTotalBytes else { throw TransferError.tooLarge }
        let root = try TransferDirectory(localURL: directory); try root.lease()
        var jobs: [UUID: ReceiveJob] = [:]
        for name in try root.names(limit: Self.maximumJobs + 128) {
            if Self.ownedTemporary(name, suffix: ".admitting") || Self.ownedTemporary(name, suffix: ".deleting") {
                var budget = TransferManifest.maximumEntries * 3 + 256
                try root.removeTree(name, remaining: &budget); continue
            }
            guard let id = UUID(uuidString: name), name == id.uuidString, jobs.count < Self.maximumJobs else { throw TransferError.unsafeFile }
            let directory = try root.child(name)
            let manifest = try TransferManifest.decode(directory.read("manifest.json", maximum: TransferManifest.maximumEncodedBytes))
            guard manifest.transferID == id else { throw TransferError.bindingMismatch }
            jobs[id] = try Self.load(manifest: manifest, directory: directory)
        }
        self.root = root; rootURL = directory.standardizedFileURL; self.quotaBytes = quotaBytes; self.jobs = jobs
    }
    /// Admission is a local action. Reusing the UUID with another peer or
    /// another manifest can never silently adopt an existing partial transfer.
    public func admit(_ manifest: TransferManifest, source: DeviceID) throws -> TransferReceiveStatus {
        try live(); try Task.checkCancellation()
        if let existing = jobs[manifest.transferID] {
            try existing.authorize(source: source, hash: manifest.sha256)
            return existing.status
        }
        try makeRoom(for: manifest.totalBytes)
        guard jobs.count < Self.maximumJobs else { throw TransferError.receiveCacheFull }
        let used = jobs.values.reduce(UInt64(0)) { $0 + $1.storageBytes }
        guard used <= quotaBytes, manifest.totalBytes <= quotaBytes - used else { throw TransferError.receiveQuotaExceeded }
        // Existing sparse/incomplete jobs have promised capacity too. Include
        // missing payload and receipt records before admitting another job.
        let pending = jobs.values.reduce(UInt64(0)) { $0 + $1.remainingDiskBytes }
        let chunks = manifest.entries.indices.reduce(UInt64(0)) { $0 + manifest.chunkCount(fileIndex: $1) }
        let ledgerBytes = chunks * UInt64(ReceiveLedger.recordBytes)
        try root.requireAvailable(pending + manifest.totalBytes + ledgerBytes + UInt64(manifest.entries.count) * 8192 + UInt64(TransferManifest.maximumEncodedBytes))
        let staging = ".\(manifest.transferID).admitting", directory = try root.child(staging, create: true)
        var renamed = false
        do {
            try directory.write("manifest.json", data: manifest.encoded())
            try directory.write("chunks.log", data: ReceiveLedger.header(manifest: manifest, source: source))
            for (index, entry) in manifest.entries.enumerated() where entry.kind == .file {
                let handle = try directory.createFile("\(index).part")
                try handle.synchronize(); try handle.close()
            }
            try directory.synchronize()
            try root.move(staging, to: root, name: manifest.transferID.uuidString); renamed = true
            try root.synchronize()
            let job = try ReceiveJob(manifest: manifest, source: source, directory: directory, log: directory.openMutableFile("chunks.log"))
            job.order = nextOrder; nextOrder += 1
            jobs[manifest.transferID] = job
            return job.status
        } catch {
            if renamed { stopAfterUncertainCommit() }
            else {
                do { try root.removeFlatDirectory(staging, maximumFiles: TransferManifest.maximumEntries + 132) }
                catch { stopAfterUncertainCommit() }
            }
            throw error
        }
    }
    public func list() throws -> [TransferReceiveStatus] {
        try live(); return jobs.values.map(\.status).sorted { $0.transferID.uuidString < $1.transferID.uuidString }
    }
    public func manifest(_ transferID: UUID) throws -> TransferManifest {
        try live(); guard let job = jobs[transferID] else { throw TransferError.missingTransfer }; return job.manifest
    }
    public func status(_ transferID: UUID) throws -> TransferReceiveStatus {
        try live(); guard let job = jobs[transferID] else { throw TransferError.missingTransfer }; return job.status
    }
    /// Return only a bounded page, not an unbounded list of every absent block.
    public func missingChunks(transferID: UUID, source: DeviceID, manifestHash: Data, fileIndex: Int,
                              startingAt: UInt64 = 0, limit: Int = 256) throws -> [UInt64] {
        let job = try authorized(transferID, source: source, hash: manifestHash)
        guard (1...Self.maximumMissingPage).contains(limit), let file = job.progress[fileIndex], startingAt <= UInt64(file.count) else { throw TransferError.invalidChunk }
        if file.verified { return [] }
        var missing: [UInt64] = [], index = Int(startingAt)
        while index < file.count, missing.count < limit {
            if !file.contains(index) { missing.append(UInt64(index)) }; index += 1
        }
        return missing
    }
    /// Return is the durable block acknowledgement boundary: payload fsync,
    /// append-only receipt fsync, then in-memory progress. Full-file SHA-256 is
    /// checked on its last block before a verified status can be returned.
    public func appendChunk(transferID: UUID, source: DeviceID, manifestHash: Data,
                            fileIndex: Int, chunkIndex: UInt64, bytes: Data) throws -> TransferReceiveStatus {
        let job = try authorized(transferID, source: source, hash: manifestHash)
        guard !job.blocked, !job.materialized else { throw TransferError.paused }
        let expected = try job.manifest.chunkLength(fileIndex: fileIndex, chunkIndex: chunkIndex)
        guard bytes.count == expected, let progress = job.progress[fileIndex] else { throw TransferError.invalidChunk }
        let index = Int(chunkIndex), hash = Data(SHA256.hash(data: bytes))
        do {
            try Task.checkCancellation()
            if progress.contains(index) {
                try job.flushDurability()
                guard progress.hash(index) == hash,
                      try ReceiveChunkReader(job.directory, fileIndex: fileIndex).chunkHash(job.manifest, chunkIndex: chunkIndex) == hash else { throw TransferError.integrityFailure }
                return job.status // An exact durable retransmission is idempotent.
            }
            if job.bytesSinceSpaceCheck == 0 || job.bytesSinceSpaceCheck >= 1_048_576 {
                try root.requireAvailable(UInt64(bytes.count) + 8192)
                job.bytesSinceSpaceCheck = 0
            }
            let handle = try job.writerHandle(for: fileIndex)
            let targetOffset = chunkIndex * UInt64(job.manifest.chunkBytes)
            guard targetOffset + UInt64(bytes.count) <= job.manifest.entries[fileIndex].byteCount else {
                throw TransferError.integrityFailure
            }
            if job.writerOffsets[fileIndex] != targetOffset {
                try handle.seek(toOffset: targetOffset)
            }
            if !bytes.isEmpty { try handle.write(contentsOf: bytes) }
            job.writerOffsets[fileIndex] = targetOffset + UInt64(bytes.count)
            job.dirtyWriters.insert(fileIndex)
            job.bytesSinceSpaceCheck += bytes.count
            guard job.log != nil else { throw TransferError.paused }
            job.pendingLedger.append(ReceiveLedger.record(fileIndex: fileIndex, chunkIndex: chunkIndex, hash: hash))
            job.chunksSinceSync += 1
            progress.record(index, hash: hash, bytes: bytes)
            job.receivedBytes += UInt64(bytes.count)
            job.receivedChunks += 1

            let fileComplete = progress.received == progress.count
            let nowMs = DispatchTime.now().uptimeNanoseconds / 1_000_000
            let shouldSync = fileComplete
                || job.chunksSinceSync >= 256
                || (job.lastSyncMs > 0 && nowMs >= job.lastSyncMs && nowMs - job.lastSyncMs >= 250)
            if shouldSync {
                try job.flushDurability(nowMs: nowMs)
            }
            if fileComplete {
                job.closeWriter(for: fileIndex)
                if let streamingHash = progress.finalizeStreamingHash() {
                    guard streamingHash == job.manifest.entries[fileIndex].sha256 else {
                        throw TransferError.integrityFailure
                    }
                } else {
                    try Self.verifyFile(job.directory, entry: job.manifest.entries[fileIndex], index: fileIndex)
                }
                progress.verified = true
                job.verifiedFiles += 1
            }
            if job.allVerified {
                try job.flushDurability(nowMs: nowMs)
                job.closeWriters()
                job.lastFailure = nil; try? job.directory.removeFile("failure.json")
            }
            return job.status
        } catch {
            try? job.flushDurability()
            job.closeWriters()
            job.blocked = true; job.remember(error)
            throw error
        }
    }
    /// Explicit local retry/reopen revalidates every claimed durable block. It
    /// drops damaged receipts and restarts a fully present but hash-invalid file.
    public func retry(transferID: UUID, source: DeviceID, manifestHash: Data) throws -> TransferReceiveStatus {
        let old = try authorized(transferID, source: source, hash: manifestHash)
        try? old.flushDurability()
        old.closeWriters()
        old.closeLog()
        do {
            let restored = try Self.load(manifest: old.manifest, directory: old.directory)
            try restored.authorize(source: source, hash: manifestHash)
            jobs[transferID] = restored
            return restored.status
        } catch { old.blocked = true; old.remember(error); throw error }
    }
    /// Explicit materialization, after all file hashes have passed. Output is
    /// a private tree of local files, never a source machine URL. Move verified
    /// payloads into a recoverable staging tree, then publish it atomically.
    /// The returned protection is durable and must outlive pasteboard use.
    public func materialize(transferID: UUID, source: DeviceID, manifestHash: Data) throws -> TransferMaterialization {
        let job = try authorized(transferID, source: source, hash: manifestHash)
        guard job.status.phase == .verified else { throw TransferError.integrityFailure }
        guard job.protections.count < 32 else { throw TransferError.inUse }
        try Task.checkCancellation()
        if !job.materialized {
            let pending = jobs.values.reduce(UInt64(0)) { $0 + $1.remainingDiskBytes }
            try root.requireAvailable(pending + UInt64(job.manifest.entries.count) * 8192)
            let output = try job.directory.child(Self.publicationStaging, create: true)
            var renamed = false
            do {
                try job.directory.synchronize()
                for (index, entry) in job.manifest.entries.enumerated() {
                    try Task.checkCancellation()
                    let components = entry.path.split(separator: "/").map(String.init)
                    guard let leaf = components.last else { throw TransferError.invalidPath }
                    let parent = try Self.directory(in: output, components: Array(components.dropLast()))
                    if entry.kind == .directory {
                        let child = try parent.child(leaf, create: true); try child.synchronize()
                    } else {
                        let name = "\(index).part"
                        try job.directory.openFile(name).close()
                        try job.directory.moveExclusive(name, to: parent, name: leaf)
                    }
                    try parent.synchronize()
                }
                try job.directory.synchronize()
                try Self.verifyTree(manifest: job.manifest, root: output)
                try job.directory.moveExclusive(Self.publicationStaging, to: job.directory, name: "files"); renamed = true
                try job.directory.synchronize(); job.materialized = true
            } catch {
                if renamed { job.materialized = true; job.blocked = true }
                else {
                    do { try Self.rollbackPublication(manifest: job.manifest, directory: job.directory) }
                    catch { stopAfterUncertainCommit() }
                }
                job.remember(error); throw error
            }
        } else {
            try Self.verifyTree(manifest: job.manifest, root: job.directory.child("files"))
        }
        let url = rootURL.appendingPathComponent(transferID.uuidString).appendingPathComponent("files", isDirectory: true)
        let tree = try job.directory.child("files")
        guard try root.matches(rootURL), try job.directory.matches(url.deletingLastPathComponent()), try tree.matches(url) else { throw TransferError.unsafeFile }
        let token = UUID(), next = job.protections.union([token])
        try job.directory.atomicWrite("references.json", data: JSONEncoder().encode(Array(next).sorted { $0.uuidString < $1.uuidString }))
        job.protections = next
        let roots = job.manifest.entries.filter { !$0.path.contains("/") }.map { url.appendingPathComponent($0.path, isDirectory: $0.kind == .directory) }
        return TransferMaterialization(transferID: transferID, protection: token, roots: roots)
    }
    @discardableResult
    public func deliver(transferID: UUID, source: DeviceID, manifestHash: Data, to destination: TransferDeliveryTarget) throws -> [URL] {
        let job = try authorized(transferID, source: source, hash: manifestHash)
        guard job.status.phase == .verified else { throw TransferError.integrityFailure }
        let tree = job.materialized ? try job.directory.child("files") : nil
        return try TransferDelivery.write(job.manifest, to: destination) { index, components in
            if let tree, let name = components.last {
                return try Self.directory(in: tree, components: Array(components.dropLast())).openFile(name)
            }
            return try job.directory.openFile("\(index).part")
        }
    }

    public func saveToDownloads(transferID: UUID, source: DeviceID, manifestHash: Data, directory: URL) throws -> TransferReceiveStatus {
        try saveDownloadBatch(transferID: transferID, source: source, manifestHash: manifestHash, directory: directory).status
    }

    /// A retried or repeated receipt must not reselect a previous download.
    public func saveDownloadBatch(transferID: UUID, source: DeviceID, manifestHash: Data, directory: URL) throws
        -> (status: TransferReceiveStatus, newRoots: [URL]) {
        let job = try authorized(transferID, source: source, hash: manifestHash)
        guard !job.savedToDownloads else { return (job.status, []) }
        let target = try TransferDeliveryTarget(directory, for: job.manifest)
        let roots = try deliver(transferID: transferID, source: source, manifestHash: manifestHash, to: target)
        try job.directory.atomicWrite("downloads.saved", data: Data())
        job.savedToDownloads = true
        return (job.status, roots)
    }

    /// Startup-only reconciliation after reading this app's current file marker.
    /// Persistent URLs remain protected across quit; stale markers cannot pin
    /// arbitrary tokens that were never created by materialize.
    public func reconcileMaterializations(transferID: UUID?, protection: UUID?) throws -> Bool {
        try live()
        var kept = false
        for (id, job) in jobs {
            let next: Set<UUID>
            if id == transferID, let protection, job.protections.contains(protection), job.materialized {
                next = [protection]; kept = true
            } else { next = [] }
            if next != job.protections {
                try job.directory.atomicWrite("references.json", data: JSONEncoder().encode(Array(next)))
                job.protections = next
            }
        }
        return kept
    }
    public func releaseMaterialization(transferID: UUID, protection: UUID) throws {
        try live(); guard let job = jobs[transferID] else { throw TransferError.missingTransfer }
        guard job.protections.contains(protection) else { return }
        var next = job.protections; next.remove(protection)
        try job.directory.atomicWrite("references.json", data: JSONEncoder().encode(Array(next).sorted { $0.uuidString < $1.uuidString }))
        job.protections = next
    }
    private static func directory(in root: TransferDirectory, components: [String]) throws -> TransferDirectory {
        var current = root
        for component in components { current = try current.child(component) }
        return current
    }
    private static func verifyTree(manifest: TransferManifest, root: TransferDirectory) throws {
        // Exact names at every level reject local additions and case aliases.
        var children: [String: Set<String>] = ["": []]
        for entry in manifest.entries {
            let components = entry.path.split(separator: "/").map(String.init)
            children[components.dropLast().joined(separator: "/"), default: []].insert(components.last!)
            if entry.kind == .directory, children[entry.path] == nil { children[entry.path] = [] }
        }
        for (path, expected) in children {
            let directory = try directory(in: root, components: path.isEmpty ? [] : path.split(separator: "/").map(String.init))
            guard Set(try directory.names(limit: TransferManifest.maximumEntries)) == expected else { throw TransferError.integrityFailure }
        }
        for entry in manifest.entries where entry.kind == .file {
            try Task.checkCancellation()
            let components = entry.path.split(separator: "/").map(String.init)
            let parent = try directory(in: root, components: Array(components.dropLast()))
            let handle = try parent.openFile(components.last!); defer { try? handle.close() }
            let before = try TransferFileSignature(handle.fileDescriptor)
            guard before.size == entry.byteCount else { throw TransferError.integrityFailure }
            var hash = SHA256(), size: UInt64 = 0
            while let bytes = try handle.read(upToCount: 64 * 1024), !bytes.isEmpty {
                try Task.checkCancellation()
                guard UInt64(bytes.count) <= entry.byteCount - size else { throw TransferError.integrityFailure }
                hash.update(data: bytes); size += UInt64(bytes.count)
            }
            guard size == entry.byteCount, Data(hash.finalize()) == entry.sha256,
                  try TransferFileSignature(handle.fileDescriptor) == before else { throw TransferError.integrityFailure }
        }
    }
    /// Closing the owner preserves acknowledged blocks for a later authorized
    /// session. Explicit removal uses a tombstone so restart never loads half a
    /// deleted job. No pasteboard URLs have been published by this store.
    public func retainForHistory(transferID: UUID, source: DeviceID, manifestHash: Data, historyID: UUID) throws {
        let job = try authorized(transferID, source: source, hash: manifestHash)
        guard job.status.phase == .verified else { throw TransferError.integrityFailure }
        try job.directory.atomicWrite("history.json", data: JSONEncoder().encode(historyID))
        job.historyID = historyID
    }

    public func historyReferences() -> [UUID: UUID] { jobs.compactMapValues(\.historyID) }

    /// History entries whose files were evicted to admit newer transfers; the
    /// caller deletes them so history never offers files that are gone.
    public func takeEvictedHistory() -> [UUID] {
        defer { evictedHistory.removeAll() }
        return evictedHistory
    }

    /// Finished jobs are kept only as a cache for history and Downloads. Without
    /// eviction they fill every slot and block all further receives. Oldest
    /// finished, unpinned jobs go first; partial jobs only if left over from a
    /// previous launch. A partial job of this launch is never evicted.
    private func makeRoom(for bytes: UInt64) throws {
        func full() -> Bool {
            let used = jobs.values.reduce(UInt64(0)) { $0 + $1.storageBytes }
            return jobs.count >= Self.maximumJobs || used > quotaBytes || bytes > quotaBytes - used
        }
        while full() {
            let victim = jobs.values.filter { job in
                guard job.protections.isEmpty else { return false }
                return job.status.phase == .verified || (job.order == 0 && job.historyID == nil)
            }.min { ($0.status.phase == .verified ? 0 : 1, $0.order) < ($1.status.phase == .verified ? 0 : 1, $1.order) }
            guard let victim else { return }
            let historyID = victim.historyID
            victim.historyID = nil
            do { try remove(victim.manifest.transferID, allowMaterialized: true) }
            catch { victim.historyID = historyID; throw error }
            if let historyID { evictedHistory.append(historyID) }
        }
    }

    public func removeExpiredHistory(transferID: UUID, historyID: UUID) throws {
        guard let job = jobs[transferID], job.historyID == historyID, job.protections.isEmpty else { return }
        job.historyID = nil
        do { try remove(transferID, allowMaterialized: true) }
        catch { job.historyID = historyID; throw error }
    }

    public func remove(_ transferID: UUID, binding: (source: DeviceID, manifestHash: Data)? = nil, allowMaterialized: Bool = false) throws {
        try live(); guard let job = jobs[transferID] else { throw TransferError.missingTransfer }
        if let binding { try job.authorize(source: binding.source, hash: binding.manifestHash) }
        guard job.historyID == nil, job.protections.isEmpty, !job.materialized || allowMaterialized else { throw TransferError.inUse }
        let tombstone = ".\(transferID).deleting"
        job.closeWriters()
        job.closeLog()
        var renamed = false
        do {
            try root.move(transferID.uuidString, to: root, name: tombstone); renamed = true
            jobs.removeValue(forKey: transferID)
            try root.synchronize()
            var budget = TransferManifest.maximumEntries * 3 + 256
            try root.removeTree(tombstone, remaining: &budget)
            try root.synchronize()
        } catch {
            if renamed { stopAfterUncertainCommit() }
            else { job.blocked = true; job.remember(error) }
            throw error
        }
    }
    public func close() {
        guard !closed else { return }; closed = true
        for job in jobs.values {
            try? job.flushDurability()
            job.closeWriters()
            job.closeLog()
        }
        jobs.removeAll(); root.close()
    }
    private func live() throws { guard !closed else { throw TransferError.closed } }
    private func authorized(_ id: UUID, source: DeviceID, hash: Data) throws -> ReceiveJob {
        try live(); guard let job = jobs[id] else { throw TransferError.missingTransfer }
        try job.authorize(source: source, hash: hash); return job
    }
    private func stopAfterUncertainCommit() { close() }
    private static let publicationStaging = ".publishing"
    private static func rollbackPublication(manifest: TransferManifest, directory: TransferDirectory) throws {
        let output = try directory.child(publicationStaging)
        for (index, entry) in manifest.entries.enumerated() where entry.kind == .file {
            let name = "\(index).part"
            if try directory.exists(name) { continue }
            let components = entry.path.split(separator: "/").map(String.init)
            let parent = try Self.directory(in: output, components: Array(components.dropLast()))
            try parent.openFile(components.last!).close()
            try parent.moveExclusive(components.last!, to: directory, name: name)
            try directory.synchronize(); try parent.synchronize()
        }
        var budget = TransferManifest.maximumEntries + 1
        try directory.removeTree(publicationStaging, remaining: &budget)
        try directory.synchronize()
    }
    private static func ownedTemporary(_ name: String, suffix: String) -> Bool {
        name.hasPrefix(".") && name.hasSuffix(suffix) && UUID(uuidString: String(name.dropFirst().dropLast(suffix.count))) != nil
    }
    private static func load(manifest: TransferManifest, directory: TransferDirectory) throws -> ReceiveJob {
        let payloadNames = Set(manifest.entries.indices.filter { manifest.entries[$0].kind == .file }.map { "\($0).part" })
        let expected = payloadNames.union(["manifest.json","chunks.log","failure.json","files","references.json","downloads.saved","history.json", publicationStaging])
        let existing = Set(try directory.names(limit: TransferManifest.maximumEntries + 132))
        for name in existing {
            if ownedTemporary(name, suffix: ".atomic") { try directory.removeFile(name) }
            else if ownedTemporary(name, suffix: ".materializing") {
                var budget = TransferManifest.maximumEntries + 1
                try directory.removeTree(name, remaining: &budget)
            }
            else { guard expected.contains(name) else { throw TransferError.unsafeFile } }
        }
        let log = try directory.openMutableFile("chunks.log")
        do {
            let signature = try TransferFileSignature(log.fileDescriptor)
            let header = try log.read(upToCount: ReceiveLedger.headerBytes) ?? Data()
            guard header.count == ReceiveLedger.headerBytes, Data(header.prefix(8)) == ReceiveLedger.magic,
                  Data(header[8..<40]) == manifest.sha256 else { throw TransferError.bindingMismatch }
            let source = try DeviceID(spkiSHA256: Array(header[40..<72]))
            if existing.contains(publicationStaging) {
                guard !existing.contains("files") else { throw TransferError.unsafeFile }
                try rollbackPublication(manifest: manifest, directory: directory)
            }
            let job = try ReceiveJob(manifest: manifest, source: source, directory: directory, log: log)
            job.materialized = existing.contains("files")
            job.savedToDownloads = existing.contains("downloads.saved")
            if existing.contains("history.json") {
                job.historyID = try JSONDecoder().decode(UUID.self, from: directory.read("history.json", maximum: 64))
            }
            if existing.contains("references.json") {
                let references = try JSONDecoder().decode([UUID].self, from: directory.read("references.json", maximum: 4096))
                guard references.count <= 32, Set(references).count == references.count else { throw TransferError.integrityFailure }
                job.protections = Set(references)
            }
            if job.materialized {
                let legacyParts = existing.intersection(payloadNames)
                job.hasLegacyParts = !legacyParts.isEmpty
                do { try verifyTree(manifest: manifest, root: directory.child("files")) }
                catch is CancellationError { throw CancellationError() }
                catch {
                    job.blocked = true
                    job.lastFailure = String(describing: TransferError.integrityFailure)
                    return job
                }
                for name in legacyParts { try directory.removeFile(name) }
                if !legacyParts.isEmpty { try directory.synchronize(); job.hasLegacyParts = false }
                for (index, progress) in job.progress { progress.markPublished(bytes: manifest.entries[index].byteCount) }
                job.rebuildTotals()
                return job
            }
            // Missing/oversized private payloads invalidate their old receipts below.
            // Recreate or truncate only internal index names, never manifest paths.
            for (index, entry) in manifest.entries.enumerated() where entry.kind == .file {
                let name = "\(index).part"
                if try !directory.exists(name) {
                    let file = try directory.createFile(name); try file.synchronize(); try file.close()
                } else {
                    let file = try directory.openMutableFile(name)
                    do {
                        if try TransferFileSignature(file.fileDescriptor).size > entry.byteCount {
                            try file.truncate(atOffset: 0); try file.synchronize()
                        }
                        try file.close()
                    } catch { try? file.close(); throw error }
                }
            }
            try directory.synchronize()
            if let data = try? directory.read("failure.json", maximum: 4096),
               let failure = try? JSONDecoder().decode(ReceiveFailure.self, from: data) { job.lastFailure = String(failure.code.prefix(1024)) }
            let maximumRecords = job.totalChunks + 1024
            guard signature.size <= ReceiveLedger.headerBytes + maximumRecords * ReceiveLedger.recordBytes else { throw TransferError.tooLarge }
            var records = 0, repair = false
            // The transfer can interleave chunks for two files. Readers belong only to this replay.
            var readers: [Int: ReceiveChunkReader] = [:]
            while let bytes = try log.read(upToCount: ReceiveLedger.recordBytes), !bytes.isEmpty {
                try Task.checkCancellation()
                guard bytes.count == ReceiveLedger.recordBytes else { repair = true; break }
                records += 1; guard records <= maximumRecords else { throw TransferError.tooLarge }
                let record = ReceiveLedger.decode(bytes)
                guard let progress = job.progress[record.file], record.chunk < UInt64(progress.count) else { repair = true; continue }
                let index = Int(record.chunk)
                if progress.contains(index) {
                    guard progress.hash(index) == record.hash else { throw TransferError.integrityFailure }
                    repair = true; continue
                }
                do {
                    let reader: ReceiveChunkReader
                    if let cached = readers[record.file] {
                        reader = cached
                    } else {
                        if readers.count == 2, let old = readers.keys.first { readers.removeValue(forKey: old) }
                        reader = try ReceiveChunkReader(directory, fileIndex: record.file)
                        readers[record.file] = reader
                    }
                    guard try reader.chunkHash(manifest, chunkIndex: record.chunk) == record.hash else {
                        repair = true; continue
                    }
                    let size = try manifest.chunkLength(fileIndex: record.file, chunkIndex: record.chunk)
                    progress.record(index, hash: record.hash, bytes: UInt64(size))
                    if progress.received == progress.count { readers.removeValue(forKey: record.file) }
                } catch {
                    readers.removeValue(forKey: record.file)
                    if error as? TransferError == .sourceChanged { progress.reset() }
                    repair = true
                }
            }
            guard try TransferFileSignature(log.fileDescriptor) == signature else { throw TransferError.sourceChanged }
            for (index, progress) in job.progress where progress.received == progress.count {
                do { try verifyFile(directory, entry: manifest.entries[index], index: index); progress.verified = true }
                catch { progress.reset(); repair = true }
            }
            job.rebuildTotals()
            if repair {
                job.lastFailure = String(describing: TransferError.integrityFailure)
                job.closeLog(); try rewriteLedger(job)
                job.log = try directory.openMutableFile("chunks.log")
                job.remember(TransferError.integrityFailure)
            }
            return job
        } catch { try? log.close(); throw error }
    }
    private static func verifyFile(_ directory: TransferDirectory, entry: TransferEntry, index: Int) throws {
        let handle = try directory.openFile("\(index).part"); defer { try? handle.close() }
        let before = try TransferFileSignature(handle.fileDescriptor)
        guard before.size == entry.byteCount else { throw TransferError.integrityFailure }
        var hash = SHA256(), size: UInt64 = 0
        while let data = try handle.read(upToCount: 64 * 1024), !data.isEmpty {
            try Task.checkCancellation()
            guard UInt64(data.count) <= entry.byteCount - size else { throw TransferError.integrityFailure }
            hash.update(data: data); size += UInt64(data.count)
        }
        guard size == entry.byteCount, Data(hash.finalize()) == entry.sha256,
              try TransferFileSignature(handle.fileDescriptor) == before else { throw TransferError.integrityFailure }
    }
    private static func rewriteLedger(_ job: ReceiveJob) throws {
        let temporary = ".\(UUID()).atomic", log = try job.directory.createFile(temporary)
        do {
            try log.write(contentsOf: ReceiveLedger.header(manifest: job.manifest, source: job.source))
            for (index, progress) in job.progress.sorted(by: { $0.key < $1.key }) {
                for chunk in 0..<progress.count where progress.contains(chunk) {
                    try log.write(contentsOf: ReceiveLedger.record(fileIndex: index, chunkIndex: UInt64(chunk), hash: progress.hash(chunk)))
                }
            }
            try log.synchronize(); try log.close()
            try job.directory.move(temporary, to: job.directory, name: "chunks.log"); try job.directory.synchronize()
        } catch { try? log.close(); try? job.directory.removeFile(temporary); throw error }
    }
}

private final class ReceiveChunkReader {
    private let directory: TransferDirectory
    private let fileIndex: Int
    private let handle: FileHandle
    private let signature: TransferFileSignature
    private var nextOffset: UInt64 = 0

    init(_ directory: TransferDirectory, fileIndex: Int) throws {
        self.directory = directory
        self.fileIndex = fileIndex
        handle = try directory.openFile("\(fileIndex).part")
        signature = try TransferFileSignature(handle.fileDescriptor)
    }
    deinit { try? handle.close() }

    func chunkHash(_ manifest: TransferManifest, chunkIndex: UInt64) throws -> Data {
        let count = try manifest.chunkLength(fileIndex: fileIndex, chunkIndex: chunkIndex)
        let offset = chunkIndex * UInt64(manifest.chunkBytes)
        guard signature.size <= manifest.entries[fileIndex].byteCount, UInt64(signature.size) >= offset + UInt64(count) else { throw TransferError.integrityFailure }
        if nextOffset != offset { try handle.seek(toOffset: offset) }
        let bytes = try handle.read(upToCount: count) ?? Data()
        // Recheck the name as well as the descriptor in case a different file replaced the part.
        var info = stat()
        guard bytes.count == count, try TransferFileSignature(handle.fileDescriptor) == signature,
              fstatat(directory.descriptor, "\(fileIndex).part", &info, AT_SYMLINK_NOFOLLOW) == 0,
              info.st_dev == signature.device, info.st_ino == signature.inode else { throw TransferError.sourceChanged }
        nextOffset = offset + UInt64(count)
        return Data(SHA256.hash(data: bytes))
    }
}

private final class ReceiveJob {
    let manifest: TransferManifest
    let source: DeviceID
    let directory: TransferDirectory
    let progress: [Int: ReceiveFileProgress]
    let totalChunks: Int
    var receivedBytes: UInt64 = 0
    var receivedChunks = 0
    var verifiedFiles = 0
    var allVerified: Bool { verifiedFiles == progress.count }
    var log: FileHandle?
    var openWriters: [Int: FileHandle] = [:]
    var writerOffsets: [Int: UInt64] = [:]
    var dirtyWriters: Set<Int> = []
    var pendingLedger = Data()
    var chunksSinceSync = 0
    var bytesSinceSpaceCheck = 0
    var lastSyncMs: UInt64 = DispatchTime.now().uptimeNanoseconds / 1_000_000
    var blocked = false
    var materialized = false
    var savedToDownloads = false
    var historyID: UUID?
    /// Admission order in this launch; 0 for jobs loaded from a previous launch.
    var order: UInt64 = 0
    var hasLegacyParts = false
    var protections: Set<UUID> = []
    var lastFailure: String?
    init(manifest: TransferManifest, source: DeviceID, directory: TransferDirectory, log: FileHandle) throws {
        self.manifest = manifest; self.source = source; self.directory = directory; self.log = log
        var files: [Int: ReceiveFileProgress] = [:]
        var total = 0
        for (index, entry) in manifest.entries.enumerated() where entry.kind == .file {
            let chunks = Int(manifest.chunkCount(fileIndex: index))
            files[index] = ReceiveFileProgress(count: chunks)
            total += chunks
        }
        progress = files
        totalChunks = total
    }
    deinit { closeWriters(); closeLog() }
    /// Recovery can discard receipts or reset whole files. Count only the surviving progress.
    func rebuildTotals() {
        receivedBytes = 0; receivedChunks = 0; verifiedFiles = 0
        for file in progress.values {
            receivedBytes += file.bytes
            receivedChunks += file.received
            if file.verified { verifiedFiles += 1 }
        }
    }
    func writerHandle(for fileIndex: Int) throws -> FileHandle {
        if let existing = openWriters[fileIndex] { return existing }
        let handle = try directory.openMutableFile("\(fileIndex).part")
        let before = try TransferFileSignature(handle.fileDescriptor)
        guard before.size <= manifest.entries[fileIndex].byteCount else {
            try? handle.close()
            throw TransferError.integrityFailure
        }
        openWriters[fileIndex] = handle
        writerOffsets[fileIndex] = nil
        return handle
    }
    func closeWriter(for fileIndex: Int) {
        if let handle = openWriters.removeValue(forKey: fileIndex) {
            try? handle.close()
        }
        writerOffsets.removeValue(forKey: fileIndex)
        dirtyWriters.remove(fileIndex)
    }
    func closeWriters() {
        for handle in openWriters.values { try? handle.close() }
        openWriters.removeAll()
        writerOffsets.removeAll()
        dirtyWriters.removeAll()
    }
    func flushDurability(nowMs: UInt64 = DispatchTime.now().uptimeNanoseconds / 1_000_000) throws {
        guard !dirtyWriters.isEmpty || !pendingLedger.isEmpty else { return }
        for idx in dirtyWriters {
            if let handle = openWriters[idx] {
                try handle.synchronize()
            }
        }
        dirtyWriters.removeAll()
        if !pendingLedger.isEmpty {
            guard let log else { throw TransferError.paused }
            _ = try log.seekToEnd()
            try log.write(contentsOf: pendingLedger)
            try log.synchronize()
            pendingLedger.removeAll(keepingCapacity: true)
        }
        chunksSinceSync = 0
        lastSyncMs = nowMs
    }
    func authorize(source: DeviceID, hash: Data) throws {
        guard source == self.source, hash == manifest.sha256 else { throw TransferError.bindingMismatch }
    }
    var storageBytes: UInt64 { manifest.totalBytes * (hasLegacyParts ? 2 : 1) }
    var remainingDiskBytes: UInt64 {
        if materialized { return 0 }
        return manifest.totalBytes - receivedBytes + UInt64(totalChunks - receivedChunks) * UInt64(ReceiveLedger.recordBytes)
    }
    var status: TransferReceiveStatus {
        TransferReceiveStatus(transferID: manifest.transferID, source: source, manifestHash: manifest.sha256,
                              phase: blocked ? .failed : allVerified ? .verified : .receiving,
                              receivedBytes: receivedBytes, totalBytes: manifest.totalBytes,
                              receivedChunks: receivedChunks, totalChunks: totalChunks, lastFailure: lastFailure,
                              materialized: materialized, savedToDownloads: savedToDownloads, protectedReferences: protections.count)
    }
    func closeLog() { try? log?.close(); log = nil }
    func remember(_ error: any Error) {
        lastFailure = String(String(describing: error).prefix(1024))
        if let bytes = try? JSONEncoder().encode(ReceiveFailure(code: lastFailure ?? "failed")) { try? directory.atomicWrite("failure.json", data: bytes) }
    }
}
private struct ReceiveFailure: Codable { let code: String }
private final class ReceiveFileProgress {
    let count: Int
    private var bits: Data
    private var hashes: Data
    private(set) var received = 0
    private(set) var bytes: UInt64 = 0
    private var streamingHash = SHA256()
    private var nextStreamingChunk = 0
    private var streamingValid = true
    var verified = false
    init(count: Int) { self.count = count; bits = Data(repeating: 0, count: (count + 7) / 8); hashes = Data(repeating: 0, count: count * 32) }
    func contains(_ index: Int) -> Bool { bits[index / 8] & UInt8(1 << (index % 8)) != 0 }
    func hash(_ index: Int) -> Data { hashes.subdata(in: (index * 32)..<(index * 32 + 32)) }
    func record(_ index: Int, hash: Data, bytes: UInt64) {
        guard !contains(index) else { return }
        bits[index / 8] |= UInt8(1 << (index % 8)); hashes.replaceSubrange((index * 32)..<(index * 32 + 32), with: hash)
        received += 1; self.bytes += bytes
        streamingValid = false
    }
    func record(_ index: Int, hash: Data, bytes data: Data) {
        guard !contains(index) else { return }
        bits[index / 8] |= UInt8(1 << (index % 8)); hashes.replaceSubrange((index * 32)..<(index * 32 + 32), with: hash)
        received += 1; self.bytes += UInt64(data.count)
        if streamingValid && index == nextStreamingChunk {
            if !data.isEmpty { streamingHash.update(data: data) }
            nextStreamingChunk += 1
        } else {
            streamingValid = false
        }
    }
    func finalizeStreamingHash() -> Data? {
        guard streamingValid && nextStreamingChunk == count else { return nil }
        streamingValid = false
        return Data(streamingHash.finalize())
    }
    func markPublished(bytes: UInt64) { self.bytes = bytes; received = count; verified = true; streamingValid = false }
    func reset() { bits.resetBytes(in: bits.indices); hashes.resetBytes(in: hashes.indices); received = 0; bytes = 0; verified = false; streamingHash = SHA256(); nextStreamingChunk = 0; streamingValid = true }
}
private enum ReceiveLedger {
    static let magic = Data("DF2RECV1".utf8)
    static let headerBytes = 72, recordBytes = 44
    static func header(manifest: TransferManifest, source: DeviceID) -> Data { magic + manifest.sha256 + Data(source.spkiSHA256) }
    static func record(fileIndex: Int, chunkIndex: UInt64, hash: Data) -> Data {
        UInt32(fileIndex).littleEndianData + Data((0..<8).map { UInt8(truncatingIfNeeded: chunkIndex >> ($0 * 8)) }) + hash
    }
    static func decode(_ input: Data) -> (file: Int, chunk: UInt64, hash: Data) {
        let bytes = Data(input)
        let file = (0..<4).reduce(UInt32(0)) { $0 | UInt32(bytes[$1]) << ($1 * 8) }
        let chunk = (0..<8).reduce(UInt64(0)) { $0 | UInt64(bytes[4 + $1]) << ($1 * 8) }
        return (Int(file),chunk,Data(bytes[12..<44]))
    }
}
