import AppKit
import CoreAudio
import Foundation

/// Explicitly started environment observer. Every invalidation stops audio;
/// wake, unlock and device reconnection never restart capture automatically.
@MainActor
public final class NativeAudioEnvironmentObserver {
    public enum Reason: Sendable {
        case sleeping, sessionInactive, screenLocked, devicesChanged, permissionChanged
    }
    private let invalidate: @MainActor (Reason) -> Void
    private var workspaceTokens: [NSObjectProtocol] = []
    private var lockToken: NSObjectProtocol?
    private var listeners: [(AudioObjectPropertyAddress, AudioObjectPropertyListenerBlock)] = []
    private var permissionTask: Task<Void, Never>?
    private var generation: UInt64 = 0
    private var started = false

    public init(invalidate: @escaping @MainActor (Reason) -> Void) {
        self.invalidate = invalidate
    }

    public func start() throws {
        guard !started else { return }
        started = true; generation &+= 1
        let current = generation
        let center = NSWorkspace.shared.notificationCenter
        for (name, reason) in [(NSWorkspace.willSleepNotification, Reason.sleeping),
                               (NSWorkspace.sessionDidResignActiveNotification, .sessionInactive)] {
            workspaceTokens.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self, self.started, self.generation == current else { return }
                    self.invalidate(reason)
                }
            })
        }
        lockToken = DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("com.apple.screenIsLocked"), object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.started, self.generation == current else { return }
                self.invalidate(.screenLocked)
            }
        }
        do {
            for selector in [kAudioHardwarePropertyDevices, kAudioHardwarePropertyDefaultInputDevice] {
                var address = AudioObjectPropertyAddress(mSelector: selector,
                    mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
                let callback: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
                    Task { @MainActor [weak self] in
                        guard let self, self.started, self.generation == current else { return }
                        self.invalidate(.devicesChanged)
                    }
                }
                let status = AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject),
                                                                 &address, .main, callback)
                guard status == noErr else {
                    throw NativeAudioCaptureError.coreAudio(operation: "AudioObjectAddPropertyListenerBlock", status: status)
                }
                listeners.append((address, callback))
            }
        } catch { stop(); throw error }
        let permission = NativeAudioCapture.microphonePermission
        permissionTask = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                guard let self, self.started, self.generation == current else { return }
                if NativeAudioCapture.microphonePermission != permission {
                    self.invalidate(.permissionChanged)
                    return
                }
            }
        }
    }

    public func stop() {
        guard started else { return }
        started = false; generation &+= 1
        permissionTask?.cancel(); permissionTask = nil
        let center = NSWorkspace.shared.notificationCenter
        workspaceTokens.forEach { center.removeObserver($0) }; workspaceTokens.removeAll()
        if let lockToken { DistributedNotificationCenter.default().removeObserver(lockToken) }
        lockToken = nil
        for (var address, callback) in listeners {
            AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, .main, callback)
        }
        listeners.removeAll()
    }
}
