import Darwin
import DeskFuseAppSupport
import DeskFuseCore
import Foundation

/// Out-of-process macOS app replacement helper bundled at
/// `Contents/Helpers/DeskFuseUpdateHelper` and copied to the staging directory
/// before the parent app exits.
///
/// Protocol:
/// 1. Lock `<updateRoot>/installer.lock`, read `install.json` (`phase == Prepared`).
/// 2. Wait up to 60s for `parent_pid` to exit.
/// 3. Re-verify target signature requirement and staged candidate bundle.
/// 4. Atomically move `target` -> `.DeskFuse-previous-<id>.app` and
///    `.DeskFuse-next-<id>.app` -> `target`.
/// 5. Spawn `<target>/Contents/MacOS/<CFBundleExecutable> --update-self-test <id>`
///    and verify exit status 0 + `stage/self-test.json` matches `journal.status`.
/// 6. Commit or restore the original, recording the actual outcome.
/// 7. Relaunch the installed bundle if the parent has exited.
private func runUpdateHelper() -> Int32 {
    let args = CommandLine.arguments
    let updateRoot: URL
    if let idx = args.firstIndex(of: "--update-root"), idx + 1 < args.count {
        updateRoot = URL(fileURLWithPath: args[idx + 1], isDirectory: true)
    } else {
        updateRoot = NativeUpdateInstaller.v2UpdateRoot()
    }
    #if DEBUG
    let skipCodesign = args.contains("--skip-codesign-for-testing")
    #else
    let skipCodesign = false
    #endif
    let skipRelaunch = args.contains("--no-relaunch")
    let journalURL = updateRoot.appendingPathComponent("install.json")
    guard let proposed = try? NativeUpdateInstaller.readJSON(UpdateInstallJournal.self, from: journalURL),
          proposed.phase == .prepared else { return 1 }

    func recordFailure(_ message: String, transactionID: String) {
        do {
            try NativeUpdateInstaller.recordHelperFailure(message, transactionID: transactionID, updateRoot: updateRoot)
        } catch {
            FileHandle.standardError.write(Data("\(message)：\(error.localizedDescription)\n".utf8))
        }
    }

    let lockFD: Int32
    do {
        lockFD = try NativeUpdateInstaller.acquireLock(updateRoot: updateRoot)
    } catch {
        recordFailure("无法取得更新安装锁：\(error.localizedDescription)", transactionID: proposed.status.transactionID)
        return 1
    }
    var lockReleased = false
    defer {
        if !lockReleased { close(lockFD) }
    }

    guard var journal = try? NativeUpdateInstaller.readJSON(UpdateInstallJournal.self, from: journalURL),
          journal.status.transactionID == proposed.status.transactionID,
          journal.phase == .prepared else {
        return 1
    }
    let paths: (stage: URL, previous: URL, candidate: URL)
    do {
        paths = try NativeUpdateInstaller.journalPaths(updateRoot: updateRoot, journal: journal)
    } catch {
        recordFailure(error.localizedDescription, transactionID: journal.status.transactionID)
        return 1
    }
    let (stage, previous, candidate) = paths
    let target = URL(fileURLWithPath: journal.target)

    // Wait for parent app exit (up to 60 seconds).
    let waitDeadline = ContinuousClock.now + .seconds(UpdateLimits.parentExitTimeoutSeconds)
    while journal.parentPID > 0 && (kill(pid_t(journal.parentPID), 0) == 0 || errno == EPERM) {
        if ContinuousClock.now >= waitDeadline {
            let failure = NativeUpdateError.message("DeskFuse 未能及时退出，请先退出后再重试更新")
            do { try NativeUpdateInstaller.rollback(updateRoot: updateRoot, journal: &journal, failure: failure) }
            catch { recordFailure(failure.localizedDescription, transactionID: journal.status.transactionID) }
            return 1
        }
        Thread.sleep(forTimeInterval: 0.1)
    }

    let fm = FileManager.default
    var failureMessage: String?

    do {
        let requirement = try String(
            contentsOf: stage.appendingPathComponent("requirement.txt"),
            encoding: .utf8
        ).trimmingCharacters(in: .whitespacesAndNewlines)

        if !skipCodesign {
            let currentReq = try NativeUpdateInstaller.signatureRequirement(forBundle: target)
            guard currentReq == requirement else {
                throw NativeUpdateError.message("原应用签名已变化")
            }
        }
        try NativeUpdateInstaller.verifyBundle(
            candidate,
            release: journal.status.release,
            expectedChannel: UpdateChannel.read(fromBundle: target),
            requirement: requirement,
            skipCodesign: skipCodesign
        )

        // Step 1: Move existing bundle to backup.
        try fm.moveItem(at: target, to: previous)
        journal.phase = .backedUp
        try NativeUpdateInstaller.writeJSONAtomically(journal, to: journalURL)

        // Step 2: Move staged candidate into target path.
        try fm.moveItem(at: candidate, to: target)
        _ = try? NativeUpdateInstaller.runCommand("/usr/bin/xattr", ["-dr", "com.apple.quarantine", target.path])
        journal.phase = .replaced
        try NativeUpdateInstaller.writeJSONAtomically(journal, to: journalURL)

        // Step 3: Run new bundle self-test.
        let exeName = try NativeUpdateInstaller.executableName(inBundle: target)
        let exeURL = target.appendingPathComponent("Contents/MacOS").appendingPathComponent(exeName)
        let selfTest = Process()
        selfTest.executableURL = exeURL
        var testArgs = ["--update-self-test", journal.status.transactionID]
        #if DEBUG
        if skipCodesign {
            testArgs.append("--skip-codesign-for-testing")
        }
        #endif
        selfTest.arguments = testArgs
        let errPipe = Pipe()
        selfTest.standardInput = FileHandle.nullDevice
        selfTest.standardOutput = FileHandle.nullDevice
        selfTest.standardError = errPipe
        try selfTest.run()
        let errOutput = Mutex(Data())
        let errGroup = DispatchGroup()
        DispatchQueue.global(qos: .utility).async(group: errGroup) {
            let data = errPipe.fileHandleForReading.readDataToEndOfFile()
            errOutput.withLock { $0 = data }
        }

        let selfTestDeadline = ContinuousClock.now + .seconds(UpdateLimits.selfTestTimeoutSeconds)
        while selfTest.isRunning {
            if ContinuousClock.now >= selfTestDeadline {
                selfTest.terminate()
                Thread.sleep(forTimeInterval: 0.2)
                if selfTest.isRunning {
                    kill(selfTest.processIdentifier, SIGKILL)
                }
                selfTest.waitUntilExit()
                _ = errGroup.wait(timeout: .now() + .seconds(2))
                throw NativeUpdateError.invalidPackage("新版启动自检超时")
            }
            Thread.sleep(forTimeInterval: 0.1)
        }
        _ = errGroup.wait(timeout: .now() + .seconds(2))
        guard selfTest.terminationStatus == 0 else {
            let rawDetail = errOutput.withLock { String(decoding: $0, as: UTF8.self) }
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let cleaned = rawDetail.replacingOccurrences(of: "DeskFuse update self-test failed: ", with: "")
            let detail = String(cleaned.prefix(240))
            throw NativeUpdateError.invalidPackage(detail.isEmpty ? "新版启动自检失败" : "新版启动自检失败：\(detail)")
        }
        let confirmed: UpdateTransactionStatus
        do {
            confirmed = try NativeUpdateInstaller.readJSON(UpdateTransactionStatus.self, from: stage.appendingPathComponent("self-test.json"))
        } catch is DecodingError {
            throw NativeUpdateError.invalidPackage("新版启动确认无效")
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            throw NativeUpdateError.invalidPackage("新版启动自检没有返回确认")
        }
        guard confirmed == journal.status else {
            throw NativeUpdateError.invalidPackage("新版启动确认不匹配")
        }

        // Step 4: Commit.
        journal.phase = .committed
        journal.status.phase = "Complete"
        try NativeUpdateInstaller.writeJSONAtomically(journal, to: journalURL)
        try? fm.removeItem(at: previous)
        try? fm.removeItem(at: stage)
    } catch {
        failureMessage = error.localizedDescription
        do { try NativeUpdateInstaller.rollback(updateRoot: updateRoot, journal: &journal, failure: error) }
        catch {
            recordFailure("\(failureMessage ?? "安装失败")；恢复原版本失败：\(error.localizedDescription)",
                          transactionID: journal.status.transactionID)
        }
    }

    close(lockFD)
    lockReleased = true

    if !skipRelaunch {
        let open = Process()
        open.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        open.arguments = failureMessage == nil
            ? ["-n", target.path, "--args", "--updated-launch"]
            : ["-n", target.path]
        open.standardInput = FileHandle.nullDevice
        open.standardOutput = FileHandle.nullDevice
        open.standardError = FileHandle.nullDevice
        var launchedViaOpen = false
        do {
            try open.run()
            open.waitUntilExit()
            launchedViaOpen = open.terminationStatus == 0
        } catch {
            launchedViaOpen = false
        }
        if !launchedViaOpen, let exeName = try? NativeUpdateInstaller.executableName(inBundle: target) {
            let exeURL = target.appendingPathComponent("Contents/MacOS").appendingPathComponent(exeName)
            let relaunch = Process()
            relaunch.executableURL = exeURL
            relaunch.arguments = failureMessage == nil ? ["--updated-launch"] : []
            relaunch.standardInput = FileHandle.nullDevice
            relaunch.standardOutput = FileHandle.nullDevice
            relaunch.standardError = FileHandle.nullDevice
            do { try relaunch.run() }
            catch { recordFailure("无法重新打开 DeskFuse：\(error.localizedDescription)", transactionID: journal.status.transactionID) }
        }
    }

    return failureMessage == nil ? 0 : 1
}

exit(runUpdateHelper())
