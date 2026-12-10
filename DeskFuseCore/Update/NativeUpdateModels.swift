import Foundation

/// Installation channel embedded in `Contents/Resources/update-channel`.
/// Matches v1 `UpdateInstallationChannel` so v1 and v2 packages stay mutually intelligible.
public enum UpdateChannel: String, Codable, Equatable, Sendable {
    /// Public GitHub Release / Homebrew package.
    case github
    /// Trusted LAN internal distribution package.
    case lan
    /// Manual offline package (no automatic checks or peer installs).
    case manual
    /// Local development build without an `update-channel` resource.
    case development

    public static let peerShareable: Set<UpdateChannel> = [.lan, .github]

    public var allowsPeerSharing: Bool { Self.peerShareable.contains(self) }
    public var isInternal: Bool { self == .lan || self == .development }
    public var isManual: Bool { self == .manual }

    public var displayTitle: String {
        switch self {
        case .github: "GitHub 发行版"
        case .lan: "局域网内部版"
        case .manual: "手动安装"
        case .development: "开发版"
        }
    }

    public static func read(fromBundle bundle: URL) -> UpdateChannel {
        let url = bundle.appendingPathComponent("Contents/Resources/update-channel")
        guard let raw = try? String(contentsOf: url, encoding: .utf8) else {
            return .development
        }
        return UpdateChannel(rawValue: raw.trimmingCharacters(in: .whitespacesAndNewlines)) ?? .development
    }
}

public enum UpdateArchitecture: String, Codable, Equatable, Sendable {
    case arm64
    case x86_64

    public static var current: UpdateArchitecture {
        #if arch(x86_64)
        return .x86_64
        #else
        return .arm64
        #endif
    }

    /// Target string used in `build-info.json` (hyphenated) and peer offers.
    public var buildInfoTarget: String {
        switch self {
        case .arm64: "macos-arm64"
        case .x86_64: "macos-x86_64"
        }
    }

    /// Accepted `build-info.json` target identifiers for this architecture.
    /// Includes legacy Rust target triples (`aarch64-apple-darwin` /
    /// `x86_64-apple-darwin`) emitted by earlier releases alongside the
    /// canonical `macos-arm64` / `macos-x86_64` names.
    public var acceptedBuildInfoTargets: Set<String> {
        switch self {
        case .arm64: ["macos-arm64", "aarch64-apple-darwin"]
        case .x86_64: ["macos-x86_64", "x86_64-apple-darwin"]
        }
    }

    /// Target string used in v1 Rust `ArtifactDescriptor` (`snake_case`).
    public var artifactTarget: String {
        switch self {
        case .arm64: "macos_arm64"
        case .x86_64: "macos_x86_64"
        }
    }

    public var peerZipFileName: String { "DeskFuse-\(rawValue).zip" }

    public func releaseZipFileName(version: String) -> String {
        "DeskFuse-\(version)-\(rawValue).zip"
    }

    public func isValidAppZipName(_ fileName: String, version: String) -> Bool {
        fileName == releaseZipFileName(version: version) || fileName == peerZipFileName
    }
}

/// SemVer parser matching Rust `semver::Version::cmp_precedence`.
public struct SemanticVersion: Equatable, Comparable, Sendable, CustomStringConvertible {
    public let major: UInt64
    public let minor: UInt64
    public let patch: UInt64
    public let prerelease: [String]
    public let raw: String

    public var description: String { raw }

    public init?(_ string: String) {
        let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 64 else { return nil }
        // Ignore +build metadata for precedence per SemVer 2.0.0.
        let mainAndPre = trimmed.split(separator: "+", maxSplits: 1, omittingEmptySubsequences: false)[0]
        let dashParts = mainAndPre.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        let coreParts = dashParts[0].split(separator: ".", omittingEmptySubsequences: false)
        guard coreParts.count == 3,
              let major = Self.parseNumericIdentifier(String(coreParts[0])),
              let minor = Self.parseNumericIdentifier(String(coreParts[1])),
              let patch = Self.parseNumericIdentifier(String(coreParts[2])) else {
            return nil
        }
        var pre: [String] = []
        if dashParts.count == 2 {
            let preString = String(dashParts[1])
            guard !preString.isEmpty else { return nil }
            let ids = preString.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
            for id in ids {
                guard !id.isEmpty,
                      id.unicodeScalars.allSatisfy({
                          ($0.value >= 48 && $0.value <= 57)
                          || ($0.value >= 65 && $0.value <= 90)
                          || ($0.value >= 97 && $0.value <= 122)
                          || $0.value == 45
                      }) else { return nil }
                if id.allSatisfy(\.isNumber), id.count > 1, id.first == "0" { return nil }
            }
            pre = ids
        }
        self.major = major
        self.minor = minor
        self.patch = patch
        self.prerelease = pre
        self.raw = trimmed
    }

    private static func parseNumericIdentifier(_ s: String) -> UInt64? {
        guard !s.isEmpty, s.allSatisfy(\.isNumber) else { return nil }
        if s.count > 1 && s.first == "0" { return nil }
        return UInt64(s)
    }

    public static func < (lhs: SemanticVersion, rhs: SemanticVersion) -> Bool {
        if lhs.major != rhs.major { return lhs.major < rhs.major }
        if lhs.minor != rhs.minor { return lhs.minor < rhs.minor }
        if lhs.patch != rhs.patch { return lhs.patch < rhs.patch }
        if lhs.prerelease.isEmpty && rhs.prerelease.isEmpty { return false }
        if lhs.prerelease.isEmpty { return false }
        if rhs.prerelease.isEmpty { return true }
        for (a, b) in zip(lhs.prerelease, rhs.prerelease) {
            if a == b { continue }
            let aNum = UInt64(a)
            let bNum = UInt64(b)
            switch (aNum, bNum) {
            case let (x?, y?): return x < y
            case (_?, nil): return true
            case (nil, _?): return false
            case (nil, nil): return a < b
            }
        }
        return lhs.prerelease.count < rhs.prerelease.count
    }
}

/// Exact wire-compatible representation of `Contents/Resources/release.json`
/// shared by v1 Rust (`deskfuse_update::ReleaseVersion`) and native v2.
public struct ReleaseVersion: Codable, Equatable, Sendable {
    public let version: String
    public let buildNumber: UInt64
    public let releaseID: String

    enum CodingKeys: String, CodingKey {
        case version
        case buildNumber = "build_number"
        case releaseID = "release_id"
    }

    public init(version: String, buildNumber: UInt64, releaseID: String) {
        self.version = version
        self.buildNumber = buildNumber
        self.releaseID = releaseID.lowercased()
    }

    public var semanticVersion: SemanticVersion? { SemanticVersion(version) }
    public var releaseUUID: UUID? { UUID(uuidString: releaseID) }

    public var isValid: Bool {
        semanticVersion != nil && buildNumber > 0 && releaseUUID != nil
    }

    public var displayLabel: String {
        buildNumber > 0 ? "\(version) (\(buildNumber))" : version
    }

    /// Strict precedence matching Rust `ReleaseVersion::precedence`:
    /// SemVer precedence first, then `build_number`.
    public func isNewer(than other: ReleaseVersion) -> Bool {
        guard let lhs = semanticVersion, let rhs = other.semanticVersion else { return false }
        if lhs != rhs { return lhs > rhs }
        return buildNumber > other.buildNumber
    }

    public func supersedes(_ other: ReleaseVersion) -> Bool {
        !other.isNewer(than: self)
    }

    public static func read(fromBundle bundle: URL) throws -> ReleaseVersion {
        let url = bundle.appendingPathComponent("Contents/Resources/release.json")
        let data = try Data(contentsOf: url)
        guard data.count <= 65_536 else { throw UpdateModelError.invalidMetadata("release.json 过大") }
        let decoded = try JSONDecoder().decode(ReleaseVersion.self, from: data)
        guard decoded.isValid else { throw UpdateModelError.invalidMetadata("release.json 内容无效") }
        return ReleaseVersion(version: decoded.version, buildNumber: decoded.buildNumber, releaseID: decoded.releaseID)
    }
}

public enum UpdateModelError: Error, LocalizedError, Equatable, Sendable {
    case invalidMetadata(String)
    case checksumMismatch(String)
    case unsupportedTarget(String)

    public var errorDescription: String? {
        switch self {
        case let .invalidMetadata(msg): msg
        case let .checksumMismatch(msg): msg
        case let .unsupportedTarget(msg): msg
        }
    }
}

public enum UpdateLimits {
    public static let maximumPackageBytes: UInt64 = 512 * 1024 * 1024
    public static let maximumChunkBytes: UInt32 = 256 * 1024
    public static let selfTestTimeoutSeconds: TimeInterval = 60
    public static let parentExitTimeoutSeconds: TimeInterval = 60
}

public enum UpdateChecksum {
    public static func isValidSHA256Hex(_ hex: String) -> Bool {
        hex.count == 64 && hex.unicodeScalars.allSatisfy {
            ($0.value >= 48 && $0.value <= 57) || ($0.value >= 97 && $0.value <= 102)
        }
    }

    public static func isSafePackageFileName(_ fileName: String) -> Bool {
        guard !fileName.isEmpty, fileName.count <= 128,
              fileName.hasPrefix("DeskFuse-"),
              fileName.hasSuffix(".zip"),
              !fileName.contains(".."),
              !fileName.contains("/"),
              !fileName.contains("\\") else {
            return false
        }
        return fileName.unicodeScalars.allSatisfy {
            ($0.value >= 48 && $0.value <= 57)
            || ($0.value >= 65 && $0.value <= 90)
            || ($0.value >= 97 && $0.value <= 122)
            || $0.value == 46 || $0.value == 95 || $0.value == 45
        }
    }
}

public struct PeerUpdateVersion: Codable, Equatable, Sendable {
    public let channel: UpdateChannel
    public let release: ReleaseVersion
    public let architecture: UpdateArchitecture

    public init(channel: UpdateChannel, release: ReleaseVersion, architecture: UpdateArchitecture) {
        self.channel = channel
        self.release = release
        self.architecture = architecture
    }
}

/// Announcement exchanged between trusted native v2 peers for LAN updates.
public struct PeerUpdateOffer: Codable, Equatable, Sendable {
    public let channel: UpdateChannel
    public let release: ReleaseVersion
    public let architecture: UpdateArchitecture
    public let fileName: String
    public let size: UInt64
    public let sha256: String

    public var versionInfo: PeerUpdateVersion {
        PeerUpdateVersion(channel: channel, release: release, architecture: architecture)
    }

    public init(
        channel: UpdateChannel,
        release: ReleaseVersion,
        architecture: UpdateArchitecture,
        fileName: String,
        size: UInt64,
        sha256: String
    ) {
        self.channel = channel
        self.release = release
        self.architecture = architecture
        self.fileName = fileName
        self.size = size
        self.sha256 = sha256.lowercased()
    }

    public func validate() throws {
        guard channel.allowsPeerSharing else {
            throw UpdateModelError.invalidMetadata("该更新通道不允许局域网分发")
        }
        guard release.isValid else {
            throw UpdateModelError.invalidMetadata("对端发布版本无效")
        }
        guard size > 0, size <= UpdateLimits.maximumPackageBytes else {
            throw UpdateModelError.invalidMetadata("更新包大小无效")
        }
        guard UpdateChecksum.isSafePackageFileName(fileName),
              architecture.isValidAppZipName(fileName, version: release.version) else {
            throw UpdateModelError.invalidMetadata("更新包文件名无效")
        }
        guard UpdateChecksum.isValidSHA256Hex(sha256) else {
            throw UpdateModelError.invalidMetadata("更新包 SHA-256 无效")
        }
    }
}

/// Wire-compatible representation of v1 `deskfuse_update::ArtifactDescriptor`.
public struct UpdateArtifactDescriptor: Codable, Equatable, Sendable {
    public let target: String
    public let kind: String
    public let fileName: String
    public let size: UInt64
    public let sha256: String
    public let minimumOS: String

    enum CodingKeys: String, CodingKey {
        case target, kind, size, sha256
        case fileName = "file_name"
        case minimumOS = "minimum_os"
    }

    public init(
        target: String,
        kind: String = "macos_app_zip",
        fileName: String,
        size: UInt64,
        sha256: String,
        minimumOS: String = "14.0.0"
    ) {
        self.target = target
        self.kind = kind
        self.fileName = fileName
        self.size = size
        self.sha256 = sha256.lowercased()
        self.minimumOS = minimumOS
    }
}

/// Wire-compatible representation of v1 `deskfuse_update::UpdateStatus`.
public struct UpdateTransactionStatus: Codable, Equatable, Sendable {
    public let transactionID: String
    public let release: ReleaseVersion
    public let artifact: UpdateArtifactDescriptor
    public var phase: String
    public var receivedBytes: UInt64
    public var failure: String?

    enum CodingKeys: String, CodingKey {
        case release, artifact, phase, failure
        case transactionID = "transaction_id"
        case receivedBytes = "received_bytes"
    }

    public init(
        transactionID: UUID,
        release: ReleaseVersion,
        artifact: UpdateArtifactDescriptor,
        phase: String = "Staged",
        receivedBytes: UInt64,
        failure: String? = nil
    ) {
        self.transactionID = transactionID.uuidString.lowercased()
        self.release = release
        self.artifact = artifact
        self.phase = phase
        self.receivedBytes = receivedBytes
        self.failure = failure
    }
}

/// Wire-compatible representation of v1 `deskfuse_update::installer::InstallJournal`.
public struct UpdateInstallJournal: Codable, Equatable, Sendable {
    public enum Phase: String, Codable, Equatable, Sendable {
        case prepared = "Prepared"
        case backedUp = "BackedUp"
        case replaced = "Replaced"
        case committed = "Committed"
        case rolledBack = "RolledBack"
        case failed = "Failed"
    }

    public var status: UpdateTransactionStatus
    public let target: String
    public var phase: Phase
    public let parentPID: UInt32
    public var failure: String?

    enum CodingKeys: String, CodingKey {
        case status, target, phase, failure
        case parentPID = "parent_pid"
    }

    public init(
        status: UpdateTransactionStatus,
        target: String,
        phase: Phase,
        parentPID: UInt32,
        failure: String? = nil
    ) {
        self.status = status
        self.target = target
        self.phase = phase
        self.parentPID = parentPID
        self.failure = failure
    }
}

/// Parses GitHub Releases API / site mirror feed + `SHA256SUMS` + `build-info.json`.
public enum GitHubReleaseParser {
    public struct ReleaseEntry: Decodable, Sendable {
        public struct Asset: Decodable, Sendable {
            public let name: String
            public let state: String?
            public let size: UInt64
            public let browserDownloadURL: String?

            enum CodingKeys: String, CodingKey {
                case name, state, size
                case browserDownloadURL = "browser_download_url"
            }
        }

        public let tagName: String
        public let name: String?
        public let body: String?
        public let publishedAt: String?
        public let draft: Bool
        public let prerelease: Bool?
        public let htmlURL: String?
        public let assets: [Asset]

        enum CodingKeys: String, CodingKey {
            case name, body, draft, prerelease, assets
            case tagName = "tag_name"
            case publishedAt = "published_at"
            case htmlURL = "html_url"
        }
    }

    public struct BuildInfo: Decodable, Sendable {
        public struct TargetEntry: Decodable, Sendable {
            public let asset: String
            public let target: String
            public let sha256: String
            public let signing: String
        }

        public let release: ReleaseVersion
        public let targets: [TargetEntry]
    }

    public struct VerifiedGitHubOffer: Equatable, Sendable {
        public let tagName: String
        public let release: ReleaseVersion
        public let releasePageURL: String
        public let packageURL: String
        public let packageName: String
        public let size: UInt64
        public let sha256: String
        public let developerID: Bool
        public let releaseTitle: String
        public let releaseNotes: String
        public let publishedAt: String?

        public init(
            tagName: String,
            release: ReleaseVersion,
            releasePageURL: String,
            packageURL: String,
            packageName: String,
            size: UInt64,
            sha256: String,
            developerID: Bool,
            releaseTitle: String = "",
            releaseNotes: String = "",
            publishedAt: String? = nil
        ) {
            self.tagName = tagName
            self.release = release
            self.releasePageURL = releasePageURL
            self.packageURL = packageURL
            self.packageName = packageName
            self.size = size
            self.sha256 = sha256
            self.developerID = developerID
            self.releaseTitle = releaseTitle
            self.releaseNotes = releaseNotes
            self.publishedAt = publishedAt
        }

        public var parsedReleaseNotes: ParsedReleaseNotes {
            UpdateReleaseNotesParser.parse(
                rawBody: releaseNotes,
                publishedAt: publishedAt,
                targetPlatform: .macOS
            )
        }
    }

    public static func parseSHA256SUMS(_ text: String, requiredFiles: [String]) throws -> [String: String] {
        var map: [String: String] = [:]
        let requiredSet = Set(requiredFiles)
        for rawLine in text.split(whereSeparator: \.isNewline) {
            let line = String(rawLine)
            guard !line.isEmpty else { continue }
            guard let range = line.range(of: "  ") else {
                throw UpdateModelError.invalidMetadata("SHA256SUMS 格式无效")
            }
            let hash = String(line[..<range.lowerBound])
            let name = String(line[range.upperBound...])
            guard UpdateChecksum.isValidSHA256Hex(hash) else {
                throw UpdateModelError.invalidMetadata("SHA256SUMS 哈希无效")
            }
            guard !name.contains("/"), !name.contains("\\"), !name.contains("..") else {
                throw UpdateModelError.invalidMetadata("SHA256SUMS 包含无效路径")
            }
            guard requiredSet.contains(name) else { continue }
            if map[name] != nil {
                throw UpdateModelError.invalidMetadata("SHA256SUMS 重复条目")
            }
            map[name] = hash
        }
        for required in requiredFiles where map[required] == nil {
            throw UpdateModelError.invalidMetadata("SHA256SUMS 缺少必要文件：\(required)")
        }
        return map
    }

    /// Selects the newest non-draft release containing `SHA256SUMS`, `release.json`,
    /// `build-info.json`, and a macOS app zip for `architecture`.
    public static func selectCandidate(
        from releases: [ReleaseEntry],
        architecture: UpdateArchitecture
    ) -> (release: ReleaseEntry, zipAsset: ReleaseEntry.Asset)? {
        let valid: [(ReleaseEntry, SemanticVersion, ReleaseEntry.Asset)] = releases.compactMap { entry in
            guard !entry.draft else { return nil }
            let versionString = entry.tagName.hasPrefix("v") ? String(entry.tagName.dropFirst()) : entry.tagName
            guard let semver = SemanticVersion(versionString) else { return nil }
            let uploaded = entry.assets.filter { ($0.state ?? "uploaded") == "uploaded" }
            let names = Set(uploaded.map(\.name))
            guard names.contains("SHA256SUMS"),
                  names.contains("release.json"),
                  names.contains("build-info.json") else {
                return nil
            }
            let preferredName = architecture.releaseZipFileName(version: versionString)
            let legacyName = architecture.peerZipFileName
            guard let zipAsset = uploaded.first(where: { $0.name == preferredName })
                ?? uploaded.first(where: { $0.name == legacyName }),
                zipAsset.size > 0,
                zipAsset.size <= UpdateLimits.maximumPackageBytes else {
                return nil
            }
            return (entry, semver, zipAsset)
        }
        guard let best = valid.max(by: { $0.1 < $1.1 }) else { return nil }
        return (best.0, best.2)
    }

    public static func verifyMetadata(
        tagName: String,
        zipAssetName: String,
        zipAssetSize: UInt64,
        packageDownloadURL: String,
        releasePageURL: String,
        architecture: UpdateArchitecture,
        sha256SumsText: String,
        releaseJSONBytes: Data,
        buildInfoBytes: Data,
        releaseTitle: String = "",
        releaseNotes: String = "",
        publishedAt: String? = nil,
        sha256Hex: (Data) -> String
    ) throws -> VerifiedGitHubOffer {
        let sums = try parseSHA256SUMS(
            sha256SumsText,
            requiredFiles: [zipAssetName, "release.json", "build-info.json"]
        )
        guard sha256Hex(releaseJSONBytes) == sums["release.json"] else {
            throw UpdateModelError.checksumMismatch("release.json 哈希不匹配")
        }
        guard sha256Hex(buildInfoBytes) == sums["build-info.json"] else {
            throw UpdateModelError.checksumMismatch("build-info.json 哈希不匹配")
        }
        let release = try JSONDecoder().decode(ReleaseVersion.self, from: releaseJSONBytes)
        guard release.isValid else {
            throw UpdateModelError.invalidMetadata("发布清单 release.json 无效")
        }
        let expectedTag = "v\(release.version)"
        guard tagName == expectedTag else {
            throw UpdateModelError.invalidMetadata("发布标签 \(tagName) 与版本 \(expectedTag) 不一致")
        }
        let buildInfo = try JSONDecoder().decode(BuildInfo.self, from: buildInfoBytes)
        guard buildInfo.release == release else {
            throw UpdateModelError.invalidMetadata("build-info.json 与 release.json 版本不一致")
        }
        guard let packageHash = sums[zipAssetName] else {
            throw UpdateModelError.invalidMetadata("SHA256SUMS 缺少安装包哈希")
        }
        guard let target = buildInfo.targets.first(where: {
            $0.asset == zipAssetName && architecture.acceptedBuildInfoTargets.contains($0.target)
        }) else {
            throw UpdateModelError.unsupportedTarget("build-info.json 缺少 \(architecture.buildInfoTarget) 目标记录")
        }
        guard target.sha256.lowercased() == packageHash else {
            throw UpdateModelError.checksumMismatch("build-info.json 与 SHA256SUMS 哈希不一致")
        }
        let developerID = target.signing.lowercased().contains("developer-id")
            || target.signing.lowercased().contains("developer_id")
            || target.signing.lowercased().contains("notarized")
        return VerifiedGitHubOffer(
            tagName: tagName,
            release: release,
            releasePageURL: releasePageURL,
            packageURL: packageDownloadURL,
            packageName: zipAssetName,
            size: zipAssetSize,
            sha256: packageHash,
            developerID: developerID,
            releaseTitle: releaseTitle,
            releaseNotes: releaseNotes,
            publishedAt: publishedAt
        )
    }
}

/// Structured user-facing changelog parsed from a GitHub Release body.
public struct ParsedReleaseNotes: Equatable, Sendable {
    public enum Block: Equatable, Sendable {
        case heading(String)
        case bullet(String)
        case quote(String)
        case paragraph(String)
    }

    public let headline: String?
    public let publishedDate: String?
    public let blocks: [Block]

    public init(headline: String?, publishedDate: String?, blocks: [Block]) {
        self.headline = headline
        self.publishedDate = publishedDate
        self.blocks = blocks
    }

    public var isEmpty: Bool {
        (headline?.isEmpty ?? true) && blocks.isEmpty
    }
}

/// Target client platform for filtering multi-platform release notes.
public enum ReleaseNotesPlatform: String, Equatable, Sendable {
    case all
    case macOS
    case windows
}

/// Strips automated release packaging boilerplate emitted by `scripts/release.py`
/// and splits user-facing changelog content into renderable blocks.
public enum UpdateReleaseNotesParser {
    private static let releaseScriptPreambleEnd = "The app zip is not a LAN-signed manifest."
    private static let fallbackPreambleMarker = "Build/package checks do not establish"

    public static func parse(
        rawBody: String,
        publishedAt: String? = nil,
        targetPlatform: ReleaseNotesPlatform = .macOS
    ) -> ParsedReleaseNotes {
        let normalized = rawBody
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        let body = stripAutomatedPreamble(normalized)
        var lines = body.isEmpty ? [] : body.components(separatedBy: "\n")
        var headline: String?
        var parsedDate: String?

        while let first = lines.first, first.trimmingCharacters(in: .whitespaces).isEmpty {
            lines.removeFirst()
        }
        if let first = lines.first, let header = parseChangelogMetaLine(first) {
            parsedDate = header.date
            headline = filterHeadline(header.headline, for: targetPlatform)
            lines.removeFirst()
        }

        let effectiveDate = parsedDate ?? extractISODate(publishedAt)
        let blocks = parseBlocks(lines, targetPlatform: targetPlatform)
        return ParsedReleaseNotes(headline: headline, publishedDate: effectiveDate, blocks: blocks)
    }

    private static func stripAutomatedPreamble(_ text: String) -> String {
        guard !text.isEmpty else { return "" }
        if let range = text.range(of: releaseScriptPreambleEnd),
           text.distance(from: text.startIndex, to: range.lowerBound) <= 2000 {
            return String(text[range.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if text.hasPrefix("macOS "),
           let marker = text.range(of: fallbackPreambleMarker),
           text.distance(from: text.startIndex, to: marker.lowerBound) <= 2000 {
            let tail = text[marker.upperBound...]
            if let breakRange = tail.range(of: "\n\n") {
                return String(tail[breakRange.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
            }
            return ""
        }
        return text
    }

    /// Parses leading CHANGELOG metadata lines such as:
    /// `— 2026-12-06 · Windows 原生客户端随版本发布、配对即组网`
    private static func parseChangelogMetaLine(_ rawLine: String) -> (date: String, headline: String?)? {
        var trimmed = rawLine.trimmingCharacters(in: .whitespaces)
        for prefix in ["—", "–", "-"] {
            if trimmed.hasPrefix(prefix) {
                trimmed = String(trimmed.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
                break
            }
        }
        guard trimmed.count >= 10 else { return nil }
        let datePart = String(trimmed.prefix(10))
        guard isDateString(datePart) else { return nil }
        let rest = String(trimmed.dropFirst(10)).trimmingCharacters(in: .whitespaces)
        if rest.isEmpty {
            return (datePart, nil)
        }
        var title = rest
        for sep in ["·", "—", "–", "-", ":"] {
            if title.hasPrefix(sep) {
                title = String(title.dropFirst(sep.count)).trimmingCharacters(in: .whitespaces)
                break
            }
        }
        return (datePart, title.isEmpty ? nil : title)
    }

    private static func extractISODate(_ iso: String?) -> String? {
        guard let iso else { return nil }
        let trimmed = iso.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 10 else { return nil }
        let prefix = String(trimmed.prefix(10))
        return isDateString(prefix) ? prefix : nil
    }

    private static func isDateString(_ value: String) -> Bool {
        let chars = Array(value)
        guard chars.count == 10, chars[4] == "-", chars[7] == "-" else { return false }
        for idx in [0, 1, 2, 3, 5, 6, 8, 9] {
            guard chars[idx].isASCII, chars[idx].isNumber else { return false }
        }
        return true
    }

    private static func parseBlocks(
        _ lines: [String],
        targetPlatform: ReleaseNotesPlatform
    ) -> [ParsedReleaseNotes.Block] {
        var blocks: [ParsedReleaseNotes.Block] = []
        var paragraphBuffer: [String] = []
        var quoteBuffer: [String] = []
        var skippedHeadingLevel: Int?
        var skippedBulletIndent: Int?

        func flushParagraph() {
            guard !paragraphBuffer.isEmpty else { return }
            let joined = paragraphBuffer.joined(separator: "\n")
            paragraphBuffer.removeAll(keepingCapacity: true)
            if !joined.isEmpty, !shouldExcludeContent(joined, for: targetPlatform) {
                blocks.append(.paragraph(joined))
            }
        }

        func flushQuote() {
            guard !quoteBuffer.isEmpty else { return }
            let joined = quoteBuffer.joined(separator: "\n")
            quoteBuffer.removeAll(keepingCapacity: true)
            if !joined.isEmpty, !shouldExcludeContent(joined, for: targetPlatform) {
                blocks.append(.quote(joined))
            }
        }

        for rawLine in lines {
            let indent = leadingIndentation(rawLine)
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty {
                flushParagraph()
                flushQuote()
                continue
            }

            if let parsedHeading = parseHeadingWithLevel(trimmed) {
                flushParagraph()
                flushQuote()
                skippedBulletIndent = nil
                if let activeSkipLevel = skippedHeadingLevel {
                    if parsedHeading.level > activeSkipLevel {
                        continue
                    }
                    skippedHeadingLevel = nil
                }
                if shouldExcludeHeading(parsedHeading.title, for: targetPlatform) {
                    skippedHeadingLevel = parsedHeading.level
                    continue
                }
                blocks.append(.heading(parsedHeading.title))
                continue
            }

            if skippedHeadingLevel != nil {
                continue
            }

            if trimmed == "---" || trimmed == "***" || trimmed == "___" {
                flushParagraph()
                flushQuote()
                skippedBulletIndent = nil
                continue
            }

            if let activeBulletIndent = skippedBulletIndent {
                if indent > activeBulletIndent {
                    continue
                }
                skippedBulletIndent = nil
            }

            if let bullet = parseBullet(trimmed) {
                flushParagraph()
                flushQuote()
                if shouldExcludeContent(bullet, for: targetPlatform) {
                    skippedBulletIndent = indent
                    continue
                }
                blocks.append(.bullet(bullet))
                continue
            }
            if trimmed.hasPrefix(">") {
                flushParagraph()
                let quoteText = String(trimmed.dropFirst()).trimmingCharacters(in: .whitespaces)
                if !quoteText.isEmpty {
                    quoteBuffer.append(quoteText)
                }
                continue
            }
            flushQuote()
            paragraphBuffer.append(trimmed)
        }
        flushParagraph()
        flushQuote()
        return pruneEmptyHeadings(blocks)
    }

    private static func leadingIndentation(_ line: String) -> Int {
        var count = 0
        for ch in line {
            if ch == " " {
                count += 1
            } else if ch == "\t" {
                count += 4
            } else {
                break
            }
        }
        return count
    }

    private static func pruneEmptyHeadings(_ blocks: [ParsedReleaseNotes.Block]) -> [ParsedReleaseNotes.Block] {
        var result: [ParsedReleaseNotes.Block] = []
        result.reserveCapacity(blocks.count)
        for index in blocks.indices {
            if case .heading = blocks[index] {
                let nextIndex = blocks.index(after: index)
                if nextIndex == blocks.endIndex {
                    continue
                }
                if case .heading = blocks[nextIndex] {
                    continue
                }
            }
            result.append(blocks[index])
        }
        return result
    }

    private static func filterHeadline(_ headline: String?, for targetPlatform: ReleaseNotesPlatform) -> String? {
        guard let headline else { return nil }
        let trimmed = headline.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        guard targetPlatform != .all else { return trimmed }

        // Split multi-topic headlines (e.g. "Windows 原生客户端、远程应用 Dock 图标与全栈性能优化")
        // first so only platform-irrelevant topics are dropped while keeping the rest intact.
        let separators: [Character] = ["、", "，", "；", "·"]
        guard trimmed.contains(where: { separators.contains($0) }) else {
            return shouldExcludeHeadlineSegment(trimmed, for: targetPlatform) ? nil : trimmed
        }

        var keptSegments: [String] = []
        var droppedAny = false
        var current = ""
        for ch in trimmed {
            if separators.contains(ch) {
                let seg = current.trimmingCharacters(in: .whitespaces)
                if !seg.isEmpty {
                    if shouldExcludeHeadlineSegment(seg, for: targetPlatform) {
                        droppedAny = true
                    } else {
                        keptSegments.append(seg)
                    }
                }
                current.removeAll(keepingCapacity: true)
            } else {
                current.append(ch)
            }
        }
        let tail = current.trimmingCharacters(in: .whitespaces)
        if !tail.isEmpty {
            if shouldExcludeHeadlineSegment(tail, for: targetPlatform) {
                droppedAny = true
            } else {
                keptSegments.append(tail)
            }
        }

        guard droppedAny else { return trimmed }
        let cleaned = keptSegments
            .map { seg -> String in
                var value = seg
                for prefix in ["与", "和", "及"] where value.hasPrefix(prefix) && value.count > 1 {
                    value = String(value.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
                }
                for suffix in ["与", "和", "及"] where value.hasSuffix(suffix) && value.count > 1 {
                    value = String(value.dropLast(suffix.count)).trimmingCharacters(in: .whitespaces)
                }
                return value
            }
            .filter { !$0.isEmpty }
        return cleaned.isEmpty ? nil : cleaned.joined(separator: "、")
    }

    private static func shouldExcludeHeadlineSegment(_ segment: String, for targetPlatform: ReleaseNotesPlatform) -> Bool {
        shouldExcludeContent(segment, for: targetPlatform)
    }

    private static func shouldExcludeHeading(_ heading: String, for targetPlatform: ReleaseNotesPlatform) -> Bool {
        guard targetPlatform != .all else { return false }
        let lower = stripLeadingMarkdownMarkers(heading).lowercased()
        switch targetPlatform {
        case .all:
            return false
        case .macOS:
            if mentionsMacOS(lower) || mentionsSharedPlatforms(lower) {
                return false
            }
            return lower == "windows"
                || lower.hasPrefix("windows ")
                || lower.hasPrefix("windows版")
                || lower.hasPrefix("windows端")
                || lower.hasPrefix("windows客户端")
                || lower.hasPrefix("windows原生")
                || lower.hasPrefix("windows更新")
                || lower.hasPrefix("windows平台")
                || lower.hasPrefix("winui")
        case .windows:
            if mentionsWindows(lower) || mentionsSharedPlatforms(lower) {
                return false
            }
            return lower == "macos"
                || lower == "mac"
                || lower.hasPrefix("macos ")
                || lower.hasPrefix("macos版")
                || lower.hasPrefix("macos端")
                || lower.hasPrefix("mac ")
                || lower.hasPrefix("mac版")
                || lower.hasPrefix("mac端")
                || lower.hasPrefix("mac客户端")
        }
    }

    private static func shouldExcludeContent(_ text: String, for targetPlatform: ReleaseNotesPlatform) -> Bool {
        guard targetPlatform != .all else { return false }
        let stripped = stripLeadingMarkdownMarkers(text)
        let lower = stripped.lowercased()
        let subject = stripLeadingActionVerb(lower)

        switch targetPlatform {
        case .all:
            return false
        case .macOS:
            if isMacOSHostedWindowsFeature(lower) {
                return false
            }
            if hasExplicitWindowsSubjectPrefix(subject) {
                return true
            }
            if mentionsMacOS(lower) || mentionsSharedPlatforms(lower) {
                return false
            }
            return hasWindowsOnlyKeyword(lower)
        case .windows:
            if hasExplicitMacOSSubjectPrefix(subject) {
                return true
            }
            if mentionsWindows(lower) || mentionsSharedPlatforms(lower) {
                return false
            }
            return hasMacOSOnlyKeyword(lower)
        }
    }

    private static func stripLeadingMarkdownMarkers(_ text: String) -> String {
        var result = text.trimmingCharacters(in: .whitespacesAndNewlines)
        while result.hasPrefix("**") || result.hasPrefix("__") || result.hasPrefix("`") {
            if result.hasPrefix("**") || result.hasPrefix("__") {
                result = String(result.dropFirst(2)).trimmingCharacters(in: .whitespaces)
            } else if result.hasPrefix("`") {
                result = String(result.dropFirst()).trimmingCharacters(in: .whitespaces)
            }
        }
        return result
    }

    private static func stripLeadingActionVerb(_ lower: String) -> String {
        let verbs = [
            "修复", "修正", "解决", "优化", "改进", "新增", "支持", "完善",
            "调整", "同步", "重构", "更新", "改用", "补齐", "文档明确未签名的",
        ]
        for verb in verbs where lower.hasPrefix(verb) {
            return String(lower.dropFirst(verb.count)).trimmingCharacters(in: .whitespaces)
        }
        return lower
    }

    private static func isMacOSHostedWindowsFeature(_ lower: String) -> Bool {
        // Items describing macOS viewing/connecting to Windows RemoteApp/desktop remain relevant on macOS.
        let remotePatterns = ["windows remoteapp", "windows 远程应用", "windows 远程桌面"]
        guard remotePatterns.contains(where: { lower.contains($0) }) else { return false }
        return lower.contains("mac") || lower.contains("macos") || lower.hasPrefix("windows 远程应用")
    }

    private static func hasExplicitWindowsSubjectPrefix(_ subject: String) -> Bool {
        if subject.hasPrefix("winui") || subject.hasPrefix("win32") || subject.hasPrefix("nsis") {
            return true
        }
        guard subject.hasPrefix("windows") else { return false }
        let after = String(subject.dropFirst("windows".count))
        let trimmedAfter = after.trimmingCharacters(in: .whitespaces)
        if trimmedAfter.hasPrefix("remoteapp") || trimmedAfter.hasPrefix("远程应用") || trimmedAfter.hasPrefix("远程桌面") {
            return false
        }
        let markers = [
            "：", ":", "版", "端", "客户端", "原生客户端", "安装包", "安装器",
            "界面", "窗口", "服务", "托盘", "驱动", "平台", "x64", "arm64",
            "构建", "发布", "更新", "键鼠", "剪贴板", "应用", "的",
        ]
        return trimmedAfter.isEmpty || markers.contains(where: { trimmedAfter.hasPrefix($0) })
    }

    private static func hasExplicitMacOSSubjectPrefix(_ subject: String) -> Bool {
        for prefix in ["macos", "mac"] where subject.hasPrefix(prefix) {
            let after = String(subject.dropFirst(prefix.count))
            if prefix == "mac", let first = after.first, first.isASCII && first.isLetter {
                continue
            }
            let trimmedAfter = after.trimmingCharacters(in: .whitespaces)
            let markers = [
                "：", ":", "版", "端", "客户端", "原生", "安装包", "界面",
                "窗口", "应用", "驱动", "平台", "arm64", "x86_64", "的",
            ]
            if trimmedAfter.isEmpty || markers.contains(where: { trimmedAfter.hasPrefix($0) }) {
                return true
            }
        }
        return false
    }

    private static func mentionsMacOS(_ lower: String) -> Bool {
        if lower.contains("macos") || lower.contains("访达") || lower.contains("finder") || lower.contains("dock") {
            return true
        }
        // Match standalone "mac" token (not "machine" / "macro").
        var idx = lower.startIndex
        while let range = lower.range(of: "mac", range: idx..<lower.endIndex) {
            let beforeOK = range.lowerBound == lower.startIndex || !lower[lower.index(before: range.lowerBound)].isASCII || !lower[lower.index(before: range.lowerBound)].isLetter
            let afterOK = range.upperBound == lower.endIndex || !lower[range.upperBound].isASCII || !lower[range.upperBound].isLetter
            if beforeOK && afterOK {
                return true
            }
            idx = range.upperBound
        }
        return false
    }

    private static func mentionsWindows(_ lower: String) -> Bool {
        lower.contains("windows") || lower.contains("winui") || lower.contains("win32")
    }

    private static func mentionsSharedPlatforms(_ lower: String) -> Bool {
        ["双端", "两端", "跨平台", "通用"].contains(where: { lower.contains($0) })
    }

    private static func hasWindowsOnlyKeyword(_ lower: String) -> Bool {
        let keywords = [
            "windows", "winui", "win32", "nsis", "msix",
            "smartscreen", "authenticode", "uiaccess",
            "%localappdata%", "%appdata%", "setup.exe",
        ]
        return keywords.contains(where: { lower.contains($0) })
    }

    private static func hasMacOSOnlyKeyword(_ lower: String) -> Bool {
        let keywords = [
            "homebrew", "dmg", "gatekeeper", "finder", "访达",
            "cgvirtualdisplay", "screencapturekit", "appkit", "swiftui",
            "nsglasseffectview", "corewlan", "hid++",
        ]
        return keywords.contains(where: { lower.contains($0) })
    }

    private static func parseHeadingWithLevel(_ line: String) -> (level: Int, title: String)? {
        var idx = line.startIndex
        var hashes = 0
        while idx < line.endIndex, line[idx] == "#", hashes < 6 {
            hashes += 1
            idx = line.index(after: idx)
        }
        guard hashes > 0, idx < line.endIndex, line[idx] == " " else { return nil }
        let title = String(line[idx...]).trimmingCharacters(in: .whitespaces)
        return title.isEmpty ? nil : (hashes, title)
    }

    private static func parseBullet(_ line: String) -> String? {
        for prefix in ["- ", "* ", "• "] {
            if line.hasPrefix(prefix) {
                let text = String(line.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
                return text.isEmpty ? nil : text
            }
        }
        return nil
    }
}
