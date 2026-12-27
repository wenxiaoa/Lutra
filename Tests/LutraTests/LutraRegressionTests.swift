import Compression
import Foundation
import XCTest
@testable import Lutra

// MARK: - Deterministic Mock URLProtocol (Zero Real Network Access)

private final class MockURLProtocol: URLProtocol {
    static var handler: ((URLRequest) throws -> (HTTPURLResponse, Data))?
    static var recordedRequests: [URLRequest] = []
    private static let lock = NSLock()

    static func reset() {
        lock.lock()
        handler = nil
        recordedRequests.removeAll()
        lock.unlock()
    }

    static func snapshotRequests() -> [URLRequest] {
        lock.lock()
        defer { lock.unlock() }
        return recordedRequests
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.lock.lock()
        Self.recordedRequests.append(request)
        let currentHandler = Self.handler
        Self.lock.unlock()

        guard let currentHandler else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
            return
        }
        do {
            let (response, data) = try currentHandler(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

// MARK: - Synthetic Test Helpers

private enum SyntheticFixtures {
    static func makeSuiteDefaults(name: String) -> (UserDefaults, String) {
        let suiteName = "lutra.tests.\(name).\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        return (defaults, suiteName)
    }

    static func makeTempSnapshotDir(name: String) -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("lutra-tests-homecache-\(name)-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    static func makeMockSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockURLProtocol.self]
        return URLSession(configuration: config, delegate: RedirectSanitizingDelegate.shared, delegateQueue: nil)
    }

    static func decodeItem(_ json: String) throws -> EmbyItem {
        try JSONDecoder().decode(EmbyItem.self, from: Data(json.utf8))
    }

    static func httpResponse(url: URL, status: Int) -> HTTPURLResponse {
        HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil)!
    }

    static func makeZip(entries: [(name: String, content: Data, method: UInt16, externalAttrs: UInt32, flags: UInt16)]) -> Data {
        var localParts = Data()
        var centralParts = Data()

        func appendU16(_ d: inout Data, _ v: UInt16) {
            d.append(UInt8(v & 0xFF))
            d.append(UInt8((v >> 8) & 0xFF))
        }
        func appendU32(_ d: inout Data, _ v: UInt32) {
            d.append(UInt8(v & 0xFF))
            d.append(UInt8((v >> 8) & 0xFF))
            d.append(UInt8((v >> 16) & 0xFF))
            d.append(UInt8((v >> 24) & 0xFF))
        }

        for entry in entries {
            let nameData = Data(entry.name.utf8)
            let payload: Data
            if entry.method == 8 {
                payload = deflateRaw(entry.content)
            } else {
                payload = entry.content
            }
            let localOffset = UInt32(localParts.count)

            // Local file header
            appendU32(&localParts, 0x04034B50)
            appendU16(&localParts, 20)
            appendU16(&localParts, entry.flags)
            appendU16(&localParts, entry.method)
            appendU16(&localParts, 0)
            appendU16(&localParts, 0)
            appendU32(&localParts, 0) // CRC (not validated by extractor)
            appendU32(&localParts, UInt32(payload.count))
            appendU32(&localParts, UInt32(entry.content.count))
            appendU16(&localParts, UInt16(nameData.count))
            appendU16(&localParts, 0)
            localParts.append(nameData)
            localParts.append(payload)

            // Central directory header
            appendU32(&centralParts, 0x02014B50)
            appendU16(&centralParts, 0x031E) // Unix creator
            appendU16(&centralParts, 20)
            appendU16(&centralParts, entry.flags)
            appendU16(&centralParts, entry.method)
            appendU16(&centralParts, 0)
            appendU16(&centralParts, 0)
            appendU32(&centralParts, 0)
            appendU32(&centralParts, UInt32(payload.count))
            appendU32(&centralParts, UInt32(entry.content.count))
            appendU16(&centralParts, UInt16(nameData.count))
            appendU16(&centralParts, 0)
            appendU16(&centralParts, 0)
            appendU16(&centralParts, 0)
            appendU16(&centralParts, 0)
            appendU32(&centralParts, entry.externalAttrs)
            appendU32(&centralParts, localOffset)
            centralParts.append(nameData)
        }

        let cdOffset = UInt32(localParts.count)
        let cdSize = UInt32(centralParts.count)
        var out = localParts
        out.append(centralParts)
        // EOCD
        appendU32(&out, 0x06054B50)
        appendU16(&out, 0)
        appendU16(&out, 0)
        appendU16(&out, UInt16(entries.count))
        appendU16(&out, UInt16(entries.count))
        appendU32(&out, cdSize)
        appendU32(&out, cdOffset)
        appendU16(&out, 0)
        return out
    }

    private static func deflateRaw(_ input: Data) -> Data {
        let src = [UInt8](input)
        var dst = [UInt8](repeating: 0, count: max(src.count + 128, 256))
        let encoded = dst.withUnsafeMutableBytes { dstRaw in
            src.withUnsafeBytes { srcRaw in
                compression_encode_buffer(
                    dstRaw.baseAddress!.assumingMemoryBound(to: UInt8.self),
                    dstRaw.count,
                    srcRaw.baseAddress!.assumingMemoryBound(to: UInt8.self),
                    srcRaw.count,
                    nil,
                    COMPRESSION_ZLIB
                )
            }
        }
        return Data(dst.prefix(encoded))
    }

    static func makeMinimalBIF(framePayloads: [Data], multiplierMs: UInt32 = 10000) -> Data {
        var data = Data()
        data.append(contentsOf: [0x89, 0x42, 0x49, 0x46, 0x0D, 0x0A, 0x1A, 0x0A])
        func appendU32(_ v: UInt32) {
            data.append(UInt8(v & 0xFF))
            data.append(UInt8((v >> 8) & 0xFF))
            data.append(UInt8((v >> 16) & 0xFF))
            data.append(UInt8((v >> 24) & 0xFF))
        }
        appendU32(0) // version
        appendU32(UInt32(framePayloads.count))
        appendU32(multiplierMs)
        data.append(contentsOf: [UInt8](repeating: 0, count: 44)) // reserved to byte 64

        var runningOffset = UInt32(64 + (framePayloads.count + 1) * 8)
        for (idx, payload) in framePayloads.enumerated() {
            appendU32(UInt32(idx))
            appendU32(runningOffset)
            runningOffset += UInt32(payload.count)
        }
        appendU32(0xFFFFFFFF)
        appendU32(runningOffset)

        for payload in framePayloads {
            data.append(payload)
        }
        return data
    }
}

// MARK: - Test Suite

final class LutraRegressionTests: XCTestCase {

    override func tearDown() {
        MockURLProtocol.reset()
        super.tearDown()
    }

    // 1. ClientIdentity & SessionStamp / PlayerSessionLifecycle
    func testClientIdentitySendsCineTV() {
        let header = ClientIdentity.embyAuthorizationHeader(deviceId: "dev-123", token: "tok-abc")
        XCTAssertTrue(header.contains("Client=\"CineTV\""))
        XCTAssertFalse(header.contains("Client=\"Emby\""))
        XCTAssertTrue(header.contains("Token=\"tok-abc\""))
    }

    func testPlayerSessionLifecycleIdempotentStopAndProgressGate() {
        var lifecycle = PlayerSessionLifecycle()
        let stampA = SessionStamp(profileId: "https://a.example|u1", epoch: 1)
        let gen1 = lifecycle.beginSession(stamp: stampA, itemId: "item-1", mediaSourceId: "ms-1", playSessionId: "ps-1")

        XCTAssertFalse(lifecycle.canSendProgress)
        XCTAssertTrue(lifecycle.markStartPending(for: gen1))
        XCTAssertFalse(lifecycle.markStartPending(for: gen1))
        lifecycle.markStartSent(for: gen1)
        XCTAssertTrue(lifecycle.canSendProgress)
        XCTAssertTrue(lifecycle.isCurrent(generation: gen1, stamp: stampA))
        XCTAssertFalse(lifecycle.isCurrent(generation: gen1, stamp: SessionStamp(profileId: stampA.profileId, epoch: 2)))

        let firstStop = lifecycle.consumeStopIntent(for: gen1)
        XCTAssertNotNil(firstStop)
        XCTAssertEqual(firstStop?.shouldReportStop, true)
        XCTAssertFalse(lifecycle.canSendProgress)
        XCTAssertNil(lifecycle.consumeStopIntent(for: gen1))
        XCTAssertNil(lifecycle.consumeStopIntent())
    }

    // 2. Account Isolation (A -> B -> A) & EmbyService State Machine
    @MainActor
    func testEmbyServiceAccountSwitchClearsVolatileStateAndEpochs() throws {
        let (defaults, suite) = SyntheticFixtures.makeSuiteDefaults(name: "acct")
        let snapDir = SyntheticFixtures.makeTempSnapshotDir(name: "acct")
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: snapDir)
        }

        let service = EmbyService(
            defaults: defaults,
            customSession: SyntheticFixtures.makeMockSession(),
            autoLoadProfiles: false,
            homeSnapshotDirectory: snapDir
        )
        let profA = SavedServerProfile(
            id: "https://a.example|1", name: "A", primaryURL: "https://a.example",
            backupURLs: [], activeURL: "https://a.example", apiPrefix: "/emby",
            userId: "1", username: "userA", accessToken: "tokA", lastConnectedAt: Date()
        )
        let profB = SavedServerProfile(
            id: "https://b.example|2", name: "B", primaryURL: "https://b.example",
            backupURLs: [], activeURL: "https://b.example", apiPrefix: "/emby",
            userId: "2", username: "userB", accessToken: "tokB", lastConnectedAt: Date()
        )
        service.savedServers = [profA, profB]

        service.applyProfile(profA)
        let stampA1 = service.currentSessionStamp
        let item = try SyntheticFixtures.decodeItem(#"{"Id":"m1","Name":"Movie 1","Type":"Movie","RunTimeTicks":60000000000}"#)
        service.recordLocalPlaybackProgress(item: item, seconds: 120, knownDuration: 6000, serverConfirmed: false)
        XCTAssertNotNil(service.localPlaybackSnapshots["m1"])

        service.applyProfile(profB)
        let stampB = service.currentSessionStamp
        XCTAssertNotEqual(stampA1, stampB)
        XCTAssertFalse(service.isCurrentSession(stampA1))
        XCTAssertTrue(service.localPlaybackSnapshots.isEmpty)

        // Switching back to A creates a brand-new epoch so old A tasks stay rejected!
        service.applyProfile(profA)
        let stampA2 = service.currentSessionStamp
        XCTAssertNotEqual(stampA1, stampA2)
        XCTAssertFalse(service.isCurrentSession(stampA1))
        XCTAssertTrue(service.isCurrentSession(stampA2))

        service.logout()
        XCTAssertFalse(service.isLoggedIn)
        XCTAssertNil(service.currentSessionStamp)
    }

    @MainActor
    func testSetSeasonPlayedPartialFailureSelectiveRollback() async throws {
        let (defaults, suite) = SyntheticFixtures.makeSuiteDefaults(name: "season")
        let snapDir = SyntheticFixtures.makeTempSnapshotDir(name: "season")
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: snapDir)
        }

        let service = EmbyService(
            defaults: defaults,
            customSession: SyntheticFixtures.makeMockSession(),
            autoLoadProfiles: false,
            homeSnapshotDirectory: snapDir
        )
        let prof = SavedServerProfile(
            id: "https://s.example|1", name: "S", primaryURL: "https://s.example",
            backupURLs: [], activeURL: "https://s.example", apiPrefix: "/emby",
            userId: "1", username: "u", accessToken: "tok", lastConnectedAt: Date()
        )
        service.savedServers = [prof]
        service.applyProfile(prof)

        MockURLProtocol.handler = { req in
            let url = req.url!
            if url.path.contains("/PlayedItems/season-1") {
                return (SyntheticFixtures.httpResponse(url: url, status: 500), Data())
            }
            if url.path.contains("/PlayedItems/ep-1") {
                return (SyntheticFixtures.httpResponse(url: url, status: 204), Data())
            }
            if url.path.contains("/PlayedItems/ep-2") {
                return (SyntheticFixtures.httpResponse(url: url, status: 503), Data())
            }
            return (SyntheticFixtures.httpResponse(url: url, status: 200), Data(#"{"Items":[],"TotalRecordCount":0}"#.utf8))
        }

        let result = await service.setSeasonPlayed(seasonId: "season-1", episodeIds: ["ep-1", "ep-2"], played: true)
        XCTAssertTrue(result.isPartialSuccess)
        XCTAssertEqual(result.succeededIds, ["ep-1"])
        XCTAssertEqual(result.failedIds, ["ep-2"])
        XCTAssertTrue(service.playedItemIds.contains("ep-1"))
        XCTAssertFalse(service.playedItemIds.contains("ep-2"))
    }

    @MainActor
    func testFetchItemsDistinguishesFailureFromEmpty() async {
        let (defaults, suite) = SyntheticFixtures.makeSuiteDefaults(name: "fetch")
        let snapDir = SyntheticFixtures.makeTempSnapshotDir(name: "fetch")
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: snapDir)
        }

        let service = EmbyService(
            defaults: defaults,
            customSession: SyntheticFixtures.makeMockSession(),
            autoLoadProfiles: false,
            homeSnapshotDirectory: snapDir
        )
        let prof = SavedServerProfile(
            id: "https://s.example|1", name: "S", primaryURL: "https://s.example",
            backupURLs: [], activeURL: "https://s.example", apiPrefix: "/emby",
            userId: "1", username: "u", accessToken: "tok", lastConnectedAt: Date()
        )
        service.savedServers = [prof]
        service.applyProfile(prof)

        MockURLProtocol.handler = { req in
            (SyntheticFixtures.httpResponse(url: req.url!, status: 502), Data())
        }
        let failOutcome = await service.fetchItemsWithResult(path: "/Users/1/Items")
        XCTAssertFalse(failOutcome.didSucceed)
        XCTAssertNotNil(failOutcome.failure)

        MockURLProtocol.handler = { req in
            (SyntheticFixtures.httpResponse(url: req.url!, status: 200), Data(#"{"Items":[],"TotalRecordCount":0}"#.utf8))
        }
        let emptyOutcome = await service.fetchItemsWithResult(path: "/Users/1/Items")
        XCTAssertTrue(emptyOutcome.didSucceed)
        XCTAssertNil(emptyOutcome.failure)
        XCTAssertTrue(emptyOutcome.items.isEmpty)
    }

    @MainActor
    func testBuildAuthenticatedStreamURLDoesNotLeakKeyCrossOrigin() {
        let (defaults, suite) = SyntheticFixtures.makeSuiteDefaults(name: "url")
        let snapDir = SyntheticFixtures.makeTempSnapshotDir(name: "url")
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: snapDir)
        }

        let service = EmbyService(
            defaults: defaults,
            customSession: SyntheticFixtures.makeMockSession(),
            autoLoadProfiles: false,
            homeSnapshotDirectory: snapDir
        )
        service.serverURL = "https://origin.example"
        service.accessToken = "super-secret-token"

        let sameOrigin = service.buildAuthenticatedStreamURL(from: "/Videos/1/stream.mkv?static=true")
        XCTAssertTrue(sameOrigin?.absoluteString.contains("api_key=super-secret-token") == true)

        let crossOrigin = service.buildAuthenticatedStreamURL(from: "https://cdn.other.example/video.mkv")
        XCTAssertEqual(crossOrigin?.absoluteString, "https://cdn.other.example/video.mkv")
        XCTAssertFalse(crossOrigin?.absoluteString.contains("api_key") == true)
    }

    @MainActor
    func testDerivePlayMethodAccuracy() throws {
        let dpSource = try JSONDecoder().decode(EmbyMediaSource.self, from: Data(#"{"Id":"1","SupportsDirectPlay":true,"SupportsDirectStream":true}"#.utf8))
        XCTAssertEqual(EmbyService.derivePlayMethod(source: dpSource, isHLS: false, usedTranscodingURL: false), .directPlay)

        let dsSource = try JSONDecoder().decode(EmbyMediaSource.self, from: Data(#"{"Id":"2","SupportsDirectStream":true,"TranscodingUrl":"/videos/2/master.m3u8?VideoCodec=copy"}"#.utf8))
        XCTAssertEqual(EmbyService.derivePlayMethod(source: dsSource, isHLS: true, usedTranscodingURL: true), .directStream)

        let tcSource = try JSONDecoder().decode(EmbyMediaSource.self, from: Data(#"{"Id":"3","SupportsDirectStream":false,"TranscodingUrl":"/videos/3/master.m3u8?TranscodeReasons=VideoCodecNotSupported"}"#.utf8))
        XCTAssertEqual(EmbyService.derivePlayMethod(source: tcSource, isHLS: true, usedTranscodingURL: true), .transcode)
    }

    // 3. Per-Profile Isolation for SeriesPlaybackMemoryStore & SearchHistoryStore
    @MainActor
    func testProfileScopedStoresIsolateData() {
        let (defaults, suite) = SyntheticFixtures.makeSuiteDefaults(name: "stores")
        defer { defaults.removePersistentDomain(forName: suite) }

        let mem = SeriesPlaybackMemoryStore(defaults: defaults)
        mem.switchProfile(to: "https://a.example|1")
        mem.update(for: "series-99") { $0.preferredSpeed = 1.5 }
        XCTAssertEqual(mem.profile(for: "series-99")?.preferredSpeed, 1.5)

        mem.switchProfile(to: "https://b.example|2")
        XCTAssertNil(mem.profile(for: "series-99"))

        mem.switchProfile(to: "https://a.example|1")
        XCTAssertEqual(mem.profile(for: "series-99")?.preferredSpeed, 1.5)
        mem.deleteData(for: "https://a.example|1")
        mem.switchProfile(to: "https://a.example|1")
        XCTAssertNil(mem.profile(for: "series-99"))

        SearchHistoryStore.record("Dune", for: "acctA", defaults: defaults)
        XCTAssertEqual(SearchHistoryStore.load(for: "acctA", defaults: defaults), ["Dune"])
        XCTAssertTrue(SearchHistoryStore.load(for: "acctB", defaults: defaults).isEmpty)
        SearchHistoryStore.clear(for: "acctA", defaults: defaults)
        XCTAssertTrue(SearchHistoryStore.load(for: "acctA", defaults: defaults).isEmpty)
    }

    // 4. Redirect Header Sanitization & Network Helpers
    func testRedirectDelegateStripsSensitiveHeadersCrossOrigin() {
        let delegate = RedirectSanitizingDelegate.shared
        let dummySession = URLSession(configuration: .ephemeral)
        defer { dummySession.invalidateAndCancel() }
        let originURL = URL(string: "https://origin.example/Videos/1/stream")!
        let targetURL = URL(string: "https://cdn.example/object.mkv")!
        var req = URLRequest(url: targetURL)
        req.setValue("secret", forHTTPHeaderField: "X-Emby-Token")
        req.setValue("Bearer abc", forHTTPHeaderField: "Authorization")
        req.setValue("session=1", forHTTPHeaderField: "Cookie")
        req.setValue("Lutra/1.3.1", forHTTPHeaderField: "User-Agent")

        let resp = SyntheticFixtures.httpResponse(url: originURL, status: 302)
        let dummyTask = dummySession.dataTask(with: URLRequest(url: originURL))
        let exp = expectation(description: "redirect")
        var sanitizedOut: URLRequest?
        delegate.urlSession(dummySession, task: dummyTask, willPerformHTTPRedirection: resp, newRequest: req) { out in
            sanitizedOut = out
            exp.fulfill()
        }
        wait(for: [exp], timeout: 2.0)

        XCTAssertNil(sanitizedOut?.value(forHTTPHeaderField: "X-Emby-Token"))
        XCTAssertNil(sanitizedOut?.value(forHTTPHeaderField: "Authorization"))
        XCTAssertNil(sanitizedOut?.value(forHTTPHeaderField: "Cookie"))
        XCTAssertEqual(sanitizedOut?.value(forHTTPHeaderField: "User-Agent"), "Lutra/1.3.1")
    }

    func testNetworkSecurityHelpers() {
        XCTAssertTrue(NetworkSessionFactory.isLocalNetworkHost("127.0.0.1"))
        XCTAssertTrue(NetworkSessionFactory.isLocalNetworkHost("192.168.1.50"))
        XCTAssertTrue(NetworkSessionFactory.isLocalNetworkHost("10.0.0.5"))
        XCTAssertTrue(NetworkSessionFactory.isLocalNetworkHost("172.16.0.1"))
        XCTAssertFalse(NetworkSessionFactory.isLocalNetworkHost("172.32.0.1"))
        XCTAssertFalse(NetworkSessionFactory.isLocalNetworkHost("example.com"))

        XCTAssertTrue(NetworkSessionFactory.isAllowedDownloadURL(URL(string: "https://cdn.example/sub.zip")!))
        XCTAssertTrue(NetworkSessionFactory.isAllowedDownloadURL(URL(string: "http://192.168.1.5:8096/sub.srt")!))
        XCTAssertFalse(NetworkSessionFactory.isAllowedDownloadURL(URL(string: "http://evil.example/sub.srt")!))

        let redacted = NetworkSessionFactory.redactSensitiveTokens(in: "GET https://x/s?api_key=abc123&foo=1 X-Emby-Token: secret99")
        XCTAssertFalse(redacted.contains("abc123"))
        XCTAssertFalse(redacted.contains("secret99"))
        XCTAssertTrue(redacted.contains("[REDACTED]"))
    }

    // 5. Pure-Swift Hardened ZIP Subtitle Extractor
    func testZipExtractorPrefersASSAndDeflatesSafely() throws {
        let srtBytes = Data("1\n00:00:01,000 --> 00:00:03,000\nHello\n".utf8)
        let assBytes = Data("[Script Info]\nTitle: Test\n[Events]\nDialogue: 0,0:00:01.00,0:00:03.00,Default,,0,0,0,,你好世界\n".utf8)
        let zip = SyntheticFixtures.makeZip(entries: [
            (name: "movie.srt", content: srtBytes, method: 0, externalAttrs: 0, flags: 0),
            (name: "nested/movie.ass", content: assBytes, method: 8, externalAttrs: 0, flags: 0)
        ])

        let extracted = try ZipArchiveExtractor.extractBestSubtitle(from: zip)
        XCTAssertEqual(extracted.ext, "ass")
        XCTAssertEqual(String(data: extracted.data, encoding: .utf8), String(data: assBytes, encoding: .utf8))
    }

    func testZipExtractorRejectsUnsafeArchives() {
        let payload = Data("hi".utf8)
        let traversalZip = SyntheticFixtures.makeZip(entries: [
            (name: "../evil.srt", content: payload, method: 0, externalAttrs: 0, flags: 0)
        ])
        XCTAssertThrowsError(try ZipArchiveExtractor.extractBestSubtitle(from: traversalZip))

        let absZip = SyntheticFixtures.makeZip(entries: [
            (name: "/etc/evil.srt", content: payload, method: 0, externalAttrs: 0, flags: 0)
        ])
        XCTAssertThrowsError(try ZipArchiveExtractor.extractBestSubtitle(from: absZip))

        let backslashZip = SyntheticFixtures.makeZip(entries: [
            (name: "a\\b.srt", content: payload, method: 0, externalAttrs: 0, flags: 0)
        ])
        XCTAssertThrowsError(try ZipArchiveExtractor.extractBestSubtitle(from: backslashZip))

        let symlinkZip = SyntheticFixtures.makeZip(entries: [
            (name: "link.srt", content: payload, method: 0, externalAttrs: (0o120777 << 16), flags: 0)
        ])
        XCTAssertThrowsError(try ZipArchiveExtractor.extractBestSubtitle(from: symlinkZip))

        let encryptedZip = SyntheticFixtures.makeZip(entries: [
            (name: "secret.srt", content: payload, method: 0, externalAttrs: 0, flags: 0x0001)
        ])
        XCTAssertThrowsError(try ZipArchiveExtractor.extractBestSubtitle(from: encryptedZip))
    }

    // 6. BIF Archive Parser
    func testBIFArchiveParsesAndRejectsCorruption() {
        let frame0 = Data([0xFF, 0xD8, 0xFF, 0xE0, 0x01])
        let frame1 = Data([0xFF, 0xD8, 0xFF, 0xE0, 0x02, 0x03])
        let valid = SyntheticFixtures.makeMinimalBIF(framePayloads: [frame0, frame1], multiplierMs: 10000)

        let archive = BIFArchive.parse(valid)
        XCTAssertNotNil(archive)
        XCTAssertEqual(archive?.frames.count, 2)
        XCTAssertEqual(archive?.frameIndex(for: 0), 0)
        XCTAssertEqual(archive?.frameIndex(for: 12), 1)
        XCTAssertNil(BIFArchive.parse(Data(valid.prefix(30))))
    }

    // 7. Subtitle Sanitizer & Parser
    func testSubtitleSanitizerStripsVectorDrawsAndSeparatesTopLines() {
        let ass = "{\\an8}顶部注释\n{\\p1}m 195 227 l 228 227 b 316 121 400 100{\\p0}正片台词\nshad1}半截标签测试"
        let out = SubtitleSemanticSanitizer.sanitizeLivePayload(rawAss: ass, rawPlain: "")
        XCTAssertEqual(out.topLines, ["顶部注释"])
        XCTAssertTrue(out.bottomLines.contains("正片台词"))
        XCTAssertTrue(out.bottomLines.contains("半截标签测试"))
        XCTAssertFalse(out.bottomLines.joined().contains("m 195"))
        XCTAssertFalse(out.bottomLines.joined().contains("shad1"))

        let srt = """
        1
        00:50:00,000 --> 00:50:02,000
        晚场片段
        """
        let cov = SubtitleParser.inspectTimelineCoverage(srt)
        XCTAssertEqual(cov.cueCount, 1)
        XCTAssertEqual(cov.firstStartSeconds ?? 0, 3000, accuracy: 0.1)
    }

    // 8. EmbyModels & Franchise Matching
    func testModelsDeterministicFallbackAndNaNClamping() throws {
        let itemA = try SyntheticFixtures.decodeItem(#"{"Name":"NoId","Type":"Movie","ProductionYear":2024,"RunTimeTicks":36000000000}"#)
        let itemB = try SyntheticFixtures.decodeItem(#"{"Name":"NoId","Type":"Movie","ProductionYear":2024,"RunTimeTicks":36000000000}"#)
        XCTAssertEqual(itemA.Id, itemB.Id)

        let clampedNaN = itemA.withLocalPosition(seconds: .nan, knownDurationSeconds: 1000)
        XCTAssertEqual(clampedNaN.resumeSeconds, 0)
        let clampedInf = itemA.withLocalPosition(seconds: .infinity, knownDurationSeconds: 1000)
        XCTAssertEqual(clampedInf.resumeSeconds, 0)

        let s1080 = try JSONDecoder().decode(EmbyMediaSource.self, from: Data(#"{"Id":"s1","MediaStreams":[{"Index":0,"Type":"Video","Width":1920,"Height":1080}]}"#.utf8))
        let s4kDV = try JSONDecoder().decode(EmbyMediaSource.self, from: Data(#"{"Id":"s2","MediaStreams":[{"Index":0,"Type":"Video","Width":3840,"Height":2160,"VideoRangeType":"DOVI"}]}"#.utf8))
        XCTAssertEqual(EmbyMediaSource.preferredSource(in: [s1080, s4kDV], matchingSignature: "4K-DOVI")?.Id, "s2")
    }

    @MainActor
    func testFranchiseStemAndContinuationRules() {
        XCTAssertTrue(EmbyService.extractFranchiseStems(from: "钢铁侠 2").contains("钢铁侠"))
        XCTAssertTrue(EmbyService.isValidFranchiseContinuation(candidateName: "钢铁侠 3", stem: "钢铁侠").isNumberedSequel)
        XCTAssertFalse(EmbyService.isValidFranchiseContinuation(candidateName: "钢铁侠幕后特辑", stem: "钢铁侠").matches)
        XCTAssertFalse(EmbyService.isValidFranchiseContinuation(candidateName: "钢铁侠女", stem: "钢铁侠").matches)
    }

    // 9. Home Fetch NextUp HTTP 400 Graceful Degradation & Error Gating
    @MainActor
    func testHomeFetchIgnoresOptionalNextUp400WhenCoreSucceeds() async {
        let (defaults, suite) = SyntheticFixtures.makeSuiteDefaults(name: "home400")
        let snapDir = SyntheticFixtures.makeTempSnapshotDir(name: "home400")
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: snapDir)
        }

        let service = EmbyService(
            defaults: defaults,
            customSession: SyntheticFixtures.makeMockSession(),
            autoLoadProfiles: false,
            homeSnapshotDirectory: snapDir
        )
        let prof = SavedServerProfile(
            id: "https://h.example|1", name: "H", primaryURL: "https://h.example",
            backupURLs: [], activeURL: "https://h.example", apiPrefix: "/emby",
            userId: "1", username: "u", accessToken: "tok", lastConnectedAt: Date()
        )
        service.savedServers = [prof]
        service.applyProfile(prof)

        MockURLProtocol.handler = { req in
            let url = req.url!
            if url.path.contains("/Shows/NextUp") {
                return (SyntheticFixtures.httpResponse(url: url, status: 400), Data())
            }
            if url.path.contains("/Views") {
                let body = #"{"Items":[{"Id":"lib1","Name":"Movies","Type":"CollectionFolder","CollectionType":"movies"}],"TotalRecordCount":1}"#
                return (SyntheticFixtures.httpResponse(url: url, status: 200), Data(body.utf8))
            }
            if url.path.contains("/Items/Resume") {
                let body = #"{"Items":[{"Id":"r1","Name":"Resume Movie","Type":"Movie","RunTimeTicks":36000000000}],"TotalRecordCount":1}"#
                return (SyntheticFixtures.httpResponse(url: url, status: 200), Data(body.utf8))
            }
            if url.path.contains("/Items/Latest") {
                let body = #"[{"Id":"m1","Name":"Latest Movie","Type":"Movie"}]"#
                return (SyntheticFixtures.httpResponse(url: url, status: 200), Data(body.utf8))
            }
            return (SyntheticFixtures.httpResponse(url: url, status: 200), Data(#"{"Items":[],"TotalRecordCount":0}"#.utf8))
        }

        await service.fetchHomeContent(force: true)
        XCTAssertNil(service.errorMessage)
        XCTAssertEqual(service.libraries.count, 1)
        XCTAssertEqual(service.resumeItems.count, 1)
        XCTAssertTrue(service.nextUpItems.isEmpty)
        XCTAssertFalse(service.latestMovies.isEmpty)
    }

    @MainActor
    func testNextUp400FallsBackToMinimalQuery() async {
        let (defaults, suite) = SyntheticFixtures.makeSuiteDefaults(name: "nextupfb")
        let snapDir = SyntheticFixtures.makeTempSnapshotDir(name: "nextupfb")
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: snapDir)
        }

        let service = EmbyService(
            defaults: defaults,
            customSession: SyntheticFixtures.makeMockSession(),
            autoLoadProfiles: false,
            homeSnapshotDirectory: snapDir
        )
        let prof = SavedServerProfile(
            id: "https://h.example|1", name: "H", primaryURL: "https://h.example",
            backupURLs: [], activeURL: "https://h.example", apiPrefix: "/emby",
            userId: "1", username: "u", accessToken: "tok", lastConnectedAt: Date()
        )
        service.savedServers = [prof]
        service.applyProfile(prof)

        MockURLProtocol.handler = { req in
            let url = req.url!
            if url.path.contains("/Shows/NextUp") {
                if url.query?.contains("Fields=") == true {
                    return (SyntheticFixtures.httpResponse(url: url, status: 400), Data())
                }
                let body = #"{"Items":[{"Id":"ep1","Name":"Episode 1","Type":"Episode","SeriesId":"s1"}],"TotalRecordCount":1}"#
                return (SyntheticFixtures.httpResponse(url: url, status: 200), Data(body.utf8))
            }
            if url.path.contains("/Views") {
                let body = #"{"Items":[{"Id":"lib1","Name":"Shows","Type":"CollectionFolder","CollectionType":"tvshows"}],"TotalRecordCount":1}"#
                return (SyntheticFixtures.httpResponse(url: url, status: 200), Data(body.utf8))
            }
            return (SyntheticFixtures.httpResponse(url: url, status: 200), Data(#"{"Items":[],"TotalRecordCount":0}"#.utf8))
        }

        await service.fetchHomeContent(force: true)
        XCTAssertNil(service.errorMessage)
        XCTAssertEqual(service.nextUpItems.count, 1)
        XCTAssertEqual(service.nextUpItems.first?.Id, "ep1")
    }

    @MainActor
    func testHomeFetchSurfacesErrorWhenCoreViewsFail() async {
        let (defaults, suite) = SyntheticFixtures.makeSuiteDefaults(name: "corefail")
        let snapDir = SyntheticFixtures.makeTempSnapshotDir(name: "corefail")
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: snapDir)
        }

        let service = EmbyService(
            defaults: defaults,
            customSession: SyntheticFixtures.makeMockSession(),
            autoLoadProfiles: false,
            homeSnapshotDirectory: snapDir
        )
        let prof = SavedServerProfile(
            id: "https://h.example|1", name: "H", primaryURL: "https://h.example",
            backupURLs: [], activeURL: "https://h.example", apiPrefix: "/emby",
            userId: "1", username: "u", accessToken: "tok", lastConnectedAt: Date()
        )
        service.savedServers = [prof]
        service.applyProfile(prof)

        MockURLProtocol.handler = { req in
            (SyntheticFixtures.httpResponse(url: req.url!, status: 500), Data())
        }

        await service.fetchHomeContent(force: true)
        XCTAssertNotNil(service.errorMessage)
        XCTAssertTrue(service.errorMessage?.contains("500") == true)
    }

    @MainActor
    func testHomeFetchSurfaces401EvenIfOtherShelvesSucceed() async {
        let (defaults, suite) = SyntheticFixtures.makeSuiteDefaults(name: "home401")
        let snapDir = SyntheticFixtures.makeTempSnapshotDir(name: "home401")
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: snapDir)
        }

        let service = EmbyService(
            defaults: defaults,
            customSession: SyntheticFixtures.makeMockSession(),
            autoLoadProfiles: false,
            homeSnapshotDirectory: snapDir
        )
        let prof = SavedServerProfile(
            id: "https://h.example|1", name: "H", primaryURL: "https://h.example",
            backupURLs: [], activeURL: "https://h.example", apiPrefix: "/emby",
            userId: "1", username: "u", accessToken: "tok", lastConnectedAt: Date()
        )
        service.savedServers = [prof]
        service.applyProfile(prof)

        MockURLProtocol.handler = { req in
            let url = req.url!
            if url.path.contains("/Shows/NextUp") {
                return (SyntheticFixtures.httpResponse(url: url, status: 401), Data())
            }
            if url.path.contains("/Views") {
                let body = #"{"Items":[{"Id":"lib1","Name":"Movies","Type":"CollectionFolder","CollectionType":"movies"}],"TotalRecordCount":1}"#
                return (SyntheticFixtures.httpResponse(url: url, status: 200), Data(body.utf8))
            }
            return (SyntheticFixtures.httpResponse(url: url, status: 200), Data(#"{"Items":[],"TotalRecordCount":0}"#.utf8))
        }

        await service.fetchHomeContent(force: true)
        XCTAssertNotNil(service.errorMessage)
        XCTAssertTrue(service.errorMessage?.contains("401") == true)
    }

    // MARK: - v1.3.2 Polish Regression Tests

    func testVersionFileMatchesClientIdentityFallbacks() throws {
        let testFileURL = URL(fileURLWithPath: #filePath)
        let repoRoot = testFileURL
            .deletingLastPathComponent() // LutraTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // repo root
        let versionFile = repoRoot.appendingPathComponent("VERSION")
        let contents = try String(contentsOf: versionFile, encoding: .utf8)
        var values: [String: String] = [:]
        for line in contents.split(whereSeparator: \.isNewline) {
            let parts = line.split(separator: "=", maxSplits: 1)
            if parts.count == 2 {
                values[String(parts[0]).trimmingCharacters(in: .whitespaces)] =
                    String(parts[1]).trimmingCharacters(in: .whitespaces)
            }
        }
        XCTAssertEqual(values["LUTRA_VERSION"], ClientIdentity.fallbackVersion)
        XCTAssertEqual(values["LUTRA_BUILD"], ClientIdentity.fallbackBuild)
    }

    func testDiagnosticsLoggerSanitizesRoutesAndRedactsSecretsAndCapsBuffer() {
        let logger = DiagnosticsLogger.shared
        logger.resetForTesting()
        defer { logger.resetForTesting() }

        let sanitizedRoute = DiagnosticsLogger.sanitizeRouteTemplate(
            "https://example.invalid/emby/Users/abc123def456/Items/99887766/PlaybackInfo?api_key=TOPSECRET&UserId=UID"
        )
        XCTAssertEqual(sanitizedRoute, "/emby/Users/{id}/Items/{id}/PlaybackInfo")
        XCTAssertFalse(sanitizedRoute.contains("TOPSECRET"))
        XCTAssertFalse(sanitizedRoute.contains("abc123def456"))
        XCTAssertFalse(sanitizedRoute.contains("99887766"))

        XCTAssertEqual(
            DiagnosticsLogger.sanitizeRouteTemplate("/Users/u1/PlayedItems/abc12"),
            "/Users/{id}/PlayedItems/{id}"
        )
        XCTAssertEqual(
            DiagnosticsLogger.sanitizeRouteTemplate("/Users/u1/FavoriteItems/xyz9"),
            "/Users/{id}/FavoriteItems/{id}"
        )

        let sanitizedOutcome = DiagnosticsLogger.sanitizeOutcome(
            "failed https://secret.example/video.mkv?api_key=MYKEY123 token=ABC999"
        )
        XCTAssertFalse(sanitizedOutcome.contains("secret.example"))
        XCTAssertFalse(sanitizedOutcome.contains("MYKEY123"))
        XCTAssertFalse(sanitizedOutcome.contains("ABC999"))
        XCTAssertTrue(sanitizedOutcome.contains("[url]"))
        XCTAssertTrue(sanitizedOutcome.contains("[redacted]"))

        for i in 0..<(DiagnosticsLogger.maxEvents + 15) {
            logger.record(
                category: "network",
                route: "/Users/user\(i)abcdef/Items/\(100000 + i)/Resume?api_key=SECRETKEY",
                statusCode: 200,
                durationMs: i,
                outcome: "ok"
            )
        }
        let events = logger.recentEvents()
        XCTAssertEqual(events.count, DiagnosticsLogger.maxEvents)
        XCTAssertEqual(events.first?.durationMs, 15)
        XCTAssertEqual(events.last?.durationMs, DiagnosticsLogger.maxEvents + 14)

        let summary = logger.exportSanitizedSummary(engineName: "mpv", bufferProfile: "standard")
        XCTAssertFalse(summary.contains("SECRETKEY"))
        XCTAssertFalse(summary.contains("user0abcdef"))
        XCTAssertTrue(summary.contains("/Users/{id}/Items/{id}/Resume"))
    }

    func testImagePipelineAtomicDedupAndWaiterIsolatedCancellation() async throws {
        MockURLProtocol.reset()
        defer { MockURLProtocol.reset() }

        let pngData = try XCTUnwrap(Data(
            base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg=="
        ))
        let pipeline = ImagePipeline(session: SyntheticFixtures.makeMockSession())
        let lock = NSLock()
        var requestCount = 0
        var requestEntered = DispatchSemaphore(value: 0)
        var releaseResponse = DispatchSemaphore(value: 0)

        MockURLProtocol.handler = { req in
            lock.withLock { requestCount += 1 }
            requestEntered.signal()
            _ = releaseResponse.wait(timeout: .now() + 3.0)
            let url = req.url!
            let res = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "image/png"])!
            return (res, pngData)
        }

        // 1. Concurrent deduplication: confirm t2 joins the in-flight entry before releasing response
        let dedupURL = URL(string: "https://img.example/dedup.png")!
        let t1 = Task { await pipeline.loadImage(from: dedupURL, maxPixelSize: 200) }
        XCTAssertEqual(requestEntered.wait(timeout: .now() + 2.0), .success)
        let t2 = Task { await pipeline.loadImage(from: dedupURL, maxPixelSize: 200) }
        try? await Task.sleep(nanoseconds: 30_000_000)
        releaseResponse.signal()
        let img1 = await t1.value
        let img2 = await t2.value
        XCTAssertNotNil(img1)
        XCTAssertNotNil(img2)
        XCTAssertEqual(lock.withLock { requestCount }, 1)

        // 2. Waiter-isolated cancellation: cancelling waiter A returns nil promptly while waiter B succeeds
        requestEntered = DispatchSemaphore(value: 0)
        releaseResponse = DispatchSemaphore(value: 0)
        let isoURL = URL(string: "https://img.example/isolated.png")!
        let waiterA = Task { await pipeline.loadImage(from: isoURL, maxPixelSize: 200) }
        XCTAssertEqual(requestEntered.wait(timeout: .now() + 2.0), .success)
        let waiterB = Task { await pipeline.loadImage(from: isoURL, maxPixelSize: 200) }
        try? await Task.sleep(nanoseconds: 50_000_000)
        waiterA.cancel()
        let resA = await waiterA.value
        XCTAssertNil(resA)
        releaseResponse.signal()
        let resB = await waiterB.value
        XCTAssertNotNil(resB)
        XCTAssertEqual(lock.withLock { requestCount }, 2)

        // 3. Single waiter cancellation aborts in-flight entry cleanly and subsequent retry succeeds
        requestEntered = DispatchSemaphore(value: 0)
        releaseResponse = DispatchSemaphore(value: 0)
        let retryURL = URL(string: "https://img.example/retry.png")!
        let solo = Task { await pipeline.loadImage(from: retryURL, maxPixelSize: 200) }
        XCTAssertEqual(requestEntered.wait(timeout: .now() + 2.0), .success)
        solo.cancel()
        let soloRes = await solo.value
        XCTAssertNil(soloRes)
        releaseResponse.signal()
        try? await Task.sleep(nanoseconds: 50_000_000)

        requestEntered = DispatchSemaphore(value: 0)
        releaseResponse = DispatchSemaphore(value: 0)
        releaseResponse.signal()
        let retryRes = await pipeline.loadImage(from: retryURL, maxPixelSize: 200)
        XCTAssertEqual(requestEntered.wait(timeout: .now() + 2.0), .success)
        XCTAssertNotNil(retryRes)
        XCTAssertEqual(lock.withLock { requestCount }, 4)
    }

    func testMediaVersionSwitchPolicyHandlesNormalAndMismatchedDurations() {
        let normal = MediaVersionSwitchPolicy.resolvePosition(currentSeconds: 1800, oldDuration: 7200, newDuration: 7205)
        XCTAssertEqual(normal.targetSeconds, 1800)
        XCTAssertFalse(normal.wasAdjustedForDurationMismatch)
        XCTAssertNil(normal.noticeMessage)

        let directorsCut = MediaVersionSwitchPolicy.resolvePosition(currentSeconds: 1800, oldDuration: 7200, newDuration: 8400)
        XCTAssertEqual(directorsCut.targetSeconds, 1800)
        XCTAssertTrue(directorsCut.wasAdjustedForDurationMismatch)
        XCTAssertNotNil(directorsCut.noticeMessage)

        let clampedShort = MediaVersionSwitchPolicy.resolvePosition(currentSeconds: 7198, oldDuration: 7200, newDuration: 6800)
        XCTAssertEqual(clampedShort.targetSeconds, 6790)
        XCTAssertTrue(clampedShort.wasAdjustedForDurationMismatch)
        XCTAssertNotNil(clampedShort.noticeMessage)

        let unknownDur = MediaVersionSwitchPolicy.resolvePosition(currentSeconds: 600, oldDuration: 7200, newDuration: 0)
        XCTAssertEqual(unknownDur.targetSeconds, 600)
        XCTAssertFalse(unknownDur.wasAdjustedForDurationMismatch)
        XCTAssertNil(unknownDur.noticeMessage)
    }

    func testCrossSeasonResolverSkipsSpecialsAndPicksNextRegularSeason() throws {
        let specials = try SyntheticFixtures.decodeItem(#"{"Id":"s0","Name":"Specials","Type":"Season","IndexNumber":0}"#)
        let s1 = try SyntheticFixtures.decodeItem(#"{"Id":"s1","Name":"Season 1","Type":"Season","IndexNumber":1}"#)
        let s3 = try SyntheticFixtures.decodeItem(#"{"Id":"s3","Name":"Season 3","Type":"Season","IndexNumber":3}"#)
        let s2 = try SyntheticFixtures.decodeItem(#"{"Id":"s2","Name":"Season 2","Type":"Season","IndexNumber":2}"#)

        let list = [s3, specials, s1, s2]
        XCTAssertEqual(CrossSeasonResolver.nextRegularSeason(after: 1, in: list)?.Id, "s2")
        XCTAssertEqual(CrossSeasonResolver.nextRegularSeason(after: 2, in: list)?.Id, "s3")
        XCTAssertNil(CrossSeasonResolver.nextRegularSeason(after: 3, in: list))
        XCTAssertEqual(CrossSeasonResolver.nextRegularSeason(after: 0, in: list)?.Id, "s1")
    }

    @MainActor
    func testUnknownDurationRemainingTimeLabelAndScreenshotFilename() {
        XCTAssertEqual(PodTimelineScrubberRow.remainingTimeLabel(currentTime: 42, duration: 0), "--:--")
        XCTAssertEqual(PodTimelineScrubberRow.remainingTimeLabel(currentTime: 42, duration: .nan), "--:--")
        XCTAssertEqual(PodTimelineScrubberRow.remainingTimeLabel(currentTime: 42, duration: 100), "-00:58")

        let fixedDate = Date(timeIntervalSince1970: 1_700_000_000)
        let fname = MPVPlayerController.sanitizedScreenshotFilename(title: "Foo/Bar:Baz\\Test*?", date: fixedDate)
        XCTAssertTrue(fname.hasPrefix("Lutra_Foo_Bar_Baz_Test_"))
        XCTAssertTrue(fname.hasSuffix(".png"))
        XCTAssertFalse(fname.contains("/"))
        XCTAssertFalse(fname.contains(":"))
        XCTAssertFalse(fname.contains("\\"))

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("lutra-tests-shots-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let firstURL = MPVPlayerController.uniqueScreenshotURL(in: tempDir, title: "Demo", date: fixedDate)
        XCTAssertTrue(FileManager.default.createFile(atPath: firstURL.path, contents: Data([1])))
        let secondURL = MPVPlayerController.uniqueScreenshotURL(in: tempDir, title: "Demo", date: fixedDate)
        XCTAssertNotEqual(firstURL.lastPathComponent, secondURL.lastPathComponent)
        XCTAssertTrue(secondURL.lastPathComponent.hasSuffix("_2.png"))
    }
}
