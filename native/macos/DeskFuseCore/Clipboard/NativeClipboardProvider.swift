import AppKit
import Foundation

public enum ClipboardAvailability: String, Sendable {
    case local, requiresDownload, expired, sourceUnavailable, ownershipChanged, cancelled
}

public struct ClipboardRenderObservation: Sendable {
    public let type: String
    public let availability: ClipboardAvailability
    public let suppliedBytes: Int?
    public let wasMainThread: Bool
    public let elapsedNanoseconds: UInt64
}

/// AppKit may call a provider on a system-selected thread. Immutable cache bytes
/// and all mutable lifecycle/diagnostic state are protected by this lock. No
/// network, disk, MainActor wait, semaphore or hashing occurs inside the callback.
public final class NativeClipboardProvider: NSObject, NSPasteboardItemDataProvider, @unchecked Sendable {
    private let lock = NSLock()
    private let deadline: ContinuousClock.Instant
    private var cache: [String: Data]
    private var invalidation: ClipboardAvailability?
    private var sourceAvailable = true
    private var observations: [ClipboardRenderObservation] = []

    public init(prepared: PreparedClipboard, now: ContinuousClock.Instant = .now) {
        cache = prepared.cachedBytes
        deadline = now.advanced(by: .milliseconds(prepared.offer.retentionMilliseconds))
    }

    public func invalidate(_ reason: ClipboardAvailability) {
        precondition(reason != .local && reason != .requiresDownload)
        lock.withLock {
            if reason == .sourceUnavailable { sourceAvailable = false }
            else { invalidation = reason; cache.removeAll() }
        }
    }

    public var renderObservations: [ClipboardRenderObservation] { lock.withLock { observations } }

    public func pasteboard(_ pasteboard: NSPasteboard?, item: NSPasteboardItem, provideDataForType type: NSPasteboard.PasteboardType) {
        let started = DispatchTime.now().uptimeNanoseconds
        let (availability, bytes): (ClipboardAvailability, Data?) = lock.withLock {
            let availability: ClipboardAvailability
            let bytes: Data?
            if let invalidation { availability = invalidation; bytes = nil }
            else if let found = cache[type.rawValue] { availability = .local; bytes = found }
            else if ContinuousClock.now >= deadline { availability = .expired; bytes = nil }
            else { availability = sourceAvailable ? .requiresDownload : .sourceUnavailable; bytes = nil }
            return (availability, bytes)
        }
        // No AppKit call under our lock (setData can itself trigger lifecycle
        // callbacks). An already borrowed immutable snapshot may finish; revoking
        // cannot retract bytes AppKit has already accepted/materialized.
        if let bytes { item.setData(bytes, forType: type) }
        let elapsed = DispatchTime.now().uptimeNanoseconds - started
        lock.withLock {
            if observations.count == 64 { observations.removeFirst() }
            observations.append(ClipboardRenderObservation(type: type.rawValue, availability: availability,
                                                            suppliedBytes: bytes?.count, wasMainThread: Thread.isMainThread,
                                                            elapsedNanoseconds: elapsed))
        }
    }

    public func pasteboardFinishedWithDataProvider(_ pasteboard: NSPasteboard) { invalidate(.ownershipChanged) }
}

/// MainActor owns publication/generation and holds the provider for its lifetime.
/// Missing bytes are not fetched from an NS synchronous callback: prepare or
/// explicitly download first, then republish only if generation still matches.
@MainActor
public final class NativeClipboardPublication {
    public static let originType = NSPasteboard.PasteboardType("cc.godd.deskfuse.origin")
    public let provider: NativeClipboardProvider
    public let entryID: UUID
    public private(set) var generation = 0
    private let board: NSPasteboard
    private let offer: ClipboardOffer
    private let deadlineStart: ContinuousClock.Instant
    private var item: NSPasteboardItem?

    public init(prepared: PreparedClipboard, pasteboard: NSPasteboard, deadlineStart: ContinuousClock.Instant = .now) throws {
        provider = NativeClipboardProvider(prepared: prepared, now: deadlineStart)
        entryID = prepared.offer.entryID
        board = pasteboard
        offer = prepared.offer
        self.deadlineStart = deadlineStart
        let item = NSPasteboardItem()
        let types = prepared.offer.representations.map { NSPasteboard.PasteboardType($0.type) }
        guard item.setDataProvider(provider, forTypes: types) else { throw ClipboardError.publicationFailed }
        let marker = Data(("v2:" + prepared.offer.source.fingerprint + ":" + prepared.offer.entryID.uuidString + ":" +
                           prepared.offer.contentHash.map { String(format: "%02x", $0) }.joined()).utf8)
        guard item.setData(marker, forType: Self.originType) else { throw ClipboardError.publicationFailed }
        pasteboard.clearContents()
        guard pasteboard.writeObjects([item]) else { throw ClipboardError.publicationFailed }
        generation = pasteboard.changeCount
        self.item = item
    }

    public var stillOwnsClipboard: Bool { item != nil && board.changeCount == generation }

    public func checkOwnership() -> Bool {
        guard stillOwnsClipboard else { provider.invalidate(.ownershipChanged); item = nil; return false }
        return true
    }

    /// Returns a new publication. Never overrides a subsequent local copy when a
    /// background download completes. Callers must also verify entry/offer lifetime.
    public func replaceAfterDownload(_ prepared: PreparedClipboard) throws -> NativeClipboardPublication {
        guard prepared.offer == offer else { throw ClipboardError.invalidMetadata }
        guard ContinuousClock.now < deadlineStart.advanced(by: .milliseconds(offer.retentionMilliseconds)) else { throw ClipboardError.expired }
        guard checkOwnership() else { throw ClipboardError.ownershipChanged }
        return try NativeClipboardPublication(prepared: prepared, pasteboard: board, deadlineStart: deadlineStart)
    }

    public func cancel() { provider.invalidate(.cancelled); item = nil }

    /// The application must call this before process exit. Promised cache bytes
    /// otherwise vanish with their provider, even though copying appeared successful.
    public func materializeBeforeExit() throws {
        guard checkOwnership(), let item else { return }
        for representation in offer.representations {
            guard item.data(forType: .init(representation.type)) != nil else { throw ClipboardError.publicationFailed }
        }
    }
}
