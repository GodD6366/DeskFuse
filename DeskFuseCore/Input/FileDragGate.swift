import Foundation

/// What the source sees at the moment the pointer reaches a screen edge.
public struct FileDragProbe: Equatable, Sendable {
    /// Physical mouse buttons currently down (CGMouseButton raw values).
    public var heldButtons: Set<UInt32>
    /// A blocking modifier (Shift/Control/Option/Command, or Fn when forwarded) is down.
    public var modifierHeld: Bool
    /// `NSPasteboard(name: .drag).changeCount` as of the last moment no button was down.
    /// A real drag session writes the drag pasteboard after the mouse went down, so a later
    /// count means this press started a drag; an equal count means a window drag, a rubber
    /// band or a text selection (none of which touch the drag pasteboard).
    public var baselineChangeCount: Int?
    public var changeCount: Int
    /// The drag pasteboard carries at least one file URL.
    public var hasFileURLs: Bool
    public init(heldButtons: Set<UInt32>, modifierHeld: Bool, baselineChangeCount: Int?, changeCount: Int, hasFileURLs: Bool) {
        self.heldButtons = heldButtons; self.modifierHeld = modifierHeld
        self.baselineChangeCount = baselineChangeCount; self.changeCount = changeCount; self.hasFileURLs = hasFileURLs
    }
}

public enum FileDragGate {
    public enum Decision: Equatable, Sendable {
        /// Nothing held: the normal crossing rules apply.
        case free
        /// A Finder file drag with the left button: cross and carry the files along.
        case fileDrag
        /// Held buttons/modifiers that must keep the pointer local (window drags, shortcuts, selections).
        case blocked
    }
    public static let leftButton: UInt32 = 0

    public static func decide(_ probe: FileDragProbe, peerSupportsFileDrag: Bool) -> Decision {
        if probe.heldButtons.isEmpty { return probe.modifierHeld ? .blocked : .free }
        guard peerSupportsFileDrag, !probe.modifierHeld, probe.heldButtons == [leftButton],
              let baseline = probe.baselineChangeCount, probe.changeCount != baseline, probe.hasFileURLs else { return .blocked }
        return .fileDrag
    }
}

/// Tracks the drag-pasteboard baseline from the pointer samples that arrive while no button is down.
public struct FileDragBaseline: Equatable, Sendable {
    public private(set) var changeCount: Int?
    public init() {}
    public mutating func observe(anyButtonDown: Bool, changeCount current: Int) {
        if !anyButtonDown { changeCount = current }
    }
    public mutating func reset() { changeCount = nil }
}
