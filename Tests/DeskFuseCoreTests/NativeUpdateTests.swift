import DeskFuseCore
import Foundation
import Testing

@Suite("Native update models, GitHub release parser, and wire framing")
struct NativeUpdateTests {
    @Test func semverAndBuildNumberPrecedenceMatchesRust() throws {
        let a = try #require(SemanticVersion("0.8.3-alpha.1"))
        let b = try #require(SemanticVersion("0.8.3-alpha.2"))
        let c = try #require(SemanticVersion("0.8.3-alpha.beta"))
        let d = try #require(SemanticVersion("0.8.3"))
        let e = try #require(SemanticVersion("0.8.4"))

        #expect(a < b)
        #expect(b < c)
        #expect(c < d)
        #expect(d < e)
        #expect(SemanticVersion("0.8.03") == nil)
        #expect(SemanticVersion("0.8") == nil)

        let r1 = ReleaseVersion(version: "0.8.3", buildNumber: 362, releaseID: UUID().uuidString)
        let r2 = ReleaseVersion(version: "0.8.3", buildNumber: 363, releaseID: UUID().uuidString)
        let r3 = ReleaseVersion(version: "0.8.4", buildNumber: 1, releaseID: UUID().uuidString)

        #expect(r2.isNewer(than: r1))
        #expect(!r1.isNewer(than: r2))
        #expect(r3.isNewer(than: r2))
        #expect(r2.supersedes(r1))
        #expect(r2.supersedes(r2))
        #expect(!r1.supersedes(r2))
    }

    @Test func githubParserSelectsNewestCompleteReleaseAndRejectsTampering() throws {
        let releasesJSON = """
        [
          {
            "tag_name": "v0.9.0",
            "draft": true,
            "assets": [
              {"name": "SHA256SUMS", "state": "uploaded", "size": 100},
              {"name": "release.json", "state": "uploaded", "size": 100},
              {"name": "build-info.json", "state": "uploaded", "size": 100},
              {"name": "DeskFuse-0.9.0-arm64.zip", "state": "uploaded", "size": 2048}
            ]
          },
          {
            "tag_name": "v0.8.5",
            "draft": false,
            "assets": [
              {"name": "DeskFuse-0.8.5-arm64.zip", "state": "uploaded", "size": 2048}
            ]
          },
          {
            "tag_name": "v0.8.4",
            "draft": false,
            "html_url": "https://github.com/GodD6366/DeskFuse/releases/tag/v0.8.4",
            "assets": [
              {"name": "SHA256SUMS", "state": "uploaded", "size": 100},
              {"name": "release.json", "state": "uploaded", "size": 100},
              {"name": "build-info.json", "state": "uploaded", "size": 100},
              {"name": "DeskFuse-0.8.4-arm64.zip", "state": "uploaded", "size": 4096, "browser_download_url": "https://github.com/GodD6366/DeskFuse/releases/download/v0.8.4/DeskFuse-0.8.4-arm64.zip"}
            ]
          }
        ]
        """
        let entries = try JSONDecoder().decode([GitHubReleaseParser.ReleaseEntry].self, from: Data(releasesJSON.utf8))
        let selected = try #require(GitHubReleaseParser.selectCandidate(from: entries, architecture: .arm64))
        #expect(selected.release.tagName == "v0.8.4")
        #expect(selected.zipAsset.name == "DeskFuse-0.8.4-arm64.zip")

        let releaseID = UUID().uuidString.lowercased()
        let releaseBytes = Data("""
        {"version":"0.8.4","build_number":370,"release_id":"\(releaseID)"}
        """.utf8)
        let zipHash = String(repeating: "a", count: 64)
        let buildInfoBytes = Data("""
        {
          "release": {"version":"0.8.4","build_number":370,"release_id":"\(releaseID)"},
          "targets": [
            {"asset":"DeskFuse-0.8.4-arm64.zip","target":"macos-arm64","sha256":"\(zipHash)","signing":"developer-id-notarized"}
          ]
        }
        """.utf8)
        let fakeHash: (Data) -> String = { data in
            data == releaseBytes ? String(repeating: "b", count: 64) : String(repeating: "c", count: 64)
        }
        let sumsText = """
        \(zipHash)  DeskFuse-0.8.4-arm64.zip
        \(String(repeating: "b", count: 64))  release.json
        \(String(repeating: "c", count: 64))  build-info.json
        """

        let verified = try GitHubReleaseParser.verifyMetadata(
            tagName: "v0.8.4",
            zipAssetName: "DeskFuse-0.8.4-arm64.zip",
            zipAssetSize: 4096,
            packageDownloadURL: "https://github.com/GodD6366/DeskFuse/releases/download/v0.8.4/DeskFuse-0.8.4-arm64.zip",
            releasePageURL: "https://github.com/GodD6366/DeskFuse/releases/tag/v0.8.4",
            architecture: .arm64,
            sha256SumsText: sumsText,
            releaseJSONBytes: releaseBytes,
            buildInfoBytes: buildInfoBytes,
            sha256Hex: fakeHash
        )
        #expect(verified.release.version == "0.8.4")
        #expect(verified.developerID == true)

        #expect(throws: UpdateModelError.self) {
            _ = try GitHubReleaseParser.verifyMetadata(
                tagName: "v0.8.5",
                zipAssetName: "DeskFuse-0.8.4-arm64.zip",
                zipAssetSize: 4096,
                packageDownloadURL: "https://github.com/GodD6366/DeskFuse/releases/download/v0.8.4/DeskFuse-0.8.4-arm64.zip",
                releasePageURL: "https://github.com/GodD6366/DeskFuse/releases/tag/v0.8.4",
                architecture: .arm64,
                sha256SumsText: sumsText,
                releaseJSONBytes: releaseBytes,
                buildInfoBytes: buildInfoBytes,
                sha256Hex: fakeHash
            )
        }

        let badSums = """
        \(zipHash)  ../DeskFuse-0.8.4-arm64.zip
        \(String(repeating: "b", count: 64))  release.json
        \(String(repeating: "c", count: 64))  build-info.json
        """
        #expect(throws: UpdateModelError.self) {
            _ = try GitHubReleaseParser.parseSHA256SUMS(badSums, requiredFiles: ["release.json"])
        }
    }

    @Test func githubParserAcceptsBothCanonicalAndLegacyDarwinTargetsAndRejectsWrongArch() throws {
        let releaseID = UUID().uuidString.lowercased()
        let releaseBytes = Data("""
        {"version":"0.9.3","build_number":499,"release_id":"\(releaseID)"}
        """.utf8)
        let zipHash = String(repeating: "a", count: 64)

        for (arch, zipName, validTargets, wrongTarget) in [
            (UpdateArchitecture.arm64, "DeskFuse-0.9.3-arm64.zip", ["macos-arm64", "aarch64-apple-darwin"], "macos-x86_64"),
            (UpdateArchitecture.x86_64, "DeskFuse-0.9.3-x86_64.zip", ["macos-x86_64", "x86_64-apple-darwin"], "aarch64-apple-darwin"),
        ] {
            for targetName in validTargets {
                let buildInfoBytes = Data("""
                {
                  "release": {"version":"0.9.3","build_number":499,"release_id":"\(releaseID)"},
                  "targets": [
                    {"asset":"\(zipName)","target":"\(targetName)","sha256":"\(zipHash)","signing":"developer-id","notarized":true}
                  ]
                }
                """.utf8)
                let fakeHash: (Data) -> String = { data in
                    data == releaseBytes ? String(repeating: "b", count: 64) : String(repeating: "c", count: 64)
                }
                let sumsText = """
                \(zipHash)  \(zipName)
                \(String(repeating: "b", count: 64))  release.json
                \(String(repeating: "c", count: 64))  build-info.json
                """
                let verified = try GitHubReleaseParser.verifyMetadata(
                    tagName: "v0.9.3",
                    zipAssetName: zipName,
                    zipAssetSize: 4096,
                    packageDownloadURL: "https://github.com/GodD6366/DeskFuse/releases/download/v0.9.3/\(zipName)",
                    releasePageURL: "https://github.com/GodD6366/DeskFuse/releases/tag/v0.9.3",
                    architecture: arch,
                    sha256SumsText: sumsText,
                    releaseJSONBytes: releaseBytes,
                    buildInfoBytes: buildInfoBytes,
                    sha256Hex: fakeHash
                )
                #expect(verified.release.version == "0.9.3")
                #expect(verified.developerID == true)
            }

            let wrongBuildInfo = Data("""
            {
              "release": {"version":"0.9.3","build_number":499,"release_id":"\(releaseID)"},
              "targets": [
                {"asset":"\(zipName)","target":"\(wrongTarget)","sha256":"\(zipHash)","signing":"developer-id","notarized":true}
              ]
            }
            """.utf8)
            let fakeHash: (Data) -> String = { data in
                data == releaseBytes ? String(repeating: "b", count: 64) : String(repeating: "c", count: 64)
            }
            let sumsText = """
            \(zipHash)  \(zipName)
            \(String(repeating: "b", count: 64))  release.json
            \(String(repeating: "c", count: 64))  build-info.json
            """
            #expect(throws: UpdateModelError.self) {
                _ = try GitHubReleaseParser.verifyMetadata(
                    tagName: "v0.9.3",
                    zipAssetName: zipName,
                    zipAssetSize: 4096,
                    packageDownloadURL: "https://github.com/GodD6366/DeskFuse/releases/download/v0.9.3/\(zipName)",
                    releasePageURL: "https://github.com/GodD6366/DeskFuse/releases/tag/v0.9.3",
                    architecture: arch,
                    sha256SumsText: sumsText,
                    releaseJSONBytes: releaseBytes,
                    buildInfoBytes: wrongBuildInfo,
                    sha256Hex: fakeHash
                )
            }
        }
    }

    @Test func wireMessagesRoundTripAndRejectMalformedPayloads() throws {
        let releaseID = UUID()
        let offer = PeerUpdateOffer(
            channel: .lan,
            release: ReleaseVersion(version: "0.8.4", buildNumber: 371, releaseID: releaseID.uuidString),
            architecture: .arm64,
            fileName: "DeskFuse-arm64.zip",
            size: 123_456,
            sha256: String(repeating: "f", count: 64)
        )
        let samples: [UpdateWireMessage] = [
            .announce(offer),
            .request(releaseID: releaseID, offset: 65_536, length: 131_072),
            .chunk(releaseID: releaseID, offset: 65_536, data: Data([0xDE, 0xAD, 0xBE, 0xEF]), eof: true),
            .cancel(releaseID: releaseID, reason: "用户取消"),
            .trigger(releaseID: releaseID),
            .triggerAck(releaseID: releaseID, accepted: true, message: "已开始下载"),
            .version(offer.versionInfo),
            .offerRequest,
        ]
        for msg in samples {
            let wire = try msg.encoded()
            let decoded = try UpdateWireMessage.decode(wire)
            #expect(decoded == msg)
        }

        #expect(throws: ControlProtocolError.self) {
            _ = try UpdateWireMessage.request(releaseID: releaseID, offset: 0, length: 0).encoded()
        }
        #expect(throws: ControlProtocolError.self) {
            _ = try UpdateWireMessage.chunk(
                releaseID: releaseID,
                offset: 0,
                data: Data(repeating: 1, count: Int(UpdateLimits.maximumChunkBytes) + 1),
                eof: false
            ).encoded()
        }
        #expect(throws: ControlProtocolError.self) {
            _ = try UpdateWireMessage.decode(Data([99, 1, 2, 3]))
        }
    }

    @Test func versionNoticeNegotiationDoesNotChangeLegacyUpdateMessages() throws {
        let sender = try DeviceID(spkiSHA256: Array(repeating: 1, count: 32))
        let receiver = try DeviceID(spkiSHA256: Array(repeating: 2, count: 32))
        let context = Data(repeating: 1, count: 32)
        let modern = ControlSessionOptions(capabilities: [.heartbeat, .updates, .updateVersion, .updatePull])
        let legacy = ControlSessionOptions(capabilities: [.heartbeat, .updates])
        let binding = ControlBinding(sessionID: UUID(), generation: 1)
        var sending = try ControlSession(local: sender, authenticatedPeer: receiver,
                                         trust: TrustedPeer(deviceID: receiver, pairingContextID: context, trustedAt: Date()),
                                         initiator: true, options: modern, initialBinding: binding)
        var receiving = try ControlSession(local: receiver, authenticatedPeer: sender,
                                           trust: TrustedPeer(deviceID: sender, pairingContextID: context, trustedAt: Date()),
                                           initiator: false, options: legacy)
        let greeting = try sending.start(now: 0)
        _ = try receiving.start(now: 0)
        let greetingReply = try receiving.receive(try #require(greeting.outbound.first), now: 1)
        let ready = try sending.receive(greetingReply.outbound[0], now: 2)
        _ = try sending.receive(greetingReply.outbound[1], now: 2)
        _ = try receiving.receive(try #require(ready.outbound.first), now: 3)
        #expect(sending.isActive && receiving.isActive)
        #expect(sending.negotiated.contains(.updates) && !sending.negotiated.contains(.updateVersion))

        let releaseID = UUID()
        let release = ReleaseVersion(version: "0.9.0", buildNumber: 381, releaseID: releaseID.uuidString)
        let info = PeerUpdateVersion(channel: .lan, release: release, architecture: .current)
        let trigger = UpdateWireMessage.trigger(releaseID: releaseID)
        let legacyTrigger = try sending.update(trigger)
        #expect(try receiving.receive(legacyTrigger, now: 4).update == trigger)
        #expect(throws: ControlProtocolError.unsupportedCapability) { try sending.update(.version(info)) }
        #expect(throws: ControlProtocolError.unsupportedCapability) { try sending.update(.offerRequest) }
    }

    @Test func releaseNotesParserStripsAutomatedPreambleAndParsesStructuredBlocks() throws {
        let rawBody = """
        macOS 14+ · Apple Silicon (arm64) and Intel (x86_64)

        Website download: open the app zip and follow the install window.

        **Developer ID signed and notarized.** Gatekeeper should accept the stapled app and DMG; do not disable SIP.

        Source: `0123456789abcdef0123456789abcdef01234567` · Build: `561` · Release ID: `d5644d28-312e-47ac-a210-fb71c069c666`

        Build/package checks do not establish Finder paste, drag-out, native input permissions or physical two-device acceptance. The app zip is not a LAN-signed manifest.

        — 2026-12-06 · Windows 原生客户端随版本发布、配对即组网

        > 过渡提示：已配对设备会自动更新信任关系。

        ### 新功能

        - 配对即加入网络：A-B 与 A-C 配对后，B 与 C 自动互信并直连。
        * 收藏与自定义列表跨设备同步。

        ### 修复

        修复跨设备粘贴弹窗被新复制打断的问题。
        """

        let parsed = UpdateReleaseNotesParser.parse(rawBody: rawBody, publishedAt: "2026-12-06T19:50:18Z")
        #expect(!parsed.isEmpty)
        #expect(parsed.publishedDate == "2026-12-06")
        // Default macOS target strips the Windows-only segment from a multi-topic headline.
        #expect(parsed.headline == "配对即组网")
        #expect(parsed.blocks == [
            .quote("过渡提示：已配对设备会自动更新信任关系。"),
            .heading("新功能"),
            .bullet("配对即加入网络：A-B 与 A-C 配对后，B 与 C 自动互信并直连。"),
            .bullet("收藏与自定义列表跨设备同步。"),
            .heading("修复"),
            .paragraph("修复跨设备粘贴弹窗被新复制打断的问题。"),
        ])

        // Explicit `.all` preserves the full unfiltered multi-platform headline.
        let unfiltered = UpdateReleaseNotesParser.parse(
            rawBody: rawBody,
            publishedAt: "2026-12-06T19:50:18Z",
            targetPlatform: .all
        )
        #expect(unfiltered.headline == "Windows 原生客户端随版本发布、配对即组网")

        // Hand-written notes without boilerplate stay intact and fall back to ISO published_at date.
        let custom = UpdateReleaseNotesParser.parse(
            rawBody: "- 优化自动更新体验\n- 修复剪贴板预览闪烁",
            publishedAt: "2026-12-07T08:00:00Z"
        )
        #expect(custom.headline == nil)
        #expect(custom.publishedDate == "2026-12-07")
        #expect(custom.blocks == [
            .bullet("优化自动更新体验"),
            .bullet("修复剪贴板预览闪烁"),
        ])

        let empty = UpdateReleaseNotesParser.parse(rawBody: "   \n  ", publishedAt: "2026-12-07T08:00:00Z")
        #expect(empty.isEmpty)
        #expect(empty.publishedDate == "2026-12-07")
    }

    @Test func releaseNotesParserFiltersWindowsContentForMacOSAndPreservesSharedItems() {
        let v0134Body = """
        macOS 14+ · Apple Silicon (arm64) and Intel (x86_64)

        The app zip is not a LAN-signed manifest.

        — 2026-12-09 · Windows 安装包启动失败修复

        - 修复 Windows 版装好后启动失败：安装包里的核心库缺少运行库依赖，现已改为静态链接。
        - 设备页去掉多余装饰：本机图标不再带选中圆圈，设备拓扑里的对方电脑不再有底板和选中边框。
        - 官网：首屏三台电脑演示改成浅色液态玻璃版。
        """

        let parsed0134 = UpdateReleaseNotesParser.parse(rawBody: v0134Body, publishedAt: "2026-12-09T15:41:11Z")
        #expect(parsed0134.publishedDate == "2026-12-09")
        #expect(parsed0134.headline == nil)
        #expect(parsed0134.blocks == [
            .bullet("设备页去掉多余装饰：本机图标不再带选中圆圈，设备拓扑里的对方电脑不再有底板和选中边框。"),
            .bullet("官网：首屏三台电脑演示改成浅色液态玻璃版。"),
        ])

        let mixedBody = """
        — 2026-12-07 · Windows 原生客户端、远程应用 Dock 图标与全栈性能优化

        - Windows 原生客户端（x64）首次随版本发布：C++23 协议核心 + WinUI 3 界面，与 macOS 端直接互通。
        - Windows 安装包未做 Authenticode 签名：首次运行会出现 SmartScreen 提示。
        - Windows：设备页按 macOS 环形网络图重做，同步桌面场景排布与显示块圆角。
        - Windows 界面与 macOS 对齐：统一 48 px 原生标题栏。
        - 远程应用独立图标与窗口拖动：每个远程应用在 Dock 中拥有独立图标。
        - 全栈性能优化（macOS + Windows）：
          - macOS 界面与后台：消除空转轮询。
          - Windows 端：修复句柄泄漏。
        - 修复 Mac 的 Windows RemoteApp 目录丢失真实应用图标的问题。

        ### Windows

        - 同步文件暂存抽屉与 1 MiB 分块传输。

        ### 修复

        - 修复 Windows 端 Wi-Fi 探针导入失败。
        """

        let macParsed = UpdateReleaseNotesParser.parse(rawBody: mixedBody, targetPlatform: .macOS)
        #expect(macParsed.headline == "远程应用 Dock 图标与全栈性能优化")
        #expect(macParsed.blocks == [
            .bullet("远程应用独立图标与窗口拖动：每个远程应用在 Dock 中拥有独立图标。"),
            .bullet("全栈性能优化（macOS + Windows）："),
            .bullet("macOS 界面与后台：消除空转轮询。"),
            .bullet("修复 Mac 的 Windows RemoteApp 目录丢失真实应用图标的问题。"),
        ])

        // Windows client view keeps Windows items and drops macOS-only items.
        let winParsed = UpdateReleaseNotesParser.parse(rawBody: mixedBody, targetPlatform: .windows)
        #expect(winParsed.blocks.contains(.bullet("同步文件暂存抽屉与 1 MiB 分块传输。")))
        #expect(!winParsed.blocks.contains(.bullet("macOS 界面与后台：消除空转轮询。")))
    }
}
