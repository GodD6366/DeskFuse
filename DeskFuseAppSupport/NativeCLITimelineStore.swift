import DeskFuseCore
import Foundation

public actor NativeCLITimelineStore {
    public static let defaultMaxRecords = 200
    public static let fileName = "ai-cli-timeline.json"

    private let fileURL: URL
    private let maxRecords: Int

    public init(directory: URL, maxRecords: Int = NativeCLITimelineStore.defaultMaxRecords) {
        self.fileURL = directory.appendingPathComponent(Self.fileName)
        self.maxRecords = max(1, maxRecords)
    }

    public func load() -> [CLICallRecord] {
        guard let data = try? Data(contentsOf: fileURL),
              let records = try? JSONDecoder().decode([CLICallRecord].self, from: data) else {
            return []
        }
        return Array(records.prefix(maxRecords))
    }

    public func save(_ records: [CLICallRecord]) {
        let trimmed = Array(records.prefix(maxRecords))
        do {
            try FileManager.default.createDirectory(
                at: fileURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            let data = try encoder.encode(trimmed)
            try data.write(to: fileURL, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
        } catch {
            // Timeline persistence must never fail or block live CLI operations.
        }
    }

    public func clear() {
        try? FileManager.default.removeItem(at: fileURL)
    }
}
