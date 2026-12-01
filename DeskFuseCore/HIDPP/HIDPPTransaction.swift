import Foundation

/// A transport-independent send boundary. The macOS endpoint adapter supplies
/// the IOHIDDevice implementation; pure protocol users can supply a fake.
public struct HIDPPReportSender: Sendable {
    private let body: @Sendable (HIDPPReport) async throws -> Void

    public init(_ body: @escaping @Sendable (HIDPPReport) async throws -> Void) {
        self.body = body
    }

    public func send(_ report: HIDPPReport) async throws {
        try await body(report)
    }
}

public enum HIDPPTransactionError: Error, Sendable, Equatable {
    case closed
    case cancelled
    case queueFull(maximum: Int)
    case timeout(HIDPPHeader)
    case sendFailed(String)
    case deviceError(HIDPPDeviceError)
    case invalidTimeout, exhausted
}

/// Serializes HID++ feature calls on one physical endpoint.
///
/// One transaction is in flight at a time. Additional requests are queued in a
/// bounded FIFO; timeout starts when the request is handed to the sender. A
/// timeout or cancellation stops waiting, but cannot undo a report that has
/// already reached hardware.
public actor HIDPPTransactionChannel {
    public struct Configuration: Sendable {
        public var softwareID: HIDPPSoftwareID
        public var requestTimeout: Duration
        public var maximumQueuedRequests: Int
        public var preferredReportID: HIDPPReportID?
        public var supportsShortReports: Bool

        public init(
            softwareID: HIDPPSoftwareID = .deskFuse,
            requestTimeout: Duration = .milliseconds(600),
            maximumQueuedRequests: Int = 8,
            preferredReportID: HIDPPReportID? = nil,
            supportsShortReports: Bool = true
        ) {
            self.softwareID = softwareID
            self.requestTimeout = requestTimeout
            self.maximumQueuedRequests = maximumQueuedRequests
            self.preferredReportID = preferredReportID
            self.supportsShortReports = supportsShortReports
        }
    }

    private struct Pending {
        let id: UInt64
        let report: HIDPPReport
        let timeout: Duration
        let continuation: CheckedContinuation<HIDPPReport, any Error>
    }

    private struct Active {
        let id: UInt64
        let report: HIDPPReport
        let timeout: Duration
        let continuation: CheckedContinuation<HIDPPReport, any Error>
        var timeoutTask: Task<Void, Never>?
        var transmitted = false
    }

    private let sender: HIDPPReportSender
    private let configuration: Configuration
    private let maximumQueuedRequests: Int
    private var nextRequestID: UInt64 = 0
    private var active: Active?
    private var queued: [Pending] = []
    private var cancelledBeforeEnqueue: Set<UInt64> = []
    private var notificationHandler: (@Sendable (HIDPPReport) -> Void)?
    private var notificationObservers: [(id: UUID, handler: @Sendable (HIDPPReport) -> Void)] = []
    private var closed = false

    public private(set) var timeouts = 0
    public private(set) var cancellations = 0
    public private(set) var unmatchedReports = 0

    public init(
        sender: HIDPPReportSender,
        configuration: Configuration = Configuration()
    ) {
        self.sender = sender
        self.configuration = configuration
        self.maximumQueuedRequests = min(64, max(1, configuration.maximumQueuedRequests))
    }

    public var isClosed: Bool {
        closed
    }

    /// Queues a feature call and waits for the matching response or error.
    ///
    /// `reportID` defaults to the configuration preference, then short when the
    /// parameters fit, then long. Passing `.short` with more than three
    /// parameters throws `HIDPPProtocolError.parameterOverflow`.
    public func request(
        deviceIndex: HIDPPDeviceIndex,
        feature: HIDPPFeatureIndex,
        function: HIDPPFunction,
        parameters: [UInt8] = [],
        reportID: HIDPPReportID? = nil,
        timeout: Duration? = nil
    ) async throws -> HIDPPReport {
        guard !closed else { throw HIDPPTransactionError.closed }
        guard !Task.isCancelled else { throw HIDPPTransactionError.cancelled }
        guard !configuration.softwareID.isNotification else {
            throw HIDPPProtocolError.invalidSoftwareID(configuration.softwareID.rawValue)
        }

        let selectedReportID = reportID
            ?? configuration.preferredReportID
            ?? (parameters.count <= HIDPPReportID.short.parameterCapacity ? .short : .long)
        let header = HIDPPHeader(
            deviceIndex: deviceIndex,
            featureIndex: feature,
            function: function,
            softwareID: configuration.softwareID
        )
        let report = try HIDPPReport(
            reportID: selectedReportID,
            header: header,
            parameters: parameters
        )
        return try await submit(report: report, timeout: timeout)
    }

    /// HID++ 1.0 register read used by receiver discovery. The address occupies
    /// the same wire byte that HID++ 2.0 calls the function/software byte; the
    /// matching and error paths are shared with feature requests. This API is
    /// intentionally read-only, so it cannot unpair or reconfigure a receiver.
    public func requestRegister(
        deviceIndex: HIDPPDeviceIndex,
        subID: HIDPPRegisterSubID,
        address: UInt8,
        parameters: [UInt8] = [],
        timeout: Duration? = nil
    ) async throws -> HIDPPReport {
        guard subID.isRead else {
            throw HIDPPProtocolError.unsupportedRegisterOperation(subID.rawValue)
        }
        guard configuration.supportsShortReports else {
            throw HIDPPProtocolError.unsupportedRegisterOperation(subID.rawValue)
        }
        guard parameters.count <= HIDPPReportID.short.parameterCapacity else {
            throw HIDPPProtocolError.parameterOverflow(
                capacity: HIDPPReportID.short.parameterCapacity,
                actual: parameters.count
            )
        }
        guard let function = try? HIDPPFunction(address >> 4),
              let softwareID = HIDPPSoftwareID(rawValue: address & 0x0f)
        else {
            throw HIDPPProtocolError.unsupportedRegisterOperation(subID.rawValue)
        }
        let report = try HIDPPReport(
            reportID: .short,
            header: HIDPPHeader(
                deviceIndex: deviceIndex,
                featureIndex: HIDPPFeatureIndex(subID.rawValue),
                function: function,
                softwareID: softwareID
            ),
            parameters: parameters
        )
        return try await submit(report: report, timeout: timeout)
    }

    private func submit(report: HIDPPReport, timeout: Duration?) async throws -> HIDPPReport {
        guard !closed else { throw HIDPPTransactionError.closed }
        guard !Task.isCancelled else { throw HIDPPTransactionError.cancelled }

        let effectiveTimeout = timeout ?? configuration.requestTimeout
        guard effectiveTimeout >= .milliseconds(1), effectiveTimeout <= .seconds(5) else { throw HIDPPTransactionError.invalidTimeout }
        guard nextRequestID < .max else { throw HIDPPTransactionError.exhausted }
        let id = nextRequestID
        nextRequestID += 1

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                enqueue(
                    Pending(
                        id: id,
                        report: report,
                        timeout: effectiveTimeout,
                        continuation: continuation
                    )
                )
            }
        } onCancel: {
            Task { await self.cancel(id: id) }
        }
    }

    /// Feeds a decoded input report to the transaction channel. Responses are
    /// matched on device index, feature index, and the combined function/software
    /// byte. HID++ 2.0 error responses (0xff) and HID++ 1.0 errors (0x8f) both
    /// complete the matching request immediately.
    public func receive(_ report: HIDPPReport) {
        guard !closed else { return }
        guard let active else {
            if report.isNotification {
                deliverNotification(report)
            } else {
                unmatchedReports += 1
            }
            return
        }

        if let error = report.deviceError(matching: active.report.header) {
            finish(id: active.id, result: .failure(.deviceError(error)))
            return
        }

        if report.header.matchesResponse(active.report.header) {
            finish(id: active.id, result: .success(report))
            return
        }

        if report.isNotification {
            deliverNotification(report)
        } else {
            unmatchedReports += 1
        }
    }

    public func setNotificationHandler(
        _ handler: (@Sendable (HIDPPReport) -> Void)?
    ) {
        notificationHandler = handler
    }

    /// Adds an ordered notification observer. The handler runs on this actor
    /// before `receive` returns, so observers see notifications in report order
    /// without an unbounded queue. The handler must be synchronous and must not
    /// re-enter the channel.
    @discardableResult
    public func addNotificationObserver(
        _ handler: @escaping @Sendable (HIDPPReport) -> Void
    ) -> UUID {
        let id = UUID()
        notificationObservers.append((id, handler))
        return id
    }

    public func removeNotificationObserver(_ id: UUID) {
        notificationObservers.removeAll { $0.id == id }
    }

    func activateDivertNotifications<Event>(_ router: HIDPPDivertNotificationRouter<Event>) {
        router.activate()
    }

    private func deliverNotification(_ report: HIDPPReport) {
        notificationHandler?(report)
        for observer in notificationObservers {
            observer.handler(report)
        }
    }

    /// Fails every queued and active request. It does not send a hardware reset.
    public func close() {
        guard !closed else { return }
        closed = true

        let active = self.active
        self.active = nil
        active?.timeoutTask?.cancel()
        active?.continuation.resume(throwing: HIDPPTransactionError.closed)

        let pending = queued
        queued.removeAll(keepingCapacity: false)
        for request in pending {
            request.continuation.resume(throwing: HIDPPTransactionError.closed)
        }
        cancelledBeforeEnqueue.removeAll(keepingCapacity: false)
        notificationObservers.removeAll(keepingCapacity: false)
        notificationHandler = nil
    }

    private func enqueue(_ pending: Pending) {
        if cancelledBeforeEnqueue.remove(pending.id) != nil {
            pending.continuation.resume(throwing: HIDPPTransactionError.cancelled)
            return
        }
        guard !closed else {
            pending.continuation.resume(throwing: HIDPPTransactionError.closed)
            return
        }

        if active == nil {
            activate(pending)
            return
        }

        guard queued.count < maximumQueuedRequests else {
            pending.continuation.resume(
                throwing: HIDPPTransactionError.queueFull(maximum: maximumQueuedRequests)
            )
            return
        }
        queued.append(pending)
    }

    private func activate(_ pending: Pending) {
        active = Active(
            id: pending.id,
            report: pending.report,
            timeout: pending.timeout,
            continuation: pending.continuation
        )
        Task { await self.transmit(id: pending.id) }
    }

    private func transmit(id: UInt64) async {
        guard let active, active.id == id, !closed else { return }
        self.active?.transmitted = true
        startTimeout(id: id, timeout: active.timeout)

        do {
            try await sender.send(active.report)
        } catch {
            finish(
                id: id,
                result: .failure(.sendFailed(String(describing: error))), retire: true
            )
        }
    }

    private func startTimeout(id: UInt64, timeout: Duration) {
        let task = Task { [weak self] in
            do {
                try await Task.sleep(for: timeout)
            } catch {
                return
            }
            await self?.timedOut(id: id)
        }
        active?.timeoutTask = task
    }

    private func timedOut(id: UInt64) {
        guard let active, active.id == id else { return }
        timeouts += 1
        finish(id: id, result: .failure(.timeout(active.report.header)), retire: true)
    }

    private func finish(
        id: UInt64,
        result: Result<HIDPPReport, HIDPPTransactionError>, retire: Bool = false
    ) {
        guard let active, active.id == id else { return }
        self.active = nil
        active.timeoutTask?.cancel()
        active.continuation.resume(with: result)
        // HID++ has no per-call nonce for most feature functions. After an
        // ambiguous send, a late response must never complete the next call
        // with the same header. Retire this channel instead of reusing it.
        if retire { close() } else { pump() }
    }

    private func pump() {
        guard active == nil, !closed, !queued.isEmpty else { return }
        activate(queued.removeFirst())
    }

    private func cancel(id: UInt64) {
        if let active, active.id == id {
            cancellations += 1
            finish(id: id, result: .failure(.cancelled), retire: active.transmitted)
            return
        }
        if let index = queued.firstIndex(where: { $0.id == id }) {
            let pending = queued.remove(at: index)
            cancellations += 1
            pending.continuation.resume(throwing: HIDPPTransactionError.cancelled)
            return
        }
        guard !closed else { return }
        cancelledBeforeEnqueue.insert(id)
        if cancelledBeforeEnqueue.count > 64 {
            cancelledBeforeEnqueue.removeFirst()
        }
    }
}
