import DeskFuseCore
import Foundation

public struct WorkflowClipboardMaterialization: Sendable {
    public let input: WorkflowInput
    public let temporary: NativeWorkflowTemporaryInput?

    public init(input: WorkflowInput, temporary: NativeWorkflowTemporaryInput?) {
        self.input = input
        self.temporary = temporary
    }

    public func cleanup() {
        temporary?.remove()
    }
}

/// Serializes workflow clipboard reads through one disposable worker. The
/// observer never overlaps a manual or hot key read, and a slow provider cannot
/// build a backlog: callers wait for the current helper to be killed/reaped
/// before another request is started.
public actor WorkflowClipboardCapture {
    public static let shared = WorkflowClipboardCapture()

    private let client: ClipboardCaptureWorkerClient
    private var admitted = 0
    private var tail: Task<Void, Never> = Task {}

    public init(
        executable: URL = ClipboardCaptureWorkerClient.resolveExecutable(
            near: ClipboardCaptureWorkerClient.bundledExecutable
        )
    ) {
        client = ClipboardCaptureWorkerClient(executable: executable)
    }

    public func capture(
        pasteboardName: String,
        allowOwnPublication: Bool,
        expectedChangeCount: Int? = nil
    ) async throws -> WorkflowClipboardSnapshot {
        guard admitted < 2 else { throw ClipboardCaptureWorkerError.busy }
        admitted += 1
        defer { admitted -= 1 }
        let prior = tail
        let operation = Task { [client] in
            await prior.value
            try Task.checkCancellation()
            return try await client.captureWorkflow(
                name: pasteboardName,
                allowOwnPublication: allowOwnPublication,
                expectedChangeCount: expectedChangeCount
            )
        }
        tail = Task { _ = try? await operation.value }
        return try await withTaskCancellationHandler {
            try await operation.value
        } onCancel: {
            operation.cancel()
        }
    }

    /// Image snapshots are written to a private per-run directory so the
    /// workflow executor sees a normal file input. Text and file URL captures
    /// allocate no temporary file; file URLs remain references to the user's
    /// original items and are read only by the workflow executor.
    @concurrent public static func materialize(
        _ snapshot: WorkflowClipboardSnapshot,
        imageBaseDirectory: URL
    ) async throws -> WorkflowClipboardMaterialization {
        switch snapshot.content {
        case .text(let text):
            return WorkflowClipboardMaterialization(input: .text(text), temporary: nil)
        case .files(let urls):
            return WorkflowClipboardMaterialization(input: .files(urls), temporary: nil)
        case .image(let data, let type):
            let temporary = try await NativeWorkflowClipboardInput.materializeImage(
                data,
                type: type,
                baseDirectory: imageBaseDirectory
            )
            return WorkflowClipboardMaterialization(
                input: .files([temporary.url]),
                temporary: temporary
            )
        }
    }
}
