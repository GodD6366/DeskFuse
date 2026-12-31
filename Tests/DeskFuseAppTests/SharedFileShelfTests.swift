import AppKit
import DeskFuseAppSupport
import DeskFuseCore
import Network
import Testing
@testable import DeskFuseApp

@MainActor
@Suite(.serialized)
struct SharedFileShelfTests {
    private func until(_ stage: String, _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(15))
        while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(25)) }
        try #require(condition(), "等待超时：\(stage)")
    }

    private func pair(_ controller: DevicesModel, with target: DevicesModel) async throws -> (DevicesPeerSession, DevicesPeerSession) {
        await target.beginAccepting(bindHost: .ipv4(.loopback))
        controller.host = "127.0.0.1"; controller.remotePort = String(try #require(target.port))
        await controller.beginConnecting()
        try await until("配对邀请") { target.pairingRequest != nil }
        target.approvePairing(try #require(target.pairingRequest))
        let sourceID = try #require(controller.identity?.deviceID), targetID = try #require(target.identity?.deviceID)
        try await until("协商共享抽屉") {
            controller.pool.session(for: targetID)?.sharedShelfAvailable == true && target.pool.session(for: sourceID)?.sharedShelfAvailable == true
        }
        return (try #require(controller.pool.session(for: targetID)), try #require(target.pool.session(for: sourceID)))
    }

    @Test(arguments: [MainTransportMode.tcp, .quic])
    func peerShelfIsSeparateFromExplicitSend(_ mode: MainTransportMode) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        func make(_ name: String) -> AppRuntime {
            let dir = root.appendingPathComponent(name, isDirectory: true)
            return AppRuntime(directory: dir, board: .withUniqueName(), ephemeral: true,
                              downloadsDirectory: dir.appendingPathComponent("Downloads", isDirectory: true))
        }
        let source = make("A"), target = make("B")
        defer { source.board.releaseGlobally(); target.board.releaseGlobally() }
        let first = source.devicesModel(), second = target.devicesModel()
        do {
            source.start(); target.start()
            try await until("运行时启动") { source.isReady && target.isReady }
            source.updatePreferences { $0.fileShelfEnabled = true }
            target.updatePreferences { $0.fileShelfEnabled = true }
            await first.start(); await second.start()
            first.mainTransport = mode; second.mainTransport = mode
            let (outgoing, incoming) = try await pair(first, with: second)
            #expect(!first.allowIncomingShelf(outgoing) && !second.allowIncomingShelf(incoming))
            first.addPeerToScreenLayout(outgoing.id.fingerprint)
            first.enableAsInputController()
            try await until("双方加入键鼠布局") { first.allowIncomingShelf(outgoing) && second.allowIncomingShelf(incoming) }
            _ = NSApplication.shared
            source.fileShelf.toggle(runtime: source)
            try await until("两端先展示空抽屉且相对位置一致") {
                source.fileShelf.isVisible && target.fileShelf.isVisible
                    && target.fileShelf.currentAnchor == source.fileShelf.currentAnchor
            }
            source.fileShelf.close()
            try await until("A 关掉抽屉后 B 同步关闭") {
                !source.fileShelf.isVisible && !target.fileShelf.isVisible
            }
            let document = root.appendingPathComponent("暂存样本.txt"), payload = Data("两端文件一致".utf8)
            try payload.write(to: document)
            let generation = target.board.changeCount
            source.fileShelf.add([document])
            try await until("B 可拖出暂存文件") { target.fileShelf.shelf.urls.count == 1 }
            target.fileShelf.show(runtime: target)
            target.updatePreferences { $0.fileShelfEnabled = false }
            try await until("关闭抽屉立即退出共享") {
                !first.allowIncomingShelf(outgoing) && !second.allowIncomingShelf(incoming) && target.fileShelf.shelf.urls.isEmpty
            }
            target.fileShelf.toggle(runtime: target)
            target.fileShelf.show(runtime: target)
            #expect(!NSApp.windows.contains { $0.title == "文件暂存抽屉" && $0.isVisible })
            #expect(source.fileShelf.shelf.urls == [document.standardizedFileURL])
            try FileManager.default.createDirectory(at: target.downloadsDirectory, withIntermediateDirectories: true)
            let ordinary = root.appendingPathComponent("独立发送.txt")
            try payload.write(to: ordinary)
            try await outgoing.sendFiles([ordinary])
            try await until("禁用抽屉不影响普通文件发送") {
                FileManager.default.fileExists(atPath: target.downloadsDirectory.appendingPathComponent(ordinary.lastPathComponent).path)
            }
            target.updatePreferences { $0.fileShelfEnabled = true }
            try await until("重新启用后恢复暂存项") { target.fileShelf.shelf.urls.count == 1 }
            let remote = try #require(target.fileShelf.shelf.urls.first)
            #expect(remote != document && remote.lastPathComponent == document.lastPathComponent)
            #expect(try Data(contentsOf: remote) == payload)
            let download = target.downloadsDirectory.appendingPathComponent(document.lastPathComponent)
            #expect(!FileManager.default.fileExists(atPath: download.path) && target.board.changeCount == generation)
            try FileManager.default.createDirectory(at: target.downloadsDirectory, withIntermediateDirectories: true)
            await source.fileShelf.send(to: outgoing)
            try await until("A 也能主动直发") { FileManager.default.fileExists(atPath: download.path) }
            #expect(try Data(contentsOf: download) == payload)
            target.fileShelf.remove([remote])
            try await until("两端移除同一条目") { source.fileShelf.shelf.urls.isEmpty && target.fileShelf.shelf.urls.isEmpty }
            #expect(try Data(contentsOf: document) == payload)
            target.fileShelf.add([download])
            try await until("反向暂存") { source.fileShelf.shelf.urls.count == 1 }
            first.removePeerFromScreenLayout(outgoing.id.fingerprint)
            try await until("只退出抽屉、保留主连接") { source.fileShelf.shelf.urls.isEmpty && !second.allowIncomingShelf(incoming) }
            #expect(target.fileShelf.shelf.urls == [download.standardizedFileURL] && first.mainActive && second.mainActive)
        } catch {
            try? await source.close(); try? await target.close(); throw error
        }
        try await source.close(); try await target.close()
    }

    @Test func onlyTheControllerRelaysBetweenIncludedPeers() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let runtimes = ["主控", "左屏", "右屏"].map { AppRuntime(directory: root.appendingPathComponent($0), board: .withUniqueName(), ephemeral: true) }
        defer { for runtime in runtimes { runtime.board.releaseGlobally() } }
        let models = runtimes.map { $0.devicesModel() }
        do {
            for runtime in runtimes { runtime.start() }
            try await until("三台运行时启动") { runtimes.allSatisfy(\.isReady) }
            for runtime in runtimes { runtime.updatePreferences { $0.fileShelfEnabled = true; $0.inputFreeHandoff = false } }
            for model in models { await model.start() }
            let (left, fromController) = try await pair(models[0], with: models[1])
            let (right, toController) = try await pair(models[0], with: models[2])
            models[0].addPeerToScreenLayout(left.id.fingerprint)
            models[0].enableAsInputController()
            try await until("左屏就绪") { models[1].allowIncomingShelf(fromController) && models[0].allowIncomingShelf(left) }
            #expect(!models[0].allowIncomingShelf(right) && !models[2].allowIncomingShelf(toController))
            let folder = root.appendingPathComponent("左屏文件夹", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let bytes = Data("取出原内容".utf8)
            try bytes.write(to: folder.appendingPathComponent("文件.txt"))
            runtimes[1].fileShelf.add([folder])
            try await until("左屏文件同步到主控") { runtimes[0].fileShelf.shelf.urls.count == 1 }
            #expect(runtimes[2].fileShelf.shelf.urls.isEmpty)
            models[0].addPeerToScreenLayout(right.id.fingerprint)
            try await until("右屏加入后才收到文件夹") { runtimes[2].fileShelf.shelf.urls.count == 1 }
            let copy = try #require(runtimes[2].fileShelf.shelf.urls.first)
            #expect(try Data(contentsOf: copy.appendingPathComponent("文件.txt")) == bytes)
            runtimes[2].fileShelf.remove([copy])
            try await until("三端一致取走") { runtimes.allSatisfy { $0.fileShelf.shelf.urls.isEmpty } }
            #expect(try Data(contentsOf: folder.appendingPathComponent("文件.txt")) == bytes)
        } catch {
            for runtime in runtimes { try? await runtime.close() }; throw error
        }
        for runtime in runtimes { try await runtime.close() }
    }

}
