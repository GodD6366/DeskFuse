import Darwin
import DeskFuseCore
import DeskFuseOCR
import Foundation

private struct WorkerReply: Encodable {
    let version = 1
    let text: String?
    let truncated: Bool
    let error: String?
    let residentBytes: UInt64
    let physicalFootprintBytes: UInt64
    let errorDomain: String?
    let errorCode: Int?
}

@main
private struct DeskFuseOCRWorker {
    static func main() async {
        let watchdog = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
        watchdog.schedule(deadline: .now() + .seconds(30))
        watchdog.setEventHandler { _exit(124) }
        watchdog.resume()
        var text: String?
        var truncated = false
        var failure: String?
        var errorDomain: String?
        var errorCode: Int?
        do {
            guard CommandLine.arguments.count == 1 else { throw ImageRecognitionError.invalidImage }
            let input = FileHandle.standardInput
            let header = try exact(4, from: input)
            let size = header.enumerated().reduce(0) { $0 | Int($1.element) << ($1.offset * 8) }
            guard size > 0, size <= PreparedClipboard.maximumCacheBytes else { throw ImageRecognitionError.invalidImage }
            let image = try exact(size, from: input)
            guard try input.read(upToCount: 1)?.isEmpty != false else { throw ImageRecognitionError.invalidImage }
            let result = try await LocalImageTextRecognizer().recognize(image)
            text = result.text
            truncated = result.truncated
        } catch ImageRecognitionError.imageTooLarge { failure = "imageTooLarge" }
        catch ImageRecognitionError.invalidImage { failure = "invalidImage" }
        catch {
            failure = "recognitionFailed"
            let native = error as NSError
            errorDomain = String(native.domain.prefix(128))
            errorCode = native.code
        }
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let capacity = Int(count)
        let status = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: capacity) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        let reply = WorkerReply(text: text, truncated: truncated, error: failure,
                                residentBytes: status == KERN_SUCCESS ? info.resident_size : 0,
                                physicalFootprintBytes: status == KERN_SUCCESS ? info.phys_footprint : 0,
                                errorDomain: errorDomain, errorCode: errorCode)
        if let bytes = try? JSONEncoder().encode(reply) { try? FileHandle.standardOutput.write(contentsOf: bytes) }
        exit(failure == nil ? 0 : 1)
    }

    private static func exact(_ size: Int, from input: FileHandle) throws -> Data {
        var bytes = Data()
        while bytes.count < size {
            guard let part = try input.read(upToCount: min(32 * 1024, size - bytes.count)), !part.isEmpty else { throw ImageRecognitionError.invalidImage }
            bytes.append(part)
        }
        return bytes
    }
}
