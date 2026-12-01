import Carbon.HIToolbox
import Combine
import DeskFuseCore
import Foundation

public enum NativeHistoryPanelHotKeyError: Error, Equatable, Sendable {
    case invalidBinding
    case conflict
    case failed(OSStatus)
}

public struct NativeHistoryPanelHotKeyFailure: Equatable, Sendable {
    public let binding: WorkflowHotKey
    public let error: NativeHistoryPanelHotKeyError

    public init(binding: WorkflowHotKey, error: NativeHistoryPanelHotKeyError) {
        self.binding = binding
        self.error = error
    }

    public var message: String {
        switch error {
        case .invalidBinding:
            return "快捷键需要 Command、Option 或 Control 中的至少一个修饰键。"
        case .conflict:
            return "\(binding.displayName) 已被系统或其他应用占用。"
        case .failed(let status):
            return "\(binding.displayName) 注册失败（OSStatus \(status)）。"
        }
    }
}

public struct NativeHistoryPanelHotKeyChoice: Identifiable, Sendable {
    public let name: String
    public let keyCode: UInt32
    public var id: UInt32 { keyCode }

    public init(name: String, keyCode: UInt32) {
        self.name = name
        self.keyCode = keyCode
    }

    public static let all: [NativeHistoryPanelHotKeyChoice] = [
        .init(name: "A", keyCode: 0x00), .init(name: "B", keyCode: 0x0B),
        .init(name: "C", keyCode: 0x08), .init(name: "D", keyCode: 0x02),
        .init(name: "E", keyCode: 0x0E), .init(name: "F", keyCode: 0x03),
        .init(name: "G", keyCode: 0x05), .init(name: "H", keyCode: 0x04),
        .init(name: "I", keyCode: 0x22), .init(name: "J", keyCode: 0x26),
        .init(name: "K", keyCode: 0x28), .init(name: "L", keyCode: 0x25),
        .init(name: "M", keyCode: 0x2E), .init(name: "N", keyCode: 0x2D),
        .init(name: "O", keyCode: 0x1F), .init(name: "P", keyCode: 0x23),
        .init(name: "Q", keyCode: 0x0C), .init(name: "R", keyCode: 0x0F),
        .init(name: "S", keyCode: 0x01), .init(name: "T", keyCode: 0x11),
        .init(name: "U", keyCode: 0x20), .init(name: "V", keyCode: 0x09),
        .init(name: "W", keyCode: 0x0D), .init(name: "X", keyCode: 0x07),
        .init(name: "Y", keyCode: 0x10), .init(name: "Z", keyCode: 0x06),
        .init(name: "0", keyCode: 0x1D), .init(name: "1", keyCode: 0x12),
        .init(name: "2", keyCode: 0x13), .init(name: "3", keyCode: 0x14),
        .init(name: "4", keyCode: 0x15), .init(name: "5", keyCode: 0x17),
        .init(name: "6", keyCode: 0x16), .init(name: "7", keyCode: 0x1A),
        .init(name: "8", keyCode: 0x1C), .init(name: "9", keyCode: 0x19),
        .init(name: "F1", keyCode: 0x7A), .init(name: "F2", keyCode: 0x78),
        .init(name: "F3", keyCode: 0x63), .init(name: "F4", keyCode: 0x76),
        .init(name: "F5", keyCode: 0x60), .init(name: "F6", keyCode: 0x61),
        .init(name: "F7", keyCode: 0x62), .init(name: "F8", keyCode: 0x64),
        .init(name: "F9", keyCode: 0x65), .init(name: "F10", keyCode: 0x6D),
        .init(name: "F11", keyCode: 0x67), .init(name: "F12", keyCode: 0x6F),
    ]
}

public enum NativeHistoryPanelHotKeyDefaults {
    /// The default is only a stored choice. Nothing is registered until the
    /// person enables the toggle in Settings.
    public static let binding = try! WorkflowHotKey(
        keyCode: 0x09,
        modifiers: [.control, .option]
    )
    public static let shelfBinding = try! WorkflowHotKey(keyCode: 0x01, modifiers: [.control, .option])
}

/// One exclusive Carbon global hot key for an auxiliary panel.
///
/// Construction only allocates state. `register` is the only method that talks
/// to Carbon, and it neither reads the pasteboard nor asks for Accessibility.
/// A failed registration remains visible through `lastFailure`.
@MainActor
public final class NativeHistoryPanelHotKey: ObservableObject {
    public typealias TriggerHandler = @MainActor () -> Void

    public static let shared = NativeHistoryPanelHotKey(signature: 0x44464850)
    public static let shelf = NativeHistoryPanelHotKey(signature: 0x44465348)

    @Published public private(set) var isRegistered = false
    @Published public private(set) var activeBinding: WorkflowHotKey?
    @Published public private(set) var lastFailure: NativeHistoryPanelHotKeyFailure?

    private var hotKeyRef: EventHotKeyRef?
    private var handlerRef: EventHandlerRef?
    private var trigger: TriggerHandler?
    private var pressedAt: ContinuousClock.Instant?
    private var suspended = false
    private var suspendedBinding: WorkflowHotKey?
    private var suspendedTrigger: TriggerHandler?
    private static let maximumHold: Duration = .seconds(5)
    fileprivate nonisolated let signature: OSType

    private init(signature: OSType) { self.signature = signature }

    /// Temporarily releases the Carbon hot key while a shortcut recorder is active,
    /// so pressing the current shortcut records it instead of opening the panel.
    public func setSuspended(_ value: Bool) {
        guard suspended != value else { return }
        suspended = value
        if value {
            if isRegistered, let activeBinding, let trigger {
                unregister(clearingFailure: false)
                suspendedBinding = activeBinding
                suspendedTrigger = trigger
                self.activeBinding = activeBinding
            }
        } else {
            let binding = suspendedBinding
            let handler = suspendedTrigger
            suspendedBinding = nil
            suspendedTrigger = nil
            if let binding, let handler, !isRegistered {
                try? register(binding, onTrigger: handler)
            }
        }
    }

    public func register(
        _ binding: WorkflowHotKey,
        onTrigger: @escaping TriggerHandler
    ) throws {
        if suspended {
            try binding.validate()
            suspendedBinding = binding
            suspendedTrigger = onTrigger
            activeBinding = binding
            lastFailure = nil
            return
        }
        suspendedBinding = nil
        suspendedTrigger = nil
        do {
            try binding.validate()
        } catch {
            let failure = NativeHistoryPanelHotKeyFailure(
                binding: binding,
                error: .invalidBinding
            )
            lastFailure = failure
            throw failure.error
        }

        if isRegistered, activeBinding == binding {
            trigger = onTrigger
            lastFailure = nil
            return
        }

        unregister(clearingFailure: false)

        if handlerRef == nil {
            var handler: EventHandlerRef?
            let specs = [
                EventTypeSpec(
                    eventClass: OSType(kEventClassKeyboard),
                    eventKind: UInt32(kEventHotKeyPressed)
                ),
                EventTypeSpec(
                    eventClass: OSType(kEventClassKeyboard),
                    eventKind: UInt32(kEventHotKeyReleased)
                ),
            ]
            let status = specs.withUnsafeBufferPointer { buffer in
                InstallEventHandler(
                    GetApplicationEventTarget(),
                    nativeHistoryPanelHotKeyEventHandler,
                    buffer.count,
                    buffer.baseAddress,
                    Unmanaged.passUnretained(self).toOpaque(),
                    &handler
                )
            }
            guard status == noErr, let handler else {
                let failure = NativeHistoryPanelHotKeyFailure(
                    binding: binding,
                    error: .failed(status == noErr ? -1 : status)
                )
                lastFailure = failure
                throw failure.error
            }
            handlerRef = handler
        }

        var hotKeyRef: EventHotKeyRef?
        let hotKeyID = EventHotKeyID(
            signature: signature,
            id: 1
        )
        let status = RegisterEventHotKey(
            binding.keyCode,
            carbonModifiers(binding.modifiers),
            hotKeyID,
            GetApplicationEventTarget(),
            OptionBits(kEventHotKeyExclusive),
            &hotKeyRef
        )
        guard status == noErr, let hotKeyRef else {
            removeHandler()
            let failure = NativeHistoryPanelHotKeyFailure(
                binding: binding,
                error: status == eventHotKeyExistsErr
                    ? .conflict
                    : .failed(status)
            )
            lastFailure = failure
            throw failure.error
        }

        self.hotKeyRef = hotKeyRef
        activeBinding = binding
        isRegistered = true
        pressedAt = nil
        trigger = onTrigger
        lastFailure = nil
    }

    public func unregister(clearingFailure: Bool = true) {
        if let hotKey = hotKeyRef {
            UnregisterEventHotKey(hotKey)
            hotKeyRef = nil
        }
        removeHandler()
        isRegistered = false
        activeBinding = nil
        trigger = nil
        pressedAt = nil
        suspendedBinding = nil
        suspendedTrigger = nil
        if clearingFailure { lastFailure = nil }
    }

    fileprivate func handle(kind: UInt32) -> OSStatus {
        guard isRegistered else { return OSStatus(eventNotHandledErr) }
        switch kind {
        case UInt32(kEventHotKeyPressed):
            let now = ContinuousClock().now
            if let pressedAt,
               now - pressedAt < Self.maximumHold {
                return noErr
            }
            pressedAt = now
            trigger?()
            return noErr
        case UInt32(kEventHotKeyReleased):
            pressedAt = nil
            return noErr
        default:
            return OSStatus(eventNotHandledErr)
        }
    }

    private func removeHandler() {
        if let handler = handlerRef {
            RemoveEventHandler(handler)
            handlerRef = nil
        }
    }

    private func carbonModifiers(_ modifiers: WorkflowHotKeyModifiers) -> UInt32 {
        var value: UInt32 = 0
        if modifiers.contains(.command) { value |= UInt32(cmdKey) }
        if modifiers.contains(.shift) { value |= UInt32(shiftKey) }
        if modifiers.contains(.option) { value |= UInt32(optionKey) }
        if modifiers.contains(.control) { value |= UInt32(controlKey) }
        return value
    }

}

private func nativeHistoryPanelHotKeyEventHandler(
    _ callRef: EventHandlerCallRef?,
    _ event: EventRef?,
    _ userData: UnsafeMutableRawPointer?
) -> OSStatus {
    _ = callRef
    guard let userData else { return OSStatus(eventNotHandledErr) }
    let hotKey = Unmanaged<NativeHistoryPanelHotKey>
        .fromOpaque(userData)
        .takeUnretainedValue()
    guard let event else { return OSStatus(eventNotHandledErr) }
    var hotKeyID = EventHotKeyID()
    let status = GetEventParameter(
        event,
        EventParamName(kEventParamDirectObject),
        EventParamType(typeEventHotKeyID),
        nil,
        MemoryLayout<EventHotKeyID>.size,
        nil,
        &hotKeyID
    )
    guard status == noErr,
          hotKeyID.signature == hotKey.signature else {
        return OSStatus(eventNotHandledErr)
    }
    let kind = GetEventKind(event)
    if Thread.isMainThread {
        return MainActor.assumeIsolated {
            hotKey.handle(kind: kind)
        }
    }
    DispatchQueue.main.async {
        MainActor.assumeIsolated {
            _ = hotKey.handle(kind: kind)
        }
    }
    return noErr
}
