import AppKit
import DeskFuseCore
import ImageIO

@MainActor
final class RemoteViewSession: ObservableObject {
    @Published private(set) var targets: [RemoteViewTarget] = []
    @Published private(set) var activeKind: RemoteViewKind?
    @Published private(set) var activeTarget: RemoteViewTarget?
    @Published private(set) var image: NSImage?
    @Published private(set) var notice: String?
    @Published private(set) var loadingTargets = false
    @Published private(set) var loadingFirstFrame = false
    @Published private(set) var sharing = false
    @Published private var hostStopped = false

    private weak var main: NativeMainNode?
    private let capture = RemoteViewCapture()
    private var decoder = RemoteViewDecoder()
    private var outgoing: [Data] = []
    private var writer: Task<Void, Never>?
    private var service: Task<Void, Never>?
    private var timer: Task<Void, Never>?
    private var viewerID: UUID?
    private var hostID: UUID?
    private var targetID: UUID?
    private var frameInFlight = false

    var loading: Bool { loadingTargets || loadingFirstFrame }
    var sharingPaused: Bool { hostStopped }

    init(main: NativeMainNode) {
        self.main = main
        main.onViewReady = { [weak self] in self?.handleViewReady() }
        main.onViewReadable = { [weak self] in try self?.read() }
        main.onViewClosed = { [weak self] in self?.handleStreamClosed() }
    }

    func list(_ kind: RemoteViewKind) {
        guard let main, main.supportsRemoteView else {
            notice = "设备尚未建立远程查看通道，请重新连接设备。"
            return
        }
        if !main.isViewOpen {
            try? main.prepareView()
        }
        finishViewing()
        let id = UUID()
        viewerID = id
        activeKind = kind
        loadingTargets = true
        notice = nil
        enqueue(.list(id, kind))
        watch(id)
    }

    func select(_ target: RemoteViewTarget) {
        guard let id = viewerID, !loadingTargets else { return }
        timer?.cancel()
        timer = nil
        activeTarget = target
        targetID = target.id
        image = nil
        notice = nil
        loadingFirstFrame = true
        frameInFlight = false
        requestFrame(id, target.id)
    }

    func backToTargets() {
        timer?.cancel()
        timer = nil
        activeTarget = nil
        targetID = nil
        image = nil
        loadingFirstFrame = false
        frameInFlight = false
    }

    func finishViewing() {
        if let id = viewerID { enqueue(.end(id)) }
        resetViewer()
    }

    func stopSharing() {
        hostStopped = true
        if let id = hostID { enqueue(.failure(id, "对方已停止共享。")) }
        resetHost()
    }

    func allowSharing() { hostStopped = false }

    func disconnect() {
        resetViewer()
        resetHost()
        main = nil
        writer?.cancel()
        writer = nil
        outgoing.removeAll()
        decoder = RemoteViewDecoder()
        notice = "远程画面通道已断开，请重新连接设备。"
    }

    private func handleViewReady() {
        if !outgoing.isEmpty, writer == nil {
            writer = Task { [weak self] in await self?.pump() }
        }
    }

    private func handleStreamClosed() {
        let wasViewing = viewerID != nil || loadingTargets || loadingFirstFrame || image != nil
        resetViewer()
        resetHost()
        writer?.cancel()
        writer = nil
        outgoing.removeAll()
        decoder = RemoteViewDecoder()
        if wasViewing {
            notice = "远程画面通道已中断，可点击刷新重试。"
        }
    }

    private func resetViewer() {
        timer?.cancel()
        timer = nil
        viewerID = nil
        activeKind = nil
        activeTarget = nil
        targetID = nil
        targets = []
        image = nil
        loadingTargets = false
        loadingFirstFrame = false
        frameInFlight = false
    }

    private func resetHost() {
        service?.cancel()
        service = nil
        hostID = nil
        sharing = false
    }

    private func enqueue(_ packet: RemoteViewPacket) {
        guard main != nil else { return }
        guard outgoing.count < 8, let data = try? packet.framed() else {
            main?.closeView()
            return
        }
        outgoing.append(data)
        guard writer == nil else { return }
        writer = Task { [weak self] in await self?.pump() }
    }

    private func pump() async {
        defer { writer = nil }
        do {
            while let data = outgoing.first, let main, !Task.isCancelled {
                let deadline = ContinuousClock.now.advanced(by: .seconds(5))
                var offset = 0
                while offset < data.count {
                    try Task.checkCancellation()
                    let end = min(offset + TCPFrame.maximumPayload, data.count)
                    do {
                        try main.writeView(data.subdata(in: offset..<end))
                        offset = end
                    } catch TCPMuxError.backpressure {
                        guard ContinuousClock.now < deadline else { throw TCPMuxError.backpressure }
                        try await Task.sleep(for: .milliseconds(10))
                    } catch ControlProtocolError.notReady where main.supportsRemoteView && !main.isViewOpen {
                        guard ContinuousClock.now < deadline else { throw ControlProtocolError.notReady }
                        try await Task.sleep(for: .milliseconds(15))
                    }
                }
                outgoing.removeFirst()
            }
        } catch is CancellationError {
            return
        } catch {
            main?.closeView()
        }
    }

    private func read() throws {
        guard let main else { return }
        while true {
            let part = try main.readView()
            guard !part.isEmpty else { return }
            for packet in try decoder.append(part) { try receive(packet) }
        }
    }

    private func receive(_ packet: RemoteViewPacket) throws {
        switch packet {
        case let .list(id, kind):
            guard !hostStopped else {
                enqueue(.failure(id, "对方已暂停共享。"))
                return
            }
            if hostID != nil || service != nil {
                resetHost()
            }
            hostID = id
            sharing = true
            serve(id) { .targets(id, try await self.capture.targets(kind)) }
        case let .frame(id, target):
            guard hostID == id, !hostStopped else { return }
            if service != nil {
                service?.cancel()
                service = nil
            }
            serve(id) { .image(id, target, try await self.capture.frame(target)) }
        case let .end(id):
            if hostID == id { resetHost() }
        case let .targets(id, items):
            guard viewerID == id, targetID == nil, loadingTargets else { return }
            guard items.count <= 128, Set(items.map { $0.id }).count == items.count else {
                throw ControlProtocolError.malformed
            }
            timer?.cancel()
            timer = nil
            targets = items
            loadingTargets = false
            if items.isEmpty {
                notice = activeKind == .application
                    ? "对方当前没有可查看的应用窗口。"
                    : "对方没有可查看的显示器。"
            }
        case let .image(id, frameTarget, bytes):
            guard id == viewerID, let currentTargetID = targetID, frameTarget == currentTargetID, frameInFlight else { return }
            guard let source = CGImageSourceCreateWithData(bytes as CFData, nil),
                  CGImageSourceGetCount(source) == 1,
                  let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any],
                  let width = props[kCGImagePropertyPixelWidth as String] as? Int, (1...1440).contains(width),
                  let height = props[kCGImagePropertyPixelHeight as String] as? Int, (1...1440).contains(height),
                  let frame = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
                throw ControlProtocolError.malformed
            }
            image = NSImage(cgImage: frame, size: NSSize(width: width, height: height))
            loadingFirstFrame = false
            frameInFlight = false
            timer?.cancel()
            timer = Task { [weak self] in
                do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
                self?.requestFrame(id, currentTargetID)
            }
        case let .failure(id, reason):
            guard id == viewerID else { return }
            finishViewing()
            notice = String(reason.prefix(200))
        }
    }

    private func serve(_ id: UUID, work: @escaping @MainActor () async throws -> RemoteViewPacket) {
        service = Task { [weak self] in
            guard let self else { return }
            do {
                let response = try await work()
                guard !Task.isCancelled, hostID == id else { return }
                enqueue(response)
                service = nil
            } catch {
                guard !Task.isCancelled, hostID == id else { return }
                enqueue(.failure(id, (error as? RemoteViewFailure)?.rawValue ?? "无法采集目标。请确认对端已解锁、窗口仍然打开，并检查录屏权限。"))
                resetHost()
            }
        }
    }

    private func watch(_ id: UUID) {
        timer?.cancel()
        timer = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(8)) } catch { return }
            guard let self, viewerID == id else { return }
            finishViewing()
            notice = "对方没有响应，请检查连接后重试。"
        }
    }

    private func requestFrame(_ id: UUID, _ target: UUID) {
        guard id == viewerID, target == targetID, !frameInFlight else { return }
        frameInFlight = true
        if image == nil { loadingFirstFrame = true }
        enqueue(.frame(id, target))
        watch(id)
    }
}
