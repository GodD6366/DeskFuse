import Foundation
import Network
import Security

/// Native socket owner with bounded reads and ONE outstanding write. This owner
/// currently runs on MainActor for the Phase 0A probe; real input scheduling still
/// requires the dedicated input path. TLS .ready is not mutual application Ready.
@MainActor
public final class NativeTCPPeer {
    public var onTransportReady: @MainActor () throws -> Void = {}
    public var onEvent: @MainActor (TCPMuxEvent) throws -> Void = { _ in }
    public var onWriteProgress: @MainActor () throws -> Void = {}
    /// Receipt for this exact frame after the socket's contentProcessed. It is
    /// local write processing, not a peer/application acknowledgement.
    public var onFrameWritten: @MainActor (TCPFrame) throws -> Void = { _ in }
    /// The application must revoke input/Blob access when this fires.
    public var onFailure: @MainActor (String) -> Void = { _ in }
    public private(set) var isReady = false
    public private(set) var isStopped = false
    public private(set) var peakQueuedSendBytes = 0
    public private(set) var peakReceivedBytes = 0
    public private(set) var framesSent = 0
    public private(set) var framesReceived = 0
    public var activeStreamCount: Int { mux.activeStreamCount }
    public private(set) var connectionRoute: NativeConnectionRoute?
    let isSessionInitiator: Bool

    let connection: NWConnection
    private let queue = DispatchQueue(label: "cc.godd.deskfuse.v2.tcp-peer")
    private let expectedALPN: String
    let pairingOnly: Bool
    private var mux: TCPMultiplexer
    private var decoder = TCPFrameDecoder()
    private var writing = false
    private var started = false
    private var timer: Task<Void, Never>?

    public init(connection: NWConnection, role: TCPMuxRole, localSessionInitiator: Bool, purpose: ConnectionPurpose = .main) {
        self.connection = connection
        isSessionInitiator = localSessionInitiator
        expectedALPN = purpose.alpn(for: .tcp)
        pairingOnly = purpose == .pairing
        mux = TCPMultiplexer(role: role, localSessionInitiator: localSessionInitiator)
    }

    public func start() {
        guard !started, !isStopped else { return }
        started = true
        if !pairingOnly {
            connection.pathUpdateHandler = { [weak self] _ in
                Task { @MainActor in
                    guard let self, self.isReady, !self.isStopped else { return }
                    do { try self.observeRoute() } catch { self.fail(error) }
                }
            }
            connection.viabilityUpdateHandler = { [weak self] viable in
                guard !viable else { return }
                Task { @MainActor in
                    guard let self, self.isReady, !self.isStopped else { return }
                    self.fail(NativePathFailure.unavailable)
                }
            }
        }
        connection.stateUpdateHandler = { [weak self] state in
            Task { @MainActor in
                guard let self, !self.isStopped else { return }
                switch state {
                case .ready:
                    do {
                        guard let metadata = self.connection.metadata(definition: NWProtocolTLS.definition) as? NWProtocolTLS.Metadata,
                              let alpn = sec_protocol_metadata_get_negotiated_protocol(metadata.securityProtocolMetadata),
                              String(cString: alpn) == self.expectedALPN,
                              sec_protocol_metadata_get_negotiated_tls_protocol_version(metadata.securityProtocolMetadata) == .TLSv13 else {
                            throw TCPMuxError.invalidState
                        }
                        self.isReady = true
                        if !self.pairingOnly { try self.observeRoute() }
                        try self.onTransportReady()
                        self.read()
                        self.pump()
                    } catch { self.fail(error) }
                case let .failed(error): self.fail(error)
                case .cancelled: self.stop()
                default: break
                }
            }
        }
        connection.start(queue: queue)
        timer = Task { [weak self] in
            let started = ContinuousClock.now
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(50)) } catch { return }
                guard let self, !self.isStopped else { return }
                do {
                    if !self.isReady && started.duration(to: .now) >= .seconds(5) { throw TCPMuxError.resetTimeout }
                    try self.mux.tick(now: Self.now)
                    try self.drainMuxEvents()
                    self.pump()
                } catch { self.fail(error); return }
            }
        }
    }

    public func open(_ channel: TCPChannel, header: Data = Data()) throws -> UInt32 {
        guard isReady, !isStopped else { throw TCPMuxError.closed }
        guard !pairingOnly || channel == .control else { throw TCPMuxError.invalidState }
        let id = try mux.open(channel, header: header)
        pump()
        return id
    }

    public func enqueue(_ bytes: Data, on id: UInt32) throws {
        guard isReady, !isStopped else { throw TCPMuxError.closed }
        try mux.enqueue(bytes, on: id, now: Self.now)
        peakQueuedSendBytes = max(peakQueuedSendBytes, mux.queuedSendBytes)
        pump()
    }

    public func consume(_ id: UInt32, maximum: Int = TCPFrame.maximumPayload) throws -> Data {
        let result = try mux.consume(id, maximum: maximum)
        pump()
        return result
    }

    public func finish(_ id: UInt32) throws { try mux.finish(id); pump() }
    public func containsChannel(_ id: UInt32) -> Bool { mux.contains(id) }
    public func closeChannel(_ id: UInt32) throws {
        do { try cancel(id) }
        catch TCPMuxError.invalidState { return }
    }
    public func cancel(_ id: UInt32, reason: TCPResetReason = .cancelled) throws {
        do { try mux.cancel(id, reason: reason, now: Self.now); pump() }
        catch { if mux.isClosed { fail(error) }; throw error }
    }

    func openDataStream(header: Data) throws -> UInt32 {
        guard isReady, !isStopped, !pairingOnly else { throw TCPMuxError.closed }
        guard header.count <= 4096 else { throw TCPMuxError.frameTooLarge }
        let id = try mux.open(.data, header: header)
        peakQueuedSendBytes = max(peakQueuedSendBytes, mux.queuedSendBytes)
        pump()
        return id
    }
    func enqueueDataStream(_ bytes: Data, on id: UInt32) throws {
        guard isReady, !isStopped else { throw TCPMuxError.closed }
        try mux.enqueue(bytes, on: id, now: Self.now)
        peakQueuedSendBytes = max(peakQueuedSendBytes, mux.queuedSendBytes)
        pump()
    }
    func consumeDataStream(_ id: UInt32, maximum: Int) throws -> Data {
        let result = try mux.consume(id, maximum: maximum)
        pump()
        return result
    }
    func closeDataStream(_ id: UInt32) throws {
        try closeChannel(id)
    }
    func containsDataStream(_ id: UInt32) -> Bool { mux.contains(id) }

    public func stop() {
        guard !isStopped else { return }
        isStopped = true
        isReady = false
        timer?.cancel()
        timer = nil
        decoder.close()
        mux.close()
        connection.stateUpdateHandler = nil
        connection.pathUpdateHandler = nil; connection.viabilityUpdateHandler = nil
        connection.cancel()
    }
    private func observeRoute() throws {
        // Re-read the current route rather than retaining a potentially stale
        // path from an earlier callback's actor hop.
        guard let path = connection.currentPath else { return }
        guard path.status == .satisfied else { throw NativePathFailure.unavailable }
        guard let route = NativeConnectionRoute.read(path) else { return }
        if let connectionRoute, connectionRoute != route { throw NativePathFailure.changed }
        connectionRoute = route
    }

    private static var now: UInt64 { DispatchTime.now().uptimeNanoseconds / 1_000_000 }

    private func read() {
        guard !isStopped else { return }
        connection.receive(minimumIncompleteLength: 1, maximumLength: 256 * 1024) { [weak self] data, context, complete, error in
            Task { @MainActor in
                guard let self, !self.isStopped else { return }
                do {
                    if let error { throw error }
                    if let data {
                        var offset = data.startIndex
                        while offset < data.endIndex {
                            let end = min(data.endIndex, offset + 64 * 1024)
                            let frames = try self.decoder.append(Data(data[offset..<end]))
                            for frame in frames {
                                guard !self.pairingOnly || frame.channel == .control else { throw TCPMuxError.invalidState }
                                let events = try self.mux.receive(frame, now: Self.now)
                                self.framesReceived += 1
                                self.peakReceivedBytes = max(self.peakReceivedBytes, self.mux.receivedBytes)
                                for event in events {
                                    if self.isStopped { return }
                                    try self.onEvent(event)
                                }
                                try self.drainMuxEvents()
                            }
                            offset = end
                        }
                    }
                    if complete && context?.isFinal == true {
                        try self.decoder.endOfStream()
                        throw TCPMuxError.closed // EOF always ends session and revokes input.
                    }
                    self.pump()
                    self.read()
                } catch { self.fail(error) }
            }
        }
    }

    private func pump() {
        guard isReady, !isStopped, !writing else { return }
        do {
            let now = Self.now
            guard let first = try mux.nextFrame(now: now) else { return }
            var batch: [TCPFrame] = [first]
            var encoded = first.encoded
            while batch.count < 8, encoded.count < 256 * 1024, let next = try mux.nextFrame(now: now) {
                batch.append(next)
                encoded.append(next.encoded)
            }
            let writtenFrames = batch
            writing = true
            framesSent += writtenFrames.count
            connection.send(content: encoded, contentContext: .defaultStream, isComplete: false,
                            completion: .contentProcessed { [weak self] error in
                Task { @MainActor in
                    guard let self, !self.isStopped else { return }
                    self.writing = false
                    if let error { self.fail(error) }
                    else {
                        do {
                            for frame in writtenFrames {
                                try self.onFrameWritten(frame)
                            }
                            try self.drainMuxEvents()
                            try self.onWriteProgress()
                            self.pump()
                        } catch { self.fail(error) }
                    }
                }
            })
        } catch { fail(error) }
    }

    private func drainMuxEvents() throws {
        for event in mux.drainEvents() {
            guard !isStopped else { return }
            try onEvent(event)
        }
    }

    private func fail(_ error: any Error) {
        guard !isStopped else { return }
        stop()
        onFailure(String(describing: error))
    }
}
