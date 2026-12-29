import Foundation
import Network

// MARK: - Unified Client Identity, Proxy Endpoint Parsing & URLSession Factory

enum NetworkPurpose: String, CaseIterable, Sendable {
    case api
    case image
    case subtitle
    case bif
    case metadata
}

enum ProxyEndpointError: LocalizedError, Equatable, Sendable {
    case unsupportedScheme(String)
    case authenticationNotSupported
    case pathOrQueryNotSupported
    case invalidHost
    case missingOrInvalidPort

    var errorDescription: String? {
        switch self {
        case .unsupportedScheme(let s):
            return "不支持的代理协议「\(s)」，首版仅支持 HTTP 代理（host:port）"
        case .authenticationNotSupported:
            return "暂不支持带用户名或密码的代理地址"
        case .pathOrQueryNotSupported:
            return "代理地址不能包含路径、查询参数或锚点"
        case .invalidHost:
            return "代理主机名无效（IPv6 地址请使用方括号，如 [::1]:7890）"
        case .missingOrInvalidPort:
            return "代理端口无效，请填写 1…65535 范围内的端口号"
        }
    }
}

struct ProxyEndpoint: Equatable, Sendable {
    let host: String
    let port: UInt16

    var isIPv6Literal: Bool {
        host.contains(":")
    }

    var displayURL: String {
        let scheme = "http://"
        return isIPv6Literal ? "\(scheme)[\(host)]:\(port)" : "\(scheme)\(host):\(port)"
    }

    /// Parses an HTTP proxy endpoint (used to proxy both HTTP and HTTPS target requests via HTTP CONNECT).
    /// Empty or whitespace-only input returns `nil` (restores system default).
    static func parse(_ raw: String) throws -> ProxyEndpoint? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        // Reject whitespace or control chars anywhere inside input.
        if trimmed.unicodeScalars.contains(where: { CharacterSet.whitespacesAndNewlines.contains($0) || $0.value < 0x20 }) {
            throw ProxyEndpointError.invalidHost
        }

        let schemeSep = "://"
        let authorityAndRest: String
        if let schemeRange = trimmed.range(of: schemeSep) {
            let scheme = String(trimmed[..<schemeRange.lowerBound]).lowercased()
            guard scheme == "http" else {
                throw ProxyEndpointError.unsupportedScheme(scheme)
            }
            authorityAndRest = String(trimmed[schemeRange.upperBound...])
        } else {
            if let colonIdx = trimmed.firstIndex(of: ":"), !trimmed.hasPrefix("[") {
                let prefix = String(trimmed[..<colonIdx]).lowercased()
                if ["https", "socks", "socks4", "socks5", "socks5h", "ftp", "ws", "wss"].contains(prefix) {
                    throw ProxyEndpointError.unsupportedScheme(prefix)
                }
            }
            authorityAndRest = trimmed
        }

        guard !authorityAndRest.isEmpty else {
            throw ProxyEndpointError.invalidHost
        }

        if authorityAndRest.contains("?") || authorityAndRest.contains("#") {
            throw ProxyEndpointError.pathOrQueryNotSupported
        }

        let authority: String
        if let slashIdx = authorityAndRest.firstIndex(of: "/") {
            let rest = String(authorityAndRest[slashIdx...])
            guard rest == "/" else {
                throw ProxyEndpointError.pathOrQueryNotSupported
            }
            authority = String(authorityAndRest[..<slashIdx])
        } else {
            authority = authorityAndRest
        }

        if authority.contains("@") {
            throw ProxyEndpointError.authenticationNotSupported
        }

        let hostStr: String
        let portStr: String

        if authority.hasPrefix("[") {
            guard let closeIdx = authority.firstIndex(of: "]") else {
                throw ProxyEndpointError.invalidHost
            }
            let inner = String(authority[authority.index(after: authority.startIndex)..<closeIdx])
            guard !inner.isEmpty, IPv6Address(inner) != nil else {
                throw ProxyEndpointError.invalidHost
            }
            let afterBracket = authority[authority.index(after: closeIdx)...]
            guard afterBracket.hasPrefix(":") else {
                throw ProxyEndpointError.missingOrInvalidPort
            }
            hostStr = inner
            portStr = String(afterBracket.dropFirst())
        } else {
            if authority.contains("]") || authority.contains("[") {
                throw ProxyEndpointError.invalidHost
            }
            let colonCount = authority.filter { $0 == ":" }.count
            guard colonCount == 1, let colonIdx = authority.lastIndex(of: ":") else {
                if colonCount > 1 {
                    throw ProxyEndpointError.invalidHost
                }
                throw ProxyEndpointError.missingOrInvalidPort
            }
            hostStr = String(authority[..<colonIdx])
            portStr = String(authority[authority.index(after: colonIdx)...])
            guard Self.isValidHostNameOrIPv4(hostStr) else {
                throw ProxyEndpointError.invalidHost
            }
        }

        guard !portStr.isEmpty,
              portStr.allSatisfy({ $0.isASCII && $0.isNumber }),
              let portInt = Int(portStr),
              (1...65535).contains(portInt),
              let port = UInt16(exactly: portInt) else {
            throw ProxyEndpointError.missingOrInvalidPort
        }

        return ProxyEndpoint(host: hostStr, port: port)
    }

    private static func isValidHostNameOrIPv4(_ host: String) -> Bool {
        guard !host.isEmpty, host.count <= 253 else { return false }
        if IPv4Address(host) != nil { return true }
        if host.allSatisfy({ ($0.isASCII && $0.isNumber) || $0 == "." }) {
            return false
        }
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        guard !labels.isEmpty else { return false }
        for label in labels {
            guard !label.isEmpty, label.count <= 63 else { return false }
            guard !label.hasPrefix("-"), !label.hasSuffix("-") else { return false }
            let ok = label.unicodeScalars.allSatisfy { scalar in
                (scalar.value >= 0x30 && scalar.value <= 0x39) ||
                (scalar.value >= 0x41 && scalar.value <= 0x5A) ||
                (scalar.value >= 0x61 && scalar.value <= 0x7A) ||
                scalar.value == 0x2D
            }
            if !ok { return false }
        }
        return true
    }
}

struct NetworkSessionFactory {
    static let manualProxyStorageKey = "lutra_tv_manual_proxy_url"

    static func loadSavedProxy(from defaults: UserDefaults = .standard) -> ProxyEndpoint? {
        guard let raw = defaults.string(forKey: manualProxyStorageKey) else { return nil }
        return try? ProxyEndpoint.parse(raw)
    }

    @discardableResult
    static func saveProxyRaw(_ raw: String, to defaults: UserDefaults = .standard) throws -> ProxyEndpoint? {
        let parsed = try ProxyEndpoint.parse(raw)
        if let parsed {
            defaults.set(parsed.displayURL, forKey: manualProxyStorageKey)
        } else {
            defaults.removeObject(forKey: manualProxyStorageKey)
        }
        return parsed
    }

    static func makeConfiguration(
        _ purpose: NetworkPurpose,
        proxy: ProxyEndpoint?,
        urlCache: URLCache? = nil,
        protocolClasses: [AnyClass]? = nil
    ) throws -> URLSessionConfiguration {
        let config: URLSessionConfiguration
        switch purpose {
        case .api:
            config = URLSessionConfiguration.default
            config.timeoutIntervalForRequest = 25
            config.httpMaximumConnectionsPerHost = 4
            config.httpAdditionalHeaders = [
                "User-Agent": ClientIdentity.userAgent
            ]
        case .image:
            config = URLSessionConfiguration.default
            if let urlCache {
                config.urlCache = urlCache
            }
            config.requestCachePolicy = .returnCacheDataElseLoad
            config.timeoutIntervalForRequest = 20
            config.httpMaximumConnectionsPerHost = 6
            config.httpAdditionalHeaders = [
                "User-Agent": ClientIdentity.userAgent
            ]
        case .subtitle:
            config = URLSessionConfiguration.ephemeral
            config.timeoutIntervalForRequest = 10
            config.timeoutIntervalForResource = 18
        case .bif:
            config = URLSessionConfiguration.ephemeral
            config.timeoutIntervalForRequest = 8
            config.timeoutIntervalForResource = 18
            config.httpMaximumConnectionsPerHost = 2
        case .metadata:
            config = URLSessionConfiguration.ephemeral
            config.timeoutIntervalForRequest = 6
            config.timeoutIntervalForResource = 12
            config.httpAdditionalHeaders = [
                "User-Agent": ClientIdentity.userAgent
            ]
        }

        if let protocolClasses {
            config.protocolClasses = protocolClasses
        }

        if let proxy {
            guard let nwPort = NWEndpoint.Port(rawValue: proxy.port) else {
                throw ProxyEndpointError.missingOrInvalidPort
            }
            let endpoint = NWEndpoint.hostPort(
                host: NWEndpoint.Host(proxy.host),
                port: nwPort
            )
            let proxyConfig = ProxyConfiguration(httpCONNECTProxy: endpoint, tlsOptions: nil)
            config.proxyConfigurations = [proxyConfig]
        } else {
            config.proxyConfigurations = []
        }

        return config
    }

    static func make(
        _ purpose: NetworkPurpose,
        proxy: ProxyEndpoint?,
        urlCache: URLCache? = nil,
        delegate: URLSessionDelegate? = nil,
        protocolClasses: [AnyClass]? = nil
    ) throws -> URLSession {
        let config = try makeConfiguration(
            purpose,
            proxy: proxy,
            urlCache: urlCache,
            protocolClasses: protocolClasses
        )
        return URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
    }
}
