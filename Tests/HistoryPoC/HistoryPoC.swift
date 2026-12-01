import AppKit
import CoreGraphics
import CryptoKit
import DeskFuseCore
import Foundation
import ImageIO
import UniformTypeIdentifiers

private enum ProbeError: Error { case failed(String) }
private struct HistoryReport: Encodable {
    let scope = "native-history-disk-and-named-pasteboard"
    let passed: Bool
    let entries: Int
    let actualPNGRepresentations: Int
    let distinctExternalFiles: Int
    let statistics: HistoryStatistics
    let diagnostics: HistoryDiagnostics
    let replayDeduplicated: Bool
    let oldOfferReadable: Bool
    let persistedAfterReopen: Bool
    let historyPublishedToProvider: Bool
    let firstQueryNanoseconds: UInt64
    let warmSearchSamples: Int
    let warmSearchP95Nanoseconds: UInt64
    let datasetBuildMilliseconds: UInt64
    let usedV1Data = false
    let usedGeneralPasteboard = false
    let ocrMeasured = false
    let coldDiskCacheMeasured = false
    let uiScrollMeasured = false
}

private func require(_ value: Bool, _ message: String) throws { if !value { throw ProbeError.failed(message) } }
private func token(_ index: Int) -> String { String(format: "needle-%05d-end", index) }

/// A real deterministic PNG per image row, with independent noise pixels. These
/// are test fixtures encoded by ImageIO, not random bytes labelled as images.
private func png(_ index: Int) throws -> Data {
    var random = UInt64(index + 1)
    var pixels = [UInt8](repeating: 0, count: 160 * 160 * 4)
    for offset in stride(from: 0, to: pixels.count, by: 4) {
        random = random &* 6364136223846793005 &+ 1
        pixels[offset] = UInt8((random >> 24) & 255)
        pixels[offset + 1] = UInt8((random >> 32) & 255)
        pixels[offset + 2] = UInt8((random >> 40) & 255)
        pixels[offset + 3] = 255
    }
    guard let provider = CGDataProvider(data: Data(pixels) as CFData),
          let image = CGImage(width: 160, height: 160, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: 640,
                              space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue),
                              provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent) else {
        throw ProbeError.failed("image fixture creation")
    }
    let data = NSMutableData()
    guard let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else {
        throw ProbeError.failed("PNG encoder")
    }
    CGImageDestinationAddImage(destination, image, nil)
    guard CGImageDestinationFinalize(destination), let source = CGImageSourceCreateWithData(data, nil), CGImageSourceGetCount(source) == 1 else {
        throw ProbeError.failed("PNG decode verification")
    }
    return data as Data
}

private func runHistoryProbe(entries: Int) async throws -> HistoryReport {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("deskfuse-v2-history-poc-\(UUID())")
    defer { try? FileManager.default.removeItem(at: root) }
    let limits = try HistoryLimits(entries: max(entries + 10, 5000), bytes: 1_073_741_824)
    let source = try DeviceID(spkiSHA256: Array(repeating: 37, count: 32))
    let store = try ClipboardHistoryStore(directory: root, limits: limits)
    var ids: [UUID] = []
    var firstSnapshot: LocalClipboardSnapshot?
    let started = DispatchTime.now().uptimeNanoseconds
    for index in 0..<entries {
        var formats = ["public.utf8-plain-text": Data("原生剪贴板历史 第 \(index) 条 searchable \(token(index))".utf8)]
        if index % 5 == 0 { formats["public.png"] = try png(index) }
        let snapshot = try LocalClipboardSnapshot(source: source, bytes: formats)
        ids.append(try await store.store(PreparedClipboard(offer: snapshot.offer, downloaded: snapshot.bytes)))
        if index == 0 { firstSnapshot = snapshot }
    }
    let buildMilliseconds = (DispatchTime.now().uptimeNanoseconds - started) / 1_000_000
    guard let snapshot = firstSnapshot, let firstID = ids.first else { throw ProbeError.failed("empty dataset") }
    let duplicate = try LocalClipboardSnapshot(source: source, bytes: snapshot.bytes)
    let duplicateID = try await store.store(PreparedClipboard(offer: duplicate.offer, downloaded: duplicate.bytes))
    try require(duplicateID == firstID, "same content produced a second history row")
    let read = try await store.beginOfferRead(snapshot.offer.entryID)
    let original = try await store.read(read, type: "public.utf8-plain-text")
    try require(original == snapshot.bytes["public.utf8-plain-text"], "old Offer lost immutable content")
    try await store.endRead(read)
    try await store.favorite(firstID, mode: .offline)
    let protection = try await store.protectCurrent(firstID)
    let firstQueryStarted = DispatchTime.now().uptimeNanoseconds
    let firstQuery = try await store.search(token(entries / 2))
    let firstQueryNs = DispatchTime.now().uptimeNanoseconds - firstQueryStarted
    try require(firstQuery.map(\.id) == [ids[entries / 2]], "first FTS lookup mismatch")
    var times: [UInt64] = []
    for index in 0..<100 {
        let row = (index * 97) % entries
        let start = DispatchTime.now().uptimeNanoseconds
        let found = try await store.search(token(row))
        times.append(DispatchTime.now().uptimeNanoseconds - start)
        try require(found.map(\.id) == [ids[row]], "FTS exact token mismatch for \(row)")
    }
    let stats = try await store.statistics()
    let diagnostics = try await store.diagnostics()
    try require(stats.entries == entries && stats.offers == entries + 1, "deduped dataset count mismatch")
    try require(diagnostics.journalMode.lowercased() == "wal" && diagnostics.foreignKeysEnabled, "SQLite durability configuration mismatch")
    let external = try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("blobs").path).count
    try await store.close()
    let reopened = try ClipboardHistoryStore(directory: root, limits: limits)
    let recovered = try await reopened.prepare(firstID)
    try require(recovered.cachedBytes == snapshot.bytes, "reopen changed local content")
    try require(try await reopened.statistics().protectedReferences == 1, "current-clipboard protection was dropped by restart")
    let published = try await publishFromHistory(recovered)
    try await reopened.releaseProtection(protection)
    try await reopened.close()
    times.sort()
    return HistoryReport(passed: published, entries: entries, actualPNGRepresentations: (entries + 4) / 5,
                         distinctExternalFiles: external, statistics: stats, diagnostics: diagnostics,
                         replayDeduplicated: duplicateID == firstID, oldOfferReadable: true,
                         persistedAfterReopen: true, historyPublishedToProvider: published,
                         firstQueryNanoseconds: firstQueryNs, warmSearchSamples: times.count,
                         warmSearchP95Nanoseconds: times[94], datasetBuildMilliseconds: buildMilliseconds)
}

@MainActor
private func publishFromHistory(_ prepared: PreparedClipboard) throws -> Bool {
    let board = NSPasteboard(name: .init("DeskFuse-v2-history-poc-\(UUID())"))
    defer { board.releaseGlobally() }
    let publication = try NativeClipboardPublication(prepared: prepared, pasteboard: board)
    let text = board.data(forType: .string)
    let image = board.data(forType: .png)
    let result = text == prepared.cachedBytes["public.utf8-plain-text"] && image == prepared.cachedBytes["public.png"] && publication.checkOwnership()
    publication.cancel()
    return result
}

@main
private struct HistoryPoC {
    static func main() async throws {
        let arguments = CommandLine.arguments
        let entries = arguments.count == 3 && arguments[1] == "--entries" ? Int(arguments[2]) ?? 0 : 10_000
        guard entries >= 10 && entries <= 20_000 else { throw ProbeError.failed("entries must be 10...20000") }
        let report = try await runHistoryProbe(entries: entries)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        FileHandle.standardOutput.write(try encoder.encode(report))
        FileHandle.standardOutput.write(Data([10]))
        if !report.passed { exit(1) }
    }
}
