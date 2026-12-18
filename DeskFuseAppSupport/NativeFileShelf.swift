import Foundation

public struct NativeFileShelf: Sendable {
    public struct Entry: Equatable, Identifiable, Sendable {
        public let url: URL
        public let isAvailable: Bool
        public var id: URL { url }
    }

    public enum SendError: Error, Equatable {
        case noAvailableFiles
    }

    public private(set) var urls: [URL] = []

    public init() {}

    public mutating func add(_ urls: [URL]) {
        var seen = Set(self.urls)
        for url in urls where url.isFileURL {
            let reference = url.standardizedFileURL
            if seen.insert(reference).inserted { self.urls.append(reference) }
        }
    }

    /// The grid shows the last URL first, so "after" is the lower storage index.
    public mutating func move(_ source: URL, relativeTo target: URL, after: Bool) {
        guard source != target, let from = urls.firstIndex(of: source),
              let to = urls.firstIndex(of: target) else { return }
        urls.remove(at: from)
        urls.insert(source, at: to - (from < to ? 1 : 0) + (after ? 0 : 1))
    }

    public mutating func remove(_ urls: [URL]) {
        let removed = Set(urls.map(\.standardizedFileURL))
        self.urls.removeAll(where: removed.contains)
    }

    public func entries() -> [Entry] {
        urls.map { Entry(url: $0, isAvailable: FileManager.default.fileExists(atPath: $0.path)) }
    }

    @concurrent public func refreshEntries() async -> [Entry] { entries() }

    @MainActor public func send(using share: ([URL]) async throws -> Void) async throws {
        let available = await refreshEntries().filter(\.isAvailable).map(\.url)
        try Task.checkCancellation()
        guard !available.isEmpty else { throw SendError.noAvailableFiles }
        try await share(available)
    }
}
