import Foundation

/// Private, local-only persistence for automation rules, hot key bindings and
/// remote grants. The file is never part of the synchronized workflow catalog.
/// A corrupt or oversized file is rejected before any write.
public actor WorkflowAutomationStore {
    public static let fileName = "automation.json"

    private let directoryURL: URL
    private var directory: TransferDirectory?
    private var closed = false

    public init(directory: URL) {
        self.directoryURL = directory
    }

    public func load() throws -> WorkflowAutomationDocument {
        let directory = try opened()
        guard try directory.exists(Self.fileName) else {
            return WorkflowAutomationDocument()
        }
        let data = try directory.read(
            Self.fileName,
            maximum: WorkflowAutomationLimits.maximumDocumentBytes
        )
        do {
            return try JSONDecoder().decode(WorkflowAutomationDocument.self, from: data)
        } catch let error as WorkflowAutomationError {
            throw error
        } catch {
            throw WorkflowAutomationError.corruptStore
        }
    }

    public func save(_ document: WorkflowAutomationDocument) throws {
        let directory = try opened()
        try document.validate()
        if try directory.exists(Self.fileName) {
            _ = try load()
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data: Data
        do {
            data = try encoder.encode(document)
        } catch {
            throw WorkflowAutomationError.corruptStore
        }
        guard data.count <= WorkflowAutomationLimits.maximumDocumentBytes else {
            throw WorkflowAutomationError.capacityExceeded
        }
        try directory.atomicWrite(Self.fileName, data: data)
    }

    public func close() {
        guard !closed else { return }
        closed = true
        directory?.close()
        directory = nil
    }

    private func opened() throws -> TransferDirectory {
        if let directory { return directory }
        guard !closed else { throw WorkflowAutomationError.closed }
        let opened = try TransferDirectory(localURL: directoryURL)
        do {
            try opened.lease()
        } catch {
            opened.close()
            throw error
        }
        directory = opened
        return opened
    }
}
