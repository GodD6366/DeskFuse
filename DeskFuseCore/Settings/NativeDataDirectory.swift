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
        guard UUID(uuidString: id) != nil, choice.activeKind == "reviewed" || choice.activeKind == "automatic" else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let selected = try root.child("Imported").child(id)
        if choice.activeKind == "automatic" {
            // Never open a populated store with fallback retention limits.
            try selected.child("Settings").openFile("preferences.json").close()
        }
        return base.appendingPathComponent("Imported", isDirectory: true).appendingPathComponent(id, isDirectory: true)
    }
}
