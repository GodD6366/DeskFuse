import DeskFuseCore
import Foundation
import Synchronization
import Testing
@testable import DeskFuseAppSupport

@MainActor
struct NativeMicrophoneTransportTests {
    @Test(arguments: [NativeTransport.quic, .tcp], [true, false])
    func receiverRequestsAndRendersRemotePCM(transport: NativeTransport, receiverInitiatesMain: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let first = try NativeIdentity.ephemeral(), second = try NativeIdentity.ephemeral()
        let firstRoot = root.appendingPathComponent("first"), secondRoot = root.appendingPathComponent("second")
        var firstStore = try PeerTrustStore(directory: firstRoot), secondStore = try PeerTrustStore(directory: secondRoot)
        let context = Data(repeating: 3, count: 32)
        try firstStore.trust(.init(deviceID: second.deviceID, pairingContextID: context, trustedAt: Date()))
        try secondStore.trust(.init(deviceID: first.deviceID, pairingContextID: context, trustedAt: Date()))
        let options = ControlSessionOptions(capabilities: [.heartbeat, .audio])
        let client = try await NativeMainNode.open(identity: first, peer: second.deviceID, directory: firstRoot,
                                                   options: options, transport: transport)
        let server = try await NativeMainNode.open(identity: second, peer: first.deviceID, directory: secondRoot,
                                                   options: options, transport: transport)
        defer { client.close(); server.close() }
        let port = try await server.startAccepting(bindHost: .ipv4(.loopback))
        try client.connect(host: .ipv4(.loopback), port: port)
        try await wait { client.isActive && server.isActive }

        let sink = SignalSink()
        let receiver = try await NativeAudioConnection.open(main: receiverInitiatesMain ? client : server,
            playbackDevice: .init(open: { _ in sink }, close: {}))
        let provider = try await NativeAudioConnection.open(main: receiverInitiatesMain ? server : client,
            capturePermission: { .authorized }, makeCapture: { ToneCapture(configuration: $0) })
        receiver.setReceivingAllowed(true)
        provider.setCaptureAllowed(true)
        try await receiver.request(.playback)
        try await wait { sink.audibleFrames >= 5 || receiver.snapshot.error != nil || provider.snapshot.error != nil }
        #expect(sink.audibleFrames >= 5, "Receiver: \(receiver.snapshot.error ?? "none"); provider: \(provider.snapshot.error ?? "none")")
        #expect(receiver.snapshot.playback == .active)
        #expect(provider.snapshot.capture == .active)
        receiver.stop(.playback)
        try await wait { provider.snapshot.capture == nil && provider.snapshot.error == nil }
        #expect(provider.snapshot.error == nil)
        #expect(receiver.snapshot.error == nil)
        #expect(client.isActive && server.isActive)
        await receiver.close()
        await provider.close()
    }

    @Test(arguments: [NativeTransport.quic, .tcp], [true, false])
    func providerLocalStopLeavesReceiverCleanWithoutError(transport: NativeTransport, receiverInitiatesMain: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let first = try NativeIdentity.ephemeral(), second = try NativeIdentity.ephemeral()
        let firstRoot = root.appendingPathComponent("first"), secondRoot = root.appendingPathComponent("second")
        var firstStore = try PeerTrustStore(directory: firstRoot), secondStore = try PeerTrustStore(directory: secondRoot)
        let context = Data(repeating: 6, count: 32)
        try firstStore.trust(.init(deviceID: second.deviceID, pairingContextID: context, trustedAt: Date()))
        try secondStore.trust(.init(deviceID: first.deviceID, pairingContextID: context, trustedAt: Date()))
        let options = ControlSessionOptions(capabilities: [.heartbeat, .audio])
        let client = try await NativeMainNode.open(identity: first, peer: second.deviceID, directory: firstRoot,
                                                   options: options, transport: transport)
        let server = try await NativeMainNode.open(identity: second, peer: first.deviceID, directory: secondRoot,
                                                   options: options, transport: transport)
        defer { client.close(); server.close() }
        let port = try await server.startAccepting(bindHost: .ipv4(.loopback))
        try client.connect(host: .ipv4(.loopback), port: port)
        try await wait { client.isActive && server.isActive }

        let sink = SignalSink()
        let receiver = try await NativeAudioConnection.open(main: receiverInitiatesMain ? client : server,
            playbackDevice: .init(open: { _ in sink }, close: {}))
        let provider = try await NativeAudioConnection.open(main: receiverInitiatesMain ? server : client,
            capturePermission: { .authorized }, makeCapture: { ToneCapture(configuration: $0) })
        receiver.setReceivingAllowed(true)
        provider.setCaptureAllowed(true)

        try await receiver.request(.playback)
        try await wait { sink.audibleFrames >= 5 || receiver.snapshot.error != nil || provider.snapshot.error != nil }
        #expect(sink.audibleFrames >= 5)
        let framesBeforeStop = sink.audibleFrames

        provider.stop(.capture)
        try await wait { receiver.snapshot.playback == nil && receiver.snapshot.error == nil }
        #expect(receiver.snapshot.error == nil)
        #expect(provider.snapshot.error == nil)
        #expect(client.isActive && server.isActive)

        try await receiver.request(.playback)
        try await wait { sink.audibleFrames >= framesBeforeStop + 5 || receiver.snapshot.error != nil || provider.snapshot.error != nil }
        #expect(sink.audibleFrames >= framesBeforeStop + 5, "Receiver: \(receiver.snapshot.error ?? "none"); provider: \(provider.snapshot.error ?? "none")")
        #expect(receiver.snapshot.error == nil)
        #expect(provider.snapshot.error == nil)
        #expect(client.isActive && server.isActive)

        await receiver.close()
        await provider.close()
    }

    @Test(arguments: [NativeTransport.quic, .tcp])
    func rapidStopAndRestartDoesNotRacePlaybackOpen(transport: NativeTransport) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let first = try NativeIdentity.ephemeral(), second = try NativeIdentity.ephemeral()
        let firstRoot = root.appendingPathComponent("first"), secondRoot = root.appendingPathComponent("second")
        var firstStore = try PeerTrustStore(directory: firstRoot), secondStore = try PeerTrustStore(directory: secondRoot)
        let context = Data(repeating: 4, count: 32)
        try firstStore.trust(.init(deviceID: second.deviceID, pairingContextID: context, trustedAt: Date()))
        try secondStore.trust(.init(deviceID: first.deviceID, pairingContextID: context, trustedAt: Date()))
        let options = ControlSessionOptions(capabilities: [.heartbeat, .audio])
        let client = try await NativeMainNode.open(identity: first, peer: second.deviceID, directory: firstRoot,
                                                   options: options, transport: transport)
        let server = try await NativeMainNode.open(identity: second, peer: first.deviceID, directory: secondRoot,
                                                   options: options, transport: transport)
        defer { client.close(); server.close() }
        let port = try await server.startAccepting(bindHost: .ipv4(.loopback))
        try client.connect(host: .ipv4(.loopback), port: port)
        try await wait { client.isActive && server.isActive }

        let sink = SignalSink()
        let isOpen = Mutex(false)
        let device = NativeAudioPlaybackDevice(open: { _ in
            try isOpen.withLock { open in
                guard !open else { throw NativeVirtualMicrophoneError.alreadyOpen }
                open = true
            }
            return sink
        }, close: {
            isOpen.withLock { $0 = false }
        })
        let receiver = try await NativeAudioConnection.open(main: client, playbackDevice: device)
        let provider = try await NativeAudioConnection.open(main: server,
            capturePermission: { .authorized }, makeCapture: { ToneCapture(configuration: $0) })
        receiver.setReceivingAllowed(true)
        provider.setCaptureAllowed(true)

        try await receiver.request(.playback)
        try await wait { sink.audibleFrames >= 3 }
        let framesAfterFirst = sink.audibleFrames

        // Immediately stop and re-request without sleeping; prepare must wait for stop to close device.
        receiver.stop(.playback)
        try await receiver.request(.playback)
        try await wait { sink.audibleFrames >= framesAfterFirst + 3 || receiver.snapshot.error != nil }
        #expect(receiver.snapshot.error == nil, "Unexpected error on restart: \(receiver.snapshot.error ?? "")")
        #expect(sink.audibleFrames >= framesAfterFirst + 3)
        #expect(client.isActive && server.isActive)

        await receiver.close()
        await provider.close()
    }

    @Test(arguments: [NativeTransport.quic, .tcp])
    func providerCaptureFailurePropagatesReasonWithoutTearingDownMain(transport: NativeTransport) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let first = try NativeIdentity.ephemeral(), second = try NativeIdentity.ephemeral()
        let firstRoot = root.appendingPathComponent("first"), secondRoot = root.appendingPathComponent("second")
        var firstStore = try PeerTrustStore(directory: firstRoot), secondStore = try PeerTrustStore(directory: secondRoot)
        let context = Data(repeating: 5, count: 32)
        try firstStore.trust(.init(deviceID: second.deviceID, pairingContextID: context, trustedAt: Date()))
        try secondStore.trust(.init(deviceID: first.deviceID, pairingContextID: context, trustedAt: Date()))
        let options = ControlSessionOptions(capabilities: [.heartbeat, .audio])
        let client = try await NativeMainNode.open(identity: first, peer: second.deviceID, directory: firstRoot,
                                                   options: options, transport: transport)
        let server = try await NativeMainNode.open(identity: second, peer: first.deviceID, directory: secondRoot,
                                                   options: options, transport: transport)
        defer { client.close(); server.close() }
        let port = try await server.startAccepting(bindHost: .ipv4(.loopback))
        try client.connect(host: .ipv4(.loopback), port: port)
        try await wait { client.isActive && server.isActive }

        let sink = SignalSink()
        let receiver = try await NativeAudioConnection.open(main: client,
            playbackDevice: .init(open: { _ in sink }, close: {}))
        let provider = try await NativeAudioConnection.open(main: server,
            capturePermission: { .authorized }, makeCapture: { _ in FailingCapture() })
        receiver.setReceivingAllowed(true)
        provider.setCaptureAllowed(true)

        try await receiver.request(.playback)
        try await wait { receiver.snapshot.playback == nil && receiver.snapshot.error != nil }
        #expect(receiver.snapshot.error?.contains("对端") == true)
        #expect(client.isActive && server.isActive)

        await receiver.close()
        await provider.close()
    }

    @Test
    func captureConverterResamplesAndAdaptsChannels() throws {
        // 44.1 kHz stereo -> 48 kHz mono (common USB/macOS mic rate)
        let converter44 = try NativeAudioCaptureConverter(
            hardwareSampleRate: 44_100,
            hardwareChannels: 2,
            outputChannels: 1
        )
        var total44Frames = 0
        var produced44: [Float] = []
        let block = 512
        var phase = 0.0
        for _ in 0 ..< 20 {
            var input = [Float](repeating: 0, count: block * 2)
            for i in 0 ..< block {
                let sample = Float(0.4 * sin(2.0 * .pi * 440.0 * phase / 44_100.0))
                input[i * 2] = sample
                input[i * 2 + 1] = sample
                phase += 1
            }
            let (ptr, outFrames, status) = input.withUnsafeBufferPointer { buf in
                converter44.process(input: buf.baseAddress!, frameCount: block)
            }
            #expect(status == noErr)
            total44Frames += outFrames
            produced44.append(contentsOf: UnsafeBufferPointer(start: ptr, count: outFrames))
        }
        let expected44 = Double(20 * block) * (48_000.0 / 44_100.0)
        #expect(Double(total44Frames) > expected44 * 0.90)
        #expect(AudioDSP.rmsDBFS(produced44) > -20)

        // 16 kHz mono (Bluetooth/AirPods HFP) -> 48 kHz mono
        let converter16 = try NativeAudioCaptureConverter(
            hardwareSampleRate: 16_000,
            hardwareChannels: 1,
            outputChannels: 1
        )
        var total16Frames = 0
        for _ in 0 ..< 15 {
            let input = (0 ..< 320).map { Float(0.35 * sin(2.0 * .pi * 400.0 * Double($0) / 16_000.0)) }
            let (_, outFrames, status) = input.withUnsafeBufferPointer { buf in
                converter16.process(input: buf.baseAddress!, frameCount: 320)
            }
            #expect(status == noErr)
            total16Frames += outFrames
        }
        #expect(total16Frames > 15 * 320 * 2)

        // 96 kHz 4-channel audio interface -> 48 kHz mono & stereo
        let converter96Mono = try NativeAudioCaptureConverter(
            hardwareSampleRate: 96_000,
            hardwareChannels: 4,
            outputChannels: 1
        )
        var total96Frames = 0
        var produced96: [Float] = []
        for _ in 0 ..< 10 {
            var input = [Float](repeating: 0, count: 512 * 4)
            for i in 0 ..< 512 {
                // Mic signal on channel 2 only; averaging all 4 preserves it.
                input[i * 4 + 2] = Float(0.8 * sin(2.0 * .pi * 500.0 * Double(i) / 96_000.0))
            }
            let (ptr, outFrames, status) = input.withUnsafeBufferPointer { buf in
                converter96Mono.process(input: buf.baseAddress!, frameCount: 512)
            }
            #expect(status == noErr)
            total96Frames += outFrames
            produced96.append(contentsOf: UnsafeBufferPointer(start: ptr, count: outFrames))
        }
        #expect(total96Frames > 2_200)
        #expect(AudioDSP.rmsDBFS(produced96) > -30)
    }

    @Test
    func virtualMicrophoneSlotAlignerAvoidsPartialSlotPadding() {
        var aligner = NativeVirtualMicrophoneSlotAligner(slotFrames: 240)
        var flushedCounts: [Int] = []
        var emitted: [Float] = []
        var expected: [Float] = []

        // Alternate 961-frame and 959-frame drift-compensated chunks (neither is divisible by 240).
        let chunkSizes = [961, 961, 959, 959, 961, 959, 960]
        var nextValue: Float = 1
        for size in chunkSizes {
            var chunk: [Float] = []
            chunk.reserveCapacity(size)
            for _ in 0 ..< size {
                chunk.append(nextValue)
                nextValue += 1
            }
            expected.append(contentsOf: chunk)
            aligner.enqueue(chunk, channelCount: 1) { buffer, frames in
                #expect(frames % 240 == 0)
                flushedCounts.append(frames)
                emitted.append(contentsOf: buffer)
            }
        }

        let reconstructed = emitted + aligner.pendingSamples
        #expect(reconstructed == expected)
        #expect(aligner.pendingSamples.count < 240)
        #expect(!flushedCounts.isEmpty)
        #expect(flushedCounts.allSatisfy { $0 % 240 == 0 })
    }

    @Test
    func onlinePeerRecencySelectorHidesOfflineAndPrioritizesActiveAndRecent() {
        // Offline preferred peer must never appear or block online fallback.
        let single = OnlinePeerRecencySelector.spotlight(
            onlineIDs: ["mini"],
            activeID: nil,
            preferredID: "offline-mbp",
            recentIDs: ["offline-mbp", "mini"]
        )
        #expect(single.orderedOnlineIDs == ["mini"])
        #expect(single.featuredIDs == ["mini"])

        // Multiple online peers: active first ("正在使用"), most recent other online peer second ("刚刚使用").
        let multi = OnlinePeerRecencySelector.spotlight(
            onlineIDs: ["mac-a", "mac-b", "mac-c"],
            activeID: "mac-b",
            preferredID: "mac-b",
            recentIDs: ["offline-old", "mac-c", "mac-a"]
        )
        #expect(multi.orderedOnlineIDs == ["mac-b", "mac-c", "mac-a"])
        #expect(multi.activeID == "mac-b")
        #expect(multi.recentID == "mac-c")
        #expect(multi.featuredIDs == ["mac-b", "mac-c"])

        // Zero online peers yields empty list even when recent/preferred exist.
        let none = OnlinePeerRecencySelector.spotlight(
            onlineIDs: [],
            activeID: nil,
            preferredID: "offline-mbp",
            recentIDs: ["offline-mbp"]
        )
        #expect(none.orderedOnlineIDs.isEmpty)
        #expect(none.featuredIDs.isEmpty)
    }

    @Test
    func activeReaderProcessesQueryIsNonMutatingAndSorted() {
        let processes = NativeVirtualMicrophoneUsageObserver.activeReaderProcesses()
        let sortedPIDs = processes.map(\.pid).sorted()
        #expect(processes.map(\.pid) == sortedPIDs)
        for item in processes {
            #expect(item.pid > 0)
        }
    }

    private func wait(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        try #require(condition())
    }
}

private final class SignalSink: AudioRenderSink {
    let integration = AudioIntegrationStatus(renderHALAttached: true)
    private let frames = Mutex(0)
    var audibleFrames: Int { frames.withLock { $0 } }

    func render(_ frame: AudioPCMFrame, nowNanos: UInt64) throws {
        if AudioDSP.rmsDBFS(frame.samples) > -40 { frames.withLock { $0 += 1 } }
    }
}

private final class ToneCapture: NativeAudioCaptureDevice {
    private struct State {
        var running = false
        var muted = false
        var nextFrame: UInt64 = 0
    }

    let integration = AudioIntegrationStatus(captureHALAttached: true)
    let permission: NativeAudioPermission = .authorized
    private let configuration: NativeAudioCaptureConfiguration
    private let state = Mutex(State())

    init(configuration: NativeAudioCaptureConfiguration) { self.configuration = configuration }
    var isRunning: Bool { state.withLock { $0.running } }
    func start() throws { state.withLock { $0.running = true; $0.nextFrame = 0 } }
    func stop() { state.withLock { $0.running = false } }
    func setMuted(_ muted: Bool) { state.withLock { $0.muted = muted } }

    func read(nowNanos: UInt64) throws -> AudioPCMFrame? {
        try state.withLock { value -> AudioPCMFrame? in
            guard value.running, nowNanos >= value.nextFrame else { return nil }
            value.nextFrame = nowNanos + configuration.frameDuration.nanoseconds
            let samples = (0..<configuration.samplesPerFrame).map { index in
                value.muted ? 0 : Float(0.3 * sin(Double(index) * .pi / 24))
            }
            return try AudioPCMFrame(sampleRate: AudioSessionParameters.sampleRate,
                                     channelCount: configuration.channelCount, samples: samples)
        }
    }
}

private final class FailingCapture: NativeAudioCaptureDevice {
    let integration = AudioIntegrationStatus(captureHALAttached: false)
    let permission: NativeAudioPermission = .authorized
    var isRunning: Bool { false }
    func start() throws {
        throw NativeAudioCaptureError.coreAudio(operation: "AudioOutputUnitStart", status: -50)
    }
    func stop() {}
    func setMuted(_ muted: Bool) { _ = muted }
    func read(nowNanos: UInt64) throws -> AudioPCMFrame? { _ = nowNanos; return nil }
}
