import AppKit
import DeskFuseAppSupport
import DeskFuseCore
import Foundation

/// Source side of a cross-screen file drag: the machine the Finder drag started on. It announces the drag to the peer,
/// snapshots the files in the background, ends the local OS drag session once the pointer is captured, and releases
/// everything when the drag ends. The lifecycle is `FileDragSourceMachine`; this class only executes its effects.
@MainActor
final class FileDragSourceCoordinator {
    final class Carry {
        let summary: FileDragSummary
        let urls: [URL]
        private let press: UInt32
        private let generation: Int
        private let temporary: URL?
        init(urls: [URL], press: UInt32, generation: Int, temporary: URL? = nil) throws {
            self.summary = try FileDragPasteboard.summary(for: urls)
            self.urls = urls
            self.press = press
            self.generation = generation
            self.temporary = temporary
        }
        /// A later press can be a window drag with the previous file still on the drag pasteboard.
        func isCurrent(forwardsFn: Bool) -> Bool {
            FileDragPasteboard.board.changeCount == generation &&
                CGEventSource.counterForEventType(.hidSystemState, eventType: .leftMouseDown) == press &&
                CGEventSource.buttonState(.hidSystemState, button: .left) &&
                !MacInputCapture.hasBlockingHeldControls(forwardsFn: forwardsFn, allowingButtons: [FileDragGate.leftButton])
        }
        deinit { if let temporary { FileDragStaging.remove(temporary) } }
    }
    private var machine = FileDragSourceMachine()
    private weak var session: DevicesPeerSession?
    private var carry: Carry?
    private weak var heldCapture: MacInputCapture?
    private var ticker: Task<Void, Never>?

    var isActive: Bool { machine.isActive }
    var hasReleased: Bool { machine.hasReleased }

    /// Reads the drag pasteboard. Nil when the selection cannot travel (too many items, links, odd names).
    static func carryFromPasteboard(press: UInt32?) -> Carry? {
        guard let press else { return nil }
        let board = FileDragPasteboard.board
        let generation = board.changeCount
        let urls = FileDragPasteboard.fileURLs()
        if !urls.isEmpty { return try? Carry(urls: urls, press: press, generation: generation) }
        // No general clipboard reads or writes. A pure content drag travels
        // through the same verified, copy-only path as an ordinary file.
        guard board.pasteboardItems?.count == 1,
              let type = board.availableType(from: [.png, .tiff, .string]) else { return nil }
        let data: Data
        let name: String
        if type == .string {
            guard let text = board.string(forType: type), !text.isEmpty, text.utf8.count <= 1_048_576 else { return nil }
            data = Data(text.utf8)
            name = "拖入的文本.txt"
        } else {
            guard let image = board.data(forType: type), !image.isEmpty, image.count <= 16_777_216 else { return nil }
            data = image
            name = type == .png ? "拖入的图片.png" : "拖入的图片.tiff"
        }
        guard generation == board.changeCount, let directory = try? FileDragStaging.makeStagingDirectory() else { return nil }
        do {
            let file = directory.appendingPathComponent(name)
            try data.write(to: file, options: .withoutOverwriting)
            return try Carry(urls: [file], press: press, generation: generation, temporary: directory)
        } catch {
            FileDragStaging.remove(directory)
            return nil
        }
    }

    /// Arm the callbacks before awaiting the announcement. A fast refusal may
    /// arrive before the sending task resumes and must keep the pointer local.
    func start(_ carry: Carry, session: DevicesPeerSession) async -> Bool {
        guard !machine.isActive else { return false }
        self.session = session; self.carry = carry
        session.onFileDragEnd = { [weak self] dragID, reason in self?.run(.peerEnded(dragID: dragID, reason)) }
        session.onFileDragRejected = { [weak self] dragID in self?.run(.snapshotFailed(dragID: dragID)) }
        run(.crossed(carry.summary, now: NativePairingClock.milliseconds))
        do { try await session.announceFileDrag(carry.summary) }
        catch {
            if machine.phase.dragID == carry.summary.dragID { run(.disconnected) }
            DFLog.info("filedrag", "\(session.logTag) announce failed: \(error)")
            return false
        }
        guard machine.phase.dragID == carry.summary.dragID else { return false }
        startTicker()
        return true
    }

    /// Capture of the pointer is running: end the local OS drag session so nothing is dropped at the edge.
    func captureStarted(_ capture: MacInputCapture, for expected: Carry) -> Bool {
        guard carry === expected, capture.buffer.claimDragHandoff() else { return false }
        heldCapture = capture
        run(.captureStarted)
        return machine.isActive
    }
    /// Entering the peer failed after the announce.
    func aborted() { run(.returnedLocal) }
    func buttonReleased() {
        heldCapture = nil
        run(.buttonReleased(now: NativePairingClock.milliseconds))
    }
    /// Control of the peer ended (return, Esc chord, capture stop). A drag already released at the target keeps going.
    func controlEnded() {
        guard machine.isActive, !machine.hasReleased else { return }
        heldCapture = nil
        run(.returnedLocal)
    }
    func disconnected() { run(.disconnected) }

    private func run(_ event: FileDragSourceMachine.Event) {
        for effect in machine.handle(event) { execute(effect) }
        if !machine.isActive {
            // Refusal, timeout or a failed snapshot must not leave ordinary remote
            // mouse motion running with the carried left button still held.
            heldCapture?.stop(); heldCapture = nil
            ticker?.cancel(); ticker = nil; carry = nil
        }
    }

    private func execute(_ effect: FileDragSourceMachine.Effect) {
        guard let session else { return }
        switch effect {
        case .sendBegin:
            break // sent by `start`, ahead of the lease request
        case let .prepareSnapshot(dragID):
            guard let carry else { return }
            Task { [weak self] in
                guard self?.carry === carry else { return }
                do {
                    defer { withExtendedLifetime(carry) {} }
                    try await session.offerFileDragSnapshot(dragID: dragID, urls: carry.urls)
                    self?.run(.snapshotReady(dragID: dragID, now: NativePairingClock.milliseconds))
                } catch {
                    DFLog.info("filedrag", "\(session.logTag) snapshot failed: \(error)")
                    self?.run(.snapshotFailed(dragID: dragID))
                }
            }
        case let .sendEnd(dragID, reason):
            Task { await session.endFileDrag(dragID: dragID, reason: reason, release: false) }
        case .cancelLocalDrag:
            if !MacDragCancel.postEscape() { aborted() }
        case let .releaseSnapshot(dragID):
            Task { await session.endFileDrag(dragID: dragID, reason: nil, release: true) }
        }
    }

    private func startTicker() {
        guard ticker == nil else { return }
        ticker = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(500))
                guard let self else { return }
                guard let session = self.session, session.fileDragAvailable else { self.run(.disconnected); return }
                self.run(.tick(now: NativePairingClock.milliseconds, pulling: session.isServingFileDrag))
            }
        }
    }
}
