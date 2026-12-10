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
    private let usesCustomFetcher: Bool

    public init(endpoints: Endpoints = .production, fetchBytes: DataFetcher? = nil) {
        self.endpoints = endpoints
        self.usesCustomFetcher = fetchBytes != nil
        self.fetchBytes = fetchBytes ?? Self.defaultFetchBytes
    }

    public func checkLatest(architecture: UpdateArchitecture = .current) async throws -> GitHubReleaseParser.VerifiedGitHubOffer? {
        let (releases, githubFeedFailed) = try await fetchReleaseListWithFallback()
        guard let candidate = GitHubReleaseParser.selectCandidate(from: releases, architecture: architecture) else {
            return nil
        }
        let tag = candidate.release.tagName
        let zipAsset = candidate.zipAsset
        // Fetch metadata assets concurrently while preserving GitHub-first, mirror-fallback priority.
        // If GitHub's API already failed/timed out above, keep probing GitHub first with a short
        // timeout so blocked networks fall back to deskfuse.godd.cc within seconds instead of ~100s.
        let primaryTimeout: TimeInterval = githubFeedFailed ? 4 : 8
        async let sha256DataTask = fetchMetadataWithFallback(
            tagName: tag,
            assetName: "SHA256SUMS",
            limit: 64 * 1024,
            primaryTimeout: primaryTimeout
        )
        async let releaseDataTask = fetchMetadataWithFallback(
            tagName: tag,
            assetName: "release.json",
            limit: 64 * 1024,
            primaryTimeout: primaryTimeout
        )
        async let buildInfoDataTask = fetchMetadataWithFallback(
            tagName: tag,
            assetName: "build-info.json",
            limit: 256 * 1024,
            primaryTimeout: primaryTimeout
        )
        let sha256Data = try await sha256DataTask
        let releaseData = try await releaseDataTask
        let buildInfoData = try await buildInfoDataTask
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

        let maxAttempts = 2
        var lastError: any Error = NativeUpdateError.message("GitHub 更新下载失败")
        for attempt in 1...maxAttempts {
            try Task.checkCancellation()
            try? FileManager.default.removeItem(at: partURL)
            do {
                try await Self.performSingleDownload(
                    url: url,
                    expectedSize: offer.size,
                    partURL: partURL,
                    onProgress: onProgress
                )
                lastError = NativeUpdateError.message("")
                break
            } catch is CancellationError {
                throw CancellationError()
            } catch let error as DownloadAttemptError where !error.isRetryable {
                throw error.underlying
            } catch {
                lastError = error
                if attempt < maxAttempts {
                    try await Task.sleep(for: .milliseconds(600))
                    continue
                }
                throw error
            }
        }
        if case let err as DownloadAttemptError = lastError {
            throw err.underlying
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

    private func fetchReleaseListWithFallback() async throws -> (releases: [GitHubReleaseParser.ReleaseEntry], usedFallback: Bool) {
        var githubFailure: String
        do {
            let data = try await fetchSmallResource(url: endpoints.githubAPIURL, limit: 2 * 1024 * 1024, timeout: 8)
            let decoded = try JSONDecoder().decode([GitHubReleaseParser.ReleaseEntry].self, from: data)
            if !decoded.isEmpty {
                return (decoded, false)
            }
            githubFailure = "GitHub 返回空发布列表"
        } catch {
            githubFailure = error.localizedDescription
        }
        do {
            let data = try await fetchSmallResource(url: endpoints.fallbackFeedURL, limit: 2 * 1024 * 1024, timeout: 10)
            let decoded = try JSONDecoder().decode([GitHubReleaseParser.ReleaseEntry].self, from: data)
            guard !decoded.isEmpty else {
                throw NativeUpdateError.message("更新检查失败：GitHub 与独立镜像均返回空列表")
            }
            return (decoded, true)
        } catch {
            throw NativeUpdateError.message("更新检查失败：GitHub（\(githubFailure)）；独立站点（\(error.localizedDescription)）")
        }
    }

    private func fetchMetadataWithFallback(
        tagName: String,
        assetName: String,
        limit: Int,
        primaryTimeout: TimeInterval
    ) async throws -> Data {
        if let primary = endpoints.githubAssetURL(tagName: tagName, assetName: assetName),
           let data = try? await fetchSmallResource(url: primary, limit: limit, timeout: primaryTimeout) {
            return data
        }
        let fallback = endpoints.fallbackAssetURL(tagName: tagName, assetName: assetName)
        return try await fetchSmallResource(url: fallback, limit: limit, timeout: 10)
    }

    private func fetchSmallResource(url: URL, limit: Int, timeout: TimeInterval) async throws -> Data {
        if usesCustomFetcher {
            return try await fetchBytes(url, limit)
        }
        return try await Self.fetchBytesWithTimeout(url: url, limit: limit, timeout: timeout)
    }

    private static func defaultFetchBytes(url: URL, limit: Int) async throws -> Data {
        try await fetchBytesWithTimeout(url: url, limit: limit, timeout: 8)
    }

    private static func fetchBytesWithTimeout(url: URL, limit: Int, timeout: TimeInterval) async throws -> Data {
        guard url.scheme?.lowercased() == "https" else {
            throw NativeUpdateError.message("仅允许 HTTPS 更新请求")
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = timeout
        request.setValue("DeskFuse-update-check", forHTTPHeaderField: "User-Agent")
        if url.host?.lowercased() == "api.github.com" {
            request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        }
        let config = URLSessionConfiguration.ephemeral
        config.waitsForConnectivity = false
        config.timeoutIntervalForRequest = timeout
        config.timeoutIntervalForResource = max(timeout + 4, 10)
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw NativeUpdateError.message("更新服务器响应异常")
        }
        guard (200..<300).contains(http.statusCode) else {
            throw NativeUpdateError.message("更新服务器响应异常（HTTP \(http.statusCode)）")
        }
        guard let finalURL = http.url, finalURL.scheme?.lowercased() == "https" else {
            throw NativeUpdateError.message("更新请求重定向脱离 HTTPS")
        }
        guard data.count <= limit else {
            throw NativeUpdateError.message("更新响应超过大小限制")
        }
        return data
    }

    private struct DownloadAttemptError: Error {
        let underlying: any Error
        let isRetryable: Bool
    }

    private static func performSingleDownload(
        url: URL,
        expectedSize: UInt64,
        partURL: URL,
        onProgress: @escaping @Sendable (UInt64, UInt64) -> Void
    ) async throws {
        var request = URLRequest(url: url)
        request.setValue("DeskFuse-update-download", forHTTPHeaderField: "User-Agent")
        request.timeoutInterval = 30

        let config = URLSessionConfiguration.ephemeral
        config.waitsForConnectivity = false
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 600

        let delegate = PackageDownloadDelegate(
            expectedSize: expectedSize,
            destinationPartURL: partURL,
            onProgress: onProgress
        )
        let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }

        let task = session.downloadTask(with: request)
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                delegate.install(continuation: continuation, task: task)
                task.resume()
            }
        } onCancel: {
            task.cancel()
        }
    }

    private final class PackageDownloadDelegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
        private struct State {
            var continuation: CheckedContinuation<Void, any Error>?
            var task: URLSessionDownloadTask?
            var lastReported: UInt64 = 0
            var overrideError: DownloadAttemptError?
            var movedFile = false
        }

        private let expectedSize: UInt64
        private let destinationPartURL: URL
        private let onProgress: @Sendable (UInt64, UInt64) -> Void
        private let state = Mutex(State())

        init(
            expectedSize: UInt64,
            destinationPartURL: URL,
            onProgress: @escaping @Sendable (UInt64, UInt64) -> Void
        ) {
            self.expectedSize = expectedSize
            self.destinationPartURL = destinationPartURL
            self.onProgress = onProgress
        }

        func install(continuation: CheckedContinuation<Void, any Error>, task: URLSessionDownloadTask) {
            state.withLock {
                $0.continuation = continuation
                $0.task = task
            }
        }

        private func finish(with result: Result<Void, any Error>) {
            let continuation = state.withLock { s -> CheckedContinuation<Void, any Error>? in
                let c = s.continuation
                s.continuation = nil
                s.task = nil
                return c
            }
            continuation?.resume(with: result)
        }

        private func abort(task: URLSessionTask, error: NativeUpdateError, retryable: Bool) {
            state.withLock {
                if $0.overrideError == nil {
                    $0.overrideError = DownloadAttemptError(underlying: error, isRetryable: retryable)
                }
            }
            task.cancel()
        }

        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest,
            completionHandler: @escaping (URLRequest?) -> Void
        ) {
            guard request.url?.scheme?.lowercased() == "https" else {
                abort(task: task, error: .message("更新下载重定向脱离 HTTPS"), retryable: false)
                completionHandler(nil)
                return
            }
            completionHandler(request)
        }

        func urlSession(
            _ session: URLSession,
            downloadTask: URLSessionDownloadTask,
            didWriteData bytesWritten: Int64,
            totalBytesWritten: Int64,
            totalBytesExpectedToWrite: Int64
        ) {
            if totalBytesExpectedToWrite > 0, UInt64(totalBytesExpectedToWrite) > expectedSize {
                abort(task: downloadTask, error: .message("GitHub 更新包超过预期大小"), retryable: false)
                return
            }
            let received = UInt64(max(0, totalBytesWritten))
            if received > expectedSize {
                abort(task: downloadTask, error: .message("GitHub 更新包超过预期大小"), retryable: false)
                return
            }
            let shouldReport = state.withLock { s -> Bool in
                if received - s.lastReported >= 256 * 1024 || received == expectedSize {
                    s.lastReported = received
                    return true
                }
                return false
            }
            if shouldReport {
                onProgress(received, expectedSize)
            }
        }

        func urlSession(
            _ session: URLSession,
            downloadTask: URLSessionDownloadTask,
            didFinishDownloadingTo location: URL
        ) {
            guard let http = downloadTask.response as? HTTPURLResponse else {
                abort(task: downloadTask, error: .message("GitHub 更新下载失败（响应无效）"), retryable: true)
                return
            }
            guard (200..<300).contains(http.statusCode) else {
                let retryable = http.statusCode >= 500 || http.statusCode == 429
                abort(
                    task: downloadTask,
                    error: .message("GitHub 更新下载失败（HTTP \(http.statusCode)）"),
                    retryable: retryable
                )
                return
            }
            guard let finalURL = http.url, finalURL.scheme?.lowercased() == "https" else {
                abort(task: downloadTask, error: .message("更新下载重定向脱离 HTTPS"), retryable: false)
                return
            }
            do {
                try? FileManager.default.removeItem(at: destinationPartURL)
                try FileManager.default.moveItem(at: location, to: destinationPartURL)
                try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: destinationPartURL.path)
                state.withLock { $0.movedFile = true }
                onProgress(expectedSize, expectedSize)
            } catch {
                state.withLock {
                    if $0.overrideError == nil {
                        $0.overrideError = DownloadAttemptError(
                            underlying: NativeUpdateError.message("无法保存 GitHub 更新缓存文件：\(error.localizedDescription)"),
                            isRetryable: false
                        )
                    }
                }
            }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
            let (overrideError, movedFile) = state.withLock { ($0.overrideError, $0.movedFile) }
            if let overrideError {
                finish(with: .failure(overrideError))
                return
            }
            if let error {
                let nsError = error as NSError
                if nsError.domain == NSURLErrorDomain, nsError.code == NSURLErrorCancelled {
                    finish(with: .failure(CancellationError()))
                    return
                }
                finish(with: .failure(DownloadAttemptError(
                    underlying: NativeUpdateError.message("GitHub 更新下载失败：\(error.localizedDescription)"),
                    isRetryable: true
                )))
                return
            }
            guard movedFile else {
                finish(with: .failure(DownloadAttemptError(
                    underlying: NativeUpdateError.message("GitHub 更新包未完整写入缓存"),
                    isRetryable: true
                )))
                return
            }
            finish(with: .success(()))
        }
    }
}
