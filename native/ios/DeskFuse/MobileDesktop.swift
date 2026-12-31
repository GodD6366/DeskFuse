import AVFoundation
import Combine
import Foundation

/// Viewer only. The existing authenticated main connection owns the optional DF2VIEW1 stream.
@MainActor
final class MobileDesktop: ObservableObject {
    @Published private(set) var displays: [RemoteDisplayInfo] = []
    @Published private(set) var listing = false
    @Published private(set) var notice: String?
    @Published private(set) var inputPermitted = false
    @Published private(set) var operating = false
    @Published private(set) var supports4K = false
    @Published private(set) var quality = RemoteQualityPreset.smooth
    @Published private(set) var logicalSize: CGSize = .zero
    @Published private(set) var hasFrame = false

    let video = AVSampleBufferDisplayLayer()
    private let builder = RemoteSampleBufferBuilder()
    private weak var main: NativeMainNode?
    private var decoder = RemoteViewDecoder()
    private var requestID: UUID?
    private var sessionID: UUID?
    private var displayID: UInt32?
    private var receivedSurface = false
    private var deadline: Task<Void, Never>?
    private var lastKeyRequest: ContinuousClock.Instant?
    private var pending: [RemoteControlPacket] = []
    private var retry: Task<Void, Never>?
    private var stalledSince: ContinuousClock.Instant?

    init(main: NativeMainNode) {
        self.main = main
        video.videoGravity = .resize
        main.onViewReadable = { [weak self] in self?.readAvailable() }
        main.onViewClosed = { [weak self] in self?.channelClosed() }
    }

    func refresh() {
        guard !listing, sessionID == nil else { return }
        notice = nil
        let id = UUID()
        requestID = id
        listing = true
        waitForResponse()
        send(.listDisplays(requestID: id))
    }

    func start(_ display: RemoteDisplayInfo) {
        stop()
        guard displays.contains(where: { $0.displayID == display.displayID }) else {
            notice = "显示器已变更，请返回并刷新列表。"
            return
        }
        let id = UUID()
        sessionID = id
        displayID = display.displayID
        if quality == .uhd { quality = .balanced }
        waitForResponse()
        send(.startDesktop(sessionID: id, displayID: display.displayID, quality: quality))
    }

    func updateQuality(_ preset: RemoteQualityPreset) {
        guard let id = sessionID, preset != quality, preset != .uhd || supports4K else { return }
        quality = preset
        send(.updateQuality(sessionID: id, quality: preset))
    }

    func setOperating(_ enabled: Bool) {
        guard let id = sessionID else { return }
        if enabled {
            guard inputPermitted, hasFrame else { return }
            operating = true
        } else if operating {
            operating = false
            pending.removeAll(where: Self.isInput)
            send(.releaseInput(sessionID: id))
        }
    }

    func mouse(at point: CGPoint, action: RemoteMouseEvent.Action, button: UInt8 = 0, count: UInt8 = 1) {
        guard let id = controlID else { return }
        send(.mouse(sessionID: id, event: RemoteMouseEvent(x: point.x, y: point.y, action: action,
                                                           button: button, clickCount: count)))
    }

    func scroll(at point: CGPoint, delta: CGPoint) {
        guard let id = controlID else { return }
        send(.scroll(sessionID: id, event: RemoteScrollEvent(x: point.x, y: point.y, deltaX: delta.x,
                                                             deltaY: delta.y, continuous: true)))
    }

    func key(_ code: UInt16) {
        guard let id = controlID else { return }
        send(.key(sessionID: id, event: RemoteKeyEvent(keyCode: code, action: .down)))
        guard controlID == id else { return }
        send(.key(sessionID: id, event: RemoteKeyEvent(keyCode: code, action: .up)))
    }

    func text(_ text: String) {
        guard let id = controlID, !text.isEmpty, text.utf8.count <= Self.textLimit else { return }
        send(.textCommit(sessionID: id, text: text))
    }

    static let textLimit = 1024
    private var controlID: UUID? { hasFrame && operating && inputPermitted ? sessionID : nil }

    /// Stop input before stopping capture. Do not close main or disturb the separate keyboard lease.
    func stop() {
        let oldSession = sessionID
        clearSession()
        if let oldSession, main?.isViewOpen == true {
            send(.releaseInput(sessionID: oldSession))
            if main?.isViewOpen == true { send(.stop(sessionID: oldSession)) }
        }
    }

    func leave() {
        stop()
        displays = []
    }

    func disconnect() {
        leave()
        main?.onViewReadable = {}
        main?.onViewClosed = {}
        main?.closeView()
        main = nil
        resetQueue()
    }

    private func clearSession() {
        deadline?.cancel()
        deadline = nil
        // Backpressure must not let an abandoned capture or input request start after leaving.
        pending.removeAll {
            switch $0 {
            case .releaseInput, .stop: false
            default: true
            }
        }
        if pending.isEmpty {
            retry?.cancel()
            retry = nil
            stalledSince = nil
        }
        requestID = nil
        listing = false
        displayID = nil
        sessionID = nil
        operating = false
        inputPermitted = false
        receivedSurface = false
        supports4K = false
        lastKeyRequest = nil
        logicalSize = .zero
        hasFrame = false
        builder.reset()
        video.sampleBufferRenderer.flush(removingDisplayedImage: true, completionHandler: nil)
        notice = nil
    }

    private func waitForResponse() {
        deadline?.cancel()
        deadline = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(12)) } catch { return }
            guard let self else { return }
            let error = self.listing ? "未收到显示器列表，请检查电脑的远程控制开关并刷新。" : "未能显示画面，请检查录屏权限或网络后重试。"
            self.stop()
            self.notice = error
        }
    }

    private func readAvailable() {
        guard let main else { return }
        do {
            while main.isViewOpen {
                let data = try main.readView()
                if data.isEmpty { return }
                for packet in try decoder.append(data) {
                    switch packet {
                    case .video(let frame) where frame.sessionID == sessionID:
                        render(frame)
                    case .control(let control):
                        receive(control)
                    default: break
                    }
                    if !main.isViewOpen { return }
                }
            }
        } catch {
            failChannel()
        }
    }

    private func receive(_ packet: RemoteControlPacket) {
        switch packet {
        case let .listDisplays(id), let .listApplications(id),
             let .startDesktop(id, _, _), let .startVirtualDesktop(id, _, _, _, _),
             let .startApplication(id, _, _, _, _, _, _, _):
            send(.failure(sessionID: id, message: "此设备只能查看电脑桌面。", code: .permissionDenied))
        case let .displays(id, items) where requestID == id:
            deadline?.cancel()
            requestID = nil
            listing = false
            var seen: Set<UInt32> = []
            displays = items.filter { !$0.isVirtual && $0.width > 0 && $0.height > 0 && seen.insert($0.id).inserted }
            if displays.isEmpty { notice = "电脑没有可用的物理显示器，请检查连接并刷新。" }
        case let .surface(metadata) where metadata.sessionID == sessionID:
            guard metadata.kind == .desktop, !metadata.isVirtualDisplay, metadata.displayID == displayID else {
                stop()
                notice = "电脑显示器已变更，请返回并刷新列表。"
                return
            }
            receivedSurface = true
            supports4K = metadata.supports4K == true
            if !metadata.inputPermitted { setOperating(false) }
            inputPermitted = metadata.inputPermitted
            if hasFrame { deadline?.cancel() }
        case let .failure(id, _, code) where id == requestID || id == sessionID:
            let wasListing = listing
            stop()
            switch code {
            case .permissionDenied: notice = "电脑未授权，请检查远程控制和屏幕录制权限。"
            case .screenLocked: notice = "请先在电脑上解锁，再重试。"
            case .concurrencyLimitReached: notice = "电脑正在共享其他桌面，请稍后重试。"
            default: notice = wasListing ? "取不到显示器列表，请在电脑端开启远程控制并恢复共享。" : "电脑无法共享该桌面，请检查远程控制和屏幕录制权限。"
            }
        case let .stop(id) where id == sessionID:
            clearSession()
            notice = "电脑已停止共享。"
        default:
            // This peer cannot list, capture, or control anything on the phone.
            break
        }
    }

    private func render(_ frame: RemoteStreamFrame) {
        let renderer = video.sampleBufferRenderer
        if renderer.status == .failed || renderer.requiresFlushToResumeDecoding {
            renderer.flush()
            builder.reset()
        }
        do {
            guard let sample = try builder.makeSampleBuffer(from: frame), renderer.isReadyForMoreMediaData else {
                recoverVideo()
                return
            }
            let size = CGSize(width: CGFloat(frame.logicalWidth), height: CGFloat(frame.logicalHeight))
            if logicalSize != size { logicalSize = size }
            renderer.enqueue(sample)
            if !hasFrame {
                hasFrame = true
                if receivedSurface { deadline?.cancel() }
            }
        } catch {
            recoverVideo()
        }
    }

    private func recoverVideo() {
        guard let id = sessionID else { return }
        builder.reset()
        if hasFrame {
            setOperating(false)
            hasFrame = false
            video.sampleBufferRenderer.flush()
            waitForResponse()
        }
        let now = ContinuousClock.now
        if let lastKeyRequest, now - lastKeyRequest < .milliseconds(650) { return }
        lastKeyRequest = now
        send(.requestKeyFrame(sessionID: id))
    }

    private nonisolated static func isInput(_ packet: RemoteControlPacket) -> Bool {
        switch packet {
        case .mouse, .scroll, .key, .textCommit: true
        default: false
        }
    }

    private func send(_ packet: RemoteControlPacket) {
        guard let main, main.supportsRemoteView else { failChannel(); return }
        do {
            if !main.isViewOpen { try main.prepareView() }
        } catch {
            failChannel()
            return
        }
        if case .mouse(_, let event) = packet, event.action == .drag,
           case .mouse(_, let previous) = pending.last, previous.action == .drag {
            pending.removeLast()
        }
        guard pending.count < 96 else { failChannel(); return }
        pending.append(packet)
        if retry == nil { flushPackets() }
    }

    /// Only small control packets travel out. Bound both the backlog and the wait for a writable stream.
    private func flushPackets() {
        guard let main else { return }
        while let first = pending.first {
            do {
                let data = try RemoteViewPacket.control(first).framed()
                guard data.count <= TCPFrame.maximumPayload else { throw ControlProtocolError.tooLarge }
                try main.writeView(data)
                pending.removeFirst()
                stalledSince = nil
            } catch TCPMuxError.backpressure {
                let now = ContinuousClock.now
                if let stalledSince, now - stalledSince > .seconds(2) { failChannel(); return }
                if stalledSince == nil { stalledSince = now }
                retry = Task { [weak self] in
                    do { try await Task.sleep(for: .milliseconds(8)) } catch { return }
                    self?.retry = nil
                    self?.flushPackets()
                }
                return
            } catch {
                failChannel()
                return
            }
        }
    }

    private func resetQueue() {
        retry?.cancel()
        retry = nil
        stalledSince = nil
        pending = []
        decoder = RemoteViewDecoder()
    }

    private func failChannel() {
        if main?.isViewOpen == true { main?.closeView() }
        else { channelClosed() }
    }

    private func channelClosed() {
        let interrupted = listing || sessionID != nil
        resetQueue()
        clearSession()
        if interrupted { notice = "远程画面通道已断开，请重试。遥控仍可单独使用。" }
    }
}
