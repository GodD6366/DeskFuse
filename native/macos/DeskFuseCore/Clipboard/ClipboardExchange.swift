import Foundation

public struct IncomingClipboardItem: Equatable, Sendable {
    public let offerID: UUID
    public let historyID: UUID
    public let title: String
    public let locallyAvailable: Bool
    public let requiresBulk: Bool
    public let expired: Bool
    public let byteCount: Int
}
public enum ClipboardExchangeEffect: Sendable {
    case send(ClipboardWireMessage)
    case sendBulk(ClipboardBulkMessage)
    case received(historyID: UUID, offerID: UUID, locallyAvailable: Bool)
    case receipt(offerID: UUID, status: ClipboardWireStatus)
    case failed(offerID: UUID, status: ClipboardWireStatus)
}

/// Per-main-peer business owner. Typed Control binding/capability checks happen
/// BEFORE this actor. Local permission, source identity and per-announced-object
/// access checks remain independent; known peer identity is not arbitrary Blob
/// access. Provider callbacks never enter this actor or wait for a pull.
public actor ClipboardExchange {
    public static let maximumOffers = 32
    public static let maximumServing = 4
    public static let maximumRequestIDs = 1024
    private static let supportedTypes: Set<String> = ["public.utf8-plain-text", "public.png", "public.tiff", "public.rtf", "public.html"]
    private struct Incoming {
        let offer: ClipboardOffer
        let historyID: UUID
        let deadline: UInt64
        var available: Bool
    }
    private struct Outgoing { let offer: ClipboardOffer; let deadline: UInt64 }
    private struct Serving {
        let offerID: UUID
        let blobID: UUID
        let bytes: Data
        var nextOffset: Int
        var lastActivity: UInt64
    }
    private struct Download {
        let offerID: UUID
        var cache: [String: Data]
        var representation: ClipboardRepresentation
        var requestID: UUID
        var bytes = Data()
        var lastActivity: UInt64
    }
    private struct BulkServing {
        let offerID: UUID
        let blobID: UUID
        let read: HistoryBlobRead
        var nextOffset: Int
        var lastActivity: UInt64
    }
    private struct BulkDownload {
        let offerID: UUID
        var remaining: [ClipboardRepresentation]
        var requestID: UUID
        var token: UUID?
        var offset = 0
        var lastActivity: UInt64
    }
    private var bulkServing: [UUID: BulkServing] = [:]
    private var bulkDownload: BulkDownload?
    private var pendingBulkCancellations: [UUID] = []
    private let local: DeviceID
    private let peer: DeviceID
    private let history: ClipboardHistoryStore
    private let now: @Sendable () -> UInt64
    private var receiveAllowed: Bool
    private var closed = false
    private var operationInProgress = false
    private var lastInstant: UInt64 = 0
    private var incoming: [UUID: Incoming] = [:]
    private var incomingOrder: [UUID] = []
    private var outgoing: [UUID: Outgoing] = [:]
    private var outgoingOrder: [UUID] = []
    private var serving: [UUID: Serving] = [:]
    private var usedRequests: Set<UUID> = []
    private var abandonedRequests: Set<UUID> = []
    private var download: Download?

    public init(local: DeviceID, peer: DeviceID, history: ClipboardHistoryStore, receiveAllowed: Bool = false,
                now: @escaping @Sendable () -> UInt64 = { NativePairingClock.milliseconds }) {
        self.local = local; self.peer = peer; self.history = history; self.receiveAllowed = receiveAllowed; self.now = now
    }
    /// Returns whether the FIFO must flush a cancellation to the current Bulk socket.
    @discardableResult
    public func setReceiveAllowed(_ allowed: Bool) async throws -> Bool {
        try live()
        receiveAllowed = allowed
        if !allowed, let download {
            guard abandonedRequests.count < Self.maximumRequestIDs else { throw ClipboardWireError.invalidRequest }
            abandonedRequests.insert(download.requestID)
            self.download = nil
        }
        if !allowed {
            if let job = bulkDownload { pendingBulkCancellations.append(job.requestID) }
            try await abandonBulkDownload()
        }
        return !pendingBulkCancellations.isEmpty
    }
    public func items() -> [IncomingClipboardItem] {
        incomingOrder.reversed().compactMap { id in
            guard let entry = incoming[id] else { return nil }
            let text = entry.offer.representations.first { $0.type == "public.utf8-plain-text" }?.inlineBytes.flatMap { String(data: $0, encoding: .utf8) }
            let title = text.map { String($0.prefix(120)) } ?? (entry.offer.representations.contains { $0.type == "public.png" || $0.type == "public.tiff" } ? "图片" : "剪贴板内容")
            return IncomingClipboardItem(offerID: id, historyID: entry.historyID, title: title, locallyAvailable: entry.available,
                                         requiresBulk: totalBytes(entry.offer) > ClipboardWireMessage.maximumMainBlobBytes,
                                         expired: !entry.available && instant() >= entry.deadline, byteCount: totalBytes(entry.offer))
        }
    }
    public func share(_ historyID: UUID) async throws -> [ClipboardExchangeEffect] {
        try beginOperation(); defer { operationInProgress = false }; prune()
        let offer = try await history.makeLocalShare(historyID, source: local)
        try live()
        var effects: [ClipboardExchangeEffect] = []
        if outgoing.count >= Self.maximumOffers {
            guard let oldest = outgoingOrder.first(where: { id in !serving.values.contains { $0.offerID == id } && !bulkServing.values.contains { $0.offerID == id } }) else { throw ClipboardWireError.tooLarge }
            outgoing.removeValue(forKey: oldest); outgoingOrder.removeAll { $0 == oldest }
            effects.append(.send(.withdraw(offerID: oldest)))
        }
        outgoingOrder.append(offer.entryID)
        outgoing[offer.entryID] = Outgoing(offer: offer, deadline: deadline(after: offer.retentionMilliseconds))
        return effects + [.send(.offer(offer))]
    }
    public func prepareIncoming(_ offerID: UUID) throws -> [ClipboardExchangeEffect] {
        try live()
        guard !operationInProgress else { throw ClipboardWireError.invalidRequest }
        guard receiveAllowed else { throw ClipboardWireError.notAllowed }
        guard let entry = incoming[offerID] else { throw ClipboardWireError.missingOffer }
        if entry.available { return [.received(historyID: entry.historyID, offerID: offerID, locallyAvailable: true)] }
        guard instant() < entry.deadline else { throw ClipboardWireError.expired }
        guard totalBytes(entry.offer) <= ClipboardWireMessage.maximumMainBlobBytes else { throw ClipboardWireError.requiresBulk }
        guard bulkDownload == nil else { throw ClipboardWireError.invalidRequest }
        if let download {
            guard download.offerID == offerID else { throw ClipboardWireError.invalidRequest }
            return [] // Merge a second click for the same in-flight Offer.
        }
        let prepared = try PreparedClipboard(offer: entry.offer)
        guard let missing = entry.offer.representations.first(where: { prepared.cachedBytes[$0.type] == nil }) else { throw ClipboardWireError.invalidRequest }
        let request = UUID()
        download = Download(offerID: offerID, cache: prepared.cachedBytes, representation: missing, requestID: request, lastActivity: instant())
        return [.send(.pull(offerID: offerID, blobID: missing.blobID, requestID: request, offset: 0))]
    }
    public func cancelIncomingDownload(offerID: UUID? = nil) async throws -> [ClipboardExchangeEffect] {
        try beginOperation(); defer { operationInProgress = false }
        if let job = download, offerID == nil || job.offerID == offerID {
            guard abandonedRequests.count < Self.maximumRequestIDs else { throw ClipboardWireError.tooLarge }
            abandonedRequests.insert(job.requestID); download = nil
        }
        if let job = bulkDownload, offerID == nil || job.offerID == offerID {
            try await abandonBulkDownload()
            return [.sendBulk(.cancel(requestID: job.requestID))]
        }
        return []
    }
    public func receive(_ message: ClipboardWireMessage) async throws -> [ClipboardExchangeEffect] {
        try beginOperation(); defer { operationInProgress = false }; prune()
        switch message {
        case let .offer(offer): return try await accept(offer)
        case let .withdraw(offerID):
            // A withdrawal can retire only this peer's previously admitted
            // reference; it cannot remove local history or another peer's data.
            if download?.offerID == offerID, let job = download {
                guard abandonedRequests.count < Self.maximumRequestIDs else { throw ClipboardWireError.tooLarge }
                abandonedRequests.insert(job.requestID); download = nil
            }
            if bulkDownload?.offerID == offerID { try await abandonBulkDownload() }
            incoming.removeValue(forKey: offerID); incomingOrder.removeAll { $0 == offerID }
            return []
        case let .receipt(offerID, status):
            // Old receipts after rolling-window retirement have no authority.
            guard outgoing[offerID] != nil else { return [] }
            return [.receipt(offerID: offerID, status: status)]
        case let .pull(offerID, blobID, requestID, offset): return try await serve(offerID: offerID, blobID: blobID, requestID: requestID, offset: Int(offset))
        case let .chunk(requestID, offset, bytes, final): return try await acceptChunk(requestID: requestID, offset: Int(offset), bytes: bytes, final: final)
        case let .unavailable(requestID, status):
            if abandonedRequests.contains(requestID) { return [] }
            guard let download, download.requestID == requestID, status != .accepted else { throw ClipboardWireError.invalidRequest }
            self.download = nil
            return [.failed(offerID: download.offerID, status: status)]
        }
    }
    public func tick() async throws -> [ClipboardExchangeEffect] {
        try live(); prune()
        guard !operationInProgress else { return [] }
        operationInProgress = true; defer { operationInProgress = false }
        var effects: [ClipboardExchangeEffect] = pendingBulkCancellations.map { .sendBulk(.cancel(requestID: $0)) }
        pendingBulkCancellations.removeAll()
        let timedOut = bulkServing.filter { instant() - $0.value.lastActivity >= 5_000 }
        for (id, _) in timedOut {
            if let job = bulkServing.removeValue(forKey: id) {
                try? await history.endRead(job.read.token)
                effects.append(.sendBulk(.unavailable(requestID: id, status: .unavailable)))
            }
        }
        if let job = bulkDownload, instant() - job.lastActivity >= 5_000 {
            try await abandonBulkDownload()
            effects.append(.sendBulk(.cancel(requestID: job.requestID)))
            effects.append(.failed(offerID: job.offerID, status: .unavailable))
        }
        if let download, instant() - download.lastActivity >= 5_000 {
            guard abandonedRequests.count < Self.maximumRequestIDs else { throw ClipboardWireError.invalidRequest }
            abandonedRequests.insert(download.requestID)
            self.download = nil
            effects.append(.failed(offerID: download.offerID, status: .unavailable))
        }
        return effects
    }
    public func close() async {
        closed = true; receiveAllowed = false; download = nil
        incoming.removeAll(); incomingOrder.removeAll(); outgoing.removeAll(); outgoingOrder.removeAll(); serving.removeAll(); usedRequests.removeAll()
        await clearBulk()
        pendingBulkCancellations.removeAll(); abandonedRequests.removeAll()
    }
    private func accept(_ offer: ClipboardOffer) async throws -> [ClipboardExchangeEffect] {
        guard offer.source == peer, peer != local else { throw ClipboardWireError.sourceMismatch }
        guard offer.representations.allSatisfy({ Self.supportedTypes.contains($0.type) }) else { throw ClipboardError.unsupportedFormat }
        guard receiveAllowed else { return [.send(.receipt(offerID: offer.entryID, status: .permissionDenied))] }
        // A supported wire reference may exceed this client's publication
        // capacity. Reject the object without invalidating the main session.
        guard totalBytes(offer) <= MaterializedClipboard.maximumBytes else {
            return [.send(.receipt(offerID: offer.entryID, status: .unavailable))]
        }
        if let existing = incoming[offer.entryID] {
            guard existing.offer == offer else { throw ClipboardWireError.immutableConflict }
            return [.send(.receipt(offerID: offer.entryID, status: .accepted))]
        }
        if incoming.count >= Self.maximumOffers {
            guard let oldest = incomingOrder.first(where: { $0 != download?.offerID && $0 != bulkDownload?.offerID }) else { return [.send(.receipt(offerID: offer.entryID, status: .unavailable))] }
            incoming.removeValue(forKey: oldest); incomingOrder.removeAll { $0 == oldest }
        }
        let prepared = try PreparedClipboard(offer: offer)
        // Acceptance is admitted before this store transaction. Revocation stops
        // new work/receipts; it cannot retract bytes already accepted into a DB
        // transaction, AppKit or another application's pasteboard cache.
        let expires = deadline(after: offer.retentionMilliseconds)
        let historyID = try await history.store(prepared)
        try live()
        var available = prepared.cachedBytes.count == offer.representations.count
        if !available, totalBytes(offer) <= PreparedClipboard.maximumCacheBytes {
            do {
                let existing = try await history.prepare(historyID)
                _ = try PreparedClipboard(offer: offer, downloaded: existing.cachedBytes)
                available = true
            } catch HistoryError.referenceOnly { }
              catch HistoryError.missingBlob { }
        }
        try live()
        guard receiveAllowed else { return [.send(.receipt(offerID: offer.entryID, status: .permissionDenied))] }
        incoming[offer.entryID] = Incoming(offer: offer, historyID: historyID, deadline: expires, available: available)
        incomingOrder.append(offer.entryID)
        return [.send(.receipt(offerID: offer.entryID, status: .accepted)), .received(historyID: historyID, offerID: offer.entryID, locallyAvailable: available)]
    }
    private func serve(offerID: UUID, blobID: UUID, requestID: UUID, offset: Int) async throws -> [ClipboardExchangeEffect] {
        guard let announcement = outgoing[offerID] else { return [.send(.unavailable(requestID: requestID, status: .unavailable))] }
        guard instant() < announcement.deadline else { return [.send(.unavailable(requestID: requestID, status: .expired))] }
        guard let representation = announcement.offer.representations.first(where: { $0.blobID == blobID }) else { throw ClipboardWireError.invalidRequest }
        guard totalBytes(announcement.offer) <= ClipboardWireMessage.maximumMainBlobBytes else { return [.send(.unavailable(requestID: requestID, status: .requiresBulk))] }
        var request: Serving
        if let active = serving[requestID] {
            guard active.offerID == offerID, active.blobID == blobID, active.nextOffset == offset else { throw ClipboardWireError.invalidRequest }
            request = active
        } else {
            guard offset == 0, !usedRequests.contains(requestID), usedRequests.count < Self.maximumRequestIDs,
                  serving.count + bulkServing.count < Self.maximumServing else { throw ClipboardWireError.invalidRequest }
            usedRequests.insert(requestID)
            let token: UUID
            do { token = try await history.beginOfferRead(offerID) }
            catch { return [.send(.unavailable(requestID: requestID, status: .unavailable))] }
            let bytes: Data
            do {
                try live()
                bytes = try await history.read(token, type: representation.type)
                try await history.endRead(token)
            } catch {
                try? await history.endRead(token)
                if closed { throw ClipboardWireError.notAllowed }
                return [.send(.unavailable(requestID: requestID, status: .unavailable))]
            }
            try live()
            guard instant() < announcement.deadline else { return [.send(.unavailable(requestID: requestID, status: .expired))] }
            guard bytes.count == representation.byteCount, bytes.count <= ClipboardWireMessage.maximumMainBlobBytes,
                  serving.count + bulkServing.count < Self.maximumServing else { throw ClipboardWireError.invalidRequest }
            request = Serving(offerID: offerID, blobID: blobID, bytes: bytes, nextOffset: 0, lastActivity: instant())
        }
        guard offset <= request.bytes.count else { throw ClipboardWireError.invalidRequest }
        let end = min(offset + ClipboardWireMessage.maximumChunkBytes, request.bytes.count)
        let chunk = request.bytes.subdata(in: offset..<end)
        let final = end == request.bytes.count
        request.nextOffset = end; request.lastActivity = instant()
        if final { serving.removeValue(forKey: requestID) } else { serving[requestID] = request }
        return [.send(.chunk(requestID: requestID, offset: UInt32(offset), bytes: chunk, final: final))]
    }
    private func acceptChunk(requestID: UUID, offset: Int, bytes: Data, final: Bool) async throws -> [ClipboardExchangeEffect] {
        if abandonedRequests.contains(requestID) { return [] }
        guard receiveAllowed, var job = download, job.requestID == requestID, let entry = incoming[job.offerID],
              instant() < entry.deadline, offset == job.bytes.count, bytes.count <= ClipboardWireMessage.maximumChunkBytes,
              offset + bytes.count <= job.representation.byteCount, final || !bytes.isEmpty else { throw ClipboardWireError.invalidRequest }
        job.bytes.append(bytes); job.lastActivity = instant()
        guard final == (job.bytes.count == job.representation.byteCount) else { throw ClipboardError.lengthMismatch }
        if !final {
            download = job
            return [.send(.pull(offerID: job.offerID, blobID: job.representation.blobID, requestID: job.requestID, offset: UInt32(job.bytes.count)))]
        }
        job.cache[job.representation.type] = job.bytes
        // Verify the complete representation before asking for another one or
        // committing any newly downloaded bytes; no partial provider publication.
        let prepared = try PreparedClipboard(offer: entry.offer, downloaded: job.cache)
        if let missing = entry.offer.representations.first(where: { prepared.cachedBytes[$0.type] == nil }) {
            job.cache = prepared.cachedBytes; job.representation = missing; job.requestID = UUID(); job.bytes = Data()
            download = job
            return [.send(.pull(offerID: job.offerID, blobID: missing.blobID, requestID: job.requestID, offset: 0))]
        }
        let historyID = try await history.store(prepared)
        try live()
        guard receiveAllowed, download?.requestID == job.requestID else { return [] }
        download = nil
        if var updated = incoming[job.offerID] { updated.available = true; incoming[job.offerID] = updated }
        return [.received(historyID: historyID, offerID: job.offerID, locallyAvailable: true)]
    }
    /// Explicit disk-backed download. The application chooses this path only
    /// after its Bulk socket is main-confirmed; no provider callback waits here.
    public func prepareIncomingBulk(_ offerID: UUID) async throws -> [ClipboardExchangeEffect] {
        try beginOperation(); defer { operationInProgress = false }
        guard receiveAllowed else { throw ClipboardWireError.notAllowed }
        guard let entry = incoming[offerID] else { throw ClipboardWireError.missingOffer }
        guard totalBytes(entry.offer) <= MaterializedClipboard.maximumBytes else { throw ClipboardWireError.tooLarge }
        if entry.available { return [.received(historyID: entry.historyID, offerID: offerID, locallyAvailable: true)] }
        guard instant() < entry.deadline else { throw ClipboardWireError.expired }
        guard download == nil else { throw ClipboardWireError.invalidRequest }
        if let job = bulkDownload {
            guard job.offerID == offerID else { throw ClipboardWireError.invalidRequest }
            return []
        }
        guard abandonedRequests.count < Self.maximumRequestIDs else { throw ClipboardWireError.tooLarge }
        let missing = entry.offer.representations.filter { $0.inlineBytes == nil }
        guard !missing.isEmpty else { throw ClipboardWireError.invalidRequest }
        let requestID = UUID()
        bulkDownload = BulkDownload(offerID: offerID, remaining: missing, requestID: requestID, lastActivity: instant())
        do { return try await beginBulkRepresentation() }
        catch { try? await abandonBulkDownload(); throw error }
    }
    public func receiveBulk(_ message: ClipboardBulkMessage) async throws -> [ClipboardExchangeEffect] {
        try beginOperation(); defer { operationInProgress = false }
        do {
            _ = try message.encoded()
            switch message {
            case let .pull(offerID, blobID, requestID, offset):
                return try await serveBulk(offerID: offerID, blobID: blobID, requestID: requestID, offset: Int(offset))
            case let .chunk(requestID, offset, bytes, final):
                return try await acceptBulkChunk(requestID: requestID, offset: Int(offset), bytes: bytes, final: final)
            case let .committed(requestID):
                guard usedRequests.contains(requestID) else { throw ClipboardWireError.invalidRequest }
                guard let job = bulkServing[requestID] else { return [] } // Late acknowledgement after timeout/cancel.
                guard job.nextOffset == job.read.byteCount else { throw ClipboardWireError.invalidRequest }
                bulkServing.removeValue(forKey: requestID)
                try await history.endRead(job.read.token)
                return []
            case let .cancel(requestID):
                // A request ID never authorizes a new read. Repeated cancellation
                // is harmless and cannot cancel an unrelated receiver job.
                if let job = bulkServing.removeValue(forKey: requestID) { try await history.endRead(job.read.token) }
                return []
            case let .unavailable(requestID, status):
                if abandonedRequests.contains(requestID) { return [] }
                guard let job = bulkDownload, job.requestID == requestID, status != .accepted else { throw ClipboardWireError.invalidRequest }
                try await abandonBulkDownload()
                return [.failed(offerID: job.offerID, status: status)]
            }
        } catch { await clearBulk(); throw error }
    }
    /// Socket failure cancels only its object jobs; the main session and input
    /// remain independent. Call from the same FIFO as receiveBulk.
    public func bulkClosed() async throws -> [ClipboardExchangeEffect] {
        try beginOperation(); defer { operationInProgress = false }
        let offerID = bulkDownload?.offerID
        await clearBulk()
        return offerID.map { [.failed(offerID: $0, status: .unavailable)] } ?? []
    }
    private func beginBulkRepresentation() async throws -> [ClipboardExchangeEffect] {
        guard var job = bulkDownload, let representation = job.remaining.first, receiveAllowed else { throw ClipboardWireError.notAllowed }
        guard abandonedRequests.count < Self.maximumRequestIDs else { throw ClipboardWireError.tooLarge }
        let token = try await history.beginBlobWrite(offerID: job.offerID, type: representation.type)
        guard !closed, receiveAllowed, bulkDownload?.requestID == job.requestID else {
            try? await history.cancelBlobWrite(token); throw ClipboardWireError.notAllowed
        }
        job.token = token; job.lastActivity = instant(); bulkDownload = job
        return [.sendBulk(.pull(offerID: job.offerID, blobID: representation.blobID, requestID: job.requestID, offset: 0))]
    }
    private func serveBulk(offerID: UUID, blobID: UUID, requestID: UUID, offset: Int) async throws -> [ClipboardExchangeEffect] {
        guard let announcement = outgoing[offerID] else { return [.sendBulk(.unavailable(requestID: requestID, status: .unavailable))] }
        guard let representation = announcement.offer.representations.first(where: { $0.blobID == blobID }) else { throw ClipboardWireError.invalidRequest }
        var job: BulkServing
        if let active = bulkServing[requestID] {
            guard active.offerID == offerID, active.blobID == blobID, active.nextOffset == offset,
                  active.nextOffset < active.read.byteCount else { throw ClipboardWireError.invalidRequest }
            job = active
        } else {
            guard offset == 0, !usedRequests.contains(requestID), usedRequests.count < Self.maximumRequestIDs,
                  bulkServing.count + serving.count < Self.maximumServing else { throw ClipboardWireError.invalidRequest }
            usedRequests.insert(requestID)
            guard instant() < announcement.deadline else { return [.sendBulk(.unavailable(requestID: requestID, status: .expired))] }
            let read: HistoryBlobRead
            do { read = try await history.beginBlobRead(offerID: offerID, type: representation.type) }
            catch { try live(); return [.sendBulk(.unavailable(requestID: requestID, status: .unavailable))] }
            guard !closed, instant() < announcement.deadline, read.byteCount == representation.byteCount, read.sha256 == representation.sha256 else {
                try? await history.endRead(read.token)
                try live(); return [.sendBulk(.unavailable(requestID: requestID, status: .expired))]
            }
            job = BulkServing(offerID: offerID, blobID: blobID, read: read, nextOffset: 0, lastActivity: instant())
            bulkServing[requestID] = job
        }
        let bytes: Data
        do { bytes = try await history.readBlobChunk(job.read.token, offset: offset, maximum: ClipboardBulkMessage.maximumChunkBytes) }
        catch {
            bulkServing.removeValue(forKey: requestID); try? await history.endRead(job.read.token)
            try live(); return [.sendBulk(.unavailable(requestID: requestID, status: .unavailable))]
        }
        try live()
        guard bulkServing[requestID] != nil else { throw ClipboardWireError.invalidRequest }
        job.nextOffset += bytes.count; job.lastActivity = instant(); bulkServing[requestID] = job
        return [.sendBulk(.chunk(requestID: requestID, offset: UInt64(offset), bytes: bytes, final: job.nextOffset == job.read.byteCount))]
    }
    private func acceptBulkChunk(requestID: UUID, offset: Int, bytes: Data, final: Bool) async throws -> [ClipboardExchangeEffect] {
        if abandonedRequests.contains(requestID) { return [] }
        guard receiveAllowed, var job = bulkDownload, job.requestID == requestID, let token = job.token,
              let entry = incoming[job.offerID], instant() < entry.deadline, let representation = job.remaining.first,
              offset == job.offset, bytes.count <= representation.byteCount - offset,
              final == (offset + bytes.count == representation.byteCount) else { throw ClipboardWireError.invalidRequest }
        if !bytes.isEmpty { try await history.appendBlobWrite(token, offset: offset, bytes: bytes) }
        try live()
        guard receiveAllowed, bulkDownload?.requestID == requestID else { return [] }
        job.offset += bytes.count; job.lastActivity = instant(); bulkDownload = job
        if !final {
            return [.sendBulk(.pull(offerID: job.offerID, blobID: representation.blobID, requestID: requestID, offset: UInt64(job.offset)))]
        }
        // This is the durable boundary, including length/hash, fsync/rename and
        // the history transaction. Socket send completion never substitutes it.
        try await history.finishBlobWrite(token)
        try live()
        guard receiveAllowed, bulkDownload?.requestID == requestID else { return [] }
        guard abandonedRequests.count < Self.maximumRequestIDs else { throw ClipboardWireError.invalidRequest }
        abandonedRequests.insert(requestID) // Ignore late chunks/status after durable completion.
        job.remaining.removeFirst(); job.token = nil
        var effects: [ClipboardExchangeEffect] = [.sendBulk(.committed(requestID: requestID))]
        if !job.remaining.isEmpty {
            job.requestID = UUID(); job.offset = 0; bulkDownload = job
            effects += try await beginBulkRepresentation()
        } else {
            bulkDownload = nil
            if var updated = incoming[job.offerID] { updated.available = true; incoming[job.offerID] = updated }
            effects.append(.received(historyID: entry.historyID, offerID: job.offerID, locallyAvailable: true))
        }
        return effects
    }
    private func abandonBulkDownload() async throws {
        guard let job = bulkDownload else { return }
        bulkDownload = nil
        if let token = job.token { try await history.cancelBlobWrite(token) }
        guard abandonedRequests.count < Self.maximumRequestIDs else { throw ClipboardWireError.invalidRequest }
        abandonedRequests.insert(job.requestID)
    }
    private func clearBulk() async {
        let readers = bulkServing.values.map { $0.read.token }; bulkServing.removeAll()
        try? await abandonBulkDownload()
        for token in readers { try? await history.endRead(token) }
    }
    // The FIFO bridge serializes business operations. Reject other concurrent
    // callers explicitly instead of relying on actor scheduling across disk awaits.
    private func beginOperation() throws {
        try live()
        guard !operationInProgress else { throw ClipboardWireError.invalidRequest }
        operationInProgress = true
    }
    private func instant() -> UInt64 {
        lastInstant = max(lastInstant, now())
        return lastInstant
    }
    private func deadline(after duration: UInt64) -> UInt64 {
        let (value, overflow) = instant().addingReportingOverflow(duration)
        return overflow ? UInt64.max : value
    }
    private func live() throws { guard !closed else { throw ClipboardWireError.notAllowed } }
    private func totalBytes(_ offer: ClipboardOffer) -> Int { offer.representations.reduce(0) { $0 + $1.byteCount } }
    private func prune() {
        let instant = instant()
        serving = serving.filter { instant - $0.value.lastActivity < 10_000 && (outgoing[$0.value.offerID]?.deadline ?? 0) > instant }
        // Keep announced IDs until owner close for receipt/replay validation;
        // expired metadata does not grant a new retention window or Blob access.
    }
}
