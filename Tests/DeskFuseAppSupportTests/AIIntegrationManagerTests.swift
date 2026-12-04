import DeskFuseAppSupport
import DeskFuseCore
import Foundation
import Testing

struct AIIntegrationManagerTests {
    @Test
    func installsCanonicalSkillInAgentsDirAndSymlinksPerAgentWithSilentCLI() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("df-ai-mgr-\(UUID().uuidString.prefix(8))", isDirectory: true)
        let home = root.appendingPathComponent("home", isDirectory: true)
        let binDir = root.appendingPathComponent("bin", isDirectory: true)
        let fakeCLI = root.appendingPathComponent("DeskFuse.app/Contents/Helpers/deskfuse")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: binDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: fakeCLI.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: fakeCLI)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeCLI.path)
        defer { try? FileManager.default.removeItem(at: root) }

        let manager = NativeAIIntegrationManager(
            homeDirectory: home,
            binDirectories: [binDir],
            bundledCLIExecutable: fakeCLI
        )

        #expect(manager.skillState(for: .claudeCode) == .notInstalled)
        #expect(manager.skillState(for: .codex) == .notInstalled)

        // Installing Claude Code skill writes canonical ~/.agents/skills/deskfuse/SKILL.md, symlinks ~/.claude/skills/deskfuse, and silently links CLI.
        let claudeFile = try manager.installSkill(for: .claudeCode)
        #expect(FileManager.default.fileExists(atPath: manager.canonicalSkillFileURL.path))
        #expect(FileManager.default.fileExists(atPath: claudeFile.path))
        let claudeDest = try FileManager.default.destinationOfSymbolicLink(atPath: AIAgentTarget.claudeCode.linkDirectory(home: home).path)
        #expect(URL(fileURLWithPath: claudeDest).standardizedFileURL.path == manager.canonicalSkillDirectory.standardizedFileURL.path)
        #expect(manager.skillState(for: .claudeCode) == .installed(version: NativeAIIntegrationManager.skillVersion))
        #expect(manager.cliState() == .installed(linkPath: binDir.appendingPathComponent("deskfuse").path, targetPath: fakeCLI.standardizedFileURL.path))

        // Install Codex symlink as well.
        _ = try manager.installSkill(for: .codex)
        #expect(manager.skillState(for: .codex) == .installed(version: NativeAIIntegrationManager.skillVersion))

        // Simulate outdated canonical skill and verify sync updates it cleanly.
        try Data("<!-- deskfuse-skill-version: 0 -->\nold\n".utf8).write(to: manager.canonicalSkillFileURL)
        #expect(manager.skillState(for: .claudeCode) == .needsUpdate(installedVersion: "0", currentVersion: NativeAIIntegrationManager.skillVersion))
        let updated = manager.syncInstalledSkillsIfNeeded()
        #expect(updated.contains(.claudeCode))
        #expect(manager.skillState(for: .claudeCode) == .installed(version: NativeAIIntegrationManager.skillVersion))

        // Uninstalling Claude Code keeps canonical skill alive while Codex still links to it.
        try manager.uninstallSkill(for: .claudeCode)
        #expect(manager.skillState(for: .claudeCode) == .notInstalled)
        #expect(FileManager.default.fileExists(atPath: manager.canonicalSkillFileURL.path))
        #expect(manager.skillState(for: .codex) == .installed(version: NativeAIIntegrationManager.skillVersion))

        // Uninstalling last target removes canonical directory too.
        try manager.uninstallSkill(for: .codex)
        #expect(!FileManager.default.fileExists(atPath: manager.canonicalSkillDirectory.path))

        // Verify MCP config generators.
        let claudeCmd = NativeAIIntegrationManager.claudeCodeMCPCommand(mcpURL: "http://127.0.0.1:27182/v1/mcp", apiKey: "df_abc")
        #expect(claudeCmd.contains("claude mcp add --transport http deskfuse http://127.0.0.1:27182/v1/mcp"))
        #expect(claudeCmd.contains("Bearer df_abc"))
        let codexToml = NativeAIIntegrationManager.codexMCPTomlConfig(mcpURL: "http://127.0.0.1:27182/v1/mcp", apiKey: "df_abc")
        #expect(codexToml.contains("[mcp_servers.deskfuse]"))
        let genericJSON = NativeAIIntegrationManager.genericMCPJSONConfig(mcpURL: "http://127.0.0.1:27182/v1/mcp", apiKey: "df_abc")
        #expect(genericJSON.contains("\"mcpServers\""))
    }

    @Test
    func generatedSkillFrontmatterIsValidYAML() throws {
        let markdown = NativeAIIntegrationManager.skillMarkdown()
        let lines = markdown.components(separatedBy: "\n")
        #expect(lines.first == "---")
        let closingIndex = try #require(lines.dropFirst().firstIndex(of: "---"))
        let frontmatterLines = Array(lines[1..<closingIndex])
        #expect(frontmatterLines.contains("name: deskfuse"))
        let descLine = try #require(frontmatterLines.first { $0.hasPrefix("description:") })
        let descValue = descLine.dropFirst("description:".count).trimmingCharacters(in: .whitespaces)
        // Quoted YAML scalar avoids `mapping values are not allowed` errors in strict YAML parsers (e.g. Pi).
        #expect(descValue.hasPrefix("\"") && descValue.hasSuffix("\""))
        let inner = String(descValue.dropFirst().dropLast())
        #expect(!inner.contains("\n"))
    }

    @Test
    func refusesToOverwriteNonDeskFuseBinaryAtTargetPath() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("df-ai-conflict-\(UUID().uuidString.prefix(8))", isDirectory: true)
        let binDir = root.appendingPathComponent("bin", isDirectory: true)
        let fakeCLI = root.appendingPathComponent("DeskFuse.app/Contents/Helpers/deskfuse")
        try FileManager.default.createDirectory(at: binDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: fakeCLI.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("#!/bin/sh\n".utf8).write(to: fakeCLI)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeCLI.path)
        let occupying = binDir.appendingPathComponent("deskfuse")
        try Data("other-tool".utf8).write(to: occupying)
        defer { try? FileManager.default.removeItem(at: root) }

        let manager = NativeAIIntegrationManager(
            homeDirectory: root,
            binDirectories: [binDir],
            bundledCLIExecutable: fakeCLI
        )

        #expect(throws: AIIntegrationError.pathOccupied(occupying.path)) {
            _ = try manager.installCLI()
        }
    }

    @Test
    func timelineStorePersistsCapsAndClearsRecords() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("df-ai-timeline-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let store = NativeCLITimelineStore(directory: root, maxRecords: 2)
        let r1 = CLICallRecord(durationMs: 4, source: .mcp, command: "status", category: .system, summary: "查看状态", ok: true)
        let r2 = CLICallRecord(durationMs: 12, source: .cli, command: "clip.search", category: .clipboard, summary: "搜索剪贴板", ok: true)
        let r3 = CLICallRecord(durationMs: 7, source: .mcp, command: "send.files", category: .files, summary: "发送文件", ok: false, errorCode: .unavailable, errorMessage: "离线")

        await store.save([r1, r2, r3])
        let loaded = await store.load()
        #expect(loaded.count == 2)
        #expect(loaded[0].source == .mcp)
        #expect(loaded[1].source == .cli)

        await store.clear()
        let afterClear = await store.load()
        #expect(afterClear.isEmpty)
    }

    @Test
    func callerLabelIdentifiesAgentsAndShells() {
        #expect(CLICallerResolver.inferDisplayLabel(processName: "deskfuse", parentName: "node", ancestry: ["deskfuse", "zsh", "claude"]) == "Claude Code")
        #expect(CLICallerResolver.inferDisplayLabel(processName: "deskfuse", parentName: "codex", ancestry: ["deskfuse", "codex"]) == "Codex")
        #expect(CLICallerResolver.inferDisplayLabel(processName: "deskfuse", parentName: "zsh", ancestry: ["deskfuse", "zsh"]) == "终端 (zsh)")
    }
}
