import Carbon.HIToolbox
import DeskFuseCore
import Foundation

public enum NativeWorkflowHotKeyRegistrationError: Error, Equatable, Sendable {
    case notStarted
    case duplicate
    case conflict
    case invalidKey
    case failed(OSStatus)
}

public struct NativeWorkflowHotKeyRegistrationFailure: Equatable, Sendable {
    public let bindingID: String
    public let ruleID: String
    public let hotKey: WorkflowHotKey
    public let error: NativeWorkflowHotKeyRegistrationError

    public init(
        bindingID: String,
        ruleID: String,
        hotKey: WorkflowHotKey,
        error: NativeWorkflowHotKeyRegistrationError
    ) {
        self.bindingID = bindingID
        self.ruleID = ruleID
        self.hotKey = hotKey
        self.error = error
    }
}

/// Carbon global hot keys. Construction only allocates state; no OS hot key is
/// registered until `start` or `add`. The center never installs a global event
/// tap and never swallows ordinary key events.
@MainActor
public final class NativeWorkflowHotKeyCenter {
    public typealias TriggerHandler = @MainActor (String) -> Void

    private struct Registration: @unchecked Sendable {
        let binding: WorkflowAutomationHotKeyBinding
        let osID: UInt32
        let ref: EventHotKeyRef
    }

    private final class HandlerRefBox: @unchecked Sendable {
        var ref: EventHandlerRef?
    }

    private static let maximumHold: Duration = .seconds(5)

    private let handlerRefBox = HandlerRefBox()
    private var registrations: [Registration] = []
    private var pressed: [UInt32: ContinuousClock.Instant] = [:]
    private var nextOSID: UInt32 = 1
    private var triggerHandler: TriggerHandler?

    public private(set) var isStarted = false

    fileprivate nonisolated let signature: OSType

    public init(signature: OSType = 0x4446574B) { self.signature = signature }

    /// Starts a fresh registration set. Calling this while already started
    /// stops the previous set first, so the live set has one owner.
    @discardableResult
    public func start(
        bindings: [WorkflowAutomationHotKeyBinding],
        onTrigger: @escaping TriggerHandler
    ) throws -> [NativeWorkflowHotKeyRegistrationFailure] {
        if isStarted { stop() }
        triggerHandler = onTrigger
        isStarted = true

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
                nativeWorkflowHotKeyEventHandler,
                buffer.count,
                buffer.baseAddress,
                Unmanaged.passUnretained(self).toOpaque(),
                &handlerRefBox.ref
            )
        }
        guard status == noErr, handlerRefBox.ref != nil else {
            if let ref = handlerRefBox.ref {
                RemoveEventHandler(ref)
            }
            handlerRefBox.ref = nil
            isStarted = false
            triggerHandler = nil
            throw NativeWorkflowHotKeyRegistrationError.failed(status == noErr ? -1 : status)
        }

        var failures: [NativeWorkflowHotKeyRegistrationFailure] = []
        for binding in bindings {
            do {
                try add(binding)
            } catch let error as NativeWorkflowHotKeyRegistrationError {
                failures.append(
                    NativeWorkflowHotKeyRegistrationFailure(
                        bindingID: binding.id,
                        ruleID: binding.ruleID,
                        hotKey: binding.hotKey,
                        error: error
                    )
                )
            }
        }
        return failures
    }

    public func add(_ binding: WorkflowAutomationHotKeyBinding) throws {
        guard isStarted else { throw NativeWorkflowHotKeyRegistrationError.notStarted }
        guard !registrations.contains(where: { $0.binding.id == binding.id }),
              !registrations.contains(where: {
                  $0.binding.hotKey.keyCode == binding.hotKey.keyCode
                      && $0.binding.hotKey.modifiers == binding.hotKey.modifiers
              }) else {
            throw NativeWorkflowHotKeyRegistrationError.duplicate
        }

        let osID = nextOSID
        nextOSID &+= 1
        if nextOSID == 0 { nextOSID = 1 }

        var ref: EventHotKeyRef?
        let hotKeyID = EventHotKeyID(signature: signature, id: osID)
        let status = RegisterEventHotKey(
            binding.hotKey.keyCode,
            carbonModifiers(binding.hotKey.modifiers),
            hotKeyID,
            GetApplicationEventTarget(),
            OptionBits(kEventHotKeyExclusive),
            &ref
        )
        guard status == noErr, let ref else {
            if status == eventHotKeyExistsErr {
                throw NativeWorkflowHotKeyRegistrationError.conflict
            }
            throw NativeWorkflowHotKeyRegistrationError.failed(status)
        }
        registrations.append(
            Registration(binding: binding, osID: osID, ref: ref)
        )
    }

    public func remove(bindingID: String) {
        guard let index = registrations.firstIndex(where: { $0.binding.id == bindingID }) else {
            return
        }
        let registration = registrations.remove(at: index)
        pressed.removeValue(forKey: registration.osID)
        UnregisterEventHotKey(registration.ref)
    }

    public func replace(
        bindings: [WorkflowAutomationHotKeyBinding]
    ) throws -> [NativeWorkflowHotKeyRegistrationFailure] {
        guard isStarted, let triggerHandler else { return [] }
        stop()
        return try start(bindings: bindings, onTrigger: triggerHandler)
    }

    public func stop() {
        guard isStarted || handlerRefBox.ref != nil || !registrations.isEmpty else { return }
        for registration in registrations {
            UnregisterEventHotKey(registration.ref)
        }
        registrations.removeAll()
        pressed.removeAll()
        if let handlerRef = handlerRefBox.ref {
            RemoveEventHandler(handlerRef)
            handlerRefBox.ref = nil
        }
        triggerHandler = nil
        isStarted = false
    }

    fileprivate func handle(osID: UInt32, kind: UInt32) -> OSStatus {
        guard let registration = registrations.first(where: { $0.osID == osID }) else {
            return OSStatus(eventNotHandledErr)
        }

        switch kind {
        case UInt32(kEventHotKeyPressed):
            let now = ContinuousClock().now
            if let pressedAt = pressed[registration.osID],
               now - pressedAt < Self.maximumHold {
                // Carbon may repeat a held hot key. One physical press must
                // produce one activation; a missing release still re-arms
                // after the bounded hold interval.
                return noErr
            }
            pressed[registration.osID] = now
            triggerHandler?(registration.binding.id)
            return noErr
        case UInt32(kEventHotKeyReleased):
            pressed.removeValue(forKey: registration.osID)
            return noErr
        default:
            return OSStatus(eventNotHandledErr)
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

    deinit {
        // Explicit `stop()` is the supported path. This is a best-effort safety
        // net if the owner is released first; Carbon unregisters everything
        // when the process exits regardless. Carbon is not thread-safe, so an
        // off-main deinit defers cleanup to the main queue.
        let registrations = self.registrations
        let handlerBox = self.handlerRefBox
        let cleanup: @Sendable () -> Void = {
            for registration in registrations {
                UnregisterEventHotKey(registration.ref)
            }
            if let handlerRef = handlerBox.ref {
                RemoveEventHandler(handlerRef)
                handlerBox.ref = nil
            }
        }
        if Thread.isMainThread {
            cleanup()
        } else {
            DispatchQueue.main.async(execute: cleanup)
        }
    }
}

private func nativeWorkflowHotKeyEventHandler(
    _ callRef: EventHandlerCallRef?,
    _ event: EventRef?,
    _ userData: UnsafeMutableRawPointer?
) -> OSStatus {
    _ = callRef
    guard let userData else { return OSStatus(eventNotHandledErr) }
    let center = Unmanaged<NativeWorkflowHotKeyCenter>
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
    guard status == noErr, hotKeyID.signature == center.signature else {
        return OSStatus(eventNotHandledErr)
    }
    let osID = hotKeyID.id
    let kind = GetEventKind(event)
    if Thread.isMainThread {
        return MainActor.assumeIsolated {
            center.handle(osID: osID, kind: kind)
        }
    }
    DispatchQueue.main.async {
        MainActor.assumeIsolated {
            _ = center.handle(osID: osID, kind: kind)
        }
    }
    return noErr
}
