import CFNetwork
import Foundation

// MARK: - Unified Network Session Factory, Cross-Origin Redirect Sanitization & Error Classification

enum NetworkErrorKind: Equatable, Sendable {
    case cancelled
    case unauthorized
    case forbidden
    case notFound
    case rateLimited
    case serverError(Int)
    case atsOrTLS(String)
    case offline(String)
    case decoding(String)
    case other(Int?, String)
}

struct NetworkFailure: Error, Equatable, Sendable {
    let kind: NetworkErrorKind
    let userMessage: String
    let diagnosticCode: String?

    var isCancellation: Bool { kind == .cancelled }
}

/// Stateless `URLSessionTaskDelegate` that strips sensitive authentication headers whenever
/// an HTTP 30x redirect crosses origin boundaries or downgrades HTTPS -> HTTP.
final class RedirectSanitizingDelegate: NSObject, URLSessionTaskDelegate {
    static let shared = RedirectSanitizingDelegate()

    private static let sensitiveHeaderNames: Set<String> = [
        "x-emby-token",
        "x-emby-authorization",
        "authorization",
        "cookie",
        "proxy-authorization"
    ]

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        guard let targetURL = request.url else {
            completionHandler(request)
            return
        }
        let originURL = response.url ?? task.originalRequest?.url
        let crossOrigin = originURL.map { !NetworkSessionFactory.isSameOrigin($0, targetURL) } ?? true
        let insecureDowngrade = (originURL?.scheme?.lowercased() == "https") && (targetURL.scheme?.lowercased() == "http")

        if crossOrigin || insecureDowngrade {
            var sanitized = request
            if let existing = request.allHTTPHeaderFields {
                for key in existing.keys where Self.sensitiveHeaderNames.contains(key.lowercased()) {
                    sanitized.setValue(nil, forHTTPHeaderField: key)
                }
            }
            completionHandler(sanitized)
            return
        }
        completionHandler(request)
    }
}

enum NetworkSessionFactory {
    static func effectivePort(for url: URL) -> Int? {
        if let explicit = url.port { return explicit }
        switch url.scheme?.lowercased() {
        case "https": return 443
        case "http": return 80
        default: return nil
        }
    }

    static func isSameOrigin(_ lhs: URL, _ rhs: URL) -> Bool {
        guard let ls = lhs.scheme?.lowercased(),
              let rs = rhs.scheme?.lowercased(),
              let lh = lhs.host?.lowercased(),
              let rh = rhs.host?.lowercased() else {
            return false
        }
        return ls == rs && lh == rh && effectivePort(for: lhs) == effectivePort(for: rhs)
    }

    static func isLocalNetworkHost(_ rawHost: String) -> Bool {
        let host = rawHost.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if host == "localhost" || host == "127.0.0.1" || host == "::1" || host.hasSuffix(".local") {
            return true
        }
        let octets = host.split(separator: ".").compactMap { Int($0) }
        if octets.count == 4 && octets.allSatisfy({ (0...255).contains($0) }) {
            if octets[0] == 10 { return true }
            if octets[0] == 127 { return true }
            if octets[0] == 192 && octets[1] == 168 { return true }
            if octets[0] == 172 && (16...31).contains(octets[1]) { return true }
            if octets[0] == 169 && octets[1] == 254 { return true }
        }
        return false
    }

    /// Allows HTTPS universally, and HTTP only for local LAN hosts or an explicitly trusted server origin.
    static func isAllowedDownloadURL(_ url: URL, allowedOrigin: URL? = nil) -> Bool {
        guard let scheme = url.scheme?.lowercased(),
              let host = url.host, !host.isEmpty else {
            return false
        }
        if scheme == "https" { return true }
        if scheme == "http" {
            if isLocalNetworkHost(host) { return true }
            if let allowedOrigin, isSameOrigin(url, allowedOrigin) { return true }
        }
        return false
    }

    static func detectSystemProxy(for targetURL: URL) -> String? {
        guard let unmanagedSettings = CFNetworkCopySystemProxySettings() else { return nil }
        let settings = unmanagedSettings.takeRetainedValue()
        let unmanagedProxies = CFNetworkCopyProxiesForURL(targetURL as CFURL, settings)
        let proxies = unmanagedProxies.takeRetainedValue() as? [[String: Any]] ?? []

        for proxy in proxies {
            guard let pType = proxy[kCFProxyTypeKey as String] as? String else { continue }
            if pType == (kCFProxyTypeNone as String) {
                return nil
            }
            if pType == (kCFProxyTypeHTTP as String) || pType == (kCFProxyTypeHTTPS as String),
               let host = proxy[kCFProxyHostNameKey as String] as? String,
               let port = proxy[kCFProxyPortNumberKey as String] as? Int,
               !host.isEmpty, (1...65535).contains(port) {
                return "http://\(host):\(port)"
            }
        }
        return nil
    }

    static func makeDefaultSession(
        timeout: TimeInterval = 25,
        maxConnectionsPerHost: Int = 4,
        userAgent: String = ClientIdentity.userAgent,
        urlCache: URLCache? = nil,
        cachePolicy: URLRequest.CachePolicy = .useProtocolCachePolicy
    ) -> URLSession {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = timeout
        config.httpMaximumConnectionsPerHost = maxConnectionsPerHost
        config.requestCachePolicy = cachePolicy
        if let urlCache {
            config.urlCache = urlCache
        }
        config.httpAdditionalHeaders = [
            "User-Agent": userAgent
        ]
        return URLSession(configuration: config, delegate: RedirectSanitizingDelegate.shared, delegateQueue: nil)
    }

    static func makeEphemeralSession(
        timeout: TimeInterval = 10,
        resourceTimeout: TimeInterval = 18,
        maxConnectionsPerHost: Int = 4,
        userAgent: String = ClientIdentity.userAgent
    ) -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = timeout
        config.timeoutIntervalForResource = resourceTimeout
        config.httpMaximumConnectionsPerHost = maxConnectionsPerHost
        config.httpAdditionalHeaders = [
            "User-Agent": userAgent
        ]
        return URLSession(configuration: config, delegate: RedirectSanitizingDelegate.shared, delegateQueue: nil)
    }

    static func redactSensitiveTokens(in raw: String) -> String {
        guard !raw.isEmpty else { return raw }
        return raw
            .replacingOccurrences(of: "(?i)(api_key|token)=[^&\\s\"')]+", with: "$1=[REDACTED]", options: .regularExpression)
            .replacingOccurrences(of: "(?i)Token=\"[^\"]+\"", with: "Token=\"[REDACTED]\"", options: .regularExpression)
            .replacingOccurrences(of: "(?i)(X-Emby-Token|Authorization)\\s*[:=]\\s*[^,;\\n]+", with: "$1: [REDACTED]", options: .regularExpression)
    }

    static func classifyHTTPStatus(_ statusCode: Int) -> NetworkFailure {
        switch statusCode {
        case 401:
            return NetworkFailure(
                kind: .unauthorized,
                userMessage: "认证失败（HTTP 401）：请检查用户名与密码，或重新登录",
                diagnosticCode: "HTTP-401"
            )
        case 403:
            return NetworkFailure(
                kind: .forbidden,
                userMessage: "访问被拒绝（HTTP 403）：请检查账号权限或确认代理节点未触发限制",
                diagnosticCode: "HTTP-403"
            )
        case 404:
            return NetworkFailure(
                kind: .notFound,
                userMessage: "接口未找到（HTTP 404）：请检查服务器地址、端口或是否触发临时封禁",
                diagnosticCode: "HTTP-404"
            )
        case 429:
            return NetworkFailure(
                kind: .rateLimited,
                userMessage: "请求受限（HTTP 429 Emby Locked）：尝试过于频繁或超出并发设备上限，请稍后再试",
                diagnosticCode: "HTTP-429"
            )
        case 500...599:
            return NetworkFailure(
                kind: .serverError(statusCode),
                userMessage: "服务器暂时繁忙（HTTP \(statusCode)）：可稍后重试或切换备用线路",
                diagnosticCode: "HTTP-\(statusCode)"
            )
        default:
            return NetworkFailure(
                kind: .other(statusCode, "HTTP \(statusCode)"),
                userMessage: "请求失败（HTTP \(statusCode)）",
                diagnosticCode: "HTTP-\(statusCode)"
            )
        }
    }

    static func classifyError(_ error: Error, serverURL: URL? = nil) -> NetworkFailure {
        if error is CancellationError {
            return NetworkFailure(kind: .cancelled, userMessage: "", diagnosticCode: "CANCELLED")
        }
        let nsErr = error as NSError
        if nsErr.domain == NSURLErrorDomain {
            switch nsErr.code {
            case NSURLErrorCancelled:
                return NetworkFailure(kind: .cancelled, userMessage: "", diagnosticCode: "CANCELLED")
            case NSURLErrorAppTransportSecurityRequiresSecureConnection:
                return NetworkFailure(
                    kind: .atsOrTLS("ATS"),
                    userMessage: "公网地址需要使用 HTTPS（系统 ATS 拒绝明文 HTTP 连接）；仅局域网 IP 允许 HTTP",
                    diagnosticCode: "NSURL-\(nsErr.code)"
                )
            case NSURLErrorSecureConnectionFailed,
                 NSURLErrorServerCertificateHasBadDate,
                 NSURLErrorServerCertificateUntrusted,
                 NSURLErrorServerCertificateHasUnknownRoot,
                 NSURLErrorServerCertificateNotYetValid,
                 NSURLErrorClientCertificateRejected:
                return NetworkFailure(
                    kind: .atsOrTLS("TLS"),
                    userMessage: "TLS 安全证书校验失败，请检查服务器证书或代理配置",
                    diagnosticCode: "NSURL-\(nsErr.code)"
                )
            case NSURLErrorNotConnectedToInternet,
                 NSURLErrorNetworkConnectionLost,
                 NSURLErrorTimedOut,
                 NSURLErrorCannotFindHost,
                 NSURLErrorCannotConnectToHost,
                 NSURLErrorDNSLookupFailed:
                let clean = redactSensitiveTokens(in: error.localizedDescription)
                let hint = (serverURL?.scheme?.lowercased() == "http" && !(serverURL?.host.map(isLocalNetworkHost) ?? true))
                    ? "；如为公网服务器请改用 HTTPS"
                    : "（请检查网络或系统代理节点）"
                return NetworkFailure(
                    kind: .offline(clean),
                    userMessage: "网络连接失败：\(clean)\(hint)",
                    diagnosticCode: "NSURL-\(nsErr.code)"
                )
            default:
                break
            }
        }
        let clean = redactSensitiveTokens(in: error.localizedDescription)
        return NetworkFailure(
            kind: .other(nil, clean),
            userMessage: "请求失败：\(clean)",
            diagnosticCode: "\(nsErr.domain)-\(nsErr.code)"
        )
    }
}
