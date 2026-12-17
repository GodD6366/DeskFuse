import Foundation
import IOKit
@preconcurrency import IOBluetooth

/// One RFCOMM byte stream. The microphone session separately authenticates
/// the DeskFuse peer before accepting requests or supplying any audio.
@MainActor
public final class NativeBluetoothChannel: NSObject, @preconcurrency IOBluetoothRFCOMMChannelDelegate {
    private let serviceID: Data
    private let requestedChannel: Int
    private lazy var serviceUUID: IOBluetoothSDPUUID? = serviceID.withUnsafeBytes {
        IOBluetoothSDPUUID(bytes: $0.baseAddress, length: $0.count)
    }
    private static var pairedComputers: [IOBluetoothDevice] {
        // Avoid waking paired headsets, mice and keyboards.
        (IOBluetoothDevice.pairedDevices() as? [IOBluetoothDevice] ?? []).filter {
            [0, 1, 31].contains(Int($0.deviceClassMajor)) && $0.isPaired()
        }
    }
    public static var hasPairedComputer: Bool { !pairedComputers.isEmpty }
    private static var nextCandidate = 0
    private var record: IOBluetoothSDPServiceRecord?
    private var registration: IOBluetoothUserNotification?
    private var candidate: IOBluetoothDevice?
    private var channel: IOBluetoothRFCOMMChannel?
    private var deadline: Task<Void, Never>?
    private var onOpen: (@MainActor () -> Void)?
    private var onData: (@MainActor (Data) -> Void)?
    private var onClose: (@MainActor () -> Void)?

    // The first buffer stays alive until its last MTU-sized write completes.
    private var outgoing: [NSData] = []
    private var offset = 0

    public init(probe: Bool) {
        // Separate SDP records keep probes out of active microphone sessions.
        let service = probe ? "7a6c85e3-6011-4a74-bde1-d6665ef78f94" : "7a6c85e3-6011-4a74-bde1-d6665ef78f93"
        requestedChannel = probe ? 4 : 3
        serviceID = withUnsafeBytes(of: UUID(uuidString: service)!.uuid) { Data($0) }
        super.init()
    }

    public func start(provider: Bool, onOpen: @escaping @MainActor () -> Void,
                      onData: @escaping @MainActor (Data) -> Void,
                      onClose: @escaping @MainActor () -> Void) {
        self.onOpen = onOpen
        self.onData = onData
        self.onClose = onClose
        if provider { listen() } else { discover() }
    }

    private func listen() {
        // SDP ProtocolDescriptorList: L2CAP followed by RFCOMM and a UInt8
        // channel. The local SDP server can reassign the requested number.
        let requested: [String: Int] = ["DataElementType": 1, "DataElementSize": 1, "DataElementValue": requestedChannel]
        let protocols: [[Any]] = [[Data([0x01, 0x00])], [Data([0x00, 0x03]), requested]]
        record = IOBluetoothSDPServiceRecord.publishedServiceRecord(with: [
            "0001 - ServiceClassIDList": [serviceID],
            "0004 - ProtocolDescriptorList": protocols,
            "0005 - BrowseGroupList": [Data([0x10, 0x02])],
            "0100 - ServiceName": "DeskFuse Microphone"
        ])
        var id: BluetoothRFCOMMChannelID = 0
        guard record?.getRFCOMMChannelID(&id) == kIOReturnSuccess, id != 0 else { return finish() }
        registration = IOBluetoothRFCOMMChannel.register(
            forChannelOpenNotifications: self, selector: #selector(accepted(_:channel:)),
            withChannelID: id, direction: kIOBluetoothUserNotificationChannelDirectionIncoming)
        if registration == nil { finish() }
    }

    @objc private func accepted(_ notification: IOBluetoothUserNotification, channel incoming: IOBluetoothRFCOMMChannel) {
        guard registration === notification, channel == nil, incoming.getDevice()?.isPaired() == true else {
            _ = incoming.close()
            return
        }
        channel = incoming
        guard incoming.setDelegate(self) == kIOReturnSuccess else { return finish() }
        opened()
    }

    private func discover() {
        let computers = Self.pairedComputers
        guard !computers.isEmpty, let uuid = serviceUUID else { return finish() }
        let device = computers[Self.nextCandidate % computers.count]
        Self.nextCandidate = (Self.nextCandidate + 1) % computers.count
        candidate = device
        deadline = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(10)) } catch { return }
            self?.finish()
        }
        if device.performSDPQuery(self, uuids: [uuid]) != kIOReturnSuccess { finish() }
    }

    @objc private func sdpQueryComplete(_ device: IOBluetoothDevice, status: IOReturn) {
        guard device === candidate else { return }
        candidate = nil
        var id: BluetoothRFCOMMChannelID = 0
        guard status == kIOReturnSuccess, device.isPaired(),
              let service = device.getServiceRecord(for: serviceUUID),
              service.getRFCOMMChannelID(&id) == kIOReturnSuccess, id != 0 else { return finish() }
        var link: IOBluetoothRFCOMMChannel?
        let result = device.openRFCOMMChannelAsync(&link, withChannelID: id, delegate: self)
        channel = link
        guard result == kIOReturnSuccess, let link else { return finish() }
        if link.isOpen() { opened() }
    }

    public func rfcommChannelOpenComplete(_ link: IOBluetoothRFCOMMChannel!, status: IOReturn) {
        guard link === channel else { return }
        guard status == kIOReturnSuccess, link.getDevice()?.isPaired() == true else { return finish() }
        opened()
    }

    private func opened() {
        deadline?.cancel()
        deadline = nil
        let callback = onOpen
        onOpen = nil
        callback?()
    }

    public func rfcommChannelData(_ link: IOBluetoothRFCOMMChannel!, data: UnsafeMutableRawPointer!, length: Int) {
        guard link === channel, length > 0, let data else { return }
        onData?(Data(bytes: data, count: length))
    }

    /// Keep space for control frames. Discarding a packet after encryption
    /// would desynchronize the implicit AES-GCM counters on both ends.
    public var canQueueAudio: Bool { outgoing.count < 3 }

    /// Never drop fragments from the middle of an encrypted stream. A false
    /// result signals the session owner to discard and reconnect this stream.
    public func send(_ data: Data) -> Bool {
        guard let channel, channel.isOpen(), !data.isEmpty, data.count <= 8192, outgoing.count < 5 else { return false }
        outgoing.append(data as NSData)
        return outgoing.count > 1 || writeNext(channel)
    }

    private func writeNext(_ link: IOBluetoothRFCOMMChannel) -> Bool {
        guard let head = outgoing.first else { return true }
        let size = min(Int(link.getMTU()), head.length - offset)
        guard size > 0 else { return false }
        let pointer = UnsafeMutableRawPointer(mutating: head.bytes.advanced(by: offset))
        offset += size
        return link.writeAsync(pointer, length: UInt16(size), refcon: nil) == kIOReturnSuccess
    }

    public func rfcommChannelWriteComplete(_ link: IOBluetoothRFCOMMChannel!, refcon: UnsafeMutableRawPointer!,
                                           status: IOReturn) {
        guard link === channel, let head = outgoing.first else { return }
        guard status == kIOReturnSuccess else { return finish() }
        if offset == head.length {
            outgoing.removeFirst()
            offset = 0
        }
        if !writeNext(link) { finish() }
    }

    public func rfcommChannelClosed(_ link: IOBluetoothRFCOMMChannel!) {
        if link === channel { finish() }
    }

    private func finish() {
        let callback = onClose
        stop()
        callback?()
    }

    public func stop() {
        onOpen = nil
        onData = nil
        onClose = nil
        deadline?.cancel()
        deadline = nil
        candidate = nil
        registration?.unregister()
        registration = nil
        _ = record?.remove()
        record = nil
        let previous = channel
        channel = nil
        _ = previous?.setDelegate(nil)
        _ = previous?.close()
        outgoing.removeAll()
        offset = 0
    }
}
