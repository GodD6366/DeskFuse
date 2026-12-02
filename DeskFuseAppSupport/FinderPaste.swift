import Foundation
import DeskFuseCore

public enum FinderPasteFailure: LocalizedError, Equatable {
    case cancelled, invalidDestination
    case offline, withdrawn, transfer(String)

    public var errorDescription: String? {
        switch self {
        case .cancelled: "已取消文件同步。"
        case .invalidDestination: "无法读取或保存文件，请检查目标位置是否可写。"
        case .offline: "对端已离线或已暂停剪贴板同步。请恢复连接和同步后，让对方重新复制文件。"
        case .withdrawn: "这批文件已不可用。请让对方重新复制，或用「局域网传输」发送。"
        case let .transfer(reason): reason
        }
    }

    @MainActor
    public static func message(_ error: any Error) -> String {
        if error is CancellationError { return Self.cancelled.localizedDescription }
        if let failure = error as? Self { return failure.localizedDescription }
        if let failure = error as? POSIXError, [.EACCES, .EPERM, .EROFS, .ENOENT, .ENOTDIR].contains(failure.code) {
            return Self.invalidDestination.localizedDescription
        }
        if error as? TransferError == .unsafeFile { return "无法安全读取或保存这批文件。不支持符号链接或特殊文件，请检查后重试。" }
        if error as? TransferError == .insufficientDiskSpace { return "可用磁盘空间不足，无法粘贴文件。请释放空间后重试。" }
        return TransferConnection.recovery(error)
    }
}
