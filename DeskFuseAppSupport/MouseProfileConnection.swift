import DeskFuseCore
import Foundation

/// A bounded, ordered profile mailbox for one authenticated main. Input is not
/// granted by this owner; the input execution layer separately owns that gate.
@MainActor
public final class MouseProfileConnection {
    public var onChanged: @MainActor () -> Void = {}
    public var onProfile: @MainActor (MouseProfile) -> Void = { _ in }
    public var onFailure: @MainActor (any Error) -> Void = { _ in }
    public private(set) var isStopped = false
    private let main: NativeMainNode
    public let context: MouseIntentContext
    private var exchange = MouseProfileExchange()
    private var replies: [MouseProfileWireMessage] = []
    private var replyBytes = 0
    private var worker: Task<Void, Never>?
    private var closeToken: UUID?

    public init(main: NativeMainNode, context: MouseIntentContext = MouseIntentContext()) throws {
        guard main.isActive else { throw ControlProtocolError.notReady }
        self.main = main
        self.context = context
        closeToken = try main.observeClose { [weak self] _ in self?.close() }
        main.onMouseProfile = { [weak self] message in
            guard let self, !self.isStopped else { throw ControlProtocolError.notReady }
            let response = try self.exchange.receive(message)
            if case let .sync(profile) = message {
                try self.context.install(profile)
                self.onProfile(profile)
            }
            if let response { try self.enqueue(response) }
            self.onChanged()
        }
    }
    public func announce(_ profile: MouseProfile) throws {
        guard !isStopped, main.isActive else { throw ControlProtocolError.notReady }
        // Admission is transactional with queue capacity: failed enqueue cannot
        // advance our announced version or invalidate the previous Ack.
        var next = exchange
        let message = try next.announce(profile)
        try enqueue(message); exchange = next
    }
    public func isAcknowledged(_ profile: MouseProfile) -> Bool {
        !isStopped && main.isActive && exchange.isAcknowledged(profile)
    }
    public func admitOutgoing(_ event: MouseIntentEvent) throws {
        guard !isStopped, main.isActive else { throw ControlProtocolError.notReady }
        try exchange.admitOutgoing(event)
    }
    public func profile(for event: MouseIntentEvent) throws -> MouseProfile {
        guard !isStopped, main.isActive else { throw ControlProtocolError.notReady }
        return try exchange.profile(for: event)
    }
    public func requestVersion(for event: MouseIntentEvent) throws {
        try event.validate()
        try enqueue(.request(profileID: event.profileID, version: event.profileVersion))
    }
    public func close() {
        guard !isStopped else { return }
        isStopped = true; worker?.cancel(); replies.removeAll(); replyBytes = 0; exchange.reset()
        if let closeToken { main.removeCloseObserver(closeToken) }; closeToken = nil
        onChanged()
    }
    private func enqueue(_ message: MouseProfileWireMessage) throws {
        guard !isStopped, main.isActive else { throw ControlProtocolError.notReady }
        let bytes = try message.encoded().count
        if replies.contains(message) { return }
        guard replies.count < 16, replyBytes + bytes <= 256 * 1024 else { throw ControlProtocolError.backpressure }
        replies.append(message); replyBytes += bytes
        guard worker == nil else { return }
        worker = Task { [weak self] in
            guard let self else { return }
            defer { self.worker = nil }
            do {
                while !self.isStopped, !Task.isCancelled, let next = self.replies.first {
                    try await self.main.sendMouseProfile(next) { !self.isStopped && !Task.isCancelled }
                    guard !self.isStopped else { return }
                    self.replyBytes -= try next.encoded().count; self.replies.removeFirst()
                }
            } catch {
                if !self.isStopped { self.close(); self.onFailure(error) }
            }
        }
    }
}
