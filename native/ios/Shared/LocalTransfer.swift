import Foundation

/// A QR code is a temporary grant for exactly one desktop, never a pairing record.
struct MobileLink: Sendable {
    enum Desktop: String, Sendable { case mac = "Mac", windows = "Windows" }

    let desktop: Desktop
    let address: String
    let token: String
    var origin: String { "http://\(address)" }

    init(_ input: String) throws {
        let value = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard value.utf8.count < 128, let parts = URLComponents(string: value),
              let host = parts.host, let port = parts.port, (1...65535).contains(port),
              Self.isPrivate(host) else { throw QuickShareError.invalidCode }

        // Rebuild the entire string so credentials, extra paths and other URL forms cannot slip in.
        address = "\(host):\(port)"
        if let query = parts.query, query.hasPrefix("t=") {
            desktop = .mac
            token = String(query.dropFirst(2))
            guard token.count == 32, value == "http://\(address)/?t=\(token)" else {
                throw QuickShareError.invalidCode
            }
        } else if let fragment = parts.fragment {
            desktop = .windows
            token = fragment
            guard token.count == 48, value == "http://\(address)/#\(token)" else {
                throw QuickShareError.invalidCode
            }
        } else {
            throw QuickShareError.invalidCode
        }
        guard token.allSatisfy({ $0.isASCII && $0.isHexDigit }) else { throw QuickShareError.invalidCode }
    }

    static func isPrivate(_ host: String) -> Bool {
        let octets = host.split(separator: ".", omittingEmptySubsequences: false).compactMap { UInt8($0) }
        guard octets.count == 4, octets.map({ String($0) }).joined(separator: ".") == host else { return false }
        return octets[0] == 10 || (octets[0] == 172 && (16...31).contains(octets[1]))
            || (octets[0] == 192 && octets[1] == 168)
    }
}

enum QuickShareError: LocalizedError, Equatable {
    case invalidCode, expired, unexpected, noConnection, fileSize, invalidFile, windowsBusy, rejected, textSize
    case photoFormat, photoDimensions, largeReply, failedUpload

    var errorDescription: String? {
        switch self {
        case .invalidCode: "请使用电脑上「局域网传输」里的 DeskFuse 快传二维码或完整链接。"
        case .expired: "快传链接已失效。请在电脑上重新生成二维码并扫码连接。"
        case .unexpected: "电脑返回的内容不完整或不受支持，请刷新后重试。"
        case .noConnection: "连接失败。请检查本地网络权限、Wi-Fi 和电脑上的快传开关。"
        case .fileSize: "请选择非空且不超过 64 MiB 的文件或照片。"
        case .invalidFile: "无法读取文件，请先下载到本机并重新选择。"
        case .windowsBusy: "请先在 Windows 上保存或丢弃上一条内容，然后重试。"
        case .rejected: "电脑未接受这项内容，请检查大小和格式后重试。"
        case .textSize: "文字超出电脑接收上限，请分段发送。"
        case .photoFormat: "无法读取照片，请重新选择或换成 JPEG、PNG 格式。"
        case .photoDimensions: "Mac 最多接收 4000 万像素的照片，单边不能超过 32768 像素。"
        case .largeReply: "这项内容太大，请在电脑上选择较小的内容。"
        case .failedUpload: "未收到发送结果。重试前请先检查电脑是否已收到。"
        }
    }
}

/// Bounded, in-memory HTTP exchange. Only the serial URLSession delegate queue mutates the buffer.
private final class ReplyCollector: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    let limit: Int
    let output: AsyncThrowingStream<Data, Error>.Continuation
    private var buffer = Data()

    init(limit: Int, output: AsyncThrowingStream<Data, Error>.Continuation) {
        self.limit = limit
        self.output = output
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        // Mac's 303 is consumed here; never send a credential or a body to a redirect target.
        completionHandler(nil)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        completionHandler(.cancelAuthenticationChallenge, nil)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard data.count <= limit - buffer.count else {
            output.finish(throwing: QuickShareError.largeReply)
            dataTask.cancel()
            return
        }
        buffer.append(data)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error {
            output.finish(throwing: error)
        } else {
            output.yield(buffer)
            output.finish()
        }
    }
}

struct LocalReply: Sendable {
    let response: HTTPURLResponse
    let data: Data

    static func load(_ request: URLRequest, limit: Int = 4 << 20, upload: URL? = nil) async throws -> LocalReply {
        try Task.checkCancellation()
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.urlCache = nil
        config.urlCredentialStorage = nil
        config.allowsCellularAccess = false
        config.timeoutIntervalForRequest = 25
        config.timeoutIntervalForResource = 120
        let (stream, output) = AsyncThrowingStream<Data, Error>.makeStream()
        let collector = ReplyCollector(limit: limit, output: output)
        let session = URLSession(configuration: config, delegate: collector, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let task: URLSessionTask
        if let upload {
            task = session.uploadTask(with: request, fromFile: upload)
        } else {
            task = session.dataTask(with: request)
        }
        try Task.checkCancellation()
        task.resume()
        do {
            for try await data in stream {
                try Task.checkCancellation()
                guard let http = task.response as? HTTPURLResponse else { throw QuickShareError.unexpected }
                switch http.statusCode {
                case 401, 403: throw QuickShareError.expired
                case 400, 413, 415, 422: throw QuickShareError.rejected
                case 200, 204, 303, 409: return LocalReply(response: http, data: data)
                default: throw QuickShareError.unexpected
                }
            }
        } catch is URLError {
            try Task.checkCancellation()
            throw request.httpMethod == "POST" ? QuickShareError.failedUpload : QuickShareError.noConnection
        }
        throw CancellationError()
    }

    func decode<T: Decodable>(_ type: T.Type) throws -> T {
        guard response.statusCode == 200, let value = try? JSONDecoder().decode(type, from: data) else {
            throw QuickShareError.unexpected
        }
        return value
    }
}
