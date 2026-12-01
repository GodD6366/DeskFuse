import Darwin
import Foundation

/// Physical disk budget for one history directory.
///
/// `payloadBytes` keeps the meaning of the existing `HistoryLimits.bytes`
/// setting. `metadataHeadroomBytes` is a fixed allowance for SQLite pages,
/// WAL/SHM, FTS/OCR indexes, catalog rows and short-lived staging files. The
/// store enforces the sum, not just the logical Blob payload.
public struct HistoryDiskBudget: Equatable, Sendable {
    public static let defaultPayloadBytes = 1_073_741_824
    public static let defaultMetadataHeadroomBytes = 256 * 1024 * 1024
    public static let minimumMetadataHeadroomBytes = 8 * 1024 * 1024
    public static let maximumMetadataHeadroomBytes = 4 * 1_073_741_824
    public static let maximumPayloadBytes = 1024 * 1_073_741_824
    public static let maximumTotalBytes = maximumPayloadBytes + maximumMetadataHeadroomBytes

    public let payloadBytes: Int
    public let metadataHeadroomBytes: Int
    public let isUnlimited: Bool

    public var totalBytes: Int {
        isUnlimited ? Int.max : HistoryDiskMath.add(payloadBytes, metadataHeadroomBytes)
    }

    public init(
        payloadBytes: Int = HistoryDiskBudget.defaultPayloadBytes,
        metadataHeadroomBytes: Int = HistoryDiskBudget.defaultMetadataHeadroomBytes,
        isUnlimited: Bool = false
    ) throws {
        guard payloadBytes > 0,
              payloadBytes <= HistoryDiskBudget.maximumPayloadBytes,
              metadataHeadroomBytes >= HistoryDiskBudget.minimumMetadataHeadroomBytes,
              metadataHeadroomBytes <= HistoryDiskBudget.maximumMetadataHeadroomBytes,
              HistoryDiskMath.add(payloadBytes, metadataHeadroomBytes) <= HistoryDiskBudget.maximumTotalBytes else {
            throw HistoryError.invalidData
        }
        self.payloadBytes = payloadBytes
        self.metadataHeadroomBytes = metadataHeadroomBytes
        self.isUnlimited = isUnlimited
    }
}

/// Measured bytes for the files that belong to a history directory. The Blob
/// directory is flat by contract, so measurement is a bounded single directory
/// pass. Symlinks and directories are never followed or recursed into.
struct HistoryDiskUsage: Equatable, Sendable {
    var databaseBytes = 0
    var walBytes = 0
    var sharedMemoryBytes = 0
    var journalBytes = 0
    var blobBytes = 0
    var stagingBytes = 0

    var totalBytes: Int {
        var value = 0
        value = HistoryDiskMath.add(value, databaseBytes)
        value = HistoryDiskMath.add(value, walBytes)
        value = HistoryDiskMath.add(value, sharedMemoryBytes)
        value = HistoryDiskMath.add(value, journalBytes)
        return HistoryDiskMath.add(value, blobBytes)
    }
}

enum HistoryDiskAccounting {
    static func measure(directory: URL, databaseURL: URL, blobDirectory: URL) throws -> HistoryDiskUsage {
        guard isDirectoryNoFollow(directory), isDirectoryNoFollow(blobDirectory) else {
            throw HistoryError.unsafeDirectory
        }
        var usage = HistoryDiskUsage()
        usage.databaseBytes = regularFileSize(databaseURL)
        usage.walBytes = regularFileSize(URL(fileURLWithPath: databaseURL.path + "-wal"))
        usage.sharedMemoryBytes = regularFileSize(URL(fileURLWithPath: databaseURL.path + "-shm"))
        usage.journalBytes = regularFileSize(URL(fileURLWithPath: databaseURL.path + "-journal"))

        for name in try FileManager.default.contentsOfDirectory(atPath: blobDirectory.path) {
            let path = blobDirectory.appendingPathComponent(name).path
            var metadata = stat()
            guard lstat(path, &metadata) == 0 else { continue }
            switch metadata.st_mode & S_IFMT {
            case S_IFREG:
                guard metadata.st_size >= 0, metadata.st_size <= Int64(Int.max) else { continue }
                let size = Int(metadata.st_size)
                usage.blobBytes = HistoryDiskMath.add(usage.blobBytes, size)
                if name.hasPrefix(".") {
                    usage.stagingBytes = HistoryDiskMath.add(usage.stagingBytes, size)
                }
            case S_IFLNK:
                // Owned Blobs are regular files. Never follow a link.
                continue
            case S_IFDIR:
                // Blobs are flat. Never recurse into an unexpected directory;
                // surface it so the store does not silently undercount it.
                throw HistoryError.unsafeDirectory
            default:
                continue
            }
        }
        return usage
    }

    static func regularFileSize(_ url: URL) -> Int {
        var metadata = stat()
        guard lstat(url.path, &metadata) == 0,
              metadata.st_mode & S_IFMT == S_IFREG,
              metadata.st_size >= 0,
              metadata.st_size <= Int64(Int.max) else { return 0 }
        return Int(metadata.st_size)
    }

    static func isDirectoryNoFollow(_ url: URL) -> Bool {
        var metadata = stat()
        return lstat(url.path, &metadata) == 0 && metadata.st_mode & S_IFMT == S_IFDIR
    }
}

/// Conservative growth estimates used for preflight admission and reservations.
/// These values do not replace SQLite's own page accounting; `max_page_count`
/// remains the hard database ceiling and a failed write still rolls back.
enum HistoryDiskEstimate {
    static let pageOverheadBytes = 8 * 1024
    static let entryOverheadBytes = 4 * 1024
    static let offerOverheadBytes = 1 * 1024
    static let representationOverheadBytes = 256
    static let indexFloorBytes = 64 * 1024
    static let ftsMultiplier = 4
    static let maximumIndexedTextBytes = 1_048_576
    static let titleOverheadBytes = 2 * 1024
    static let listOverheadBytes = 4 * 1024
    static let listMemberOverheadBytes = 512
    static let ocrOverheadBytes = 8 * 1024
    static let admissionSlackBytes = 1 * 1024 * 1024

    static func indexBytes(forUTF8Count count: Int) -> Int {
        let bounded = min(max(0, count), maximumIndexedTextBytes)
        return HistoryDiskMath.add(
            HistoryDiskMath.multiply(bounded, ftsMultiplier),
            indexFloorBytes
        )
    }

    static func inlineBytes(_ count: Int) -> Int {
        HistoryDiskMath.add(max(0, count), pageOverheadBytes)
    }

    static func titleGrowth(oldByteCount: Int, newByteCount: Int) -> Int {
        let delta = max(0, newByteCount - oldByteCount)
        return HistoryDiskMath.add(
            titleOverheadBytes,
            HistoryDiskMath.add(delta, HistoryDiskMath.multiply(delta, ftsMultiplier))
        )
    }

    static func listGrowth(nameByteCount: Int, members: Int = 1) -> Int {
        var value = listOverheadBytes
        value = HistoryDiskMath.add(value, HistoryDiskMath.multiply(max(0, nameByteCount), ftsMultiplier))
        value = HistoryDiskMath.add(value, HistoryDiskMath.multiply(members, listMemberOverheadBytes))
        return value
    }

    static func ocrGrowth(oldByteCount: Int, newByteCount: Int) -> Int {
        let delta = max(0, newByteCount - oldByteCount)
        return HistoryDiskMath.add(
            ocrOverheadBytes,
            HistoryDiskMath.add(delta, HistoryDiskMath.multiply(delta, ftsMultiplier))
        )
    }
}

enum HistoryDiskMath {
    static func add(_ lhs: Int, _ rhs: Int) -> Int {
        let (value, overflow) = lhs.addingReportingOverflow(rhs)
        return overflow ? Int.max : value
    }

    static func multiply(_ lhs: Int, _ rhs: Int) -> Int {
        let (value, overflow) = lhs.multipliedReportingOverflow(by: rhs)
        return overflow ? Int.max : value
    }
}
