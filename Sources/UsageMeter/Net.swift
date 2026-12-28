import Foundation

private final class UsageRedirectPolicy: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        // 只有相同 HTTPS 來源可以接收原請求的標頭或表單。
        guard let from = task.originalRequest?.url, let to = request.url,
              Net.allowsRedirect(from: from, to: to) else { completionHandler(nil); return }
        completionHandler(request)
    }
}

enum Net {
    static func allowsRedirect(from: URL, to: URL) -> Bool {
        from.scheme?.lowercased() == "https" && to.scheme?.lowercased() == "https"
            && from.host != nil && from.host?.lowercased() == to.host?.lowercased()
            && (from.port ?? 443) == (to.port ?? 443) && to.user == nil && to.password == nil
    }

    static func privateConfiguration() -> URLSessionConfiguration {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.urlCredentialStorage = nil
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        return config
    }

    private static let session = URLSession(configuration: privateConfiguration(),
                                            delegate: UsageRedirectPolicy(), delegateQueue: nil)

    /// 非同步 GET,回傳 (狀態碼, body)。
    static func get(_ urlString: String, headers: [String: String]) async throws -> (Int, Data) {
        try await send(urlString, method: "GET", headers: headers, body: nil)
    }

    /// 非同步 POST(JSON),回傳 (狀態碼, body)。
    static func postJSON(_ urlString: String, headers: [String: String], body: [String: Any]) async throws -> (Int, Data) {
        var h = headers
        h["Content-Type"] = "application/json"
        let data = try JSONSerialization.data(withJSONObject: body)
        return try await send(urlString, method: "POST", headers: h, body: data)
    }

    /// 非同步 POST(x-www-form-urlencoded)。
    static func postForm(_ urlString: String, form: [String: String]) async throws -> (Int, Data) {
        var comps = URLComponents()
        comps.queryItems = form.map { URLQueryItem(name: $0.key, value: $0.value) }
        let body = (comps.percentEncodedQuery ?? "").data(using: .utf8)
        return try await send(urlString, method: "POST",
                              headers: ["Content-Type": "application/x-www-form-urlencoded"], body: body)
    }

    private static func send(_ urlString: String, method: String, headers: [String: String], body: Data?) async throws -> (Int, Data) {
        guard let url = URL(string: urlString) else { throw ProviderError.parse("URL 無效") }
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.timeoutInterval = 25
        req.httpBody = body
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        let perfID = PerfMetrics.begin("NetworkRequest")
        defer { PerfMetrics.end("NetworkRequest", perfID) }
        let (data, resp) = try await session.data(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? -1
        return (code, data)
    }
}

extension Date {
    private static let isoLock = NSLock()
    private static let isoFractionalFormatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
    private static let isoStandardFormatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    /// 解析 ISO8601(含或不含小數秒)字串（執行緒安全快取）。
    static func fromISO(_ s: String?) -> Date? {
        guard let s, !s.isEmpty else { return nil }
        isoLock.lock()
        defer { isoLock.unlock() }
        if let d = isoFractionalFormatter.date(from: s) { return d }
        return isoStandardFormatter.date(from: s)
    }

    /// 產生 ISO8601 字串（執行緒安全快取）。
    static func toISOString(_ date: Date, fractional: Bool = true) -> String {
        isoLock.lock()
        defer { isoLock.unlock() }
        return (fractional ? isoFractionalFormatter : isoStandardFormatter).string(from: date)
    }
}
