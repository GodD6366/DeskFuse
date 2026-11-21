import Foundation

public struct IncomingClipboardItem: Equatable, Sendable {
    public let offerID: UUID
    public let historyID: UUID
    public let title: String
    public let locallyAvailable: Bool
    public let requiresBulk: Bool
    public let expired: Bool
}
public enum ClipboardExchangeEffect: Sendable {
    case send(ClipboardWireMessage)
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
    private var serving: [UUID: Serving] = [:]
    private var usedRequests: Set<UUID> = []
    private var abandonedRequests: Set<UUID> = []
    private var download: Download?

    public init(local: DeviceID, peer: DeviceID, history: ClipboardHistoryStore, receiveAllowed: Bool = false,
                now: @escaping @Sendable () -> UInt64 = { NativePairingClock.milliseconds }) {
        self.local = local; self.peer = peer; self.history = history; self.receiveAllowed = receiveAllowed; self.now = now
    }
    public func setReceiveAllowed(_ allowed: Bool) throws {
        try live()
        receiveAllowed = allowed
        if !allowed, let download {
            guard abandonedRequests.count < Self.maximumRequestIDs else { throw ClipboardWireError.invalidRequest }
            abandonedRequests.insert(download.requestID)
            self.download = nil
        }
    }
    public func items() -> [IncomingClipboardItem] {
        incomingOrder.reversed().compactMap { id in
            guard let entry = incoming[id] else { return nil }
            let text = entry.offer.representations.first { $0.type == "public.utf8-plain-text" }?.inlineBytes.flatMap { String(data: $0, encoding: .utf8) }
            let title = text.map { String($0.prefix(120)) } ?? (entry.offer.representations.contains { $0.type == "public.png" || $0.type == "public.tiff" } ? "图片" : "剪贴板内容")
            return IncomingClipboardItem(offerID: id, historyID: entry.historyID, title: title, locallyAvailable: entry.available,
                                         requiresBulk: totalBytes(entry.offer) > ClipboardWireMessage.maximumMainBlobBytes,
                                         expired: !entry.available && instant() >= entry.deadline)
        }
    }
    public func share(_ historyID: UUID) async throws -> [ClipboardExchangeEffect] {
        try beginOperation(); defer { operationInProgress = false }; prune()
        guard outgoing.count < Self.maximumOffers else { throw ClipboardWireError.tooLarge }
        let offer = try await history.makeLocalShare(historyID, source: local)
        try live()
        guard outgoing.count < Self.maximumOffers else { throw ClipboardWireError.tooLarge }
        outgoing[offer.entryID] = Outgoing(offer: offer, deadline: deadline(after: offer.retentionMilliseconds))
        return [.send(.offer(offer))]
    }
    public func prepareIncoming(_ offerID: UUID) throws -> [ClipboardExchangeEffect] {
        try live()
        guard !operationInProgress else { throw ClipboardWireError.invalidRequest }
        guard receiveAllowed else { throw ClipboardWireError.notAllowed }
        guard let entry = incoming[offerID] else { throw ClipboardWireError.missingOffer }
        if entry.available { return [.received(historyID: entry.historyID, offerID: offerID, locallyAvailable: true)] }
        guard instant() < entry.deadline else { throw ClipboardWireError.expired }
        guard totalBytes(entry.offer) <= ClipboardWireMessage.maximumMainBlobBytes else { throw ClipboardWireError.requiresBulk }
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
    public func receive(_ message: ClipboardWireMessage) async throws -> [ClipboardExchangeEffect] {
        try beginOperation(); defer { operationInProgress = false }; prune()
        switch message {
        case let .offer(offer): return try await accept(offer)
        case let .receipt(offerID, status):
            guard outgoing[offerID] != nil else { throw ClipboardWireError.invalidRequest }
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
    public func tick() throws -> [ClipboardExchangeEffect] {
        try live(); prune()
        guard !operationInProgress else { return [] }
        if let download, instant() - download.lastActivity >= 5_000 {
            guard abandonedRequests.count < Self.maximumRequestIDs else { throw ClipboardWireError.invalidRequest }
            abandonedRequests.insert(download.requestID)
            self.download = nil
            return [.failed(offerID: download.offerID, status: .unavailable)]
        }
        return []
    }
    public func close() {
        closed = true; receiveAllowed = false; download = nil
        incoming.removeAll(); incomingOrder.removeAll(); outgoing.removeAll(); serving.removeAll(); usedRequests.removeAll(); abandonedRequests.removeAll()
    }
    private func accept(_ offer: ClipboardOffer) async throws -> [ClipboardExchangeEffect] {
        guard offer.source == peer, peer != local else { throw ClipboardWireError.sourceMismatch }
        guard offer.representations.allSatisfy({ Self.supportedTypes.contains($0.type) }) else { throw ClipboardError.unsupportedFormat }
        guard receiveAllowed else { return [.send(.receipt(offerID: offer.entryID, status: .permissionDenied))] }
        if let existing = incoming[offer.entryID] {
            guard existing.offer == offer else { throw ClipboardWireError.immutableConflict }
            return [.send(.receipt(offerID: offer.entryID, status: .accepted))]
        }
        guard incoming.count < Self.maximumOffers else { return [.send(.receipt(offerID: offer.entryID, status: .unavailable))] }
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
                  serving.count < Self.maximumServing else { throw ClipboardWireError.invalidRequest }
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
                  serving.count < Self.maximumServing else { throw ClipboardWireError.invalidRequest }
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
