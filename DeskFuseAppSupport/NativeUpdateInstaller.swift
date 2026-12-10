import CryptoKit
import Darwin
import DeskFuseCore
import Foundation

public enum NativeUpdateError: Error, LocalizedError, Equatable, Sendable {
    case message(String)
    case invalidPackage(String)
    case commandFailed(status: Int32, detail: String)

    public var errorDescription: String? {
        switch self {
        case let .message(text), let .invalidPackage(text): text
        case let .commandFailed(status, detail): "更新系统操作失败（\(status)）\(detail.isEmpty ? "" : "：\(detail)")"
        }
    }

    public var invalidatesRelease: Bool {
        if case .invalidPackage = self { return true }
        return false
    }
}

/// Manages bundle verification, v1-compatible `--update-self-test` handshakes,
/// self-packaging for LAN updates, atomic staging, and recovery.
public enum NativeUpdateInstaller {
    private static let installSourceFileName = "install-source.json"
    private static let packagedAppName = "DeskFuse.app"

    private struct InstallSource: Codable {
        let sha256: String
        let fileName: String

        enum CodingKeys: String, CodingKey {
            case sha256
            case fileName = "file_name"
        }
    }

    public static func v1UpdateRoot() -> URL {
        NativeAppIdentity.legacyDataDirectory().appendingPathComponent("updates", isDirectory: true)
    }

    public static func v2UpdateRoot(baseDirectory: URL = NativeAppIdentity.baseDataDirectory()) -> URL {
        baseDirectory.appendingPathComponent("updates", isDirectory: true)
    }

    public static func currentBundle(executableURL: URL = Bundle.main.bundleURL) throws -> URL {
        let resolved = executableURL.resolvingSymlinksInPath()
        if resolved.pathExtension == "app" {
            return resolved
        }
        if let exePath = CommandLine.arguments.first {
            let exeURL = URL(fileURLWithPath: exePath).resolvingSymlinksInPath()
            let candidate = exeURL.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            if candidate.pathExtension == "app" {
                return candidate
            }
        }
        throw NativeUpdateError.message("开发程序没有自动安装目标")
    }

    public static func isApplicationLocation(_ bundle: URL) -> Bool {
        let path = bundle.resolvingSymlinksInPath().path
        if path.hasPrefix("/Volumes/") { return false }
        if path.hasPrefix("/Applications/") { return true }
        let userApps = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Applications", isDirectory: true)
            .resolvingSymlinksInPath().path + "/"
        return path.hasPrefix(userApps)
    }

    public static func executableName(inBundle bundle: URL) throws -> String {
        let plistURL = bundle.appendingPathComponent("Contents/Info.plist")
        let data = try Data(contentsOf: plistURL)
        guard let plist = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let name = plist["CFBundleExecutable"] as? String,
              !name.isEmpty, !name.contains("/"), !name.contains("..") else {
            throw NativeUpdateError.message("应用缺少有效主程序名称")
        }
        return name
    }

    public static func bundleIdentifier(inBundle bundle: URL) throws -> String {
        let plistURL = bundle.appendingPathComponent("Contents/Info.plist")
        let data = try Data(contentsOf: plistURL)
        guard let plist = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let id = plist["CFBundleIdentifier"] as? String else {
            throw NativeUpdateError.message("无法读取应用标识")
        }
        return id
    }

    public static func ensurePrivateDirectory(_ directory: URL) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var statBuf = stat()
        guard lstat(directory.path, &statBuf) == 0, (statBuf.st_mode & S_IFMT) == S_IFDIR else {
            throw NativeUpdateError.message("更新目录不是普通目录")
        }
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
    }

    public static func requireAvailableSpace(for bytes: UInt64, at directory: URL) throws {
        let attributes = try FileManager.default.attributesOfFileSystem(forPath: directory.path)
        guard let available = attributes[.systemFreeSize] as? NSNumber else {
            throw NativeUpdateError.message("无法检查更新缓存所在磁盘的可用空间")
        }
        guard available.uint64Value >= bytes else {
            throw NativeUpdateError.message("磁盘空间不足，无法下载更新。请释放空间后重试。")
        }
    }

    public static func writeDataAtomically(_ data: Data, to url: URL, mode: Int = 0o600) throws {
        let dir = url.deletingLastPathComponent()
        try ensurePrivateDirectory(dir)
        let tmp = dir.appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString.lowercased()).tmp")
        try data.write(to: tmp, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: tmp.path)
        if rename(tmp.path, url.path) != 0 {
            try? FileManager.default.removeItem(at: tmp)
            throw NativeUpdateError.message("无法原子写入更新状态文件")
        }
    }

    public static func writeJSONAtomically<T: Encodable>(_ value: T, to url: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(value)
        try writeDataAtomically(data, to: url)
    }

    public static func readJSON<T: Decodable>(_ type: T.Type, from url: URL) throws -> T {
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        if let size = attrs[.size] as? NSNumber, size.uint64Value > 65_536 {
            throw NativeUpdateError.message("更新记录过大")
        }
        let data = try Data(contentsOf: url)
        guard data.count <= 65_536 else {
            throw NativeUpdateError.message("更新记录过大")
        }
        return try JSONDecoder().decode(T.self, from: data)
    }

    public static func sha256Hex(ofFile url: URL, expectedSize: UInt64? = nil) throws -> (size: UInt64, sha256: String) {
        var statBuf = stat()
        guard lstat(url.path, &statBuf) == 0, (statBuf.st_mode & S_IFMT) == S_IFREG else {
            throw NativeUpdateError.message("更新包不是普通文件")
        }
        let fileSize = UInt64(statBuf.st_size)
        if let expectedSize, fileSize != expectedSize {
            throw NativeUpdateError.invalidPackage("更新包大小不匹配")
        }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        var total: UInt64 = 0
        while true {
            try Task.checkCancellation()
            let chunk = try handle.read(upToCount: 64 * 1024) ?? Data()
            if chunk.isEmpty { break }
            hasher.update(data: chunk)
            total += UInt64(chunk.count)
            if total > UpdateLimits.maximumPackageBytes {
                throw NativeUpdateError.message("更新包超过大小限制")
            }
        }
        if let expectedSize, total != expectedSize {
            throw NativeUpdateError.invalidPackage("更新包大小不匹配")
        }
        let hex = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        return (total, hex)
    }

    public static func sha256Hex(of data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    @discardableResult
    public static func runCommand(_ executable: String, _ arguments: [String]) throws -> (stdout: String, stderr: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe
        try Task.checkCancellation()
        try process.run()
        let group = DispatchGroup()
        let errorOutput = Mutex(Data())
        DispatchQueue.global(qos: .utility).async(group: group) {
            let data = errPipe.fileHandleForReading.readDataToEndOfFile()
            errorOutput.withLock { $0 = data }
        }
        let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        group.wait()
        try Task.checkCancellation()
        let stdout = String(data: outData, encoding: .utf8) ?? ""
        let stderr = errorOutput.withLock { String(decoding: $0, as: UTF8.self) }
        guard process.terminationStatus == 0 else {
            let detail = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            throw NativeUpdateError.commandFailed(status: process.terminationStatus, detail: String(detail.prefix(360)))
        }
        return (stdout, stderr)
    }

    public static func signatureRequirement(forBundle bundle: URL) throws -> String {
        _ = try runCommand("/usr/bin/codesign", ["--verify", "--deep", "--strict", bundle.path])
        let output = try runCommand("/usr/bin/codesign", ["-dr", "-", bundle.path])
        let combined = output.stdout + "\n" + output.stderr
        guard let line = combined.split(whereSeparator: \.isNewline)
            .first(where: { $0.hasPrefix("designated => ") }) else {
            throw NativeUpdateError.message("应用缺少签名要求")
        }
        let requirement = String(line.dropFirst("designated => ".count))
        guard requirement.contains("certificate"), requirement.contains("com.deskfuse.app") else {
            throw NativeUpdateError.message("自动安装需要稳定的应用签名身份")
        }
        return requirement
    }

    public static func verifyBundle(
        _ bundle: URL,
        release: ReleaseVersion,
        expectedChannel: UpdateChannel? = nil,
        requirement: String,
        architecture: UpdateArchitecture = .current,
        skipCodesign: Bool = false
    ) throws {
        let installed = try ReleaseVersion.read(fromBundle: bundle)
        guard installed == release else {
            throw NativeUpdateError.message("应用版本与发布清单不一致")
        }
        if let expectedChannel {
            let actualChannel = UpdateChannel.read(fromBundle: bundle)
            guard actualChannel == expectedChannel else {
                throw NativeUpdateError.message("更新包与本机发行通道不一致")
            }
        }
        let identifier = try bundleIdentifier(inBundle: bundle)
        guard identifier == NativeAppIdentity.productionBundleID else {
            throw NativeUpdateError.message("应用标识不一致")
        }
        let exeName = try executableName(inBundle: bundle)
        let exeURL = bundle.appendingPathComponent("Contents/MacOS").appendingPathComponent(exeName)
        guard FileManager.default.isExecutableFile(atPath: exeURL.path) else {
            throw NativeUpdateError.message("更新包缺少可执行主程序")
        }
        if !skipCodesign {
            do {
                _ = try runCommand("/usr/bin/codesign", ["--verify", "--deep", "--strict", "-R", "=\(requirement)", bundle.path])
            } catch NativeUpdateError.commandFailed {
                let message = expectedChannel == .lan
                    ? "对方的安装包签名与本机不一致，无法通过局域网更新，请手动安装一次"
                    : "安装包签名未通过本机签名要求验证，请手动安装"
                throw NativeUpdateError.invalidPackage(message)
            }
            let archOutput = try runCommand("/usr/bin/lipo", ["-archs", exeURL.path])
            let archs = archOutput.stdout.split(whereSeparator: \.isWhitespace).map(String.init)
            guard archs.contains(architecture.rawValue) else {
                throw NativeUpdateError.message("更新应用架构不兼容")
            }
        }
    }

    public static func journalPaths(
        updateRoot: URL,
        journal: UpdateInstallJournal
    ) throws -> (stage: URL, previous: URL, candidate: URL) {
        let target = URL(fileURLWithPath: journal.target)
        guard target.path.hasPrefix("/"),
              target.pathExtension == "app",
              !target.lastPathComponent.isEmpty else {
            throw NativeUpdateError.message("安装目标无效")
        }
        let parent = target.deletingLastPathComponent()
        let id = journal.status.transactionID
        return (
            updateRoot.appendingPathComponent("install-\(id)", isDirectory: true),
            parent.appendingPathComponent(".DeskFuse-previous-\(id).app", isDirectory: true),
            parent.appendingPathComponent(".DeskFuse-next-\(id).app", isDirectory: true)
        )
    }

    // MARK: - Self-Test Bridge (compatible with both v1 deskfuse-update-helper and native v2 DeskFuseUpdateHelper)

    public enum SelfTestOutcome: Equatable, Sendable {
        case notRequested
        case acknowledged(transactionID: String, updateRoot: URL)
        case failed(String)
    }

    /// Handles `--update-self-test <transaction_id>` at process startup before any UI launches.
    /// Searches both v1 (`~/Library/Application Support/DeskFuse/updates`) and v2
    /// (`~/Library/Application Support/DeskFuse-v2/updates`) roots so an already-shipped v1
    /// `deskfuse-update-helper` upgrading in place to native v2 receives the exact JSON
    /// acknowledgement it expects.
    public static func handleSelfTestIfRequested(
        arguments: [String] = CommandLine.arguments,
        bundleOverride: URL? = nil,
        rootsOverride: [URL]? = nil,
        skipCodesignForTesting: Bool = false
    ) -> SelfTestOutcome {
        guard let index = arguments.firstIndex(of: "--update-self-test") else {
            return .notRequested
        }
        guard index + 1 < arguments.count else {
            return .failed("缺少更新自检事务 ID")
        }
        let transactionID = arguments[index + 1].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard UUID(uuidString: transactionID) != nil else {
            return .failed("更新自检事务 ID 格式无效")
        }
        let roots = rootsOverride ?? [v1UpdateRoot(), v2UpdateRoot()]
        do {
            let bundle = try bundleOverride?.resolvingSymlinksInPath() ?? currentBundle()
            var lastError = "未找到匹配的更新自检事务"
            for root in roots {
                let journalURL = root.appendingPathComponent("install.json")
                guard FileManager.default.fileExists(atPath: journalURL.path) else { continue }
                let rawJournalData = try Data(contentsOf: journalURL)
                let journal = try JSONDecoder().decode(UpdateInstallJournal.self, from: rawJournalData)
                guard journal.status.transactionID.lowercased() == transactionID else { continue }
                guard journal.phase == .replaced else {
                    lastError = "启动自检事务不在已替换阶段"
                    continue
                }
                let expectedTarget = URL(fileURLWithPath: journal.target).resolvingSymlinksInPath()
                guard bundle == expectedTarget else {
                    lastError = "当前启动路径与更新目标不一致"
                    continue
                }
                let (stage, _, _) = try journalPaths(updateRoot: root, journal: journal)
                let reqURL = stage.appendingPathComponent("requirement.txt")
                let requirement = try String(contentsOf: reqURL, encoding: .utf8)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                try verifyBundle(
                    bundle,
                    release: journal.status.release,
                    expectedChannel: nil,
                    requirement: requirement,
                    skipCodesign: skipCodesignForTesting
                )
                // Preserve exact raw `status` JSON object from `install.json` so v1 Rust
                // `serde_json` equality (`confirmed == journal.status`) matches byte-for-field.
                let ackBytes: Data
                if let obj = try JSONSerialization.jsonObject(with: rawJournalData) as? [String: Any],
                   let statusObj = obj["status"] {
                    ackBytes = try JSONSerialization.data(withJSONObject: statusObj, options: [.sortedKeys])
                } else {
                    let encoder = JSONEncoder()
                    encoder.outputFormatting = [.sortedKeys]
                    ackBytes = try encoder.encode(journal.status)
                }
                try writeDataAtomically(ackBytes, to: stage.appendingPathComponent("self-test.json"))
                return .acknowledged(transactionID: transactionID, updateRoot: root)
            }
            return .failed(lastError)
        } catch {
            return .failed(error.localizedDescription)
        }
    }

    // MARK: - Self-Packaging for Peer LAN Updates

    public static func packageRunningApp(
        bundle: URL? = nil,
        destination: URL? = nil,
        architecture: UpdateArchitecture = .current,
        skipCodesignForTesting: Bool = false
    ) throws -> (offer: PeerUpdateOffer, zipURL: URL) {
        let appBundle = try bundle?.resolvingSymlinksInPath() ?? currentBundle()
        let channel = UpdateChannel.read(fromBundle: appBundle)
        guard channel.allowsPeerSharing else {
            throw NativeUpdateError.message("该发行版不会把本机应用打包给局域网设备")
        }
        let release = try ReleaseVersion.read(fromBundle: appBundle)
        if !skipCodesignForTesting {
            _ = try signatureRequirement(forBundle: appBundle)
        }
        let dest = destination ?? v2UpdateRoot().appendingPathComponent("self-package", isDirectory: true)
        try ensurePrivateDirectory(dest)

        let fileName = architecture.peerZipFileName
        let zipURL = dest.appendingPathComponent(fileName)
        let tmpURL = dest.appendingPathComponent("\(fileName).part")
        try? FileManager.default.removeItem(at: tmpURL)
        defer { try? FileManager.default.removeItem(at: tmpURL) }
        let working = dest.appendingPathComponent("bundle.part", isDirectory: true)
        var packageSource = appBundle
        defer { if packageSource != appBundle { try? FileManager.default.removeItem(at: working) } }
        if appBundle.lastPathComponent != packagedAppName {
            try ensurePrivateDirectory(working)
            packageSource = working.appendingPathComponent(packagedAppName, isDirectory: true)
            _ = try runCommand("/usr/bin/ditto", [appBundle.path, packageSource.path])
        }
        _ = try runCommand("/usr/bin/ditto", ["-c", "-k", "--sequesterRsrc", "--keepParent", packageSource.path, tmpURL.path])
        let digest = try sha256Hex(ofFile: tmpURL)
        guard digest.size > 0, digest.size <= UpdateLimits.maximumPackageBytes else {
            try? FileManager.default.removeItem(at: tmpURL)
            throw NativeUpdateError.message("本机更新包大小无效")
        }
        let offer = PeerUpdateOffer(
            channel: channel,
            release: release,
            architecture: architecture,
            fileName: fileName,
            size: digest.size,
            sha256: digest.sha256
        )
        try offer.validate()
        guard rename(tmpURL.path, zipURL.path) == 0 else {
            throw NativeUpdateError.message("无法保存本机更新包")
        }
        return (offer, zipURL)
    }

    // MARK: - Staging & Launching Helper

    public static func extractAppZip(_ zipURL: URL, to stage: URL) throws -> URL {
        let listing = try runCommand("/usr/bin/unzip", ["-Z", "-1", zipURL.path])
        let entries = listing.stdout.split(whereSeparator: \.isNewline).map(String.init)
        guard !entries.isEmpty, entries.allSatisfy({ entry in
            !entry.hasPrefix("/")
            && !entry.split(separator: "/").contains("..")
            && (entry.hasPrefix("\(packagedAppName)/") || entry.hasPrefix("__MACOSX/"))
        }) else {
            throw NativeUpdateError.message("更新压缩包包含无效路径")
        }
        _ = try runCommand("/usr/bin/ditto", ["-x", "-k", zipURL.path, stage.path])
        let app = stage.appendingPathComponent(packagedAppName, isDirectory: true)
        var statBuf = stat()
        guard lstat(app.path, &statBuf) == 0, (statBuf.st_mode & S_IFMT) == S_IFDIR else {
            throw NativeUpdateError.message("更新包中的应用不是普通目录")
        }
        return app
    }

    public static func stageAppZip(
        payload: URL,
        release: ReleaseVersion,
        expectedChannel: UpdateChannel,
        status: UpdateTransactionStatus,
        targetBundle: URL? = nil,
        updateRoot: URL? = nil,
        helperSourceOverride: URL? = nil,
        skipApplicationLocationCheck: Bool = false,
        skipCodesignForTesting: Bool = false
    ) throws -> UpdateInstallJournal {
        let root = updateRoot ?? v2UpdateRoot()
        let lockFD = try acquireLock(updateRoot: root)
        defer { close(lockFD) }
        let journalURL = root.appendingPathComponent("install.json")
        if let existing = try? readJSON(UpdateInstallJournal.self, from: journalURL),
           existing.phase == .prepared || existing.phase == .backedUp || existing.phase == .replaced {
            throw NativeUpdateError.message("上一次更新仍在进行")
        }
        guard status.release == release,
              status.artifact.kind == "macos_app_zip",
              UpdateChecksum.isSafePackageFileName(status.artifact.fileName) else {
            throw NativeUpdateError.message("安装任务不匹配")
        }
        guard status.artifact.size > 0, status.artifact.size <= UpdateLimits.maximumPackageBytes else {
            throw NativeUpdateError.invalidPackage("更新包大小无效")
        }
        let target = try targetBundle?.resolvingSymlinksInPath() ?? currentBundle()
        if !skipApplicationLocationCheck {
            if target.path.hasPrefix("/Volumes/") {
                throw NativeUpdateError.message("请先将 DeskFuse 拖入应用程序目录，磁盘映像内无法自动安装")
            }
            guard isApplicationLocation(target) else {
                throw NativeUpdateError.message("请先把 DeskFuse 安装到应用程序目录，当前目录不能自动更新")
            }
        }
        let currentChannel = UpdateChannel.read(fromBundle: target)
        guard currentChannel == expectedChannel else {
            throw NativeUpdateError.message("更新通道与本机发行版不一致")
        }
        let installed = try ReleaseVersion.read(fromBundle: target)
        guard release.isNewer(than: installed) else {
            throw NativeUpdateError.message("更新版本不高于已安装版本")
        }
        let requirement = skipCodesignForTesting ? "test-requirement" : try signatureRequirement(forBundle: target)

        var stagedStatus = status
        stagedStatus.phase = "Staged"
        let journal = UpdateInstallJournal(
            status: stagedStatus,
            target: target.path,
            phase: .prepared,
            parentPID: UInt32(getpid()),
            failure: nil
        )
        let (stage, _, candidate) = try journalPaths(updateRoot: root, journal: journal)
        guard !FileManager.default.fileExists(atPath: stage.path),
              !FileManager.default.fileExists(atPath: candidate.path) else {
            throw NativeUpdateError.message("更新暂存目录已存在")
        }
        try ensurePrivateDirectory(stage)

        do {
            try writeJSONAtomically(journal, to: journalURL)
            let stagedZip = stage.appendingPathComponent(status.artifact.fileName)
            try FileManager.default.copyItem(at: payload, to: stagedZip)
            let stagedDigest = try sha256Hex(ofFile: stagedZip, expectedSize: status.artifact.size)
            guard stagedDigest.sha256 == status.artifact.sha256 else {
                throw NativeUpdateError.invalidPackage("暂存更新包校验失败")
            }
            try writeJSONAtomically(
                InstallSource(sha256: status.artifact.sha256, fileName: status.artifact.fileName),
                to: stage.appendingPathComponent(installSourceFileName)
            )
            let extractedApp = try extractAppZip(stagedZip, to: stage)
            // Validate bundle metadata before touching `/Applications`, then run full deep
            // codesign verification on the final staged `candidate` right after copying.
            try verifyBundle(
                extractedApp,
                release: release,
                expectedChannel: expectedChannel,
                requirement: requirement,
                skipCodesign: true
            )
            do {
                _ = try runCommand("/usr/bin/ditto", [extractedApp.path, candidate.path])
            } catch let NativeUpdateError.commandFailed(_, detail) {
                let lower = detail.lowercased()
                if lower.contains("operation not permitted") || lower.contains("permission denied") {
                    throw NativeUpdateError.message("没有权限写入「应用程序」目录，请在“系统设置 → 隐私与安全性 → App 管理”中允许 DeskFuse，或手动安装一次")
                }
                throw NativeUpdateError.commandFailed(status: 1, detail: detail)
            }
            _ = try? runCommand("/usr/bin/xattr", ["-dr", "com.apple.quarantine", candidate.path])
            try verifyBundle(
                candidate,
                release: release,
                expectedChannel: expectedChannel,
                requirement: requirement,
                skipCodesign: skipCodesignForTesting
            )
            try writeDataAtomically(Data(requirement.utf8), to: stage.appendingPathComponent("requirement.txt"))
            let helperSource = helperSourceOverride ?? target.appendingPathComponent("Contents/Helpers/DeskFuseUpdateHelper")
            guard FileManager.default.isExecutableFile(atPath: helperSource.path) else {
                throw NativeUpdateError.message("缺少外部更新助手 DeskFuseUpdateHelper")
            }
            let helperDest = stage.appendingPathComponent("DeskFuseUpdateHelper")
            try FileManager.default.copyItem(at: helperSource, to: helperDest)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: helperDest.path)
            return journal
        } catch {
            try? FileManager.default.removeItem(at: candidate)
            try? FileManager.default.removeItem(at: stage)
            if let current = try? readJSON(UpdateInstallJournal.self, from: journalURL),
               current.status.transactionID == status.transactionID {
                try? FileManager.default.removeItem(at: journalURL)
            }
            throw error
        }
    }

    public static func launchHelper(
        updateRoot: URL = v2UpdateRoot(),
        onExit: (@Sendable (Process) -> Void)? = nil
    ) throws -> Process {
        let journal = try readJSON(UpdateInstallJournal.self, from: updateRoot.appendingPathComponent("install.json"))
        let (stage, _, _) = try journalPaths(updateRoot: updateRoot, journal: journal)
        let helper = stage.appendingPathComponent("DeskFuseUpdateHelper")
        guard FileManager.default.isExecutableFile(atPath: helper.path) else {
            throw NativeUpdateError.message("更新助手不可执行")
        }
        let process = Process()
        process.executableURL = helper
        process.arguments = ["--update-root", updateRoot.path]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        process.terminationHandler = onExit
        try process.run()
        return process
    }

    // MARK: - Quarantine & Startup Recovery

    public static func quarantinedReleaseIDs(updateRoot: URL = v2UpdateRoot()) -> Set<String> {
        let url = updateRoot.appendingPathComponent("quarantined.json")
        guard let list = try? readJSON([String].self, from: url) else { return [] }
        return Set(list.map { $0.lowercased() })
    }

    public static func isQuarantined(_ releaseID: String, updateRoot: URL = v2UpdateRoot()) -> Bool {
        quarantinedReleaseIDs(updateRoot: updateRoot).contains(releaseID.lowercased())
    }

    public static func quarantineRelease(_ releaseID: String, updateRoot: URL = v2UpdateRoot()) throws {
        var set = quarantinedReleaseIDs(updateRoot: updateRoot)
        set.insert(releaseID.lowercased())
        try writeJSONAtomically(Array(set).sorted(), to: updateRoot.appendingPathComponent("quarantined.json"))
    }

    public static func acquireLock(updateRoot: URL) throws -> Int32 {
        try ensurePrivateDirectory(updateRoot)
        let lockURL = updateRoot.appendingPathComponent("installer.lock")
        let fd = open(lockURL.path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard fd >= 0 else {
            throw NativeUpdateError.message("无法打开更新锁文件")
        }
        if flock(fd, LOCK_EX | LOCK_NB) != 0 {
            let busy = errno == EWOULDBLOCK
            close(fd)
            throw NativeUpdateError.message(busy ? "上一次更新仍在进行" : "无法取得更新安装锁")
        }
        return fd
    }

    public static func rollback(
        updateRoot: URL,
        journal: inout UpdateInstallJournal,
        failure: any Error
    ) throws {
        let (stage, previous, candidate) = try journalPaths(updateRoot: updateRoot, journal: journal)
        let target = URL(fileURLWithPath: journal.target)
        let fm = FileManager.default
        let movedOriginal = fm.fileExists(atPath: previous.path) &&
            (journal.phase != .prepared || !fm.fileExists(atPath: target.path))
        if !movedOriginal, journal.phase == .backedUp || journal.phase == .replaced {
            throw NativeUpdateError.message("找不到原版本的备份，无法自动恢复，请手动安装")
        }
        if movedOriginal {
            if fm.fileExists(atPath: target.path) {
                try fm.removeItem(at: target)
            }
            try fm.moveItem(at: previous, to: target)
        }
        journal.failure = failure.localizedDescription
        journal.phase = movedOriginal ? .rolledBack : .failed
        journal.status.phase = movedOriginal ? "Cancelled" : "Failed"
        try writeJSONAtomically(journal, to: updateRoot.appendingPathComponent("install.json"))
        if let error = failure as? NativeUpdateError, error.invalidatesRelease {
            try quarantineRelease(journal.status.release.releaseID, updateRoot: updateRoot)
        }
        try? fm.removeItem(at: candidate)
        try? fm.removeItem(at: stage)
    }

    private struct HelperFailure: Codable {
        let transactionID: String
        let message: String
    }

    public static func recordHelperFailure(_ message: String, transactionID: String, updateRoot: URL) throws {
        try writeJSONAtomically(HelperFailure(transactionID: transactionID, message: message),
                                to: updateRoot.appendingPathComponent("helper-failure.json"))
    }

    public enum InstallResult: Equatable, Sendable {
        case installed(ReleaseVersion)
        case rolledBack(String)
        case failed(String)

        public var successNotice: String? {
            guard case let .installed(release) = self else { return nil }
            return "已更新到 DeskFuse \(release.displayLabel)"
        }

        public var failureNotice: String? {
            switch self {
            case .installed: nil
            case let .rolledBack(message): "更新未完成，已恢复原版本：\(message)"
            case let .failed(message): "更新失败：\(message)"
            }
        }
    }

    public static func recover(
        updateRoot: URL = v2UpdateRoot(),
        currentBundleOverride: URL? = nil
    ) -> InstallResult? {
        let fm = FileManager.default
        guard fm.fileExists(atPath: updateRoot.path) else { return nil }
        guard let lockFD = try? acquireLock(updateRoot: updateRoot) else {
            return .failed("安装器尚未结束，请稍后重试")
        }
        defer { close(lockFD) }
        let cacheDirs = ["peer-packages", "downloads", "self-package"].map {
            updateRoot.appendingPathComponent($0, isDirectory: true)
        }
        for directory in [updateRoot] + cacheDirs {
            guard let items = try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) else { continue }
            for item in items where item.pathExtension == "part" ||
                (directory != updateRoot && (item.pathExtension == "zip" || item.lastPathComponent == "artifact.json")) {
                try? fm.removeItem(at: item)
            }
        }

        let running: ReleaseVersion? = {
            if let bundle = try? currentBundleOverride ?? currentBundle() {
                return try? ReleaseVersion.read(fromBundle: bundle)
            }
            return nil
        }()
        let pendingURL = updateRoot.appendingPathComponent("rollback-quarantine.json")
        var pending = (try? readJSON([ReleaseVersion].self, from: pendingURL)) ?? []
        var quarantined = quarantinedReleaseIDs(updateRoot: updateRoot)
        let quarantineURL = updateRoot.appendingPathComponent("quarantined.json")
        if let running {
            let superseded = pending.filter { running.supersedes($0) }
            if !superseded.isEmpty {
                quarantined.subtract(superseded.map { $0.releaseID.lowercased() })
                pending.removeAll { running.supersedes($0) }
                do {
                    try writeJSONAtomically(Array(quarantined).sorted(), to: quarantineURL)
                    try writeJSONAtomically(pending, to: pendingURL)
                } catch { return .failed("无法更新版本隔离记录：\(error.localizedDescription)") }
            }
        }

        let journalURL = updateRoot.appendingPathComponent("install.json")
        let helperFailureURL = updateRoot.appendingPathComponent("helper-failure.json")
        guard fm.fileExists(atPath: journalURL.path) else { return nil }
        guard var journal = try? readJSON(UpdateInstallJournal.self, from: journalURL) else {
            return .failed("无法读取上次安装记录，请手动安装或联系反馈")
        }
        if journal.phase == .prepared || journal.phase == .backedUp || journal.phase == .replaced {
            let failure = try? readJSON(HelperFailure.self, from: helperFailureURL)
            let message = failure?.transactionID == journal.status.transactionID
                ? failure?.message ?? "上次安装未完成" : journal.failure ?? "上次安装未完成"
            do { try rollback(updateRoot: updateRoot, journal: &journal, failure: NativeUpdateError.message(message)) }
            catch { return .failed("\(message)；无法恢复原版本：\(error.localizedDescription)") }
        }
        try? fm.removeItem(at: helperFailureURL)
        let release = journal.status.release
        let releaseID = release.releaseID.lowercased()
        if (journal.phase == .rolledBack || journal.phase == .failed), let running, running.supersedes(journal.status.release) {
            if quarantined.remove(releaseID) != nil {
                try? writeJSONAtomically(Array(quarantined).sorted(), to: quarantineURL)
            }
            try? fm.removeItem(at: journalURL)
            return nil
        }
        switch journal.phase {
        case .committed:
            guard running == journal.status.release else { return nil }
            try? fm.removeItem(at: journalURL)
            return .installed(journal.status.release)
        case .rolledBack:
            do {
                if quarantined.contains(releaseID), !pending.contains(where: { $0.releaseID.lowercased() == releaseID }) {
                    pending.append(release)
                    try writeJSONAtomically(pending, to: pendingURL)
                }
                try fm.removeItem(at: journalURL)
            } catch { return .failed("无法保存回滚结果：\(error.localizedDescription)") }
            return .rolledBack(journal.failure ?? "新版未能安装")
        case .failed:
            try? fm.removeItem(at: journalURL)
            return .failed(journal.failure ?? "安装未完成")
        default:
            return nil
        }
    }

    public static func discardPreparedInstall(_ journal: UpdateInstallJournal, updateRoot: URL = v2UpdateRoot()) throws {
        let lockFD = try acquireLock(updateRoot: updateRoot)
        defer { close(lockFD) }
        let journalURL = updateRoot.appendingPathComponent("install.json")
        let current = try readJSON(UpdateInstallJournal.self, from: journalURL)
        guard current.status.transactionID == journal.status.transactionID, current.phase == .prepared else { return }
        let (stage, _, candidate) = try journalPaths(updateRoot: updateRoot, journal: current)
        try FileManager.default.removeItem(at: candidate)
        try FileManager.default.removeItem(at: stage)
        try FileManager.default.removeItem(at: journalURL)
    }
}
