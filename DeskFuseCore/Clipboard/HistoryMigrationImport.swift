import Foundation

/// Input to the v2 history import path.  These types deliberately describe only
/// already-decoded v2 content; v1 schema, bincode and path policy stay in the
/// migration layer.
struct HistoryMigrationEntry {
    struct Representation {
        let type: String
        let sha256: Data
        let byteCount: Int
        let blobID: UUID
        let source: HistoryMigrationBlobSource
    }

    struct OCR {
        let imageSHA256: Data
        let text: String
        let truncated: Bool
    }

    /// `nil` lets the store derive the canonical hash from representations.
    let historyID: UUID
    let offerID: UUID?
    let contentHash: Data?
    /// A metadata-only v1 remote index row has no local content.  It is stored
    /// as a durable reference, never as a local Offer.
    let referenceKey: String?
    let preview: String
    let title: String
    let sourceAppID: String
    let searchText: String
    let lastUsedMilliseconds: Int64
    let favorite: Bool
    let offlineFavorite: Bool
    let representations: [Representation]
    let ocr: OCR?

    init(
        contentHash: Data?,
        historyID: UUID,
        offerID: UUID? = nil,
        referenceKey: String? = nil,
        preview: String,
        title: String = "",
        sourceAppID: String = "",
        searchText: String,
        lastUsedMilliseconds: Int64,
        favorite: Bool,
        offlineFavorite: Bool,
        representations: [Representation],
        ocr: OCR? = nil
    ) {
        self.contentHash = contentHash
        self.historyID = historyID
        self.offerID = offerID
        self.referenceKey = referenceKey
        self.preview = preview
        self.title = title
        self.sourceAppID = sourceAppID
        self.searchText = searchText
        self.lastUsedMilliseconds = lastUsedMilliseconds
        self.favorite = favorite
        self.offlineFavorite = offlineFavorite
        self.representations = representations
        self.ocr = ocr
    }
}

/// A resolved v1 manual list. `members` already point at the deduplicated v2
/// history rows in their preserved order.
struct HistoryMigrationList {
    let id: String
    let name: String
    let position: Int64
    let members: [UUID]
}

/// Bounded random-access bytes for one immutable representation.  Large v1
/// snapshot blobs are memory-mapped or streamed from SQLite; the importer reads
/// at most 64 KiB at a time and never asks for the whole representation.
struct HistoryMigrationBlobSource {
    let byteCount: Int
    private let reader: (Int, Int) throws -> Data

    init(byteCount: Int, reader: @escaping (Int, Int) throws -> Data) {
        self.byteCount = byteCount
        self.reader = reader
    }

    init(data: Data) {
        byteCount = data.count
        reader = { offset, length in
            guard offset >= 0, length >= 0, offset <= data.count, length <= data.count - offset else {
                throw HistoryError.invalidOffset
            }
            return data.subdata(in: offset..<(offset + length))
        }
    }

    init(data: Data, range: Range<Int>) {
        byteCount = range.count
        reader = { offset, length in
            guard offset >= 0, length >= 0, offset <= range.count, length <= range.count - offset else {
                throw HistoryError.invalidOffset
            }
            return data.subdata(in: (range.lowerBound + offset)..<(range.lowerBound + offset + length))
        }
    }

    func read(offset: Int, length: Int) throws -> Data {
        guard offset >= 0, length >= 0, offset <= byteCount, length <= byteCount - offset else {
            throw HistoryError.invalidOffset
        }
        let value = try reader(offset, length)
        guard value.count == length else { throw HistoryError.integrityFailure }
        return value
    }
}

struct HistoryMigrationImportResult {
    let entries: Int
    let offers: Int
    let representations: Int
    let blobs: Int
    let inlineBlobs: Int
    let externalBlobs: Int
    let byteCount: Int
    let referenceEntries: Int
    let titles: Int
    let lists: Int
    let listMembers: Int
}
