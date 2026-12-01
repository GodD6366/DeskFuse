import CAudioRing
import CoreAudio
import Foundation

public struct NativeVirtualMicrophoneReaderProcess: Equatable, Sendable {
    public let pid: pid_t
    public let bundleID: String

    public init(pid: pid_t, bundleID: String) {
        self.pid = pid
        self.bundleID = bundleID
    }
}

/// Reports whether any app is reading the DeskFuse virtual microphone, i.e.
/// between the HAL's first StartIO and last StopIO. This is the only trigger
/// for receiving remote audio; it never opens the device itself.
@MainActor
public final class NativeVirtualMicrophoneUsageObserver {
    public private(set) var inUse = false
    private let onChange: @MainActor (Bool) -> Void
    private var device = AudioObjectID(kAudioObjectUnknown)
    private var deviceListener: AudioObjectPropertyListenerBlock?
    private var deviceRunningHereListener: AudioObjectPropertyListenerBlock?
    private var devicesListener: AudioObjectPropertyListenerBlock?
    private var refreshTask: Task<Void, Never>?
    private var runningAddress = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyDeviceIsRunningSomewhere,
        mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    private var runningHereAddress = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyDeviceIsRunning,
        mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    private var devicesAddress = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices,
        mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)

    public init(onChange: @escaping @MainActor (Bool) -> Void) { self.onChange = onChange }

    public func start() {
        guard devicesListener == nil, refreshTask == nil else { return }
        // Driver install/reload changes the device object ID.
        let listener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            MainActor.assumeIsolated { self?.bind() }
        }
        if AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &devicesAddress, .main, listener) == noErr {
            devicesListener = listener
        }
        bind()
        // Lightweight read-only fallback poll so sleep/wake or coreaudiod
        // reloads never leave `inUse` stale if a property notification is lost.
        refreshTask = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
                self?.bind()
            }
        }
    }

    public func stop() {
        refreshTask?.cancel()
        refreshTask = nil
        unbindDevice()
        if let devicesListener {
            AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &devicesAddress, .main, devicesListener)
        }
        devicesListener = nil
        update(false)
    }

    private func bind() {
        let found = Self.deviceID()
        if found != device {
            unbindDevice()
            device = found
            if found != AudioObjectID(kAudioObjectUnknown) {
                let listener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
                    MainActor.assumeIsolated { self?.refresh() }
                }
                if AudioObjectAddPropertyListenerBlock(found, &runningAddress, .main, listener) == noErr {
                    deviceListener = listener
                }
                let localListener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
                    MainActor.assumeIsolated { self?.refresh() }
                }
                if AudioObjectAddPropertyListenerBlock(found, &runningHereAddress, .main, localListener) == noErr {
                    deviceRunningHereListener = localListener
                }
            }
        }
        refresh()
    }

    private func unbindDevice() {
        if let deviceListener, device != AudioObjectID(kAudioObjectUnknown) {
            AudioObjectRemovePropertyListenerBlock(device, &runningAddress, .main, deviceListener)
        }
        if let deviceRunningHereListener, device != AudioObjectID(kAudioObjectUnknown) {
            AudioObjectRemovePropertyListenerBlock(device, &runningHereAddress, .main, deviceRunningHereListener)
        }
        deviceListener = nil
        deviceRunningHereListener = nil
        device = AudioObjectID(kAudioObjectUnknown)
    }

    private func refresh() {
        guard device != AudioObjectID(kAudioObjectUnknown) else {
            update(false)
            return
        }
        var running: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        if AudioObjectGetPropertyData(device, &runningAddress, 0, nil, &size, &running) == noErr, running != 0 {
            update(true)
            return
        }
        running = 0
        size = UInt32(MemoryLayout<UInt32>.size)
        if AudioObjectGetPropertyData(device, &runningHereAddress, 0, nil, &size, &running) == noErr, running != 0 {
            update(true)
            return
        }
        update(!Self.activeReaderProcesses().isEmpty)
    }

    private func update(_ value: Bool) {
        guard value != inUse else { return }
        inUse = value
        onChange(value)
    }

    public nonisolated static func deviceID() -> AudioObjectID {
        deviceID(uid: String(cString: dfar_default_device_uid()))
    }

    private nonisolated static func deviceID(uid: String) -> AudioObjectID {
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyTranslateUIDToDevice,
            mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var cfUID = uid as CFString
        var device = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let status = withUnsafePointer(to: &cfUID) { qualifier in
            AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address,
                UInt32(MemoryLayout<CFString>.size), qualifier, &size, &device)
        }
        return status == noErr ? device : AudioObjectID(kAudioObjectUnknown)
    }

    public nonisolated static func usesLegacyDefaultInput() -> Bool {
        isDefaultInput(deviceID(uid: "com.deskfuse.microphone.input"))
    }

    public nonisolated static func isDefaultInput(_ device: AudioObjectID) -> Bool {
        guard device != kAudioObjectUnknown else { return false }
        var address = defaultInputAddress
        var current = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        return AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &current) == noErr
            && current == device
    }

    public nonisolated static func setAsDefaultInput() -> Bool {
        var device = deviceID()
        guard device != kAudioObjectUnknown else { return false }
        var address = defaultInputAddress
        return AudioObjectSetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil,
            UInt32(MemoryLayout<AudioObjectID>.size), &device) == noErr
    }

    /// Read-only CoreAudio attribution for UI display. Never opens an input stream
    /// and never participates in start/stop gating.
    public nonisolated static func activeReaderProcesses() -> [NativeVirtualMicrophoneReaderProcess] {
        let targetDevice = deviceID()
        guard targetDevice != kAudioObjectUnknown else { return [] }
        return propertyUInt32Array(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyProcessObjectList)
            .compactMap { process in
                guard propertyUInt32Array(process, kAudioProcessPropertyIsRunningInput).first == 1,
                      propertyUInt32Array(process, kAudioProcessPropertyDevices,
                                          scope: kAudioObjectPropertyScopeInput).contains(targetDevice),
                      let rawPID = propertyUInt32Array(process, kAudioProcessPropertyPID).first
                else { return nil }
                let bundleID = propertyString(process, kAudioProcessPropertyBundleID) ?? ""
                return NativeVirtualMicrophoneReaderProcess(pid: pid_t(rawPID), bundleID: bundleID)
            }
            .sorted { $0.pid < $1.pid }
    }

    private nonisolated static func propertyString(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
        var address = AudioObjectPropertyAddress(mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let status = withUnsafeMutablePointer(to: &value) {
            AudioObjectGetPropertyData(object, &address, 0, nil, &size, $0)
        }
        guard status == noErr, let value else { return nil }
        return value.takeRetainedValue() as String
    }

    private nonisolated static func propertyUInt32Array(
        _ object: AudioObjectID,
        _ selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal
    ) -> [UInt32] {
        var address = AudioObjectPropertyAddress(mSelector: selector,
            mScope: scope, mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(object, &address, 0, nil, &size) == noErr, size > 0 else { return [] }
        let count = Int(size) / MemoryLayout<UInt32>.size
        guard count > 0 else { return [] }
        var values = [UInt32](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(object, &address, 0, nil, &size, &values) == noErr else { return [] }
        return Array(values.prefix(Int(size) / MemoryLayout<UInt32>.size))
    }

    private nonisolated static var defaultInputAddress: AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    }
}
