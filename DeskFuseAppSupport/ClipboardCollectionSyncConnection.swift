import CryptoKit
import DeskFuseCore
import Foundation

public enum ClipboardCollectionSyncState: Equatable, Sendable {
    case checking, synchronizing, synchronized(String), unavailable, failed(String), closed
}

/// Per-peer replication owner for clipboard favorites, custom lists, memberships,
/// and their content blobs. Errors remain isolated here and never tear down the
/// authenticated main connection, input sharing, or real-time clipboard sync.
@MainActor
public final class ClipboardCollectionSyncConnection {
    public var onChanged: @MainActor (ClipboardCollectionSyncState) -> Void = { _ in }
    public var onLibraryUpdated: @MainActor () -> Void = {}
    public private(set) var state: ClipboardCollectionSyncState = .checking

    private let main: NativeMainNode
    private let peerDeviceID: DeviceID
    private let session: HistorySession
    private var queue: [ClipboardCollectionSyncMessage] = []
    private var queueBytes = 0
    private var worker: Task<Void, Never>?
    private var timer: Task<Void, Never>?
    private var closeToken: UUID?
    private var stopped = false

    private struct OutboundRound {
        let round: String
        let snapshot: ClipboardCollectionSyncSnapshot
        var nextCursor: Int
        var expires: ContinuousClock.Instant
    }

    private struct InboundRound {
        let round: String
        var expectedCursor: Int
        var digest: String?
        var count: Int
        var expires: ContinuousClock.Instant
    }

    private struct ActiveBlobFetch {
        let target: CollectionBlobTarget
        var buffer: Data
        var expires: ContinuousClock.Instant
    }

    private var outbound: OutboundRound?
    private var inbound: InboundRound?
    private var abandonedRounds: Set<String> = []
    private var peerAcknowledged: String?
    private var lastSentDigest: String?
    private var polling = false
    private var pendingBlobs: [CollectionBlobTarget] = []
    private var unavailableBlobs: [String: ContinuousClock.Instant] = [:]
    private var activeBlobFetch: ActiveBlobFetch?

    public init(main: NativeMainNode, peerDeviceID: DeviceID, session: HistorySession) throws {
        guard main.isActive, main.clipboardCollectionsAvailable else {
            throw ControlProtocolError.unsupportedCapability
        }
        self.main = main
        self.peerDeviceID = peerDeviceID
        self.session = session
        closeToken = try main.observeClose { [weak self] _ in self?.close() }
        main.onClipboardCollections = { [weak self] message in
            guard let self, !self.stopped else { return }
            self.enqueue(message)
        }
        timer = Task { [weak self] in
            var idleCycles = 0
            while !Task.isCancelled {
                guard let self, !self.stopped else { return }
                let isIdleSynchronized: Bool
                if case .synchronized = self.state,
                   self.outbound == nil,
                   self.inbound == nil,
                   self.activeBlobFetch == nil,
                   self.pendingBlobs.isEmpty,
                   self.unavailableBlobs.isEmpty {
                    isIdleSynchronized = true
                } else {
                    isIdleSynchronized = false
                }
                if !isIdleSynchronized || idleCycles >= 15 {
                    idleCycles = 0
                    await self.poll()
                } else {
                    idleCycles += 1
                }
                do { try await Task.sleep(for: .seconds(2)) } catch { return }
            }
        }
    }

    public func triggerSync() {
        guard !stopped else { return }
        Task { @MainActor [weak self] in
            await self?.poll()
        }
    }

    public func close() {
        guard !stopped else { return }
        stopped = true
        timer?.cancel(); timer = nil
        worker?.cancel(); worker = nil
        queue.removeAll(); queueBytes = 0
        outbound = nil; inbound = nil; activeBlobFetch = nil
        pendingBlobs.removeAll(); abandonedRounds.removeAll(); unavailableBlobs.removeAll()
        main.onClipboardCollections = { _ in }
        if let closeToken { main.removeCloseObserver(closeToken) }
        closeToken = nil
        publish(.closed)
    }

    private func publish(_ next: ClipboardCollectionSyncState) {
        if state != next {
            state = next
            onChanged(next)
        }
    }

    private static func estimatedByteCount(_ message: ClipboardCollectionSyncMessage) -> Int {
        switch message {
        case .summary, .ack, .request, .unavailable, .blobRequest, .blobUnavailable:
            return 256
        case let .page(_, _, _, _, _, lists, entries):
            let entryBytes = entries.reduce(0) { sum, entry in
                sum + 256 + entry.inlinePayloads.values.reduce(0) { $0 + $1.utf8.count }
            }
            return 512 + lists.count * 128 + entryBytes
        case let .blobChunk(chunk):
            return 256 + ((chunk.data.count * 4) / 3)
        }
    }

    private func enqueue(_ message: ClipboardCollectionSyncMessage) {
        let bytes = Self.estimatedByteCount(message)
        guard queue.count < 32, queueBytes + bytes <= 4 * 1024 * 1024 else { return }
        queue.append(message)
        queueBytes += bytes
        guard worker == nil else { return }
        worker = Task { [weak self] in
            guard let self else { return }
            defer { self.worker = nil }
            while !self.stopped, !Task.isCancelled, !self.queue.isEmpty {
                let next = self.queue.removeFirst()
                let size = Self.estimatedByteCount(next)
                self.queueBytes = max(0, self.queueBytes - size)
                do {
                    try await self.receive(next)
                } catch {
                    if !self.stopped {
                        self.publish(.failed(String(String(describing: error).prefix(256))))
                        self.inbound = nil
                        self.activeBlobFetch = nil
                    }
                }
            }
        }
    }

    private func send(_ message: ClipboardCollectionSyncMessage) async throws {
        guard !stopped, !Task.isCancelled else { throw ClipboardCollectionSyncError.unavailable }
        try await main.sendClipboardCollections(message) { !self.stopped && !Task.isCancelled }
    }

    private func poll() async {
        guard !polling, !stopped else { return }
        polling = true
        defer { polling = false }
        do {
            let digest = try await session.collectionSyncDigest()
            guard !stopped else { return }
            if case let .synchronized(previous) = state, previous != digest {
                peerAcknowledged = nil
                publish(.synchronizing)
            }
            if let inbound, ContinuousClock.now >= inbound.expires {
                if abandonedRounds.count < 1024 { abandonedRounds.insert(inbound.round) }
                self.inbound = nil
                publish(.synchronizing)
            }
            if let outbound, ContinuousClock.now >= outbound.expires {
                self.outbound = nil
            }
            if let fetch = activeBlobFetch, ContinuousClock.now >= fetch.expires {
                activeBlobFetch = nil
                markUnavailable(fetch.target)
            }
            if lastSentDigest != digest || peerAcknowledged != digest {
                try await send(.summary(digest: digest))
                lastSentDigest = digest
            }
            await enqueueMissingBlobsAndPump()
        } catch {
            if !stopped {
                publish(.failed(String(String(describing: error).prefix(256))))
            }
        }
    }

    private func receive(_ message: ClipboardCollectionSyncMessage) async throws {
        switch message {
        case let .summary(remoteDigest):
            let localDigest = try await session.collectionSyncDigest()
            guard !stopped else { return }
            if remoteDigest == localDigest {
                try await send(.ack(digest: localDigest))
                if peerAcknowledged == localDigest {
                    publish(.synchronized(localDigest))
                }
                await enqueueMissingBlobsAndPump()
            } else {
                peerAcknowledged = nil
                publish(.synchronizing)
                if inbound == nil {
                    let round = UUID().uuidString.lowercased()
                    inbound = InboundRound(
                        round: round,
                        expectedCursor: 0,
                        digest: nil,
                        count: 0,
                        expires: .now.advanced(by: .seconds(30))
                    )
                    try await send(.request(round: round, cursor: 0))
                }
            }

        case let .request(round, cursor):
            if cursor == 0 {
                if let outbound, outbound.round != round, ContinuousClock.now < outbound.expires {
                    try await send(.unavailable(round: round))
                    return
                }
                if outbound?.round != round {
                    let snapshot = try await session.collectionSyncSnapshot(includePayloads: true)
                    guard !stopped else { return }
                    outbound = OutboundRound(
                        round: round,
                        snapshot: snapshot,
                        nextCursor: 0,
                        expires: .now.advanced(by: .seconds(30))
                    )
                }
            }
            guard var current = outbound,
                  current.round == round,
                  current.nextCursor == cursor,
                  ContinuousClock.now < current.expires else {
                try await send(.unavailable(round: round))
                return
            }
            let page = try current.snapshot.page(round: round, cursor: cursor)
            if case let .page(_, _, nextCursor, _, more, _, _) = page {
                if more {
                    current.nextCursor = nextCursor
                    current.expires = .now.advanced(by: .seconds(30))
                    outbound = current
                } else {
                    outbound = nil
                }
            }
            try await send(page)

        case let .page(round, cursor, nextCursor, digest, more, lists, entries):
            if abandonedRounds.contains(round) { return }
            guard var pending = inbound,
                  pending.round == round,
                  pending.expectedCursor == cursor,
                  pending.digest == nil || pending.digest == digest,
                  pending.count + entries.count <= ClipboardCollectionSyncMessage.maximumEntries,
                  ContinuousClock.now < pending.expires else {
                inbound = nil
                return
            }
            let result = try await session.mergeCollectionSync(
                lists: lists,
                entries: entries,
                peerDeviceID: peerDeviceID
            )
            guard !stopped, inbound?.round == round else { return }
            if result.changed {
                onLibraryUpdated()
            }
            if more {
                pending.expectedCursor = nextCursor
                pending.digest = digest
                pending.count += entries.count
                pending.expires = .now.advanced(by: .seconds(30))
                inbound = pending
                try await send(.request(round: round, cursor: nextCursor))
            } else {
                inbound = nil
                let currentDigest = try await session.collectionSyncDigest()
                guard !stopped else { return }
                if currentDigest == digest {
                    try await send(.ack(digest: currentDigest))
                }
                if lastSentDigest != currentDigest || currentDigest != digest {
                    try await send(.summary(digest: currentDigest))
                    lastSentDigest = currentDigest
                }
                await enqueueMissingBlobsAndPump(precomputed: result.missingBlobs)
            }

        case let .ack(digest):
            let localDigest = try await session.collectionSyncDigest()
            guard !stopped else { return }
            if localDigest == digest {
                peerAcknowledged = digest
                publish(.synchronized(digest))
            }
            await enqueueMissingBlobsAndPump()

        case let .unavailable(round):
            guard inbound?.round == round else { return }
            if abandonedRounds.count < 1024 { abandonedRounds.insert(round) }
            inbound = nil
            publish(.unavailable)

        case let .blobRequest(contentHash, type, offset):
            if let chunk = try await session.readCollectionBlobChunk(
                contentHash: contentHash,
                type: type,
                offset: offset,
                maxLength: ClipboardCollectionSyncMessage.maximumChunkBytes
            ) {
                guard !stopped else { return }
                try await send(.blobChunk(chunk))
            } else {
                guard !stopped else { return }
                try await send(.blobUnavailable(contentHash: contentHash, type: type))
            }

        case let .blobChunk(chunk):
            guard var fetch = activeBlobFetch,
                  fetch.target.contentHash == chunk.contentHash,
                  fetch.target.type == chunk.type,
                  fetch.target.sha256 == chunk.sha256,
                  fetch.target.byteCount == chunk.totalBytes,
                  Int(chunk.offset) == fetch.buffer.count else {
                return
            }
            fetch.buffer.append(chunk.data)
            fetch.expires = .now.advanced(by: .seconds(20))
            if chunk.final {
                activeBlobFetch = nil
                guard fetch.buffer.count == fetch.target.byteCount else {
                    markUnavailable(fetch.target)
                    await pumpNextBlobFetch()
                    return
                }
                let committed: Bool
                do {
                    committed = try await session.commitCollectionBlob(
                        contentHash: fetch.target.contentHash,
                        type: fetch.target.type,
                        expectedSHA256: fetch.target.sha256,
                        bytes: fetch.buffer
                    )
                } catch {
                    committed = false
                }
                guard !stopped else { return }
                if committed {
                    onLibraryUpdated()
                } else {
                    markUnavailable(fetch.target)
                }
                await pumpNextBlobFetch()
            } else {
                activeBlobFetch = fetch
                try await send(.blobRequest(
                    contentHash: fetch.target.contentHash,
                    type: fetch.target.type,
                    offset: UInt32(fetch.buffer.count)
                ))
            }

        case let .blobUnavailable(contentHash, type):
            if let fetch = activeBlobFetch,
               fetch.target.contentHash == contentHash,
               fetch.target.type == type {
                activeBlobFetch = nil
                markUnavailable(fetch.target)
                await pumpNextBlobFetch()
            }
        }
    }

    private func blobKey(_ target: CollectionBlobTarget) -> String {
        "\(target.contentHash)|\(target.type)"
    }

    private func markUnavailable(_ target: CollectionBlobTarget) {
        unavailableBlobs[blobKey(target)] = .now.advanced(by: .seconds(30))
    }

    private func enqueueMissingBlobsAndPump(precomputed: [CollectionBlobTarget]? = nil) async {
        guard !stopped else { return }
        let now = ContinuousClock.now
        unavailableBlobs = unavailableBlobs.filter { $0.value > now }
        let missing: [CollectionBlobTarget]
        if let precomputed {
            missing = precomputed
        } else {
            missing = (try? await session.missingCollectionBlobs()) ?? []
        }
        guard !stopped else { return }
        var existingKeys = Set(pendingBlobs.map(blobKey))
        if let active = activeBlobFetch {
            existingKeys.insert(blobKey(active.target))
        }
        for target in missing {
            let key = blobKey(target)
            guard !existingKeys.contains(key), unavailableBlobs[key] == nil else { continue }
            existingKeys.insert(key)
            pendingBlobs.append(target)
        }
        await pumpNextBlobFetch()
    }

    private func pumpNextBlobFetch() async {
        guard !stopped, activeBlobFetch == nil else { return }
        while !pendingBlobs.isEmpty {
            let next = pendingBlobs.removeFirst()
            if let retryAfter = unavailableBlobs[blobKey(next)], retryAfter > .now {
                continue
            }
            var buffer = Data()
            buffer.reserveCapacity(min(next.byteCount, ClipboardCollectionSyncMessage.maximumBlobBytes))
            activeBlobFetch = ActiveBlobFetch(
                target: next,
                buffer: buffer,
                expires: .now.advanced(by: .seconds(20))
            )
            do {
                try await send(.blobRequest(contentHash: next.contentHash, type: next.type, offset: 0))
            } catch {
                activeBlobFetch = nil
                markUnavailable(next)
            }
            return
        }
    }
}
