import CryptoKit
import DeskFuseAppSupport
import DeskFuseCore
import Foundation

// Development-only peer for validating the native Windows client. It is not a
// product path: it auto-approves pairing, keeps clipboard data in memory, and
// prints wire activity for the interop script.

private let logLock = NSLock()
func hlog(_ text: String) {
    logLock.lock()
    print("HARNESS \(text)")
    fflush(stdout)
    logLock.unlock()
}

private struct PendingOffer {
    let offer: ClipboardOffer
    var blobs: [UUID: Data]
    var bytes: [String: Data]
}

@MainActor
private final class Harness {
    let identity: NativeIdentity
    let peerDirectory: URL
    let localName: String
    let initialText: String?
    let autoInput: Bool
    let targetOnly: Bool
    let syncCollections: Bool
    /// 开启后协商文件传输（含独立传输链路），自动接收对端发来的文件并落到 `<dir>/downloads`。
    let transferDirectory: URL?
    var shelfEnvironment: InputEnvironmentEngine?
    var shelfParticipant = false
    var directShelf = NativeFileShelf()
    var transferConnection: TransferConnection?
    var transferBulk: ClipboardBulkTransport?
    var lastTransferLog = ""
    var pairing: NativePairingNode?
    var main: NativeMainNode?
    var historySession: HistorySession?
    var collectionSync: ClipboardCollectionSyncConnection?
    var approvedContext: Data?
    var peerDevice: DeviceID?
    var targets: [InputDisplayDescriptor] = []
    var topology: UInt64 = 0
    var leaseID: UUID?
    var leaseDisplay: String?
    var leaseTTL: UInt64 = 0
    var sequence: UInt64 = 0
    var epoch: UInt64 = 0
    var initialOfferSent = false
    var outgoing: [UUID: PendingOffer] = [:]
    var incoming: [UUID: (offer: ClipboardOffer, type: String, request: UUID, data: Data)] = [:]
    var inputChannelReady = false
    var autoTask: Task<Void, Never>?
    var targetLease: InputLease?
    var targetDisplayID = "mac-harness-display"

    init(identity: NativeIdentity, directory: URL, localName: String, initialText: String?, autoInput: Bool, targetOnly: Bool, syncCollections: Bool = false, transferDirectory: URL? = nil) {
        self.transferDirectory = transferDirectory
        self.identity = identity
        peerDirectory = directory
        self.localName = localName
        self.initialText = initialText
        self.autoInput = autoInput
        self.targetOnly = targetOnly
        self.syncCollections = syncCollections
    }

    func start() async throws {
        try FileManager.default.createDirectory(at: peerDirectory, withIntermediateDirectories: true)
        if syncCollections {
            try await seedCollectionHistory()
        }
        let node = try await NativePairingNode.open(
            identity: identity, role: .acceptor, directory: peerDirectory,
            duration: 120_000, approval: .receiverConfirmation, localName: localName
        )
        pairing = node
        node.onSnapshot = { [weak self, weak node] snapshot in
            guard let self, let node, self.pairing === node else { return }
            hlog("PAIR phase=\(snapshot.phase.rawValue) peer=\(snapshot.peer.map { DeviceID.description($0) } ?? "-") localVerified=\(snapshot.localVerified) peerConfirmed=\(snapshot.peerConfirmed) committed=\(snapshot.localTrustCommitted) failure=\(snapshot.failure ?? "-")")
            if snapshot.phase == .peerObserved, snapshot.peerConfirmed, let context = snapshot.contextID,
               self.approvedContext != context {
                self.approvedContext = context
                hlog("PAIR approving context")
                node.approveLocally(contextID: context)
            }
        }
        node.onLocalTrustCommitted = { [weak self, weak node] peer in
            guard let self, let node, self.pairing === node else { return }
            hlog("PAIR committed peer=\(DeviceID.description(peer.deviceID)) name=\(peer.name)")
            Task { await self.openMain(peer: peer) }
        }
        node.onMainEndpoint = { _, _ in }
        node.onChannelClosed = { reason in hlog("PAIR channel closed \(reason)") }
        let port = try await node.startAccepting()
        hlog("PAIR listening port=\(port) device=\(DeviceID.description(identity.deviceID)) name=\(localName)")
    }

    func seedCollectionHistory() async throws {
        let histDir = peerDirectory.appendingPathComponent("History", isDirectory: true)
        let store = try ClipboardHistoryStore(directory: histDir)
        await store.setSyncDeviceID(identity.deviceID)

        let localOnly = try LocalClipboardSnapshot(source: identity.deviceID, bytes: ["public.utf8-plain-text": Data("mac-local-only".utf8)])
        _ = try await store.store(try PreparedClipboard(offer: localOnly.offer, downloaded: localOnly.bytes))

        let favSnap = try LocalClipboardSnapshot(source: identity.deviceID, bytes: ["public.utf8-plain-text": Data("mac-fav-text".utf8)])
        let favID = try await store.store(try PreparedClipboard(offer: favSnap.offer, downloaded: favSnap.bytes))
        try await store.favorite(favID, mode: .offline)
        try await store.setTitle(favID, title: "Mac收藏笔记")

        var bigPng = Data(count: 130 * 1024)
        for i in 0..<bigPng.count { bigPng[i] = UInt8((i * 19 + 5) & 0xFF) }
        let imgSnap = try LocalClipboardSnapshot(source: identity.deviceID, bytes: ["public.png": bigPng])
        let imgID = try await store.store(try PreparedClipboard(offer: imgSnap.offer, downloaded: imgSnap.bytes))
        let list = try await store.createList(name: "Mac列表")
        try await store.addListMember(imgID, to: list.id)
        try await store.close()

        historySession = try await HistorySession.open(directory: peerDirectory)
        hlog("COLLECTION_SEEDED digest=\(try await historySession!.collectionSyncDigest())")
    }

    func logCollectionStatus(_ state: ClipboardCollectionSyncState) {
        guard let session = historySession else { return }
        Task { @MainActor in
            let lists = (try? await session.lists()) ?? []
            let rows = (try? await session.rows(query: "", favorites: false, limit: 100)) ?? []
            let missing = (try? await session.missingCollectionBlobs()) ?? []
            let digest = (try? await session.collectionSyncDigest()) ?? "-"
            let listNames = lists.map(\.name).sorted().joined(separator: ",")
            let previews = rows.map(\.preview).joined(separator: "|")
            hlog("COLLECTION_SYNC state=\(state) digest=\(digest) lists=\(listNames) items=\(rows.count) missing=\(missing.count) previews=\(previews)")
        }
    }

    func openMain(peer: TrustedPeer) async {
        do {
            var caps: ControlCapabilities = [.heartbeat, .clipboard, .input, .inputTrackpad]
            if CommandLine.arguments.contains("--input-environment") { caps.insert(.inputEnvironment) }
            if shelfEnvironment != nil { caps.formUnion([.sharedShelf, .sharedShelfSync, .inputEnvironment]) }
            if syncCollections { caps.insert(.clipboardCollections) }
            if transferDirectory != nil { caps.formUnion([.transfer, .bulk]) }
            let options = ControlSessionOptions(
                capabilities: caps,
                required: [.heartbeat],
                receiveMaximum: 2 * 1024 * 1024
            )
            let node = try await NativeMainNode.open(
                identity: identity, peer: peer.deviceID, directory: peerDirectory,
                options: options, transport: .tcp, tcpFallback: false
            )
            main = node
            node.onSnapshot = { [weak self, weak node] snapshot in
                guard let self, let node, self.main === node else { return }
                hlog("MAIN phase=\(snapshot.phase.rawValue) transport=\(snapshot.transport.rawValue) port=\(snapshot.listeningPort.map(String.init) ?? "-")")
                if snapshot.phase == .active, self.transferDirectory != nil, self.transferConnection == nil {
                    Task { await self.setupTransfer(node: node) }
                }
                if snapshot.phase == .active, !self.initialOfferSent {
                    self.initialOfferSent = true
                    if self.syncCollections, let session = self.historySession, node.clipboardCollectionsAvailable {
                        do {
                            let sync = try ClipboardCollectionSyncConnection(main: node, peerDeviceID: peer.deviceID, session: session)
                            sync.onChanged = { [weak self] state in
                                self?.logCollectionStatus(state)
                            }
                            sync.onLibraryUpdated = { [weak self] in
                                if let current = self?.collectionSync?.state {
                                    self?.logCollectionStatus(current)
                                }
                            }
                            self.collectionSync = sync
                        } catch {
                            hlog("COLLECTION_SYNC init failed \(error)")
                        }
                    }
                    if self.targetOnly {
                        self.announceTargets()
                        Task { [weak self] in
                            try? await Task.sleep(for: .seconds(1))
                            self?.announceTargets()
                        }
                    }
                    if let text = self.initialText { self.sendOffer(text: text) }
                }
            }
            node.onClipboard = { [weak self] message in
                guard let self else { return }
                Task { await self.receiveClipboard(message) }
            }
            node.onInputLease = { [weak self] message in
                guard let self else { return }
                self.receiveLease(message)
            }
            node.onInputEnvelope = { [weak self] envelope in
                guard let self else { return }
                self.receiveEnvelope(envelope)
            }
            let port = try await node.startAccepting(bindHost: nil, port: nil)
            hlog("MAIN listening port=\(port)")
            pairing?.announceMainListener(port: port)
            startStdin()
        } catch {
            hlog("MAIN open failed \(error)")
        }
    }

    func setupTransfer(node: NativeMainNode) async {
        guard transferConnection == nil, let directory = transferDirectory else { return }
        do {
            let library = try await TransferLibrary.open(directory: directory.appendingPathComponent("Transfers"))
            guard transferConnection == nil else { return }
            try FileManager.default.createDirectory(at: directory.appendingPathComponent("downloads"), withIntermediateDirectories: true)
            let bulk = ClipboardBulkTransport(main: node)
            let connection = TransferConnection(main: node, bulk: bulk, library: library, downloadsDirectory: directory.appendingPathComponent("downloads"))
            try connection.setReceiveAllowed(true)
            connection.onUpdate = { [weak self] items in
                guard let self else { return }
                for item in items {
                    let line = "item chunk=\(item.manifest.chunkBytes) bytes=\(item.manifest.totalBytes) offered=\(item.isOffered) active=\(item.active) phase=\(item.progress?.phase.rawValue ?? "-") failure=\(item.failure ?? "-")"
                    if line != self.lastTransferLog { self.lastTransferLog = line; hlog("TRANSFER \(line)") }
                }
            }
            connection.onOutgoingStatus = { statuses in hlog("TRANSFER outgoing \(statuses.values.map { "\($0)" }.joined(separator: ","))") }
            connection.onError = { hlog("TRANSFER error \($0)") }
            bulk.onClosed = { [weak connection] in hlog("TRANSFER bulk closed"); try? connection?.bulkClosed() }
            transferBulk = bulk
            transferConnection = connection
            if shelfEnvironment != nil {
                connection.shelfAdmitted = { [weak self] in self?.shelfParticipant == true }
                connection.onShelfEvent = { event in
                    switch event {
                    case let .participation(enabled): hlog("SHELF peer=\(enabled)")
                    case let .show(anchor):
                        if let anchor {
                            hlog(String(format: "SHELF revealed x=%.2f y=%.2f", anchor.x, anchor.y))
                        } else {
                            hlog("SHELF revealed")
                        }
                    case .hide: hlog("SHELF hidden")
                    case let .offered(id, _): hlog("SHELF offered=\(id)")
                    case let .ready(id, url): hlog("SHELF ready=\(id) path=\(url.path)")
                    case let .consumed(id): hlog("SHELF consumed=\(id)")
                    case let .withdrawn(id): hlog("SHELF withdrawn=\(id)")
                    case let .failed(id, reason): hlog("SHELF failed=\(id) reason=\(reason)")
                    case .closed: hlog("SHELF closed")
                    }
                }
                try await connection.sendShelfParticipation(shelfParticipant)
            }
            hlog("TRANSFER ready link=\(node.transferLinkAvailable) largeChunks=\(node.largeTransferChunksAvailable) dataStreams=\(node.dataStreamsAvailable)")
        } catch {
            hlog("TRANSFER setup failed \(error)")
        }
    }

    func startStdin() {
        Task.detached { [weak self] in
            while let line = readLine() {
                let parts = line.split(separator: " ", maxSplits: 1).map(String.init)
                guard let self else { return }
                await MainActor.run { self.handle(parts) }
            }
        }
    }

    func handle(_ parts: [String]) {
        guard let command = parts.first else { return }
        switch command {
        case "offer":
            sendOffer(text: parts.count > 1 ? parts[1] : "hello from Mac")
        case "request":
            requestLease()
        case "claim":
            guard let main else { return }
            let claim = UInt64(parts.last ?? "") ?? 1
            Task {
                do {
                    try await main.sendInputLease(.controllerPresence(isController: true, ssid: nil,
                        preferredController: identity.deviceID.fingerprint, claimedAtMs: claim, receiverPaused: false))
                    hlog("INPUT claimed \(claim)")
                } catch {
                    hlog("INPUT claim failed \(error)")
                }
            }
        case "enter":
            sendEnter()
        case "press":
            sendSemantic(usage: UInt16(parts.count > 1 ? parts[1] : "4") ?? 4, down: true)
        case "release":
            sendSemantic(usage: UInt16(parts.count > 1 ? parts[1] : "4") ?? 4, down: false)
        case "leave":
            sendLeave()
        case "shelfstage" where shelfEnvironment != nil && parts.count == 2:
            directShelf.add([URL(fileURLWithPath: parts[1])])
        case "shelfshow", "shelfhide", "shelfadd", "shelfconsume", "shelfsend":
            guard shelfEnvironment != nil, let connection = transferConnection else { return }
            Task {
                do {
                    switch command {
                    case "shelfshow":
                        var anchor: ShelfAnchor? = nil
                        if parts.count == 2 {
                            let coords = parts[1].split(separator: " ").compactMap { Double($0) }
                            if coords.count == 2 { anchor = ShelfAnchor(x: coords[0], y: coords[1]) }
                        }
                        try await connection.showSharedShelf(anchor: anchor)
                    case "shelfhide":
                        try await connection.hideSharedShelf()
                    case "shelfadd" where parts.count == 2:
                        let id = UUID()
                        try await connection.offerSharedShelf(itemID: id, url: URL(fileURLWithPath: parts[1]))
                        hlog("SHELF shared=\(id)")
                    case "shelfsend":
                        try await directShelf.send { try await connection.share($0) }
                        hlog("SHELF direct retained=\(directShelf.urls.count)")
                    case "shelfconsume" where parts.count == 2:
                        guard let id = UUID(uuidString: parts[1]) else { return }
                        try await connection.consumeSharedShelf(itemID: id)
                        hlog("SHELF removed=\(id)")
                    default: break
                    }
                } catch { hlog("SHELF \(command) failed: \(error)") }
            }
        case "sendfile":
            guard let connection = transferConnection, parts.count > 1 else { hlog("TRANSFER sendfile not ready"); return }
            let url = URL(fileURLWithPath: parts[1])
            Task {
                do { try await connection.share([url]); hlog("TRANSFER shared \(url.lastPathComponent)") }
                catch { hlog("TRANSFER share failed \(error)") }
            }
        case "quit":
            hlog("QUIT")
            exit(0)
        default:
            hlog("UNKNOWN \(command)")
        }
    }

    func sendOffer(text: String) {
        guard let main, main.isActive else { hlog("OFFER main not active"); return }
        do {
            let bytes = Data(text.utf8)
            let representation = try ClipboardRepresentation(
                type: "public.utf8-plain-text", blobID: UUID(), byteCount: bytes.count,
                sha256: Data(SHA256.hash(data: bytes)), inlineBytes: bytes
            )
            let offer = try ClipboardOffer(
                entryID: UUID(), source: identity.deviceID,
                representations: [representation], retentionMilliseconds: 600_000
            )
            var pending = PendingOffer(offer: offer, blobs: [:], bytes: [:])
            pending.bytes["public.utf8-plain-text"] = bytes
            outgoing[offer.entryID] = pending
            try sendClipboard(.offer(offer))
            hlog("CLIPBOARD sent offer bytes=\(bytes.count) text=\(String(text.prefix(60)))")
        } catch {
            hlog("CLIPBOARD offer failed \(error)")
        }
    }

    func receiveClipboard(_ message: ClipboardWireMessage) async {
        guard let main else { return }
        do {
            switch message {
            case let .offer(offer):
                hlog("CLIPBOARD offer from peer formats=\(offer.representations.map { "\($0.type):\($0.byteCount)" }.joined(separator: ","))")
                try await main.sendClipboard(.receipt(offerID: offer.entryID, status: .accepted))
                for representation in offer.representations where representation.inlineBytes == nil {
                    let request = UUID()
                    incoming[offer.entryID] = (offer, representation.type, request, Data())
                    try await main.sendClipboard(.pull(offerID: offer.entryID, blobID: representation.blobID, requestID: request, offset: 0))
                    break
                }
                if offer.representations.allSatisfy({ $0.inlineBytes != nil }) {
                    let text = offer.representations.first(where: { $0.type == "public.utf8-plain-text" })?.inlineBytes.flatMap { String(data: $0, encoding: .utf8) }
                    hlog("CLIPBOARD inline text=\(text ?? "-")")
                }
            case let .pull(offerID, blobID, requestID, offset):
                guard let pending = outgoing[offerID],
                      let bytes = pending.blobs[blobID] ?? pending.bytes.values.first else {
                    try await main.sendClipboard(.unavailable(requestID: requestID, status: .unavailable))
                    return
                }
                let start = Int(offset)
                guard start <= bytes.count else { return }
                let end = min(start + ClipboardWireMessage.maximumChunkBytes, bytes.count)
                let chunk = bytes.subdata(in: start..<end)
                try await main.sendClipboard(.chunk(requestID: requestID, offset: offset, bytes: chunk, final: end == bytes.count))
                if end == bytes.count { outgoing.removeValue(forKey: offerID) }
            case let .chunk(requestID, offset, bytes, final):
                guard let job = incoming.first(where: { $0.value.request == requestID }) else { return }
                var updated = job.value
                updated.data.append(bytes)
                incoming[job.key] = updated
                if final {
                    let text = String(data: updated.data, encoding: .utf8) ?? "<binary \(updated.data.count)>"
                    hlog("CLIPBOARD received type=\(updated.type) bytes=\(updated.data.count) text=\(String(text.prefix(80)))")
                    incoming.removeValue(forKey: job.key)
                } else {
                    try await main.sendClipboard(.pull(offerID: updated.offer.entryID, blobID: updated.offer.representations.first(where: { $0.type == updated.type })?.blobID ?? UUID(), requestID: requestID, offset: UInt32(updated.data.count)))
                }
            case let .receipt(offerID, status):
                hlog("CLIPBOARD receipt \(offerID) status=\(status.rawValue)")
            case let .withdraw(offerID):
                hlog("CLIPBOARD withdraw \(offerID)")
                outgoing.removeValue(forKey: offerID)
            case let .unavailable(requestID, status):
                hlog("CLIPBOARD unavailable \(requestID) status=\(status.rawValue)")
            }
        } catch {
            hlog("CLIPBOARD error \(error)")
        }
    }

    func sendClipboard(_ message: ClipboardWireMessage) throws {
        guard let main else { throw ControlProtocolError.notReady }
        Task { try? await main.sendClipboard(message) }
    }

    func receiveLease(_ message: InputLeaseWireMessage) {
        if var environment = shelfEnvironment, let main, main.inputEnvironmentAvailable,
           case let .controllerPresence(controller, ssid, preferred, claim, paused) = message {
            let peer = main.snapshot.peer.fingerprint
            let now = DispatchTime.now().uptimeNanoseconds / 1_000_000
            environment.receivePresence(from: peer, isController: controller, ssid: ssid, preferred: preferred,
                                        claimedAtMs: claim, receiverPaused: paused, nowMs: now,
                                        trustedPeers: [peer], locality: .sameLan, includedInCurrentScene: true)
            environment.tick(nowMs: now, trustedPeers: [peer], connectedPeers: [peer], activeIncomingPeer: nil, isActivelyControlling: false)
            let snapshot = environment.snapshot(activeIncomingPeer: nil, connectedPeers: [peer])
            let participates = main.sharedShelfAvailable && !snapshot.pendingTransition && snapshot.sameDeskPeers.contains(peer)
                && snapshot.roleState == .controlled(controller: peer)
            shelfEnvironment = environment
            if participates != shelfParticipant {
                shelfParticipant = participates
                Task {
                    do { try await transferConnection?.sendShelfParticipation(participates); hlog("SHELF local=\(participates)") }
                    catch { hlog("SHELF participation failed: \(error)") }
                }
            }
            return
        }
        if targetOnly {
            receiveTargetLease(message)
            return
        }
        switch message {
        case let .targets(generation, displays):
            targets = displays
            topology = generation
            hlog("INPUT targets generation=\(generation) displays=\(displays.map { "\($0.id)[\(Int($0.bounds.x)),\(Int($0.bounds.y)) \(Int($0.bounds.width))x\(Int($0.bounds.height))]" }.joined(separator: ","))")
            if autoInput { requestLease() }
        case let .grant(requestID, leaseID, display, topology, ttl):
            self.leaseID = leaseID
            leaseDisplay = display
            self.topology = topology
            leaseTTL = ttl
            sequence = 0
            epoch = 1
            hlog("INPUT grant lease=\(leaseID) display=\(display) ttl=\(ttl) request=\(requestID)")
            if autoInput {
                autoTask?.cancel()
                autoTask = Task { [weak self] in
                    guard let self else { return }
                    while !Task.isCancelled, self.leaseID == leaseID {
                        try? await Task.sleep(for: .milliseconds(350))
                        guard self.leaseID == leaseID else { return }
                        try? await self.main?.sendInputLease(.renew(leaseID: leaseID, ttl: ttl))
                    }
                }
                Task { [weak self] in
                    try? await Task.sleep(for: .milliseconds(250))
                    guard let self else { return }
                    self.sendEnter()
                    try? await Task.sleep(for: .milliseconds(250))
                    self.sendSemantic(usage: 4, down: true)
                    try? await Task.sleep(for: .milliseconds(150))
                    self.sendSemantic(usage: 4, down: false)
                    try? await Task.sleep(for: .milliseconds(150))
                    if self.main?.inputTrackpadAvailable == true {
                        self.sendSemantic(.trackpad(.swipe(.up)))
                        try? await Task.sleep(for: .milliseconds(150))
                    } else {
                        hlog("INPUT trackpad not negotiated")
                    }
                    self.sendLeave()
                }
            }
        case let .renewed(leaseID, ttl):
            leaseTTL = ttl
            hlog("INPUT renewed lease=\(leaseID) ttl=\(ttl)")
        case let .revoked(leaseID, reason):
            hlog("INPUT revoked lease=\(leaseID) reason=\(reason)")
            if leaseID == self.leaseID { self.leaseID = nil; autoTask?.cancel(); autoTask = nil }
        case let .denied(requestID, reason):
            hlog("INPUT denied request=\(requestID) reason=\(reason)")
        default:
            break
        }
    }

    func announceTargets() {
        guard let main, main.isActive else { return }
        let bounds = try! InputDisplayBounds(x: 0, y: 0, width: 1920, height: 1080)
        let display = try! InputDisplayDescriptor(id: targetDisplayID, name: "Mac Harness Display", bounds: bounds)
        Task {
            do {
                try await main.sendInputLease(.targets(topologyGeneration: 1, displays: [display]))
                hlog("INPUT announced targets display=\(self.targetDisplayID)")
            } catch {
                hlog("INPUT targets failed \(error)")
            }
        }
    }

    func receiveTargetLease(_ message: InputLeaseWireMessage) {
        guard let main, main.isActive, let binding = main.snapshot.binding else { return }
        switch message {
        case let .request(requestID, displayID, topology, ttl):
            guard displayID == targetDisplayID, topology == 1 else {
                Task { try? await main.sendInputLease(.denied(requestID: requestID, reason: .wrongTarget)) }
                return
            }
            let session = InputSession(id: binding.sessionID, generation: binding.generation, controller: main.snapshot.peer, target: identity.deviceID)
            let lease = InputLease(id: UUID(), session: session, displayID: displayID, topologyGeneration: topology)
            targetLease = lease
            Task {
                do {
                    try await main.sendInputLease(.grant(requestID: requestID, leaseID: lease.id, displayID: displayID, topologyGeneration: topology, ttl: ttl))
                    hlog("INPUT target granted lease=\(lease.id) ttl=\(ttl)")
                } catch {
                    hlog("INPUT target grant failed \(error)")
                }
            }
        case let .renew(renewLeaseID, ttl):
            guard let lease = targetLease, lease.id == renewLeaseID else { return }
            Task {
                try? await main.sendInputLease(.renewed(leaseID: renewLeaseID, ttl: ttl))
            }
        case let .release(releaseLeaseID):
            guard let lease = targetLease, lease.id == releaseLeaseID else { return }
            targetLease = nil
            self.leaseID = nil
            autoTask?.cancel()
            autoTask = nil
            Task {
                try? await main.sendInputLease(.revoked(leaseID: releaseLeaseID, reason: .leave))
            }
        default:
            break
        }
    }

    func receiveEnvelope(_ envelope: InputWireEnvelope) {
        guard targetOnly, let lease = targetLease else { return }
        do {
            let packet = try envelope.decode(authorized: lease)
            switch packet.payload {
            case let .motion(sample):
                hlog("INPUT motion epoch=\(sample.epoch) seq=\(sample.sequence) dx=\(sample.totals.dx) dy=\(sample.totals.dy) sx=\(sample.totals.scrollX) sy=\(sample.totals.scrollY)")
            case let .reliable(input, sequence):
                switch input {
                case let .enter(epoch, anchor, held):
                    hlog("INPUT enter seq=\(sequence) epoch=\(epoch) anchor=\(anchor.x),\(anchor.y) held=\(held.count)")
                case let .transition(final, epoch, anchor, event):
                    hlog("INPUT transition seq=\(sequence) epoch=\(epoch) anchor=\(anchor.x),\(anchor.y) final=\(final.totals.dx),\(final.totals.dy) event=\(event)")
                case let .snapshot(sample):
                    hlog("INPUT snapshot seq=\(sequence) totals=\(sample.totals.dx),\(sample.totals.dy)")
                case let .leave(final, anchor):
                    hlog("INPUT leave seq=\(sequence) final=\(final.totals.dx),\(final.totals.dy) anchor=\(anchor.x),\(anchor.y)")
                    targetLease = nil
                    leaseID = nil
                    autoTask?.cancel()
                    autoTask = nil
                    Task { try? await main?.sendInputLease(.revoked(leaseID: lease.id, reason: .leave)) }
                case .reset:
                    hlog("INPUT reset seq=\(sequence)")
                    targetLease = nil
                    leaseID = nil
                    autoTask?.cancel()
                    autoTask = nil
                    Task { try? await main?.sendInputLease(.revoked(leaseID: lease.id, reason: .reset)) }
                }
            }
        } catch {
            hlog("INPUT envelope rejected: \(error)")
        }
    }

    func requestLease() {
        guard let main, main.isActive else { hlog("INPUT request main inactive"); return }
        guard let display = targets.first else { hlog("INPUT request no targets"); return }
        Task {
            do {
                try await main.sendInputLease(.request(requestID: UUID(), displayID: display.id, topologyGeneration: topology, ttl: 1200))
                hlog("INPUT requested display=\(display.id) topology=\(topology)")
            } catch {
                hlog("INPUT request failed \(error)")
            }
        }
    }

    func inputLease() -> InputLease? {
        guard let main, let leaseID, let display = leaseDisplay, let binding = main.snapshot.binding else { return nil }
        let session = InputSession(id: binding.sessionID, generation: binding.generation, controller: identity.deviceID, target: main.snapshot.peer)
        return InputLease(id: leaseID, session: session, displayID: display, topologyGeneration: topology)
    }

    func sendEnter() {
        guard let main, let lease = inputLease(), let display = targets.first else { hlog("INPUT enter no lease"); return }
        sequence = 1
        epoch = 1
        do {
            let anchor = InputAnchor(x: display.bounds.x + display.bounds.width / 2, y: display.bounds.y + display.bounds.height / 2)
            let packet = InputWirePacket(lease: lease, payload: .reliable(.enter(epoch: epoch, anchor: anchor, held: []), sequence: sequence))
            try main.sendInput(packet)
            hlog("INPUT sent enter epoch=1 anchor=\(anchor.x),\(anchor.y)")
        } catch {
            hlog("INPUT enter failed \(error)")
        }
    }

    func sendSemantic(usage: UInt16, down: Bool) {
        sendSemantic(down ? .press(.key(page: 7, usage: usage)) : .release(.key(page: 7, usage: usage)))
    }

    func sendSemantic(_ event: SemanticInput) {
        guard let main, let lease = inputLease(), let display = targets.first else { hlog("INPUT semantic no lease"); return }
        sequence += 1
        do {
            let anchor = InputAnchor(x: display.bounds.x + display.bounds.width / 2, y: display.bounds.y + display.bounds.height / 2)
            let final = MotionSample(epoch: epoch, sequence: 0, totals: .zero)
            let packet = InputWirePacket(lease: lease, payload: .reliable(.transition(final: final, nextEpoch: epoch + 1, anchor: anchor, event: event), sequence: sequence))
            epoch += 1
            try main.sendInput(packet)
            hlog("INPUT sent \(event) sequence=\(sequence)")
        } catch {
            hlog("INPUT semantic failed \(error)")
        }
    }

    func sendLeave() {
        guard let main, let lease = inputLease(), let display = targets.first else { hlog("INPUT leave no lease"); return }
        sequence += 1
        do {
            let anchor = InputAnchor(x: display.bounds.x + display.bounds.width / 2, y: display.bounds.y + display.bounds.height / 2)
            let final = MotionSample(epoch: epoch, sequence: 0, totals: .zero)
            let packet = InputWirePacket(lease: lease, payload: .reliable(.leave(final: final, anchor: anchor), sequence: sequence))
            try main.sendInput(packet)
            hlog("INPUT sent leave sequence=\(sequence)")
        } catch {
            hlog("INPUT leave failed \(error)")
        }
    }
}

@main
struct HarnessMain {
    static func main() async {
        let arguments = CommandLine.arguments
        if arguments.count >= 3, arguments[1] == "--check-cert" {
            do {
                let der = try Data(contentsOf: URL(fileURLWithPath: arguments[2]))
                let id = try CertificatePin.validate(der, expected: nil)
                print("CERT OK \(id.fingerprint)")
            } catch {
                print("CERT FAIL \(error)")
                exit(2)
            }
            return
        }
        let directory = URL(fileURLWithPath: arguments.count > 1 ? arguments[1] : FileManager.default.temporaryDirectory.appendingPathComponent("deskfuse-windows-harness").path)
        let name = arguments.count > 2 ? arguments[2] : "MacHarness"
        let initialText = arguments.count > 3 && !arguments[3].isEmpty ? arguments[3] : nil
        let autoInput = arguments.contains("--auto-input")
        let targetOnly = arguments.contains("--target-only")
        let syncCollections = arguments.contains("--sync-collections")
        let transferDirectory = arguments.firstIndex(of: "--transfer").flatMap { index in
            arguments.indices.contains(index + 1) ? URL(fileURLWithPath: arguments[index + 1], isDirectory: true) : nil
        }
        do {
            let identity = try NativeIdentity.loadOrCreate(fileURL: directory.appendingPathComponent("identity.key"))
            hlog("IDENTITY device=\(DeviceID.description(identity.deviceID))")
            let harness = Harness(identity: identity, directory: directory, localName: name, initialText: initialText, autoInput: autoInput, targetOnly: targetOnly, syncCollections: syncCollections, transferDirectory: transferDirectory)
            if arguments.contains("--shelf") { harness.shelfEnvironment = InputEnvironmentEngine(localDevice: identity.deviceID.fingerprint) }
            try await harness.start()
            while true { try await Task.sleep(for: .seconds(3600)) }
        } catch {
            hlog("FATAL \(error)")
            exit(1)
        }
    }
}

private extension DeviceID {
    static func description(_ device: DeviceID) -> String {
        device.fingerprint
    }
}
