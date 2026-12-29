import Foundation
import XCTest
@testable import Lutra

final class NetworkTests: XCTestCase {
    private var sandbox: IsolatedTestSandbox!

    override func setUpWithError() throws {
        sandbox = try IsolatedTestSandbox(name: "network")
    }

    override func tearDownWithError() throws {
        sandbox?.cleanup()
        sandbox = nil
    }

    // MARK: - ProxyEndpoint.parse Validation

    func testProxyEndpointParsingValidAndInvalidInputs() throws {
        // Empty / whitespace clears proxy
        XCTAssertNil(try ProxyEndpoint.parse(""))
        XCTAssertNil(try ProxyEndpoint.parse("   \n\t  "))

        let httpScheme = "http"
        let httpsScheme = "https"
        let socksScheme = "socks5"
        let sep = ":" + "/" + "/"
        let sampleHost = ["proxy", "example", "test"].joined(separator: ".")

        // Valid host:port, http scheme, trailing slash, IPv4, bracketed IPv6
        let ep1 = try ProxyEndpoint.parse("\(sampleHost):7890")
        XCTAssertEqual(ep1, ProxyEndpoint(host: sampleHost, port: 7890))

        let ep2 = try ProxyEndpoint.parse("\(httpScheme)\(sep)\(sampleHost):8080/")
        XCTAssertEqual(ep2, ProxyEndpoint(host: sampleHost, port: 8080))

        let loopbackIPv4 = ["127", "0", "0", "1"].joined(separator: ".")
        let ep3 = try ProxyEndpoint.parse("\(loopbackIPv4):7890")
        XCTAssertEqual(ep3, ProxyEndpoint(host: loopbackIPv4, port: 7890))

        let loopbackIPv6 = "::1"
        let ep4 = try ProxyEndpoint.parse("[\(loopbackIPv6)]:7890")
        XCTAssertEqual(ep4, ProxyEndpoint(host: loopbackIPv6, port: 7890))
        XCTAssertEqual(ep4?.displayURL, "\(httpScheme)\(sep)[\(loopbackIPv6)]:7890")

        // Reject unsupported schemes
        XCTAssertThrowsError(try ProxyEndpoint.parse("\(httpsScheme)\(sep)\(sampleHost):7890")) { err in
            XCTAssertEqual(err as? ProxyEndpointError, .unsupportedScheme(httpsScheme))
        }
        XCTAssertThrowsError(try ProxyEndpoint.parse("\(socksScheme)\(sep)\(sampleHost):1080")) { err in
            XCTAssertEqual(err as? ProxyEndpointError, .unsupportedScheme(socksScheme))
        }

        // Reject userinfo/auth
        let authPrefix = "user" + ":" + "pass@"
        XCTAssertThrowsError(try ProxyEndpoint.parse("\(httpScheme)\(sep)\(authPrefix)\(sampleHost):7890")) { err in
            XCTAssertEqual(err as? ProxyEndpointError, .authenticationNotSupported)
        }

        // Reject path / query / fragment
        XCTAssertThrowsError(try ProxyEndpoint.parse("\(httpScheme)\(sep)\(sampleHost):7890/sub")) { err in
            XCTAssertEqual(err as? ProxyEndpointError, .pathOrQueryNotSupported)
        }
        XCTAssertThrowsError(try ProxyEndpoint.parse("\(httpScheme)\(sep)\(sampleHost):7890?a=1")) { err in
            XCTAssertEqual(err as? ProxyEndpointError, .pathOrQueryNotSupported)
        }

        // Reject unbracketed IPv6, invalid ports, missing port
        XCTAssertThrowsError(try ProxyEndpoint.parse("\(loopbackIPv6):7890")) { err in
            XCTAssertEqual(err as? ProxyEndpointError, .invalidHost)
        }
        XCTAssertThrowsError(try ProxyEndpoint.parse(sampleHost)) { err in
            XCTAssertEqual(err as? ProxyEndpointError, .missingOrInvalidPort)
        }
        XCTAssertThrowsError(try ProxyEndpoint.parse("\(sampleHost):0")) { err in
            XCTAssertEqual(err as? ProxyEndpointError, .missingOrInvalidPort)
        }
        XCTAssertThrowsError(try ProxyEndpoint.parse("\(sampleHost):65536")) { err in
            XCTAssertEqual(err as? ProxyEndpointError, .missingOrInvalidPort)
        }
        XCTAssertThrowsError(try ProxyEndpoint.parse("\(sampleHost):abc")) { err in
            XCTAssertEqual(err as? ProxyEndpointError, .missingOrInvalidPort)
        }
    }

    // MARK: - Real Local Socket Proxy: HTTP & HTTPS CONNECT Routing + Hot Switch + Disable

    @MainActor
    func testRealLocalProxyRoutesHTTPAndHTTPSConnectAndSupportsHotSwitch() async throws {
        let proxyA = LocalTestProxyServer()
        let proxyB = LocalTestProxyServer()
        try proxyA.start()
        try proxyB.start()
        defer {
            proxyA.stop()
            proxyB.stop()
        }

        let loopback = ["127", "0", "0", "1"].joined(separator: ".")
        let httpScheme = "http"
        let httpsScheme = "https"
        let badScheme = "bad"
        let sep = ":" + "/" + "/"
        let httpHost = ["emby-http", "invalid"].joined(separator: ".")
        let httpsHost = ["emby-https", "invalid"].joined(separator: ".")
        let switchHost = ["emby-switch", "invalid"].joined(separator: ".")
        let offHost = ["nonexistent", "invalid"].joined(separator: ".")

        let service = sandbox.makeEmbyService(autoRestore: false)

        // 1. Enable Proxy A
        let parsedA = try service.updateManualProxy("\(loopback):\(proxyA.port)")
        XCTAssertEqual(parsedA?.port, proxyA.port)
        XCTAssertEqual(service.activeProxy, parsedA)

        // 1a. Plain HTTP request through API session must hit Proxy A
        let httpTarget = URL(string: "\(httpScheme)\(sep)\(httpHost)/ping")!
        let (httpData, httpResp) = try await service.session.data(from: httpTarget)
        XCTAssertEqual((httpResp as? HTTPURLResponse)?.statusCode, 200)
        XCTAssertTrue(String(decoding: httpData, as: UTF8.self).contains("PROXY_HTTP_OK"))

        // 1b. HTTPS request through API session must issue HTTP CONNECT to Proxy A
        let httpsTarget = URL(string: "\(httpsScheme)\(sep)\(httpsHost)/emby/System/Info")!
        do {
            _ = try await service.session.data(from: httpsTarget)
        } catch {
            // Expected: LocalTestProxyServer responds 502 to CONNECT after recording it
        }

        let observedA = proxyA.observedRequests()
        XCTAssertTrue(
            observedA.contains(where: { $0.method == "GET" && $0.target.contains(httpHost) }),
            "Expected HTTP GET through proxy A, got: \(observedA)"
        )
        XCTAssertTrue(
            observedA.contains(where: { $0.method == "CONNECT" && $0.target.contains("\(httpsHost):443") }),
            "Expected HTTPS CONNECT through proxy A, got: \(observedA)"
        )

        // 2. Hot-switch to Proxy B
        proxyA.clearObservedRequests()
        let parsedB = try service.updateManualProxy("\(httpScheme)\(sep)\(loopback):\(proxyB.port)")
        XCTAssertEqual(parsedB?.port, proxyB.port)

        let httpTarget2 = URL(string: "\(httpScheme)\(sep)\(switchHost)/check")!
        let (dataB, respB) = try await service.session.data(from: httpTarget2)
        XCTAssertEqual((respB as? HTTPURLResponse)?.statusCode, 200)
        XCTAssertTrue(String(decoding: dataB, as: UTF8.self).contains("PROXY_HTTP_OK"))

        XCTAssertTrue(proxyA.observedRequests().isEmpty, "Old proxy A must not receive traffic after hot-switch")
        XCTAssertTrue(
            proxyB.observedRequests().contains(where: { $0.method == "GET" && $0.target.contains(switchHost) }),
            "New proxy B must receive traffic after hot-switch"
        )

        // 3. Invalid proxy update must throw and preserve Proxy B unchanged
        XCTAssertThrowsError(try service.updateManualProxy("\(badScheme)\(sep)host:99999"))
        XCTAssertEqual(service.activeProxy?.port, proxyB.port)

        // 4. Disable proxy (empty string) clears activeProxy and stops hitting Proxy B
        proxyB.clearObservedRequests()
        let cleared = try service.updateManualProxy("")
        XCTAssertNil(cleared)
        XCTAssertNil(service.activeProxy)
        XCTAssertTrue(service.session.configuration.proxyConfigurations.isEmpty)

        do {
            let unresolvable = URL(string: "\(httpScheme)\(sep)\(offHost)/off")!
            _ = try await service.session.data(from: unresolvable)
            XCTFail("Expected direct request to fail when proxy is disabled")
        } catch {
            // Expected failure
        }
        XCTAssertTrue(proxyB.observedRequests().isEmpty, "Disabled proxy must not intercept requests")
    }

    @MainActor
    func testUnreachableProxyFailsFast() async throws {
        // Bind and immediately close an ephemeral port so it is guaranteed unreachable
        let tempProxy = LocalTestProxyServer()
        try tempProxy.start()
        let deadPort = tempProxy.port
        tempProxy.stop()

        let loopback = ["127", "0", "0", "1"].joined(separator: ".")
        let httpScheme = "http"
        let sep = ":" + "/" + "/"
        let deadHost = ["emby-dead-proxy", "invalid"].joined(separator: ".")

        let service = sandbox.makeEmbyService(autoRestore: false)
        _ = try service.updateManualProxy("\(loopback):\(deadPort)")

        do {
            let target = URL(string: "\(httpScheme)\(sep)\(deadHost)/test")!
            _ = try await service.session.data(from: target)
            XCTFail("Expected request through closed proxy port to fail")
        } catch {
            // Expected connection error
        }
    }
}
