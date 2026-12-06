import DeskFuseCore
import Foundation

/// GitHub Release + independent site mirror client enforcing canonical priority:
/// GitHub Releases API and release assets are queried first; `deskfuse.godd.cc`
/// is only consulted as a fallback when GitHub fails or returns an empty list.
public struct NativeGitHubUpdateClient: Sendable {
    public struct Endpoints: Sendable {
        public let releaseRepository: String
        public let githubAPIURL: URL
        public let fallbackFeedURL: URL
        public let fallbackReleasesBaseURL: URL

        public static let production = Endpoints(
            releaseRepository: "GodD6366/DeskFuse",
            githubAPIURL: URL(string: "https://api.github.com/repos/GodD6366/DeskFuse/releases?per_page=10")!,
            fallbackFeedURL: URL(string: "https://deskfuse.godd.cc/api/releases.json")!,
            fallbackReleasesBaseURL: URL(string: "https://deskfuse.godd.cc/api/releases")!
        )

        public init(
            releaseRepository: String,
            githubAPIURL: URL,
            fallbackFeedURL: URL,
            fallbackReleasesBaseURL: URL
        ) {
            self.releaseRepository = releaseRepository
            self.githubAPIURL = githubAPIURL
            self.fallbackFeedURL = fallbackFeedURL
            self.fallbackReleasesBaseURL = fallbackReleasesBaseURL
        }

        public func githubAssetURL(tagName: String, assetName: String) -> URL? {
            URL(string: "https://github.com/\(releaseRepository)/releases/download/\(tagName)/\(assetName)")
        }

        public func fallbackAssetURL(tagName: String, assetName: String) -> URL {
            fallbackReleasesBaseURL
                .appendingPathComponent(tagName, isDirectory: true)
                .appendingPathComponent(assetName)
        }

        public func releasePageURL(tagName: String) -> String {
            "https://github.com/\(releaseRepository)/releases/tag/\(tagName)"
        }
    }

    public typealias DataFetcher = @Sendable (URL, Int) async throws -> Data

    public let endpoints: Endpoints
    private let fetchBytes: DataFetcher

    public init(endpoints: Endpoints = .production, fetchBytes: DataFetcher? = nil) {
        self.endpoints = endpoints
        self.fetchBytes = fetchBytes ?? Self.defaultFetchBytes
    }

    public func checkLatest(architecture: UpdateArchitecture = .current) async throws -> GitHubReleaseParser.VerifiedGitHubOffer? {
        let releases = try await fetchReleaseListWithFallback()
        guard let candidate = GitHubReleaseParser.selectCandidate(from: releases, architecture: architecture) else {
            return nil
        }
        let tag = candidate.release.tagName
        let zipAsset = candidate.zipAsset
        let sha256Data = try await fetchMetadataWithFallback(tagName: tag, assetName: "SHA256SUMS", limit: 64 * 1024)
        let releaseData = try await fetchMetadataWithFallback(tagName: tag, assetName: "release.json", limit: 64 * 1024)
        let buildInfoData = try await fetchMetadataWithFallback(tagName: tag, assetName: "build-info.json", limit: 256 * 1024)
        guard let sha256Text = String(data: sha256Data, encoding: .utf8) else {
            throw UpdateModelError.invalidMetadata("SHA256SUMS 编码无效")
        }
        let downloadURL = zipAsset.browserDownloadURL
            ?? endpoints.githubAssetURL(tagName: tag, assetName: zipAsset.name)?.absoluteString
            ?? ""
        guard downloadURL.hasPrefix("https://") else {
            throw UpdateModelError.invalidMetadata("安装包下载地址不是 HTTPS")
        }
        let pageURL = candidate.release.htmlURL ?? endpoints.releasePageURL(tagName: tag)
        return try GitHubReleaseParser.verifyMetadata(
            tagName: tag,
            zipAssetName: zipAsset.name,
            zipAssetSize: zipAsset.size,
            packageDownloadURL: downloadURL,
            releasePageURL: pageURL,
            architecture: architecture,
            sha256SumsText: sha256Text,
            releaseJSONBytes: releaseData,
            buildInfoBytes: buildInfoData,
            releaseTitle: candidate.release.name ?? "",
            releaseNotes: candidate.release.body ?? "",
            publishedAt: candidate.release.publishedAt,
            sha256Hex: { NativeUpdateInstaller.sha256Hex(of: $0) }
        )
    }

    public func downloadPackage(
        offer: GitHubReleaseParser.VerifiedGitHubOffer,
        destination: URL,
        onProgress: @escaping @Sendable (UInt64, UInt64) -> Void
    ) async throws -> URL {
        guard let url = URL(string: offer.packageURL), url.scheme?.lowercased() == "https" else {
            throw NativeUpdateError.message("更新下载地址不是有效 HTTPS")
        }
        guard offer.size > 0, offer.size <= UpdateLimits.maximumPackageBytes else {
            throw NativeUpdateError.message("GitHub 更新包大小无效")
        }
        let parent = destination.deletingLastPathComponent()
        try NativeUpdateInstaller.ensurePrivateDirectory(parent)
        try NativeUpdateInstaller.requireAvailableSpace(for: offer.size, at: parent)
        let partURL = parent.appendingPathComponent("\(destination.lastPathComponent).part")
        try? FileManager.default.removeItem(at: partURL)
        defer { try? FileManager.default.removeItem(at: partURL) }

        var request = URLRequest(url: url)
        request.setValue("DeskFuse-update-download", forHTTPHeaderField: "User-Agent")
        request.timeoutInterval = 60

        let config = URLSessionConfiguration.ephemeral
        config.waitsForConnectivity = false
        config.timeoutIntervalForResource = 600
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }

        let (asyncBytes, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw NativeUpdateError.message("GitHub 更新下载失败（HTTP 状态异常）")
        }
        guard let finalURL = http.url, finalURL.scheme?.lowercased() == "https" else {
            throw NativeUpdateError.message("更新下载重定向脱离 HTTPS")
        }

        guard FileManager.default.createFile(atPath: partURL.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
            throw NativeUpdateError.message("无法创建 GitHub 更新缓存文件，请检查磁盘权限和空间")
        }
        let handle = try FileHandle(forWritingTo: partURL)
        var received: UInt64 = 0
        var buffer = Data()
        buffer.reserveCapacity(64 * 1024)
        var lastReported: UInt64 = 0
        do {
            for try await byte in asyncBytes {
                buffer.append(byte)
                if buffer.count >= 64 * 1024 {
                    try handle.write(contentsOf: buffer)
                    received += UInt64(buffer.count)
                    buffer.removeAll(keepingCapacity: true)
                    if received > offer.size {
                        throw NativeUpdateError.message("GitHub 更新包超过预期大小")
                    }
                    if received - lastReported >= 256 * 1024 {
                        lastReported = received
                        onProgress(received, offer.size)
                    }
                }
            }
            if !buffer.isEmpty {
                try handle.write(contentsOf: buffer)
                received += UInt64(buffer.count)
                if received > offer.size {
                    throw NativeUpdateError.message("GitHub 更新包超过预期大小")
                }
            }
            try handle.close()
            onProgress(received, offer.size)
        } catch {
            try? handle.close()
            try? FileManager.default.removeItem(at: partURL)
            throw error
        }

        let digest = try NativeUpdateInstaller.sha256Hex(ofFile: partURL, expectedSize: offer.size)
        guard digest.sha256 == offer.sha256 else {
            try? FileManager.default.removeItem(at: partURL)
            throw NativeUpdateError.invalidPackage("GitHub 更新包 SHA-256 不匹配")
        }
        try? FileManager.default.removeItem(at: destination)
        try FileManager.default.moveItem(at: partURL, to: destination)
        return destination
    }

    // MARK: - Priority Fallback Helpers

    private func fetchReleaseListWithFallback() async throws -> [GitHubReleaseParser.ReleaseEntry] {
        var githubFailure: String
        do {
            let data = try await fetchBytes(endpoints.githubAPIURL, 2 * 1024 * 1024)
            let decoded = try JSONDecoder().decode([GitHubReleaseParser.ReleaseEntry].self, from: data)
            if !decoded.isEmpty {
                return decoded
            }
            githubFailure = "GitHub 返回空发布列表"
        } catch {
            githubFailure = error.localizedDescription
        }
        do {
            let data = try await fetchBytes(endpoints.fallbackFeedURL, 2 * 1024 * 1024)
            let decoded = try JSONDecoder().decode([GitHubReleaseParser.ReleaseEntry].self, from: data)
            guard !decoded.isEmpty else {
                throw NativeUpdateError.message("更新检查失败：GitHub 与独立镜像均返回空列表")
            }
            return decoded
        } catch {
            throw NativeUpdateError.message("更新检查失败：GitHub（\(githubFailure)）；独立站点（\(error.localizedDescription)）")
        }
    }

    private func fetchMetadataWithFallback(tagName: String, assetName: String, limit: Int) async throws -> Data {
        if let primary = endpoints.githubAssetURL(tagName: tagName, assetName: assetName),
           let data = try? await fetchBytes(primary, limit) {
            return data
        }
        let fallback = endpoints.fallbackAssetURL(tagName: tagName, assetName: assetName)
        return try await fetchBytes(fallback, limit)
    }

    private static func defaultFetchBytes(url: URL, limit: Int) async throws -> Data {
        guard url.scheme?.lowercased() == "https" else {
            throw NativeUpdateError.message("仅允许 HTTPS 更新请求")
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        request.setValue("DeskFuse-update-check", forHTTPHeaderField: "User-Agent")
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 25
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw NativeUpdateError.message("更新服务器响应异常")
        }
        guard let finalURL = http.url, finalURL.scheme?.lowercased() == "https" else {
            throw NativeUpdateError.message("更新请求重定向脱离 HTTPS")
        }
        guard data.count <= limit else {
            throw NativeUpdateError.message("更新响应超过大小限制")
        }
        return data
    }
}
