import Foundation

/// Serialized local catalog persistence. The store owns a private directory
/// with an exclusive lease, reads with a hard size bound, and replaces the file
/// through a same-directory temporary file followed by an fsync of the
/// directory. A corrupt or oversized document is rejected, never overwritten.
public actor WorkflowCatalogStore {
    public static let fileName = "workflows.json"

    private let directoryURL: URL
    private let localDeviceID: String
    private var directory: TransferDirectory?

    public init(directory: URL, localDeviceID: String) throws {
        guard WorkflowIdentifierRules.isValid(localDeviceID) else {
            throw WorkflowError.invalidIdentifier
        }
        self.directoryURL = directory
        self.localDeviceID = localDeviceID
    }

    public func load() throws -> WorkflowCatalog {
        let directory = try opened()
        guard try directory.exists(Self.fileName) else {
            return try WorkflowCatalog(localDeviceID: localDeviceID)
        }
        let data = try directory.read(Self.fileName, maximum: WorkflowLimits.maximumDocumentBytes)
        let document: WorkflowCatalogDocument
        do {
            document = try JSONDecoder().decode(WorkflowCatalogDocument.self, from: data)
        } catch {
            throw WorkflowError.corruptStore
        }
        do {
            return try WorkflowCatalog(document: document, localDeviceID: localDeviceID)
        } catch {
            throw WorkflowError.corruptStore
        }
    }

    public func save(_ catalog: WorkflowCatalog) throws {
        // A caller can invoke save before load. Validate the current on-disk
        // document here too so that this cannot erase a damaged recovery source.
        let directory = try opened()
        if try directory.exists(Self.fileName) { _ = try load() }
        var document = catalog.document
        document.localDeviceID = localDeviceID
        let normalized = try WorkflowCatalog(document: document, localDeviceID: localDeviceID)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(normalized.document)
        guard data.count <= WorkflowLimits.maximumDocumentBytes else {
            throw WorkflowError.invalidDocument
        }
        try directory.atomicWrite(Self.fileName, data: data)
    }

    public func close() {
        directory?.close()
        directory = nil
    }

    private func opened() throws -> TransferDirectory {
        if let directory { return directory }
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
