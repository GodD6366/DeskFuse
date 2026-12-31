import CoreGraphics
import Foundation

/// Ends the OS drag session that is still held on the machine the files came from.
/// Esc is the system-wide "cancel this drag": the files slide back and nothing is dropped at the edge.
public enum MacDragCancel {
    public static let escapeVirtualKey: CGKeyCode = 53

    /// Posts a synthetic Esc press/release. Our own capture tap passes synthetic events through.
    @discardableResult
    public static func postEscape() -> Bool {
        guard let source = CGEventSource(stateID: .hidSystemState) else { return false }
        // The physical mouse must keep delivering movement and button-up while
        // Finder cancels the local drag. Match the regular input event source.
        source.localEventsSuppressionInterval = 0
        guard let down = CGEvent(keyboardEventSource: source, virtualKey: escapeVirtualKey, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: escapeVirtualKey, keyDown: false) else { return false }
        for event in [down, up] {
            event.setIntegerValueField(.eventSourceUserData, value: MacSyntheticInput.marker)
            event.post(tap: .cghidEventTap)
        }
        return true
    }
}
