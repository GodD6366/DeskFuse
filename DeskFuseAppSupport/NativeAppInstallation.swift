import Darwin
import Foundation

public enum NativeAppInstallation {
    private static let appName = "DeskFuse.app"

    public static func requiresInstallation(bundleURL: URL, bundleIdentifier: String?) -> Bool {
        guard bundleURL.pathExtension == "app",
              bundleIdentifier == NativeAppIdentity.productionBundleID else { return false }
        let resolved = bundleURL.resolvingSymlinksInPath().standardizedFileURL
        return resolved.pathComponents.contains("AppTranslocation")
            || !NativeUpdateInstaller.isApplicationLocation(resolved)
            || (try? resolved.resourceValues(forKeys: [.volumeIsReadOnlyKey]))?.volumeIsReadOnly == true
    }

    public static func destination(fileManager: FileManager = .default) -> URL {
        let systemDirectory = URL(fileURLWithPath: "/Applications", isDirectory: true)
        let systemApp = systemDirectory.appendingPathComponent(appName)
        let userApp = fileManager.homeDirectoryForCurrentUser.appendingPathComponent("Applications/\(appName)")
        if fileManager.fileExists(atPath: systemApp.path) { return systemApp }
        if fileManager.fileExists(atPath: userApp.path) { return userApp }
        return fileManager.isWritableFile(atPath: systemDirectory.path) ? systemApp : userApp
    }

    @concurrent public static func install(source: URL, destination: URL) async throws {
        let manager = FileManager.default
        let parent = destination.deletingLastPathComponent()
        guard source.resolvingSymlinksInPath().standardizedFileURL != destination.resolvingSymlinksInPath().standardizedFileURL,
              destination.lastPathComponent == appName else { throw Failure.invalidDestination }
        try manager.createDirectory(at: parent, withIntermediateDirectories: true)
        let lock = parent.appendingPathComponent(".deskfuse-install.lock")
        let descriptor = open(lock.path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, S_IRUSR | S_IWUSR)
        guard descriptor >= 0 else { throw Failure.destinationNotWritable }
        defer { close(descriptor) }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else { throw Failure.alreadyInstalling }

        var destinationStat = stat()
        let replacing = lstat(destination.path, &destinationStat) == 0
        if replacing {
            guard (destinationStat.st_mode & S_IFMT) == S_IFDIR,
                  (try? NativeUpdateInstaller.bundleIdentifier(inBundle: destination)) == NativeAppIdentity.productionBundleID else {
                throw Failure.invalidDestination
            }
        }

        let transaction = parent.appendingPathComponent(".DeskFuse-install-\(UUID().uuidString)", isDirectory: true)
        try manager.createDirectory(at: transaction, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? manager.removeItem(at: transaction) }
        let staged = transaction.appendingPathComponent(appName)
        try run("/usr/bin/ditto", [source.path, staged.path])
        guard let bundle = Bundle(url: staged), bundle.bundleIdentifier == NativeAppIdentity.productionBundleID,
              let executable = bundle.executableURL, manager.isExecutableFile(atPath: executable.path) else {
            throw Failure.invalidBundle
        }
        try run("/usr/bin/codesign", ["--verify", "--deep", "--strict", staged.path])
        try run("/usr/bin/xattr", ["-r", "-s", "-d", "com.apple.quarantine", staged.path])

        let flags = UInt32(replacing ? RENAME_SWAP : RENAME_EXCL)
        guard renameatx_np(AT_FDCWD, staged.path, AT_FDCWD, destination.path, flags) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    private static func run(_ executable: String, _ arguments: [String]) throws {
        do {
            try NativeUpdateInstaller.runCommand(executable, arguments)
        } catch let NativeUpdateError.commandFailed(_, detail) {
            throw Failure.commandFailed(detail)
        }
    }

    public enum Failure: Error, Equatable {
        case destinationNotWritable, alreadyInstalling, invalidDestination, invalidBundle
        case runningApplication, commandFailed(String)

        public func message(english: Bool) -> String {
            switch self {
            case .destinationNotWritable:
                english ? "You don’t have permission to write to Applications. Ask an administrator to install DeskFuse."
                    : "无法写入应用程序文件夹，请联系管理员安装 DeskFuse。"
            case .alreadyInstalling:
                english ? "Another DeskFuse installation is in progress. Try again when it finishes."
                    : "另一个 DeskFuse 安装正在进行，请等待完成后重试。"
            case .invalidDestination:
                english ? "The destination is not a DeskFuse application. Check the application in Finder."
                    : "目标位置不是有效的 DeskFuse 应用，请在访达中检查。"
            case .invalidBundle:
                english ? "The installation package is incomplete. Download DeskFuse again."
                    : "安装包不完整，请重新下载 DeskFuse。"
            case .runningApplication:
                english ? "DeskFuse is still running. Quit it, then try again."
                    : "DeskFuse 尚未退出，请退出后重试。"
            case .commandFailed(let detail):
                english ? "Couldn’t copy or verify DeskFuse. \(detail)"
                    : "无法复制或验证 DeskFuse。\(detail)"
            }
        }
    }
}
