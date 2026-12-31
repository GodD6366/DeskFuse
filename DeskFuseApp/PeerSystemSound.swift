@preconcurrency import AVFoundation
import DeskFuseCore
@preconcurrency import ScreenCaptureKit
import SwiftUI

/// The serial capture queue is the only writer of the packet accumulator.
/// A size-one stream drops stale sound while the main actor handles input.
private final class SystemSoundOutput: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    let frames = AsyncStream<Data>.makeStream(bufferingPolicy: .bufferingNewest(1))
    private var packet = Data([2])

    func stream(_ stream: SCStream, didStopWithError error: any Error) {
        frames.continuation.finish()
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .audio, sample.isValid, let description = sample.formatDescription,
              let format = CMAudioFormatDescriptionGetStreamBasicDescription(description)?.pointee,
              format.mFormatID == kAudioFormatLinearPCM, format.mSampleRate == 48_000,
              format.mChannelsPerFrame == 1, format.mBitsPerChannel == 32,
              format.mFormatFlags & kAudioFormatFlagIsFloat != 0 else {
            if type == .audio && sample.isValid { frames.continuation.finish() }
            return
        }
        var block: CMBlockBuffer?
        var buffers = AudioBufferList()
        guard CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sample, bufferListSizeNeededOut: nil, bufferListOut: &buffers,
            bufferListSize: MemoryLayout<AudioBufferList>.size, blockBufferAllocator: nil,
            blockBufferMemoryAllocator: nil, flags: 0, blockBufferOut: &block
        ) == noErr, buffers.mNumberBuffers == 1, let bytes = buffers.mBuffers.mData else { return }
        withExtendedLifetime(block) {
            let values = bytes.assumingMemoryBound(to: Float.self)
            for i in 0..<Int(buffers.mBuffers.mDataByteSize) / 4 {
                let value = values[i]
                let pcm = UInt16(bitPattern: Int16((value.isFinite ? max(-1, min(1, value)) : 0) * 32767))
                packet.append(UInt8(truncatingIfNeeded: pcm))
                packet.append(UInt8(pcm >> 8))
                if packet.count == 1921 {
                    frames.continuation.yield(packet)
                    packet = Data([2])
                }
            }
        }
    }
}

@MainActor
final class PeerSystemSound: ObservableObject {
    enum Mode: Int { case off, share, listen }
    @Published private(set) var mode: Mode = .off
    @Published private(set) var status = ""
    @Published var volume: Double = 0.75 { didSet { player?.volume = Float(volume) } }
    private static let sessions = NSHashTable<PeerSystemSound>.weakObjects()
    private weak var node: NativeMainNode?
    private var lastFrame: UInt64?
    private var inactivity: Task<Void, Never>?
    private var subscribed = false
    private var capture: Task<Void, Never>?
    private var generation = UUID()
    private var engine: AVAudioEngine?
    private var player: AVAudioPlayerNode?
    private var pending = 0
    private var dropped = 0
    private var packets = 0
    private var outputChange: NSObjectProtocol?

    func bind(_ node: NativeMainNode) {
        disconnect()
        self.node = node
        Self.sessions.add(self)
        node.onSystemSound = { [weak self, weak node] bytes in
            guard let self, let node, self.node === node, node.soundAvailable else { return }
            switch bytes.first {
            case 0, 1:
                self.subscribed = bytes.first == 1
                if self.mode == .share { self.updateCapture() }
            case 2: self.play(bytes)
            default: break
            }
        }
    }

    func disconnect() {
        set(.off)
        Self.sessions.remove(self)
        node = nil
        subscribed = false
    }

    func set(_ next: Mode) {
        if mode == .listen { try? node?.sendSystemSound(Data([0])) }
        generation = UUID()
        inactivity?.cancel()
        inactivity = nil
        lastFrame = nil
        capture?.cancel()
        capture = nil
        if let outputChange { NotificationCenter.default.removeObserver(outputChange) }
        outputChange = nil
        player?.stop()
        engine?.stop()
        player = nil
        engine = nil
        pending = 0
        packets = 0
        dropped = 0
        mode = .off
        status = ""
        guard next != .off, let node, node.soundAvailable else { return }
        guard !Self.sessions.allObjects.contains(where: { $0 !== self && $0.mode != .off && $0.mode != next }) else {
            status = "请先关闭其他设备上相反方向的声音共享，以免回音"
            return
        }
        mode = next
        if next == .share { updateCapture(); return }
        do {
            try node.sendSystemSound(Data([1]))
            status = "等待对方选择共享系统声音"
            inactivity = Task { [weak self] in
                while !Task.isCancelled {
                    do { try await Task.sleep(for: .seconds(1)) } catch { return }
                    guard let self, self.mode == .listen else { return }
                    if let last = self.lastFrame, NativePairingClock.milliseconds > last + 1500 {
                        self.lastFrame = nil
                        self.packets = 0
                        self.status = "暂未收到声音，请检查对方播放和共享状态"
                    }
                }
            }
        } catch {
            mode = .off
            status = "无法请求播放，请检查连接"
        }
    }

    private func updateCapture() {
        guard subscribed else {
            capture?.cancel()
            capture = nil
            status = "等待对方选择播放"
            return
        }
        guard capture == nil else { return }
        status = "正在请求系统音频录制权限…"
        let token = generation
        capture = Task { [weak self] in
            do {
                let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
                try Task.checkCancellation()
                guard let display = content.displays.first else { throw CancellationError() }
                let filter = SCContentFilter(display: display, excludingWindows: [])
                let config = SCStreamConfiguration()
                config.width = 2
                config.height = 2
                config.minimumFrameInterval = CMTime(value: 1, timescale: 1)
                config.capturesAudio = true
                config.excludesCurrentProcessAudio = true
                config.sampleRate = 48_000
                config.channelCount = 1
                let output = SystemSoundOutput()
                let stream = SCStream(filter: filter, configuration: config, delegate: output)
                try stream.addStreamOutput(output, type: .audio,
                                           sampleHandlerQueue: DispatchQueue(label: "cc.godd.deskfuse.system-sound"))
                try await stream.startCapture()
                if !Task.isCancelled { self?.status = "正在共享本机系统声音" }
                for await data in output.frames.stream {
                    guard !Task.isCancelled, let self, self.generation == token,
                          let node = self.node, node.soundAvailable, self.subscribed else { break }
                    do { try node.sendSystemSound(data) } catch { self.dropped += 1 }
                    self.record("正在共享")
                }
                try? await stream.stopCapture()
            } catch { }
            guard !Task.isCancelled, let self, self.generation == token else { return }
            self.set(.off)
            self.status = "采集已停止，请检查录制权限和音频格式"
        }
    }

    private func record(_ message: String) {
        packets += 1
        if packets == 1 || packets % 50 == 0 {
            status = "\(message) · 48 kHz · 已丢弃 \(dropped) 帧"
        }
    }

    private func play(_ bytes: Data) {
        guard mode == .listen, bytes.count == 1921,
              let format = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 1) else { return }
        let token = generation
        lastFrame = NativePairingClock.milliseconds
        if engine == nil {
            let graph = AVAudioEngine()
            let source = AVAudioPlayerNode()
            graph.attach(source)
            graph.connect(source, to: graph.mainMixerNode, format: format)
            source.volume = Float(volume)
            do { try graph.start() } catch {
                set(.off)
                status = "无法打开当前音频输出"
                return
            }
            engine = graph
            player = source
            outputChange = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange,
                                                                  object: graph, queue: .main) { [weak self] _ in
                Task { @MainActor in
                    guard let self, self.generation == token else { return }
                    self.set(.off)
                    self.status = "音频输出已变化，确认播放设备后再开启"
                }
            }
        }
        guard let player, engine?.isRunning == true, pending < 5,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 960),
              let samples = buffer.floatChannelData?[0] else { dropped += 1; return }
        buffer.frameLength = 960
        bytes.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            for i in 0..<960 {
                samples[i] = Float(Int16(littleEndian: raw.loadUnaligned(fromByteOffset: 1 + 2 * i, as: Int16.self))) / 32768
            }
        }
        pending += 1
        player.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.generation == token else { return }
                self.pending = max(0, self.pending - 1)
            }
        }
        if !player.isPlaying { player.play() }
        record("正在播放")
    }
}

struct PeerSystemSoundControls: View {
    @ObservedObject var sound: PeerSystemSound
    let available: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: DFSpace.m) {
            Text("系统声音").font(DFType.section)
            DFSegmented<PeerSystemSound.Mode>(
                options: [(.off, "关闭"), (.share, "共享本机声音"), (.listen, "播放对方声音")],
                selection: Binding(get: { sound.mode }, set: { if $0 != sound.mode { sound.set($0) } })
            )
            .accessibilityLabel("系统声音")
            .disabled(!available && sound.mode == .off)
            if sound.mode == .listen {
                HStack(spacing: DFSpace.s) {
                    Slider(value: $sound.volume, in: 0...1) { Text("播放音量").font(DFType.detail) }
                    Text("\(Int((sound.volume * 100).rounded()))%")
                        .font(DFType.detail).monospacedDigit().dfSecondaryText()
                        .frame(minWidth: DFMetrics.rowHeight, alignment: .trailing)
                }
            }
            Text(!sound.status.isEmpty ? sound.status : (available
                ? "双方各自选择共享或播放。本机仍会发声，锁屏或断线时关闭。"
                : "连接支持系统声音的设备后可用。"))
                .font(DFType.caption).dfSecondaryText().fixedSize(horizontal: false, vertical: true)
        }
    }
}
