import Foundation
import Network
import Testing
@testable import DeskFuseCore

@MainActor
private struct MainNodeFixture {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("deskfuse-main-owner-tests-\(UUID())")
    let first: NativeIdentity
    let second: NativeIdentity
    var firstDirectory: URL { directory.appendingPathComponent("first") }
    var secondDirectory: URL { directory.appendingPathComponent("second") }
    init() throws { first = try .ephemeral(); second = try .ephemeral() }
    func trust(firstSide: Bool = true, peer: DeviceID? = nil, context: UInt8 = 8) throws {
        var store = try PeerTrustStore(directory: firstSide ? firstDirectory : secondDirectory)
        try store.trust(TrustedPeer(deviceID: peer ?? (firstSide ? second.deviceID : first.deviceID), pairingContextID: Data(repeating: context, count: 32), trustedAt: Date()))
    }
    func pair(options: ControlSessionOptions = .init(capabilities: [.heartbeat]), transport: NativeTransport = .tcp) async throws -> (NativeMainNode, NativeMainNode) {
        try trust(); try trust(firstSide: false)
        let client = try await NativeMainNode.open(identity: first, peer: second.deviceID, directory: firstDirectory, options: options, transport: transport)
        let server = try await NativeMainNode.open(identity: second, peer: first.deviceID, directory: secondDirectory, options: options, transport: transport)
        let port = try await server.startAccepting(bindHost: .ipv4(.loopback))
        try client.connect(host: .ipv4(.loopback), port: port)
        try await wait { client.isActive && server.isActive }
        return (client, server)
    }
    func remove() { try? FileManager.default.removeItem(at: directory) }
    func wait(_ done: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !done(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        try #require(done())
    }
}

@Suite("Trusted main owner and revocation")
@MainActor
struct NativeMainNodeTests {
    @Test(arguments: [NativeTransport.quic, .tcp]) func remoteViewUsesIsolatedBoundStream(transport: NativeTransport) async throws {
        let fixture = try MainNodeFixture(); defer { fixture.remove() }
        let (client, server) = try await fixture.pair(options: .init(capabilities: [.heartbeat, .remoteView]), transport: transport)
        defer { client.close(); server.close() }
        let request = UUID()
        let app = RemoteAppInfo(
            id: UUID(),
            name: "测试应用",
            bundleIdentifier: "com.example.test",
            processID: 42,
            category: nil,
            windowCount: 1,
            iconPNG: nil
        )
        var serverDecoder = RemoteViewDecoder(), clientDecoder = RemoteViewDecoder()
        var received: [RemoteAppInfo] = [], closed = false
        server.onViewReadable = {
            for packet in try serverDecoder.append(server.readView()) {
                if case let .control(.listApplications(id)) = packet, id == request {
                    try server.writeView(RemoteViewPacket.control(.applications(requestID: id, items: [app])).framed())
                }
            }
        }
        client.onViewReadable = {
            for packet in try clientDecoder.append(client.readView()) {
                if case let .control(.applications(id, items)) = packet, id == request { received = items }
            }
        }
        client.onViewClosed = { closed = true }
        try server.prepareView(); try client.prepareView()
        let frame = try RemoteViewPacket.control(.listApplications(requestID: request)).framed()
        try client.writeView(Data(frame.prefix(2))); try client.writeView(Data(frame.dropFirst(2)))
        try await fixture.wait { !received.isEmpty }; #expect(received == [app])
        try client.writeView(Data(repeating: 255, count: 4))
        try await fixture.wait { closed }; #expect(client.isActive && server.isActive)
    }
    @Test(arguments: [NativeTransport.quic, .tcp]) func remoteViewSupportsResponderInitiatedLargeFramesAndReopen(transport: NativeTransport) async throws {
        let fixture = try MainNodeFixture(); defer { fixture.remove() }
        let (client, server) = try await fixture.pair(options: .init(capabilities: [.heartbeat, .remoteView]), transport: transport)
        defer { client.close(); server.close() }
        let sessionID = UUID()
        let display = RemoteDisplayInfo(
            displayID: 1,
            name: "主显示器",
            width: 1920,
            height: 1080,
            pixelWidth: 3840,
            pixelHeight: 2160,
            scaleFactor: 2.0,
            refreshHz: 60.0,
            isMain: true,
            originX: 0,
            originY: 0
        )
        let avccPayload = Data((0..<(180 * 1024)).map { UInt8($0 & 0xff) })
        let videoFrame = RemoteStreamFrame(
            sessionID: sessionID,
            codec: .h264,
            sequence: 1,
            presentationNanos: 1_000_000,
            isKeyFrame: true,
            pixelWidth: 1920,
            pixelHeight: 1080,
            logicalWidth: 960,
            logicalHeight: 540,
            sps: Data([0x67, 0x42, 0x00, 0x1F]),
            pps: Data([0x68, 0xCE, 0x3C, 0x80]),
            avccBytes: avccPayload
        )
        var serverDecoder = RemoteViewDecoder(), clientDecoder = RemoteViewDecoder()
        var serverReadyCount = 0, clientClosed = false, serverClosed = false
        var receivedFrame: RemoteStreamFrame?
        var recovered = false

        server.onViewReady = { serverReadyCount += 1 }
        server.onViewClosed = { serverClosed = true; serverDecoder = RemoteViewDecoder() }
        client.onViewClosed = { clientClosed = true; clientDecoder = RemoteViewDecoder() }
        client.onViewReadable = {
            while true {
                let chunk = try client.readView(); if chunk.isEmpty { break }
                for packet in try clientDecoder.append(chunk) {
                    switch packet {
                    case let .control(.startDesktop(id, _, _)) where id == sessionID:
                        let framed = try RemoteViewPacket.video(videoFrame).framed()
                        var offset = 0
                        while offset < framed.count {
                            let end = min(offset + TCPFrame.maximumPayload, framed.count)
                            try client.writeView(framed.subdata(in: offset..<end))
                            offset = end
                        }
                    case let .control(.listDisplays(reqID)):
                        try client.writeView(RemoteViewPacket.control(.displays(requestID: reqID, items: [display])).framed())
                    default: break
                    }
                }
            }
        }
        server.onViewReadable = {
            while true {
                let chunk = try server.readView(); if chunk.isEmpty { break }
                for packet in try serverDecoder.append(chunk) {
                    switch packet {
                    case let .video(frame) where frame.sessionID == sessionID:
                        receivedFrame = frame
                    case let .control(.displays(_, items)) where items == [display]:
                        recovered = true
                    default: break
                    }
                }
            }
        }

        try server.prepareView()
        #expect(!server.isViewOpen)
        try client.prepareView()
        try await fixture.wait { serverReadyCount == 1 && server.isViewOpen }

        try server.writeView(RemoteViewPacket.control(.startDesktop(sessionID: sessionID, displayID: 1, quality: .balanced)).framed())
        try await fixture.wait { receivedFrame != nil }
        #expect(receivedFrame == videoFrame)

        // Malformed payload closes only the view stream; main remains active and stream can reopen.
        try server.writeView(Data(repeating: 255, count: 4))
        try await fixture.wait { clientClosed && serverClosed }
        #expect(client.isActive && server.isActive)
        #expect(!client.isViewOpen && !server.isViewOpen)

        try client.prepareView()
        try await fixture.wait { serverReadyCount == 2 && server.isViewOpen }
        try server.writeView(RemoteViewPacket.control(.listDisplays(requestID: UUID())).framed())
        try await fixture.wait { recovered }
        #expect(client.isActive && server.isActive)
    }
    @Test func savedTrustDoesNotMeanActiveAndDefaultOwnerDoesNotGrantBusinessProbe() async throws {
        let fixture = try MainNodeFixture()
        defer { fixture.remove() }
        try fixture.trust(); try fixture.trust(firstSide: false)
        let prepared = try await NativeMainNode.open(identity: fixture.first, peer: fixture.second.deviceID, directory: fixture.firstDirectory)
        #expect(prepared.snapshot.phase == .prepared && !prepared.isActive)
        await #expect(throws: ControlProtocolError.notReady) { try await prepared.sendDeliveryProbe(Data([1])) }
        prepared.close()
        let (client, server) = try await fixture.pair()
        defer { client.close(); server.close() }
        #expect(!client.supportsRemoteView)
        #expect(throws: ControlProtocolError.unsupportedCapability) { try client.prepareView() }
        #expect(client.snapshot.binding != nil && client.snapshot.binding == server.snapshot.binding)
        await #expect(throws: ControlProtocolError.unsupportedCapability) { try await client.sendDeliveryProbe(Data([1])) }
        #expect(client.isActive && server.isActive)
    }
    @Test func oneSidedTrustAndStaleDeviceListCannotOpenOwner() async throws {
        let fixture = try MainNodeFixture()
        defer { fixture.remove() }
        try fixture.trust(firstSide: false)
        await #expect(throws: PairingError.incomplete) {
            try await NativeMainNode.open(identity: fixture.first, peer: fixture.second.deviceID, directory: fixture.firstDirectory)
        }
        try fixture.trust()
        let stale = try await PeerTrustAdministration.list(directory: fixture.firstDirectory)
        _ = try await PeerTrustAdministration.forgetLocally(fixture.second.deviceID, directory: fixture.firstDirectory)
        #expect(stale.count == 1)
        await #expect(throws: PairingError.incomplete) {
            try await NativeMainNode.open(identity: fixture.first, peer: stale[0].deviceID, directory: fixture.firstDirectory)
        }
    }
    @Test func explicitCloseIsImmediateAndRemoteEOFClosesOnce() async throws {
        let fixture = try MainNodeFixture()
        defer { fixture.remove() }
        let (client, server) = try await fixture.pair(options: .init())
        defer { client.close(); server.close() }
        var clientClosures = 0, serverClosures = 0
        client.onClosed = { _ in clientClosures += 1 }
        server.onClosed = { _ in serverClosures += 1 }
        var received: Data?
        server.onDeliveryProbe = { received = $0 }
        let payload = Data("trusted-main-business-probe".utf8)
        try await client.sendDeliveryProbe(payload)
        try await fixture.wait { received != nil }
        #expect(received == payload)
        let oldBinding = client.snapshot.binding
        client.close(reason: "local-unpaired")
        #expect(!client.isActive && client.isStopped && clientClosures == 1)
        try await fixture.wait { server.isStopped }
        client.close(); server.close()
        #expect(clientClosures == 1 && serverClosures == 1)
        let (nextClient, nextServer) = try await fixture.pair()
        defer { nextClient.close(); nextServer.close() }
        #expect(nextClient.snapshot.binding != oldBinding)
    }
    @Test func persistentRemovalClosesActiveConnectionWithoutANewPacket() async throws {
        let fixture = try MainNodeFixture()
        defer { fixture.remove() }
        let (client, server) = try await fixture.pair()
        defer { client.close(); server.close() }
        _ = try await PeerTrustAdministration.forgetLocally(fixture.second.deviceID, directory: fixture.firstDirectory)
        try await fixture.wait { client.isStopped && server.isStopped }
        #expect(client.snapshot.reason == "trust-record-changed")
        #expect(!client.isActive && !server.isActive)
    }
    @Test func samePinWithDifferentPairingContextCannotKeepOldMainActive() async throws {
        let fixture = try MainNodeFixture()
        defer { fixture.remove() }
        let (client, server) = try await fixture.pair()
        defer { client.close(); server.close() }
        _ = try await PeerTrustAdministration.forgetLocally(fixture.second.deviceID, directory: fixture.firstDirectory)
        try fixture.trust(context: 99)
        await client.refreshTrust()
        #expect(client.isStopped && client.snapshot.reason == "trust-record-changed")
        try await fixture.wait { server.isStopped }
    }
    @Test func wrongActualPinNeverReachesActiveOnEitherEndpoint() async throws {
        let fixture = try MainNodeFixture()
        defer { fixture.remove() }
        let third = try NativeIdentity.ephemeral()
        try fixture.trust()
        try fixture.trust(firstSide: false, peer: third.deviceID)
        let client = try await NativeMainNode.open(identity: fixture.first, peer: fixture.second.deviceID, directory: fixture.firstDirectory)
        let server = try await NativeMainNode.open(identity: fixture.second, peer: third.deviceID, directory: fixture.secondDirectory)
        defer { client.close(); server.close() }
        let port = try await server.startAccepting(bindHost: .ipv4(.loopback))
        try client.connect(host: .ipv4(.loopback), port: port)
        try await fixture.wait { client.isStopped && server.isStopped }
        #expect(!client.isActive && !server.isActive && client.authenticatedSockets == 0 && server.authenticatedSockets == 0)
    }
    @Test func typedClipboardMessageTraversesOnlyExplicitlyNegotiatedMainCapability() async throws {
        let fixture = try MainNodeFixture()
        defer { fixture.remove() }
        let (client, server) = try await fixture.pair(options: .init(capabilities: [.heartbeat, .clipboard]))
        defer { client.close(); server.close() }
        var received: [ClipboardWireMessage] = []
        server.onClipboard = { received.append($0) }
        let snapshot = try LocalClipboardSnapshot(source: fixture.first.deviceID, bytes: ["public.utf8-plain-text": Data("typed offer over actual main".utf8)])
        try await client.sendClipboard(.offer(snapshot.offer))
        try await fixture.wait { received.count == 1 }
        #expect(received == [.offer(snapshot.offer)])
        var receipts: [ClipboardWireMessage] = []
        client.onClipboard = { receipts.append($0) }
        try await server.sendClipboard(.receipt(offerID: snapshot.offer.entryID, status: .permissionDenied))
        try await fixture.wait { receipts.count == 1 }
        #expect(receipts == [.receipt(offerID: snapshot.offer.entryID, status: .permissionDenied)])
        client.close()
        await #expect(throws: ControlProtocolError.notReady) { try await client.sendClipboard(.offer(snapshot.offer)) }
    }
    @Test(arguments: [false, true])
    func clipboardFileAnnouncementsRequireNegotiatedCapability(supported: Bool) async throws {
        let fixture = try MainNodeFixture()
        defer { fixture.remove() }
        var capabilities: ControlCapabilities = [.heartbeat, .clipboard, .bulk, .transfer]
        if supported { capabilities.insert(.clipboardFiles) }
        let (client, server) = try await fixture.pair(options: .init(capabilities: capabilities))
        defer { client.close(); server.close() }
        #expect(client.clipboardFilesAvailable == supported)
        let manifest = try TransferManifest(entries: [TransferEntry(path: "Folder", kind: .directory)])
        var messages: [TransferControlMessage] = []
        server.onTransfer = { messages.append($0) }
        if supported {
            try await client.sendTransfer(.clipboardAvailability(true))
            try await client.sendTransfer(.clipboardOffer(manifest))
            try await fixture.wait { messages.count == 2 }
            #expect(messages == [.clipboardAvailability(true), .clipboardOffer(manifest)])
        } else {
            await #expect(throws: ControlProtocolError.unsupportedCapability) { try await client.sendTransfer(.clipboardAvailability(true)) }
            await #expect(throws: ControlProtocolError.unsupportedCapability) { try await client.sendTransfer(.clipboardOffer(manifest)) }
            try await client.sendTransfer(.offer(manifest))
            try await fixture.wait { messages.count == 1 }
            #expect(messages == [.offer(manifest)])
        }
        #expect(client.isActive && server.isActive)
    }

    @Test func inputLeaseControlAndDedicatedStreamsPreserveBindingAndPayloads() async throws {
        let fixture = try MainNodeFixture()
        defer { fixture.remove() }
        let (client, server) = try await fixture.pair(options: .init(capabilities: [.heartbeat, .input]))
        defer { client.close(); server.close() }
        #expect(!client.inputChannelsReady && !server.inputChannelsReady)
        let binding = try #require(client.snapshot.binding)
        let lease = InputLease(id: UUID(), session: InputSession(id: binding.sessionID, generation: binding.generation, controller: fixture.first.deviceID, target: fixture.second.deviceID), displayID: "test-display", topologyGeneration: 1)
        let requestID = UUID()
        var requests: [InputLeaseWireMessage] = [], grants: [InputLeaseWireMessage] = [], packets: [InputWirePacket] = []
        server.onInputLease = { requests.append($0) }; client.onInputLease = { grants.append($0) }
        server.onInputEnvelope = { packets.append(try $0.decode(authorized: lease)) }
        let request = InputLeaseWireMessage.request(requestID: requestID, displayID: lease.displayID, topologyGeneration: 1, ttl: 500)
        try await client.sendInputLease(request)
        try await fixture.wait { requests.count == 1 }
        #expect(requests == [request])
        let grant = InputLeaseWireMessage.grant(requestID: requestID, leaseID: lease.id, displayID: lease.displayID, topologyGeneration: 1, ttl: 500)
        try await server.sendInputLease(grant)
        try await fixture.wait { client.inputChannelsReady && server.inputChannelsReady && grants.count == 1 }
        let reliable = InputWirePacket(lease: lease, payload: .reliable(.enter(epoch: 1, anchor: .init(x: 2, y: 3), held: [.key(page: 7, usage: 4)]), sequence: 1))
        let motion = InputWirePacket(lease: lease, payload: .motion(.init(epoch: 1, sequence: 1, totals: .init(dx: 4, dy: 5))))
        try client.sendInput(reliable); try client.sendInput(motion)
        try await fixture.wait { packets.count == 2 }
        #expect(Set(packets.map { $0.payload.channel }) == [.inputControl, .motion])
        #expect(packets.contains(reliable) && packets.contains(motion))
        let stale = InputLease(id: lease.id, session: .init(id: UUID(), generation: 1, controller: fixture.first.deviceID, target: fixture.second.deviceID), displayID: lease.displayID, topologyGeneration: 1)
        #expect(throws: ControlProtocolError.bindingMismatch) { try client.sendInput(.init(lease: stale, payload: .reliable(.reset, sequence: 2))) }
        #expect(client.isActive && server.isActive)
        client.close()
        #expect(throws: ControlProtocolError.notReady) { try client.sendInput(reliable) }
    }
    @Test func inputCapabilityDoesNotProvideAReceiverOrLocallyGrantedLease() async throws {
        let fixture = try MainNodeFixture()
        defer { fixture.remove() }
        let (client, server) = try await fixture.pair(options: .init(capabilities: [.heartbeat, .input]))
        defer { client.close(); server.close() }
        try await client.sendInputLease(.request(requestID: UUID(), displayID: "ungranted", topologyGeneration: 1, ttl: 500))
        try await fixture.wait { client.isStopped && server.isStopped }
        #expect(!client.isActive && !server.isActive)
    }

    @Test func mainAcceptorCanBeTheInputControllerWithoutOpeningForbiddenStreams() async throws {
        let fixture = try MainNodeFixture()
        defer { fixture.remove() }
        let (client, server) = try await fixture.pair(options: .init(capabilities: [.heartbeat, .input]))
        defer { client.close(); server.close() }
        let binding = try #require(client.snapshot.binding)
        let lease = InputLease(id: UUID(), session: .init(id: binding.sessionID, generation: binding.generation, controller: fixture.second.deviceID, target: fixture.first.deviceID), displayID: "client-target", topologyGeneration: 1)
        var requests = 0, grants = 0, received: InputWirePacket?
        client.onInputLease = { _ in requests += 1 }; server.onInputLease = { _ in grants += 1 }
        client.onInputEnvelope = { received = try $0.decode(authorized: lease) }
        let requestID = UUID()
        try await server.sendInputLease(.request(requestID: requestID, displayID: lease.displayID, topologyGeneration: 1, ttl: 500))
        try await fixture.wait { requests == 1 && client.inputChannelsReady && server.inputChannelsReady }
        try await client.sendInputLease(.grant(requestID: requestID, leaseID: lease.id, displayID: lease.displayID, topologyGeneration: 1, ttl: 500))
        try await fixture.wait { grants == 1 }
        let packet = InputWirePacket(lease: lease, payload: .reliable(.enter(epoch: 1, anchor: .init(x: 0, y: 0), held: []), sequence: 1))
        try server.sendInput(packet)
        try await fixture.wait { received != nil }
        #expect(received == packet && client.isActive && server.isActive)
    }

    /// QUIC allows one datagram flow per connection and Motion owns it. Audio
    /// must ride its own framed stream so sharing a microphone never breaks
    /// input or the main session.
    @Test func quicAudioUsesItsOwnStreamAndMotionKeepsFlowing() async throws {
        let fixture = try MainNodeFixture()
        defer { fixture.remove() }
        try fixture.trust(); try fixture.trust(firstSide: false)
        let options = ControlSessionOptions(capabilities: [.heartbeat, .input, .audio])
        let client = try await NativeMainNode.open(identity: fixture.first, peer: fixture.second.deviceID,
            directory: fixture.firstDirectory, options: options, transport: .quic)
        let server = try await NativeMainNode.open(identity: fixture.second, peer: fixture.first.deviceID,
            directory: fixture.secondDirectory, options: options, transport: .quic)
        defer { client.close(); server.close() }
        let port = try await server.startAccepting(bindHost: .ipv4(.loopback))
        try client.connect(host: .ipv4(.loopback), port: port)
        try await fixture.wait { client.isActive && server.isActive }
        #expect(client.snapshot.transport == .quic)
        #expect(client.audioTransportKind == .tcp && server.audioTransportKind == .tcp)

        // Input channels first, so Motion already owns the datagram flow.
        let binding = try #require(client.snapshot.binding)
        let lease = InputLease(id: UUID(), session: InputSession(id: binding.sessionID, generation: binding.generation, controller: fixture.first.deviceID, target: fixture.second.deviceID), displayID: "test-display", topologyGeneration: 1)
        var packets: [InputWirePacket] = []
        server.onInputEnvelope = { packets.append(try $0.decode(authorized: lease)) }
        let leaseRequest = UUID()
        var leaseRequests = 0
        server.onInputLease = { _ in leaseRequests += 1 }; client.onInputLease = { _ in }
        try await client.sendInputLease(.request(requestID: leaseRequest, displayID: lease.displayID, topologyGeneration: 1, ttl: 500))
        try await fixture.wait { leaseRequests == 1 }
        try await server.sendInputLease(.grant(requestID: leaseRequest, leaseID: lease.id, displayID: lease.displayID, topologyGeneration: 1, ttl: 500))
        try await fixture.wait { client.inputChannelsReady }
        // The receiver identifies the Motion datagram flow from its first sample.
        func motion(_ sequence: UInt64) -> InputWirePacket {
            InputWirePacket(lease: lease, payload: .motion(.init(epoch: 1, sequence: sequence, totals: .init(dx: Double(sequence), dy: 5))))
        }
        try client.sendInput(motion(1))
        try await fixture.wait { packets.contains(motion(1)) && server.inputChannelsReady }

        // Client receives (playback); server captures and sends.
        let budget = AudioTransportBudget.tcp
        let parameters = try AudioSessionParameters(channels: 1, frameDuration: budget.frameDuration, bitrate: 32_000,
            maximumPacketBytes: 1400, minimumJitterDelayNanos: budget.minimumDelayNanos,
            initialJitterDelayNanos: budget.initialDelayNanos, maximumJitterDelayNanos: budget.maximumDelayNanos)
        let media = AudioSessionID.systemRandom()
        var serverControls: [AudioControlMessage] = [], clientControls: [AudioControlMessage] = []
        server.onAudioControl = { serverControls.append($0) }
        client.onAudioControl = { clientControls.append($0) }
        let request = try AudioControlMessage.request(requestID: 1, direction: .playback, transport: .tcp,
            mediaSessionID: media, parameters: parameters)
        try await client.sendAudioControl(request)
        try await fixture.wait { serverControls.count == 1 }
        try await server.sendAudioControl(AudioControlMessage.accepting(serverControls[0]))
        try await fixture.wait { clientControls.count == 1 }
        func grant(_ node: NativeMainNode, _ direction: AudioDirection, peer: DeviceID) throws -> AudioMediaBinding {
            let control = try #require(node.snapshot.binding)
            let audioPeer = AudioPeerID(deviceID: peer)
            return try AudioMediaBinding(grant: AudioSessionGrant(direction: direction, endpoint: .virtualMicrophone,
                peer: audioPeer, mainSession: AudioPeerSession(peer: audioPeer, control: control), audioSessionID: media,
                parameters: parameters, transport: .tcp, budget: budget, startedAtNanos: AudioMonotonicClock.nowNanos()),
                control: control)
        }
        try client.armAudio(grant(client, .playback, peer: fixture.second.deviceID))
        try server.armAudio(grant(server, .capture, peer: fixture.first.deviceID))
        try await fixture.wait { server.audioMediaStatus.channelOpen }
        var received: [Data] = []
        client.onAudioPacket = { bytes, _ in received.append(bytes) }
        var sent: [Data] = []
        for sequence in 0 ..< 5 {
            let packet = try AudioPacket(silence: media, sequence: UInt32(sequence), timestamp48k: UInt64(sequence) * 960)
                .encoded(maximumPacketBytes: parameters.maximumPacketBytes)
            sent.append(packet)
            try server.sendAudioPacket(packet)
        }
        try await fixture.wait { received.count == sent.count }
        #expect(received == sent)

        try client.sendInput(motion(2))
        try await fixture.wait { packets.contains(motion(2)) }
        #expect(client.isActive && server.isActive)
    }

    @Test func bonjourAutomaticModeConnectsOverQUIC() async throws {
        let fixture = try MainNodeFixture()
        defer { fixture.remove() }
        try fixture.trust(); try fixture.trust(firstSide: false)
        let server = try await NativeMainNode.open(
            identity: fixture.second, peer: fixture.first.deviceID,
            directory: fixture.secondDirectory,
            options: .init(capabilities: [.heartbeat]),
            transport: .quic, tcpFallback: true
        )
        let client = try await NativeMainNode.open(
            identity: fixture.first, peer: fixture.second.deviceID,
            directory: fixture.firstDirectory,
            options: .init(capabilities: [.heartbeat]),
            transport: .quic, tcpFallback: true
        )
        defer { client.close(); server.close() }
        _ = try await server.startAccepting(bindHost: nil)
        let serviceName = NativeDiscovery.serviceName(
            identity: fixture.second.deviceID,
            purpose: .main,
            intendedPeer: fixture.first.deviceID
        )
        let endpoint = NWEndpoint.service(name: serviceName, type: NativeDiscovery.serviceType, domain: "local.", interface: nil)
        try client.connect(endpoint: endpoint)
        try await fixture.wait { client.isActive && server.isActive }
        #expect(client.snapshot.transport == .quic)
        #expect(server.snapshot.transport == .quic)
    }

    @Test func quicDeliversMultiChunkWallpaperPayload() async throws {
        let fixture = try MainNodeFixture()
        defer { fixture.remove() }
        try fixture.trust(); try fixture.trust(firstSide: false)
        let options = ControlSessionOptions(capabilities: [.heartbeat, .input, .screenLayoutSync, .wallpaperPull], receiveMaximum: 2 * 1024 * 1024)
        let server = try await NativeMainNode.open(
            identity: fixture.second, peer: fixture.first.deviceID,
            directory: fixture.secondDirectory,
            options: options,
            transport: .quic, tcpFallback: false
        )
        let client = try await NativeMainNode.open(
            identity: fixture.first, peer: fixture.second.deviceID,
            directory: fixture.firstDirectory,
            options: options,
            transport: .quic, tcpFallback: false
        )
        defer { client.close(); server.close() }
        let port = try await server.startAccepting(bindHost: .ipv4(.loopback))
        try client.connect(host: .ipv4(.loopback), port: port)
        try await fixture.wait { client.isActive && server.isActive }
        #expect(client.screenLayoutSyncAvailable)
        #expect(server.screenLayoutSyncAvailable)
        #expect(client.wallpaperPullAvailable)
        #expect(server.wallpaperPullAvailable)

        // Larger than TCPFrame.maximumPayload (32 KB) to exercise multi-chunk control reassembly over QUIC.
        let payload = Data((0..<(48 * 1024)).map { UInt8($0 & 0xFF) })
        var received: (displayID: String, jpeg: Data)?
        server.onInputLease = { message in
            if case .requestWallpapers = message {
                Task { @MainActor in
                    try? await server.sendInputLease(.displayWallpaper(displayID: "display-42", jpeg: payload))
                }
            }
        }
        client.onInputLease = { message in
            if case let .displayWallpaper(displayID, jpeg) = message {
                received = (displayID, jpeg)
            }
        }
        try await client.sendInputLease(.requestWallpapers)
        try await fixture.wait { received != nil }
        #expect(received?.displayID == "display-42")
        #expect(received?.jpeg == payload)
    }

    @Test(arguments: [MainTransportMode.automatic, .quic, .tcp])
    func disconnectAndReconnectRestoresInputSharingOverQUICAndTCP(mode: MainTransportMode) async throws {
        let fixture = try MainNodeFixture()
        defer { fixture.remove() }
        try fixture.trust(); try fixture.trust(firstSide: false)

        let options = ControlSessionOptions(capabilities: [.heartbeat, .input, .inputEnvironment])
        let transport: NativeTransport = mode == .tcp ? .tcp : .quic
        let tcpFallback = mode == .automatic

        // Round 1: initial connection
        let server1 = try await NativeMainNode.open(
            identity: fixture.second, peer: fixture.first.deviceID,
            directory: fixture.secondDirectory, options: options,
            transport: transport, tcpFallback: tcpFallback
        )
        let client1 = try await NativeMainNode.open(
            identity: fixture.first, peer: fixture.second.deviceID,
            directory: fixture.firstDirectory, options: options,
            transport: transport, tcpFallback: tcpFallback
        )
        let port1 = try await server1.startAccepting(bindHost: .ipv4(.loopback))
        #expect(!server1.hasInvalidInterfaceBinding)
        try client1.connect(host: .ipv4(.loopback), port: port1)
        try await fixture.wait { client1.isActive && server1.isActive }
        #expect(client1.snapshot.transport == transport)
        #expect(server1.snapshot.transport == transport)

        // Simulate abrupt transport drop from server side; client observes a recoverable close reason.
        var clientCloseReason: String?
        client1.onClosed = { clientCloseReason = $0 }
        server1.close(reason: "transport:simulated-drop")
        try await fixture.wait { client1.isStopped && server1.isStopped }
        let reason = try #require(clientCloseReason)
        #expect(MainReconnectPolicy.shouldReconnect(forReason: reason))

        // Round 2: background reconnect restores input environment presence and input delivery.
        let server2 = try await NativeMainNode.open(
            identity: fixture.second, peer: fixture.first.deviceID,
            directory: fixture.secondDirectory, options: options,
            transport: transport, tcpFallback: tcpFallback
        )
        let client2 = try await NativeMainNode.open(
            identity: fixture.first, peer: fixture.second.deviceID,
            directory: fixture.firstDirectory, options: options,
            transport: transport, tcpFallback: tcpFallback
        )
        defer { client2.close(); server2.close() }
        let port2 = try await server2.startAccepting(bindHost: .ipv4(.loopback))
        try client2.connect(host: .ipv4(.loopback), port: port2)
        try await fixture.wait { client2.isActive && server2.isActive }
        #expect(client2.snapshot.transport == transport)
        #expect(server2.snapshot.transport == transport)

        let binding = try #require(client2.snapshot.binding)
        let lease = InputLease(
            id: UUID(),
            session: InputSession(id: binding.sessionID, generation: binding.generation,
                                  controller: fixture.first.deviceID, target: fixture.second.deviceID),
            displayID: "display-1",
            topologyGeneration: 1
        )
        var serverLeases: [InputLeaseWireMessage] = []
        var clientLeases: [InputLeaseWireMessage] = []
        var receivedPackets: [InputWirePacket] = []
        server2.onInputLease = { serverLeases.append($0) }
        client2.onInputLease = { clientLeases.append($0) }
        server2.onInputEnvelope = { receivedPackets.append(try $0.decode(authorized: lease)) }

        let presence = InputLeaseWireMessage.controllerPresence(
            isController: true, ssid: "Studio-5G",
            preferredController: fixture.first.deviceID.fingerprint,
            claimedAtMs: 123_456, receiverPaused: false
        )
        let requestID = UUID()
        try await client2.sendInputLease(presence)
        try await client2.sendInputLease(.request(requestID: requestID, displayID: lease.displayID, topologyGeneration: 1, ttl: 500))
        try await fixture.wait { serverLeases.count == 2 }
        #expect(serverLeases[0] == presence)

        try await server2.sendInputLease(.grant(requestID: requestID, leaseID: lease.id, displayID: lease.displayID, topologyGeneration: 1, ttl: 500))
        try await fixture.wait { clientLeases.count == 1 && client2.inputChannelsReady }

        let motion = InputWirePacket(lease: lease, payload: .motion(.init(epoch: 1, sequence: 1, totals: .init(dx: 7, dy: -3))))
        try client2.sendInput(motion)
        try await fixture.wait { receivedPackets.contains(motion) && server2.inputChannelsReady }
        #expect(client2.isActive && server2.isActive)
    }

    @Test(arguments: [NativeTransport.quic, .tcp])
    func inputLeaseTakesPriorityOverClipboardAndTransferOnControlStream(transport: NativeTransport) async throws {
        let fixture = try MainNodeFixture()
        defer { fixture.remove() }
        try fixture.trust(); try fixture.trust(firstSide: false)

        let options = ControlSessionOptions(capabilities: [.heartbeat, .input, .clipboard, .bulk, .transfer])
        let server = try await NativeMainNode.open(
            identity: fixture.second, peer: fixture.first.deviceID,
            directory: fixture.secondDirectory, options: options,
            transport: transport, tcpFallback: false
        )
        let client = try await NativeMainNode.open(
            identity: fixture.first, peer: fixture.second.deviceID,
            directory: fixture.firstDirectory, options: options,
            transport: transport, tcpFallback: false
        )
        defer { client.close(); server.close() }
        let port = try await server.startAccepting(bindHost: .ipv4(.loopback))
        try client.connect(host: .ipv4(.loopback), port: port)
        try await fixture.wait { client.isActive && server.isActive }

        var receivedLeases: [InputLeaseWireMessage] = []
        var receivedTransfers: [TransferControlMessage] = []
        server.onInputLease = { receivedLeases.append($0) }
        server.onTransfer = { receivedTransfers.append($0) }

        // Flood the normal control queue up to its 16-message capacity with transfer offers.
        for index in 0 ..< 16 {
            let entry = try TransferEntry(
                path: "file-\(index).bin",
                kind: .file,
                byteCount: 1024,
                sha256: Data(repeating: UInt8(index + 1), count: 32)
            )
            let manifest = try TransferManifest(transferID: UUID(), entries: [entry])
            try? await client.sendTransfer(.offer(manifest))
        }

        // Priority InputLease must still be accepted and delivered without hitting normal queue backpressure.
        let requestID = UUID()
        try await client.sendInputLease(.request(requestID: requestID, displayID: "display-1", topologyGeneration: 1, ttl: 500))
        try await fixture.wait {
            receivedLeases.contains { if case let .request(id, _, _, _) = $0 { return id == requestID }; return false }
        }
        #expect(client.isActive && server.isActive)
        _ = receivedTransfers
    }

    @Test(arguments: [NativeTransport.quic, .tcp])
    func clipboardAndTransferHandlerFailureDoesNotTearDownMainOrInput(transport: NativeTransport) async throws {
        let fixture = try MainNodeFixture()
        defer { fixture.remove() }
        try fixture.trust(); try fixture.trust(firstSide: false)

        let options = ControlSessionOptions(capabilities: [.heartbeat, .input, .clipboard, .bulk, .transfer])
        let server = try await NativeMainNode.open(
            identity: fixture.second, peer: fixture.first.deviceID,
            directory: fixture.secondDirectory, options: options,
            transport: transport, tcpFallback: false
        )
        let client = try await NativeMainNode.open(
            identity: fixture.first, peer: fixture.second.deviceID,
            directory: fixture.firstDirectory, options: options,
            transport: transport, tcpFallback: false
        )
        defer { client.close(); server.close() }
        let port = try await server.startAccepting(bindHost: .ipv4(.loopback))
        try client.connect(host: .ipv4(.loopback), port: port)
        try await fixture.wait { client.isActive && server.isActive }

        server.onClipboard = { _ in throw ClipboardWireError.notAllowed }
        server.onTransfer = { _ in throw TransferError.bindingMismatch }

        let snapshot = try LocalClipboardSnapshot(source: fixture.first.deviceID, bytes: ["public.utf8-plain-text": Data("test".utf8)])
        try await client.sendClipboard(.offer(snapshot.offer))
        let entry = try TransferEntry(path: "bad.bin", kind: .file, byteCount: 4, sha256: Data(repeating: 2, count: 32))
        let manifest = try TransferManifest(transferID: UUID(), entries: [entry])
        try await client.sendTransfer(.offer(manifest))

        // Give the peer time to process both failing optional handlers, then verify input still works.
        var receivedLease: InputLeaseWireMessage?
        server.onInputLease = { receivedLease = $0 }
        let requestID = UUID()
        try await client.sendInputLease(.request(requestID: requestID, displayID: "display-1", topologyGeneration: 1, ttl: 500))
        try await fixture.wait { receivedLease != nil }
        #expect(client.isActive && server.isActive)
    }

    @Test func automaticModeFallbackToTCPPreservesQUICFailureReason() async throws {
        let fixture = try MainNodeFixture()
        defer { fixture.remove() }
        try fixture.trust(); try fixture.trust(firstSide: false)

        // Server listens on TCP only (no QUIC listener on the port), simulating a peer
        // or network path that rejects UDP/QUIC while accepting TCP.
        let server = try await NativeMainNode.open(
            identity: fixture.second, peer: fixture.first.deviceID,
            directory: fixture.secondDirectory,
            options: .init(capabilities: [.heartbeat]),
            transport: .tcp, tcpFallback: false
        )
        let client = try await NativeMainNode.open(
            identity: fixture.first, peer: fixture.second.deviceID,
            directory: fixture.firstDirectory,
            options: .init(capabilities: [.heartbeat]),
            transport: .quic, tcpFallback: true
        )
        defer { client.close(); server.close() }

        var fallbackReasons: [String] = []
        client.onSnapshot = { snapshot in
            if snapshot.phase == .connecting, snapshot.transport == .tcp, let reason = snapshot.reason {
                fallbackReasons.append(reason)
            }
        }

        let port = try await server.startAccepting(bindHost: .ipv4(.loopback))
        try client.connect(host: .ipv4(.loopback), port: port)
        let deadline = ContinuousClock.now.advanced(by: .seconds(8))
        while !(client.isActive && server.isActive), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        try #require(client.isActive && server.isActive)

        #expect(client.snapshot.transport == .tcp)
        #expect(server.snapshot.transport == .tcp)
        #expect(fallbackReasons.contains(where: { $0.hasPrefix("quic-fallback:") && $0.count > "quic-fallback:".count }))
    }

}
