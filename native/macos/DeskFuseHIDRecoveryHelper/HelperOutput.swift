import Foundation
import Synchronization

enum HelperOutput {
    private static let outputLock = Mutex(())

    static func event(_ name: String, _ fields: [String: Any] = [:]) {
        var object = fields
        object["event"] = name
        object["at"] = ISO8601DateFormatter().string(from: Date())
        guard JSONSerialization.isValidJSONObject(object),
              let data = try? JSONSerialization.data(
                  withJSONObject: object,
                  options: [.sortedKeys, .withoutEscapingSlashes]
              )
        else {
            error("could not encode event \(name)")
            return
        }
        outputLock.withLock { _ in
            FileHandle.standardOutput.write(data)
            FileHandle.standardOutput.write(Data("\n".utf8))
        }
    }

    static func info(_ message: String) {
        FileHandle.standardError.write(Data((message + "\n").utf8))
    }

    static func error(_ message: String) {
        FileHandle.standardError.write(Data(("error: " + message + "\n").utf8))
    }
}
