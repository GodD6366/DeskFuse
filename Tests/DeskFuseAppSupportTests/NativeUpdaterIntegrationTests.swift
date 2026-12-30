@testable import DeskFuseAppSupport
import DeskFuseCore
import Darwin
import Foundation
import Network
import Testing

@Suite("Native updater: upgrade self-test, GitHub fallback, helper rollback, and LAN peer transfer")
struct NativeUpdaterIntegrationTests {
    private static func makeTempDir(_ label: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("deskfuse-updater-\(label)-\(UUID().uuidString.lowercased())", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private static func makeMockAppBundle(
        at bundleURL: URL,
        release: ReleaseVersion,
        channel: UpdateChannel,
        executableName: String = "deskfuse-app",
        executableScript: String = "#!/bin/sh\nexit 0\n"
    ) throws {
        let fm = FileManager.default
        let contents = bundleURL.appendingPathComponent("Contents", isDirectory: true)
        let macOS = contents.appendingPathComponent("MacOS", isDirectory: true)
        let resources = contents.appendingPathComponent("Resources", isDirectory: true)
        try fm.createDirectory(at: macOS, withIntermediateDirectories: true)
        try fm.createDirectory(at: resources, withIntermediateDirectories: true)

        let exeURL = macOS.appendingPathComponent(executableName)
        try Data(executableScript.utf8).write(to: exeURL)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: exeURL.path)

        let plist: [String: Any] = [
            "CFBundleIdentifier": NativeAppIdentity.productionBundleID,
            "CFBundleExecutable": executableName,
            "CFBundleName": "DeskFuse",
            "CFBundleVersion": "\(release.buildNumber)",
            "CFBundleShortVersionString": release.version,
        ]
        let plistData = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        try plistData.write(to: contents.appendingPathComponent("Info.plist"))

        let releaseData = try JSONEncoder().encode(release)
        try releaseData.write(to: resources.appendingPathComponent("release.json"))
        try Data("\(channel.rawValue)\n".utf8).write(to: resources.appendingPathComponent("update-channel"))
    }

    private static func helperExecutableURL() throws -> URL {
        // Locate the debug-built DeskFuseUpdateHelper binary in SwiftPM's build output.
        let testBundleURL = Bundle(for: BundleAnchor.self).bundleURL
        let binDir = testBundleURL.deletingLastPathComponent()
        let candidate = binDir.appendingPathComponent("DeskFuseUpdateHelper")
        if FileManager.default.isExecutableFile(atPath: candidate.path) {
            return candidate
        }
        throw NativeUpdateError.message("DeskFuseUpdateHelper not found at \(candidate.path)")
    }

    private final class BundleAnchor {}

    @Test func upgradeSelfTestAcknowledgesExactRawStatusAndRejectsMismatches() throws {
        let temp = try Self.makeTempDir("update-selftest")
        defer { try? FileManager.default.removeItem(at: temp) }

        let updateRoot = temp.appendingPathComponent("updates", isDirectory: true)
        let otherRoot = temp.appendingPathComponent("other-updates", isDirectory: true)
        let txID = UUID().uuidString.lowercased()
        let releaseID = UUID().uuidString.lowercased()
        let release = ReleaseVersion(version: "0.9.0", buildNumber: 400, releaseID: releaseID)
        let bundle = temp.appendingPathComponent("DeskFuse.app", isDirectory: true)
        try Self.makeMockAppBundle(at: bundle, release: release, channel: .github)

        let stage = updateRoot.appendingPathComponent("install-\(txID)", isDirectory: true)
        try FileManager.default.createDirectory(at: stage, withIntermediateDirectories: true)
        try Data("designated => identifier \"com.deskfuse.app\"\n".utf8)
            .write(to: stage.appendingPathComponent("requirement.txt"))

        // Exact `InstallJournal` JSON with snake_case `UpdatePhase` ("staged").
        let journalJSON = """
        {
          "status": {
            "transaction_id": "\(txID)",
            "release": {
              "version": "0.9.0",
              "build_number": 400,
              "release_id": "\(releaseID)"
            },
            "artifact": {
              "target": "macos_arm64",
              "kind": "macos_app_zip",
              "file_name": "DeskFuse-0.9.0-arm64.zip",
              "size": 1024,
              "sha256": "\(String(repeating: "a", count: 64))",
              "minimum_os": "15.0.0"
            },
            "phase": "staged",
            "received_bytes": 1024,
            "failure": null
          },
          "target": "\(bundle.resolvingSymlinksInPath().path)",
          "phase": "Replaced",
          "parent_pid": 99999,
          "failure": null
        }
        """
        try Data(journalJSON.utf8).write(to: updateRoot.appendingPathComponent("install.json"))

        // Wrong transaction ID must fail without writing self-test.json.
        let wrongTx = NativeUpdateInstaller.handleSelfTestIfRequested(
            arguments: ["deskfuse-app", "--update-self-test", UUID().uuidString.lowercased()],
            bundleOverride: bundle,
            rootsOverride: [updateRoot, otherRoot],
            skipCodesignForTesting: true
        )
        if case .failed = wrongTx {} else { Issue.record("Expected failure for mismatched transaction ID") }
        #expect(!FileManager.default.fileExists(atPath: stage.appendingPathComponent("self-test.json").path))

        // Valid self-test acknowledges and preserves the exact snake_case phase ("staged").
        let outcome = NativeUpdateInstaller.handleSelfTestIfRequested(
            arguments: ["deskfuse-app", "--update-self-test", txID],
            bundleOverride: bundle,
            rootsOverride: [updateRoot, otherRoot],
            skipCodesignForTesting: true
        )
        #expect(outcome == .acknowledged(transactionID: txID, updateRoot: updateRoot))

        let ackData = try Data(contentsOf: stage.appendingPathComponent("self-test.json"))
        let ackStatus = try JSONDecoder().decode(UpdateTransactionStatus.self, from: ackData)
        #expect(ackStatus.transactionID == txID)
        #expect(ackStatus.phase == "staged")
        #expect(ackStatus.release == release)
        #expect(ackStatus.artifact.target == "macos_arm64")
    }

    @Test func githubClientPrefersGitHubAndFallsBackToIndependentMirror() async throws {
        let releaseID = UUID().uuidString.lowercased()
        let zipHash = String(repeating: "1", count: 64)
        let releaseBytes = Data("""
        {"version":"0.8.5","build_number":380,"release_id":"\(releaseID)"}
        """.utf8)
        let buildInfoBytes = Data("""
        {
          "release":{"version":"0.8.5","build_number":380,"release_id":"\(releaseID)"},
          "targets":[{"asset":"DeskFuse-0.8.5-arm64.zip","target":"macos-arm64","sha256":"\(zipHash)","signing":"developer-id"}]
        }
        """.utf8)
        let sumsText = """
        \(zipHash)  DeskFuse-0.8.5-arm64.zip
        \(NativeUpdateInstaller.sha256Hex(of: releaseBytes))  release.json
        \(NativeUpdateInstaller.sha256Hex(of: buildInfoBytes))  build-info.json
        """
        let feedBytes = Data("""
        [{
          "tag_name": "v0.8.5",
          "name": "DeskFuse v0.8.5 (prerelease)",
          "published_at": "2026-12-06T10:00:00Z",
          "body": "macOS 14+ · Apple Silicon\\n\\nThe app zip is not a LAN-signed manifest.\\n\\n— 2026-12-06 · 自动更新弹窗\\n\\n- 新增每 12 小时自动检查更新。",
          "draft": false,
          "html_url": "https://github.com/GodD6366/DeskFuse/releases/tag/v0.8.5",
          "assets": [
            {"name": "SHA256SUMS", "state": "uploaded", "size": 200},
            {"name": "release.json", "state": "uploaded", "size": 100},
            {"name": "build-info.json", "state": "uploaded", "size": 200},
            {"name": "DeskFuse-0.8.5-arm64.zip", "state": "uploaded", "size": 8192, "browser_download_url": "https://github.com/GodD6366/DeskFuse/releases/download/v0.8.5/DeskFuse-0.8.5-arm64.zip"}
          ]
        }]
        """.utf8)

        // Case 1: GitHub succeeds -> fallback mirror must NOT be queried.
        let primaryRequests = RequestRecorder()
        let primaryClient = NativeGitHubUpdateClient { url, _ in
            await primaryRequests.record(url.absoluteString)
            if url.host == "api.github.com" { return feedBytes }
            if url.host == "github.com" {
                switch url.lastPathComponent {
                case "SHA256SUMS": return Data(sumsText.utf8)
                case "release.json": return releaseBytes
                case "build-info.json": return buildInfoBytes
                default: throw NativeUpdateError.message("unexpected asset")
                }
            }
            throw NativeUpdateError.message("mirror should not be touched when GitHub works")
        }
        let primaryOffer = try #require(await primaryClient.checkLatest(architecture: .arm64))
        #expect(primaryOffer.release.version == "0.8.5")
        #expect(primaryOffer.releaseTitle == "DeskFuse v0.8.5 (prerelease)")
        #expect(primaryOffer.parsedReleaseNotes.headline == "自动更新弹窗")
        #expect(primaryOffer.parsedReleaseNotes.blocks == [.bullet("新增每 12 小时自动检查更新。")])
        let recordedPrimary = await primaryRequests.urls
        #expect(recordedPrimary.allSatisfy { !$0.contains("deskfuse.godd.cc") })

        // Case 2: GitHub returns empty / fails -> deskfuse.godd.cc fallback succeeds.
        let fallbackRequests = RequestRecorder()
        let fallbackClient = NativeGitHubUpdateClient { url, _ in
            await fallbackRequests.record(url.absoluteString)
            if url.host == "api.github.com" { return Data("[]".utf8) }
            if url.host == "github.com" { throw NativeUpdateError.message("github down") }
            if url.host == "deskfuse.godd.cc" {
                if url.path == "/api/releases.json" { return feedBytes }
                switch url.lastPathComponent {
                case "SHA256SUMS": return Data(sumsText.utf8)
                case "release.json": return releaseBytes
                case "build-info.json": return buildInfoBytes
                default: break
                }
            }
            throw NativeUpdateError.message("unexpected url \(url)")
        }
        let fallbackOffer = try #require(await fallbackClient.checkLatest(architecture: .arm64))
        #expect(fallbackOffer.release.version == "0.8.5")
        #expect(fallbackOffer.parsedReleaseNotes.headline == "自动更新弹窗")
        let recordedFallback = await fallbackRequests.urls
        #expect(recordedFallback.first?.contains("api.github.com") == true)
        #expect(recordedFallback.contains(where: { $0.contains("deskfuse.godd.cc/api/releases.json") }))
    }

    @Test func externalHelperCommitsOnValidSelfTestAndRollsBackWithQuarantineOnFailure() throws {
        let helperURL = try Self.helperExecutableURL()
        let temp = try Self.makeTempDir("helper-e2e")
        defer { try? FileManager.default.removeItem(at: temp) }

        let oldRelease = ReleaseVersion(version: "0.8.3", buildNumber: 362, releaseID: UUID().uuidString)
        let newRelease = ReleaseVersion(version: "0.8.4", buildNumber: 363, releaseID: UUID().uuidString)

        // --- Scenario A: Self-test succeeds -> atomic swap & commit ---
        let commitRoot = temp.appendingPathComponent("commit-root", isDirectory: true)
        let commitTarget = temp.appendingPathComponent("commit-apps/DeskFuse.app", isDirectory: true)
        try Self.makeMockAppBundle(at: commitTarget, release: oldRelease, channel: .lan)

        // Build candidate app whose `deskfuse-app --update-self-test <tx>` writes matching self-test.json.
        let goodSourceDir = temp.appendingPathComponent("good-source", isDirectory: true)
        let goodApp = goodSourceDir.appendingPathComponent("DeskFuse.app", isDirectory: true)
        let goodScript = """
        #!/bin/sh
        if [ "$1" = "--update-self-test" ]; then
          TX="$2"
          /usr/bin/python3 -c '
        import json, pathlib, sys
        root = pathlib.Path(sys.argv[1])
        tx = sys.argv[2]
        journal = json.loads((root / "install.json").read_text())
        (root / f"install-{tx}" / "self-test.json").write_text(json.dumps(journal["status"]))
        ' "\(commitRoot.path)" "$TX"
          exit 0
        fi
        exit 0
        """
        try Self.makeMockAppBundle(at: goodApp, release: newRelease, channel: .lan, executableScript: goodScript)
        let (goodOffer, goodZip) = try NativeUpdateInstaller.packageRunningApp(
            bundle: goodApp,
            destination: temp.appendingPathComponent("good-pkg", isDirectory: true),
            skipCodesignForTesting: true
        )

        let goodTx = UUID()
        let goodStatus = UpdateTransactionStatus(
            transactionID: goodTx,
            release: newRelease,
            artifact: UpdateArtifactDescriptor(
                target: UpdateArchitecture.current.artifactTarget,
                fileName: goodOffer.fileName,
                size: goodOffer.size,
                sha256: goodOffer.sha256
            ),
            receivedBytes: goodOffer.size
        )
        var goodJournal = try NativeUpdateInstaller.stageAppZip(
            payload: goodZip,
            release: newRelease,
            expectedChannel: .lan,
            status: goodStatus,
            targetBundle: commitTarget,
            updateRoot: commitRoot,
            helperSourceOverride: helperURL,
            skipApplicationLocationCheck: true,
            skipCodesignForTesting: true
        )
        // Simulate parent already exited by setting parentPID = 0 in the journal before running helper directly.
        goodJournal = UpdateInstallJournal(
            status: goodJournal.status,
            target: goodJournal.target,
            phase: .prepared,
            parentPID: 0,
            failure: nil
        )
        try NativeUpdateInstaller.writeJSONAtomically(goodJournal, to: commitRoot.appendingPathComponent("install.json"))

        let goodProc = Process()
        goodProc.executableURL = helperURL
        goodProc.arguments = ["--update-root", commitRoot.path, "--skip-codesign-for-testing", "--no-relaunch"]
        try goodProc.run()
        goodProc.waitUntilExit()
        #expect(goodProc.terminationStatus == 0)

        let installedAfterCommit = try ReleaseVersion.read(fromBundle: commitTarget)
        #expect(installedAfterCommit == newRelease)
        let committedJournal = try NativeUpdateInstaller.readJSON(
            UpdateInstallJournal.self,
            from: commitRoot.appendingPathComponent("install.json")
        )
        #expect(committedJournal.phase == .committed)
        let commitNotice = NativeUpdateInstaller.recover(updateRoot: commitRoot, currentBundleOverride: commitTarget)
        #expect(commitNotice == .installed(newRelease))
        #expect(commitNotice?.successNotice?.contains(newRelease.displayLabel) == true)

        // --- Scenario B: Self-test exits 1 -> rollback to oldRelease + quarantine badRelease ---
        let failRoot = temp.appendingPathComponent("fail-root", isDirectory: true)
        let failTarget = temp.appendingPathComponent("fail-apps/DeskFuse.app", isDirectory: true)
        try Self.makeMockAppBundle(at: failTarget, release: oldRelease, channel: .lan)

        let badRelease = ReleaseVersion(version: "0.8.4", buildNumber: 364, releaseID: UUID().uuidString)
        let badApp = temp.appendingPathComponent("bad-source/DeskFuse.app", isDirectory: true)
        try Self.makeMockAppBundle(
            at: badApp,
            release: badRelease,
            channel: .lan,
            executableScript: "#!/bin/sh\nexit 1\n"
        )
        let (badOffer, badZip) = try NativeUpdateInstaller.packageRunningApp(
            bundle: badApp,
            destination: temp.appendingPathComponent("bad-pkg", isDirectory: true),
            skipCodesignForTesting: true
        )
        let badStatus = UpdateTransactionStatus(
            transactionID: UUID(),
            release: badRelease,
            artifact: UpdateArtifactDescriptor(
                target: UpdateArchitecture.current.artifactTarget,
                fileName: badOffer.fileName,
                size: badOffer.size,
                sha256: badOffer.sha256
            ),
            receivedBytes: badOffer.size
        )
        var badJournal = try NativeUpdateInstaller.stageAppZip(
            payload: badZip,
            release: badRelease,
            expectedChannel: .lan,
            status: badStatus,
            targetBundle: failTarget,
            updateRoot: failRoot,
            helperSourceOverride: helperURL,
            skipApplicationLocationCheck: true,
            skipCodesignForTesting: true
        )
        badJournal = UpdateInstallJournal(
            status: badJournal.status,
            target: badJournal.target,
            phase: .prepared,
            parentPID: 0,
            failure: nil
        )
        try NativeUpdateInstaller.writeJSONAtomically(badJournal, to: failRoot.appendingPathComponent("install.json"))

        let badProc = Process()
        badProc.executableURL = helperURL
        badProc.arguments = ["--update-root", failRoot.path, "--skip-codesign-for-testing", "--no-relaunch"]
        try badProc.run()
        badProc.waitUntilExit()
        #expect(badProc.terminationStatus == 1)

        // Original bundle must be restored intact, and bad release must be quarantined.
        let installedAfterRollback = try ReleaseVersion.read(fromBundle: failTarget)
        #expect(installedAfterRollback == oldRelease)
        #expect(NativeUpdateInstaller.isQuarantined(badRelease.releaseID, updateRoot: failRoot))
        let recoveryNotice = NativeUpdateInstaller.recover(updateRoot: failRoot, currentBundleOverride: failTarget)
        #expect(recoveryNotice == .rolledBack("新版启动自检失败"))
        #expect(recoveryNotice?.successNotice == nil)
        #expect(recoveryNotice?.failureNotice?.contains("已恢复原版本") == true)
        #expect(NativeUpdateInstaller.recover(updateRoot: failRoot, currentBundleOverride: failTarget) == nil)
        #expect(NativeUpdateInstaller.isQuarantined(badRelease.releaseID, updateRoot: failRoot))

        // Once a newer release supersedes the quarantined one, recover() clears quarantine.
        let newerApp = temp.appendingPathComponent("newer-apps/DeskFuse.app", isDirectory: true)
        try Self.makeMockAppBundle(
            at: newerApp,
            release: ReleaseVersion(version: "0.8.5", buildNumber: 370, releaseID: UUID().uuidString),
            channel: .lan
        )
        let cleared = NativeUpdateInstaller.recover(updateRoot: failRoot, currentBundleOverride: newerApp)
        #expect(cleared == nil)
        #expect(!NativeUpdateInstaller.isQuarantined(badRelease.releaseID, updateRoot: failRoot))
    }

    @Test @MainActor func lanPeerUpdateConnectionTransfersVerifiedZipAndTriggerAck() async throws {
        let temp = try Self.makeTempDir("lan-transfer")
        defer { try? FileManager.default.removeItem(at: temp) }

        let senderApp = temp.appendingPathComponent("sender-app/Renamed DeskFuse.app", isDirectory: true)
        let senderRelease = ReleaseVersion(version: "0.8.4", buildNumber: 365, releaseID: UUID().uuidString)
        try Self.makeMockAppBundle(at: senderApp, release: senderRelease, channel: .lan)
        // Add incompressible random bytes (>350KB) so the zipped package exceeds 256KB and exercises multi-chunk transfer.
        var rng = SystemRandomNumberGenerator()
        var bulkPayload = Data(count: 350 * 1024)
        bulkPayload.withUnsafeMutableBytes { raw in
            for i in stride(from: 0, to: raw.count, by: 8) {
                var val = rng.next()
                withUnsafeBytes(of: &val) { src in
                    let count = min(8, raw.count - i)
                    for j in 0..<count { raw[i + j] = src[j] }
                }
            }
        }
        try bulkPayload.write(to: senderApp.appendingPathComponent("Contents/Resources/payload.bin"))

        let first = try NativeIdentity.ephemeral()
        let second = try NativeIdentity.ephemeral()
        let firstDir = temp.appendingPathComponent("peer1", isDirectory: true)
        let secondDir = temp.appendingPathComponent("peer2", isDirectory: true)
        var firstTrust = try PeerTrustStore(directory: firstDir)
        var secondTrust = try PeerTrustStore(directory: secondDir)
        try firstTrust.trust(.init(deviceID: second.deviceID, pairingContextID: Data(repeating: 9, count: 32), trustedAt: Date()))
        try secondTrust.trust(.init(deviceID: first.deviceID, pairingContextID: Data(repeating: 9, count: 32), trustedAt: Date()))

        let senderOptions = ControlSessionOptions(capabilities: [.heartbeat, .updates, .updateVersion])
        let legacyOptions = ControlSessionOptions(capabilities: [.heartbeat, .updates])
        let senderNode = try await NativeMainNode.open(identity: first, peer: second.deviceID, directory: firstDir, options: senderOptions)
        let receiverNode = try await NativeMainNode.open(identity: second, peer: first.deviceID, directory: secondDir, options: legacyOptions)
        defer {
            senderNode.close()
            receiverNode.close()
        }

        let port = try await receiverNode.startAccepting(bindHost: .ipv4(.loopback))
        try senderNode.connect(host: .ipv4(.loopback), port: port)
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !(senderNode.updatesAvailable && receiverNode.updatesAvailable), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(senderNode.updatesAvailable && receiverNode.updatesAvailable)
        #expect(!senderNode.updateVersionAvailable)
        #expect(senderNode.updateSendChunkMaximum < Int(UpdateLimits.maximumChunkBytes))

        var localPackage: NativeUpdateConnection.LocalPackage?
        let senderConn = NativeUpdateConnection(main: senderNode, localPackageProvider: { localPackage })
        let receiverConn = NativeUpdateConnection(main: receiverNode, localPackageProvider: { nil })
        defer {
            senderConn.stop()
            receiverConn.stop()
        }

        var receivedOffer: PeerUpdateOffer?
        receiverConn.onPeerOffer = { receivedOffer = $0 }
        var ackResult: (UUID, Bool, String)?
        senderConn.onTriggerAck = { ackResult = ($0, $1, $2) }
        receiverConn.onTriggerReceived = { id in
            (receivedOffer?.release.releaseUUID == id, "接收端必须先收到声明")
        }

        try await senderConn.push(prepare: {
            #expect(localPackage == nil)
            try await Task.sleep(for: .milliseconds(20))
            let (offer, zipURL) = try await Task.detached {
                try NativeUpdateInstaller.packageRunningApp(
                    bundle: senderApp,
                    destination: temp.appendingPathComponent("self-pkg", isDirectory: true),
                    skipCodesignForTesting: true
                )
            }.value
            let package = NativeUpdateConnection.LocalPackage(offer: offer, zipURL: zipURL)
            localPackage = package
            return package
        }, sending: { _ in }, awaitingAck: {})
        let package = try #require(localPackage)
        let offer = package.offer
        #expect(offer.size > UInt64(UpdateLimits.maximumChunkBytes))
        let releaseUUID = try #require(offer.release.releaseUUID)
        let ackDeadline = ContinuousClock.now + .seconds(5)
        while ackResult == nil, ContinuousClock.now < ackDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(receivedOffer == offer)
        #expect(ackResult?.0 == releaseUUID)
        #expect(ackResult?.1 == true)

        var progressMarks: [UInt64] = []
        let dest = temp.appendingPathComponent("downloaded/\(offer.fileName)")
        let downloaded = try await receiverConn.download(offer: offer, destination: dest) { got, _ in
            progressMarks.append(got)
        }
        #expect(downloaded == dest)
        #expect(progressMarks.count >= 2)
        #expect(progressMarks.last == offer.size)
        let digest = try NativeUpdateInstaller.sha256Hex(ofFile: downloaded, expectedSize: offer.size)
        #expect(digest.sha256 == offer.sha256)

        let stage = temp.appendingPathComponent("extract", isDirectory: true)
        let extracted = try NativeUpdateInstaller.extractAppZip(downloaded, to: stage)
        #expect(extracted.lastPathComponent == "DeskFuse.app")

    }

    @Test @MainActor func lanUpdatePushWaitsForPackagingAndAnnouncesBeforeTriggering() async throws {
        let transport = StubUpdateTransport()
        let connection = NativeUpdateConnection(transport: transport, localPackageProvider: { nil })
        let package = Self.stubPackage()
        let releaseID = try #require(package.offer.release.releaseUUID)
        var ready = false
        var waitingForAck = false
        try await connection.push(prepare: {
            try await Task.sleep(for: .milliseconds(10))
            #expect(transport.messages.isEmpty)
            ready = true
            return package
        }, sending: { _ in
            #expect(ready)
        }, awaitingAck: {
            #expect(transport.messages == [.announce(package.offer)])
            waitingForAck = true
        })
        #expect(waitingForAck)
        #expect(transport.messages == [.announce(package.offer), .trigger(releaseID: releaseID)])
    }

    @Test @MainActor func lanUpdateAnnounceFailureNeverSendsTrigger() async throws {
        let transport = StubUpdateTransport()
        let connection = NativeUpdateConnection(transport: transport, localPackageProvider: { nil })
        let package = Self.stubPackage()
        transport.deliver = { _ in throw ControlProtocolError.backpressure }
        var waitingForAck = false
        await #expect(throws: NativeUpdateError.message("无法向对端发送更新消息，请检查连接后重试")) {
            try await connection.push(prepare: { package }, sending: { _ in }, awaitingAck: { waitingForAck = true })
        }
        #expect(transport.messages == [.announce(package.offer)])
        #expect(!waitingForAck)
    }

    @Test @MainActor func lanUpdateDownloadRejectsEmptyChunksAndTimesOut() async throws {
        let temp = try Self.makeTempDir("lan-timeouts")
        defer { try? FileManager.default.removeItem(at: temp) }
        let offer = Self.stubPackage().offer
        let transport = StubUpdateTransport()
        let connection = NativeUpdateConnection(transport: transport, localPackageProvider: { nil })
        connection.downloadTimeouts = .init(firstChunk: .milliseconds(150), progress: .milliseconds(150), total: .seconds(2))
        defer { connection.stop() }
        transport.deliver = { [weak transport] message in
            guard case let .request(id, offset, _) = message else { return }
            transport?.onUpdate(.chunk(releaseID: id, offset: offset, data: Data(), eof: false))
        }
        await #expect(throws: NativeUpdateError.message("对端发送了空的更新分片")) {
            try await connection.download(offer: offer, destination: temp.appendingPathComponent("empty.zip")) { _, _ in }
        }
        transport.deliver = { _ in }
        await #expect(throws: NativeUpdateError.message("等待对端发送首个更新分片超时")) {
            try await connection.download(offer: offer, destination: temp.appendingPathComponent("timeout.zip")) { _, _ in }
        }
        transport.deliver = { [weak transport] message in
            guard case let .request(id, 0, _) = message else { return }
            transport?.onUpdate(.chunk(releaseID: id, offset: 0, data: Data([0]), eof: false))
        }
        await #expect(throws: NativeUpdateError.message("下载局域网更新停滞超时")) {
            try await connection.download(offer: offer, destination: temp.appendingPathComponent("stalled.zip")) { _, _ in }
        }
        #expect(!FileManager.default.fileExists(atPath: temp.appendingPathComponent("stalled.zip.part").path))

        connection.downloadTimeouts.total = .milliseconds(50)
        await #expect(throws: NativeUpdateError.message("下载局域网更新超过总时限")) {
            try await connection.download(offer: offer, destination: temp.appendingPathComponent("deadline.zip")) { _, _ in }
        }
    }

    private static func stubPackage() -> NativeUpdateConnection.LocalPackage {
        let release = ReleaseVersion(version: "0.8.4", buildNumber: 365, releaseID: UUID().uuidString)
        let offer = PeerUpdateOffer(channel: .lan, release: release, architecture: .current,
                                    fileName: UpdateArchitecture.current.peerZipFileName,
                                    size: 2, sha256: String(repeating: "0", count: 64))
        return NativeUpdateConnection.LocalPackage(offer: offer, zipURL: URL(fileURLWithPath: "/tmp/unused.zip"))
    }

    @Test @MainActor func lanUpdateServingDoesNotExceedFourConcurrentReads() async throws {
        let root = try Self.makeTempDir("serve-limit")
        defer { try? FileManager.default.removeItem(at: root) }
        let zipURL = root.appendingPathComponent("sample.zip")
        try Data([1, 2]).write(to: zipURL)
        let offer = Self.stubPackage().offer
        let releaseID = try #require(offer.release.releaseUUID)
        let transport = StubUpdateTransport()
        var admittedRequests = 0
        let connection = NativeUpdateConnection(transport: transport) {
            admittedRequests += 1
            return .init(offer: offer, zipURL: zipURL)
        }
        defer { connection.stop() }
        for _ in 0..<5 {
            transport.onUpdate(.request(releaseID: releaseID, offset: 0, length: 1))
        }
        #expect(admittedRequests == 4)
        let deadline = ContinuousClock.now + .seconds(2)
        while transport.messages.count < 4 && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(transport.messages.count == 4)
    }

    @Test func stagingDoesNotTouchJournalWhileInstallerLockIsHeld() throws {
        let root = try Self.makeTempDir("staging-lock")
        defer { try? FileManager.default.removeItem(at: root) }
        let oldRelease = ReleaseVersion(version: "0.8.3", buildNumber: 377, releaseID: UUID().uuidString)
        let newRelease = ReleaseVersion(version: "0.9.0", buildNumber: 381, releaseID: UUID().uuidString)
        let target = root.appendingPathComponent("apps/DeskFuse.app")
        try Self.makeMockAppBundle(at: target, release: oldRelease, channel: .lan)
        let artifact = UpdateArtifactDescriptor(target: UpdateArchitecture.current.artifactTarget,
                                                fileName: UpdateArchitecture.current.peerZipFileName,
                                                size: 1, sha256: String(repeating: "0", count: 64))
        let status = UpdateTransactionStatus(transactionID: UUID(), release: newRelease, artifact: artifact, receivedBytes: 1)
        let prior = UpdateTransactionStatus(transactionID: UUID(), release: newRelease, artifact: artifact, receivedBytes: 1)
        let journal = UpdateInstallJournal(status: prior, target: target.path, phase: .committed, parentPID: 0)
        let journalURL = root.appendingPathComponent("install.json")
        try NativeUpdateInstaller.writeJSONAtomically(journal, to: journalURL)
        let original = try Data(contentsOf: journalURL)
        let lockFD = try NativeUpdateInstaller.acquireLock(updateRoot: root)
        defer { close(lockFD) }
        #expect(throws: NativeUpdateError.message("上一次更新仍在进行")) {
            try NativeUpdateInstaller.stageAppZip(
                payload: root.appendingPathComponent("missing.zip"), release: newRelease,
                expectedChannel: .lan, status: status, targetBundle: target, updateRoot: root,
                skipApplicationLocationCheck: true, skipCodesignForTesting: true
            )
        }
        #expect(try Data(contentsOf: journalURL) == original)
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("install-\(status.transactionID)").path))
    }

    @Test func differentlySignedAdHocPackageIsInvalid() throws {
        let root = try Self.makeTempDir("codesign-requirement")
        defer { try? FileManager.default.removeItem(at: root) }
        let binary = try Self.helperExecutableURL()
        let release = ReleaseVersion(version: "0.9.0", buildNumber: 381, releaseID: UUID().uuidString)
        let installed = root.appendingPathComponent("Installed.app")
        let candidate = root.appendingPathComponent("Candidate.app")

        func signBundle(_ bundle: URL, identifier: String) throws {
            try Self.makeMockAppBundle(at: bundle, release: release, channel: .lan)
            let executable = bundle.appendingPathComponent("Contents/MacOS/deskfuse-app")
            try FileManager.default.removeItem(at: executable)
            try FileManager.default.copyItem(at: binary, to: executable)
            _ = try NativeUpdateInstaller.runCommand("/usr/bin/codesign", [
                "--force", "--sign", "-", "--identifier", identifier, bundle.path,
            ])
        }

        try signBundle(installed, identifier: "com.deskfuse.test.installed")
        try signBundle(candidate, identifier: "com.deskfuse.test.candidate")
        let output = try NativeUpdateInstaller.runCommand("/usr/bin/codesign", ["-dr", "-", installed.path])
        let marker = "designated => "
        let line = try #require((output.stdout + "\n" + output.stderr).split(whereSeparator: \.isNewline)
            .first(where: { $0.hasPrefix(marker) || $0.hasPrefix("# " + marker) }))
        let range = try #require(line.range(of: marker))
        let requirement = String(line[range.upperBound...])
        try NativeUpdateInstaller.verifyBundle(installed, release: release, expectedChannel: .lan, requirement: requirement)
        let error = #expect(throws: NativeUpdateError.self) {
            try NativeUpdateInstaller.verifyBundle(candidate, release: release, expectedChannel: .lan, requirement: requirement)
        }
        #expect(error?.invalidatesRelease == true)
    }

    @Test func updateHelperLockContentionPersistsFailureWithoutQuarantiningRelease() throws {
        let helperURL = try Self.helperExecutableURL()
        let root = try Self.makeTempDir("helper-lock")
        defer { try? FileManager.default.removeItem(at: root) }
        let oldRelease = ReleaseVersion(version: "0.8.3", buildNumber: 377, releaseID: UUID().uuidString)
        let newRelease = ReleaseVersion(version: "0.9.0", buildNumber: 381, releaseID: UUID().uuidString)
        let target = root.appendingPathComponent("apps/DeskFuse.app")
        try Self.makeMockAppBundle(at: target, release: oldRelease, channel: .lan)
        let artifact = UpdateArtifactDescriptor(target: UpdateArchitecture.current.artifactTarget,
                                                fileName: UpdateArchitecture.current.peerZipFileName,
                                                size: 1, sha256: String(repeating: "0", count: 64))
        let status = UpdateTransactionStatus(transactionID: UUID(), release: newRelease, artifact: artifact, receivedBytes: 1)
        let journal = UpdateInstallJournal(status: status, target: target.path, phase: .prepared, parentPID: 0)
        try NativeUpdateInstaller.writeJSONAtomically(journal, to: root.appendingPathComponent("install.json"))
        do {
            let fd = try NativeUpdateInstaller.acquireLock(updateRoot: root)
            defer { close(fd) }
            let helper = Process()
            helper.executableURL = helperURL
            helper.arguments = ["--update-root", root.path, "--skip-codesign-for-testing", "--no-relaunch"]
            try helper.run()
            helper.waitUntilExit()
            #expect(helper.terminationStatus != 0)
        }
        let result = NativeUpdateInstaller.recover(updateRoot: root, currentBundleOverride: target)
        #expect(result?.failureNotice?.contains("无法取得更新安装锁") == true)
        #expect(result?.successNotice == nil)
        #expect(try ReleaseVersion.read(fromBundle: target) == oldRelease)
        #expect(!NativeUpdateInstaller.isQuarantined(newRelease.releaseID, updateRoot: root))
    }

    @Test func updateCommandCapturesStderrUnderPipePressure() throws {
        #expect(throws: NativeUpdateError.commandFailed(status: 7, detail: String(repeating: "x", count: 360))) {
            try NativeUpdateInstaller.runCommand("/bin/sh", ["-c", "printf '%0150000d' 0 | tr '0' x >&2; printf 'stdout'; exit 7"])
        }
    }

    @Test func updateRollbackForEnvironmentFailureDoesNotQuarantineRelease() throws {
        let root = try Self.makeTempDir("environment-rollback")
        defer { try? FileManager.default.removeItem(at: root) }
        let oldRelease = ReleaseVersion(version: "0.8.3", buildNumber: 377, releaseID: UUID().uuidString)
        let newRelease = ReleaseVersion(version: "0.9.0", buildNumber: 381, releaseID: UUID().uuidString)
        let target = root.appendingPathComponent("apps/DeskFuse.app")
        let artifact = UpdateArtifactDescriptor(target: UpdateArchitecture.current.artifactTarget,
                                                fileName: UpdateArchitecture.current.peerZipFileName,
                                                size: 1, sha256: String(repeating: "0", count: 64))
        let status = UpdateTransactionStatus(transactionID: UUID(), release: newRelease, artifact: artifact, receivedBytes: 1)
        var journal = UpdateInstallJournal(status: status, target: target.path, phase: .replaced, parentPID: 0)
        let paths = try NativeUpdateInstaller.journalPaths(updateRoot: root, journal: journal)
        try Self.makeMockAppBundle(at: target, release: newRelease, channel: .lan)
        try Self.makeMockAppBundle(at: paths.previous, release: oldRelease, channel: .lan)
        let error = CocoaError(.fileWriteNoPermission)
        try NativeUpdateInstaller.rollback(updateRoot: root, journal: &journal, failure: error)
        #expect(try ReleaseVersion.read(fromBundle: target) == oldRelease)
        #expect(!NativeUpdateInstaller.isQuarantined(newRelease.releaseID, updateRoot: root))
        let result = NativeUpdateInstaller.recover(updateRoot: root, currentBundleOverride: target)
        #expect(result == .rolledBack(error.localizedDescription))
        #expect(result?.successNotice == nil)
    }

    @Test func lanUpdatePackagesRenamedBundleWithLegacyArchiveRoot() throws {
        let temp = try Self.makeTempDir("lan-archive-root")
        defer { try? FileManager.default.removeItem(at: temp) }
        let bundle = temp.appendingPathComponent("Renamed DeskFuse.app")
        let release = ReleaseVersion(version: "0.9.0", buildNumber: 381, releaseID: UUID().uuidString)
        try Self.makeMockAppBundle(at: bundle, release: release, channel: .lan)
        let package = try NativeUpdateInstaller.packageRunningApp(bundle: bundle, destination: temp.appendingPathComponent("cache"), skipCodesignForTesting: true)
        let extracted = try NativeUpdateInstaller.extractAppZip(package.zipURL, to: temp.appendingPathComponent("extracted"))
        #expect(extracted.lastPathComponent == "DeskFuse.app")
        #expect(try ReleaseVersion.read(fromBundle: extracted) == release)
    }
}

@MainActor
private final class StubUpdateTransport: NativeUpdateTransport {
    let updateBinding: ControlBinding? = .init(sessionID: UUID(), generation: 1)
    let updatesAvailable = true
    let updateVersionAvailable = false
    let updatePullAvailable = false
    let updateSendChunkMaximum = 1024
    let updateReceiveChunkMaximum = 1024
    var onUpdate: @MainActor (UpdateWireMessage) -> Void = { _ in }
    var deliver: @MainActor (UpdateWireMessage) throws -> Void = { _ in }
    var messages: [UpdateWireMessage] = []

    func sendUpdate(_ message: UpdateWireMessage, admitted: @MainActor () -> Bool) async throws {
        guard admitted() else { throw ControlProtocolError.notReady }
        messages.append(message)
        try deliver(message)
    }
}

private actor RequestRecorder {
    private(set) var urls: [String] = []
    func record(_ url: String) { urls.append(url) }
}
