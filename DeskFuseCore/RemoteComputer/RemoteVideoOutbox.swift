import Foundation

/// Outgoing video frames waiting for the remote-view writer, one slot per session.
///
/// Delta frames reference the frame before them, so congestion may only shed the tail of a
/// group of pictures: a pending frame is replaced only by a key frame, and once a delta frame
/// is shed every later delta frame of that session is shed too until the next key frame.
public struct RemoteVideoOutbox: Sendable {
    private let maxPendingPerSession: Int
    private var pending: [UUID: [RemoteStreamFrame]] = [:]
    private var order: [UUID] = []
    private var awaitingKeyFrame: Set<UUID> = []

    public init(maxPendingPerSession: Int = 1) {
        self.maxPendingPerSession = max(1, maxPendingPerSession)
    }

    public var isEmpty: Bool { order.isEmpty }

    /// Returns `true` when this call started shedding the session's frames and the encoder
    /// must emit a key frame to resume it.
    public mutating func enqueue(_ frame: RemoteStreamFrame) -> Bool {
        let sid = frame.sessionID
        if frame.isKeyFrame {
            awaitingKeyFrame.remove(sid)
            let wasEmpty = pending[sid]?.isEmpty ?? true
            pending[sid] = [frame]
            if wasEmpty {
                order.append(sid)
            }
            return false
        }
        if awaitingKeyFrame.contains(sid) {
            return false
        }
        var queue = pending[sid] ?? []
        if queue.count >= maxPendingPerSession {
            awaitingKeyFrame.insert(sid)
            return true
        }
        let wasEmpty = queue.isEmpty
        queue.append(frame)
        pending[sid] = queue
        if wasEmpty {
            order.append(sid)
        }
        return false
    }

    public mutating func next() -> RemoteStreamFrame? {
        while !order.isEmpty {
            let sid = order.removeFirst()
            guard var queue = pending[sid], !queue.isEmpty else {
                pending.removeValue(forKey: sid)
                continue
            }
            let frame = queue.removeFirst()
            if queue.isEmpty {
                pending.removeValue(forKey: sid)
            } else {
                pending[sid] = queue
                order.append(sid)
            }
            return frame
        }
        return nil
    }

    public mutating func remove(sessionID: UUID) {
        pending.removeValue(forKey: sessionID)
        order.removeAll { $0 == sessionID }
        awaitingKeyFrame.remove(sessionID)
    }

    public mutating func removeAll() {
        self = RemoteVideoOutbox(maxPendingPerSession: maxPendingPerSession)
    }
}
