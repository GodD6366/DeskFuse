public struct HistorySearchGeneration: Sendable {
    public private(set) var current = 0
    private var accepted: Int?

    public init() {}

    @discardableResult
    public mutating func begin() -> Int {
        current += 1
        accepted = nil
        return current
    }

    /// Advances `current` for a background revision refresh while keeping the
    /// existing `accepted` generation actionable until the replacement publishes,
    /// so incoming syncs or background OCR updates never drop user actions.
    @discardableResult
    public mutating func beginRefreshing() -> Int {
        current += 1
        return current
    }

    @discardableResult
    public mutating func publish(_ generation: Int) -> Bool {
        guard generation == current else { return false }
        accepted = generation
        return true
    }

    public var actionable: Int? { accepted }

    public func allows(_ generation: Int) -> Bool { accepted == generation }
}
