import Darwin
import Foundation
import Security
import XCTest
@testable import Lutra

// MARK: - Isolated Test Sandbox (Zero Real UserDefaults / Keychain / Disk Access)

final class IsolatedTestSandbox {
    let suiteName: String
    let defaults: UserDefaults
    let rootDir: URL
    let snapshotDir: URL
    let subtitleDir: URL
    let subtitleTempDir: URL
    let credentialStore: MockCredentialStore

    init(name: String = UUID().uuidString) throws {
        self.suiteName = "com.local.lutra.tests.\(name).\(UUID().uuidString)"
        guard let ud = UserDefaults(suiteName: suiteName) else {
            throw NSError(domain: "LutraTests", code: 1, userInfo: [NSLocalizedDescriptionKey: "Failed to create isolated UserDefaults suite"])
        }
        ud.removePersistentDomain(forName: suiteName)
        self.defaults = ud
        self.rootDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("LutraTests_\(UUID().uuidString)", isDirectory: true)
        self.snapshotDir = rootDir.appendingPathComponent("Snapshots", isDirectory: true)
        self.subtitleDir = rootDir.appendingPathComponent("Subtitles", isDirectory: true)
        self.subtitleTempDir = rootDir.appendingPathComponent("SubtitlesTemp", isDirectory: true)
        try FileManager.default.createDirectory(at: snapshotDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: subtitleDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: subtitleTempDir, withIntermediateDirectories: true)
        self.credentialStore = MockCredentialStore()
    }

    @MainActor
    func makeEmbyService(
        protocolClasses: [AnyClass]? = nil,
        autoRestore: Bool = true
    ) -> EmbyService {
        let imgPipeline = ImagePipeline(proxy: nil)
        let subService = OnlineSubtitleService(
            rootDirectory: subtitleDir,
            tempUTF8RootDirectory: subtitleTempDir,
            credentialStore: credentialStore,
            proxy: nil
        )
        let seriesMemory = SeriesPlaybackMemoryStore(defaults: defaults)
        return EmbyService(
            defaults: defaults,
            credentialStore: credentialStore,
            snapshotDirectory: snapshotDir,
            protocolClasses: protocolClasses,
            imagePipeline: imgPipeline,
            subtitleService: subService,
            seriesMemory: seriesMemory,
            autoRestore: autoRestore
        )
    }

    func cleanup() {
        defaults.removePersistentDomain(forName: suiteName)
        try? FileManager.default.removeItem(at: rootDir)
    }
}

// MARK: - Mock Keychain Credential Store

final class MockCredentialStore: CredentialStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var tokens: [String: String] = [:]
    var saveStatusOverride: ((String) -> OSStatus?)?
    var readResultOverride: ((String) -> KeychainReadResult?)?
    var deleteStatusOverride: ((String) -> OSStatus?)?
    private(set) var savedAccounts: [String] = []
    private(set) var deletedAccounts: [String] = []

    func saveToken(_ token: String, for account: String) -> OSStatus {
        lock.lock()
        defer { lock.unlock() }
        if let override = saveStatusOverride?(account) {
            return override
        }
        tokens[account] = token
        savedAccounts.append(account)
        return errSecSuccess
    }

    func readTokenResult(for account: String) -> KeychainReadResult {
        lock.lock()
        defer { lock.unlock() }
        if let override = readResultOverride?(account) {
            return override
        }
        if let token = tokens[account] {
            return .found(token)
        }
        return .notFound
    }

    func deleteToken(for account: String) -> OSStatus {
        lock.lock()
        defer { lock.unlock() }
        if let override = deleteStatusOverride?(account) {
            return override
        }
        tokens.removeValue(forKey: account)
        deletedAccounts.append(account)
        return errSecSuccess
    }

    func seedToken(_ token: String, for account: String) {
        lock.lock()
        defer { lock.unlock() }
        tokens[account] = token
    }

    func storedToken(for account: String) -> String? {
        lock.lock()
        defer { lock.unlock() }
        return tokens[account]
    }
}

// MARK: - Controllable Ordered Mock URLProtocol

final class OrderedMockURLProtocol: URLProtocol {
    typealias Handler = @Sendable (URLRequest) -> (HTTPURLResponse, Data)

    private static let lock = NSLock()
    private static var handler: Handler?
    private static var recordedRequests: [URLRequest] = []

    static func reset(handler: Handler? = nil) {
        lock.lock()
        self.handler = handler
        self.recordedRequests = []
        lock.unlock()
    }

    static func snapshotRecordedRequests() -> [URLRequest] {
        lock.lock()
        defer { lock.unlock() }
        return recordedRequests
    }

    override class func canInit(with request: URLRequest) -> Bool {
        true
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        let currentHandler: Handler? = {
            Self.lock.lock()
            defer { Self.lock.unlock() }
            Self.recordedRequests.append(request)
            return Self.handler
        }()

        DispatchQueue.global(qos: .userInitiated).async {
            guard let currentHandler else {
                self.client?.urlProtocol(
                    self,
                    didFailWithError: NSError(domain: "OrderedMockURLProtocol", code: -1)
                )
                return
            }
            let (response, data) = currentHandler(self.request)
            self.client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            self.client?.urlProtocol(self, didLoad: data)
            self.client?.urlProtocolDidFinishLoading(self)
        }
    }

    override func stopLoading() {}
}

// MARK: - Real Local Socket HTTP / HTTPS CONNECT Proxy Server for NetworkTests

final class LocalTestProxyServer {
    struct ObservedRequest: Equatable {
        let method: String
        let target: String
    }

    private let lock = NSLock()
    private var listenFD: Int32 = -1
    private var isRunning = false
    private var requests: [ObservedRequest] = []
    private let queue = DispatchQueue(label: "com.local.lutra.tests.proxy", attributes: .concurrent)

    private(set) var port: UInt16 = 0

    func start() throws {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw NSError(domain: "LocalTestProxyServer", code: Int(errno))
        }
        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = in_port_t(0)
        let loopback = ["127", "0", "0", "1"].joined(separator: ".")
        addr.sin_addr = in_addr(s_addr: inet_addr(loopback))

        let bindRes = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindRes == 0 else {
            close(fd)
            throw NSError(domain: "LocalTestProxyServer", code: Int(errno))
        }

        guard Darwin.listen(fd, 32) == 0 else {
            close(fd)
            throw NSError(domain: "LocalTestProxyServer", code: Int(errno))
        }

        var boundAddr = sockaddr_in()
        var boundLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        withUnsafeMutablePointer(to: &boundAddr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                _ = getsockname(fd, $0, &boundLen)
            }
        }
        self.port = UInt16(bigEndian: boundAddr.sin_port)
        self.listenFD = fd
        self.isRunning = true

        queue.async { [weak self] in
            self?.acceptLoop()
        }
    }

    func stop() {
        lock.lock()
        isRunning = false
        let fd = listenFD
        listenFD = -1
        lock.unlock()
        if fd >= 0 {
            Darwin.shutdown(fd, SHUT_RDWR)
            Darwin.close(fd)
        }
    }

    func observedRequests() -> [ObservedRequest] {
        lock.lock()
        defer { lock.unlock() }
        return requests
    }

    func clearObservedRequests() {
        lock.lock()
        defer { lock.unlock() }
        requests.removeAll()
    }

    private func acceptLoop() {
        while true {
            lock.lock()
            let active = isRunning
            let fd = listenFD
            lock.unlock()
            guard active, fd >= 0 else { break }

            var clientAddr = sockaddr_in()
            var clientLen = socklen_t(MemoryLayout<sockaddr_in>.size)
            let clientFD = withUnsafeMutablePointer(to: &clientAddr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.accept(fd, $0, &clientLen)
                }
            }
            if clientFD < 0 {
                continue
            }
            queue.async { [weak self] in
                self?.handleClient(clientFD)
            }
        }
    }

    private func handleClient(_ clientFD: Int32) {
        defer { Darwin.close(clientFD) }
        var buffer = [UInt8](repeating: 0, count: 4096)
        let n = Darwin.recv(clientFD, &buffer, buffer.count, 0)
        guard n > 0 else { return }
        let raw = String(decoding: buffer[0..<n], as: UTF8.self)
        let firstLine = raw.components(separatedBy: "\r\n").first ?? ""
        let parts = firstLine.split(separator: " ")
        guard parts.count >= 2 else { return }
        let method = String(parts[0])
        let target = String(parts[1])

        lock.lock()
        requests.append(ObservedRequest(method: method, target: target))
        lock.unlock()

        if method == "CONNECT" {
            if target.hasSuffix(":80") {
                let established = "HTTP/1.1 200 Connection Established\r\n\r\n"
                _ = established.withCString { Darwin.send(clientFD, $0, strlen($0), 0) }

                var innerBuf = [UInt8](repeating: 0, count: 4096)
                let innerN = Darwin.recv(clientFD, &innerBuf, innerBuf.count, 0)
                if innerN > 0 {
                    let innerRaw = String(decoding: innerBuf[0..<innerN], as: UTF8.self)
                    let innerFirstLine = innerRaw.components(separatedBy: "\r\n").first ?? ""
                    let innerParts = innerFirstLine.split(separator: " ")
                    if innerParts.count >= 2 {
                        lock.lock()
                        requests.append(ObservedRequest(method: String(innerParts[0]), target: "\(target)\(innerParts[1])"))
                        lock.unlock()
                    }
                    let body = "PROXY_HTTP_OK:\(target)"
                    let resp = "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
                    _ = resp.withCString { Darwin.send(clientFD, $0, strlen($0), 0) }
                }
            } else {
                // Return 502 after recording CONNECT :443 so URLSession immediately finishes without needing external TLS certs
                let resp = "HTTP/1.1 502 Proxy Observed Connect\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                _ = resp.withCString { Darwin.send(clientFD, $0, strlen($0), 0) }
            }
        } else {
            let body = "PROXY_HTTP_OK:\(target)"
            let resp = "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
            _ = resp.withCString { Darwin.send(clientFD, $0, strlen($0), 0) }
        }
    }

    deinit {
        stop()
    }
}

// MARK: - Non-Blocking Async Signal for @MainActor Concurrency Tests

actor AsyncSignal {
    private var signaled = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func signal() {
        signaled = true
        let pending = waiters
        waiters.removeAll()
        for w in pending {
            w.resume()
        }
    }

    func wait() async {
        if signaled { return }
        await withCheckedContinuation { cont in
            waiters.append(cont)
        }
    }
}
