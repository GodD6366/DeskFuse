import Darwin
import Foundation

/// New installs use the base directory. An existing native installation may
/// already keep its live data in a private subdirectory. Only follow its
/// explicit selection, never search for data or switch to a different store.
public enum NativeDataDirectory {
    private struct Selection: Decodable {
        let schema: Int
        let active: String?
        let activeKind: String?
    }

    private struct Completion: Decodable {
        let schema: Int
        let status: String
        let targetID: String
        let importedEntries: UInt64?
    }

    public static func active(in base: URL) throws -> URL {
        guard base.isFileURL else { throw CocoaError(.fileReadUnsupportedScheme) }
        let flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
        let fd = open(base.path, flags)
        if fd < 0, errno == ENOENT { return base }
        let root = try TransferDirectory(taking: fd, privateOnly: false)
        guard try root.exists("RuntimeSelection") else { return base }
        let selector = try root.child("RuntimeSelection")
        guard try selector.exists("active.json") else { return base }
        let data = try selector.read("active.json", maximum: 4096)
        let choice = try JSONDecoder().decode(Selection.self, from: data)
        guard choice.schema == 1 else { throw CocoaError(.fileReadCorruptFile) }
        guard let id = choice.active else { return base }
        guard UUID(uuidString: id) != nil else { throw CocoaError(.fileReadCorruptFile) }
        let selected = try root.child("Imported").child(id)
        switch choice.activeKind {
        case "reviewed":
            break
        case "automatic", nil:
            // Some schema-1 selectors stored the confirmation separately.
            // Only follow the explicit target. Never infer it from directory contents.
            if choice.activeKind == nil {
                let data = try selector.read("auto-migration.json", maximum: 8192)
                let confirmation = try JSONDecoder().decode(Completion.self, from: data)
                guard confirmation.schema == 1, confirmation.status == "completed",
                      confirmation.targetID == id else { throw CocoaError(.fileReadCorruptFile) }
                if let count = confirmation.importedEntries, count > 0 {
                    try selected.child("History").openFile("history.sqlite").close()
                }
            }
            // Never open a populated store with fallback retention limits.
            try selected.child("Settings").openFile("preferences.json").close()
        default:
            throw CocoaError(.fileReadCorruptFile)
        }
        return base.appendingPathComponent("Imported", isDirectory: true).appendingPathComponent(id, isDirectory: true)
    }
}
