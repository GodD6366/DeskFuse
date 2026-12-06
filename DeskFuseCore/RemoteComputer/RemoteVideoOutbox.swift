import Foundation

/// Outgoing video frames waiting for the remote-view writer, one slot per session.
///
/// Delta frames reference the frame before them, so congestion may only shed the tail of a
/// group of pictures: a pending frame is replaced only by a key frame, and once a delta frame
/// is shed every later delta frame of that session is shed too until the next key frame.
public struct RemoteVideoOutbox: Sendable {
    private var pending: [UUID: RemoteStreamFrame] = [:]
    private var order: [UUID] = []
    private var awaitingKeyFrame: Set<UUID> = []

    public init() {}

    public var isEmpty: Bool { order.isEmpty }

    /// Returns `true` when this call started shedding the session's frames and the encoder
    /// must emit a key frame to resume it.
    public mutating func enqueue(_ frame: RemoteStreamFrame) -> Bool {
        let sid = frame.sessionID
        if frame.isKeyFrame {
            awaitingKeyFrame.remove(sid)
        } else if awaitingKeyFrame.contains(sid) {
            return false
        } else if pending[sid] != nil {
            awaitingKeyFrame.insert(sid)
            return true
        }
        if pending.updateValue(frame, forKey: sid) == nil {
            order.append(sid)
        }
        return false
    }

    public mutating func next() -> RemoteStreamFrame? {
        while !order.isEmpty {
            if let frame = pending.removeValue(forKey: order.removeFirst()) { return frame }
        }
        return nil
    }

    public mutating func remove(sessionID: UUID) {
        pending.removeValue(forKey: sessionID)
        order.removeAll { $0 == sessionID }
        awaitingKeyFrame.remove(sessionID)
    }

    public mutating func removeAll() {
        self = RemoteVideoOutbox()
    }
}
