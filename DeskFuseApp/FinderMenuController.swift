import AppKit
import DeskFuseAppSupport
import DeskFuseCore

/// Recheck the live device and local preferences at click time. The menu is
/// only a snapshot and may be older than the current connection.
@MainActor
final class FinderMenuController {
    private let bridge = FinderMenuBridge()
    private weak var runtime: AppRuntime?
    private var pasteTask: Task<Void, Never>?

    func start(runtime: AppRuntime) {
        self.runtime = runtime
        bridge.start(state: { [weak self] in
            guard let self, let app = self.runtime, app.isReady else {
                return FinderMenuState(pasteEnabled: false, shelfEnabled: false, peers: [])
            }
            return FinderMenuState(pasteEnabled: app.preferences.pasteAsFileEnabled,
                                   shelfEnabled: app.preferences.fileShelfAvailable,
                                   peers: self.onlinePeers.map {
                FinderMenuPeer(id: $0.id.fingerprint, name: $0.peer.name, canOpen: $0.openFileAvailable)
            })
        }, action: { [weak self] in self?.handle($0) })
    }

    func stop() {
        bridge.stop()
        runtime = nil
        pasteTask?.cancel()
        pasteTask = nil
    }

    private var onlinePeers: [DevicesPeerSession] {
        guard let runtime, runtime.preferences.isFeatureEnabled(.files),
              let model = runtime.devices, model.connectionBlocks.isEmpty else { return [] }
        return model.peers.compactMap { peer in
            guard let session = model.session(for: peer), session.mainActive,
                  !session.isLockScreenConnection, session.filesAvailable else { return nil }
            return session
        }
    }

    private func handle(_ request: FinderMenuRequest) {
        guard let app = runtime, app.isReady, !request.paths.isEmpty,
              request.paths.count <= TransferManifest.maximumEntries,
              request.paths.allSatisfy({ $0.hasPrefix("/") && !$0.utf8.contains(0) }) else { return }
        let urls = request.paths.map { URL(fileURLWithPath: $0) }
        switch request.action {
        case "paste":
            guard urls.count == 1, app.preferences.pasteAsFileEnabled else { return }
            let directory = urls[0]
            if app.remoteClipboardPaste.ownsClipboard {
                guard app.remoteClipboardPaste.commitFilePaste({ [weak self] generation in
                    self?.paste(into: directory, generation: generation)
                }) else {
                    FileDragToast.show("远端内容不可用或正在粘贴，请稍后重试。", title: "粘贴为文件")
                    return
                }
            } else {
                paste(into: directory, generation: app.board.changeCount)
            }
        case "shelf":
            guard app.preferences.fileShelfAvailable else { return }
            app.fileShelf.add(urls)
            app.fileShelf.revealFromShake(runtime: app)
        case "send", "open":
            let open = request.action == "open"
            guard let id = request.peerID, let peer = onlinePeers.first(where: { $0.id.fingerprint == id }),
                  !open || peer.openFileAvailable else {
                FileDragToast.show("请确认所选电脑仍在线并支持此操作。", title: "无法发送")
                return
            }
            if open {
                guard urls.count == 1, let values = try? urls[0].resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
                      values.isRegularFile == true, values.isSymbolicLink != true else {
                    FileDragToast.show("请选择一个普通文件。", title: "在其他电脑打开")
                    return
                }
            }
            Task { [weak self] in
                guard self?.onlinePeers.contains(where: { $0 === peer }) == true else { return }
                do {
                    try await peer.sendFiles(urls, openAfterDownload: open)
                    FileDragToast.show("在「局域网传输」中查看进度。", title: "已向「\(peer.peer.name)」发送请求", success: true)
                } catch {
                    FileDragToast.show(peer.fileSendUnavailableReason ?? "请检查文件读取权限、大小和连接状态。", title: "未能发送文件")
                }
            }
        default: return
        }
    }

    private func paste(into directory: URL, generation: Int) {
        guard let app = runtime, app.preferences.pasteAsFileEnabled else { return }
        guard pasteTask == nil else {
            FileDragToast.show("上一次保存尚未完成，请稍后重试。", title: "粘贴为文件")
            return
        }
        pasteTask = Task { [weak self] in
            defer { if !Task.isCancelled { self?.pasteTask = nil } }
            do {
                try Task.checkCancellation()
                let count = try await PasteAsFile.save(from: app.board, generation: generation, into: directory)
                if count > 0 { FileDragToast.show("已保存 \(count) 项。", title: "粘贴为文件", success: true) }
            } catch AppActionError.clipboardChanged {
                FileDragToast.show("剪贴板已变化，请重新选择粘贴。", title: "未能保存")
            } catch {
                guard !Task.isCancelled else { return }
                FileDragToast.show("请检查剪贴板内容和目标文件夹的写入权限。", title: "未能粘贴为文件")
            }
        }
    }

    static func openReceivedFile(_ receipt: DeliveredTransferFile) {
        guard let url = receipt.currentURL else { return }
        // Only passive document/media types are opened. The sender cannot
        // supply a path, application, scheme or command to the receiver.
        let extensions: Set<String> = [
            "txt", "pdf", "png", "jpg", "jpeg", "gif", "bmp", "webp", "heic", "heif",
            "tiff", "tif", "avif", "mp3", "wav", "m4a", "mp4", "mov"
        ]
        guard extensions.contains(url.pathExtension.lowercased()),
              (try? url.resourceValues(forKeys: [.isAliasFileKey]).isAliasFile) == false,
              NSWorkspace.shared.open(url) else {
            NSWorkspace.shared.activateFileViewerSelecting([url])
            FileDragToast.show("已在访达中选中，请确认文件类型后手动打开。", title: "文件已接收")
            return
        }
    }
}
