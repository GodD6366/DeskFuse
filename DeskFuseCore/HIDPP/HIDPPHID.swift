import Foundation
import IOKit
import IOKit.hid

public enum HIDPPIOError: Error, Sendable, Equatable {
    case alreadyRunning
    case managerOpenFailed(IOReturn)
    case deviceOpenFailed(IOReturn)
    case writeFailed(IOReturn)
    case closed
}

/// IOHIDDeviceSetReport can block in the driver. All writes and the final close
/// share this queue so a slow device cannot block MainActor or race handle close.
private final class HIDPPEndpointWriter: @unchecked Sendable {
    private let device: IOHIDDevice
    private let queue = DispatchQueue(label: "cc.godd.deskfuse.v2.hidpp-writer")
    private var closed = false // queue confined
    init(device: IOHIDDevice) { self.device = device }
    func send(_ report: HIDPPReport) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            queue.async { [self] in
                guard !closed else { continuation.resume(throwing: HIDPPIOError.closed); return }
                let bytes = report.encoded()
                let result = bytes.withUnsafeBufferPointer {
                    IOHIDDeviceSetReport(device, kIOHIDReportTypeOutput, CFIndex(report.reportID.rawValue), $0.baseAddress!, bytes.count)
                }
                if result == kIOReturnSuccess { continuation.resume() }
                else { continuation.resume(throwing: HIDPPIOError.writeFailed(result)) }
            }
        }
    }
    func close() {
        queue.async { [self] in
            guard !closed else { return }; closed = true
            _ = IOHIDDeviceClose(device, 0)
        }
    }
}

public struct HIDPPHIDEndpointIdentity: Sendable, Equatable {
    public let registryID: UInt64?
    public let vendorID: UInt16
    public let productID: UInt16
    public let product: String
    public let manufacturer: String
    public let transport: String
    public let serialNumber: String?
    public let locationID: UInt32
    public let primaryUsagePage: UInt32
    public let primaryUsage: UInt32
    public let maximumInputReportSize: Int
    public let maximumOutputReportSize: Int
    public let reportLayout: HIDPPReportLayout
}

/// One non-exclusive IOHIDDevice HID++ endpoint.
///
/// The endpoint is created only after the report descriptor proves that report
/// 0x11 exists in both directions. Opening uses options zero; this code never
/// requests `kIOHIDOptionsTypeSeizeDevice` and therefore does not take a normal
/// mouse interface away from the system.
@MainActor
public final class HIDPPHIDEndpoint {
    public let identity: HIDPPHIDEndpointIdentity
    public var onReport: (@MainActor (HIDPPReport) -> Void)?
    public var onFailure: (@MainActor (String) -> Void)?

    private static let openOptions = IOOptionBits(0)
    private let device: IOHIDDevice
    private let writer: HIDPPEndpointWriter
    private let buffer: UnsafeMutablePointer<UInt8>
    private let bufferSize: Int
    private var closed = false
    private var transactionChannel: HIDPPTransactionChannel?
    private var reportContinuation: AsyncStream<HIDPPReport>.Continuation?
    private var reportWorker: Task<Void, Never>?

    public private(set) var malformedReportCount = 0
    public private(set) var inputFailureCount = 0

    init(device: IOHIDDevice, identity: HIDPPHIDEndpointIdentity) throws {
        let openResult = IOHIDDeviceOpen(device, Self.openOptions)
        guard openResult == kIOReturnSuccess else {
            throw HIDPPIOError.deviceOpenFailed(openResult)
        }

        self.device = device
        writer = HIDPPEndpointWriter(device: device)
        self.identity = identity
        let maxInput = max(HIDPPReportID.long.byteCount, min(4_096, identity.maximumInputReportSize))
        self.bufferSize = max(64, maxInput)
        self.buffer = .allocate(capacity: bufferSize)

        IOHIDDeviceRegisterInputReportCallback(
            device,
            buffer,
            bufferSize,
            { context, result, _, _, reportID, bytes, length in
                guard let context else { return }
                let endpoint = Unmanaged<HIDPPHIDEndpoint>
                    .fromOpaque(context)
                    .takeUnretainedValue()
                MainActor.assumeIsolated {
                    endpoint.receive(
                        result: result,
                        reportID: reportID,
                        bytes: bytes,
                        length: length
                    )
                }
            },
            Unmanaged.passUnretained(self).toOpaque()
        )
        IOHIDDeviceScheduleWithRunLoop(
            device,
            CFRunLoopGetMain(),
            CFRunLoopMode.commonModes.rawValue
        )
    }

    public var isClosed: Bool {
        closed
    }

    public func send(_ report: HIDPPReport) async throws {
        guard !closed else { throw HIDPPIOError.closed }
        try await writer.send(report)
    }

    public func makeReportSender() -> HIDPPReportSender {
        HIDPPReportSender { [weak self] report in
            guard let self else { throw HIDPPIOError.closed }
            try await self.send(report)
        }
    }

    /// Creates one transaction channel per endpoint and wires incoming reports
    /// into it. Repeated calls return the same channel so callers cannot bypass
    /// the single-transaction invariant with a second channel. The first
    /// configuration wins.
    public func makeTransactionChannel(
        configuration: HIDPPTransactionChannel.Configuration = .init()
    ) -> HIDPPTransactionChannel {
        if let transactionChannel {
            return transactionChannel
        }

        var effectiveConfiguration = configuration
        effectiveConfiguration.supportsShortReports =
            effectiveConfiguration.supportsShortReports
            && identity.reportLayout.supportsShortReports
        if effectiveConfiguration.preferredReportID == nil,
           !identity.reportLayout.supportsShortReports
        {
            effectiveConfiguration.preferredReportID = .long
        }
        let channel = HIDPPTransactionChannel(
            sender: makeReportSender(),
            configuration: effectiveConfiguration
        )
        transactionChannel = channel
        let (stream, continuation) = AsyncStream<HIDPPReport>.makeStream(bufferingPolicy: .bufferingOldest(64))
        reportContinuation = continuation
        reportWorker = Task {
            for await report in stream {
                guard !Task.isCancelled else { break }
                await channel.receive(report)
            }
            await channel.close()
        }
        return channel
    }

    public func makeDeviceSession(
        deviceIndex: HIDPPDeviceIndex,
        configuration: HIDPPTransactionChannel.Configuration = .init()
    ) -> HIDPPDeviceSession {
        HIDPPDeviceSession(
            deviceIndex: deviceIndex,
            channel: makeTransactionChannel(configuration: configuration)
        )
    }

    public func close() {
        guard !closed else { return }
        closed = true
        reportContinuation?.finish(); reportContinuation = nil
        reportWorker?.cancel(); reportWorker = nil
        if let transactionChannel {
            Task { await transactionChannel.close() }
            self.transactionChannel = nil
        }
        IOHIDDeviceUnscheduleFromRunLoop(
            device,
            CFRunLoopGetMain(),
            CFRunLoopMode.commonModes.rawValue
        )
        IOHIDDeviceRegisterInputReportCallback(device, buffer, bufferSize, nil, nil)
        buffer.deallocate()
        writer.close()
    }

    private func receive(
        result: IOReturn,
        reportID: UInt32,
        bytes: UnsafePointer<UInt8>,
        length: CFIndex
    ) {
        guard !closed else { return }
        guard result == kIOReturnSuccess else {
            inputFailureCount += 1
            if inputFailureCount == 1 || inputFailureCount.isMultiple(of: 60) {
                onFailure?("HID++ input report failed (\(result))")
            }
            return
        }
        guard length > 0, length <= bufferSize, reportID <= 255,
              let id = HIDPPReportID(rawValue: UInt8(truncatingIfNeeded: reportID))
        else { return }

        let reportBytes = Array(
            UnsafeBufferPointer(start: bytes, count: Int(length))
        )
        do {
            let report = try HIDPPReport(
                body: reportBytes[...],
                reportID: id
            )
            if let reportContinuation, case .dropped = reportContinuation.yield(report) {
                close()
                onFailure?("HID++ input queue overflow; endpoint closed")
                return
            }
            onReport?(report)
        } catch {
            malformedReportCount += 1
        }
    }
}

/// Explicit-lifetime IOHIDManager discovery. Creating this object does not open
/// IOHIDManager or touch any device; `start()` is the only entry point.
@MainActor
public final class HIDPPHIDDiscovery {
    public static let maximumEndpoints = 32

    public private(set) var isRunning = false
    public private(set) var endpoints: [HIDPPHIDEndpoint] = []
    public private(set) var ignoredEndpointCount = 0
    public private(set) var openFailureCount = 0

    public var onEndpoint: (@MainActor (HIDPPHIDEndpoint) -> Void)?
    public var onEndpointRemoved: (@MainActor (HIDPPHIDEndpoint) -> Void)?
    public var onFailure: (@MainActor (String) -> Void)?

    private var manager: IOHIDManager?
    private var endpointsByDevice: [ObjectIdentifier: HIDPPHIDEndpoint] = [:]

    public init() {}

    public func start() throws {
        guard !isRunning else { throw HIDPPIOError.alreadyRunning }
        guard manager == nil else { throw HIDPPIOError.alreadyRunning }

        let manager = IOHIDManagerCreate(
            kCFAllocatorDefault,
            IOOptionBits(kIOHIDOptionsTypeNone)
        )
        self.manager = manager
        IOHIDManagerSetDeviceMatching(
            manager,
            [kIOHIDVendorIDKey: NSNumber(value: 0x046d)] as CFDictionary
        )
        IOHIDManagerRegisterDeviceMatchingCallback(
            manager,
            { context, _, _, device in
                guard let context else { return }
                let discovery = Unmanaged<HIDPPHIDDiscovery>
                    .fromOpaque(context)
                    .takeUnretainedValue()
                MainActor.assumeIsolated {
                    discovery.deviceAdded(device)
                }
            },
            Unmanaged.passUnretained(self).toOpaque()
        )
        IOHIDManagerRegisterDeviceRemovalCallback(
            manager,
            { context, _, _, device in
                guard let context else { return }
                let discovery = Unmanaged<HIDPPHIDDiscovery>
                    .fromOpaque(context)
                    .takeUnretainedValue()
                MainActor.assumeIsolated {
                    discovery.deviceRemoved(device)
                }
            },
            Unmanaged.passUnretained(self).toOpaque()
        )
        IOHIDManagerScheduleWithRunLoop(
            manager,
            CFRunLoopGetMain(),
            CFRunLoopMode.commonModes.rawValue
        )

        let result = IOHIDManagerOpen(manager, IOOptionBits(kIOHIDOptionsTypeNone))
        guard result == kIOReturnSuccess else {
            stop()
            throw HIDPPIOError.managerOpenFailed(result)
        }
        isRunning = true
    }

    public func stop() {
        if let manager {
            IOHIDManagerUnscheduleFromRunLoop(
                manager,
                CFRunLoopGetMain(),
                CFRunLoopMode.commonModes.rawValue
            )
            IOHIDManagerRegisterDeviceMatchingCallback(manager, nil, nil)
            IOHIDManagerRegisterDeviceRemovalCallback(manager, nil, nil)
        }
        isRunning = false

        let removed = endpoints
        endpoints.removeAll(keepingCapacity: false)
        endpointsByDevice.removeAll(keepingCapacity: false)
        for endpoint in removed {
            endpoint.close()
            onEndpointRemoved?(endpoint)
        }

        if let manager {
            IOHIDManagerClose(manager, IOOptionBits(kIOHIDOptionsTypeNone))
        }
        manager = nil
    }

    private func deviceAdded(_ device: IOHIDDevice) {
        let key = ObjectIdentifier(device)
        guard endpointsByDevice[key] == nil else { return }

        guard let descriptor = IOHIDDeviceGetProperty(
            device,
            kIOHIDReportDescriptorKey as CFString
        ) as? Data, descriptor.count <= HIDPPReportLayout.maximumDescriptorBytes else {
            ignoredEndpointCount += 1
            return
        }

        let layout: HIDPPReportLayout
        do {
            layout = try HIDPPReportLayout.parse(Array(descriptor))
        } catch {
            ignoredEndpointCount += 1
            return
        }
        guard layout.isHIDPPEndpoint else {
            ignoredEndpointCount += 1
            return
        }
        guard endpoints.count < Self.maximumEndpoints else {
            ignoredEndpointCount += 1
            return
        }

        let identity = Self.identity(for: device, layout: layout)
        let endpoint: HIDPPHIDEndpoint
        do {
            endpoint = try HIDPPHIDEndpoint(device: device, identity: identity)
        } catch {
            openFailureCount += 1
            onFailure?("HID++ endpoint open failed: \(error)")
            return
        }

        endpointsByDevice[key] = endpoint
        endpoints.append(endpoint)
        onEndpoint?(endpoint)
    }

    private func deviceRemoved(_ device: IOHIDDevice) {
        guard let endpoint = endpointsByDevice.removeValue(forKey: ObjectIdentifier(device)) else {
            return
        }
        endpoints.removeAll { $0 === endpoint }
        endpoint.close()
        onEndpointRemoved?(endpoint)
    }

    private static func identity(
        for device: IOHIDDevice,
        layout: HIDPPReportLayout
    ) -> HIDPPHIDEndpointIdentity {
        func number(_ key: String) -> Int {
            (IOHIDDeviceGetProperty(device, key as CFString) as? NSNumber)?.intValue ?? 0
        }
        func string(_ key: String) -> String {
            IOHIDDeviceGetProperty(device, key as CFString) as? String ?? ""
        }

        let service = IOHIDDeviceGetService(device)
        var registryID: UInt64 = 0
        if service == 0 || IORegistryEntryGetRegistryEntryID(service, &registryID) != KERN_SUCCESS {
            registryID = 0
        }

        return HIDPPHIDEndpointIdentity(
            registryID: registryID == 0 ? nil : registryID,
            vendorID: UInt16(clamping: number(kIOHIDVendorIDKey)),
            productID: UInt16(clamping: number(kIOHIDProductIDKey)),
            product: string(kIOHIDProductKey),
            manufacturer: string(kIOHIDManufacturerKey),
            transport: string(kIOHIDTransportKey),
            serialNumber: {
                let value = string(kIOHIDSerialNumberKey)
                return value.isEmpty ? nil : value
            }(),
            locationID: UInt32(clamping: number(kIOHIDLocationIDKey)),
            primaryUsagePage: UInt32(clamping: number(kIOHIDPrimaryUsagePageKey)),
            primaryUsage: UInt32(clamping: number(kIOHIDPrimaryUsageKey)),
            maximumInputReportSize: max(0, number(kIOHIDMaxInputReportSizeKey)),
            maximumOutputReportSize: max(0, number(kIOHIDMaxOutputReportSizeKey)),
            reportLayout: layout
        )
    }
}
