import DeskFuseCore
import Foundation

public struct HistoryPagination: Sendable {
    public struct Query: Equatable, Sendable {
        public let text: String
        public let favorites: Bool
        public let kind: HistoryKind?
        public let listID: String?

        public init(text: String, favorites: Bool, kind: HistoryKind? = nil, listID: String? = nil) {
            self.text = text
            self.favorites = favorites
            self.kind = kind
            self.listID = listID
        }

        public func page(in session: HistorySession, size: Int, offset: Int) async throws -> Page {
            let fetched = try await session.rows(query: text, favorites: favorites, limit: size + 1,
                                                 offset: offset, listID: listID, kind: kind, manualOrder: true)
            try Task.checkCancellation()
            return Page(fetched, offset: offset, pageSize: size)
        }
    }

    public struct Request: Equatable, Sendable {
        fileprivate let generation: Int
        public let offset: Int
    }

    public struct Page: Sendable {
        public let rows: [HistoryEntry]
        public let nextOffset: Int?

        public init(_ fetched: [HistoryEntry], offset: Int, pageSize: Int) {
            rows = Array(fetched.prefix(pageSize))
            nextOffset = fetched.count > pageSize ? offset + rows.count : nil
        }
    }

    public private(set) var next: Request?
    private var inFlight: Request?

    public init() {}

    public mutating func reset() {
        next = nil
        inFlight = nil
    }

    public mutating func publish(nextOffset: Int?, generation: Int) {
        next = nextOffset.map { Request(generation: generation, offset: $0) }
    }

    public mutating func beginAppend(_ request: Request) -> Bool {
        guard next == request, inFlight == nil else { return false }
        inFlight = request
        return true
    }

    public mutating func cancelAppend(_ request: Request) {
        if inFlight == request { inFlight = nil }
    }

    public mutating func append(_ page: Page, for request: Request, to existing: [HistoryEntry]) -> [HistoryEntry]? {
        guard inFlight == request else { return nil }
        inFlight = nil
        publish(nextOffset: page.nextOffset, generation: request.generation)
        var ids = Set(existing.map(\.id))
        return existing + page.rows.filter { ids.insert($0.id).inserted }
    }

    public static func trigger(_ request: Request?, distance: CGFloat, viewportLength: CGFloat) -> Request? {
        guard viewportLength > 0, distance <= min(240, viewportLength / 2) else { return nil }
        return request
    }
}
