import Darwin
import Foundation
import zlib

/// Minimal deterministic ZIP writer. The product contract is hierarchy
/// preservation, not shell invocation, so archives are written directly in
/// Swift with fixed timestamps. Entries are stored (method 0); DEFLATE is not
/// linked into the native target in this phase.
struct WorkflowZipWriter {
    struct Item: Sendable {
        let name: String
        let kind: TransferEntryKind
    }

    private struct Entry {
        let path: String
        let kind: TransferEntryKind
        let crc: UInt32
        let size: UInt64
        let offset: UInt64
        let modified: UInt16
    }

    private struct Sink {
        let handle: FileHandle
        var offset: UInt64 = 0
        private var buffer = Data()
        private static let bufferCapacity = 64 * 1024

        mutating func write(_ data: Data) throws {
            guard !data.isEmpty else { return }
            if data.count >= Self.bufferCapacity {
                try flush()
                try handle.write(contentsOf: data)
            } else {
                if buffer.isEmpty { buffer.reserveCapacity(Self.bufferCapacity) }
                if buffer.count + data.count > Self.bufferCapacity {
                    try flush()
                }
                buffer.append(data)
            }
            offset += UInt64(data.count)
        }

        mutating func flush() throws {
            guard !buffer.isEmpty else { return }
            try handle.write(contentsOf: buffer)
            buffer.removeAll(keepingCapacity: true)
        }

        mutating func u16(_ value: UInt16) throws {
            var value = value.littleEndian
            try writerBytes(&value)
        }

        mutating func u32(_ value: UInt32) throws {
            var value = value.littleEndian
            try writerBytes(&value)
        }

        mutating func u64(_ value: UInt64) throws {
            var value = value.littleEndian
            try writerBytes(&value)
        }

        private mutating func writerBytes<T>(_ value: inout T) throws {
            let size = MemoryLayout<T>.size
            if buffer.isEmpty { buffer.reserveCapacity(Self.bufferCapacity) }
            if buffer.count + size > Self.bufferCapacity {
                try flush()
            }
            withUnsafeBytes(of: &value) { raw in
                buffer.append(contentsOf: raw)
            }
            offset += UInt64(size)
        }

        mutating func requireDataCapacity(_ size: UInt64) throws {
            let (sum, overflow) = offset.addingReportingOverflow(size)
            guard !overflow,
                  sum <= WorkflowFileRules.maximumTotalBytes + 64 * 1024 * 1024 else {
                throw WorkflowError.capacityExceeded
            }
        }
    }

    static let zip64Limit: UInt64 = 0xFFFF_FFFF
    static let directoryAttributes: UInt32 = (0o40755 << 16) | 0x10
    static let fileAttributes: UInt32 = 0o100644 << 16
    static let fixedTime: UInt16 = 0
    static let fixedDate: UInt16 = 0x0021

    static func create(
        in directory: TransferDirectory,
        archiveName: String,
        items: [Item],
        cancellation: WorkflowCancellationToken
    ) throws -> UInt64 {
        guard !items.isEmpty else { throw WorkflowError.invalidSource }
        guard try !directory.exists(archiveName) else { throw WorkflowError.unsafeFileName }
        let handle = try directory.createFile(archiveName)
        var sink = Sink(handle: handle)
        var entries: [Entry] = []
        do {
            for item in items {
                try cancellation.check()
                try add(
                    directory: directory,
                    name: item.name,
                    zipPath: item.name,
                    kind: item.kind,
                    depth: 1,
                    sink: &sink,
                    entries: &entries,
                    cancellation: cancellation
                )
            }
            let centralOffset = sink.offset
            for entry in entries {
                try cancellation.check()
                try writeCentral(entry, sink: &sink)
            }
            let centralSize = sink.offset - centralOffset
            try writeEnd(
                entries: entries,
                centralOffset: centralOffset,
                centralSize: centralSize,
                sink: &sink
            )
            try sink.flush()
            try handle.synchronize()
            try handle.close()
            try directory.synchronize()
            return sink.offset
        } catch {
            try? handle.close()
            try? directory.removeFile(archiveName)
            throw error
        }
    }

    private static func add(
        directory: TransferDirectory,
        name: String,
        zipPath: String,
        kind: TransferEntryKind,
        depth: Int,
        sink: inout Sink,
        entries: inout [Entry],
        cancellation: WorkflowCancellationToken
    ) throws {
        try cancellation.check()
        guard depth <= WorkflowFileRules.maximumDepth,
              WorkflowNames.isSafeComponent(name) else {
            throw WorkflowError.unsafeFileName
        }
        switch kind {
        case .file:
            entries.append(
                try addFile(
                    directory: directory,
                    name: name,
                    zipPath: zipPath,
                    sink: &sink,
                    cancellation: cancellation
                )
            )
        case .directory:
            let offset = sink.offset
            try writeLocal(
                path: zipPath + "/",
                crc: 0,
                size: 0,
                zip64: false,
                sink: &sink
            )
            entries.append(
                Entry(
                    path: zipPath + "/",
                    kind: .directory,
                    crc: 0,
                    size: 0,
                    offset: offset,
                    modified: fixedTime
                )
            )
            let child = try directory.child(name)
            do {
                let names = try child.names(limit: WorkflowFileRules.maximumEntries)
                for childName in names {
                    try cancellation.check()
                    var info = stat()
                    guard fstatat(child.descriptor, childName, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
                        throw WorkflowError.invalidSource
                    }
                    if info.st_mode & S_IFMT == S_IFDIR {
                        try add(
                            directory: child,
                            name: childName,
                            zipPath: zipPath + "/" + childName,
                            kind: .directory,
                            depth: depth + 1,
                            sink: &sink,
                            entries: &entries,
                            cancellation: cancellation
                        )
                    } else if info.st_mode & S_IFMT == S_IFREG {
                        entries.append(
                            try addFile(
                                directory: child,
                                name: childName,
                                zipPath: zipPath + "/" + childName,
                                sink: &sink,
                                cancellation: cancellation
                            )
                        )
                    } else {
                        throw WorkflowError.invalidSource
                    }
                }
            } catch {
                child.close()
                throw error
            }
            child.close()
        }
    }

    private static func addFile(
        directory: TransferDirectory,
        name: String,
        zipPath: String,
        sink: inout Sink,
        cancellation: WorkflowCancellationToken
    ) throws -> Entry {
        guard WorkflowNames.isSafeComponent(name) else { throw WorkflowError.unsafeFileName }
        let handle = try directory.openFile(name)
        do {
            let signature = try TransferFileSignature(handle.fileDescriptor)
            guard signature.kind == S_IFREG, signature.size >= 0 else {
                throw WorkflowError.invalidSource
            }
            let size = UInt64(signature.size)
            try sink.requireDataCapacity(size)
            let crc = try checksum(handle, cancellation: cancellation)
            try handle.seek(toOffset: 0)
            let offset = sink.offset
            try writeLocal(
                path: zipPath,
                crc: crc,
                size: size,
                zip64: size >= zip64Limit,
                sink: &sink
            )
            var copied: UInt64 = 0
            while true {
                try cancellation.check()
                let chunk = try handle.read(upToCount: WorkflowFileRules.copyBufferBytes) ?? Data()
                if chunk.isEmpty { break }
                guard UInt64(chunk.count) <= size - copied else {
                    throw WorkflowError.sourceChanged
                }
                try sink.write(chunk)
                copied += UInt64(chunk.count)
            }
            guard copied == size,
                  try TransferFileSignature(handle.fileDescriptor) == signature else {
                throw WorkflowError.sourceChanged
            }
            try handle.close()
            return Entry(
                path: zipPath,
                kind: .file,
                crc: crc,
                size: size,
                offset: offset,
                modified: fixedTime
            )
        } catch {
            try? handle.close()
            throw error
        }
    }

    private static func writeLocal(
        path: String,
        crc: UInt32,
        size: UInt64,
        zip64: Bool,
        sink: inout Sink
    ) throws {
        let name = Data(path.utf8)
        try sink.u32(0x0403_4B50)
        try sink.u16(zip64 ? 45 : 20)
        try sink.u16(0x0800)
        try sink.u16(0)
        try sink.u16(fixedTime)
        try sink.u16(fixedDate)
        try sink.u32(crc)
        try sink.u32(zip64 ? 0xFFFF_FFFF : UInt32(size))
        try sink.u32(zip64 ? 0xFFFF_FFFF : UInt32(size))
        try sink.u16(UInt16(name.count))
        try sink.u16(zip64 ? 20 : 0)
        try sink.write(name)
        if zip64 {
            try sink.u16(0x0001)
            try sink.u16(16)
            try sink.u64(size)
            try sink.u64(size)
        }
    }

    private static func writeCentral(_ entry: Entry, sink: inout Sink) throws {
        let name = Data(entry.path.utf8)
        let zip64 = entry.size >= zip64Limit || entry.offset >= zip64Limit
        try sink.u32(0x0201_4B50)
        try sink.u16(UInt16(3) << 8 | 45)
        try sink.u16(zip64 ? 45 : 20)
        try sink.u16(0x0800)
        try sink.u16(0)
        try sink.u16(entry.modified)
        try sink.u16(fixedDate)
        try sink.u32(entry.crc)
        try sink.u32(zip64 ? 0xFFFF_FFFF : UInt32(entry.size))
        try sink.u32(zip64 ? 0xFFFF_FFFF : UInt32(entry.size))
        try sink.u16(UInt16(name.count))
        try sink.u16(zip64 ? 28 : 0)
        try sink.u16(0)
        try sink.u16(0)
        try sink.u16(0)
        try sink.u32(entry.kind == .directory ? directoryAttributes : fileAttributes)
        try sink.u32(zip64 ? 0xFFFF_FFFF : UInt32(entry.offset))
        try sink.write(name)
        if zip64 {
            try sink.u16(0x0001)
            try sink.u16(24)
            try sink.u64(entry.size)
            try sink.u64(entry.size)
            try sink.u64(entry.offset)
        }
    }

    private static func writeEnd(
        entries: [Entry],
        centralOffset: UInt64,
        centralSize: UInt64,
        sink: inout Sink
    ) throws {
        let needsZip64 = centralOffset >= zip64Limit
            || centralSize >= zip64Limit
            || entries.count > 0xFFFF
        if needsZip64 {
            let recordOffset = sink.offset
            try sink.u32(0x0606_4B50)
            try sink.u64(44)
            try sink.u16(45)
            try sink.u16(45)
            try sink.u32(0)
            try sink.u32(0)
            try sink.u64(UInt64(entries.count))
            try sink.u64(UInt64(entries.count))
            try sink.u64(centralSize)
            try sink.u64(centralOffset)
            try sink.u32(0x0706_4B50)
            try sink.u32(0)
            try sink.u64(recordOffset)
            try sink.u32(1)
        }
        try sink.u32(0x0605_4B50)
        try sink.u16(0)
        try sink.u16(0)
        try sink.u16(needsZip64 ? 0xFFFF : UInt16(entries.count))
        try sink.u16(needsZip64 ? 0xFFFF : UInt16(entries.count))
        try sink.u32(needsZip64 ? 0xFFFF_FFFF : UInt32(centralSize))
        try sink.u32(needsZip64 ? 0xFFFF_FFFF : UInt32(centralOffset))
        try sink.u16(0)
    }

    private static func checksum(
        _ handle: FileHandle,
        cancellation: WorkflowCancellationToken
    ) throws -> UInt32 {
        var crc = CRC32()
        while true {
            let chunk = try handle.read(upToCount: WorkflowFileRules.copyBufferBytes) ?? Data()
            if chunk.isEmpty { break }
            crc.update(chunk)
            try cancellation.check()
        }
        return crc.finalize()
    }

    struct CRC32 {
        private var value: uLong = zlib.crc32(0, nil, 0)

        mutating func update(_ data: Data) {
            guard !data.isEmpty else { return }
            data.withUnsafeBytes { raw in
                guard let base = raw.bindMemory(to: Bytef.self).baseAddress else { return }
                var offset = 0
                let total = raw.count
                while offset < total {
                    let step = min(total - offset, Int(uInt.max))
                    value = zlib.crc32(value, base.advanced(by: offset), uInt(step))
                    offset += step
                }
            }
        }

        mutating func finalize() -> UInt32 {
            UInt32(truncatingIfNeeded: value)
        }
    }
}
